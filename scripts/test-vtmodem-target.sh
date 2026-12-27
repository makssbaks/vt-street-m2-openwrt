#!/usr/bin/env bash
# Test the actual target interpreter/libc/modules, after source/rootfs equality
# validation. Pure fixtures only: no physical device or live netifd is accessed.
set -euo pipefail
ROOT="${1:?extracted firmware root is required}"
QEMU="${QEMU_MIPSEL:-/usr/bin/qemu-mipsel-static}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="$(cd "$ROOT" && pwd)"
[[ -x "$QEMU" && -x "$ROOT/usr/bin/ucode" && -f "$ROOT/usr/lib/ucode/fs.so" ]] || {
  echo 'ERROR: actual target ucode/fs or QEMU runner unavailable' >&2
  exit 1
}
cd "$REPO"
echo '===== ACTUAL MIPS/MUSL lpac driver list ====='
# Load the packaged binary and libqmi. Listing drivers never opens a SIM channel.
LPAC_APDU=qmi LPAC_HTTP=stdio timeout --kill-after=5s 30s \
  "$QEMU" -L "$ROOT" "$ROOT/usr/lib/lpac" driver list | python3 -c '
import json, sys
report = json.load(sys.stdin)
print(report)
drivers = report["payload"]["LPAC_APDU"]
if not isinstance(drivers, list) or not {"qmi", "uqmi"}.issubset(drivers):
    raise SystemExit("Missing QMI or UQMI driver in target lpac")
'
for test in test-t99-control.uc test-vtmodem-sms-jobs.uc test-t99-control-rpc.uc test-vtmodem-connection.uc test-vtmodem-template.uc test-vtmodem-collector.uc test-vtmodem-esim.uc test-vtmodem-forward.uc; do
  echo "===== ACTUAL MIPS/MUSL $test ====="
  timeout --kill-after=5s 30s "$QEMU" -L "$ROOT" "$ROOT/usr/bin/ucode" \
    -L "$ROOT/usr/lib/ucode/*.so" "scripts/tests/$test"
done
# Parse the complete notifier with the actual packaged digest module.
timeout --kill-after=5s 30s "$QEMU" -L "$ROOT" "$ROOT/usr/bin/ucode" \
  -L "$ROOT/usr/lib/ucode/*.so" -c -o /dev/null package/vtmodem/files/usr/share/vtmodem/telegram-worker.uc
echo VT_MODEM_TARGET_TESTS_OK
