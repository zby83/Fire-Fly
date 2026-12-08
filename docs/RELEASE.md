# 发布流程与 API 冻结评审

适用于 v0.12.0 之后的发布。每次发布按「版本一致性 → 全量测试 → 安装验证 → 提交与标签」顺序执行。

## 1. 版本一致性

发布前确认四处版本号一致：

| 位置 | 要求 |
| --- | --- |
| `META6.json` 的 `version` | 与本次标签一致，例如 `0.12.0` |
| Git 标签 | `v0.12.0`（带 `v` 前缀） |
| `CHANGELOG.md` | 有对应小节，且列出破坏性变更 |
| `README.md` | 若 API 或基准有变化，同步更新 |

同时检查 `META6.json` 的 `provides` 覆盖 `lib/` 下全部 `.rakumod`：

```powershell
$meta = Get-Content META6.json -Raw | ConvertFrom-Json
$missing = Get-ChildItem lib -Recurse -Filter *.rakumod |
    ForEach-Object { $_.FullName.Replace((Get-Location).Path + '\', '').Replace('\', '/') } |
    Where-Object { $meta.provides.PSObject.Properties.Value -notcontains $_ }
if ($missing) { $missing } else { 'provides 完整' }
```

## 2. 全量测试

```powershell
foreach ($t in Get-ChildItem t\*.rakutest | Sort-Object Name) {
    "== $($t.Name)"
    raku -Ilib $t.FullName
    "exit=$LASTEXITCODE"
}
```

要求：全部 `exit=0` 且输出中没有 `FAILED:`。测试会启动本地 Cro 服务并占用随机端口，运行前先结束残留的 `raku.exe`，避免端口冲突。

## 3. `zef install` 安装验证

用临时前缀安装，避免污染本机（`--to` 要求目录已存在）：

```powershell
New-Item -ItemType Directory -Force C:\temp\firefly-install | Out-Null
zef install . --to=C:\temp\firefly-install
$env:RAKULIB = 'inst#C:\temp\firefly-install'
raku -e "use FireFly::App; use FireFly::Shutdown; say 'ok'"
raku C:\temp\firefly-install\bin\firefly.raku --help
```

Linux / WSL 对应写法：

```bash
mkdir -p /tmp/firefly-install
zef install . --to=/tmp/firefly-install
RAKULIB='inst#/tmp/firefly-install' raku -e "use FireFly::App; say 'ok'"
raku /tmp/firefly-install/bin/firefly.raku --help
```

验证点：

- 安装输出中的版本与 `META6.json` 一致，且 `===> Testing [OK]`（`zef install` 会运行 `t/`）。
- `use FireFly::App` / `use FireFly::Shutdown` 可加载。
- `bin/firefly` 已安装，且 `--help` 输出包含 `new`、`--port`、`--drain-timeout` 等参数。
- 清理：删除临时前缀目录即可；若装到系统仓库，用 `zef uninstall FireFly`。

## 4. 提交与标签

```powershell
git add -A
git commit -m "版本升至 0.12.0：生产化与发布准备"
git tag v0.12.0
git push origin main --tags
```

`v1.0.0` 之前允许破坏性变更，但必须在 `CHANGELOG.md` 的对应小节中显式标注；`v1.0.0` 之后按下一节执行。

## 5. API 冻结评审清单（v1.0.0）

v1.0.0 起，下列「承诺面」内的公开 API 按 SemVer 管理：只允许新增，不允许在 minor / patch 中破坏。

### 承诺面

- 模块与导出：`FireFly::App`、`FireFly::Context`、`FireFly::Router`、`FireFly::Status`、`FireFly::Pipeline`、`FireFly::Adapter::Cro`、`FireFly::WebSocket`、`FireFly::SSE`、`FireFly::SSE::Broker`、`FireFly::RPC::JSONRPC`、`FireFly::MCP`、`FireFly::Metrics`、`FireFly::Session`、`FireFly::KeepAlive`、`FireFly::Shutdown`、`FireFly::GRPC::Web`（v1.1.0 新增），以及各 `FireFly::Middleware::*` 的 `is export` 子例程。
- 方法签名：`App.add` / `App.intercept` / `App.as-transform`、`Context` 的请求读取与响应助手、`Router.add`、`JSONRPC.register` / `JSONRPC.handler`、MCP 的 `tool` / `resource` / `prompt` / `install`、SSE 的 `sse-event` / `sse-response`、`SSEBroker.publish` / `subscribe` / `stream`、`web-socket`、`ws-jsonrpc`、`GRPCWeb.add` / `install` / `handler`（`new` 的 `:max-message-size` / `:metrics` / `:metrics-prefix`，v1.1.1 新增）、`GRPCError`、`grpc-web-cors`（v1.1.1 新增）与 `grpc-frame` / `grpc-trailer-frame` / `grpc-parse-frames`。
- CLI：`bin/firefly` 的位置参数与已有命名参数（`--host` / `--port` / `--keep-alive` / `--drain-timeout` 等），`firefly new` 的生成目录结构与 `--force` 语义。
- 协议契约：JSON-RPC 2.0 错误码与响应形状、MCP 版本协商与 `Mcp-Session-Id`、SSE 事件格式与 `Last-Event-ID` 续传、WS 关闭码 1002 / 1009 / 1001。
- 指标名与标签：`firefly_*` 系列的名称、类型与标签键。

### 允许的变更

- 新增模块、导出、方法、可选命名参数、指标、路由助手。
- 新增默认关闭的配置项（例如 `origin-whitelist` 默认空）。
- 内部实现、性能、日志与错误信息文案调整。

### 视为破坏性变更

- 删除或重命名上述模块、导出、方法、命名参数、CLI 参数。
- 修改已有方法的参数顺序、必填性，或改变返回类型。
- 修改协议响应形状、错误码、SSE 事件字段、WS 关闭码语义。
- 重命名或删除 `firefly_*` 指标、改变标签键或类型。
- 将默认关闭的严格校验改为默认开启（例如默认启用 Origin 白名单）。

### 冻结前检查

- [ ] `README.md` 的「核心 API」与「限制」与实现一致。
- [ ] `META6.json` 的 `provides` 与 `lib/` 完全一致，版本为 `1.0.0`。
- [ ] `t/` 全量通过，且 `t/21` / `t/22` 协议一致性用例全部保留。
- [ ] `zef install` 在干净环境安装成功，`use` 与 CLI 均可用。
- [ ] `CHANGELOG.md` 汇总全部破坏性变更，并在 v1.0.0 小节声明冻结范围。
- [ ] `ROADMAP.md` 第四节「需要拍板的决策」中的性能目标、部署平台、冻结时间均已确认。
