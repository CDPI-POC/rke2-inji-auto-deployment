#!/usr/bin/env bash
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-/etc/rancher/rke2/rke2.yaml}"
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

mosip_shared_istio

