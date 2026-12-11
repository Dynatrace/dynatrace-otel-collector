#!/usr/bin/env bash
# Copyright Dynatrace LLC
# SPDX-License-Identifier: Apache-2.0

set -euo pipefail

NAMESPACE="${NAMESPACE:-otel-ta}"
HOST="${HOST:-localhost}"
CONTAINER_REGISTRY="${CONTAINER_REGISTRY:-}"
CONFIG_DIR="${CONFIG_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../../.." && pwd)/config_examples/prometheus-large-scale}"
HELM_OVERRIDE_DIR="${HELM_OVERRIDE_DIR:-}"
CLUSTER_NAME="${CLUSTER_NAME:-tiered-otelcol-ta-test}"
SELFMON_SCRAPER_HTTP_PORT="${SELFMON_SCRAPER_HTTP_PORT:-4328}"
SELFMON_GATEWAY_HTTP_PORT="${SELFMON_GATEWAY_HTTP_PORT:-4330}"
SELFMON_ALLOCATOR_HTTP_PORT="${SELFMON_ALLOCATOR_HTTP_PORT:-4332}"

COLLECTOR_IMAGE="${CONTAINER_REGISTRY}dynatrace-otel-collector"
COLLECTOR_TAG="e2e-test"

echo "=== Setting up prometheus-large-scale test ==="
echo "  Namespace:       ${NAMESPACE}"
echo "  Host:            ${HOST}"
echo "  Config dir:      ${CONFIG_DIR}"
echo "  Collector image: ${COLLECTOR_IMAGE}:${COLLECTOR_TAG}"

# --- namespaces -----------------------------------------------------------
kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

# --- Prometheus Operator CRDs (needed for ScrapeConfig / TA) ---------------
# >= v0.88 for the native histogram fields of the monitor templates; older
# CRDs prune them.
echo "Installing Prometheus Operator CRDs..."
CRD_BASE="https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/v0.94.2/example/prometheus-operator-crd"
kubectl apply --server-side -f "${CRD_BASE}/monitoring.coreos.com_scrapeconfigs.yaml"
kubectl apply --server-side -f "${CRD_BASE}/monitoring.coreos.com_servicemonitors.yaml"
kubectl apply --server-side -f "${CRD_BASE}/monitoring.coreos.com_podmonitors.yaml"
kubectl apply --server-side -f "${CRD_BASE}/monitoring.coreos.com_probes.yaml"

# --- secrets ---------------------------------------------------------------
# Secret for tier1-scraper, tier2-gateway, allocator  → sink 1 (default OTLP ports)
kubectl create secret generic dynatrace-otelcol-credentials \
    --namespace "${NAMESPACE}" \
    --from-literal=DT_ENDPOINT="http://${HOST}:4318" \
    --from-literal=DT_PLATFORM_TOKEN="" \
    --dry-run=client -o yaml | kubectl apply -f -

# Secret for selfmon-scraper with 3 separate endpoints (one per source)
# DT_ENDPOINT is kept for the base otlphttp/dynatrace exporter (unused but validated)
kubectl create secret generic selfmon-credentials \
    --namespace "${NAMESPACE}" \
    --from-literal=DT_ENDPOINT="http://${HOST}:${SELFMON_SCRAPER_HTTP_PORT}" \
    --from-literal=DT_ENDPOINT_SCRAPER="http://${HOST}:${SELFMON_SCRAPER_HTTP_PORT}" \
    --from-literal=DT_ENDPOINT_GATEWAY="http://${HOST}:${SELFMON_GATEWAY_HTTP_PORT}" \
    --from-literal=DT_ENDPOINT_ALLOCATOR="http://${HOST}:${SELFMON_ALLOCATOR_HTTP_PORT}" \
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

# --- Helm repos ------------------------------------------------------------
helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts
helm repo update

# --- Target Allocator ------------------------------------------------------
echo "Installing Target Allocator..."
helm upgrade --install otel-allocator open-telemetry/opentelemetry-target-allocator \
    --namespace "${NAMESPACE}" \
    -f "${CONFIG_DIR}/allocator.values.yaml" \
    --set "targetAllocator.config.collector_namespace=${NAMESPACE}" \
    --set "replicaCount=1" \
    --wait --timeout 180s

# --- Tier 2 Gateway (install before scraper so LB target exists) -----------
echo "Installing Tier 2 Gateway..."
GATEWAY_HELM_ARGS=()
if [[ -n "${HELM_OVERRIDE_DIR}" && -f "${HELM_OVERRIDE_DIR}/tier2-gateway-override.yaml" ]]; then
    GATEWAY_HELM_ARGS+=(-f "${HELM_OVERRIDE_DIR}/tier2-gateway-override.yaml")
fi
helm upgrade --install otel-gateway open-telemetry/opentelemetry-collector \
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
if [[ -n "${HELM_OVERRIDE_DIR}" && -f "${HELM_OVERRIDE_DIR}/tier1-scraper-override.yaml" ]]; then
    SCRAPER_HELM_ARGS+=(-f "${HELM_OVERRIDE_DIR}/tier1-scraper-override.yaml")
fi
helm upgrade --install otel-scraper open-telemetry/opentelemetry-collector \
    --namespace "${NAMESPACE}" \
    -f "${CONFIG_DIR}/tier1-scraper.values.yaml" \
    "${SCRAPER_HELM_ARGS[@]+"${SCRAPER_HELM_ARGS[@]}"}" \
    --set "global.clusterName=${CLUSTER_NAME}" \
    --set "image.repository=${COLLECTOR_IMAGE}" \
    --set "image.tag=${COLLECTOR_TAG}" \
    --set "autoscaling.enabled=false" \
    --set "replicaCount=1" \
    --wait --timeout 180s

# --- Selfmon Scraper (override secret → selfmon sink) ----------------------
echo "Installing Selfmon Scraper..."
SELFMON_VALUES="${CONFIG_DIR}/selfmon-scraper.yaml"
if [[ -n "${HELM_OVERRIDE_DIR}" && -f "${HELM_OVERRIDE_DIR}/selfmon-scraper-override.yaml" ]]; then
    SELFMON_VALUES="${HELM_OVERRIDE_DIR}/selfmon-scraper-override.yaml"
fi
helm upgrade --install otel-selfmon open-telemetry/opentelemetry-collector \
    --namespace "${NAMESPACE}" \
    -f "${CONFIG_DIR}/selfmon-scraper.yaml" \
    -f "${SELFMON_VALUES}" \
    --set "global.clusterName=${CLUSTER_NAME}" \
    --set "image.repository=${COLLECTOR_IMAGE}" \
    --set "image.tag=${COLLECTOR_TAG}" \
    --set "extraEnvsFrom[0].secretRef.name=selfmon-credentials" \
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
# 1. otelcol_otelsvc_k8s_namespace_added (gateway k8sattributesprocessor):
#    Create a temporary namespace — the k8s informer fires an Add event, which
#    increments the counter.
echo "Priming event-driven metrics: creating trigger namespace..."
kubectl create namespace otel-ta-event-trigger --dry-run=client -o yaml | kubectl apply -f -

# 2. otelcol_loadbalancer_num_resolutions + otelcol_loadbalancer_num_backend_updates
#    (scraper load_balancing exporter, k8s resolver):
#    Rolling-restart the gateway StatefulSet.  As pods cycle, the k8s endpoint
#    watch fires, the resolver re-resolves the backend list, and both counters
#    increment. "--wait=false" returns immediately; the pods finish in the
#    background while the Go test's assertion window is running.
echo "Priming event-driven metrics: restarting gateway to trigger LB re-resolution..."
kubectl rollout restart statefulset/tiered-gateway -n "${NAMESPACE}"

echo "=== Setup complete ==="
