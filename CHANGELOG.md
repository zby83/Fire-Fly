# Changelog

本项目遵循 [SemVer](https://semver.org/)；v1.0.0 之前 `0.x` 版本的 API 仍可能调整。更早版本见 Git 标签。

## v1.16.2 — MCP 工具面 L0 清单化（短描述 + 按需 resource 披露）

### 新增

- `.tool()` 新增 `:full-description` 参数：完整散文描述 + 示例，存到 tool 元信息里但**不在** `tools/list` 里返回。
- `tools/list` 返回时自动过滤掉 `fullDescription` 字段，只保留 `description`（短描述）+ `inputSchema` + `outputSchema`。
- `install()` 自动为声明了 `full-description` 的工具注册 `firefly://index/tools/<name>` resource，内容为 JSON（含 `name` / `description` / `fullDescription` / 可选 `outputSchema`），不重复 `inputSchema`（`tools/list` 里已有）。
- 已存在的 `firefly://index/tools/<name>` resource 不会被自动注册覆盖。
- `auto-index-resources => False` 可关闭自动注册。

### 设计约定（命名规范）

- 工具名建议 `<域>_<动词>_<对象>`（如 `fs_read_file`、`data_query_sql`），名字本身承担检索信号。
- 短描述 `description` 建议 4~6 字，供模型在 `tools/list` 里第一眼定位；完整描述 `full-description` 按需取。
- artifact 工具（`read_artifact` / `grep_artifact`）无 `full-description`，不自动注册 resource，保持简洁。

### 兼容性

- 纯新增，对未传 `full-description` 的旧代码零影响：工具注册行为不变，`tools/list` 只少了一个不存在的字段。

## v1.16.1 — MCP 工具数量硬约束

### 新增

- `MCP` 新增 `tool-max`（默认 8，0 表示不限制）硬约束，防止单个 server 工具过多导致模型选择准确率下降。
- `.tool()` 预检：用户注册工具时立即检查「已注册用户数 + 预留 artifact 槽位（默认 2）」是否超过上限，超限时立刻报错并提示拆 server。
- `install()` 兜底：artifact 工具全部注册完后再做一次计数检查（防御性编程）。
- `tool(..., :skip-check)` 跳过预检（内部 artifact 工具用此）。

### 兼容性

- 纯新增，默认值 8 对既有用户无影响（artifact 自动注册 2 个，留给用户 6 个槽位，远超过项目内已有测试的规模）。

## v1.16.0 — MCP 结果 Token 预算

### 新增

- `MCP` 新增结果预算控制：`tools/call` 文本超过 `result-max-chars`（默认 4096 字符，约 1200 token）时，完整结果落盘到 `artifact-dir`，`content` 只返回信封 `%(truncated, summary, preview, artifact, total_bytes, hint)`；小结果原样返回。`result-max-chars => 0` 关闭。
- 自动注册 `read_artifact`（分页读取）与 `grep_artifact`（字面量检索，支持 `context` / `max_matches` / `ignore_case`）；两者只允许访问落盘目录内的文件，越界返回错误。`artifact-tools => False` 可关闭。
- `artifact-ttl`（默认 86400 秒）在每次落盘时回收过期文件。

### 变更

- 工具声明 `outputSchema` 时，`content[].text` 改为一句摘要，完整数据只走 `structuredContent`，消除同一份数据的双份计费；`structuredContent` 本身不变。
- 超大结果不再返回 `structuredContent`，只回信封，避免绕过预算。

### 兼容性

- 纯新增与行为优化，公开 API 不变；`tools/list` 默认多出两个 artifact 工具，可用 `artifact-tools => False` 关闭。

## v1.15.1 — 修复 zef 暂存仓库未被传给子进程

### 修复

- `t/23-generate` 的仓库链序列化补充 `CompUnit::Repository::Staging`。zef 在测试阶段把依赖放进 Staging 仓库，v1.14.1 只传递了 FileSystem / Installation，真实全新机器上仍会报 `Could not find Digest::SHA256::Native`。已在全新 Debian 13 环境用 `zef install .` 实测通过。

### 兼容性

- 仅测试改动，运行时与公开 API 不变。

## v1.15.0 — MCP stdio 传输

### 新增

- `FireFly::MCP::Stdio`：新增 `MCPStdioTransport`，让 `FireFly::MCP` 服务端可通过 STDIN/STDOUT 以 JSON-RPC 2.0 与本地客户端（Claude Desktop、Cursor、MCP Inspector 等）通信，补齐此前只有 HTTP / WebSocket 两种传输的缺口。
  - 传输层只做帧收发，协议语义全部复用 `FireFly::RPC::JSONRPC`，与 HTTP / WS 传输行为一致（批量、通知过滤、`-32700` / `-32601` / `-32602` 错误码同源）。
  - `concurrent` 默认开启（并发读 STDIN），保证 elicitation 等「服务端反向请求 → 等待客户端答复」场景不会因单线程读 STDIN 而死锁；反向请求经 `$ctx.attrs<jsonrpc-outbound>` 注入的 writer 发出。
  - 所有日志走 STDERR，STDOUT 只输出协议行，避免污染管道。
  - `max-line-chars` 默认 8 MiB，超长行按 `-32700` parse error 拒绝而非无限缓冲。
- `bin/firefly-mcp`：stdio 启动入口，接收一个「最后表达式返回 `MCP` 实例」的服务端定义脚本，进程启动后即进入 JSON-RPC 循环。
- `examples/demo-server.raku`：可直接运行的 stdio 示例服务端（工具 `add` / `echo` / `ask-name`，含 resource 与 prompt，演示 elicitation 往返）。
- `t/35-mcp-stdio`（Test 版）与 `t/verify-stdio.raku`（零依赖版，40 项断言，含真实子进程端到端）。

### 兼容性

- 纯新增：既有 `MCP` / `MCPHTTPTransport` / `MCPWebSocketTransport` 的公开 API 与行为不变；不引入任何新依赖。
- `META6.json` 登记 `FireFly::MCP::Stdio` 与 `bin/firefly-mcp`。

## v1.14.1 — 修复全新机器安装时的测试失败

### 修复

- `t/23-generate` 在派生 `raku` 子进程时，把当前仓库链（FileSystem / Installation）序列化进 `RAKULIB` 传递，修复全新机器上依赖尚未安装、仅存在于 zef 暂存仓库时，生成工程无法编译的问题（`Could not find Digest::SHA256::Native`）。

### 兼容性

- 仅测试改动，运行时与公开 API 不变。

## v1.14.0 — GraphQL 改为可选依赖

### 变更

- `GraphQL` 从 `depends` 移出，改为可选依赖：`zef install .` 不再安装或编译 GraphQL，也不再出现其在 6.d 下的前向兼容警告。
- `FireFly::GraphQL` 改为运行时懒加载（`require GraphQL` + 动态符号查找），编译期不再引用 `GraphQL::*` 类型；未安装 GraphQL 时首次使用会报错提示 `zef install GraphQL`。
- `t/28-graphql` 在未安装 GraphQL 时自动 `plan skip-all`；已安装时照常执行。
- `examples/MyApp` 在未安装 GraphQL 时跳过 GraphQL 端点，其余演示功能不受影响。

### 兼容性

- 纯依赖声明调整，公开 API 不变；已安装 GraphQL 的用户行为与 v1.13.0 一致。

## v1.13.0 — 签名 Cookie、CSRF 与内容协商

### 新增

- `FireFly::Cookie`：基于 HMAC-SHA256 的签名 Cookie（`signed-cookie-value` / `verify-signed-cookie`），签名覆盖 Cookie 名与值，常量时间比较；纯复用 `Digest::SHA256::Native` 与 `Base64`，无新增依赖。
- `Context.set-signed-cookie` / `Context.signed-cookie`：读写签名 Cookie，篡改、格式损坏或换名读取返回 `''`。
- `FireFly::Middleware::CSRF`：签名双提交 CSRF 中间件。
  - 安全方法（GET/HEAD/OPTIONS/TRACE）放行并在缺失/损坏时轮换令牌；令牌同时写入 `$ctx.attrs<csrf-token>` 供表单渲染。
  - 非安全方法要求 `X-CSRF-Token` 请求头或 `csrf-token` 表单字段与 Cookie 一致且签名有效，否则返回 `403 application/problem+json`。
  - 支持 `cookie-name` / `header-name` / `form-field` / `except` 路径前缀白名单 / `secure` / `http-only` / `same-site` / `max-age` / `secret`。
- `Context.preferred-type` / `accepts-type`：解析 `Accept` 与 q 值，支持精确、`type/*`、`*/*` 匹配。
- `Context.respond(json => {...}, html => {...}, :default<...>)`：按内容协商选择并执行变体，自动追加 `Vary: Accept`；变体可为零参块或接收 `$ctx` 的块。
- 新增 `t/33-csrf`（10 个子测试）与 `t/34-negotiation`（7 个子测试）。

### 兼容性

- 纯新增：既有 Cookie、中间件与响应助手行为不变。

## v1.12.0 — 路由分组/挂载与静态资源缓存

### 新增

- `App.group($prefix, &body)`：分组回调内注册的路由统一加前缀，支持嵌套；前缀自动补/去斜杠，只影响路径，不改变全局中间件。
- `App.mount($prefix, $sub-app)`：把子应用（含自身中间件与 404 处理）挂到前缀下，任意 HTTP 方法转发；子应用处理期间 `$ctx.path` 改写为去掉前缀的路径，返回后恢复。
  - 精确前缀命中子应用根路由 `/`；`OPTIONS` 交给子应用的方法表回答；挂载路由优先级低于同路径的具体路由。
  - `Router` 支持通配方法路由（内部 `'*'`），用于实现挂载。
- `static-files(max-age => N)`：下发 `Cache-Control: public, max-age=N`。
- `static-files(precompressed => True)`：客户端接受 gzip 且存在更新的同名 `.gz` 时直接返回预压缩文件，带 `Content-Encoding: gzip`、独立 `ETag` 与 `Vary: Accept-Encoding`；`Range` 请求退回原始文件。
- `t/32-router-group` 新增 7 个子测试；`t/10-static` 新增 5 个子测试覆盖缓存头与预压缩。

### 兼容性

- 纯新增：`add` / 现有静态文件行为与响应头不变（不传新参数时不下发 `Cache-Control`）。

## v1.11.0 — gRPC-Web 缓冲式客户端流

### 新增

- `GRPCWeb.add-client-stream($path, &handler)`：注册缓冲式客户端流方法，处理器签名 `-> @messages, $ctx { ... }`。服务端读完整请求体后，把所有数据帧（0..N 条，已逐帧解压）一次性交给处理器；返回值按 `Blob`（一元）或 `Supply`（服务端流）处理。
  - 一元方法仍要求恰好一条消息；`max-message-size` 对客户端流的每一帧分别生效。
  - 标准 gRPC-Web 不支持浏览器端客户端流/双向流，此 API 面向代理或非浏览器客户端；真正逐条交错的双向流在 HTTP/1.1 下无法实现，已在 README 注明。
- `t/26` 增加 4 个子测试，覆盖多消息聚合、空请求、逐帧解压与大小上限、text 模式 + 服务端流响应（共 32 个子测试）。

### 兼容性

- 纯新增 API：`add` 注册的一元/服务端流行为不变。

## v1.10.0 — Redis 会话存储

### 新增

- `FireFly::Session::Redis`：`SessionRedis does SessionStorage`，把会话以 JSON 存放在 Redis，多实例共享同一后端。复用核心 `IO::Socket::INET` 手写 RESP，无第三方依赖。
  - 键名为 `<prefix><id>`，写入用 `SET ... EX ttl`；读取不续期，请求结束写回时续期（与 `SessionStore` 语义一致）。
  - 支持 `password` / `database` / `prefix` / `ttl` 配置；连接失败时丢弃旧连接并重试一次，仍失败则抛错，不静默丢失会话状态。
- `t/31-session-redis`：覆盖读写删除、ttl 过期、写回续期、前缀隔离，以及会话中间件跨存储实例共享；无 Redis 时整组跳过。

### 兼容性

- 纯新增模块：默认 `SessionStore` 行为不变，`session-middleware` 签名不变。

## v1.9.0 — gRPC-Web 响应压缩阈值

### 新增

- `GRPCWeb.new(:gzip-min-size(N))`：响应消息小于 N 字节时跳过 gzip 压缩（二元与流式逐帧判断），避免小消息压缩的 CPU 开销；默认 0 表示不设阈值，行为不变。
- `t/26` 新增“响应压缩阈值”与“流式响应压缩阈值”两个子测试（共 28 个）。

### 兼容性

- 纯新增可选参数，未设置 `gzip-min-size` 时行为与 v1.8.1 完全一致。

## v1.8.1 — 解压改用系统 zlib

### 修复

- `gzip-decompress` 在 Linux 上改为直接 NativeCall 绑定系统 `z` 库（`inflateInit2_` / `inflate` / `inflateEnd`，复用 `Compress::Zlib::Raw` 的 `z_stream` 结构），不再为每个请求启动 `gzip -dc` 子进程；系统 zlib 初始化失败时仍回退外部 `gzip`，Windows 继续使用原生 `inflate`。
- 性能基准（WSL Fedora，4 客户端，一元回显）：请求 + 响应 gzip 的吞吐从外部进程方案的 27.7 req/s（mean 71.87ms）恢复到 208.6（64B）/ 212.7（4KiB）req/s，mean 18.65 / 19.06ms，与未压缩基线 229.1 / 234.7 req/s 接近。

### 兼容性

- 纯实现调整：`gzip-decompress` 签名、返回类型与错误语义不变。

## v1.8.0 — gRPC-Web：deadline 传播与消息压缩

### 新增

- deadline 传播：解析 `grpc-timeout`（`H` / `M` / `S` / `m` / `u` / `n`，最多 8 位整数），把绝对截止时刻与秒数写入 `$ctx.attrs<grpc-deadline>`（`Instant`）/ `$ctx.attrs<grpc-timeout>`；请求到达时已过期或处理器同步执行期间超时返回 4（DEADLINE_EXCEEDED），服务端流到点截断并以 4 收尾；新增导出助手 `grpc-timeout-seconds`。
- 消息压缩：请求按 `grpc-encoding` 解压带 `0x01` 标志的数据帧（当前支持 gzip，解压后按 `max-message-size` 校验）；响应按 `grpc-accept-encoding` 协商 gzip，设置 `grpc-encoding` 并给每条数据帧置 `0x01`；服务端统一声明 `grpc-accept-encoding: identity,gzip`。不支持的编码返回 12（UNIMPLEMENTED），gzip 解压失败返回 13。
- `FireFly::Middleware::Compression` 新增 `gzip-decompress` 并导出 `accepts-gzip`：Linux 复用系统 `gzip -dc`（沿用 v0.12.3 规避原生 `inflate` 的做法），Windows 走原生 `inflate`。

### 变更

- `grpc-web-cors` 放行并暴露 `grpc-encoding` / `grpc-accept-encoding`。
- `t/26` 扩展至 26 个子测试：`grpc-timeout` 单位换算、deadline 传播 / 过期 / 非法 / 流式截断、gzip 请求解压、二进制与 text 响应压缩、服务端流压缩、不支持的编码与坏 gzip。

### 兼容性

- 纯新增：未发送 `grpc-timeout` / `grpc-accept-encoding` 的客户端行为不变；此前被拒绝的压缩请求现在会正常解压处理。

## v1.7.0 — Redis 总线后端

### 新增

- `FireFly::Bus::Redis`：`Bus` 角色的 Redis Pub/Sub 实现 `RedisBus`，使 `WebSocketHub` 等可在多进程 / 多主机间共享广播。
  - 无需第三方模块：核心 `IO::Socket::INET` / `IO::Socket::Async` 手写 RESP 协议。
  - 发布走独立同步连接；订阅用 `PSUBSCRIBE <prefix>*` 在后台异步连接接收，`subscribe` / `unsubscribe` 纯本地操作，无需与服务端往返。
  - 支持 `host` / `port` / `password` / `database` / `prefix` / `reconnect-delay`；断线后自动重连并重新发起模式订阅。
  - `close` 停止后台读循环并释放连接。
- 新增 `t/30-bus-redis`：实现 `Bus` 角色、单总线往返、多订阅者、退订停止投递、前缀隔离、`close` 后停止投递；检测不到 Redis（默认 `127.0.0.1:6379`，可用 `REDIS_HOST` / `REDIS_PORT` 覆盖）时整组跳过。

### 变更

- `META6.json` 新增 `FireFly::Bus::Redis`（无新增第三方依赖）。
- README 补充 Redis 后端用法与 `:prefix` 命名空间隔离说明。

### 兼容性

- 纯新增：未使用 `RedisBus` 的项目行为不变；`Bus` 角色与 `MemoryBus` 未改动。

## v1.6.0 — 多实例扩展：消息总线与会话共享

### 新增

- `FireFly::Bus`：跨进程发布订阅抽象（`publish` / `subscribe` / `unsubscribe` / `subscriber-count` / `close`），消息为字符串，便于 Redis / NATS 等后端原样转发。
- `MemoryBus`：进程内实现，用于单进程、测试与模拟多实例。
- `WebSocketHub` 支持多实例：`new(:$bus, :$node-id, :$channel-prefix)`；房间广播发布到 `firefly:ws:<room>`，其他实例投递给各自节点上的成员。消息带节点标识，发布节点只投递一次；`broadcast` 返回值仍为本节点接收者数量，`send-to` 保持节点内语义。
- 房间订阅按需建立、清空即退订，空闲房间不占用总线订阅。
- `SessionStorage` 角色：`has` / `create` / `load` / `save` / `drop` / `ttl`；`SessionStore` 实现该角色，`session-middleware` 的类型放宽为 `SessionStorage`，可传入 Redis 等共享存储。

### 变更

- 中间件改为从存储 `load` 会话副本并在请求结束后 `save` 写回；单进程行为不变，`SessionStore.get` 仍返回存储引用。
- WebSocket 默认会话 id 带节点前缀（`ws-<node-id>-<序号>`），避免多实例下的 id 冲突，保证跨实例广播的 `except` 语义正确。
- `META6.json` 新增 `FireFly::Bus`（无新增第三方依赖）。
- 新增 `t/29-cluster`：内存总线、跨实例文本/二进制广播、跨实例排除与房间隔离、空房间退订与重新加入、`load`/`save` 语义、共享存储（含自定义 `SessionStorage` 实现）。

### 兼容性

- 既有构造与调用方式不变：未传 `:bus` 时 `WebSocketHub` 行为与 v1.5.0 一致；`SessionStore.new` 默认仍为进程内存储。新的会话写回语义对单进程使用方透明。

## v1.5.0 — GraphQL 工程化：查询限制与持久化查询

### 新增

- `max-depth` / `max-complexity`：查询深度与字段复杂度上限（0 表示不限制），fragment 按展开计入、别名各自计数，超限返回 400 并说明实际值与上限；遍历带 100000 字段硬上限，防止嵌套 fragment 指数展开。
- APQ（自动持久化查询）：读取 `extensions.persistedQuery.sha256Hash`，支持预注册（`:persisted-queries`）、自动登记（`allow-persisted-registration`，默认开启）与 hash-only 执行。
- `persisted-only => True`：生产白名单模式，只接受已注册查询，不自动登记。
- POST 与 GET 均支持 `extensions`；未知 hash 返回 HTTP 200 + `PersistedQueryNotFound`，hash 与查询不匹配返回 400 + `PersistedQueryHashMismatch`。
- 公开 `register-persisted($query)`（返回 sha256）与 `persisted-queries`（注册表快照）。

### 变更

- `META6.json` 新增依赖 `Digest::SHA256::Native`（APQ 哈希）。
- README 补充查询限制与持久化查询用法；`t/28` 新增 6 个子测试（深度、复杂度、APQ 登记/命中/不匹配、白名单、关闭登记、GET extensions）。

### 兼容性

- 新能力均为可选参数，默认行为与 v1.4.0 一致；既有 API 不变。

## v1.4.0 — GraphQL 适配

### 新增

- `FireFly::GraphQL` / `GraphQLService`：基于 `GraphQL:ver<0.6.2+>` 的 GraphQL over HTTP 适配，schema 由 SDL 字符串（`:schema`）或文件（`:schema-file`）提供。
- POST 支持 `application/json`（`query` / `variables` / `operationName`）与 `application/graphql`；GET 支持 `?query=&variables=&operationName=`，且仅允许 query 操作。
- `install($app, :$path('/graphql'))` 默认注册 GET + POST；`allow-get => False` 时只注册 POST，GET 返回 405 + `Allow: POST`。
- 请求校验失败返回 400，不支持的 Content-Type 返回 415，响应体统一为 `{"errors":[{"message":...}]}`；执行错误仍为 HTTP 200，明细在 `errors` 中。
- 适配层对 `GraphQL::Schema` 的执行加锁，规避模块内部 errors / session 状态在并发下相互影响。

### 变更

- `META6.json` 新增依赖 `GraphQL:ver<0.6.2+>`（其自身依赖 `Text::Wrap`，由包管理器自动安装）。
- 示例应用注册 `/graphql`，演示查询、变量与变更。

### 兼容性

- 仅新增模块与示例路由，既有 API 不变；新增 `t/28-graphql` 覆盖 POST / GET、变量、错误语义与真实 HTTP 集成。

## v1.3.0 — WebSocket 房间与广播

### 新增

- `FireFly::WebSocket::Hub` / `WebSocketHub`：会话按房间聚合，支持 `join` / `leave`、`broadcast(Str|Blob, :$room, :$except)`、`send-to`、`count` / `connections` / `rooms` / `members`。
- 会话关闭后自动离开所有房间；显式 `leave` 与自动清理幂等，空房间自动移除。
- 支持显式会话 id（`join(..., id => 'x')`，重复 id 报错）与会话反查（`session-id`）；同一会话可同时加入多个房间。
- 传入 `:metrics` 时维护 `firefly_ws_room_sessions{room}` 仪表。

### 变更

- 示例应用 `/ws` 改用 `WebSocketHub`，支持 `?room=名称` 的房间隔离；`/ws/clients` 返回连接数与房间列表。
- `t/18-ws-broadcast-example` 行为保持；新增 `t/27-ws-hub` 覆盖房间隔离、排除发送者、二进制与自动清理。

### 兼容性

- 仅新增模块与示例改动，`web-socket` / `WebSocketSession` 等既有 API 不变。

## v1.2.0 — MCP 2025-06-18

### 新增

- `completion/complete`：`MCP.completion(&handler)` 注册补全处理器；处理器返回值列表时自动包装为 `completion.values`，也可直接返回含 `completion`（`values` / `total` / `hasMore`）的 Hash。参数缺失返回 `-32602`，未注册处理器返回 `-32601`。
- `initialize` 在协商版本为 `2025-06-18` 且已注册补全处理器时声明 `completions` 能力；低版本不声明。
- 工具 `outputSchema`：`MCP.tool(..., output-schema => %(...))`，`tools/list` 会带出 `outputSchema`；`tools/call` 成功且结果为 Hash / List 时附带 `structuredContent`。
- `elicitation`：`MCP.elicit($ctx, $message, %requested-schema, :$timeout)` 向客户端下发 `elicitation/create` 并返回等待响应的 Promise（`action` / `content`）。
  - 工具处理器声明第二个参数 `$ctx` 即可使用；既有 `-> %args { ... }` 形式不受影响。
  - HTTP 传输经 `GET /mcp` SSE 流下发请求，客户端响应用新的 `POST /mcp`（返回 `202`）回执；WS 传输直接以文本帧下发与回收。
  - `JSONRPC.request-client` / `handle-response` 提供通用的服务端 → 客户端请求与响应配对，超时或出站通道关闭以 `-32603` 结束等待。
- `MCP.elicit-timeout`：默认 60 秒，可按实例覆盖。

### 变更

- WebSocket 传输对每条入站消息改为独立任务分发（`start { ... }`），避免处理器等待客户端响应时阻塞入站 Supply 造成死锁。
- MCP `initialize` 的 `completion/complete` 注册与 `tools/call` 上下文透传对既有行为无影响。

### 兼容性

- 仅新增：`MCP.tool` / `MCP.install` / `JSONRPC` 既有签名与语义不变；`t/06`、`t/19`、`t/22` 覆盖新方法，全量测试通过。

## v1.1.5 — WebSocket 基准

### 新增

- `bench/ws.raku`：自启 WebSocket 回显服务，多客户端并发按 RTT 统计吞吐、带宽与延迟分位，支持文本/二进制帧与负载大小参数，结束时打印 `firefly_ws_*` 指标。

### 文档

- README 新增「WebSocket 基准」章节；ROADMAP 补充该脚本说明。

### 兼容性

- 仅新增脚本与文档，库代码与 API 不变。

## v1.1.4 — 发布身份改用 zef

### 修复

- `META6.json` 的 `auth` 改为 `zef:skyter10086`，与 zef 生态上传账号一致。

### 兼容性

- 仅元数据，库代码与 API 不变。

## v1.1.3 — 发布元信息

### 修复

- `META6.json` 增加 `auth: gitee:skyter10086`，满足 `raku-pm check` / `publish` 的作者身份校验。

### 兼容性

- 仅元数据，库代码与 API 不变。

## v1.1.2 — gRPC-Web 基准

### 新增

- `bench/grpc-web.raku`：自启 gRPC-Web 服务，多客户端并发跑一元回显与服务端流，输出成功/错误数、吞吐与延迟 min/mean/p50/p95/p99/max，结束时打印 `firefly_grpc_*` 指标。
- 支持二进制与 `--text`（base64）两种模式，`--stream-every` / `--payload-size` / `--stream-messages` 可调；text 模式流响应按 padding 边界逐段解码。

### 文档

- README 新增「gRPC-Web 基准」章节；ROADMAP 补充该基准脚本说明。

### 兼容性

- 仅新增脚本与文档，库代码与 API 不变。

## v1.1.1 — gRPC-Web 收尾

### 新增

- `GRPCWeb.new(:max-message-size)`：入站一元消息与服务端流单条消息超限时以 gRPC 状态 8（RESOURCE_EXHAUSTED）结束，流式超限立即停止上游并写 trailer。
- `GRPCError`：处理器主动抛出并指定 `status` / `message`，一元与流式错误都会沿用该状态。
- gRPC-Web 指标（传入 `:metrics` 时启用）：`firefly_grpc_requests_total{method,status}`、`firefly_grpc_request_duration_seconds{method}`、`firefly_grpc_stream_messages_total{method}`。
- `grpc-web-cors`：浏览器场景的 CORS 预设，放行 `content-type` / `x-grpc-web` / `x-user-agent` / `grpc-timeout` 并暴露 `grpc-status` / `grpc-message` / `grpc-status-details-bin`。
- 示例应用新增 `/grpc` 一元回显与服务端流，以及浏览器演示页 `/static/grpc.html`。
- `t/26-grpc-web` 增补消息大小上限、`GRPCError`、指标与 CORS 预设子测试。

### 兼容性

- 纯新增，`GRPCWeb` 既有构造与响应行为不变。

## v1.1.0 — gRPC-Web 适配

### 新增

- `FireFly::GRPC::Web`：gRPC-Web 一元与服务端流适配，protobuf 负载按原始字节透传，不依赖第三方 protobuf 运行时。
- 支持二进制 `application/grpc-web` / `application/grpc-web+proto` 与 base64 文本 `application/grpc-web-text` / `application/grpc-web-text+proto`。
- 响应追加 trailer 帧（`0x80` + `grpc-status` / `grpc-message`）；处理器异常、方法不存在、压缩消息、非法帧分别映射为 gRPC 状态 13 / 12。
- 导出帧助手 `grpc-frame`、`grpc-trailer-frame`、`grpc-parse-frames` 与异常类型 `X::FireFly::GRPC`。
- `t/26-grpc-web` 覆盖帧编解码、一元、文本模式、服务端流、错误状态与真实 HTTP 集成。

### 兼容性

- 纯新增，`docs/RELEASE.md` 第 5 节承诺面内的既有 API 未变更。

## v1.0.0 — API 冻结

### 冻结

- 从本版本起，`docs/RELEASE.md` 第 5 节「承诺面」内的公开 API 按 SemVer 管理：minor / patch 只允许新增，不做破坏性变更。
- 冻结点为当前形态；`0.x` 期间未承诺兼容，历史变更以本文件各版本小节为准。
- 性能不设硬性门槛：README 基准表作为同机回归参考，不作为发版条件。
- 部署定位：Linux + nginx + systemd 为生产主路径；Windows 作为开发与反向代理后的运行环境。

### 检查

- `META6.json` 的 `provides` 与 `lib/` 完全一致；`t/` 全量通过（含 `t/21` / `t/22` 协议一致性用例）。
- 干净前缀 `zef install . --to=...` 安装通过，`use FireFly::App` / `use FireFly::Shutdown` 与 `bin/firefly --help` 可用。

## v0.12.3 — 测试稳定性

### 修复

- `t/12-compression` 在 Linux 上改用系统 `gzip -dc` 解压校验，不再调用 `Compress::Zlib::Raw` 的 `inflate` 系列。Fedora 的 zlib-ng 兼容库与 Cro 已加载的系统 `libz` 同名去重后，`inflate` 调用在个别情况下会直接终止测试进程（无任何报错输出），使 `zef install` 误判 `Testing [FAIL]`。Windows 无 `gzip`，仍走原生解压路径。

## v0.12.2 — 测试稳定性

### 修复

- `t/06-mcp` 的 GET 推送子测试不再依赖心跳帧与推送帧的到达顺序（两者来自不同异步源），并缩短测试用的心跳间隔。此前在较慢或负载较高的环境下会偶发失败，导致 `zef install` 随机报错。

## v0.12.1 — Linux 压缩兼容性修复

### 修复

- gzip 压缩改用 `compress2` 生成 zlib 流后手工封装 gzip 头与 CRC32/ISIZE。部分 Linux 发行版（如 Fedora 45 的 zlib-ng 兼容库）在 Cro 先加载系统 `libz.so.1` 后，`Compress::Zlib::Raw` 自带的同名库被动态链接器去重，`deflateInit2` / `inflateInit2` 返回 -2（`Z_STREAM_ERROR`），导致压缩中间件在 `zef install` 测试中返回 500。
- `t/12-compression` 的解压助手在 `inflateInit2` 失败时回退到系统 `gzip -dc`，兼容上述环境。

## v0.12.0 — 生产化与发布准备

### 新增

- 长连接指标：`firefly_ws_connections`、`firefly_ws_messages_total{direction}`、`firefly_ws_rejected_total{reason}`、`firefly_sse_connections`、`firefly_mcp_sessions{transport}`、`firefly_mcp_messages_total{transport}`、`firefly_mcp_rejected_total{transport,reason}`。
- `FireFly::Shutdown`：`register-shutdown` / `unregister-shutdown` / `run-shutdown-hooks`，供 CLI 与长连接组件协调停机。
- 优雅停机覆盖长连接：WebSocket 以 `1001 server shutdown` 关闭，MCP GET 推送流结束，SSE 由广播终止；CLI 按 `--drain-timeout` 等待排空。
- `bench/soak.raku`：并发 WS 回显、SSE `Last-Event-ID` 续传、MCP 会话建连/调用/推送/DELETE 的长稳脚本。
- `t/24-longlived.rakutest`：长连接停机与指标回落；`t/25-http-body.rakutest`：真实 Cro 服务与客户端下的请求体回归。
- README 新增「优雅停机（长时间连接）」「生产部署」「安全提示」「长稳测试」章节，并更新基准结论表。

### 修复

- 适配层改为每个请求在独立任务中处理（`whenever start { ... }`）。此前在 transform 的 supply 回调里同步读取请求体会阻塞 Cro 的 RequestParser，真实 HTTP 请求的 body 永远读不到，最终等满 `body-timeout` 返回 408。
- `!process` 的各错误分支显式 `return`，避免块尾部 `CATCH` 覆盖返回值导致 408 响应变成 Nil。
- `t/03-app` 适配异步响应，等待首个响应或超时。

### 变更

- META6 版本升至 `0.12.0`，`provides` 补入 `FireFly::Shutdown`。

## v0.11.0 — 项目脚手架与部署模板

### 新增

- `firefly new MyApp`：生成应用模块、启动脚本、静态首页、健康检查、动态路由、自有测试、README、`.gitignore`，以及 `deploy/` 下的 systemd 单元与 nginx 反向代理样例。
- 目标目录已存在且非空时需 `--force`；覆盖只影响模板文件，非模板文件保留。
- `t/23-generate.rakutest` 覆盖生成、校验、`--force` 与生成物编译。

## v0.10.0 — 协议一致性

### 新增

- JSON-RPC 2.0 官方测试向量：位置/命名参数、通知、空批量、全通知批量、非法请求对象、`id: null`、方法不存在、参数非法（`t/21-jsonrpc-conformance.rakutest`）。
- MCP Streamable HTTP 规范清单（`t/22-mcp-http-conformance.rakutest`）：`Origin` 校验（不匹配 403）、`MCP-Protocol-Version` 缺失放行/不支持 400、SSE `id` 与 `Last-Event-ID` 续传、`allow-delete => False` 时 405、`Accept` / `Content-Type` 矩阵。

### 变更

- MCP HTTP POST / GET / DELETE 统一校验版本头与 `Origin`；`Content-Type` 允许带 `charset` 等参数。
