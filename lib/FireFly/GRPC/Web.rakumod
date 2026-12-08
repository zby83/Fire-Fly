unit module FireFly::GRPC::Web;

use Base64;
use FireFly::Status;
use FireFly::Context;

# 帧解析失败（请求体截断、长度非法等）
class X::FireFly::GRPC is Exception is export {
    has Str $.reason = 'invalid frame';
    method message(--> Str) { "Invalid gRPC-Web frame: {$.reason}" }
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

my sub payload-blob($v --> Blob) {
    given $v {
        when Blob { $_ }
        when Str  { $_.encode('utf-8') }
        default   { $_.Str.encode('utf-8') }
    }
}

# gRPC-Web 适配（一元 + 服务端流，protobuf 负载按原始字节透传）。
# 处理器签名：-> Blob $request-message, $ctx { ... }
# 返回 Blob 视为一元响应；返回 Supply 视为服务端流（逐条消息输出）。
class GRPCWeb is export {
    has %!handlers;
    has Str $!prefix = '';

    # 注册方法；路径形如 'package.Service/Method'，首尾斜杠会被忽略。
    method add(Str:D $path, &handler --> Nil) {
        my Str $key = $path.trim.subst(/^ '/'+/, '').subst(/ '/'+ $/, '');
        die "gRPC method path must not be empty" unless $key.chars;
        %!handlers{$key} = &handler;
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

        my $raw = $ctx.request-body // Buf.new;
        $raw = $raw.encode('utf-8') if $raw ~~ Str;

        if $text {
            my Str $b64 = $raw.decode('utf-8').subst(/\s+/, '', :g);
            unless $b64 ~~ /^ <[A..Z a..z 0..9 + / =]>* $/ {
                return self!error-response($ctx, 13, 'invalid base64 request body', $text);
            }
            if $b64.chars {
                my $decoded;
                my $err;
                try {
                    $decoded = decode-base64($b64, :bin);
                    CATCH { default { $err = $_ } }
                }
                return self!error-response($ctx, 13, 'invalid base64 request body', $text) with $err;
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
        return self!error-response($ctx, 13, 'malformed request frame: ' ~ $frames-err.message, $text)
            with $frames-err;

        return self!error-response($ctx, 13, 'unexpected trailer frame in request', $text)
            if @frames.first({ (($_<flag> +& 0x80) != 0) });
        return self!error-response($ctx, 12, 'compressed messages are not supported', $text)
            if @frames.first({ (($_<flag> +& 0x01) != 0) });

        my @data = @frames.grep({ (($_<flag> +& 0x80) == 0) }).List;
        unless @data.elems == 1 {
            return self!error-response(
                $ctx, 13, "unary request expects exactly one message, got {@data.elems}", $text);
        }

        my $h = %!handlers{$method-path};
        return self!error-response($ctx, 12, "method not found: $method-path", $text) unless $h.defined;

        my $result;
        my $call-err;
        try {
            $result = $h(@data[0]<data>, $ctx);
            CATCH { default { $call-err = $_ } }
        }
        return self!error-response($ctx, 13, $call-err.message // 'handler failed', $text) with $call-err;

        given $result {
            when Supply { return self!stream-response($ctx, $_, $text) }
            when Blob   { return self!unary-response($ctx, $_, $text) }
            when Str    { return self!unary-response($ctx, $_.encode('utf-8'), $text) }
        }

        self!error-response($ctx, 13,
            'handler returned an unsupported value (expected Blob or Supply)', $text);
    }

    method !unary-response($ctx, Blob $payload, Bool $text --> Status) {
        my Buf $body = Buf.new;
        $body.append: grpc-frame($payload);
        $body.append: grpc-trailer-frame(0);
        self!write-body($ctx, $body, $text)
    }

    method !stream-response($ctx, Supply $events, Bool $text --> Status) {
        $ctx.status = 200;
        $ctx.content-type = $text ?? 'application/grpc-web-text+proto' !! 'application/grpc-web+proto';
        $ctx.header('grpc-accept-encoding', 'identity');

        my $frames = Supplier.new;
        my $end = Supplier.new;
        my Int $err-code = 0;
        my Str $err-message = '';
        my $upstream;

        my &wrap = -> Blob $b {
            $text ?? encode-base64($b, :str).encode('utf-8') !! $b
        };

        # 先订阅内部两个 Supply，再 tap 处理器返回的流，避免冷 Supply 在订阅前同步发射而丢帧。
        my $body = supply {
            whenever $frames.Supply -> $b { emit $b }
            whenever $end.Supply -> $ignored {
                emit wrap(grpc-trailer-frame($err-code, $err-message));
                done;
            }
            $upstream = $events.tap(
                -> $m {
                    $frames.emit(wrap(grpc-frame(payload-blob($m))));
                },
                done => { $end.emit(True) },
                quit => -> $e {
                    $err-code = 13;
                    $err-message = $e.message // 'stream error';
                    $end.emit(True);
                },
            );
        };

        # 客户端断开时关闭上游订阅，避免处理器流继续空转。
        $ctx.body = $body.on-close({
            $upstream.close if $upstream.defined;
        });
        Continue
    }

    method !write-body($ctx, Blob $body, Bool $text --> Status) {
        $ctx.status = 200;
        $ctx.content-type = $text ?? 'application/grpc-web-text+proto' !! 'application/grpc-web+proto';
        $ctx.header('grpc-accept-encoding', 'identity');
        $ctx.body = $text ?? encode-base64($body, :str) !! $body;
        Continue
    }

    method !error-response($ctx, Int:D $code, Str $message, Bool $text --> Status) {
        $ctx.header('grpc-status', $code.Str);
        $ctx.header('grpc-message', grpc-percent-encode($message)) if $message.chars;
        self!write-body($ctx, grpc-trailer-frame($code, $message), $text)
    }
}
