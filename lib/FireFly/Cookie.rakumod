unit module FireFly::Cookie;

use Digest::SHA256::Native;
use Base64;

# 常量时间比较：逐字符累积差异，不因提前不匹配而返回，避免时序侧信道。
sub secure-eq(Str:D $a, Str:D $b --> Bool) {
    return False unless $a.chars == $b.chars;
    my Int $diff = 0;
    for ^$a.chars -> $i {
        $diff = $diff +| ($a.substr($i, 1).ord +^ $b.substr($i, 1).ord);
    }
    $diff == 0
}

# HMAC-SHA256（RFC 2104），复用已有 Digest::SHA256::Native，不引入新依赖。
sub hmac-sha256(Blob:D $data, Str:D :$secret! --> Blob) {
    my Int $block = 64;
    my $key = $secret.encode('utf-8');
    $key = sha256($key) if $key.bytes > $block;

    my @pad = $key.list;
    @pad.push(0) while @pad.elems < $block;
    my $ipad = Buf.new(@pad.map({ $_ +^ 0x36 }));
    my $opad = Buf.new(@pad.map({ $_ +^ 0x5c }));

    my $inner = Buf.new;
    $inner.append($ipad);
    $inner.append($data);
    my $ih = sha256($inner);

    my $outer = Buf.new;
    $outer.append($opad);
    $outer.append($ih);
    sha256($outer)
}

# URL 安全 base64（去掉填充），可安全放入 Cookie 值。
sub b64url-encode(Blob:D $b --> Str) {
    encode-base64($b, :str).subst('+', '-', :g).subst('/', '_', :g).subst('=', '', :g)
}

sub b64url-decode(Str:D $s --> Blob) {
    my Str $p = $s.subst('-', '+', :g).subst('_', '/', :g);
    $p ~= '=' x ((4 - $p.chars % 4) % 4);
    decode-base64($p, :bin)
}

# 生成签名 Cookie 值：base64url(value) "." base64url(HMAC-SHA256(secret, name NUL value))
# 把 Cookie 名纳入签名，防止同名值在不同 Cookie 之间被挪用。
sub signed-cookie-value(Str:D $name, Str:D $value, Str:D :$secret! --> Str) is export {
    my Str $payload = b64url-encode($value.encode('utf-8'));
    my Str $mac = b64url-encode(
        hmac-sha256(($name ~ "\0" ~ $value).encode('utf-8'), :$secret)
    );
    "$payload.$mac"
}

# 校验并还原签名 Cookie 值；名称不一致、签名错误或格式损坏时返回 ''。
sub verify-signed-cookie(Str:D $name, Str:D $signed, Str:D :$secret! --> Str) is export {
    return '' unless $signed.chars;
    my @parts = $signed.split('.');
    return '' unless @parts.elems == 2;

    my $bytes = try b64url-decode(@parts[0]);
    return '' without $bytes;
    my Str $value = try $bytes.decode('utf-8');
    return '' without $value;

    my Str $expect = b64url-encode(
        hmac-sha256(($name ~ "\0" ~ $value).encode('utf-8'), :$secret)
    );
    secure-eq($expect, @parts[1]) ?? $value !! ''
}

# 生成随机令牌（32 个十六进制字符），供 CSRF 等场景使用。
sub random-token(--> Str) is export {
    (1 .. 32).map({ '0123456789abcdef'.comb.pick }).join
}
