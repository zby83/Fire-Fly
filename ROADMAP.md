# FireFly Roadmap

基线：v1.1.5（2026-12-08 新增 WebSocket 基准脚本）。v0.12.0 阶段的目标是在 v1.0 API 冻结前补齐协议一致性、安全边界、项目脚手架与生产化验证。
范围依据：[开发文档](../Raku-WebFramework-可行性分析.md) 的 M0～M5 与风险登记册。

## 一、对照开发文档的完成情况

| 里程碑 | 状态 | 主要内容 | 版本 |
| --- | --- | --- | --- |
| M1 核心 | 已完成 | Status / Context / Handler / Router（段匹配）/ 洋葱中间件 / 错误边界 | 0.1.0 |
| M2 适配 + HTTP 完整度 | 已完成 | transform、body 上限与读超时、整体超时、静态文件与 Range、CORS、gzip、SSE、优雅停机、keep-alive、TLS | 0.2.0～0.6.0 |
| M3 WebSocket | 已完成 | 握手校验、会话、心跳、背压；示例广播与浏览器演示页 | 0.2.0 / 0.7.0 |
| M4 JSON-RPC + MCP | 已完成 | 批量 / 通知 / 错误码、MCP 工具资源提示词、Streamable HTTP、WebSocket 传输、WS Origin 校验与安全边界、JSON-RPC / MCP HTTP 协议一致性 | 0.2.0～0.10.0 |
| M5 工程化 | 已完成 | 示例应用、CI 双平台、bench / soak 脚本、README、`firefly new` 项目生成器与部署模板、发布文档 | 0.3.0～0.12.0 |

协议一致性测试已在 0.10.0 完成（`t/21`、`t/22`）；Origin 校验与 WebSocket 安全边界在 0.9.0 完成；项目生成器与部署模板在 0.11.0 完成（`firefly new`、`t/23`）；生产化与发布准备在 0.12.0 完成（长连接指标与优雅停机、`t/24`、`t/25`、`bench/soak.raku`、`CHANGELOG.md`、`docs/RELEASE.md`）。v1.0.0 完成 API 冻结：`provides` 与 `lib/` 一致、全量测试（含 `t/21` / `t/22`）通过、干净前缀 `zef install` 验证通过；承诺面见 `docs/RELEASE.md` 第 5 节。

## 二、下一步优先级

### P0 协议一致性（0.10.0 已完成）

- 用 JSON-RPC 2.0 官方测试向量覆盖：位置参数 / 命名参数、通知、空批量、全通知批量、非法请求对象、`id: null`、方法不存在、参数非法。
- MCP Streamable HTTP 规范清单：`Origin` 校验（非法返回 403）、`MCP-Protocol-Version` 缺失与不支持的降级策略、SSE `event id` + `Last-Event-ID` 续传、`DELETE` 不允许时返回 405、`Accept` / `Content-Type` 矩阵、JSON 响应必须声明 `application/json`。
- 在文档中明确：MCP over WebSocket 属扩展传输，不替代标准 Streamable HTTP。

验收：新增 `t/21-jsonrpc-conformance`、`t/22-mcp-http-conformance`，全部通过。

### P0 安全边界（0.9.0 已完成）

- WebSocket `Origin` 校验：`origin-whitelist` 白名单，默认关闭（不配置即不校验）。
- 入站消息大小上限：`max-message-size`，超限按 1009 关闭，协议错误按 1002 关闭。
- MCP WS 会话数上限：`max-sessions`，超限握手前返回 503。
- 已完成：README「安全提示」明确默认绑定 `127.0.0.1`、反向代理头部（`X-Forwarded-*` / `Forwarded`）默认不信任、DNS rebinding 提示。

### P1 生产化（0.12.0 已完成）

- 指标补齐：WS / MCP 连接数、消息数、拒绝数；SSE 订阅数。
- 优雅停机覆盖长连接：主动关闭 WS / SSE 会话并等待排空（`FireFly::Shutdown`、WS 1001、SSE 广播结束、MCP GET 流结束）。
- 基准结论落表：README 已有 FireFly 与 Cro 对照（本机约 3.2k~3.4k rps，p99 < 80ms）；目标 RPS 与 p99 仍待拍板。
- 部署样例：Linux + nginx + systemd，多进程共享端口的说明（Windows 不支持 SO_REUSEPORT）——见 README「生产部署」。
- 长稳脚本：`bench/soak.raku` 覆盖 WS 广播、SSE 订阅与 `Last-Event-ID` 续传、MCP 会话的持续收发与断连重连。

### P1 工程化收尾（0.12.0 已完成）

- `CHANGELOG.md`：按版本汇总变更。
- 发布流程：`zef install` 实际安装验证、标签与 META6 版本一致性检查——见 `docs/RELEASE.md`。
- API 冻结评审：对照 SemVer 列出 v1.0 承诺面与不允许的破坏性变更——见 `docs/RELEASE.md` 第 5 节。

### P2 延后（v1.1+，按需）

- gRPC-Web（一元 + 服务端流）：已完成（v1.1.0，`FireFly::GRPC::Web`、`t/26`）；v1.1.1 补齐消息大小上限、`GRPCError`、指标与 `grpc-web-cors` 预设；`bench/grpc-web.raku` 覆盖一元与流的吞吐、延迟分位及服务端指标校验；v1.8.0 补齐 `grpc-timeout` deadline 传播与 `grpc-encoding` gzip 消息压缩；v1.8.1 将 Linux 解压改为系统 zlib 绑定（失败回退 `gzip -dc`），消除逐请求子进程开销；v1.9.0 新增 `gzip-min-size` 响应压缩阈值。
- GraphQL 可选适配：已完成（v1.4.0，`FireFly::GraphQL`、`t/28`）；验证 `GraphQL:ver<0.6.2+>`（需 `Text::Wrap`）可用，按模块封装 POST / GET、变量与操作名、请求校验与错误语义，执行加锁规避模块内部状态串扰。
- GraphQL 工程化：已完成（v1.5.0）；新增 `max-depth` / `max-complexity` 查询限制与 APQ 持久化查询（预注册、自动登记、`persisted-only` 白名单、GET `extensions`），依赖 `Digest::SHA256::Native`。v1.14.0 起 GraphQL 改为可选依赖，默认不随 FireFly 安装。
- 多实例扩展：已完成（v1.6.0，`FireFly::Bus` + `t/29`）；`Bus` 发布订阅抽象与 `MemoryBus` 实现，`WebSocketHub(:$bus, :$node-id)` 跨实例房间广播（按需订阅、空房间退订、节点内不重复投递），`SessionStorage` 角色使会话可共享（`load` / `save`），外部 Redis / NATS 后端按同一接口实现。Redis 后端已完成（v1.7.0，`FireFly::Bus::Redis` + `t/30`，无第三方依赖、断线自动重连）。
- 路由分组 / 前缀挂载与静态资源缓存：已完成（v1.12.0）；`App.group` 嵌套前缀、`App.mount` 挂载子应用（任意方法、路径改写与恢复），静态文件 `max-age` 与 `.gz` 预压缩（独立 ETag、`Vary`、Range 退回原文件）。
- 安全与协商助手：已完成（v1.13.0）；`FireFly::Cookie` 签名 Cookie（HMAC-SHA256、名称纳入签名、常量时间比较），`FireFly::Middleware::CSRF` 签名双提交防护（安全方法轮换下发、请求头/表单校验、路径豁免），`Context.preferred-type` / `accepts-type` / `respond` 内容协商（q 值、通配、`Vary: Accept`）。
- 模板渲染、静态站点生成等非核心能力：保持不做。

## 三、版本节奏

| 版本 | 主题 | 交付物 / 验收 |
| --- | --- | --- |
| v0.9.0 | WebSocket Origin 校验 + 安全边界 | `t/20-ws-security`；`origin-whitelist`、`max-message-size`、1002/1009 关闭、MCP `max-sessions`；README / 开发文档同步 |
| v0.10.0 | 已完成：协议一致性 | `t/21` JSON-RPC 官方向量、`t/22` MCP Streamable HTTP 规范清单；HTTP 增加 Origin 校验、版本头、SSE 事件 id/续传、`allow-delete` / 405、严格 Content-Type |
| v0.11.0 | 已完成：项目脚手架与部署模板 | `firefly new` 生成标准项目（应用模块、启动脚本、静态页、自有测试、README、.gitignore、systemd / nginx 样例）；`t/23-generate` 覆盖生成、校验、`--force` 与生成物编译 |
| v0.12.0 | 已完成：生产化与发布准备 | 长连接指标与优雅停机、`t/24` / `t/25`、`bench/soak.raku`、基准结论表、`CHANGELOG.md`、`docs/RELEASE.md`（含 `zef install` 验证与 API 冻结清单） |
| v0.12.1 | 已完成：Linux 压缩兼容性 | gzip 改用 `compress2` 封装，修复 zlib-ng 下 `deflateInit2` / `inflateInit2` 返回 -2 |
| v0.12.2 | 已完成：测试稳定性 | `t/06` GET 推送子测试不依赖心跳与推送帧的到达顺序 |
| v0.12.3 | 已完成：测试稳定性 | `t/12` 在 Linux 改用系统 `gzip -dc`，避免原生 `inflate` 偶发终止测试进程 |
| v1.0.0 | 已完成：API 冻结（2026-12-08） | 承诺面按 SemVer 管理；冻结检查全部通过（provides / 全量测试 / 干净前缀安装） |
| v1.1.0 | 已完成：gRPC-Web（2026-12-08） | `FireFly::GRPC::Web` 一元 + 服务端流、二进制 / base64 文本模式、trailer 帧与错误码；`t/26-grpc-web` |
| v1.1.1 | 已完成：gRPC-Web 收尾（2026-12-08） | `max-message-size`（状态 8）、`GRPCError`、gRPC 指标、`grpc-web-cors`、示例 `/grpc` 与 `grpc.html` |
| v1.1.2 | 已完成：gRPC-Web 基准（2026-12-08） | `bench/grpc-web.raku` 覆盖一元与流的吞吐、延迟分位与指标校验，支持二进制 / text 模式 |
| v1.1.3 | 已完成：发布元信息（2026-12-08） | `META6.json` 补充 `auth`，通过 `raku-pm check` 与 `publish` 的作者身份校验 |
| v1.1.4 | 已完成：发布身份（2026-12-08） | `auth` 改为 `zef:skyter10086`，与 zef 上传账号一致 |
| v1.1.5 | 已完成：WebSocket 基准（2026-12-08） | `bench/ws.raku` 覆盖文本/二进制回显的吞吐、带宽、RTT 分位与指标校验 |
| v1.2.0 | 已完成：MCP 2025-06-18（2026-12-08） | `completion/complete` 与 `completions` 能力、工具 `outputSchema` / `structuredContent`、`elicitation`（HTTP SSE 下发 / WS 文本帧、客户端 POST 回执）；`t/06`、`t/19`、`t/22` |
| v1.3.0 | 已完成：WebSocket 房间与广播（2026-12-08） | `WebSocketHub`：房间聚合、广播/排除/定向、二进制、关闭自动清理、`firefly_ws_room_sessions` 指标；示例 `/ws?room=`；`t/27` |
| v1.4.0 | 已完成：GraphQL 适配（2026-12-08） | `FireFly::GraphQL`：SDL 字符串 / 文件、POST JSON 与 `application/graphql`、GET 查询（可关闭）、变量与 operationName、400/405/415 语义、执行加锁；示例 `/graphql`；`t/28` |
| v1.5.0 | 已完成：GraphQL 工程化（2026-12-09） | 查询深度 / 复杂度限制；APQ 持久化查询（预注册、自动登记、`persisted-only` 白名单、GET `extensions`）；`Digest::SHA256::Native`；`t/28` 扩展至 17 个子测试 |
| v1.6.0 | 已完成：多实例扩展（2026-12-09） | `FireFly::Bus` 发布订阅抽象 + `MemoryBus`；`WebSocketHub` 跨实例广播（按需订阅、空房间退订、节点内不重复投递、节点前缀 id）；`SessionStorage` 角色与会话 `load` / `save` 共享存储；`t/29` |
| v1.7.0 | 已完成：Redis 总线后端（2026-12-09） | `FireFly::Bus::Redis`（`RedisBus does Bus`）：Redis Pub/Sub、`PSUBSCRIBE <prefix>*`、断线自动重连、`close` 释放；无第三方依赖；`t/30`（无 Redis 自动跳过） |
| v1.8.0 | 已完成：gRPC-Web 压缩与 deadline（2026-12-09） | `grpc-timeout` 传播（ctx attrs、超时 4、流式截断）、`grpc-encoding` gzip 请求解压与响应协商、`gzip-decompress` 助手；`t/26` 扩展至 26 个子测试 |
| v1.8.1 | 已完成：解压改用系统 zlib（2026-12-09） | Linux 直接绑定系统 zlib `inflate`（复用 `z_stream` 结构），系统不可用时回退 `gzip -dc`；请求 + 响应 gzip 吞吐回升至 ~210 req/s（外部进程方案 27.7 req/s）；`t/12`、`t/26` 通过 |
| v1.9.0 | 已完成：gRPC-Web 响应压缩阈值（2026-12-09） | `GRPCWeb.new(:gzip-min-size(N))` 按消息大小跳过 gzip（一元与流式逐帧）；默认 0 保持原行为；`t/26` 扩展至 28 个子测试 |
| v1.10.0 | 已完成：Redis 会话存储（2026-12-09） | `FireFly::Session::Redis`（`SessionRedis does SessionStorage`）：会话 JSON 存于 Redis、`SET ... EX ttl`、重连重试；`t/31`（无 Redis 自动跳过） |
| v1.11.0 | 已完成：gRPC-Web 缓冲式客户端流（2026-12-09） | `GRPCWeb.add-client-stream`：读完整请求体后把 0..N 条消息交给处理器，返回一元/服务端流；明确不支持双向交错；`t/26` 扩至 32 个子测试 |
| v1.12.0 | 已完成：路由分组/挂载与静态缓存（2026-12-09） | `App.group` 嵌套前缀、`App.mount` 子应用挂载（通配方法、path 改写/恢复、OPTIONS 下沉）；`static-files` 新增 `max-age` 与 `precompressed`（`.gz`、独立 ETag、`Vary`、Range 退回）；`t/32`、`t/10` |
| v1.13.0 | 已完成：签名 Cookie、CSRF 与内容协商（2026-12-09） | `FireFly::Cookie`（HMAC-SHA256、名称参与签名、常量时间比较）、`Context.set-signed-cookie` / `signed-cookie`；`FireFly::Middleware::CSRF`（签名双提交、安全方法轮换、路径豁免、403 problem+json）；`Context.preferred-type` / `accepts-type` / `respond`（q 值、通配、`Vary: Accept`）；`t/33`、`t/34` |
| v1.14.0 | 已完成：GraphQL 改为可选依赖（2026-12-09） | `GraphQL` 移出 `depends`；`FireFly::GraphQL` 运行时懒加载、去编译期类型引用；未安装时 `t/28` 自动跳过、示例跳过端点；`zef install .` 不再编译 GraphQL |
| v1.14.1 | 已完成：修复全新机器安装失败（2026-12-10） | `t/23-generate` 向派生的 `raku` 子进程传递仓库链（`RAKULIB`），修复依赖仅在 zef 暂存仓库时生成工程无法编译 |
| v1.15.0 | 已完成：MCP stdio 传输（2026-12-10） | `FireFly::MCP::Stdio`、`bin/firefly-mcp`、`examples/demo-server.raku`；`t/35-mcp-stdio`、`t/verify-stdio.raku` |
| v1.15.1 | 已完成：修复暂存仓库未传递（2026-12-10） | 仓库链序列化补充 `CompUnit::Repository::Staging`；全新 Debian 13 上 `zef install .` 实测通过 |
| v1.16.0 | 已完成：MCP 结果 Token 预算（2026-12-10） | 大结果落盘 + 信封（`result-max-chars` / `artifact-dir` / `artifact-ttl`）、`read_artifact` / `grep_artifact`、`structuredContent` 双份计费修复；`t/36` |
| v1.16.1 | 已完成：MCP 工具数量硬约束（2026-12-10） | `tool-max`（默认 8，0 不限）、`.tool()` 预检 + `install()` 兜底；错误提示建议拆 server；`t/37` |
| v1.16.2 | 已完成：MCP 工具面 L0 清单化（2026-12-10） | `full-description` 参数、`tools/list` 过滤长描述、自动注册 `firefly://index/tools/<name>` resource；`auto-index-resources` 开关；`t/38` |

## 四、需要拍板的决策

1. **性能目标**：已确认不设硬性门槛（2026-12-08）。同机参考（Windows + Rakudo/MoarVM，oha `-z 8s -c 20`）：`GET /` 3380 rps / p99 68.81ms，`GET /json` 3200 / 69.33ms，`GET /users/{id:int}` 3200 / 75.40ms；Cro::HTTP::Router 原生对照为 2012~2195 rps。该表作为回归基线，不作为发版条件。
2. **部署平台**：已确认以 Linux + nginx + systemd 为生产主路径；Windows 仅作为开发环境或反向代理后的运行环境（无 `SO_REUSEPORT`，只能反向代理分流）。
3. **API 冻结**：已确认于 v1.0.0（2026-12-08）冻结；承诺面见 `docs/RELEASE.md` 第 5 节，此后 minor / patch 只允许新增。
4. **Origin 默认策略**：已确定默认关闭（不配置即不校验，兼容优先）；如需更严格可按路由开启白名单。
