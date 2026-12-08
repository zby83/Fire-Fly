unit module FireFly::Middleware::CORS;

use FireFly::Status;

# CORS 中间件（Setup 阶段）。
# 用法：
#   $app.intercept('Setup', cors(origins => ['https://example.com'], credentials => True));
#   $app.intercept('Setup', cors);                     # 允许任意来源
# 预检请求（OPTIONS + Access-Control-Request-Method）直接返回 204 并终止后续处理。
sub cors(
    :@origins = ('*',),
    :@methods = <GET HEAD POST PUT PATCH DELETE OPTIONS>,
    :@headers = ('*',),
    :$credentials = False,
    Int :$max-age = 86400,
    :$expose-headers,
    --> Callable
) is export {
    my @allow-origins = @origins.map(*.Str);
    my Bool $any = so @allow-origins.first({ $_ eq '*' });
    my Str $methods-list = @methods.join(', ');
    my Bool $headers-any = so @headers.map(*.Str).first({ $_ eq '*' });
    my Str $headers-list = @headers.join(', ');
    my @expose = $expose-headers.defined ?? $expose-headers.list !! ();

    sub ($ctx, &next) {
        my Str $origin = $ctx.request-header('origin');
        return &next($ctx) unless $origin.chars;

        my Bool $allowed = $any || so @allow-origins.first({ $_ eq $origin });
        # 带凭证时不能回 '*'，必须回显具体 Origin
        my Bool $echo = $credentials || !$any;
        my Str $allow-origin = $echo ?? $origin !! '*';

        my Bool $preflight =
            $ctx.method eq 'OPTIONS'
            && $ctx.request-header('access-control-request-method').chars > 0;

        if !$allowed {
            return &next($ctx) unless $preflight;
            $ctx.text('CORS origin denied', :status(403));
            return Stop;
        }

        if $preflight {
            $ctx.status = 204;
            $ctx.header('access-control-allow-origin', $allow-origin);
            $ctx.header('access-control-allow-methods', $methods-list);
            my Str $requested = $ctx.request-header('access-control-request-headers');
            $ctx.header(
                'access-control-allow-headers',
                $headers-any ?? ($requested.chars ?? $requested !! '*') !! $headers-list,
            );
            $ctx.header('access-control-max-age', $max-age.Str);
            $ctx.header('access-control-allow-credentials', 'true') if $credentials;
            $ctx.append-header('vary', 'Origin') if $echo;
            return Stop;
        }

        $ctx.header('access-control-allow-origin', $allow-origin);
        $ctx.header('access-control-allow-credentials', 'true') if $credentials;
        $ctx.header('access-control-expose-headers', @expose.join(', ')) if @expose;
        $ctx.append-header('vary', 'Origin') if $echo;

        &next($ctx)
    }
}
