unit module FireFly::Handler;

use FireFly::Status;
use FireFly::Context;

role Handler is export {
    # 启动期执行一次，返回值在运行期缓存复用
    method init(--> Any) { Any }

    # 运行期每请求执行一次
    method handle(Context $ctx, $config --> Status) { ... }
}

# 把裸函数适配成 Handler，避免 Router 同时接受两套契约
class CodeHandler is export does Handler {
    has &.code;
    has $.config;

    method handle(Context $ctx, $cfg --> Status) {
        &!code($ctx, $cfg // $!config);
    }
}
