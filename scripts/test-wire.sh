#!/usr/bin/env bash
# Wire-level test for custom HTTP headers (#11, follow-up to #7): a separate
# listener process (scripts/wire-listener.py) on loopback records each request;
# d8ctl is driven against it and the headers on the wire are asserted.
# Skips (exit 0) when python3 is missing or a loopback listener can't bind.
# Usage: scripts/test-wire.sh ./d8ctl
set -euo pipefail
bin=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
here=$(cd "$(dirname "$0")" && pwd)
py=
for c in python3 python; do
  if command -v "$c" >/dev/null && "$c" -c 'import sys; sys.exit(sys.version_info < (3,))' 2>/dev/null; then py=$c; break; fi
done
[ -n "$py" ] || { echo "skip wire test (no python3)"; exit 0; }

dir=$(mktemp -d)
pid=
cleanup() { if [ -n "$pid" ]; then kill "$pid" 2>/dev/null && wait "$pid" 2>/dev/null || true; fi; rm -rf "$dir"; }
trap cleanup EXIT

"$py" "$here/wire-listener.py" "$dir/port" "$dir/requests.jsonl" 2>"$dir/listener.err" &
pid=$!
for _ in $(seq 1 100); do [ -s "$dir/port" ] && break; kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
if [ ! -s "$dir/port" ]; then
  # Skip only a bind failure (listener exit 3); any other startup error or a timeout fails.
  st=0
  if kill -0 "$pid" 2>/dev/null; then st=124; else wait "$pid" 2>/dev/null || st=$?; fi
  if [ "$st" = 3 ]; then
    echo "skip wire test (loopback listener unavailable):"; cat "$dir/listener.err" || true
    exit 0
  fi
  echo "FAIL: wire listener did not start (status $st):"; cat "$dir/listener.err" || true
  exit 1
fi
port=$(cat "$dir/port")
url="http://127.0.0.1:$port"

# Isolated config: no developer/CI d8ctl, c8ctl or Modeler profile leaks in.
mkdir -p "$dir/home" "$dir/d8ctl" "$dir/c8ctl" "$dir/modeler"
cat > "$dir/c8ctl/profiles.json" <<JSON
{"profiles":[{"name":"wire","baseUrl":"$url/v2","headers":{"X-Wire-Profile":"from-profile","X-Foo":"profile"}}]}
JSON
# NO_PROXY keeps loopback off any proxy. On Windows the SDK uses WinHTTP, which
# fails with "cannot bypass the proxy" when NO_PROXY is set, so leave it unset there.
proxy_env=(NO_PROXY=127.0.0.1 no_proxy=127.0.0.1)
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) proxy_env=() ;; esac
run() { # args... → d8ctl against the listener; prints its output on failure
  : > "$dir/requests.jsonl"
  if ! env -u CAMUNDA_DEFAULT_HEADERS -u CAMUNDA_REST_ADDRESS -u CAMUNDA_BASE_URL \
      -u CAMUNDA_AUTH_STRATEGY -u CAMUNDA_CLIENT_ID -u CAMUNDA_CLIENT_SECRET \
      -u CAMUNDA_CLIENT_AUTH_CLIENTID -u CAMUNDA_CLIENT_AUTH_CLIENTSECRET \
      -u CAMUNDA_USERNAME -u CAMUNDA_PASSWORD -u D8CTL_PROFILE \
      CAMUNDA_AUTH_STRATEGY=NONE ${proxy_env[@]+"${proxy_env[@]}"} \
      HOME="$dir/home" USERPROFILE="$dir/home" APPDATA="$dir/home" XDG_CONFIG_HOME="$dir/home" \
      D8CTL_CONFIG_DIR="$dir/d8ctl" C8CTL_DATA_DIR="$dir/c8ctl" C8CTL_MODELER_DIR="$dir/modeler" \
      ${extra_env[@]+"${extra_env[@]}"} "$bin" "$@" >"$dir/out" 2>&1; then
    echo "FAIL: d8ctl $* exited non-zero:"; cat "$dir/out"; exit 1
  fi
}
extra_env=()
fail=0
# header NAME → every value of NAME (case-insensitive) on the last request, one per line
header() {
  "$py" - "$dir/requests.jsonl" "$1" <<'PY'
import json, sys
# LF-only bytes: on Windows print() emits CRLF and $(...) strips only the LF.
out = sys.stdout.buffer
lines = [l for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
if not lines:
    out.write(b"<no request>\n"); sys.exit(0)
for k, v in json.loads(lines[-1])["headers"]:
    if k.lower() == sys.argv[2].lower():
        out.write((v + "\n").encode("utf-8"))
PY
}
expect() { # label got want
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: want '$3', got '$2'"; fail=1; fi
}

# 1. Header from a c8ctl profile's `headers` (→ CAMUNDA_DEFAULT_HEADERS).
run --profile wire cluster topology get
expect "c8ctl profile header on the wire" "$(header X-Wire-Profile)" "from-profile"

# 2. Header from --header on the command line.
run "--camunda-rest-address=$url/v2" --header 'X-Wire-Cli: from-cli' cluster topology get
expect "--header on the wire" "$(header X-Wire-Cli)" "from-cli"

# 3. Case-insensitive override: --header x-foo beats the profile's X-Foo, once.
run --profile wire --header 'x-foo: cli' cluster topology get
expect "--header overrides profile header case-insensitively (one X-Foo)" "$(header X-Foo)" "cli"
expect "profile's other header survives the override" "$(header X-Wire-Profile)" "from-profile"

# 3b. Same precedence against an env-supplied CAMUNDA_DEFAULT_HEADERS.
extra_env=("CAMUNDA_DEFAULT_HEADERS={\"X-Foo\":\"env\"}")
run "--camunda-rest-address=$url/v2" cluster topology get
expect "env CAMUNDA_DEFAULT_HEADERS on the wire" "$(header X-Foo)" "env"
run "--camunda-rest-address=$url/v2" --header 'x-foo: cli' cluster topology get
expect "--header overrides env header case-insensitively (one X-Foo)" "$(header X-Foo)" "cli"
extra_env=()

# 4. NANO_AGENT_ID (#67) is for extension operations only: a Camunda API call never sends it.
extra_env=("NANO_AGENT_ID=agent-1")
run --profile wire cluster topology get
expect "NANO_AGENT_ID not sent on a Camunda API call" "$(header X-Nano-Agent-Id)" ""
extra_env=()

exit $fail
