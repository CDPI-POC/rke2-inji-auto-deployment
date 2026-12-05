#!/usr/bin/env bash
# Inji Certify 0.14.0 / Verify 0.17.0 / Mimoto 0.18.1 / Inji Web 0.14.0
# Independent, non-destructive add-on for an existing MOSIP RKE2 cluster.
set -Eeuo pipefail
umask 077
MODE="${1:---status}"
case "$MODE" in --clone|--certify-db|--db-init|--deploy|--all|--status|--repair-web|--repair-placeholders) ;; *) echo "Usage: $0 [--clone|--certify-db|--db-init|--deploy|--all|--status|--repair-web|--repair-placeholders]" >&2; exit 2;; esac
log(){ printf '[%s] %s\n' "$(date -u '+%FT%TZ')" "$*"; }
die(){ echo "ERROR: $*" >&2; exit 1; }
need(){ command -v "$1" >/dev/null || die "Missing required command: $1"; }
ask(){ local prompt="$1" default="$2" var="$3" answer; if [[ -t 0 ]]; then read -r -p "$prompt [$default]: " answer; else answer=''; fi; printf -v "$var" '%s' "${answer:-$default}"; }
confirm(){ local msg="$1" expected="$2" answer; [[ -t 0 ]] || die "Interactive confirmation required: $msg"; read -r -p "$msg (type $expected): " answer; [[ "$answer" == "$expected" ]] || die "Confirmation declined"; }
secret_prompt(){ local prompt="$1" var="$2" answer; [[ -t 0 ]] || die "Interactive secret input required for $prompt"; read -r -s -p "$prompt: " answer; echo; [[ -n "$answer" ]] || die "Empty $prompt"; printf -v "$var" '%s' "$answer"; }
TEMP_FILES=(); cleanup(){ local f; for f in "${TEMP_FILES[@]}"; do [[ -f "$f" ]] && rm -f -- "$f"; done; }; trap cleanup EXIT
mk_private(){ local var="$1" tempfile; tempfile="$(mktemp)"; TEMP_FILES+=("$tempfile"); printf -v "$var" '%s' "$tempfile"; }
need git; need kubectl; need helm; need python3
DEPLOY_USER="${DEPLOY_USER:-${SUDO_USER:-mosipuser}}"
DEPLOY_HOME="${DEPLOY_HOME:-$(getent passwd "$DEPLOY_USER" | cut -d: -f6)}"
[[ -n "$DEPLOY_HOME" && -d "$DEPLOY_HOME" ]] || die "No valid home for $DEPLOY_USER; set DEPLOY_USER and DEPLOY_HOME"
SOURCES="${INJI_SOURCES_DIR:-$DEPLOY_HOME/inji-sources}"
[[ "$SOURCES" == /* && "$SOURCES" != / ]] || die 'INJI_SOURCES_DIR must be absolute'
[[ "$SOURCES" == "$DEPLOY_HOME"/* ]] || die 'Clones must be placed beneath the deploy user home'
EXPECTED_CONTEXT="${EXPECTED_CONTEXT:-}"
CERTIFY_REF="${CERTIFY_REF:-v0.14.0}"
VERIFY_REF="${VERIFY_REF:-v0.17.0}"
MIMOTO_REF="${MIMOTO_REF:-v0.18.1}"
WEB_REF="${WEB_REF:-v0.14.0}"
CERTIFY_CHART="${CERTIFY_CHART:-0.14.0}"
VERIFY_CHART="${VERIFY_CHART:-0.17.0}"
MIMOTO_CHART="${MIMOTO_CHART:-0.18.1}"
WEB_CHART="${WEB_CHART:-0.14.0}"
DATASHARE_CHART="${DATASHARE_CHART:-1.3.0-beta.2}"
POSTGRES_INIT_CHART="${POSTGRES_INIT_CHART:-0.0.1-develop}"
SOFTHSM_CERTIFY_CHART="${SOFTHSM_CERTIFY_CHART:-1.3.0}"
MIMOTO_KEYGEN_CHART="${MIMOTO_KEYGEN_CHART:-1.3.0-beta.2}"
POSTGRES_HOST="${POSTGRES_HOST:-postgres-postgresql.postgres}"
POSTGRES_POD="${POSTGRES_POD:-postgres-postgresql-0}"
POSTGRES_PORT="${POSTGRES_PORT:-5432}"
POSTGRES_DB_NAMESPACE="${POSTGRES_DB_NAMESPACE:-postgres}"
HELM_TIMEOUT="${HELM_TIMEOUT:-20m}"
CERTIFY_PROFILE="${CERTIFY_PROFILE:-mock-identity}"
CERTIFY_HOST="${CERTIFY_HOST:-}"
MOCK_IDENTITY_HOST="${MOCK_IDENTITY_HOST:-}"
ESIGNET_HOST="${ESIGNET_HOST:-}"
VERIFY_HOST="${VERIFY_HOST:-}"
INJIWEB_HOST="${INJIWEB_HOST:-}"
DATASHARE_HOST="${DATASHARE_HOST:-}"
VALID_TLS="${VALID_TLS:-Y}"
VP_SUBMISSION_SUPPORTED="${VP_SUBMISSION_SUPPORTED:-true}"
GOOGLE_CLIENT_ID="${GOOGLE_CLIENT_ID:-}"
GOOGLE_CLIENT_SECRET="${GOOGLE_CLIENT_SECRET:-}"

safe_ref(){ [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && "$1" != *..* ]] || die "Unsafe Git branch/tag: $1"; }
select_versions(){
  ask 'Inji Certify Git branch/tag' "$CERTIFY_REF" CERTIFY_REF
  ask 'Inji Verify Git branch/tag' "$VERIFY_REF" VERIFY_REF
  ask 'Mimoto Git branch/tag' "$MIMOTO_REF" MIMOTO_REF
  ask 'Inji Web Git branch/tag' "$WEB_REF" WEB_REF
  local ref; for ref in "$CERTIFY_REF" "$VERIFY_REF" "$MIMOTO_REF" "$WEB_REF"; do safe_ref "$ref"; done
  ask 'Certify Helm chart version (independent of branch)' "$CERTIFY_CHART" CERTIFY_CHART
  ask 'Verify Helm chart version (independent of branch)' "$VERIFY_CHART" VERIFY_CHART
  ask 'Mimoto Helm chart version (independent of branch)' "$MIMOTO_CHART" MIMOTO_CHART
  ask 'Inji Web Helm chart version (independent of branch)' "$WEB_CHART" WEB_CHART
  ask 'Datashare chart version' "$DATASHARE_CHART" DATASHARE_CHART
  log "Refs: Certify=$CERTIFY_REF Verify=$VERIFY_REF Mimoto=$MIMOTO_REF Web=$WEB_REF"
}
select_postgres(){
  ask 'PostgreSQL host (DNS name or IP)' "$POSTGRES_HOST" POSTGRES_HOST
  ask 'PostgreSQL port' "$POSTGRES_PORT" POSTGRES_PORT
  [[ -n "$POSTGRES_HOST" && "$POSTGRES_HOST" != *[[:space:]]* ]] || die 'Invalid PostgreSQL host'
  [[ "$POSTGRES_PORT" =~ ^[0-9]+$ ]] || die 'PostgreSQL port must be numeric'
  (( 10#$POSTGRES_PORT >= 1 && 10#$POSTGRES_PORT <= 65535 )) || die 'PostgreSQL port must be 1-65535'
  log "PostgreSQL target: ${POSTGRES_HOST}:${POSTGRES_PORT}"
}
run_git(){ if [[ "$(id -u)" == 0 && "$DEPLOY_USER" != root ]]; then runuser -u "$DEPLOY_USER" -- git "$@"; else git "$@"; fi; }
clone_repo(){
  local repo="$1" ref="$2" path="$3" actual
  local url="https://github.com/inji/${repo}.git"
  [[ "$path" == "$SOURCES"/* ]] || die 'Unexpected clone path'
  mkdir -p "$(dirname "$path")"
  if [[ "$(id -u)" == 0 && "$DEPLOY_USER" != root ]]; then
    chown "$DEPLOY_USER" "$SOURCES"
    chown -R "$DEPLOY_USER" "$(dirname "$path")"
  fi
  if [[ -e "$path" && ! -d "$path/.git" ]]; then die "Not a Git clone: $path"; fi
  if [[ ! -d "$path/.git" ]]; then
    log "Cloning $url ref=$ref into $path"
    run_git clone --depth 1 --branch "$ref" "$url" "$path"
  else
    [[ "$(run_git -C "$path" remote get-url origin)" == "$url" ]] || die "Wrong Git origin: $path"
    [[ -z "$(run_git -C "$path" status --porcelain)" ]] || die "Uncommitted edits in $path; preserve and fix manually"
    actual="$(run_git -C "$path" symbolic-ref -q --short HEAD || true)"
    if [[ "$actual" != "$ref" ]]; then
      # For tags, a clone is detached. Check the fetched tag SHA instead.
      local tagged; tagged="$(run_git -C "$path" rev-parse -q --verify "refs/tags/$ref^{commit}" 2>/dev/null || true)"
      [[ -n "$tagged" && "$(run_git -C "$path" rev-parse HEAD)" == "$tagged" ]] || die "Existing $path is not at selected $ref; use a different directory"
    fi
    log "Preserving existing clone $path"
  fi
}
repo_path(){ local ref="${2//\//__}"; printf '%s/%s/%s' "$SOURCES" "$1" "$ref"; }
clone_all(){
  clone_repo inji-certify "$CERTIFY_REF" "$(repo_path inji-certify "$CERTIFY_REF")"
  clone_repo inji-verify "$VERIFY_REF" "$(repo_path inji-verify "$VERIFY_REF")"
  clone_repo mimoto "$MIMOTO_REF" "$(repo_path mimoto "$MIMOTO_REF")"
  clone_repo inji-web "$WEB_REF" "$(repo_path inji-web "$WEB_REF")"
  [[ -f "$(repo_path inji-certify "$CERTIFY_REF")/db_scripts/init_values.yaml" ]] || die 'Certify DB values missing in selected ref'
  [[ -f "$(repo_path inji-verify "$VERIFY_REF")/deploy/install-all.sh" ]] || die 'Verify deploy scripts missing in selected ref'
  [[ -f "$(repo_path mimoto "$MIMOTO_REF")/deploy/mimoto/values.yaml" ]] || die 'Mimoto values missing in selected ref'
  [[ -f "$(repo_path inji-web "$WEB_REF")/deploy/inji-web/datashare-values.yaml" ]] || die 'Inji Web values missing in selected ref'
}
kube_preflight(){
  kubectl cluster-info >/dev/null || die 'Kubernetes API unavailable'
  local ctx; ctx="$(kubectl config current-context)"
  log "Kubernetes context: $ctx"
  [[ -z "$EXPECTED_CONTEXT" || "$ctx" == "$EXPECTED_CONTEXT" ]] || die "Wrong Kubernetes context: $ctx"
  
  kubectl -n postgres get secret postgres-postgresql >/dev/null || die 'Missing postgres admin secret in postgres namespace'
  kubectl -n postgres get secret db-common-secrets >/dev/null || die 'Missing postgres db-common-secrets'
  kubectl -n config-server get deployment config-server >/dev/null || die 'Config Server missing'
  kubectl -n config-server get configmap inji-stack-config >/dev/null || die 'Missing config-server/inji-stack-config; configure common Inji hosts first'
}
helm_repos(){
  helm repo list -o yaml | grep -q 'https://mosip.github.io/mosip-helm' || helm repo add mosip https://mosip.github.io/mosip-helm
  helm repo list -o yaml | grep -q 'https://inji.github.io/helm' || helm repo add inji https://inji.github.io/helm
  helm repo update
}
ns(){ kubectl create namespace "$1" --dry-run=client -o yaml | kubectl apply -f - >/dev/null; }
state(){ local payload; payload="$(helm -n "$1" status "$2" -o json 2>/dev/null || true)"; if [[ -z "$payload" ]]; then echo absent; else printf %s "$payload" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("info",{}).get("status","unknown"))'; fi; }
install_chart(){
  local namespace="$1" release="$2" chart="$3" version="$4" status rendered
  shift 4
  local -a flags=("$@") wait_flags=(--wait)
  case "$release" in inji-certify|inji-verify-service|inji-verify-ui|mimoto|datashare-inji|injiweb) wait_flags=();; esac
  status="$(state "$namespace" "$release")"
  case "$status" in
    deployed)
      if [[ "$release" == datashare-inji || "$release" == injiweb ]]; then
        log "Updating existing Helm release $namespace/$release with corrected configuration"
      else log "PRESERVE deployed Helm release $namespace/$release"; return 0; fi;;
    absent) ;;
    failed)
      case "$release" in
        inji-certify|inji-verify-service|inji-verify-ui|mimoto|datashare-inji|injiweb)
          confirm "Recover failed Helm release $namespace/$release using current deployment values?" RECOVER;;
        *) die "Failed infrastructure release $namespace/$release requires manual review";;
      esac;;
    *) die "Helm release $namespace/$release is $status. Manual remediation required (will not overwrite).";;
  esac
  if ! kubectl get crd servicemonitors.monitoring.coreos.com >/dev/null 2>&1; then
    mk_private rendered
    helm template "$release" "$chart" --version "$version" --namespace "$namespace" "${flags[@]}" > "$rendered" || die "Chart rendering failed: $release"
    if grep -Eq '^[[:space:]]*kind:[[:space:]]*ServiceMonitor[[:space:]]*$' "$rendered"; then
      log "ServiceMonitor CRD missing; disabling monitoring resource for $release"
      flags+=(--set metrics.serviceMonitor.enabled=false --set serviceMonitor.enabled=false)
      helm template "$release" "$chart" --version "$version" --namespace "$namespace" "${flags[@]}" > "$rendered" || die "Chart rendering failed: $release"
      if grep -Eq '^[[:space:]]*kind:[[:space:]]*ServiceMonitor[[:space:]]*$' "$rendered"; then
        die "Chart $release still renders ServiceMonitor; install Prometheus Operator CRDs or inspect chart values"
      fi
    fi
  fi
  if [[ "$status" == deployed && ( "$release" == datashare-inji || "$release" == injiweb ) ]]; then
    helm -n "$namespace" upgrade "$release" "$chart" --version "$version" --reuse-values "${wait_flags[@]}" --timeout "$HELM_TIMEOUT" "${flags[@]}"
  elif [[ "$status" == failed ]]; then
    log "Recovering $namespace/$release ($chart $version)"
    helm -n "$namespace" upgrade "$release" "$chart" --version "$version" --reset-values "${wait_flags[@]}" --timeout "$HELM_TIMEOUT" "${flags[@]}"
  else
    log "Installing $namespace/$release ($chart $version)"
    helm -n "$namespace" install "$release" "$chart" --version "$version" "${wait_flags[@]}" --timeout "$HELM_TIMEOUT" "${flags[@]}"
  fi
}
# Duplicate only if absent. Preserves existing secret/configmap data; no destructive upstream copy helpers.
copy_resource(){
  local kind="$1" name="$2" source="$3" dest="$4" target="${5:-$2}" existing payload
  existing=$(kubectl -n "$dest" get "$kind" "$target" --ignore-not-found -o name) || die "Cannot inspect $dest/$kind/$target"
  if [[ -n "$existing" ]]; then log "PRESERVE $dest/$kind/$target"; return; fi
  mk_private payload
  kubectl -n "$source" get "$kind" "$name" -o json > "$payload" || die "Required source $source/$kind/$name unavailable; reconcile before copying"
  log "Copying $source/$kind/$name to $dest/$target"
  python3 -c 'import json,sys; d=json.load(sys.stdin); out={"apiVersion":"v1","kind":sys.argv[1],"metadata":{"name":sys.argv[2],"namespace":sys.argv[3]}}; out.update({k:d[k] for k in ("data","binaryData","type","immutable") if k in d}); print(json.dumps(out))' "$kind" "$target" "$dest" < "$payload" | kubectl create -f - >/dev/null
}
ensure_mimoto_redis_config(){
  local existing host port svc svcport
  existing=$(kubectl -n injiweb get cm redis-config --ignore-not-found -o name) || die 'Cannot inspect Mimoto Redis ConfigMap'
  if [[ -z "$existing" ]]; then
    existing=$(kubectl -n redis get cm redis-config --ignore-not-found -o name) || die 'Cannot inspect source Redis ConfigMap'
    if [[ -n "$existing" ]]; then
      copy_cm redis-config redis injiweb
    else
      log 'Legacy redis-config missing; discovering Bitnami Redis primary service'
      kubectl -n redis get svc
      svc=redis-master
      ask 'Redis writable service name in redis namespace' "$svc" svc
      svcport=$(kubectl -n redis get svc "$svc" -o json | python3 -c 'import json,sys; p=json.load(sys.stdin)["spec"]["ports"]; r=[x["port"] for x in p if x.get("name") in ("redis","tcp-redis")]; print(r[0] if len(r)==1 else p[0]["port"] if len(p)==1 else "")') || die 'Redis service lookup failed'
      ask 'Redis service port' "$svcport" port
      [[ "$port" =~ ^[0-9]+$ ]] || die 'Invalid Redis port'
      kubectl -n redis get svc "$svc" -o json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d["spec"].get("clusterIP") not in (None,"None") and any(str(p["port"])==sys.argv[1] for p in d["spec"]["ports"]) else 1)' "$port" || die 'Redis service/port invalid or headless'
      host="$svc.redis.svc.cluster.local"
      confirm "Create Mimoto Redis ConfigMap for writable endpoint $host:$port?" YES
      kubectl -n injiweb create cm redis-config --from-literal="redis-host=$host" --from-literal="redis-port=$port" >/dev/null
    fi
  fi
  host=$(kubectl -n injiweb get cm redis-config -o jsonpath='{.data.redis-host}')
  port=$(kubectl -n injiweb get cm redis-config -o jsonpath='{.data.redis-port}')
  [[ -n "$host" && "$port" =~ ^[0-9]+$ ]] || die 'injiweb/redis-config missing valid redis-host or redis-port; review existing ConfigMap'
  log "Mimoto Redis endpoint: $host:$port"
}
copy_cm(){ copy_resource ConfigMap "$@"; }
copy_secret(){ copy_resource Secret "$@"; }
# Copy source config namespace Secrets only with explicit confirmation. Existing
# destination Secrets are never overwritten; Kubernetes SA tokens and Helm
# release records are not portable application credentials.
copy_all_config_secrets(){
  local source="${INJI_CONFIG_SECRET_SOURCE:-config-server}" dest name typ total=0
  local -a targets=(inji-certify injiverify mimoto injiweb)
  kubectl get namespace "$source" >/dev/null 2>&1 || die "Source namespace $source does not exist"
  log "Config Secret propagation: source=$source targets=${targets[*]} (injiverify is the actual Verify namespace)"
  confirm "Copy all eligible Secrets from $source to ${targets[*]}? This grants target namespaces access to these credentials" COPY_CONFIG_SECRETS
  for dest in "${targets[@]}"; do
    ns "$dest"
    while IFS=$'\t' read -r name typ; do
      [[ -n "$name" ]] || continue
      case "$typ" in kubernetes.io/service-account-token|helm.sh/release.v1)
        log "SKIP nonportable $source/$name ($typ)"; continue;; esac
      if kubectl -n "$dest" get secret "$name" >/dev/null 2>&1; then
        log "PRESERVE $dest/Secret/$name"; continue
      fi
      copy_secret "$name" "$source" "$dest"
      ((total+=1))
    done < <(kubectl -n "$source" get secrets -o json | python3 -c 'import json,sys; d=json.load(sys.stdin); [print(x["metadata"]["name"]+"\t"+x.get("type","Opaque")) for x in d.get("items",[])]')
  done
  log "Config Secret propagation complete: $total newly copied Secrets"
}
patch_cm_key(){ local ns_="$1" cm="$2" key="$3" value="$4" payload
  payload="$(python3 -c 'import json,sys; print(json.dumps({"data":{sys.argv[1]:sys.argv[2]}}))' "$key" "$value")"
  kubectl -n "$ns_" patch configmap "$cm" --type merge -p "$payload" >/dev/null
}
put_host(){ local key="$1" val="$2" prefix="$3";
  [[ "$val" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*[a-zA-Z0-9]$ && "$val" == *.* ]] || die "Invalid domain for $key: $val"
  patch_cm_key config-server inji-stack-config "$key" "$val"
  if kubectl -n default get configmap inji-stack-config >/dev/null 2>&1; then patch_cm_key default inji-stack-config "$key" "$val";
  else copy_cm inji-stack-config config-server default; fi
  kubectl -n config-server set env deployment/config-server --from=configmap/inji-stack-config --keys="$key" --prefix="$prefix" >/dev/null
}
get_host(){ kubectl -n config-server get configmap inji-stack-config -o "jsonpath={.data.$1}" 2>/dev/null || true; }
require_host(){ local label="$1" key="$2" var="$3" existing; existing="$(get_host "$key")"; local def="${!var:-$existing}"; ask "$label" "$def" "$var"; [[ -n "${!var}" ]] || die "Missing hostname for $label"; }
config_rollout(){ kubectl -n config-server rollout status deployment/config-server --timeout=600s >/dev/null; }
# Ask for required Spring placeholders before Helm deployment. For additional
# placeholders discovered in failed pod logs, use --repair-placeholders.
placeholder_env_name(){
  local key="$1"
  [[ "$key" =~ ^[A-Za-z][A-Za-z0-9_.-]*$ ]] || die "Unsafe placeholder name: $key"
  printf '%s' "$key" | tr '[:lower:].-' '[:upper:]__'
}
configure_placeholder(){
  local key="$1" value="$2" envkey
  envkey="$(placeholder_env_name "$key")"
  # Config Server deployment overrides are consumed by the MOSIP Config Server.
  # Also inject directly into existing Inji deployments to ensure Spring sees it.
  kubectl -n config-server set env deployment/config-server "SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_${envkey}=$value" >/dev/null
  local ns_ dep
  for ns_ in inji-certify injiverify injiweb mimoto; do
    kubectl get namespace "$ns_" >/dev/null 2>&1 || continue
    while IFS= read -r dep; do
      [[ -n "$dep" ]] || continue
      kubectl -n "$ns_" set env "$dep" "${envkey}=$value" >/dev/null
    done < <(kubectl -n "$ns_" get deployments -o name)
  done
  log "Configured placeholder $key (value hidden)"
}
ensure_certify_host_placeholder(){
  local value="${CERTIFY_HOST:-}" existing
  existing="$(kubectl -n config-server get deployment config-server -o json | python3 -c 'import json,sys; x=json.load(sys.stdin); e=x["spec"]["template"]["spec"]["containers"][0].get("env",[]); print(next((v.get("value","") for v in e if v.get("name")=="SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_MOSIP_INJICERTIFY_HOST"),""))')"
  [[ -n "$value" ]] || value="$existing"
  if [[ -z "$value" ]]; then
    [[ -t 0 ]] || die 'Missing mosip.injicertify.host; interactive value required'
    read -r -p 'Missing mosip.injicertify.host - enter Inji Certify hostname: ' value
  fi
  [[ -n "$value" && "$value" != *[[:space:]]* ]] || die 'Invalid mosip.injicertify.host'
  configure_placeholder mosip.injicertify.host "$value"
  config_rollout
}
# Inspect only current ReplicaSet pods, including previous crash logs.
missing_for_deployment(){
  local namespace="$1" deployment="$2" pods pod container previous
  pods=$(kubectl -n "$namespace" get rs,pods -o json | python3 -c '
import json,sys
items=json.load(sys.stdin)["items"]; name=sys.argv[1]
rs=[x for x in items if x["kind"]=="ReplicaSet" and any(o.get("kind")=="Deployment" and o.get("name")==name for o in x["metadata"].get("ownerReferences",[]))]
if rs:
 r=max(rs,key=lambda x:int(x["metadata"].get("annotations",{}).get("deployment.kubernetes.io/revision","0")))
 for p in items:
  if p["kind"]=="Pod" and not p["metadata"].get("deletionTimestamp") and any(o.get("uid")==r["metadata"]["uid"] for o in p["metadata"].get("ownerReferences",[])):
   for c in p["spec"].get("containers",[]):
    if c["name"]!="istio-proxy": print(p["metadata"]["name"],c["name"])
' "$deployment") || return 1
  while read -r pod container; do
    [[ -n "$pod" && -n "$container" ]] || continue
    for previous in current previous; do
      local -a args=(); [[ "$previous" == previous ]] && args=(--previous)
      kubectl -n "$namespace" logs "$pod" -c "$container" --tail=500 "${args[@]}" 2>/dev/null || true
    done
  done <<< "$pods" | grep -oE "Could not resolve placeholder '[A-Za-z][A-Za-z0-9_.-]*'" | cut -d"'" -f2 | sort -u || true
}
apply_missing_placeholder(){
  local namespace="$1" deployment="$2" key="$3" value envkey payload secret
  envkey=$(placeholder_env_name "$key")
  if [[ "$key" == PARTNER_POLICY && "$namespace" == injiweb && "$deployment" == datashare-inji ]]; then
    die "PARTNER_POLICY is repository-managed; verify Datashare Config Client startup logs and remote property sources (no manual override)"
  fi
  [[ -t 0 ]] || die "Missing $key in $namespace/$deployment; interactive input required"
  if [[ "$key" == injiweb.host ]]; then
    require_host 'Inji Web hostname (without https://)' injiweb-host INJIWEB_HOST
    put_host injiweb-host "$INJIWEB_HOST" SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_
    config_rollout
    value="$INJIWEB_HOST"
  elif [[ "$key" == mosip.inji.datashare.host ]]; then
    configure_datashare_host
    value="$DATASHARE_HOST"
  elif [[ "$key" == PARTNER_POLICY ]]; then
    log "Datashare requires the configured partner policy; no default is assumed"
    secret_prompt "Enter valid PARTNER_POLICY (exact configured policy format; input hidden)" value
  else
    secret_prompt "Missing Spring placeholder $key in $namespace/$deployment (input hidden)" value
  fi
  # Store values in a scoped Secret, not plaintext deployment environment or logs.
  secret="placeholder-$(printf '%s' "$deployment/$envkey" | sha256sum | cut -c1-24)"
  if [[ "$key" == PARTNER_POLICY && "$namespace" == injiweb && "$deployment" == *datashare* ]]; then secret=inji-datashare-partner-policy; fi
  mk_private payload
  printf '%s' "$value" | python3 -c 'import sys,json,base64; print(json.dumps({"apiVersion":"v1","kind":"Secret","metadata":{"name":sys.argv[1]},"type":"Opaque","data":{sys.argv[2]:base64.b64encode(sys.stdin.buffer.read()).decode()}}))' "$secret" "$envkey" > "$payload"
  kubectl -n "$namespace" apply --server-side -f "$payload" >/dev/null || die "Cannot save placeholder $key"
  rm -f "$payload"
  kubectl -n "$namespace" set env "deployment/$deployment" --from="secret/$secret" --keys="$envkey" >/dev/null || die "Cannot apply placeholder $key"
  log "Configured $key for $namespace/$deployment (value hidden)"
}
rollout_with_placeholders(){
  local namespace="$1" deployment="${2#deployment/}" key missing deadline=$((SECONDS+900)) repairs=0
  deployment="${deployment#deployment.apps/}"
  local -A attempted=()
  while (( SECONDS < deadline )); do
    if kubectl -n "$namespace" rollout status "deployment/$deployment" --timeout=15s >/dev/null 2>&1; then
      log "Ready: $namespace/$deployment"; return 0
    fi
    missing=$(missing_for_deployment "$namespace" "$deployment") || die "Cannot inspect $namespace/$deployment"
    while IFS= read -r key; do
      [[ -n "$key" ]] || continue
      if [[ -n "${attempted[$key]:-}" ]]; then continue; fi
      (( repairs < 15 )) || die 'Placeholder repair limit reached'
      apply_missing_placeholder "$namespace" "$deployment" "$key"
      attempted[$key]=1; repairs=$((repairs+1)); deadline=$((SECONDS+900))
    done <<< "$missing"
  done
  die "Rollout not ready: $namespace/$deployment; inspect current pod logs and events (no destructive recovery performed)"
}
repair_placeholders(){
  local ns_ dep
  for ns_ in inji-certify injiverify injiweb; do
    kubectl get namespace "$ns_" >/dev/null 2>&1 || continue
    while IFS= read -r dep; do
      [[ -n "$dep" ]] || continue
      rollout_with_placeholders "$ns_" "$dep"
    done < <(kubectl -n "$ns_" get deployments -o name)
  done
}

# Database check runs read-only SQL in existing PostgreSQL pod; no credentials printed.
db_exists(){ local name="$1" answer;
  answer="$(kubectl -n postgres exec "$POSTGRES_POD" -- sh -ec '
    export PGPASSWORD="${POSTGRES_POSTGRES_PASSWORD:-${POSTGRES_PASSWORD:-}}"
    test -n "$PGPASSWORD" || { echo "Postgres admin password env unavailable" >&2; exit 13; }
    case "$3" in inji_certify|inji_verify|inji_mimoto) ;; *) exit 14 ;; esac
    psql -X -h "$1" -p "$2" -U postgres -d postgres -At -v ON_ERROR_STOP=1 \
      -c "SELECT 1 FROM pg_database WHERE datname = '\''$3'\''" 2>/dev/null
  ' sh "$POSTGRES_HOST" "$POSTGRES_PORT" "$name")" || die "Unable to verify PostgreSQL database '$name'; refuse initialization. Check pod $POSTGRES_POD and credentials."
  [[ "$answer" == 1 ]]
}
# Uses upstream mosip/postgres-init chart and selected Git ref; never runs upstream destructive init_db.sh.
init_one_db(){ local repo="$1" ref="$2" database="$3" namespace="$4" release="$5" chart_values="$6" status
  ns "$namespace"
  status="$(state "$namespace" "$release")"
  if db_exists "$database"; then
    log "PRESERVE existing PostgreSQL database $database (Helm init release=$status)"
    return
  fi
  [[ "$status" == absent ]] || die "$database absent but $namespace/$release is $status; reconcile manually"
  confirm "Database $database does not exist. Create it using upstream postgres-init chart?" "INIT_$database"
  copy_secret postgres-postgresql postgres "$namespace"
  # postgres-init creates and owns db-common-secrets in the destination namespace.
  # Do not pre-copy it: Helm will reject the unmanaged resource.
  if kubectl -n "$namespace" get secret db-common-secrets >/dev/null 2>&1; then
    die "Unmanaged db-common-secrets exists in $namespace; back it up and reconcile before retrying. No secret deleted."
  fi
  local values="$chart_values" generated dbpass repo_url;
  [[ -f "$values" ]] || die "Missing DB chart values: $values"
  dbpass="$(kubectl -n postgres get secret db-common-secrets -o jsonpath='{.data.db-dbuser-password}' | base64 -d)"
  [[ -n "$dbpass" ]] || die 'Database application password missing'
  repo_url="https://github.com/inji/${repo}.git"
  mk_private generated
  DB_INIT_PASSWORD="$dbpass" python3 - "$database" "$POSTGRES_HOST" "$POSTGRES_PORT" "$repo_url" "$ref" > "$generated" <<'PY'
import json,sys,os
name,host,port,repo,ref=sys.argv[1:]
password=os.environ["DB_INIT_PASSWORD"]
print(json.dumps({"dbUserPasswords":{"dbuserPassword":password},"databases":{name:{"enabled":True,"host":host,"port":int(port),"su":{"user":"postgres","secret":{"name":"postgres-postgresql","key":"postgres-password"}},"dml":1,"repoUrl":repo,"branch":ref}}}))
PY
  unset dbpass
  log "Running database initialization: $database at ref $ref"
  helm -n "$namespace" install "$release" mosip/postgres-init \
    --version "$POSTGRES_INIT_CHART" -f "$values" -f "$generated" \
    --wait --wait-for-jobs --timeout "$HELM_TIMEOUT"
  db_exists "$database" || die "Chart completed but PostgreSQL database $database was not found"
  log "Created $database"
}
certify_db_validate(){
  bash "$(dirname "${BASH_SOURCE[0]}")/certify-db-safe.sh" "$(repo_path inji-certify "$CERTIFY_REF")/db_scripts/inji_certify" "$POSTGRES_HOST" "$POSTGRES_PORT"
}
init_dbs(){
  helm_repos
  init_one_db inji-certify "$CERTIFY_REF" inji_certify inji-certify postgres-init-certify "$(repo_path inji-certify "$CERTIFY_REF")/db_scripts/init_values.yaml"
  certify_db_validate
  init_one_db inji-verify "$VERIFY_REF" inji_verify injiverify postgres-init-verify "$(repo_path inji-verify "$VERIFY_REF")/db_scripts/init_values.yaml"
  init_one_db mimoto "$MIMOTO_REF" inji_mimoto injiweb postgres-init-mimoto "$(repo_path mimoto "$MIMOTO_REF")/db_scripts/init_values.yaml"
  ns injiverify
  [[ -f "$(repo_path inji-verify "$VERIFY_REF")/db_scripts/postgres-config.yaml" ]] && {
    if ! kubectl -n injiverify get configmap postgres-config >/dev/null 2>&1; then
      kubectl apply -n injiverify -f "$(repo_path inji-verify "$VERIFY_REF")/db_scripts/postgres-config.yaml" >/dev/null
    fi
  }
}
require_dbs(){ local db; for db in inji_certify inji_verify inji_mimoto; do db_exists "$db" || die "Database $db missing: run --db-init first"; done; }
ensure_secret_literal(){ local ns_="$1" name="$2" key="$3" label="$4" var="$5" value;
  if kubectl -n "$ns_" get secret "$name" >/dev/null 2>&1; then log "PRESERVE existing secret $ns_/$name"; return; fi
  value="${!var:-}"; [[ -n "$value" ]] || secret_prompt "$label" value
  # Input is passed over stdin (not visible in args), private file holds secret briefly.
  local f; mk_private f; printf %s "$value" > "$f"
  kubectl -n "$ns_" create secret generic "$name" --from-file="$key=$f" >/dev/null
  unset value
}
wait_release(){ local ns_="$1" release="$2"; [[ "$(state "$ns_" "$release")" == deployed ]] || die "Unexpected Helm state $ns_/$release"; }
certify_deploy(){
  ns inji-certify; ns softhsm
  kubectl label namespace inji-certify istio-injection=enabled --overwrite >/dev/null
  ask 'Certify use case (currently mock-identity only)' "$CERTIFY_PROFILE" CERTIFY_PROFILE
  [[ "$CERTIFY_PROFILE" == mock-identity ]] || die 'Only mock-identity profile is safely automated here; upstream has separate provider/credentials requirements for other profiles'
  kubectl -n esignet rollout status deployment/mock-identity-system --timeout=20s >/dev/null || die 'Mock Identity must be ready for Certify mock-identity profile; resolve its HSM startup error first'
  require_host 'Inji Certify hostname' injicertify-mock-host CERTIFY_HOST
  require_host 'Mock Identity hostname' mockidentitysystem-host MOCK_IDENTITY_HOST
  require_host 'eSignet hostname' esignet-mock-host ESIGNET_HOST
  put_host injicertify-mock-host "$CERTIFY_HOST" SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_MOSIP_
  put_host mockidentitysystem-host "$MOCK_IDENTITY_HOST" SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_MOSIP_API_
  put_host esignet-mock-host "$ESIGNET_HOST" SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_MOSIP_
  install_chart softhsm softhsm-certify mosip/softhsm "$SOFTHSM_CERTIFY_CHART" -f "$(repo_path inji-certify "$CERTIFY_REF")/deploy/inji-certify/softhsm-values.yaml"
  copy_secret softhsm-certify softhsm config-server
  kubectl -n config-server set env deployment/config-server --from=secret/softhsm-certify --keys=security-pin --prefix=SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_SOFTHSM_CERTIFY_ >/dev/null
  copy_cm config-server-share config-server inji-certify
  copy_cm softhsm-certify-share softhsm inji-certify
  copy_cm inji-stack-config default inji-certify
  patch_cm_key inji-certify config-server-share active_profile_env 'default,mock-identity'
  config_rollout
  ensure_certify_host_placeholder
  install_chart inji-certify inji-certify inji/inji-certify "$CERTIFY_CHART" \
    --set-string "istio.hosts[0]=$CERTIFY_HOST"
}
verify_deploy(){
  ns injiverify; kubectl label namespace injiverify istio-injection=enabled --overwrite >/dev/null
  require_host 'Inji Verify hostname' injiverify-host VERIFY_HOST
  put_host injiverify-host "$VERIFY_HOST" SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_
  copy_cm inji-stack-config default injiverify
  config_rollout
  local insecure=(); [[ "$VALID_TLS" == n ]] && insecure=(--set enable_insecure=true)
  local f; mk_private f
  python3 - "$VERIFY_HOST" > "$f" <<'PY'
import json,sys
host=sys.argv[1]; print(json.dumps({"extraEnv":[
{"name":"INJI_VP_SUBMISSION_BASE_URL","value":"https://"+host+"/v1/verify"},
{"name":"INJI_DID_VERIFY_URI","value":"did:web:"+host+":v1:verify"},
{"name":"INJI_DID_VERIFY_PUBLIC_KEY_URI","value":"did:web:"+host+":v1:verify#key-0"},
{"name":"INJI_VERIFY_REDIRECT_URI","value":" "},
{"name":"INJI_VERIFY_CLAIMS_WITH_META_DATA","value":"_sd,_sd_alg,iss,cnf,sub,aud,exp,nbf,iat,cti"}]}))
PY
  install_chart injiverify inji-verify-service inji/inji-verify-service "$VERIFY_CHART" -f "$f" "${insecure[@]}"
  [[ "$VP_SUBMISSION_SUPPORTED" == true || "$VP_SUBMISSION_SUPPORTED" == false ]] || die 'VP_SUBMISSION_SUPPORTED must be true or false'
  install_chart injiverify inji-verify-ui inji/inji-verify-ui "$VERIFY_CHART" \
    --set-string "istio.hosts[0]=$VERIFY_HOST" \
    --set-string "inji_verify_service.host=inji-verify-service.injiverify" \
    --set-string 'extraEnvVars[0].name=VP_SUBMISSION_SUPPORTED' \
    --set-string "extraEnvVars[0].value=$VP_SUBMISSION_SUPPORTED"
}
# Upstream Mimoto v0.18.1 requires these secrets before keygen starts.
# Never print their values or replace existing generated keystore credentials.
# Partner onboarding is an explicit, operator-verified stage. Do not replace
# existing partner credentials or run the upstream password-reset installer.
mimoto_partner_preflight(){
  local action=verify pn=mimoto-onboarding vf name src dst status
  ask 'Partner onboarding action (verify/install)' verify action
  if [[ "$action" == install ]]; then
    ask 'Dedicated onboarder namespace' "$pn" pn
    [[ "$pn" == mimoto-onboarding ]] || die 'Use dedicated mimoto-onboarding namespace'
    ask 'Reviewed onboarder Helm values file (report storage, PMS/Keycloak, target namespaces)' '' vf
    [[ -f "$vf" ]] || die 'Reviewed onboarder values required'
    confirm 'Confirm PMS/eSignet prerequisites, target namespaces, report storage and existing registrations reviewed' RUN_ONBOARDER
    ns "$pn"
    kubectl label ns "$pn" istio-injection=disabled --overwrite >/dev/null
    copy_cm global config-server "$pn"
    copy_cm inji-stack-config default "$pn"
    for name in keycloak-env-vars keycloak-host; do copy_cm "$name" keycloak "$pn"; done
    for name in keycloak keycloak-client-secrets; do copy_secret "$name" keycloak "$pn"; done
    status=$(state "$pn" mimoto-partner-onboarder)
    if [[ -z "$status" || "$status" == absent ]]; then
      helm -n "$pn" install mimoto-partner-onboarder mosip/partner-onboarder --version 1.3.0-beta.1 -f "$(repo_path mimoto "$MIMOTO_REF")/partner-onboarder/values.yaml" -f "$vf" --wait --wait-for-jobs --timeout "$HELM_TIMEOUT"
    elif [[ "$status" != deployed ]]; then
      die 'Existing onboarder release not deployed; inspect jobs and report before retry'
    fi
    log 'Inspect onboarding report and confirm registration succeeded; Helm success alone is insufficient'
    ask 'Namespace containing verified onboarder output Secrets' "$pn" pn
    for name in mimoto-wallet-binding-partner-api-key mimoto-oidc-partner-clientid; do
      src=$(kubectl -n "$pn" get secret "$name" -o "jsonpath={.data.$name}")
      [[ -n "$src" ]] || die "Missing onboarder output $name"
      copy_secret "$name" "$pn" injiweb
      dst=$(kubectl -n injiweb get secret "$name" -o "jsonpath={.data.$name}")
      [[ "$src" == "$dst" ]] || die "Existing injiweb/$name differs from onboarder output; reconcile explicitly before resuming"
    done
  elif [[ "$action" == verify ]]; then

    log 'Checking existing Mimoto partner credentials'

    if ! kubectl -n injiweb get secret mimoto-wallet-binding-partner-api-key >/dev/null 2>&1 ||
       ! kubectl -n injiweb get secret mimoto-oidc-partner-clientid >/dev/null 2>&1; then

      log 'Mimoto partner Secrets are missing'
      log 'Provide valid credentials from existing partner registrations'

      confirm 'Confirm valid partner credentials are available for the active environment' USE_REGISTERED_PARTNERS

      ensure_secret_literal injiweb         mimoto-wallet-binding-partner-api-key         mimoto-wallet-binding-partner-api-key         'Wallet binding partner API key'         MIMOTO_WALLET_BINDING_API_KEY

      ensure_secret_literal injiweb         mimoto-oidc-partner-clientid         mimoto-oidc-partner-clientid         'Mimoto OIDC partner client ID'         MIMOTO_OIDC_PARTNER_CLIENTID

    else
      log 'Preserving existing Mimoto partner Secrets'
    fi

  else
    die 'Choose verify or install'
  fi
  confirm 'Confirm actual partner registrations and matching Client ID/API key have been verified' PARTNERS_VERIFIED
  for name in mimoto-wallet-binding-partner-api-key mimoto-oidc-partner-clientid; do
    kubectl -n injiweb get secret "$name" -o json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not bool(d.get("data",{}).get(d["metadata"]["name"])))' || die "Missing verified partner Secret $name"
  done
}
ensure_keytool(){
  if command -v keytool >/dev/null 2>&1; then
    log 'keytool already available; skipping Java installation'
    return 0
  fi
  command -v apt-get >/dev/null 2>&1 || die 'Install Java keytool manually: apt-get is unavailable'
  local -a elevate=()
  if [[ $(id -u) -ne 0 ]]; then
    need sudo
    elevate=(sudo)
  fi
  log 'keytool missing; installing OpenJDK 17 headless runtime'
  "${elevate[@]}" apt-get update || die 'apt-get update failed; check package repository connectivity'
  "${elevate[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y openjdk-17-jre-headless || die 'OpenJDK 17 installation failed'
  hash -r
  need keytool
  log 'keytool installed successfully'
}
mimoto_oidc_preflight(){
  local file alias aliases password tmp existing action dir cert
  ensure_keytool
  mk_private tmp
  password=$(kubectl -n injiweb get secret mimoto-oidc-keystore-password -o jsonpath='{.data.mimoto-oidc-keystore-password}' | base64 -d)
  [[ -n "$password" ]] || die 'Missing OIDC keystore password'
  ask 'Required issuer aliases (space separated, from active issuer configuration)' 'mpartner-default-mimotooidc' aliases
  local -a alias_list
  read -r -a alias_list <<< "$aliases"
  [[ ${#alias_list[@]} -gt 0 ]] || die 'Issuer aliases required'
  for alias in "${alias_list[@]}"; do
    [[ "$alias" =~ ^[a-zA-Z0-9._-]+$ && "$alias" != . && "$alias" != .. ]] || die 'Invalid issuer alias'
  done
  existing=$(kubectl -n injiweb get secret mimotooidc --ignore-not-found -o name)
  if [[ -n "$existing" ]]; then
    kubectl -n injiweb get secret mimotooidc -o jsonpath='{.data.oidckeystore\.p12}' | base64 -d > "$tmp"
  else
    ask 'Path to issuer PKCS12 keystore' "$(repo_path mimoto "$MIMOTO_REF")/certs/oidckeystore.p12" file
    if [[ ! -s "$file" ]]; then
      [[ ! -e "$file" && ! -L "$file" ]] || die 'Existing empty or invalid file; refusing overwrite'
      ask 'Keystore missing: generate for new test client or exit (generate/exit)' exit action
      [[ "$action" == generate ]] || die 'Recover original issuer keys before resuming'
      confirm 'Generate NEW test client keys only; existing registrations require coordinated key rotation' GENERATE_NEW_OIDC_KEYS
      dir=$(dirname -- "$file")
      (umask 077; mkdir -p -- "$dir"; work=$(mktemp -d "$dir/.oidc.XXXXXXXX"); trap 'rm -rf -- "$work"' EXIT
       for alias in "${alias_list[@]}"; do
         OIDC_CHECK_PASSWORD="$password" keytool -genkeypair -alias "$alias" -keyalg RSA -keysize 2048 -sigalg SHA256withRSA -validity 3650 -dname "CN=$alias" -storetype PKCS12 -keystore "$work/oidckeystore.p12" -storepass:env OIDC_CHECK_PASSWORD -keypass:env OIDC_CHECK_PASSWORD || exit 1
       done
       ln -- "$work/oidckeystore.p12" "$file" || exit 1
      ) || die 'OIDC key generation failed'
      log "Generated new test keystore at $file; retain securely for retries"
    fi
    cp -- "$file" "$tmp"
  fi
  [[ -s "$tmp" ]] || die 'Empty OIDC keystore'
  OIDC_CHECK_PASSWORD="$password" keytool -list -storetype PKCS12 -keystore "$tmp" -storepass:env OIDC_CHECK_PASSWORD >/dev/null || die 'OIDC keystore/password validation failed'
  for alias in "${alias_list[@]}"; do
    LC_ALL=C OIDC_CHECK_PASSWORD="$password" keytool -list -v -alias "$alias" -storetype PKCS12 -keystore "$tmp" -storepass:env OIDC_CHECK_PASSWORD | grep -F 'Entry type: PrivateKeyEntry' >/dev/null || die "Missing private key for issuer alias $alias"
    if [[ -z "$existing" ]]; then
      cert="${file}.${alias}.public.pem"
      (umask 077; OIDC_CHECK_PASSWORD="$password" keytool -exportcert -rfc -alias "$alias" -storetype PKCS12 -keystore "$tmp" -storepass:env OIDC_CHECK_PASSWORD > "$cert") || die 'Public certificate export failed'
      log "Public certificate for issuer registration: $cert"
    fi
  done
  unset password
  confirm 'Confirm issuer public keys match registered OIDC clients' OIDC_KEYS_VERIFIED
  if [[ -z "$existing" ]]; then
    kubectl -n injiweb create secret generic mimotooidc --from-file="oidckeystore.p12=$tmp" >/dev/null
  fi
  log 'Mimoto OIDC keystore validated; Secret ready'
}

mimoto_config_preflight(){
  local name source target source_data target_data
  # The main deployment requires these ConfigMaps and Secrets, and keygen
  # itself requires the global ConfigMap too.
  for name in inji-stack-config artifactory-share config-server-share redis-config global; do
    kubectl -n injiweb get configmap "$name" >/dev/null || die "Mimoto preflight: missing injiweb/ConfigMap/$name"
  done
  for name in redis db-common-secrets; do
    kubectl -n injiweb get secret "$name" >/dev/null || die "Mimoto preflight: missing injiweb/Secret/$name"
  done
  kubectl -n injiweb get secret db-common-secrets -o json | python3 -c 'import json,sys; sys.exit(not bool(json.load(sys.stdin).get("data",{}).get("db-dbuser-password")))' || die 'Mimoto database password key missing'
  kubectl -n injiweb get secret redis -o json | python3 -c 'import json,sys; sys.exit(not bool(json.load(sys.stdin).get("data",{}).get("redis-password")))' || die 'Mimoto Redis password key missing'

  # The upstream installer copies these three secrets to Config Server.
  # Create once, before keygen. Existing secrets must be preserved.
  ensure_secret_literal injiweb mimoto-wallet-binding-partner-api-key mimoto-wallet-binding-partner-api-key 'Wallet binding partner API key' MIMOTO_WALLET_BINDING_API_KEY
  ensure_secret_literal injiweb mimoto-oidc-partner-clientid mimoto-oidc-partner-clientid 'Mimoto OIDC partner client ID' MIMOTO_OIDC_PARTNER_CLIENTID
  ensure_secret_literal injiweb mimoto-oidc-keystore-password mimoto-oidc-keystore-password 'Mimoto OIDC keystore password (must match existing .p12 if present)' MIMOTO_OIDC_KEYSTORE_PASSWORD
  for name in mimoto-wallet-binding-partner-api-key mimoto-oidc-partner-clientid mimoto-oidc-keystore-password; do
    kubectl -n injiweb get secret "$name" -o json | python3 -c 'import json,sys; d=json.load(sys.stdin); k=d["metadata"]["name"]; sys.exit(not bool(d.get("data",{}).get(k)))' || die "Mimoto Secret $name does not contain required key"
    copy_secret "$name" injiweb config-server
    # Do not silently accept different passwords for an existing key store.
    source_data=$(kubectl -n injiweb get secret "$name" -o "jsonpath={.data.$name}")
    target_data=$(kubectl -n config-server get secret "$name" -o "jsonpath={.data.$name}")
    [[ "$source_data" == "$target_data" ]] || die "Mimoto secret $name differs between injiweb and config-server; reconcile without overwriting credentials"
    kubectl -n config-server set env deployment/config-server --from="secret/$name" --keys="$name" --prefix=SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_ >/dev/null
  done
  unset source_data target_data
  config_rollout
  log 'Mimoto preflight completed: ConfigMaps, Secrets, and Config Server overrides are ready before keygen'
}
mimoto_keygen_prepare(){
  local pvc=mimoto-keygen-keymanager release=mimoto-keygen phase volume job_status job_exists release_status nodes topology sc mode provisioner renderer rendered existing retry_bound=no
  copy_cm global config-server injiweb
  kubectl -n injiweb get cm global config-server-share artifactory-share >/dev/null
  kubectl -n injiweb get secret db-common-secrets -o json | python3 -c 'import json,sys; sys.exit(not bool(json.load(sys.stdin).get("data",{}).get("db-dbuser-password")))' || die 'Missing Mimoto database password key'
  existing=$(kubectl -n injiweb get pvc "$pvc" --ignore-not-found -o name) || die 'Cannot inspect keygen PVC'
  if [[ -n "$existing" ]]; then
    phase=$(kubectl -n injiweb get pvc "$pvc" -o jsonpath='{.status.phase}')
    volume=$(kubectl -n injiweb get pvc "$pvc" -o jsonpath='{.spec.volumeName}')
    job_status=$(kubectl -n injiweb get job "$release" --ignore-not-found -o jsonpath='{.status.conditions[?(@.type=="Complete")].status}')
    if [[ "$phase" == Bound ]]; then
      if [[ "$job_status" == True ]]; then
        log 'PRESERVE bound Mimoto keygen PVC and completed job'; return
      fi
      job_exists=$(kubectl -n injiweb get job "$release" --ignore-not-found -o name) || die 'Cannot inspect keygen Job'
      if [[ -z "$job_exists" ]]; then
        log 'Bound PVC exists but keygen Job is absent; checking safe recovery'
      else
        [[ "$(kubectl -n injiweb get job "$release" -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}')" == True ]] || die 'Bound PVC preserved; wait for job to reach terminal Failed or Complete state'
      fi
      retry_bound=yes
    else
      [[ "$phase" == Pending && -z "$volume" ]] || die 'Unexpected PVC state; preserving volume'
    fi
  else
    [[ "$(state injiweb "$release")" == absent ]] || die 'Keygen release exists without PVC; manual review required'
  fi
  nodes=$(kubectl get nodes -o json | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["items"]))')
  [[ "$nodes" =~ ^[1-9][0-9]*$ ]] || die 'No Kubernetes nodes detected'
  topology=multi; [[ "$nodes" == 1 ]] && topology=single
  log "Detected $nodes Kubernetes node(s)"
  ask 'Deployment topology (single/multi)' "$topology" topology
  [[ "$topology" == single || "$topology" == multi ]] || die 'Invalid topology'
  [[ "$nodes" != 1 || "$topology" == single ]] || die 'Single-node cluster detected'
  kubectl get storageclass
  sc=$(kubectl get storageclass -o json | python3 -c 'import json,sys; a=[x["metadata"]["name"] for x in json.load(sys.stdin)["items"] if x["metadata"].get("annotations",{}).get("storageclass.kubernetes.io/is-default-class")=="true"]; print(a[0] if len(a)==1 else "")')
  ask 'Mimoto keygen StorageClass' "$sc" sc
  [[ -n "$sc" ]] || die 'Select a StorageClass'
  provisioner=$(kubectl get storageclass "$sc" -o jsonpath='{.provisioner}') || die 'StorageClass not found'
  mode=ReadWriteOnce
  if [[ "$topology" == multi && "$provisioner" != rancher.io/local-path ]]; then mode=ReadWriteMany; fi
  ask 'Mimoto PVC access mode (ReadWriteOnce/ReadWriteMany)' "$mode" mode
  [[ "$mode" == ReadWriteOnce || "$mode" == ReadWriteMany ]] || die 'Unsupported access mode selection'
  if [[ "$provisioner" == rancher.io/local-path ]]; then
    [[ "$mode" == ReadWriteOnce ]] || die 'local-path requires ReadWriteOnce for this shared keygen/application PVC'
    [[ "$topology" != multi ]] || log 'WARNING: local-path binds keys to one node; no cross-node failover'
  fi
  if [[ "$retry_bound" == yes ]]; then
    [[ "$sc" == "$(kubectl -n injiweb get pvc "$pvc" -o jsonpath='{.spec.storageClassName}')" && "$mode" == "$(kubectl -n injiweb get pvc "$pvc" -o jsonpath='{.spec.accessModes[0]}')" ]] || die 'Existing bound PVC storage settings must remain unchanged'
  fi
  log "Keygen storage: $sc ($provisioner), $mode; database: $POSTGRES_HOST:$POSTGRES_PORT"
  confirm 'Use selected storage and previously selected PostgreSQL endpoint?' YES
  python3 -c 'import yaml' || die 'Install python3-yaml (apt-get install python3-yaml) before continuing'
  mk_private renderer; mk_private rendered
  cat > "$renderer" <<'PYRENDER'
#!/usr/bin/env python3
import os,sys,yaml
items=list(yaml.safe_load_all(sys.stdin)); pvc=job=0
for d in items:
    if not isinstance(d,dict): continue
    name=d.get('metadata',{}).get('name')
    if d.get('kind')=='PersistentVolumeClaim' and name=='mimoto-keygen-keymanager':
        d['spec']['storageClassName']=os.environ['KEYGEN_SC']; d['spec']['accessModes']=[os.environ['KEYGEN_MODE']]; pvc+=1
    if d.get('kind')=='Job' and name=='mimoto-keygen':
        for c in d['spec']['template']['spec']['containers']:
            if c['name']!='keygen': continue
            env=c.setdefault('env',[])
            vals={'MOSIP_MIMOTO_DATABASE_HOSTNAME':os.environ['KEYGEN_DB_HOST'],'MOSIP_MIMOTO_DATABASE_PORT':os.environ['KEYGEN_DB_PORT']}
            env[:]=[e for e in env if e.get('name') not in set(vals)|{'KEYMANAGER_DATABASE_PASSWORD','MIMOTO_OIDC_KEYSTORE_PASSWORD'}]
            env.append({'name':'KEYMANAGER_DATABASE_PASSWORD','valueFrom':{'secretKeyRef':{'name':'db-common-secrets','key':'db-dbuser-password'}}})
            env.append({'name':'MIMOTO_OIDC_KEYSTORE_PASSWORD','valueFrom':{'secretKeyRef':{'name':'mimoto-oidc-keystore-password','key':'mimoto-oidc-keystore-password'}}})
            env.extend({'name':k,'value':v} for k,v in vals.items()); job+=1
if (pvc,job)!=(1,1): sys.exit('Unexpected keygen chart structure; refusing deployment')
yaml.safe_dump_all([d for d in items if d is not None],sys.stdout,sort_keys=False)
PYRENDER
  chmod 700 "$renderer"
  local -a flags=(-f "$(repo_path mimoto "$MIMOTO_REF")/deploy/mimoto/keygen-mimoto.yaml" --set persistence.enabled=true --set volumePermissions.enabled=true --set persistence.size=200M --set-string persistence.mountDir=/home/mosip/encryption --set persistence.pvc_claim_name=mimoto-keygen-keymanager --set-string keysDir=/home/mosip/encryption --set-string keyStore.fileName=encryptionkeystore.p12 --set skipIfFileExists=true --set-string springConfigNameEnv=mimoto --post-renderer "$renderer" --wait-for-jobs)
  export KEYGEN_SC="$sc" KEYGEN_MODE="$mode" KEYGEN_DB_HOST="$POSTGRES_HOST" KEYGEN_DB_PORT="$POSTGRES_PORT"
  helm template "$release" mosip/keygen --version "$MIMOTO_KEYGEN_CHART" -n injiweb "${flags[@]}" > "$rendered" || die 'Keygen manifest validation failed'
  if [[ "$retry_bound" == yes ]]; then
    release_status=$(state injiweb "$release")
    case "$release_status" in failed|deployed|absent) ;; *) die 'Wait for previous Helm operation to finish before recovery';; esac
    # Only reuse a claim owned by this Helm release. Never adopt unrelated storage.
    kubectl -n injiweb get pvc "$pvc" -o json | python3 -c 'import json,sys; d=json.load(sys.stdin); m=d["metadata"]; a=m.get("annotations",{}); sys.exit(not(d["status"]["phase"]=="Bound" and d["spec"].get("volumeName") and a.get("meta.helm.sh/release-name")=="mimoto-keygen" and a.get("meta.helm.sh/release-namespace")=="injiweb" and m.get("labels",{}).get("app.kubernetes.io/managed-by")=="Helm"))' || die 'PVC ownership or binding differs; manual review required; PVC preserved'
    confirm 'Recover missing or failed keygen with existing bound PVC and original keystore password (preserve keys)?' RETRY_KEYGEN
    job_exists=$(kubectl -n injiweb get job "$release" --ignore-not-found -o name) || die 'Cannot inspect keygen Job'
    if [[ -n "$job_exists" ]]; then
      kubectl -n injiweb get job "$release" -o json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not(any(c["type"]=="Failed" and c["status"]=="True" for c in d["status"].get("conditions",[])) and not d["status"].get("active",0)))' || die 'Job is not safely terminal'
    fi
    kubectl -n injiweb get pods -l job-name=mimoto-keygen -o json | python3 -c 'import json,sys; sys.exit(any(p["status"]["phase"] not in ("Failed","Succeeded") for p in json.load(sys.stdin)["items"]))' || die 'Keygen pods still active'
    if [[ -n "$job_exists" ]]; then
      kubectl -n injiweb delete job "$release" --cascade=foreground --wait=true
    fi
    helm -n injiweb upgrade --install "$release" mosip/keygen --version "$MIMOTO_KEYGEN_CHART" --reset-values --wait --timeout "$HELM_TIMEOUT" "${flags[@]}" || die 'Keygen retry failed; PVC preserved'
  elif [[ -n "$existing" ]]; then
    confirm 'Recover unsuccessful first-time keygen (only unbound PVC with no scheduled pods)?' RECOVER_KEYGEN
    # Recheck immediately before deletion; never remove bound storage or a started job.
    kubectl -n injiweb get pvc "$pvc" -o json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not(d["status"]["phase"]=="Pending" and not d["spec"].get("volumeName")))' || die 'PVC no longer safely recoverable'
    kubectl -n injiweb get pods -l job-name=mimoto-keygen -o json | python3 -c 'import json,sys; a=json.load(sys.stdin)["items"]; sys.exit(not(a and all(not p["spec"].get("nodeName") and p["status"]["phase"]=="Pending" for p in a)))' || die 'Keygen pod may have started; preserving resources'
    kubectl get pv -o json | python3 -c 'import json,sys; sys.exit(any(p["spec"].get("claimRef",{}).get("namespace")=="injiweb" and p["spec"].get("claimRef",{}).get("name")=="mimoto-keygen-keymanager" for p in json.load(sys.stdin)["items"]))' || die 'PV already references keygen claim; preserving resources'
    # Stop job first, then recheck claim before removing Helm resources.
    kubectl -n injiweb delete job "$release" --cascade=foreground --wait=true
    kubectl -n injiweb get pvc "$pvc" -o json | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(not(d["status"]["phase"]=="Pending" and not d["spec"].get("volumeName")))' || die 'PVC changed; preserving resources'
    helm -n injiweb uninstall "$release" --wait --timeout "$HELM_TIMEOUT"
    kubectl -n injiweb delete pvc "$pvc" --ignore-not-found --wait=true
  fi
  if [[ "$retry_bound" != yes ]]; then
  confirm 'Initialize first-time wallet encryption keys?' GENERATE_MIMOTO_KEYS
  install_chart injiweb "$release" mosip/keygen "$MIMOTO_KEYGEN_CHART" "${flags[@]}" || die 'Keygen installation failed; inspect injiweb events and job logs'
  fi
  kubectl -n injiweb wait --for=condition=Complete job/"$release" --timeout="$HELM_TIMEOUT" || die 'Keygen job incomplete; preserving PVC'
  [[ "$(kubectl -n injiweb get pvc "$pvc" -o jsonpath='{.status.phase}')" == Bound ]] || die 'Keygen PVC not bound'
  unset KEYGEN_SC KEYGEN_MODE KEYGEN_DB_HOST KEYGEN_DB_PORT
}
# Replace only the known compatible utility image, not Bitnami databases.
MIMOTO_PERMISSIONS_IMAGE="${MIMOTO_PERMISSIONS_IMAGE:-docker.io/library/debian:12-slim}"
mimoto_permissions_preflight(){
  local runtime=/var/lib/rancher/rke2/bin/crictl
  [[ "$MIMOTO_PERMISSIONS_IMAGE" =~ ^[a-zA-Z0-9./:@_-]+$ ]] || die 'Invalid permissions image reference'
  if [[ -x "$runtime" && -S /run/k3s/containerd/containerd.sock ]]; then
    log "Validating Mimoto permissions image on local RKE2 node: $MIMOTO_PERMISSIONS_IMAGE"
    "$runtime" --runtime-endpoint unix:///run/k3s/containerd/containerd.sock --image-endpoint unix:///run/k3s/containerd/containerd.sock pull "$MIMOTO_PERMISSIONS_IMAGE" || die 'Image pull failed; set MIMOTO_PERMISSIONS_IMAGE to an approved reachable equivalent'
  else
    log 'Local RKE2 runtime unavailable; image pull will be validated by Kubernetes rollout'
  fi
}
mimoto_permissions_renderer(){
  local target="$1"
  python3 -c 'import yaml' || die 'Install python3-yaml before rendering Mimoto'
  cat > "$target" <<'PYIMAGE'
#!/usr/bin/env python3
import os, sys, yaml
items=list(yaml.safe_load_all(sys.stdin))
old={'docker.io/bitnami/os-shell:12-debian-12-r47','bitnami/os-shell:12-debian-12-r47'}
for d in items:
    if not isinstance(d,dict) or d.get('kind')!='Deployment' or d.get('metadata',{}).get('name')!='mimoto': continue
    for c in d['spec']['template']['spec'].get('initContainers',[]):
        if c.get('name')=='volume-permissions' and c.get('image') in old:
            c['image']=os.environ['MIMOTO_PERMISSIONS_IMAGE']
            c['imagePullPolicy']='IfNotPresent'
yaml.safe_dump_all([d for d in items if d is not None],sys.stdout,sort_keys=False)
PYIMAGE
  chmod 700 "$target"
}
mimoto_repair_live_permissions(){
  local current
  current=$(kubectl -n injiweb get deployment mimoto -o jsonpath='{.spec.template.spec.initContainers[?(@.name=="volume-permissions")].image}') || die 'Cannot inspect Mimoto deployment'
  case "$current" in
    docker.io/bitnami/os-shell:12-debian-12-r47|bitnami/os-shell:12-debian-12-r47)
      mimoto_permissions_preflight
      log "Replacing unavailable Mimoto init image with $MIMOTO_PERMISSIONS_IMAGE"
      kubectl -n injiweb set image deployment/mimoto "volume-permissions=$MIMOTO_PERMISSIONS_IMAGE"
      ;;
    *) log "Preserving existing Mimoto permissions image: $current";;
  esac
}
mimoto_deploy(){
  ns injiweb; kubectl label namespace injiweb istio-injection=enabled --overwrite >/dev/null
  copy_cm inji-stack-config default injiweb
  copy_cm artifactory-share artifactory injiweb
  copy_cm config-server-share config-server injiweb
  ensure_mimoto_redis_config
  copy_secret redis redis injiweb
  kubectl -n injiweb get secret redis -o json | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("data",{}).get("redis-password") else 1)' || die "injiweb/redis Secret missing redis-password"
  copy_secret db-common-secrets postgres injiweb
  # Required before keygen, not after it (the upstream install script places
  # these steps too late for the current configuration profile).
  copy_cm global config-server injiweb
  mimoto_partner_preflight
  mimoto_config_preflight
  mimoto_oidc_preflight
  mimoto_keygen_prepare
  if [[ "$(state injiweb mimoto)" == deployed ]]; then
    log "PRESERVE existing injiweb/mimoto Helm release; checking readiness"
    mimoto_repair_live_permissions
    kubectl -n injiweb set env deployment/mimoto "INJIWEB_HOST=$INJIWEB_HOST" "MOSIP_INJI_DATASHARE_HOST=$DATASHARE_HOST" >/dev/null
    rollout_with_placeholders injiweb mimoto
    return
  fi
  [[ -n "$GOOGLE_CLIENT_ID" ]] || ask 'Google OAuth Client ID' '' GOOGLE_CLIENT_ID
  [[ -n "$GOOGLE_CLIENT_ID" ]] || die 'Google OAuth Client ID required to deploy Mimoto'
  [[ -n "$GOOGLE_CLIENT_SECRET" ]] || secret_prompt 'Google OAuth Client Secret' GOOGLE_CLIENT_SECRET
  local f; mk_private f
  GOOGLE_CLIENT_SECRET_VALUE="$GOOGLE_CLIENT_SECRET" python3 - "$GOOGLE_CLIENT_ID" > "$f" <<'PY'
import sys,json,os
print(json.dumps({"mimoto":{"secrets":{"google-client":{"MOSIP_INJIWEB_GOOGLE_CLIENT_ID":sys.argv[1],"MOSIP_INJIWEB_GOOGLE_CLIENT_SECRET":os.environ["GOOGLE_CLIENT_SECRET_VALUE"]}}}}))
PY
  unset GOOGLE_CLIENT_SECRET
  local insecure=(); [[ "$VALID_TLS" == n ]] && insecure=(--set enable_insecure=true)
  local db_values; mk_private db_values
  python3 - "$POSTGRES_HOST" "$POSTGRES_PORT" "$INJIWEB_HOST" "$DATASHARE_HOST" > "$db_values" <<'PYDB'
import json,sys
print(json.dumps({"extraEnvVars":[
{"name":"REDIS_HOST","valueFrom":{"configMapKeyRef":{"name":"redis-config","key":"redis-host"}}},
{"name":"REDIS_PORT","valueFrom":{"configMapKeyRef":{"name":"redis-config","key":"redis-port"}}},
{"name":"REDIS_PASSWORD","valueFrom":{"secretKeyRef":{"name":"redis","key":"redis-password"}}},
{"name":"DB_DBUSER_PASSWORD","valueFrom":{"secretKeyRef":{"name":"db-common-secrets","key":"db-dbuser-password"}}},
{"name":"KEYMANAGER_DATABASE_PASSWORD","valueFrom":{"secretKeyRef":{"name":"db-common-secrets","key":"db-dbuser-password"}}},
{"name":"MIMOTO_OIDC_KEYSTORE_PASSWORD","valueFrom":{"secretKeyRef":{"name":"mimoto-oidc-keystore-password","key":"mimoto-oidc-keystore-password"}}},
{"name":"MOSIP_MIMOTO_DATABASE_HOSTNAME","value":sys.argv[1]},
{"name":"MOSIP_MIMOTO_DATABASE_PORT","value":sys.argv[2]},
{"name":"INJIWEB_HOST","value":sys.argv[3]},
{"name":"MOSIP_INJI_DATASHARE_HOST","value":sys.argv[4]}]}))
PYDB
  local image_renderer image_manifest
  mk_private image_renderer; mk_private image_manifest
  export MIMOTO_PERMISSIONS_IMAGE
  mimoto_permissions_renderer "$image_renderer"
  helm template mimoto mosip/mimoto --version "$MIMOTO_CHART" -n injiweb \
    -f "$(repo_path mimoto "$MIMOTO_REF")/deploy/mimoto/values.yaml" -f "$db_values" -f "$f" "${insecure[@]}" --post-renderer "$image_renderer" > "$image_manifest" || die 'Mimoto image manifest validation failed'
  if python3 - "$image_manifest" <<'PYIMAGECHECK'
import os,sys,yaml
items=yaml.safe_load_all(open(sys.argv[1]))
sys.exit(not any(c.get('name')=='volume-permissions' and c.get('image')==os.environ['MIMOTO_PERMISSIONS_IMAGE'] for d in items if isinstance(d,dict) and d.get('kind')=='Deployment' and d.get('metadata',{}).get('name')=='mimoto' for c in d['spec']['template']['spec'].get('initContainers',[])))
PYIMAGECHECK
  then mimoto_permissions_preflight; fi
  install_chart injiweb mimoto mosip/mimoto "$MIMOTO_CHART" \
    -f "$(repo_path mimoto "$MIMOTO_REF")/deploy/mimoto/values.yaml" -f "$db_values" -f "$f" "${insecure[@]}" --post-renderer "$image_renderer"
}
configure_datashare_host(){
  local suggested existing
  existing="$(get_host inji-datashare-host)"
  suggested="$(kubectl -n injiweb get svc datashare-inji -o json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); ports=d["spec"]["ports"]; p=next((p for p in ports if p["port"]==80),None) or next((p for p in ports if "http" in p.get("name","")),None) or (ports[0] if len(ports)==1 else None); assert p; print(d["metadata"]["name"]+".injiweb.svc.cluster.local"+(":"+str(p["port"]) if p["port"]!=80 else ""))' 2>/dev/null || true)"
  ask 'Datashare HTTP hostname (without http://; include port if needed)' "${DATASHARE_HOST:-${suggested:-$existing}}" DATASHARE_HOST
  [[ "$DATASHARE_HOST" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*[a-zA-Z0-9](:[0-9]{1,5})?$ && "$DATASHARE_HOST" == *.* ]] || die 'Invalid Datashare hostname'
  patch_cm_key config-server inji-stack-config inji-datashare-host "$DATASHARE_HOST"
  for n in default injiweb; do
    if kubectl -n "$n" get cm inji-stack-config >/dev/null 2>&1; then patch_cm_key "$n" inji-stack-config inji-datashare-host "$DATASHARE_HOST"; fi
  done
  kubectl -n config-server set env deployment/config-server "SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_MOSIP_INJI_DATASHARE_HOST=$DATASHARE_HOST" >/dev/null
  config_rollout
}
# Validate the actual remote configuration before deploying Datashare.
datashare_config_preflight(){
  local cm payload port pf_pid mode pf_log i
  need curl
  cm=$(kubectl -n injiweb get cm config-server-share -o json)
  DATASHARE_CONFIG_URI=$(printf '%s' "$cm" | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["spring_config_url_env"])')
  DATASHARE_CONFIG_LABEL=$(printf '%s' "$cm" | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["spring_config_label_env"])')
  DATASHARE_CONFIG_NAME=data-share,data-share-inji
  mode=${DATASHARE_MODE:-standalone}
  ask 'Datashare mode (standalone/pms; standalone disables normal policy/signature enforcement)' "$mode" mode
  case "$mode" in standalone) DATASHARE_CONFIG_PROFILE=default,standalone;; pms) DATASHARE_CONFIG_PROFILE=default;; *) die 'Invalid Datashare mode';; esac
  [[ "$DATASHARE_CONFIG_LABEL" =~ ^[A-Za-z0-9._-]+$ ]] || die 'Unsupported Config Server label; inspect config-server-share'
  [[ "$DATASHARE_CONFIG_URI" =~ ^http://config-server\.config-server(\.svc(\.cluster\.local)?)?(:80)?/config/?$ ]] || die 'Unexpected Config Server URL; review service and context path'
  mk_private payload; mk_private pf_log
  # Use an ephemeral localhost port; never expose the configuration API externally.
  kubectl -n config-server port-forward --address 127.0.0.1 svc/config-server :80 > "$pf_log" 2>&1 &
  pf_pid=$!
  port=''
  for ((i=0;i<30;i++)); do
    port=$(sed -n 's/.*Forwarding from 127.0.0.1:\([0-9]*\) ->.*/\1/p' "$pf_log" | head -1)
    [[ -z "$port" ]] || break
    kill -0 "$pf_pid" 2>/dev/null || break
    sleep 1
  done
  if [[ -z "$port" ]] || ! curl -fsS --max-time 30 "http://127.0.0.1:$port/config/$DATASHARE_CONFIG_NAME/$DATASHARE_CONFIG_PROFILE/$DATASHARE_CONFIG_LABEL" > "$payload"; then
    kill "$pf_pid" 2>/dev/null || true; wait "$pf_pid" 2>/dev/null || true
    die 'Config Server Datashare query failed; inspect service and Git label'
  fi
  kill "$pf_pid" 2>/dev/null || true; wait "$pf_pid" 2>/dev/null || true
  python3 - "$payload" "$mode" <<'PYCONF' || die 'Datashare remote configuration validation failed; correct Git configuration before continuing'
import json,sys,re
x=json.load(open(sys.argv[1])); sources=x.get('propertySources',[]); props={}
for s in reversed(sources): props.update(s.get('source',{}))
assert any(s['name'].endswith('/data-share-inji-default.properties') for s in sources), 'Missing data-share-inji-default.properties'
assert props.get('PARTNER_POLICY'), 'Missing PARTNER_POLICY'
for key in re.findall(r'\$\{([^}:]+)\}',str(props['PARTNER_POLICY'])):
    assert props.get(key), 'Missing policy dependency: '+key
if sys.argv[2]=='standalone':
    assert any(s['name'].endswith('/data-share-standalone.properties') for s in sources), 'Missing standalone configuration'
    assert str(props.get('mosip.data.share.standalone.mode.enabled')).lower()=='true', 'Standalone mode not enabled'
else:
    assert str(props.get('mosip.data.share.standalone.mode.enabled','false')).lower()!='true', 'Unexpected standalone mode'
for s in sources: print('Validated source:',s['name'])
PYCONF
  rm -f "$payload"
  export DATASHARE_CONFIG_NAME DATASHARE_CONFIG_PROFILE DATASHARE_CONFIG_URI DATASHARE_CONFIG_LABEL
}
datashare_apply_live_config(){
  kubectl -n injiweb set env deployment/datashare-inji --containers=datashare \
    "SPRING_CLOUD_CONFIG_NAME=$DATASHARE_CONFIG_NAME" \
    "SPRING_CLOUD_CONFIG_URI=$DATASHARE_CONFIG_URI" \
    "SPRING_CLOUD_CONFIG_LABEL=$DATASHARE_CONFIG_LABEL" \
    "SPRING_CLOUD_CONFIG_PROFILE=$DATASHARE_CONFIG_PROFILE" \
    "SPRING_PROFILES_ACTIVE=$DATASHARE_CONFIG_PROFILE" \
    "active_profile_env=$DATASHARE_CONFIG_PROFILE" \
    "spring_config_url_env=$DATASHARE_CONFIG_URI" \
    "spring_config_label_env=$DATASHARE_CONFIG_LABEL" PARTNER_POLICY- >/dev/null
}
datashare_deploy(){
  ns injiweb; kubectl label namespace injiweb istio-injection=enabled --overwrite >/dev/null
  copy_cm inji-stack-config default injiweb
  copy_cm config-server-share config-server injiweb
  datashare_config_preflight
  local renderer
  mk_private renderer
  cat > "$renderer" <<'PYRENDER'
#!/usr/bin/env python3
import sys,yaml,os
items=list(yaml.safe_load_all(sys.stdin)); count=0
mapping={'SPRING_CLOUD_CONFIG_NAME':'NAME','SPRING_CLOUD_CONFIG_URI':'URI','SPRING_CLOUD_CONFIG_LABEL':'LABEL','SPRING_CLOUD_CONFIG_PROFILE':'PROFILE','SPRING_PROFILES_ACTIVE':'PROFILE','active_profile_env':'PROFILE','spring_config_url_env':'URI','spring_config_label_env':'LABEL'}
for d in items:
    if not isinstance(d,dict) or d.get('kind')!='Deployment': continue
    for c in d['spec']['template']['spec']['containers']:
        if c.get('name')!='datashare': continue
        env=c.setdefault('env',[])
        env[:]=[e for e in env if e.get('name') not in set(mapping)|{'PARTNER_POLICY'}]
        env.extend({'name':k,'value':os.environ['DATASHARE_CONFIG_'+v]} for k,v in mapping.items()); count+=1
if not count: sys.exit('No Datashare application container found in chart')
yaml.safe_dump_all(items,sys.stdout,sort_keys=False)
PYRENDER
  python3 -c 'import yaml' || die 'Python PyYAML required for Datashare Helm renderer'
  chmod 700 "$renderer"
  install_chart injiweb datashare-inji mosip/datashare "$DATASHARE_CHART" \
    -f "$(repo_path inji-web "$WEB_REF")/deploy/inji-web/datashare-values.yaml" --post-renderer "$renderer"
  datashare_apply_live_config
  rollout_with_placeholders injiweb datashare-inji
  configure_datashare_host
}
web_deploy(){
  local upstream svc_json
  rollout_with_placeholders injiweb mimoto
  svc_json=$(kubectl -n injiweb get svc mimoto -o json) || die 'Mimoto service missing in injiweb'
  upstream=$(printf '%s' "$svc_json" | python3 -c 'import json,sys; d=json.load(sys.stdin); ports=d["spec"]["ports"]; p=next((p for p in ports if p["port"]==80),None) or next((p for p in ports if "http" in p.get("name", "") and "https" not in p.get("name", "")),None) or (ports[0] if len(ports)==1 else None); assert p, "Ambiguous Mimoto service port"; print(d["metadata"]["name"]+"."+d["metadata"]["namespace"]+(":"+str(p["port"]) if p["port"]!=80 else ""))') || die 'Cannot identify Mimoto HTTP service port'
  log "Inji Web Nginx upstream: $upstream"
  [[ -n "$INJIWEB_HOST" ]] || require_host 'Inji Web hostname' injiweb-host INJIWEB_HOST
  install_chart injiweb injiweb mosip/injiweb "$WEB_CHART" \
    --set-string "inji_web.inji_web_service_host=$upstream" \
    --set-string "inji_web.configmaps.injiweb-ui.MIMOTO_URL=https://$INJIWEB_HOST/v1/mimoto" \
    --set-string "istio.hosts[0]=$INJIWEB_HOST"
  rollout_with_placeholders injiweb injiweb
}

app_rollout(){ local namespace="$1" deployment; while IFS= read -r deployment; do
  [[ -n "$deployment" ]] || continue; rollout_with_placeholders "$namespace" "$deployment";
  done < <(kubectl -n "$namespace" get deployment -o name)
}
deploy_apps(){
  helm_repos
  require_dbs
  certify_db_validate
  copy_all_config_secrets
  ask 'Public DNS with trusted TLS certificate? (Y/n)' "$VALID_TLS" VALID_TLS
  [[ "$VALID_TLS" == Y || "$VALID_TLS" == n ]] || die 'Expected Y or n for TLS'
  certify_deploy
  app_rollout inji-certify
  verify_deploy
  app_rollout injiverify
  [[ -n "$INJIWEB_HOST" ]] || require_host 'Inji Web hostname' injiweb-host INJIWEB_HOST
  put_host injiweb-host "$INJIWEB_HOST" SPRING_CLOUD_CONFIG_SERVER_OVERRIDES_
  config_rollout
  datashare_deploy
  mimoto_deploy
  web_deploy
  app_rollout inji-certify
  app_rollout injiverify
  app_rollout injiweb
}
status(){
  log 'Helm releases'; helm list -n inji-certify -a || true; helm list -n injiverify -a || true; helm list -n injiweb -a || true
  log 'Pods'; kubectl -n inji-certify get pods || true; kubectl -n injiverify get pods || true; kubectl -n injiweb get pods || true
}
if [[ "$MODE" != --status && "$MODE" != --repair-placeholders && "$MODE" != --repair-web ]]; then
  select_versions
  case "$MODE" in --certify-db|--db-init|--deploy|--all) select_postgres ;; esac
fi
case "$MODE" in
 --repair-web) kube_preflight; helm_repos; web_deploy ;;
 --repair-placeholders) kube_preflight; if kubectl -n injiweb get deployment datashare-inji >/dev/null 2>&1; then datashare_config_preflight; datashare_apply_live_config; fi; repair_placeholders ;;
 --clone) clone_all ;;
 --certify-db) kube_preflight; clone_repo inji-certify "$CERTIFY_REF" "$(repo_path inji-certify "$CERTIFY_REF")"; helm_repos; init_one_db inji-certify "$CERTIFY_REF" inji_certify inji-certify postgres-init-certify "$(repo_path inji-certify "$CERTIFY_REF")/db_scripts/init_values.yaml"; certify_db_validate ;;
 --db-init) kube_preflight; clone_all; init_dbs ;;
 --deploy) kube_preflight; clone_all; deploy_apps ;;
 --all) kube_preflight; clone_all; init_dbs; deploy_apps ;;
 --status) status ;;
esac
log 'DONE'

