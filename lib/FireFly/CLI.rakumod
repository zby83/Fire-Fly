unit module FireFly::CLI;

use Cro::HTTP::Server;
use FireFly::KeepAlive;
use FireFly::Middleware::AccessLog;
use FireFly::Shutdown;
use FireFly::SSE;

# 启动一个导出 sub app 的 FireFly 应用模块。
# bin/firefly 与生成项目里的 bin/<app> 共用这段逻辑。
sub run-app(
    Str:D $module,                  # 应用模块名，如 MyApp
    Str :$host = '127.0.0.1',
    Int :$port = 3000,
    Bool :$log = True,              # 是否启用访问日志（应用需支持 intercept）
    Numeric :$drain-timeout = 10,   # 收到停止信号后等待在途请求排空的上限（秒）
    Numeric :$keep-alive = 75,      # 空闲连接保持秒数，0 表示每个响应后关闭连接
    Str :$tls-cert,                 # 证书 PEM 路径，与 --tls-key 同时提供即启用 HTTPS
    Str :$tls-key,                  # 私钥 PEM 路径
) is export {
    my $app = load-app($module);

    # 在途请求计数：用于优雅停机时判断是否已排空
    my Int $inflight = 0;
    my Bool $idle-kept = False;
    my $idle = Promise.new;

    my sub request-done(--> Nil) {
        $inflight--;
        if $inflight <= 0 && !$idle-kept {
            $idle-kept = True;
            $idle.keep;
        }
    }

    if $log && $app.can('intercept') {
        $app.intercept('Monitoring', access-log());
    }

    # 只有支持 intercept 的应用才能统计在途请求
    if $app.can('intercept') {
        $app.intercept('Monitoring', sub ($ctx, &next) {
            $inflight++;
            my $st;
            try {
                $st = &next($ctx);
                CATCH {
                    default {
                        request-done();
                        .rethrow;
                    }
                }
            }
            request-done();
            $st
        });
    }

    my $application = $app.can('as-transform') ?? $app.as-transform !! $app;

    die "--tls-cert 与 --tls-key 必须同时提供\n"
        if ($tls-cert.defined xor $tls-key.defined);
    my %tls;
    %tls<certificate-file> = $tls-cert with $tls-cert;
    %tls<private-key-file> = $tls-key with $tls-key;

    # 空闲连接超时（--keep-alive=0 关闭 keep-alive）
    my $ka = KeepAlive.new(:timeout($keep-alive));
    my %server-opts =
        :$host, :$port, :$application,
        :before($ka.request-transform), :after($ka.response-transform);
    %server-opts<ssl> = %tls if %tls;

    my $server = Cro::HTTP::Server.new(|%server-opts);
    $server.start;
    say "listening on {%tls ?? 'https' !! 'http'}://$host:$port";

    # 优雅停机：主动关闭长连接（WebSocket / MCP 流 / SSE），停止接收新连接，
    # 再等待在途请求完成，超时后退出。长连接不关闭时 server.stop 可能一直等不到连接结束。
    my sub shutdown(--> Nil) {
        my $t0 = now;
        say "shutting down, draining up to {$drain-timeout}s";
        my $closing = run-shutdown-hooks();
        stop-all-sse-streams();
        $server.stop;
        my @waits = $closing, Promise.in($drain-timeout);
        @waits.push: $idle if $inflight > 0;
        await Promise.anyof(|@waits);
        my $spent = ((now - $t0) * 10).round / 10;
        if $inflight <= 0 {
            say "stopped in {$spent}s";
        }
        else {
            say "drain timeout reached after {$drain-timeout}s, {$inflight} request(s) still in flight";
        }
    }

    react {
        whenever signal(SIGINT)  { shutdown(); done }
        whenever signal(SIGTERM) { shutdown(); done }
    }
}

sub load-app(Str $module --> Any) {
    require ::($module);
    my $sym = ::($module).WHO<EXPORT>.WHO<DEFAULT>.WHO{'&app'};
    die "module '$module' does not export sub app" unless $sym.defined;
    $sym()
}
