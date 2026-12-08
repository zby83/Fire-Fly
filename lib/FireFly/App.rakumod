unit module FireFly::App;

use JSON::Fast;
use Cro::HTTP::Request;
use Cro::HTTP::Response;
use FireFly::Status;
use FireFly::Context;
use FireFly::Router;
use FireFly::Pipeline;
use FireFly::Adapter::Cro;

# 把 Router + 洋葱 Pipeline 组装成一个 Cro 请求处理器
class App is export {
    has Router $!router .= new;
    has Pipeline $!pipeline .= new;
    has Bool $!compiled = False;

    # 传输层保护：请求体上限（字节）、读取超时与整体请求超时（秒，0 关闭）
    has Int $.max-body-size is rw = 1048576;
    has Numeric $.body-timeout is rw = 30;
    has Numeric $.request-timeout is rw = 0;

    method add(Str:D $method, Str:D $tmpl, &handler --> Nil) {
        $!router.add($method, $tmpl, &handler);
    }

    method intercept(Str:D $phase, &fn, Int :$order = 0 --> Nil) {
        $!pipeline.intercept($phase, &fn, :$order);
    }

    method compile(--> Nil) {
        return if $!compiled;
        $!pipeline.compile(-> $ctx { self!dispatch($ctx) });
        $!compiled = True;
    }

    # 直接交给 Cro::HTTP::Server 作为 application
    method as-transform(--> Cro::Transform) {
        self.compile unless $!compiled;
        CroApplication.new(
            app             => self,
            max-body-size   => $!max-body-size,
            body-timeout    => $!body-timeout,
            request-timeout => $!request-timeout,
        )
    }

    method !dispatch(Context $ctx --> Status) {
        my $m = $ctx.method;

        if $m eq 'OPTIONS' {
            my @allow = $!router.allowed-methods($ctx.path);
            return $ctx.halt(:status(404), :msg('Not Found')) unless @allow;
            $ctx.status = 204;
            $ctx.header('allow', @allow.join(', '));
            return Continue;
        }

        my $rm = $!router.match($m, $ctx.path);
        if $rm.matched {
            $ctx.set-params($rm.params);
            my &h = $rm.handler;
            my $st = &h($ctx);
            return ($st.defined ?? $st !! Continue);
        }

        if $rm.method-not-allowed {
            $ctx.status = 405;
            $ctx.header('allow', $rm.allow.join(', '));
            $ctx.content-type = 'text/plain; charset=utf-8';
            $ctx.body = 'Method Not Allowed';
            return Stop;
        }

        $ctx.halt(:status(404), :msg('Not Found'))
    }

    method handle(Cro::HTTP::Request $request, :$body --> Cro::HTTP::Response) {
        self.compile unless $!compiled;

        my $ctx = request-to-context($request, :$body);

        try {
            $!pipeline.run($ctx);

            CATCH {
                default {
                    $ctx.status = 500;
                    $ctx.content-type = 'application/problem+json; charset=utf-8';
                    $ctx.body = to-json(%(
                        type   => 'about:blank',
                        title  => 'Internal Server Error',
                        status => 500,
                        detail => $_.message,
                    ), :!pretty);
                }
            }
        }

        context-to-response($ctx, :strip-body($ctx.original-head));
    }
}
