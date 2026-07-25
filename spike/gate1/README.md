# Gate 1 — runtime packaging spike

**Throwaway.** This is the time-boxed architecture spike required by
`local/research/reviewed-implementation-plan.md`, not the production harness. None
of it is wired into the app, and none of it should be extended into Milestone 4.

Verdict: **no-go for a Bun compiled standalone.** See
`local/checkpoints/07-gate1-runtime-spike.md` for the evidence and the
recommended alternative.

## Layout

| Path | Purpose |
|---|---|
| `sidecar/src/index.ts` | Minimal runtime: UDS server, health/echo, SQLite open+migrate, crash-on-command, ambient-config reporter |
| `host/main.swift` | Swift parent: launches the child, drives it over UDS, crashes it, restarts it, checks persistence |
| `probe.sh` | Starts a compiled binary under hostile ambient configuration and reports what it can observe |
| `alt/` | Deno comparison — escape probe and capability/permission check |
| `out/` | Build artifacts, git-ignored (~250 MB) |

## Reproducing

```bash
# compile the runtime (hardened flags)
bun build --compile --minify \
  --no-compile-autoload-dotenv --no-compile-autoload-bunfig \
  --target=bun-darwin-arm64 sidecar/src/index.ts --outfile out/sidecar-arm64

# sign with hardened runtime
codesign --force --sign - --options runtime out/sidecar-arm64

# drive it from Swift
xcrun --sdk macosx swiftc -o out/host host/main.swift
./out/host out/sidecar-arm64

# probe ambient configuration
./probe.sh out/sidecar-arm64 "label"
```

Note: the socket path must stay short. `sockaddr_un.sun_path` is 104 bytes on
macOS, and a path under `NSTemporaryDirectory()` plus a UUID already reaches
exactly 104, which cannot be addressed at all.
