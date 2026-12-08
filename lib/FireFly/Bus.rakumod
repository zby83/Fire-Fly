unit module FireFly::Bus;

# 消息总线：供多实例部署时跨进程 / 跨节点发布订阅。
# 负载统一为字符串（FireFly 内部使用 JSON 信封），便于 Redis / NATS 等后端原样转发；
# 具体后端只需实现 Bus 角色即可替换 MemoryBus。
role Bus is export {
    # 发布一条消息；无订阅者时直接丢弃
    method publish(Str:D $channel, Str:D $payload --> Nil) { ... }
    # 订阅频道，返回可用于 unsubscribe 的凭据
    method subscribe(Str:D $channel, &handler --> Any) { ... }
    # 取消订阅；凭据无效时静默忽略
    method unsubscribe(Str:D $channel, $token --> Nil) { ... }
    # 当前频道的订阅者数量（测试与监控用）
    method subscriber-count(Str:D $channel --> Int) { ... }
    # 释放所有订阅
    method close(--> Nil) { ... }
}

# 进程内总线：仅用于单进程、测试与模拟多实例。
# 处理器在 publish 调用线程内同步执行，处理器自身应避免长时间阻塞。
class MemoryBus does Bus is export {
    has Lock $!lock .= new;
    has %!subs;        # channel => { token => &handler }
    has Int $!seq = 0;
    has Bool $!closed = False;

    method subscribe(Str:D $channel, &handler --> Str) {
        my Str $token = 'sub-' ~ (++$!seq);
        $!lock.protect: {
            (%!subs{$channel} //= %{}){$token} = &handler;
        }
        $token
    }

    method unsubscribe(Str:D $channel, $token --> Nil) {
        $!lock.protect: {
            with %!subs{$channel} {
                .{$token}:delete if .{$token}:exists;
                %!subs{$channel}:delete unless .elems;
            }
        }
        Nil
    }

    method publish(Str:D $channel, Str:D $payload --> Nil) {
        my @handlers = $!lock.protect: {
            $!closed ?? () !! (%!subs{$channel} // %{}).values.List
        };
        for @handlers -> &handler {
            try handler($payload);
        }
        Nil
    }

    method subscriber-count(Str:D $channel --> Int) {
        $!lock.protect: { (%!subs{$channel} // %{}).elems }
    }

    method close(--> Nil) {
        $!lock.protect: {
            $!closed = True;
            %!subs = %();
        }
        Nil
    }
}
