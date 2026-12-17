#!/usr/bin/env bash
set -euo pipefail

# ROLE=edge: нет успешного GET update_subs_link (nginx 200) >=1ч + PROTOCOL=xttp -> hysteria + ./main.sh.
# cron (sudo crontab, раз в час):
#   7 * * * * /home/dim/xttp/watch_subs_fetch.sh >> /home/dim/xttp/logs/watch_subs_fetch.log 2>&1

# shellcheck disable=SC1091
source /home/dim/xttp/common.sh

STATE_FILE="${SCRIPT_DIR}/.watch_subs_fetch_state"
LOCK_FILE="${SCRIPT_DIR}/.watch_subs_fetch.lock"
LOG_DIR="${SCRIPT_DIR}/logs"
NGINX_ACCESS="${NGINX_ACCESS:-/var/log/nginx/access.log}"
STALE_SEC="${SUBS_FETCH_STALE_SEC:-3600}"

if [[ "$ROLE" != "edge" ]]; then
  exit 0
fi

_sudo() {
  if [[ "$(id -u)" -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

mkdir -p "$LOG_DIR"

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "$(date -Iseconds) already running, skip"
  exit 0
fi

subs_path="${SUBS_PATH:-}"
if [[ -z "$subs_path" && -f "$SECRETS_FILE" ]]; then
  # shellcheck disable=SC1091
  source "$SECRETS_FILE"
  subs_path="${SUBS_PATH:-}"
fi
[[ -n "$subs_path" ]] || { echo "$(date -Iseconds) no SUBS_PATH"; exit 0; }

needle="/${subs_path}/update_subs_link"
now="$(date +%s)"
now_iso="$(date -Iseconds)"

last_from_log="$(_sudo "$PYTHON" - "$NGINX_ACCESS" "$needle" <<'PY' || true
import re
import sys
import time
from pathlib import Path

path, needle = sys.argv[1], sys.argv[2]
p = Path(path)
if not p.is_file():
    raise SystemExit(0)
pat = re.compile(
    r"\[(\d{2}/\w{3}/\d{4}:\d{2}:\d{2}:\d{2} [+\-]\d{4})\].*?"
    r'"(?:GET|HEAD) ' + re.escape(needle) + r'[^"]*"\s+200\b'
)
latest = 0
for line in p.open("r", errors="replace"):
    m = pat.search(line)
    if not m:
        continue
    try:
        ts = int(time.mktime(time.strptime(m.group(1), "%d/%b/%Y:%H:%M:%S %z")))
    except ValueError:
        continue
    if ts > latest:
        latest = ts
if latest:
    print(latest)
PY
)"

last_ok=0
if [[ -f "$STATE_FILE" ]]; then
  # shellcheck disable=SC1090
  source "$STATE_FILE" || true
  last_ok="${LAST_OK_EPOCH:-0}"
fi
if [[ -n "${last_from_log:-}" && "$last_from_log" =~ ^[0-9]+$ && "$last_from_log" -gt "$last_ok" ]]; then
  last_ok="$last_from_log"
fi

_write_state() {
  local epoch="$1"
  local iso
  iso="$(date -Iseconds -d "@${epoch}" 2>/dev/null || date -r "$epoch" -Iseconds 2>/dev/null || echo "$epoch")"
  {
    printf 'LAST_OK_EPOCH=%s\n' "$epoch"
    printf 'LAST_OK_ISO=%s\n' "$iso"
    [[ -n "${2:-}" ]] && printf 'SWITCHED_AT=%s\n' "$2"
  } >"$STATE_FILE"
  chown "${PROJECT_USER}:${PROJECT_USER}" "$STATE_FILE" 2>/dev/null || true
}

if [[ "${last_ok:-0}" -le 0 ]]; then
  _write_state "$now"
  echo "${now_iso} baseline LAST_OK=${now_iso} (no 200 in log) PROTOCOL=${PROTOCOL}"
  exit 0
fi

_write_state "$last_ok"
age=$((now - last_ok))
echo "${now_iso} last_ok_age=${age}s stale_after=${STALE_SEC}s PROTOCOL=${PROTOCOL} path=${needle}"

if [[ "$age" -lt "$STALE_SEC" ]]; then
  exit 0
fi

proto="$("$PYTHON" - "${SCRIPT_DIR}/.env" <<'PY'
import re
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace")
m = re.search(r"(?m)^\s*PROTOCOL\s*=\s*[\"']?([A-Za-z0-9_]+)", text)
print((m.group(1) if m else "").strip())
PY
)"

if [[ "$proto" != "xttp" ]]; then
  echo "${now_iso} stale, but PROTOCOL=${proto} — skip switch"
  exit 0
fi

echo "${now_iso} ALERT: no successful update_subs_link for ${age}s >= ${STALE_SEC}s -> PROTOCOL xttp->hysteria, ./main.sh"
"$PYTHON" - "${SCRIPT_DIR}/.env" <<'PY'
import re
import sys
from pathlib import Path

p = Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
new, n = re.subn(r"(?m)^(\s*PROTOCOL\s*=\s*)[\"']?xttp[\"']?", r'\1"hysteria"', text, count=1)
if n != 1:
    raise SystemExit(f"failed to replace PROTOCOL=xttp in {p} (matches={n})")

def force_assign(src: str, key: str, value: str) -> str:
    pat = re.compile(rf"(?m)^(\s*{re.escape(key)}\s*=\s*).*$")
    line = f'{key}={value}'
    if pat.search(src):
        return pat.sub(rf"\1{value}", src, count=1)
    return src.rstrip() + "\n" + line + "\n"

for key, value in (("CLIENT_PORT", "443"), ("XHTTP_H3_DOWNLOAD", "0"), ("WARP_ENABLED", "0")):
    new = force_assign(new, key, value)
p.write_text(new, encoding="utf-8")
print(f"updated {p}: PROTOCOL=hysteria CLIENT_PORT=443 XHTTP_H3_DOWNLOAD=0 WARP_ENABLED=0")
PY
chown "${PROJECT_USER}:${PROJECT_USER}" "${SCRIPT_DIR}/.env" 2>/dev/null || true

_write_state "$now" "$now_iso"

cd "$SCRIPT_DIR"
if [[ "$(id -u)" -eq 0 ]]; then
  runuser -u "$PROJECT_USER" -- ./main.sh
else
  ./main.sh
fi
echo "$(date -Iseconds) main.sh finished after xttp->hysteria"
