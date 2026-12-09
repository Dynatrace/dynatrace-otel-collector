# Prometheus Large-Scale

Tiered OTel Collector setup for scraping Prometheus targets at scale and shipping to Dynatrace.

## Architecture

- **Tier 1 — Scraper** (`tier1-scraper.values.yaml`): scrapes targets assigned by Target Allocator, load-balances OTLP to tier 2.
- **Tier 2 — Gateway** (`tier2-gateway.values.yaml`): enriches metrics, exports to Dynatrace.
- **Target Allocator** (`allocator.values.yaml`): distributes scrape targets across tier 1 replicas (consistent-hashing).
- **Selfmon Scraper** (`selfmon-scraper.yaml`): scrapes collector/allocator self-metrics direct to Dynatrace.
- **ScrapeConfig** (`scrapeconfig.yaml`): example Prometheus Operator `ScrapeConfig` CR consumed by TA.
- **CoreDNS** (`monitor-examples/podmonitor-coredns.yaml`): `PodMonitor` template that scrapes the CoreDNS pods. See [Monitor templates](#monitor-templates).
- **RBAC** (`rbac.yaml`): ServiceAccounts + roles for scraper, gateway, sink, allocator.

## Deploy

Set `NAMESPACE` and apply RBAC + ScrapeConfig, then install Helm charts. The cluster name reported as `k8s.cluster.name` comes from `global.clusterName` in each values file; set it with `--set global.clusterName=<your-cluster>`:

```sh
kubectl apply -f rbac.yaml
kubectl apply -f scrapeconfig.yaml

helm install otel-allocator open-telemetry/opentelemetry-target-allocator -f allocator.values.yaml
helm install otel-scraper   open-telemetry/opentelemetry-collector       -f tier1-scraper.values.yaml
helm install otel-gateway   open-telemetry/opentelemetry-collector       -f tier2-gateway.values.yaml
helm install otel-selfmon   open-telemetry/opentelemetry-collector       -f selfmon-scraper.yaml
```

To scrape CoreDNS or other workloads, fill in and apply a monitor template, see [Monitor templates](#monitor-templates).

## Monitor templates

The files in `monitor-examples/` are templates with `${KEY}` placeholders. Replace the placeholders before you apply a template:

| Placeholder | Meaning | CoreDNS default |
|---|---|---|
| `${MONITOR_NAME}` | Name of the monitor resource | `coredns-monitor` |
| `${NAMESPACE}` | Namespace of the workload. The monitor is created there and selects pods there. This is not the collector namespace | `kube-system` |
| `${POD_SELECTOR_KEY}` | Key of a label that selects the workload's pods | `k8s-app` |
| `${POD_SELECTOR_VALUE}` | Value of that label | `kube-dns` |
| `${ENDPOINT_PORT_NAME}` | Name of the container port that serves the metrics | `metrics` |
| `${ENDPOINT_PATH}` | Metrics path | `/metrics` |
| `${ENDPOINT_SCHEME}` | `http` or `https` | `http` |

For example, with `envsubst`:

```sh
MONITOR_NAME=coredns-monitor NAMESPACE=kube-system POD_SELECTOR_KEY=k8s-app POD_SELECTOR_VALUE=kube-dns \
ENDPOINT_PORT_NAME=metrics ENDPOINT_PATH=/metrics ENDPOINT_SCHEME=http \
  envsubst '${MONITOR_NAME} ${NAMESPACE} ${POD_SELECTOR_KEY} ${POD_SELECTOR_VALUE} ${ENDPOINT_PORT_NAME} ${ENDPOINT_PATH} ${ENDPOINT_SCHEME}' \
  < monitor-examples/podmonitor-coredns.yaml | kubectl apply -f -
```

The Target Allocator picks up monitors in all namespaces that have the label `prometheus.dynatrace.com: "true"`.

The templates scrape Prometheus native histograms (`scrapeNativeHistograms`, `scrapeProtocols`). They arrive as exponential histograms; targets without native histograms fall back to classic ones. These fields need Prometheus Operator CRDs v0.88 or later. Older CRDs reject or drop them.
