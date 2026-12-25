#!/bin/sh
set -eu
case "${1:-}" in 1|2|3) ;; *) echo 'Укажите номер стенда от 1 до 3' >&2; exit 2;; esac
cd "${KEYS:-$(dirname "$0")/../../.work/keys}"
exec ssh -F /dev/null -o ConnectTimeout=8 -o IdentityAgent=none -o UserKnownHostsFile="$PWD/known" -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes -o BatchMode=yes -i client -p 2243$1 arca@127.0.0.1 arca
