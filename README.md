# FireFly

基于 Cro::HTTP 的小型 FireFly 框架：段匹配路由 + 洋葱中间件 + JSON-RPC 2.0 / MCP / SSE / WebSocket，内置静态文件、CORS 与 gzip 压缩。

后续计划见 [ROADMAP.md](ROADMAP.md)。

## 快速开始

```raku
# MyApp.rakumod
unit module MyApp;

use FireFly::App;
use FireFly::Middleware::AccessLog;

sub app is export {
    my $app = App.new;

    $app.add('GET', '/',              -> $ctx { $ctx.text('hello') });
    $app.add('GET', '/users/{id:int}', -> $ctx { $ctx.json({ id => $ctx.params<id>.Int }) });
    $app.add('POST', '/echo',          -> $ctx { $ctx.text($ctx.body-text) });

    # 中间件：phase 只用于编译期排序，运行时统一是洋葱模型
    $app.intercept('Setup', -> $ctx, &next {
        $ctx.header('x-powered-by', 'firefly');
        &next($ctx)
    });

    $app.intercept('Monitoring', access-log());

    $app
}
```

```powershell
raku -Ilib -I. bin\firefly --port=3000 MyApp
```

或手动启动：

```raku
# run.raku
use lib 'lib';
use MyApp;
use Cro::HTTP::Server;

my $server = Cro::HTTP::Server.new(
    host        => '127.0.0.1',
    port        => 3000,
    application => app().as-transform,
);
$server.start;
react { whenever signal(SIGINT) { $server.stop; done } }
```

### 生成新项目

类似 `mojo generate app` / `dancer2 --gen app`，一条命令生成标准骨架：

```powershell
raku -Ilib bin\firefly new MyApp
cd MyApp
raku -Ilib bin\myapp --port=3000
```

生成内容：应用模块 `lib\MyApp.rakumod`、启动脚本 `bin\myapp`、静态首页、健康检查、动态路由、自带测试、README、`.gitignore`，以及 `deploy\` 下的 systemd 单元与 nginx 反向代理样例。目标目录已存在且非空时需加 `--force` 覆盖生成文件（非模板文件保留）。

生成项目依赖已安装的 FireFly；在本仓库内试用时可把仓库 `lib` 一并加入搜索路径：

```powershell
raku -I<fire-fly 仓库>\lib -Ilib bin\myapp --port=3000
```

要求：Rakudo（MoarVM）+ Cro::HTTP + Cro::WebSocket + JSON::Fast + Compress::Zlib::Raw。

## 示例

仓库自带一个可直接运行的示例应用 [examples/MyApp.rakumod](examples/MyApp.rakumod)，演示路由、JSON、表单、会话、中间件、静态文件、指标端点与 WebSocket 广播：

```powershell
raku -Ilib -Iexamples bin\firefly --port=3000 MyApp
```

启动后访问：

| 路径 | 说明 |
| --- | --- |
| `GET /` | 示例首页 |
| `GET /hello/firefly?greeting=hi` | 路径参数（`alpha` 约束）、查询参数与 JSON 响应 |
| `GET /users/42` | 路径参数（`int` 约束） |
| `POST /echo` | 回显请求体（受 `max-body-size` / `body-timeout` 保护） |
| `POST /login` | 表单 `user=alice`，写入会话并下发 Cookie |
| `GET /me` | 读取当前会话中的用户 |
| `GET /static/index.html` | `examples/public` 下的静态文件，附带 `style.css` |
| `GET /static/ws.html` | WebSocket 广播演示页（多标签页互发消息） |
| `GET /ws` | WebSocket 升级端点，文本消息以 JSON 广播给所有连接 |
| `GET /ws/clients` | 当前 WebSocket 连接数（JSON） |
| `GET /metrics` | Prometheus 文本格式指标 |

会话流程：

```powershell
curl.exe -c cookies.txt -d "user=alice" http://127.0.0.1:3000/login
curl.exe -b cookies.txt http://127.0.0.1:3000/me
```

访问日志由 CLI 默认开启，示例应用本身只注册了 CORS、会话、压缩与指标中间件。

## 核心 API

### 路由（FireFly::Router）

- `add(Str $method, Str $template, &handler)`；模板按 `/` 分段匹配。
- 约束白名单：`int` / `uuid` / `alpha` / `slug` / `any` / `rest`，例如 `/users/{id:int}`。
- 静态段优先于动态段；路径存在但方法不符时返回 405 + `Allow`；`HEAD` 回退到 `GET`。
- 不支持运行时正则（Raku 无法在运行时构造 Regex），复杂匹配请放在处理器里。

### 中间件（FireFly::Pipeline / App）

- `$app.intercept(Str $phase, &fn, Int :$order = 0)`，签名固定为 `-> $ctx, &next { ... }`。
- phase 顺序：`Setup Monitoring Features Routing Call Fallback`，仅决定编译次序。
- 运行时只有一条洋葱链；处理器返回 `Continue` / `Stop` / `Restart` / `Conflict` 等 `FireFly::Status` 值。
- 注意：中间件与处理器是块，块内不可写 `return`；需要提前返回请写成 `sub ($ctx) { ... }`。

### 上下文（FireFly::Context）

- 请求：`method` / `path` / `original-target` / `request-body` / `body-text` / `json-body`。
- 读取路径参数：`$ctx.params<id>`。
- 查询参数：`$ctx.query`（Hash）与 `$ctx.query-param('q')`；自动做 URL 解码，重复键以最后一个为准。
- 表单：`$ctx.form` / `$ctx.form-value('name')`，支持 `application/x-www-form-urlencoded` 与 `multipart/form-data` 文本字段；文件字段用 `$ctx.form-files`，值为 `%(filename, content-type, data => Blob)`。
- Cookie：读取 `$ctx.cookie('sid')` / `$ctx.cookies`；写入用 `$ctx.set-cookie('sid', 'v', :max-age(3600), :secure)`，同一次响应可写多条。
- 响应助手：`text` / `html` / `json` / `redirect` / `halt`。
- 其它：`header` / `headers` / `set-params` / `attrs` / `status` / `body` / `content-type`。

```raku
$app.add('POST', '/upload', -> $ctx {
    my Str $title = $ctx.form-value('title');
    my $file = $ctx.form-files<file>;              # %(filename, content-type, data => Blob)
    $ctx.json({ title => $title, size => $file<data>.bytes });
});
```

### 传输层保护（FireFly::Adapter::Cro）

适配层限制请求体大小、请求体读取时长，并提供可选的整体请求超时，避免慢速/超大请求耗尽资源：

```raku
my $app = App.new(
    max-body-size   => 1048576,
    body-timeout    => 30,
    request-timeout => 30,      # 默认 0（关闭），建议生产环境开启
);
```

- `max-body-size`：整体请求体上限（字节），默认 1 MiB。`Content-Length` 超限直接返回 `413 Payload Too Large`；分块传输在累计读取过程中超限同样返回 413。
- `body-timeout`：读取整个请求体的超时（秒），默认 30。超时返回 `408 Request Timeout`。
- `request-timeout`：整体请求超时（秒），默认 0 关闭。超时返回 `503 Service Unavailable`。

超限/超时响应均为 `text/plain`，带 `Connection: close` 并结束该连接，不会进入路由与中间件。

`request-timeout` 的边界与代价：

- 只覆盖“请求进入 → 响应对象产出”，SSE、WebSocket 等流式响应在响应对象产出后继续传输，不受影响。
- 同步管道无法被抢占，开启后每个请求在独立工作线程执行并配一个定时器；超时后迟到的响应直接丢弃，但处理器可能仍在后台继续执行（副作用不会回滚）。
- 每请求多一次跨线程调度，本机 `GET /` 实测约 17% 吞吐损失（见后文基准），因此默认关闭；需要防止慢处理器拖垮服务时建议开启，例如 30 秒。

### JSON-RPC 2.0（FireFly::RPC::JSONRPC）

```raku
use FireFly::RPC::JSONRPC;

my $rpc = JSONRPC.new;
$rpc.register('add', sub ($params, $ctx) { $params<[0]> + $params<[1]> });
$app.add('POST', '/rpc', $rpc.handler);
```

- 支持单条 / 批量 / 通知；错误码 `-32700 / -32600 / -32601 / -32602 / -32603`。
- 处理器抛 `JSONRPCError.new(:code(-32000), :message('自定义'))` 可返回业务错误码。
- 通知（无 `id`）返回 `202 Accepted`（无 body）。

JSON-RPC over WebSocket（文本帧进出，共用同一注册表）：

```raku
use FireFly::RPC::JSONRPC;

$app.add('GET', '/rpc-ws', -> $ctx { ws-jsonrpc($ctx, $rpc) });
```

- 每条文本帧交给 `handle-payload`，有响应则回发 JSON 文本；通知不回复，批量以 JSON 数组返回。
- 非文本帧忽略；`:heartbeat => 秒数` 可开启服务端 Ping，`:&on-session` 在连接建立时回调以便推送。
- `:origin-whitelist` / `:max-message-size` 原样透传给 `web-socket`，用于 Origin 校验与入站大小上限。

### MCP（FireFly::MCP）

```raku
use FireFly::MCP;

my $mcp = MCP.new(name => 'my-mcp', version => '0.1.0');
$mcp.tool('add', 'Add two integers',
    %( type => 'object', properties => %( a => %(type => 'integer'), b => %(type => 'integer') ) ),
    -> %args { %args<a> + %args<b> });

$mcp.resource('file:///readme', 'README', -> $uri { '# FireFly' },
    description => '项目说明', mime-type => 'text/markdown');

$mcp.prompt('summarize', -> %args { "请总结：{%args<text>}" },
    description => '摘要提示',
    arguments => [ %(name => 'text', description => '待总结文本', required => True), ]);

$mcp.install($rpc);
```

内置 `initialize` / `notifications/initialized` / `ping` / `tools/list` / `tools/call` /
`resources/list` / `resources/read` / `prompts/list` / `prompts/get`；
协议版本协商（2025-06-18 / 2025-03-26 / 2024-11-05），工具执行异常以 `isError: true` 返回。
注册了资源或提示词时，`initialize` 会相应声明 `resources` / `prompts` 能力。

Streamable HTTP 传输：

```raku
my $transport = MCPHTTPTransport.new(
    :$rpc,
    keepalive        => 15,                        # GET 心跳间隔（秒），0 关闭
    origin-whitelist => ['https://app.example'],   # 非空时校验 Origin，不匹配 403
    allow-delete     => True,                      # 关闭后 DELETE 返回 405
    history          => 128,                       # 每会话保留的 SSE 事件数，0 不保留
);
$transport.install($app);          # POST /mcp、GET /mcp、DELETE /mcp
$transport.send($session-id, '{"jsonrpc":"2.0","method":"notifications/progress"}');
```

- `POST /mcp`：`initialize` 下发 `Mcp-Session-Id`，后续请求必须携带；缺失 400，未知会话 404。
- 请求头需声明 `Accept: application/json, text/event-stream`，否则 406；`Content-Type` 必须是 `application/json`（允许 `charset` 等参数），否则 415。
- `MCP-Protocol-Version` 请求头可选：缺失时按 2025-03-26 语义放行，显式传入不支持版本返回 400；POST / GET / DELETE 一致校验。
- `Origin` 与 WebSocket 语义一致（[WebSocket 传输](#mcpfireflymcp) 小节同款规则）。
- `GET /mcp`：SSE 服务端推送流（心跳 + `send()` 消息）。每条消息带递增 `id`，客户端可用 `Last-Event-ID` 续传，服务端补发该 id 之后的历史事件。
- `DELETE /mcp` 终止会话返回 204；`allow-delete => False` 时不挂载该路由，返回 405 并声明 `Allow: GET, POST`。

WebSocket 传输（每个连接即一个会话，方法分发与 HTTP 完全一致）：

```raku
my $ws = MCPWebSocketTransport.new(
    :$rpc,
    on-session => -> $sid, $session { note "连接 $sid" },
    on-close   => -> $sid { note "断开 $sid" },
);
$ws.install($app);                 # GET /mcp/ws
$ws.send($sid, '{"jsonrpc":"2.0","method":"notifications/progress"}');
$ws.session-count;                 # 当前连接数
```

- 客户端连接后直接发送 JSON-RPC 文本帧；`initialize` / `tools/*` / `resources/*` / `prompts/*` 复用同一注册表。
- `send()` 向指定会话推送文本消息（通常是 MCP notification）；未知会话返回 `False`，断开后自动清理。
- `heartbeat` 默认 15 秒（WS Ping）；`:path` 可改挂载路径。
- `origin-whitelist` / `max-message-size` 直接透传给底层 `web-socket`，语义同上。
- `max-sessions => N`：并发会话上限，默认 0 不限制；超限时在握手前返回 `503 Too Many Sessions`，避免先建连再踢。

### SSE（FireFly::SSE）

```raku
use FireFly::SSE;

$app.add('GET', '/events', -> $ctx {
    my Supply $events = supply {
        emit sse-event("tick\nline2", :event<tick>, :id<1>, :retry(3000));
        done
    };
    sse-response($ctx, $events)
});
```

响应头自动设置 `text/event-stream`、`cache-control: no-cache`、`x-accel-buffering: no`。
注意 Cro 的流式 body 只接受 `Blob`，助手内部已做 `.encode`。

长连接建议开启心跳：`sse-response($ctx, $events, keepalive => 15)`。
心跳是 SSE 注释行（`: keepalive`），不会触发客户端事件；事件 Supply 结束后心跳自动停止。
客户端断开后可直接重连（每次 GET 都是新的流）。

### SSE Broker（FireFly::SSE::Broker）

`SSEBroker` 按主题管理订阅者与事件历史，重连时自动按 `Last-Event-ID` 补发：

```raku
use FireFly::SSE::Broker;

my $broker = SSEBroker.new(history => 128);   # 每个主题保留的历史事件数

$app.add('GET', '/events', -> $ctx { $broker.stream($ctx, 'news', keepalive => 15) });
$app.add('POST', '/news', -> $ctx {
    $broker.publish('news', $ctx.body-text, event => 'news');
    $ctx.text('ok', :status(201))
});
```

- `publish($topic, $data, :$event, :$id)`：未指定 `:id` 时按主题分配单调递增 id；同一主题的所有订阅者都会收到。
- `subscribe($topic, :$last-event-id)`：返回事件 Supply。`Last-Event-ID` 为数字时，补发该 id 之后仍保留的历史事件；id 已被淘汰则补发当前保留的全部历史；未携带或非数字时不补发，只收实时事件。
- `stream($ctx, $topic, :$keepalive)`：`subscribe` + `sse-response` 的组合，自动读取请求头 `Last-Event-ID`。
- `history => 0` 关闭历史保留（纯广播）；订阅者断开后自动从主题中移除。


### WebSocket（FireFly::WebSocket）

在路由处理器中调用 `web-socket` 即可完成升级（握手校验、101 响应与双向帧管线全部由框架处理）：

```raku
use FireFly::WebSocket;

$app.add('GET', '/ws', -> $ctx {
    web-socket($ctx, -> $session {
        $session.messages.tap: -> $m {
            $session.send($m ~~ Str ?? "echo: $m" !! $m);
        };
    }, heartbeat => 15);
});
```

- 握手校验：仅接受 `GET` + HTTP/1.1 + `Connection: Upgrade` + 合法 `Sec-WebSocket-Key`；版本非 13 返回 426 并带 `Sec-WebSocket-Version: 13`，其余非法请求返回 400。
- `$session.messages`：解码后的入站 Supply，文本为 `Str`，二进制为 `Blob`。
- `$session.send(Str)` / `$session.send(Blob)` / `$session.ping` / `$session.close(:$reason)`：出站与关闭；`closed-promise` 在会话结束时 kept。
- `heartbeat => 秒数`：服务端定时发送 Ping（客户端自动回 Pong），默认 0 关闭。
- `send-buffer => N`：出站 Channel 容量，默认 32；写满时 `send` 阻塞，形成背压。
- `origin-whitelist => [...]`：浏览器 `Origin` 白名单。默认空表示不校验；携带 `Origin` 但不在白名单内时返回 `403 Forbidden`（不区分大小写）；未携带 `Origin` 的非浏览器客户端放行。
- `max-message-size => N`：入站单条消息字节上限，默认 0 不限制；超限以 `1009 message too big` 关闭连接，该消息不会投递给 `$session.messages`。
- 入站解析出现协议错误时以 `1002 protocol error` 关闭连接。
- 适配层会识别升级请求并跳过请求体缓冲，`body-byte-stream` 直接交给帧管线。

### 指标（FireFly::Metrics）

内置轻量指标注册表（计数器 / 仪表 / 直方图），可按 Prometheus 文本格式暴露：

```raku
use FireFly::Metrics;
use FireFly::Middleware::Metrics;

my $registry = MetricsRegistry.new;
$app.intercept('Monitoring', metrics($registry));
$app.add('GET', '/metrics', metrics-endpoint($registry));
```

- `metrics($registry)` 记录 `firefly_requests_total{method,status}`、`firefly_request_duration_seconds`（直方图）与 `firefly_inflight_requests`（仪表）；`prefix` 可自定义。
- `metrics-endpoint($registry)` 返回 `text/plain; version=0.0.4` 的 Prometheus 文本。
- 手动埋点：`$registry.counter('jobs_total')` / `inc` / `gauge` / `set` / `histogram` / `observe`，均支持 `:标签` 命名参数。

### 访问日志（FireFly::Middleware::AccessLog）

```raku
use FireFly::Middleware::AccessLog;

$app.intercept('Monitoring', access-log());                       # 默认写 STDERR
$app.intercept('Monitoring', access-log(sink => -> Str $l { say $l }));
```

每条请求一行：`GET /users/42 -> 200 0.8ms`；异常请求记录 500 后继续抛出，由 `App` 转为 `application/problem+json`。

### 静态文件（FireFly::Static）

```raku
use FireFly::Static;

$app.add('GET', '/assets/{*path}', static-files(root => 'public'));
```

- 仅处理 `GET` / `HEAD`，其余方法返回 `405` + `Allow: GET, HEAD`。
- 防目录穿越：拒绝 `..`、绝对路径与盘符，只返回 `root` 下的文件。
- 目录自动回退到 `index.html`（可用 `index` 参数改名）。
- 条件请求：`ETag`（size + mtime）与 `Last-Modified`，支持 `If-None-Match` / `If-Modified-Since` → `304`。
- 单区间 `Range` → `206` + `Content-Range`；非法区间 → `416`；多区间退化为完整响应。
- 常见扩展名映射 Content-Type，未命中回退 `application/octet-stream`。

### CORS（FireFly::Middleware::CORS）

```raku
use FireFly::Middleware::CORS;

$app.intercept('Setup', cors(
    origins     => ['https://example.com'],
    credentials => True,
));
```

- 默认允许任意来源；通配且无凭证时返回 `Access-Control-Allow-Origin: *`。
- 白名单或启用 `credentials` 时回显具体 Origin，并追加 `Vary: Origin`。
- 预检（`OPTIONS` + `Access-Control-Request-Method`）直接返回 `204` 并终止后续处理；来源不在白名单时返回 `403`。
- 可配置 `methods` / `headers` / `max-age` / `expose-headers`。

### 压缩（FireFly::Middleware::Compression）

```raku
use FireFly::Middleware::Compression;

$app.intercept('Features', compression);
$app.intercept('Features', compression(threshold => 2048, level => 9));
```

- 仅当客户端 `Accept-Encoding` 含 gzip、响应为 2xx、body 为 Str/Blob、体积不小于 `threshold`（默认 1024）且 Content-Type 可压缩时启用。
- 跳过流式（SSE / WebSocket）、HEAD、204/206 与已带 `Content-Encoding` 的响应。
- 使用 gzip 压缩，写入 `Content-Encoding: gzip` 与 `Vary: Accept-Encoding`。

### 会话（FireFly::Session）

进程内会话存储 + Cookie 中间件：

```raku
use FireFly::Session;

my $store = SessionStore.new(ttl => 3600, max-sessions => 10000);

$app.intercept('Setup', session-middleware($store, cookie-name => 'firefly.sid'));

$app.add('POST', '/login', -> $ctx {
    $ctx.attrs<session><user> = $ctx.form-value('user');
    $ctx.text('ok')
});

$app.add('GET', '/me', -> $ctx {
    $ctx.json({ user => $ctx.attrs<session><user> // Nil })
});
```

- 新会话在响应时下发 `Set-Cookie`（`HttpOnly`、`SameSite=Lax`、`Path=/`、`Max-Age=ttl`），已有会话不重复下发。
- `$ctx.attrs<session>` 是存储中的会话 Hash 引用，直接修改即持久化；`$ctx.attrs<session-id>` 为当前会话 id。
- `SessionStore`：`create` / `has` / `get`（读取即续期）/ `drop` / `elems`；超过 `max-sessions` 时淘汰最早过期的会话。
- 会话只存在当前进程内，多进程或重启后需要替换为共享存储（如 Redis）。

### Keep-Alive（FireFly::KeepAlive）

Cro 本身不提供连接空闲超时配置，FireFly 通过 HTTP 层的请求/响应转换补齐：

```raku
use FireFly::KeepAlive;

my $ka = KeepAlive.new(timeout => 75);      # 空闲秒数，0 表示禁用 keep-alive

my $server = Cro::HTTP::Server.new(
    :$host, :$port,
    application => $app.as-transform,
    before      => $ka.request-transform,
    after       => $ka.response-transform,
);
```

- `timeout > 0`：每个响应发出后按连接开始空闲计时；同一连接上的新请求会重置计时，超过 `timeout` 秒没有新请求就关闭该连接。
- `timeout == 0`：禁用 keep-alive，每个响应附加 `Connection: close` 后立即关闭连接。
- 以下响应不参与计时，长连接不受影响：HTTP/1.0、请求或响应带 `Upgrade`、状态码 `101`、显式 `Connection: close`、`Content-Type` 为 `text/event-stream` 的 SSE 流。
- 计时基于连接空闲时间，而非 TCP 层 socket 选项；关闭时结束该连接的响应流，由 Cro 关闭底层套接字。

### CLI（bin/firefly）

```powershell
# 生成项目骨架
raku -Ilib bin\firefly new MyApp

# 启动应用
raku -Ilib -I. bin\firefly --host=127.0.0.1 --port=3000 MyApp
```

- `new <Name>`：生成标准项目模板，输出目录名为模块名；`--force` 允许覆盖非空目录中的模板文件。
- 启动选项必须写在模块名之前（Raku `MAIN` 的解析规则）。
- 模块需导出 `sub app`，返回 `FireFly::App`（或任意 Cro application）。
- 默认启用访问日志，`--/log` 关闭。
- `--drain-timeout`：收到 SIGINT/SIGTERM 后等待在途请求排空的上限（秒），默认 10。
- `--keep-alive`：空闲连接保持秒数，默认 75；设为 0 表示每个响应后关闭连接（禁用 keep-alive）。
- 在途请求计数依赖应用支持 `intercept`；传入纯 Cro application 时只停止接收新连接，无法统计排空进度。
- `--tls-cert` / `--tls-key`：同时提供证书与私钥 PEM 即启用 HTTPS：

```powershell
raku -Ilib -Iexamples bin\firefly --port=3443 --tls-cert=cert.pem --tls-key=key.pem MyApp
```

## 基准（本机 MoarVM，oha 8s）

复现脚本：[bench/server.raku](bench/server.raku) 监听 `127.0.0.1:8099`，路由与中间件与表中场景一致：

```powershell
raku -Ilib bench\server.raku
```

另开终端压测：

```powershell
oha -z 8s -c 20 http://127.0.0.1:8099/
oha -z 8s -c 20 http://127.0.0.1:8099/json
oha -z 8s -c 20 http://127.0.0.1:8099/users/42
```

Cro::HTTP::Router 对照实现见 [bench/cro-baseline.raku](bench/cro-baseline.raku)，启动方式相同，端口为 8098。

| 场景 | FireFly | Cro::HTTP::Router 原生 |
| --- | --- | --- |
| `GET /`（c=20） | 1882 rps / 10.61ms | 2423 rps / 8.25ms |
| `GET /json` | 1866 rps / 10.71ms | 2484 rps / 8.05ms |
| `GET /users/{id:int}` | 1917 rps / 10.43ms | 2334 rps / 8.56ms |

结论：FireFly 吞吐约为 Cro::HTTP::Router 原生实现的 75%~82%，差额主要来自每请求的上下文组装、路由与中间件链；本次测量 Cro/MoarVM 单机上限约 2.4k rps（2026-12-08，Windows + Rakudo/MoarVM）。与 0.3.x 时期的旧数据相比绝对吞吐下降，同期 Cro 基线也下降约 10%，建议以本机实际复现结果为准。

`request-timeout` 默认关闭，以上数据未开启；开启（30 秒）后每请求增加一个工作线程与定时器，同一脚本 `GET /` 实测约 1608 rps（关闭时 1935 rps）。

## 测试

```powershell
raku -Ilib t\01-router.rakutest
raku -Ilib t\02-pipeline.rakutest
raku -Ilib t\03-app.rakutest
raku -Ilib t\04-jsonrpc.rakutest
raku -Ilib t\05-sse.rakutest
raku -Ilib t\06-mcp.rakutest
raku -Ilib t\07-accesslog.rakutest
raku -Ilib t\08-metrics.rakutest
raku -Ilib t\09-websocket.rakutest
raku -Ilib t\10-static.rakutest
raku -Ilib t\11-cors.rakutest
raku -Ilib t\12-compression.rakutest
raku -Ilib t\13-context.rakutest
raku -Ilib t\14-session.rakutest
raku -Ilib t\15-keepalive.rakutest
raku -Ilib t\16-keepalive-integration.rakutest
raku -Ilib t\17-request-timeout.rakutest
raku -Ilib t\18-ws-broadcast-example.rakutest
raku -Ilib t\19-rpc-ws.rakutest
raku -Ilib t\20-ws-security.rakutest
raku -Ilib t\21-jsonrpc-conformance.rakutest
raku -Ilib t\22-mcp-http-conformance.rakutest
raku -Ilib t\23-generate.rakutest
```

Linux（已在 Fedora / WSL 验证）上命令相同，路径分隔符换成 `/`：

```bash
for f in t/*.rakutest; do raku -Ilib "$f"; done
```

CI 配置见 [.github/workflows/ci.yml](.github/workflows/ci.yml)：`ubuntu-latest` 与 `windows-latest` 双平台，安装依赖后校验 META6 `provides` 文件齐全、`raku -c` 编译示例，再逐个运行上述测试。

## 限制（v1 明确不做）

- 无原生 gRPC / GraphQL / Protobuf 支持。
- 路由器仅段匹配 + 约束白名单，不支持运行时正则。
- WebSocket 为单条连接内的帧级收发，不含房间/广播模型；需要广播请自行维护会话集合并调用 `send`，可参考示例应用的 `/ws` 广播实现。
- 会话存储在进程内存中，多进程/重启不共享；需要分布式会话请替换存储实现。
- Keep-Alive 为应用层空闲计时（按连接结束响应流），不修改 TCP socket 选项。
- 整体请求超时为可选的每请求工作线程实现（同步管道无法抢占），默认关闭；超时后处理器可能仍在后台执行。
- 单进程内未做多核调度，吞吐受 MoarVM/Cro 单实例限制。
