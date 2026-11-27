#!/usr/bin/env bash
# Safe repair of existing Certify database; fresh initialization uses reviewed pinned SQL.
set +x
set -Eeuo pipefail
umask 077
sql_dir="$1"; host="$2"; port="$3"; pod="${POSTGRES_POD:-postgres-postgresql-0}"
fail(){ echo "Certify DB: $*" >&2; exit 1; }
secret(){ kubectl -n "$1" get secret "$2" -o "jsonpath={.data.$3}" | base64 -d; }
admin=$(secret postgres postgres-postgresql postgres-password); [[ -n "$admin" ]] || fail 'Missing administrator password'
# Pass password via stdin, not kubectl command arguments. SQL follows first line.
pg(){ local user="$1" db="$2" pw="$3"; shift 3; { printf '%s\n' "$pw"; cat; } | kubectl -n postgres exec -i "$pod" -- bash -ec 'IFS= read -r PGPASSWORD; export PGPASSWORD; exec psql -X -w -h "$1" -p "$2" -U "$3" -d "$4" -v ON_ERROR_STOP=1 "${@:5}"' bash "$host" "$port" "$user" "$db" "$@"; }
# use bash for positional slicing
query(){ printf '%s\n' "$2" | pg postgres "$1" "$admin" -At; }
confirm(){ local a; read -r -p "$1 (type YES): " a </dev/tty; [[ "$a" == YES ]] || fail 'Declined'; }
[[ -f "$sql_dir/grants.sql" && -f "$sql_dir/ddl.sql" ]] || fail 'Missing pinned SQL files'
kubectl create namespace inji-certify --dry-run=client -o yaml | kubectl apply -f - >/dev/null
exists=$(query postgres "SELECT 1 FROM pg_database WHERE datname='inji_certify';")
[[ "$exists" == 1 ]] || fail 'Database absent; run pinned initial installation first'
[[ $(query inji_certify "SELECT 1 FROM pg_namespace WHERE nspname='certify';") == 1 ]] || fail 'Schema missing; review pinned DDL before repair'
for file in "$sql_dir"/ddl/certify-*.sql; do
  table=${file##*/}; table=${table#certify-}; table=${table%.sql}
  [[ "$table" =~ ^[a-z_]+$ ]] || fail 'Unexpected table name'
  [[ $(query inji_certify "SELECT 1 FROM pg_tables WHERE schemaname='certify' AND tablename='$table';") == 1 ]] || fail "Missing table $table; review pinned DDL before repair"
done
pw=$(secret inji-certify db-common-secrets db-dbuser-password 2>/dev/null || true)
if [[ -z "$pw" ]]; then pw=$(secret postgres db-common-secrets db-dbuser-password 2>/dev/null || true); fi
if [[ -z "$pw" ]]; then read -rs -p 'Certify DB password: ' pw </dev/tty; echo; fi
[[ -n "$pw" && "$pw" != *$'\n'* ]] || fail 'Invalid password'
if [[ $(query postgres "SELECT 1 FROM pg_roles WHERE rolname='certifyuser';") != 1 ]]; then
  confirm 'Create missing certifyuser with selected application password?'
  # Encode SQL literal safely; no password in command arguments.
  { printf "SELECT format('CREATE ROLE certifyuser WITH INHERIT LOGIN PASSWORD %%L', convert_from(decode('%s','hex'),'UTF8')) WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='certifyuser')\n\\gexec\n" "$(printf %s "$pw" | od -An -tx1 | tr -d ' \n')"; } | pg postgres postgres "$admin"
fi
while ! printf 'SELECT current_user;\n' | pg certifyuser inji_certify "$pw" -At; do
  read -rs -p 'Authentication failed. Enter existing certifyuser password (blank to abort): ' pw </dev/tty; echo
  [[ -n "$pw" ]] || fail 'Authentication failed; role password not reset'
done
pg postgres inji_certify "$admin" < "$sql_dir/grants.sql"
if [[ $(query inji_certify 'SHOW search_path;') != 'certify, pg_catalog, public' ]]; then
  confirm 'Set Certify database search_path to official value?'
  query postgres 'ALTER DATABASE inji_certify SET search_path TO certify,pg_catalog,public;'
fi
printf 'SELECT count(*) FROM certify.key_alias;\nSELECT count(*) FROM certify.key_policy_def;\n' | pg certifyuser inji_certify "$pw"
# Patch only the password key, preserving Helm metadata and other keys.
if kubectl -n inji-certify get secret db-common-secrets >/dev/null 2>&1; then
  old=$(secret inji-certify db-common-secrets db-dbuser-password)
  if [[ "$old" != "$pw" ]]; then
    confirm 'Update Certify application Secret with validated password?'
    printf %s "$pw" | python3 -c 'import sys,json,base64; print(json.dumps({"data":{"db-dbuser-password":base64.b64encode(sys.stdin.buffer.read()).decode()}}))' | kubectl -n inji-certify patch secret db-common-secrets --type merge --patch-file /dev/stdin
  fi
else
  printf %s "$pw" | kubectl -n inji-certify create secret generic db-common-secrets --from-file=db-dbuser-password=/dev/stdin
fi
if kubectl -n config-server get deployment config-server >/dev/null 2>&1; then
  override=$(kubectl -n config-server exec deployment/config-server -- sh -c 'printf %s "${SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_DB_DBUSER_PASSWORD:-}"')
  [[ -z "$override" || "$override" == "$pw" ]] || fail 'Global Config Server password differs; reconcile application-specific configuration before deploying. Global override unchanged.'
fi
unset admin pw old override
 echo 'Certify DB role, tables, grants and authentication validated.'
