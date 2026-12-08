unit module FireFly::SSE::Broker;

use FireFly::Status;
use FireFly::Context;
use FireFly::SSE;
use FireFly::Metrics;

# 按主题管理 SSE 订阅者与事件历史，支持重连时按 Last-Event-ID 补发。
# 每个订阅者对应一个无界 Channel：历史补发与实时事件都经同一条通道，
# 保证先后顺序；订阅者的流被关闭时自动从主题中移除。
class SSEBroker is export {
    # 每个主题保留的历史事件数；0 表示不保留历史
    has Int $.history = 128;
    # stream() 的默认心跳间隔（秒）；0 表示不发送心跳
    has Numeric $.keepalive = 0;
    # stream() 透传给 sse-response 的指标注册表（可选）
    has MetricsRegistry $.metrics;

    has %!hist;   # 主题 => 事件 Hash 数组
    has %!seqs;   # 主题 => 已分配的最大事件 id
    has %!subs;   # 主题 => Channel 数组
    has Lock $!lock .= new;

    # 发布事件；未指定 :$id 时按主题分配单调递增 id
    method publish(Str:D $topic, $data, :$event, Str :$id --> Nil) {
        $!lock.protect: {
            my Int $next = (%!seqs{$topic} // 0) + 1;
            my Bool $numeric = $id.defined && $id ne '' && $id ~~ /^\d+$/;
            my Str $eid = ($id.defined && $id ne '') ?? $id !! ~$next;
            %!seqs{$topic} = $numeric && $id.Int > $next ?? $id.Int !! $next;

            my %ev = id => $eid, data => $data;
            %ev<event> = $event if $event.defined;

            if $!history > 0 {
                my @hist := (%!hist{$topic} //= []);
                @hist.push(%ev);
                @hist.shift while @hist.elems > $!history;
            }

            for (%!subs{$topic} // []).list -> $ch {
                next if $ch.closed;
                try $ch.send(%ev);
            }
        }
        Nil
    }

    # 订阅主题。:$last-event-id 为数字时补发其后仍保留的历史事件；
    # 未提供或非数字时不补发，只接收后续实时事件。
    method subscribe(Str:D $topic, Str :$last-event-id --> Supply) {
        my $ch = Channel.new;
        my Str $key = $topic;

        $!lock.protect: {
            with $last-event-id {
                my $t = .trim;
                if $t ~~ /^\d+$/ {
                    my Int $last = $t.Int;
                    for (%!hist{$topic} // []).list -> %ev {
                        my $eid = %ev<id>;
                        next unless $eid.defined && $eid ~~ /^\d+$/;
                        $ch.send(%ev) if $eid.Int > $last;
                    }
                }
            }
            (%!subs{$topic} //= []).push($ch);
        }

        supply {
            whenever $ch.Supply -> $ev { emit $ev }
            CLOSE {
                $ch.close;
                $!lock.protect: {
                    if %!subs{$key}:exists {
                        my @subs := %!subs{$key};
                        my $i = @subs.first($ch, :k);
                        @subs.splice($i, 1) with $i;
                        %!subs{$key}:delete unless @subs.elems;
                    }
                }
            }
        }
    }

    # 把主题事件流转成 SSE 响应；回包时读取请求头 Last-Event-ID
    method stream(Context $ctx, Str:D $topic, Numeric :$keepalive = 0 --> Status) {
        my $events = self.subscribe($topic, last-event-id => $ctx.request-header('last-event-id'));
        my Numeric $ka = $keepalive > 0 ?? $keepalive !! $!keepalive;
        sse-response($ctx, $events, keepalive => $ka, metrics => $!metrics)
    }

    # 当前主题的订阅者数量（主要用于测试与监控）
    method subscriber-count(Str:D $topic --> Int) {
        $!lock.protect: { (%!subs{$topic} // []).elems }
    }
}
