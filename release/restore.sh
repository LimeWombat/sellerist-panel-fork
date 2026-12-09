#!/usr/bin/env bash
# Puts a backup of the panel back (Настройки → Бэкапы):
#   sudo bash restore.sh [NAME | /path/to/panel-backup_....tar.gz[.enc]] [--dir /opt/panel]
#   sudo bash restore.sh --offsite [NAME]      # from the storage outside the server (asks the backup password)
# NAME = a file of /opt/panel/data/backups; empty = the newest nightly or manual archive. A downloaded
# archive (e.g. moved to a new server) is copied into data/backups first. The current state is kept as a «pre-restore» archive.
# --offsite on a NEW server: install.sh first, then Настройки → Бэкапы → «Копия вне сервера» with the same
# storage keys (any password), then restore.sh --offsite — the copy brings its own key, only the old password opens it.
set -euo pipefail

PANEL_DIR="/opt/panel"
SOURCE=""
OFFSITE=""
while [ $# -gt 0 ]; do
    case "$1" in
        --dir) PANEL_DIR="$2"; shift 2 ;;
        --offsite) OFFSITE="--offsite"; shift ;;
        *) SOURCE="$1"; shift ;;
    esac
done

say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
die() { printf '\n\033[31mОшибка: %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(id -u)" = "0" ] || die "запустите от root: sudo bash restore.sh"
cd "$PANEL_DIR" || die "нет $PANEL_DIR — панель не установлена (install.sh)"
mkdir -p data/backups

ARG=""
if [ -n "$SOURCE" ] && [ -z "$OFFSITE" ]; then
    if [ -f "$SOURCE" ]; then
        NAME="$(basename "$SOURCE")"
        [ "$(realpath "$SOURCE")" = "$(realpath -m "data/backups/$NAME")" ] || cp "$SOURCE" "data/backups/$NAME"
    else
        NAME="$SOURCE"
        [ -f "data/backups/$NAME" ] || die "нет файла data/backups/$NAME (список: Настройки → Бэкапы)"
    fi
    ARG="$NAME"
elif [ -n "$SOURCE" ]; then
    ARG="$SOURCE"
fi

panel() { docker compose run --rm --no-deps -T panel python -m app.manage_backup "$@"; }

if [ -n "$OFFSITE" ]; then
    say "Копии в хранилище вне сервера"
    panel offsite-list
    [ -t 0 ] || die "восстановление из хранилища спрашивает пароль — запустите в терминале"
    read -r -s -p "Пароль бэкапов: " PANEL_BACKUP_PASSWORD; echo
    export PANEL_BACKUP_PASSWORD
else
    say "Бэкапы на сервере"
    panel list
fi
if [ -t 0 ]; then
    read -r -p "Восстановить ${ARG:-самый новый бэкап}? База, настройки и файлы панели будут заменены [y/N] " OK
    case "$OK" in y|Y|yes|д|да) ;; *) echo "Отменено"; exit 1 ;; esac
fi

say "1/3 Останавливаю панель"
docker compose stop panel

say "2/3 Восстанавливаю"
if ! docker compose run --rm --no-deps -T ${PANEL_BACKUP_PASSWORD:+-e PANEL_BACKUP_PASSWORD} panel python -m app.manage_backup restore ${OFFSITE} ${ARG:+"$ARG"} --yes; then
    docker compose up -d panel
    die "не восстановлено, панель запущена как была"
fi

say "3/3 Запуск"
docker compose up -d panel
for _ in $(seq 1 90); do
    if docker compose exec -T panel curl -fsS http://127.0.0.1:8000/api/v1/health >/dev/null 2>&1; then
        say "Готово: панель работает на восстановленных данных"
        exit 0
    fi
    sleep 2
done
docker compose logs --tail 40 panel || true
die "панель не запустилась. Прежнее состояние — в data/backups/*_pre-restore.tar.gz (sudo bash restore.sh ИМЯ)"
