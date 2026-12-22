#!/usr/bin/env bash

set -Eeuo pipefail

export LANG=C.UTF-8
export LC_ALL=C.UTF-8

BACKUP_ID="${1:?Backup ID required}"
EXPECTED="${2:?Expected checksum required}"

[[ "$BACKUP_ID" =~ ^[0-9]{8}T[0-9]{6}$ ]]

test "$(hostname -s)" = "barman"
test "$(id -un)" = "barman"

PG_BIN="/usr/lib/postgresql/16/bin"
BASE="/var/lib/barman"
PORT=55432

RUN=$(mktemp -d "$BASE/otus-restore-${BACKUP_ID}-XXXXXX")

DATA="$RUN/data"
SOCKET="$RUN/socket"
CONFIG="$RUN/postgresql.conf"
HBA="$RUN/pg_hba.conf"
IDENT="$RUN/pg_ident.conf"

cleanup() {
    local RC=$?

    if (( RC != 0 )); then
        echo "[ERROR] Restore test failed"

        if [[ -f "$RUN/postgresql.log" ]]; then
            tail -n 80 "$RUN/postgresql.log"
        fi
    fi

    if [[ -f "$DATA/postmaster.pid" ]]; then
        "$PG_BIN/pg_ctl" \
            -D "$DATA" \
            -m fast \
            -w -t 60 stop || true
    fi
}

trap cleanup EXIT

mkdir -m 700 "$SOCKET"

install -m 600 \
    "$BASE/otus-restore.conf" "$CONFIG"

install -m 600 \
    "$BASE/otus-restore-pg_hba.conf" "$HBA"

install -m 600 \
    "$BASE/otus-restore-pg_ident.conf" "$IDENT"

cat >> "$CONFIG" <<EOF
data_directory = '$DATA'
unix_socket_directories = '$SOCKET'
unix_socket_permissions = 0700
hba_file = '$HBA'
ident_file = '$IDENT'
EOF

echo "--- Recovering backup $BACKUP_ID ---"

timeout 600 barman recover \
    --no-get-wal \
    node1 "$BACKUP_ID" "$DATA"

test -f "$DATA/PG_VERSION"
test "$(cat "$DATA/PG_VERSION")" = "16"

chmod 700 "$DATA"

if [[ -f "$DATA/postgresql.auto.conf" ]]; then

    cp -a \
        "$DATA/postgresql.auto.conf" \
        "$DATA/postgresql.auto.conf.original"

    sed -i -E \
        '/^[[:space:]]*(primary_conninfo|primary_slot_name|synchronous_standby_names)[[:space:]]*=/d' \
        "$DATA/postgresql.auto.conf"
fi

rm -f "$DATA/standby.signal"

echo "--- Starting isolated PostgreSQL ---"

"$PG_BIN/pg_ctl" \
    -D "$DATA" \
    -l "$RUN/postgresql.log" \
    -o "-c config_file=$CONFIG -c listen_addresses='' -c port=$PORT -c archive_mode=off -c synchronous_standby_names='' -c primary_conninfo='' -c primary_slot_name=''" \
    -w -t 120 start

query() {
    PGCONNECT_TIMEOUT=5 \
        "$PG_BIN/psql" \
        -XAt \
        -v ON_ERROR_STOP=1 \
        -h "$SOCKET" \
        -p "$PORT" \
        -U postgres \
        -d postgres \
        -c "$1"
}

RECOVERY=""

for ((ATTEMPT=1; ATTEMPT<=30; ATTEMPT++)); do

    RECOVERY=$(query 'SELECT pg_is_in_recovery();' || true)

    if [[ "$RECOVERY" = "f" ]]; then
        break
    fi

    echo "Waiting for recovery ($ATTEMPT/30)"
    sleep 2
done

test "$RECOVERY" = "f"

echo "[PASS] PostgreSQL recovery completed"

ACTUAL=$(query \
    "SELECT count(*) || ':' || md5(string_agg(payload, ',' ORDER BY id)) FROM public.otus_replication_test;")

echo "Expected: $EXPECTED"
echo "Restored: $ACTUAL"

test "$ACTUAL" = "$EXPECTED"

echo "[PASS] Restored data checksum matches"

test "$(query 'SHOW transaction_read_only;')" = "off"

query "
BEGIN;
CREATE TABLE public.otus_restore_write_probe(id integer);
INSERT INTO public.otus_restore_write_probe VALUES (1);
SELECT count(*) FROM public.otus_restore_write_probe;
ROLLBACK;
"

test "$(query \
    "SELECT to_regclass('public.otus_restore_write_probe') IS NULL;")" = "t"

echo "[PASS] SQL write transaction executed successfully"

"$PG_BIN/pg_ctl" \
    -D "$DATA" \
    -m fast \
    -w -t 60 stop

test ! -f "$DATA/postmaster.pid"

echo "RESTORE DIRECTORY: $DATA"
echo "RESTORE PORT: $PORT"
echo "BACKUP ID: $BACKUP_ID"
echo "RESTORED DATA: $ACTUAL"
echo "ALL BARMAN RESTORE TESTS PASSED"
