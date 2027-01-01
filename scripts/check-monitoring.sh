#!/usr/bin/env bash
# 0.1.21 B10-07: 监控配置与告警规则语法门禁（promtool check rules/config）。

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MON="$ROOT/monitoring"
PROMTOOL_BIN="${PROMTOOL:-promtool}"
PROM_IMAGE="${PROM_IMAGE:-prom/prometheus:v2.50.0}"

if [[ ! -f "$MON/prometheus.yml" ]] || [[ ! -f "$MON/rules/agentrt_alerts.yml" ]] || [[ ! -f "$MON/rules/kernel.yml" ]]; then
    echo "check-monitoring: missing prometheus config or rule files" >&2
    exit 1
fi

if command -v "$PROMTOOL_BIN" >/dev/null 2>&1; then
    "$PROMTOOL_BIN" check config "$MON/prometheus.yml"
    "$PROMTOOL_BIN" check rules "$MON/rules/agentrt_alerts.yml" "$MON/rules/kernel.yml"
elif command -v docker >/dev/null 2>&1; then
    docker run --rm -v "$MON:/monitoring:ro" "$PROM_IMAGE" \
        promtool check config /monitoring/prometheus.yml
    docker run --rm -v "$MON:/monitoring:ro" "$PROM_IMAGE" \
        promtool check rules /monitoring/rules/agentrt_alerts.yml /monitoring/rules/kernel.yml
else
    echo "check-monitoring: promtool unavailable (install prometheus or docker)" >&2
    exit 1
fi

echo "check-monitoring: rules and config passed promtool"
