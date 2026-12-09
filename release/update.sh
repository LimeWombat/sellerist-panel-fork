#!/usr/bin/env bash
# Updates the panel: release -> database snapshot -> new image -> migrations (on start) -> health check;
# if the new version does not come up, the old image and the snapshot are put back.
#   sudo bash update.sh                                  # the newest release for this licence, from our hub
#   sudo bash update.sh path/to/panel-image.tar.gz       # a release folder you were given
#   sudo bash update.sh --install-agent                  # only switch on «Обновить» in the panel (no update)
#   sudo bash update.sh --put-signature RELEASE_DIR      # only keep the signature of the release's file list (install.sh)
#   [--dir /opt/panel]
# «Обновить» in the panel leaves data/update-request; the systemd path unit panel-update.path (switched on here)
# runs this script. How it goes is written to data/update-status.json and data/update.log for the panel.
set -euo pipefail

PANEL_DIR="/opt/panel"
IMAGE_TAR=""
AGENT_ONLY=0
PUT_SIGNATURE_DIR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --dir) PANEL_DIR="$2"; shift 2 ;;
        --install-agent) AGENT_ONLY=1; shift ;;
        --put-signature) PUT_SIGNATURE_DIR="$2"; shift 2 ;;
        *) IMAGE_TAR="$(realpath "$1")"; shift ;;
    esac
done

STATUS_FILE="$PANEL_DIR/data/update-status.json"
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%S+00:00)"
TARGET=""
FROM=""
FETCHED_DIR=""
FINISHED=0

json_str() { printf '%s' "$1" | tr '\n\t' '  ' | sed 's/\\/\\\\/g; s/"/\\"/g'; }
status() {  # state message — what the panel shows in «Настройки → Лицензия»
    [ -d "$PANEL_DIR/data" ] || return 0
    printf '{"state":"%s","message":"%s","version":"%s","from":"%s","started_at":"%s","at":"%s"}\n' \
        "$1" "$(json_str "$2")" "$(json_str "$TARGET")" "$(json_str "$FROM")" "$STARTED_AT" \
        "$(date -u +%Y-%m-%dT%H:%M:%S+00:00)" >"$STATUS_FILE.tmp" && mv -f "$STATUS_FILE.tmp" "$STATUS_FILE"
}
say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
step() { say "$1"; status running "$1"; }
die() {
    printf '\n\033[31mОшибка: %s\033[0m\n' "$*" >&2
    FINISHED=1
    status failed "$*"
    exit 1
}
on_exit() {
    local rc=$?
    [ -n "$FETCHED_DIR" ] && rm -rf "$FETCHED_DIR"
    [ "$FINISHED" = "1" ] || [ "$AGENT_ONLY" = "1" ] || status failed "Обновление прервалось (код $rc) — подробности ниже"
}

[ "$(id -u)" = "0" ] || die "запустите от root: sudo bash update.sh"
cd "$PANEL_DIR" || { echo "нет $PANEL_DIR — панель не установлена (install.sh)" >&2; exit 1; }

# «Обновить» in the panel: a path unit watching data/update-request runs this script as root
install_agent() {
    command -v systemctl >/dev/null || return 0
    local dir
    dir="$(realpath "$PANEL_DIR")"
    local path_unit="/etc/systemd/system/panel-update.path"
    local service_unit="/etc/systemd/system/panel-update.service"
    local want_path want_service
    want_path="[Unit]
Description=Panel: update on «Обновить» in the panel

[Path]
PathExists=$dir/data/update-request
Unit=panel-update.service

[Install]
WantedBy=multi-user.target"
    want_service="[Unit]
Description=Panel: update requested from the panel
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStartPre=/bin/rm -f $dir/data/update-request
ExecStart=/bin/bash $dir/update.sh --dir $dir
TimeoutStartSec=3600"
    if [ "$(cat "$path_unit" 2>/dev/null)" != "$want_path" ] || [ "$(cat "$service_unit" 2>/dev/null)" != "$want_service" ]; then
        printf '%s\n' "$want_path" >"$path_unit"
        printf '%s\n' "$want_service" >"$service_unit"
        systemctl daemon-reload
    fi
    systemctl enable --now panel-update.path >/dev/null 2>&1 || { echo "Не включилась служба обновления из панели"; return 0; }
    printf '%s\n' "$dir" >"$dir/data/.update-agent"
}

# The release signs the list of the build's files (BUILD.sums); the image carries the list but not its signature.
# Keep the signature at data/integrity/<sha256 of the list>.sig, where the panel looks for it (the check of the
# build's files, app/core/build_integrity.py), only when the image has exactly this list. The five newest stay: an
# older build, put back by a rollback, finds its own. Never fatal: without the signature the panel only cannot say
# «signed», so any failure is a message and 0 (call it with `|| true`, never `die`).
put_signature() {  # put_signature RELEASE_DIR
    local rel="$1" want got dir tmp
    if [ ! -f "$rel/BUILD.sums" ] || [ ! -f "$rel/BUILD.sums.sig" ]; then
        return 0 # an old release, or a build without the list
    fi
    want="$(sha256sum "$rel/BUILD.sums" 2>/dev/null | cut -c1-64)" || want=""
    got="$(docker compose run --rm --no-deps -T panel sha256sum BUILD.sums 2>/dev/null | tr -d '\r' | grep -Eo '^[0-9a-f]{64}' | head -n 1)" || got=""
    if ! [[ "$want" =~ ^[0-9a-f]{64}$ ]] || [ "$want" != "$got" ]; then
        echo "Подпись списка файлов не сохранена: список в образе не тот, что в релизе (или образ не ответил)."
        return 0
    fi
    dir="$PANEL_DIR/data/integrity"
    tmp="$dir/$want.sig.new"
    if mkdir -p "$dir" && cp "$rel/BUILD.sums.sig" "$tmp" && mv -f "$tmp" "$dir/$want.sig"; then
        ls -1t "$dir"/*.sig 2>/dev/null | tail -n +6 | xargs -r rm -f -- || true
        echo "Подпись списка файлов сохранена: data/integrity/$want.sig"
    else
        rm -f "$tmp" 2>/dev/null || true
        echo "Подпись списка файлов не сохранена (не записалась в data/integrity)."
    fi
    return 0
}

if [ -n "$PUT_SIGNATURE_DIR" ]; then
    put_signature "$PUT_SIGNATURE_DIR" || true
    exit 0
fi

if [ "$AGENT_ONLY" = "1" ]; then
    install_agent
    echo "Кнопка «Обновить» в панели включена (служба panel-update.path)."
    exit 0
fi

# one update at a time (the button and a manual run)
exec 9>"$PANEL_DIR/.update.lock"
flock -n 9 || { echo "Обновление уже идёт" >&2; exit 1; }
trap on_exit EXIT
# the log the panel shows when something went wrong (the newest run only)
exec > >(tee "$PANEL_DIR/data/update.log") 2>&1

PANEL_IMAGE="$(grep -E '^PANEL_IMAGE=' .env | cut -d= -f2-)"
[ -n "$PANEL_IMAGE" ] || die "в $PANEL_DIR/.env нет PANEL_IMAGE"
# the image the panel runs now (the tag may already point elsewhere, e.g. a release built on this very server)
RUNNING_ID="$(docker inspect -f '{{.Image}}' "$(docker compose ps -q panel 2>/dev/null | head -n 1)" 2>/dev/null || true)"
FROM="$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${RUNNING_ID:-$PANEL_IMAGE}" 2>/dev/null \
    | sed -n 's/^PANEL_VERSION=//p' | head -n 1 || true)"

# Disk: the release (~0.17 GB) is downloaded and unpacked, then Docker adds the layers that changed next to the old ones
# (the app's, ~12 MB; the dependencies layer, ~0.5 GB, only when requirements.txt changed). Measured 22.10 on a 4.7 GB
# server with 0.87 GB free: an app-only update went through and used no noticeable space.
# Refuse before anything is changed, and say what to clean (the panel shows this text in «Обновления»).
free_mb() {
    df -Pk "$1" | awk 'NR==2 {print int($4/1024)}'
}
need_space() {  # need_space MB path... — dies unless every path has room
    local need="$1" path free
    shift
    for path in "$@"; do
        [ -e "$path" ] || continue
        free="$(free_mb "$path")"
        if [ "$free" -lt "$need" ]; then
            die "мало места на диске: свободно $(awk "BEGIN{printf \"%.1f\", $free/1024}") ГБ ($path), для обновления нужно $(awk "BEGIN{printf \"%.1f\", $need/1024}") ГБ. Освободите место на сервере (apt clean; docker image prune -a; удалите ненужное) и запустите обновление ещё раз — панель пока работает на прежней версии."
        fi
    done
}
UPDATE_FREE_MB=768 # 0.75 GB, the same as the panel shows in the updates card
need_space "$UPDATE_FREE_MB" "$PANEL_DIR/data" /var/lib/docker

healthy() {
    for _ in $(seq 1 90); do
        docker compose exec -T panel curl -fsS http://127.0.0.1:8000/api/v1/health >/dev/null 2>&1 && return 0
        sleep 2
    done
    return 1
}

if [ -z "$IMAGE_TAR" ]; then
    step "1/5 Скачиваю обновление с сервера обновлений"
    set +e
    # the panel's own image does it: it knows the licence key, checks the file and every file inside
    GOT="$(docker compose run --rm --no-deps -T panel python -m app.manage_update fetch)"
    RC=$?
    set -e
    if [ "$RC" = "3" ]; then
        FINISHED=1
        status done "Новее версии нет — у вас последняя"
        echo "Новее версии нет — у вас последняя."
        exit 0
    fi
    [ "$RC" = "0" ] || die "не скачалось (причина выше)"
    REL="$(printf '%s\n' "$GOT" | tail -n 1)"
    [[ "$REL" =~ ^updates/panel-[0-9.]+-[0-9a-f]+$ ]] || die "непонятный ответ скачивания: $REL"
    FETCHED_DIR="$PANEL_DIR/data/$REL"
    IMAGE_TAR="$FETCHED_DIR/panel-image.tar.gz"
    [ -f "$IMAGE_TAR" ] || die "в скачанном обновлении нет образа"
else
    step "1/5 Обновление из файла $IMAGE_TAR"
fi
RELEASE_DIR="$(dirname "$IMAGE_TAR")"
[ -f "$RELEASE_DIR/VERSION" ] && TARGET="$(head -n 1 "$RELEASE_DIR/VERSION")"
if [ -n "$TARGET" ] && [ "$TARGET" = "$FROM" ]; then
    FINISHED=1
    status done "Версия $TARGET уже стоит"
    echo "Версия $TARGET уже стоит — обновлять нечего."
    exit 0
fi

step "2/5 Снимок базы"
BACKUP_DIR="data/backups"
mkdir -p "$BACKUP_DIR"
SNAPSHOT="backups/pre-update-$(date +%Y%m%d_%H%M%S).db"
# consistent copy while the panel keeps writing; a one-off container works even if the panel is down
docker compose run --rm --no-deps -T panel sqlite3 /data/marketplace_hub.db ".backup '/data/$SNAPSHOT'"
echo "-> data/$SNAPSHOT"
ls -1t "$BACKUP_DIR"/pre-update-*.db 2>/dev/null | tail -n +11 | xargs -r rm --

# the release folder brings newer scripts (restore.sh, update.sh, compose) along
for f in docker-compose.yml Caddyfile update.sh restore.sh README.md panel.env.example VERSION; do
    if [ -f "$RELEASE_DIR/$f" ] && [ "$(realpath "$RELEASE_DIR/$f")" != "$(realpath -m "$PANEL_DIR/$f")" ]; then
        # new file, then rename: bash keeps reading the update.sh it started with
        cp "$RELEASE_DIR/$f" "$PANEL_DIR/$f.new" && mv -f "$PANEL_DIR/$f.new" "$PANEL_DIR/$f"
    fi
done

step "3/5 Новый образ"
OLD_IMAGE_ID="${RUNNING_ID:-$(docker image inspect -f '{{.Id}}' "$PANEL_IMAGE")}"
if [[ "$IMAGE_TAR" == *.gz ]]; then gunzip -c "$IMAGE_TAR" | docker load; else docker load -i "$IMAGE_TAR"; fi
NEW_IMAGE_ID="$(docker image inspect -f '{{.Id}}' "$PANEL_IMAGE")"
if [ "$NEW_IMAGE_ID" = "$OLD_IMAGE_ID" ]; then
    FINISHED=1
    status done "Версия та же — обновлять нечего"
    echo "Версия та же — обновлять нечего."
    exit 0
fi
put_signature "$RELEASE_DIR" || true  # while the downloaded release is still here; the old image's one stays under its own name
[ -n "$FETCHED_DIR" ] && rm -rf "$FETCHED_DIR" && FETCHED_DIR=""  # the image is in Docker now

step "4/5 Перезапуск (миграции базы — при старте)"
docker compose up -d  # every service: a changed compose file (network, Caddy) must reach all of them
if healthy; then
    FINISHED=1
    say "5/5 Готово: новая версия работает"
    status done "Готово: новая версия работает"
    docker image rm "$OLD_IMAGE_ID" >/dev/null 2>&1 || true  # only our previous version, never other projects' images
    install_agent
    exit 0
fi

say "Новая версия не запустилась — возвращаю прежнюю"
status running "Новая версия не запустилась — возвращаю прежнюю"
docker compose logs --tail 40 panel || true
docker compose stop panel
cp "data/$SNAPSHOT" data/marketplace_hub.db
rm -f data/marketplace_hub.db-wal data/marketplace_hub.db-shm
docker tag "$OLD_IMAGE_ID" "$PANEL_IMAGE"
docker compose up -d  # every service: a changed compose file (network, Caddy) must reach all of them
if healthy; then
    FINISHED=1
    status rolled_back "Новая версия не запустилась — вернул прежнюю, база из снимка перед обновлением"
    echo "Прежняя версия снова работает, база — из снимка перед обновлением."
    exit 1
fi
die "прежняя версия тоже не поднялась — нужна поддержка (лог: docker compose logs panel)"
