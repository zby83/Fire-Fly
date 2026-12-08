unit module FireFly::GraphQL;

use JSON::Fast;
use FireFly::Status;
use FireFly::Context;
use GraphQL;

# GraphQL over HTTP 适配：POST JSON / application/graphql，GET 查询（可关闭）
# 用法：
#   my $gql = GraphQLService.new(
#       schema    => 'type Query { hello: String }',
#       resolvers => %( Query => %( hello => sub { 'world' } ) ),
#   );
#   $gql.install($app);                       # 注册 POST /graphql 与 GET /graphql
#   $app.add('POST', '/api/graphql', $gql.handler);
#
# 解析器按 GraphQL 模块的约定使用具名参数，例如：
#   sub (:$name) { "Hello $name" }
class GraphQLService is export {
    has GraphQL::Schema $!schema;
    has Lock $!lock .= new;

    # 是否允许 GET 查询（GraphQL over HTTP 建议只允许 query 操作）
    has Bool $.allow-get = True;

    submethod TWEAK(Str :$schema, Str :$schema-file, :%resolvers) {
        die 'GraphQLService: 需要 :schema（SDL 字符串）或 :schema-file（SDL 文件路径）'
            unless $schema.defined || $schema-file.defined;
        die 'GraphQLService: :schema 与 :schema-file 只能二选一'
            if $schema.defined && $schema-file.defined;

        my Str $sdl = $schema.defined ?? $schema !! $schema-file.IO.slurp;
        $!schema = GraphQL::Schema.new($sdl, resolvers => (%resolvers // %()));
    }

    # 底层 GraphQL::Schema，便于测试或二次扩展
    method schema(--> GraphQL::Schema) { $!schema }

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

    # POST：application/json（{query, variables, operationName}）或 application/graphql（原文查询）
    method !serve-post(Context $ctx --> Status) {
        my Str $ct = $ctx.request-header('content-type').lc;
        my Str $query = '';
        my %variables;
        my Str $operationName = '';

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
        }
        elsif $ct.contains('application/graphql') {
            $query = $ctx.body-text;
        }
        else {
            return self!unsupported-media($ctx, 'Supported content types: application/json, application/graphql.');
        }

        return self!bad-request($ctx, 'Missing "query" field.') unless $query.trim.chars;
        self!run($ctx, $query, %variables, $operationName);
    }

    # GET：?query=...&variables=<JSON>&operationName=...；仅允许 query 操作
    method !serve-get(Context $ctx --> Status) {
        my Str $query = $ctx.query-param('query');
        return self!bad-request($ctx, 'Missing "query" query parameter.') unless $query.trim.chars;

        my %variables;
        my Str $raw-vars = $ctx.query-param('variables');
        if $raw-vars.chars {
            my $parsed = try from-json($raw-vars);
            return self!bad-request($ctx, '"variables" is not valid JSON.') unless $parsed.defined;
            return self!bad-request($ctx, '"variables" must be a JSON object.') unless $parsed ~~ Hash;
            %variables = %($parsed);
        }

        my Str $operationName = $ctx.query-param('operationName');

        # 解析文档以确认操作类型；解析/校验失败按请求错误处理
        my $doc = try $!schema.document($query);
        unless $doc.defined {
            return self!bad-request($ctx, 'Unable to parse or validate the query.');
        }
        my $op = try $doc.GetOperation($operationName.chars ?? $operationName !! Str);
        unless $op.defined {
            return self!bad-request($ctx, 'Unable to determine the operation; provide "operationName".');
        }
        if $op.operation.lc ne 'query' {
            return self!method-not-allowed($ctx, ('POST',), 'Mutations and subscriptions must use POST.');
        }

        self!run($ctx, $query, %variables, $operationName);
    }

    # 执行并输出 {data, errors}
    method !run(Context $ctx, Str $query, %variables, Str $operationName --> Status) {
        # GraphQL::Schema 内部保存 errors/session 状态，串行执行避免并发相互影响
        my $resp = $!lock.protect({
            $!schema.execute(
                $query,
                variables     => %variables,
                operationName => ($operationName.chars ?? $operationName !! Str),
            );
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
