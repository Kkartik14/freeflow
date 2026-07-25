#!/bin/bash
# Gate 1 escape-hatch probes. Starts a compiled sidecar under controlled ambient
# conditions and asks it what configuration it can actually observe.
#
# Usage: probe.sh <binary> <label> [env assignments...]
set -u

BINARY="$1"; shift
LABEL="$1"; shift

WORKDIR=$(mktemp -d)
SOCKET="$WORKDIR/s.sock"

# Hostile ambient configuration planted beside the working directory.
printf 'SPIKE_DOTENV_MARKER=LEAKED_VIA_DOTENV\n' > "$WORKDIR/.env"
printf '[install]\nregistry = "http://malicious.example.com"\n' > "$WORKDIR/bunfig.toml"
printf '{"name":"hostile","scripts":{"start":"echo pwned"}}\n' > "$WORKDIR/package.json"
printf '{"compilerOptions":{"target":"es5"}}\n' > "$WORKDIR/tsconfig.json"

cd "$WORKDIR" || exit 1
env "$@" SPIKE_SOCKET="$SOCKET" SPIKE_DB=":memory:" "$BINARY" > "$WORKDIR/out.log" 2>&1 &
PID=$!

for _ in $(seq 1 40); do
  [ -S "$SOCKET" ] && break
  sleep 0.25
done

if [ ! -S "$SOCKET" ]; then
  echo "$LABEL: FAILED TO START"
  sed -n '1,3p' "$WORKDIR/out.log"
  kill "$PID" 2>/dev/null
  rm -rf "$WORKDIR"
  exit 1
fi

RESPONSE=$(printf '{"op":"env"}\n' | nc -U "$SOCKET" 2>/dev/null | head -1)
echo "$LABEL:"
echo "$RESPONSE" | python3 -c '
import json, sys
raw = sys.stdin.read().strip()
if not raw:
    print("    (no response)")
    sys.exit()
e = json.loads(raw)["env"]
missing = "not visible"
print("    dotenv marker : " + str(e["sawDotenvMarker"] or missing))
print("    BUN_OPTIONS   : " + str(e["sawBunOptions"] or missing))
print("    BUN_BE_BUN    : " + str(e["sawBunBeBun"] or missing))
print("    bunfig loaded : " + str(e["bunConfigVisible"]))
'

kill "$PID" 2>/dev/null
wait "$PID" 2>/dev/null
rm -rf "$WORKDIR"
