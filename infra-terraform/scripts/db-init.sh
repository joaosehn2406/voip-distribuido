#!/bin/sh
set -u
export PGPASSWORD="$MASTER_PASSWORD"

echo "db-init: esperando o Postgres em $DB_HOST:$DB_PORT"
for i in $(seq 1 60); do
  pg_isready -q -h "$DB_HOST" -p "$DB_PORT" -U "$MASTER_USER" -d postgres && break
  sleep 2
done

for attempt in 1 2 3 4 5; do
  if psql -v ON_ERROR_STOP=1 -q -h "$DB_HOST" -p "$DB_PORT" -U "$MASTER_USER" -d postgres \
      -v app_db="$APP_DB" -v app_user="$APP_USER" -v app_password="$APP_PASSWORD" <<'SQL'
SELECT format('CREATE ROLE %I LOGIN', :'app_user')
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'app_user') \gexec
SELECT format('ALTER ROLE %I WITH LOGIN PASSWORD %L', :'app_user', :'app_password') \gexec
SELECT format('GRANT %I TO CURRENT_USER WITH SET TRUE', :'app_user')
 WHERE NOT pg_has_role(current_user, :'app_user', 'SET') \gexec
SELECT format('CREATE DATABASE %I OWNER %I', :'app_db', :'app_user')
 WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'app_db') \gexec
SELECT format('REVOKE ALL ON DATABASE %I FROM PUBLIC', :'app_db') \gexec
SELECT format('GRANT ALL ON DATABASE %I TO %I', :'app_db', :'app_user') \gexec
SQL
  then
    echo "db-init: database $APP_DB pronta para $APP_USER"
    exit 0
  fi
  echo "db-init: tentativa $attempt falhou, tentando de novo"
  sleep 2
done

echo "db-init: não consegui preparar $APP_DB"
exit 1
