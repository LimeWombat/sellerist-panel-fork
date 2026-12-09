#!/usr/bin/env bash
# Installs the panel on a clean Ubuntu/Debian server, one command:
#   sudo bash install.sh [--domain panel.example.com] [--admin admin] [--dir /opt/panel]
# Run it from the release folder (this script + docker-compose.yml + Caddyfile [+ panel-image.tar.gz]).
# Safe to run again: secrets, data and the admin password are kept.
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PANEL_DIR="/opt/panel"
DOMAIN=""
ADMIN_USER="admin"

while [ $# -gt 0 ]; do
    case "$1" in
        --domain) DOMAIN="$2"; shift 2 ;;
        --admin) ADMIN_USER="$2"; shift 2 ;;
        --dir) PANEL_DIR="$2"; shift 2 ;;
        *) echo "Неизвестный параметр: $1"; exit 2 ;;
    esac
done

say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
die() { printf '\n\033[31mОшибка: %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(id -u)" = "0" ] || die "запустите от root: sudo bash install.sh"
command -v apt-get >/dev/null || die "нужен Ubuntu или Debian"

# Disk: the image is ~0.17 GB packed and ~1.1 GB once Docker has unpacked it (measured 22.10 on a 4.7 GB server: 1.1 GB
# left after the install, with a 0.6 GB swap), plus Docker itself and the data.
# Refuse before touching anything rather than die half-way in «docker load».
MIN_FREE_MB=2560
free_mb() {  # free MB where the path is (or would be): the nearest folder that exists
    local path="$1"
    while [ ! -e "$path" ]; do path="$(dirname "$path")"; done
    df -Pk "$path" | awk 'NR==2 {print int($4/1024)}'
}
need_space() {  # need_space MB path... — refuses unless every path has room
    local need="$1" path free
    shift
    for path in "$@"; do
        free="$(free_mb "$path")"
        if [ "$free" -lt "$need" ]; then
            die "мало места на диске: свободно $(awk "BEGIN{printf \"%.1f\", $free/1024}") ГБ ($path), для установки нужно $(awk "BEGIN{printf \"%.1f\", $need/1024}") ГБ. Освободите место (apt clean; docker image prune -a; удалите ненужное) или возьмите сервер с диском от 10 ГБ."
        fi
    done
}
need_space "$MIN_FREE_MB" "$PANEL_DIR" /var/lib/docker

# Does this server reach Telegram? Some Russian hosts block it: the bot's notifications would stay silent.
# Only a warning at the end of the install — the panel works without Telegram.
warn_if_no_telegram() {
    command -v curl >/dev/null || return 0
    if ! curl -sS -o /dev/null -m 6 https://api.telegram.org 2>/dev/null; then
        printf '\n\033[33mВнимание: этот сервер не достучался до Telegram (api.telegram.org). Уведомления и бот могут молчать.\n'
        printf 'Панель работает и без них; если хостинг блокирует Telegram — в «Настройки → Уведомления» укажите прокси или возьмите сервер за границей.\033[0m\n'
    fi
}

# Small VPS often come without swap: apt, docker load and the first start with migrations can then hit the
# OOM killer mid-install. A swapfile when there is no swap and under 4 GB RAM: 2 GB, but never more than a quarter of
# the free disk (a fixed 2 GB took the last space of a 4.7 GB server: «docker load» then died «no space left»).
# Containers (OpenVZ/LXC) may refuse swapon — then just go on.
MEM_MB="$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo)"
SWAP_MB="$(( $(free_mb /) / 4 ))"
[ "$SWAP_MB" -gt 2048 ] && SWAP_MB=2048
if [ "$(swapon --noheadings 2>/dev/null | wc -l)" = "0" ] && [ "$MEM_MB" -lt 4096 ] && [ ! -e /swapfile ] && [ "$SWAP_MB" -ge 256 ]; then
    say "Swap ${SWAP_MB} МБ (памяти ${MEM_MB} МБ, swap нет)"
    if { fallocate -l "${SWAP_MB}M" /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count="$SWAP_MB" status=none; }         && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile; then
        grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >>/etc/fstab
    else
        rm -f /swapfile
        echo "Swap не включился (виртуализация не даёт) — продолжаю без него."
    fi
fi

say "1/6 Docker"
if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
    apt-get update -q && apt-get install -y -q curl ca-certificates openssl
    curl -fsSL https://get.docker.com | sh
fi
systemctl enable --now docker >/dev/null
docker compose version

say "2/6 Адрес панели"
if [ -z "$DOMAIN" ] && [ -t 0 ]; then
    echo "Рекомендуем домен: без него панель открывается по http, и пароль, токен входа и адреса вебхуков идут по сети НЕ зашифрованными."
    read -r -p "Домен панели (A-запись уже указывает на этот сервер), пусто = по IP без шифрования (http): " DOMAIN
fi
DOMAIN="$(echo "$DOMAIN" | sed -E 's#^https?://##; s#/.*$##')"
SERVER_IP="$(curl -fsS4 --max-time 5 https://api.ipify.org || hostname -I | awk '{print $1}')"
# ports other than 80/443 (another web server on the box) — set in $PANEL_DIR/.env before install, see README
port_of() { grep -sE "^$1=" "$PANEL_DIR/.env" | tail -n 1 | cut -d= -f2- | tr -d '"' || true; }
HTTP_PORT="$(port_of PANEL_HTTP_PORT)"
HTTPS_PORT="$(port_of PANEL_HTTPS_PORT)"
if [ -z "$HTTP_PORT" ] || [ "$HTTP_PORT" = "80" ]; then HTTP_SUFFIX=""; else HTTP_SUFFIX=":$HTTP_PORT"; fi
if [ -z "$HTTPS_PORT" ] || [ "$HTTPS_PORT" = "443" ]; then HTTPS_SUFFIX=""; else HTTPS_SUFFIX=":$HTTPS_PORT"; fi
if [ -n "$DOMAIN" ]; then
    PUBLIC_URL="https://$DOMAIN$HTTPS_SUFFIX"
    CADDY_SITE="$DOMAIN"
else
    BIND="$(port_of PANEL_BIND)"
    if [ "$BIND" = "127.0.0.1" ] || [ "$BIND" = "localhost" ]; then
        # listens only inside this server: reached through an SSH tunnel or the server's own web server
        PUBLIC_URL="http://127.0.0.1$HTTP_SUFFIX"
        echo "PANEL_BIND=$BIND: панель видна только с этого сервера ($PUBLIC_URL) — через SSH-туннель или свой nginx."
    else
        PUBLIC_URL="http://$SERVER_IP$HTTP_SUFFIX"
        echo "ВНИМАНИЕ: домена нет, панель работает по $PUBLIC_URL БЕЗ шифрования (http)."
        echo "Пароль панели, токен входа и адреса вебхуков идут по сети открытым текстом, их может перехватить любой на пути."
        echo "Рекомендуем домен с HTTPS: создайте A-запись на $SERVER_IP и запустите установку снова с --domain panel.example.ru."
        echo "Панель тоже покажет это предупреждение, пока открыта по http с чужого адреса."
    fi
    CADDY_SITE=":80"
fi

say "3/6 Файлы в $PANEL_DIR"
mkdir -p "$PANEL_DIR/data"
chmod 700 "$PANEL_DIR/data"
cp "$SRC_DIR/docker-compose.yml" "$SRC_DIR/Caddyfile" "$SRC_DIR/update.sh" "$SRC_DIR/restore.sh" "$PANEL_DIR/"
# reference only: what data/.env may hold (README.md, panel.env.example)
for f in README.md panel.env.example VERSION; do [ -f "$SRC_DIR/$f" ] && cp "$SRC_DIR/$f" "$PANEL_DIR/"; done

# Settings of the panel itself (it also writes here from «Настройки»): secrets are made once.
ENV_FILE="$PANEL_DIR/data/.env"
touch "$ENV_FILE" && chmod 600 "$ENV_FILE"
set_env() {  # key value — replace or append
    if grep -q "^$1=" "$ENV_FILE"; then sed -i "s#^$1=.*#$1=$2#" "$ENV_FILE"; else echo "$1=$2" >>"$ENV_FILE"; fi
}
keep_or_new() { grep -q "^$1=." "$ENV_FILE" || set_env "$1" "$(openssl rand -hex 32)"; }
keep_or_new SECRET_KEY
keep_or_new ENCRYPTION_KEY
keep_or_new WEBHOOK_SHARED_SECRET
set_env ENVIRONMENT production
set_env PUBLIC_URL "$PUBLIC_URL"

# Compose variables: which image, which site
COMPOSE_ENV="$PANEL_DIR/.env"
touch "$COMPOSE_ENV"
grep -q "^PANEL_IMAGE=" "$COMPOSE_ENV" || echo "PANEL_IMAGE=${PANEL_IMAGE:-prodajnich-panel:latest}" >>"$COMPOSE_ENV"
sed -i '/^PANEL_DOMAIN=/d' "$COMPOSE_ENV" && echo "PANEL_DOMAIN=$CADDY_SITE" >>"$COMPOSE_ENV"

say "4/6 Образ панели"
cd "$PANEL_DIR"
IMAGE_TAR="$(ls "$SRC_DIR"/panel-image.tar* 2>/dev/null | head -n 1 || true)"
if [ -n "$IMAGE_TAR" ]; then
    echo "Загружаю $IMAGE_TAR"
    if [[ "$IMAGE_TAR" == *.gz ]]; then gunzip -c "$IMAGE_TAR" | docker load; else docker load -i "$IMAGE_TAR"; fi
    # the image is in Docker now: the archive only takes ~0.4 GB (a re-run finds the image and needs no archive)
    rm -f "$IMAGE_TAR"
elif ! docker image inspect "$(grep -E '^PANEL_IMAGE=' "$COMPOSE_ENV" | cut -d= -f2-)" >/dev/null 2>&1; then
    docker compose pull panel
fi
# the signature of the build's file list stays beside the image (data/integrity), never stops an install
bash "$PANEL_DIR/update.sh" --put-signature "$SRC_DIR" --dir "$PANEL_DIR" || true

say "5/6 Запуск"
if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
    ufw allow 80/tcp >/dev/null && ufw allow 443/tcp >/dev/null
fi
docker compose up -d
for _ in $(seq 1 90); do
    if docker compose exec -T panel curl -fsS http://127.0.0.1:8000/api/v1/health >/dev/null 2>&1; then
        OK=1 && break
    fi
    sleep 2
done
[ "${OK:-}" = "1" ] || { docker compose logs --tail 40 panel; die "панель не запустилась (лог выше)"; }

say "6/6 Администратор"
ADMIN_PASS=""
if docker compose exec -T panel python -m app.manage_admin list 2>/dev/null | grep -q " $ADMIN_USER ("; then
    echo "Пользователь $ADMIN_USER уже есть — пароль не менялся."
else
    ADMIN_PASS="$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-16)"
    docker compose exec -T panel python -m app.manage_admin set --username "$ADMIN_USER" --password "$ADMIN_PASS" >/dev/null
fi

# «Обновить» in the panel (Настройки → Лицензия): a systemd path unit runs update.sh on its request
bash "$PANEL_DIR/update.sh" --install-agent --dir "$PANEL_DIR" || echo "Кнопка «Обновить» не включилась — обновлять командой update.sh"

say "Готово"
echo "Панель:  $PUBLIC_URL"
echo "Логин:   $ADMIN_USER"
[ -n "$ADMIN_PASS" ] && echo "Пароль:  $ADMIN_PASS   (сохраните, больше не покажется)"
echo "Данные:  $PANEL_DIR/data   (БД, настройки, загрузки; бэкап каждую ночь — Настройки → Бэкапы)"
[ -z "$DOMAIN" ] && [ "${PUBLIC_URL#http://127.0.0.1}" = "$PUBLIC_URL" ] && echo "Напоминание: без домена связь с панелью не зашифрована (http). Добавьте домен: установка с --domain."
[ -n "$DOMAIN" ] && echo "HTTPS-сертификат выдаётся при первом заходе; если домен ещё не указывает на $SERVER_IP — откроется после этого."
warn_if_no_telegram
exit 0
