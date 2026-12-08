unit module FireFly::Adapter::Cro;

use Cro::HTTP::Request;
use Cro::HTTP::Response;
use Cro::Transform;
use FireFly::Context;

# 是否为 WebSocket 等协议升级请求；这类请求的 body-byte-stream 是原始 TCP 流，
# 不能按普通请求体读取，否则会一直等待客户端数据。
sub is-upgrade-request(Cro::HTTP::Request $req --> Bool) is export {
    return False unless $req.has-header('upgrade');
    so (($req.header('connection') // '').lc ~~ /'upgrade'/);
}

# Cro::HTTP::Request -> 框架 Context
sub request-to-context(Cro::HTTP::Request $req, :$body --> Context) is export {
    my Str $target = $req.target;
    Context.new(
        request         => $req,
        request-body    => $body,
        method          => $req.method.uc,
        path            => $target.split('?')[0],
        original-target => $target,
        original-head   => ($req.method.uc eq 'HEAD'),
    )
}

# Context -> Cro::HTTP::Response
# :$strip-body 用于 HEAD：按规范不发送 body
sub context-to-response(Context $ctx, Bool :$strip-body = False --> Cro::HTTP::Response) is export {
    my %args = status => $ctx.status;
    %args<request> = $ctx.request if $ctx.request.defined;
    my $res = Cro::HTTP::Response.new(|%args);
    my %h = $ctx.headers;

    my $ct = (%h<content-type>:exists) ?? %h<content-type> !! $ctx.content-type;
    %h<content-type>:delete;

    my $status = $ctx.status;
    my $bodyless = $status == 204 || $status == 304;

    # 101 Switching Protocols 不带 body，也不应附加 content-type
    if !$bodyless && $status != 101 && $ct.defined && $ct ne '' {
        $res.append-header('content-type', $ct);
    }
    for %h.keys.sort -> $k {
        $res.append-header($k, %h{$k});
    }
    # Set-Cookie 允许多条，逐条追加，不能走合并逻辑
    for $ctx.set-cookies -> $c {
        $res.append-header('set-cookie', $c);
    }

    if !$strip-body && !$bodyless && $ctx.body.defined {
        given $ctx.body {
            # Supply 视为原始字节流（WebSocket 升级后的双向流）
            when Supply {
                $res.set-body-byte-stream: $_.map(-> $d { $d ~~ Blob ?? $d !! $d.encode('utf-8') });
            }
            default {
                $res.set-body($ctx.body);
            }
        }
    }

    $res
}

# 把 App.handle 包装成 Cro::HTTP::Server 可接受的 Transform
class CroApplication does Cro::Transform is export {
    has $.app is required;
    # 请求体上限（字节）与读取超时（秒）
    has Int $.max-body-size = 1048576;
    has Numeric $.body-timeout = 30;
    # 整体请求超时（秒），默认 0 关闭；只覆盖到响应对象产出为止，不含流式 body 的持续时间。
    # 开启后每个请求会占用一个工作线程与一个定时器，高吞吐场景可按需关闭。
    has Numeric $.request-timeout = 0;

    method consumes(--> Cro::HTTP::Request) { Cro::HTTP::Request }
    method produces(--> Cro::HTTP::Response) { Cro::HTTP::Response }

    method transformer(Supply $pipeline --> Supply) {
        supply {
            whenever $pipeline -> $request {
                # 必须在独立任务中处理：请求体往往在后续 TCP 包才到达，
                # 若在 supply 的 when ever 回调里同步 await，会阻塞上游解析器，
                # 导致请求体永远读不到（等满 body-timeout）。
                whenever start { self!process($request) } -> $res {
                    emit $res;
                    # 错误响应要求关闭连接时结束响应流，由 Cro 关闭底层 socket
                    done if ($res.header('connection') // '').lc.trim eq 'close';
                }
            }
        }
    }

    method !process($request --> Cro::HTTP::Response) {
        my $cl = $request.header('content-length');
        my $too-large = $cl.defined && $cl.trim ~~ /^\d+$/ && $cl.Int > $!max-body-size;

        if $too-large {
            return self!error-response($request, 413, 'Payload Too Large');
        }
        elsif is-upgrade-request($request) || !$request.has-body {
            # 升级请求没有 HTTP body；无 body 请求直接交给应用
            return self!run-app($request, Buf.new);
        }

        my %r = self!read-body($request);
        return self!run-app($request, %r<body>) if %r<status> eq 'ok';
        return self!error-response($request, 413, 'Payload Too Large') if %r<status> eq 'large';
        return self!error-response($request, 408, 'Request Timeout');
        CATCH { default { return self!error-response($request, 500, 'Internal Server Error') } }
    }

    # 执行应用并施加整体超时。
    # 同步管道无法被抢占，只能放到工作线程执行；超时后先返回 503 并关闭连接，
    # 迟到的响应对象直接丢弃（处理器可能仍在后台继续执行）。
    method !run-app($request, $body --> Cro::HTTP::Response) {
        return $!app.handle($request, :$body) unless $!request-timeout > 0;

        my $work = start {
            my %r;
            try {
                %r<response> = $!app.handle($request, :$body);
                CATCH { default { %r<error> = $_ } }
            }
            %r
        };

        await Promise.anyof($work, Promise.in($!request-timeout));

        if $work.status ~~ Kept {
            my %r = $work.result;
            .throw with %r<error>;
            return %r<response>;
        }
        $work.cause.throw if $work.status ~~ Broken;

        self!error-response($request, 503, 'Service Unavailable');
    }

    # 分块读取请求体；超限或超时立即停止
    method !read-body($request --> Hash) {
        my $buf = Buf.new;
        my Bool $too-big = False;
        my Bool $finished = False;
        my $done = Promise.new;
        my $tap;

        $tap = $request.body-byte-stream.tap(
            -> $chunk {
                if $buf.bytes + $chunk.bytes > $!max-body-size {
                    $too-big = True;
                    $finished = True;
                    $done.keep;
                    $tap.close if $tap.defined;
                }
                else {
                    $buf.append($chunk);
                }
            },
            done => { unless $finished { $finished = True; $done.keep } },
            quit => { unless $finished { $finished = True; $done.keep } },
        );

        await Promise.anyof($done, Promise.in($!body-timeout));

        unless $finished {
            $tap.close if $tap.defined;
            return %(status => 'timeout');
        }
        $too-big ?? %(status => 'large') !! %(status => 'ok', body => $buf);
    }

    method !error-response($request, Int $status, Str $msg --> Cro::HTTP::Response) {
        my $res = Cro::HTTP::Response.new(:$status, :$request);
        $res.append-header('content-type', 'text/plain; charset=utf-8');
        $res.append-header('connection', 'close');
        $res.set-body($msg);
        $res
    }
}
