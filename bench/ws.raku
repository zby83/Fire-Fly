use lib 'lib';

use Cro::HTTP::Server;
use Cro::WebSocket::Client;
use FireFly::App;
use FireFly::Metrics;
use FireFly::WebSocket;

# WebSocket 基准：自启本地回显服务，多客户端并发发送并按 RTT 统计吞吐与
# 延迟分位，结束后打印服务端 WebSocket 指标。
#
# 用法：
#   raku -Ilib bench/ws.raku --duration=10 --clients=4
#   raku -Ilib bench/ws.raku --binary            # 发送二进制帧
#   raku -Ilib bench/ws.raku --payload-size=1024 --clients=8
#
# 参数：
#   --duration      运行时长（秒），默认 10
#   --clients       并发客户端数，默认 4
#   --port          监听端口，默认 8196
#   --payload-size  每条消息负载字节数，默认 64
#   --binary        发送二进制帧，默认文本帧
sub MAIN(Int :$duration = 10,
         Int :$clients = 4,
         Int :$port = 8196,
         Int :$payload-size = 64,
         Bool :$binary = False) {

    die '--clients 必须大于 0' unless $clients > 0;
    die '--payload-size 不能为负' if $payload-size < 0;

    my Str $payload-str = 'x' x $payload-size;
    my Blob $payload-bin = $payload-str.encode('utf-8');
    my Str $base = "http://127.0.0.1:$port";
    my Str $ws-base = "ws://127.0.0.1:$port";

    # ---- 服务端 ----

    my $registry = MetricsRegistry.new;
    my $app = App.new;
    $app.add('GET', '/ws', -> $ctx {
        web-socket($ctx, -> $s {
            $s.messages.tap: -> $m { $s.send($m) }
        }, metrics => $registry);
    });
    $app.add('GET', '/metrics', -> $ctx { $ctx.text($registry.render) });

    my $server = Cro::HTTP::Server.new(
        host        => '127.0.0.1',
        :$port,
        application => $app.as-transform,
    );
    $server.start;

    my Instant $started = now;
    my $until = now + $duration;

    say "WebSocket 基准：{$binary ?? 'binary' !! 'text'} 模式，{$clients} 客户端，"
        ~ "{$duration}s，payload {$payload-size}B，端口 {$port}";

    # ---- 客户端 ----

    my &worker = -> Int $id {
        my Int $sent = 0;
        my Int $recv = 0;
        my Int $err = 0;
        my Int $connects = 0;
        my Int $reconnects = 0;
        my @latency;

        while now < $until {
            my $conn;
            try {
                $conn = await Cro::WebSocket::Client.new(uri => "$ws-base/ws").connect;
                CATCH { default { $conn = Any } }
            }
            unless $conn.defined {
                $err++;
                sleep 0.2;
                next;
            }
            $connects++;

            my $inbox = Channel.new;
            my $tap = $conn.messages.tap:
                -> $m {
                    my $blob = await $m.body-blob;
                    try $inbox.send($m.is-text ?? $blob.decode('utf-8') !! $blob);
                };

            my Bool $broken = False;
            while now < $until {
                my Instant $t0 = now;
                my Bool $ok = False;
                try {
                    $conn.send($binary ?? $payload-bin !! $payload-str);
                    $sent++;

                    # 等待回显，带 5 秒超时，避免连接异常时一直阻塞
                    my $p = start { $inbox.receive }
                    await Promise.anyof($p, Promise.in(5));
                    if $p.status ~~ Kept {
                        my $got = $p.result;
                        # 客户端收到的是 Buf，与 Blob 做 eqv 会因类型不同而失败，
                        # 这里按字节列表比较内容
                        $ok = $binary
                            ?? ($got ~~ Blob && $got.list eqv $payload-bin.list)
                            !! ($got eq $payload-str);
                    }
                    CATCH { default { $ok = False } }
                }
                if $ok {
                    $recv++;
                    @latency.push: ((now - $t0) * 1000).Num;
                }
                else {
                    $err++;
                    $broken = True;
                    last;
                }
            }

            try { $tap.close }
            try { await $conn.close }
            $reconnects++ if !$broken && now < $until;
        }

        %(
            sent       => $sent,
            recv       => $recv,
            err        => $err,
            connects   => $connects,
            reconnects => $reconnects,
            latency    => @latency.List,
        )
    };

    my @workers = (^$clients).map({ start { worker($_) } });
    await Promise.allof(@workers);
    my @results = @workers».result;

    my Num $elapsed = (now - $started).Num;
    $server.stop;

    # ---- 汇总 ----

    my Int $sent = 0;
    my Int $recv = 0;
    my Int $err = 0;
    my Int $connects = 0;
    my Int $reconnects = 0;
    my @latency;

    for @results -> %r {
        $sent += %r<sent>;
        $recv += %r<recv>;
        $err += %r<err>;
        $connects += %r<connects>;
        $reconnects += %r<reconnects>;
        @latency.append: |%r<latency>;
    }

    # min / mean / p50 / p95 / p99 / max（毫秒）
    sub summary(@samples) {
        return (0, 0, 0, 0, 0, 0) unless @samples;
        my @s = @samples.sort;
        sub pick(Numeric $p) {
            my Int $i = (@s.elems * $p).floor;
            $i = @s.elems - 1 if $i >= @s.elems;
            @s[$i];
        }
        (min(@s), @s.sum / @s.elems, pick(0.50), pick(0.95), pick(0.99), max(@s))
    }

    sub fmt($v) { sprintf('%.2f', $v) }

    say '';
    say '== 回显往返 ==';
    say sprintf('%-12s %d', 'connections', $connects);
    say sprintf('%-12s %d', 'reconnects', $reconnects);
    say sprintf('%-12s %d', 'sent', $sent);
    say sprintf('%-12s %d', 'received', $recv);
    say sprintf('%-12s %d', 'errors', $err);
    say sprintf('%-12s %.1f msg/s', 'throughput', $recv / $elapsed);
    say sprintf('%-12s %.2f MB/s', 'bandwidth', $recv * $payload-size / 1048576 / $elapsed);
    my ($min, $mean, $p50, $p95, $p99, $max) = summary(@latency);
    say 'latency ms   min ' ~ fmt($min) ~ '  mean ' ~ fmt($mean) ~ '  p50 ' ~ fmt($p50)
        ~ '  p95 ' ~ fmt($p95) ~ '  p99 ' ~ fmt($p99) ~ '  max ' ~ fmt($max);

    say '';
    say "== 服务端指标（{$elapsed.fmt('%.1f')}s） ==";
    say $registry.render.trim;
}
