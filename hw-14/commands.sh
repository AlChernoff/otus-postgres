#!/usr/bin/env bash
# HW14: репликация PostgreSQL. Запуск из каталога hw-14:
#   docker compose --profile standby down -v && ./commands.sh > results.txt 2>&1
set -euo pipefail
cd "$(dirname "$0")"

# run <узел> <SQL>: показывает команду и выполняет её на узле
run() {
    printf '\n%s=# %s\n' "$1" "$2"
    docker compose --profile standby exec -T "$1" psql -U postgres -d test_db -v ON_ERROR_STOP=1 -c "$2"
}

# wait_for <узел> <SQL, возвращающий t>: ждём, пока репликация догонит
wait_for() {
    for _ in $(seq 60); do
        [ "$(docker compose --profile standby exec -T "$1" psql -U postgres -d test_db -Atc "$2")" = t ] && return 0
        sleep 1
    done
    echo "ОШИБКА: $1 не дождался условия: $2"
    exit 1
}

docker compose up -d --wait pg1 pg2 pg3

echo "=== 1. Таблицы на всех трёх узлах ==="
for node in pg1 pg2 pg3; do
    run $node "CREATE TABLE test  (id int PRIMARY KEY, val text NOT NULL);"
    run $node "CREATE TABLE test2 (id int PRIMARY KEY, val text NOT NULL);"
    run $node "GRANT SELECT ON test, test2 TO repl;"
done

echo "=== 2. Публикации ==="
run pg1 "CREATE PUBLICATION pub_test FOR TABLE test;"
run pg2 "CREATE PUBLICATION pub_test2 FOR TABLE test2;"

echo "=== 3. Подписки ==="
run pg2 "CREATE SUBSCRIPTION sub_pg2_test CONNECTION 'host=pg1 dbname=test_db user=repl password=repl' PUBLICATION pub_test;"
run pg1 "CREATE SUBSCRIPTION sub_pg1_test2 CONNECTION 'host=pg2 dbname=test_db user=repl password=repl' PUBLICATION pub_test2;"
run pg3 "CREATE SUBSCRIPTION sub_pg3_test CONNECTION 'host=pg1 dbname=test_db user=repl password=repl' PUBLICATION pub_test;"
run pg3 "CREATE SUBSCRIPTION sub_pg3_test2 CONNECTION 'host=pg2 dbname=test_db user=repl password=repl' PUBLICATION pub_test2;"

echo "=== 4. Физическая реплика pg4 от pg3 ==="
docker compose --profile standby up -d --wait pg4

echo "=== 5. Вставка в test на pg1 ==="
run pg1 "INSERT INTO test VALUES (1, 'from pg1'), (2, 'from pg1');"
for node in pg2 pg3 pg4; do
    wait_for $node "SELECT count(*) = 2 FROM test"
    run $node "SELECT * FROM test ORDER BY id;"
done

echo "=== 6. Вставка в test2 на pg2 ==="
run pg2 "INSERT INTO test2 VALUES (1, 'from pg2'), (2, 'from pg2');"
for node in pg1 pg3 pg4; do
    wait_for $node "SELECT count(*) = 2 FROM test2"
    run $node "SELECT * FROM test2 ORDER BY id;"
done

echo "=== 7. UPDATE и DELETE тоже реплицируются ==="
run pg1 "UPDATE test SET val = 'updated on pg1' WHERE id = 1;"
run pg1 "DELETE FROM test WHERE id = 2;"
wait_for pg4 "SELECT count(*) = 1 AND bool_and(val = 'updated on pg1') FROM test"
run pg4 "SELECT * FROM test ORDER BY id;"

echo "=== 8. Состояние репликации ==="
for node in pg1 pg2 pg3; do
    run $node "SELECT application_name, state, sync_state FROM pg_stat_replication ORDER BY 1;"
done
for node in pg1 pg2 pg3; do
    run $node "SELECT subname, pid IS NOT NULL AS running FROM pg_stat_subscription ORDER BY 1;"
done
run pg3 "SELECT slot_name, slot_type, active FROM pg_replication_slots;"
run pg4 "SELECT pg_is_in_recovery();"
run pg4 "SELECT status, sender_host, slot_name FROM pg_stat_wal_receiver;"

echo "=== 9. pg4 только для чтения ==="
printf '\npg4=# INSERT INTO test VALUES (100, ...);\n'
if docker compose --profile standby exec -T pg4 psql -U postgres -d test_db \
       -c "INSERT INTO test VALUES (100, 'x');"; then
    echo "ОШИБКА: запись на реплику прошла"
    exit 1
fi

echo "=== 10. Объединённое чтение и бэкап на pg3 ==="
run pg3 "SELECT 'test' AS source, * FROM test UNION ALL SELECT 'test2', * FROM test2 ORDER BY 1, 2;"
docker compose exec -T -u postgres pg3 bash -c \
    'pg_dump -d test_db -Fc -t test -t test2 -f /tmp/test_db.dump && pg_restore -l /tmp/test_db.dump'
docker compose exec -T -u postgres pg3 bash -c \
    'createdb restore_check && pg_restore -d restore_check --no-publications --no-subscriptions /tmp/test_db.dump &&
     psql -d restore_check -c "SELECT (SELECT count(*) FROM test) AS test, (SELECT count(*) FROM test2) AS test2;"'
