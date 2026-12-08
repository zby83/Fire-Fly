unit module FireFly::WebSocket::Hub;

use FireFly::WebSocket;
use FireFly::Metrics;

# WebSocket 房间与广播中心：把会话按房间聚合，提供广播、排除发送者、
# 定向发送与房间统计。会话关闭后自动从所有房间移除。
#
#   my $hub = WebSocketHub.new;
#   $app.add('GET', '/ws', -> $ctx {
#       web-socket($ctx, -> $session {
#           my $id = $hub.join($session, 'lobby');
#           $session.messages.tap: -> $m { $hub.broadcast($m, room => 'lobby', except => $id) };
#       });
#   });
#
# 线程安全：内部 Lock 保护房间表；广播先取快照再发送，避免持锁时被背压阻塞。
class WebSocketHub is export {
    # 未显式指定房间时使用的名称
    has Str $.default-room = 'default';
    # 可选指标注册表：记录每个房间的在线会话数
    has MetricsRegistry $.metrics;

    has Lock $!lock .= new;
    has %!rooms;      # room => { id => session }
    has %!rooms-of;   # id => SetHash[room]
    has %!sessions;   # id => session
    has %!id-of;      # session.WHICH => id
    has SetHash $!watched .= new;   # 已挂接自动清理的 id
    has Int $!seq = 0;

    # 登记会话并加入房间，返回会话 id。*@rooms 为空时加入 default-room。
    # 同一会话重复 join 会复用原 id 并可追加房间；会话关闭时自动 leave。
    method join(WebSocketSession:D $session, *@rooms, Str :$id --> Str) {
        my $self = self;
        my $sid = $!lock.protect: {
            my $existing = %!id-of{$session.WHICH};
            my $sid = $existing // (($id.defined && $id.chars) ?? $id !! ('ws-' ~ (++$!seq)));
            if !$existing.defined && (%!sessions{$sid}:exists) {
                die "duplicate WebSocket session id '$sid'";
            }
            %!sessions{$sid} = $session;
            %!id-of{$session.WHICH} = $sid;

            my @targets = @rooms.elems ?? @rooms.map(*.Str) !! ($!default-room,);
            for @targets -> $room {
                %!rooms{$room}{$sid} = $session;
                (%!rooms-of{$sid} //= SetHash.new).set($room);
                self!sync-metric($room);
            }
            $sid
        };

        # 每个会话只挂一次关闭回调；显式 leave 与自动清理幂等
        my Bool $need-watch = $!lock.protect: {
            my $first = !$!watched{$sid};
            $!watched{$sid} = True;
            $first;
        };
        if $need-watch {
            start {
                await $session.closed-promise;
                $self.leave($session);
            }
        }
        $sid
    }

    # 按 id 离开：:room 指定单个房间，省略则离开全部房间。
    multi method leave(Str:D $id, Str :$room --> Nil) {
        $!lock.protect: {
            my $session = %!sessions{$id};
            return without $session;

            my @targets = $room.defined ?? ($room,) !! (%!rooms-of{$id} // SetHash.new).keys.List;
            for @targets -> $r {
                next unless %!rooms{$r}:exists;
                %!rooms{$r}{$id}:delete;
                %!rooms{$r}:delete unless %!rooms{$r}.elems;
                %!rooms-of{$id}.unset($r) if %!rooms-of{$id}:exists;
                self!sync-metric($r);
            }

            # 已不在任何房间：回收会话登记，等待重新 join
            if !%!rooms-of{$id}.defined || !%!rooms-of{$id}.elems {
                %!rooms-of{$id}:delete;
                %!sessions{$id}:delete;
                %!id-of{$session.WHICH}:delete;
                $!watched{$id}:delete;
            }
        }
    }

    multi method leave(WebSocketSession:D $session, Str :$room --> Nil) {
        my Str $id = $!lock.protect: { %!id-of{$session.WHICH} // Str };
        self.leave($id, :$room) if $id.defined;
    }

    # 向房间广播文本；:except 排除指定会话（常用于把消息转发给其他成员）。返回接收者数量。
    multi method broadcast(Str:D $text, Str :$room, Str :$except --> Int) {
        self!deliver(self!snapshot($room // $!default-room, $except), $text);
    }

    # 向房间广播二进制
    multi method broadcast(Blob:D $data, Str :$room, Str :$except --> Int) {
        self!deliver(self!snapshot($room // $!default-room, $except), $data);
    }

    # 定向发送给单个会话；会话不存在返回 False
    multi method send-to(Str:D $id, Str:D $text --> Bool) {
        self!send-one($id, $text);
    }

    multi method send-to(Str:D $id, Blob:D $data --> Bool) {
        self!send-one($id, $data);
    }

    # 房间在线数；:room 缺省为 default-room
    method count(Str :$room --> Int) {
        $!lock.protect: { (%!rooms{$room // $!default-room} // %()).elems }
    }

    # 所有房间中不重复的会话数
    method connections(--> Int) {
        $!lock.protect: { %!sessions.elems }
    }

    # 当前非空房间名（字典序）
    method rooms(--> List) {
        $!lock.protect: { %!rooms.keys.sort.List }
    }

    # 房间成员 id（字典序）
    method members(Str :$room --> List) {
        $!lock.protect: { (%!rooms{$room // $!default-room} // %()).keys.sort.List }
    }

    # 取会话当前 id；未登记返回空 Str
    method session-id(WebSocketSession:D $session --> Str) {
        $!lock.protect: { %!id-of{$session.WHICH} // Str }
    }

    # 广播快照：锁内取出会话列表，锁外发送
    method !snapshot(Str $room, Str $except --> List) {
        $!lock.protect: {
            my %members = %!rooms{$room} // %();
            %members.keys.grep({ !$except.defined || $_ ne $except })
                    .sort
                    .map({ $_ => %members{$_} })
                    .List
        }
    }

    method !deliver(@targets, $payload --> Int) {
        for @targets -> $pair { $pair.value.send($payload) }
        @targets.elems
    }

    method !send-one(Str $id, $payload --> Bool) {
        my $session = $!lock.protect: { %!sessions{$id} };
        return False without $session;
        $session.send($payload);
        True;
    }

    # 同步房间会话数指标（调用方需持有锁）
    method !sync-metric(Str $room --> Nil) {
        return without $!metrics;
        $!metrics.gauge('firefly_ws_room_sessions', help => 'WebSocket sessions per room');
        $!metrics.set('firefly_ws_room_sessions', (%!rooms{$room} // %()).elems, room => $room);
    }
}
