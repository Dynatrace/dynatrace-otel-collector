#!/usr/bin/env bash
# Copyright Dynatrace LLC
# SPDX-License-Identifier: Apache-2.0

# Removes what setup-technologies.sh created. Called by teardown.sh.

set -euo pipefail

CERT_MANAGER_NAMESPACE="cert-manager"
INGRESS_NGINX_NAMESPACE="ingress-nginx"

# --- CoreDNS and kube-proxy ------------------------------------------------
# Both are preinstalled in kind; only their monitors are deleted.
kubectl delete podmonitor coredns-monitor -n kube-system --ignore-not-found 2>/dev/null || true
kubectl delete podmonitor kube-proxy-monitor -n kube-system --ignore-not-found 2>/dev/null || true

# --- Redis -----------------------------------------------------------------
kubectl delete podmonitor redis-monitor -n redis --ignore-not-found 2>/dev/null || true
kubectl delete namespace redis --ignore-not-found --wait=false 2>/dev/null || true

# --- cert-manager ----------------------------------------------------------
kubectl delete podmonitor cert-manager-monitor cert-manager-webhook-monitor cert-manager-cainjector-monitor \
    -n "${CERT_MANAGER_NAMESPACE}" --ignore-not-found 2>/dev/null || true
# crds.keep=false removes the cert-manager CRDs with the release
helm uninstall cert-manager --namespace "${CERT_MANAGER_NAMESPACE}" 2>/dev/null || true
kubectl delete namespace "${CERT_MANAGER_NAMESPACE}" --ignore-not-found --wait=false 2>/dev/null || true

# --- Ingress-NGINX ---------------------------------------------------------
kubectl delete podmonitor ingress-nginx-monitor -n "${INGRESS_NGINX_NAMESPACE}" --ignore-not-found 2>/dev/null || true
helm uninstall ingress-nginx --namespace "${INGRESS_NGINX_NAMESPACE}" 2>/dev/null || true
kubectl delete namespace "${INGRESS_NGINX_NAMESPACE}" --ignore-not-found --wait=false 2>/dev/null || true
