unit module FireFly::MCP;

use JSON::Fast;
use FireFly::Status;
use FireFly::Context;
use FireFly::Metrics;
use FireFly::Shutdown;
use FireFly::RPC::JSONRPC;
use FireFly::WebSocket;

# 最小可用的 MCP 服务端：把 MCP 方法注册进 JSON-RPC 注册表，
# 复用单条/批量/通知/错误码等全部协议管线（Streamable HTTP，JSON 回复）。
class MCP is export {
    has Str $.name = 'firefly';
    has Str $.version = '0.1.0';
    # 服务端 → 客户端请求（elicitation）的默认超时（秒）
    has Numeric $.elicit-timeout = 60;

    has @!tools;
    has %!tool-handlers;
    has @!resources;
    has %!resource-handlers;
    has @!prompts;
    has %!prompt-handlers;
    # completion/complete 处理器与已安装的 JSON-RPC 注册表（用于 elicitation 出站请求）
    has $!completion;
    has $!rpc;

    # 结果内联预算：单次 tools/call 的文本超过该字符数就封装为信封并落盘。
    # 1 token 约 3.3 个 ASCII 字符或 1 个汉字，4096 字符约等于 1200 token。
    # 0 表示关闭信封（不落盘，原样返回）。
    has Int $.result-max-chars = 4096;

    # artifact 落盘目录；默认放在工作目录下，避免占用系统临时目录
    has Str $.artifact-dir = $*CWD.add('.firefly').add('artifacts').absolute;

    # artifact 保留时长（秒）；<= 0 表示不清理。清理在每次落盘时顺带执行
    has Int $.artifact-ttl = 86_400;

    # 是否自动注册 read_artifact / grep_artifact；关闭后信封里的路径需要自行处理
    has Bool $.artifact-tools = True;

    # 是否自动为声明了 full-description 的工具注册 firefly://index/tools/<name> resource
    has Bool $.auto-index-resources = True;

    # 单 server 工具数量硬约束；默认 8（设计文档 P3），0 表示不限制。
    # 计法：用户工具 + artifact 自动工具；artifact-tools => True 时预留 2 个槽位。
    has Int $.tool-max = 8;

    my @SUPPORTED = <2025-06-18 2025-03-26 2024-11-05>;

    method tool(Str:D $name, Str:D $description, %input-schema, &handler,
                Hash :$output-schema, Bool :$skip-check = False,
                Str :$full-description = '' --> Nil) {
        die "duplicate MCP tool '$name'" if %!tool-handlers{$name}:exists;

        # P3：工具数量硬约束——注册时就预检，尽早让用户看到。
        # 内部系统工具（artifact）跳过此检查，最终计数由 install() 兜底。
        if !$skip-check && $!tool-max > 0 {
            my Bool $has-artifact = %!tool-handlers<read_artifact>:exists;
            my Int $reserved = $!artifact-tools && !$has-artifact ?? 2 !! 0;
            my Int $total = %!tool-handlers.elems + 1 + $reserved;
            if $total > $!tool-max {
                my Str $extra = $reserved > 0 ?? "（含自动 artifact 工具 2 个）" !! '';
                die "MCP tool 数量超出上限（{$total} > {$!tool-max}）：注册 '$name' 后将有 {$total} 个工具"
                    ~ $extra ~ "；建议拆分为独立 server 或调大 tool-max（0 表示不限制）";
            }
        }

        %!tool-handlers{$name} = &handler;
        my %t = (
            name        => $name,
            description => $description,
            inputSchema => %input-schema,
        );
        %t<outputSchema> = $output-schema if $output-schema.defined;
        # P2：完整描述（散文 + 示例），不在 tools/list 里返回，改由 resource 按需披露
        %t<fullDescription> = $full-description if $full-description.chars;
        @!tools.push: %t;
    }

    # 注册静态资源；handler 接收 uri，返回文本（或可 JSON 化的数据）
    method resource(Str:D $uri, Str:D $name, &handler, Str :$description = '', Str :$mime-type = 'text/plain' --> Nil) {
        die "duplicate MCP resource '$uri'" if %!resource-handlers{$uri}:exists;
        %!resource-handlers{$uri} = &handler;
        my %r = uri => $uri, name => $name;
        %r<description> = $description if $description.defined && $description.chars;
        %r<mimeType> = $mime-type if $mime-type.defined && $mime-type.chars;
        @!resources.push(%r);
    }

    # 注册提示词模板；handler 接收参数 Hash，返回字符串或 messages 数组
    method prompt(Str:D $name, &handler, Str :$description = '', :@arguments = [] --> Nil) {
        die "duplicate MCP prompt '$name'" if %!prompt-handlers{$name}:exists;
        %!prompt-handlers{$name} = &handler;
        my %p = name => $name;
        %p<description> = $description if $description.defined && $description.chars;
        %p<arguments> = @arguments.List if @arguments.elems;
        @!prompts.push(%p);
    }

    method install(JSONRPC $rpc --> Nil) {
        my $self = self;
        $!rpc = $rpc;
        # artifact 工具排在用户工具之后，保持既有 tools/list 顺序稳定
        my Bool $has-read = %!tool-handlers<read_artifact>:exists;
        self!register-artifact-tools if $!artifact-tools && !$has-read;

        # P3 最终计数：所有工具（用户 + artifact）都注册完后再兜底检查一次
        if $!tool-max > 0 && @!tools.elems > $!tool-max {
            my Bool $added-artifact = $!artifact-tools && !$has-read;
            my Int $user-count = @!tools.elems - ($added-artifact ?? 2 !! 0);
            die "MCP tool 数量超出上限（{@!tools.elems} > {$!tool-max}）：当前 {$user-count} 个用户工具"
                ~ ($added-artifact ?? " + 2 个自动 artifact 工具" !! "")
                ~ "；建议拆分为独立 server 或调大 tool-max（0 表示不限制）";
        }

        # P2：为声明了 full-description 的工具自动注册 firefly://index/tools/<name> resource
        # 让模型按需取完整描述，避免 tools/list 被长描述撑大
        if $!auto-index-resources {
            for @!tools.grep(*<fullDescription>:exists) -> %t {
                my Str $uri = "firefly://index/tools/{%t<name>}";
                next if %!resource-handlers{$uri}:exists;
                $self.resource($uri, "工具说明：{%t<name>}",
                    -> $unused {
                        my %entry = %t;
                        %entry<inputSchema>:delete;   # resource 只放描述，inputSchema 在 tools/list 里已有
                        %entry<outputSchema>:delete if %entry<outputSchema>:exists;
                        to-json(%entry, :!pretty);
                    },
                    mime-type => 'application/json',
                    description => "{%t<name>} 完整说明与示例");
            }
        }

        $rpc.register('initialize', -> $params, $ctx { $self!initialize($params) });
        $rpc.register('notifications/initialized', -> $params, $ctx { Nil });
        $rpc.register('ping', -> $params, $ctx { %() });
        $rpc.register('tools/list', -> $params, $ctx {
            # P2：只返回短描述（description），完整描述（fullDescription）改由 resource 按需披露
            my @public-tools = @!tools.map: { my %copy = $_; %copy<fullDescription>:delete; %copy };
            %( tools => @public-tools.Array );
        });
        $rpc.register('tools/call', -> $params, $ctx { $self!tools-call($params, $ctx) });
        $rpc.register('resources/list', -> $params, $ctx { %( resources => @!resources.Array ) });
        $rpc.register('resources/read', -> $params, $ctx { $self!resources-read($params) });
        $rpc.register('prompts/list', -> $params, $ctx { %( prompts => @!prompts.Array ) });
        $rpc.register('prompts/get', -> $params, $ctx { $self!prompts-get($params) });
        $rpc.register('completion/complete', -> $params, $ctx { $self!completion-complete($params) });
    }

    # 注册补全处理器：接收 completion/complete 的完整 params，可返回
    #   值列表；或 %(values => [...], total => ..., hasMore => ...)；或 %(completion => ...)
    method completion(&handler --> Nil) { $!completion = &handler }

    # 向客户端发起 elicitation/create 并等待其响应（result 为 action / content）。
    # 工具处理器须声明第二个参数 $ctx 才能拿到当前请求上下文。
    method elicit($ctx, Str:D $message, %requested-schema, Numeric :$timeout --> Promise) {
        die 'elicit requires a request context' without $ctx;
        die 'elicit requires MCP.install() to be called first' without $!rpc;
        $!rpc.request-client($ctx, 'elicitation/create',
            %( message => $message, requestedSchema => %requested-schema ),
            timeout => ($timeout // $!elicit-timeout));
    }

    method !initialize($params) {
        my $requested = ($params ~~ Hash) ?? $params<protocolVersion> !! Nil;
        my $version = ($requested ~~ Str) && @SUPPORTED.grep(* eq $requested)
            ?? $requested
            !! @SUPPORTED[0];
        my %caps = tools => %();
        %caps<resources> = %() if @!resources.elems;
        %caps<prompts> = %() if @!prompts.elems;
        # completions 自 2025-06-18 引入，低版本不应声明
        %caps<completions> = %() if $!completion.defined && $version eq '2025-06-18';
        %(
            protocolVersion => $version,
            capabilities    => %caps,
            serverInfo      => %( name => $!name, version => $!version ),
        )
    }

    method !tools-call($params, $ctx) {
        my %p = ($params ~~ Hash) ?? $params !! %();
        my $name = (%p<name> ~~ Str) ?? %p<name> !! '';
        die JSONRPCError.new(:code(-32602), :message('Invalid params'),
                             :data('tool name is required'))
            unless $name.chars;

        my $handler = %!tool-handlers{$name};
        die JSONRPCError.new(:code(-32602), :message('Invalid params'),
                             :data("unknown tool '$name'"))
            unless $handler.defined;

        my %meta = @!tools.first({ $_<name> eq $name }) // %();
        my $args = %p<arguments> // %();
        my $result;
        my $is-error = False;
        try {
            # 处理器声明第二个参数时可拿到请求上下文（用于 elicitation 等出站请求）
            $result = $handler.count >= 2 ?? $handler($args, $ctx) !! $handler($args);
            CATCH {
                default {
                    $is-error = True;
                    $result = .message;
                }
            }
        }

        my Str $text = ($result ~~ Str) ?? $result !! to-json($result, :!pretty);
        my Bool $structured = !$is-error && (%meta<outputSchema>:exists)
            && ($result ~~ Associative || $result ~~ Positional);

        # 超大结果：落盘并只回信封。结构化数据同样落盘，避免 content 与
        # structuredContent 把同一份大结果计费两次。
        # artifact 自身的读写结果不封装，否则模型拿不到分页/检索内容。
        my Bool $meta-tool = $name eq 'read_artifact' || $name eq 'grep_artifact';
        if !$is-error && !$meta-tool && $!result-max-chars > 0
                && $text.chars > $!result-max-chars {
            my %env = self!envelope($name, $text);
            return %(
                content => [ %(type => 'text', text => to-json(%env, :!pretty)), ],
                isError => False,
            );
        }

        # 声明了 outputSchema 时结构化数据已含全部信息，text 只放一句摘要，
        # 否则同一份数据会在上下文里出现两次。
        if $structured {
            return %(
                content => [ %(type => 'text', text => "已返回结构化结果（{$text.chars} 字符）"), ],
                isError => False,
                structuredContent => $result,
            );
        }

        %(
            # 注意：数组构造器会把 Hash 展开成 Pair，尾逗号用于保留单个 Hash 元素
            content => [ %(type => 'text', text => $text), ],
            isError => $is-error,
        )
    }

    # ---- 结果信封与 artifact 工具（Token 预算：大结果不进上下文） ----

    # 注册读/检索落盘结果的工具；描述保持简短，参数 schema 保留（调用需要）
    method !register-artifact-tools(--> Nil) {
        self.tool('read_artifact', '分页读取落盘结果',
            %(
                type => 'object',
                properties => %(
                    path   => %( type => 'string', description => '结果落盘的绝对路径' ),
                    offset => %( type => 'integer', description => '起始行，0 起，默认 0' ),
                    limit  => %( type => 'integer', description => '最多返回行数，默认 200' ),
                ),
                required => ['path'],
            ),
            -> %args { self!read-artifact(%args) }, :skip-check);

        self.tool('grep_artifact', '检索落盘结果',
            %(
                type => 'object',
                properties => %(
                    path        => %( type => 'string', description => '结果落盘的绝对路径' ),
                    pattern     => %( type => 'string', description => '检索文本（字面量）' ),
                    context     => %( type => 'integer', description => '每条匹配附带的上下文行数，默认 0' ),
                    max_matches => %( type => 'integer', description => '最多匹配数，默认 50' ),
                    ignore_case => %( type => 'boolean', description => '忽略大小写' ),
                ),
                required => ['path', 'pattern'],
            ),
            -> %args { self!grep-artifact(%args) }, :skip-check);
    }

    # 落盘完整结果并返回信封；同时顺带清理过期 artifact
    method !envelope(Str:D $tool, Str:D $text --> Hash) {
        self!cleanup-artifacts;
        my $dir = $!artifact-dir.IO;
        $dir.mkdir unless $dir.d;

        my Str $safe = $tool.subst(/<-[ \w \-]>/, '_', :g);
        my Str $stamp = "{now.Int}-{(^1_000_000).pick.fmt('%06d')}";
        my $file = $dir.add("{$safe}-{$stamp}.txt");
        $file.spurt($text, :enc('utf-8'));

        my Int $bytes = $file.s;
        my Str $preview = $text.chars > 500 ?? $text.substr(0, 500) !! $text;
        %(
            truncated    => True,
            summary      => "结果共 {$bytes} 字节（{$text.chars} 字符），超出内联上限 {$!result-max-chars} 字符，完整数据已落盘。",
            preview      => $preview,
            artifact      => $file.absolute,
            total_bytes  => $bytes,
            hint         => '先用 grep_artifact(path, pattern) 定位，再用 read_artifact(path, offset, limit) 分页读取，不要整文件重读。',
        )
    }

    # 清理超过 TTL 的 artifact
    method !cleanup-artifacts(--> Nil) {
        return if $!artifact-ttl <= 0;
        my $dir = $!artifact-dir.IO;
        return unless $dir.d;
        my $cutoff = now - $!artifact-ttl;
        for $dir.dir.grep(*.f) -> $f {
            try { $f.unlink if $f.modified < $cutoff }
        }
    }

    # 校验路径必须位于 artifact 目录内（解析符号链接后再比对），返回实际文件
    method !artifact-file(Str:D $raw, Str:D $key = 'path' --> IO::Path) {
        die "$key 不能为空" unless $raw.trim.chars;
        my $root = $!artifact-dir.IO.absolute;
        my $p = IO::Path.new($raw.trim).absolute;
        die "文件不存在：$raw" unless $p.IO.f;
        my $real = $p.IO.resolve.absolute;
        my Str $rel = $real.IO.relative($root);
        die "只允许访问 artifact 目录内的文件（{$root}）"
            if $rel.IO.is-absolute || $rel eq '..' || $rel.starts-with('../') || $rel.starts-with('..\\');
        $real.IO
    }

    method !read-artifact(%args --> Hash) {
        my $path = self!artifact-file((%args<path> // '').Str);
        my Int $offset = (%args<offset> // 0).Int;
        my Int $limit = (%args<limit> // 200).Int;
        die 'offset 不能为负数' if $offset < 0;
        die 'limit 必须大于 0' if $limit <= 0;

        my @lines = $path.slurp(:enc('utf-8')).lines;
        my Int $total = @lines.elems;
        $offset = $total if $offset > $total;
        my Int $end = min($total, $offset + $limit);
        my @slice = $end > $offset ?? @lines[$offset ..^ $end] !! ();
        my Bool $eof = $end >= $total;

        %(
            path        => $path.absolute,
            total_lines => $total,
            offset      => $offset,
            lines       => @slice.Array,
            next_offset => ($eof ?? Nil !! $end),
            eof         => $eof,
        )
    }

    method !grep-artifact(%args --> Hash) {
        my $path = self!artifact-file((%args<path> // '').Str);
        my Str $pattern = (%args<pattern> // '').Str;
        die 'pattern 不能为空' unless $pattern.chars;
        my Int $ctx-lines = (%args<context> // 0).Int;
        my Int $max = (%args<max_matches> // 50).Int;
        die 'context 不能为负数' if $ctx-lines < 0;
        die 'max_matches 必须大于 0' if $max <= 0;

        my Bool $ignore-case = (%args<ignore_case> // False).Bool;

        my @lines = $path.slurp(:enc('utf-8')).lines;
        my Int $total = @lines.elems;

        my Str $needle = $ignore-case ?? $pattern.lc !! $pattern;
        my @matches;
        my Int $total-matches = 0;
        for @lines.kv -> Int $i, Str $line {
            my Str $hay = $ignore-case ?? $line.lc !! $line;
            next unless $hay.contains($needle);
            $total-matches++;
            next if @matches.elems >= $max;

            my Int $from = max(0, $i - $ctx-lines);
            my Int $to = min($total - 1, $i + $ctx-lines);
            my @context;
            for $from .. $to -> Int $j {
                @context.push: %( line => $j, text => @lines[$j] );
            }
            @matches.push: %( line => $i, text => $line, context => @context.Array );
        }

        %(
            path          => $path.absolute,
            total_lines   => $total,
            total_matches => $total-matches,
            matches       => @matches.Array,
            truncated     => $total-matches > @matches.elems,
        )
    }

    method !completion-complete($params) {
        my %p = ($params ~~ Hash) ?? $params !! %();
        die JSONRPCError.new(:code(-32601), :message('Method not found'),
                             :data('completion handler is not registered'))
            unless $!completion.defined;

        my $ref = %p<ref>;
        die JSONRPCError.new(:code(-32602), :message('Invalid params'),
                             :data('ref is required'))
            unless $ref ~~ Hash;
        my $arg = %p<argument>;
        die JSONRPCError.new(:code(-32602), :message('Invalid params'),
                             :data('argument.name is required'))
            unless ($arg ~~ Hash) && ($arg<name> ~~ Str) && $arg<name>.chars;

        my $completion = $!completion(%p);
        if $completion ~~ Positional {
            %( completion => %( values => $completion.Array ) )
        }
        elsif $completion ~~ Hash {
            $completion<completion>:exists ?? $completion !! %( completion => $completion )
        }
        else {
            die JSONRPCError.new(:code(-32603), :message('Internal error'),
                                 :data('completion handler must return a list or hash'))
        }
    }

    method !resources-read($params) {
        my %p = ($params ~~ Hash) ?? $params !! %();
        my $uri = (%p<uri> ~~ Str) ?? %p<uri> !! '';
        die JSONRPCError.new(:code(-32602), :message('Invalid params'),
                             :data('resource uri is required'))
            unless $uri.chars;

        my $handler = %!resource-handlers{$uri};
        die JSONRPCError.new(:code(-32602), :message('Invalid params'),
                             :data("unknown resource '$uri'"))
            unless $handler.defined;

        my $data = $handler($uri);
        my $text = ($data ~~ Str) ?? $data !! to-json($data, :!pretty);

        my %meta = @!resources.first({ $_<uri> eq $uri }) // %();
        my %item = uri => $uri, text => $text;
        %item<mimeType> = %meta<mimeType> if %meta<mimeType>:exists;

        # 尾逗号用于让数组保留单个 Hash 元素
        %( contents => [ %item, ] )
    }

    method !prompts-get($params) {
        my %p = ($params ~~ Hash) ?? $params !! %();
        my $name = (%p<name> ~~ Str) ?? %p<name> !! '';
        die JSONRPCError.new(:code(-32602), :message('Invalid params'),
                             :data('prompt name is required'))
            unless $name.chars;

        my $handler = %!prompt-handlers{$name};
        die JSONRPCError.new(:code(-32602), :message('Invalid params'),
                             :data("unknown prompt '$name'"))
            unless $handler.defined;

        my $args = (%p<arguments> ~~ Hash) ?? %p<arguments> !! %();
        my $rendered = $handler($args);

        my @messages;
        if $rendered ~~ Str {
            @messages.push: %( role => 'user', content => %( type => 'text', text => $rendered ) );
        }
        elsif $rendered ~~ Positional {
            @messages = $rendered.List;
        }
        else {
            @messages.push: $rendered;
        }

        my %meta = @!prompts.first({ $_<name> eq $name }) // %();
        my %out = messages => @messages;
        %out<description> = %meta<description> if %meta<description>:exists;
        %out
    }
}

# MCP Streamable HTTP 传输层：
#   POST   /mcp  JSON-RPC（initialize 时下发 Mcp-Session-Id）
#   GET    /mcp  SSE 服务端推送流（心跳 + send() 写入的消息，支持 Last-Event-ID 续传）
#   DELETE /mcp  终止会话（可用 allow-delete 关闭，关闭后返回 405）
# 所有 /mcp 请求都校验 Origin、MCP-Protocol-Version 与 Accept；除 initialize 外均要求有效会话。
class MCPHTTPTransport is export {
    has JSONRPC $.rpc is required;
    has Str $.path = '/mcp';
    # 心跳间隔（秒）；<= 0 关闭心跳
    has Numeric $.keepalive = 15;
    has Bool $.require-session = True;
    # Origin 白名单：非空时不匹配的请求返回 403（未携带 Origin 的客户端放行）
    has @.origin-whitelist;
    # 是否挂载 DELETE /mcp；关闭时 DELETE 返回 405（Allow: GET, POST）
    has Bool $.allow-delete = True;
    # 每个会话保留的 SSE 历史事件数，用于 Last-Event-ID 续传；0 表示不保留
    has Int $.history = 128;
    # 可选指标注册表：会话数、消息数、拒绝数
    has MetricsRegistry $.metrics;

    my @PROTOCOL = <2025-06-18 2025-03-26 2024-11-05>;

    has %.sessions;
    has Lock $!lock .= new;

    # 幂等声明本传输层指标
    method !setup-metrics(--> Nil) {
        return without $!metrics;
        $!metrics.gauge('firefly_mcp_sessions', help => 'Active MCP sessions by transport');
        $!metrics.counter('firefly_mcp_messages_total', help => 'MCP messages by transport');
        $!metrics.counter('firefly_mcp_rejected_total', help => 'Rejected MCP requests by transport and reason');
    }

    method !count-message(Int $n = 1 --> Nil) {
        $!metrics.inc('firefly_mcp_messages_total', transport => 'http', by => $n) with $!metrics;
    }

    # 统一记录拒绝原因并返回错误响应
    method !reject(Context $ctx, Int $status, Str $reason, Str $message --> Status) {
        $!metrics.inc('firefly_mcp_rejected_total', transport => 'http', reason => $reason) with $!metrics;
        $ctx.halt(:status($status), :msg($message))
    }

    # 挂到 FireFly::App 上
    method install($app --> Nil) {
        $app.add('POST', $!path, -> $ctx { self.post($ctx) });
        $app.add('GET', $!path, -> $ctx { self.get($ctx) });
        $app.add('DELETE', $!path, -> $ctx { self.delete($ctx) }) if $!allow-delete;
    }

    # 服务端主动向某个会话的 GET SSE 流推送一条消息；会话不存在返回 False。
    # 每条消息分配递增 id 并进入历史，供 Last-Event-ID 续传。
    method send(Str:D $sid, Str:D $message --> Bool) {
        my %event;
        my $ch;
        my $ok = $!lock.protect: {
            my $s = %.sessions{$sid};
            with $s {
                $s<event-id>++;
                my $id = $s<event-id>;
                my $text = "id: $id\ndata: $message\n\n";
                $s<history>.push: %( id => $id, text => $text );
                if $!history <= 0 {
                    $s<history> = [];
                }
                elsif $s<history>.elems > $!history {
                    $s<history>.splice(0, $s<history>.elems - $!history);
                }
                %event = %( id => $id, text => $text );
                $ch = $s<channel>;
                True
            }
            else {
                False
            }
        };
        return False unless $ok;
        $ch.send(%event);
        True
    }

    method post(Context $ctx --> Status) {
        self!setup-metrics;
        return self!reject($ctx, 403, 'origin', 'Forbidden')
            unless self!origin-ok($ctx);
        return self!reject($ctx, 400, 'protocol-version', 'Unsupported protocol version')
            unless self!version-ok($ctx);
        return self!reject($ctx, 406, 'accept', 'Not Acceptable')
            unless self!accepts(self!header($ctx, 'accept'), 'application/json')
                && self!accepts(self!header($ctx, 'accept'), 'text/event-stream');

        my $ct = self!header($ctx, 'content-type');
        my $media = ($ct.defined && $ct.chars) ?? $ct.split(';')[0].trim.lc !! '';
        return self!reject($ctx, 415, 'content-type', 'Unsupported Media Type')
            unless $media eq 'application/json';

        my $parsed;
        my $ok = try { $parsed = from-json($ctx.body-text); True } // False;
        self!count-message($ok && $parsed ~~ Positional ?? $parsed.elems !! 1);

        my $sid = self!header($ctx, 'mcp-session-id');

        if ($ok && self!is-initialize($parsed)) {
            # initialize 建立新会话（即使带了旧 id 也重新签发）
            $sid = self!new-session;
            $ctx.header('mcp-session-id', $sid);
        }
        elsif $!require-session {
            return self!reject($ctx, 400, 'missing-session', 'Missing Mcp-Session-Id')
                unless $sid.defined && $sid.chars;
            return self!reject($ctx, 404, 'unknown-session', 'Session not found')
                unless $!lock.protect: { %.sessions{$sid}:exists };
        }

        # 本次请求内允许工具处理器发起服务端 → 客户端请求（elicitation），
        # 经该会话的 GET SSE 流下发，客户端响应通过新的 POST 回来。
        $ctx.attrs<jsonrpc-outbound> = -> Str $json {
            self.send($sid, $json)
        } if $sid.defined && $sid.chars;

        my $out = $!rpc.handle-payload($ctx.body-text, $ctx);
        return $ctx.text('', :status(202)) unless $out.defined;
        $ctx.json($out)
    }

    method get(Context $ctx --> Status) {
        self!setup-metrics;
        return self!reject($ctx, 403, 'origin', 'Forbidden')
            unless self!origin-ok($ctx);
        return self!reject($ctx, 400, 'protocol-version', 'Unsupported protocol version')
            unless self!version-ok($ctx);
        return self!reject($ctx, 406, 'accept', 'Not Acceptable')
            unless self!accepts(self!header($ctx, 'accept'), 'text/event-stream');

        my $sid = self!header($ctx, 'mcp-session-id');
        return self!reject($ctx, 400, 'missing-session', 'Missing Mcp-Session-Id')
            unless $sid.defined && $sid.chars;

        my %s = $!lock.protect: { %.sessions{$sid} // %() };
        return self!reject($ctx, 404, 'unknown-session', 'Session not found') unless %s.elems;

        $ctx.status = 200;
        $ctx.content-type = 'text/event-stream; charset=utf-8';
        $ctx.header('cache-control', 'no-cache');
        $ctx.header('x-accel-buffering', 'no');
        $ctx.header('mcp-session-id', $sid);

        my $ch = %s<channel>;
        my $stop = %s<stop>;
        my $ka = $!keepalive;

        # Last-Event-ID 续传：数字时先补发该 id 之后仍保留在历史中的事件，
        # 并跳过通道里已经包含在历史中的旧事件，避免重复投递。
        my @replay;
        my $replay-max = 0;
        my $last-raw = self!header($ctx, 'last-event-id');
        if $last-raw.defined && $last-raw.trim ~~ /^ \d+ $/ {
            my $last = $last-raw.trim.Int;
            $!lock.protect: {
                my $s = %.sessions{$sid};
                for @($s<history>) -> %ev {
                    @replay.push: %ev<text> if %ev<id> > $last;
                    $replay-max = %ev<id> if %ev<id> > $replay-max;
                }
            }
        }

        # 停机、DELETE、客户端断开都收敛到 finish：注销钩子并用 $end 显式 done，
        # 避免 keepalive 的 whenever 让 supply 永不完成。
        my $end = Supplier.new;
        my Bool $finished = False;
        my $hook;
        my &detach = -> { unregister-shutdown($hook) with $hook };
        my &finish = -> {
            return if $finished;
            $finished = True;
            detach();
            $end.emit(True);
        };

        $hook = register-shutdown({ try $stop.keep });
        $stop.then({ finish() });

        $ctx.body = supply {
            whenever $end.Supply { done }
            for @replay -> $text { emit $text.encode }
            if $ka > 0 {
                whenever Supply.interval($ka) {
                    emit ": keepalive\n\n".encode;
                }
            }
            whenever $ch -> %ev {
                next if $replay-max > 0 && %ev<id> <= $replay-max;
                emit %ev<text>.encode;
            }
        }.on-close({ detach() });
        Continue
    }

    method delete(Context $ctx --> Status) {
        self!setup-metrics;
        return self!reject($ctx, 403, 'origin', 'Forbidden')
            unless self!origin-ok($ctx);
        return self!reject($ctx, 400, 'protocol-version', 'Unsupported protocol version')
            unless self!version-ok($ctx);
        my $sid = self!header($ctx, 'mcp-session-id');
        return self!reject($ctx, 400, 'missing-session', 'Missing Mcp-Session-Id')
            unless $sid.defined && $sid.chars;

        my %s = $!lock.protect: {
            my $s = %.sessions{$sid};
            %.sessions{$sid}:delete;
            $s // %();
        };
        return self!reject($ctx, 404, 'unknown-session', 'Session not found') unless %s.elems;

        %s<stop>.keep;
        %s<channel>.close;
        $!metrics.dec('firefly_mcp_sessions', transport => 'http') with $!metrics;

        $ctx.status = 204;
        $ctx.body = Nil;
        Continue
    }

    method !new-session(--> Str) {
        my $id = ('0123456789abcdef' x 32).comb.pick(32).join;
        $!lock.protect: {
            %.sessions{$id} = %(
                channel  => Channel.new,
                stop     => Promise.new,
                created  => now,
                event-id => 0,
                history  => [],
            );
        }
        $!metrics.inc('firefly_mcp_sessions', transport => 'http') with $!metrics;
        $id
    }

    method !is-initialize($msg --> Bool) {
        my sub one($m) { $m ~~ Hash && (($m<method> // '') ~~ Str) && (($m<method> // '') eq 'initialize') }
        $msg ~~ Positional ?? $msg.grep({ one($_) }).elems > 0 !! one($msg)
    }

    method !header(Context $ctx, Str:D $name --> Str) {
        my $v = $ctx.request.defined ?? $ctx.request.header($name) !! Nil;
        ($v ~~ Str) ?? $v !! Nil
    }

    # Origin 校验：未配置白名单或请求没有 Origin 时放行
    method !origin-ok(Context $ctx --> Bool) {
        return True unless $ctx.request.defined;
        origin-allowed($ctx.request, @!origin-whitelist)
    }

    # MCP-Protocol-Version：缺省时按规范降级为 2025-03-26 处理；显式给出时必须受支持
    method !version-ok(Context $ctx --> Bool) {
        my $pv = self!header($ctx, 'mcp-protocol-version');
        return True unless $pv.defined && $pv.chars;
        so @PROTOCOL.grep(* eq $pv);
    }

    method !accepts($header, Str:D $type --> Bool) {
        # Streamable HTTP 要求客户端显式声明可接受的内容类型
        return False unless $header.defined && $header ~~ Str && $header.trim.chars;
        my $major = $type.split('/')[0];
        for $header.split(',') -> $part {
            my $t = $part.split(';')[0].trim.lc;
            return True if $t eq $type || $t eq '*/*' || $t eq "$major/*";
        }
        False
    }
}

# MCP over WebSocket 传输：每个连接即一个会话，复用同一 JSON-RPC 注册表
# （initialize / tools / resources / prompts 全部走协议层）。
# 客户端连接后直接发送 JSON-RPC 文本帧；服务端通过 send() 推送文本消息，
# 通常为 MCP notification。路径默认 /mcp/ws。
class MCPWebSocketTransport is export {
    has JSONRPC $.rpc is required;
    has Str $.path = '/mcp/ws';
    has Numeric $.heartbeat = 15;
    # Origin 白名单：非空时不匹配的握手返回 403（未携带 Origin 的客户端放行）
    has @.origin-whitelist;
    # 单个入站消息字节上限，0 表示不限制；超限以 1009 关闭连接
    has Int $.max-message-size = 0;
    # 同时在线会话上限，0 表示不限制；超限的新连接在握手前返回 503
    has Int $.max-sessions = 0;
    # 新会话建立后回调：(Str $sid, $session)。可用于记录或主动推送
    has $.on-session;
    # 会话结束后回调：(Str $sid)
    has $.on-close;
    # 可选指标注册表：会话数、消息数、拒绝数
    has MetricsRegistry $.metrics;

    has %.sessions;
    has Lock $!lock .= new;
    has Int $!seq = 0;

    # 挂到 FireFly::App 上
    method install($app --> Nil) {
        $app.add('GET', $!path, -> $ctx { self.handle($ctx) });
    }

    method handle(Context $ctx --> Status) {
        if $!metrics.defined {
            $!metrics.gauge('firefly_mcp_sessions', help => 'Active MCP sessions by transport');
            $!metrics.counter('firefly_mcp_messages_total', help => 'MCP messages by transport');
            $!metrics.counter('firefly_mcp_rejected_total', help => 'Rejected MCP requests by transport and reason');
        }
        if $!max-sessions > 0 && self.session-count >= $!max-sessions {
            $!metrics.inc('firefly_mcp_rejected_total', transport => 'ws', reason => 'max-sessions') with $!metrics;
            return $ctx.halt(:status(503), :msg('Too Many Sessions'));
        }

        my $self = self;
        my $on-session = $!on-session;
        my $on-close = $!on-close;
        my $metrics = $!metrics;

        ws-jsonrpc($ctx, $!rpc, heartbeat => $!heartbeat,
                   origin-whitelist => @!origin-whitelist,
                   max-message-size => $!max-message-size,
                   metrics => $metrics,
                   on-message => -> $m {
            $metrics.inc('firefly_mcp_messages_total', transport => 'ws') with $metrics;
        },
                   on-session => -> $session {
            my $sid = $self!register($session);
            $on-session($sid, $session) if $on-session.defined;

            start {
                await $session.closed-promise;
                $self!unregister($sid);
                $on-close($sid) if $on-close.defined;
            }
        });
    }

    # 向指定会话推送一条文本消息（JSON 序列化后的通知等）；会话不存在返回 False
    method send(Str:D $sid, Str:D $message --> Bool) {
        my $session = $!lock.protect: { %.sessions{$sid} };
        return False without $session;
        $session.send($message);
        True;
    }

    method session-count(--> Int) {
        $!lock.protect: { %.sessions.elems };
    }

    method !register($session --> Str) {
        my $sid = $!lock.protect: {
            my $id = 'ws-' ~ (++$!seq);
            %.sessions{$id} = $session;
            $id;
        }
        $!metrics.inc('firefly_mcp_sessions', transport => 'ws') with $!metrics;
        $sid
    }

    method !unregister(Str:D $sid --> Nil) {
        $!lock.protect: { %.sessions{$sid}:delete };
        $!metrics.dec('firefly_mcp_sessions', transport => 'ws') with $!metrics;
    }
}
