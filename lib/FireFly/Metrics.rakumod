unit module FireFly::Metrics;

# 轻量指标注册表：计数器 / 仪表 / 直方图，输出 Prometheus 文本格式。
# 线程安全，可直接在中间件与处理器中共享。
class MetricsRegistry is export {
    has %!metrics;   # name => %(type, help, samples => { label-key => sample })
    has Lock $!lock .= new;

    my @DEFAULT-BUCKETS = 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10;

    # 声明计数器；重复声明忽略（保留首次的类型与 help）
    method counter(Str:D $name, Str :$help = '' --> Nil) {
        self!declare($name, 'counter', $help);
    }

    # 声明仪表
    method gauge(Str:D $name, Str :$help = '' --> Nil) {
        self!declare($name, 'gauge', $help);
    }

    # 声明直方图；默认桶覆盖常见的毫秒到十秒区间
    method histogram(Str:D $name, Str :$help = '', :@buckets = @DEFAULT-BUCKETS --> Nil) {
        self!declare($name, 'histogram', $help, :@buckets);
    }

    # 计数器 / 仪表增加；仪表可传负值
    method inc(Str:D $name, Numeric :$by = 1, *%labels --> Nil) {
        $!lock.protect: {
            my $s = self!sample($name, %labels);
            $s<value> += $by;
        }
    }

    method dec(Str:D $name, Numeric :$by = 1, *%labels --> Nil) {
        self.inc($name, :by(-$by), |%labels);
    }

    # 仪表直接赋值
    method set(Str:D $name, Numeric $value, *%labels --> Nil) {
        $!lock.protect: {
            self!sample($name, %labels)<value> = $value;
        }
    }

    # 直方图记录一次观测值
    method observe(Str:D $name, Numeric $value, *%labels --> Nil) {
        $!lock.protect: {
            my $m = %!metrics{$name} // die "unknown metric '$name'";
            die "metric '$name' is not a histogram" unless $m<type> eq 'histogram';

            my $s = self!sample($name, %labels);
            my @counts := $s<counts>;
            my @buckets := $m<buckets>.List;
            for @buckets.kv -> $i, $le {
                @counts[$i] += 1 if $value <= $le;
            }
            $s<sum> += $value;
            $s<count> += 1;
        }
    }

    # 渲染为 Prometheus 文本格式
    method render(--> Str) {
        $!lock.protect: {
            my @out;
            for %!metrics.keys.sort -> $name {
                my $m = %!metrics{$name};
                @out.push: "# HELP $name {$m<help>}" if $m<help>.chars;
                @out.push: "# TYPE $name {$m<type>}";

                my @keys = $m<samples>.keys.sort;
                if $m<type> eq 'histogram' {
                    for @keys -> $k {
                        my $s = $m<samples>{$k};
                        my @counts := $s<counts>;
                        my @buckets := $m<buckets>.List;
                        for @buckets.kv -> $i, $le {
                            @out.push: $name ~ '_bucket' ~ self!labels($s<labels>, le => fmt-num($le))
                                ~ ' ' ~ @counts[$i];
                        }
                        @out.push: $name ~ '_bucket' ~ self!labels($s<labels>, le => '+Inf')
                            ~ ' ' ~ $s<count>;
                        @out.push: $name ~ '_sum' ~ self!labels($s<labels>) ~ ' ' ~ fmt-num($s<sum>);
                        @out.push: $name ~ '_count' ~ self!labels($s<labels>) ~ ' ' ~ $s<count>;
                    }
                }
                else {
                    for @keys -> $k {
                        my $s = $m<samples>{$k};
                        @out.push: $name ~ self!labels($s<labels>) ~ ' ' ~ fmt-num($s<value>);
                    }
                }
            }
            @out ?? @out.join("\n") ~ "\n" !! ''
        }
    }

    # 清空全部指标
    method reset(--> Nil) {
        $!lock.protect: { %!metrics = %() }
    }

    method !declare(Str:D $name, Str:D $type, Str $help, :@buckets) {
        $!lock.protect: {
            return if %!metrics{$name}:exists;
            my %m = type => $type, help => $help, samples => %();
            %m<buckets> = @buckets.List if $type eq 'histogram';
            %!metrics{$name} = %m;
        }
    }

    # 取得（必要时创建）指定标签组合的样本；调用方需持有锁
    method !sample(Str:D $name, %labels --> Hash) {
        my $m = %!metrics{$name} // die "unknown metric '$name'";
        my $key = self!label-key(%labels);
        my $s = $m<samples>{$key};
        unless $s.defined {
            $s = %( labels => %labels, value => 0, sum => 0, count => 0 );
            $s<counts> = [0 xx +$m<buckets>.List] if $m<type> eq 'histogram';
            $m<samples>{$key} = $s;
        }
        $s
    }

    method !label-key(%labels --> Str) {
        %labels.keys.sort.map({ "$_={%labels{$_}}" }).join(',')
    }

    method !labels(%labels, *%extra --> Str) {
        my %all = |%labels, |%extra;
        return '' unless %all.elems;
        '{' ~ %all.keys.sort.map({ "$_=\"" ~ escape-label(%all{$_}.Str) ~ '"' }).join(',') ~ '}'
    }
}

# 数字统一按 %g 输出，避免浮点尾数噪声
sub fmt-num(Numeric $v --> Str) {
    $v.Num.fmt('%g')
}

# 标签值转义：反斜杠、双引号、换行
sub escape-label(Str $v --> Str) {
    $v.subst('\\', '\\\\', :g).subst('"', '\\"', :g).subst("\n", '\\n', :g)
}
