#!/usr/bin/env bash
# =============================================================================
# deploy.sh — OTel Demo deployment on Locus Devo EKS
#
# Usage:
#   ./deploy.sh [install|upgrade|status|uninstall]
#
# Requirements:
#   - kubectl context: locus-devo
#   - Helm >= 3.12
#   - SigNoz NLB must be provisioned (run k8s/signoz/deploy.sh first)
# =============================================================================
set -euo pipefail

RELEASE="otel-demo"
NAMESPACE="otel-demo"
CHART="open-telemetry/opentelemetry-demo"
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
  if [[ "$ctx" != *"locus-devo"* ]]; then
    err "Wrong kube context: $ctx — expected locus-devo"
    exit 1
  fi
  log "kube context: $ctx"

  if ! helm repo list 2>/dev/null | grep -q "open-telemetry"; then
    warn "open-telemetry Helm repo not found — adding it"
    helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts
  fi
  helm repo update open-telemetry 2>&1 | tail -1
  sep
}

do_install() {
  preflight
  kubectl get namespace "$NAMESPACE" &>/dev/null || kubectl create namespace "$NAMESPACE"

  sep
  log "Installing OTel Demo (22 microservices — may take 5-8 min)"
  helm install "$RELEASE" "$CHART" \
    --namespace "$NAMESPACE" \
    --values "$VALUES_FILE" \
    --timeout 10m \
    --wait \
    --atomic
  sep
  log "All services running. Load generator is producing telemetry to SigNoz."
  kubectl get pods -n "$NAMESPACE"
}

do_upgrade() {
  preflight
  sep
  log "Upgrading OTel Demo"
  helm upgrade "$RELEASE" "$CHART" \
    --namespace "$NAMESPACE" \
    --values "$VALUES_FILE" \
    --timeout 10m \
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
  kubectl get pods -n "$NAMESPACE" -o wide
}

do_uninstall() {
  warn "This will remove the OTel Demo. Type 'yes' to confirm:"
  read -r confirm
  [[ "$confirm" == "yes" ]] || { log "Aborted"; exit 0; }
  helm uninstall "$RELEASE" -n "$NAMESPACE" 2>/dev/null || true
  kubectl delete namespace "$NAMESPACE" --ignore-not-found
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
