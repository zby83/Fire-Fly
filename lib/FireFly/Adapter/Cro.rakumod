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

    method consumes(--> Cro::HTTP::Request) { Cro::HTTP::Request }
    method produces(--> Cro::HTTP::Response) { Cro::HTTP::Response }

    method transformer(Supply $pipeline --> Supply) {
        supply {
            whenever $pipeline -> $request {
                my $cl = $request.header('content-length');
                my $too-large = $cl.defined && $cl.trim ~~ /^\d+$/ && $cl.Int > $!max-body-size;

                if $too-large {
                    emit self!error-response($request, 413, 'Payload Too Large');
                }
                elsif is-upgrade-request($request) {
                    # 升级请求没有 HTTP body；原样交给应用完成握手
                    emit $!app.handle($request, :body(Buf.new));
                }
                elsif !$request.has-body {
                    emit $!app.handle($request, :body(Buf.new));
                }
                else {
                    my %r = self!read-body($request);
                    given %r<status> {
                        when 'ok'    { emit $!app.handle($request, :body(%r<body>)) }
                        when 'large' { emit self!error-response($request, 413, 'Payload Too Large') }
                        default      { emit self!error-response($request, 408, 'Request Timeout') }
                    }
                }
            }
        }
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
