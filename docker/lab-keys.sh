#!/bin/sh
# Локальные ключи для двух изолированных экземпляров RustFS.
set -eu
umask 077
for name in s3a s3b; do
  if [ ! -s "$KEYS/$name-id" ]; then
    openssl rand -hex 9 >"$KEYS/$name-id"
    openssl rand -hex 20 >"$KEYS/$name-secret"
  fi
  test -s "$KEYS/$name-secret"
done
