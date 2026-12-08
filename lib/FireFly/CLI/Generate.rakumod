unit module FireFly::CLI::Generate;

# 生成标准 FireFly 项目骨架：应用模块、启动脚本、静态页、测试、README
# 与 systemd / nginx 部署样例。目标目录已存在且非空时需显式 --force。
sub generate-app(
    Str:D $name,
    IO() :$into = '.'.IO,
    Bool :$force = False,
--> IO::Path) is export {
    die "模块名不合法：'$name'（需以字母开头，仅含字母、数字、下划线）"
        unless $name ~~ /^ <[A..Za..z]> <[A..Za..z0..9_]>* $/;

    my Str $script = $name.lc;
    my IO::Path $target = $into.IO.add($name);
    die "目标路径已存在且不是目录：{$target.absolute}"
        if $target.e && !$target.d;
    if $target.d && $target.dir.elems && !$force {
        die "目录已存在且非空：{$target.absolute}（使用 --force 覆盖生成文件）";
    }

    my %files;
    %files<META6.json> = q:to/FILE/;
{
  "name": "__APP__",
  "version": "0.1.0",
  "description": "__APP__，基于 FireFly 的 Web 应用",
  "authors": ["Your Name"],
  "license": "Artistic-2.0",
  "provides": {
    "__APP__": "lib/__APP__.rakumod"
  },
  "depends": ["FireFly"],
  "test-depends": ["Test"]
}
FILE

    %files<lib/__APP__.rakumod> = q:to/FILE/;
unit module __APP__;

use FireFly::App;
use FireFly::Static;

# 应用入口：导出 sub app，供 FireFly CLI 加载。
# 运行：raku -Ilib bin/__SCRIPT__
sub app is export {
    my $public = $?FILE.IO.parent.parent.add('public');

    my $app = App.new;

    $app.add('GET', '/', -> $ctx {
        $ctx.html(q:to/HTML/);
<!doctype html>
<html lang="zh-CN">
<head><meta charset="utf-8"><title>__APP__</title></head>
<body>
  <h1>__APP__</h1>
  <p>FireFly 应用已启动。</p>
  <p><a href="/health">/health</a> · <a href="/api/hello/firefly">/api/hello/{name}</a></p>
</body>
</html>
HTML
    });

    # 健康检查：适合作为部署与探针端点
    $app.add('GET', '/health', -> $ctx {
        $ctx.json({ status => 'ok', app => '__APP__' })
    });

    $app.add('GET', '/api/hello/{name:alpha}', -> $ctx {
        $ctx.json({ hello => $ctx.params<name>.Str })
    });

    # 静态文件：public 目录相对本模块定位，不依赖启动时的工作目录
    $app.add('GET', '/static/{*path}', static-files(root => $public.Str));

    $app
}
FILE

    %files<bin/__SCRIPT__> = q:to/FILE/;
#!/usr/bin/env raku
use v6.d;

# 把项目 lib 加入搜索路径，直接加载项目内的应用模块。
use lib $?FILE.IO.parent.parent.add('lib').Str;

use FireFly::CLI;

# 启动参数与 firefly CLI 一致。
sub MAIN(
    Str :$host = '127.0.0.1',
    Int :$port = 3000,
    Bool :$log = True,
    Numeric :$drain-timeout = 10,
    Numeric :$keep-alive = 75,
    Str :$tls-cert,
    Str :$tls-key,
) {
    run-app('__APP__', :$host, :$port, :$log, :$drain-timeout, :$keep-alive,
            :$tls-cert, :$tls-key);
}
FILE

    %files<public/index.html> = q:to/FILE/;
<!doctype html>
<html lang="zh-CN">
<head><meta charset="utf-8"><title>__APP__</title></head>
<body>
  <h1>__APP__</h1>
  <p>静态首页，位于 public/index.html。</p>
</body>
</html>
FILE

    %files<t/01-basic.rakutest> = q:to/FILE/;
use Test;

use lib $?FILE.IO.parent.parent.add('lib').Str;

use Cro::HTTP::Request;
use __APP__;

my $app = app();

sub do-req(Str $method, Str $target) {
    $app.handle(Cro::HTTP::Request.new(
        method => $method, target => $target, http-version => '1.1'
    ))
}

subtest '健康检查' => {
    my $res = do-req('GET', '/health');
    is $res.status, 200, '200';
    like $res.content-type.Str, /'application/json'/, 'JSON 响应';
    is $res.body.result<status>, 'ok', 'status ok';
};

subtest '动态路由' => {
    my $res = do-req('GET', '/api/hello/firefly');
    is $res.status, 200, '200';
    is $res.body.result<hello>, 'firefly', '返回路径参数';
};

subtest '404' => {
    is do-req('GET', '/nope').status, 404, '未匹配路由返回 404';
};

done-testing;
FILE

    %files<.gitignore> = q:to/FILE/;
.precomp/
**/.precomp/
FILE

    %files<README.md> = q:to/FILE/;
# __APP__

基于 [FireFly](https://gitee.com/skyter10086/fire-fly) 的 Web 应用。

## 开发

先安装依赖（Rakudo/MoarVM + FireFly）：

```powershell
zef install FireFly
```

在项目目录启动：

```powershell
raku -Ilib bin/__SCRIPT__ --port=3000
```

浏览器打开 <http://127.0.0.1:3000>，健康检查在 `/health`。

如果在本机 FireFly 仓库内开发，可用：

```powershell
raku -I<fire-fly 仓库>/lib -Ilib bin/__SCRIPT__ --port=3000
```

## 测试

```powershell
raku -Ilib t/01-basic.rakutest
```

## 部署（Linux）

1. 安装 Rakudo/MoarVM 与 FireFly，把项目放到 `/srv/__APP__`。
2. systemd：`cp deploy/__SCRIPT__.service /etc/systemd/system/`，按需修改 `User`、路径与端口，然后：

   ```bash
   systemctl daemon-reload
   systemctl enable --now __SCRIPT__
   ```

3. nginx：把 `deploy/nginx.conf` 中的 `map`、`upstream` 与 `server` 并入站点配置，修改 `server_name` 后：

   ```bash
   nginx -t && systemctl reload nginx
   ```

服务默认监听 `127.0.0.1:3000`，由 nginx 反向代理对外提供；SSE/WebSocket 已按长连接配置。
FILE

    %files<deploy/__SCRIPT__.service> = q:to/FILE/;
[Unit]
Description=__APP__ (FireFly)
After=network.target

[Service]
Type=simple
User=www-data
Group=www-data
WorkingDirectory=/srv/__APP__
ExecStart=/usr/local/bin/raku /srv/__APP__/bin/__SCRIPT__ --host=127.0.0.1 --port=3000
Restart=on-failure
RestartSec=3
KillSignal=SIGTERM
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
FILE

    %files<deploy/nginx.conf> = q:to/FILE/;
# 反向代理样例：放入 nginx 的 http {} 上下文（如 conf.d/default.conf）。
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

upstream __SCRIPT__ {
    server 127.0.0.1:3000;
}

server {
    listen 80;
    server_name example.com;

    location / {
        proxy_pass http://__SCRIPT__;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $connection_upgrade;

        proxy_buffering off;        # SSE 需要关闭缓冲
        proxy_read_timeout 3600s;   # 长连接 / 流式响应
    }
}
FILE

    for %files.kv -> $rel, $content {
        my $path = $target.add(expand($rel, $name, $script));
        $path.parent.mkdir;
        $path.spurt: expand($content, $name, $script);
    }

    $target
}

sub expand(Str $text, Str $app, Str $script --> Str) {
    $text.subst('__APP__', $app, :g).subst('__SCRIPT__', $script, :g)
}
