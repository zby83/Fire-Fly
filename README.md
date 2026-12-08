# FireFly

基于 Cro::HTTP 的小型 FireFly 框架：段匹配路由 + 洋葱中间件 + JSON-RPC 2.0 / MCP / SSE。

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

要求：Rakudo（MoarVM）+ Cro::HTTP + JSON::Fast。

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
- 响应助手：`text` / `html` / `json` / `redirect` / `halt`。
- 其它：`header` / `headers` / `set-params` / `attrs` / `status` / `body` / `content-type`。

### 请求体保护（FireFly::Adapter::Cro）

适配层默认限制请求体大小并设置读取超时，避免慢速/超大请求耗尽内存：

```raku
my $app = App.new(max-body-size => 1048576, body-timeout => 30);
```

- `max-body-size`：整体请求体上限（字节），默认 1 MiB。`Content-Length` 超限直接返回 `413 Payload Too Large`；分块传输在累计读取过程中超限同样返回 413。
- `body-timeout`：读取整个请求体的超时（秒），默认 30。超时返回 `408 Request Timeout`，并带 `Connection: close`。

超限/超时响应均为 `text/plain`，不会进入路由与中间件。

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

### MCP（FireFly::MCP）

```raku
use FireFly::MCP;

my $mcp = MCP.new(name => 'my-mcp', version => '0.1.0');
$mcp.tool('add', 'Add two integers',
    %( type => 'object', properties => %( a => %(type => 'integer'), b => %(type => 'integer') ) ),
    -> %args { %args<a> + %args<b> });
$mcp.install($rpc);
```

内置 `initialize` / `notifications/initialized` / `ping` / `tools/list` / `tools/call`；
协议版本协商（2025-06-18 / 2025-03-26 / 2024-11-05），工具执行异常以 `isError: true` 返回。

Streamable HTTP 传输：

```raku
my $transport = MCPHTTPTransport.new(:$rpc, keepalive => 15);
$transport.install($app);          # POST /mcp、GET /mcp、DELETE /mcp
$transport.send($session-id, '{"jsonrpc":"2.0","method":"notifications/progress"}');
```

- `POST /mcp`：`initialize` 下发 `Mcp-Session-Id`，后续请求必须携带；缺失 400，未知会话 404。
- 请求头需声明 `Accept: application/json, text/event-stream`，否则 406；`Content-Type` 非 JSON 返回 415。
- `GET /mcp`：SSE 服务端推送流（心跳 + `send()` 消息）；`DELETE /mcp` 终止会话返回 204。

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


### 访问日志（FireFly::Middleware::AccessLog）

```raku
use FireFly::Middleware::AccessLog;

$app.intercept('Monitoring', access-log());                       # 默认写 STDERR
$app.intercept('Monitoring', access-log(sink => -> Str $l { say $l }));
```

每条请求一行：`GET /users/42 -> 200 0.8ms`；异常请求记录 500 后继续抛出，由 `App` 转为 `application/problem+json`。

### CLI（bin/firefly）

```powershell
raku -Ilib -I. bin\firefly --host=127.0.0.1 --port=3000 MyApp
```

- 选项必须写在模块名之前（Raku `MAIN` 的解析规则）。
- 模块需导出 `sub app`，返回 `FireFly::App`（或任意 Cro application）。
- 默认启用访问日志，`--/log` 关闭。

## 基准（本机 MoarVM，oha 8s）

| 场景 | FireFly | Cro::HTTP::Router 原生 |
| --- | --- | --- |
| `GET /`（c=20） | 3256 rps / 6.14ms | 2713 rps / 7.37ms |
| `GET /json` | 3113 rps / 6.42ms | 2675 rps / 7.47ms |
| `GET /users/{id:int}` | 3130 rps / 6.39ms | 2568 rps / 7.79ms |

结论：路由与中间件开销可忽略，本机 Cro/MoarVM 吞吐上限约 3.1k rps。

## 测试

```powershell
raku -Ilib t\01-router.rakutest
raku -Ilib t\02-pipeline.rakutest
raku -Ilib t\03-app.rakutest
raku -Ilib t\04-jsonrpc.rakutest
raku -Ilib t\05-sse.rakutest
raku -Ilib t\06-mcp.rakutest
raku -Ilib t\07-accesslog.rakutest
```

Linux（已在 Fedora / WSL 验证）上命令相同，路径分隔符换成 `/`：

```bash
for f in t/*.rakutest; do raku -Ilib "$f"; done
```

CI 配置见 [.github/workflows/ci.yml](.github/workflows/ci.yml)：ubuntu-latest + `Raku/setup-raku@v1`，安装依赖后逐个运行上述测试。仓库尚未初始化，workflow 目前未在远端触发过。

## 限制（v1 明确不做）

- 无原生 gRPC / GraphQL / Protobuf 支持。
- 路由器仅段匹配 + 约束白名单，不支持运行时正则。
- WebSocket 暂缓（依赖 Cro::WebSocket，当前环境未安装）；需要时用 SSE + HTTP 长轮询替代。
- 单进程内未做多核调度，吞吐受 MoarVM/Cro 单实例限制。
