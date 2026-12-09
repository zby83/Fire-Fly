unit module MyApp;

use JSON::Fast;
use FireFly::App;
use FireFly::GRPC::Web;
use FireFly::GraphQL;
use FireFly::Metrics;
use FireFly::Middleware::Compression;
use FireFly::Middleware::Metrics;
use FireFly::Session;
use FireFly::Static;
use FireFly::WebSocket;
use FireFly::WebSocket::Hub;

# 示例应用：路由、JSON、中间件、静态文件、指标端点。
# 运行：raku -Ilib -Iexamples bin/firefly --port=3000 MyApp
sub app is export {
    my $registry = MetricsRegistry.new;
    my $public = $?FILE.IO.parent.add('public');

    # WebSocket 房间/广播：默认房间为 default，可用 /ws?room=xxx 指定
    my $hub = WebSocketHub.new;

    my sub ws-broadcast(Str $room, %msg, Str :$except --> Nil) {
        $hub.broadcast(to-json(%msg, :!pretty), room => $room, :$except);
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
    <li><code>POST /graphql</code>（GraphQL：hello / user / bump）</li>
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

    # GraphQL 为可选依赖：未安装时跳过该端点，其余功能不受影响
    if (try { require GraphQL; True }) {
        # GraphQL：SDL 描述 schema，解析器按具名参数接收字段参数
        my $counter = 0;
        my Str $schema = q:to/SDL/;
type Query {
    hello(name: String!): String
    user(id: ID!): User
}
type User { id: ID!, name: String! }
type Mutation { bump: Int! }
SDL

        my $gql = GraphQLService.new(
            :$schema,
            max-depth      => 8,
            max-complexity => 100,
            resolvers => %(
                Query => %(
                    hello => sub (:$name) { "Hello $name" },
                    user  => sub (:$id) { %( id => $id, name => 'Ada' ) },
                ),
                Mutation => %(
                    bump => sub { ++$counter },
                ),
            ),
        );
        $gql.install($app, path => '/graphql');
    }

    # 静态文件：public 目录相对本模块定位，不依赖启动时的工作目录
    $app.add('GET', '/static/{*path}', static-files(root => $public.Str));

    # WebSocket 房间/广播：连接按 room 参数隔离，文本消息以 JSON 广播给同房间连接
    $app.add('GET', '/ws', -> $ctx {
        my Str $room = $ctx.query-param('room');
        $room = $hub.default-room unless $room.chars;

        web-socket($ctx, -> $session {
            my $id = $hub.join($session, $room);
            ws-broadcast($room, %(type => 'system',
                                  text => "用户 #$id 加入房间 $room，当前 {$hub.count(room => $room)} 人"));

            $session.messages.tap: -> $m {
                ws-broadcast($room, %(
                    type => 'message',
                    from => $id,
                    text => ($m ~~ Str ?? $m !! '[binary]'),
                ));
            };

            # 会话结束（对端关闭或本地 close）后离开房间并通知剩余成员
            start {
                await $session.closed-promise;
                $hub.leave($session);
                ws-broadcast($room, %(type => 'system',
                                      text => "用户 #$id 离开房间 $room，当前 {$hub.count(room => $room)} 人"));
            }
        }, heartbeat => 15);
    });

    # 调试端点：当前 WebSocket 会话数与房间列表
    $app.add('GET', '/ws/clients', -> $ctx {
        $ctx.json({ clients => $hub.connections, rooms => $hub.rooms })
    });

    $app.add('GET', '/metrics', metrics-endpoint($registry));

    # 中间件：phase 只决定编译次序，运行时统一是洋葱链
    $app.intercept('Setup', grpc-web-cors());
    $app.intercept('Setup', session-middleware());
    $app.intercept('Features', compression(threshold => 512));
    $app.intercept('Monitoring', metrics($registry));

    $app
}
