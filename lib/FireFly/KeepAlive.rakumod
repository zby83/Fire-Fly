unit module FireFly::KeepAlive;

use Cro::HTTP::Request;
use Cro::HTTP::Response;
use Cro::Transform;

# 请求进入时取消该连接上一个响应留下的计时器
my class KeepAliveRequestTransform does Cro::Transform {
    has $.owner is required;

    method consumes(--> Cro::HTTP::Request) { Cro::HTTP::Request }
    method produces(--> Cro::HTTP::Request) { Cro::HTTP::Request }

    method transformer(Supply $incoming --> Supply) {
        supply {
            whenever $incoming -> Cro::HTTP::Request $req {
                $!owner.cancel($req.connection);
                emit $req;
            }
        }
    }
}

# 响应发出后登记空闲计时器；timeout 为 0 时直接结束响应流以关闭连接
my class KeepAliveResponseTransform does Cro::Transform {
    has $.owner is required;

    method consumes(--> Cro::HTTP::Response) { Cro::HTTP::Response }
    method produces(--> Cro::HTTP::Response) { Cro::HTTP::Response }

    method transformer(Supply $incoming --> Supply) {
        supply {
            # 计时器到期时通过内部信号结束本连接的响应流，Cro 随后关闭底层 socket
            my $kill = Supplier.new;
            whenever $kill.Supply -> $v { done }

            whenever $incoming -> Cro::HTTP::Response $res {
                if $!owner.timeout <= 0 {
                    if $!owner.keep-alive($res) {
                        $res.append-header('connection', 'close');
                        emit $res;
                        done;
                    }
                    else {
                        emit $res;
                    }
                }
                else {
                    if $!owner.keep-alive($res) {
                        $!owner.arm($res.request.connection, -> { $kill.emit(True) });
                    }
                    emit $res;
                }
                # 上游结束（连接关闭）时同步结束本响应流
                LAST { done }
            }
        }
    }
}

# Keep-Alive 控制：
#   timeout > 0：每个响应发出后开始空闲计时，超过 timeout 秒没有新请求就关闭连接
#   timeout == 0：禁用 keep-alive，每个响应后立即关闭连接
# WebSocket 升级（101 / Upgrade）与 SSE 流式响应不参与计时，避免长连接被误关。
class KeepAlive is export {
    has Numeric $.timeout = 75;

    has Int $!seq = 0;
    # 连接 WHICH => %(token, closer)；token 用于取消后让旧定时器失效
    has %!timers;

    # 当前登记的空闲计时器数量（用于测试与监控）
    method pending(--> Int) { %!timers.elems }

    # 该响应是否可以维持连接；升级与流式响应返回 False
    method keep-alive(Cro::HTTP::Response $res --> Bool) {
        my $req = $res.request;
        return False unless $req.defined;
        return False if $res.status == 101;
        return False if $req.http-version eq '1.0';
        return False if $req.has-header('upgrade') || $res.has-header('upgrade');
        return False if ($req.header('connection') // '').lc.trim eq 'close';
        return False if ($res.header('connection') // '').lc.trim eq 'close';
        my $ct = $res.header('content-type');
        return False if $ct.defined && $ct.Str.lc.starts-with('text/event-stream');
        True
    }

    # 登记（或重置）某个连接的空闲计时器；到期调用 closer 关闭连接
    method arm($conn, &closer --> Nil) {
        return unless $conn.defined;
        my Str $key = $conn.WHICH.Str;
        my Int $token = ++$!seq;
        %!timers{$key} = %( :$token, :&closer );
        Promise.in($!timeout).then({
            with %!timers{$key} {
                if .<token> == $token {
                    %!timers{$key}:delete;
                    .<closer>();
                }
            }
        });
    }

    method cancel($conn --> Nil) {
        return unless $conn.defined;
        %!timers{$conn.WHICH.Str}:delete;
    }

    method request-transform(--> Cro::Transform) {
        KeepAliveRequestTransform.new(:owner(self))
    }

    method response-transform(--> Cro::Transform) {
        KeepAliveResponseTransform.new(:owner(self))
    }
}
