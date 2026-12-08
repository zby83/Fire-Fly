unit module FireFly::GRPC::Web;

use Base64;
use FireFly::Status;
use FireFly::Context;
use FireFly::Metrics;
use FireFly::Middleware::CORS;
use FireFly::Middleware::Compression;

# 帧解析失败（请求体截断、长度非法等）
class X::FireFly::GRPC is Exception is export {
    has Str $.reason = 'invalid frame';
    method message(--> Str) { "Invalid gRPC-Web frame: {$.reason}" }
}

# 处理器主动抛出的 gRPC 错误；status 默认 13（INTERNAL）。
# 用法：die GRPCError.new(:status(5), :message('not found'));
class GRPCError is Exception is export {
    has Int $.status = 13;
    has Str $!grpc-message = 'internal error';

    submethod BUILD(Int :$status = 13, Str :$message = 'internal error') {
        $!status = $status;
        $!grpc-message = $message;
    }

    method message(--> Str) { $!grpc-message }
}

# 浏览器场景的 CORS 预设：放行 gRPC-Web 请求头，并暴露 trailer 与编码协商响应头。
sub grpc-web-cors(
    :@origins = ('*',),
    :@methods = <GET HEAD POST OPTIONS>,
    :@headers = <content-type x-grpc-web x-user-agent grpc-timeout grpc-encoding grpc-accept-encoding>,
    :$credentials = False,
    Int :$max-age = 86400,
    --> Callable
) is export {
    cors(
        :@origins,
        :@methods,
        :@headers,
        :$credentials,
        :$max-age,
        expose-headers => <grpc-status grpc-message grpc-status-details-bin grpc-encoding grpc-accept-encoding>,
    )
}

# 把消息体封装成 gRPC-Web 帧：1 字节标志 + 4 字节大端长度 + 负载。
# 数据帧标志为 0，trailer 帧为 0x80。
sub grpc-frame(Blob $payload, Int :$flag = 0 --> Blob) is export {
    my Int $len = $payload.bytes;
    die X::FireFly::GRPC.new(:reason('message exceeds 4 GiB')) if $len > 0xFFFFFFFF;
    my Buf $out = Buf.new(
        $flag +& 0xFF,
        ($len +> 24) +& 0xFF,
        ($len +> 16) +& 0xFF,
        ($len +> 8) +& 0xFF,
        $len +& 0xFF,
    );
    $out.append($payload);
    $out
}

# 解析请求体中的全部帧，返回 %(flag, data) 列表；截断或长度不足即抛异常。
sub grpc-parse-frames(Blob $body --> List) is export {
    my Int $size = $body.bytes;
    my @frames;
    my Int $i = 0;
    while $i < $size {
        die X::FireFly::GRPC.new(:reason('truncated frame header')) if $size - $i < 5;
        my Int $flag = $body[$i];
        my Int $len = ($body[$i + 1] +< 24) +| ($body[$i + 2] +< 16)
                    +| ($body[$i + 3] +< 8) +| $body[$i + 4];
        my Int $start = $i + 5;
        die X::FireFly::GRPC.new(:reason('truncated frame payload')) if $size - $start < $len;
        @frames.push: %( flag => $flag, data => $body.subbuf($start, $len) );
        $i = $start + $len;
    }
    @frames.List
}

# grpc-message 的百分号编码：保留 0x20～0x7E，其余字节按 UTF-8 编码后写成 %XX。
my sub grpc-percent-encode(Str:D $s --> Str) {
    my Str $out = '';
    for $s.encode('utf-8').list -> Int $b {
        if $b >= 0x20 && $b <= 0x7E && $b != 0x25 {
            $out ~= chr($b);
        }
        else {
            $out ~= sprintf('%%%02X', $b);
        }
    }
    $out
}

# 生成 trailer 帧：负载为 HTTP/2 trailer 文本（grpc-status / grpc-message）。
sub grpc-trailer-frame(Int $status, Str $message = '' --> Blob) is export {
    my Str $text = "grpc-status: $status\r\n";
    $text ~= 'grpc-message: ' ~ grpc-percent-encode($message) ~ "\r\n" if $message.chars;
    grpc-frame($text.encode('utf-8'), :flag(0x80))
}

# 服务端支持的 grpc-encoding；响应始终声明，供客户端判断能否压缩请求。
my constant GRPC-ACCEPT-ENCODING = 'identity,gzip';

# 解析 grpc-timeout：1~8 位整数 + 单位（H/M/S/m/u/n），返回秒数；格式非法返回 Nil。
sub grpc-timeout-seconds(Str:D $v) is export {
    return Nil unless $v ~~ /^ (\d ** 1..8) (<[HMSmun]>) $/;
    my $n = +$0;
    given ~$1 {
        when 'H' { $n * 3600 }
        when 'M' { $n * 60 }
        when 'S' { $n }
        when 'm' { $n / 1_000 }
        when 'u' { $n / 1_000_000 }
        when 'n' { $n / 1_000_000_000 }
    }
}

# 请求 grpc-encoding 是否可接受（空值等价 identity）。
my sub grpc-encoding-ok(Str $enc --> Bool) {
    !$enc.chars || $enc eq 'identity' || $enc eq 'gzip'
}

my sub payload-blob($v --> Blob) {
    given $v {
        when Blob { $_ }
        when Str  { $_.encode('utf-8') }
        default   { $_.Str.encode('utf-8') }
    }
}

# gRPC-Web 适配（一元 + 服务端流 + 缓冲式客户端流，protobuf 负载按原始字节透传）。
# 处理器签名：
#   一元 / 服务端流：-> Blob $request-message, $ctx { ... }
#   客户端流：      -> @messages, $ctx { ... }（请求体全部读完后的消息列表，可为空）
# 返回 Blob 视为一元响应；返回 Supply 视为服务端流（逐条消息输出）。
#
# 注意：标准 gRPC-Web 只定义一元与服务端流；浏览器 fetch 无法交错发送请求与接收响应，
# 因此这里的客户端流是“缓冲式”——服务端先读完整请求体，再把多条消息交给处理器，
# 返回一元或服务端流响应。真正逐条交错的双向流在 HTTP/1.1 下无法实现。
class GRPCWeb is export {
    has %!handlers;
    has %!client-stream;   # 标记以客户端流方式注册的方法
    has Str $!prefix = '';
    has Int $!max-message-size = 0;
    has Int $!gzip-min-size = 0;
    has MetricsRegistry $!metrics;
    has Str $!requests-metric = '';
    has Str $!duration-metric = '';
    has Str $!stream-metric = '';

    # :max-message-size 为 0 表示不限制（单位：字节）；
    # :gzip-min-size 为响应 gzip 压缩的最小消息字节数，0 表示不设阈值；
    # 传入 :metrics 后记录 gRPC-Web 指标。
    submethod TWEAK(Int :$max-message-size = 0, Int :$gzip-min-size = 0,
                    MetricsRegistry :$metrics, Str :$metrics-prefix = 'firefly') {
        $!max-message-size = $max-message-size;
        $!gzip-min-size = $gzip-min-size;
        $!metrics = $metrics;
        return without $metrics;
        $!requests-metric = "{$metrics-prefix}_grpc_requests_total";
        $!duration-metric = "{$metrics-prefix}_grpc_request_duration_seconds";
        $!stream-metric = "{$metrics-prefix}_grpc_stream_messages_total";
        $!metrics.counter($!requests-metric, help => 'gRPC-Web requests by method and status');
        $!metrics.histogram($!duration-metric, help => 'gRPC-Web request duration in seconds');
        $!metrics.counter($!stream-metric, help => 'gRPC-Web response messages in server streams');
    }

    # 注册方法；路径形如 'package.Service/Method'，首尾斜杠会被忽略。
    method add(Str:D $path, &handler --> Nil) {
        %!handlers{self!key($path)} = &handler;
    }

    # 注册缓冲式客户端流方法：请求体可携带 0..N 条消息，处理器签名 -> @messages, $ctx。
    method add-client-stream(Str:D $path, &handler --> Nil) {
        my Str $k = self!key($path);
        %!handlers{$k} = &handler;
        %!client-stream{$k} = True;
    }

    # 规范化方法路径，拒绝空路径
    method !key(Str:D $path --> Str) {
        my Str $key = $path.trim.subst(/^ '/'+/, '').subst(/ '/'+ $/, '');
        die "gRPC method path must not be empty" unless $key.chars;
        $key
    }

    # 挂载到 App。默认接管 POST /{*grpc-path}；传入 :prefix 可收窄到 /prefix 之下。
    method install($app, Str :$prefix = '' --> Nil) {
        my Str $p = $prefix.trim;
        $p = $p.chop while $p.chars > 1 && $p.ends-with('/');
        $p = '/' ~ $p if $p.chars && !$p.starts-with('/');
        $p = '' if $p eq '/';
        $!prefix = $p;

        my Str $tmpl = $p eq '' ?? '/{*grpc-path}' !! $p ~ '/{*grpc-path}';
        $app.add('POST', $tmpl, self.handler);
    }

    method handler(--> Callable) {
        -> $ctx { self!serve($ctx) }
    }

    method !serve($ctx --> Status) {
        my Instant $start = now;
        my Str $method-path = ($ctx.params<grpc-path> // '').Str;
        if !$method-path.chars {
            $method-path = $ctx.path;
            $method-path = $method-path.substr($!prefix.chars) if $!prefix.chars && $method-path.starts-with($!prefix);
            $method-path = $method-path.subst(/^ '/'+/, '').subst(/ '/'+ $/, '');
        }

        # 仅接受 grpc-web 系列的二进制或 base64 文本模式
        my Str $ct = $ctx.request-header('content-type').trim;
        my Str $bare = $ct.split(';', 2)[0].trim.lc;
        my Bool $text;
        if $bare eq 'application/grpc-web-text' || $bare.starts-with('application/grpc-web-text+') {
            $text = True;
        }
        elsif $bare eq 'application/grpc-web' || $bare.starts-with('application/grpc-web+') {
            $text = False;
        }
        else {
            $ctx.text('Unsupported Media Type: expected application/grpc-web+proto or application/grpc-web-text+proto',
                      :status(415));
            return Stop;
        }

        # deadline 传播：解析 grpc-timeout，写入 ctx.attrs 供处理器读取；已过期直接返回 4。
        my Str $timeout-hdr = $ctx.request-header('grpc-timeout').trim;
        my Instant $deadline;
        if $timeout-hdr.chars {
            my $secs = grpc-timeout-seconds($timeout-hdr);
            return self!error-response($ctx, 13, "invalid grpc-timeout header: $timeout-hdr",
                                       $text, $method-path, $start)
                without $secs;
            $ctx.attrs<grpc-timeout> = $secs;
            $deadline = now + $secs;
            $ctx.attrs<grpc-deadline> = $deadline;
            if now >= $deadline {
                return self!error-response($ctx, 4, 'deadline exceeded', $text, $method-path, $start);
            }
        }

        my $raw = $ctx.request-body // Buf.new;
        $raw = $raw.encode('utf-8') if $raw ~~ Str;

        if $text {
            my Str $b64 = $raw.decode('utf-8').subst(/\s+/, '', :g);
            unless $b64 ~~ /^ <[A..Z a..z 0..9 + / =]>* $/ {
                return self!error-response($ctx, 13, 'invalid base64 request body', $text, $method-path, $start);
            }
            if $b64.chars {
                my $decoded;
                my $err;
                try {
                    $decoded = decode-base64($b64, :bin);
                    CATCH { default { $err = $_ } }
                }
                return self!error-response($ctx, 13, 'invalid base64 request body', $text, $method-path, $start)
                    with $err;
                $raw = $decoded;
            }
            else {
                $raw = Buf.new;
            }
        }

        my @frames;
        my $frames-err;
        try {
            @frames = grpc-parse-frames($raw);
            CATCH { default { $frames-err = $_ } }
        }
        return self!error-response($ctx, 13, 'malformed request frame: ' ~ $frames-err.message, $text,
                                   $method-path, $start)
            with $frames-err;

        return self!error-response($ctx, 13, 'unexpected trailer frame in request', $text, $method-path, $start)
            if @frames.first({ (($_<flag> +& 0x80) != 0) });

        # 消息压缩：按请求 grpc-encoding 解压置了 0x01 标志的数据帧。
        my Str $encoding = $ctx.request-header('grpc-encoding').trim.lc;
        unless grpc-encoding-ok($encoding) {
            return self!error-response($ctx, 12, "unsupported grpc-encoding: $encoding",
                                       $text, $method-path, $start);
        }
        my Bool $has-compressed = so @frames.first({ (($_<flag> +& 0x01) != 0) });
        if $has-compressed {
            if $encoding ne 'gzip' {
                return self!error-response($ctx, 12, 'compressed message without grpc-encoding: gzip',
                                           $text, $method-path, $start);
            }
            my @decoded;
            my $dec-err;
            try {
                @decoded = @frames.map({
                    (($_<flag> +& 0x01) != 0)
                        ?? %( flag => ($_<flag> +& 0x80), data => gzip-decompress($_<data>) )
                        !! $_
                }).List;
                CATCH { default { $dec-err = $_ } }
            }
            return self!error-response($ctx, 13, 'gzip decompress failed: ' ~ $dec-err.message,
                                       $text, $method-path, $start)
                with $dec-err;
            @frames = @decoded;
        }

        my @data = @frames.grep({ (($_<flag> +& 0x80) == 0) }).List;

        my $h = %!handlers{$method-path};
        return self!error-response($ctx, 12, "method not found: $method-path", $text, $method-path, $start)
            unless $h.defined;
        my Bool $client-stream = %!client-stream{$method-path} // False;

        # 一元要求恰好一条消息；缓冲式客户端流允许 0..N 条（请求体读完后一次性交给处理器）。
        unless $client-stream {
            unless @data.elems == 1 {
                return self!error-response(
                    $ctx, 13, "unary request expects exactly one message, got {@data.elems}", $text,
                    $method-path, $start);
            }
        }

        if $!max-message-size > 0 {
            for @data -> $f {
                if $f<data>.bytes > $!max-message-size {
                    return self!error-response(
                        $ctx, 8,
                        "request message of {$f<data>.bytes} bytes exceeds max-message-size {$!max-message-size}",
                        $text, $method-path, $start);
                }
            }
        }

        my @messages = @data.map({ $_<data> }).List;

        my $result;
        my $call-err;
        try {
            $result = $client-stream ?? $h(@messages, $ctx) !! $h(@messages[0], $ctx);
            CATCH { default { $call-err = $_ } }
        }
        if $call-err.defined {
            return self!error-response($ctx, $call-err.status, $call-err.message, $text, $method-path, $start)
                if $call-err ~~ GRPCError;
            return self!error-response($ctx, 13, $call-err.message // 'handler failed', $text,
                                       $method-path, $start);
        }

        # 处理器同步执行期间可能已越过截止时刻。
        if $deadline.defined && now > $deadline {
            return self!error-response($ctx, 4, 'deadline exceeded', $text, $method-path, $start);
        }

        # 响应压缩协商：客户端声明接受 gzip 时压缩数据帧。
        my Bool $gzip = accepts-gzip($ctx.request-header('grpc-accept-encoding'));

        given $result {
            when Supply { return self!stream-response($ctx, $_, $text, $gzip, $deadline, $method-path, $start) }
            when Blob   { return self!unary-response($ctx, $_, $text, $gzip, $method-path, $start) }
            when Str    { return self!unary-response($ctx, $_.encode('utf-8'), $text, $gzip, $method-path, $start) }
        }

        self!error-response($ctx, 13,
            'handler returned an unsupported value (expected Blob or Supply)', $text, $method-path, $start);
    }

    method !unary-response($ctx, Blob $payload, Bool $text, Bool $gzip, Str $method,
                           Instant $start --> Status) {
        my Bool $use-gzip = $gzip && $payload.bytes >= $!gzip-min-size;
        my Blob $wire = $use-gzip ?? gzip-compress($payload) !! $payload;
        my Buf $body = Buf.new;
        $body.append: grpc-frame($wire, :flag($use-gzip ?? 0x01 !! 0));
        $body.append: grpc-trailer-frame(0);
        my $st = self!write-body($ctx, $body, $text, :encoding($use-gzip ?? 'gzip' !! ''));
        self!record($method, 0, $start);
        $st
    }

    method !stream-response($ctx, Supply $events, Bool $text, Bool $gzip, Instant $deadline, Str $method,
                            Instant $start --> Status) {
        $ctx.status = 200;
        $ctx.content-type = $text ?? 'application/grpc-web-text+proto' !! 'application/grpc-web+proto';
        $ctx.header('grpc-accept-encoding', GRPC-ACCEPT-ENCODING);
        $ctx.header('grpc-encoding', 'gzip') if $gzip;

        my $frames = Supplier.new;
        my $end = Supplier.new;
        my Int $err-code = 0;
        my Str $err-message = '';
        my Int $sent = 0;
        my Bool $stopped = False;
        my $upstream;

        my &wrap = -> Blob $b {
            $text ?? encode-base64($b, :str).encode('utf-8') !! $b
        };

        # 先订阅内部两个 Supply，再 tap 处理器返回的流，避免冷 Supply 在订阅前同步发射而丢帧。
        my $body = supply {
            whenever $frames.Supply -> $b { emit $b }
            whenever $end.Supply -> $ignored {
                emit wrap(grpc-trailer-frame($err-code, $err-message));
                self!record($method, $err-code, $start);
                self!record-stream-messages($method, $sent);
                done;
            }
            $upstream = $events.tap(
                -> $m {
                    unless $stopped {
                        # 到点截断：不再输出新消息，以 DEADLINE_EXCEEDED 收尾。
                        if $deadline.defined && now > $deadline {
                            $stopped = True;
                            $err-code = 4;
                            $err-message = 'deadline exceeded';
                            $end.emit(True);
                        }
                        else {
                            my Blob $b = payload-blob($m);
                            if $!max-message-size > 0 && $b.bytes > $!max-message-size {
                                $err-code = 8;
                                $err-message = "response message of {$b.bytes} bytes exceeds max-message-size {$!max-message-size}";
                                $stopped = True;
                                $end.emit(True);
                            }
                            else {
                                $sent++;
                                my Bool $use-gzip = $gzip && $b.bytes >= $!gzip-min-size;
                                my Blob $wire = $use-gzip ?? gzip-compress($b) !! $b;
                                $frames.emit(wrap(grpc-frame($wire, :flag($use-gzip ?? 0x01 !! 0))));
                            }
                        }
                    }
                },
                done => {
                    unless $stopped {
                        $stopped = True;
                        $end.emit(True);
                    }
                },
                quit => -> $e {
                    $stopped = True;
                    if $e ~~ GRPCError {
                        $err-code = $e.status;
                        $err-message = $e.message;
                    }
                    else {
                        $err-code = 13;
                        $err-message = $e.message // 'stream error';
                    }
                    $end.emit(True);
                },
            );
            # 同步 Supply 在 tap 期间就可能触发超限/超时，此时 Tap 刚返回，需要手动关闭上游。
            $upstream.close if $stopped && $upstream.defined;

            # 上游长时间不发射时，也要在截止时刻结束流。
            if $deadline.defined {
                whenever Promise.in(max(0, $deadline - now)) -> $ignored {
                    unless $stopped {
                        $stopped = True;
                        $err-code = 4;
                        $err-message = 'deadline exceeded';
                        $upstream.close if $upstream.defined;
                        $end.emit(True);
                    }
                }
            }
        };

        # 客户端断开时关闭上游订阅，避免处理器流继续空转。
        $ctx.body = $body.on-close({
            $upstream.close if $upstream.defined;
        });
        Continue
    }

    method !write-body($ctx, Blob $body, Bool $text, Str :$encoding = '' --> Status) {
        $ctx.status = 200;
        $ctx.content-type = $text ?? 'application/grpc-web-text+proto' !! 'application/grpc-web+proto';
        $ctx.header('grpc-accept-encoding', GRPC-ACCEPT-ENCODING);
        $ctx.header('grpc-encoding', $encoding) if $encoding.chars;
        $ctx.body = $text ?? encode-base64($body, :str) !! $body;
        Continue
    }

    method !error-response($ctx, Int:D $code, Str $message, Bool $text, Str $method, Instant $start --> Status) {
        $ctx.header('grpc-status', $code.Str);
        $ctx.header('grpc-message', grpc-percent-encode($message)) if $message.chars;
        my $st = self!write-body($ctx, grpc-trailer-frame($code, $message), $text);
        self!record($method, $code, $start);
        $st
    }

    # 记录 gRPC-Web 请求指标；未传 :metrics 时为空操作。
    method !record(Str $method, Int $status, Instant $start --> Nil) {
        return without $!metrics;
        $!metrics.inc($!requests-metric, method => $method, status => $status.Str);
        $!metrics.observe($!duration-metric, now - $start, method => $method);
    }

    method !record-stream-messages(Str $method, Int $count --> Nil) {
        return unless $!metrics.defined && $count > 0;
        $!metrics.inc($!stream-metric, method => $method, :by($count));
    }
}
