unit module FireFly::Pipeline;

use FireFly::Status;
use FireFly::Context;

class Pipeline is export {
    my %PHASE-ORDER = <Setup Monitoring Features Routing Call Fallback> Z=> ^6;

    has @!entries;
    has &.core;
    has &.compiled;
    has Int $.max-restarts = 8;

    # 所有中间件签名统一为 -> $ctx, &next { ... }
    method intercept(Str:D $phase, &fn, Int :$order = 0 --> Nil) {
        die "unknown phase '$phase'" unless %PHASE-ORDER{$phase}:exists;
        @!entries.push: %(
            phase => $phase,
            order => $order,
            seq   => @!entries.elems,
            fn    => &fn,
        );
    }

    # 编译成洋葱：phase 只负责排序，不再是独立的运行时阶段
    method compile(&core --> Nil) {
        &!core = &core;

        my @sorted = @!entries.sort({
            (%PHASE-ORDER{$^a<phase>}, $^a<order>, $^a<seq>)
            cmp
            (%PHASE-ORDER{$^b<phase>}, $^b<order>, $^b<seq>)
        });

        my &chain = &core;
        for @sorted.reverse -> %m {
            my &next = &chain;
            my &fn = %m<fn>;
            &chain = -> $ctx { &fn($ctx, &next) };
        }
        &!compiled = &chain;
    }

    method run(Context $ctx --> Status) {
        die 'pipeline not compiled' unless &!compiled;

        for ^$!max-restarts {
            my $st = &!compiled($ctx);
            return Continue unless $st.defined;
            return $st unless $st ~~ Restart;
            $ctx.reset-response;
        }
        die "too many Restarts (max $!max-restarts)";
    }
}
