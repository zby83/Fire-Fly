unit module FireFly::SSE;

use FireFly::Status;
use FireFly::Context;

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
sub sse-response(Context $ctx, Supply $events, Int :$status = 200, Numeric :$keepalive = 0 --> Status) is export {
    $ctx.status = $status;
    $ctx.content-type = 'text/event-stream; charset=utf-8';
    $ctx.header('cache-control', 'no-cache');
    $ctx.header('x-accel-buffering', 'no');

    my &render = -> $e {
        $e ~~ Hash
            ?? sse-event($e<data> // '', event => $e<event>, id => $e<id>, retry => $e<retry>)
            !! sse-event($e.Str)
    };

    # Cro 的流式 body 只接受 Blob，所以统一 encode
    if $keepalive > 0 {
        my $done = Promise.new;
        my $tagged = $events.on-close({ $done.keep });
        $ctx.body = supply {
            whenever $done { done }
            whenever Supply.interval($keepalive) {
                emit ": keepalive\n\n".encode;
            }
            whenever $tagged -> $e {
                emit render($e).encode;
            }
        };
    }
    else {
        $ctx.body = $events.map(&render).map(*.encode);
    }
    Continue
}
