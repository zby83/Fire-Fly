unit module FireFly::Router;

# 约束只允许白名单，避免运行期动态构造正则（Raku 不支持）
my %CONSTRAINT =
    int   => rx/ ^ <[0..9]>+ $ /,
    uuid  => rx/ ^ <[0..9a..f]> ** 8 '-' <[0..9a..f]> ** 4 '-' <[0..9a..f]> ** 4
                '-' <[0..9a..f]> ** 4 '-' <[0..9a..f]> ** 12 $ /,
    alpha => rx/ ^ <[A..Za..z]>+ $ /,
    slug  => rx/ ^ <[A..Za..z0..9]>+ % '-' $ /,
    any   => rx/ ^ .+ $ /;

class Segment {
    has Str $.kind;
    has Str $.value;
    has Str $.constraint = 'any';
}

class Route {
    has Str $.method;
    has @.segs;
    has &.handler;
    has Int $.order = 0;
    has Int $.score = 0;
    has Bool $.has-rest = False;
}

class RouteMatch is export {
    has Bool $.matched = False;
    has &.handler;
    has %.params;
    has Bool $.method-not-allowed = False;
    has @.allow;
    has Bool $.head-fallback = False;
}

class Router is export {
    has %.static;
    has @!routes;
    has @!sorted;

    method add(Str:D $method, Str:D $tmpl, &handler --> Nil) {
        my $m = $method.uc;
        my @segs = self!parse-template($tmpl);

        # 通配方法（'*'）用于挂载子应用：不进入静态表，按普通路由参与匹配
        if $m ne '*' && @segs.grep(*.kind ne 'static').elems == 0 {
            my $path = @segs.elems == 0 ?? '/' !! '/' ~ @segs.map(*.value).join('/');
            %!static{$m}{$path} = &handler;
            return;
        }

        my $score = @segs.grep(*.kind eq 'static').elems * 100
                  + @segs.grep(*.kind eq 'param').elems;

        @!routes.push: Route.new(
            method   => $m,
            segs     => @segs,
            handler  => &handler,
            order    => @!routes.elems,
            score    => $score,
            has-rest => @segs.tail.kind eq 'rest',
        );

        # 静态段多者优先；rest 放最后；段数多者优先；同分按注册顺序
        @!sorted = @!routes.sort({
            (-$^a.score, ($^a.has-rest ?? 1 !! 0), -$^a.segs.elems, $^a.order)
            cmp
            (-$^b.score, ($^b.has-rest ?? 1 !! 0), -$^b.segs.elems, $^b.order)
        }).Array;
    }

    method match(Str:D $method, Str:D $path --> RouteMatch) {
        my $m = $method.uc;
        my $p = self!normalize($path);

        if (%!static{$m}:exists) && (%!static{$m}{$p}:exists) {
            return RouteMatch.new(matched => True, handler => %!static{$m}{$p});
        }

        # HEAD 没有显式路由时回退到 GET，由适配层裁掉 body
        if $m eq 'HEAD' && (%!static{'GET'}:exists) && (%!static{'GET'}{$p}:exists) {
            return RouteMatch.new(
                matched      => True,
                handler      => %!static{'GET'}{$p},
                head-fallback => True,
            );
        }

        my @segs = self!segments($p);
        my @allow;

        for @!sorted -> $r {
            my $params = self!match-segs($r, @segs);
            next unless $params.defined;

            if $r.method eq $m || $r.method eq '*' {
                return RouteMatch.new(
                    matched => True,
                    handler => $r.handler,
                    params  => $params,
                );
            }
            if $m eq 'HEAD' && $r.method eq 'GET' {
                return RouteMatch.new(
                    matched       => True,
                    handler       => $r.handler,
                    params        => $params,
                    head-fallback => True,
                );
            }
            @allow.push: $r.method;
        }

        for %!static.keys -> $other {
            @allow.push: $other if (%!static{$other}{$p}:exists) && $other ne $m;
        }

        return RouteMatch.new(
            method-not-allowed => True,
            allow              => @allow.unique.sort.Array,
        ) if @allow;

        RouteMatch.new
    }

    method allowed-methods(Str:D $path --> List) {
        my $p = self!normalize($path);
        my @methods;
        for %!static.keys -> $m {
            @methods.push: $m if %!static{$m}{$p}:exists;
        }
        my @segs = self!segments($p);
        for @!sorted -> $r {
            # 通配路由（挂载）方法未知，交给子应用自己回答 OPTIONS
            next if $r.method eq '*';
            @methods.push: $r.method if self!match-segs($r, @segs).defined;
        }
        @methods.unique.sort.List
    }

    method !match-segs(Route $r, @path) {
        my @rs = $r.segs;
        my $has-rest = $r.has-rest;

        if $has-rest {
            return Nil if @path.elems < @rs.elems - 1;
        }
        else {
            return Nil if @rs.elems != @path.elems;
        }

        my %params;
        for ^@rs -> $i {
            my $seg = @rs[$i];
            given $seg.kind {
                when 'static' {
                    return Nil unless $seg.value eq (@path[$i] // '');
                }
                when 'param' {
                    my $v = @path[$i];
                    return Nil unless $v.defined && $v.chars > 0;
                    return Nil unless $v ~~ %CONSTRAINT{$seg.constraint};
                    %params{$seg.value} = $v;
                }
                when 'rest' {
                    my @tail = @path[$i .. *-1];
                    return Nil if @tail.elems == 0;
                    %params{$seg.value} = @tail.join('/');
                    last;
                }
            }
        }
        %params
    }

    method !parse-template(Str:D $tmpl --> List) {
        my $t = $tmpl.trim;
        die "template must start with '/'" unless $t.starts-with('/');
        $t = $t.chop while $t.chars > 1 && $t.ends-with('/');
        return () if $t eq '/';

        my @raw = $t.substr(1).split('/');
        my @segs;
        for @raw.kv -> $i, $part {
            if $part.starts-with('{') {
                die "unclosed placeholder in '$tmpl'" unless $part.ends-with('}');
                my $inner = $part.substr(1, $part.chars - 2);

                if $inner.starts-with('*') {
                    die "rest segment must be last in '$tmpl'" unless $i == @raw.end;
                    my $name = $inner.substr(1);
                    die "empty param name in '$tmpl'" unless $name.chars;
                    @segs.push: Segment.new(kind => 'rest', value => $name);
                }
                elsif $inner.contains(':') {
                    my ($name, $c) = $inner.split(':', 2);
                    die "empty param name in '$tmpl'" unless $name.chars;
                    die "unknown constraint '$c' in '$tmpl'" unless (%CONSTRAINT{$c}:exists);
                    @segs.push: Segment.new(kind => 'param', value => $name, constraint => $c);
                }
                else {
                    die "empty param name in '$tmpl'" unless $inner.chars;
                    @segs.push: Segment.new(kind => 'param', value => $inner);
                }
            }
            else {
                die "invalid template segment '$part'" if $part.contains('{') || $part.contains('}');
                @segs.push: Segment.new(kind => 'static', value => $part);
            }
        }
        @segs
    }

    method !normalize(Str:D $path --> Str) {
        my $p = $path.split('?')[0];
        $p = '/' unless $p.starts-with('/');
        $p = $p.chop while $p.chars > 1 && $p.ends-with('/');
        $p
    }

    method !segments(Str:D $p --> List) {
        return () if $p eq '/';
        $p.substr(1).split('/').List
    }
}
