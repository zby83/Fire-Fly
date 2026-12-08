unit module FireFly::Session;

# 进程内会话存储：id -> 会话 Hash，按 ttl 过期、按容量淘汰最早过期项。
# 说明：会话只存在当前进程内，多进程部署需要自行替换为共享存储。
class SessionStore is export {
    has %.data;
    has %.expires;
    has Numeric $.ttl = 3600;          # 会话有效期（秒），每次读取时续期
    has Int $.max-sessions = 10000;    # 单进程最多保留的会话数

    method elems(--> Int) { %!data.elems }

    method has(Str:D $id --> Bool) {
        return False unless %!data{$id}:exists;
        if %!expires{$id} < now {
            self.drop($id);
            return False;
        }
        True
    }

    method create(--> Str) {
        self!evict;
        my Str $id = (1 .. 32).map({ '0123456789abcdef'.comb.pick }).join;
        %!data{$id} = %();
        %!expires{$id} = now + $!ttl;
        $id
    }

    # 返回存储中的会话 Hash（直接引用，修改即持久化）；未知会话返回空 Hash
    method get(Str:D $id --> Hash) {
        return %() unless self.has($id);
        %!expires{$id} = now + $!ttl;
        %!data{$id}
    }

    method drop(Str:D $id --> Nil) {
        %!data{$id}:delete;
        %!expires{$id}:delete;
    }

    # 清理过期项；容量满时淘汰最早过期的会话
    method !evict(--> Nil) {
        my $now = now;
        for %!expires.keys -> $id {
            self.drop($id) if %!expires{$id} < $now;
        }
        while %!data.elems >= $!max-sessions {
            my $oldest = %!expires.keys.min({ %!expires{$_} });
            last without $oldest;
            self.drop($oldest);
        }
    }
}

# 会话中间件：读取 Cookie 中的会话 id，把会话 Hash 注入 $ctx.attrs<session>；
# 新会话在响应时下发 Set-Cookie。用法：
#   $app.intercept('Setup', session-middleware());
#   $app.add('POST', '/login', -> $ctx { $ctx.attrs<session><user> = 'alice'; ... });
sub session-middleware(
    SessionStore $store = SessionStore.new,
    Str :$cookie-name = 'firefly.sid',
    Bool :$secure = False,
    Bool :$http-only = True,
    Str :$same-site = 'Lax',
--> Callable) is export {
    sub ($ctx, &next) {
        my Str $sid = $ctx.cookie($cookie-name);
        my Bool $new = !($sid.chars && $store.has($sid));
        $sid = $store.create if $new;

        my $session = $store.get($sid);
        $ctx.attrs<session> = $session;
        $ctx.attrs<session-id> = $sid;

        my $st = &next($ctx);

        if $new {
            $ctx.set-cookie(
                $cookie-name, $sid,
                :max-age($store.ttl.Int),
                :$secure,
                :$http-only,
                :$same-site,
            );
        }
        $st
    }
}
