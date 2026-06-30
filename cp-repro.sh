#!/bin/sh
# Context-propagation HTTP-response truncation repro (loopback) for alloy#6085.
#
# With context_propagation=all, OBI's tpinjector sk_msg injects a traceparent
# into an outgoing HTTP/1 *request* (bpf_msg_push_data, request-only). On the
# buggy kernel that desyncs the connection, so the large *response* returning
# on the same socket truncates and the stream hangs.
#
# Topology (all loopback in this VM):
#   curl --> nginx :8081 (proxy, INSTRUMENTED) --> nginx :9000 (backend, /tmp/big = 1MB)
# Injection fires on the proxy's outgoing GET to :9000.
#
# OBI is NOT baked in. From the host first:
#   scp -P 2222 -o StrictHostKeyChecking=no ./bin/obi root@localhost:/root/obi
#   ssh -p 2222 -o StrictHostKeyChecking=no root@localhost /cp-repro.sh
#
# Usage: cp-repro.sh [path-to-obi]   (default /root/obi)
set -u

OBI="${1:-/root/obi}"
PROXY=8081
BACKEND=9000
BODY=/tmp/big
SIZE=1048576

log() { echo "[cp-repro] $*"; }

# Forcefully stop a previous run. nginx 'quit' is graceful and hangs on the
# connection the bug wedges, so use 'stop' + killall; SIGTERM OBI first so it
# detaches its sk_msg/sockops cleanly, then -9 any straggler.
cleanup() {
    [ -f /tmp/obi.pid ] && kill "$(cat /tmp/obi.pid)" 2>/dev/null
    killall obi 2>/dev/null
    nginx -s stop 2>/dev/null
    killall nginx 2>/dev/null
    sleep 2
    killall -9 obi nginx 2>/dev/null
    rm -f /tmp/obi.pid
}
cleanup                    # clear leftovers from any previous run
trap cleanup EXIT INT TERM # and tidy up when this script finishes/aborts

[ -x "$OBI" ] || { log "FATAL: obi not found/executable at '$OBI' -- scp it in first"; exit 2; }

# trace_pipe needs tracefs/debugfs; bpffs is mounted by the setup service.
mount -t debugfs none /sys/kernel/debug 2>/dev/null
mount -t tracefs none /sys/kernel/tracing 2>/dev/null
TRACE=/sys/kernel/tracing/trace_pipe
[ -e "$TRACE" ] || TRACE=/sys/kernel/debug/tracing/trace_pipe

tr '\0' 'A' < /dev/zero | head -c "$SIZE" > "$BODY"

cat > /tmp/nginx.conf <<EOF
worker_processes 1;
error_log /tmp/nginx-err.log;
pid /tmp/nginx.pid;
events { worker_connections 128; }
http {
  access_log off;
  sendfile off;
  server { listen $BACKEND; location / { root /tmp; } }
  server {
    listen $PROXY;
    location / {
      proxy_http_version 1.1;
      proxy_buffering off;
      proxy_pass http://127.0.0.1:$BACKEND;
    }
  }
}
EOF
mkdir -p /run/nginx /var/lib/nginx/tmp /var/log/nginx 2>/dev/null
nginx -c /tmp/nginx.conf || { log "FATAL: nginx failed to start"; cat /tmp/nginx-err.log 2>/dev/null; exit 2; }

b=$(curl -sS -o /dev/null -w '%{http_code} %{size_download}' http://127.0.0.1:$BACKEND/big)
log "backend direct: $b (want '200 $SIZE')"

: > /tmp/obi.log
OTEL_EBPF_OPEN_PORT=$PROXY \
OTEL_EBPF_BPF_CONTEXT_PROPAGATION=all \
OTEL_EBPF_BPF_DEBUG=true \
OTEL_EBPF_TRACE_PRINTER=text \
"$OBI" > /tmp/obi.log 2>&1 &
echo $! > /tmp/obi.pid
log "OBI pid $(cat /tmp/obi.pid); waiting 15s for attach (sock msgs/ops)..."
sleep 15

: > /tmp/inject.log
( timeout 12 cat "$TRACE" 2>/dev/null | grep -m 5 -iE 'extend|=== sk_msg|push' > /tmp/inject.log ) &
TPID=$!

res=$(curl -sS -o /tmp/out -w '%{http_code} %{size_download}' --max-time 90 http://127.0.0.1:$PROXY/big)
rc=$?
sleep 1
kill "$TPID" 2>/dev/null

code=$(echo "$res" | awk '{print $1}')
got=$(echo "$res" | awk '{print $2}')

echo
log "================ VERDICT ================"
log "curl: rc=$rc http=$code bytes=$got (want 200 / $SIZE)"
if [ -s /tmp/inject.log ]; then
  log "injection fired: YES"
  sed 's/^/[trace] /' /tmp/inject.log
else
  log "injection fired: no evidence (check /tmp/obi.log for a span on :$BACKEND)"
fi
if [ "$rc" != "0" ] || [ "$got" != "$SIZE" ]; then
  log "RESULT: REPRODUCED -- truncation/hang (rc=$rc bytes=$got)"
  log "========================================"
  exit 1
fi
log "RESULT: clean -- not reproduced on this kernel/path"
log "(if injection fired but clean, loopback may be masking it; try a real veth path)"
log "========================================"
exit 0
