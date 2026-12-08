use lib 'lib';

use Base64;
use Cro::HTTP::Client;
use Cro::HTTP::Server;
use FireFly::App;
use FireFly::GRPC::Web;
use FireFly::Metrics;
use FireFly::Middleware::Compression;

# gRPC-Web 基准：自启本地服务，多客户端并发跑一元回显与服务端流，
# 统计吞吐与延迟分位，结束后打印服务端 gRPC 指标。
#
# 用法：
#   raku -Ilib bench/grpc-web.raku --duration=10 --clients=4
#   raku -Ilib bench/grpc-web.raku --text          # base64 文本模式
#
# 参数：
#   --duration        运行时长（秒），默认 10
#   --clients         并发客户端数，默认 4
#   --port            监听端口，默认 8197
#   --payload-size    一元请求负载字节数，默认 64
#   --stream-messages 每次流式响应的消息条数，默认 10
#   --stream-every    每 N 次一元请求穿插一次流式请求，0 表示不跑流式，默认 10
#   --text            使用 application/grpc-web-text+proto（base64），默认二进制
#   --gzip            协商 gzip 响应压缩（grpc-accept-encoding: gzip）
#   --request-gzip    用 gzip 压缩请求消息（grpc-encoding: gzip）
sub MAIN(Int :$duration = 10,
         Int :$clients = 4,
         Int :$port = 8197,
         Int :$payload-size = 64,
         Int :$stream-messages = 10,
         Int :$stream-every = 10,
         Bool :$text = False,
         Bool :$gzip = False,
         Bool :$request-gzip = False) {

    die '--clients 必须大于 0' unless $clients > 0;
    die '--payload-size 不能为负' if $payload-size < 0;

    my Str $payload = 'x' x $payload-size;
    my Blob $payload-blob = $payload.encode('utf-8');
    my Str $ctype = $text ?? 'application/grpc-web-text+proto' !! 'application/grpc-web+proto';
    my Str $base = "http://127.0.0.1:$port";

    # ---- 服务端 ----

    my $registry = MetricsRegistry.new;
    my $grpc = GRPCWeb.new(metrics => $registry);
    $grpc.add('bench.Echo/Echo', -> Blob $request, $ctx { $request });
    $grpc.add('bench.Echo/Stream', -> Blob $request, $ctx {
        Supply.from-list((1 .. $stream-messages).map({ "msg-$_".encode }));
    });

    my $app = App.new;
    $grpc.install($app, prefix => '/grpc');

    my $server = Cro::HTTP::Server.new(
        host        => '127.0.0.1',
        :$port,
        application => $app.as-transform,
    );
    $server.start;

    my $until = now + $duration;
    my Instant $started = now;

    my Str $mode = $text ?? 'text' !! 'binary';
    $mode ~= '+gzip-req' if $request-gzip;
    $mode ~= '+gzip-resp' if $gzip;
    say "gRPC-Web 基准：$mode 模式，{$clients} 客户端，"
        ~ "{$duration}s，payload {$payload-size}B，流 {$stream-messages} 条，端口 {$port}";

    # 仅声明需要协商的编码，避免在验收阶段改变服务端默认路径。
    my @gzip-headers;
    @gzip-headers.push: 'grpc-accept-encoding' => 'gzip' if $gzip;
    @gzip-headers.push: 'grpc-encoding' => 'gzip' if $request-gzip;

    # 请求压缩：数据帧置 0x01 标志，负载为 gzip 流。
    sub request-frame(Blob $payload --> Blob) {
        $request-gzip ?? grpc-frame(gzip-compress($payload), :flag(0x01)) !! grpc-frame($payload)
    }

    # 响应解压：服务端接受 gzip 时每条数据帧都带 0x01 标志。
    sub data-payload($frame --> Blob) {
        ($frame<flag> +& 0x01) ?? gzip-decompress($frame<data>) !! $frame<data>
    }

    # ---- 客户端 ----

    # 读取 trailer 帧中的 grpc-status；无 trailer 视为异常（返回 -1）
    sub trailer-code(@frames --> Int) {
        my $t = @frames.first({ ($_<flag> +& 0x80) != 0 });
        return -1 unless $t.defined;
        my Str $txt = $t<data>.decode('utf-8');
        return $txt ~~ /'grpc-status:' \s* (\d+)/ ?? $0.Int !! -1;
    }

    # text 模式下服务端把每帧单独 base64 后再拼接，各段自带 padding，
    # 需要按 padding 边界逐段解码再拼回二进制（与流式客户端行为一致）。
    sub decode-text-body(Str $s --> Blob) {
        my Buf $out = Buf.new;
        for $s.trim ~~ m:g/ <[A..Z a..z 0..9 + /]>+ '=' ** 0..2 / -> $m {
            $out.append: decode-base64(~$m, :bin);
        }
        $out
    }

    sub decode-response($res --> Blob) {
        $text ?? decode-text-body($res.body-text.result) !! $res.body-blob.result;
    }

    sub encode-request(Blob $frame) {
        $text ?? encode-base64($frame, :str) !! $frame;
    }

    my &worker = -> Int $id {
        my $client = Cro::HTTP::Client.new;
        my @unary-latency;
        my @stream-latency;
        my Int $unary-ok = 0;
        my Int $unary-err = 0;
        my Int $stream-ok = 0;
        my Int $stream-err = 0;
        my Int $stream-msgs = 0;
        my Int $n = 0;

        while now < $until {
            $n++;

            my Instant $t0 = now;
            my Bool $ok = False;
            try {
                my $res = await $client.post(
                    "$base/grpc/bench.Echo/Echo",
                    content-type => $ctype,
                    headers      => @gzip-headers,
                    body         => encode-request(request-frame($payload-blob)),
                );
                my @frames = grpc-parse-frames(decode-response($res));
                my @data = @frames.grep({ ($_<flag> +& 0x80) == 0 });
                $ok = @data.elems == 1
                    && data-payload(@data[0]) eq $payload-blob
                    && trailer-code(@frames) == 0;
                CATCH { default { $ok = False } }
            }
            if $ok {
                $unary-ok++;
                @unary-latency.push: ((now - $t0) * 1000).Num;
            }
            else {
                $unary-err++;
            }

            if $stream-every > 0 && $n %% $stream-every {
                my Instant $ts = now;
                my Bool $sok = False;
                try {
                    my $res = await $client.post(
                        "$base/grpc/bench.Echo/Stream",
                        content-type => $ctype,
                        headers      => @gzip-headers,
                        body         => encode-request(request-frame(Buf.new)),
                    );
                    my @frames = grpc-parse-frames(decode-response($res));
                    my @data = @frames.grep({ ($_<flag> +& 0x80) == 0 });
                    $sok = @data.elems == $stream-messages && trailer-code(@frames) == 0;
                    CATCH { default { $sok = False } }
                }
                if $sok {
                    $stream-ok++;
                    $stream-msgs += $stream-messages;
                    @stream-latency.push: ((now - $ts) * 1000).Num;
                }
                else {
                    $stream-err++;
                }
            }
        }

        %(
            unary-ok      => $unary-ok,
            unary-err     => $unary-err,
            stream-ok     => $stream-ok,
            stream-err    => $stream-err,
            stream-msgs   => $stream-msgs,
            unary-latency => @unary-latency.List,
            stream-latency => @stream-latency.List,
        )
    };

    my @workers = (^$clients).map({ start { worker($_) } });
    await Promise.allof(@workers);
    my @results = @workers».result;

    my Num $elapsed = (now - $started).Num;
    $server.stop;

    # ---- 汇总 ----

    my Int $unary-ok = 0;
    my Int $unary-err = 0;
    my Int $stream-ok = 0;
    my Int $stream-err = 0;
    my Int $stream-msgs = 0;
    my @unary-latency;
    my @stream-latency;

    for @results -> %r {
        $unary-ok += %r<unary-ok>;
        $unary-err += %r<unary-err>;
        $stream-ok += %r<stream-ok>;
        $stream-err += %r<stream-err>;
        $stream-msgs += %r<stream-msgs>;
        @unary-latency.append: |%r<unary-latency>;
        @stream-latency.append: |%r<stream-latency>;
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
    say '== 一元回显 ==';
    say sprintf('%-12s %d', 'requests', $unary-ok);
    say sprintf('%-12s %d', 'errors', $unary-err);
    say sprintf('%-12s %.1f req/s', 'throughput', $unary-ok / $elapsed);
    my ($min, $mean, $p50, $p95, $p99, $max) = summary(@unary-latency);
    say 'latency ms   min ' ~ fmt($min) ~ '  mean ' ~ fmt($mean) ~ '  p50 ' ~ fmt($p50)
        ~ '  p95 ' ~ fmt($p95) ~ '  p99 ' ~ fmt($p99) ~ '  max ' ~ fmt($max);

    if $stream-every > 0 {
        say '';
        say '== 服务端流 ==';
        say sprintf('%-12s %d', 'streams', $stream-ok);
        say sprintf('%-12s %d', 'messages', $stream-msgs);
        say sprintf('%-12s %d', 'errors', $stream-err);
        say sprintf('%-12s %.1f stream/s', 'throughput', $stream-ok / $elapsed);
        my ($smin, $smean, $sp50, $sp95, $sp99, $smax) = summary(@stream-latency);
        say 'latency ms   min ' ~ fmt($smin) ~ '  mean ' ~ fmt($smean) ~ '  p50 ' ~ fmt($sp50)
            ~ '  p95 ' ~ fmt($sp95) ~ '  p99 ' ~ fmt($sp99) ~ '  max ' ~ fmt($smax);
    }

    say '';
    say "== 服务端指标（{$elapsed.fmt('%.1f')}s） ==";
    say $registry.render.trim;
}
