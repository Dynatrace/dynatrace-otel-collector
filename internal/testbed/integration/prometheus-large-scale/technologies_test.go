// Copyright Dynatrace LLC
// SPDX-License-Identifier: Apache-2.0

package prometheus_large_scale

import (
	"testing"
	"time"

	"go.opentelemetry.io/collector/consumer/consumertest"
)

// technology describes a third-party technology scraped through the shared
// collector stack. Its monitor template lives in
// config_examples/prometheus-large-scale/monitor-examples/<kind>-<name>.yaml
// (e.g. podmonitor-coredns.yaml). testdata/scripts/setup-technologies.sh
// fills its placeholders with envsubst and applies it;
// teardown-technologies.sh deletes it.
type technology struct {
	name string
	// metric proves that scraping works end to end.
	metric string
}

// technologies are run as subtests against the shared collector stack.
// Adding a technology: add its template to monitor-examples/, an envsubst
// block to setup-technologies.sh, a delete to teardown-technologies.sh and an
// entry here.
var technologies = []technology{
	{name: "coredns", metric: "coredns_build_info"},
	{name: "kube-proxy", metric: "kubeproxy_sync_proxy_rules_last_timestamp_seconds"},
	{name: "cert-manager", metric: "certmanager_clock_time_seconds_gauge"},
}

// testTechnology verifies that the technology's metric arrives at the gateway sink.
func testTechnology(t *testing.T, tc technology, sink *consumertest.MetricsSink) {
	requireMetricsEventually(t, sink, []string{tc.metric}, 3*time.Minute)
}
