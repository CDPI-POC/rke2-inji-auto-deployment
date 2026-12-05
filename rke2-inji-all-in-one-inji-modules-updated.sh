#!/usr/bin/env bash
# RKE2 + Istio + CDPI-POC/wallet-deployment external stack (new TEST cluster only)
set -Eeuo pipefail
umask 077
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Standalone settings; override via environment variables if needed.
: "${RKE2_VERSION:=v1.34.12+rke2r1}"
: "${ISTIO_VERSION:=1.32.0}"
: "${EXPECTED_CONTEXT:=}"
: "${REPO_URL:=https://github.com/CDPI-POC/wallet-deployment.git}"
: "${GIT_REF:=main}"
: "${DATA_LOSS_ACK:=NO}"
: "${KAFKA_MIN_NODES:=3}"
: "${ALLOW_SMALL_CLUSTER:=NO}"
: "${AGENT_SSH_USER:=ubuntu}"
: "${MINIO_ALREADY_DEPLOYED:=NO}"
: "${MINIO_IMAGE:=docker.io/technoforte2023/minio:dev}"
: "${MINIO_CHART_VERSION:=10.1.6}"
: "${S3_CREDENTIALS_CONFIGURED:=NO}"
: "${CERTIFY_REPO_URL:=https://github.com/inji/inji-certify.git}"
: "${CERTIFY_GIT_REF:=v0.14.0}"
: "${CERTIFY_DB_CHART_VERSION:=0.0.1-develop}"

LOG_DIR="${ROOT_DIR}/logs"; mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/deploy-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG_FILE") 2>&1
trap 'echo "ERROR at line ${LINENO}; inspect ${LOG_FILE}" >&2' ERR
info(){ echo "[$(date -Is)] $*"; }
fail(){ echo "ERROR: $*" >&2; exit 1; }
need(){ command -v "$1" >/dev/null || fail "Missing command: $1"; }
ask(){ local label="$1" variable="$2" default="${3:-}" answer; read -r -p "${label} [${default}]: " answer; printf -v "$variable" '%s' "${answer:-$default}"; }
confirm(){ local reply; read -r -p "$1 (type ${2}): " reply; [[ "$reply" == "$2" ]] || fail "Confirmation not received"; }

# ---------------------------------------------------------------------------
# NO STATE FILE. Every stage first checks whether its RESULT already exists in the
# cluster (helm release "deployed", pods Ready, ...). If yes -> skip. If no -> run.
# So after a failure or Ctrl+C, rerunning the same command continues at the stage
# whose result is missing/broken.   FORCE_STEP=<name> forces one stage to rerun.
# NOTE: stages run in the current shell (not inside `if`/`||`) so `set -e` still
# works inside them and exported variables are preserved.
# ---------------------------------------------------------------------------
CURRENT_STEP=""
on_interrupt(){ echo; echo "INTERRUPTED during step '${CURRENT_STEP:-?}'. Rerun the same command: it resumes from this step." >&2; exit 130; }
trap on_interrupt INT TERM
trap 'echo "ERROR at line ${LINENO} in step '"'"'${CURRENT_STEP:-?}'"'"'; fix it and rerun the same command to resume from this step. Log: ${LOG_FILE}" >&2' ERR
# A rerun = the cluster already exists / external stack already started (derived from the cluster, not a file).
resuming(){ systemctl is-active --quiet rke2-server; }
resuming_external(){ helm -n postgres status postgres >/dev/null 2>&1; }

# STUCK RELEASE HANDLING: any release that is not "deployed" (pending-install, pending-upgrade,
# pending-rollback, failed, uninstalling, unknown ...) is uninstalled so the stage installs it again.
# Not applied to postgres or the DB-initialization releases (see STEP_RELEASES).
heal_release(){ # ns release
  local info st rev
  info="$(helm -n "$1" status "$2" -o json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["info"]["status"], d.get("version",0))' 2>/dev/null || true)"
  [[ -n "$info" ]] || return 0
  read -r st rev <<< "$info"
  [[ "$st" == deployed ]] && return 0
  info "Release $1/$2 is stuck ('$st', revision $rev); uninstalling it so it is installed again"
  helm -n "$1" uninstall "$2" --wait --timeout 5m || helm -n "$1" uninstall "$2" --no-hooks
  # Keycloak ships its own PostgreSQL: a never-completed first install leaves a PVC whose password
  # no longer matches the next install, so drop that (empty, never-deployed) data too.
  if [[ "$1/$2" == keycloak/keycloak && "$rev" == 1 ]]; then
    kubectl -n keycloak delete pvc -l app.kubernetes.io/instance=keycloak --ignore-not-found --wait=false || true
  fi
}

# ---------------------------------------------------------------------------
# RESULT CHECKS: a step is skipped when its RESULT already exists in the cluster
#. A broken/half-done result fails the
# check, so that step runs again. Usage: run_step_chk NAME CHECK_FN RUN_FN...
# ---------------------------------------------------------------------------
helm_deployed(){ # ns release  -> true only if status == deployed
  [[ "$(helm -n "$1" status "$2" -o json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["info"]["status"])' 2>/dev/null || true)" == deployed ]]
}
pod_ready(){ # ns pod -> true if pod Ready
  [[ "$(kubectl -n "$1" get pod "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)" == True ]]
}
ns_pods_ready(){ # ns -> true if >=1 pod and every non-completed pod is fully Ready
  kubectl -n "$1" get pods -o json 2>/dev/null | python3 -c '
import json,sys
pods=[p for p in json.load(sys.stdin)["items"] if p["status"].get("phase")!="Succeeded"]
ok=bool(pods)
for p in pods:
    cs=p["status"].get("containerStatuses") or []
    if p["status"].get("phase")!="Running" or not cs or not all(c.get("ready") for c in cs): ok=False
sys.exit(0 if ok else 1)' 2>/dev/null
}
deploy_available(){ # ns deployment
  [[ "$(kubectl -n "$1" get deploy "$2" -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)" =~ ^[1-9][0-9]*$ ]]
}
# Releases each stage creates (ns/release); a stuck one is uninstalled + reinstalled before the stage reruns.
# Deliberately NOT listed: postgres, postgres-init (MOSIP DB init) and postgres-init-certify (Certify DB init).
declare -A STEP_RELEASES=(
  [ext_iam]="keycloak/keycloak"
  [ext_keycloak_init]="keycloak/keycloak-init"
  [ext_softhsm]="softhsm/softhsm-kernel softhsm/softhsm-ida"
  [ext_minio]="minio/minio minio/istio-addons"
  [ext_activemq]="activemq/activemq"
  [ext_kafka]="kafka/kafka"
  [ext_mosip_modules]="conf-secrets/conf-secrets config-server/config-server artifactory/artifactory keymanager/kernel-keygen keymanager/keymanager websub/websub-consolidator websub/websub"
)
# Name patterns for releases created by add-on scripts whose exact names are not known here.
declare -A STEP_RELEASE_PATTERN=( [ext_esignet_addon]='esignet|redis|mock|oidc' [inji_apps]='certify|verify|mimoto|inji|datashare' )
run_step_chk(){
  local name="$1" check="$2"; shift 2
  if [[ "${FORCE_STEP:-}" != "$name" ]] && "$check" >/dev/null 2>&1; then
    info "[SKIP] $name: result already present"
    return 0
  fi
  CURRENT_STEP="$name"
  info "[RUN ] $name: result not present, running"
  # clean up never-deployed leftovers (interrupted FIRST install) of this stage's releases
  local pair; for pair in ${STEP_RELEASES[$name]:-}; do heal_release "${pair%%/*}" "${pair#*/}"; done
  # stages created by external add-on scripts: heal every non-deployed release whose name matches (never postgres*)
  local pat="${STEP_RELEASE_PATTERN[$name]:-}" rns rname
  if [[ -n "$pat" ]]; then
    while read -r rns rname; do [[ -n "$rname" ]] && heal_release "$rns" "$rname"; done < <(
      helm list -A --all -o json 2>/dev/null | python3 -c '
import json,sys,re
for x in json.load(sys.stdin):
    if re.search(sys.argv[1], x["name"]) and "postgres" not in x["name"] and x["status"]!="deployed":
        print(x["namespace"], x["name"])' "$pat" 2>/dev/null || true)
  fi
  "$@"
  CURRENT_STEP=""
  info "[DONE] $name"
}

# ---- checks for each stage (defined as functions so they run in the current shell) ----
chk_rke2(){ systemctl is-active --quiet rke2-server && KUBECONFIG=/etc/rancher/rke2/rke2.yaml /var/lib/rancher/rke2/bin/kubectl get nodes --no-headers 2>/dev/null | awk '$2!="Ready"{bad=1} END{exit !(NR>0 && !bad)}'; }
chk_rke2_ingress(){ cmp -s "$ROOT_DIR/config/rke2-ingress-nginx-config.yaml" /var/lib/rancher/rke2/server/manifests/rke2-ingress-nginx-config.yaml && kubectl -n kube-system get helmchartconfig rke2-ingress-nginx; }
cm_keys_filled(){ # ns cm key... -> true only if the ConfigMap exists and EVERY key is non-empty
  local ns="$1" cm="$2"; shift 2
  kubectl -n "$ns" get cm "$cm" -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin).get("data") or {}
sys.exit(0 if all(d.get(k,"").strip() for k in sys.argv[1:]) else 1)' "$@"
}
chk_configmaps(){
  cm_keys_filled default global mosip-postgres-host mosip-iam-external-host mosip-activemq-host mosip-kafka-host mosip-minio-host mosip-prereg-host mosip-resident-host mosip-api-host mosip-api-internal-host mosip-admin-host mosip-pmp-host mosip-compliance-host mosip-esignet-host mosip-signup-host \
  && cm_keys_filled config-server inji-stack-config esignet-insurance-host esignet-mock-host inji-datashare-host injicertify-farmer-host injicertify-insurance-host injicertify-mock-host injicertify-mosipid-host injicertify-student-host injiverify-host injiweb-host mockidentitysystem-host mosip-api-cre-internal-host mosipid-esignet-farmer-host mosipid-esignet-insurance-host mosipid-esignet-student-host mosipid-identity-esignet-host sunbird-url
}
chk_storage(){ kubectl get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' | grep -q .; }
# Istio stage = istiod + ingress gateway + the MOSIP shared part (internal gateway, Gateways "public"/"internal").
chk_istio(){ deploy_available istio-system istiod && deploy_available istio-system istio-ingressgateway \
  && deploy_available istio-system istio-ingressgateway-internal && helm_deployed istio-system mosip-shared-gateways \
  && kubectl -n istio-system get gateways.networking.istio.io public internal; }
chk_clone_repo(){ [[ -d "$REPO_DIR/.git" && -f "$EXTERNAL_HOME/postgres/install.sh" && -f "$EXTERNAL_HOME/kafka/install.sh" ]]; }
chk_clone_certify(){ [[ -d "$CERTIFY_REPO_DIR/.git" && -f "$CERTIFY_REPO_DIR/db_scripts/init_db.sh" && -f "$CERTIFY_REPO_DIR/db_scripts/init_values.yaml" ]]; }
chk_postgres(){ helm_deployed postgres postgres && kubectl -n postgres get sts postgres-postgresql -o jsonpath='{.status.readyReplicas}' | grep -Eq '^[1-9]'; }
chk_mosip_db(){ helm_deployed postgres postgres-init; }
chk_iam(){ helm_deployed keycloak keycloak && ns_pods_ready keycloak; }
chk_keycloak_init(){ helm_deployed keycloak keycloak-init; }
chk_softhsm(){ helm_deployed softhsm softhsm-kernel && helm_deployed softhsm softhsm-ida && ns_pods_ready softhsm; }
chk_minio(){ helm_deployed minio minio && helm_deployed minio istio-addons && deploy_available minio minio \
  && kubectl -n minio get deploy minio -o jsonpath='{.spec.template.spec.containers[0].image}' | grep -qF -- "${MINIO_IMAGE#*/}"; }
# cred.sh result = configmap/s3 + secret/s3 in namespace s3 (or S3_CREDENTIALS_CONFIGURED=YES to force skip).
chk_s3_credentials(){ [[ "${S3_CREDENTIALS_CONFIGURED:-NO}" == YES ]] || { kubectl -n s3 get configmap s3 && kubectl -n s3 get secret s3; }; }
chk_activemq(){ helm_deployed activemq activemq && pod_ready activemq activemq-activemq-artemis-master-0; }
chk_kafka(){ helm_deployed kafka kafka && pod_ready kafka kafka-0 && pod_ready kafka kafka-zookeeper-0; }
chk_mosip_modules(){ helm_deployed conf-secrets conf-secrets && helm_deployed config-server config-server && helm_deployed artifactory artifactory \
  && helm_deployed keymanager kernel-keygen && helm_deployed keymanager keymanager \
  && helm_deployed websub websub-consolidator && helm_deployed websub websub; }
# eSignet add-on: skipped entirely unless RUN_ESIGNET_ADDONS=YES. Done = EVERY expected component has a
# release (esignet, oidc-ui, redis, mock-identity-system, mock relying party), all esignet/redis/mock/oidc
# releases are "deployed", and the esignet namespace (if present) has all pods Ready.
chk_esignet_addon(){
  [[ "${RUN_ESIGNET_ADDONS:-NO}" == YES ]] || return 0
  helm list -A --all -o json 2>/dev/null | python3 -c '
import json,sys,re
r=[x for x in json.load(sys.stdin) if "postgres" not in x["name"]]
def has(p): return any(re.search(p,x["name"]) for x in r)
need=[r"^esignet$", r"oidc", r"^redis$", r"mock-identity", r"relying"]
mine=[x for x in r if re.search("esignet|redis|mock|oidc",x["name"])]
sys.exit(0 if all(has(p) for p in need) and all(x["status"]=="deployed" for x in mine) else 1)' 2>/dev/null || return 1
  ! kubectl get ns esignet >/dev/null 2>&1 || ns_pods_ready esignet
}
# Inji apps (Certify, Verify, Mimoto, Inji Web, Datashare): skipped only when each component has a release
# and EVERY inji release is "deployed" (db-init releases, which contain "postgres", are ignored here).
chk_inji_apps(){
  helm list -A --all -o json 2>/dev/null | python3 -c '
import json,sys,re
r=[x for x in json.load(sys.stdin) if "postgres" not in x["name"]]
def has(p): return any(re.search(p,x["name"]) for x in r)
need=["certify","verify","mimoto","inji-?web|injiweb","datashare"]
inji=[x for x in r if re.search("certify|verify|mimoto|inji|datashare",x["name"])]
ok=all(has(p) for p in need) and all(x["status"]=="deployed" for x in inji)
sys.exit(0 if ok else 1)' 2>/dev/null
}
chk_certify_db(){ helm_deployed inji-certify postgres-init-certify; }
# Refuse to treat a half-installed Helm release as done (e.g. after Ctrl+C).
helm_release_ok(){ # ns name
  local st; st="$(helm -n "$1" status "$2" -o json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["info"]["status"])' 2>/dev/null || true)"
  [[ -z "$st" || "$st" == deployed ]] || fail "Helm release $2 in namespace $1 is '$st' (interrupted?). Run: helm -n $1 uninstall $2   (or helm -n $1 rollback $2) and rerun to resume."
}
[[ $EUID == 0 ]] || fail "Run as root on the NEW RKE2 SERVER VM (sudo ./deploy.sh ...)"
need curl; need git; need tar; need awk; need sed; need sha256sum
MODE="${1:---all}"
[[ "$MODE" =~ ^(--all|--cluster|--istio|--clone|--kubeconfig|--configmaps|--storage|--external|--db-init|--certify-db|--resume-external|--resume-all|--mosip-modules|--esignet-addons|--artifactory-image|--inji-apps|--inji-clone|--inji-db|--inji-deploy|--nginx|--nginx-preflight|--nginx-status|--nginx-standard-ports|--nginx-sync|--istio-mosip|--mimoto-gateway|--istio-preflight|--istio-repair|--nginx-validate|--status)$ ]] || fail "Usage: $0 [--all|--cluster|--istio|--clone|--configmaps|--storage|--external|--db-init|--certify-db|--resume-external|--resume-all|--mosip-modules|--esignet-addons|--artifactory-image|--inji-apps|--inji-clone|--inji-db|--inji-deploy|--nginx|--nginx-preflight|--nginx-status|--nginx-standard-ports|--nginx-sync|--istio-mosip|--mimoto-gateway|--istio-preflight|--istio-repair|--nginx-validate|--status]"
: "${RKE2_VERSION:=v1.34.12+rke2r1}" "${ISTIO_VERSION:=1.32.0}" "${GIT_REF:=main}" "${REPO_URL:=https://github.com/CDPI-POC/wallet-deployment.git}"
: "${DEPLOYMENT_ID:=inji-external-test}" "${DATA_LOSS_ACK:=NO}" "${KAFKA_MIN_NODES:=3}"
# Clone into the invoking user's home, even when this script runs with sudo.
DEPLOY_USER="${DEPLOY_USER:-${SUDO_USER:-$(id -un)}}"
if [[ "$DEPLOY_USER" == root && "$ROOT_DIR" == /home/*/* ]]; then
  candidate="${ROOT_DIR#/home/}"; candidate="${candidate%%/*}"
  if getent passwd "$candidate" >/dev/null 2>&1; then DEPLOY_USER="$candidate"; fi
fi
DEPLOY_HOME="$(getent passwd "$DEPLOY_USER" | cut -d: -f6)"
[[ -n "$DEPLOY_HOME" && -d "$DEPLOY_HOME" ]] || fail "Cannot determine home directory for $DEPLOY_USER"
REPO_DIR="${REPO_DIR:-$DEPLOY_HOME/wallet-deployment}"
EXTERNAL_HOME="${REPO_DIR}/deployment/inji/external"
CERTIFY_REPO_DIR="${CERTIFY_REPO_DIR:-$DEPLOY_HOME/inji-certify-v0.14.0}"
[[ "$REPO_DIR" == /* && "$REPO_DIR" != / ]] || fail "REPO_DIR must be an absolute path"

valid_ipv4(){
  local ip="$1" octet
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS=.; read -r -a octets <<< "$ip"
  for octet in "${octets[@]}"; do ((10#$octet <= 255)) || return 1; done
}
install_rke2(){
  local total server_ip ssh_user agent_ip token node idx cmd
  local -a agents=()
  need ip
  ask 'How many total RKE2 nodes (1 server + remaining agents)?' total '1'
  [[ "$total" =~ ^[1-9][0-9]*$ ]] || fail 'Enter a positive integer node count'
  ((total <= 50)) || fail 'Maximum 50 nodes supported by this interactive installer'
  ask 'RKE2 control-plane/server node IP (this machine)' server_ip ''
  valid_ipv4 "$server_ip" || fail 'Invalid server IP'
  # Do not accidentally advertise an address absent from this host.
  ip -o -4 addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$server_ip" || fail "Server IP $server_ip is not assigned to this host"
  if ((total > 1)); then
    need ssh; need ip
    ask 'SSH username on agent nodes (passwordless sudo required)' ssh_user "${AGENT_SSH_USER:-ubuntu}"
    [[ "$ssh_user" =~ ^[a-z_][a-z0-9_-]*$ ]] || fail 'Invalid SSH username'
    for ((idx=1;idx<total;idx++)); do
      ask "Agent node $idx IP" agent_ip ''
      valid_ipv4 "$agent_ip" || fail "Invalid agent IP: $agent_ip"
      [[ "$agent_ip" != "$server_ip" ]] || fail 'Agent IP equals server IP'
      for node in "${agents[@]}"; do [[ "$node" != "$agent_ip" ]] || fail "Duplicate agent IP $agent_ip"; done
      agents+=("$agent_ip")
    done
    info 'Checking SSH and passwordless sudo on all agents before modifying anything'
    for node in "${agents[@]}"; do
      ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "$ssh_user@$node" 'sudo -n true && command -v curl >/dev/null && command -v systemctl >/dev/null && test ! -e /etc/rancher/rke2/config.yaml && test ! -e /var/lib/rancher/rke2/agent' || fail "Agent $node preflight failed (SSH, sudo, curl or existing RKE2 state)"
    done
  fi
  if ! systemctl is-active --quiet rke2-server; then
    [[ ! -e /etc/rancher/rke2/config.yaml && ! -e /var/lib/rancher/rke2/server ]] || fail 'Existing RKE2 configuration/state detected; refusing overwrite'
    mkdir -p /etc/rancher/rke2
    printf 'node-ip: "%s"\ntls-san:\n  - "%s"\n' "$server_ip" "$server_ip" > /etc/rancher/rke2/config.yaml
    info "Installing RKE2 server ${RKE2_VERSION}"
    curl -fsSL https://get.rke2.io -o "${ROOT_DIR}/rke2-install.sh"
    INSTALL_RKE2_VERSION="$RKE2_VERSION" INSTALL_RKE2_TYPE=server sh "${ROOT_DIR}/rke2-install.sh"
    systemctl enable --now rke2-server
  else
    info 'Existing RKE2 server is active; not changing its configuration'
  fi
  export KUBECONFIG=/etc/rancher/rke2/rke2.yaml
  export PATH="/var/lib/rancher/rke2/bin:/usr/local/bin:$PATH"
  local n=0
  until kubectl get nodes >/dev/null 2>&1; do ((n+=1)); ((n<=120)) || fail 'RKE2 API did not start'; sleep 5; done
  if ((total > 1)); then
    token="$(cat /var/lib/rancher/rke2/server/node-token)"
    for node in "${agents[@]}"; do
      info "Installing RKE2 agent on $node"
      # Send a temporary agent setup script over SSH; token is delivered separately via stdin.
      # Avoid exposing the token in arguments or log output.
      ssh -o BatchMode=yes -o ConnectTimeout=10 "$ssh_user@$node" "sudo -n mkdir -p /etc/rancher/rke2"
      printf 'server: "https://%s:9345"\ntoken: "%s"\n' "$server_ip" "$token" | \
        ssh -o BatchMode=yes "$ssh_user@$node" 'sudo -n tee /etc/rancher/rke2/config.yaml >/dev/null && sudo -n chmod 600 /etc/rancher/rke2/config.yaml'
      ssh -o BatchMode=yes "$ssh_user@$node" \
        "curl -fsSL https://get.rke2.io | sudo -n env INSTALL_RKE2_VERSION='$RKE2_VERSION' INSTALL_RKE2_TYPE=agent sh - && sudo -n systemctl enable --now rke2-agent"

    done
  fi
  n=0
  local observed
  until [[ "$(kubectl get nodes --no-headers 2>/dev/null | wc -l)" -ge "$total" ]]; do
    ((n+=1)); ((n<=120)) || fail "Timed out waiting for $total nodes to register"; sleep 5
  done
  kubectl wait --for=condition=Ready node --all --timeout=600s
  observed="$(kubectl get nodes --no-headers | wc -l)"
  info "Requested $total nodes; registered $observed nodes"
  configure_kubeconfig
  info 'RKE2 ready'; kubectl get nodes -o wide
}

# Set up a persistent kubeconfig for root and the invoking user.
configure_kubeconfig(){
  local src="/etc/rancher/rke2/rke2.yaml" target
  [[ -s "$src" ]] || fail "RKE2 kubeconfig missing: $src. Run --cluster first, or set KUBECONFIG to an existing cluster config."
  mkdir -p /root/.kube
  install -m 600 "$src" /root/.kube/config
  if [[ "$DEPLOY_USER" != root ]]; then
    target="$DEPLOY_HOME/.kube"
    install -d -m 700 -o "$DEPLOY_USER" "$target"
    install -m 600 -o "$DEPLOY_USER" "$src" "$target/config"
  fi
  info "Kubeconfig configured for root and ${DEPLOY_USER}"
}
setup_kube(){
  export PATH="/var/lib/rancher/rke2/bin:/usr/local/bin:$PATH"
  if [[ -z "${KUBECONFIG:-}" ]]; then
    if [[ -s /etc/rancher/rke2/rke2.yaml ]]; then
      export KUBECONFIG=/etc/rancher/rke2/rke2.yaml
      configure_kubeconfig
    elif [[ -s /root/.kube/config ]]; then
      export KUBECONFIG=/root/.kube/config
    else
      fail "No kubeconfig found. Run sudo bash deploy.sh --cluster, or provide KUBECONFIG=/path/to/config."
    fi
  fi
  [[ -s "$KUBECONFIG" ]] || fail "KUBECONFIG does not exist or is empty: $KUBECONFIG"
  need kubectl
  local api current
  api="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)"
  [[ -n "$api" && "$api" != http://localhost:8080 ]] || fail "Kubeconfig has no valid API endpoint: $KUBECONFIG"
  info "Kubernetes API endpoint: $api"
  kubectl --request-timeout=15s cluster-info >/dev/null || fail "Cannot connect to Kubernetes API: $api"
  current="$(kubectl config current-context)"
  info "Kubernetes context: $current"
  if [[ -n "$EXPECTED_CONTEXT" && "$current" != "$EXPECTED_CONTEXT" ]]; then
    fail "Unexpected context: $current; expected $EXPECTED_CONTEXT"
  fi
  kubectl get nodes -o wide
}
install_helm(){
  if ! command -v helm >/dev/null; then
    curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 -o "${ROOT_DIR}/get-helm-3.sh"
    bash "${ROOT_DIR}/get-helm-3.sh"
  fi
  # Only add missing repos and only refresh when something was added (or HELM_REPO_UPDATE=YES).
  local added=0 name url
  while read -r name url; do
    if ! helm repo list 2>/dev/null | awk 'NR>1{print $1}' | grep -qx "$name"; then helm repo add "$name" "$url"; added=1; fi
  done <<'REPOS'
mosip https://mosip.github.io/mosip-helm
bitnami https://charts.bitnami.com/bitnami
kafka-ui https://provectus.github.io/kafka-ui-charts
REPOS
  if [[ "$added" == 1 || "${HELM_REPO_UPDATE:-NO}" == YES ]]; then
    helm repo update
  else
    info 'Helm repositories already configured; skipping repo update (set HELM_REPO_UPDATE=YES to force)'
  fi
}
# MOSIP shared ingress stage. Existing control plane and public ingress are untouched.
mosip_shared_istio(){
  local public internal version image work answer existing ns key actual
  public="${MOSIP_PUBLIC_API_HOST:-$(kubectl -n default get cm global -o jsonpath='{.data.mosip-api-host}' 2>/dev/null || true)}"
  internal="${MOSIP_INTERNAL_API_HOST:-$(kubectl -n default get cm global -o jsonpath='{.data.mosip-api-internal-host}' 2>/dev/null || true)}"
  public="${public:-api.cdpi.idencode.link}"; internal="${internal:-api-internal.cdpi.idencode.link}"
  if [[ -t 0 ]]; then
    read -r -p "Public API hostname [$public]: " answer; public="${answer:-$public}"
    read -r -p "Internal API hostname [$internal]: " answer; internal="${answer:-$internal}"
  fi
  python3 - "$public" "$internal" <<'PYHOST'
import re,sys
p,i=sys.argv[1:]
for h in (p,i):
    if len(h)>253 or '.' not in h or not all(re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?',x) for x in h.split('.')): raise SystemExit('Invalid hostname: '+h)
if p==i: raise SystemExit('Public and internal hostnames must differ')
PYHOST
  image=$(kubectl -n istio-system get deploy istiod -o jsonpath='{.spec.template.spec.containers[?(@.name=="discovery")].image}')
  version="${image##*:}"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Cannot determine exact Istio version from $image" >&2; return 1; }
  kubectl -n istio-system rollout status deploy/istio-ingressgateway --timeout=300s
  for ns in default config-server; do
    for key in mosip-api-host mosip-api-internal-host; do
      actual=$(kubectl -n "$ns" get cm global -o "jsonpath={.data.$key}" 2>/dev/null || true)
      if [[ "$key" == mosip-api-host ]]; then existing="$public"; else existing="$internal"; fi
      [[ -z "$actual" || "$actual" == "$existing" ]] || { echo "ConfigMap $ns/global $key=$actual differs from $existing; reconcile application configuration first" >&2; return 1; }
    done
  done
  echo "Istio $version; public=$public; internal=$internal (ClusterIP only)"
  kubectl -n istio-system get gateways.networking.istio.io
  read -r -p 'Type APPLY_MOSIP_ISTIO to continue: ' answer
  [[ "$answer" == APPLY_MOSIP_ISTIO ]] || { echo 'Cancelled'; return 1; }
  work=$(mktemp -d)
  mkdir -p "$work/chart/templates"
  cat > "$work/chart/Chart.yaml" <<'CHART'
apiVersion: v2
name: mosip-shared-gateways
version: 0.1.0
CHART
  cat > "$work/chart/templates/gateways.yaml" <<YAML
apiVersion: networking.istio.io/v1beta1
kind: Gateway
metadata:
  name: public
  namespace: istio-system
spec:
  selector:
    istio: ingressgateway
  servers:
  - hosts: ["$public"]
    port: {name: http, number: 80, protocol: HTTP}
---
apiVersion: networking.istio.io/v1beta1
kind: Gateway
metadata:
  name: internal
  namespace: istio-system
spec:
  selector:
    istio: ingressgateway-internal
  servers:
  - hosts: ["$internal"]
    port: {name: http, number: 80, protocol: HTTP}
YAML
  # Do not adopt or overwrite an existing upstream Helm release or gateway.
  if helm status istio-addons -n istio-system >/dev/null 2>&1; then
    echo 'Existing upstream istio-addons release detected; preserving it. Verify its Gateway hosts manually.' >&2
    return 1
  fi
  for existing in public internal; do
    if kubectl -n istio-system get gateways.networking.istio.io "$existing" >/dev/null 2>&1; then
      actual=$(kubectl -n istio-system get gateways.networking.istio.io "$existing" -o jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}')
      [[ "$actual" == mosip-shared-gateways ]] || { echo "Existing Gateway $existing not owned by this automation; stopping" >&2; return 1; }
    fi
  done
  kubectl apply --dry-run=server -f "$work/chart/templates/gateways.yaml" >/dev/null
  if ! kubectl -n istio-system get deploy istio-ingressgateway-internal >/dev/null 2>&1; then
    local gateway_chart='' candidate chart_app
    for candidate in "${MOSIP_ISTIO_GATEWAY_CHART:-}" "${ROOT_DIR:-$PWD}/istio-$version/manifests/charts/gateway" "${DEPLOY_HOME:-/home/${DEPLOY_USER:-mosipuser}}/istio-$version/manifests/charts/gateway" "/home/mosipuser/rke2-inji-local-minio/istio-$version/manifests/charts/gateway"; do
      [[ -n "$candidate" && -f "$candidate/Chart.yaml" ]] || continue
      chart_app=$(helm show chart "$candidate" | awk '$1=="appVersion:" {gsub(/["\047]/,"",$2); print $2}')
      if [[ "$chart_app" == "$version" ]]; then gateway_chart="$candidate"; break; fi
      echo "Skipping chart $candidate: appVersion=$chart_app, expected $version" >&2
    done
    if [[ -z "$gateway_chart" ]]; then
      helm repo add istio https://istio-release.storage.googleapis.com/charts --force-update
      helm repo update istio
      if ! helm pull istio/gateway --version "$version" --destination "$work"; then
        echo "No matching gateway chart; set MOSIP_ISTIO_GATEWAY_CHART to the version-matched local chart" >&2; return 1
      fi
      gateway_chart="$work/gateway-$version.tgz"
    fi
    echo "Using Istio gateway chart: $gateway_chart"
    helm upgrade --install istio-ingressgateway-internal "$gateway_chart" -n istio-system --set service.type=ClusterIP --set labels.istio=ingressgateway-internal --set labels.app=istio-ingressgateway-internal --wait --atomic --timeout 10m
  fi
  kubectl -n istio-system rollout status deploy/istio-ingressgateway-internal --timeout=600s
  kubectl -n istio-system get deploy istio-ingressgateway-internal -o json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["spec"]["template"]["metadata"]["labels"].get("istio")=="ingressgateway-internal", "Internal selector mismatch"'
  kubectl -n istio-system get svc istio-ingressgateway-internal -o json | python3 -c 'import json,sys; s=json.load(sys.stdin)["spec"]; assert s["type"]=="ClusterIP" and not s.get("externalIPs") and any(p["port"]==80 for p in s["ports"]), "Internal service must be private with port 80"'
  helm upgrade --install mosip-shared-gateways "$work/chart" -n istio-system --atomic --wait --timeout 5m
  rm -rf "$work"
  kubectl -n istio-system get gateways.networking.istio.io public internal
  kubectl -n istio-system get svc istio-ingressgateway-internal
  echo 'Shared Gateways installed. Existing VirtualServices preserved. Private DNS/Nginx and Mimoto mapping require separate validation.'
}

install_istio(){
  setup_kube
  if kubectl -n istio-system get deploy istiod >/dev/null 2>&1; then
    info 'Istio control-plane already present; verifying'
  else
    info "Installing Istio ${ISTIO_VERSION} with ingress gateway"
    local archive="${ROOT_DIR}/istio-${ISTIO_VERSION}-linux-amd64.tar.gz"
    [[ "$(uname -m)" == 'x86_64' ]] || fail 'This installer currently supports x86_64 only'
    curl -fsSL "https://github.com/istio/istio/releases/download/${ISTIO_VERSION}/istio-${ISTIO_VERSION}-linux-amd64.tar.gz" -o "$archive"
    tar -xzf "$archive" -C "$ROOT_DIR"
    "${ROOT_DIR}/istio-${ISTIO_VERSION}/bin/istioctl" install --set profile=demo -y
  fi
  kubectl -n istio-system rollout status deploy/istiod --timeout=600s
  kubectl -n istio-system get deploy istio-ingressgateway >/dev/null || fail 'Expected ingressgateway missing'
  kubectl -n istio-system rollout status deploy/istio-ingressgateway --timeout=600s
  mosip_shared_istio
  info 'Istio ready'
}
clone_repo(){
  local repo_parent
  repo_parent="$(dirname "$REPO_DIR")"
  mkdir -p "$repo_parent"
  if [[ -e "$REPO_DIR" && ! -d "$REPO_DIR/.git" ]]; then
    fail "$REPO_DIR exists but is not a Git repository; choose another REPO_DIR"
  fi
  if [[ ! -d "$REPO_DIR/.git" ]]; then
    info "Cloning repository to $REPO_DIR"
    if [[ "$DEPLOY_USER" == root ]]; then
      git clone --branch "$GIT_REF" "$REPO_URL" "$REPO_DIR"
    else
      runuser -u "$DEPLOY_USER" -- git clone --branch "$GIT_REF" "$REPO_URL" "$REPO_DIR"
    fi
  else
    info "Using existing local repository at $REPO_DIR (no automatic pull or checkout)"
  fi
  [[ -f "$REPO_DIR/deployment/inji/external/postgres/install.sh" ]] || fail "Missing PostgreSQL installer in $REPO_DIR"
  [[ -f "$REPO_DIR/deployment/inji/external/kafka/install.sh" ]] || fail "Missing Kafka installer in $REPO_DIR"
  info "Local repository revision: $(git -C "$REPO_DIR" rev-parse --short HEAD)"
}
# Clone a pinned Inji Certify release. Never automatically reset or pull an existing repository.
clone_certify_repo(){
  need git
  [[ "$CERTIFY_REPO_DIR" == /* && "$CERTIFY_REPO_DIR" != / ]] || fail 'CERTIFY_REPO_DIR must be an absolute path'
  if [[ -e "$CERTIFY_REPO_DIR" && ! -d "$CERTIFY_REPO_DIR/.git" ]]; then
    fail "$CERTIFY_REPO_DIR exists but is not a Git repository"
  fi
  if [[ ! -d "$CERTIFY_REPO_DIR/.git" ]]; then
    mkdir -p "$(dirname "$CERTIFY_REPO_DIR")"
    info "Cloning Inji Certify $CERTIFY_GIT_REF to $CERTIFY_REPO_DIR"
    if [[ "$DEPLOY_USER" == root ]]; then
      git clone --branch "$CERTIFY_GIT_REF" --depth 1 "$CERTIFY_REPO_URL" "$CERTIFY_REPO_DIR"
    else
      runuser -u "$DEPLOY_USER" -- git clone --branch "$CERTIFY_GIT_REF" --depth 1 "$CERTIFY_REPO_URL" "$CERTIFY_REPO_DIR"
    fi
  else
    info "Using existing Inji Certify checkout: $CERTIFY_REPO_DIR (no pull/checkout)"
  fi
  [[ -f "$CERTIFY_REPO_DIR/db_scripts/init_db.sh" && -f "$CERTIFY_REPO_DIR/db_scripts/init_values.yaml" ]] || fail 'Certify db_scripts missing'
  # Git may refuse to inspect a repository owned by DEPLOY_USER when invoked as root
  # (safe.directory protection). Validate using the checkout owner instead.
  local head_commit tag_commit
  if [[ "$DEPLOY_USER" == root ]]; then
    head_commit="$(git -C "$CERTIFY_REPO_DIR" rev-parse HEAD)"
    tag_commit="$(git -C "$CERTIFY_REPO_DIR" rev-parse "refs/tags/${CERTIFY_GIT_REF}^{commit}")"
  else
    head_commit="$(runuser -u "$DEPLOY_USER" -- git -C "$CERTIFY_REPO_DIR" rev-parse HEAD)"
    tag_commit="$(runuser -u "$DEPLOY_USER" -- git -C "$CERTIFY_REPO_DIR" rev-parse "refs/tags/${CERTIFY_GIT_REF}^{commit}")"
  fi
  [[ "$head_commit" == "$tag_commit" ]] || fail "Certify checkout HEAD $head_commit differs from tag $CERTIFY_GIT_REF ($tag_commit)"
  info "Pinned Certify revision: ${head_commit:0:12}"
}

# User-requested minimal MOSIP database selection. Does not run DB initialization.
configure_minimal_mosip_db_values(){
  local file="$REPO_DIR/deployment/inji/external/postgres/init_values.yaml"
  [[ -f "$file" ]] || fail "Missing $file"
  need python3
  # Preserve versions and all other chart settings while toggling only these keys.
  python3 - "$file" <<'PYDB'
import pathlib,sys,re
path=pathlib.Path(sys.argv[1]); s=path.read_text()
keys=re.findall(r'^  (mosip_[A-Za-z0-9_]+):\s*$', s, flags=re.M)
allowed={'mosip_keymgr','mosip_esignet','mosip_mockidentitysystem'}
if not allowed.issubset(set(keys)):
    raise SystemExit('ERROR: expected DB keys absent; init_values.yaml differs from reviewed repository')
for key in keys:
    pat=r'(?m)(^  '+re.escape(key)+r':\s*\n(?:^[ \t]{4,}[^\n]*\n)*?^[ \t]{4}enabled:[ \t]*)(true|false)'
    s,n=re.subn(pat,lambda m:m.group(1)+('true' if key in allowed else 'false'),s,count=1)
    if n!=1: raise SystemExit('ERROR: cannot safely update DB '+key)
if not path.with_suffix('.yaml.before-minimal').exists():
    path.with_suffix('.yaml.before-minimal').write_text(path.read_text())
path.write_text(s)
print('Configured MOSIP database init: '+', '.join(sorted(allowed)))
PYDB
}

# MOSIP upstream init removes the postgres-init Helm release and may modify data.
# A dedicated standalone mode permits safe resumption after PostgreSQL is installed.
init_mosip_db(){
  setup_kube; need helm; clone_repo
  local base="$REPO_DIR/deployment/inji/external/postgres"
  kubectl -n postgres rollout status statefulset/postgres-postgresql --timeout=180s
  configure_minimal_mosip_db_values
  if release_exists postgres postgres-init; then
    info 'MOSIP postgres-init release already exists; skipping initialization'
    return
  fi
  [[ "$DATA_LOSS_ACK" == YES ]] || fail 'MOSIP DB init blocked. Back up/review SQL and set DATA_LOSS_ACK=YES explicitly'
  info "MOSIP init values: $base/init_values.yaml"
  confirm 'MOSIP initialization could modify/drop data. Type INITIALIZE_MOSIP to proceed' INITIALIZE_MOSIP
  (cd "$base" && printf 'Y\n' | bash init_db.sh "$KUBECONFIG")
  release_exists postgres postgres-init || fail 'MOSIP initialization did not create postgres-init release'
  kubectl -n postgres get jobs
}

# Installs only Inji Certify DB init, using the release's init_values.yaml without
# executing its destructive init_db.sh helper. Does NOT delete releases or secrets.
init_certify_db(){
  setup_kube; need helm; need python3
  bash "$ROOT_DIR/deploy-inji-apps-addon.sh" --certify-db
}

# Interactive non-secret hostname configuration; safe to rerun on an existing cluster.
configure_configmaps(){
  setup_kube
  local global_exists=0 stack_exists=0 reply key value default ns tmp_global tmp_stack
  kubectl -n default get cm global >/dev/null 2>&1 && global_exists=1
  kubectl -n config-server get cm inji-stack-config >/dev/null 2>&1 && stack_exists=1
  if (( global_exists || stack_exists )); then
    info "Existing ConfigMaps detected; current values will be shown as defaults."
    confirm 'Update global and inji-stack-config ConfigMaps?' UPDATE
  fi
  info 'Enter each hostname or URL. Press Enter to accept the displayed default.'
  tmp_global="$(mktemp)"; tmp_stack="$(mktemp)"
  chmod 600 "$tmp_global" "$tmp_stack"
  local -a global_keys=(
    mosip-postgres-host mosip-iam-external-host
    mosip-activemq-host mosip-kafka-host
    "mosip-minio-host" mosip-prereg-host mosip-resident-host mosip-api-host mosip-api-internal-host mosip-admin-host mosip-pmp-host mosip-compliance-host mosip-esignet-host mosip-signup-host
  )
  local -a stack_keys=(
    esignet-insurance-host esignet-mock-host inji-datashare-host
    injicertify-farmer-host injicertify-insurance-host injicertify-mock-host
    injicertify-mosipid-host injicertify-student-host injiverify-host
    injiweb-host mockidentitysystem-host mosip-api-cre-internal-host
    mosipid-esignet-farmer-host mosipid-esignet-insurance-host
    mosipid-esignet-student-host mosipid-identity-esignet-host sunbird-url
  )
  local -a stack_defaults=(
    esignet-insurance.mosip1.idencode.link
    esignet-mock.mosip1.idencode.link
    datashare-inji.injiweb
    injicertify-farmer.mosip1.idencode.link
    injicertify-insurance.mosip1.idencode.link
    injicertify-mock.mosip1.idencode.link
    injicertify.mosip1.idencode.link
    injicertify-student.mosip1.idencode.link
    injiverify.mosip1.idencode.link
    injiweb.mosip1.idencode.link
    api.mosip1.idencode.link
    api-internal.mosip1.idencode.link
    esignet-farmer.mosip1.idencode.link
    esignet-insurance.mosip1.idencode.link
    esignet-student.mosip1.idencode.link
    esignet.mosip1.idencode.link
    http://10.3.1.146/registry
  )
  local -a global_defaults=(
    postgres-postgresql.postgres.svc.cluster.local
    iam.mosip1.idencode.link
    activemq.activemq.svc.cluster.local
    kafka.kafka.svc.cluster.local
    minio.minio.svc.cluster.local
    prereg.mosip1.idencode.link
    resident.mosip1.idencode.link
    api.mosip1.idencode.link
    api-internal.mosip1.idencode.link
    admin.mosip1.idencode.link
    pmp.mosip1.idencode.link
    compliance.mosip1.idencode.link
    esignet.mosip1.idencode.link
    signup.mosip1.idencode.link
  )
  local base_domain idx

  ask "Enter environment base domain" base_domain "test1.idencode.link"

  [[ "$base_domain" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*[a-zA-Z0-9]$ ]] || fail "Invalid base domain"

  for idx in "${!global_defaults[@]}"; do
    global_defaults[idx]="${global_defaults[idx]//mosip1.idencode.link/$base_domain}"
  done

  for idx in "${!stack_defaults[@]}"; do
    stack_defaults[idx]="${stack_defaults[idx]//mosip1.idencode.link/$base_domain}"
  done

  if (( ${#global_keys[@]} != ${#global_defaults[@]} )); then
    fail "Global configuration keys/defaults count mismatch"
  fi

  if (( ${#stack_keys[@]} != ${#stack_defaults[@]} )); then
    fail "Stack configuration keys/defaults count mismatch"
  fi

  for idx in "${!global_keys[@]}"; do
    key="${global_keys[idx]}"
    default="${global_defaults[idx]:-}"
    if ((global_exists)); then
      value="$(kubectl -n default get cm global -o "go-template={{index .data \"$key\"}}" 2>/dev/null || true)"
      [[ -z "$value" || "$value" == "<no value>" ]] || default="$value"
    fi
    ask "global/$key" value "$default"
    [[ -n "$value" && "$value" != *$'\n'* && "$value" != *$'\r'* ]] || fail "Invalid value for $key"
    printf '%s=%s\n' "$key" "$value" >> "$tmp_global"
  done
  for idx in "${!stack_keys[@]}"; do
    key="${stack_keys[idx]}"
    default="${stack_defaults[idx]:-}"
    if ((stack_exists)); then
      value="$(kubectl -n config-server get cm inji-stack-config -o "go-template={{index .data \"$key\"}}" 2>/dev/null || true)"
      [[ -z "$value" || "$value" == "<no value>" ]] || default="$value"
    fi
    ask "inji-stack-config/$key" value "$default"
    [[ -n "$value" && "$value" != *$'\n'* && "$value" != *$'\r'* ]] || fail "Invalid value for $key"
    printf '%s=%s\n' "$key" "$value" >> "$tmp_stack"
  done
  confirm 'Apply both ConfigMaps to the current Kubernetes cluster?' APPLY
  kubectl create namespace config-server --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n default create configmap global --from-env-file="$tmp_global" --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n config-server create configmap inji-stack-config --from-env-file="$tmp_stack" --dry-run=client -o yaml | kubectl apply -f -
  rm -f "$tmp_global" "$tmp_stack"
  info 'ConfigMaps created/updated: default/global and config-server/inji-stack-config'
}
# Interactive storage provisioning. Existing default classes are preserved unless explicitly changed.
configure_storage(){
  setup_kube
  need helm
  local existing choice sc_name nfs_server nfs_path
  existing="$(kubectl get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' 2>/dev/null | head -n1)"
  if [[ -n "$existing" ]]; then
    info "Default StorageClass already configured: $existing"
    local change
    ask "Keep existing default StorageClass? (yes/no)" change yes
    if [[ "$change" == yes ]]; then return 0; fi
    [[ "$change" == no ]] || fail "Enter yes or no"
  fi
  echo "Storage options: 1) local-path (single-node testing) 2) NFS dynamic provisioning"
  ask "Choose StorageClass type (1/2)" choice 1
  case "$choice" in
    1)
      sc_name="local-path"
      info "Installing Rancher local-path provisioner for single-node/dev storage"
      # Use the official versioned local-path provisioner manifest.
      local manifest
      manifest="$(mktemp)"
      curl -fsSL "https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.32/deploy/local-path-storage.yaml" -o "$manifest"
      kubectl apply -f "$manifest"
      rm -f "$manifest"
      kubectl -n local-path-storage rollout status deployment/local-path-provisioner --timeout=300s
      ;;
    2)
      need helm
      ask "NFS server IP or DNS name" nfs_server ""
      ask "NFS exported absolute directory (example /exports/k8s)" nfs_path ""
      [[ -n "$nfs_server" && "$nfs_server" != *[[:space:]]* ]] || fail "Invalid NFS server"
      [[ "$nfs_path" == /* && "$nfs_path" != *[[:space:]]* && "$nfs_path" != *".."* ]] || fail "NFS path must be an absolute exported directory without whitespace or '..'"
      sc_name="nfs-client"
      info "NFS export must already exist and be writable by Kubernetes nodes"
      helm repo add nfs-subdir-external-provisioner https://kubernetes-sigs.github.io/nfs-subdir-external-provisioner/
      helm repo update nfs-subdir-external-provisioner
      helm upgrade --install nfs-subdir-external-provisioner \
        nfs-subdir-external-provisioner/nfs-subdir-external-provisioner \
        --namespace nfs-provisioner --create-namespace \
        --set-string "nfs.server=$nfs_server" \
        --set-string "nfs.path=$nfs_path" \
        --set-string "storageClass.name=$sc_name" \
        --set storageClass.defaultClass=false \
        --wait --timeout 10m
      ;;
    *) fail "Choose 1 or 2" ;;
  esac
  kubectl get storageclass "$sc_name" >/dev/null || fail "StorageClass $sc_name not found after installation"
  if [[ -n "$existing" && "$existing" != "$sc_name" ]]; then
    kubectl annotate storageclass "$existing" storageclass.kubernetes.io/is-default-class=false --overwrite
  fi
  kubectl annotate storageclass "$sc_name" storageclass.kubernetes.io/is-default-class=true --overwrite
  kubectl get storageclass
  info "Default StorageClass configured: $sc_name"
}
get_global_config(){
  if ! kubectl get cm global >/dev/null 2>&1; then
    fail 'Missing default/global ConfigMap. Populate required keys with your environment hostnames before --external (see README).'
  fi
  local key
  for key in mosip-postgres-host mosip-iam-external-host mosip-activemq-host mosip-kafka-host; do
    [[ -n "$(kubectl get cm global -o "jsonpath={.data.$key}" 2>/dev/null)" ]] || fail "Missing ConfigMap global key: $key"
  done
}

# Upgrade/install MinIO using the requested Technoforte image; preserve existing PVCs.
# Also repair an existing failed Istio addons release without reusing helm install.
deploy_minio(){
  local base="$REPO_DIR/deployment/inji/external/object-store/minio" host
  [[ -d "$base/chart/istio-addons" ]] || fail "Missing MinIO Istio chart: $base/chart/istio-addons"
  host="$(kubectl -n default get cm global -o jsonpath='{.data.mosip-minio-host}')"
  [[ -n "$host" && "$host" != null ]] || fail 'Set default/global ConfigMap mosip-minio-host to your actual MinIO DNS hostname first'
  [[ "$MINIO_IMAGE" == */*:* ]] || fail "Invalid MINIO_IMAGE: $MINIO_IMAGE"
  local image_tag="${MINIO_IMAGE##*:}" image_repo="${MINIO_IMAGE%:*}" image_registry="${MINIO_IMAGE%%/*}"
  image_repo="${image_repo#*/}"
  namespace minio
  info "STAGE: MINIO - image $MINIO_IMAGE"
  local -a args=(--version "$MINIO_CHART_VERSION" --set-string "image.registry=$image_registry" --set-string "image.repository=$image_repo" --set-string "image.tag=$image_tag" --set 'image.pullPolicy=IfNotPresent')
  if release_exists minio minio; then
    info 'Upgrading existing MinIO Helm release; keeping its values and PVCs'
    # Bitnami chart 10.1.6 requires the current password during upgrades.
    # Read from the existing Secret; never log or replace it.
    local password_file
    password_file="$(mktemp)"
    chmod 600 "$password_file"
    if ! kubectl -n minio get secret minio -o jsonpath='{.data.root-password}' | base64 -d > "$password_file"; then
      rm -f "$password_file"
      fail 'Unable to read existing MinIO root password from minio/minio Secret'
    fi
    if [[ ! -s "$password_file" ]]; then
      rm -f "$password_file"
      fail 'Existing MinIO root password is empty; refusing to rotate credentials'
    fi
    # --set-file avoids placing the password on the Helm process command line.
    local upgrade_rc=0
    helm -n minio upgrade minio mosip/minio --reuse-values "${args[@]}" \
      --set-file "auth.rootPassword=$password_file" --wait --timeout 8m || upgrade_rc=$?
    rm -f "$password_file"
    (( upgrade_rc == 0 )) || fail "MinIO Helm upgrade failed (exit code $upgrade_rc)"
  else
    info 'Installing MinIO Helm release'
    helm -n minio install minio mosip/minio "${args[@]}" --wait --timeout 8m
  fi
  info "STAGE: MINIO_ISTIO - hostname $host"
  helm -n minio upgrade --install istio-addons "$base/chart/istio-addons" \
    --set-string "externalHost=$host" --wait --timeout 5m
  kubectl -n minio rollout status deployment/minio --timeout=240s
  kubectl -n minio get pods
}

preflight_external(){
  setup_kube; need helm; need git
  kubectl -n istio-system rollout status deploy/istiod --timeout=120s
  get_global_config
  local count; count="$(kubectl get nodes --no-headers | awk '$2=="Ready"{n++}END{print n+0}')"
  if ((count < KAFKA_MIN_NODES)); then
    info "WARNING: only $count Ready nodes. Repo's Kafka requests 5 brokers and 5 ZooKeeper replicas, with durable PVCs."
    [[ "${ALLOW_SMALL_CLUSTER:-NO}" == YES ]] || fail 'Set ALLOW_SMALL_CLUSTER=YES only after scaling Kafka values and checking capacity'
  fi
  kubectl get storageclass
  kubectl get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' | grep -q . || fail 'No default StorageClass configured'
  clone_repo
  local base="${REPO_DIR}/deployment/inji/external"
  local required_file
  for required_file in \
    postgres/install.sh postgres/init_db.sh \
    iam/install.sh iam/keycloak_init.sh \
    hsm/softhsm/install.sh \
    object-store/minio/install.sh object-store/cred.sh \
    activemq/install.sh kafka/install.sh; do
    [[ -f "$base/$required_file" ]] || fail "Missing $base/$required_file. Current main may not contain object-store; add it to your local checkout or select a ref containing these files before deployment."
  done
  info 'Inspect local Helm values and availability; Kafka defaults may exceed single-node capacity'
}
namespace(){ kubectl create namespace "$1" --dry-run=client -o yaml | kubectl apply -f -; }
release_exists(){ helm -n "$1" status "$2" >/dev/null 2>&1; }
run_script(){ local stage="$1" path="$2"; info "STAGE: $stage"; (cd "$(dirname "$path")" && bash "$(basename "$path")" "$KUBECONFIG"); }
verify_release(){ local ns="$1" name="$2"; helm -n "$ns" status "$name"; kubectl -n "$ns" get pods; }
ext_postgres(){ local base="$REPO_DIR/deployment/inji/external"; helm_release_ok postgres postgres
  if ! release_exists postgres postgres; then run_script POSTGRES "$base/postgres/install.sh"; else info 'Skip existing Postgres release'; fi
  verify_release postgres postgres; }
ext_iam(){ local base="$REPO_DIR/deployment/inji/external"; helm_release_ok keycloak keycloak
  if ! release_exists keycloak keycloak; then run_script IAM "$base/iam/install.sh"; else info 'Skip existing Keycloak release'; fi
  verify_release keycloak keycloak; }
ext_keycloak_init(){ local base="$REPO_DIR/deployment/inji/external"; helm_release_ok keycloak keycloak-init
  if ! release_exists keycloak keycloak-init; then
    info 'Keycloak initialization uses interactive SMTP configuration; do not enter production secrets on shared terminals.'
    run_script KEYCLOAK_INIT "$base/iam/keycloak_init.sh"
  else info 'Skip existing keycloak-init release'; fi
  verify_release keycloak keycloak-init; }
ext_softhsm(){ local base="$REPO_DIR/deployment/inji/external"
  heal_release softhsm softhsm-kernel; heal_release softhsm softhsm-ida
  # Only one of the two SoftHSM releases present (interrupted between them): remove it, install both again.
  if release_exists softhsm softhsm-kernel && ! release_exists softhsm softhsm-ida; then helm -n softhsm uninstall softhsm-kernel --wait --timeout 5m; fi
  if release_exists softhsm softhsm-ida && ! release_exists softhsm softhsm-kernel; then helm -n softhsm uninstall softhsm-ida --wait --timeout 5m; fi
  if ! release_exists softhsm softhsm-kernel || ! release_exists softhsm softhsm-ida; then
    [[ -z "$(helm -n softhsm list -q 2>/dev/null | grep '^softhsm-' || true)" ]] || fail 'Partial SoftHSM install detected; reconcile manually before rerun'
    run_script SOFTHSM "$base/hsm/softhsm/install.sh"
  else info 'Skip existing SoftHSM releases'; fi
  verify_release softhsm softhsm-kernel; verify_release softhsm softhsm-ida; }
ext_s3_credentials(){ local base="$REPO_DIR/deployment/inji/external"
  if [[ "${S3_CREDENTIALS_CONFIGURED:-NO}" == YES ]]; then
    info 'S3_CREDENTIALS_CONFIGURED=YES: skip S3 helper (credentials preserved)'
  else
    confirm 'Run the local S3 cred.sh? Review the script and any existing S3 secrets first' RUN_S3
    run_script S3_CREDENTIALS "$base/object-store/cred.sh"
  fi
  kubectl get ns minio >/dev/null 2>&1 && kubectl -n minio get pods || true; }
external(){
  preflight_external
  # Only ask the "go ahead" question on a fresh run, not when resuming.
  if resuming_external; then info 'External stack already started: resuming; completed stages are skipped automatically'
  else confirm "Run external module installations in this cluster?" DEPLOY; fi
  run_step_chk ext_postgres chk_postgres ext_postgres
  run_step_chk ext_mosip_db chk_mosip_db init_mosip_db
  run_step_chk ext_iam chk_iam ext_iam
  run_step_chk ext_keycloak_init chk_keycloak_init ext_keycloak_init
  run_step_chk ext_softhsm chk_softhsm ext_softhsm
  run_step_chk ext_minio chk_minio deploy_minio
  run_step_chk ext_s3_credentials chk_s3_credentials ext_s3_credentials
  run_step_chk ext_activemq chk_activemq deploy_activemq_reconcile
  run_step_chk ext_kafka chk_kafka deploy_kafka_reconcile
  run_step_chk ext_mosip_modules chk_mosip_modules deploy_six_mosip_modules
  run_step_chk ext_esignet_addon chk_esignet_addon run_esignet_addon

  info 'Waiting for Config Server before Certify DB initialization'
  kubectl -n config-server rollout status deployment/config-server --timeout=600s

  info 'Initializing Inji Certify database'
  run_step_chk ext_certify_db chk_certify_db init_certify_db
  info 'All requested external stages completed'; kubectl get pods -A
}

# Reconcile messaging services even when Helm says deployed/failed but pods are absent or unhealthy.
deploy_activemq_reconcile(){
  local base="$REPO_DIR/deployment/inji/external" host
  host="$(kubectl -n default get cm global -o jsonpath='{.data.mosip-activemq-host}')"
  [[ -n "$host" ]] || fail 'Missing mosip-activemq-host in default/global'
  kubectl create namespace activemq --dry-run=client -o yaml | kubectl apply -f -
  info 'Reconcile ActiveMQ using local repository values'
  # Helm --wait would require the optional slave to be ready. For this test
  # deployment, proceed once the ActiveMQ master pod is Ready.
  helm -n activemq upgrade --install activemq mosip/activemq-artemis \
    -f "$base/activemq/values.yaml" --set-string "istio.hosts[0]=$host" \
    --timeout 10m
  info 'Waiting for ActiveMQ master only (slave readiness is not required)'
  kubectl -n activemq wait --for=condition=Ready pod/activemq-activemq-artemis-master-0 --timeout=300s
  info 'ActiveMQ master is ready; proceeding to Kafka'
}
deploy_kafka_reconcile(){
  local base="$REPO_DIR/deployment/inji/external/kafka" nodes
  nodes="$(kubectl get nodes --no-headers | awk '$2=="Ready"{n++}END{print n+0}')"
  if (( nodes < KAFKA_MIN_NODES )); then
    [[ "$ALLOW_SMALL_CLUSTER" == YES ]] || fail 'Kafka on small cluster requires reviewed values and ALLOW_SMALL_CLUSTER=YES'
    grep -Eq '^defaultReplicationFactor: 1$' "$base/values.yaml" || fail 'Kafka defaultReplicationFactor must be 1'
    grep -Eq '^offsetsTopicReplicationFactor: 1$' "$base/values.yaml" || fail 'Kafka offsetsTopicReplicationFactor must be 1'
    grep -Eq '^transactionStateLogReplicationFactor: 1$' "$base/values.yaml" || fail 'Kafka transactionStateLogReplicationFactor must be 1'
  fi
  kubectl create namespace kafka --dry-run=client -o yaml | kubectl apply -f -
  info 'Reconcile Kafka with Technoforte Kafka and ZooKeeper images'
  # Preserve the immutable storageClassName in existing StatefulSet claim templates.
  # Existing PVCs may already be Bound to local-path through the default class.
  # Strip only the explicit local-path override from a temporary values copy;
  # never delete StatefulSets or PVCs.
  local kafka_values="$base/values.yaml" tmp_values current_class sts
  if kubectl -n kafka get sts kafka kafka-zookeeper >/dev/null 2>&1; then
    # StatefulSet claim templates are immutable. Two compatible situations:
    #  (a) existing templates have NO storageClassName  -> strip the local-path override from values (original behaviour)
    #  (b) existing templates are already local-path AND values.yaml asks for local-path -> values are compatible, use as-is
    local n_empty=0 n_local=0
    for sts in kafka kafka-zookeeper; do
      current_class="$(kubectl -n kafka get sts "$sts" -o jsonpath='{.spec.volumeClaimTemplates[0].spec.storageClassName}')"
      if [[ -z "$current_class" ]]; then n_empty=$((n_empty+1))
      elif [[ "$current_class" == local-path ]] && grep -Eq '^ +storageClass: local-path$' "$kafka_values"; then n_local=$((n_local+1))
      else fail "Existing $sts claim template uses storageClassName=$current_class; inspect immutable settings before upgrade"
      fi
    done
    (( n_empty == 0 || n_local == 0 )) || fail 'Kafka and ZooKeeper claim templates use different storage classes; inspect before upgrade'
    if (( n_empty > 0 )); then
      tmp_values="$(mktemp /tmp/inji-kafka-values.XXXXXX.yaml)"
      # Only remove exactly the 2-space / 4-space persistence.storageClass
      # entries introduced for local-path. Keep every other chart value intact.
      awk '!($0 == "  storageClass: local-path" || $0 == "    storageClass: local-path")' "$kafka_values" > "$tmp_values"
      kafka_values="$tmp_values"
      info 'Existing Kafka PVCs preserved; using chart default claim template storage class'
    else
      info 'Existing Kafka claim templates already use local-path, matching values.yaml; keeping values unchanged'
    fi
  fi
  if ! helm -n kafka upgrade --install kafka mosip/kafka --version 18.3.1 \
    -f "$kafka_values" \
    --set-string image.registry=docker.io \
    --set-string image.repository=technoforte2023/kafka \
    --set-string image.tag=dev \
    --set-string zookeeper.image.registry=docker.io \
    --set-string zookeeper.image.repository=technoforte2023/zookeeper \
    --set-string zookeeper.image.tag=dev \
    --timeout 10m; then
    [[ -z "${tmp_values:-}" ]] || rm -f "$tmp_values"
    fail 'Kafka Helm reconciliation failed; existing PVCs have been preserved'
  fi
  [[ -z "${tmp_values:-}" ]] || rm -f "$tmp_values"
  kubectl -n kafka wait --for=condition=Ready pod/kafka-zookeeper-0 --timeout=360s
  kubectl -n kafka wait --for=condition=Ready pod/kafka-0 --timeout=360s
  info 'Kafka broker and ZooKeeper are ready'
}

# Resume external services without reinstalling PostgreSQL or rerunning SQL jobs.
resume_external(){
  setup_kube; need helm; clone_repo
  local base="$REPO_DIR/deployment/inji/external" stage script
  kubectl -n postgres rollout status statefulset/postgres-postgresql --timeout=180s
  for stage in postgres/postgres-init; do
    release_exists "${stage%%/*}" "${stage#*/}" || fail "Required initialized release missing: $stage"
  done
  get_global_config
  kubectl -n istio-system rollout status deploy/istiod --timeout=120s
  info 'Preserving PostgreSQL and MOSIP SQL initialization; Certify DB initialization deferred'
  confirm 'Resume remaining external services on this existing cluster?' RESUME
  # Each stage checks its own script only when required, allowing progress
  # even if a later optional repository directory is missing.
  if release_exists keycloak keycloak; then info 'Skip existing Keycloak'; else
    script="$base/iam/install.sh"; [[ -f "$script" ]] || fail "Missing $script"
    run_script IAM "$script"
  fi
  verify_release keycloak keycloak
  if release_exists keycloak keycloak-init; then info 'Skip existing Keycloak initialization'; else
    script="$base/iam/keycloak_init.sh"; [[ -f "$script" ]] || fail "Missing $script"
    run_script KEYCLOAK_INIT "$script"
  fi
  verify_release keycloak keycloak-init
  if release_exists softhsm softhsm-kernel && release_exists softhsm softhsm-ida; then
    info 'Skip existing SoftHSM'
  else
    [[ -z "$(helm -n softhsm list -q 2>/dev/null | grep '^softhsm-' || true)" ]] || fail 'Partial SoftHSM releases found; inspect before proceeding'
    script="$base/hsm/softhsm/install.sh"; [[ -f "$script" ]] || fail "Missing $script"
    run_script SOFTHSM "$script"
  fi
  verify_release softhsm softhsm-kernel; verify_release softhsm softhsm-ida
  # Always reconcile MinIO via Helm, including the requested Technoforte image.
  # The deploy_minio helper preserves existing PVCs and upgrades Istio addons.
  deploy_minio
  if [[ "$S3_CREDENTIALS_CONFIGURED" == YES ]]; then
    info 'Skipping existing S3 credentials'
  else
    script="$base/object-store/cred.sh"; [[ -f "$script" ]] || fail "Missing $script; cannot configure S3 credentials"
    confirm 'Review S3 helper for credential rotation; execute?' RUN_S3
    run_script S3_CREDENTIALS "$script"
  fi
  deploy_activemq_reconcile
  deploy_kafka_reconcile
  deploy_six_mosip_modules
  run_esignet_addon
  info 'External service stages completed; validate application readiness separately'
  kubectl get pods -A
}

# Additional MOSIP services. This reconciles releases without invoking the
# upstream interactive installers (which contain non-idempotent helm install,
# namespace create, and in config-server, parent-process kill commands).
mosip_release(){
  local ns="$1" release="$2" chart="$3"; shift 3
  local state
  state="$(helm -n "$ns" status "$release" -o json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("info",{}).get("status","unknown"))' 2>/dev/null || true)"
  if [[ "$state" == deployed ]]; then
    info "Already deployed: $ns/$release"
    return 0
  fi
  if [[ -n "$state" && "$state" != unknown ]]; then
    fail "Release $ns/$release is $state. Inspect and reconcile manually; not overwriting it."
  fi
  helm -n "$ns" install "$release" "$chart" --version 12.0.1 "$@"
}
mosip_namespace(){
  namespace "$1"
  kubectl label namespace "$1" istio-injection=enabled --overwrite
}
mosip_wait_deployments(){
  local ns="$1" deploy
  while IFS= read -r deploy; do
    [[ -n "$deploy" ]] || continue
    kubectl -n "$ns" rollout status "$deploy" --timeout=300s
  done < <(kubectl -n "$ns" get deployments -o name)
}
mosip_copy_configmaps(){
  local directory="$1"
  [[ -f "$directory/copy_cm.sh" ]] || fail "Missing $directory/copy_cm.sh"
  (cd "$directory" && bash ./copy_cm.sh)
}
mosip_gateway(){
  local ns=msg-gateways smtp_host sms_host smtp_port sms_port smtp_user sms_user
  mosip_namespace "$ns"
  smtp_host="${MSG_SMTP_HOST:-mock-smtp.mock-smtp}"
  sms_host="${MSG_SMS_HOST:-mock-smtp.mock-smtp}"
  smtp_port="${MSG_SMTP_PORT:-8025}"
  sms_port="${MSG_SMS_PORT:-8080}"
  smtp_user="${MSG_SMTP_USER:-}"
  sms_user="${MSG_SMS_USER:-}"
  # Match the upstream install.sh behavior: answering Y accepts the mock
  # SMTP/SMS hostnames and does not require the service to exist yet.
  # This only configures gateway references; it does not deploy mock-smtp.
  if [[ "$smtp_host" == mock-smtp.mock-smtp || "$sms_host" == mock-smtp.mock-smtp ]]; then
    info 'Using mock SMTP/SMS defaults (equivalent to answering Y in install.sh)'
    if ! kubectl -n mock-smtp get service mock-smtp >/dev/null 2>&1; then
      info 'NOTE: mock-smtp Service is not installed yet; gateway settings will be created, but message delivery requires that service later'
    fi
  fi
  kubectl -n "$ns" create configmap msg-gateway \
    --from-literal="smtp-host=$smtp_host" --from-literal="sms-host=$sms_host" \
    --from-literal="smtp-port=$smtp_port" --from-literal="sms-port=$sms_port" \
    --from-literal="smtp-username=$smtp_user" --from-literal="sms-username=$sms_user" \
    --dry-run=client -o yaml | kubectl apply -f -
  # Preserve existing credentials on resume. For a new mock installation,
  # reproduce the original install.sh defaults (SMTP_SECRET="''", etc.).
  if kubectl -n "$ns" get secret msg-gateway >/dev/null 2>&1; then
    info 'Preserving existing msg-gateway secret'
  else
    local smtp_secret sms_secret sms_authkey mock_secret="''"
    if [[ "$smtp_host" == mock-smtp.mock-smtp && "$sms_host" == mock-smtp.mock-smtp ]]; then
      smtp_secret="${MSG_SMTP_SECRET-$mock_secret}"
      sms_secret="${MSG_SMS_SECRET-$mock_secret}"
      sms_authkey="${MSG_SMS_AUTHKEY-authkey}"
    else
      [[ -n "${MSG_SMTP_SECRET+x}" && -n "${MSG_SMS_SECRET+x}" && -n "${MSG_SMS_AUTHKEY+x}" ]] || fail 'For external gateways, supply MSG_SMTP_SECRET, MSG_SMS_SECRET and MSG_SMS_AUTHKEY.'
      smtp_secret="$MSG_SMTP_SECRET"
      sms_secret="$MSG_SMS_SECRET"
      sms_authkey="$MSG_SMS_AUTHKEY"
    fi
    kubectl -n "$ns" create secret generic msg-gateway \
      --from-literal="smtp-secret=$smtp_secret" \
      --from-literal="sms-secret=$sms_secret" \
      --from-literal="sms-authkey=$sms_authkey" \
      --dry-run=client -o yaml | kubectl apply -f -
  fi
}
# Captcha creates a Secret only; no Helm chart is installed by upstream.
# Existing keys are preserved to keep reruns safe.
mosip_captcha(){
  local ns=captcha prereg_host resident_host prereg_site prereg_secret resident_site resident_secret
  namespace "$ns"
  # Hostnames are collected during fresh installs and when existing global values
  # are absent or placeholders. Update only these two keys; preserve all others.
  prereg_host="${MOSIP_PREREG_HOST:-$(kubectl -n default get cm global -o jsonpath='{.data.mosip-prereg-host}')}"
  resident_host="${MOSIP_RESIDENT_HOST:-$(kubectl -n default get cm global -o jsonpath='{.data.mosip-resident-host}')}"
  local host label
  for label in prereg resident; do
    if [[ "$label" == prereg ]]; then host="$prereg_host"; else host="$resident_host"; fi
    if [[ -z "$host" || "$host" == *example.com* || "$host" == *example.org* || "$host" == *example.net* ]]; then
      [[ -t 0 ]] || fail "Provide a real $label domain using MOSIP_${label^^}_HOST (cannot use example.com)"
      while :; do
        read -r -p "Enter actual MOSIP $label hostname (without https://): " host
        if [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$host" == *.* && "$host" != *example.com* && "$host" != *example.org* && "$host" != *example.net* ]]; then break; fi
        echo "Please enter a real DNS hostname, not a placeholder or URL." >&2
      done
    fi
    if [[ "$label" == prereg ]]; then prereg_host="$host"; else resident_host="$host"; fi
  done
  for host in "$prereg_host" "$resident_host"; do
    [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$host" == *.* && "$host" != *example.com* && "$host" != *example.org* && "$host" != *example.net* ]] || fail "Invalid or placeholder captcha hostname: $host"
  done
  kubectl -n default patch configmap global --type merge \
    -p "$(python3 -c 'import json,sys; print(json.dumps({"data":{"mosip-prereg-host":sys.argv[1],"mosip-resident-host":sys.argv[2]}}))' "$prereg_host" "$resident_host")"
  info "Configuring captcha for prereg=$prereg_host and resident=$resident_host"
  if kubectl -n "$ns" get secret mosip-captcha >/dev/null 2>&1; then
    info 'Preserving existing captcha/mosip-captcha secret (verify keys match these domains)'
    return 0
  fi
  prereg_site="${CAPTCHA_PREREG_SITE_KEY:-}"
  prereg_secret="${CAPTCHA_PREREG_SECRET_KEY:-}"
  resident_site="${CAPTCHA_RESIDENT_SITE_KEY:-}"
  resident_secret="${CAPTCHA_RESIDENT_SECRET_KEY:-}"
  if [[ -z "$prereg_site" || -z "$prereg_secret" || -z "$resident_site" || -z "$resident_secret" ]]; then
    [[ -t 0 ]] || fail 'Set CAPTCHA_PREREG_SITE_KEY, CAPTCHA_PREREG_SECRET_KEY, CAPTCHA_RESIDENT_SITE_KEY and CAPTCHA_RESIDENT_SECRET_KEY (or run interactively)'
    [[ -n "$prereg_site" ]] || read -r -p "reCAPTCHA site key for $prereg_host: " prereg_site
    [[ -n "$prereg_secret" ]] || read -r -s -p "reCAPTCHA secret key for $prereg_host: " prereg_secret
    echo
    [[ -n "$resident_site" ]] || read -r -p "reCAPTCHA site key for $resident_host: " resident_site
    [[ -n "$resident_secret" ]] || read -r -s -p "reCAPTCHA secret key for $resident_host: " resident_secret
    echo
  fi
  [[ -n "$prereg_site" && -n "$prereg_secret" && -n "$resident_site" && -n "$resident_secret" ]] || fail 'Captcha keys cannot be empty'
  kubectl -n "$ns" create secret generic mosip-captcha \
    --from-literal="prereg-captcha-site-key=$prereg_site" \
    --from-literal="prereg-captcha-secret-key=$prereg_secret" \
    --from-literal="resident-captcha-site-key=$resident_site" \
    --from-literal="resident-captcha-secret-key=$resident_secret" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  info 'Created captcha/mosip-captcha secret'
}
prepare_mosip_script_permissions(){
  local directory
  for directory in "$REPO_DIR/deployment/inji/utils" "$EXTERNAL_HOME/config-server" "$EXTERNAL_HOME/keymanager" "$EXTERNAL_HOME/websub"; do
    [[ -d "$directory" ]] || continue
    find "$directory" -maxdepth 1 -type f -name '*.sh' -exec chmod +x {} +
  done
}
# Ensure config-server has the public MOSIP API hostname before Helm install.
# Never infer it from prereg, resident, or another environment.
mosip_ensure_api_host(){
  local api_host existing
  existing="$(kubectl -n default get cm global -o jsonpath='{.data.mosip-api-host}' 2>/dev/null || true)"
  api_host="${MOSIP_API_HOST:-$existing}"
  if [[ -z "$api_host" || "$api_host" == *example.com* || "$api_host" == *example.org* || "$api_host" == *example.net* ]]; then
    [[ -t 0 ]] || fail 'Set MOSIP_API_HOST to your actual public MOSIP API hostname (without https://)'
    while :; do
      read -r -p 'Enter actual MOSIP API hostname (without https://): ' api_host
      if [[ "$api_host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$api_host" == *.* && "$api_host" != *example.com* && "$api_host" != *example.org* && "$api_host" != *example.net* ]]; then break; fi
      echo 'Enter a valid non-placeholder DNS hostname.' >&2
    done
  fi
  [[ "$api_host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$api_host" == *.* && "$api_host" != *example.com* && "$api_host" != *example.org* && "$api_host" != *example.net* ]] || fail "Invalid MOSIP_API_HOST: $api_host"
  kubectl -n default patch cm global --type merge -p "$(python3 -c 'import json,sys;print(json.dumps({"data":{"mosip-api-host":sys.argv[1]}}))' "$api_host")"
  # copy_cm.sh creates config-server/global, but an interrupted Helm install
  # may have already created it. Reconcile this key without touching others.
  kubectl -n config-server get cm global >/dev/null 2>&1 || fail 'Missing config-server/global; copy_cm.sh must run before API host reconciliation'
  kubectl -n config-server patch cm global --type merge -p "$(python3 -c 'import json,sys;print(json.dumps({"data":{"mosip-api-host":sys.argv[1]}}))' "$api_host")"
  info "MOSIP API hostname configured in default/global and config-server/global: $api_host"
}
# Configure the internal API hostname independently of the public API hostname.
# Keep both ConfigMaps in sync before deploying config-server.
mosip_ensure_api_internal_host(){
  local internal_host existing
  existing="$(kubectl -n default get cm global -o jsonpath='{.data.mosip-api-internal-host}' 2>/dev/null || true)"
  if [[ -z "$existing" ]]; then
    existing="$(kubectl -n config-server get cm global -o jsonpath='{.data.mosip-api-internal-host}' 2>/dev/null || true)"
  fi
  internal_host="${MOSIP_API_INTERNAL_HOST:-$existing}"
  if [[ -z "$internal_host" || "$internal_host" == *example.com* || "$internal_host" == *example.org* || "$internal_host" == *example.net* ]]; then
    [[ -t 0 ]] || fail 'Set MOSIP_API_INTERNAL_HOST to the actual internal MOSIP API hostname (without https://)'
    while :; do
      read -r -p 'Enter internal MOSIP API hostname (without https://): ' internal_host
      if [[ "$internal_host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$internal_host" == *.* && "$internal_host" != *example.com* && "$internal_host" != *example.org* && "$internal_host" != *example.net* ]]; then break; fi
      echo 'Enter a valid non-placeholder DNS hostname.' >&2
    done
  fi
  [[ "$internal_host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$internal_host" == *.* && "$internal_host" != *example.com* && "$internal_host" != *example.org* && "$internal_host" != *example.net* ]] || fail "Invalid MOSIP_API_INTERNAL_HOST: $internal_host"
  kubectl -n default patch cm global --type merge -p "$(python3 -c 'import json,sys;print(json.dumps({"data":{"mosip-api-internal-host":sys.argv[1]}}))' "$internal_host")"
  kubectl -n config-server get cm global >/dev/null 2>&1 || fail 'Missing config-server/global; copy_cm.sh must run before internal API host reconciliation'
  kubectl -n config-server patch cm global --type merge -p "$(python3 -c 'import json,sys;print(json.dumps({"data":{"mosip-api-internal-host":sys.argv[1]}}))' "$internal_host")"
  info "MOSIP internal API hostname configured in default/global and config-server/global: $internal_host"
}
# Configure the MOSIP admin hostname before starting config-server.
mosip_ensure_admin_host(){
  local admin_host existing
  existing="$(kubectl -n default get cm global -o jsonpath='{.data.mosip-admin-host}' 2>/dev/null || true)"
  if [[ -z "$existing" ]]; then
    existing="$(kubectl -n config-server get cm global -o jsonpath='{.data.mosip-admin-host}' 2>/dev/null || true)"
  fi
  admin_host="${MOSIP_ADMIN_HOST:-$existing}"
  if [[ -z "$admin_host" || "$admin_host" == *example.com* || "$admin_host" == *example.org* || "$admin_host" == *example.net* ]]; then
    [[ -t 0 ]] || fail 'Set MOSIP_ADMIN_HOST to your actual MOSIP admin hostname (without https://)'
    while :; do
      read -r -p 'Enter actual MOSIP admin hostname (without https://): ' admin_host
      if [[ "$admin_host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$admin_host" == *.* && "$admin_host" != *example.com* && "$admin_host" != *example.org* && "$admin_host" != *example.net* ]]; then break; fi
      echo 'Enter a valid non-placeholder DNS hostname.' >&2
    done
  fi
  [[ "$admin_host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$admin_host" == *.* && "$admin_host" != *example.com* && "$admin_host" != *example.org* && "$admin_host" != *example.net* ]] || fail "Invalid MOSIP_ADMIN_HOST: $admin_host"
  local patch
  patch="$(python3 -c 'import json,sys;print(json.dumps({"data":{"mosip-admin-host":sys.argv[1]}}))' "$admin_host")"
  kubectl -n default patch cm global --type merge -p "$patch"
  kubectl -n config-server get cm global >/dev/null 2>&1 || fail 'Missing config-server/global; copy_cm.sh must run first'
  kubectl -n config-server patch cm global --type merge -p "$patch"
  info "MOSIP admin hostname configured in default/global and config-server/global: $admin_host"
}
# Configure optional MOSIP application hostnames required by config-server.
# Values are sourced from explicit environment variables or existing ConfigMaps;
# otherwise prompt. Never fabricate production DNS names.
mosip_ensure_additional_hosts(){
  local key env_name host current ns patch
  for key in mosip-pmp-host mosip-compliance-host mosip-esignet-host mosip-signup-host; do
    case "$key" in
      mosip-pmp-host) env_name=MOSIP_PMP_HOST ;;
      mosip-compliance-host) env_name=MOSIP_COMPLIANCE_HOST ;;
      mosip-esignet-host) env_name=MOSIP_ESIGNET_HOST ;;
      mosip-signup-host) env_name=MOSIP_SIGNUP_HOST ;;
    esac
    current="$(kubectl -n default get cm global -o "jsonpath={.data.$key}" 2>/dev/null || true)"
    if [[ -z "$current" ]]; then
      current="$(kubectl -n config-server get cm global -o "jsonpath={.data.$key}" 2>/dev/null || true)"
    fi
    host="${!env_name:-$current}"
    if [[ -z "$host" || "$host" == *example.com* || "$host" == *example.org* || "$host" == *example.net* ]]; then
      [[ -t 0 ]] || fail "Set $env_name to the actual hostname (without https://)"
      while :; do
        read -r -p "Enter $key hostname (without https://): " host
        if [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$host" == *.* && "$host" != *example.com* && "$host" != *example.org* && "$host" != *example.net* ]]; then break; fi
        echo 'Enter a valid non-placeholder DNS hostname.' >&2
      done
    fi
    [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$host" == *.* && "$host" != *example.com* && "$host" != *example.org* && "$host" != *example.net* ]] || fail "Invalid $env_name: $host"
    patch="$(python3 -c 'import json,sys;print(json.dumps({"data":{sys.argv[1]:sys.argv[2]}}))' "$key" "$host")"
    for ns in default config-server; do
      kubectl -n "$ns" get cm global >/dev/null 2>&1 || fail "Missing $ns/global ConfigMap"
      kubectl -n "$ns" patch cm global --type merge -p "$patch"
    done
    info "$key configured in default/global and config-server/global: $host"
  done
}
# Fail early if config-server's declared ConfigMap references are absent.
mosip_validate_config_server_configmaps(){
  local missing
  if kubectl -n config-server get deployment config-server >/dev/null 2>&1; then
    missing="$(kubectl -n config-server get deployment config-server -o json | python3 -c '
import json,sys,subprocess
obj=json.load(sys.stdin)
for container in obj["spec"]["template"]["spec"].get("containers",[]):
 for env in container.get("env",[]):
  ref=env.get("valueFrom",{}).get("configMapKeyRef")
  if not ref or ref.get("optional",False): continue
  name,key=ref["name"],ref["key"]
  result=subprocess.run(["kubectl","-n","config-server","get","configmap",name,"-o","json"],capture_output=True,text=True)
  if result.returncode or key not in json.loads(result.stdout).get("data",{}): print(f"{name}/{key}")
')"
    [[ -z "$missing" ]] || fail "config-server is missing required ConfigMap keys: $missing"
  fi
}
# Keygen preflight: only PostgreSQL host and port are interactive.
# DB name/user/driver come from the Git-backed kernel configuration; credentials
# remain in existing Kubernetes Secrets. Never log or prompt for passwords.
mosip_keygen_database_preflight(){
  local host port current ns existing_port
  current="$(kubectl -n keymanager get cm global -o jsonpath='{.data.mosip-postgres-host}' 2>/dev/null || true)"
  [[ -n "$current" ]] || current="$(kubectl -n default get cm global -o jsonpath='{.data.mosip-postgres-host}' 2>/dev/null || true)"
  host="${MOSIP_KEYGEN_DB_HOST:-}"
  port="${MOSIP_KEYGEN_DB_PORT:-}"
  if [[ -z "$host" ]]; then
    ask 'Keygen PostgreSQL host (hostname only)' host "${current:-postgres-postgresql.postgres.svc.cluster.local}"
  fi
  if [[ -z "$port" ]]; then
    ask 'Keygen PostgreSQL port' port '5432'
  fi
  [[ "$host" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ && "$host" != *..* ]] || fail 'Invalid PostgreSQL hostname; omit protocol and port'
  [[ "$port" =~ ^[0-9]{1,5}$ ]] && ((10#$port >= 1 && 10#$port <= 65535)) || fail 'Invalid PostgreSQL port (1-65535)'
  # Keep all copies of global consistent; use patch rather than replace to preserve keys.
  for ns in default config-server keymanager; do
    if kubectl -n "$ns" get cm global >/dev/null 2>&1; then
      kubectl -n "$ns" patch cm global --type merge -p "$(python3 -c 'import json,sys; print(json.dumps({"data":{"mosip-postgres-host":sys.argv[1]}}))' "$host")"
    fi
  done
  # Existing DB name, account and password are owned by the config repo and
  # postgres initialization; never create or overwrite them here.
  kubectl -n keymanager get cm config-server-share >/dev/null || fail 'Missing keymanager/config-server-share; cannot resolve Git-backed kernel DB configuration'
  kubectl -n postgres get secret db-common-secrets >/dev/null || fail 'Missing postgres/db-common-secrets; run the existing MOSIP database initialization first'
  kubectl -n postgres get service postgres-postgresql >/dev/null || info 'PostgreSQL uses a custom service; ensure entered host resolves from keymanager'
  if [[ "$host" == postgres-postgresql.postgres.svc.cluster.local ]]; then
    existing_port="$(kubectl -n postgres get svc postgres-postgresql -o jsonpath='{.spec.ports[0].port}' 2>/dev/null || true)"
    [[ -z "$existing_port" || "$port" == "$existing_port" ]] || fail "PostgreSQL service exposes port $existing_port, but you entered $port"
  fi
  # Git configuration can reference these placeholders. Setting a ConfigMap
  # does not itself alter GitHub or guarantee the property is consumed.
  info "Keygen DB target: ${host}:${port}; database/user/driver from Config Server; credentials from existing Secrets"
  info 'Verify mosip.kernel.database.hostname and mosip.kernel.database.port in effective Config Server configuration match this target before generating keys.'
  if [[ "$port" != 5432 ]]; then
    fail 'Nondefault PostgreSQL port requires an explicit matching mosip.kernel.database.port in the Git-backed kernel configuration; cannot safely override it through global ConfigMap alone'
  fi
}

deploy_six_mosip_modules(){
  setup_kube; need helm; need python3; clone_repo
  local base="$EXTERNAL_HOME" module
  for module in captcha msg-gateway conf-secrets config-server artifactory keymanager websub; do
    [[ -f "$base/$module/install.sh" ]] || fail "Missing $base/$module/install.sh"
  done
  kubectl -n istio-system rollout status deployment/istiod --timeout=180s
  kubectl -n postgres rollout status statefulset/postgres-postgresql --timeout=180s
  get_global_config
  prepare_mosip_script_permissions
  info 'Installing MOSIP: captcha, msg-gateway, conf-secrets, config-server, artifactory, keymanager, websub'
  mosip_captcha
  mosip_gateway
  mosip_namespace conf-secrets
  mosip_release conf-secrets conf-secrets mosip/conf-secrets --wait --timeout 10m
  mosip_namespace config-server
  [[ -s "$base/config-server/values.yaml" ]] || fail 'Missing config-server/values.yaml'
  if ! release_exists config-server config-server; then
    (cd "$base/config-server" && bash ./copy_cm.sh && bash ./copy_secrets.sh)
  fi
  mosip_ensure_api_host
  mosip_ensure_api_internal_host
  mosip_ensure_admin_host
  mosip_ensure_additional_hosts
  mosip_validate_config_server_configmaps
  mosip_release config-server config-server mosip/config-server -f "$base/config-server/values.yaml" --wait --timeout 10m
  mosip_wait_deployments config-server
  mosip_namespace artifactory
  mosip_release artifactory artifactory mosip/artifactory --wait --timeout 10m
  mosip_wait_deployments artifactory
  # Apply requested image after the chart install; no other module is modified.
  [[ -f "$ROOT_DIR/update-artifactory-image.sh" ]] || fail 'Missing update-artifactory-image.sh beside this script'
  bash "$ROOT_DIR/update-artifactory-image.sh"
  mosip_namespace keymanager
  kubectl -n keymanager apply -f "$base/keymanager/idle_timeout_envoyfilter.yaml"
  if ! release_exists keymanager kernel-keygen && ! release_exists keymanager keymanager; then
    mosip_copy_configmaps "$base/keymanager"
  fi
  [[ -s "$base/keymanager/keygen_values.yaml" ]] || fail 'Missing keygen_values.yaml'
  # Key generation must never rerun just because a Helm release is missing.
  if ! release_exists keymanager kernel-keygen; then
    mosip_keygen_database_preflight
    confirm 'Generate new kernel keys? Verify keymanager DB and SoftHSM are fresh (type GENERATE_KEYS)' GENERATE_KEYS
    mosip_release keymanager kernel-keygen mosip/keygen -f "$base/keymanager/keygen_values.yaml" --wait --wait-for-jobs --timeout 20m
  fi
  # The MOSIP keymanager chart enables Prometheus ServiceMonitor by default.
  # On minimal RKE2 installations without Prometheus Operator, disable it
  # instead of attempting to create an unsupported custom resource.
  if kubectl get crd servicemonitors.monitoring.coreos.com >/dev/null 2>&1; then
    info 'ServiceMonitor CRD detected; retaining keymanager monitoring integration'
    mosip_release keymanager keymanager mosip/keymanager --wait --timeout 10m
  else
    info 'ServiceMonitor CRD not installed; disabling keymanager ServiceMonitor'
    mosip_release keymanager keymanager mosip/keymanager \
      --set metrics.serviceMonitor.enabled=false \
      --wait --timeout 10m
  fi
  mosip_wait_deployments keymanager
  mosip_namespace websub
  if ! release_exists websub websub-consolidator && ! release_exists websub websub; then
    mosip_copy_configmaps "$base/websub"
  fi
  mosip_release websub websub-consolidator mosip/websub-consolidator --wait --timeout 10m
  mosip_release websub websub mosip/websub --wait --timeout 10m
  mosip_wait_deployments websub
  info 'Seven MOSIP module stages completed'; helm list -A
}
# Optional eSignet + mock services extension (its own stage so a failure here is not hidden by the
# seven MOSIP releases already being deployed). Existing MOSIP releases remain untouched.
run_esignet_addon(){
  if [[ "${RUN_ESIGNET_ADDONS:-NO}" == YES ]]; then
    [[ -f "$ROOT_DIR/deploy-esignet-mock-addon.sh" ]] || fail 'Missing deploy-esignet-mock-addon.sh beside this script'
    ESIGNET_ADDON_DEPLOY_PATH="$EXTERNAL_HOME" \
      bash "$ROOT_DIR/deploy-esignet-mock-addon.sh" --all
  fi
}

# Add only the missing internal binding; preserve all existing routes and gateways.
map_mimoto_gateway(){
  need python3
  kubectl -n istio-system get gateway internal >/dev/null
  local current patch backup
  current="$(kubectl -n injiweb get virtualservice mimoto -o json)"
  patch="$(printf '%s' "$current" | python3 -c '
import json,sys
v=json.load(sys.stdin); s=v["spec"]; g=s.get("gateways",[])
if not any(x in g for x in ("inji-web-gateway","injiweb/inji-web-gateway")):
    sys.exit("Expected existing Inji Web gateway missing; refusing change")
if "istio-system/internal" not in g:
    print(json.dumps([{"op":"test","path":"/metadata/resourceVersion","value":v["metadata"]["resourceVersion"]},{"op":"add","path":"/spec/gateways/-","value":"istio-system/internal"}]))
')"
  if [[ -n "$patch" ]]; then
    mkdir -p "$ROOT_DIR/backups/istio"
    backup="$(mktemp "$ROOT_DIR/backups/istio/mimoto-XXXXXXXX.json")"
    printf '%s\n' "$current" > "$backup"
    info "Mimoto backup: $backup"
    kubectl -n injiweb patch virtualservice mimoto --type=json -p "$patch" --dry-run=server -o name
    kubectl -n injiweb patch virtualservice mimoto --type=json -p "$patch"
  else
    info 'Mimoto internal Gateway already mapped'
  fi
  kubectl -n injiweb get virtualservice mimoto -o jsonpath='{.spec.gateways}'
  echo
}

run_inji_app_addon(){
  local option="$1"
  [[ -f "$ROOT_DIR/deploy-inji-apps-addon.sh" ]] || fail 'Missing deploy-inji-apps-addon.sh beside main script'
  DEPLOY_USER="$DEPLOY_USER" DEPLOY_HOME="$DEPLOY_HOME" EXPECTED_CONTEXT="$EXPECTED_CONTEXT" \
    bash "$ROOT_DIR/deploy-inji-apps-addon.sh" "$option"
  case "$option" in --all|--deploy) map_mimoto_gateway ;; esac
}

# Integrated single-node Nginx/Certbot configuration (MOSIP k8s-infra B3 safe adaptation).
inji_nginx_log(){ printf '[NGINX %s] %s\n' "$(date -u '+%FT%TZ')" "$*"; }
inji_nginx_die(){ echo "NGINX ERROR: $*" >&2; return 1; }
inji_nginx_ask(){ local label="$1" default="$2" variable="$3" reply; if [[ -t 0 ]]; then read -r -p "$label [$default]: " reply; else reply=''; fi; printf -v "$variable" '%s' "${reply:-$default}"; }
inji_nginx_confirm(){ local label="$1" expected="$2" reply; [[ -t 0 ]] || { inji_nginx_die "Interactive confirmation required: $label"; return 1; }; read -r -p "$label (type $expected): " reply; [[ "$reply" == "$expected" ]] || { inji_nginx_die 'Not confirmed'; return 1; }; }
inji_nginx_ipv4(){ local ip="$1" part; local -a parts; [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1; IFS=. read -ra parts <<< "$ip"; for part in "${parts[@]}"; do ((10#$part <= 255)) || return 1; done; }
inji_nginx_domain(){ [[ "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ && "$1" == *.* && "$1" != *..* && "$1" != *.-* && "$1" != *-.* && "$1" != .* && "$1" != *. && ${#1} -le 253 ]]; }
inji_nginx_private_candidates(){ ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -5 | paste -sd, -; }
inji_nginx_service_list(){ kubectl get svc -A -o json | python3 -c '
import json,sys
for x in json.load(sys.stdin).get("items",[]):
 n=x["metadata"]["name"]; ns=x["metadata"]["namespace"]
 if "ingressgateway" not in n: continue
 for p in x["spec"].get("ports",[]):
  if p.get("port")==80 and p.get("nodePort"):
   print("%s/%s %s" % (ns,n,p["nodePort"]))
' ; }
inji_nginx_choose_ports(){
  local svc_lines public_default internal_default
  svc_lines="$(inji_nginx_service_list)" || return 1
  inji_nginx_log "Discovered Istio ingress NodePorts:"; printf '%s\n' "${svc_lines:-<none>}"
  public_default="$(printf '%s\n' "$svc_lines" | awk '$1 ~ /istio-ingressgateway$/ {print $2;exit}')"
  internal_default="$(printf '%s\n' "$svc_lines" | awk '$1 ~ /istio-ingressgateway-internal$/ {print $2;exit}')"
  [[ -n "$public_default" ]] || { inji_nginx_die 'Could not discover public Istio ingressgateway HTTP NodePort; inspect kubectl get svc -A'; return 1; }
  inji_nginx_ask 'Public Istio ingress HTTP NodePort' "$public_default" INJI_NGINX_PUBLIC_NODEPORT
  [[ "$INJI_NGINX_PUBLIC_NODEPORT" == "$public_default" ]] || { inji_nginx_die 'Requested public NodePort differs from discovered public service; refusing unverified port'; return 1; }
  if [[ -n "$internal_default" ]]; then
    inji_nginx_ask 'Internal Istio ingress HTTP NodePort (information only)' "$internal_default" INJI_NGINX_INTERNAL_NODEPORT
    [[ "$INJI_NGINX_INTERNAL_NODEPORT" == "$internal_default" ]] || { inji_nginx_die 'Requested internal NodePort differs from actual service'; return 1; }
  else INJI_NGINX_INTERNAL_NODEPORT=''; fi
}
inji_nginx_detect_vs_domains(){
  kubectl get virtualservices.networking.istio.io -A -o json | python3 -c 'import json,sys; print(",".join(sorted({h for i in json.load(sys.stdin)["items"] for h in i.get("spec",{}).get("hosts",[]) if "." in h and not h.startswith("*") and ".svc" not in h})))'
}
inji_istio_review(){
  python3 - "$1" <<'PYREVIEW'
import json, subprocess, sys, datetime, pathlib, os
mode=sys.argv[1]
def get(resource):
 return json.loads(subprocess.check_output(['kubectl','get',resource,'-A','-o','json']))['items']
def ident(x): return x['metadata']['namespace']+'/'+x['metadata']['name']
vs=get('virtualservices.networking.istio.io'); gw=get('gateways.networking.istio.io'); services=get('svc'); g={ident(x):x for x in gw}
for v in vs:
 s=v['spec']; n=v['metadata']['namespace']; refs=[r if '/' in r else n+'/'+r for r in s.get('gateways',[]) if r!='mesh']
 print(ident(v),'hosts=',s.get('hosts'),'missing gateways=',[r for r in refs if r not in g])
 for r in refs:
  if r in g: print('  gateway',r,'selector',g[r]['spec'].get('selector'),'servers',g[r]['spec'].get('servers'))
 for h in s.get('http',[]): print('  HTTP',json.dumps(h.get('match',[])), 'destinations',json.dumps(h.get('route',[])))
if mode!='repair': sys.exit(0)
# Repair only explicitly selected missing PUBLIC binding; never create internal wildcard gateway.
with open('/dev/tty','r') as tty_in, open('/dev/tty','w', buffering=1) as tty_out:
 def ask(q): print(q,file=tty_out,flush=True); return tty_in.readline().strip()
 name=ask('VirtualService namespace/name to repair (Enter to exit):')
 if not name: sys.exit(0)
 v=next((x for x in vs if ident(x)==name),None)
 if not v: sys.exit('Unknown VirtualService')
 n=v['metadata']['namespace']; s=v['spec']; refs=s.get('gateways',[])
 if n not in ('esignet','inji-certify','injiverify','injiweb') or not s.get('http') or s.get('tcp') or s.get('tls'): sys.exit('Only application HTTP VirtualServices supported')
 old=ask('Missing gateway reference exactly as listed in VirtualService:')
 if old not in refs or old=='mesh' or (old if '/' in old else n+'/'+old) in g or old.endswith('/internal') or old=='internal': sys.exit('Not an eligible missing public gateway reference')
 host=ask('Exact approved public DNS hostname:').lower()
 import re
 if not re.fullmatch(r'[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+',host): sys.exit('Invalid hostname')
 # Avoid altering a shared VS with other bindings or existing exact hosts.
 if refs!=[old] or s.get('hosts') not in (['*'],[host]): sys.exit('Shared or multi-host VirtualService: manual review required; no changes made')
 candidates=[x for x in services if ident(x)=='istio-system/istio-ingressgateway' and x['spec'].get('selector')]
 if len(candidates)!=1: sys.exit('Ingress selector not uniquely identified')
 selector=candidates[0]['spec']['selector']
 for x in gw:
  for server in x['spec'].get('servers',[]):
   if server.get('port',{}).get('number')==80 and any(p.split('/')[-1]=='*' or p.split('/')[-1]==host or (p.split('/')[-1].startswith('*.') and host.endswith(p.split('/')[-1][1:])) for p in server.get('hosts',[])): sys.exit('Overlapping Gateway '+ident(x)+'; manual review required')
 for h in s['http']:
  for route in h.get('route',[]):
   d=route['destination']; target=d['host'].split('.'); dn=target[1] if len(target)>1 else n
   if not any(ident(x)==dn+'/'+target[0] and any(p['port']==d.get('port',{}).get('number') for p in x['spec']['ports']) for x in services): sys.exit('Unverified backend service/port: '+d['host'])
 import hashlib
 gn='inji-repair-'+hashlib.sha256(name.encode()).hexdigest()[:12]
 new={'apiVersion':v['apiVersion'],'kind':'Gateway','metadata':{'name':gn,'namespace':n},'spec':{'selector':selector,'servers':[{'port':{'number':80,'name':'http','protocol':'HTTP'},'hosts':[n+'/'+host]}]}}
 patch={'metadata':{'resourceVersion':v['metadata']['resourceVersion']},'spec':{'hosts':[host],'gateways':[gn]}}
 print('Proposed gateway:',json.dumps(new)); print('Proposed patch:',json.dumps(patch)); print('Existing HTTP routes retained.')
 if ask('Approve public exposure of ALL existing HTTP paths (type REPAIR):')!='REPAIR': sys.exit(0)
 cmd=['kubectl','-n',n,'patch','virtualservice',v['metadata']['name'],'--type=merge','-p',json.dumps(patch)]
 subprocess.run(['kubectl','create','--dry-run=server','-f','-'],input=json.dumps(new),text=True,check=True)
 subprocess.run(cmd+['--dry-run=server'],check=True)
 os.umask(0o077); backup=pathlib.Path('/var/backups/inji-istio')/datetime.datetime.now().strftime('%Y%m%d-%H%M%S-%f'); backup.mkdir(parents=True); (backup/'virtualservice.json').write_text(json.dumps(v,indent=2)); print('Backup:',backup)
 subprocess.run(['kubectl','create','-f','-'],input=json.dumps(new),text=True,check=True)
 try: subprocess.run(cmd,check=True)
 except subprocess.CalledProcessError:
  subprocess.run(['kubectl','-n',n,'delete','gateway',gn],check=False); raise
 print('Repair applied. Validate actual application paths before public access.')
PYREVIEW
}

inji_nginx_validate_live(){
  nginx -t || return 1
  systemctl is-active nginx || return 1
  python3 - <<'PYVALIDATE'
import re,subprocess,pathlib
s=pathlib.Path('/etc/nginx/conf.d/inji-stack-reverse-proxy.conf').read_text()
listen=re.search(r'listen\s+([0-9.]+):(\d+)\s+ssl;',s)
if not listen: raise SystemExit('Cannot identify HTTPS listener')
ip,port=listen.groups(); hosts=sorted(set(' '.join(re.findall(r'server_name\s+([^;]+);',s)).split()))
for h in hosts:
 print(h,flush=True)
 subprocess.run(['curl','--connect-timeout','5','--max-time','15','--resolve',f'{h}:{port}:{ip}','-sS','-o','/dev/null','-w','HTTP=%{http_code} time=%{time_total}\n',f'https://{h}:{port}/'])
print('Root-path results only; verify application-specific paths and identity.')
PYVALIDATE
}

inji_nginx_routes(){
  local mode="$1" tmp d
  tmp=$(mktemp -d)
  kubectl get virtualservices.networking.istio.io -A -o json > "$tmp/vs" && kubectl get gateways.networking.istio.io -A -o json > "$tmp/gw" && kubectl get ingress -A -o json > "$tmp/ing" && kubectl get svc -A -o json > "$tmp/svc" && kubectl get endpointslices.discovery.k8s.io -A -o json > "$tmp/ep" || { rm -rf "$tmp"; return 1; }
  python3 - "$tmp" "$INJI_NGINX_DOMAINS" "$INJI_NGINX_PUBLIC_NODEPORT" "$mode" <<'PYROUTE'
import json,sys,os,subprocess,hashlib
p,domains,port,mode=sys.argv[1:]; domains=domains.split(',')
def load(n):
 with open(p+'/'+n) as f:return json.load(f)['items']
vs,gw,ing,svc,ep=map(load,['vs','gw','ing','svc','ep'])
def ident(x):return x['metadata']['namespace']+'/'+x['metadata']['name']
def match(pattern,h):return pattern=='*' or pattern==h or (pattern.startswith('*.') and h.endswith(pattern[1:]))
public=[s for s in svc if s['metadata']['name']=='istio-ingressgateway' and any(str(q.get('nodePort'))==port and q.get('port')==80 for q in s['spec']['ports'])]
if len(public)!=1 or not public[0]['spec'].get('selector'):sys.exit('Cannot uniquely identify ingress gateway selector')
selector=public[0]['spec']['selector']; ns=public[0]['metadata']['namespace']
print('Gateway selector:',selector)
plans=[]
for h in domains:
 existing=[v for v in vs if h in v['spec'].get('hosts',[])]
 wildcard=[v for v in vs if any(match(x,h) for x in v['spec'].get('hosts',[])) and v not in existing]
 if wildcard and not existing:
  print(h,'wildcard candidates only; routing NOT confirmed; run Istio preflight/review. No duplicate route created.')
  continue
 ingress=[i for i in ing if any(match(r.get('host',''),h) for r in i['spec'].get('rules',[]))]
 if existing:
  print(h,'existing VirtualServices:',', '.join(map(ident,existing)), '- preserved; verify gateway binding and HTTP route')
  continue
 if ingress:
  print(h,'existing Kubernetes Ingress:',', '.join(map(ident,ingress)), '- not duplicated; requires routing review')
  continue
 print(h,'has no matching VirtualService or Ingress')
 if mode!='apply':continue
 # Never guess which service or path should be exposed.
 with open('/dev/tty','r') as tty_in, open('/dev/tty','w', buffering=1) as tty_out:
  def ask(q):
   print(q,file=tty_out,flush=True);return tty_in.readline().strip()
  if ask('Create explicit HTTP route for '+h+'? Type YES, or Enter to skip:')!='YES':continue
  candidates=[s for s in svc if s['metadata']['namespace'] not in ('kube-system','istio-system','default') and s['spec'].get('type')!='ExternalName']
  print('\n'.join(ident(s)+' ports='+','.join(str(q['port']) for q in s['spec']['ports']) for s in candidates),file=tty_out,flush=True)
  dest=ask('Backend namespace/service (review exposure carefully):'); dp=ask('Backend HTTP service port:')
  selected=[s for s in candidates if ident(s)==dest and any(str(q['port'])==dp and q.get('protocol','TCP')=='TCP' for q in s['spec']['ports'])]
  if len(selected)!=1:sys.exit('Invalid service or port; no routes applied')
  dn,ds=dest.split('/')
  if not any(e['metadata']['namespace']==dn and e['metadata'].get('labels',{}).get('kubernetes.io/service-name')==ds and any(a.get('conditions',{}).get('ready') is True for a in e.get('endpoints',[])) for e in ep):sys.exit('Backend has no ready endpoints; no routes applied')
  prefix=ask('Allowed HTTP path prefix (e.g. / or /v1/esignet):')
  if not prefix.startswith('/') or any(c.isspace() for c in prefix):sys.exit('Invalid path prefix')
  if ask('Confirm public exposure '+h+prefix+' -> '+dest+':'+dp+' (type EXPOSE):')!='EXPOSE':continue
  name='inji-public-'+hashlib.sha256(h.encode()).hexdigest()[:16]
  # Avoid overlapping gateway servers even when no VirtualService exists.
  if any(any(match(x.split('/')[-1],h) for x in s.get('hosts',[])) for g in gw for s in g['spec'].get('servers',[])):sys.exit('Existing Gateway covers '+h+'; inspect and bind manually rather than create conflicting Gateway')
  meta={'name':name,'namespace':ns,'labels':{'app.kubernetes.io/managed-by':'inji-nginx-automation'}}
  plans.extend([{'apiVersion':'networking.istio.io/v1beta1','kind':'Gateway','metadata':meta,'spec':{'selector':selector,'servers':[{'port':{'number':80,'name':'http','protocol':'HTTP'},'hosts':[h]}]}},{'apiVersion':'networking.istio.io/v1beta1','kind':'VirtualService','metadata':meta,'spec':{'hosts':[h],'gateways':[name],'http':[{'match':[{'uri':{'prefix':prefix}}],'route':[{'destination':{'host':ds+'.'+dn+'.svc.cluster.local','port':{'number':int(dp)}}}]}]}}])
if plans:
 payload=json.dumps({'apiVersion':'v1','kind':'List','items':plans})
 subprocess.run(['kubectl','create','--dry-run=server','-f','-'],input=payload,text=True,check=True)
 subprocess.run(['kubectl','create','-f','-'],input=payload,text=True,check=True)
 print('Created explicit routes. Existing resources were not overwritten.')
PYROUTE
  local rc=$?; rm -rf "$tmp"; return "$rc"
}
inji_nginx_hostport_conflicts(){
  # RKE2 bundled ingress-nginx commonly claims 80/443 via hostPort and
  # containerd iptables DNAT, even when ss shows no listening userspace socket.
  kubectl get pods -A -o json | python3 -c '
import json,sys
for p in json.load(sys.stdin).get("items",[]):
 spec=p.get("spec",{}); owners=[]
 for c in spec.get("containers",[]):
  for port in c.get("ports",[]):
   if port.get("hostPort",0) in (80,443): owners.append("%s:%s" % (c.get("name"),port["hostPort"]))
 if owners:
  print(p["metadata"]["namespace"]+"/"+p["metadata"]["name"]+" "+",".join(owners))
' || true
}
inji_nginx_port_conflicts(){
  local pods sockets
  INJI_NGINX_USE_ALT_PORTS=NO
  pods="$(inji_nginx_hostport_conflicts)"
  if [[ -n "$pods" ]]; then
    echo 'Kubernetes hostPort 80/443 reservations detected:' >&2
    printf '%s\n' "$pods" >&2
    inji_nginx_log 'RKE2 ingress uses standard web ports. Selecting alternate Nginx ports; existing ingress will remain untouched.'
    INJI_NGINX_USE_ALT_PORTS=YES
  fi
  sockets="$(ss -H -lntp '( sport = :80 or sport = :443 )' 2>/dev/null || true)"
  if [[ -n "$sockets" ]] && printf '%s\n' "$sockets" | grep -v -i nginx >/dev/null; then
    printf 'Port 80/443 owner(s):\n%s\n' "$sockets" >&2
    INJI_NGINX_USE_ALT_PORTS=YES
  fi
}
inji_nginx_first_free_port(){
  local port owners
  for port in "$@"; do
    owners="$(ss -H -lntp "( sport = :$port )" 2>/dev/null || true)"
    if [[ -z "$owners" ]]; then printf '%s' "$port"; return 0; fi
  done
  return 1
}
inji_nginx_select_listen_ports(){
  local http_default=80 https_default=443 port owners
  if [[ "$INJI_NGINX_USE_ALT_PORTS" == YES ]]; then
    http_default="$(inji_nginx_first_free_port 8080 18080 9080 28080)" || { inji_nginx_die 'No free HTTP fallback port'; return 1; }
    https_default="$(inji_nginx_first_free_port 8443 18443 9443 28443)" || { inji_nginx_die 'No free HTTPS fallback port'; return 1; }
  fi
  inji_nginx_ask 'Host Nginx HTTP listen port' "${INJI_NGINX_HTTP_PORT:-$http_default}" INJI_NGINX_HTTP_PORT
  inji_nginx_ask 'Host Nginx HTTPS listen port' "${INJI_NGINX_HTTPS_PORT:-$https_default}" INJI_NGINX_HTTPS_PORT
  for port in "$INJI_NGINX_HTTP_PORT" "$INJI_NGINX_HTTPS_PORT"; do
    [[ "$port" =~ ^[0-9]+$ ]] && ((10#$port >= 1 && 10#$port <= 65535)) || { inji_nginx_die "Invalid listen port $port"; return 1; }
    owners="$(ss -H -lntp "( sport = :$port )" 2>/dev/null || true)"
    if [[ -n "$owners" ]] && printf '%s\n' "$owners" | grep -vi nginx >/dev/null; then
      inji_nginx_die "Port $port already owned by non-Nginx process: $owners"; return 1
    fi
  done
  [[ "$INJI_NGINX_HTTP_PORT" != "$INJI_NGINX_HTTPS_PORT" ]] || { inji_nginx_die 'HTTP and HTTPS listen ports must differ'; return 1; }
  if [[ "$INJI_NGINX_USE_ALT_PORTS" == YES && ( "$INJI_NGINX_HTTP_PORT" == 80 || "$INJI_NGINX_HTTPS_PORT" == 443 ) ]]; then
    inji_nginx_die 'Cannot reuse RKE2-reserved port 80 or 443 on this host'; return 1
  fi
}
inji_nginx_preflight(){
  [[ $EUID -eq 0 ]] || { inji_nginx_die 'Run with sudo/root'; return 1; }
  for binary in kubectl python3 ip ss curl awk grep getent openssl; do command -v "$binary" >/dev/null || { inji_nginx_die "Missing command: $binary"; return 1; }; done
  kubectl get nodes >/dev/null || { inji_nginx_die 'Cannot access cluster with current kubeconfig'; return 1; }
  inji_nginx_port_conflicts || return 1
  inji_nginx_select_listen_ports || return 1
  inji_nginx_choose_ports || return 1
  local candidates default_ip default_domains base_input domains d
  candidates="$(inji_nginx_private_candidates)"
  default_ip="${INJI_NGINX_IP:-${candidates%%,*}}"
  inji_nginx_ask 'Nginx private/interface IP on this node' "$default_ip" INJI_NGINX_IP
  inji_nginx_ipv4 "$INJI_NGINX_IP" || { inji_nginx_die 'Invalid Nginx IP'; return 1; }
  ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$INJI_NGINX_IP" || { inji_nginx_die "Nginx IP $INJI_NGINX_IP is not on this VM"; return 1; }
  inji_nginx_ask 'Public IP used by DNS A records (can be NAT public IP)' "${INJI_NGINX_PUBLIC_IP:-$INJI_NGINX_IP}" INJI_NGINX_PUBLIC_IP
  inji_nginx_ipv4 "$INJI_NGINX_PUBLIC_IP" || { inji_nginx_die 'Invalid public IP'; return 1; }
  inji_nginx_ask 'Certificate base domain, e.g. onpremdev.idencode.link' "${INJI_NGINX_BASE_DOMAIN:-}" INJI_NGINX_BASE_DOMAIN
  inji_nginx_domain "$INJI_NGINX_BASE_DOMAIN" || { inji_nginx_die 'Invalid certificate base domain'; return 1; }
  default_domains="$(inji_nginx_detect_vs_domains)"
  [[ -n "${INJI_NGINX_DOMAINS:-}" ]] && default_domains="$INJI_NGINX_DOMAINS"
  inji_nginx_log "VirtualService hosts detected: ${default_domains:-none}"
  inji_nginx_ask 'Comma-separated PUBLIC DNS application hosts' "$default_domains" INJI_NGINX_DOMAINS
  [[ -n "$INJI_NGINX_DOMAINS" ]] || { inji_nginx_die 'At least one public hostname required'; return 1; }
  [[ "$INJI_NGINX_DOMAINS" != *[[:space:]]* ]] || { inji_nginx_die 'Spaces not allowed in comma-separated domain names'; return 1; }
  local -a hostnames; local IFS=,; read -ra hostnames <<< "$INJI_NGINX_DOMAINS"
  for d in "${hostnames[@]}"; do
    inji_nginx_domain "$d" || { inji_nginx_die "Invalid hostname: $d"; return 1; }
    if [[ ",$default_domains," != *",$d,"* ]]; then
      inji_nginx_log "NOTICE: $d is not currently listed in the discovered VirtualServices; Istio may return 404 until its routing is configured."
    fi
    # A wildcard *.base protects only exactly one subdomain level.
    [[ "$d" == "$INJI_NGINX_BASE_DOMAIN" || "$d" == *".$INJI_NGINX_BASE_DOMAIN" && "${d%.$INJI_NGINX_BASE_DOMAIN}" != *.* ]] || {
      inji_nginx_die "$d is not covered by *.$INJI_NGINX_BASE_DOMAIN and $INJI_NGINX_BASE_DOMAIN"; return 1;
    }
  done
  inji_nginx_routes inspect || return 1
  # AUTO_SSL_PREFLIGHT_V2
  if [[ -z "${INJI_NGINX_EXISTING_SSL:-}" ||
        "${INJI_NGINX_EXISTING_SSL:-}" == no ]]; then
    if inji_nginx_discover_certificate; then
      INJI_NGINX_EXISTING_SSL=yes
      inji_nginx_log 'Existing SSL automatically selected'
    fi
  fi
  inji_nginx_ask 'Are valid SSL certificates already available? (yes/no)' "${INJI_NGINX_EXISTING_SSL:-}" INJI_NGINX_EXISTING_SSL
  case "${INJI_NGINX_EXISTING_SSL,,}" in
    yes|y)
      INJI_NGINX_EXISTING_SSL=yes
      inji_nginx_ask 'Existing SSL certificate/fullchain PEM path' "${INJI_NGINX_CERT_PATH:-/etc/letsencrypt/live/$INJI_NGINX_BASE_DOMAIN/fullchain.pem}" INJI_NGINX_CERT_PATH
      inji_nginx_ask 'Existing SSL private key PEM path' "${INJI_NGINX_KEY_PATH:-/etc/letsencrypt/live/$INJI_NGINX_BASE_DOMAIN/privkey.pem}" INJI_NGINX_KEY_PATH
      inji_nginx_validate_certificate || return 1
      inji_nginx_log 'Existing certificate selected: skipping Certbot and ACME TXT validation.' ;;
    no|n)
      INJI_NGINX_EXISTING_SSL=no
      INJI_NGINX_CERT_PATH="/etc/letsencrypt/live/$INJI_NGINX_BASE_DOMAIN/fullchain.pem"
      INJI_NGINX_KEY_PATH="/etc/letsencrypt/live/$INJI_NGINX_BASE_DOMAIN/privkey.pem"
      inji_nginx_ask 'Email for Lets Encrypt account' "${INJI_NGINX_EMAIL:-}" INJI_NGINX_EMAIL
      [[ "$INJI_NGINX_EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || { inji_nginx_die 'Valid email required'; return 1; } ;;
    *) inji_nginx_die 'Explicit yes/no certificate selection required'; return 1 ;;
  esac
  local nodes_json
  nodes_json="$(kubectl get nodes -o json)"
  local node_ips
  node_ips="$(printf '%s' "$nodes_json" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(",".join([a["address"] for n in d["items"] for a in n["status"]["addresses"] if a["type"]=="InternalIP"]))')"
  inji_nginx_ask 'Comma-separated RKE2 node internal IPs for upstream' "$node_ips" INJI_NGINX_NODE_IPS
  local -a nodelist; IFS=, read -ra nodelist <<< "$INJI_NGINX_NODE_IPS"
  for d in "${nodelist[@]}"; do inji_nginx_ipv4 "$d" || { inji_nginx_die "Invalid upstream IP $d"; return 1; }; done
  [[ ${#nodelist[@]} -gt 0 ]] || { inji_nginx_die 'No upstream nodes'; return 1; }
  inji_nginx_log 'DNS REQUIREMENTS (must be updated by DNS administrator):'
  printf '  %-44s A    %s\n' "${INJI_NGINX_BASE_DOMAIN}" "$INJI_NGINX_PUBLIC_IP"
  for d in "${hostnames[@]}"; do printf '  %-44s A    %s\n' "$d" "$INJI_NGINX_PUBLIC_IP"; done
  if [[ "$INJI_NGINX_EXISTING_SSL" == no ]]; then
  printf '\n  ACME TXT challenge name: _acme-challenge.%s\n' "$INJI_NGINX_BASE_DOMAIN"
  printf '  ACME TXT VALUE: generated by Certbot at issuance time (not predictable in advance).\n'
  printf '  For wildcard + apex, retain BOTH TXT values if Certbot requests two.\n'
  fi
  printf '  NAT FOR PUBLIC HTTPS: external TCP 443 -> %s:%s\n' "$INJI_NGINX_IP" "$INJI_NGINX_HTTPS_PORT"
  printf '  NAT FOR HTTP (optional): external TCP 80 -> %s:%s\n' "$INJI_NGINX_IP" "$INJI_NGINX_HTTP_PORT"
  if [[ "$INJI_NGINX_HTTPS_PORT" != 443 ]]; then
    echo '  WARNING: If the public IP is assigned directly (no NAT/LB), ordinary https://domain access requires a deliberate port-443 architecture change.'
  fi
  inji_nginx_log 'Current DNS A resolution (informational):'
  for d in "${hostnames[@]}"; do printf '  %s => %s\n' "$d" "$(getent ahostsv4 "$d" 2>/dev/null | awk 'NR==1{print $1}' || true)"; done
}
inji_nginx_validate_certificate(){
  local full="$INJI_NGINX_CERT_PATH" key="$INJI_NGINX_KEY_PATH" certpub keypub d sans
  local -a hosts
  for d in "$full" "$key"; do
    [[ "$d" =~ ^/[a-zA-Z0-9_./+-]+$ && -f "$d" && -r "$d" && -s "$d" ]] || { inji_nginx_die "Invalid or unreadable PEM path: $d"; return 1; }
  done
  openssl x509 -in "$full" -checkend 86400 -noout >/dev/null || { inji_nginx_die 'Certificate invalid or expires within 24 hours'; return 1; }
  # Verify validity start and DNS SAN coverage (no CN-only fallback).
  python3 - "$full" <<'PYVALID' || return 1
import subprocess,sys,datetime,email.utils
v=subprocess.check_output(['openssl','x509','-in',sys.argv[1],'-noout','-startdate'],text=True).strip().split('=',1)[1]
if email.utils.parsedate_to_datetime(v).astimezone(datetime.timezone.utc)>datetime.datetime.now(datetime.timezone.utc):
 sys.exit('Certificate is not yet valid')
PYVALID
  certpub="$(openssl x509 -in "$full" -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256)" || return 1
  keypub="$(openssl pkey -in "$key" -passin pass: -pubout -outform DER | openssl dgst -sha256)" || { inji_nginx_die 'Private key unreadable or encrypted; supply a usable unencrypted PEM key'; return 1; }
  [[ "$certpub" == "$keypub" ]] || { inji_nginx_die 'Certificate and private key do not match'; return 1; }
  sans="$(openssl x509 -in "$full" -noout -ext subjectAltName)" || return 1
  [[ "$sans" == *DNS:* ]] || { inji_nginx_die 'Certificate has no DNS SAN'; return 1; }
  IFS=, read -ra hosts <<< "$INJI_NGINX_DOMAINS"
  for d in "${hosts[@]}"; do
    [[ "$(openssl x509 -in "$full" -noout -checkhost "$d")" == *'does match certificate' ]] || { inji_nginx_die "Certificate does not cover $d"; return 1; }
  done
  inji_nginx_log "Certificate and private key validated: $full"
  openssl x509 -in "$full" -noout -subject -enddate
}
inji_nginx_ensure_packages(){
  local -a packages=()
  export DEBIAN_FRONTEND=noninteractive
  command -v nginx >/dev/null || packages+=(nginx)
  if [[ "$INJI_NGINX_EXISTING_SSL" == no ]]; then
    command -v certbot >/dev/null || packages+=(certbot)
    command -v dig >/dev/null || packages+=(dnsutils)
  fi
  ((${#packages[@]})) || return 0
  command -v apt-get >/dev/null || { inji_nginx_die 'Requires Ubuntu/Debian apt-get'; return 1; }
  apt-get update && apt-get install -y "${packages[@]}"
}

# AUTOMATIC_CERTIFICATE_DISCOVERY

inji_nginx_discover_certificate(){

  local base="$INJI_NGINX_BASE_DOMAIN"
  local dir expiry
  local best_expiry=0
  local best_cert=""
  local best_key=""
  local old_cert="${INJI_NGINX_CERT_PATH:-}"
  local old_key="${INJI_NGINX_KEY_PATH:-}"

  inji_nginx_log "Searching existing certificates for $base"

  for dir in \
    "/etc/letsencrypt/live/$base" \
    "/etc/letsencrypt/live/$base"-*
  do

    [[ -d "$dir" ]] || continue

    [[ -s "$dir/fullchain.pem" ]] || continue
    [[ -s "$dir/privkey.pem" ]] || continue

    INJI_NGINX_CERT_PATH="$dir/fullchain.pem"
    INJI_NGINX_KEY_PATH="$dir/privkey.pem"

    # Use existing certificate validation function.
    if ! inji_nginx_validate_certificate \
        >/dev/null 2>&1
    then
      continue
    fi

    openssl x509 \
      -in "$INJI_NGINX_CERT_PATH" \
      -checkend 604800 -noout \
      >/dev/null 2>&1 || continue

    expiry=$(openssl x509 \
      -in "$INJI_NGINX_CERT_PATH" \
      -enddate -noout) || continue

    expiry=$(date -d "${expiry#notAfter=}" +%s) \
      || continue

    if (( expiry > best_expiry )); then

      best_expiry="$expiry"
      best_cert="$INJI_NGINX_CERT_PATH"
      best_key="$INJI_NGINX_KEY_PATH"

    fi

  done

  if [[ -z "$best_cert" ]]; then

    INJI_NGINX_CERT_PATH="$old_cert"
    INJI_NGINX_KEY_PATH="$old_key"

    return 1

  fi

  INJI_NGINX_CERT_PATH="$best_cert"
  INJI_NGINX_KEY_PATH="$best_key"

  inji_nginx_log "Selected certificate: $INJI_NGINX_CERT_PATH"
  inji_nginx_log "Selected private key: $INJI_NGINX_KEY_PATH"

  return 0
}


inji_nginx_ensure_certificate(){

  inji_nginx_log 'Starting automatic SSL certificate selection'

  # Respect explicitly selected existing certificates.
  if [[ "${INJI_NGINX_EXISTING_SSL:-no}" == yes ]]; then

    if inji_nginx_validate_certificate; then

      inji_nginx_log 'Existing SSL certificate validated'
      return 0

    fi

    inji_nginx_log 'Selected certificate invalid; searching alternatives'

  fi

  # Automatically discover existing Certbot certificates.
  if inji_nginx_discover_certificate; then

    INJI_NGINX_EXISTING_SSL=yes

    inji_nginx_validate_certificate || return 1

    inji_nginx_log 'Existing certificate reused; Certbot skipped'

    return 0

  fi

  # Never silently issue a certificate when reuse was requested.
  if [[ "${INJI_NGINX_EXISTING_SSL:-no}" == yes ]]; then

    inji_nginx_die 'No usable existing certificate found'
    return 1

  fi

  inji_nginx_log 'No valid existing certificate found'

  [[ -n "${INJI_NGINX_EMAIL:-}" ]] || {
    inji_nginx_die 'Lets Encrypt email is required'
    return 1
  }

  command -v certbot >/dev/null || {
    inji_nginx_die 'Certbot is not installed'
    return 1
  }

  inji_nginx_log 'Starting new SSL certificate generation'

  inji_nginx_log "DNS TXT record: _acme-challenge.$INJI_NGINX_BASE_DOMAIN"

  inji_nginx_log 'Keep all requested TXT values until Certbot finishes'

  inji_nginx_confirm \
    'Begin interactive ACME DNS-01 certificate issuance' \
    CERTBOT || return 1

  certbot certonly \
    --manual \
    --preferred-challenges dns \
    --agree-tos \
    --no-eff-email \
    --email "$INJI_NGINX_EMAIL" \
    --cert-name "$INJI_NGINX_BASE_DOMAIN" \
    --keep-until-expiring \
    -d "*.$INJI_NGINX_BASE_DOMAIN" \
    -d "$INJI_NGINX_BASE_DOMAIN" || return 1

  # Discover actual path after successful issuance.
  inji_nginx_discover_certificate || {

    inji_nginx_die 'Certificate generated but no valid certificate path discovered'
    return 1

  }

  inji_nginx_validate_certificate || return 1

  inji_nginx_log 'SSL certificate configuration completed'

  return 0
}
inji_nginx_write_config(){
  local target=/etc/nginx/conf.d/inji-stack-reverse-proxy.conf temp backup_name conf_dir=/etc/nginx/conf.d
  local d; local -a nodelist hostnames
  local IFS=,; read -ra nodelist <<< "$INJI_NGINX_NODE_IPS"; read -ra hostnames <<< "$INJI_NGINX_DOMAINS"
  local public_hosts="${hostnames[*]}"; public_hosts="${public_hosts//,/ }"
  mkdir -p "$conf_dir" /var/backups/inji-nginx
  local nginx_conf=/etc/nginx/nginx.conf
  [[ -f "$nginx_conf" ]] || { inji_nginx_die 'Nginx main configuration missing'; return 1; }
  nginx -T 2>&1 | grep -Eq 'include /etc/nginx/conf.d/\*\.conf;' || { inji_nginx_die 'Existing Nginx does not include conf.d/*.conf; will not change main nginx.conf'; return 1; }
  temp="$(mktemp "$conf_dir/.inji-stack-XXXXXX")"
  {
    printf '# Generated by Inji MOSIP automation; adapted from mosip/k8s-infra v1.2.0.1-B3\n'
    printf 'upstream inji_istio_public_http {\n'
    for d in "${nodelist[@]}"; do printf '    server %s:%s max_fails=3 fail_timeout=10s;\n' "$d" "$INJI_NGINX_PUBLIC_NODEPORT"; done
    printf '    keepalive 32;\n}\n'
    printf 'map $http_upgrade $inji_ws_connection { default upgrade; "" close; }\n'
    printf 'server {\n    listen %s:%s;\n    server_name %s;\n    return 301 https://$host$request_uri;\n}\n' "$INJI_NGINX_IP" "$INJI_NGINX_HTTP_PORT" "$public_hosts"
    printf 'server {\n    listen %s:%s ssl;\n    server_name %s;\n' "$INJI_NGINX_IP" "$INJI_NGINX_HTTPS_PORT" "$public_hosts"
    printf '    ssl_certificate %s;\n' "$INJI_NGINX_CERT_PATH"
    printf '    ssl_certificate_key %s;\n' "$INJI_NGINX_KEY_PATH"
    cat <<'NGINX'
    ssl_protocols TLSv1.2 TLSv1.3;
    client_max_body_size 50m;
    proxy_read_timeout 120s;
    proxy_connect_timeout 30s;
    proxy_send_timeout 120s;
    location / {
        proxy_pass http://inji_istio_public_http;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Port 443;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $inji_ws_connection;
    }
}
NGINX
  } > "$temp"
  chmod 600 "$temp"
  # nginx -t fails if another Nginx server exists with same upstream names; stop safely.
  backup_name=""
  if [[ -f "$target" ]]; then
    backup_name="/var/backups/inji-nginx/inji-stack-reverse-proxy-$(date +%Y%m%d-%H%M%S).conf"
    cp -a "$target" "$backup_name"
  fi
  mv -f "$temp" "$target"
  if ! nginx -t; then
    if [[ -n "$backup_name" ]]; then cp -a "$backup_name" "$target"; else rm -f "$target"; fi
    nginx -t || true
    inji_nginx_die "Nginx syntax failed; restored previous configuration ($backup_name)"
    return 1
  fi
  systemctl enable nginx >/dev/null
  if ! { if systemctl is-active --quiet nginx; then systemctl reload nginx; else systemctl start nginx; fi; }; then
    if [[ -n "$backup_name" ]]; then cp -a "$backup_name" "$target"; else rm -f "$target"; fi
    systemctl reload nginx || true
    inji_nginx_die 'Nginx reload failed; restored previous configuration'
    return 1
  fi
  inji_nginx_log "Nginx configured at $target (backup: ${backup_name:-none})"
}
inji_nginx_status(){
  systemctl status nginx --no-pager || true
  [[ -f /etc/nginx/conf.d/inji-stack-reverse-proxy.conf ]] && grep -E '^ *listen|^ *server_name|^ *server ' /etc/nginx/conf.d/inji-stack-reverse-proxy.conf || true
}
inji_nginx_main(){
  local mode="${1:---install}"
  case "$mode" in
    --istio-preflight) inji_istio_review inspect ;;
    --istio-repair) inji_istio_review repair ;;
    --nginx-validate) inji_nginx_validate_live ;;
    --status) inji_nginx_status ;;
    --preflight) inji_nginx_preflight ;;
    --install)
      inji_nginx_preflight || return 1
      inji_nginx_log 'This is the SINGLE-NODE test deployment. No PostgreSQL/ActiveMQ TCP listener will be exposed.'
      inji_nginx_confirm "Install host Nginx on $INJI_NGINX_IP and configure selected SSL certificate for $INJI_NGINX_BASE_DOMAIN" INSTALL_NGINX || return 1
      inji_nginx_routes apply || return 1
      inji_nginx_ensure_packages || return 1
      inji_nginx_ensure_certificate || return 1
      inji_nginx_write_config || return 1
      # NGINX_FINAL_CONFIG_CHECK_V2
      [[ -s /etc/nginx/conf.d/inji-stack-reverse-proxy.conf ]] || {
        inji_nginx_die 'Nginx reverse proxy configuration missing'
        return 1
      }

      nginx -t || return 1

      systemctl enable nginx || return 1

      systemctl restart nginx || return 1

      systemctl is-active --quiet nginx || {
        inji_nginx_die 'Nginx service is not active'
        return 1
      }

      inji_nginx_log 'Nginx configuration and service validated successfully'
      inji_nginx_log 'Public HTTPS reverse proxy configured.'
      if [[ "$INJI_NGINX_EXISTING_SSL" == no ]]; then
        inji_nginx_log 'Manual DNS-01 does NOT renew automatically; configure DNS API automation for unattended renewal.'
      else
        inji_nginx_log 'Existing certificate retained; renewal remains the responsibility of its existing certificate manager.'
      fi
      inji_nginx_log "Verify: systemctl status nginx; nginx -t; curl -kI --resolve <domain>:$INJI_NGINX_HTTPS_PORT:$INJI_NGINX_IP https://<domain>:$INJI_NGINX_HTTPS_PORT/"
      ;;
    *) echo "Usage: $0 [--install|--preflight|--status]" >&2; return 2;;
  esac
}

# Optional post-deployment stage. Set RUN_NGINX_SETUP=YES for unattended
# selection; DNS-01 verification itself remains interactive by design.
run_nginx_stage_if_requested(){
  local choice="${RUN_NGINX_SETUP:-}"
  if [[ -z "$choice" && -t 0 ]]; then
    ask 'Install/configure host Nginx HTTPS reverse proxy now? (y/N)' choice N
  fi
  case "$choice" in
    YES|yes|Y|y) inji_nginx_main --install ;;
    ''|NO|no|N|n) info 'Skipping Nginx stage; run --nginx later.' ;;
    *) fail "Invalid RUN_NGINX_SETUP value: $choice" ;;
  esac
}

inji_nginx_sync(){
  python3 - <<'PY_SYNC'
import json, subprocess as s, re, pathlib, ipaddress, tempfile, os, shutil, datetime

def run(*args): return s.check_output(args,text=True)
def k(*args): return json.loads(run('kubectl',*args,'-o','json'))
def ask(q):
    with open('/dev/tty','r') as t:
        print(q,end='',flush=True); return t.readline().strip()
p=pathlib.Path('/etc/nginx/conf.d/inji-stack-reverse-proxy.conf')
old=p.read_text()
if not old.startswith('# Generated by Inji MOSIP automation'): raise SystemExit('Unrecognized config; stopping')
public=k('-n','istio-system','get','svc','istio-ingressgateway')['spec']
internal=k('-n','istio-system','get','svc','istio-ingressgateway-internal')['spec']
port=next(x['nodePort'] for x in public['ports'] if x['port']==80)
if internal['type']!='ClusterIP': raise SystemExit('Internal service must be ClusterIP')
ip=str(ipaddress.IPv4Address(internal['clusterIP']))
http=re.search(r'listen ([\d.]+):(\d+);',old); tls=re.search(r'listen ([\d.]+):(\d+) ssl;',old)
if not http or not tls: raise SystemExit('Unexpected listen configuration')
node=http[1]; ipaddress.IPv4Address(node)
cert=re.search(r'ssl_certificate ([^;]+);',old)[1]; key=re.search(r'ssl_certificate_key ([^;]+);',old)[1]
gws=k('get','gateway.networking.istio.io','-A')['items']
def hosts(selector):
    return {h for g in gws if g['spec'].get('selector',{}).get('istio')==selector for v in g['spec']['servers'] if v['port']['number']==80 and v['port']['protocol']=='HTTP' for h in v['hosts'] if re.fullmatch(r'[a-zA-Z0-9.-]+',h) and '.' in h}
internal_host=next(g['spec']['servers'][0]['hosts'][0] for g in gws if g['metadata']['namespace']=='istio-system' and g['metadata']['name']=='internal')
if internal_host not in hosts('ingressgateway-internal'): raise SystemExit('Invalid internal hostname')
public_hosts=hosts('ingressgateway')-hosts('ingressgateway-internal')
# Do not add new public hosts without explicit approval; correct known typo only.
previous=set(' '.join(re.findall(r'server_name ([^;]+);',old)).split())
previous.discard('heathservices.cdpi.idencode.link'); previous.add('healthservices.cdpi.idencode.link')
certify_mock='injicertify-mock.cdpi.idencode.link'
if certify_mock not in public_hosts: raise SystemExit('Certify mock public Istio Gateway hostname not found')
previous.add(certify_mock)
selected=sorted(public_hosts & previous)
print('Existing public hosts retained:',selected,'\nDiscovered but not enabled:',sorted(public_hosts-set(selected)))
print('Internal host:',internal_host,'upstream:',ip,'\nPublic upstream:',node,port)
raw=ask('Trusted LAN/VPN CIDRs (comma separated, required): ')
nets=[ipaddress.ip_network(x.strip(),strict=True) for x in raw.split(',') if x.strip()]
if not nets or any(n.prefixlen==0 for n in nets): raise SystemExit('Explicit restricted CIDRs required')
for h in selected+[internal_host]:
    out=run('openssl','x509','-in',cert,'-noout','-checkhost',h)
    if 'does match certificate' not in out: raise SystemExit('Certificate mismatch: '+h)
s.check_call(['openssl','x509','-in',cert,'-noout','-checkend','0'])
if not selected: raise SystemExit('No approved public hosts')
acl=''.join(f'        allow {n};\n' for n in nets)+'        deny all;\n'
def server(names, upstream, restricted=False):
    return f'''server {{
    listen {node}:{http[2]};
    server_name {names};
    return 301 https://$host$request_uri;
}}
server {{
    listen {node}:{tls[2]} ssl;
    server_name {names};
    ssl_certificate {cert};
    ssl_certificate_key {key};
    ssl_protocols TLSv1.2 TLSv1.3;
    client_max_body_size 50m;
    proxy_read_timeout 120s;
    if ($ssl_server_name != $host) {{ return 421; }}
    location / {{
{acl if restricted else ''}        proxy_pass http://{upstream};
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Port 443;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $inji_ws_connection;
    }}
}}
'''
# Restrict mock routes at public API host by allowing only eSignet prefix.
api=next(g['spec']['servers'][0]['hosts'][0] for g in gws if g['metadata']['namespace']=='istio-system' and g['metadata']['name']=='public')
text=f'''# Generated by Inji MOSIP automation; synchronized ingress routes
upstream inji_istio_public_http {{ server {node}:{port}; keepalive 32; }}
upstream inji_istio_internal_http {{ server {ip}:80; keepalive 32; }}
map $http_upgrade $inji_ws_connection {{ default upgrade; "" close; }}
server {{ listen {node}:{http[2]} default_server; server_name _; return 444; }}
server {{ listen {node}:{tls[2]} ssl default_server; server_name _; ssl_reject_handshake on; }}
'''
for h in selected:
    block=server(h,'inji_istio_public_http',h.startswith('healthservices.') or h==certify_mock)
    if h==api: block=block.replace('    location / {','    location / { return 403; }\n    location /v1/esignet/ {')
    text+=block
text+=server(internal_host,'inji_istio_internal_http',True)
# Preserve standard listeners already enabled by --nginx-standard-ports.
for alternate, standard in [('8080','80'),('8443','443')]:
    if re.search(r'listen '+re.escape(node)+':'+standard+r'(?=[ ;])',old):
        text=re.sub(r'(listen '+re.escape(node)+':'+alternate+r'([^;]*);)',lambda m:m[0]+' listen '+node+':'+standard+m[2]+';',text)
print('Public API restricted to /v1/esignet/; healthservices and Certify mock restricted to trusted CIDRs. Existing Certify application untouched. Direct NodePort access requires separate firewall controls.')
if ask('Type SYNC_NGINX to apply: ')!='SYNC_NGINX': raise SystemExit('Cancelled')
s.check_call(['nginx','-t']); s.check_call(['systemctl','is-active','--quiet','nginx'])
b=pathlib.Path('/var/backups/inji-nginx'); b.mkdir(parents=True,exist_ok=True)
backup=b/('sync-'+datetime.datetime.now().strftime('%Y%m%d-%H%M%S-%f')+'.conf'); shutil.copy2(p,backup)
def replace(data):
    fd,name=tempfile.mkstemp(dir=p.parent,prefix='.inji-sync-'); os.fchmod(fd,0o600)
    with os.fdopen(fd,'w') as f: f.write(data)
    os.replace(name,p)
try:
    replace(text)
    result=s.run(['nginx','-t'],capture_output=True,text=True); print(result.stderr)
    if result.returncode or 'conflicting server name' in result.stderr: raise RuntimeError('Nginx validation failed')
    s.check_call(['systemctl','reload','nginx'])
except BaseException:
    replace(old); s.run(['nginx','-t']); s.run(['systemctl','reload','nginx']); raise
print('Nginx synchronized; backup:',backup)
PY_SYNC
}

inji_nginx_standard_ports(){
  python3 - <<'PY_PORTS'
import json, subprocess as s, pathlib, re, time, shutil, datetime, os, tempfile

def run(*a): return s.check_output(a,text=True)
def k(*a): return json.loads(run('kubectl',*a,'-o','json'))
ns='kube-system'; name='rke2-ingress-nginx'; ds=name+'-controller'
p=pathlib.Path('/etc/nginx/conf.d/inji-stack-reverse-proxy.conf'); old=p.read_text()
if not old.startswith('# Generated by Inji MOSIP automation; synchronized ingress routes'): raise SystemExit('Run --nginx-sync first')
if k('get','ingress','-A')['items']: raise SystemExit('Existing Ingress resources: review before changing hostPorts')
configs=k('-n',ns,'get','helmchartconfig')['items']; existing=next((x for x in configs if x['metadata']['name']==name),None)
values='controller:\n  hostPort:\n    enabled: false\n'
if existing and existing['spec'].get('valuesContent')!=values: raise SystemExit('Existing HelmChartConfig differs; refusing overwrite')
node=re.search(r'listen ([\d.]+):8080;',old)
if not node: raise SystemExit('Expected synchronized 8080 listener not found')
ip=node[1]
new=re.sub(r'(listen '+re.escape(ip)+r':)(8080|8443)([^;]*);',lambda m:m[0] if re.search(r'listen '+re.escape(ip)+r':'+('80' if m[2]=='8080' else '443')+re.escape(m[3])+r';',old) else m[0]+'\n    '+m[1]+('80' if m[2]=='8080' else '443')+m[3]+';',old)
# Keep alternate ports for rollback and existing clients.
print('Target:',ip,'80/443 plus existing 8080/8443; retain ingress controller')
with open('/dev/tty') as t:
    print('Type STANDARD_PORTS to apply: ',end='',flush=True)
    if t.readline().strip()!='STANDARD_PORTS': raise SystemExit('Cancelled')
s.check_call(['nginx','-t'])
b=pathlib.Path('/var/backups/inji-nginx'); b.mkdir(parents=True,exist_ok=True)
backup=b/('ports-'+datetime.datetime.now().strftime('%Y%m%d-%H%M%S-%f')+'.conf'); shutil.copy2(p,backup)
manifest={'apiVersion':'helm.cattle.io/v1','kind':'HelmChartConfig','metadata':{'name':name,'namespace':ns},'spec':{'valuesContent':values}}
def replace(data):
    fd,tmp=tempfile.mkstemp(dir=p.parent,prefix='.inji-ports-'); os.fchmod(fd,0o600)
    with os.fdopen(fd,'w') as f:f.write(data)
    os.replace(tmp,p)
def hostports(spec):return any(c.get('hostPort') in (80,443) for x in spec.get('containers',[]) for c in x.get('ports',[]))
created=False
try:
    if not existing:
        s.run(['kubectl','create','-f','-'],input=json.dumps(manifest),text=True,check=True); created=True
    for _ in range(180):
        d=k('-n',ns,'get','ds',ds)
        pods=k('-n',ns,'get','pods','-l','app.kubernetes.io/name=rke2-ingress-nginx')['items']
        if not hostports(d['spec']['template']['spec']) and not any(hostports(x['spec']) for x in pods):break
        time.sleep(5)
    else:raise RuntimeError('Timed out waiting for hostPort removal')
    s.check_call(['kubectl','-n',ns,'rollout','status','ds/'+ds,'--timeout=600s'])
    nat=run('iptables','-t','nat','-S')
    if re.search(r'--dport (80|443) -j DNAT --to-destination .*:(80|443)\b',nat):raise RuntimeError('HostPort DNAT still present; inspect before proceeding')
    replace(new)
    r=s.run(['nginx','-t'],capture_output=True,text=True); print(r.stderr)
    if r.returncode or 'conflicting server name' in r.stderr:raise RuntimeError('Nginx config validation failed')
    s.check_call(['systemctl','reload','nginx'])
    # Reload signals the master asynchronously; wait for actual TLS readiness.
    tests=[('api.cdpi.idencode.link','/v1/esignet/.well-known/openid-configuration','200'),('api-internal.cdpi.idencode.link','/v1/keymanager/actuator/health','200'),('api.cdpi.idencode.link','/v1/mock-identity-system/','403'),('injiweb.cdpi.idencode.link','/','200')]
    def probe(host,path):
        return s.run(['curl','--noproxy','*','-sS','--connect-timeout','3','--max-time','10','--resolve',f'{host}:443:{ip}','-o','/dev/null','-w','%{http_code}',f'https://{host}{path}'],capture_output=True,text=True)
    print('Waiting for Nginx HTTPS listener after reload...',flush=True)
    for attempt in range(30):
        r=probe(*tests[0][:2])
        if r.returncode==0 and r.stdout=='200': break
        print(f'Attempt {attempt+1}: curl={r.returncode} HTTP={r.stdout} {r.stderr.strip()}',flush=True)
        time.sleep(2)
    else: raise RuntimeError('HTTPS readiness failed after reload')
    for host,path,expected in tests:
        r=probe(host,path)
        print(host,path,r.stdout,flush=True)
        if r.returncode or r.stdout!=expected: raise RuntimeError('Unexpected HTTPS response: '+r.stderr)
except BaseException:
    print('Diagnostics before rollback:',flush=True)
    s.run(['ss','-lntp'])
    s.run(['journalctl','-u','nginx','-n','40','--no-pager'])
    if pathlib.Path('/var/log/nginx/error.log').exists(): s.run(['tail','-n','40','/var/log/nginx/error.log'])
    replace(old); s.run(['nginx','-t']); s.run(['systemctl','reload','nginx'])
    if created:s.run(['kubectl','-n',ns,'delete','helmchartconfig',name]); print('Requested Helm override rollback; verify controller reconciliation')
    raise
print('Standard ports configured; backup:',backup)
PY_PORTS
}


resume_all(){
  setup_kube
  need helm

  info 'Starting complete deployment continuation'

  kubectl --request-timeout=10s get --raw='/readyz' \
    || fail 'Kubernetes API is not ready'

  kubectl wait --for=condition=Ready nodes --all --timeout=180s

  kubectl -n default get configmap global >/dev/null \
    || fail 'Global ConfigMap missing'

  kubectl -n config-server get configmap inji-stack-config >/dev/null \
    || fail 'Inji stack ConfigMap missing'

  info 'Stage 1: Resume external and MOSIP modules'
  resume_external

  info 'Stage 2: Validate Config Server'
  kubectl -n config-server rollout status \
    deployment/config-server --timeout=600s

  info 'Stage 3: Initialize Certify database'

  if helm status postgres-init-certify \
      -n inji-certify -o json 2>/dev/null \
      | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin)["info"]["status"]=="deployed" else 1)'
  then
    info 'Existing Certify DB initialization release found'
    info 'Skipping repeated Certify database initialization'
  else
    if helm status postgres-init-certify \
        -n inji-certify >/dev/null 2>&1
    then
      fail 'Existing Certify DB release is unhealthy; inspect before rerun'
    fi

    init_certify_db
  fi

  info 'Stage 4: Inji application deployment'

  if [[ "${RUN_INJI_APPS:-NO}" == YES ]]; then
    run_inji_app_addon --all
  else
    info 'Inji application deployment disabled'
  fi

  info 'Stage 5: Optional Nginx configuration'
  run_nginx_stage_if_requested

  info 'Stage 6: Final deployment inventory'

  kubectl get nodes -o wide
  kubectl get pods -A
  kubectl get svc -A
  helm list -A

  info 'Complete deployment continuation finished'
}


# AUTOMATED_RKE2_INGRESS_CONFIG
configure_rke2_ingress_nginx(){

  local source="$ROOT_DIR/config/rke2-ingress-nginx-config.yaml"
  local target="/var/lib/rancher/rke2/server/manifests/rke2-ingress-nginx-config.yaml"
  local controller=""
  local elapsed=0
  local timeout=900
  local interval=15

  info 'Configuring RKE2 ingress-nginx HelmChartConfig'

  [[ -f "$source" ]] || \
    fail "Missing ingress configuration: $source"

  kubectl apply --dry-run=server \
    -f "$source" >/dev/null

  mkdir -p "$(dirname "$target")"

  if [[ -f "$target" ]]; then
    mkdir -p "$ROOT_DIR/backups"

    cp -a "$target" \
      "$ROOT_DIR/backups/rke2-ingress-nginx-config.$(date +%Y%m%d-%H%M%S).yaml"
  fi

  install -m 0644 "$source" "$target"

  kubectl apply -f "$target"

  kubectl -n kube-system get helmchartconfig \
    rke2-ingress-nginx

  info 'Waiting for RKE2 ingress-nginx HelmChart'

  elapsed=0

  until kubectl -n kube-system get helmchart \
      rke2-ingress-nginx >/dev/null 2>&1
  do
    if (( elapsed >= 300 )); then
      kubectl -n kube-system get helmchart || true

      fail 'RKE2 ingress-nginx HelmChart missing. Check whether ingress-nginx is disabled.'
    fi

    info "Waiting for HelmChart: ${elapsed}s"

    sleep "$interval"
    elapsed=$((elapsed + interval))
  done

  info 'Waiting for ingress controller resource creation'

  elapsed=0

  while (( elapsed < timeout )); do

    controller=$(
      kubectl -n kube-system get daemonset,deployment \
        -l app.kubernetes.io/component=controller,app.kubernetes.io/instance=rke2-ingress-nginx \
        -o name 2>/dev/null | head -n 1 || true
    )

    if [[ -z "$controller" ]]; then

      controller=$(
        kubectl -n kube-system get daemonset,deployment \
          -o name 2>/dev/null |
          grep -E '/rke2-ingress-nginx-controller$' |
          head -n 1 || true
      )

    fi

    if [[ -n "$controller" ]]; then
      info "Ingress controller detected: $controller"
      break
    fi

    info "Waiting for ingress controller: ${elapsed}/${timeout}s"

    sleep "$interval"
    elapsed=$((elapsed + interval))

  done

  if [[ -z "$controller" ]]; then

    info 'Ingress controller installation diagnostics'

    kubectl -n kube-system get helmchart || true
    kubectl -n kube-system get helmchartconfig || true
    kubectl -n kube-system get jobs || true
    kubectl -n kube-system get pods -o wide || true
    kubectl -n kube-system get events \
      --sort-by=.lastTimestamp | tail -n 30 || true

    fail 'Ingress controller not created within timeout'

  fi

  info "Waiting for rollout: $controller"

  kubectl -n kube-system rollout status \
    "$controller" --timeout=600s

  info 'RKE2 ingress controller is ready'

  kubectl -n kube-system get "$controller"

  info 'RKE2 ingress HelmChartConfig stage completed'
}


case "$MODE" in
  --all)
    resuming || confirm 'This creates/uses an RKE2 server and deploys external components. Proceed?' YES
    run_step_chk install_rke2 chk_rke2 install_rke2
    setup_kube                      # always: exports KUBECONFIG/PATH
    run_step_chk rke2_ingress chk_rke2_ingress configure_rke2_ingress_nginx
    run_step_chk configmaps chk_configmaps configure_configmaps
    install_helm                    # always: ensures helm + repos in this shell
    run_step_chk storage chk_storage configure_storage
    run_step_chk istio chk_istio install_istio
    run_step_chk clone_repo chk_clone_repo clone_repo
    run_step_chk clone_certify chk_clone_certify clone_certify_repo
    info 'Review local Helm values and verify object-store/minio/install.sh and object-store/cred.sh exist.'
    resuming_external || confirm 'Continue with external deployments?' CONTINUE
    external
    if [[ "${RUN_INJI_APPS:-NO}" == YES ]]; then run_step_chk inji_apps chk_inji_apps run_inji_app_addon --all; fi
    run_nginx_stage_if_requested
    ;;
  --cluster) confirm 'Install RKE2 server on THIS VM?' YES; install_rke2; setup_kube; configure_rke2_ingress_nginx; configure_configmaps; install_helm; configure_storage ;;
  --istio) setup_kube; install_helm; install_istio ;;
  --clone) clone_repo; clone_certify_repo ;;
  --db-init) setup_kube; install_helm; init_mosip_db; init_certify_db ;;
  --certify-db) setup_kube; install_helm; init_certify_db ;;
  --resume-external) resume_external ;;
  --resume-all) resume_all ;;
  --inji-clone) run_inji_app_addon --clone ;;
  --inji-db) setup_kube; run_inji_app_addon --db-init ;;
  --inji-deploy) setup_kube; run_inji_app_addon --deploy; run_nginx_stage_if_requested ;;
  --inji-apps) setup_kube; run_inji_app_addon --all; run_nginx_stage_if_requested ;;
  --nginx) setup_kube; inji_nginx_main --install ;;
  --nginx-preflight) setup_kube; inji_nginx_main --preflight ;;
  --nginx-status) inji_nginx_main --status ;;
  --nginx-standard-ports) setup_kube; inji_nginx_standard_ports ;;
  --nginx-sync) setup_kube; inji_nginx_sync ;;
  --istio-mosip) setup_kube; mosip_shared_istio ;;
  --mimoto-gateway) setup_kube; map_mimoto_gateway ;;
  --istio-preflight) setup_kube; inji_istio_review inspect ;;
  --istio-repair) setup_kube; inji_istio_review repair ;;
  --nginx-validate) inji_nginx_validate_live ;;
  --mosip-modules) deploy_six_mosip_modules; run_esignet_addon ;;
  --artifactory-image)
    setup_kube
    [[ -f "$ROOT_DIR/update-artifactory-image.sh" ]] || fail 'Missing update-artifactory-image.sh beside this script'
    bash "$ROOT_DIR/update-artifactory-image.sh"
    ;;
  --esignet-addons)
    setup_kube; install_helm
    [[ -f "$ROOT_DIR/deploy-esignet-mock-addon.sh" ]] || fail 'Missing deploy-esignet-mock-addon.sh beside this script'
    ESIGNET_ADDON_DEPLOY_PATH="$EXTERNAL_HOME" bash "$ROOT_DIR/deploy-esignet-mock-addon.sh" --all
    ;;
  --kubeconfig) configure_kubeconfig; setup_kube ;;
  --configmaps) configure_configmaps ;;
  --storage) setup_kube; install_helm; configure_storage ;;
  --external)
    setup_kube
    if ! kubectl -n default get cm global >/dev/null 2>&1 || ! kubectl -n config-server get cm inji-stack-config >/dev/null 2>&1; then
      configure_configmaps
    fi
    install_helm; configure_storage; clone_repo; external
    ;;
  --status) setup_kube; kubectl get nodes -o wide; kubectl get pods -A; helm list -A ;;
esac
info 'DONE'
