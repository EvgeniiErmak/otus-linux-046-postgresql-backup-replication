#!/usr/bin/env bash

set -Eeuo pipefail

export LANG=C.UTF-8
export LC_ALL=C.UTF-8
export VAGRANT_NO_COLOR=1
export ANSIBLE_NOCOLOR=1

trap 'RC=$?; echo "[ERROR] Line $LINENO. Exit code: $RC"; exit "$RC"' ERR

START_TIME=$(date +%s)

PROJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

cd "$PROJECT"

export ANSIBLE_CONFIG="$PROJECT/ansible.cfg"

mkdir -p logs/restart

NODES=(node1 node2 node3 barman)

remote() {
    local NODE="$1"
    shift

    timeout 1200 vagrant ssh "$NODE" \
        -c "$*" </dev/null
}

query() {
    local NODE="$1"
    local SQL="$2"
    local QUOTED

    printf -v QUOTED '%q' "$SQL"

    remote "$NODE" \
        "sudo -n -u postgres psql -XAt -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -c $QUOTED"
}

bm() {
    local ARGS

    printf -v ARGS '%q ' "$@"

    remote barman \
        "sudo -n -H -u barman timeout 900 /usr/bin/barman $ARGS"
}

CHECK_SQL="SELECT count(*) || ':' || md5(string_agg(payload, ',' ORDER BY id)) FROM public.otus_replication_test;"


# OTUS RESUME MODE
if [[ "${1:-}" == "--resume" ]]; then

    echo "Resuming restart acceptance from step 5/10"

    BACKUP_ID=$(cat logs/barman-backup-id.txt)
    EXPECTED=$(cat logs/barman-source-checksum.txt)

    [[ "$BACKUP_ID" =~ ^[0-9]{8}T[0-9]{6}$ ]]
    [[ "$EXPECTED" == 10000:* ]]

    declare -A BEFORE

    while IFS=$'\t' read -r NODE BOOT_ID; do
        case "$NODE" in
            node1|node2|node3|barman)
                BEFORE["$NODE"]="$BOOT_ID"
                ;;
        esac
    done < logs/restart/boot-id-before.tsv

    for NODE in "${NODES[@]}"; do
        [[ "${BEFORE[$NODE]:-}" =~ ^[0-9a-f-]{36}$ ]]
    done

else

echo "========== 1/10 PREFLIGHT =========="

test "$(id -u)" -eq 0

grep -Fxq \
    'ALL REPLICATION TESTS PASSED' \
    logs/test-replication.log

grep -Fxq \
    'ALL BARMAN RESTORE TESTS PASSED' \
    logs/barman-restore-test.log

BACKUP_ID=$(cat logs/barman-backup-id.txt)
EXPECTED=$(cat logs/barman-source-checksum.txt)

[[ "$BACKUP_ID" =~ ^[0-9]{8}T[0-9]{6}$ ]]
[[ "$EXPECTED" == 10000:* ]]

ansible all -m ansible.builtin.ping \
    </dev/null 2>&1 |
    tee logs/restart/ansible-before.log

for NODE in node1 node2 node3; do
    test "$(query "$NODE" "$CHECK_SQL")" = "$EXPECTED"

    echo "[PASS] $NODE initial data verified"
done

bm check node1 2>&1 |
    tee logs/restart/barman-before.log

echo "========== 2/10 RECORD BOOT IDS =========="

declare -A BEFORE

printf 'node\tboot_id_before\n' \
    > logs/restart/boot-id-before.tsv

for NODE in "${NODES[@]}"; do

    BEFORE[$NODE]=$(remote "$NODE" \
        "cat /proc/sys/kernel/random/boot_id")

    [[ "${BEFORE[$NODE]}" =~ ^[0-9a-f-]{36}$ ]]

    printf '%s\t%s\n' \
        "$NODE" "${BEFORE[$NODE]}" |
        tee -a logs/restart/boot-id-before.tsv
done

echo "========== 3/10 STOP VIRTUAL MACHINES =========="

# Stop the primary before the synchronous standby.
for NODE in node1 node2 node3 barman; do

    echo "--- Stopping $NODE ---"

    vagrant halt "$NODE" \
        </dev/null 2>&1 |
        tee "logs/restart/halt-${NODE}.log"

    STATE=$(VBoxManage showvminfo \
        "otus-pg046-$NODE" \
        --machinereadable |
        sed -n 's/^VMState="\([^"]*\)"/\1/p')

    test "$STATE" = "poweroff"

    echo "[PASS] $NODE powered off"
done

echo "========== 4/10 START ALL VIRTUAL MACHINES =========="

for NODE in "${NODES[@]}"; do

    echo "--- Starting $NODE ---"

    vagrant up "$NODE" \
        --provider=virtualbox \
        --no-provision \
        </dev/null 2>&1 |
        tee "logs/restart/start-${NODE}.log"

    echo "[PASS] $NODE started"
done

vagrant status </dev/null |
    tee logs/restart/vagrant-status.log

fi

echo "========== 5/10 VERIFY ACTUAL REBOOT =========="

printf 'node\tboot_id_before\tboot_id_after\tstatus\n' \
    > logs/restart/boot-id-results.tsv

for NODE in "${NODES[@]}"; do

    AFTER=$(remote "$NODE" \
        "cat /proc/sys/kernel/random/boot_id")

    [[ "$AFTER" =~ ^[0-9a-f-]{36}$ ]]

    test "$AFTER" != "${BEFORE[$NODE]}"

    printf '%s\t%s\t%s\tPASS\n' \
        "$NODE" "${BEFORE[$NODE]}" "$AFTER" \
        >> logs/restart/boot-id-results.tsv

    echo "[PASS] $NODE reboot confirmed"
done

ansible all -m ansible.builtin.ping \
    </dev/null 2>&1 |
    tee logs/restart/ansible-after.log

echo "========== 6/10 AUTOMATIC SERVICE RECOVERY =========="

for NODE in node1 node2 node3; do

    remote "$NODE" \
        "systemctl is-active postgresql@16-main; pg_lsclusters" \
        2>&1 |
        tee "logs/restart/postgresql-${NODE}.log"

    remote "$NODE" \
        "systemctl is-active postgresql@16-main"

    echo "[PASS] $NODE PostgreSQL service active"
done

remote barman "systemctl is-active cron"

echo "Waiting for automatic replication and WAL receiver..."

READY=0

for ((ATTEMPT=1; ATTEMPT<=36; ATTEMPT++)); do

    MODES=$(query node1 "
        SELECT application_name || ':' || state || ':' || sync_state
        FROM pg_stat_replication
        ORDER BY application_name;
    " || true)

    SLOTS=$(query node1 "
        SELECT slot_name || ':' || slot_type || ':' || active
        FROM pg_replication_slots
        ORDER BY slot_name;
    " || true)

    if grep -Fxq 'node2:streaming:sync' <<< "$MODES" &&
       grep -Fxq 'node3:streaming:async' <<< "$MODES" &&
       grep -Fxq 'barman_receive_wal:streaming:async' <<< "$MODES" &&
       grep -Fxq 'node2_slot:physical:true' <<< "$SLOTS" &&
       grep -Fxq 'node3_slot:physical:true' <<< "$SLOTS" &&
       grep -Fxq 'barman_slot:physical:true' <<< "$SLOTS"; then

        READY=1
        break
    fi

    echo "Waiting for automatic recovery ($ATTEMPT/36)"
    sleep 5
done

printf '%s\n' "$MODES" |
    tee logs/restart/replication-modes.log

printf '%s\n' "$SLOTS" |
    tee logs/restart/replication-slots.log

test "$READY" -eq 1

echo "[PASS] All replication connections recovered automatically"
echo "[PASS] All three physical slots active"

test "$(query node1 'SELECT pg_is_in_recovery();')" = "f"

for NODE in node2 node3; do

    test "$(query "$NODE" 'SELECT pg_is_in_recovery();')" = "t"

    test "$(query "$NODE" \
        'SELECT status FROM pg_stat_wal_receiver;')" = "streaming"

    echo "[PASS] $NODE standby mode recovered"
done

echo "========== 7/10 VERIFY DATA PERSISTENCE =========="

printf 'node\trows_and_checksum\tstatus\n' \
    > logs/restart/data-results.tsv

for NODE in node1 node2 node3; do

    ACTUAL=$(query "$NODE" "$CHECK_SQL")

    test "$ACTUAL" = "$EXPECTED"

    printf '%s\t%s\tPASS\n' "$NODE" "$ACTUAL" |
        tee -a logs/restart/data-results.tsv
done

echo "[PASS] All original 10000 rows preserved"

echo "========== 8/10 TEST NEW WAL REPLICATION =========="

RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"

query node1 "
SET statement_timeout = '30s';

CREATE TABLE IF NOT EXISTS public.otus_restart_probe (
    run_id text PRIMARY KEY,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

INSERT INTO public.otus_restart_probe(run_id)
VALUES ('$RUN_ID');
"

printf 'node\trun_id\tstatus\n' \
    > logs/restart/new-write-results.tsv

for NODE in node1 node2 node3; do

    FOUND="0"

    for ((ATTEMPT=1; ATTEMPT<=30; ATTEMPT++)); do

        FOUND=$(query "$NODE" "
            SELECT count(*)
            FROM public.otus_restart_probe
            WHERE run_id='$RUN_ID';
        " || true)

        if [[ "$FOUND" = "1" ]]; then
            break
        fi

        echo "Waiting for new WAL replay on $NODE"
        sleep 2
    done

    test "$FOUND" = "1"

    printf '%s\t%s\tPASS\n' "$NODE" "$RUN_ID" |
        tee -a logs/restart/new-write-results.tsv
done

echo "[PASS] New data replicated to both standby servers"

for NODE in node2 node3; do

    if query "$NODE" "
        BEGIN;

        INSERT INTO public.otus_restart_probe(run_id)
        VALUES ('readonly-test-$RUN_ID');

        ROLLBACK;
    " > "logs/restart/readonly-${NODE}.log" 2>&1; then

        echo "[ERROR] $NODE unexpectedly accepted a write"
        exit 1
    fi

    grep -q '25006' \
        "logs/restart/readonly-${NODE}.log"

    cat "logs/restart/readonly-${NODE}.log"

    echo "[PASS] $NODE rejected write with SQLSTATE 25006"
done

echo "========== 9/10 VERIFY WAL ARCHIVE AND BACKUP =========="

WAL=$(query node1 "
    SELECT pg_walfile_name(
        pg_create_restore_point('otus_restart_$RUN_ID')
    );
")

[[ "$WAL" =~ ^[0-9A-F]{24}$ ]]

echo "WAL segment: $WAL"

bm switch-wal \
    --force \
    --archive \
    --archive-timeout 120 \
    node1 2>&1 |
    tee logs/restart/wal-switch.log

remote barman \
    "set -o pipefail; sudo -n -H -u barman barman get-wal node1 '$WAL' | sha256sum" \
    2>&1 |
    tee logs/restart/wal-checksum.log

echo "[PASS] New WAL segment accessible in Barman"

bm check node1 2>&1 |
    tee logs/restart/barman-check.log

bm show-backup node1 "$BACKUP_ID" 2>&1 |
    tee logs/restart/backup-status.log

grep -Eq \
    'Status[[:space:]]*:[[:space:]]*DONE' \
    logs/restart/backup-status.log

bm verify-backup node1 "$BACKUP_ID" 2>&1 |
    tee logs/restart/backup-verification.log

remote barman \
    "sudo -n -H -u barman bash /var/lib/barman/otus-restore-test.sh '$BACKUP_ID' '$EXPECTED'" \
    2>&1 |
    tee logs/restart/restore-test.log

grep -Fxq \
    'ALL BARMAN RESTORE TESTS PASSED' \
    logs/restart/restore-test.log

echo "[PASS] Existing backup restored again after reboot"

echo "========== 10/10 FINAL ACCEPTANCE =========="

for NODE in node1 node2 node3; do

    test "$(query "$NODE" "$CHECK_SQL")" = "$EXPECTED"

    echo "[PASS] $NODE original data remains consistent"
done

bm check node1 2>&1 |
    tee logs/restart/final-barman-check.log

echo "--- Boot ID results ---"
cat logs/restart/boot-id-results.tsv

echo "--- Data persistence results ---"
cat logs/restart/data-results.tsv

echo "--- New write replication results ---"
cat logs/restart/new-write-results.tsv

echo "--- Virtual machines ---"
vagrant status </dev/null

echo "--- Host resources ---"
free -h
df -hT /root

echo
echo "========================================"
echo "RESTART ACCEPTANCE COMPLETED"
echo "VIRTUAL MACHINES REBOOTED: 4"
echo "ANSIBLE CONNECTIVITY: PASSED"
echo "AUTOMATIC POSTGRESQL STARTUP: PASSED"
echo "AUTOMATIC WAL RECEIVER: PASSED"
echo "REPLICATION RECOVERY: PASSED"
echo "ORIGINAL DATA PERSISTENCE: PASSED"
echo "NEW DATA REPLICATION: PASSED"
echo "READ-ONLY ENFORCEMENT: PASSED"
echo "WAL ARCHIVING: PASSED"
echo "BACKUP INTEGRITY: PASSED"
echo "BACKUP RESTORE AFTER REBOOT: PASSED"
echo "BACKUP ID: $BACKUP_ID"
echo "DURATION: $(($(date +%s) - START_TIME)) sec"
echo "========================================"
