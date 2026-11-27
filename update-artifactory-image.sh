#!/usr/bin/env bash
# Safely update the existing Artifactory deployment image without touching other modules.
set -Eeuo pipefail
NS="${ARTIFACTORY_NAMESPACE:-artifactory}"
IMAGE="${ARTIFACTORY_IMAGE:-docker.io/dharanidharan0411/artifactory-server:v1.4.1-ES-demo}"
TIMEOUT="${ARTIFACTORY_ROLLOUT_TIMEOUT:-600s}"
command -v kubectl >/dev/null || { echo 'kubectl is required' >&2; exit 1; }
kubectl get namespace "$NS" >/dev/null
# Require a unique Deployment, or specify ARTIFACTORY_DEPLOYMENT.
if [[ -n "${ARTIFACTORY_DEPLOYMENT:-}" ]]; then
  DEPLOY="$ARTIFACTORY_DEPLOYMENT"
else
  mapfile -t matches < <(kubectl -n "$NS" get deploy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | grep -E '^artifactory($|-)' || true)
  if (( ${#matches[@]} != 1 )); then
    echo "Cannot uniquely identify Artifactory Deployment; found ${#matches[@]}. Set ARTIFACTORY_DEPLOYMENT." >&2
    kubectl -n "$NS" get deployments
    exit 1
  fi
  DEPLOY="${matches[0]}"
fi
kubectl -n "$NS" get deployment "$DEPLOY" >/dev/null
mapfile -t containers < <(kubectl -n "$NS" get deployment "$DEPLOY" -o jsonpath='{range .spec.template.spec.containers[*]}{.name}{"\n"}{end}')
if [[ -n "${ARTIFACTORY_CONTAINER:-}" ]]; then
  CONTAINER="$ARTIFACTORY_CONTAINER"
elif (( ${#containers[@]} == 1 )); then
  CONTAINER="${containers[0]}"
else
  echo "Deployment has multiple containers; set ARTIFACTORY_CONTAINER to the correct name." >&2
  printf 'Containers: %s\n' "${containers[*]}" >&2
  exit 1
fi
if [[ " ${containers[*]} " != *" $CONTAINER "* ]]; then
  echo "Container $CONTAINER not found in deployment $DEPLOY" >&2; exit 1
fi
CURRENT="$(kubectl -n "$NS" get deployment "$DEPLOY" -o "jsonpath={.spec.template.spec.containers[?(@.name=='$CONTAINER')].image}")"
echo "Namespace: $NS; Deployment: $DEPLOY; Container: $CONTAINER"
echo "Current image: $CURRENT"
echo "Target image:  $IMAGE"
if [[ "$CURRENT" == "$IMAGE" ]]; then
  echo 'Image already configured; checking rollout status.'
else
  kubectl -n "$NS" set image "deployment/$DEPLOY" "$CONTAINER=$IMAGE"
fi
kubectl -n "$NS" rollout status "deployment/$DEPLOY" --timeout="$TIMEOUT"
kubectl -n "$NS" get deployment "$DEPLOY" -o custom-columns=NAME:.metadata.name,READY:.status.readyReplicas,IMAGE:.spec.template.spec.containers[*].image
kubectl -n "$NS" get pods -o wide
cat <<'NOTICE'
Note: a later Helm upgrade can revert this manual image change.
Check Helm chart image values before making this change permanent in the Helm release.
NOTICE
