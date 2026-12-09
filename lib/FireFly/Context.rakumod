unit module FireFly::Context;

use JSON::Fast;
use FireFly::Status;
use FireFly::Cookie;

# 解码 application/x-www-form-urlencoded 的键或值（+ 视作空格，%XX 按字节还原后按 UTF-8 解码）
sub url-decode(Str:D $s --> Str) is export {
    my Str $t = $s.subst('+', ' ', :g);
    my $out = Buf.new;
    my Int $i = 0;
    while $i < $t.chars {
        if $t.substr($i, 1) eq '%' && $t.substr($i + 1, 2) ~~ /^ <[0..9A..Fa..f]> ** 2 $/ {
            $out.append: :16($t.substr($i + 1, 2));
            $i += 3;
        }
        else {
            $out.append: $t.substr($i, 1).encode('utf-8');
            $i++;
        }
    }
    $out.decode('utf-8');
}

# 解析 k=v&k2=v2；重复键以最后一个为准
sub parse-pairs(Str:D $s --> Hash) {
    my %h;
    for $s.split('&') -> $pair {
        next unless $pair.chars;
        my ($k, $v) = $pair.split('=', 2);
        next unless $k.defined && $k.chars;
        %h{ url-decode($k) } = $v.defined ?? url-decode($v) !! '';
    }
    %h
}

# Accept 头的媒体类型匹配精度：精确 = 3，type/* = 2，*/* = 1，不匹配 = 0
my sub media-match(Str:D $range, Str:D $type --> Int) {
    my @r = $range.split('/', 2);
    my @t = $type.split(';')[0].trim.lc.split('/', 2);
    return 0 unless @r.elems == 2 && @t.elems == 2;
    return 3 if @r[0] eq @t[0] && @r[1] eq @t[1];
    return 2 if @r[0] eq @t[0] && @r[1] eq '*';
    return 1 if @r[0] eq '*' && @r[1] eq '*';
    0
}

class Context is export {
    has $.request;
    has Str $.method = '';
    has Str $.path is rw = '';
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

    # 惰性解析的 query / 表单 / Cookie 缓存
    has %!query;
    has Bool $!query-parsed = False;
    has %!form;
    has %!form-files;
    has Bool $!form-parsed = False;
    has %!cookies;
    has Bool $!cookies-parsed = False;
    has @!set-cookies;

    method set-params(%p --> Nil) { %!params = %p }

    method header(Str:D $name, Str:D $value --> Nil) {
        %!headers{$name.lc} = $value;
    }

    # 删除响应头（例如压缩后作废的 content-length）
    method remove-header(Str:D $name --> Nil) {
        %!headers{$name.lc}:delete;
    }

    # 追加响应头；已有同名头时按逗号合并并去重（用于 Vary 等列表头）
    method append-header(Str:D $name, Str:D $value --> Nil) {
        my $k = $name.lc;
        unless %!headers{$k}:exists {
            %!headers{$k} = $value;
            return;
        }
        my $cur = %!headers{$k};
        return if $value.chars == 0;
        return if $cur.split(',').map(*.trim).first({ $_.lc eq $value.lc });
        %!headers{$k} = "$cur, $value";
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

    # ---- query / form / cookie ----

    # URL query 参数；重复键以最后一个为准
    method query(--> Hash) {
        unless $!query-parsed {
            my $target = $!original-target;
            my $q = $target.contains('?') ?? $target.split('?', 2)[1] !! '';
            %!query = $q.chars ?? parse-pairs($q) !! %();
            $!query-parsed = True;
        }
        %!query
    }

    method query-param(Str:D $name --> Str) { self.query{$name} // '' }

    # 表单字段。支持 application/x-www-form-urlencoded 与 multipart/form-data（仅文本字段）
    method form(--> Hash) {
        self!parse-form;
        %!form
    }

    method form-value(Str:D $name --> Str) { self.form{$name} // '' }

    # multipart/form-data 中的文件字段：name => %(filename, content-type, data => Blob)
    method form-files(--> Hash) {
        self!parse-form;
        %!form-files
    }

    method !parse-form(--> Nil) {
        return if $!form-parsed;
        $!form-parsed = True;
        my $ct = self.request-header('content-type');
        if $ct ~~ /'multipart/form-data'/ {
            self!parse-multipart($ct);
        }
        elsif $ct ~~ /'application/x-www-form-urlencoded'/ {
            %!form = parse-pairs(self.body-text);
        }
    }

    method !parse-multipart(Str:D $ct --> Nil) {
        my $raw = $!request-body;
        return without $raw;
        my Str $boundary = '';
        if $ct ~~ /'boundary="' (<-["]>+) '"'/ { $boundary = ~$0 }
        elsif $ct ~~ /'boundary=' (<-[";]>+) / { $boundary = ~$0 }
        return unless $boundary.chars;

        # 以 iso-8859-1 做字节 ↔ 字符的一一映射，避免二进制文件被破坏
        my Str $text = ($raw ~~ Str) ?? $raw !! $raw.decode('iso-8859-1');
        my Str $delim = '--' ~ $boundary;
        my @parts = $text.split($delim);
        for @parts[1 .. *-1] -> $part is copy {
            next if $part.starts-with('--');
            $part .= subst(/^ \r? \n/, '');
            my $sep = $part.index("\r\n\r\n") // $part.index("\n\n");
            next without $sep;
            my Int $skip = ($part.substr($sep, 4) eq "\r\n\r\n") ?? 4 !! 2;
            my Str $head = $part.substr(0, $sep);
            my Str $content = $part.substr($sep + $skip);
            $content .= subst(/\r?\n$/, '');

            my %ph;
            for $head.split(/\r?\n/) -> $line {
                my ($k, $v) = $line.split(':', 2);
                next unless $v.defined;
                %ph{$k.trim.lc} = $v.trim;
            }
            my $cd = %ph<content-disposition> // '';
            my $name = ($cd ~~ /'name="' ( <-[ " ]>* ) '"'/) ?? ~$0 !! '';
            next unless $name.chars;
            my $filename = ($cd ~~ /'filename="' ( <-[ " ]>* ) '"'/) ?? ~$0 !! '';
            my $bytes = $content.encode('iso-8859-1');

            if $filename.chars {
                %!form-files{$name} = %(
                    filename     => $filename,
                    content-type => (%ph<content-type> // 'application/octet-stream'),
                    data         => $bytes,
                );
            }
            else {
                %!form{$name} = $bytes.decode('utf-8');
            }
        }
    }

    # 请求 Cookie；同名以最后一个为准
    method cookies(--> Hash) {
        unless $!cookies-parsed {
            for self.request-header('cookie').split(';') -> $pair {
                my ($k, $v) = $pair.trim.split('=', 2);
                next unless $k.defined && $k.chars;
                %!cookies{ ~$k } = url-decode($v // '');
            }
            $!cookies-parsed = True;
        }
        %!cookies
    }

    method cookie(Str:D $name --> Str) { self.cookies{$name} // '' }

    # 追加一条 Set-Cookie；同一响应可写入多个 Cookie
    method set-cookie(
        Str:D $name,
        Str:D $value,
        Str :$path = '/',
        Str :$domain,
        Int :$max-age,
        Bool :$secure = False,
        Bool :$http-only = True,
        Str :$same-site = 'Lax',
    --> Nil) {
        my Str $c = "$name=$value";
        $c ~= "; Path=$path" if $path.defined;
        $c ~= "; Domain=$domain" with $domain;
        $c ~= "; Max-Age=$max-age" with $max-age;
        $c ~= "; SameSite=$same-site" with $same-site;
        $c ~= '; Secure' if $secure;
        $c ~= '; HttpOnly' if $http-only;
        @!set-cookies.push($c);
    }

    method set-cookies(--> List) { @!set-cookies.List }

    # 供 Restart 使用：只清响应与路由状态，保留 attrs 等跨重启数据
    method reset-response(--> Nil) {
        $!status = 200;
        $!body = Nil;
        $!content-type = 'text/plain; charset=utf-8';
        %!headers = ();
        %!params = ();
        @!set-cookies = ();
    }

    # ---- 签名 Cookie ----

    # 读取并校验签名 Cookie；缺失、名称不符或签名错误时返回 ''
    method signed-cookie(Str:D $name, Str:D :$secret! --> Str) {
        verify-signed-cookie($name, self.cookie($name), :$secret)
    }

    # 写入签名 Cookie，其余参数与 set-cookie 一致
    method set-signed-cookie(
        Str:D $name,
        Str:D $value,
        Str:D :$secret!,
        Str :$path = '/',
        Str :$domain,
        Int :$max-age,
        Bool :$secure = False,
        Bool :$http-only = True,
        Str :$same-site = 'Lax',
    --> Nil) {
        self.set-cookie(
            $name,
            signed-cookie-value($name, $value, :$secret),
            :$path, :$domain, :$max-age,
            :$secure, :$http-only, :$same-site,
        );
    }

    # ---- 内容协商 ----

    # 按 Accept 在候选类型中选最合适的一个；无 Accept、无匹配或 q=0 时回退 default（默认首个）。
    # 精确匹配优先于 type/*，再优先于 */*；同一精度下取 q 值更高者。
    method preferred-type(*@types, Str :$default --> Str) {
        # 同时接受 preferred-type('a','b') 与 preferred-type(['a','b']) 两种写法
        my @list = (@types.elems == 1 && @types[0] ~~ Positional)
            ?? @types[0].list
            !! @types;
        my @avail = @list.map({ .Str.lc });
        return '' unless @avail;
        my Str $fallback = ($default.defined && $default.chars) ?? $default.lc !! @avail[0];

        my Str $accept = self.request-header('accept').trim;
        return $fallback unless $accept.chars;

        my @ranges;
        for $accept.split(',') -> $part {
            my @seg = $part.split(';');
            my Str $range = @seg[0].trim.lc;
            next unless $range ~~ /^ [ '*' | <[a..z0..9]>+ ] '/' [ '*' | <[a..z0..9]>+ ] $/;
            my Num $q = 1e0;
            for @seg[1 .. *] -> $p {
                $q = $0.Num if $p.trim ~~ /^ 'q=' (<[0..9.]>+) $/;
            }
            next if $q <= 0;
            @ranges.push(%( range => $range, q => $q ));
        }
        return $fallback unless @ranges;

        my Str $best = '';
        my Num $best-q = -1e0;
        my Int $best-spec = 0;
        for @avail -> $type {
            my Int $spec = 0;
            my Num $q = 0e0;
            for @ranges -> %r {
                my Int $s = media-match(%r<range>, $type);
                next unless $s;
                if $s > $spec || ($s == $spec && %r<q> > $q) {
                    $spec = $s;
                    $q = %r<q>;
                }
            }
            next unless $spec;
            if $q > $best-q || ($q == $best-q && $spec > $best-spec) {
                $best = $type;
                $best-q = $q;
                $best-spec = $spec;
            }
        }
        $best.chars ?? $best !! $fallback
    }

    # 客户端是否接受某类型；无 Accept 头视为接受
    method accepts-type(Str:D $type --> Bool) {
        my Str $accept = self.request-header('accept').trim;
        return True unless $accept.chars;
        my Str $t = $type.lc;
        for $accept.split(',') -> $part {
            my @seg = $part.split(';');
            next unless media-match(@seg[0].trim.lc, $t);
            my Num $q = 1e0;
            for @seg[1 .. *] -> $p {
                $q = $0.Num if $p.trim ~~ /^ 'q=' (<[0..9.]>+) $/;
            }
            return True if $q > 0;
        }
        False
    }

    # 按 Accept 选择并执行一个变体；键支持 json/html/text/xml 别名或完整 MIME 类型。
    # 用法：$ctx.respond(json => { $ctx.json($data) }, html => { $ctx.html($page) });
    # 通过 :default 指定回退键，未指定时回退首个变体；自动追加 Vary: Accept。
    method respond(*%variants --> Status) {
        my Str $default = '';
        if %variants<default>:exists {
            $default = %variants<default>.Str.lc;
            %variants<default>:delete;
        }

        my %aliases = %(
            json => 'application/json',
            html => 'text/html',
            text => 'text/plain',
            xml  => 'application/xml',
        );

        my %handlers;
        my @order;
        for %variants.keys -> $k {
            my Str $type = (%aliases{$k} // $k).lc;
            %handlers{$type} = %variants{$k};
            @order.push($type);
        }
        return Continue unless @order;

        # Hash 键序不保证调用顺序；未指定 default 时按类型名的字典序取首个，保证可预测
        my Str $fallback-type = $default.chars
            ?? (%aliases{$default} // $default).lc
            !! @order.sort[0];
        my Str $chosen = self.preferred-type(|@order, :default($fallback-type));
        self.append-header('vary', 'Accept');

        my $handler = %handlers{$chosen} // %handlers{@order[0]};
        return Continue without $handler;
        # 变体既可写成捕获 $ctx 的零参块，也可写成接收 $ctx 的块
        $handler.arity >= 1 ?? $handler(self) !! $handler();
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
