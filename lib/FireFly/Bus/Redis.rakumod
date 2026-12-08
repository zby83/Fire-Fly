unit module FireFly::Bus::Redis;

use FireFly::Bus;

# 把参数编码为 RESP 数组（bulk string 形式）
sub encode-command(*@args --> Buf) {
    my $out = Buf.new;
    $out.append: ('*' ~ @args.elems ~ "\r\n").encode('ascii');
    for @args -> $a {
        my $bytes = $a.Str.encode('utf-8');
        $out.append: ('$' ~ $bytes.bytes ~ "\r\n").encode('ascii');
        $out.append: $bytes;
        $out.append: "\r\n".encode('ascii');
    }
    $out
}

# 读取恰好 n 个字节
sub read-exact($sock, Int $n --> Buf) {
    my $buf = Buf.new;
    while $buf.bytes < $n {
        my $chunk = $sock.read($n - $buf.bytes);
        die 'redis: connection closed' without $chunk;
        last if $chunk.bytes == 0;
        $buf.append($chunk);
    }
    $buf
}

# 解析一条完整的 RESP 回复；数组返回 List，bulk string 返回 Str，
# 整数返回 Int，出错回复直接抛出异常
sub read-value($sock --> Any) {
    my $line = $sock.get;
    die 'redis: connection closed' without $line;
    my Str $type = $line.substr(0, 1);
    my Str $rest = $line.substr(1).trim;
    given $type {
        when '+' { $rest }
        when '-' { die "redis: $rest" }
        when ':' { $rest.Int }
        when '$' {
            my Int $n = $rest.Int;
            return Nil if $n < 0;
            my $buf = read-exact($sock, $n);
            read-exact($sock, 2);
            $buf.decode('utf-8');
        }
        when '*' {
            my Int $n = $rest.Int;
            return Nil if $n < 0;
            my @items;
            @items.push(read-value($sock)) for ^$n;
            @items.List;
        }
        default { die "redis: unexpected reply '$type'" }
    }
}

# RESP 错误回复：交给调用方决定是否视为异常，避免在异步回调里抛异常
class RespError {
    has Str $.message;
    method Str(--> Str) { "redis: $!message" }
}

# 在 $b 中从 $from 起查找 CRLF，返回 '\r' 的下标；找不到返回未定义 Int
sub find-crlf(Buf $b, Int $from --> Int) {
    my Int $i = $from;
    while $i + 1 < $b.bytes {
        return $i if $b[$i] == 13 && $b[$i + 1] == 10;
        $i++;
    }
    Int
}

# 从 $pos 起尝试解析一条完整 RESP 回复。
# 返回 %( ok => Bool, consumed => Int, value => Any )；数据不足时 ok 为 False。
sub parse-one(Buf $b, Int $pos --> Hash) {
    my Int $cr = find-crlf($b, $pos);
    return %( ok => False ) unless $cr.defined;
    my Str $type = $b[$pos].chr;
    my Str $text = $b.subbuf($pos + 1, $cr - $pos - 1).decode('ascii');
    my Int $after = $cr + 2;
    given $type {
        when '+' { %( ok => True, consumed => $after - $pos, value => $text ) }
        when ':' { %( ok => True, consumed => $after - $pos, value => $text.Int ) }
        when '-' { %( ok => True, consumed => $after - $pos, value => RespError.new(message => $text) ) }
        when '$' {
            my Int $n = $text.Int;
            return %( ok => True, consumed => $after - $pos, value => Nil ) if $n < 0;
            return %( ok => False ) if $b.bytes < $after + $n + 2;
            my $body = $b.subbuf($after, $n);
            %( ok => True, consumed => $after + $n + 2 - $pos, value => $body.decode('utf-8') )
        }
        when '*' {
            my Int $n = $text.Int;
            return %( ok => True, consumed => $after - $pos, value => Nil ) if $n < 0;
            my @items;
            my Int $cur = $after;
            for ^$n {
                my %r = parse-one($b, $cur);
                return %( ok => False ) unless %r<ok>;
                @items.push(%r<value>);
                $cur += %r<consumed>;
            }
            %( ok => True, consumed => $cur - $pos, value => @items.List )
        }
        default { %( ok => True, consumed => $after - $pos, value => RespError.new(message => "unexpected reply '$type'") ) }
    }
}

# 把缓冲区里所有完整回复投递到频道，返回尚未消费的尾部字节
sub drain-buffer(Buf $buf, Channel $ch --> Buf) {
    my Int $pos = 0;
    loop {
        my %r = parse-one($buf, $pos);
        last unless %r<ok>;
        $ch.send(%r<value>);
        $pos += %r<consumed>;
    }
    $pos == 0 ?? $buf !! $buf.subbuf($pos);
}

# 基于 Redis Pub/Sub 的跨进程总线：发布用独立连接，订阅用 PSUBSCRIBE <prefix>*，
# 因此本地 subscribe / unsubscribe 无需与服务端往返，断线后整条模式订阅重连即可。
#
#   my $bus = RedisBus.new(host => '127.0.0.1', port => 6379);
#   my $hub = WebSocketHub.new(bus => $bus, node-id => 'node-a');
#
# 说明：使用核心 IO::Socket::INET，无第三方依赖；Redis 频道名为 <prefix><channel>。
# 与其他应用共用 Redis 时建议设置 :prefix 做命名空间隔离。
class RedisBus does Bus is export {
    has Str $.host = '127.0.0.1';
    has Int $.port = 6379;
    has Str $.password;
    has Int $.database = 0;
    # 频道前缀，默认空表示直接使用 Bus 频道名
    has Str $.prefix = '';
    # 断线重连间隔（秒）
    has Numeric $.reconnect-delay = 1;

    has Lock $!lock .= new;          # 本地订阅表
    has Lock $!publish-lock .= new;  # 发布连接
    has Lock $!life-lock .= new;     # 订阅循环启动与关闭
    has %!subs;                      # channel => { token => &handler }
    has Int $!seq = 0;
    has Bool $!closed = False;
    has Bool $!started = False;
    has $!cmd-sock;
    has $!sub-conn;

    method publish(Str:D $channel, Str:D $payload --> Nil) {
        return if $!closed;
        $!publish-lock.protect: {
            for 1 .. 2 {
                try {
                    my $sock = self!cmd-sock;
                    $sock.write(encode-command('PUBLISH', $!prefix ~ $channel, $payload));
                    read-value($sock);
                    return;
                }
                self!drop-cmd;
            }
        }
        Nil
    }

    method subscribe(Str:D $channel, &handler --> Str) {
        my Str $token = 'rsub-' ~ (++$!seq);
        $!lock.protect: {
            (%!subs{$channel} //= %{}){$token} = &handler;
        }
        self!ensure-loop;
        $token
    }

    method unsubscribe(Str:D $channel, $token --> Nil) {
        $!lock.protect: {
            with %!subs{$channel} {
                .{$token}:delete if .{$token}:exists;
                %!subs{$channel}:delete unless .elems;
            }
        }
        Nil
    }

    # 仅统计本进程订阅数（Redis 不提供按频道的本地订阅计数）
    method subscriber-count(Str:D $channel --> Int) {
        $!lock.protect: { (%!subs{$channel} // %{}).elems }
    }

    method close(--> Nil) {
        $!closed = True;
        $!lock.protect: { %!subs = %() };
        $!publish-lock.protect: { self!drop-cmd };
        my $conn = $!sub-conn;
        $!sub-conn = Nil;
        # IO::Socket::Async 的 close 不会与后台读循环抢内部锁，可安全跨线程调用
        try $conn.close with $conn;
        Nil
    }

    # 取发布连接；调用方需持有 $!publish-lock
    method !cmd-sock(--> IO::Socket::INET) {
        $!cmd-sock // do {
            my $sock = IO::Socket::INET.new(host => $!host, port => $!port);
            self!prepare($sock);
            $!cmd-sock = $sock;
        }
    }

    method !drop-cmd(--> Nil) {
        my $sock = $!cmd-sock;
        $!cmd-sock = Nil;
        try $sock.close with $sock;
        Nil
    }

    # 认证并选择数据库
    method !prepare($sock --> Nil) {
        if $!password.defined && $!password.chars {
            $sock.write(encode-command('AUTH', $!password));
            read-value($sock);
        }
        if $!database {
            $sock.write(encode-command('SELECT', $!database.Str));
            read-value($sock);
        }
        Nil
    }

    method !ensure-loop(--> Nil) {
        return if $!closed;
        $!life-lock.protect: {
            return if $!started;
            $!started = True;
            start { self!read-loop }
        }
        Nil
    }

    # 订阅连接的后台读循环：断线后自动重连并重新发起模式订阅。
    # 订阅连接用 IO::Socket::Async：close 可从其他线程安全调用，不会像同步
    # IO::Socket::INET 那样与线程内的阻塞读争用内部锁而导致 close 卡死。
    method !read-loop(--> Nil) {
        while !$!closed {
            my $conn;
            my $ch;
            try {
                $conn = await IO::Socket::Async.connect($!host, $!port);
                $ch = Channel.new;
                my Buf $buf .= new;
                $conn.Supply(:bin).tap: -> $chunk {
                    $buf.append($chunk);
                    $buf = drain-buffer($buf, $ch);
                }, done => { $ch.close };
                $!sub-conn = $conn;
                if $!closed {
                    $!sub-conn = Nil;
                    try $conn.close;
                    last;
                }
                self!prepare-async($conn, $ch);
                await $conn.write(encode-command('PSUBSCRIBE', $!prefix ~ '*'));
                loop {
                    my $msg = $ch.receive;
                    last unless $msg.defined;
                    next unless $msg ~~ List && $msg.elems >= 4;
                    next unless $msg[0] eq 'pmessage';
                    self!dispatch($msg[2].Str, $msg[3].Str);
                    last if $!closed;
                }
            }
            $!sub-conn = Nil;
            try $conn.close with $conn;
            last if $!closed;
            sleep $!reconnect-delay;
        }
    }

    # 异步订阅连接的认证与选库；出错回复在此线程内抛出，由上层 try 触发重连
    method !prepare-async($conn, Channel $ch --> Nil) {
        if $!password.defined && $!password.chars {
            await $conn.write(encode-command('AUTH', $!password));
            my $r = $ch.receive;
            die "redis auth failed: {$r.message}" if $r ~~ RespError;
        }
        if $!database {
            await $conn.write(encode-command('SELECT', $!database.Str));
            my $r = $ch.receive;
            die "redis select failed: {$r.message}" if $r ~~ RespError;
        }
        Nil
    }

    method !dispatch(Str $channel, Str $payload --> Nil) {
        return unless $channel.starts-with($!prefix);
        my Str $name = $channel.substr($!prefix.chars);
        my @handlers = $!lock.protect: { (%!subs{$name} // %{}).values.List };
        for @handlers -> &handler {
            try handler($payload);
        }
        Nil
    }
}
