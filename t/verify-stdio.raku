#!/usr/bin/env raku
#| 零依赖自检脚本（不加载 Test 模块，任何 rakudo 上都能跑出完整报告）
#|
#| 用途：
#|   1. 逐条验证 MCPStdioTransport 的消息处理语义
#|   2. 端到端拉起 bin/firefly-mcp 子进程，通过真实 STDIN/STDOUT 走一遍
#|      握手、通知与工具调用，并检查 STDOUT 未被日志污染
#|
#| 运行：
#|   raku -I lib -I <firefly-lib> t/verify-stdio.raku
#|   可选环境变量：
#|     RAKU_INC="a;b"            追加 -I 路径（如 FireFly 本体的 lib）
#|     RAKU_EXE="C:\rakudo\bin\raku.exe"  指定解释器

use JSON::Fast;
use FireFly::MCP;
use FireFly::MCP::Stdio;

my $root = $?FILE.IO.parent.parent;

my @pass;
my @fail;
sub check(Bool $ok, Str $desc) {
    if $ok { @pass.push($desc); say "  PASS  $desc" }
    else   { @fail.push($desc); say "  FAIL  $desc" }
}
sub section(Str $s) { say "\n== $s ==" }

# =====================================================================
# 一、装配
# =====================================================================
my $mcp = MCP.new(name => 'firefly-test', version => '9.9.9');

$mcp.tool('add', '两数相加', %(type => 'object'),
    -> %args { ((%args<a> // 0) + (%args<b> // 0)).Str });
$mcp.tool('boom', '故意抛错', %(type => 'object'), -> %args { die 'kaboom' });
$mcp.tool('中文工具', '验证中文描述不乱码', %(type => 'object'), -> %args { '中文正常' });
$mcp.resource('firefly://about', 'about', -> $uri { "hello-resource\n" });
$mcp.prompt('p1', -> %args { 'prompt-body' }, description => '演示提示词');

my $t = MCPStdioTransport.new(label => 'verify');
$t.install($mcp);

sub call(Str $json --> Str) { $t.handle-line($json) }
sub rpc(Str $json) { from-json(call($json)) }

# =====================================================================
# 二、协议语义
# =====================================================================
section '握手';
{
    my $r = rpc('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}');
    check $r<jsonrpc> eq '2.0', 'initialize 返回 jsonrpc=2.0';
    check $r<id>.Int == 1, 'initialize 回显 id';
    check $r<result><serverInfo><name> eq 'firefly-test', 'serverInfo.name 正确';
    check $r<result><capabilities><tools>:exists, 'capabilities.tools 存在';
    check $r<result><capabilities><resources>:exists, 'capabilities.resources 存在';
    check $r<result><capabilities><prompts>:exists, 'capabilities.prompts 存在';
}

section '通知与空行';
check call('{"jsonrpc":"2.0","method":"notifications/initialized"}') eq '', '通知无输出';
check call('') eq '', '空行无输出';
check call("   \t ") eq '', '空白行无输出';

section 'tools';
{
    my $r = rpc('{"jsonrpc":"2.0","id":2,"method":"tools/list"}');
    my @n = $r<result><tools>.map(*<name>).sort;
    check @n.elems == 5, 'tools/list 返回 5 个工具（含两个 artifact 工具）';
    check (@n.grep('中文工具')).elems == 1, '中文工具名未乱码';
    check $r<result><tools>[0]<inputSchema>:exists, '工具带 inputSchema';

    my $c = rpc('{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"add","arguments":{"a":40,"b":2}}}');
    check $c<result><content>[0]<text> eq '42', 'tools/call add = 42';
    check !($c<result><isError> // False), '正常调用 isError=false';

    my $e = rpc('{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"boom","arguments":{}}}');
    check ($e<result><isError> // False) == True, 'handler 抛错 isError=true';
    check ($e<result><content>[0]<text> // '').contains('kaboom'), '错误信息回传';
    check $e<id>:exists, '工具错误走 result 而非 JSON-RPC error';
}

section 'resources / prompts';
{
    my $r = rpc('{"jsonrpc":"2.0","id":5,"method":"resources/read","params":{"uri":"firefly://about"}}');
    check $r<result><contents>[0]<text> eq "hello-resource\n", 'resources/read 返回内容';

    my $p = rpc('{"jsonrpc":"2.0","id":6,"method":"prompts/get","params":{"name":"p1"}}');
    check $p<result><messages>.elems > 0, 'prompts/get 返回消息';
}

section '错误路径';
{
    my $r = rpc('{"jsonrpc":"2.0","id":7,"method":"no/such/method"}');
    check $r<error><code>.Int == -32601, '未知方法 -32601';
    check $r<id>.Int == 7, '错误响应回显 id';

    my $p = rpc('this is not json');
    check $p<error><code>.Int == -32700, '非法 JSON -32700';
    check !$p<id>.defined, 'parse-error id 为 null';

    my $q = rpc('{"jsonrpc":"2.0","id":8,"method":"tools/call","params":"not-a-container"}');
    check $q<error><code>.Int == -32602, '非法 params -32602';

    my $b = rpc('[]');
    check $b<error><code>.Int == -32600, '空批量 -32600';
}

section '批量语义';
{
    my $r = from-json(call('[{"jsonrpc":"2.0","id":11,"method":"ping"},{"jsonrpc":"2.0","method":"notifications/initialized"},{"jsonrpc":"2.0","id":12,"method":"ping"}]'));
    check $r.elems == 2, '批量过滤通知，返回 2 条';
    check $r.map({ .<id>.Int }).sort.List eqv (11, 12).List, '批量 id 正确';
}

section '防御';
{
    my $tight = MCPStdioTransport.new(:label<verify>, :max-line-chars(16));
    $tight.install($mcp);
    my $r = from-json($tight.handle-line('{"jsonrpc":"2.0","id":99,"method":"ping"}'));
    check $r<error><code>.Int == -32700, '超长行按 parse-error 拒绝';
}

# =====================================================================
# 三、端到端：真实子进程 stdio
# =====================================================================
section '端到端（子进程 stdio）';
{
    my Str $exe = %*ENV<RAKU_EXE> // 'raku';
    my @inc = "-I{$root.add('lib')}";
    if %*ENV<RAKU_INC> {
        @inc.append: %*ENV<RAKU_INC>.split(';').grep(*.chars).map({ "-I$_" }).Array;
    }

    my @cmd = $exe, |@inc, $root.add('bin/firefly-mcp').Str,
              $root.add('examples/demo-server.raku').Str;

    say '  启动: ' ~ @cmd.join(' ');

    # :w 才能往子进程 STDIN 写入
    my $proc = Proc::Async.new(|@cmd, :w);

    my @out;
    my @err;

    $proc.stderr.lines.tap: -> Str $l { @err.push($l) };

    $proc.stdout.lines.tap: -> Str $l {
        @out.push($l);
        my $m = try from-json($l);
        # 服务端反向请求：模拟客户端接受并给出称呼
        if ($m ~~ Hash) && (($m<method> // '') eq 'elicitation/create') {
            $proc.say(to-json(
                %(
                    jsonrpc => '2.0',
                    id      => $m<id>,
                    result  => %( action => 'accept', content => %( name => '老板' ) ),
                ),
                :!pretty,
            ));
        }
    };

    sub wait-count(Int $n, Numeric $secs = 45 --> Bool) {
        my $t0 = now;
        while @out.elems < $n {
            return False if (now - $t0) > $secs;
            await Promise.in(0.05);
        }
        True;
    }

    my $done = $proc.start;

    $proc.say('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"e2e","version":"1"}}}');
    $proc.say('{"jsonrpc":"2.0","method":"notifications/initialized"}');
    $proc.say('{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"text":"端到端中文"}}}');

    my $ok2 = wait-count(2);
    check $ok2, "握手与 echo 收到 2 条响应（实际 {+@out}）";

    if $ok2 {
        my $init = from-json(@out[0]);
        check $init<id>.Int == 1, '子进程 initialize 回显 id=1';
        check $init<result><serverInfo><name> eq 'firefly-demo', '子进程 serverInfo.name=firefly-demo';

        my $echo = from-json(@out[1]);
        check $echo<id>.Int == 2, '子进程 tools/call 回显 id=2';
        check $echo<result><content>[0]<text> eq '端到端中文', '中文经 stdin/stdout 往返未乱码';
    }

    # elicitation：服务端发请求 → 客户端答复 → 服务端继续
    $proc.say('{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"ask-name","arguments":{}}}');

    my $ok4 = wait-count(4);
    check $ok4, "elicit 往返完成，共收到 {+@out} 条输出";

    if $ok4 {
        my $req = from-json(@out[2]);
        check ($req<method> // '') eq 'elicitation/create', '服务端发出 elicitation/create 反向请求';
        check ($req<id> // '').Str.contains('srv-'), '反向请求使用 srv- 前缀 id';

        my $fin = from-json(@out[3]);
        check $fin<id>.Int == 3, 'elicitation 答复后工具调用正常收尾';
        check ($fin<result><content>[0]<text> // '') eq '你好，老板', '客户端答复内容被工具正确使用';
    }

    $proc.close-stdin;
    await Promise.anyof($done, Promise.in(10));

    check (@err.grep({ .contains('stdio ready') })).elems == 1, '日志走 STDERR 且可见';
    check (@out.grep({ !try { from-json($_); True } // False })).elems == 0, 'STDOUT 每行都是合法 JSON';
}

# =====================================================================
section '汇总';
say "  通过 {+@pass} 项，失败 {+@fail} 项";
if @fail { say '  失败项：'; .say for @fail }

exit(@fail.elems ?? 1 !! 0);
