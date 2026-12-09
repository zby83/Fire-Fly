unit module FireFly::Middleware::CSRF;

use JSON::Fast;
use FireFly::Status;
use FireFly::Cookie;

# 路径是否命中豁免前缀（精确或前缀目录）
sub path-exempt(Str:D $path, @prefixes --> Bool) {
    so @prefixes.first({
        $path eq $_ || $path.starts-with($_.ends-with('/') ?? $_ !! $_ ~ '/')
    });
}

# CSRF 防护中间件（Setup 阶段），采用「签名双提交」：
# - 安全方法（GET/HEAD/OPTIONS/TRACE）放行，并在缺失或损坏时下发新的签名令牌 Cookie；
# - 非安全方法要求请求头或表单字段中的令牌与 Cookie 完全一致且签名有效，否则返回 403；
# - 令牌值放在 $ctx.attrs<csrf-token>，便于处理器写入表单或页面。
#
# 用法：
#   $app.intercept('Setup', csrf(secret => 'your-secret'));
#   $app.intercept('Setup', csrf(
#       secret     => 'your-secret',
#       except     => ['/webhooks', '/api/health'],
#       http-only  => False,        # 前端需要读取 Cookie 回填请求头时关闭
#   ));
#
# 说明：
# - secret 未传入时按进程随机生成；多实例部署必须显式传入同一 secret；
# - 默认 SameSite=Lax、HttpOnly=False（便于前端从 Cookie 读取令牌回填 X-CSRF-Token）；
# - Cookie 值本身带 HMAC-SHA256 签名，篡改或跨 Cookie 名挪用都会被拒绝。
sub csrf(
    Str :$secret is copy,
    Str :$cookie-name = 'firefly.csrf',
    Str :$header-name = 'x-csrf-token',
    Str :$form-field = 'csrf-token',
    Bool :$secure = False,
    Bool :$http-only = False,
    Str :$same-site = 'Lax',
    Int :$max-age = 86400,
    :@except = (),
--> Callable) is export {
    $secret = random-token() unless $secret.defined && $secret.chars;
    my Str $signing-secret = $secret;
    my Set $safe = set <GET HEAD OPTIONS TRACE>;
    my @exempt = @except.map({ .Str });

    sub ($ctx, &next) {
        my Str $path = $ctx.path;
        return &next($ctx) if path-exempt($path, @exempt);

        my Str $cookie = $ctx.cookie($cookie-name);
        my Str $nonce = verify-signed-cookie($cookie-name, $cookie, :secret($signing-secret));

        # 安全方法：确保令牌可用，必要时下发
        if $safe{$ctx.method} {
            if !$nonce.chars {
                my Str $fresh = signed-cookie-value(
                    $cookie-name, random-token(), :secret($signing-secret)
                );
                $ctx.attrs<csrf-token> = $fresh;
                $ctx.set-cookie(
                    $cookie-name, $fresh,
                    :path('/'), :$max-age,
                    :$secure, :$http-only, :$same-site,
                );
            }
            else {
                $ctx.attrs<csrf-token> = $cookie;
            }
            return &next($ctx);
        }

        # 非安全方法：必须带 Cookie 且令牌一致、签名有效
        my Str $submitted = $ctx.request-header($header-name);
        $submitted = $ctx.form-value($form-field) unless $submitted.chars;

        my Bool $ok = so (
            $nonce.chars
            && $submitted.chars
            && $submitted eq $cookie
            && verify-signed-cookie($cookie-name, $submitted, :secret($signing-secret)).chars > 0
        );

        unless $ok {
            $ctx.status = 403;
            $ctx.content-type = 'application/problem+json; charset=utf-8';
            $ctx.body = to-json(%(
                type   => 'about:blank',
                title  => 'Forbidden',
                status => 403,
                detail => 'CSRF token missing or invalid',
            ), :!pretty);
            return Stop;
        }

        $ctx.attrs<csrf-token> = $cookie;
        &next($ctx)
    }
}
