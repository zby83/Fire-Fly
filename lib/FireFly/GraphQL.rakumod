unit module FireFly::GraphQL;

use Digest::SHA256::Native;
use JSON::Fast;
use FireFly::Status;
use FireFly::Context;

# GraphQL 是可选依赖：运行时按需加载，编译期不引用任何 GraphQL::* 类型。
# 注意：require 的符号只在同一词法作用域可见，因此 require 与间接查找必须放在同一个子程序里。
my sub gql-schema-class(--> Mu) {
    require GraphQL;
    ::('GraphQL::Schema');
}

# 统计选择集的最大深度与字段数量（复杂度）；fragment 按展开计数，重复 spread 防环。
# 超过 $cap 个字段后提前停止，避免嵌套 fragment 展开造成指数级遍历。
sub measure-selections(@selections, %fragments, Int $cap = 100_000 --> List) {
    my Int $max-depth = 0;
    my Int $cost = 0;
    my %active;

    my &walk;
    &walk = sub (@sels, Int $depth) {
        for @sels -> $sel {
            return if $cost > $cap;

            # 类名形如 GraphQL::...::QueryField，这里只比较末段以兼容不同命名空间
            my Str $kind = $sel.^name.split('::')[*-1];
            if $kind eq 'QueryField' {
                $cost++;
                $max-depth = $depth if $depth > $max-depth;
                walk($sel.selectionset, $depth + 1) if $sel.selectionset.elems;
            }
            elsif $kind eq 'FragmentSpread' {
                next if %active{$sel.name};
                my $frag = %fragments{$sel.name};
                next unless $frag.defined;
                %active{$sel.name} = True;
                walk($frag.selectionset, $depth);
                %active{$sel.name} = False;
            }
            elsif $kind eq 'InlineFragment' {
                walk($sel.selectionset, $depth) if $sel.selectionset.elems;
            }
        }
    };

    &walk(@selections, 1);
    ($max-depth, $cost);
}

# GraphQL over HTTP 适配：POST JSON / application/graphql，GET 查询（可关闭）
# 工程化能力：查询深度/复杂度限制、APQ（自动持久化查询，sha256 校验）
# 用法：
#   my $gql = GraphQLService.new(
#       schema        => 'type Query { hello: String }',
#       resolvers     => %( Query => %( hello => sub { 'world' } ) ),
#       max-depth     => 8,          # 0 表示不限制
#       max-complexity => 200,       # 字段总数上限，0 表示不限制
#   );
#   $gql.install($app);                       # 注册 POST /graphql 与 GET /graphql
#   $app.add('POST', '/api/graphql', $gql.handler);
#
# 解析器按 GraphQL 模块的约定使用具名参数，例如：
#   sub (:$name) { "Hello $name" }
class GraphQLService is export {
    has $!schema;
    has Lock $!lock .= new;

    # 是否允许 GET 查询（GraphQL over HTTP 建议只允许 query 操作）
    has Bool $.allow-get = True;

    # 查询限制：0 表示不限制
    has Int $.max-depth = 0;
    has Int $.max-complexity = 0;

    # 持久化查询注册表：sha256 十六进制 => 查询文本
    has %!persisted-queries;

    # 只接受已注册的持久化查询（生产环境可配合预注册表使用）
    has Bool $.persisted-only = False;

    # 允许 APQ 自动登记：客户端同时发送 query 与 sha256Hash 时写入注册表
    has Bool $.allow-persisted-registration = True;

    submethod TWEAK(
        Str :$schema,
        Str :$schema-file,
        :%resolvers,
        Int :$max-depth,
        Int :$max-complexity,
        :%persisted-queries,
        Bool :$persisted-only,
        Bool :$allow-persisted-registration,
    ) {
        die 'GraphQLService: 需要 :schema（SDL 字符串）或 :schema-file（SDL 文件路径）'
            unless $schema.defined || $schema-file.defined;
        die 'GraphQLService: :schema 与 :schema-file 只能二选一'
            if $schema.defined && $schema-file.defined;

        my Str $sdl = $schema.defined ?? $schema !! $schema-file.IO.slurp;
        my $schema-class;
        my $loaded = try { $schema-class = gql-schema-class(); True };
        die 'FireFly::GraphQL 需要 GraphQL 模块，请先安装：zef install GraphQL'
            unless $loaded;
        $!schema = $schema-class.new($sdl, resolvers => (%resolvers // %()));

        $!max-depth = $max-depth if $max-depth.defined;
        $!max-complexity = $max-complexity if $max-complexity.defined;
        $!persisted-only = $persisted-only if $persisted-only.defined;
        $!allow-persisted-registration = $allow-persisted-registration
            if $allow-persisted-registration.defined;

        die 'GraphQLService: :max-depth 不能为负数' if $!max-depth < 0;
        die 'GraphQLService: :max-complexity 不能为负数' if $!max-complexity < 0;

        %!persisted-queries = %persisted-queries if %persisted-queries;
    }

    # 底层 GraphQL::Schema，便于测试或二次扩展
    method schema() { $!schema }

    # 注册一条持久化查询，返回其 sha256（小写十六进制）
    method register-persisted(Str $query --> Str) {
        my Str $hash = sha256-hex($query);
        $!lock.protect({ %!persisted-queries{$hash} = $query });
        $hash
    }

    # 当前注册表快照
    method persisted-queries(--> Hash) {
        $!lock.protect({ %!persisted-queries.clone })
    }

    # 返回可直接交给 $app.add 的请求处理器
    method handler(--> Callable) {
        my $self = self;
        -> $ctx { $self!serve($ctx) }
    }

    # 注册到 FireFly::App；allow-get 为真时同时注册 GET
    method install($app, Str :$path = '/graphql' --> Nil) {
        my &h = self.handler;
        $app.add('POST', $path, &h);
        $app.add('GET', $path, &h) if $!allow-get;
    }

    method !serve(Context $ctx --> Status) {
        given $ctx.method.uc {
            when 'GET' {
                return self!method-not-allowed($ctx, ('POST',)) unless $!allow-get;
                self!serve-get($ctx);
            }
            when 'POST' {
                self!serve-post($ctx);
            }
            default {
                self!method-not-allowed($ctx, $!allow-get ?? ('GET', 'POST') !! ('POST',));
            }
        }
    }

    # POST：application/json（{query, variables, operationName, extensions}）
    # 或 application/graphql（原文查询）
    method !serve-post(Context $ctx --> Status) {
        my Str $ct = $ctx.request-header('content-type').lc;
        my Str $query = '';
        my %variables;
        my Str $operationName = '';
        my Str $hash = '';

        if $ct eq '' || $ct.contains('application/json') {
            my Str $body = $ctx.body-text;
            my $parsed = try from-json($body);
            return self!bad-request($ctx, 'Request body is not valid JSON.')
                unless $parsed.defined;
            unless $parsed ~~ Hash {
                return self!bad-request($ctx, 'Request body must be a JSON object.');
            }
            $query = ($parsed<query> // '').Str;
            if $parsed<variables>:exists && $parsed<variables>.defined {
                return self!bad-request($ctx, '"variables" must be a JSON object.')
                    unless $parsed<variables> ~~ Hash;
                %variables = %($parsed<variables>);
            }
            $operationName = $parsed<operationName>.defined ?? $parsed<operationName>.Str !! '';
            $hash = self!persisted-hash($parsed<extensions>);
        }
        elsif $ct.contains('application/graphql') {
            $query = $ctx.body-text;
        }
        else {
            return self!unsupported-media($ctx, 'Supported content types: application/json, application/graphql.');
        }

        self!dispatch($ctx, $query, %variables, $operationName, $hash, :!get,
                      :missing('Missing "query" field.'));
    }

    # GET：?query=...&variables=<JSON>&operationName=...&extensions=<JSON>；
    # 仅允许 query 操作
    method !serve-get(Context $ctx --> Status) {
        my Str $query = $ctx.query-param('query');
        my %variables;
        my Str $raw-vars = $ctx.query-param('variables');
        if $raw-vars.chars {
            my $parsed = try from-json($raw-vars);
            return self!bad-request($ctx, '"variables" is not valid JSON.') unless $parsed.defined;
            return self!bad-request($ctx, '"variables" must be a JSON object.') unless $parsed ~~ Hash;
            %variables = %($parsed);
        }

        my Str $operationName = $ctx.query-param('operationName');

        my Str $hash = '';
        my Str $raw-ext = $ctx.query-param('extensions');
        if $raw-ext.chars {
            my $ext = try from-json($raw-ext);
            return self!bad-request($ctx, '"extensions" is not valid JSON.') unless $ext.defined;
            $hash = self!persisted-hash($ext);
        }

        self!dispatch($ctx, $query, %variables, $operationName, $hash, :get,
                      :missing('Missing "query" query parameter.'));
    }

    # 解析持久化查询、校验请求、检查查询限制，然后执行
    method !dispatch(
        Context $ctx,
        Str $query,
        %variables,
        Str $operationName,
        Str $hash,
        Bool :$get,
        Str :$missing,
    --> Status) {
        my Str $q = $query;
        my Bool $has-query = $q.trim.chars.Bool;

        if $hash.chars {
            if $has-query {
                return self!bad-request($ctx, 'PersistedQueryHashMismatch')
                    if sha256-hex($q) ne $hash;

                my Bool $known = self!has-persisted($hash);
                if $!persisted-only {
                    return self!bad-request($ctx, 'Unknown persisted query hash.') unless $known;
                }
                elsif $!allow-persisted-registration && !$known {
                    self!save-persisted($hash, $q);
                }
            }
            else {
                $q = self!persisted-query($hash);
                return self!persisted-not-found($ctx) unless $q.chars;
            }
        }
        elsif !$has-query {
            return self!bad-request($ctx, $missing);
        }
        elsif $!persisted-only {
            return self!bad-request($ctx, 'Only persisted queries are allowed.')
                unless self!has-persisted(sha256-hex($q));
        }

        # GET 与限制检查都需要文档；POST 解析失败仍交给执行阶段返回 GraphQL 错误
        my $doc = try $!schema.document($q);
        my $op;
        $op = try $doc.GetOperation($operationName.chars ?? $operationName !! Str)
            if $doc.defined;

        if $get {
            return self!bad-request($ctx, 'Unable to parse or validate the query.')
                unless $doc.defined;
            return self!bad-request($ctx, 'Unable to determine the operation; provide "operationName".')
                unless $op.defined;
            return self!method-not-allowed($ctx, ('POST',), 'Mutations and subscriptions must use POST.')
                if $op.operation.lc ne 'query';
        }

        if $op.defined && ($!max-depth > 0 || $!max-complexity > 0) {
            my Int $cap = $!max-complexity > 0 ?? $!max-complexity !! 100_000;
            my ($depth, $cost) = measure-selections($op.selectionset, $doc.fragments, $cap);

            if $!max-complexity > 0 && $cost > $!max-complexity {
                return self!bad-request($ctx,
                    "Query complexity $cost exceeds the maximum of $!max-complexity.");
            }
            if $!max-depth > 0 && $depth > $!max-depth {
                return self!bad-request($ctx,
                    "Query depth $depth exceeds the maximum of $!max-depth.");
            }
        }

        self!run($ctx, $q, %variables, $operationName, $doc);
    }

    # 执行并输出 {data, errors}
    method !run(Context $ctx, Str $query, %variables, Str $operationName, $document --> Status) {
        my Str $opname = $operationName.chars ?? $operationName !! Str;

        # GraphQL::Schema 内部保存 errors/session 状态，串行执行避免并发相互影响
        my $resp = $!lock.protect({
            if $document.defined {
                $!schema.execute(
                    document      => $document,
                    variables     => %variables,
                    operationName => $opname,
                );
            }
            else {
                $!schema.execute(
                    $query,
                    variables     => %variables,
                    operationName => $opname,
                );
            }
        });

        my Str $text = '';
        my $ok = try { $text = $resp.to-json; True };
        unless $ok {
            return self!server-error($ctx, 'Failed to serialize the GraphQL response.');
        }

        my $data = try from-json($text);
        unless $data.defined {
            return self!server-error($ctx, 'Failed to serialize the GraphQL response.');
        }

        $ctx.json($data, :status(200));
    }

    # 从 extensions 中读取 APQ 的 sha256Hash
    method !persisted-hash($extensions --> Str) {
        return '' unless $extensions ~~ Hash;
        my $pq = $extensions<persistedQuery>;
        return '' unless $pq ~~ Hash;
        my $h = $pq<sha256Hash>;
        $h.defined ?? $h.Str.trim.lc !! '';
    }

    method !has-persisted(Str $hash) {
        $!lock.protect({ %!persisted-queries{$hash}:exists });
    }

    method !persisted-query(Str $hash --> Str) {
        $!lock.protect({ (%!persisted-queries{$hash} // '').Str });
    }

    method !save-persisted(Str $hash, Str $query) {
        $!lock.protect({ %!persisted-queries{$hash} = $query });
    }

    method !persisted-not-found(Context $ctx --> Status) {
        $ctx.json(%(errors => [%(message => 'PersistedQueryNotFound')]), :status(200));
    }

    method !bad-request(Context $ctx, Str $msg --> Status) {
        $ctx.json(%(errors => [%(message => $msg)]), :status(400));
    }

    method !unsupported-media(Context $ctx, Str $msg --> Status) {
        $ctx.json(%(errors => [%(message => $msg)]), :status(415));
    }

    method !server-error(Context $ctx, Str $msg --> Status) {
        $ctx.json(%(errors => [%(message => $msg)]), :status(500));
    }

    method !method-not-allowed(Context $ctx, @allow, Str $msg? --> Status) {
        $ctx.status = 405;
        $ctx.header('allow', @allow.join(', '));
        $ctx.content-type = 'text/plain; charset=utf-8';
        $ctx.body = $msg // 'Method Not Allowed';
        Stop;
    }
}
