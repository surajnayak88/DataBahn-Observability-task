#!/usr/bin/env bash
# =============================================================================
# deploy.sh — SigNoz k8s-infra deployment on Locus Devo EKS
#
# Usage:
#   ./deploy.sh [install|upgrade|status|uninstall]
#
# Requirements:
#   - kubectl context: locus-aws-devo
#   - Helm >= 3.12
#   - SigNoz must be running (k8s/signoz/deploy.sh first)
# =============================================================================
set -euo pipefail

RELEASE="k8s-infra"
NAMESPACE="signoz"
CHART="signoz/k8s-infra"
VALUES_FILE="$(dirname "$0")/values.yaml"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
err()  { echo -e "${RED}[✗]${NC} $*" >&2; }
sep()  { echo -e "${CYAN}────────────────────────────────────────────────${NC}"; }

preflight() {
  sep
  log "Preflight checks"
  local ctx
  ctx=$(kubectl config current-context)
  if [[ "$ctx" != *"locus"* ]]; then
    err "Unexpected kube context: $ctx"
    exit 1
  fi
  log "kube context: $ctx"

  if ! helm repo list 2>/dev/null | grep -q "signoz"; then
    warn "signoz Helm repo not found — adding it"
    helm repo add signoz https://charts.signoz.io
  fi
  helm repo update signoz 2>&1 | tail -1
  sep
}

do_install() {
  preflight
  sep
  log "Installing k8s-infra (k8sclusterreceiver + kubeletstatsreceiver + hostmetrics)"
  helm install "$RELEASE" "$CHART" \
    --namespace "$NAMESPACE" \
    --values "$VALUES_FILE" \
    --timeout 5m \
    --wait \
    --atomic
  sep
  log "Done. Cluster metrics flowing to SigNoz within ~60s."
  kubectl get pods -n "$NAMESPACE" -l "app.kubernetes.io/instance=$RELEASE"
}

do_upgrade() {
  preflight
  sep
  log "Upgrading k8s-infra"
  helm upgrade "$RELEASE" "$CHART" \
    --namespace "$NAMESPACE" \
    --values "$VALUES_FILE" \
    --timeout 5m \
    --wait \
    --atomic \
    --cleanup-on-fail
  sep
  log "Upgrade complete"
}

do_status() {
  sep
  log "Helm release"
  helm status "$RELEASE" -n "$NAMESPACE" 2>/dev/null || warn "Not installed"
  sep
  log "Pods"
  kubectl get pods -n "$NAMESPACE" -l "app.kubernetes.io/instance=$RELEASE" -o wide
}

do_uninstall() {
  warn "This will remove k8s-infra collectors. Type 'yes' to confirm:"
  read -r confirm
  [[ "$confirm" == "yes" ]] || { log "Aborted"; exit 0; }
  helm uninstall "$RELEASE" -n "$NAMESPACE" 2>/dev/null || true
  log "Uninstalled"
}

case "${1:-help}" in
  install)   do_install   ;;
  upgrade)   do_upgrade   ;;
  status)    do_status    ;;
  uninstall) do_uninstall ;;
  *)
    echo "Usage: $0 {install|upgrade|status|uninstall}"
    ;;
esac
