unit module FireFly::App;

use JSON::Fast;
use Cro::HTTP::Request;
use Cro::HTTP::Response;
use FireFly::Status;
use FireFly::Context;
use FireFly::Router;
use FireFly::Pipeline;
use FireFly::Adapter::Cro;

# 前缀规范化：确保以 '/' 开头、去掉尾部 '/'；根前缀返回 ''
my sub normalize-prefix(Str:D $prefix --> Str) {
    my Str $t = $prefix.trim;
    return '' unless $t.chars;
    $t = '/' ~ $t unless $t.starts-with('/');
    $t = $t.chop while $t.chars > 1 && $t.ends-with('/');
    $t eq '/' ?? '' !! $t
}

my sub join-prefix(Str $prefix, Str $tmpl --> Str) {
    $tmpl eq '/' ?? ($prefix eq '' ?? '/' !! $prefix) !! $prefix ~ $tmpl
}

# 路由分组：回调内通过 $g.add 注册的路由统一加前缀，可嵌套；
# 分组只影响路径，不改变全局中间件。
class RouteGroup {
    has Router $!router;
    has Str $!prefix;

    submethod BUILD(:$!router, :$!prefix) { }

    method add(Str:D $method, Str:D $tmpl, &handler --> Nil) {
        $!router.add($method, join-prefix($!prefix, $tmpl), &handler);
    }

    method group(Str:D $prefix, &body --> Nil) {
        my Str $p = normalize-prefix($prefix);
        &body(RouteGroup.new(router => $!router, prefix => join-prefix($!prefix, $p)));
    }
}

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

    # 前缀分组：回调内注册的路由统一加上 prefix，可嵌套
    method group(Str:D $prefix, &body --> Nil) {
        &body(RouteGroup.new(router => $!router, prefix => normalize-prefix($prefix)));
    }

    # 挂载子应用：前缀下任意方法交给子应用（含其自身中间件与 404 处理）
    method mount(Str:D $prefix, App $sub --> Nil) {
        my Str $p = normalize-prefix($prefix);
        die 'mount prefix must not be empty' unless $p.chars;

        my &serve = -> $ctx {
            my Str $rest = $ctx.params<path>:exists ?? $ctx.params<path>.Str !! '';
            $sub!run-mounted($ctx, $rest);
        };
        # 精确前缀（/admin）与其余路径（/admin/...）各一条通配路由
        $!router.add('*', $p, &serve);
        $!router.add('*', $p ~ '/{*path}', &serve);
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
            if @allow {
                $ctx.status = 204;
                $ctx.header('allow', @allow.join(', '));
                return Continue;
            }
            # 该路径可能由挂载路由接管，交给 match 继续分发（子应用自行回答 OPTIONS）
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

    # 在子应用的路由表与中间件链上处理挂载请求：临时把 path 改写为去掉前缀后的路径
    method !run-mounted(Context $ctx, Str $rest --> Nil) {
        self.compile unless $!compiled;

        my Str $parent-path = $ctx.path;
        my %parent-params = $ctx.params;

        $ctx.path = $rest.chars ?? '/' ~ $rest !! '/';
        $ctx.set-params(%());
        LEAVE {
            $ctx.path = $parent-path;
            $ctx.set-params(%parent-params);
        }

        self!run-pipeline($ctx);
    }

    # 运行洋葱链，处理器异常统一转 500 problem+json
    method !run-pipeline(Context $ctx --> Nil) {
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
    }

    method handle(Cro::HTTP::Request $request, :$body --> Cro::HTTP::Response) {
        self.compile unless $!compiled;

        my $ctx = request-to-context($request, :$body);
        self!run-pipeline($ctx);

        context-to-response($ctx, :strip-body($ctx.original-head));
    }
}
