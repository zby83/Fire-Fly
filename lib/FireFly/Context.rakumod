unit module FireFly::Context;

use JSON::Fast;
use FireFly::Status;

class Context is export {
    has $.request;
    has Str $.method = '';
    has Str $.path = '';
    has Str $.original-target = '';
    has Bool $.original-head = False;

    # 请求体（原始字节），由适配层读取后注入
    has $.request-body;

    has Int $.status is rw = 200;
    has $.body is rw;
    has Str $.content-type is rw = 'text/plain; charset=utf-8';

    has %.params;
    has %.attrs;
    has %!headers;

    method set-params(%p --> Nil) { %!params = %p }

    method header(Str:D $name, Str:D $value --> Nil) {
        %!headers{$name.lc} = $value;
    }

    method headers(--> Hash) { %!headers }

    # 读取请求头；无底层请求或头不存在时返回 ''
    method request-header(Str:D $name --> Str) {
        my $r = $!request;
        return '' without $r;
        my $v = $r.header($name);
        $v.defined ?? $v.Str !! ''
    }

    # 请求体按 UTF-8 解码；空请求体返回 ''
    method body-text(--> Str) {
        my $b = $!request-body;
        return '' without $b;
        $b ~~ Str ?? $b !! $b.decode('utf-8')
    }

    # 请求体解析为 JSON；空体返回 Nil，坏 JSON 抛异常
    method json-body(--> Any) {
        my $t = self.body-text.trim;
        return Nil unless $t.chars;
        from-json($t)
    }

    # 供 Restart 使用：只清响应与路由状态，保留 attrs 等跨重启数据
    method reset-response(--> Nil) {
        $!status = 200;
        $!body = Nil;
        $!content-type = 'text/plain; charset=utf-8';
        %!headers = ();
        %!params = ();
    }

    method text(Str:D $s, Int :$status = 200 --> Status) {
        $!status = $status;
        $!content-type = 'text/plain; charset=utf-8';
        $!body = $s;
        Continue
    }

    method html(Str:D $s, Int :$status = 200 --> Status) {
        $!status = $status;
        $!content-type = 'text/html; charset=utf-8';
        $!body = $s;
        Continue
    }

    method json($data, Int :$status = 200 --> Status) {
        $!status = $status;
        $!content-type = 'application/json; charset=utf-8';
        $!body = to-json($data, :!pretty);
        Continue
    }

    method redirect(Str:D $to, Int :$status = 302 --> Status) {
        $!status = $status;
        self.header('location', $to);
        $!body = '';
        Continue
    }

    method halt(Int :$status = 500, Str :$msg = '' --> Status) {
        self.text($msg, :$status);
        Stop
    }
}
