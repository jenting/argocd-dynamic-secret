#!/bin/sh
# argocd-install.sh – install ArgoCD into k3s and expose it via NodePort
#
# Steps:
#   1. Create the 'argocd' namespace
#   2. Apply the upstream ArgoCD install manifest
#   3. Configure argocd-server for plain HTTP and make 'vault' resolvable in its pod
#   4. Wait for ArgoCD to become ready
#   5. Create a NodePort service so the ArgoCD UI is reachable on host port 8080
set -e

ARGOCD_VERSION="${ARGOCD_VERSION:-v3.6.7}"
ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"
ARGOCD_NODEPORT="${ARGOCD_NODEPORT:-30080}"
SETUP_OUTPUT="${SETUP_OUTPUT:-/setup-output}"
MANIFEST_URL="https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

echo ">>> [argocd-install] Installing ArgoCD ${ARGOCD_VERSION} in namespace '${ARGOCD_NAMESPACE}'..."

# ── 1. Namespace ──────────────────────────────────────────────────────────────
kubectl create namespace "${ARGOCD_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

# ── 2. ArgoCD manifests ───────────────────────────────────────────────────────
echo "    Downloading and applying install.yaml (this may take a moment)..."
curl -fsSLo /tmp/argocd-install.yaml "${MANIFEST_URL}"
# Server-side apply: the ApplicationSet CRD is too large for client-side apply
kubectl apply --server-side --force-conflicts \
  -n "${ARGOCD_NAMESPACE}" -f /tmp/argocd-install.yaml

# ── 3. Configure argocd-server ────────────────────────────────────────────────
# Serve plain HTTP (PoC only)
kubectl patch configmap argocd-cmd-params-cm \
  -n "${ARGOCD_NAMESPACE}" \
  --type merge \
  -p '{"data": {"server.insecure": "true"}}'

# Pods use the cluster DNS, which does not know docker compose service names.
# argocd-server must reach Vault to verify ID tokens, so map the name to its IP.
VAULT_HOST=$(echo "${VAULT_ADDR:-http://vault:8200}" | sed -E 's|^https?://([^:/]+).*|\1|')
VAULT_IP=$(getent ahostsv4 "${VAULT_HOST}" | awk 'NR==1 {print $1}')
if [ -z "${VAULT_IP}" ]; then
  echo "    [!] Cannot resolve '${VAULT_HOST}'"
  exit 1
fi
kubectl patch deployment argocd-server \
  -n "${ARGOCD_NAMESPACE}" \
  --type merge \
  -p "{\"spec\": {\"template\": {\"spec\": {\"hostAliases\": [{\"ip\": \"${VAULT_IP}\", \"hostnames\": [\"${VAULT_HOST}\"]}]}}}}"
kubectl rollout restart deployment/argocd-server -n "${ARGOCD_NAMESPACE}"

# ── 4. Wait for ArgoCD ────────────────────────────────────────────────────────
echo "    Waiting for all ArgoCD workloads to be ready..."
for WORKLOAD in $(kubectl get deployment,statefulset -n "${ARGOCD_NAMESPACE}" -o name); do
  kubectl rollout status "${WORKLOAD}" -n "${ARGOCD_NAMESPACE}" --timeout=300s
done

# ── 5. NodePort service ───────────────────────────────────────────────────────
# Expose the ArgoCD server HTTP port (8080) as a NodePort so that
# the host can reach it at http://localhost:8080 (docker-compose port mapping).
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Service
metadata:
  name: argocd-server-nodeport
  namespace: ${ARGOCD_NAMESPACE}
  labels:
    app.kubernetes.io/name: argocd-server-nodeport
spec:
  type: NodePort
  selector:
    app.kubernetes.io/name: argocd-server
  ports:
    - name: http
      port: 80
      targetPort: 8080
      nodePort: ${ARGOCD_NODEPORT}
EOF

# ── 6. Save ArgoCD server address ─────────────────────────────────────────────
# The setup container reaches ArgoCD via the k3s node IP on the NodePort.
# The k3s container is on the 'poc-network'; its service name is 'k3s'.
ARGOCD_SERVER_INTERNAL="http://k3s:${ARGOCD_NODEPORT}"
echo "ARGOCD_SERVER=${ARGOCD_SERVER_INTERNAL}" >> "${SETUP_OUTPUT}/vault-oidc.env"
echo "ARGOCD_NAMESPACE=${ARGOCD_NAMESPACE}" >> "${SETUP_OUTPUT}/vault-oidc.env"

echo ">>> [argocd-install] ArgoCD installed."
echo "    Internal: ${ARGOCD_SERVER_INTERNAL}"
echo "    Host:     http://localhost:8080"
