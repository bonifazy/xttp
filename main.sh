#!/usr/bin/env bash
#
# Перед ./main.sh:
#   1. .env из env_markup — ROLE, PROTOCOL (xttp|hysteria) и переменные для этой роли
#   2. Сертификаты: /tmp/{fullchain.crt,cert.key} (купленный wildcard) или
#      Let's Encrypt на DOMAIN_NAME (ACME_EMAIL в .env, автообновление)
#      При паре в /tmp CERT_DOMAIN определяется по SAN сертификата, который
#      обязан покрывать DOMAIN_NAME; пара копируется в /etc/ssl/<CERT_DOMAIN>.
#   3. DNS DOMAIN_NAME смотрит на этот VPS
#   4. ROLE=relay: EU_SERVER_LINK = hop backbone, или WARP=1 без hop
#      (непустой WARP_DOMAINS дополнительно через WARP). SUBS_PATH из secrets.
#
# Идемпотентно: .xttp_secrets не перезаписывает. Конфиги собирает заново.
# PROTOCOL=xttp: ROLE=relay/edge — XHTTP; backbone — hop packet-up.
# PROTOCOL=hysteria: ROLE=edge — Hysteria2 UDP :CLIENT_PORT; TCP — HAProxy+SearXNG.
#   WARP=1 → Hysteria ACL RU_* → Xray SOCKS → WireGuard WARP; WARP=0 → RU_* reject.
#   Торренты (trackers + порты) → reject в Hysteria ACL.
# Xray: официальный ELF XTLS из xray-core/xray-linux-* (на Mac: ./build_xray_release.sh).
set -euo pipefail

# shellcheck disable=SC1091
source /home/dim/xttp/common.sh
ensure_warp_profile
if [[ -e /tmp/fullchain.crt || -e /tmp/cert.key ]]; then
  ensure_apt_packages openssl
fi
resolve_tmp_certificate_domain

if [[ -z "${SUBS_PATH:-}" ]]; then
  SUBS_PATH="$(generate_subs_path)"
  echo "SUBS_PATH: $SUBS_PATH (новый)"
else
  echo "SUBS_PATH: $SUBS_PATH (из secrets)"
fi
LINK_FILE="/var/www/html/${SUBS_PATH}/update_subs_link"

echo ""
echo "ROLE: $ROLE"
echo "PROTOCOL: $PROTOCOL"
echo "DOMAIN_NAME: $DOMAIN_NAME"
echo "CERT_DOMAIN: $CERT_DOMAIN"
echo "SSL_DIR: $SSL_DIR"
if [[ -n "$ALLOWED_IP" ]]; then
  echo "ALLOWED_IP: $ALLOWED_IP"
else
  echo "ALLOWED_IP: пусто (ufw from не пишем, подписка без ACL)"
fi
if [[ "$ROLE" == "relay" ]]; then
  if [[ -n "${EU_SERVER_LINK:-}" ]]; then
    echo "EU_SERVER_LINK: задана"
  fi
  echo "EU_SERVER_DOMAIN: $EU_SERVER_DOMAIN"
  echo "EU_SERVER_PORT: $EU_SERVER_PORT"
fi
echo "CLIENT_PORT: $CLIENT_PORT"
if [[ -n "${OPTIONAL_IP:-}" ]]; then
  echo "OPTIONAL_IP (sendThrough): $OPTIONAL_IP"
else
  echo "OPTIONAL_IP: пусто (исходящий IP по умолчанию)"
fi
echo "WARP: ${WARP}"
if [[ "$WARP" == "1" ]]; then
  echo "WARP_ENDPOINT: ${WARP_ENDPOINT}"
  echo "WARP_DOMAINS: ${WARP_DOMAINS}"
fi
if [[ "$CDN_ENABLED" == "1" ]]; then
  echo "CDN: HTTP origin :${CDN_ORIGIN_PORT}, uplink=${CDN_UPLINK_HTTP_METHOD}/${CDN_UPLINK_DATA_PLACEMENT} (${CDN_UPLINK_CHUNK_SIZE} B), XHTTP=packet-up (auto)"
fi
if [[ "$PROTOCOL" == "xttp" && ( "$ROLE" == "relay" || "$ROLE" == "edge" ) ]]; then
  echo "DOWNLOAD_PORT: ${DOWNLOAD_LISTEN:-0}"
  echo "XHTTP_H3_DOWNLOAD: ${XHTTP_H3_DOWNLOAD}"
  echo "XHTTP_MODE: $XHTTP_MODE  CLIENT_MODE: $CLIENT_MODE"
fi
if [[ "$ROLE" == "relay" || "$ROLE" == "backbone" ]]; then
  echo "EU_XHTTP_MODE: $EU_XHTTP_MODE"
fi
if [[ "$ROLE" == "relay" ]]; then
  echo "AdGuard via EU: 127.0.0.1:${ADGUARD_VIA_EU_PORT} → ${ADGUARD_VIA_EU_DEST}:53"
fi
echo "AdGuard DNS: ${ADGUARD_DNS_ADDR}:${ADGUARD_DNS_PORT}  UI: http://${ADGUARD_UI_ADDR}"
if [[ "$ROLE" == "relay" || "$ROLE" == "edge" ]]; then
  echo "AdGuard split: *.ru → Yandex DoH; остальное → DNS_PROVIDERS=${DNS_PROVIDERS}"
else
  echo "DNS_PROVIDERS: ${DNS_PROVIDERS}"
fi
echo "AdGuard cache: ${ADGUARD_CACHE_SIZE} B, ttl_min=${ADGUARD_CACHE_TTL_MIN}s ttl_max=${ADGUARD_CACHE_TTL_MAX}"
echo ""

ensure_apt_packages python3 curl ca-certificates
"$PYTHON" --version
echo ""

if [[ "$CDN_ENABLED" == "1" ]]; then
  echo "CDN_ENABLED=1: TLS завершается на CDN; сертификат на VPS не требуется"
else
  install_ssl_certs
  echo ""
fi

ensure_backup_dir
echo "Бекапы: $BACKUP_DIR"

if ! command -v ufw >/dev/null 2>&1; then
  wait_for_apt
  sudo apt-get install -y ufw
fi
apply_ufw
echo ""

if ! command -v nginx >/dev/null 2>&1; then
  echo "Установка Nginx"
  wait_for_apt
  sudo apt-get install -y nginx
fi
sudo systemctl unmask nginx
sudo systemctl enable nginx

sudo mkdir -p "/var/www/html/${SUBS_PATH}"
sudo rm -f /var/www/html/index.html
sudo chown -R "${PROJECT_USER}:www-data" /var/www/html/

if ! command -v haproxy >/dev/null 2>&1; then
  echo "Установка HAProxy"
  wait_for_apt
  sudo apt-get install -y haproxy
fi
sudo systemctl unmask haproxy
sudo systemctl enable haproxy
backup_if_exists "$HAPROXY_CFG" haproxy.cfg
if [[ "$CDN_ENABLED" != "1" ]]; then
  install_haproxy_cert
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "Установка Docker"
  wait_for_apt
  sudo apt-get install -y docker.io
  wait_for_apt
  sudo apt-get install -y docker-compose-v2 || sudo apt-get install -y docker-compose || true
fi
sudo systemctl enable --now docker
grant_project_user_admins
searxng_up
adguard_up
echo ""

# SIGHUP от оборванного SSH не должен резать main.sh.
trap '' HUP

add_cron() {
  local line="$1"
  local marker="$2"
  local current
  current="$(sudo crontab -l 2>/dev/null || true)"
  if printf '%s\n' "$current" | grep -qF "$marker"; then
    current="$(printf '%s\n' "$current" | grep -vF "$marker" || true)"
    echo "Cron обновлён: $marker"
  else
    echo "Добавлен sudo crontab:"
  fi
  printf '%s\n' "$current" "$line" | grep -v '^$' | sudo crontab -
  echo "$line"
}

if [[ "$PROTOCOL" == "hysteria" ]]; then
  echo "PROTOCOL=hysteria — клиентский туннель Hysteria2; TCP — HAProxy+SearXNG"
  if [[ "$WARP" == "1" ]]; then
    echo "WARP=1 — RU_* (+ WARP_DOMAINS) через Xray SOCKS → WireGuard WARP"
  else
    echo "WARP=0 — RU_* reject в Hysteria ACL"
  fi
  ensure_hysteria_secrets
  write_secrets
  LINK_FILE="/var/www/html/${SUBS_PATH}/update_subs_link"
  echo "HYSTERIA_PASSWORD: задан"

  echo "Загрузка geoip/geosite"
  install_geodata
  echo ""

  echo "Собираю конфиги (HAProxy TCP + Hysteria UDP)"
  write_nginx_config
  echo "Пишу HAProxy"
  write_haproxy_config
  write_hysteria_config
  install_hysteria
  chmod +x "${SCRIPT_DIR}/"*.sh
  publish_hysteria_link
  echo ""

  echo "Тест Nginx"
  sudo nginx -t
  sudo systemctl restart nginx
  sleep 1
  sudo systemctl status nginx --no-pager
  echo ""

  echo "Тест HAProxy"
  sudo haproxy -c -f "$HAPROXY_CFG"
  sudo systemctl unmask haproxy
  sudo systemctl enable haproxy
  sudo systemctl restart haproxy
  sleep 1
  sudo systemctl status haproxy --no-pager
  echo ""

  if [[ "$WARP" == "1" ]]; then
    echo "Xray WARP-SOCKS sidecar для Hysteria ACL"
    install_xray
    backup_if_exists "$XRAY_CONFIG" xray_config.json
    write_hysteria_warp_xray_config
    sudo systemctl daemon-reload
    sudo systemctl enable xray
    restart_xray
    sudo systemctl status xray --no-pager
    echo ""
  else
    # Без WARP публичный/полный Xray для hysteria не нужен.
    if systemctl list-unit-files xray.service >/dev/null 2>&1; then
      sudo systemctl disable --now xray 2>/dev/null || true
      echo "xray.service остановлен (PROTOCOL=hysteria, WARP=0)"
    fi
  fi

  echo "systemctl enable --now / restart hysteria"
  sudo systemctl daemon-reload
  sudo systemctl enable hysteria
  restart_hysteria
  sudo systemctl status hysteria --no-pager
  echo ""

  add_cron "58 23 * * * truncate -s 0 /var/log/nginx/access.log /var/log/nginx/error.log /var/log/haproxy.log 2>/dev/null || true" "/var/log/nginx/access.log"
  # Снять xttp-only cron (geodata/xray logs), если переключились с xttp.
  current="$(sudo crontab -l 2>/dev/null || true)"
  current="$(printf '%s\n' "$current" \
    | grep -vF "update_geodata.sh" \
    | grep -vF "clear_xray_logs.sh" \
    | grep -v '^$' || true)"
  printf '%s\n' "$current" | grep -v '^$' | sudo crontab - || true
  install_client_rotation_cron 5 0
  if [[ "$ROLE" == "edge" ]]; then
    add_cron "7 * * * * ${SCRIPT_DIR}/watch_subs_fetch.sh >> ${SCRIPT_DIR}/logs/watch_subs_fetch.log 2>&1" "watch_subs_fetch.sh"
  fi

  assert_hysteria_frontend
  echo ""

  subs_url="$(https_url "$DOMAIN_NAME" "${SUBS_PATH}/update_subs_link" "$CLIENT_PORT")"
  echo "Файл подписки: $LINK_FILE"
  echo "Ссылка:"
  sudo cat "$LINK_FILE"
  echo ""
  echo "Тест с локального компьютера:"
  echo "curl -fsS '${subs_url}'"
  echo ""
  if [[ "$ROLE" == "edge" ]]; then
    echo "Cron Ubuntu (sudo crontab -e) для watch_subs_fetch — раз в час:"
    echo "7 * * * * ${SCRIPT_DIR}/watch_subs_fetch.sh >> ${SCRIPT_DIR}/logs/watch_subs_fetch.log 2>&1"
    echo "Нужны: chmod +x ${SCRIPT_DIR}/watch_subs_fetch.sh; mkdir -p ${SCRIPT_DIR}/logs"
    echo "Логика: час без nginx 200 на update_subs_link + PROTOCOL=xttp → hysteria + CLIENT_PORT=443 XHTTP_H3_DOWNLOAD=0 + ./main.sh"
    echo "WARP не трогаем: при 1 RU_* идут через WARP (Hysteria ACL → Xray SOCKS)."
    echo ""
  fi
  assert_adguard_dns_split
  exit 0
fi

# ——— PROTOCOL=xttp (как раньше) ———
stop_hysteria_if_present

# Официальный Xray XTLS из xray-core/xray-linux-*.
install_xray
echo ""

echo "Загрузка geoip/geosite"
install_geodata
echo ""

ensure_secrets
write_secrets
LINK_FILE="/var/www/html/${SUBS_PATH}/update_subs_link"
echo "UUID: $UUID"
if [[ -n "${XHTTP_PATH:-}" ]]; then
  echo "XHTTP_PATH: $XHTTP_PATH"
fi

# ROLE=relay: hop из EU_SERVER_LINK, если выход не один WARP.
if [[ "$ROLE" == "relay" ]]; then
  echo ""
  if [[ "$WARP" == "1" && -z "${EU_SERVER_LINK:-}" ]]; then
    echo "EU hop: нет — зарубежный выход WARP, домены WARP_DOMAINS → warp"
  else
    resolve_relay_eu_uuid
    write_secrets
    echo "EU_UUID: $EU_UUID"
    echo "EU outbound: ${EU_SERVER_DOMAIN}:${EU_SERVER_PORT} sni=${EU_SNI} path=${EU_XHTTP_PATH} mode=${EU_XHTTP_MODE}"
  fi
  if [[ "$TELEMT_WEB_ENABLED" == "1" && -n "${TELEMT_WEB_XHTTP_LINK:-}" ]]; then
    apply_telemt_web_xhttp_link || exit 1
  fi
fi

backup_if_exists "$XRAY_CONFIG" xray_config.json

echo "Собираю конфиги"
write_nginx_config
echo "Пишу HAProxy"
write_haproxy_config
echo "Пишу Xray config"
write_xray_config "$UUID" "${XHTTP_PATH:-}" "${EU_UUID:-}"

chmod +x "${SCRIPT_DIR}/"*.sh
publish_link
echo ""

echo "Тест Nginx"
sudo nginx -t
sudo systemctl restart nginx
sleep 1
sudo systemctl status nginx --no-pager
echo ""

echo "Тест HAProxy"
sudo haproxy -c -f "$HAPROXY_CFG"
sudo systemctl unmask haproxy
sudo systemctl enable haproxy
sudo systemctl restart haproxy
sleep 1
sudo systemctl status haproxy --no-pager
echo ""

# Xray последним: restart рвёт клиентские сессии и SSH, если он идёт через этот узел.
echo "systemctl enable --now / restart xray"
sudo systemctl daemon-reload
sudo systemctl enable xray
restart_xray
sudo systemctl status xray --no-pager
echo ""

# До assert: иначе падение проверки оставляет crontab пустым.
add_cron "0 6 * * 1 ${SCRIPT_DIR}/update_geodata.sh" "update_geodata.sh"
add_cron "58 23 * * * truncate -s 0 /var/log/nginx/access.log /var/log/nginx/error.log /var/log/haproxy.log 2>/dev/null || true" "/var/log/nginx/access.log"
add_cron "59 23 * * * ${SCRIPT_DIR}/clear_xray_logs.sh" "clear_xray_logs.sh"

# relay и edge — клиентская ссылка. backbone: hop в EU_SERVER_LINK, не ротируем.
if [[ "$ROLE" == "relay" || "$ROLE" == "edge" ]]; then
  install_client_rotation_cron 1 0
else
  current="$(sudo crontab -l 2>/dev/null || true)"
  current="$(printf '%s\n' "$current" \
    | grep -vF "change_uuid.sh" \
    | grep -vF "change_uuid_and_path.sh" \
    | grep -vF "change_hysteria_passwd.sh" \
    | grep -vF "Ротация XTTP UUID" \
    | grep -vF "Ротация UUID и XHTTP_PATH" \
    | grep -vF "Ротация Hysteria password" \
    | grep -v '^$' || true)"
  printf '%s\n' "$current" | grep -v '^$' | sudo crontab - || true
  echo "Cron ротации клиента снят (ROLE=${ROLE}, hop не ротируем)"
fi
# edge: час без успешного update_subs_link → xttp→hysteria (см. watch_subs_fetch.sh).
if [[ "$ROLE" == "edge" ]]; then
  add_cron "7 * * * * ${SCRIPT_DIR}/watch_subs_fetch.sh >> ${SCRIPT_DIR}/logs/watch_subs_fetch.log 2>&1" "watch_subs_fetch.sh"
else
  current="$(sudo crontab -l 2>/dev/null || true)"
  current="$(printf '%s\n' "$current" | grep -vF "watch_subs_fetch.sh" | grep -v '^$' || true)"
  printf '%s\n' "$current" | grep -v '^$' | sudo crontab - || true
fi

assert_role_frontends
echo ""

subs_url="$(https_url "$DOMAIN_NAME" "${SUBS_PATH}/update_subs_link" "$CLIENT_PORT")"
echo "Файл подписки: $LINK_FILE"
echo "Ссылка:"
sudo cat "$LINK_FILE"
echo ""
echo "Тест с локального компьютера:"
echo "curl -fsS '${subs_url}'"
echo ""
if [[ "$ROLE" == "edge" ]]; then
  echo "Cron Ubuntu (sudo crontab -e) для watch_subs_fetch — раз в час:"
  echo "7 * * * * ${SCRIPT_DIR}/watch_subs_fetch.sh >> ${SCRIPT_DIR}/logs/watch_subs_fetch.log 2>&1"
  echo "Нужны: chmod +x ${SCRIPT_DIR}/watch_subs_fetch.sh; mkdir -p ${SCRIPT_DIR}/logs"
  echo "Логика: час без nginx 200 на update_subs_link + PROTOCOL=xttp → hysteria + CLIENT_PORT=443 XHTTP_H3_DOWNLOAD=0 + ./main.sh"
  echo "WARP не трогаем: при 1 RU_* идут через WARP (Hysteria ACL → Xray SOCKS)."
  echo ""
fi
assert_adguard_dns_split
