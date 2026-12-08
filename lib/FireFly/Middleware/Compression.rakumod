unit module FireFly::Middleware::Compression;

use NativeCall;
use Compress::Zlib::Raw;
use FireFly::Status;

my constant Z_OK         = Compress::Zlib::Raw::Z_OK;
my constant Z_BUF_ERROR  = Compress::Zlib::Raw::Z_BUF_ERROR;
my constant Z_STREAM_END = Compress::Zlib::Raw::Z_STREAM_END;
my constant Z_NO_FLUSH   = Compress::Zlib::Raw::Z_NO_FLUSH;

# 用 compress2 生成 zlib 流（2 字节头 + deflate 数据 + 4 字节 adler32），
# 去掉头尾得到 raw deflate，再手工拼 gzip 头与 CRC32/ISIZE 尾部。
# 不走 deflateInit2/deflate：部分 Linux 发行版（如 Fedora 的 zlib-ng 兼容库）
# 会在 Cro 先加载系统 libz 后让自带的同名 libz 被去重，导致 Init 返回 -2。
sub gzip-compress(Blob $data, Int :$level = 6 --> Blob) is export {
    my $cap = compressBound($data.bytes);
    my $out = buf8.allocate($cap);
    my $len = CArray[long].new;
    $len[0] = $cap;
    my $rc = compress2($out, $len, $data, $data.bytes, $level);
    die "compress2 failed: $rc" unless $rc == Z_OK;

    my $zlib = $out.subbuf(0, $len[0].Int);
    my $raw = $zlib.subbuf(2, $zlib.bytes - 6);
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

# 解压 gzip 数据，供 gRPC-Web 等需要读取 gzip 消息的场景使用。
# Linux 上直接绑定系统 zlib：Cro 会先加载系统 libz，Compress::Zlib::Raw 自带的
# inflate 在同名库去重后会段错误（见 t/12 的历史处理）；直接调用系统 zlib 可避免。
# 系统 zlib 不可用时退回 gzip 命令；Windows 使用 Compress::Zlib::Raw 自带实现。
sub gzip-decompress(Blob $data --> Blob) is export {
    if $*DISTRO.is-win {
        gzip-decompress-native($data)
    }
    else {
        my $out = gzip-decompress-system($data);
        $out.defined ?? $out !! gzip-decompress-external($data)
    }
}

my constant SYS_Z_OK         = 0;
my constant SYS_Z_STREAM_END = 1;
my constant SYS_Z_BUF_ERROR  = -5;
my constant SYS_Z_NO_FLUSH   = 0;

sub sys-zlib-version(--> Str) is native('z') is symbol('zlibVersion') {*}
sub sys-inflate-init2(z_stream $s, int32 $bits, Str $ver, int32 $size --> int32)
    is native('z') is symbol('inflateInit2_') {*}
sub sys-inflate(z_stream $s, int32 $flush --> int32) is native('z') is symbol('inflate') {*}
sub sys-inflate-end(z_stream $s --> int32) is native('z') is symbol('inflateEnd') {*}

# 返回 Nil 表示系统 zlib 初始化失败（交给外部 gzip），数据损坏时抛异常。
my sub gzip-decompress-system(Blob $data) {
    my $strm = z_stream.new;
    my $rc = sys-inflate-init2($strm, 47, sys-zlib-version(), nativesizeof(z_stream));
    return Nil unless $rc == SYS_Z_OK;
    $strm.set-input($data);

    my $out = buf8.new;
    my Int $chunk-size = 65536;
    loop {
        my $buf = buf8.allocate($chunk-size);
        $strm.set-output($buf);
        $rc = sys-inflate($strm, SYS_Z_NO_FLUSH);
        my Int $produced = $chunk-size - $strm.avail-out;
        $out.append($buf.subbuf(0, $produced)) if $produced > 0;
        last if $rc == SYS_Z_STREAM_END;
        if $rc != SYS_Z_OK && $rc != SYS_Z_BUF_ERROR {
            sys-inflate-end($strm);
            die "invalid gzip stream: $rc";
        }
        if $produced == 0 && $strm.avail-in == 0 {
            sys-inflate-end($strm);
            die 'truncated gzip stream';
        }
    }
    sys-inflate-end($strm);
    $out.Blob
}

my sub gzip-decompress-native(Blob $data --> Blob) {
    my $strm = z_stream.new;
    my $rc = inflateInit2($strm, 47);          # 自动识别 gzip/zlib 头
    die "inflateInit2 failed: $rc" unless $rc == Z_OK;
    $strm.set-input($data);

    my $out = buf8.new;
    my Int $chunk-size = 65536;
    loop {
        my $buf = buf8.allocate($chunk-size);
        $strm.set-output($buf);
        $rc = inflate($strm, Z_NO_FLUSH);
        my Int $produced = $chunk-size - $strm.avail-out;
        $out.append($buf.subbuf(0, $produced)) if $produced > 0;
        last if $rc == Z_STREAM_END;
        inflateEnd($strm) unless $rc == Z_OK || $rc == Z_BUF_ERROR;
        die "inflate failed: $rc" unless $rc == Z_OK || $rc == Z_BUF_ERROR;
        if $produced == 0 && $strm.avail-in == 0 {
            inflateEnd($strm);
            die 'truncated gzip stream';
        }
    }
    inflateEnd($strm);
    $out.Blob
}

my sub gzip-decompress-external(Blob $data --> Blob) {
    my $tmp = $*TMPDIR.add("firefly-gunzip-{$*PID}-{(1_000_000 * rand).Int}.gz");
    my $out;
    my Str $err = '';
    try {
        $tmp.spurt($data);
        my $proc = run 'gzip', '-dc', $tmp.Str, :out;
        $out = $proc.out.slurp(:bin);
        $err = "gzip -dc exited with {$proc.exitcode}" if $proc.exitcode != 0;
        CATCH { default { $err = .message } }
    }
    try { $tmp.unlink if $tmp.e }
    die "gzip decompress failed: {$err || 'no output'}" if $err.chars || !$out.defined;
    $out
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
sub accepts-gzip(Str $ae --> Bool) is export {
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
