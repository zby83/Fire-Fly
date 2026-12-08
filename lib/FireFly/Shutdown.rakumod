unit module FireFly::Shutdown;

# 进程级停机钩子登记表：长连接（WebSocket / MCP 流）在建立时登记，关闭时注销。
# run-app 收到 SIGINT / SIGTERM 后先执行全部钩子主动关闭长连接，再等待在途请求排空。
my Lock $lock .= new;
my %hooks;   # id => &hook
my Int $seq = 0;

# 登记一个停机钩子；hook 可返回 Promise，执行时会 await
sub register-shutdown(&hook --> Int) is export {
    $lock.protect: {
        my $id = ++$seq;
        %hooks{$id} = &hook;
        $id
    }
}

# 注销停机钩子；连接正常结束时调用，避免长期持有已关闭的会话
sub unregister-shutdown(Int:D $id --> Nil) is export {
    $lock.protect: { %hooks{$id}:delete }
}

# 当前登记的钩子数（测试与监控用）
sub shutdown-hook-count(--> Int) is export {
    $lock.protect: { %hooks.elems }
}

# 取出并清空全部钩子后并发执行；单个钩子异常不会阻塞其余钩子
sub run-shutdown-hooks(--> Promise) is export {
    my @hooks = $lock.protect: {
        my @h = %hooks.values;
        %hooks = %();
        @h
    };
    return Promise.kept unless @hooks.elems;

    my @running;
    for @hooks -> &hook {
        @running.push: start {
            try { await hook() }
        }
    }
    Promise.allof(|@running)
}
