unit module FireFly::WebSocket;

use Cro;
use Cro::HTTP::Request;
use Cro::TCP;
use Cro::WebSocket::FrameParser;
use Cro::WebSocket::FrameSerializer;
use Cro::WebSocket::Handler;
use Cro::WebSocket::Message;
use Cro::WebSocket::MessageParser;
use Cro::WebSocket::MessageSerializer;
use FireFly::Context;
use FireFly::Status;
use FireFly::Metrics;
use FireFly::Shutdown;
use Base64;
use Digest::SHA1::Native;

my constant WS-MAGIC = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

# 按 RFC 6455 计算 Sec-WebSocket-Accept
sub ws-accept-key(Str:D $key --> Str) is export {
    encode-base64(sha1($key ~ WS-MAGIC), :str)
}

# 返回 0 表示握手合法；400 / 426 为应返回的状态码
sub handshake-status(Cro::HTTP::Request $req --> Int) {
    return 400 unless $req.method eq 'GET';
    return 400 unless ($req.http-version // '') eq '1.1';
    return 400 unless $req.has-header('host');
    return 400 unless (($req.header('connection') // '').lc ~~ /'upgrade'/);

    my $key = $req.header('sec-websocket-key') // '';
    return 400 unless decode-base64($key, :bin).elems == 16;

    return 426 unless ($req.header('sec-websocket-version') // '') eq '13';
    0
}

# Origin 校验：白名单为空时不校验；请求未携带 Origin（非浏览器客户端）时放行；
# 携带时与白名单做不区分大小写的精确匹配。浏览器总会发送 Origin，可防跨站劫持。
sub origin-allowed(Cro::HTTP::Request $req, @whitelist --> Bool) is export {
    return True unless @whitelist.elems;
    my $origin = $req.header('origin') // '';
    return True unless $origin.trim.chars;
    so @whitelist.first({ .trim.lc eq $origin.trim.lc });
}

# 一个 WebSocket 会话：messages 是解码后的入站消息（文本 Str / 二进制 Blob），
# send / ping / close 用于出站。出站 Channel 带缓冲，写满时 send 会阻塞形成背压。
class WebSocketSession is export {
    has Supply $.messages;
    has Numeric $.heartbeat = 0;
    has Bool $.closed = False;
    # 可选指标注册表：记录出站消息数
    has MetricsRegistry $.metrics;

    has Channel $!out;
    has Supply $!outgoing;
    has Bool $!finished = False;
    has Promise $!close-promise .= new;

    submethod BUILD(:$!messages, Numeric :$heartbeat = 0, Int :$send-buffer = 32,
                    Promise :$on-close, MetricsRegistry :$metrics) {
        $!heartbeat = $heartbeat;
        $!metrics = $metrics;
        $!out = Channel.new(capacity => $send-buffer);
        $!outgoing = $!out.Supply;
        start { self!watch-close($on-close) }
        start { self!heartbeat-loop } if $!heartbeat > 0;
    }

    # 供出站管线使用的 Supply（Cro::WebSocket::Message 集合）
    method outgoing(--> Supply) { $!outgoing }

    # 会话结束（对端关闭或本地关闭）后 kept
    method closed-promise(--> Promise) { $!close-promise }

    multi method send(Str:D $text --> Nil) {
        self!count-message;
        self!emit(Cro::WebSocket::Message.new($text));
    }

    multi method send(Blob:D $data --> Nil) {
        self!count-message;
        self!emit(Cro::WebSocket::Message.new($data));
    }

    method !count-message(--> Nil) {
        $!metrics.inc('firefly_ws_messages_total', direction => 'out') with $!metrics;
    }

    # 主动发送一个 Ping 控制帧；对端应回 Pong
    method ping(--> Nil) {
        self!emit(self!ping-message);
    }

    # 主动关闭；code 默认 1000（正常关闭）
    method close(Int $code = 1000, Str :$reason = '' --> Nil) {
        return if $!finished;
        $!finished = True;
        self!emit-raw(Cro::WebSocket::Message.new(
            opcode => Cro::WebSocket::Message::Close,
            fragmented => False,
            body-byte-stream => supply { emit self!close-payload($code, $reason); done },
        ));
        try $!out.close;
        try $!close-promise.keep;
    }

    method !emit(Cro::WebSocket::Message $m --> Nil) {
        return if $!finished;
        self!emit-raw($m);
    }

    method !emit-raw(Cro::WebSocket::Message $m --> Nil) {
        try { $!out.send($m) }
        CATCH { default { self!mark-closed } }
    }

    method !watch-close($on-close) {
        await $on-close if $on-close.defined;
        self!mark-closed;
    }

    method !mark-closed(--> Nil) {
        return if $!finished;
        $!finished = True;
        $!closed = True;
        try $!close-promise.keep;
        try $!out.close;
    }

    method !heartbeat-loop(--> Nil) {
        loop {
            sleep $!heartbeat;
            last if $!finished;
            try {
                $!out.send(self!ping-message);
                CATCH { default { last } }
            }
        }
    }

    method !ping-message(--> Cro::WebSocket::Message) {
        Cro::WebSocket::Message.new(
            opcode => Cro::WebSocket::Message::Ping,
            fragmented => False,
            body-byte-stream => supply { emit Blob.new; done },
        )
    }

    method !close-payload(Int $code, Str $reason --> Blob) {
        my $b = Buf.new(($code +> 8) +& 0xFF, $code +& 0xFF);
        $b.append($reason.encode('utf-8')) if $reason.chars;
        $b
    }
}

# 在路由处理器中把当前请求升级为 WebSocket。
#   web-socket($ctx, -> $session { $session.messages.tap: -> $m { ... } });
# 返回 FireFly::Status，可直接作为处理器返回值。
#   :@origin-whitelist   非空时校验 Origin，不匹配返回 403（未携带 Origin 的客户端放行）
#   :$max-message-size   单个入站消息字节上限，0 表示不限制；超限以 1009 关闭连接
#   :$metrics            可选 MetricsRegistry，记录连接数 / 出入站消息数 / 拒绝数
sub web-socket(Context $ctx, &handler, Numeric :$heartbeat = 0,
               Int :$send-buffer = 32, :@origin-whitelist,
               Int :$max-message-size = 0,
               MetricsRegistry :$metrics --> Status) is export {
    my $req = $ctx.request;
    die 'web-socket requires a Cro::HTTP::Request' without $req;

    if $metrics.defined {
        $metrics.gauge('firefly_ws_connections', help => 'Active WebSocket connections');
        $metrics.counter('firefly_ws_messages_total', help => 'WebSocket messages by direction');
        $metrics.counter('firefly_ws_rejected_total', help => 'Rejected WebSocket handshakes by reason');
    }

    given handshake-status($req) {
        when 400 {
            $metrics.inc('firefly_ws_rejected_total', reason => 'handshake') with $metrics;
            $ctx.text('Bad Request', :status(400));
            return Stop;
        }
        when 426 {
            $metrics.inc('firefly_ws_rejected_total', reason => 'version') with $metrics;
            $ctx.header('sec-websocket-version', '13');
            $ctx.text('Upgrade Required', :status(426));
            return Stop;
        }
    }

    unless origin-allowed($req, @origin-whitelist) {
        $metrics.inc('firefly_ws_rejected_total', reason => 'origin') with $metrics;
        $ctx.text('Forbidden', :status(403));
        return Stop;
    }

    my $key = $req.header('sec-websocket-key');
    $ctx.status = 101;
    $ctx.header('upgrade', 'websocket');
    $ctx.header('connection', 'Upgrade');
    $ctx.header('sec-websocket-accept', ws-accept-key($key));
    $ctx.content-type = '';

    my &block = -> $in, $on-close {
        my $session = WebSocketSession.new(
            messages => supply {
                # 上游解析失败（非法帧等）按协议错误关闭
                QUIT {
                    try $session.close(1002, reason => 'protocol error');
                }

                whenever $in -> Cro::WebSocket::Message $m {
                    my $blob = await $m.body-blob;
                    if $max-message-size > 0 && $blob.elems > $max-message-size {
                        try $session.close(1009, reason => 'message too big');
                        done;
                    }
                    $metrics.inc('firefly_ws_messages_total', direction => 'in') with $metrics;
                    emit $m.is-text ?? $blob.decode('utf-8') !! $blob;
                }
            },
            :$heartbeat,
            :$send-buffer,
            :$on-close,
            :$metrics,
        );

        # 停机时主动关闭本连接；会话结束后注销钩子并回落在途连接数
        my $hook = register-shutdown({ $session.close(1001, reason => 'server shutdown') });
        $metrics.inc('firefly_ws_connections') with $metrics;
        start {
            await $session.closed-promise;
            unregister-shutdown($hook);
            $metrics.dec('firefly_ws_connections') with $metrics;
        }

        try {
            &handler($session);
            CATCH {
                default { note "WebSocket handler failed: {.message}"; $session.close(1011) }
            }
        }

        $session.outgoing
    };

    my $pipeline = Cro.compose(
        Cro::WebSocket::FrameParser.new(:mask-required),
        Cro::WebSocket::MessageParser.new,
        Cro::WebSocket::Handler.new(&block),
        Cro::WebSocket::MessageSerializer.new,
        Cro::WebSocket::FrameSerializer.new(:!mask),
    );

    my $incoming = $req.body-byte-stream.map(-> $data { Cro::TCP::Message.new(:$data) });
    $ctx.body = $pipeline.transformer($incoming).map({ $_.data });

    Continue
}
