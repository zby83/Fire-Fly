unit module FireFly::MCP;

use JSON::Fast;
use FireFly::Status;
use FireFly::Context;
use FireFly::RPC::JSONRPC;

# 最小可用的 MCP 服务端：把 MCP 方法注册进 JSON-RPC 注册表，
# 复用单条/批量/通知/错误码等全部协议管线（Streamable HTTP，JSON 回复）。
class MCP is export {
    has Str $.name = 'firefly';
    has Str $.version = '0.1.0';

    has @!tools;
    has %!tool-handlers;

    my @SUPPORTED = <2025-06-18 2025-03-26 2024-11-05>;

    method tool(Str:D $name, Str:D $description, %input-schema, &handler --> Nil) {
        die "duplicate MCP tool '$name'" if %!tool-handlers{$name}:exists;
        %!tool-handlers{$name} = &handler;
        @!tools.push: %(
            name        => $name,
            description => $description,
            inputSchema => %input-schema,
        );
    }

    method install(JSONRPC $rpc --> Nil) {
        my $self = self;
        $rpc.register('initialize', -> $params, $ctx { $self!initialize($params) });
        $rpc.register('notifications/initialized', -> $params, $ctx { Nil });
        $rpc.register('ping', -> $params, $ctx { %() });
        $rpc.register('tools/list', -> $params, $ctx { %( tools => @!tools.Array ) });
        $rpc.register('tools/call', -> $params, $ctx { $self!tools-call($params) });
    }

    method !initialize($params) {
        my $requested = ($params ~~ Hash) ?? $params<protocolVersion> !! Nil;
        my $version = ($requested ~~ Str) && @SUPPORTED.grep(* eq $requested)
            ?? $requested
            !! @SUPPORTED[0];
        %(
            protocolVersion => $version,
            capabilities    => %( tools => %() ),
            serverInfo      => %( name => $!name, version => $!version ),
        )
    }

    method !tools-call($params) {
        my %p = ($params ~~ Hash) ?? $params !! %();
        my $name = (%p<name> ~~ Str) ?? %p<name> !! '';
        die JSONRPCError.new(:code(-32602), :message('Invalid params'),
                             :data('tool name is required'))
            unless $name.chars;

        my $handler = %!tool-handlers{$name};
        die JSONRPCError.new(:code(-32602), :message('Invalid params'),
                             :data("unknown tool '$name'"))
            unless $handler.defined;

        my $args = %p<arguments> // %();
        my $result;
        my $is-error = False;
        try {
            $result = $handler($args);
            CATCH {
                default {
                    $is-error = True;
                    $result = .message;
                }
            }
        }

        my $text = ($result ~~ Str) ?? $result !! to-json($result, :!pretty);
        %(
            # 注意：数组构造器会把 Hash 展开成 Pair，尾逗号用于保留单个 Hash 元素
            content => [ %(type => 'text', text => $text), ],
            isError => $is-error,
        )
    }
}

# MCP Streamable HTTP 传输层：
#   POST   /mcp  JSON-RPC（initialize 时下发 Mcp-Session-Id）
#   GET    /mcp  SSE 服务端推送流（心跳 + send() 写入的消息）
#   DELETE /mcp  终止会话
# 所有 /mcp 请求都校验 Accept；除 initialize 外均要求有效会话。
class MCPHTTPTransport is export {
    has JSONRPC $.rpc is required;
    has Str $.path = '/mcp';
    # 心跳间隔（秒）；<= 0 关闭心跳
    has Numeric $.keepalive = 15;
    has Bool $.require-session = True;

    my @PROTOCOL = <2025-06-18 2025-03-26 2024-11-05>;

    has %.sessions;
    has Lock $!lock .= new;

    # 挂到 FireFly::App 上
    method install($app --> Nil) {
        $app.add('POST', $!path, -> $ctx { self.post($ctx) });
        $app.add('GET', $!path, -> $ctx { self.get($ctx) });
        $app.add('DELETE', $!path, -> $ctx { self.delete($ctx) });
    }

    # 服务端主动向某个会话的 GET SSE 流推送一条消息；会话不存在返回 False
    method send(Str:D $sid, Str:D $message --> Bool) {
        my $ch = $!lock.protect: { %.sessions{$sid}<channel> };
        return False without $ch;
        $ch.send($message);
        True
    }

    method post(Context $ctx --> Status) {
        return $ctx.halt(:status(406), :msg('Not Acceptable'))
            unless self!accepts(self!header($ctx, 'accept'), 'application/json')
                && self!accepts(self!header($ctx, 'accept'), 'text/event-stream');

        my $ct = self!header($ctx, 'content-type');
        if $ct.defined && $ct.chars && !$ct.lc.contains('application/json') {
            return $ctx.halt(:status(415), :msg('Unsupported Media Type'));
        }

        my $pv = self!header($ctx, 'mcp-protocol-version');
        if $pv.defined && $pv.chars && @PROTOCOL.grep(* eq $pv).elems == 0 {
            return $ctx.halt(:status(400), :msg('Unsupported protocol version'));
        }

        my $parsed;
        my $ok = try { $parsed = from-json($ctx.body-text); True } // False;

        my $sid = self!header($ctx, 'mcp-session-id');

        if ($ok && self!is-initialize($parsed)) {
            # initialize 建立新会话（即使带了旧 id 也重新签发）
            $sid = self!new-session;
            $ctx.header('mcp-session-id', $sid);
        }
        elsif $!require-session {
            return $ctx.halt(:status(400), :msg('Missing Mcp-Session-Id'))
                unless $sid.defined && $sid.chars;
            return $ctx.halt(:status(404), :msg('Session not found'))
                unless $!lock.protect: { %.sessions{$sid}:exists };
        }

        my $out = $!rpc.handle-payload($ctx.body-text, $ctx);
        return $ctx.text('', :status(202)) unless $out.defined;
        $ctx.json($out)
    }

    method get(Context $ctx --> Status) {
        return $ctx.halt(:status(406), :msg('Not Acceptable'))
            unless self!accepts(self!header($ctx, 'accept'), 'text/event-stream');

        my $sid = self!header($ctx, 'mcp-session-id');
        return $ctx.halt(:status(400), :msg('Missing Mcp-Session-Id'))
            unless $sid.defined && $sid.chars;

        my %s = $!lock.protect: { %.sessions{$sid} // %() };
        return $ctx.halt(:status(404), :msg('Session not found')) unless %s.elems;

        $ctx.status = 200;
        $ctx.content-type = 'text/event-stream; charset=utf-8';
        $ctx.header('cache-control', 'no-cache');
        $ctx.header('x-accel-buffering', 'no');
        $ctx.header('mcp-session-id', $sid);

        my $ch = %s<channel>;
        my $stop = %s<stop>;
        my $ka = $!keepalive;

        $ctx.body = supply {
            whenever $stop { done }
            if $ka > 0 {
                whenever Supply.interval($ka) {
                    emit ": keepalive\n\n".encode;
                }
            }
            whenever $ch -> $msg {
                emit "data: $msg\n\n".encode;
            }
        };
        Continue
    }

    method delete(Context $ctx --> Status) {
        my $sid = self!header($ctx, 'mcp-session-id');
        return $ctx.halt(:status(400), :msg('Missing Mcp-Session-Id'))
            unless $sid.defined && $sid.chars;

        my %s = $!lock.protect: {
            my $s = %.sessions{$sid};
            %.sessions{$sid}:delete;
            $s // %();
        };
        return $ctx.halt(:status(404), :msg('Session not found')) unless %s.elems;

        %s<stop>.keep;
        %s<channel>.close;

        $ctx.status = 204;
        $ctx.body = Nil;
        Continue
    }

    method !new-session(--> Str) {
        my $id = ('0123456789abcdef' x 32).comb.pick(32).join;
        $!lock.protect: {
            %.sessions{$id} = %(
                channel => Channel.new,
                stop    => Promise.new,
                created => now,
            );
        }
        $id
    }

    method !is-initialize($msg --> Bool) {
        my sub one($m) { $m ~~ Hash && (($m<method> // '') ~~ Str) && $m<method> eq 'initialize' }
        $msg ~~ Positional ?? $msg.grep({ one($_) }).elems > 0 !! one($msg)
    }

    method !header(Context $ctx, Str:D $name --> Str) {
        my $v = $ctx.request.defined ?? $ctx.request.header($name) !! Nil;
        ($v ~~ Str) ?? $v !! Nil
    }

    method !accepts($header, Str:D $type --> Bool) {
        # Streamable HTTP 要求客户端显式声明可接受的内容类型
        return False unless $header.defined && $header ~~ Str && $header.trim.chars;
        my $major = $type.split('/')[0];
        for $header.split(',') -> $part {
            my $t = $part.split(';')[0].trim.lc;
            return True if $t eq $type || $t eq '*/*' || $t eq "$major/*";
        }
        False
    }
}
