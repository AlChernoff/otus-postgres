# HW13 — Логические бэкапы PostgreSQL

## Цель и окружение

Применить логический бэкап (`\copy`, `pg_dump`) и восстановиться из него.

PostgreSQL **17.11** в Docker ([`docker-compose.yml`](docker-compose.yml)), контейнер `pg17-hw13`, порт `5435`, база `test_db`.

Все шаги собраны в [`commands.sh`](commands.sh), полный вывод фактического запуска — в [`results.txt`](results.txt).

```bash
docker compose down -v              # чистый старт (удаляет данные контейнера этой работы)
./commands.sh > results.txt 2>&1
```

Команды ниже выполняются внутри контейнера под пользователем `postgres`:

```bash
docker exec -it -u postgres pg17-hw13 bash
psql -d test_db
```

## 1. Схема и таблицы

```sql
CREATE SCHEMA my_schema;
CREATE TABLE my_schema.table1 (
    id         integer PRIMARY KEY,
    name       text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE my_schema.table2 (LIKE my_schema.table1 INCLUDING ALL);
```

`LIKE ... INCLUDING ALL` создаёт точную копию структуры, включая первичный ключ и значения по умолчанию.

## 2. Заполнение table1

```sql
INSERT INTO my_schema.table1 (id, name)
SELECT g, 'item_' || g FROM generate_series(1, 100) AS g;
```

Результат: 100 строк, `id` от 1 до 100.

## 3. Каталог для бэкапов

```bash
mkdir -p /var/lib/postgresql/backups
```

Владелец каталога — `postgres`, так как команда выполнена от этого пользователя.

## 4. Бэкап через \copy

```sql
\copy my_schema.table1 TO '/var/lib/postgresql/backups/table1.csv' WITH (FORMAT csv, HEADER)
```

Результат: `COPY 100`, в файле 101 строка (заголовок и данные).

`\copy` выполняется клиентом `psql`: файл читается и пишется на стороне клиента. Серверная команда `COPY` работает с файлами сервера и требует дополнительных прав. CSV содержит только данные, структуры таблицы в нём нет.

## 5. Восстановление из CSV в table2

```sql
\copy my_schema.table2 FROM '/var/lib/postgresql/backups/table1.csv' WITH (FORMAT csv, HEADER)
```

Результат: `COPY 100`. Сравнение таблиц в обе стороны:

```sql
SELECT count(*) AS differences FROM (
    (TABLE my_schema.table1 EXCEPT TABLE my_schema.table2)
    UNION ALL
    (TABLE my_schema.table2 EXCEPT TABLE my_schema.table1)
) AS d;
```

Результат: `0` — содержимое совпадает.

## 6. Бэкап через pg_dump

```bash
pg_dump -d test_db -Fc -n my_schema -f /var/lib/postgresql/backups/my_schema.dump
pg_restore -l /var/lib/postgresql/backups/my_schema.dump
```

- `-Fc` — кастомный формат, сжат по умолчанию (в оглавлении: `Compression: gzip`), позволяет восстанавливать объекты выборочно.
- `-n my_schema` — только эта схема.
- `pg_restore -l` — показывает оглавление: схему, обе таблицы, их данные и первичные ключи.

## 7. Восстановление только table2 в restored_db

```bash
createdb restored_db
psql -d restored_db -c 'CREATE SCHEMA my_schema;'
pg_restore -d restored_db -n my_schema -t table2 -v /var/lib/postgresql/backups/my_schema.dump
```

Проверка: в `restored_db` есть только `my_schema.table2`, в ней 100 строк (`id` 1–100), `table1` не восстановлена.

## 8. Дополнительно: возврат первичного ключа

После шага 7 `\d my_schema.table2` показывает, что первичного ключа нет: `pg_restore -t` восстанавливает таблицу и данные, но не её индексы и ограничения. Ключ добавлен из того же дампа по отфильтрованному оглавлению:

```bash
cd /var/lib/postgresql/backups
pg_restore -l my_schema.dump | grep 'CONSTRAINT my_schema table2 ' > table2_pkey.list
pg_restore -d restored_db -L table2_pkey.list my_schema.dump
```

После этого `\d` показывает `table2_pkey PRIMARY KEY, btree (id)`.

## Проблемы и решения

| Проблема | Причина | Решение |
|---|---|---|
| Docker API недоступен в начале работы | Docker Desktop не был запущен | Запустить Docker Desktop |
| `table2` восстановилась без первичного ключа | `-t` выбирает таблицу без зависимых объектов | Восстановить ограничение через `pg_restore -l` и `-L` (шаг 8) |
| `ERROR: schema "my_schema" does not exist` (воспроизведено специально в отдельной базе `no_schema_db`) | `-t` не создаёт схему таблицы | Выполнить `CREATE SCHEMA my_schema` до восстановления |

## Ограничения

- Бэкапы лежат внутри контейнера и пропадут при его удалении. В реальной системе их нужно хранить отдельно от сервера БД.
- Логический бэкап не заменяет физический: восстановиться на произвольный момент времени из него нельзя.
- `pg_dump` одной схемы не сохраняет глобальные объекты (роли, табличные пространства); для них есть `pg_dumpall --globals-only`.

## Вывод

Данные перенесены двумя способами: через CSV (`\copy`, только строки одной таблицы) и через дамп (`pg_dump -Fc`, структура и данные с выборочным восстановлением). После выборочного восстановления стоит проверять не только число строк, но и ограничения с индексами.
