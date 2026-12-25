#!/bin/sh
set -eu
# Только для синтетического стенда в закрытой сети Compose.
cat > "$PGDATA/pg_hba.conf" <<'HBA'
local all postgres trust
host orders,notes,/^arca_test_[a-z0-9_]+$ keeper all trust
host all all all reject
HBA
