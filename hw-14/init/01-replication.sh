#!/bin/bash
# Роль для репликации и доступ к replication-подключениям (нужен для pg_basebackup).
set -e
psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
     -c "CREATE ROLE repl LOGIN REPLICATION PASSWORD 'repl';"
echo "host replication repl all scram-sha-256" >> "$PGDATA/pg_hba.conf"
