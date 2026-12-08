unit module FireFly::Middleware::Metrics;

use FireFly::Status;
use FireFly::Metrics;

# 请求指标中间件：请求计数、在途数与耗时直方图。
# 用法：$app.intercept('Monitoring', metrics($registry));
sub metrics(MetricsRegistry $registry, Str :$prefix = 'firefly' --> Callable) is export {
    my Str $requests = "{$prefix}_requests_total";
    my Str $duration = "{$prefix}_request_duration_seconds";
    my Str $inflight = "{$prefix}_inflight_requests";

    $registry.counter($requests, help => 'HTTP requests by method and status');
    $registry.histogram($duration, help => 'HTTP request duration in seconds');
    $registry.gauge($inflight, help => 'In-flight HTTP requests');

    -> $ctx, &next {
        my $t0 = now;
        $registry.inc($inflight);
        my $st;
        try {
            $st = &next($ctx);
            CATCH {
                default {
                    $registry.dec($inflight);
                    $registry.inc($requests, method => $ctx.method, status => '500');
                    $registry.observe($duration, now - $t0, method => $ctx.method, status => '500');
                    .rethrow;
                }
            }
        }
        $registry.dec($inflight);
        $registry.inc($requests, method => $ctx.method, status => ~$ctx.status);
        $registry.observe($duration, now - $t0, method => $ctx.method, status => ~$ctx.status);
        $st
    }
}

# 暴露 Prometheus 文本格式的处理器，可直接 $app.add('GET', '/metrics', metrics-endpoint($registry))
sub metrics-endpoint(MetricsRegistry $registry --> Callable) is export {
    -> $ctx {
        $ctx.status = 200;
        $ctx.content-type = 'text/plain; version=0.0.4; charset=utf-8';
        $ctx.body = $registry.render;
        Continue
    }
}
