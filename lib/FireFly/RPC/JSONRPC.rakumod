unit module FireFly::RPC::JSONRPC;

use JSON::Fast;
use FireFly::Status;
use FireFly::Context;
use FireFly::Metrics;
use FireFly::WebSocket;

# 处理器可以抛出它来返回自定义错误码
class JSONRPCError is Exception is export {
    has Int $.code is required;
    has Str $.message is required;
    has $.data;
}

class JSONRPC is export {
    my %ERROR =
        parse-error      => -32700,
        invalid-request  => -32600,
        method-not-found => -32601,
        invalid-params   => -32602,
        internal-error   => -32603;

    has %.methods;

    # 服务端 → 客户端请求（MCP elicitation 等）的等待表与超时
    has %!pending;
    has Lock $!pending-lock .= new;
    has Int $!seq = 0;
    has Numeric $.request-timeout = 60;

    method register(Str:D $name, &code --> Nil) {
        die "duplicate JSON-RPC method '$name'" if %!methods{$name}:exists;
        %!methods{$name} = &code;
    }

    method method-names(--> List) { %!methods.keys.sort.List }

    # 发起服务端 → 客户端请求并返回 Promise：客户端回 result 时 keep，回 error 或超时 break。
    # 传输层需在 $ctx.attrs<jsonrpc-outbound> 注入 -> Str $json --> Bool 的发送器。
    method request-client($ctx, Str:D $method, $params = Nil, Numeric :$timeout --> Promise) {
        my $sender = $ctx.defined ?? $ctx.attrs<jsonrpc-outbound> !! Nil;
        die 'request-client requires a context with jsonrpc-outbound' without $sender;

        my $id = 'srv-' ~ (++$!seq);
        my $promise = Promise.new;
        $!pending-lock.protect: { %!pending{$id} = $promise };

        my %msg = jsonrpc => '2.0', id => $id, method => $method;
        %msg<params> = $params if $params.defined;
        my $sent = try { $sender(to-json(%msg, :!pretty)) };
        unless $sent {
            $!pending-lock.protect: { %!pending{$id}:delete };
            $promise.break(JSONRPCError.new(:code(-32603), :message('outbound channel closed')));
            return $promise;
        }

        my $limit = $timeout // $!request-timeout;
        if $limit > 0 {
            Promise.in($limit).then: {
                my $pending = $!pending-lock.protect: {
                    my $found = %!pending{$id};
                    %!pending{$id}:delete if $found.defined;
                    $found;
                };
                $pending.break(JSONRPCError.new(:code(-32603), :message('timeout'))) with $pending;
            }
        }
        $promise;
    }

    # 处理客户端返回的响应（无 method，带 id 与 result/error）；未匹配到等待中的请求返回 False
    method handle-response($msg --> Bool) {
        return False unless $msg ~~ Hash;
        my $id = $msg<id>;
        return False unless $id.defined;

        my $promise = $!pending-lock.protect: {
            my $found = %!pending{$id};
            %!pending{$id}:delete if $found.defined;
            $found;
        };
        return False without $promise;

        if $msg<error>:exists {
            my %e = $msg<error> ~~ Hash ?? $msg<error> !! %();
            my $code = (%e<code> ~~ Numeric) ?? %e<code>.Int !! %ERROR<internal-error>;
            $promise.break(JSONRPCError.new(
                :$code,
                :message(((%e<message> // 'Client error') ~ '')),
                :data(%e<data>),
            ));
        }
        else {
            $promise.keep($msg<result>);
        }
        True;
    }

    # 返回可直接交给 App.add('POST', '/rpc', $rpc.handler) 的处理器
    method handler(--> Callable) {
        my $self = self;
        sub ($ctx) {
            my $out = $self.handle-payload($ctx.body-text, $ctx);
            return $ctx.text('', :status(202)) unless $out.defined;
            $ctx.json($out)
        }
    }

    # 纯协议层：JSON 文本进，Hash/List（或 Nil=无需响应）出
    method handle-payload(Str $json, $ctx = Nil --> Any) {
        my $data;
        my $parsed = False;
        try {
            $data = from-json($json);
            $parsed = True;
        }
        return self!error(Any, %ERROR<parse-error>, 'Parse error') unless $parsed;

        if $data ~~ Positional {
            return self!error(Any, %ERROR<invalid-request>, 'Invalid Request')
                if $data.elems == 0;
            my @out;
            for @$data -> $item {
                my $r = self!handle-one($item, $ctx);
                @out.push: $r if $r.defined;
            }
            return @out.elems ?? @out.Array !! Nil;
        }

        self!handle-one($data, $ctx)
    }

    method !handle-one($req, $ctx) {
        return self!error(Any, %ERROR<invalid-request>, 'Invalid Request')
            unless $req ~~ Hash;

        my %r = $req;
        return self!error(Any, %ERROR<invalid-request>, 'Invalid Request')
            unless (%r<jsonrpc> ~~ Str) && %r<jsonrpc> eq '2.0';

        # 客户端对本服务端所发请求的响应（MCP elicitation 等）：无 method，有 id 与 result/error
        if !(%r<method>:exists) && (%r<id>:exists)
           && ((%r<result>:exists) || (%r<error>:exists)) {
            self.handle-response(%r);
            return Nil;
        }

        my $method = (%r<method> ~~ Str) ?? %r<method> !! '';
        return self!error(Any, %ERROR<invalid-request>, 'Invalid Request')
            unless $method.chars;

        my Bool $has-id = %r<id>:exists;
        my $id = %r<id>;
        if $has-id && $id.defined
           && !($id ~~ Str) && !(($id ~~ Numeric) && !($id ~~ Bool)) {
            return self!error(Any, %ERROR<invalid-request>, 'Invalid Request');
        }

        if (%r<params>:exists)
           && !(%r<params> ~~ Positional) && !(%r<params> ~~ Associative) {
            return $has-id
                ?? self!error($id, %ERROR<invalid-params>, 'Invalid params')
                !! Nil;
        }

        my $handler = %!methods{$method};
        unless $handler.defined {
            return $has-id
                ?? self!error($id, %ERROR<method-not-found>, 'Method not found')
                !! Nil;
        }

        my $params = %r<params>;
        my $result;
        my $failed = False;
        my $err;
        try {
            $result = $handler($params, $ctx);
            CATCH {
                default {
                    $failed = True;
                    $err = $_;
                }
            }
        }

        if $failed {
            return Nil unless $has-id;
            return self!error($id, $err.code, $err.message, $err.data)
                if $err ~~ JSONRPCError;
            return self!error($id, %ERROR<internal-error>, 'Internal error', $err.message);
        }

        return Nil unless $has-id;
        %(jsonrpc => '2.0', id => ($id.defined ?? $id !! Any), result => $result)
    }

    method !error($id, Int $code, Str $message, $data = Nil --> Hash) {
        my %err = code => $code, message => $message;
        %err<data> = $data if $data.defined;
        %(jsonrpc => '2.0', id => ($id.defined ?? $id !! Any), error => %err);
    }
}

# JSON-RPC over WebSocket：把当前请求升级为 WS，每条文本帧交给 handle-payload，
# 有响应则回发 JSON 文本；通知（无 id）不回复。:&on-session 在连接建立时回调，
# 可用于服务端主动推送（session.send）。并透传 Origin 白名单与消息大小上限。
# :&on-message 在每条文本帧解析前回调，便于按传输层补充计数；:$metrics 透传给 web-socket。
sub ws-jsonrpc(Context $ctx, JSONRPC:D $rpc, Numeric :$heartbeat = 0,
                :@origin-whitelist, Int :$max-message-size = 0,
                :&on-session, :&on-message,
                MetricsRegistry :$metrics --> Status) is export {
    web-socket($ctx, -> $session {
        # 服务端 → 客户端请求通道（MCP elicitation 等）
        $ctx.attrs<jsonrpc-outbound> = -> Str $json { $session.send($json); True };
        &on-session($session) if &on-session.defined;

        $session.messages.tap: -> $m {
            if $m ~~ Str {
                # 每条消息独立处理：处理器内可能等待客户端响应（elicitation），
                # 若同步阻塞会卡住入站 Supply，导致响应无法被接收。
                start {
                    &on-message($m) if &on-message.defined;
                    my $out = $rpc.handle-payload($m, $ctx);
                    $session.send(to-json($out, :!pretty)) if $out.defined;
                }
            }
        };
    }, heartbeat => $heartbeat, origin-whitelist => @origin-whitelist,
       max-message-size => $max-message-size, :$metrics)
}
