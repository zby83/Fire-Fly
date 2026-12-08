unit module FireFly::RPC::JSONRPC;

use JSON::Fast;
use FireFly::Status;
use FireFly::Context;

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

    method register(Str:D $name, &code --> Nil) {
        die "duplicate JSON-RPC method '$name'" if %!methods{$name}:exists;
        %!methods{$name} = &code;
    }

    method method-names(--> List) { %!methods.keys.sort.List }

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
