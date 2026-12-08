unit module FireFly::SSE;

use FireFly::Status;
use FireFly::Context;
use FireFly::Metrics;

# 停机广播：run-app 收到停止信号时 emit，所有在途 SSE 流随即 done。
my Supplier $shutdown .= new;

# 主动结束当前所有 SSE 流；返回后各响应流会自行关闭，由 Cro 结束连接。
sub stop-all-sse-streams(--> Nil) is export {
    $shutdown.emit(True);
    Nil
}

# 渲染单个 SSE 事件；data 里的换行会被拆成多条 data: 行
sub sse-event(Str $data, :$event, :$id, :$retry --> Str) is export {
    my $out = '';
    $out ~= "event: $event\n" with $event;
    $out ~= "id: $id\n" with $id;
    $out ~= "retry: $retry\n" with $retry;
    for $data.split("\n", :keep-empty) -> $line {
        $out ~= "data: $line\n";
    }
    $out ~ "\n"
}

# 把 Supply 作为 SSE 流写回。Hash 元素用 { data, event, id, retry } 描述事件，
# 其他元素按 data 处理。:$keepalive（秒）> 0 时定期发送注释行，事件流结束后心跳随之停止。
# :$metrics 可选，记录当前活跃 SSE 流数；停机时由 stop-all-sse-streams 统一结束。
sub sse-response(Context $ctx, Supply $events, Int :$status = 200, Numeric :$keepalive = 0,
                 MetricsRegistry :$metrics --> Status) is export {
    $ctx.status = $status;
    $ctx.content-type = 'text/event-stream; charset=utf-8';
    $ctx.header('cache-control', 'no-cache');
    $ctx.header('x-accel-buffering', 'no');

    my &render = -> $e {
        $e ~~ Hash
            ?? sse-event($e<data> // '', event => $e<event>, id => $e<id>, retry => $e<retry>)
            !! sse-event($e.Str)
    };

    my $metrics-declared = False;
    if $metrics.defined {
        $metrics.gauge('firefly_sse_connections', help => 'Active SSE streams');
        $metrics.inc('firefly_sse_connections');
        $metrics-declared = True;
    }

    my Bool $released = False;
    my &release = -> {
        if !$released {
            $released = True;
            $metrics.dec('firefly_sse_connections') if $metrics-declared;
        }
    };

    # 上游结束信号：on-close 在事件流正常结束或订阅被关闭时都会触发；
    # 回调内只记录结果，不关闭任何 tap（该 Rakudo 版本在回调里关 tap 会崩溃）。
    my $end = Supplier.new;
    my $upstream = $events.on-close({ $end.emit(True) });

    # Cro 的流式 body 只接受 Blob，所以统一 encode。所有订阅都用 whenever：
    # 客户端断开时随 body tap 关闭自动清理，不会残留订阅。
    my $body = supply {
        whenever $shutdown.Supply { release(); done }
        whenever $end.Supply { release(); done }
        whenever $upstream -> $e {
            emit render($e).encode;
        }
        if $keepalive > 0 {
            whenever Supply.interval($keepalive) {
                emit ": keepalive\n\n".encode;
            }
        }
    };

    # 客户端断开时由 on-close 兜底释放活跃流计数。
    $ctx.body = $body.on-close({ release() });
    Continue
}

