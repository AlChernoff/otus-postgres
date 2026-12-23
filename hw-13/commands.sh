#!/usr/bin/env bash
# HW13: логические бэкапы. Запуск из папки hw-13 на чистом контейнере:
#   docker compose down -v && ./commands.sh > results.txt 2>&1
set -uo pipefail

# Показать команду и выполнить её внутри контейнера под пользователем postgres
run() {
  printf '\n$'; printf ' %q' "$@"; printf '\n'
  docker exec -u postgres pg17-hw13 "$@"
}
sql() { # sql <база> <команда>
  printf '\n%s=# %s\n' "$1" "$2"
  docker exec -u postgres pg17-hw13 psql -v ON_ERROR_STOP=1 -d "$1" -c "$2"
}
step() { printf '\n\n===== %s =====\n' "$1"; }

docker compose up -d
# -h localhost: ждём настоящий сервер, а не временный, который работает во время инициализации
until docker exec pg17-hw13 pg_isready -h localhost -U postgres -d test_db >/dev/null 2>&1; do sleep 1; done

step "1. Схема и две одинаковые таблицы"
sql test_db "SELECT version();"
sql test_db "CREATE SCHEMA my_schema;"
sql test_db "CREATE TABLE my_schema.table1 (id integer PRIMARY KEY, name text NOT NULL, created_at timestamptz NOT NULL DEFAULT now());"
sql test_db "CREATE TABLE my_schema.table2 (LIKE my_schema.table1 INCLUDING ALL);"

step "2. 100 строк в table1"
sql test_db "INSERT INTO my_schema.table1 (id, name) SELECT g, 'item_' || g FROM generate_series(1, 100) AS g;"
sql test_db "SELECT count(*), min(id), max(id) FROM my_schema.table1;"

step "3. Каталог для бэкапов"
run mkdir -p /var/lib/postgresql/backups
run ls -ld /var/lib/postgresql/backups

step "4. Выгрузка table1 в CSV"
sql test_db "\copy my_schema.table1 TO '/var/lib/postgresql/backups/table1.csv' WITH (FORMAT csv, HEADER)"
run head -n 4 /var/lib/postgresql/backups/table1.csv
run wc -l /var/lib/postgresql/backups/table1.csv

step "5. Загрузка CSV в table2"
sql test_db "\copy my_schema.table2 FROM '/var/lib/postgresql/backups/table1.csv' WITH (FORMAT csv, HEADER)"
sql test_db "SELECT count(*) FROM my_schema.table2;"
sql test_db "SELECT count(*) AS differences FROM ((TABLE my_schema.table1 EXCEPT TABLE my_schema.table2) UNION ALL (TABLE my_schema.table2 EXCEPT TABLE my_schema.table1)) AS d;"

step "6. pg_dump: кастомный формат, только my_schema"
run pg_dump -d test_db -Fc -n my_schema -f /var/lib/postgresql/backups/my_schema.dump
run ls -l /var/lib/postgresql/backups
run pg_restore -l /var/lib/postgresql/backups/my_schema.dump

step "7. Восстановление только table2 в restored_db"
run createdb restored_db
sql restored_db "CREATE SCHEMA my_schema;"
run pg_restore -d restored_db -n my_schema -t table2 -v /var/lib/postgresql/backups/my_schema.dump
sql restored_db "\dt my_schema.*"
sql restored_db "SELECT count(*), min(id), max(id) FROM my_schema.table2;"
sql restored_db "\d my_schema.table2"

step "8. Возвращаем первичный ключ (ключ -t его не восстанавливает)"
run bash -c "pg_restore -l /var/lib/postgresql/backups/my_schema.dump | grep 'CONSTRAINT my_schema table2 ' > /var/lib/postgresql/backups/table2_pkey.list"
run cat /var/lib/postgresql/backups/table2_pkey.list
run pg_restore -d restored_db -L /var/lib/postgresql/backups/table2_pkey.list /var/lib/postgresql/backups/my_schema.dump
sql restored_db "\d my_schema.table2"

step "9. Эксперимент: восстановление без заранее созданной схемы (ожидается ошибка)"
run createdb no_schema_db
run pg_restore -d no_schema_db -n my_schema -t table2 /var/lib/postgresql/backups/my_schema.dump
echo "exit code: $?"
run dropdb no_schema_db
