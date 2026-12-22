#!/usr/bin/env bash
# Wire-level test for x-idempotency-key (#42): a loopback listener
# (scripts/idempotency-listener.py) answers the first POST with 504; d8ctl must
# ask the lookup operation instead of blindly resending, then report
# `applied` (lookup response, no second POST) or retry once when `not applied`.
# Skips (exit 0) when python3 is missing or a loopback listener can't bind.
# Usage: scripts/test-idempotency.sh ./d8ctl
set -euo pipefail
bin=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
here=$(cd "$(dirname "$0")" && pwd)
py=
for c in python3 python; do
  if command -v "$c" >/dev/null && "$c" -c 'import sys; sys.exit(sys.version_info < (3,))' 2>/dev/null; then py=$c; break; fi
done
[ -n "$py" ] || { echo "skip idempotency test (no python3)"; exit 0; }

dir=$(mktemp -d)
pid=
cleanup() { if [ -n "$pid" ]; then kill "$pid" 2>/dev/null && wait "$pid" 2>/dev/null || true; fi; rm -rf "$dir"; }
trap cleanup EXIT

echo applied > "$dir/mode"
"$py" "$here/idempotency-listener.py" "$dir/port" "$dir/requests.log" "$dir/mode" 2>"$dir/listener.err" &
pid=$!
for _ in $(seq 1 100); do [ -s "$dir/port" ] && break; kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
if [ ! -s "$dir/port" ]; then
  st=0
  if kill -0 "$pid" 2>/dev/null; then st=124; else wait "$pid" 2>/dev/null || st=$?; fi
  if [ "$st" = 3 ]; then echo "skip idempotency test (loopback listener unavailable)"; exit 0; fi
  echo "FAIL: listener did not start (status $st):"; cat "$dir/listener.err" || true
  exit 1
fi
url="http://127.0.0.1:$(cat "$dir/port")"
mkdir -p "$dir/home" "$dir/d8ctl" "$dir/c8ctl" "$dir/modeler"
# NO_PROXY keeps loopback off any proxy. On Windows the SDK uses WinHTTP, which
# fails with "cannot bypass the proxy" when NO_PROXY is set, so leave it unset there.
proxy_env=(NO_PROXY=127.0.0.1 no_proxy=127.0.0.1)
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) proxy_env=() ;; esac

status=0
d8() { # args... → d8ctl in an isolated config; output in $dir/out, $dir/err; exit code in $status
  status=0
  env -u CAMUNDA_DEFAULT_HEADERS -u CAMUNDA_REST_ADDRESS -u CAMUNDA_BASE_URL -u D8CTL_PROFILE \
    CAMUNDA_AUTH_STRATEGY=NONE ${proxy_env[@]+"${proxy_env[@]}"} \
    CAMUNDA_SDK_HTTP_RETRY_BASE_DELAY_MS=10 CAMUNDA_SDK_HTTP_RETRY_MAX_DELAY_MS=20 \
    HOME="$dir/home" USERPROFILE="$dir/home" APPDATA="$dir/home" XDG_CONFIG_HOME="$dir/home" \
    D8CTL_CONFIG_DIR="$dir/d8ctl" C8CTL_DATA_DIR="$dir/c8ctl" C8CTL_MODELER_DIR="$dir/modeler" \
    "$bin" --output=text "$@" >"$dir/out" 2>"$dir/err" || status=$?
}
fail=0
expect() { # label got want
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: want '$3', got '$2'"; fail=1; fi
}
has() { # label file needle
  if grep -qF -- "$3" "$2"; then echo "ok   $1"; else echo "FAIL $1: '$3' not in:"; cat "$2"; fail=1; fi
}
reset() { : > "$dir/requests.log"; curl -fsS -X POST "$url/reset" >/dev/null 2>&1 || "$py" -c \
  "import urllib.request,sys; urllib.request.urlopen(urllib.request.Request(sys.argv[1], method='POST'))" "$url/reset";
  : > "$dir/requests.log"; }
count() { grep -c "^$1\$" "$dir/requests.log" || true; }

d8 extension add idem "--spec=$url/openapi.json"
expect "extension add" "$status" 0
[ "$status" = 0 ] || { cat "$dir/out" "$dir/err"; exit 1; }

# 1. Ambiguous 504, lookup finds the key: applied, no second POST.
echo applied > "$dir/mode"; reset
d8 idem run start --issue=o/r#1
expect "applied: exit 0" "$status" 0
expect "applied: one POST" "$(count 'POST /api/runs')" 1
expect "applied: one lookup" "$(count 'GET /api/runs/o%2Fr%231')" 1
has "applied: lookup response on stdout" "$dir/out" '"state"'
has "applied: reported on stderr" "$dir/err" "applied"

# 2. Ambiguous 504, lookup 404: not applied, retried once.
echo absent > "$dir/mode"; reset
d8 idem run start --issue=o/r#2
expect "not applied: exit 0" "$status" 0
expect "not applied: two POSTs" "$(count 'POST /api/runs')" 2
has "not applied: write response on stdout" "$dir/out" '"started"'
has "not applied: reported on stderr" "$dir/err" "not applied"

# 2b. --output=table on a keyed write is refused before anything is sent.
reset
d8 idem run start --issue=o/r#3 --output=table
[ "$status" != 0 ] && echo "ok   table: refused" || { echo "FAIL table: exit 0"; fail=1; }
expect "table: nothing sent" "$(count 'POST /api/runs')" 0
has "table: reason" "$dir/err" "x-idempotency-key"

# 3. No extension: today's behaviour (retries, then "may have been applied").
reset
d8 idem plain start --issue=x
[ "$status" != 0 ] && echo "ok   plain: fails" || { echo "FAIL plain: exit 0"; fail=1; }
has "plain: may-have-applied note" "$dir/err" "may have been applied"

exit $fail
