unit module FireFly::Middleware::AccessLog;

# 访问日志中间件。
# 用法：$app.intercept('Monitoring', access-log());
#      $app.intercept('Monitoring', access-log(sink => -> Str $line { say $line }));
# 默认写入 $*ERR（立即 flush，重定向到文件时也不会丢行），格式：METHOD /path?query -> status 12.3ms
sub access-log(:$sink = -> Str $line { $*ERR.say($line); $*ERR.flush } --> Callable) is export {
    -> $ctx, &next {
        my $t0 = now;
        my $st;
        my $status;
        try {
            $st = &next($ctx);
            $status = $ctx.status;
            CATCH {
                default {
                    $status = 500;
                    $sink(log-line($ctx, $status, $t0));
                    .rethrow;
                }
            }
        }
        $sink(log-line($ctx, $status, $t0));
        $st
    }
}

sub log-line($ctx, Int $status, $t0 --> Str) {
    my $ms = ((now - $t0) * 1000).round(0.1);
    "{ $ctx.method } { $ctx.original-target } -> { $status } { $ms }ms"
}
