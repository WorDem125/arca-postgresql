#!/bin/sh
set -eu
cd "$(dirname "$0")"
umask 077
export ARCA_UID="$(id -u)" ARCA_GID="$(id -g)"
export ARCA_KEY="${ARCA_KEY:-../../.work/keys/client}" ARCA_STATE="${ARCA_STATE:-../../.work/web/state}"
[ -f "$ARCA_KEY" ] || { echo 'Укажите путь к отдельному закрытому ключу ARCA в ARCA_KEY.' >&2; exit 1; }
mkdir -p "$ARCA_STATE"
docker compose up -d --build --wait
printf 'Откройте http://127.0.0.1:18774/\nФайл кода входа: %s/code\n' "$ARCA_STATE"
