# HW14 — Репликация PostgreSQL

## Цель и окружение

Собрать миникластер с логической репликацией на трёх узлах и физической репликой на четвёртом.

Вместо виртуальных машин — четыре контейнера PostgreSQL **17.11** в одной Docker-сети ([`docker-compose.yml`](docker-compose.yml)). Узлы обращаются друг к другу по имени сервиса.

| ВМ из задания | Контейнер | Порт на хосте | Роль |
|---|---|---|---|
| ВМ1 | `pg1-hw14` | 5441 | запись в `test`, чтение `test2` |
| ВМ2 | `pg2-hw14` | 5442 | запись в `test2`, чтение `test` |
| ВМ3 | `pg3-hw14` | 5443 | объединённое чтение и бэкапы |
| ВМ4 | `pg4-hw14` | 5444 | физическая реплика ВМ3 |

```text
pg1 ──test──▶ pg2
pg1 ◀──test2── pg2
pg1 ──test──▶ pg3 ◀──test2── pg2
              pg3 ══ WAL ══▶ pg4
```

Все шаги собраны в [`commands.sh`](commands.sh), полный вывод фактического запуска — в [`results.txt`](results.txt).

```bash
docker compose --profile standby down -v   # чистый старт (удаляет данные контейнеров этой работы)
./commands.sh > results.txt 2>&1
```

Подключиться к узлу: `docker exec -it pg1-hw14 psql -U postgres -d test_db`.

## 1. Подготовка

- На `pg1` и `pg2` задан `wal_level=logical`: без него нельзя публиковать изменения. `pg3` только подписывается и отдаёт физический WAL, ему хватает значения по умолчанию `replica`.
- [`init/01-replication.sh`](init/01-replication.sh) создаёт роль `repl` и разрешает ей replication-подключения в `pg_hba.conf`.
- Логическая репликация не переносит структуру таблиц, поэтому `test` и `test2` созданы вручную на `pg1`, `pg2`, `pg3`. Первичный ключ нужен, чтобы реплицировались `UPDATE` и `DELETE`.
- Роли `repl` выдан `SELECT` на обе таблицы для начального копирования данных.

```sql
CREATE TABLE test  (id int PRIMARY KEY, val text NOT NULL);
CREATE TABLE test2 (id int PRIMARY KEY, val text NOT NULL);
GRANT SELECT ON test, test2 TO repl;
```

## 2. Публикации и подписки

```sql
-- pg1
CREATE PUBLICATION pub_test FOR TABLE test;
-- pg2
CREATE PUBLICATION pub_test2 FOR TABLE test2;

-- pg2
CREATE SUBSCRIPTION sub_pg2_test
    CONNECTION 'host=pg1 dbname=test_db user=repl password=repl' PUBLICATION pub_test;
-- pg1
CREATE SUBSCRIPTION sub_pg1_test2
    CONNECTION 'host=pg2 dbname=test_db user=repl password=repl' PUBLICATION pub_test2;
-- pg3
CREATE SUBSCRIPTION sub_pg3_test
    CONNECTION 'host=pg1 dbname=test_db user=repl password=repl' PUBLICATION pub_test;
CREATE SUBSCRIPTION sub_pg3_test2
    CONNECTION 'host=pg2 dbname=test_db user=repl password=repl' PUBLICATION pub_test2;
```

Каждая подписка создаёт на издателе свой слот репликации. Зацикливания нет: `pg1` публикует только `test`, а `pg2` только `test2`.

Имена подписок различаются, так как имя слота по умолчанию совпадает с именем подписки и должно быть уникальным на издателе.

## 3. Физическая реплика (задание со звёздочкой)

`pg4` при первом запуске снимает копию `pg3`:

```bash
pg_basebackup -h pg3 -U repl -D "$PGDATA" -R -X stream -C -S pg4_slot -c fast
```

`-R` создаёт `standby.signal` и прописывает `primary_conninfo`, `-C -S pg4_slot` создаёт физический слот, чтобы `pg3` не удалил ещё не переданный WAL.

`pg3` получает данные логически, записывает их в свой WAL, и по нему они физически доходят до `pg4`.

## 4. Проверка

| Действие | Результат |
|---|---|
| `INSERT` двух строк в `test` на `pg1` | строки есть на `pg2`, `pg3`, `pg4` |
| `INSERT` двух строк в `test2` на `pg2` | строки есть на `pg1`, `pg3`, `pg4` |
| `UPDATE` и `DELETE` в `test` на `pg1` | изменения дошли до `pg4` |
| `pg_stat_replication` | на `pg1` и `pg2` по два получателя, на `pg3` один, все `streaming` |
| `pg_is_in_recovery()` на `pg4` | `t` |
| `INSERT` на `pg4` | `cannot execute INSERT in a read-only transaction` |

## 5. Чтение и бэкап на pg3

```sql
SELECT 'test' AS source, * FROM test
UNION ALL
SELECT 'test2', * FROM test2
ORDER BY 1, 2;
```

```bash
pg_dump -d test_db -Fc -t test -t test2 -f /tmp/test_db.dump
createdb restore_check
pg_restore -d restore_check --no-publications --no-subscriptions /tmp/test_db.dump
```

Дамп восстановлен в отдельную базу: 1 строка в `test`, 2 строки в `test2`, как в исходной.

## Выводы и ограничения

- Логическая репликация переносит изменения выбранных таблиц и позволяет одному узлу быть одновременно издателем и подписчиком. DDL и значения последовательностей она не переносит.
- Физическая репликация копирует весь кластер, реплика доступна только на чтение.
- Таблицы «для чтения» на `pg1`, `pg2`, `pg3` технически доступны на запись. Локальная вставка может вызвать конфликт по первичному ключу и остановить репликацию этой таблицы. В рабочей системе права на запись в них нужно отозвать у прикладных ролей.
- Неактивный слот репликации удерживает WAL на издателе. Если подписчик или реплика удаляются насовсем, их слоты нужно удалить.
- Пароли в `docker-compose.yml` и скриптах учебные.
