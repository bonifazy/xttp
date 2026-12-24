#!/usr/bin/env bash
# Ротация HYSTERIA_PASSWORD + подписки. Только PROTOCOL=hysteria / ROLE=edge.
set -euo pipefail
# shellcheck disable=SC1091
source /home/dim/xttp/common.sh
ensure_warp_profile

[[ "$PROTOCOL" == "hysteria" ]] || _die "change_hysteria_passwd.sh: PROTOCOL должен быть hysteria"
[[ "$ROLE" == "edge" ]] || _die "change_hysteria_passwd.sh: только ROLE=edge"

if [[ -f "$SECRETS_FILE" ]]; then
  # shellcheck disable=SC1091
  source "$SECRETS_FILE"
fi
HYSTERIA_PASSWORD="$(generate_hysteria_password)"
write_secrets
write_hysteria_config
publish_hysteria_link
restart_hysteria
echo "Hysteria password rotated"
build_hysteria_link
