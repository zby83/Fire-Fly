#| FireFly::MCP::Stdio —— MCP stdio 传输
#|
#| 面向本地 AI 客户端（Claude Desktop / Cursor / Cline / Continue 等）：
#| 由客户端以子进程方式拉起本进程，双方通过 STDIN/STDOUT 逐行收发
#| JSON-RPC 2.0 消息（一行一条，MCP stdio 传输规范）。
#|
#| 设计原则
#|   1. 只做传输，不碰协议：所有 JSON-RPC 语义（方法分发、错误码、
#|      批量语义、通知过滤、服务端反向请求匹配）全部复用
#|      FireFly::RPC::JSONRPC，与 HTTP / WebSocket 传输完全同源。
#|   2. STDOUT 是协议通道：只写 JSON-RPC 消息，一行一条，写完即 flush。
#|      任何日志、启动横幅、警告一律走 STDERR，否则客户端会在第一条
#|      消息后解析失败并断开。
#|   3. 单条消息异常不断连：解析失败、handler die 都只产生一条错误
#|      响应（或日志），主循环继续。
#|   4. 默认并发处理入站消息：MCP 的 elicitation（服务端向客户端发起
#|      请求）需要主循环在等待客户端答复期间继续读 STDIN，同步处理会
#|      直接死锁。

unit module FireFly::MCP::Stdio;

use JSON::Fast;
use FireFly::Context;
use FireFly::MCP;
use FireFly::RPC::JSONRPC;

# 单行消息字符数上限，防御异常客户端撑爆内存；超限按 parse-error 处理
constant DEFAULT-MAX-LINE = 8 * 1024 * 1024;

class MCPStdioTransport is export {
    # 与 MCP 服务端共享的 JSON-RPC 实例；不传则自建
    has JSONRPC $.rpc;

    # 日志前缀，仅作用于 STDERR
    has Str $.label = 'firefly-mcp';

    # 是否并发处理入站消息（elicitation 必需）
    has Bool $.concurrent = True;

    # 单行上限
    has Int $.max-line-chars = DEFAULT-MAX-LINE;

    # 是否把收发的 JSON 打到 STDERR（排障用，生产建议关闭）
    has Bool $.log-traffic = False;

    has Bool $!installed = False;

    submethod TWEAK(--> Nil) {
        $!rpc //= JSONRPC.new;
    }

    # ---------------------------------------------------------------
    # 装配
    # ---------------------------------------------------------------

    # 把 MCP 服务端注册到本传输的 JSON-RPC 实例上，返回自身便于链式调用
    method install(MCP $mcp --> MCPStdioTransport) {
        unless $!installed {
            $mcp.install($!rpc);
            $!installed = True;
        }
        self;
    }

    # install + run 的快捷方式
    method serve(MCP $mcp --> Nil) {
        self.install($mcp);
        self.run;
    }

    # ---------------------------------------------------------------
    # 核心：单行消息处理（纯函数，便于单测）
    # ---------------------------------------------------------------

    # 处理一行输入，返回要写到 STDOUT 的 JSON 文本。
    # 返回空字符串表示本条消息不需要响应（通知、或客户端对本服务端
    # 请求的响应），调用方直接跳过即可。
    method handle-line(Str:D $line, $ctx = Nil --> Str) {
        my Str $text = $line.trim;
        return '' unless $text.chars;

        if $text.chars > $!max-line-chars {
            self!log("单行消息超过 {$!max-line-chars} 字符上限，已拒绝");
            return self!wire-error(-32700, 'Parse error');
        }

        self!log("--> {$text.chars} chars") if $!log-traffic;

        # JSONRPC.handle-payload 已完整覆盖：单条 / 批量 / 通知过滤 /
        # 客户端响应分发 / 解析与校验错误码
        my $reply = $!rpc.handle-payload($text, $ctx);
        return '' without $reply;
        return $reply if $reply ~~ Str;

        my Str $json = '';
        {
            $json = to-json($reply, :!pretty);
            CATCH { default { self!log("响应序列化失败：{ .message }") } }
        }

        unless $json.chars {
            $json = self!wire-error(-32603, 'Internal error');
        }

        self!log("<-- {$json.chars} chars") if $!log-traffic;
        $json;
    }

    # ---------------------------------------------------------------
    # 主循环
    # ---------------------------------------------------------------

    # 阻塞读 STDIN 直到 EOF。EOF 是 MCP stdio 的正常结束方式
    # （客户端关闭管道即表示会话结束），因此不抛异常。
    method run(--> Nil) {
        # Windows 下 STDIO 的默认编码不保证为 UTF-8，显式锁定，
        # 否则含中文的工具描述 / 结果会在客户端侧乱码
        {
            CATCH { default { } }
            $*IN.encoding('utf-8');
            $*OUT.encoding('utf-8');
            $*ERR.encoding('utf-8');
        }

        my Lock $lock .= new;

        # 唯一允许写 STDOUT 的出口；锁保证并发下整行不交错
        my &writer = -> Str:D $json --> Bool {
            my Bool $ok = False;
            $lock.protect: {
                {
                    $*OUT.say($json);
                    $*OUT.flush;
                    $ok = True;
                    CATCH { default { self!log("写 STDOUT 失败：{ .message }") } }
                }
            }
            $ok;
        };

        my $ctx = self!make-context(&writer);

        self!log("stdio ready（label={$!label}，concurrent={$!concurrent}）。"
              ~ "注意：STDOUT 为协议通道，日志仅走 STDERR");

        my @inflight;
        for $*IN.lines -> Str $line {
            if $!concurrent {
                @inflight.push: start { self!pump($line, $ctx, &writer) };
                # 只保留最近 128 个引用，避免长跑进程无界增长；
                # 已完成任务的引用交给调度器回收即可
                @inflight.shift while @inflight.elems > 128;
            }
            else {
                self!pump($line, $ctx, &writer);
            }
        }

        await @inflight if @inflight;
        self!log('STDIN 已关闭，会话结束');
    }

    # ---------------------------------------------------------------
    # 内部
    # ---------------------------------------------------------------

    # 构造与 HTTP/WS 传输同型的 Context，并把出站通道注入 attrs，
    # 使 MCP 的 elicitation 在 stdio 下可用
    method !make-context(&writer --> Context) {
        Context.new(
            attrs => %(
                transport        => 'stdio',
                jsonrpc-outbound => &writer,
            ),
        );
    }

    # 处理一条消息并输出；任何异常都不影响主循环
    method !pump(Str $line, $ctx, &writer --> Nil) {
        my Str $out = '';
        {
            $out = self.handle-line($line, $ctx);
            CATCH { default { self!log("处理消息异常：{ .message }") } }
        }
        return unless $out.chars;
        writer($out);
    }

    method !wire-error(Int $code, Str $message, $id = Any --> Str) {
        to-json(
            %(
                jsonrpc => '2.0',
                id      => $id,
                error   => %( :$code, :$message ),
            ),
            :!pretty,
        );
    }

    method !log(Str $msg --> Nil) {
        {
            $*ERR.say("[{$!label}] {$msg}");
            $*ERR.flush;
            CATCH { default { } }
        }
    }
}
