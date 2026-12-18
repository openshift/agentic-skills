---
name: query-metrics
description: Query OpenShift metrics with PromQL when a current value or time trend would help answer the request.
---

From the Agentic sandbox, query the in-cluster Thanos Querier with the sandbox's read-only monitoring access. Replace the example expression with one scoped to the namespace, workload, or alert in question.

```sh
sa=/var/run/secrets/kubernetes.io/serviceaccount
api=https://thanos-querier.openshift-monitoring.svc:9091/api/v1
query='ALERTS{alertname="ReportedAlert",alertstate="firing",namespace="my-namespace"}'
curl --silent --show-error --fail --max-time 15 --cacert "$sa/service-ca.crt" \
  -H "Authorization: Bearer $(cat "$sa/token")" \
  --get "$api/query" --data-urlencode "query=$query"
```

For a past instant, keep `"$api/query"` and add `--data-urlencode "time=$time"` with `time` set to the incident time in Unix seconds. For a trend, use `"$api/query_range"` instead and add `--data-urlencode "start=$start" --data-urlencode "end=$end" --data-urlencode 'step=60s'`. Set `start` and `end` to Unix seconds bounding the incident.

Read `data.result` only when `status` is `success`: `value` is one timestamp/value pair; `values` is a series of pairs. An empty result means no matching samples, not a measured zero. For the `ALERTS` example, it means no matching firing instance at the queried time, not that the alert never fired. If Thanos returns warnings, qualify any conclusion that depends on complete results.

If the request fails, report that the metric is unknown and why. HTTP 401 means the credentials were not accepted; HTTP 403 means access was denied. On a TLS trust failure, keep certificate verification enabled and report the trust failure.
