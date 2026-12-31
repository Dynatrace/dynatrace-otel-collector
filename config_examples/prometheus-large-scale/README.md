# Prometheus Large-Scale

Tiered OTel Collector setup for scraping Prometheus targets at scale and shipping them to Dynatrace.
Every component sets its own resource attributes and pushes its self-telemetry over OTLP directly
to Dynatrace. No separate self-monitoring collector is needed.

## Architecture

- **Target Allocator** (`allocator.values.yaml`): distributes scrape targets across tier 1 replicas (consistent-hashing).
- **Tier 1 — Scraper** (`tier1-scraper.values.yaml`): scrapes targets assigned by the Target Allocator, load-balances OTLP to tier 2.
- **Tier 2 — Gateway** (`tier2-gateway.values.yaml`): enriches metrics, exports to Dynatrace.
- **ScrapeConfig** (`scrapeconfig.yaml`): example Prometheus Operator `ScrapeConfig` CR consumed by the Target Allocator.
- **CoreDNS** (`monitor-examples/podmonitor-coredns.yaml`): `PodMonitor` template that scrapes the CoreDNS pods. See [Monitor templates](#monitor-templates).
- **kube-proxy** (`monitor-examples/podmonitor-kube-proxy.yaml`): `PodMonitor` template that scrapes the kube-proxy pods. kube-proxy serves metrics on `127.0.0.1:10249` by default; set its `metricsBindAddress` to `0.0.0.0:10249` first, otherwise the targets are down. See [Monitor templates](#monitor-templates).
- **Redis** (`monitor-examples/podmonitor-redis.yaml`): `PodMonitor` template that scrapes Redis. Redis doesn't serve Prometheus metrics itself: run a [redis_exporter](https://github.com/oliver006/redis_exporter) sidecar in each Redis pod and name its container port (9121 by default). See [Monitor templates](#monitor-templates).
- **cert-manager** (`monitor-examples/podmonitor-cert-manager.yaml`): three `PodMonitor`s that scrape the cert-manager controller, webhook and cainjector pods. See [Monitor templates](#monitor-templates).
- **Ingress-NGINX** (`monitor-examples/podmonitor-ingress-nginx.yaml`): `PodMonitor` template that scrapes the Ingress-NGINX controller pods. The controller exposes its metrics port only with `controller.metrics.enabled=true` in the Helm chart. See [Monitor templates](#monitor-templates).
- **RBAC** (`rbac.yaml`): ServiceAccounts + roles for scraper, gateway and allocator.

| Role | K8s object | Name | Operator name shape |
|---|---|---|---|
| Target Allocator | Deployment | `dtp-prometheus-allocator-ta` | `<cr-name>-allocator` |
| Scraper (tier 1) | Deployment | `dtp-scraper` | `<cr-name>-scraper` |
| Gateway (tier 2) | StatefulSet | `dtp-gateway` | `<cr-name>-gateway` |

The scraper, gateway and Target Allocator must run in the same namespace: the scraper resolves
`dtp-gateway.<own namespace>`, and the Target Allocator selects the scraper pods by the Helm
release name `dtp-scraper`.

## Deploy

```sh
export NAMESPACE=<namespace>
export CLUSTER_NAME=<your-cluster>   # reported as k8s.cluster.name

kubectl create namespace "${NAMESPACE}"
kubectl create secret generic dynatrace-otelcol-credentials --namespace "${NAMESPACE}" \
  --from-literal=DT_ENDPOINT="https://<env-id>.live.dynatrace.com/api/v2/otlp" \
  --from-literal=DT_PLATFORM_TOKEN="<your-token>"

envsubst < rbac.yaml | kubectl apply -f -
envsubst < scrapeconfig.yaml | kubectl apply -f -

helm install dtp-allocator open-telemetry/opentelemetry-target-allocator --namespace "${NAMESPACE}" \
  -f allocator.values.yaml --set global.clusterName="${CLUSTER_NAME}" \
  --set targetAllocator.config.collector_namespace="${NAMESPACE}"
helm install dtp-gateway open-telemetry/opentelemetry-collector --namespace "${NAMESPACE}" \
  -f tier2-gateway.values.yaml --set global.clusterName="${CLUSTER_NAME}"
helm install dtp-scraper open-telemetry/opentelemetry-collector --namespace "${NAMESPACE}" \
  -f tier1-scraper.values.yaml --set global.clusterName="${CLUSTER_NAME}"
```

To scrape a workload, such as CoreDNS or cert-manager, fill in and apply a monitor template, see [Monitor templates](#monitor-templates).

## Monitor templates

The files in `monitor-examples/` are templates with `${KEY}` placeholders. Each template lists the placeholders it uses in its header comment. Replace them before you apply the template:

| Placeholder | Meaning |
|---|---|
| `${MONITOR_NAME}` | Name of the monitor resource |
| `${NAMESPACE}` | Namespace of the workload. The monitor is created there and selects pods there. This is not the collector namespace |
| `${POD_SELECTOR_KEY}` | Key of a label that selects the workload's pods |
| `${POD_SELECTOR_VALUE}` | Value of that label |
| `${ENDPOINT_PORT_NAME}` | Name of the container port that serves the metrics |
| `${ENDPOINT_PATH}` | Metrics path |
| `${ENDPOINT_SCHEME}` | `http` or `https` |

For example, for CoreDNS with `envsubst`:

```sh
MONITOR_NAME=coredns-monitor NAMESPACE=kube-system POD_SELECTOR_KEY=k8s-app POD_SELECTOR_VALUE=kube-dns \
ENDPOINT_PORT_NAME=metrics ENDPOINT_PATH=/metrics ENDPOINT_SCHEME=http \
  envsubst '${MONITOR_NAME} ${NAMESPACE} ${POD_SELECTOR_KEY} ${POD_SELECTOR_VALUE} ${ENDPOINT_PORT_NAME} ${ENDPOINT_PATH} ${ENDPOINT_SCHEME}' \
  < monitor-examples/podmonitor-coredns.yaml | kubectl apply -f -
```

For kube-proxy:

```sh
MONITOR_NAME=kube-proxy-monitor NAMESPACE=kube-system POD_SELECTOR_KEY=k8s-app POD_SELECTOR_VALUE=kube-proxy \
  envsubst '${MONITOR_NAME} ${NAMESPACE} ${POD_SELECTOR_KEY} ${POD_SELECTOR_VALUE}' \
  < monitor-examples/podmonitor-kube-proxy.yaml | kubectl apply -f -
```

For Redis, with a redis_exporter sidecar whose container port is named `metrics`:

```sh
MONITOR_NAME=redis-monitor NAMESPACE=redis POD_SELECTOR_KEY=app.kubernetes.io/name POD_SELECTOR_VALUE=redis \
ENDPOINT_PORT_NAME=metrics ENDPOINT_PATH=/metrics ENDPOINT_SCHEME=http \
  envsubst '${MONITOR_NAME} ${NAMESPACE} ${POD_SELECTOR_KEY} ${POD_SELECTOR_VALUE} ${ENDPOINT_PORT_NAME} ${ENDPOINT_PATH} ${ENDPOINT_SCHEME}' \
  < monitor-examples/podmonitor-redis.yaml | kubectl apply -f -
```

The cert-manager template has one `PodMonitor` per workload in a single file. Besides `${NAMESPACE}`, each workload has its own placeholders, prefixed with `CONTROLLER_`, `WEBHOOK_` or `CAINJECTOR_`. They mean the same as the CoreDNS placeholders of the same name:

| Placeholder | Meaning | cert-manager default (controller / webhook / cainjector) |
|---|---|---|
| `${CONTROLLER_MONITOR_NAME}`, `${WEBHOOK_MONITOR_NAME}`, `${CAINJECTOR_MONITOR_NAME}` | Name of the monitor resource | `cert-manager-monitor` / `cert-manager-webhook-monitor` / `cert-manager-cainjector-monitor` |
| `${CONTROLLER_POD_SELECTOR_KEY}`, `${WEBHOOK_POD_SELECTOR_KEY}`, `${CAINJECTOR_POD_SELECTOR_KEY}` | Key of a label that selects the workload's pods | `app.kubernetes.io/name` for all three |
| `${CONTROLLER_POD_SELECTOR_VALUE}`, `${WEBHOOK_POD_SELECTOR_VALUE}`, `${CAINJECTOR_POD_SELECTOR_VALUE}` | Value of that label | `cert-manager` / `webhook` / `cainjector` |
| `${CONTROLLER_ENDPOINT_PORT_NAME}`, `${WEBHOOK_ENDPOINT_PORT_NAME}`, `${CAINJECTOR_ENDPOINT_PORT_NAME}` | Name of the container port that serves the metrics. The Helm chart names it only with `prometheus.enabled=true` | `http-metrics` for all three |
| `${CONTROLLER_ENDPOINT_PATH}`, `${WEBHOOK_ENDPOINT_PATH}`, `${CAINJECTOR_ENDPOINT_PATH}` | Metrics path | `/metrics` for all three |
| `${CONTROLLER_ENDPOINT_SCHEME}`, `${WEBHOOK_ENDPOINT_SCHEME}`, `${CAINJECTOR_ENDPOINT_SCHEME}` | `http` or `https` | `http` for all three |

The Target Allocator picks up monitors in all namespaces that have the label `prometheus.dynatrace.com: "true"`.

## Self-telemetry resource attributes

Each component reads its resource attributes from these env vars. Four attributes are all the `otelcol-prometheusScraping` dashboard
uses: `k8s.cluster.name`, `k8s.namespace.name`, `k8s.pod.name`, `k8s.workload.name`. `k8s.node.name` and `k8s.pod.uid` are set too but unused by it.

| Env var | Source | Value |
|---|---|---|
| `K8S_POD_NAME` | downward API | `metadata.name` |
| `K8S_NAMESPACE_NAME` | downward API | `metadata.namespace` |
| `K8S_POD_UID` | downward API | `metadata.uid` |
| `K8S_NODE_NAME` | downward API | `spec.nodeName` |
| `K8S_CLUSTER_NAME` | static | cluster name (`global.clusterName`, set at install time) |
| `K8S_WORKLOAD_NAME` | static | the Deployment/StatefulSet name the reconciler computes |
| `DT_ENDPOINT` | secret | base OTLP endpoint, e.g. `https://<env-id>.live.dynatrace.com/api/v2/otlp` |
| `DT_PLATFORM_TOKEN` | secret | bare token, no `Bearer ` prefix (the configs add it) |

Collector readers set `temporality_preference: delta`: Dynatrace rejects cumulative `otelcol_*`
counters (`UNSUPPORTED_METRIC_TYPE_MONOTONIC_CUMULATIVE_SUM`).

The Target Allocator takes its attributes through `OTEL_SERVICE_NAME` +
`OTEL_RESOURCE_ATTRIBUTES` instead of a `resource` block. `resource.WithFromEnv()` is applied last
in the TA, so those env vars win on conflict. The TA sets `service.version` from its build version.

## Two endpoint conventions — do not mix them up

| Component | Config field | Value |
|---|---|---|
| Target Allocator | `telemetry.metrics.readers[].periodic.exporter.otlp_http.endpoint` | **base URL** — the TA appends `/v1/metrics` itself |
| Collectors | `service.telemetry.metrics.readers[].periodic.exporter.otlp.endpoint` | **full URL** — `${env:DT_ENDPOINT}/v1/metrics` |

TA headers are a **name/value list**; collector headers are a **map**.

## Target Allocator version requirement

OTLP self-telemetry landed upstream in **v0.157.0** ([open-telemetry/opentelemetry-operator#5294](https://github.com/open-telemetry/opentelemetry-operator/pull/5294)).

The example uses the Dynatrace Target Allocator image
(`ghcr.io/dynatrace/otel-target-allocator/target-allocator`, 0.12.0 or later). Any Target
Allocator built from upstream **v0.157.0** or later works. `service.version` on the TA self-telemetry
needs Dynatrace Target Allocator 0.12.0 or an upstream build that includes
[open-telemetry/opentelemetry-operator#6016](https://github.com/open-telemetry/opentelemetry-operator/pull/6016).

## Limitations

No `k8sattributes` on the self-telemetry path means no `k8s.cluster.uid`, `k8s.workload.uid`,
`k8s.workload.kind`, `k8s.container.name`. The dashboard does not use them, but Dynatrace k8s
**entity correlation** does, so self-telemetry will not map to k8s workload/cluster entities.
Each component also holds its own token and opens its own egress.

The scraped-metrics data path still runs `k8sattributes` + `transform` in the gateway, because
arbitrary scraped workloads need the Kubernetes API lookup.
