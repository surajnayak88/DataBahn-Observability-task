#!/usr/bin/env bash
# =============================================================================
# deploy.sh — Production-grade SigNoz deployment on Locus Devo EKS
#
# Usage:
#   ./deploy.sh [install|upgrade|status|endpoints|uninstall]
#
# Requirements:
#   - kubectl context: locus-devo [DEVO]
#   - Helm >= 3.12
#   - AWS Load Balancer Controller installed on the cluster
# =============================================================================
set -euo pipefail

RELEASE="signoz"
NAMESPACE="signoz"
CHART="signoz/signoz"
VALUES_FILE="$(dirname "$0")/values.yaml"

# Colours
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'

log()  { echo -e "${GREEN}[+]${NC} $*"; }
warn() { echo -e "${YELLOW}[!]${NC} $*"; }
err()  { echo -e "${RED}[✗]${NC} $*" >&2; }
sep()  { echo -e "${CYAN}────────────────────────────────────────────────${NC}"; }

# ── Preflight checks ─────────────────────────────────────────────────────────
preflight() {
  sep
  log "Preflight checks"

  local ctx
  ctx=$(kubectl config current-context)
  if [[ "$ctx" != *"locus-devo"* ]]; then
    err "Wrong kube context: $ctx — expected locus-devo"
    err "Run: kubectx locus-devo"
    exit 1
  fi
  log "kube context: $ctx"

  # Verify Helm signoz repo
  if ! helm repo list 2>/dev/null | grep -q "signoz"; then
    warn "SigNoz Helm repo not found — adding it"
    helm repo add signoz https://charts.signoz.io
  fi
  helm repo update signoz --fail-on-repo-update-fail 2>&1 | tail -1

  # Verify AWS LBC is installed (NLB provisioning depends on it)
  if ! kubectl get deployment -n kube-system aws-load-balancer-controller &>/dev/null; then
    warn "aws-load-balancer-controller not found in kube-system"
    warn "NLB provisioning for OTel Collector may fall back to classic ELB"
    warn "Consider installing: https://kubernetes-sigs.github.io/aws-load-balancer-controller"
  else
    log "AWS Load Balancer Controller: present"
  fi

  # Verify gp3 storage class exists
  if ! kubectl get sc gp3 &>/dev/null; then
    err "StorageClass 'gp3' not found — required for ClickHouse persistence"
    exit 1
  fi
  log "StorageClass gp3: present"

  # Verify APISIX ingress class
  if ! kubectl get ingressclass apisix &>/dev/null; then
    warn "IngressClass 'apisix' not found — SigNoz UI ingress will not bind"
  else
    log "IngressClass apisix: present"
  fi

  sep
}

# ── Namespace ────────────────────────────────────────────────────────────────
ensure_namespace() {
  if kubectl get namespace "$NAMESPACE" &>/dev/null; then
    log "Namespace '$NAMESPACE': exists"
  else
    log "Creating namespace '$NAMESPACE'"
    kubectl create namespace "$NAMESPACE"
    kubectl label namespace "$NAMESPACE" \
      app.kubernetes.io/managed-by=helm \
      environment=devo \
      team=platform
  fi
}

# ── Helm install / upgrade ────────────────────────────────────────────────────
do_install() {
  preflight
  ensure_namespace

  sep
  log "Installing SigNoz (this pulls ~6 images, may take 3-5 min)"
  helm install "$RELEASE" "$CHART" \
    --namespace "$NAMESPACE" \
    --values "$VALUES_FILE" \
    --timeout 20m \
    --wait \
    --atomic
  sep
  log "Install complete"
  show_endpoints
}

do_upgrade() {
  preflight

  sep
  log "Upgrading SigNoz"
  helm upgrade "$RELEASE" "$CHART" \
    --namespace "$NAMESPACE" \
    --values "$VALUES_FILE" \
    --timeout 20m \
    --wait \
    --atomic \
    --cleanup-on-fail
  sep
  log "Upgrade complete"
  show_endpoints
}

# ── Status ───────────────────────────────────────────────────────────────────
do_status() {
  sep
  log "Helm release status"
  helm status "$RELEASE" -n "$NAMESPACE" 2>/dev/null || warn "Release not installed"

  sep
  log "Pod status"
  kubectl get pods -n "$NAMESPACE" -o wide

  sep
  log "PVC status"
  kubectl get pvc -n "$NAMESPACE"

  sep
  log "Services"
  kubectl get svc -n "$NAMESPACE"

  sep
  log "Ingress"
  kubectl get ingress -n "$NAMESPACE" 2>/dev/null || true
}

# ── Endpoints ────────────────────────────────────────────────────────────────
show_endpoints() {
  sep
  log "Waiting for NLB hostname (up to 3 min)..."
  local otel_svc="${RELEASE}-otel-collector"
  local hostname=""
  local attempts=0

  until [[ -n "$hostname" ]] || (( attempts >= 36 )); do
    hostname=$(kubectl get svc "$otel_svc" -n "$NAMESPACE" \
      -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)
    sleep 5
    (( attempts++ ))
  done

  sep
  echo -e "${CYAN}╔══════════════════════════════════════════════════════╗${NC}"
  echo -e "${CYAN}║          SigNoz — Connection Endpoints               ║${NC}"
  echo -e "${CYAN}╠══════════════════════════════════════════════════════╣${NC}"
  if [[ -n "$hostname" ]]; then
    echo -e "${CYAN}║${NC} ${GREEN}TELEMETRY INGESTION (single endpoint for all data):${NC}  ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   OTLP gRPC : ${hostname}:4317           ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   OTLP HTTP : http://${hostname}:4318    ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}                                                      ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC} ${GREEN}QUERY / UI (search & visualise data):${NC}              ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   Browser   : http://signoz.devo.locus.sh            ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC}   (add DNS: signoz.devo.locus.sh → APISIX ELB)       ${CYAN}║${NC}"
  else
    echo -e "${CYAN}║${NC} ${YELLOW}NLB hostname still provisioning — run again shortly${NC}  ${CYAN}║${NC}"
    echo -e "${CYAN}║${NC} kubectl get svc -n signoz                             ${CYAN}║${NC}"
  fi
  echo -e "${CYAN}╚══════════════════════════════════════════════════════╝${NC}"
  sep

  log "Quick connectivity test (run from a pod inside the cluster):"
  echo "  grpcurl -plaintext \${NLB_HOST}:4317 opentelemetry.proto.collector.trace.v1.TraceService/Export"
  echo "  curl http://\${NLB_HOST}:4318/v1/traces"
}

# ── DNS helper ───────────────────────────────────────────────────────────────
do_dns() {
  sep
  log "APISIX LoadBalancer (for signoz.devo.locus.sh DNS CNAME):"
  kubectl get svc -n ingress-apisix apisix-gateway \
    -o jsonpath='CNAME target: {.status.loadBalancer.ingress[0].hostname}{"\n"}'

  log "OTel Collector NLB (for telemetry senders):"
  kubectl get svc -n "$NAMESPACE" "${RELEASE}-otel-collector" \
    -o jsonpath='NLB hostname: {.status.loadBalancer.ingress[0].hostname}{"\n"}' 2>/dev/null \
    || warn "OTel Collector service not found yet"
}

# ── Scale test ───────────────────────────────────────────────────────────────
do_scale_test() {
  sep
  log "Running a quick load test with otel-tester (traces)"
  warn "Requires: docker, and NLB hostname to be set"

  local otel_svc="${RELEASE}-otel-collector"
  local hostname
  hostname=$(kubectl get svc "$otel_svc" -n "$NAMESPACE" \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)

  if [[ -z "$hostname" ]]; then
    err "OTel Collector NLB not ready yet"; exit 1
  fi

  log "Sending 10,000 trace spans to $hostname:4317..."
  # Uses the official otel-load-generator; adjust --rate and --duration as needed
  kubectl run otel-loadtest \
    --image=ghcr.io/open-telemetry/opentelemetry-collector-contrib/telemetrygen:latest \
    --restart=Never \
    --rm -it \
    -n "$NAMESPACE" \
    -- traces \
    --otlp-endpoint "${hostname}:4317" \
    --otlp-insecure \
    --rate 500 \
    --duration 20s \
    --workers 5 \
    --telemetry-attributes "test=scale-check" \
    2>&1 | tail -5

  log "Check traces at http://signoz.devo.locus.sh → Traces tab"
}

# ── Uninstall ────────────────────────────────────────────────────────────────
do_uninstall() {
  warn "This will delete ALL SigNoz data. Type 'yes' to confirm:"
  read -r confirm
  [[ "$confirm" == "yes" ]] || { log "Aborted"; exit 0; }

  helm uninstall "$RELEASE" -n "$NAMESPACE" 2>/dev/null || true
  kubectl delete namespace "$NAMESPACE" --ignore-not-found
  log "Uninstalled"
}

# ── Entrypoint ───────────────────────────────────────────────────────────────
case "${1:-help}" in
  install)   do_install   ;;
  upgrade)   do_upgrade   ;;
  status)    do_status    ;;
  endpoints) show_endpoints ;;
  dns)       do_dns       ;;
  scale-test) do_scale_test ;;
  uninstall) do_uninstall ;;
  *)
    echo "Usage: $0 {install|upgrade|status|endpoints|dns|scale-test|uninstall}"
    echo ""
    echo "  install     — Fresh install with preflight checks"
    echo "  upgrade     — Rolling upgrade (atomic, rollback on failure)"
    echo "  status      — Show pods, PVCs, services, ingress"
    echo "  endpoints   — Show OTel and UI access endpoints"
    echo "  dns         — Show hostnames to put in DNS"
    echo "  scale-test  — Send 10k spans to validate scale"
    echo "  uninstall   — Remove everything (destructive)"
    ;;
esac
