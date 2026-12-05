#!/usr/bin/env bash
# eSignet 1.4.0 + mock identity services 0.9.2, for existing MOSIP cluster.
# Only first-time Helm installs; never deletes a release, DB, token or secret.
set -Eeuo pipefail
umask 077
PRIVATE_TMP=()
cleanup_private_tmp(){
  local rc=$?
  local p

  trap - EXIT

  for p in "${PRIVATE_TMP[@]}"; do
    if [[ -e "$p" || -L "$p" ]]; then
      if ! rm -rf -- "$p"; then
        printf 'ERROR: Temporary file cleanup failed: %s\n' "$p" >&2
        if (( rc == 0 )); then
          rc=1
        fi
      fi
    fi
  done

  exit "$rc"
}
trap cleanup_private_tmp EXIT

MODE="${1:---status}"
case "$MODE" in --clone|--db-init|--deploy|--all|--status) ;; *)
  echo "Usage: $0 [--clone|--db-init|--deploy|--all|--status]" >&2; exit 2;; esac

need(){ command -v "$1" >/dev/null || { echo "Missing command $1" >&2; exit 1; }; }
log(){ printf '[%s] %s\n' "$(date -u '+%FT%TZ')" "$*"; }
die(){ echo "ERROR: $*" >&2; exit 1; }
ask(){ local title="$1" default="$2" var="$3" got; if [[ -t 0 ]]; then
  read -r -p "$title [$default]: " got; printf -v "$var" '%s' "${got:-$default}"
else printf -v "$var" '%s' "$default"; fi; }
confirm(){ local got; [[ -t 0 ]] || die "Interactive confirmation required: $1";
  read -r -p "$1 (type $2): " got; [[ "$got" == "$2" ]] || die 'Not confirmed'; }
ensure_namespace(){ kubectl create namespace "$1" --dry-run=client -o yaml | kubectl apply -f - >/dev/null; }
helm_state(){ local result; result="$(helm -n "$1" status "$2" -o json 2>/dev/null || true)";
  if [[ -z "$result" ]]; then printf absent; else
    printf '%s' "$result" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("info",{}).get("status","unknown"))'; fi; }
installed(){ local state; state="$(helm_state "$1" "$2")";
  case "$state" in deployed) log "Preserving Helm release $1/$2"; return 0;;
    absent) return 1;; *) die "Helm release $1/$2 is $state; resolve manually before retry";; esac; }
install_chart(){ local ns="$1" release="$2" chart="$3" version="$4"; shift 4;
  if installed "$ns" "$release"; then return; fi
  log "Installing $ns/$release ($chart chart $version)";
  helm -n "$ns" install "$release" "$chart" --version "$version" --wait --timeout "$HELM_TIMEOUT" "$@";
  [[ "$(helm_state "$ns" "$release")" == deployed ]] || die "$ns/$release not deployed"; }

# Copy without deleting, overwriting, or printing contents of existing secrets.
copy_resource(){ local kind="$1" name="$2" from="$3" to="$4" target="${5:-$2}";
  if kubectl -n "$to" get "$kind" "$target" >/dev/null 2>&1; then
    log "Preserving existing $to/$kind/$target"; return; fi
  log "Copying $kind/$name $from -> $to/$target";
  kubectl -n "$from" get "$kind" "$name" -o json |
    python3 -c 'import json,sys; x=json.load(sys.stdin); k=sys.argv[1]; src=sys.argv[2]; dst=sys.argv[3]; obj={"apiVersion":"v1","kind":k,"metadata":{"name":dst,"namespace":src}}; obj.update({key:x[key] for key in ("data","binaryData","type","immutable") if key in x}); print(json.dumps(obj))' "$kind" "$to" "$target" |
    kubectl create -f - >/dev/null;
}
copy_secret(){ copy_resource Secret "$@"; }
copy_cm(){ copy_resource ConfigMap "$@"; }
set_from_secret(){ local ns="$1" secret="$2" keys="$3" prefix="$4";
  kubectl -n config-server set env deployment/config-server --from="secret/$secret" --keys="$keys" --prefix="$prefix" >/dev/null; }
set_from_cm(){ local cm="$1" keys="$2" prefix="$3";
  kubectl -n config-server set env deployment/config-server --from="configmap/$cm" --keys="$keys" --prefix="$prefix" >/dev/null; }

BASE_DIR="${ESIGNET_ADDON_DEPLOY_PATH:-${REPO_DIR:-$HOME/wallet-deployment}/deployment/inji/external}"
SRC_DIR="${ESIGNET_ADDON_SOURCE_DIR:-$BASE_DIR/sources}"
ESIGNET_DIR="$SRC_DIR/esignet"
MOCK_DIR="$SRC_DIR/esignet-mock-services"
ESIGNET_GIT_URL="${ESIGNET_GIT_URL:-https://github.com/mosip/esignet.git}"
MOCK_GIT_URL="${MOCK_GIT_URL:-https://github.com/mosip/esignet-mock-services.git}"
ESIGNET_REF="${ESIGNET_REF:-v1.4.0}"
MOCK_REF="${MOCK_REF:-v0.9.2}"
ESIGNET_CHART_VERSION="${ESIGNET_CHART_VERSION:-1.4.0}"
MOCK_CHART_VERSION="${MOCK_CHART_VERSION:-0.9.2}"
OIDC_CHART_VERSION="${OIDC_CHART_VERSION:-1.0.1}"
REDIS_CHART_VERSION="${REDIS_CHART_VERSION:-17.3.14}"
REDIS_IMAGE_REGISTRY="${REDIS_IMAGE_REGISTRY:-docker.io}"
REDIS_IMAGE_REPOSITORY="${REDIS_IMAGE_REPOSITORY:-technoforte2023/redis}"
REDIS_IMAGE_TAG="${REDIS_IMAGE_TAG:-dev}"
POSTGRES_HOST="${POSTGRES_HOST:-postgres-postgresql.postgres}"
POSTGRES_POD="${POSTGRES_POD:-postgres-postgresql-0}"
HELM_TIMEOUT="${HELM_TIMEOUT:-20m}"
GLOBAL_NS="${GLOBAL_NS:-default}"
RUN_REDIS="${RUN_REDIS:-YES}"
RUN_KEYCLOAK_INIT="${RUN_KEYCLOAK_INIT:-YES}"
RUN_MOCK_RP="${RUN_MOCK_RP:-YES}"
ALLOW_DB_INIT="${ALLOW_ESIGNET_DB_INIT:-NO}"
ESIGNET_HOST="${ESIGNET_HOST:-}"
MOCK_UI_HOST="${MOCK_UI_HOST:-}"
ESIGNET_TLS="${ESIGNET_TLS:-Y}"
for name in RUN_REDIS RUN_KEYCLOAK_INIT RUN_MOCK_RP ALLOW_DB_INIT; do
  [[ "${!name}" == YES || "${!name}" == NO ]] || die "$name must be YES or NO";
done
[[ "$ESIGNET_TLS" == Y || "$ESIGNET_TLS" == n ]] || die 'ESIGNET_TLS must be Y or n'

clone_one(){ local dir="$1" url="$2" ref="$3" head expected;
  [[ "$ref" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || die "Unsafe git ref: $ref";
  if [[ -e "$dir" && ! -d "$dir/.git" ]]; then die "Existing non-Git path: $dir"; fi
  if [[ ! -d "$dir/.git" ]]; then
    mkdir -p "$(dirname "$dir")";
    log "Cloning $url at $ref into $dir";
    git clone --depth 1 --branch "$ref" "$url" "$dir";
  else
    [[ "$(git -C "$dir" remote get-url origin)" == "$url" ]] || die "Repository origin differs at $dir";
    # Existing working tree is preserved; refuse changing the selected ref behind user's back.
    expected="$(git -C "$dir" rev-parse --verify "refs/tags/$ref^{commit}" 2>/dev/null || \
      git -C "$dir" rev-parse --verify "refs/remotes/origin/$ref^{commit}" 2>/dev/null || true)"
    [[ -n "$expected" ]] || die "Ref $ref unavailable in existing clone $dir. Use a new source directory.";
    head="$(git -C "$dir" rev-parse HEAD)";
    [[ "$head" == "$expected" ]] || die "Existing clone at $dir does not match $ref. Choose a new source directory.";
    [[ -z "$(git -C "$dir" status --porcelain)" ]] || die "Uncommitted edits in $dir; not proceeding";
    log "Reusing $dir ($ref @ ${head:0:12})";
  fi
  [[ -f "$dir/db_scripts/init_values.yaml" && -f "$dir/helm/install-all.sh" ]] || die "Unexpected repository structure: $dir";
}
select_refs(){
  if [[ "$MODE" == --status ]]; then return; fi
  ask 'eSignet Git branch or tag' "$ESIGNET_REF" ESIGNET_REF;
  ask 'Mock-services Git branch or tag' "$MOCK_REF" MOCK_REF;
  ask 'eSignet Helm chart version (independent of Git ref)' "$ESIGNET_CHART_VERSION" ESIGNET_CHART_VERSION;
  ask 'Mock-services Helm chart version (independent of Git ref)' "$MOCK_CHART_VERSION" MOCK_CHART_VERSION;
  log "Selected git refs: eSignet=$ESIGNET_REF, mock=$MOCK_REF";
  log "Selected chart versions: eSignet=$ESIGNET_CHART_VERSION, mock=$MOCK_CHART_VERSION";
}
clone_sources(){
  need git; clone_one "$ESIGNET_DIR" "$ESIGNET_GIT_URL" "$ESIGNET_REF";
  clone_one "$MOCK_DIR" "$MOCK_GIT_URL" "$MOCK_REF";
}

# Probe existing DBs without printing credentials. Requires Bitnami PostgreSQL's pod env.
# No DB changes are made here.
db_exists(){ local name="$1" result;
  result="$(kubectl -n postgres exec "$POSTGRES_POD" -- sh -ec '
    export PGPASSWORD="${POSTGRES_POSTGRES_PASSWORD:-${POSTGRES_PASSWORD:-}}"
    test -n "$PGPASSWORD" || { echo "Postgres password env missing" >&2; exit 12; }
    psql -h 127.0.0.1 -U postgres -d postgres -v ON_ERROR_STOP=1 -Atc "SELECT datname FROM pg_database"
  ' 2>/dev/null)" || die "Cannot inspect PostgreSQL databases; verify $POSTGRES_POD and its credentials before DB init";
  printf '%s\n' "$result" | grep -Fxq "$name";
}
# Chart initializers re-run their SQL from the selected Git ref (not develop/release branches).
# Upstream deploy.sh drops DB/roles. Never run on an existing database.
init_db(){ local db="$1" repo="$2" release="$3" chartver="$4" dir="$5" ref="$6" url="$7";
  local values="$dir/db_scripts/init_values.yaml" secretpw tmp dstate;
  [[ -s "$values" ]] || die "Missing $values";
  dstate="$(helm_state esignet "$release")";
  if db_exists "$db"; then
    if [[ "$dstate" == deployed ]]; then
      log "Database $db and release esignet/$release exist; skipping"; return
    fi
    if [[ "$dstate" == absent ]] &&
       [[ "$db" == mosip_esignet || "$db" == mosip_mockidentitysystem ]] &&
       [[ "$(helm_state postgres postgres-init)" == deployed ]]; then
      case "$db" in
        mosip_esignet) expected_schema=esignet ;;
        mosip_mockidentitysystem) expected_schema=mockidentitysystem ;;
      esac
      log "Existing $db detected; shared postgres/postgres-init is deployed"
      confirm "Verify existing $db schema $expected_schema is initialized and approve reuse" "REUSE_${db}"
      log "Reusing $db without executing database initialization"
      return
    fi
    die "Database $db already exists but Helm release $release is $dstate. Refusing destructive initialization"
  fi
  [[ "$dstate" == absent ]] || die "Database $db not found but Helm release $release is $dstate; reconcile manually";
  if [[ "$ALLOW_DB_INIT" != YES ]]; then
    confirm "Database $db is absent. Confirm review of upstream SQL and permit first-time database initialization" ALLOW_NEW_DB_INIT;
    ALLOW_DB_INIT=YES;
  fi
  log "CAUTION: upstream DB script for $db includes DROP DATABASE and DROP ROLE. Refusing unless typed acknowledgement";
  confirm "Authorize new initialization ONLY for $db using $ref?" "INIT_${db}";
  kubectl -n postgres get secret db-common-secrets >/dev/null || die 'Missing postgres/db-common-secrets';
  copy_secret postgres-postgresql postgres esignet;
  tmp="$(mktemp)"; chmod 600 "$tmp"; PRIVATE_TMP+=("$tmp");
  # The chart reads this dbuserPassword from values. Keep secret out of command line, logs and rendered previews.
  secretpw="$(kubectl -n postgres get secret db-common-secrets -o jsonpath='{.data.db-dbuser-password}' | base64 -d)";
  [[ -n "$secretpw" ]] || { rm -f "$tmp"; die 'Empty dbuserPassword'; };
  printf '%s' "$secretpw" | python3 -c 'import json,sys; print(json.dumps({"dbUserPasswords":{"dbuserPassword":sys.stdin.read()}}))' > "$tmp";
  unset secretpw;
  log "Installing DB initializer Helm release esignet/$release (new DB only)";
  if ! helm -n esignet install "$release" mosip/postgres-init --version "$chartver" \
    -f "$values" -f "$tmp" \
    --set-string "databases.${db}.host=$POSTGRES_HOST" \
    --set-string "databases.${db}.repoUrl=$url" \
    --set-string "databases.${db}.branch=$ref" \
    --wait --wait-for-jobs --timeout 30m; then
      rm -f "$tmp"; die "Database initializer $release failed; inspect Jobs before retrying";
  fi
  rm -f "$tmp";
  db_exists "$db" || die "Initializer finished but database $db not found";
  log "$db initialized";
}
init_databases(){
  ensure_namespace esignet;
  kubectl -n postgres get pod "$POSTGRES_POD" >/dev/null || die "PostgreSQL pod missing: $POSTGRES_POD";
  init_db mosip_esignet esignet postgres-init-esignet 12.0.1 "$ESIGNET_DIR" "$ESIGNET_REF" "$ESIGNET_GIT_URL";
  init_db mosip_mockidentitysystem mock postgres-init-mockidentitysystem 12.0.1-B4 "$MOCK_DIR" "$MOCK_REF" "$MOCK_GIT_URL";
}

ensure_host(){ local key="$1" candidate="$2" var="$3" present patch;
  present="$(kubectl -n "$GLOBAL_NS" get cm global -o "jsonpath={.data.$key}" 2>/dev/null || true)";
  if [[ -z "$candidate" ]]; then candidate="$present"; fi
  if [[ -z "$candidate" ]]; then ask "Hostname $key (DNS, no scheme)" '' candidate; fi
  [[ "$candidate" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*[a-zA-Z0-9]$ && "$candidate" == *.* ]] || die "Invalid host for $key: $candidate";
  if [[ -n "$present" && "$present" != "$candidate" ]]; then
    die "Existing $GLOBAL_NS/global $key=$present disagrees with $candidate; reconcile separately";
  fi
  patch="$(python3 -c 'import json,sys;print(json.dumps({"data":{sys.argv[1]:sys.argv[2]}}))' "$key" "$candidate")";
  kubectl -n "$GLOBAL_NS" patch cm global --type merge -p "$patch" >/dev/null;
  copy_cm global "$GLOBAL_NS" config-server;
  kubectl -n config-server patch cm global --type merge -p "$patch" >/dev/null;
  printf -v "$var" '%s' "$candidate";
}
secret_literal(){ local ns="$1" secret="$2" key1="$3" val1="$4" key2="$5" val2="$6";
  if kubectl -n "$ns" get secret "$secret" >/dev/null 2>&1; then
    log "Preserving existing $ns/$secret (verify credentials independently)"; return;
  fi
  kubectl -n "$ns" create secret generic "$secret" --from-literal="$key1=$val1" --from-literal="$key2=$val2" >/dev/null;
}
secret_file(){ local ns="$1" secret="$2" filename="$3" source="$4" tmp;
  if kubectl -n "$ns" get secret "$secret" >/dev/null 2>&1; then
    log "Preserving existing $ns/$secret"; return; fi
  [[ -r "$source" ]] || die "Missing private key file $source";
  tmp="$(mktemp -d)"; chmod 700 "$tmp"; PRIVATE_TMP+=("$tmp");
  # Reproduce upstream escaped-newline file encoding for these two chart secrets.
  python3 - "$source" "$tmp/$filename" <<'PY'
import pathlib,sys
s=pathlib.Path(sys.argv[1]).read_text().replace("'", "").replace("\n", "\\n")
pathlib.Path(sys.argv[2]).write_text(s)
PY
  chmod 600 "$tmp/$filename";
  kubectl -n "$ns" create secret generic "$secret" --from-file="$filename=$tmp/$filename" >/dev/null;
  rm -rf "$tmp";
}

# Bitnami Redis uses the same image.* keys for master and replica containers.
# For an existing release, --reuse-values retains auth, architecture, persistence,
# resources and other operator-supplied values. No Secret/PVC deletion occurs.
prepare_redis(){
  local state current_chart current_version desired_image
  desired_image="${REDIS_IMAGE_REGISTRY}/${REDIS_IMAGE_REPOSITORY}:${REDIS_IMAGE_TAG}"
  if [[ "$RUN_REDIS" != YES ]]; then
    installed redis redis || die 'RUN_REDIS=NO but redis/redis Helm release missing'
    log "RUN_REDIS=NO: not changing Redis image; requested image is $desired_image"
  else
    ensure_namespace redis
    kubectl label namespace redis istio-injection=enabled --overwrite >/dev/null
    state="$(helm_state redis redis)"
    case "$state" in
      absent)
        log "Installing Redis master and replica with $desired_image"
        helm -n redis install redis bitnami/redis --version "$REDIS_CHART_VERSION" \
          --set-string "image.registry=$REDIS_IMAGE_REGISTRY" \
          --set-string "image.repository=$REDIS_IMAGE_REPOSITORY" \
          --set-string "image.tag=$REDIS_IMAGE_TAG" \
          --wait --timeout "$HELM_TIMEOUT" || die 'Redis installation failed'
        ;;
      deployed)
        # Upgrade only the existing Bitnami Redis chart. Avoid switching an
        # unrelated chart or overwriting authentication/persistence settings.
        current_chart="$(helm -n redis list -f '^redis$' -o json | python3 -c 'import json,sys; a=json.load(sys.stdin); print(a[0].get("chart", "") if a else "")')"
        [[ "$current_chart" == redis-* ]] || die "Unexpected existing Redis chart: $current_chart. Manual review required"
        current_version="${current_chart#redis-}"
        log "Upgrading redis/redis image to $desired_image using chart $current_version and --reuse-values"
        helm -n redis upgrade redis bitnami/redis --version "$current_version" \
          --reuse-values \
          --set-string "image.registry=$REDIS_IMAGE_REGISTRY" \
          --set-string "image.repository=$REDIS_IMAGE_REPOSITORY" \
          --set-string "image.tag=$REDIS_IMAGE_TAG" \
          --wait --timeout "$HELM_TIMEOUT" || die 'Redis upgrade failed; inspect Helm history and pods'
        ;;
      *) die "Redis Helm release status is $state; resolve it before modifying the image" ;;
    esac
    log 'Redis workload container images:'
    kubectl -n redis get statefulsets -o jsonpath='{range .items[*]}{.metadata.name}{" => "}{range .spec.template.spec.containers[*]}{.name}{"="}{.image}{" "}{end}{"\n"}{end}'
  fi
  copy_secret redis redis config-server
  set_from_secret config-server redis redis-password SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_
}

prepare_soft_hsm(){
  ensure_namespace softhsm;
  kubectl label namespace softhsm istio-injection=enabled --overwrite >/dev/null;
  install_chart softhsm softhsm-esignet mosip/softhsm 12.0.1 -f "$ESIGNET_DIR/helm/softhsm-values.yaml";
  install_chart softhsm softhsm-mock-identity-system mosip/softhsm 12.0.1-B2 -f "$MOCK_DIR/helm/softhsm-values.yaml";
  copy_secret softhsm-esignet softhsm config-server;
  copy_secret softhsm-mock-identity-system softhsm config-server;
  set_from_secret config-server softhsm-esignet security-pin SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_SOFTHSM_ESIGNET_;
  set_from_secret config-server softhsm-mock-identity-system security-pin SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_SOFTHSM_MOCK_IDENTITY_SYSTEM_;
}
prepare_keycloak(){
  [[ "$RUN_KEYCLOAK_INIT" == YES ]] || { log 'Skipping Keycloak initialization at explicit operator request'; return; };
  for cm in keycloak-host keycloak-env-vars; do copy_cm "$cm" keycloak esignet; done;
  copy_secret keycloak keycloak esignet;
  local release=esignet-keycloak-init tmp a b;
  if installed esignet "$release"; then return; fi
  kubectl -n keycloak get secret keycloak-client-secrets >/dev/null || die 'Missing keycloak/keycloak-client-secrets';
  a="$(kubectl -n keycloak get secret keycloak-client-secrets -o jsonpath='{.data.mosip_pms_client_secret}' | base64 -d)";
  b="$(kubectl -n keycloak get secret keycloak-client-secrets -o jsonpath='{.data.mpartner_default_auth_secret}' | base64 -d)";
  [[ -n "$a" && -n "$b" ]] || die 'Missing mosip_pms_client_secret or mpartner_default_auth_secret';
  tmp="$(mktemp)"; chmod 600 "$tmp"; PRIVATE_TMP+=("$tmp");
  printf '%s\0%s\0' "$a" "$b" | python3 -c 'import json,sys; a,b,_=sys.stdin.buffer.read().split(b"\x00"); print(json.dumps({"clientSecrets":[{"name":"mosip_pms_client_secret","secret":a.decode()},{"name":"mpartner_default_auth_secret","secret":b.decode()}]}))' > "$tmp"
  unset a b;
  if ! install_chart esignet "$release" mosip/keycloak-init 12.0.1 -f "$ESIGNET_DIR/helm/esignet/keycloak-init-values.yaml" -f "$tmp"; then
    rm -f "$tmp"; die 'Keycloak init failed'; fi
  rm -f "$tmp";
}
prepare_captcha(){
  local site="${ESIGNET_CAPTCHA_SITE_KEY:-}" secret="${ESIGNET_CAPTCHA_SECRET_KEY:-}";
  if ! kubectl -n esignet get secret esignet-captcha >/dev/null 2>&1; then
    [[ -n "$site" ]] || { [[ -t 0 ]] || die 'Set ESIGNET_CAPTCHA_SITE_KEY'; read -r -p "reCAPTCHA site key for $ESIGNET_HOST: " site; };
    [[ -n "$secret" ]] || { [[ -t 0 ]] || die 'Set ESIGNET_CAPTCHA_SECRET_KEY'; read -r -s -p "reCAPTCHA secret key for $ESIGNET_HOST: " secret; echo; };
    [[ -n "$site" && -n "$secret" ]] || die 'Captcha site and secret key required';
    secret_literal esignet esignet-captcha esignet-captcha-site-key "$site" esignet-captcha-secret-key "$secret";
  fi
  if ! kubectl -n esignet get secret esignet-misp-onboarder-key >/dev/null 2>&1; then
    log 'Creating upstream development placeholder MISP key (not valid for production)';
    kubectl -n esignet create secret generic esignet-misp-onboarder-key --from-literal='mosip-esignet-misp-key=' >/dev/null;
  fi
  copy_secret esignet-captcha esignet config-server;
  copy_secret esignet-misp-onboarder-key esignet config-server;
  set_from_secret config-server esignet-captcha esignet-captcha-site-key SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_;
  set_from_secret config-server esignet-captcha esignet-captcha-secret-key SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_;
  set_from_secret config-server esignet-misp-onboarder-key mosip-esignet-misp-key SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_;
}
prepare_configmaps(){
  copy_cm global "$GLOBAL_NS" esignet;
  # Retain other settings in an existing esignet/global, but keep this host in sync.
  kubectl -n esignet patch cm global --type merge -p "$(python3 -c 'import json,sys;print(json.dumps({"data":{"mosip-esignet-host":sys.argv[1]}}))' "$ESIGNET_HOST")" >/dev/null;
  copy_cm artifactory-share artifactory esignet;
  copy_cm config-server-share config-server esignet;
  copy_cm softhsm-esignet-share softhsm esignet;
  copy_cm softhsm-mock-identity-system-share softhsm esignet;
  set_from_cm global mosip-esignet-host SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_;
  if [[ "$RUN_KEYCLOAK_INIT" == YES ]]; then
    copy_secret keycloak-client-secrets keycloak config-server;
    set_from_secret config-server keycloak-client-secrets mosip_pms_client_secret SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_;
    set_from_secret config-server keycloak-client-secrets mpartner_default_auth_secret SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_;
  fi
  log 'Restarting config-server to load newly copied eSignet overrides';
  kubectl -n config-server rollout restart deployment/config-server >/dev/null;
  kubectl -n config-server rollout status deployment/config-server --timeout=900s;
}
ensure_deployment_ready(){ local ns="$1" release="$2" name="${3:-$2}";
  kubectl -n "$ns" rollout status "deployment/$name" --timeout=900s ||
    die "Deployment $ns/$name not ready; inspect pods, events and logs";
}
install_esignet(){
  local insecure=(); [[ "$ESIGNET_TLS" == n ]] && insecure=(--set enable_insecure=true);
  install_chart esignet esignet mosip/esignet "$ESIGNET_CHART_VERSION" \
    --set metrics.serviceMonitor.enabled=false "${insecure[@]}";
  ensure_deployment_ready esignet esignet;
  # OIDC UI requires a local values file and host from global ConfigMap.
  # OIDC configmaps were copied without destructive upstream copy_cm.sh.
  install_chart esignet oidc-ui mosip/oidc-ui "$OIDC_CHART_VERSION" \
    -f "$ESIGNET_DIR/helm/oidc-ui/values.yaml" --set-string "istio.hosts[0]=$ESIGNET_HOST";
  ensure_deployment_ready esignet oidc-ui;
}
install_mock(){
  local insecure=() esignet_scheme="https" client_private="${MOCK_CLIENT_PRIVATE_KEY_FILE:-}" jwe_private="${MOCK_JWE_PRIVATE_KEY_FILE:-}";
  if [[ "$ESIGNET_TLS" == n ]]; then insecure=(--set enable_insecure=true); esignet_scheme="http"; fi
  install_chart esignet mock-identity-system mosip/mock-identity-system "$MOCK_CHART_VERSION" \
    --set metrics.serviceMonitor.enabled=false \
    "${insecure[@]}";
  ensure_deployment_ready esignet mock-identity-system;
  if [[ "$RUN_MOCK_RP" != YES ]]; then return; fi
  ask 'Mock Relying Party UI hostname (DNS without scheme)' "$MOCK_UI_HOST" MOCK_UI_HOST;
  [[ "$MOCK_UI_HOST" == *.* && "$MOCK_UI_HOST" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*[a-zA-Z0-9]$ ]] || die 'Valid MOCK_UI_HOST required';
  if ! kubectl -n esignet get secret mock-relying-party-service-secrets >/dev/null 2>&1; then
    ask 'Path to RP client private key PEM' "$client_private" client_private;
    [[ -n "$client_private" ]] || die 'Provide MOCK_CLIENT_PRIVATE_KEY_FILE';
  fi
  if ! kubectl -n esignet get secret jwe-userinfo-service-secrets >/dev/null 2>&1; then
    ask 'Path to JWE userinfo private key PEM' "$jwe_private" jwe_private;
    [[ -n "$jwe_private" ]] || die 'Provide MOCK_JWE_PRIVATE_KEY_FILE';
  fi
  if [[ -n "$client_private" ]]; then
    secret_file esignet mock-relying-party-service-secrets client-private-key "$client_private";
  fi
  if [[ -n "$jwe_private" ]]; then
    secret_file esignet jwe-userinfo-service-secrets jwe-userinfo-private-key "$jwe_private";
  fi
  local service_url="${ESIGNET_SERVICE_URL:-http://esignet.esignet/v1/esignet}";
  install_chart esignet mock-relying-party-service mosip/mock-relying-party-service "$MOCK_CHART_VERSION" \
    --set-string "mock_relying_party_service.ESIGNET_SERVICE_URL=$service_url" \
    --set-string "mock_relying_party_service.ESIGNET_AUD_URL=${esignet_scheme}://$ESIGNET_HOST/v1/esignet/oauth/v2/token" \
    "${insecure[@]}";
  ensure_deployment_ready esignet mock-relying-party-service;
  install_chart esignet mock-relying-party-ui mosip/mock-relying-party-ui "$MOCK_CHART_VERSION" \
    -f "$MOCK_DIR/helm/mock-relying-party-ui/values.yaml" \
    --set-string "mock_relying_party_ui.mock_relying_party_ui_service_host=$MOCK_UI_HOST" \
    --set-string "mock_relying_party_ui.ESIGNET_UI_BASE_URL=${esignet_scheme}://$ESIGNET_HOST" \
    --set-string "mock_relying_party_ui.MOCK_RELYING_PARTY_SERVER_URL=${esignet_scheme}://$MOCK_UI_HOST/mock-relying-party-service" \
    --set-string "mock_relying_party_ui.REDIRECT_URI=${esignet_scheme}://$MOCK_UI_HOST/userprofile" \
    --set-string "mock_relying_party_ui.REDIRECT_URI_REGISTRATION=${esignet_scheme}://$MOCK_UI_HOST/registration" \
    --set-string "mock_relying_party_ui.SIGN_IN_BUTTON_PLUGIN_URL=${esignet_scheme}://$ESIGNET_HOST/plugins/sign-in-button-plugin.js" \
    --set-string "istio.hosts[0]=$MOCK_UI_HOST";
  ensure_deployment_ready esignet mock-relying-party-ui;
}

preflight(){
  need kubectl; need helm; need python3; need base64;
  kubectl cluster-info >/dev/null || die 'Kubernetes API unavailable';
  local ctx="$(kubectl config current-context)";
  log "Context: $ctx";
  [[ -z "${EXPECTED_CONTEXT:-}" || "$ctx" == "$EXPECTED_CONTEXT" ]] || die "Unexpected cluster context: $ctx";
  if [[ "$MODE" != --clone && "$MODE" != --status ]]; then
    kubectl -n postgres get svc postgres-postgresql >/dev/null || die 'Missing postgres/postgres-postgresql Service';
    kubectl -n config-server get deployment config-server >/dev/null || die 'Missing config-server Deployment';
    kubectl -n "$GLOBAL_NS" get configmap global >/dev/null || die "Missing $GLOBAL_NS/global ConfigMap";
  fi
}
status(){
  log 'Helm status'; helm list -n esignet -a || true; helm list -n softhsm -a || true;
  kubectl -n esignet get pods,svc,jobs 2>/dev/null || true;
  kubectl -n softhsm get pods 2>/dev/null || true;
}
deploy_components(){
  ensure_namespace esignet;
  kubectl label namespace esignet istio-injection=enabled --overwrite >/dev/null;
  ensure_host mosip-esignet-host "$ESIGNET_HOST" ESIGNET_HOST;
  [[ "$ESIGNET_TLS" == Y ]] || log 'Insecure HTTP mode selected: DEVELOPMENT ONLY';
  prepare_redis;
  prepare_soft_hsm;
  prepare_keycloak;
  prepare_captcha;
  prepare_configmaps;
  install_esignet;
  install_mock;
  status;
  log 'eSignet, OIDC UI, Mock Identity and selected RP components installed';
}

preflight
if [[ "$MODE" == --status ]]; then status; exit 0; fi
select_refs
clone_sources
if [[ "$MODE" == --clone ]]; then log 'Source clones completed; no Kubernetes changes'; exit 0; fi
helm repo add mosip https://mosip.github.io/mosip-helm --force-update >/dev/null
helm repo add bitnami https://charts.bitnami.com/bitnami --force-update >/dev/null
helm repo update >/dev/null
if [[ "$MODE" == --db-init || "$MODE" == --all ]]; then init_databases; fi
if [[ "$MODE" == --deploy || "$MODE" == --all ]]; then
  db_exists mosip_esignet || die 'mosip_esignet DB missing; run --db-init first';
  db_exists mosip_mockidentitysystem || die 'mosip_mockidentitysystem DB missing; run --db-init first';
  deploy_components;
fi
