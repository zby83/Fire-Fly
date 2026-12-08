unit module FireFly::Session::Redis;

use JSON::Fast;
use FireFly::Session;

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
# 整数返回 Int，出错回复直接抛出异常。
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

# 基于 Redis 的共享会话存储：会话以 JSON 形式存放在 <prefix><id>，
# 通过 EX 保证过期时间与 ttl 一致，多实例部署时共享同一后端。
#
#   my $store = SessionRedis.new(host => '127.0.0.1', port => 6379, ttl => 3600);
#   $app.intercept('Setup', session-middleware($store));
#
# 说明：
# - 会话值必须可序列化为 JSON（字符串、数字、数组、Hash 等）；
# - 与进程内 SessionStore 一样，读取不续期，写回时通过 EX 续期；
# - 连接使用核心 IO::Socket::INET，无第三方依赖，失败时重连一次再报错，
#   避免 Redis 不可用时静默丢失会话状态。
class SessionRedis does SessionStorage is export {
    has Str $.host = '127.0.0.1';
    has Int $.port = 6379;
    has Str $.password;
    has Int $.database = 0;
    # 键前缀，默认给会话独立命名空间，避免与其他数据冲突
    has Str $.prefix = 'firefly:sid:';
    # 会话有效期（秒）
    has Numeric $.ttl = 3600;

    has Lock $!lock .= new;
    has $!sock;

    method has(Str:D $id --> Bool) {
        self!call('EXISTS', $!prefix ~ $id).Int > 0
    }

    method create(--> Str) {
        my Str $id = (1 .. 32).map({ '0123456789abcdef'.comb.pick }).join;
        self!call('SET', $!prefix ~ $id, '{}', 'EX', self!expire-seconds);
        $id
    }

    # 返回会话 Hash；未知或已过期会话返回空 Hash
    method load(Str:D $id --> Hash) {
        my $raw = self!call('GET', $!prefix ~ $id);
        return %() without $raw;
        my $data = try from-json($raw.Str);
        return %() unless $data ~~ Hash;
        $data
    }

    method save(Str:D $id, %data --> Nil) {
        self!call('SET', $!prefix ~ $id, to-json(%data, :!pretty), 'EX', self!expire-seconds);
        Nil
    }

    method drop(Str:D $id --> Nil) {
        self!call('DEL', $!prefix ~ $id);
        Nil
    }

    method ttl(--> Numeric) { $!ttl }

    method close(--> Nil) {
        $!lock.protect: { self!drop-sock };
        Nil
    }

    # Redis EX 以秒为单位且不接受 0，至少保留 1 秒
    method !expire-seconds(--> Str) {
        max(1, $!ttl.ceiling.Int).Str
    }

    # 执行一条命令；连接异常时丢弃旧连接并重试一次，仍失败则抛异常。
    method !call(*@args --> Any) {
        my $err;
        for 1 .. 2 {
            my $result;
            my $ok = False;
            try {
                $result = $!lock.protect: {
                    my $sock = self!sock;
                    $sock.write(encode-command(|@args));
                    read-value($sock);
                };
                $ok = True;
                CATCH { default { $err = $_ } }
            }
            return $result if $ok;
            $!lock.protect: { self!drop-sock };
        }
        die "redis session store: {$err.message}";
    }

    # 取连接；调用方需持有 $!lock
    method !sock(--> IO::Socket::INET) {
        $!sock // do {
            my $sock = IO::Socket::INET.new(host => $!host, port => $!port);
            self!prepare($sock);
            $!sock = $sock;
        }
    }

    method !drop-sock(--> Nil) {
        my $sock = $!sock;
        $!sock = Nil;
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
}
