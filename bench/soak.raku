use lib 'lib';

use Cro::HTTP::Client;
use Cro::HTTP::Header;
use Cro::HTTP::Server;
use Cro::WebSocket::Client;
use FireFly::App;
use FireFly::Metrics;
use FireFly::SSE;
use FireFly::SSE::Broker;
use FireFly::WebSocket;
use FireFly::RPC::JSONRPC;
use FireFly::MCP;

# 长稳脚本：自启本地服务，并发运行 WebSocket 回显、SSE 订阅（带
# Last-Event-ID 重连）与 MCP 会话（initialize / tools-call / SSE 流 /
# DELETE 重连），持续收发直到时长结束，最后输出统计与指标。
#
# 用法：
#   raku -Ilib bench/soak.raku --duration=60 --ws-clients=4 --sse-clients=2 --mcp-clients=2
#
# 参数：
#   --duration         运行时长（秒），默认 30
#   --ws-clients       WebSocket 客户端数，默认 4
#   --sse-clients      SSE 客户端数，默认 2
#   --mcp-clients      MCP 客户端数，默认 2
#   --port             监听端口，默认 8199
#   --interval         单客户端发送间隔（秒），默认 0.2
sub MAIN(Int :$duration = 30,
         Int :$ws-clients = 4,
         Int :$sse-clients = 2,
         Int :$mcp-clients = 2,
         Int :$port = 8199,
         Numeric :$interval = 0.2) {

    my $until = now + $duration;
    my $base = "http://127.0.0.1:$port";
    my $ws-base = "ws://127.0.0.1:$port";

    my $lock = Lock.new;
    my %stats =
        'ws-connect'    => 0,
        'ws-reconnect'  => 0,
        'ws-sent'       => 0,
        'ws-received'   => 0,
        'ws-errors'     => 0,
        'sse-connect'   => 0,
        'sse-reconnect' => 0,
        'sse-events'    => 0,
        'sse-gaps'      => 0,
        'sse-errors'    => 0,
        'mcp-sessions'  => 0,
        'mcp-streams'   => 0,
        'mcp-calls'     => 0,
        'mcp-reconnect' => 0,
        'mcp-errors'    => 0;

    my &bump = -> Str $key, Int $n = 1 { $lock.protect: { %stats{$key} += $n } };

    # ---- 服务端 ----

    my $metrics = MetricsRegistry.new;
    my $broker = SSEBroker.new(history => 128, metrics => $metrics);
    my $rpc = JSONRPC.new;
    my $mcp = MCP.new(name => 'firefly-soak', version => '1.0.0');
    $mcp.tool('echo', 'Echo text',
        %( type => 'object', properties => %( text => %(type => 'string') ), required => ['text'] ),
        -> %args { %args<text> // '' });
    $mcp.install($rpc);

    my $app = App.new;
    $app.add('GET', '/ws', -> $ctx {
        web-socket($ctx, -> $s {
            $s.messages.tap: -> $m { $s.send($m) }
        }, metrics => $metrics);
    });
    $app.add('GET', '/sse', -> $ctx { $broker.stream($ctx, 'soak', keepalive => 0) });
    $app.add('GET', '/metrics', -> $ctx { $ctx.text($metrics.render) });

    my $transport = MCPHTTPTransport.new(
        rpc => $rpc, keepalive => 15, history => 128, metrics => $metrics);
    $transport.install($app);

    my $server = Cro::HTTP::Server.new(
        host        => '127.0.0.1',
        :$port,
        application => $app.as-transform,
    );
    $server.start;

    # 服务端持续广播 SSE 事件
    my $publisher = start {
        my $n = 0;
        while now < $until {
            $n++;
            $broker.publish('soak', "tick-$n", event => 'soak');
            sleep 0.2;
        }
    };

    say "长稳开始：时长 {$duration}s，WS {$ws-clients}，SSE {$sse-clients}，MCP {$mcp-clients}，端口 $port";

    # ---- WebSocket 客户端：持续发送 + 定时断开重连 ----

    my &ws-client = -> Int $id {
        while now < $until {
            my $conn;
            try {
                $conn = await Cro::WebSocket::Client.new(uri => "$ws-base/ws").connect;
                CATCH { default { $conn = Any } }
            }
            unless $conn.defined {
                bump('ws-errors');
                sleep 0.5;
                next;
            }
            bump('ws-connect');

            my $inbox = Channel.new;
            my $tap = $conn.messages.tap: -> $m {
                my $blob = await $m.body-blob;
                try $inbox.send($m.is-text ?? $blob.decode('utf-8') !! $blob);
            };

            # 每条连接维持约 3 秒，然后主动断开，触发重连
            my $slot-end = now + 3;
            my $n = 0;
            while now < $until && now < $slot-end {
                $n++;
                try {
                    $conn.send("ws-$id-$n");
                    bump('ws-sent');
                    CATCH { default { bump('ws-errors') } }
                }
                my $p = start { $inbox.receive };
                await Promise.anyof($p, Promise.in(0.5));
                bump('ws-received') if $p.status ~~ Kept;
                sleep $interval;
            }

            try { $tap.close }
            try { await $conn.close }
            bump('ws-reconnect') if now < $until;
        }
    };

    # ---- SSE 客户端：订阅 + Last-Event-ID 断线续传 ----

    my &sse-client = -> Int $id {
        my Str $last-id = '';
        while now < $until {
            my @headers = Cro::HTTP::Header.new(name => 'Accept', value => 'text/event-stream');
            @headers.push: Cro::HTTP::Header.new(name => 'Last-Event-ID', value => $last-id)
                if $last-id ne '';

            my $res;
            try {
                $res = await Cro::HTTP::Client.get("$base/sse", headers => @headers);
                CATCH { default { $res = Any } }
            }
            unless $res.defined {
                bump('sse-errors');
                sleep 0.5;
                next;
            }
            bump('sse-connect');

            my $buf = '';
            my $tap = $res.body-byte-stream.tap: -> $chunk {
                $buf ~= $chunk.decode('utf-8');
                while (my $i = $buf.index("\n\n")) {
                    my $frame = $buf.substr(0, $i);
                    $buf = $buf.substr($i + 2);
                    my %ev;
                    for $frame.lines -> $line {
                        if $line ~~ /^ 'data:' \s* (.*)/ { %ev<data> = ~$0 }
                        elsif $line ~~ /^ 'id:' \s* (.*)/ { %ev<id> = ~$0 }
                    }
                    next unless %ev<data>:exists;
                    bump('sse-events');
                    with %ev<id> {
                        my Int $cur = $_.Int;
                        if $last-id ne '' && $cur > $last-id.Int + 1 {
                            bump('sse-gaps', $cur - $last-id.Int - 1);
                        }
                        $last-id = ~$cur;
                    }
                }
            };

            # 订阅维持 3 秒后断开，用 Last-Event-ID 续传
            my $slot-end = now + 3;
            sleep 0.1 while now < $until && now < $slot-end;
            try { $tap.close }
            bump('sse-reconnect') if now < $until;
        }
    };

    # ---- MCP 客户端：建会话 / 调用工具 / 读 SSE 流 / DELETE 重连 ----

    my constant $BOTH = 'application/json, text/event-stream';
    my constant $INIT = q|{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"soak","version":"1.0"}}}|;
    my constant $CALL = q|{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"echo","arguments":{"text":"soak"}}}|;

    my &mcp-client = -> Int $id {
        while now < $until {
            my Str $sid = '';
            try {
                my $res = await Cro::HTTP::Client.post("$base/mcp",
                    headers => [
                        Cro::HTTP::Header.new(name => 'Accept', value => $BOTH),
                        Cro::HTTP::Header.new(name => 'Content-Type', value => 'application/json'),
                    ],
                    body => $INIT,
                );
                $sid = ~$res.header('mcp-session-id') if $res.header('mcp-session-id').defined;
                CATCH { default { $sid = '' } }
            }
            unless $sid.chars {
                bump('mcp-errors');
                sleep 0.5;
                next;
            }
            bump('mcp-sessions');

            try {
                my $r = await Cro::HTTP::Client.post("$base/mcp",
                    headers => [
                        Cro::HTTP::Header.new(name => 'Accept', value => $BOTH),
                        Cro::HTTP::Header.new(name => 'Content-Type', value => 'application/json'),
                        Cro::HTTP::Header.new(name => 'Mcp-Session-Id', value => $sid),
                    ],
                    body => $CALL,
                );
                bump('mcp-calls') if $r.defined;
                CATCH { default { bump('mcp-errors') } }
            }

            # 打开 GET SSE 流，维持一小段时间后关闭
            try {
                my $res = await Cro::HTTP::Client.get("$base/mcp",
                    headers => [
                        Cro::HTTP::Header.new(name => 'Accept', value => 'text/event-stream'),
                        Cro::HTTP::Header.new(name => 'Mcp-Session-Id', value => $sid),
                    ]);
                my $tap = $res.body-byte-stream.tap: -> $chunk { };
                bump('mcp-streams');
                sleep 1.5;
                try $tap.close;
                CATCH { default { bump('mcp-errors') } }
            }

            # DELETE 结束会话，进入下一轮重连
            try {
                await Cro::HTTP::Client.request('DELETE', "$base/mcp",
                    headers => [ Cro::HTTP::Header.new(name => 'Mcp-Session-Id', value => $sid) ]);
                CATCH { default { bump('mcp-errors') } }
            }
            bump('mcp-reconnect') if now < $until;
        }
    };

    # ---- 并发运行 ----

    my @workers;
    for ^$ws-clients  -> $i { @workers.push: start { ws-client($i) } }
    for ^$sse-clients -> $i { @workers.push: start { sse-client($i) } }
    for ^$mcp-clients -> $i { @workers.push: start { mcp-client($i) } }

    await Promise.allof(@workers);
    await $publisher;
    $server.stop;

    # ---- 统计输出 ----

    say '';
    say '== 客户端统计 ==';
    $lock.protect: {
        for <ws-connect ws-reconnect ws-sent ws-received ws-errors
             sse-connect sse-reconnect sse-events sse-gaps sse-errors
             mcp-sessions mcp-streams mcp-calls mcp-reconnect mcp-errors> -> $k {
            say sprintf('%-14s %d', $k, %stats{$k});
        }
    }
    say '';
    say '== 结束时的服务端指标 ==';
    say $metrics.render.trim;
}
