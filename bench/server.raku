use lib 'lib';

use Cro::HTTP::Server;
use FireFly::App;

my $app = App.new;

$app.add('GET', '/',              -> $ctx { $ctx.text('hello') });
$app.add('GET', '/json',          -> $ctx { $ctx.json({ ok => True, name => 'firefly' }) });
$app.add('GET', '/users/{id:int}', -> $ctx { $ctx.text('user ' ~ $ctx.params<id>) });

$app.intercept('Setup', -> $ctx, &next {
    $ctx.header('x-powered-by', 'firefly');
    &next($ctx)
});
$app.intercept('Monitoring', -> $ctx, &next {
    my $t0 = now;
    my $st = &next($ctx);
    $ctx.header('server-timing', 'app;dur=' ~ ((now - $t0) * 1000).round(2));
    $st
});

my $server = Cro::HTTP::Server.new(
    host        => '127.0.0.1',
    port        => 8099,
    application => $app.as-transform,
);

$server.start;
say 'bench server listening on http://127.0.0.1:8099';

react {
    whenever signal(SIGINT) { $server.stop; done }
}
