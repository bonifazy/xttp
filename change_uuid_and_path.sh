#!/usr/bin/env bash
set -euo pipefail

# Меняет UUID и XHTTP_PATH (ссылка подписки). Hop EU_XHTTP_PATH на relay не трогает.
# shellcheck disable=SC1091
source /home/dim/xttp/common.sh
ensure_warp_profile

if [[ ! -f "$SECRETS_FILE" ]]; then
  echo "Нет .xttp_secrets: сначала запустите main.sh"
  exit 1
fi

UUID="$(generate_uuid)"
XHTTP_PATH="/$(generate_uuid)"
echo "Новый UUID: $UUID"
echo "Новый XHTTP_PATH: $XHTTP_PATH"

# Relay: hop-поля только из secrets/EU_* неполные — без resolve address/sni станут пустыми.
if [[ "$ROLE" == "relay" && ( "$WARP" != "1" || -n "${EU_SERVER_LINK:-}" ) ]]; then
  resolve_relay_eu_uuid || _die "relay: не разобрать EU hop перед сменой UUID"
fi

backup_if_exists "$XRAY_CONFIG" xray_uuid.json
backup_if_exists "$HAPROXY_CFG" haproxy.cfg
write_secrets
write_xray_config
write_haproxy_config
restart_xray
echo "Тест HAProxy"
sudo haproxy -c -f "$HAPROXY_CFG"
sudo systemctl restart haproxy
publish_link
echo "updated ok"
build_vless_link "$UUID"
