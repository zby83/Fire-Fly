# FireFly

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo-dark.svg">
    <img src="docs/logo.svg" alt="FireFly" width="360">
  </picture>
</p>

基于 Cro::HTTP 的小型 FireFly 框架：段匹配路由 + 洋葱中间件 + JSON-RPC 2.0 / MCP / SSE / WebSocket / gRPC-Web / GraphQL，内置静态文件、CORS 与 gzip 压缩。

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

要求：Rakudo（MoarVM）+ Cro::HTTP + Cro::WebSocket + JSON::Fast + Compress::Zlib::Raw + Digest::SHA256::Native。GraphQL 为可选依赖，需在使用 `FireFly::GraphQL` 前另行 `zef install GraphQL`。

## 示例

仓库自带一个可直接运行的示例应用 [examples/MyApp.rakumod](examples/MyApp.rakumod)，演示路由、JSON、表单、会话、中间件、静态文件、指标端点、WebSocket 广播、gRPC-Web 与 GraphQL：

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
| `GET /static/grpc.html` | gRPC-Web 演示页（手写帧头的一元回显与服务端流） |
| `POST /grpc/demo.Echo/Echo` | gRPC-Web 一元回显（原始字节透传） |
| `POST /grpc/demo.Echo/Stream` | gRPC-Web 服务端流（每 150ms 一条，共 5 条） |
| `GET/POST /graphql` | GraphQL 端点（GET 仅查询，POST 支持查询与变更） |
| `GET /ws` | WebSocket 升级端点，文本消息以 JSON 广播给同房间连接（`?room=名称`，默认 `default`） |
| `GET /ws/clients` | 当前 WebSocket 连接数与房间列表（JSON） |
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

### 路由分组与挂载（FireFly::App）

`$app.group(prefix, &body)` 为回调内注册的路由统一加前缀，可嵌套；分组只影响路径，不改变全局中间件：

```raku
$app.group('/api', -> $g {
    $g.add('GET', '/users', -> $ctx { ... });        # GET /api/users
    $g.group('/v1', -> $g1 {
        $g1.add('GET', '/ping', -> $ctx { ... });    # GET /api/v1/ping
    });
});
```

`$app.mount(prefix, $sub-app)` 把另一个 `App`（含它自己的中间件与 404 处理）挂到前缀下，任意方法都转发：

```raku
my $admin = App.new;
$admin.add('GET', '/users', -> $ctx { ... });
$app.mount('/admin', $admin);        # GET /admin/users、POST /admin/...
```

- 精确前缀（如 `/admin`）匹配子应用的根路由 `/`；前缀结尾斜杠会被规范化。
- 子应用处理时 `$ctx.path` 改写为去掉前缀后的路径，返回后恢复，外层中间件始终看到原始路径。
- 挂载路由优先级低于同路径的具体路由；`OPTIONS` 交给子应用自己的方法表回答。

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
- 签名 Cookie：`$ctx.set-signed-cookie('uid', 'alice', secret => $secret)` / `$ctx.signed-cookie('uid', secret => $secret)`，签名基于 HMAC-SHA256，篡改或换名读取返回 `''`。
- 内容协商：`$ctx.preferred-type(...)`（按 `Accept` 与 q 值选择）、`$ctx.accepts-type(...)`（判断客户端是否接受）、`$ctx.respond(json => {...}, html => {...}, :default<json>)`（选择并执行变体，自动追加 `Vary: Accept`）。
- 响应助手：`text` / `html` / `json` / `redirect` / `halt`。
- 其它：`header` / `headers` / `set-params` / `attrs` / `status` / `body` / `content-type`。

```raku
$app.add('POST', '/upload', -> $ctx {
    my Str $title = $ctx.form-value('title');
    my $file = $ctx.form-files<file>;              # %(filename, content-type, data => Blob)
    $ctx.json({ title => $title, size => $file<data>.bytes });
});
```

内容协商示例：

```raku
$app.add('GET', '/items/{id:int}', -> $ctx {
    my %user = %( id => $ctx.params<id>.Int, name => 'alice' );
    $ctx.respond(
        json => { $ctx.json(%user) },
        html => { $ctx.html("<h1>{%user<name>}</h1>") },
        :default<json>,
    );
});
```

- 精确匹配优先于 `type/*`，再优先于 `*/*`；同一精度下取 q 值更高者，`q=0` 视为不可接受。
- 无 `Accept`、无可接受类型时回退 `:default`；未指定 `default` 时按类型名字典序取首个（常见情况下 JSON 优先）。
- 变体既可写成零参块（闭包捕获 `$ctx`），也可写成 `-> $ctx { ... }`。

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

# 结构化输出：tools/list 带出 outputSchema，tools/call 附带 structuredContent
$mcp.tool('profile', 'Return a profile',
    %( type => 'object' ),
    -> %args { %( name => 'Ada', age => 36 ) },
    output-schema => %( type => 'object', properties => %( name => %(type => 'string') ) ));

# 参数补全（2025-06-18）
$mcp.completion(-> %params { ('alpha', 'beta') });

$mcp.install($rpc);
```

内置 `initialize` / `notifications/initialized` / `ping` / `tools/list` / `tools/call` /
`resources/list` / `resources/read` / `prompts/list` / `prompts/get` / `completion/complete`；
协议版本协商（2025-06-18 / 2025-03-26 / 2024-11-05），工具执行异常以 `isError: true` 返回。
注册了资源或提示词时，`initialize` 会相应声明 `resources` / `prompts` 能力；
协商版本为 `2025-06-18` 且注册了补全处理器时声明 `completions`。

补全处理器接收完整的 `completion/complete` 参数，可返回值列表，或返回
`%(values => [...], total => N, hasMore => Bool)`（也可直接返回 `%(completion => ...)`）。

工具处理器声明第二个参数 `$ctx` 后可向客户端发起 elicitation：

```raku
$mcp.tool('ask-name', 'Ask the user for a name', %( type => 'object' ),
    -> %args, $ctx {
        my $reply = await $mcp.elicit($ctx, 'Your name?',
            %( type => 'object', properties => %( name => %(type => 'string') ) ));
        %( name => ($reply<content><name> // '') )
    },
    output-schema => %( type => 'object' ));
```

- 返回 Promise，结果含 `action`（`accept` / `decline` / `cancel`）与 `content`。
- HTTP 传输经 `GET /mcp` 的 SSE 流下发 `elicitation/create`，客户端以新的 `POST /mcp`（返回 `202`）回执；WS 传输直接以文本帧往返。
- `MCP.new(elicit-timeout => 60)` 设置默认超时（秒），`elicit(..., timeout => N)` 可覆盖；超时以 `isError: true` 结束工具调用。

#### 结果 Token 预算（大结果落盘）

`tools/call` 的返回体进入会话后会在后续每轮重复计费，大结果会被平方级放大。默认开启预算控制：

- 单次结果超过 `result-max-chars`（默认 4096 字符，约 1200 token）时，完整文本落盘，`content` 只返回信封
  `%(truncated, summary, preview, artifact, total_bytes, hint)`；小结果原样返回。
- 落盘目录由 `artifact-dir` 指定（默认 `./.firefly/artifacts`），超过 `artifact-ttl`（默认 86400 秒）的文件在下次落盘时回收。
- 自动注册两个工具（排在用户工具之后）：`read_artifact(path, offset, limit)` 分页读取、`grep_artifact(path, pattern, context, max_matches, ignore_case)` 字面量检索；两者只允许访问落盘目录内的文件。
- 工具声明了 `outputSchema` 时，`content[].text` 只放一句摘要，完整数据仅走 `structuredContent`，避免同一份数据重复计费。
- `MCP.new(result-max-chars => 0)` 关闭信封，`artifact-tools => False` 关闭自动注册的工具。

```raku
my $mcp = MCP.new(
    name             => 'my-mcp',
    result-max-chars => 4096,            # 0 表示不封装
    artifact-dir     => '/var/lib/my-mcp/artifacts',
    artifact-ttl     => 3600,
);
```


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

### MCP stdio 传输（FireFly::MCP::Stdio）

前面的 HTTP / WebSocket 传输面向「服务端对外提供服务」；本地客户端（Claude Desktop、Cursor、MCP Inspector 等）走的是 **stdio**：客户端拉起子进程，用 STDIN/STDOUT 跑 JSON-RPC。

先写一个「最后表达式返回 `MCP` 实例」的服务端定义脚本：

```raku
# my-server.raku
use FireFly::MCP;

my $mcp = MCP.new(name => 'firefly-demo', version => '1.0.0');

$mcp.tool('add', '两数相加', {
    'a' => { type => 'number' }, 'b' => { type => 'number' },
}, -> %args { %args<a> + %args<b> });

$mcp;    # ← 必须返回 MCP 实例
```

用 `bin/firefly-mcp` 启动（脚本路径由你指定，日志全部走 STDERR）：

```bash
raku -Ilib bin/firefly-mcp my-server.raku
```

在客户端配置里登记：

```json
{
  "mcpServers": {
    "firefly-demo": {
      "command": "raku",
      "args": ["-I/path/to/fire-fly/lib", "/path/to/fire-fly/bin/firefly-mcp", "/path/to/my-server.raku"]
    }
  }
}
```

也可以在自己的程序里直接嵌入，不经过 `bin/`：

```raku
use FireFly::MCP;
use FireFly::MCP::Stdio;

MCPStdioTransport.new(label => 'my-server').serve($mcp);
```

- 传输层只做帧收发，协议语义全部复用 `FireFly::RPC::JSONRPC`：批量、通知过滤、`-32700` / `-32601` / `-32602` 与 HTTP / WS 传输完全同源。
- `concurrent => True`（默认）：并发读 STDIN，elicitation 等「服务端反向请求 → 等客户端答复」不会死锁；改 False 则串行处理。
- `max-line-chars`：单行上限，默认 8 MiB，超长按 `-32700` parse error 拒绝。
- `label`：STDERR 日志前缀，默认 `firefly-mcp`。
- 反向请求（sampling / elicitation / roots）经 `$ctx.attrs<jsonrpc-outbound>` 注入的 writer 发出，与 HTTP 传输用法一致。
- **STDOUT 是协议通道**，业务日志一律用 `note` / `$*ERR.say`，往 STDOUT 打印会破坏管道。

可直接运行的示例：

```bash
raku -Ilib bin/firefly-mcp examples/demo-server.raku
raku -Ilib t/verify-stdio.raku          # 零依赖自检，40 项断言
```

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

#### 房间与广播（FireFly::WebSocket::Hub）

`WebSocketHub` 在 `web-socket` 之上维护房间表，负责广播、排除发送者与关闭清理：

```raku
use FireFly::WebSocket::Hub;

my $hub = WebSocketHub.new;

$app.add('GET', '/ws', -> $ctx {
    my Str $room = $ctx.query-param('room') || 'default';
    web-socket($ctx, -> $session {
        my $id = $hub.join($session, $room);
        $session.messages.tap: -> $m {
            $hub.broadcast($m, room => $room, except => $id);   # 转发给同房间其他人
        };
    });
});
```

- `join($session, *@rooms, :$id)`：加入房间并返回会话 id；省略房间时加入 `default-room`（默认 `default`）。同一会话可加入多个房间，重复 join 复用原 id；会话关闭后自动清理，显式 `leave` 与自动清理幂等。
- `leave($session | $id, :$room)`：离开指定房间；省略 `:room` 时离开全部房间，空房间自动移除。
- `broadcast($text | $blob, :$room, :$except)`：向房间广播并返回接收者数量，`except` 常用于排除发送者。
- `send-to($id, $text | $blob)`：定向发送，会话不存在返回 `False`。
- `count(:$room)` / `connections` / `rooms` / `members(:$room)` / `session-id($session)`：统计与查询。
- `WebSocketHub.new(default-room => 'lobby', metrics => $registry)`：可配置默认房间与指标；传入 `:metrics` 时维护 `firefly_ws_room_sessions{room}`。
- 多实例：传入共享的 `:bus`（`FireFly::Bus`）后，房间广播会跨实例传播，见下文「多实例扩展」。默认会话 id 带节点前缀（`ws-<node-id>-<序号>`），避免多实例下 id 冲突。

### gRPC-Web（FireFly::GRPC::Web）

按原始 protobuf 字节透传的一元 + 服务端流 + 缓冲式客户端流适配，不依赖第三方 protobuf 运行时：

```raku
use FireFly::GRPC::Web;

my $grpc = GRPCWeb.new;
$grpc.add('helloworld.Greeter/SayHello', -> Blob $request, $ctx {
    'hello'.encode                    # 返回 Blob：一元响应
});
$grpc.add('helloworld.Greeter/ListNames', -> Blob $request, $ctx {
    Supply.from-list([...])           # 返回 Supply：服务端流
});
$grpc.install($app);                  # 默认接管 POST /{*grpc-path}
```

- 请求 `Content-Type` 接受 `application/grpc-web+proto`（二进制）与 `application/grpc-web-text+proto`（base64），`+proto` 可省略；其余类型返回 415。
- 帧格式为 5 字节头（1 字节标志 + 4 字节大端长度）+ 负载；响应数据帧后追加 trailer 帧（标志 `0x80`），内含 `grpc-status` / `grpc-message`。
- 一元处理器返回 `Blob`（或 `Str`，按 UTF-8 编码）；服务端流返回 `Supply`，逐条消息输出，正常结束或出错都会补上 trailer。
- 缓冲式客户端流用 `add-client-stream` 注册，处理器签名 `-> @messages, $ctx { ... }`：服务端先读完整请求体，把其中所有数据帧（0..N 条，已逐帧解压）一次性以消息列表传入；返回值仍按 `Blob`（一元）或 `Supply`（服务端流）处理。标准 gRPC-Web 只定义一元与服务端流，浏览器 fetch 无法交错收发，因此不提供真正的双向流（HTTP/1.1 下无法实现），此 API 主要面向上游代理或非浏览器客户端。
- 单条消息大小上限对客户端流的每一帧分别生效。
- 错误码：处理器异常 13（INTERNAL），方法不存在 12（UNIMPLEMENTED），非法请求帧 13，超过 `max-message-size` 为 8（RESOURCE_EXHAUSTED），deadline 超时 4（DEADLINE_EXCEEDED）；gRPC 级错误仍使用 HTTP 200，状态在 trailer 中。
- 处理器可抛出 `GRPCError.new(:status(5), :message('not found'))` 指定错误状态与消息，一元与流式都会沿用。
- `GRPCWeb.new(:max-message-size(1_048_576))` 限制入站一元消息与服务端流单条消息大小；0 表示不限制。压缩请求按解压后的消息大小计算。
- 消息压缩：请求头 `grpc-encoding: gzip` 时，带 `0x01` 标志的数据帧按 gzip 解压；响应根据 `grpc-accept-encoding` 协商，客户端接受 gzip 时设置 `grpc-encoding: gzip` 并给每条数据帧置 `0x01`。服务端始终声明 `grpc-accept-encoding: identity,gzip`；不支持的编码返回 12，gzip 解压失败返回 13。Linux 上解压直接绑定系统 zlib 的 `inflateInit2_` / `inflate`（避开 Cro 先加载系统 libz 后 `Compress::Zlib::Raw` 自带 `inflate` 段错误的问题），初始化失败时回退到 `gzip -dc`；Windows 走原生 `inflate`。`GRPCWeb.new(:gzip-min-size(N))` 可指定响应压缩的最小消息字节数（默认 0 表示总是压缩），小消息场景可跳过压缩以节省 CPU。
- deadline：请求头 `grpc-timeout`（`H`/`M`/`S`/`m`/`u`/`n`，最多 8 位整数）解析为截止时刻，写入 `$ctx.attrs<grpc-deadline>`（`Instant`）与 `$ctx.attrs<grpc-timeout>`（秒）；请求到达时已过期、或处理器同步执行期间超时返回 4，服务端流到点截断并以 4 收尾。格式非法返回 13；`grpc-timeout-seconds` 助手可用于自行解析。
- 传入 `:metrics($registry)` 后记录 `firefly_grpc_requests_total{method,status}`、`firefly_grpc_request_duration_seconds{method}`、`firefly_grpc_stream_messages_total{method}`。
- `install($app, :prefix('/grpc'))` 可把路由收窄到 `/grpc/...`，避免默认的 `POST /{*grpc-path}` 接管全部 POST。
- 浏览器场景用 `grpc-web-cors` 预设替代手写 CORS：放行 `content-type` / `x-grpc-web` / `x-user-agent` / `grpc-timeout` / `grpc-encoding` / `grpc-accept-encoding`，并暴露 `grpc-status` / `grpc-message` / `grpc-status-details-bin` / `grpc-encoding` / `grpc-accept-encoding`。

```raku
use FireFly::GRPC::Web;
use FireFly::Metrics;

my $registry = MetricsRegistry.new;
my $grpc = GRPCWeb.new(metrics => $registry, max-message-size => 1_048_576);
$grpc.install($app, prefix => '/grpc');
$app.intercept('Setup', grpc-web-cors(origins => ('https://example.com',)));
```

- 帧助手 `grpc-frame` / `grpc-trailer-frame` / `grpc-parse-frames` 与 `grpc-timeout-seconds` 可直接用于网关或测试；浏览器演示见 `examples/public/grpc.html`。

### GraphQL（FireFly::GraphQL）

基于 [GraphQL](https://raku.land/zef:jaguarv/GraphQL) 模块的 HTTP 适配。GraphQL 是**可选依赖**，不随 FireFly 一起安装；使用前请先安装（`GraphQL:ver<0.6.2+>`）：

```powershell
zef install GraphQL
```

未安装时 `FireFly::GraphQL` 会在首次使用时报错提示安装，`t/28-graphql` 测试会自动跳过。schema 用 SDL 字符串或文件描述：

```raku
use FireFly::GraphQL;

my $gql = GraphQLService.new(
    schema    => q:to/SDL/,
        type Query { hello(name: String!): String, user(id: ID!): User }
        type User { id: ID!, name: String! }
        type Mutation { bump: Int! }
        SDL
    resolvers => %(
        Query => %(
            hello => sub (:$name) { "Hello $name" },     # 解析器用具名参数
            user  => sub (:$id) { %( id => $id, name => 'Ada' ) },
        ),
        Mutation => %(
            bump => sub { ++$counter },
        ),
    ),
);

$gql.install($app);                       # POST /graphql，默认同时注册 GET /graphql
$app.add('POST', '/api/graphql', $gql.handler);   # 也可自行挂载
```

- POST 支持 `application/json`（`{query, variables, operationName, extensions}`）与 `application/graphql`（请求体即查询原文）；其他类型返回 415。
- GET 从 `?query=&variables=<JSON>&operationName=&extensions=<JSON>` 读取；仅允许 `query` 操作，遇到 mutation / subscription 返回 405 + `Allow: POST`。
- `allow-get => False` 时只注册 POST，GET 与其他方法统一 405。
- 请求校验失败（缺 `query`、JSON 非法、`variables` 不是对象等）返回 400，body 为 `{"errors":[{"message":...}]}`；执行阶段的 GraphQL 错误同样以 HTTP 200 返回，错误明细在 `errors` 中。
- 解析器按 GraphQL 模块约定接收具名参数（如 `sub (:$name)`），不能用 `*%args` 捕获。
- `GraphQLService.new(:schema-file('schema.graphql'))` 从文件载入 SDL，与 `:schema` 二选一。
- `GraphQL::Schema` 内部保存 errors / session 状态，适配层用锁串行执行以规避并发串扰；高并发场景建议按 schema 分实例部署或在外层做限流。
- `$gql.schema` 可拿到底层 `GraphQL::Schema`，便于测试或二次扩展。

#### 查询限制

```raku
my $gql = GraphQLService.new(
    :schema($sdl),
    max-depth      => 8,     # 选择集最大嵌套层数，0 表示不限制
    max-complexity => 200,   # 字段总数上限，0 表示不限制
);
```

- 深度从根字段开始计为 1；复杂度按字段选择计数，别名各算一次，fragment 按展开计入。
- 超限返回 400，body 为 `{"errors":[{"message":"Query depth 9 exceeds the maximum of 8."}]}`；GET / POST 一致。
- 解析失败时不预检，仍由执行阶段返回 GraphQL 错误（HTTP 200），保持与未开启限制时一致。
- 遍历设置 100000 字段的硬上限，避免嵌套 fragment 造成指数级展开；正常 schema 不会触发。

#### 持久化查询（APQ）

```raku
my $gql = GraphQLService.new(
    :schema($sdl),
    resolvers => %resolvers,
    persisted-queries => %(
        'e3b0c442...' => '{ hello }',   # sha256 => 查询文本，可预注册
    ),
    allow-persisted-registration => True,  # 默认允许 APQ 自动登记
    persisted-only               => False, # 开启后只接受已注册查询
);

$gql.register-persisted('{ user(id: 1) { id } }');  # 返回 sha256
$gql.persisted-queries;                             # 当前注册表快照
```

- 客户端按 APQ 约定在 `extensions.persistedQuery.sha256Hash` 中携带查询的 SHA-256（小写十六进制）。
- 同时发送 `query` 与 hash：服务端校验后执行，并在 `allow-persisted-registration` 开启（且非 `persisted-only`）时登记。
- 只发 hash：命中注册表则执行；未知 hash 返回 HTTP 200 + `errors: [{message: "PersistedQueryNotFound"}]`，客户端可重发完整查询完成登记。
- hash 与 query 不匹配返回 400 + `PersistedQueryHashMismatch`。
- `persisted-only => True` 时原始查询必须命中注册表，否则 400；该模式下不会自动登记。
- GET 通过 `?extensions=<JSON>` 使用同一套规则，仍只允许 query 操作。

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

长连接内置指标（把同一个注册表传给对应组件即可）：

```raku
web-socket($ctx, &handler, metrics => $registry);                 # WS
sse-response($ctx, $events, metrics => $registry);                # SSE
SSEBroker.new(history => 128, metrics => $registry);              # SSE 流
MCPHTTPTransport.new(:$rpc, metrics => $registry);                # MCP HTTP
MCPWebSocketTransport.new(:$rpc, metrics => $registry);           # MCP WS
```

| 指标 | 类型 | 标签 | 说明 |
| --- | --- | --- | --- |
| `firefly_ws_connections` | gauge | - | 当前 WebSocket 连接数 |
| `firefly_ws_messages_total` | counter | `direction=in/out` | WebSocket 收发消息数 |
| `firefly_ws_rejected_total` | counter | `reason=handshake/version/origin` | 被拒绝的 WebSocket 握手数 |
| `firefly_ws_room_sessions` | gauge | `room` | 每个房间的 WebSocket 会话数（使用 `WebSocketHub` 时） |
| `firefly_sse_connections` | gauge | - | 当前活跃 SSE 流数（流结束时回落） |
| `firefly_mcp_sessions` | gauge | `transport=http/ws` | 当前 MCP 会话数 |
| `firefly_mcp_messages_total` | counter | `transport` | MCP 消息数 |
| `firefly_mcp_rejected_total` | counter | `transport`、`reason` | 被拒绝的 MCP 请求数 |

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

可选参数：

| 参数 | 说明 |
| --- | --- |
| `max-age => 3600` | 下发 `Cache-Control: public, max-age=N`（不传则不发该头） |
| `precompressed => True` | 客户端接受 gzip 且存在比原文件新的同名 `.gz` 时直接返回压缩文件，带 `Content-Encoding: gzip` 与独立 `ETag`；响应声明 `Vary: Accept-Encoding`；`Range` 请求退回原始文件 |

```raku
$app.add('GET', '/assets/{*path}',
    static-files(root => 'public', max-age => 3600, precompressed => True));
```

预压缩文件可由构建流程生成，例如 `gzip -k public/app.js` → `public/app.js.gz`。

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
- `$ctx.attrs<session>` 是本次请求的会话 Hash，直接修改即可；中间件在请求结束后写回存储，`$ctx.attrs<session-id>` 为当前会话 id。
- `SessionStore`：`create` / `has` / `get`（读取即续期）/ `drop` / `elems`；超过 `max-sessions` 时淘汰最早过期的会话。
- 多进程部署时传入实现了 `SessionStorage` 的共享存储（如 Redis）：`load` 返回会话副本，`save` 在请求结束写回，跨实例共享状态。

#### Redis 会话存储（FireFly::Session::Redis）

`SessionRedis does SessionStorage`，把会话以 JSON 存放在 Redis，多实例共享同一后端，无需第三方模块（复用核心 `IO::Socket::INET` 手写 RESP）：

```raku
use FireFly::Session;
use FireFly::Session::Redis;

my $store = SessionRedis.new(
    host     => '127.0.0.1',
    port     => 6379,
    password => %*ENV<REDIS_PASSWORD>,  # 未设置则不 AUTH
    database => 0,
    prefix   => 'firefly:sid:',
    ttl      => 3600,
);

$app.intercept('Setup', session-middleware($store));
```

- 键名为 `<prefix><id>`，写入用 `SET ... EX ttl`；读取不续期，请求结束写回时续期（与 `SessionStore` 语义一致）。
- 会话值必须可序列化为 JSON（字符串、数字、数组、Hash 等）。
- 连接失败时丢弃旧连接并重试一次，仍失败则抛错：会话宁可报错也不静默丢失状态（与总线后端“尽力投递”的取舍不同）。
- `t/31-session-redis` 在检测到 Redis（默认 `127.0.0.1:6379`，可用 `REDIS_HOST` / `REDIS_PORT` 覆盖）时运行，否则整组跳过。

### 签名 Cookie 与 CSRF（FireFly::Cookie / FireFly::Middleware::CSRF）

签名 Cookie 使用 HMAC-SHA256 防止篡改，Cookie 名参与签名，避免同名值被挪用到其它 Cookie：

```raku
my Str $secret = %*ENV<FIREFLY_SECRET>;

$app.add('GET', '/login', -> $ctx {
    $ctx.set-signed-cookie('uid', 'alice', secret => $secret, :secure);
    $ctx.text('ok')
});

$app.add('GET', '/me', -> $ctx {
    $ctx.text($ctx.signed-cookie('uid', secret => $secret))   # 缺失或篡改返回 ''
});
```

CSRF 中间件采用「签名双提交」：安全方法自动下发令牌，非安全方法要求请求头或表单字段与 Cookie 完全一致且签名有效：

```raku
use FireFly::Middleware::CSRF;

$app.intercept('Setup', csrf(secret => $secret, except => ['/webhooks']));

$app.add('GET', '/form', -> $ctx {
    my Str $token = $ctx.attrs<csrf-token>;
    $ctx.html("<form method=\"post\"><input type=\"hidden\" name=\"csrf-token\" value=\"$token\"></form>")
});
```

- 默认 Cookie 名 `firefly.csrf`、请求头 `X-CSRF-Token`、表单字段 `csrf-token`，均可在 `csrf(...)` 中配置。
- `GET` / `HEAD` / `OPTIONS` / `TRACE` 放行；缺失或损坏的令牌会在安全方法上自动轮换下发。
- `except` 为路径前缀白名单（如 Webhook、健康检查），这些路径跳过校验。
- 默认 `SameSite=Lax`、`HttpOnly=False`，便于前端从 Cookie 读取令牌回填请求头；纯服务端渲染表单可设 `http-only => True`。
- 多实例部署必须显式传入相同 `secret`；未传入时按进程随机生成。
- 校验失败返回 `403` + `application/problem+json`。

### 多实例扩展（FireFly::Bus）

进程内状态（WebSocket 房间表、会话）默认只属于当前实例。`FireFly::Bus` 提供跨进程发布订阅的总线抽象，`WebSocketHub` 与会话存储都可在其上组合出多实例部署：

```raku
use FireFly::Bus;
use FireFly::WebSocket::Hub;
use FireFly::Session;

# 单进程 / 测试：进程内总线；跨进程时换成 Redis / NATS 等 Bus 实现
my $bus = MemoryBus.new;

my $hub = WebSocketHub.new(bus => $bus, node-id => 'node-a');
$app.intercept('Setup', session-middleware($shared-store));
```

- `Bus` 角色：`publish(channel, payload)` / `subscribe(channel, &handler)` / `unsubscribe(channel, token)` / `subscriber-count(channel)` / `close`。负载是字符串，FireFly 内部使用 JSON 信封（二进制以 base64 传输），外部后端可原样转发。
- `MemoryBus`：进程内实现，仅用于单进程、测试或模拟多实例。处理器在 `publish` 调用线程中同步执行，应避免长时间阻塞。
- `WebSocketHub.new(:$bus, :$node-id, :$channel-prefix)`：房间广播发布到 `firefly:ws:<room>`；消息带节点标识，发布节点直接投递本地成员且不会重复投递，其他实例只投递各自节点上的成员。`broadcast` 返回值仍是本节点接收者数量；`send-to` 只在当前节点查找会话。
- 首次有成员加入房间时订阅频道，房间清空后退订，因此空闲房间不占用总线订阅。
- 会话共享：实现 `SessionStorage`（`has` / `create` / `load` / `save` / `drop` / `ttl`）即可作为 `session-middleware` 的存储，`SessionStore` 是其进程内实现。

#### Redis 后端（FireFly::Bus::Redis）

`RedisBus` 基于 Redis Pub/Sub 实现跨进程总线，不引入第三方模块（使用核心 `IO::Socket::INET` / `IO::Socket::Async` 手写 RESP）。发布走独立连接，订阅用 `PSUBSCRIBE <prefix>*`，断线自动重连：

```raku
use FireFly::Bus::Redis;

my $bus = RedisBus.new(
    host     => '127.0.0.1',
    port     => 6379,
    password => %*ENV<REDIS_PASSWORD>,  # 未设置则不 AUTH
    database => 0,                       # 非 0 时先 SELECT
    prefix   => 'myapp:',                # 频道命名空间，建议与共用 Redis 的其他应用隔离
);

my $hub = WebSocketHub.new(bus => $bus, node-id => 'node-a');
```

- Redis 频道名为 `<prefix><channel>`；`prefix` 默认空表示直接使用 Bus 频道名（Hub 为 `firefly:ws:<room>`）。多个应用共用同一 Redis 时请设置 `:prefix`。
- `subscriber-count` 只统计本进程订阅数（Redis 不提供按频道的本地订阅计数）。
- 断线后按 `:reconnect-delay`（秒，默认 1）重连并重新发起模式订阅；`close` 停止后台读循环并释放连接。
- `t/30-bus-redis` 在检测到 Redis（默认 `127.0.0.1:6379`，可用 `REDIS_HOST` / `REDIS_PORT` 覆盖）时运行，否则整组跳过。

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

## 优雅停机（长时间连接）

CLI 收到 `SIGINT` / `SIGTERM` 后按以下顺序停机：

1. 运行所有停机钩子（`FireFly::Shutdown` 的 `run-shutdown-hooks`）。
2. 广播结束所有 SSE 流（`stop-all-sse-streams`），`firefly_sse_connections` 回落。
3. `Cro::HTTP::Server.stop` 停止接收新连接。
4. 按 `--drain-timeout`（默认 10 秒）等待在途请求排空。

长连接的关闭方式：

- WebSocket：每个会话注册停机钩子，收到停机信号后以 `1001 Going Away` 主动关闭。
- SSE：停机广播让所有 `sse-response` 流正常结束，客户端可按 `Last-Event-ID` 重连到新实例。
- MCP Streamable HTTP 的 `GET` 推送流：会话注册停机钩子，停机时结束该 SSE 流；会话随后由客户端 `DELETE` 或超时清理。
- MCP WebSocket 会话沿用 WebSocket 的关闭逻辑。

可以自行注册钩子做资源清理：

```raku
use FireFly::Shutdown;

my $hook = register-shutdown({ $pool.close; });
unregister-shutdown($hook);      # 资源提前释放后注销
run-shutdown-hooks();            # 手动触发（返回 Promise，可 await）
shutdown-hook-count();           # 当前登记数
```

## 生产部署

推荐拓扑：FireFly 只监听 `127.0.0.1`，由 nginx 终结 TLS 并反向代理（生成的 `deploy/` 目录已包含模板）。v1.0 的生产主路径为 Linux + nginx + systemd；Windows 仅作为开发环境或反向代理后的运行环境。

systemd 单元示例：

```ini
# /etc/systemd/system/myapp.service
[Unit]
Description=MyApp (FireFly)
After=network.target

[Service]
Type=simple
WorkingDirectory=/srv/myapp
ExecStart=/usr/local/bin/raku -Ilib bin/myapp --host=127.0.0.1 --port=3000
Environment=RAKULIB=/opt/firefly/lib
Restart=always
RestartSec=2
User=www-data

[Install]
WantedBy=multi-user.target
```

nginx 反向代理示例（SSE / WebSocket / MCP 需要关闭缓冲并放宽读取超时）：

```nginx
server {
    listen 80;
    server_name app.example.com;

    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;

        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_buffering off;
        proxy_read_timeout 3600s;
    }
}
```

- 多进程共享端口：Cro 未暴露 `SO_REUSEPORT`，可在同一主机启动多个实例，由 nginx `upstream` 轮询；Windows 不支持 `SO_REUSEPORT`，只能用反向代理分流。
- 会话与 WebSocket 连接都在单进程内存中，多实例前请先替换为共享存储 / 粘性会话。
- 修改 `META6.json` 版本后，重新 `zef install .` 并用 `zef list --installed` 确认版本一致。

## 安全提示

- CLI 与示例默认绑定 `127.0.0.1`，不要直接暴露到公网；对外服务放在 nginx 等反向代理之后。
- 反向代理头部（`X-Forwarded-For` / `X-Forwarded-Proto` / `Forwarded`）默认不被信任：FireFly 不会据此改写客户端地址或协议。若需要，请在网关层清洗这些头，或只在受信代理后使用。
- WebSocket 与 MCP 的 `Origin` 白名单默认关闭，浏览器场景建议显式配置 `origin-whitelist`。
- DNS rebinding：应用若监听在 `0.0.0.0` 且无 Origin 校验，局域网内的恶意页面可能借浏览器访问服务。生产环境保持回环监听、配置反向代理与 Origin 白名单。
- `max-body-size` / `body-timeout` / `request-timeout` 建议按业务设置，避免慢速与超大请求耗尽资源。
- MCP `max-sessions` 可限制单实例并发会话数，超限在握手前返回 503。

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

| 场景 | FireFly（rps / 平均 / p99） | Cro::HTTP::Router 原生（rps / 平均 / p99） |
| --- | --- | --- |
| `GET /`（c=20） | 3380 / 5.91ms / 68.81ms | 2012 / 9.90ms / 76.51ms |
| `GET /json` | 3200 / 6.25ms / 69.33ms | 2195 / 9.11ms / 68.22ms |
| `GET /users/{id:int}` | 3200 / 6.24ms / 75.40ms | 2127 / 9.40ms / 69.67ms |

测量条件：Rakudo/MoarVM、Windows、oha 1.17、`-z 8s -c 20`，每个端点先预热 3 秒（2026-12-08）。

结论：

- 本机单实例约 3.2k~3.4k rps，p99 均在 80ms 以内；同机 Cro::HTTP::Router 原生对照约 2.0k~2.2k rps。
- FireFly 未比原生 Router 慢：路由为段匹配线性查找，中间件链只有两条，开销低于 Cro Router 的 DSL 匹配与 `content` 构造；两组数据的绝对吞吐都以 MoarVM 单实例上限为准，跨机器不可比。
- v1.0.0 不设硬性性能门槛：上表作为同机回归的参考基线，不构成发版条件。一版本内的回归请固定同一台机器、同一 `oha` 参数，并保留 3 秒预热，否则首轮冷启动会把 `GET /` 拉低约 30%。

`request-timeout` 默认关闭，以上数据未开启；开启（30 秒）后每请求增加一个工作线程与定时器，本机 `GET /` 实测约 15% 吞吐损失，需要防慢处理器拖垮服务时再打开。

### WSL2 三协议统一复测（2026-12-09）

同一台 WSL2 Linux / Rakudo MoarVM 上：HTTP 用 `bench/server.raku` + oha（8s、c=20），WebSocket / gRPC-Web 用自带 bench（8s、4 客户端串行往返、64B）。两组负载模型不同，吞吐不可直接横向比较，仅作同环境对照：

| 协议 / 场景 | 吞吐 | 平均 | p99 | 错误 |
| --- | --- | --- | --- | --- |
| HTTP `GET /`（oha c=20） | 2994 req/s | 6.65ms | 73.84ms | 0 |
| HTTP `GET /json` | 3083 req/s | 6.44ms | 86.01ms | 0 |
| HTTP `GET /users/42` | 3091 req/s | 6.46ms | 89.23ms | 0 |
| HTTP 对照 Cro Router `GET /` | 2280 req/s | 8.77ms | 72.39ms | 0 |
| WebSocket 回显（4 客户端） | 1331.8 msg/s | 2.78ms | 38.27ms | 0 |
| gRPC-Web 一元（binary） | 201.7 req/s | 16.30ms | 114.30ms | 0 |
| gRPC-Web 服务端流（binary） | 20.0 stream/s（200 msg/s） | 33.75ms | 168.68ms | 0 |
| gRPC-Web 一元（gzip） | 178.5 req/s | 17.28ms | 89.44ms | 0 |
| gRPC-Web 服务端流（gzip） | 17.6 stream/s（176 msg/s） | 50.73ms | 295.53ms | 0 |

说明：HTTP 用外部压测多并发，测的是服务端吞吐；WS/gRPC-Web 用 4 客户端串行往返，测的是端到端时延（吞吐 ≈ 客户端数 / 平均延迟），因此数字偏低源于负载模型，不代表服务端上限。同一环境下 FireFly 的 HTTP 吞吐约为 Cro Router 的 1.3 倍。

## gRPC-Web 基准

[bench/grpc-web.raku](bench/grpc-web.raku) 在同一个进程里起一个 gRPC-Web 服务，并发多客户端跑一元回显与服务端流，输出吞吐与延迟分位，结束时打印服务端 gRPC 指标：

```powershell
raku -Ilib bench\grpc-web.raku --duration=10 --clients=4
raku -Ilib bench\grpc-web.raku --text      # base64 文本模式
```

- 方法：`bench.Echo/Echo`（回显请求字节）与 `bench.Echo/Stream`（固定条数服务端流），挂载在 `/grpc` 下。
- `--stream-every` 控制每 N 次一元请求穿插一次流请求，0 表示只压一元；`--payload-size` / `--stream-messages` 调整负载与流长度。
- 输出一元与流的成功/错误数、吞吐，以及延迟的 min / mean / p50 / p95 / p99 / max。
- 结束时的 `firefly_grpc_requests_total` / `firefly_grpc_stream_messages_total` 应与客户端统计一致，可用于校验指标记录路径。
- text 模式服务端逐帧 base64，`decode-base64` 在纯 Raku 下约 20ms/次，吞吐显著低于二进制模式，这是 Base64 实现开销而非协议本身。

复测数据（v1.11.0，2026-12-09，WSL2 Linux / Rakudo MoarVM，4 客户端，8s，payload 64B）：

| 场景 | 吞吐 | mean | p50 | p99 | 错误 |
| --- | --- | --- | --- | --- | --- |
| 一元（binary） | 214.9 req/s | 15.30ms | 6.73ms | 110.21ms | 0 |
| 服务端流（binary） | 21.5 stream/s（215 msg/s） | 31.80ms | 23.85ms | 130.04ms | 0 |
| 一元（gzip 请求 + 响应） | 167.0 req/s | 18.14ms | 8.10ms | 103.45ms | 0 |
| 服务端流（gzip 请求 + 响应） | 16.3 stream/s（163 msg/s） | 58.44ms | 30.18ms | 228.00ms | 0 |

- 基准用 `Cro::HTTP::Client` 加 4 个客户端串行往返，测的是端到端时延而非服务端吞吐上限（吞吐 ≈ 客户端数 / mean）。
- 64B 小消息启用 gzip 反而降低吞吐（一元 −22%、流式 −24%）：压缩开销大于节省的字节。实际部署应配合 v1.9.0 的 `gzip-min-size` 只压缩大消息。
- 缓冲式客户端流与一元共用同一请求处理路径，`max-message-size` 逐帧生效；复测未见额外回归。

## WebSocket 基准

[bench/ws.raku](bench/ws.raku) 在同一个进程里起一个 WebSocket 回显服务，多客户端并发按往返时延（RTT）统计吞吐与延迟分位，结束时打印服务端 WebSocket 指标：

```powershell
raku -Ilib bench\ws.raku --duration=10 --clients=4
raku -Ilib bench\ws.raku --binary --payload-size=1024 --clients=8
```

- 服务端 `GET /ws` 原样回显文本/二进制消息；每个客户端连接内串行发送并等待回显，统计 `msg/s`、带宽与 RTT 分位。
- `--payload-size` 调整单条消息字节数，`--binary` 切换二进制帧（默认文本帧）。
- 等待回显带 5 秒超时，超时或发送失败计为错误并自动重连；`connections` / `reconnects` 可观察重连情况。
- 结束时的 `firefly_ws_connections` / `firefly_ws_messages_total{direction}` 应与客户端统计一致，可用于校验指标记录路径。本机参考：4 客户端、2 秒，约 0.9k~1.0k 往返/s，p99 约 23ms；v1.11.0 复测（WSL2、4 客户端、8s、64B）约 1193 msg/s，mean 3.09ms，p99 45.07ms，0 错误。

## 长稳测试

[bench/soak.raku](bench/soak.raku) 在同一个进程里起一个 FireFly 服务，并并发跑三类长连接客户端，用来观察持续收发、断线重连与指标回落：

```powershell
raku -Ilib bench\soak.raku --duration=60 --ws-clients=4 --sse-clients=2 --mcp-clients=2 --port=8199
```

- WebSocket：每个连接回显收发约 3 秒后主动断开并重连。
- SSE：订阅 `soak` 主题，约 3 秒断开并用 `Last-Event-ID` 重连，统计事件 id 缺口。
- MCP：`initialize` → `tools/call` 回显 → 打开 GET 推送流 → `DELETE` → 重连。
- 服务端每 0.2 秒向 `soak` 主题发布事件；`--interval` 是 WS 客户端的发送间隔（默认 0.2 秒）。
- 结束时打印各项客户端统计与 `$registry.render` 的服务端指标快照。
- 验收标准：三类客户端错误数为 0、SSE 缺口为 0、结束时 `firefly_ws_connections` / `firefly_sse_connections` / `firefly_mcp_sessions` 均为 0。
- v1.11.0 复测（WSL2，12s，`--interval=0.1`）：WS 收发各 412 条、SSE 111 个事件、MCP 16 次调用，`ws-errors` / `sse-errors` / `mcp-errors` 与 `sse-gaps` 全为 0；期间分别触发 12/6/14 次重连，均恢复，结束时三类连接指标归零。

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
raku -Ilib t\24-longlived.rakutest
raku -Ilib t\25-http-body.rakutest
raku -Ilib t\26-grpc-web.rakutest
raku -Ilib t\27-ws-hub.rakutest
raku -Ilib t\28-graphql.rakutest
raku -Ilib t\29-cluster.rakutest
raku -Ilib t\30-bus-redis.rakutest   # 需可用的 Redis，否则自动跳过
raku -Ilib t\31-session-redis.rakutest   # 需可用的 Redis，否则自动跳过
raku -Ilib t\32-router-group.rakutest
raku -Ilib t\33-csrf.rakutest
raku -Ilib t\34-negotiation.rakutest
raku -Ilib t\35-mcp-stdio.rakutest
```

Linux（已在 Fedora / WSL 验证）上命令相同，路径分隔符换成 `/`：

```bash
for f in t/*.rakutest; do raku -Ilib "$f"; done
```

CI 配置见 [.github/workflows/ci.yml](.github/workflows/ci.yml)：`ubuntu-latest` 与 `windows-latest` 双平台，安装依赖后校验 META6 `provides` 文件齐全、`raku -c` 编译示例，再逐个运行上述测试。

## 限制（v1 明确不做）

- 无原生 gRPC / Protobuf 支持；gRPC-Web 仅按原始字节透传（消息压缩仅支持 gzip，不解析 protobuf 内容）。GraphQL 经 `FireFly::GraphQL` 适配，不支持 subscription（长连接推送请用 SSE / WebSocket）。
- 路由器仅段匹配 + 约束白名单，不支持运行时正则。
- WebSocket 房间/广播由可选模块 `FireFly::WebSocket::Hub` 提供；单进程默认内存实现，多实例可通过 `FireFly::Bus::Redis`（Redis Pub/Sub）跨进程传播。
- 默认会话存储在进程内存中，多进程/重启不共享；分布式会话请使用 `FireFly::Session::Redis` 或其他 `SessionStorage` 实现。
- Keep-Alive 为应用层空闲计时（按连接结束响应流），不修改 TCP socket 选项。
- 整体请求超时为可选的每请求工作线程实现（同步管道无法抢占），默认关闭；超时后处理器可能仍在后台执行。
- 单进程内未做多核调度，吞吐受 MoarVM/Cro 单实例限制。
