use lib 'lib';

use JSON::Fast;
use Cro::HTTP::Router;
use Cro::HTTP::Server;

# 对照组：等价路由直接用 Cro::HTTP::Router，用于评估框架开销
my $application = route {
    get -> {
        content 'text/plain', 'hello';
    }
    get -> 'json' {
        content 'application/json', to-json({ ok => True, name => 'firefly' }, :!pretty);
    }
    get -> 'users', Int $id {
        content 'text/plain', 'user ' ~ $id;
    }
};

my $server = Cro::HTTP::Server.new(
    host        => '127.0.0.1',
    port        => 8098,
    application => $application,
);

$server.start;
say 'cro baseline listening on http://127.0.0.1:8098';

react {
    whenever signal(SIGINT) { $server.stop; done }
}
