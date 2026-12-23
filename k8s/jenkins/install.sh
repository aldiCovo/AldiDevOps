#!/usr/bin/env bash
# Installs Jenkins on AldiServer: the steps of README.md "Install", 1 to 5, in one go.
# Run from the repo root:  bash k8s/jenkins/install.sh
#
# Safe to run again: Secrets that already exist are kept, and helm upgrades in place.
# Tokens are asked for without echo, so they never show on screen or reach the shell history.
set -euo pipefail

cd "$(dirname "$0")/../.."
CHART_VERSION=5.15.21

step() { printf '\n== %s\n' "$1"; }
have_secret() { kubectl get secret "$1" -n "$2" >/dev/null 2>&1; }

step "Checking tools and what Jenkins needs from other namespaces"
command -v kubectl >/dev/null || { echo "kubectl not found" >&2; exit 1; }
command -v helm >/dev/null || { echo "helm not found" >&2; exit 1; }
for need in chat-gemini/chat assistant-internal-token/assistant; do
  name=${need%/*} namespace=${need#*/}
  if ! have_secret "$name" "$namespace"; then
    echo "Secret $name in namespace $namespace is missing: do apps/ecommerce/README.md 'Add assistant-service' first." >&2
    exit 1
  fi
done
echo "ok"

step "1. Folders for Jenkins' data (sudo)"
sudo mkdir -p /var/lib/aldi/jenkins /var/lib/aldi/jenkins-maven
sudo chown 1000:1000 /var/lib/aldi/jenkins
ls -ld /var/lib/aldi/jenkins /var/lib/aldi/jenkins-maven

step "2. Namespace, storage and RBAC"
kubectl apply -f k8s/jenkins/namespace.yaml -f k8s/jenkins/storage.yaml -f k8s/jenkins/rbac.yaml

step "3 and 4. Secrets"
if have_secret jenkins-github jenkins; then
  echo "jenkins-github exists, kept"
else
  read -rs -p "Fine-grained GitHub token (AldiDevOps, Contents read and write): " GH_TOKEN; echo
  [ -n "$GH_TOKEN" ] || { echo "empty token" >&2; exit 1; }
  kubectl create secret generic jenkins-github -n jenkins --from-literal=token="$GH_TOKEN"
  unset GH_TOKEN
fi

if have_secret jenkins-ghcr jenkins; then
  echo "jenkins-ghcr exists, kept"
else
  read -rs -p "Classic GitHub token (write:packages): " GHCR_TOKEN; echo
  [ -n "$GHCR_TOKEN" ] || { echo "empty token" >&2; exit 1; }
  kubectl create secret docker-registry jenkins-ghcr -n jenkins \
    --docker-server=ghcr.io --docker-username=aldiCovo --docker-password="$GHCR_TOKEN"
  unset GHCR_TOKEN
fi

# The eval uses the bot's Gemini key, and the smoke test assistant-service's token.
if have_secret jenkins-gemini jenkins; then
  echo "jenkins-gemini exists, kept"
else
  GEMINI_KEY=$(kubectl get secret chat-gemini -n chat -o jsonpath='{.data.api-key}' | base64 -d)
  kubectl create secret generic jenkins-gemini -n jenkins --from-literal=api-key="$GEMINI_KEY"
  unset GEMINI_KEY
fi

if have_secret jenkins-assistant-token jenkins; then
  echo "jenkins-assistant-token exists, kept"
else
  TOKEN=$(kubectl get secret assistant-internal-token -n assistant -o jsonpath='{.data.token}' | base64 -d)
  kubectl create secret generic jenkins-assistant-token -n jenkins --from-literal=token="$TOKEN"
  unset TOKEN
fi

if have_secret jenkins-admin jenkins; then
  echo "jenkins-admin exists, kept"
else
  kubectl create secret generic jenkins-admin -n jenkins \
    --from-literal=jenkins-admin-user=admin --from-literal=jenkins-admin-password="$(openssl rand -base64 24)"
fi

step "5. Jenkins (Helm chart $CHART_VERSION)"
helm repo add jenkins https://charts.jenkins.io >/dev/null 2>&1 || true
helm repo update jenkins
helm upgrade --install jenkins jenkins/jenkins --namespace jenkins --version "$CHART_VERSION" -f k8s/jenkins/values.yaml
echo "Waiting for Jenkins to start (it downloads its plugins first, a few minutes)..."
kubectl rollout status statefulset/jenkins -n jenkins --timeout=15m

step "Done"
kubectl get pods -n jenkins
cat <<'EOF'

Next (README.md step 6): in Cloudflare, add the Public Hostname jenkins.aldiab.ai.id
(HTTP, traefik.traefik.svc.cluster.local:80) and an Access application in front of it.
Jenkins' admin password:
  kubectl get secret jenkins-admin -n jenkins -o jsonpath='{.data.jenkins-admin-password}' | base64 -d; echo
EOF
