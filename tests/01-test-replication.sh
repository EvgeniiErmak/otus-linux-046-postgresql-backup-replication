#!/usr/bin/env bash

set -Eeuo pipefail

export LANG=C.UTF-8
export LC_ALL=C.UTF-8
export VAGRANT_NO_COLOR=1

PROJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

cd "$PROJECT"

query() {
    local NODE="$1"
    local SQL="$2"
    local QUOTED

    printf -v QUOTED '%q' "$SQL"

    timeout 60 vagrant ssh "$NODE" \
        -c "sudo -n -u postgres psql -X -At -v ON_ERROR_STOP=1 -c $QUOTED" \
        </dev/null
}

echo "--- TEST 1: PRIMARY ROLE ---"

test "$(query node1 'SELECT pg_is_in_recovery();')" = "f"

echo "[PASS] node1 is primary"

echo "--- TEST 2: STANDBY ROLES ---"

for NODE in node2 node3; do
    test "$(query "$NODE" 'SELECT pg_is_in_recovery();')" = "t"
    test "$(query "$NODE" 'SELECT status FROM pg_stat_wal_receiver;')" = "streaming"

    echo "[PASS] $NODE is a streaming standby"
done

echo "--- TEST 3: REPLICATION MODES ---"

MODES=$(query node1 \
    "SELECT application_name || ':' || state || ':' || sync_state FROM pg_stat_replication ORDER BY application_name;")

printf '%s\n' "$MODES"

grep -Fxq 'node2:streaming:sync' <<< "$MODES"
grep -Fxq 'node3:streaming:async' <<< "$MODES"

echo "[PASS] Replication modes correct"

echo "--- TEST 4: PHYSICAL REPLICATION SLOTS ---"

SLOTS=$(query node1 \
    "SELECT slot_name || ':' || slot_type || ':' || active FROM pg_replication_slots ORDER BY slot_name;")

printf '%s\n' "$SLOTS"

grep -Fxq 'node2_slot:physical:true' <<< "$SLOTS"
grep -Fxq 'node3_slot:physical:true' <<< "$SLOTS"

echo "[PASS] Both physical slots active"

echo "--- TEST 5: INSERT 10000 ROWS ---"

query node1 "$(cat sql/01-replication-test.sql)"

CHECK_SQL="SELECT count(*) || ':' || md5(string_agg(payload, ',' ORDER BY id)) FROM public.otus_replication_test;"

EXPECTED=$(query node1 "$CHECK_SQL")

[[ "$EXPECTED" == 10000:* ]]

printf 'node\trows_and_checksum\tstatus\n' \
    > logs/replication-results.tsv

printf 'node1\t%s\tPASS\n' "$EXPECTED" \
    >> logs/replication-results.tsv

echo "[PASS] Primary contains 10000 rows"
echo "Primary checksum: $EXPECTED"

echo "--- TEST 6: DATA CONSISTENCY ---"

for NODE in node2 node3; do
    ACTUAL=""

    for ((ATTEMPT=1; ATTEMPT<=30; ATTEMPT++)); do
        if ACTUAL=$(query "$NODE" "$CHECK_SQL"); then
            if [[ "$ACTUAL" == "$EXPECTED" ]]; then
                break
            fi
        fi

        echo "Waiting for WAL replay: $NODE ($ATTEMPT/30)"
        sleep 2
    done

    test "$ACTUAL" = "$EXPECTED"

    printf '%s\t%s\tPASS\n' "$NODE" "$ACTUAL" \
        >> logs/replication-results.tsv

    echo "[PASS] $NODE row count and checksum match"
done

echo "--- TEST 7: READ-ONLY MODE ---"

for NODE in node2 node3; do
    test "$(query "$NODE" 'SHOW transaction_read_only;')" = "on"

    echo "[PASS] $NODE read-only mode enabled"
done

echo "--- TEST 8: WAL REPLICATION STATISTICS ---"

query node1 \
    "SELECT application_name, client_addr, state, sync_state, pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS replay_lag_bytes FROM pg_stat_replication ORDER BY application_name;"

echo "--- FINAL TEST RESULTS ---"

cat logs/replication-results.tsv

echo "ALL REPLICATION TESTS PASSED"
