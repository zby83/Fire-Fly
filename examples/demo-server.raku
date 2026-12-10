#| 示例 MCP 服务端定义脚本
#|
#| 约定：本脚本的最后一条表达式返回一个 FireFly::MCP 实例，
#| bin/firefly-mcp 会 EVALFILE 它并以 stdio 传输启动。
#|
#| 回调签名（与 FireFly::MCP 一致）：
#|   tool     -> %args { }        或 -> %args, $ctx { }   // 带 ctx 才能做 elicitation
#|   resource -> $uri { }
#|   prompt   -> %args { }

use FireFly::MCP;

my $mcp = MCP.new(name => 'firefly-demo', version => '0.1.0');

$mcp.tool(
    'add',
    '把两个数字相加',
    %(
        type       => 'object',
        properties => %(
            a => %(type => 'number', description => '第一个加数'),
            b => %(type => 'number', description => '第二个加数'),
        ),
        required => ['a', 'b'],
    ),
    -> %args {
        my Numeric $a = %args<a> // 0;
        my Numeric $b = %args<b> // 0;
        ($a + $b).Str;
    },
);

$mcp.tool(
    'echo',
    '原样返回传入的文本（用于连通性自检）',
    %(
        type       => 'object',
        properties => %(text => %(type => 'string', description => '任意文本')),
        required   => ['text'],
    ),
    -> %args { (%args<text> // '').Str },
);

# 服务端 → 客户端反向请求（elicitation）。stdio 传输默认并发处理入站
# 消息，正是为了让这个 await 期间主循环仍能读到客户端的答复。
$mcp.tool(
    'ask-name',
    '向客户端索取称呼后再打招呼（演示 elicitation）',
    %(type => 'object', properties => %(), required => []),
    -> %args, $ctx {
        my $p = $mcp.elicit(
            $ctx,
            '请告诉我怎么称呼你',
            %(
                type       => 'object',
                properties => %(name => %(type => 'string', description => '称呼')),
                required   => ['name'],
            ),
        );
        my $r = await $p;
        my $name = ($r ~~ Hash) ?? ($r<content><name> // '匿名') !! '匿名';
        "你好，{$name}";
    },
);

$mcp.resource(
    'firefly://about',
    'about',
    -> $uri { "FireFly MCP stdio demo\n" },
    description => '关于本演示服务端',
    mime-type   => 'text/plain',
);

$mcp.prompt(
    'summarize',
    -> %args { "请总结以下内容：\n" ~ (%args<text> // '') },
    description => '生成一个总结用的提示词',
    arguments   => [ %(name => 'text', description => '待总结文本', required => True) ],
);

$mcp;
