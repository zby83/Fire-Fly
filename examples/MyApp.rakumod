unit module MyApp;

use FireFly::App;
use FireFly::Metrics;
use FireFly::Middleware::CORS;
use FireFly::Middleware::Compression;
use FireFly::Middleware::Metrics;
use FireFly::Session;
use FireFly::Static;

# 示例应用：路由、JSON、中间件、静态文件、指标端点。
# 运行：raku -Ilib -Iexamples bin/firefly --port=3000 MyApp
sub app is export {
    my $registry = MetricsRegistry.new;
    my $public = $?FILE.IO.parent.add('public');

    my $app = App.new;

    $app.add('GET', '/', -> $ctx {
        $ctx.html(q:to/HTML/);
<!doctype html>
<html lang="zh-CN">
<head><meta charset="utf-8"><title>FireFly 示例</title></head>
<body>
  <h1>FireFly 示例应用</h1>
  <ul>
    <li><a href="/hello/firefly">/hello/{name}</a></li>
    <li><a href="/users/42">/users/{id:int}</a></li>
    <li><a href="/static/index.html">/static/index.html</a></li>
    <li><a href="/metrics">/metrics</a></li>
  </ul>
</body>
</html>
HTML
    });

    $app.add('GET', '/hello/{name:alpha}', -> $ctx {
        $ctx.json({
            greeting => ($ctx.query-param('greeting') || 'hello'),
            name     => $ctx.params<name>.Str,
        })
    });

    # 表单 + 会话：POST /login 提交 user，服务端写入内存会话并下发 Cookie
    $app.add('POST', '/login', -> $ctx {
        my Str $user = $ctx.form-value('user');
        $ctx.attrs<session><user> = $user;
        $ctx.json({ user => $user })
    });

    $app.add('GET', '/me', -> $ctx {
        $ctx.json({ user => $ctx.attrs<session><user> // Nil })
    });

    $app.add('GET', '/users/{id:int}', -> $ctx {
        $ctx.json({ id => $ctx.params<id>.Int })
    });

    # 请求体受适配层保护：超过 max-body-size 或读取超时会提前返回 413 / 408
    $app.add('POST', '/echo', -> $ctx {
        $ctx.text($ctx.body-text)
    });

    # 静态文件：public 目录相对本模块定位，不依赖启动时的工作目录
    $app.add('GET', '/static/{*path}', static-files(root => $public.Str));

    $app.add('GET', '/metrics', metrics-endpoint($registry));

    # 中间件：phase 只决定编译次序，运行时统一是洋葱链
    $app.intercept('Setup', cors());
    $app.intercept('Setup', session-middleware());
    $app.intercept('Features', compression(threshold => 512));
    $app.intercept('Monitoring', metrics($registry));

    $app
}
