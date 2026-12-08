# Official integration tests

The SDK has no dependency on official provider implementations. This development-only manifest is resolved only when the maintainer explicitly passes `-Dofficial-integrations=true`. The flag enables maintainer integration tests and demos; independent managed package installation is available through the released CLI. It must not be passed to SDK consumers.

```sh
zig build test -Dofficial-integrations=true
zig build run-village -Dofficial-integrations=true
```
