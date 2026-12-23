#!/usr/bin/env bash
# Copyright Dynatrace LLC
# SPDX-License-Identifier: Apache-2.0

# Installs the technologies scraped by the test and creates their monitors from
# the templates in monitor-examples. Called by setup.sh after the Prometheus
# Operator CRDs are installed; teardown-technologies.sh removes everything again.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${CONFIG_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../../../.." && pwd)/config_examples/prometheus-large-scale}"
CERT_MANAGER_NAMESPACE="cert-manager"
# renovate: datasource=github-releases depName=cert-manager/cert-manager
CERT_MANAGER_VERSION="v1.21.3"
INGRESS_NGINX_NAMESPACE="ingress-nginx"
INGRESS_NGINX_CHART_VERSION="4.15.1"

# The monitor examples are templates. Fill their placeholders with the values
# for this cluster; ${NAMESPACE} there is the workload's namespace, where the
# monitor is created. Delete each monitor in teardown-technologies.sh.
MONITOR_DIR="${CONFIG_DIR}/monitor-examples"

# --- CoreDNS ---------------------------------------------------------------
# CoreDNS is preinstalled in kind.
MONITOR_NAME=coredns-monitor NAMESPACE=kube-system POD_SELECTOR_KEY=k8s-app POD_SELECTOR_VALUE=kube-dns \
ENDPOINT_PORT_NAME=metrics ENDPOINT_PATH=/metrics ENDPOINT_SCHEME=http \
    envsubst '${MONITOR_NAME} ${NAMESPACE} ${POD_SELECTOR_KEY} ${POD_SELECTOR_VALUE} ${ENDPOINT_PORT_NAME} ${ENDPOINT_PATH} ${ENDPOINT_SCHEME}' \
    < "${MONITOR_DIR}/podmonitor-coredns.yaml" | kubectl apply -f -

# --- kube-proxy ------------------------------------------------------------
# kube-proxy is preinstalled in kind. The kind cluster config (.github/actions/create-cluster/multi-node.yaml)
# sets metricsBindAddress to 0.0.0.0:10249, so its metrics are reachable on the pod IP.
MONITOR_NAME=kube-proxy-monitor NAMESPACE=kube-system POD_SELECTOR_KEY=k8s-app POD_SELECTOR_VALUE=kube-proxy \
    envsubst '${MONITOR_NAME} ${NAMESPACE} ${POD_SELECTOR_KEY} ${POD_SELECTOR_VALUE}' \
    < "${MONITOR_DIR}/podmonitor-kube-proxy.yaml" | kubectl apply -f -

# --- Redis -----------------------------------------------------------------
# Single small Redis with a redis_exporter sidecar on the named port "metrics".
# redis.yaml also creates the redis namespace, where the monitor is created.
echo "Deploying Redis..."
kubectl apply -f "${SCRIPT_DIR}/../redis.yaml"
kubectl rollout status deployment/redis -n redis --timeout=120s
MONITOR_NAME=redis-monitor NAMESPACE=redis POD_SELECTOR_KEY=app.kubernetes.io/name POD_SELECTOR_VALUE=redis \
ENDPOINT_PORT_NAME=metrics ENDPOINT_PATH=/metrics ENDPOINT_SCHEME=http \
    envsubst '${MONITOR_NAME} ${NAMESPACE} ${POD_SELECTOR_KEY} ${POD_SELECTOR_VALUE} ${ENDPOINT_PORT_NAME} ${ENDPOINT_PATH} ${ENDPOINT_SCHEME}' \
    < "${MONITOR_DIR}/podmonitor-redis.yaml" | kubectl apply -f -

# --- cert-manager ----------------------------------------------------------
# crds.keep=false lets teardown-technologies.sh remove the CRDs with the release.
echo "Installing cert-manager..."
helm repo add jetstack https://charts.jetstack.io
helm repo update jetstack
helm upgrade --install cert-manager jetstack/cert-manager \
    --namespace "${CERT_MANAGER_NAMESPACE}" \
    --create-namespace \
    --version "${CERT_MANAGER_VERSION}" \
    --set "crds.enabled=true" \
    --set "crds.keep=false" \
    --set "prometheus.enabled=true" \
    --wait --timeout 180s

# The template holds one PodMonitor per workload; the metrics port is named
# http-metrics on all three when the chart is installed with prometheus.enabled=true.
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

# --- Ingress-NGINX ---------------------------------------------------------
# Single small controller with its metrics port ("metrics", 10254) enabled.
# ClusterIP, because kind has no LoadBalancer; no admission webhook, to skip
# its certificate jobs.
echo "Installing Ingress-NGINX..."
helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx
helm repo update ingress-nginx
helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
    --namespace "${INGRESS_NGINX_NAMESPACE}" \
    --create-namespace \
    --version "${INGRESS_NGINX_CHART_VERSION}" \
    --set "controller.replicaCount=1" \
    --set "controller.metrics.enabled=true" \
    --set "controller.service.type=ClusterIP" \
    --set "controller.admissionWebhooks.enabled=false" \
    --wait --timeout 180s
MONITOR_NAME=ingress-nginx-monitor NAMESPACE="${INGRESS_NGINX_NAMESPACE}" \
POD_SELECTOR_KEY=app.kubernetes.io/name POD_SELECTOR_VALUE=ingress-nginx \
ENDPOINT_PORT_NAME=metrics ENDPOINT_PATH=/metrics ENDPOINT_SCHEME=http \
    envsubst '${MONITOR_NAME} ${NAMESPACE} ${POD_SELECTOR_KEY} ${POD_SELECTOR_VALUE} ${ENDPOINT_PORT_NAME} ${ENDPOINT_PATH} ${ENDPOINT_SCHEME}' \
    < "${MONITOR_DIR}/podmonitor-ingress-nginx.yaml" | kubectl apply -f -
