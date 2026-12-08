unit module MyApp;

use JSON::Fast;
use FireFly::App;
use FireFly::GRPC::Web;
use FireFly::Metrics;
use FireFly::Middleware::Compression;
use FireFly::Middleware::Metrics;
use FireFly::Session;
use FireFly::Static;
use FireFly::WebSocket;

# 示例应用：路由、JSON、中间件、静态文件、指标端点。
# 运行：raku -Ilib -Iexamples bin/firefly --port=3000 MyApp
sub app is export {
    my $registry = MetricsRegistry.new;
    my $public = $?FILE.IO.parent.add('public');

    # WebSocket 广播：Lock 保护会话集合（框架本身不含房间/广播模型）
    my $ws-lock = Lock.new;
    my %ws-clients;   # 递增 id => WebSocketSession
    my $ws-seq = 0;

    my sub ws-broadcast(%msg --> Nil) {
        my Str $text = to-json(%msg, :!pretty);
        my @clients = $ws-lock.protect: { %ws-clients.values.List };
        .send($text) for @clients;
    }

    my sub ws-system(Str $text --> Nil) {
        ws-broadcast(%(type => 'system', text => $text));
    }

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
    <li><a href="/static/ws.html">/static/ws.html（WebSocket 广播演示）</a></li>
    <li><a href="/static/grpc.html">/static/grpc.html（gRPC-Web 一元与流式演示）</a></li>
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

    # gRPC-Web：一元回显与服务端流演示；prefix 收窄到 /grpc 之下，避免接管全部 POST
    my $grpc = GRPCWeb.new(metrics => $registry, max-message-size => 1_048_576);
    $grpc.add('demo.Echo/Echo', -> Blob $request, $ctx { $request });
    $grpc.add('demo.Echo/Stream', -> Blob $request, $ctx {
        Supply.interval(0.15).map(-> $i { "tick {$i + 1}".encode }).head(5)
    });
    $grpc.install($app, prefix => '/grpc');

    # 静态文件：public 目录相对本模块定位，不依赖启动时的工作目录
    $app.add('GET', '/static/{*path}', static-files(root => $public.Str));

    # WebSocket 广播：连接分配递增 id，文本消息以 JSON 形式广播给所有连接
    $app.add('GET', '/ws', -> $ctx {
        web-socket($ctx, -> $session {
            my $id = $ws-lock.protect: { ++$ws-seq };
            my $joined = $ws-lock.protect: {
                %ws-clients{$id} = $session;
                %ws-clients.elems;
            };
            ws-system("用户 #$id 加入，当前 $joined 人");

            $session.messages.tap: -> $m {
                ws-broadcast(%(
                    type => 'message',
                    from => $id,
                    text => ($m ~~ Str ?? $m !! '[binary]'),
                ));
            };

            # 会话结束（对端关闭或本地 close）后从集合中移除
            start {
                await $session.closed-promise;
                my $left = $ws-lock.protect: {
                    %ws-clients{$id}:delete;
                    %ws-clients.elems;
                };
                ws-system("用户 #$id 离开，当前 $left 人");
            }
        }, heartbeat => 15);
    });

    # 调试端点：当前 WebSocket 连接数
    $app.add('GET', '/ws/clients', -> $ctx {
        $ctx.json({ clients => $ws-lock.protect: { %ws-clients.elems } })
    });

    $app.add('GET', '/metrics', metrics-endpoint($registry));

    # 中间件：phase 只决定编译次序，运行时统一是洋葱链
    $app.intercept('Setup', grpc-web-cors());
    $app.intercept('Setup', session-middleware());
    $app.intercept('Features', compression(threshold => 512));
    $app.intercept('Monitoring', metrics($registry));

    $app
}
