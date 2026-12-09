unit module FireFly::Static;

use FireFly::Status;

# 常见扩展名到 Content-Type 的映射；未命中时回退 application/octet-stream
my %MIME =
    html  => 'text/html; charset=utf-8',
    htm   => 'text/html; charset=utf-8',
    css   => 'text/css; charset=utf-8',
    js    => 'application/javascript; charset=utf-8',
    mjs   => 'application/javascript; charset=utf-8',
    json  => 'application/json; charset=utf-8',
    map   => 'application/json; charset=utf-8',
    txt   => 'text/plain; charset=utf-8',
    md    => 'text/markdown; charset=utf-8',
    csv   => 'text/csv; charset=utf-8',
    xml   => 'application/xml; charset=utf-8',
    svg   => 'image/svg+xml',
    png   => 'image/png',
    jpg   => 'image/jpeg',
    jpeg  => 'image/jpeg',
    gif   => 'image/gif',
    webp  => 'image/webp',
    ico   => 'image/x-icon',
    woff  => 'font/woff',
    woff2 => 'font/woff2',
    ttf   => 'font/ttf',
    otf   => 'font/otf',
    wasm  => 'application/wasm',
    pdf   => 'application/pdf',
    mp4   => 'video/mp4',
    webm  => 'video/webm',
    zip   => 'application/zip',
    gz    => 'application/gzip',
;

my @WD = <Sun Mon Tue Wed Thu Fri Sat>;
my @MO = <Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec>;

# 扩展名 -> Content-Type
sub mime-type-for(Str $name --> Str) {
    my $ext = $name.IO.extension.lc;
    %MIME{$ext} // 'application/octet-stream'
}

# Instant -> RFC 7231 IMF-fixdate（例如 Sun, 06 Nov 1994 08:49:37 GMT）
sub http-date(Instant $t --> Str) {
    my $d = $t.DateTime.utc;
    sprintf '%s, %02d %s %04d %02d:%02d:%02d GMT',
        @WD[$d.day-of-week % 7], $d.day,
        @MO[$d.month - 1], $d.year,
        $d.hour, $d.minute, $d.second
}

# 解析 IMF-fixdate；无法解析返回 Nil
sub parse-http-date(Str $s --> Instant) {
    return Nil unless $s ~~ /^ \s* <[A..Za..z]>+ ',' \s+ (\d+) \s+ (<[A..Za..z]>+) \s+ (\d+) \s+ (\d+)':'(\d+)':'(\d+) \s+ 'GMT' \s* $/;
    my $day  = $0.Int;
    my $mon  = $1.Str;
    my $year = $2.Int;
    my $h    = $3.Int;
    my $m    = $4.Int;
    my $sec  = $5.Int;
    my $mi = @MO.first({ .lc eq $mon.lc }, :k);
    return Nil without $mi;
    DateTime.new(
        :$year, month => $mi + 1, :$day, hour => $h, minute => $m, second => $sec,
        timezone => 0,
    ).Instant
}

# 百分号解码；出现非法转义时原样保留
sub url-decode(Str $s --> Str) {
    $s.subst(:g, /:i '%' (<[0..9A..F]>) (<[0..9A..F]>)/, -> $/ { chr(($0 ~ $1).Str.parse-base(16)) })
}

# 解析单区间 Range。
# 返回 %(mode => 'ignore') 表示按完整内容返回；
#      %(mode => 'invalid') 表示 416；
#      %(mode => 'partial', start => Int, end => Int) 表示 206。
sub parse-range(Str $v, Int $size --> Hash) {
    return %(mode => 'ignore') unless $v ~~ /^ 'bytes=' (.+) $/;
    my $spec = $0.Str.trim;
    # 多区间不在 v1 支持范围，退化为完整响应
    return %(mode => 'ignore') if $spec.contains(',');
    return %(mode => 'ignore') unless $spec ~~ /^ (\d*) '-' (\d*) $/;

    my $s = $0.Str;
    my $e = $1.Str;
    return %(mode => 'ignore') if $s eq '' && $e eq '';
    return %(mode => 'invalid') if $size == 0;

    my Int $start;
    my Int $end;
    if $s eq '' {
        # bytes=-N：最后 N 字节
        my Int $n = $e.Int;
        return %(mode => 'invalid') if $n == 0;
        $start = $size - $n;
        $start = 0 if $start < 0;
        $end = $size - 1;
    }
    else {
        $start = $s.Int;
        $end = $e eq '' ?? $size - 1 !! $e.Int;
    }

    return %(mode => 'invalid') if $start >= $size || $start > $end;
    $end = $size - 1 if $end >= $size;
    %(mode => 'partial', :$start, :$end)
}

# 读取文件的指定区间
sub read-range(IO::Path $file, Int $start, Int $len --> Blob) {
    my $fh = $file.open(:bin);
    LEAVE $fh.close;
    $fh.seek($start);
    $fh.read($len)
}

# 客户端是否接受 gzip（忽略 q 值等细节）
sub accepts-gzip(Str $ae --> Bool) {
    return False unless $ae.chars;
    so $ae.split(',').map({ .split(';')[0].trim.lc }).first({ $_ eq 'gzip' || $_ eq '*' });
}

# 静态文件处理器。两种用法等价：
#   $app.add('GET', '/assets/{*path}', static-files(root => 'public'));
#   $app.add('GET', '/assets/{*path}', -> $ctx { static-files($ctx, root => 'public') });
# 也支持挂在任意路径：没有 param<path> 时退回请求路径本身。
#
# :max-age      下发 Cache-Control: public, max-age=N（不传则不发）
# :precompressed 客户端接受 gzip 且存在同名 .gz（比原文件新）时直接返回压缩文件
multi sub static-files(Str :$root is required, Str :$index = 'index.html',
                       Int :$max-age, Bool :$precompressed = False --> Callable) is export {
    -> $ctx { static-files($ctx, :$root, :$index, :$max-age, :$precompressed) }
}

multi sub static-files($ctx, Str :$root is required, Str :$index = 'index.html',
                       Int :$max-age, Bool :$precompressed = False --> Any) is export {
    my $method = $ctx.method;
    unless $method eq 'GET' || $method eq 'HEAD' {
        $ctx.header('allow', 'GET, HEAD');
        return $ctx.text('Method Not Allowed', :status(405));
    }

    my $raw = $ctx.params<path>:exists ?? $ctx.params<path>.Str !! $ctx.path;
    my $rel = url-decode($raw).subst(:g, '\\', '/').trim;
    $rel = $rel.subst(/^\/+/, '');

    # 防穿越：拒绝空字节、绝对路径、盘符与 .. 段
    if $rel.contains("\0") {
        return $ctx.halt(:status(400), :msg('Bad Request'));
    }
    my @segs;
    for $rel.split('/') -> $seg {
        next if $seg eq '' || $seg eq '.';
        return $ctx.halt(:status(400), :msg('Bad Request'))
            if $seg eq '..' || $seg ~~ /^<[A..Za..z]> ':'/;
        @segs.push($seg);
    }

    my $root-io = $root.IO.absolute.IO;
    my $target = $root-io;
    $target = $target.add($_) for @segs;

    my $abs = $target.absolute;
    my $base = $root-io.absolute;
    my $sep = $base.contains('\\') ?? '\\' !! '/';
    unless $abs eq $base || $abs.starts-with($base ~ $sep) {
        return $ctx.halt(:status(400), :msg('Bad Request'));
    }

    my $file = $target;
    $file = $file.add($index) if $file.d;
    unless $file.e && $file.f {
        return $ctx.halt(:status(404), :msg('Not Found'));
    }

    my $range = $ctx.request-header('range');

    # 预压缩：无 Range 且客户端接受 gzip 时，优先返回比原文件新的同名 .gz
    my Str $encoding = '';
    my IO::Path $served = $file;
    $ctx.append-header('vary', 'Accept-Encoding') if $precompressed;
    if $precompressed && !$range.chars && accepts-gzip($ctx.request-header('accept-encoding')) {
        my $gz = $file.parent.add($file.basename ~ '.gz');
        if $gz.e && $gz.f && $gz.s > 0 && $gz.modified >= $file.modified {
            $served = $gz;
            $encoding = 'gzip';
        }
    }

    my Int $size = $served.s;
    my Instant $mtime = $served.modified;
    # 同一资源的不同表示（identity / gzip）用不同 ETag，避免缓存串味
    my $etag = '"' ~ $size ~ '-' ~ $mtime.Int ~ ($encoding ?? '-gz' !! '') ~ '"';
    my $last-modified = http-date($mtime);

    $ctx.content-type = mime-type-for($file.basename);
    $ctx.header('etag', $etag);
    $ctx.header('last-modified', $last-modified);
    $ctx.header('accept-ranges', 'bytes');
    $ctx.header('cache-control', "public, max-age={$max-age.Int}") with $max-age;
    $ctx.header('content-encoding', 'gzip') if $encoding.chars;

    # 条件请求：If-None-Match 优先于 If-Modified-Since
    my $inm = $ctx.request-header('if-none-match');
    if $inm.chars {
        my $hit = $inm.trim eq '*'
            || so $inm.split(',').map(*.trim).first({ $_.subst(/^'W'\//) eq $etag });
        if $hit {
            $ctx.status = 304;
            return Stop;
        }
    }
    else {
        my $ims = $ctx.request-header('if-modified-since');
        if $ims.chars {
            my $t = parse-http-date($ims);
            if $t.defined && $mtime.Int <= $t.Int {
                $ctx.status = 304;
                return Stop;
            }
        }
    }

    my $r = $range.chars ?? parse-range($range, $size) !! %(mode => 'ignore');

    if $r<mode> eq 'invalid' {
        $ctx.status = 416;
        $ctx.header('content-range', "bytes */$size");
        $ctx.content-type = 'text/plain; charset=utf-8';
        $ctx.body = '';
        return Stop;
    }

    if $r<mode> eq 'partial' {
        my Int $len = $r<end> - $r<start> + 1;
        $ctx.status = 206;
        $ctx.header('content-range', "bytes $r<start>-$r<end>/$size");
        $ctx.header('content-length', $len.Str);
        $ctx.body = read-range($served, $r<start>, $len) if $method eq 'GET';
        return Stop;
    }

    $ctx.header('content-length', $size.Str);
    $ctx.body = $served.slurp(:bin) if $method eq 'GET';
    Stop
}
