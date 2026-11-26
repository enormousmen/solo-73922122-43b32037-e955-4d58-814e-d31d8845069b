#!/usr/bin/env bash
# Demo for docs/DEMO.md -- scenario C: concurrent requests for the SAME disk
# are coalesced into one job during a fixed batching window.
#
# Run from the project root.  Builds images locally (no Docker needed) and
# drives the API through scripts/serve.py.  Shows:
#   1. three requests in one window share a single job (highest target wins);
#   2. an over-quota application arriving mid-window is refused alone;
#   3. a request landing while the single job runs gets 409 disk_busy.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT="$(pwd)"
WORK="${WORK:-$(mktemp -d /tmp/ext4-demo-batch-XXXXXX)}"
DATA="$WORK/data"
STATE="$WORK/state"
if [[ -z "${PORT:-}" ]]; then
  PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
fi
BASE="http://127.0.0.1:$PORT"
# 32 + 32 MiB used at rest; disk1 may grow to at most 128 MiB (128 + 32 = 160).
QUOTA=160

mkdir -p "$DATA" "$STATE"
DATA_DIR="$DATA" FORCE=1 ./scripts/make-images.sh >/dev/null

# 800 ms coalescing window; the extend delay keeps the single job running long
# enough to show the disk_busy answer after the window closes.
env DISK_QUOTA_MIB="$QUOTA" DISK_IMAGE_MIB=32 \
    DISK_BATCH_WINDOW_MS=800 DISK_EXTEND_DELAY_MS=1500 \
    DISK_DATA_DIR="$DATA" DISK_STATE_DB="$STATE/state.db" PORT="$PORT" \
    LOG_LEVEL=warning python3 scripts/serve.py --exit-with-parent \
    >"$WORK/api.log" 2>&1 &
trap ':' EXIT
for _ in $(seq 1 100); do
  curl -fsS "$BASE/healthz" >/dev/null 2>&1 && break
  sleep 0.1
done

show() {
  curl -sS "$BASE/disks" | python3 "$ROOT/scripts/show-status.py"
}

echo "== 1) initial state =="
show

echo
echo "== 2) open a batch on disk1 with target 64 MiB =="
curl -sS -X POST "$BASE/disks/disk1/resize" -H 'content-type: application/json' \
     -d '{"target_mib": 64}' >"$WORK/m1.json" &
M1=$!
sleep 0.25

echo "-- join the same batch with a smaller target (48 MiB):"
curl -sS -X POST "$BASE/disks/disk1/resize" -H 'content-type: application/json' \
     -d '{"target_mib": 48}' >"$WORK/m2.json" &
M2=$!

echo "-- an over-quota application (144 MiB needs 144+32 > 160) is refused alone:"
curl -sS -o "$WORK/reject.json" -w 'HTTP %{http_code}\n' \
     -X POST "$BASE/disks/disk1/resize" -H 'content-type: application/json' \
     -d '{"target_mib": 144}'
python3 -m json.tool <"$WORK/reject.json"

echo "-- raise the batch maximum to 96 MiB:"
curl -sS -X POST "$BASE/disks/disk1/resize" -H 'content-type: application/json' \
     -d '{"target_mib": 96}' >"$WORK/m3.json" &
M3=$!
sleep 0.25
echo "-- reservation already follows the highest accepted target (96):"
show

echo
echo "== 3) after the window closes the single job is running: new work is busy =="
sleep 0.7
curl -sS -o "$WORK/busy.json" -w 'HTTP %{http_code}\n' \
     -X POST "$BASE/disks/disk1/resize" -H 'content-type: application/json' \
     -d '{"target_mib": 112}'
python3 -m json.tool <"$WORK/busy.json"

wait "$M1" "$M2" "$M3"
echo
echo "== 4) all three members succeed through ONE job =="
for f in m1 m2 m3; do
  echo "-- $f:"
  python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print({k: d[k] for k in ("job_id","status","batched","batch_size",
                         "requested_target_mib","job_target_mib")})
print("  read-back:", d["result"]["image_length_mib"], "MiB file /",
      d["result"]["ext4_capacity_mib"], "MiB ext4")
' "$WORK/$f.json"
done

echo
echo "== 5) exactly one job row, final state and content check =="
curl -sS "$BASE/disks/disk1/jobs" | python3 -c '
import json, sys
jobs = json.load(sys.stdin)["jobs"]
print(f"{len(jobs)} job(s):", [(j["job_id"][:8], j["status"], j["target_bytes"] // 1048576) for j in jobs])
'
show
python3 "$ROOT/scripts/inspect-image.py" "$DATA/disk1.ext4" "$DATA/disk2.ext4"
echo "demo data kept in $WORK"
exit 0
