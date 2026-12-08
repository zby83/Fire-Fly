unit module FireFly::Middleware::Compression;

use NativeCall;
use Compress::Zlib::Raw;
use FireFly::Status;

my constant Z_OK             = Compress::Zlib::Raw::Z_OK;
my constant Z_STREAM_END     = Compress::Zlib::Raw::Z_STREAM_END;
my constant Z_FINISH         = Compress::Zlib::Raw::Z_FINISH;
my constant Z_DEFLATED       = Compress::Zlib::Raw::Z_DEFLATED;
my constant Z_DEFAULT_STRATEGY = Compress::Zlib::Raw::Z_DEFAULT_STRATEGY;

# 用 raw deflate（windowBits = -15）压缩，再手工拼 gzip 头与 CRC32/ISIZE 尾部
sub gzip-compress(Blob $data, Int :$level = 6 --> Blob) is export {
    my $strm = z_stream.new;
    my $rc = deflateInit2($strm, $level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY);
    die "deflateInit2 failed: $rc" unless $rc == Z_OK;

    my $cap = deflateBound($strm, $data.bytes) + 64;
    my $out = buf8.allocate($cap);
    $strm.set-input($data);
    $strm.set-output($out);
    $rc = deflate($strm, Z_FINISH);
    deflateEnd($strm);
    die "deflate failed: $rc" unless $rc == Z_STREAM_END;

    my $raw = $out.subbuf(0, $cap - $strm.avail-out);
    my $crc = crc32(0, nativecast(CArray[int8], $data), $data.bytes);

    # gzip 头：魔数、deflate、无附加字段、mtime=0、OS=255
    my $gz = buf8.new;
    $gz.append(buf8.new(0x1f, 0x8b, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xff));
    $gz.append($raw);
    $gz.append(buf8.new(
        ($crc +& 0xff),
        (($crc +> 8) +& 0xff),
        (($crc +> 16) +& 0xff),
        (($crc +> 24) +& 0xff),
        ($data.bytes +& 0xff),
        (($data.bytes +> 8) +& 0xff),
        (($data.bytes +> 16) +& 0xff),
        (($data.bytes +> 24) +& 0xff),
    ));
    $gz
}

# 内容类型是否适合压缩
sub compressible-type(Str $ct --> Bool) {
    my $base = $ct.split(';')[0].trim.lc;
    return False if $base eq 'text/event-stream';
    return True if $base.starts-with('text/');
    return True if $base.starts-with('image/svg');
    return True if $base eq 'application/json'
        || $base eq 'application/javascript'
        || $base eq 'application/xml'
        || $base.eq('application/x-www-form-urlencoded');
    $base.starts-with('application/') && ($base.ends-with('+json') || $base.ends-with('+xml'))
}

# 客户端是否接受 gzip（忽略 q 值等细节）
sub accepts-gzip(Str $ae --> Bool) {
    return False unless $ae.chars;
    so $ae.split(',').map({ .split(';')[0].trim.lc }).first({ $_ eq 'gzip' || $_ eq '*' });
}

# gzip 压缩中间件，建议放在 Features 阶段（路由之前），在响应生成后压缩。
# 用法：$app.intercept('Features', compression);
#      $app.intercept('Features', compression(threshold => 2048, level => 9));
sub compression(
    Int :$threshold = 1024,
    Int :$level = 6,
    --> Callable
) is export {
    sub ($ctx, &next) {
        my $status = &next($ctx);

        return $status if $ctx.original-head;
        return $status if $ctx.headers<content-encoding>:exists;
        return $status unless accepts-gzip($ctx.request-header('accept-encoding'));

        my $st = $ctx.status;
        return $status unless 200 <= $st <= 299 && $st != 204;
        # 206 是分段响应，不压缩
        return $status if $st == 206;

        my $body = $ctx.body;
        return $status unless $body.defined;
        return $status if $body ~~ Supply;

        my $bytes = do given $body {
            when Str  { .encode('utf-8') }
            when Blob { $_ }
            default   { Nil }
        };
        return $status without $bytes;
        return $status if $bytes.bytes < $threshold;

        my $ct = $ctx.headers<content-type> // $ctx.content-type;
        return $status unless compressible-type($ct);

        $ctx.body = gzip-compress($bytes, :$level);
        $ctx.header('content-encoding', 'gzip');
        $ctx.remove-header('content-length');
        $ctx.append-header('vary', 'Accept-Encoding');

        $status
    }
}
