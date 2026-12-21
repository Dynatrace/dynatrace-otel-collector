#!/usr/bin/env bash
# Copyright Dynatrace LLC
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

NAMESPACE="${NAMESPACE:-otel-ta}"
HOST="${HOST:-localhost}"
CONTAINER_REGISTRY="${CONTAINER_REGISTRY:-}"
CONFIG_DIR="${CONFIG_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../../.." && pwd)/config_examples/prometheus-large-scale}"
HELM_OVERRIDE_DIR="${HELM_OVERRIDE_DIR:-}"
CLUSTER_NAME="${CLUSTER_NAME:-prometheus-large-scale-test}"
CERT_MANAGER_NAMESPACE="cert-manager"
CERT_MANAGER_VERSION="v1.21.3"

COLLECTOR_IMAGE="${CONTAINER_REGISTRY}dynatrace-otel-collector"
COLLECTOR_TAG="e2e-test"

echo "=== Setting up prometheus-large-scale test ==="
echo "  Namespace:       ${NAMESPACE}"
echo "  Host:            ${HOST}"
echo "  Config dir:      ${CONFIG_DIR}"
echo "  Cluster name:    ${CLUSTER_NAME}"
echo "  Collector image: ${COLLECTOR_IMAGE}:${COLLECTOR_TAG}"

# Private scratch dir for rendered override files. 0700 via mktemp -d,
# removed on exit including on error.
TMPDIR="$(mktemp -d)"
chmod 700 "${TMPDIR}"
trap 'rm -rf "${TMPDIR}"' EXIT

# Render the {{ .HostEndpoint }} placeholder into override files
if [[ -n "${HELM_OVERRIDE_DIR}" ]]; then
    for tpl in tier1-scraper-override tier2-gateway-override allocator-override; do
        if [[ -f "${HELM_OVERRIDE_DIR}/${tpl}.yaml" ]]; then
            sed -e "s|{{ .HostEndpoint }}|${HOST}|g" \
                "${HELM_OVERRIDE_DIR}/${tpl}.yaml" > "${TMPDIR}/${tpl}.yaml"
        fi
    done
fi

# --- namespaces -----------------------------------------------------------
kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
# cert-manager must exist before its monitors are applied.
kubectl create namespace "${CERT_MANAGER_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

# --- Prometheus Operator CRDs (needed for ScrapeConfig / TA) ---------------
echo "Installing Prometheus Operator CRDs..."
CRD_BASE="https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/v0.82.2/example/prometheus-operator-crd"
kubectl apply --server-side -f "${CRD_BASE}/monitoring.coreos.com_scrapeconfigs.yaml"
kubectl apply --server-side -f "${CRD_BASE}/monitoring.coreos.com_servicemonitors.yaml"
kubectl apply --server-side -f "${CRD_BASE}/monitoring.coreos.com_podmonitors.yaml"
kubectl apply --server-side -f "${CRD_BASE}/monitoring.coreos.com_probes.yaml"

# --- secrets ---------------------------------------------------------------
# Each component exports self-telemetry directly via OTLP. One secret covers
# both the scraped-data exporter (otlp_http → normal sink) and the
# self-telemetry readers (redirected per component via the helm overrides).
kubectl create secret generic dynatrace-otelcol-credentials \
    --namespace "${NAMESPACE}" \
    --from-literal=DT_ENDPOINT="http://${HOST}:4318" \
    --from-literal=DT_PLATFORM_TOKEN="" \
    --dry-run=client -o yaml | kubectl apply -f -

# --- RBAC ------------------------------------------------------------------
sed "s|\${NAMESPACE}|${NAMESPACE}|g" "${CONFIG_DIR}/rbac.yaml" | kubectl apply -f -

# --- ScrapeConfig ----------------------------------------------------------
sed "s|\${NAMESPACE}|${NAMESPACE}|g" "${CONFIG_DIR}/scrapeconfig.yaml" | kubectl apply -f -

# --- Technology PodMonitors/ServiceMonitors --------------------------------
# The monitor examples are templates. Fill their placeholders with the values
# for this cluster; ${NAMESPACE} there is the workload's namespace, where the
# monitor is created. Delete each monitor in teardown.sh.
MONITOR_DIR="${CONFIG_DIR}/monitor-examples"

# CoreDNS is preinstalled in kind.
MONITOR_NAME=coredns-monitor NAMESPACE=kube-system POD_SELECTOR_KEY=k8s-app POD_SELECTOR_VALUE=kube-dns \
ENDPOINT_PORT_NAME=metrics ENDPOINT_PATH=/metrics ENDPOINT_SCHEME=http \
    envsubst '${MONITOR_NAME} ${NAMESPACE} ${POD_SELECTOR_KEY} ${POD_SELECTOR_VALUE} ${ENDPOINT_PORT_NAME} ${ENDPOINT_PATH} ${ENDPOINT_SCHEME}' \
    < "${MONITOR_DIR}/podmonitor-coredns.yaml" | kubectl apply -f -

# kube-proxy is preinstalled in kind. The kind cluster config (.github/actions/create-cluster/multi-node.yaml)
# sets metricsBindAddress to 0.0.0.0:10249, so its metrics are reachable on the pod IP.
MONITOR_NAME=kube-proxy-monitor NAMESPACE=kube-system POD_SELECTOR_KEY=k8s-app POD_SELECTOR_VALUE=kube-proxy \
    envsubst '${MONITOR_NAME} ${NAMESPACE} ${POD_SELECTOR_KEY} ${POD_SELECTOR_VALUE}' \
    < "${MONITOR_DIR}/podmonitor-kube-proxy.yaml" | kubectl apply -f -

# cert-manager is installed below (see "cert-manager"). Its template holds one
# PodMonitor per workload; the metrics port is named http-metrics on all three
# when the chart is installed with prometheus.enabled=true.
CONTROLLER_MONITOR_NAME=cert-manager-monitor \
CONTROLLER_POD_SELECTOR_KEY=app.kubernetes.io/name CONTROLLER_POD_SELECTOR_VALUE=cert-manager \
CONTROLLER_ENDPOINT_PORT_NAME=http-metrics CONTROLLER_ENDPOINT_PATH=/metrics CONTROLLER_ENDPOINT_SCHEME=http \
WEBHOOK_MONITOR_NAME=cert-manager-webhook-monitor \
WEBHOOK_POD_SELECTOR_KEY=app.kubernetes.io/name WEBHOOK_POD_SELECTOR_VALUE=webhook \
WEBHOOK_ENDPOINT_PORT_NAME=http-metrics WEBHOOK_ENDPOINT_PATH=/metrics WEBHOOK_ENDPOINT_SCHEME=http \
CAINJECTOR_MONITOR_NAME=cert-manager-cainjector-monitor \
CAINJECTOR_POD_SELECTOR_KEY=app.kubernetes.io/name CAINJECTOR_POD_SELECTOR_VALUE=cainjector \
CAINJECTOR_ENDPOINT_PORT_NAME=http-metrics CAINJECTOR_ENDPOINT_PATH=/metrics CAINJECTOR_ENDPOINT_SCHEME=http \
NAMESPACE="${CERT_MANAGER_NAMESPACE}" \
    envsubst '${NAMESPACE} ${CONTROLLER_MONITOR_NAME} ${CONTROLLER_POD_SELECTOR_KEY} ${CONTROLLER_POD_SELECTOR_VALUE} ${CONTROLLER_ENDPOINT_PORT_NAME} ${CONTROLLER_ENDPOINT_PATH} ${CONTROLLER_ENDPOINT_SCHEME} ${WEBHOOK_MONITOR_NAME} ${WEBHOOK_POD_SELECTOR_KEY} ${WEBHOOK_POD_SELECTOR_VALUE} ${WEBHOOK_ENDPOINT_PORT_NAME} ${WEBHOOK_ENDPOINT_PATH} ${WEBHOOK_ENDPOINT_SCHEME} ${CAINJECTOR_MONITOR_NAME} ${CAINJECTOR_POD_SELECTOR_KEY} ${CAINJECTOR_POD_SELECTOR_VALUE} ${CAINJECTOR_ENDPOINT_PORT_NAME} ${CAINJECTOR_ENDPOINT_PATH} ${CAINJECTOR_ENDPOINT_SCHEME}' \
    < "${MONITOR_DIR}/podmonitor-cert-manager.yaml" | kubectl apply -f -

# --- Helm repos ------------------------------------------------------------
helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts
helm repo add jetstack https://charts.jetstack.io
helm repo update

# --- cert-manager ----------------------------------------------------------
# Workload for the cert-manager monitors above. crds.keep=false lets teardown.sh
# remove the CRDs with the release.
echo "Installing cert-manager..."
helm upgrade --install cert-manager jetstack/cert-manager \
    --namespace "${CERT_MANAGER_NAMESPACE}" \
    --version "${CERT_MANAGER_VERSION}" \
    --set "crds.enabled=true" \
    --set "crds.keep=false" \
    --set "prometheus.enabled=true" \
    --wait --timeout 180s

# --- Target Allocator ------------------------------------------------------
echo "Installing Target Allocator..."
ALLOCATOR_HELM_ARGS=()
if [[ -f "${TMPDIR}/allocator-override.yaml" ]]; then
    ALLOCATOR_HELM_ARGS+=(-f "${TMPDIR}/allocator-override.yaml")
fi
helm upgrade --install dtp-allocator open-telemetry/opentelemetry-target-allocator \
    --namespace "${NAMESPACE}" \
    -f "${CONFIG_DIR}/allocator.values.yaml" \
    "${ALLOCATOR_HELM_ARGS[@]+"${ALLOCATOR_HELM_ARGS[@]}"}" \
    --set "global.clusterName=${CLUSTER_NAME}" \
    --set "targetAllocator.config.collector_namespace=${NAMESPACE}" \
    --set "replicaCount=1" \
    --wait --timeout 180s

# --- Tier 2 Gateway (install before scraper so LB target exists) -----------
echo "Installing Tier 2 Gateway..."
GATEWAY_HELM_ARGS=()
if [[ -f "${TMPDIR}/tier2-gateway-override.yaml" ]]; then
    GATEWAY_HELM_ARGS+=(-f "${TMPDIR}/tier2-gateway-override.yaml")
fi
helm upgrade --install dtp-gateway open-telemetry/opentelemetry-collector \
    --namespace "${NAMESPACE}" \
    -f "${CONFIG_DIR}/tier2-gateway.values.yaml" \
    "${GATEWAY_HELM_ARGS[@]+"${GATEWAY_HELM_ARGS[@]}"}" \
    --set "global.clusterName=${CLUSTER_NAME}" \
    --set "image.repository=${COLLECTOR_IMAGE}" \
    --set "image.tag=${COLLECTOR_TAG}" \
    --set "autoscaling.enabled=false" \
    --set "replicaCount=1" \
    --wait --timeout 180s

# --- Tier 1 Scraper --------------------------------------------------------
echo "Installing Tier 1 Scraper..."
SCRAPER_HELM_ARGS=()
if [[ -f "${TMPDIR}/tier1-scraper-override.yaml" ]]; then
    SCRAPER_HELM_ARGS+=(-f "${TMPDIR}/tier1-scraper-override.yaml")
fi
helm upgrade --install dtp-scraper open-telemetry/opentelemetry-collector \
    --namespace "${NAMESPACE}" \
    -f "${CONFIG_DIR}/tier1-scraper.values.yaml" \
    "${SCRAPER_HELM_ARGS[@]+"${SCRAPER_HELM_ARGS[@]}"}" \
    --set "global.clusterName=${CLUSTER_NAME}" \
    --set "image.repository=${COLLECTOR_IMAGE}" \
    --set "image.tag=${COLLECTOR_TAG}" \
    --set "autoscaling.enabled=false" \
    --set "replicaCount=1" \
    --wait --timeout 180s

# --- avalanche (load generator) — deploy last so system is ready -----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
echo "Deploying avalanche..."
kubectl apply -f "${SCRIPT_DIR}/../avalanche.yaml"
kubectl rollout status deployment/avalanche -n avalanche --timeout=120s

# --- Prime event-driven metrics to prevent flaky test assertions -----------
# Several self-monitoring metrics are delta monotonic counters that the OTEL SDK
# only emits when their value is non-zero in the collection window.  After the
# initial startup burst they stay at 0 and disappear from exports, causing the
# pmetricassert validation to fail intermittently.
#
# Fix: trigger the underlying events so the counters increment at least once
# while the test's 3-minute assertion retry window is open.
#
# 1. otelcol.k8s.watcher.namespace.added (gateway k8sattributesprocessor):
#    Create a temporary namespace — the k8s informer fires an Add event, which
#    increments the counter.
echo "Priming event-driven metrics: creating trigger namespace..."
kubectl create namespace "${NAMESPACE}-event-trigger" --dry-run=client -o yaml | kubectl apply -f -

# 2. otelcol_loadbalancer_num_resolutions + otelcol_loadbalancer_num_backend_updates
#    (scraper load_balancing exporter, k8s resolver):
#    Rolling-restart the gateway StatefulSet.  As pods cycle, the k8s endpoint
#    watch fires, the resolver re-resolves the backend list, and both counters
#    increment. "--wait=false" returns immediately; the pods finish in the
#    background while the Go test's assertion window is running.
echo "Priming event-driven metrics: restarting gateway to trigger LB re-resolution..."
kubectl rollout restart statefulset/dtp-gateway -n "${NAMESPACE}"

echo "=== Setup complete ==="
