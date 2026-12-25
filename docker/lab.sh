#!/bin/sh
set -eu
cd "$(dirname "$0")"
export KEYS="${KEYS:-$PWD/../../.work/keys}"
for NODE in 1 2 3; do
 export NODE
 if [ "$NODE" = 1 ] && [ -f "$KEYS/s3a-id" ]; then
   docker compose -f compose.yaml -f multi.yaml -p arca-lab1 "$@"
 else
   docker compose -p arca-lab$NODE "$@"
 fi
done
