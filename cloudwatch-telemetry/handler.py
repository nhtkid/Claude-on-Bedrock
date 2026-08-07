"""Minimal authenticated OTLP/HTTP JSON receiver for a CloudWatch demo.

This intentionally targets demos and pilots. Production deployments should use a
managed OpenTelemetry Collector behind private networking or an authenticated API.
"""

import base64
import gzip
import hmac
import json
import os
from typing import Any


def _any_value(value: Any) -> Any:
    if not isinstance(value, dict):
        return value
    for key in ("stringValue", "intValue", "doubleValue", "boolValue", "bytesValue"):
        if key in value:
            result = value[key]
            if key == "intValue":
                try:
                    return int(result)
                except (TypeError, ValueError):
                    return result
            return result
    if "arrayValue" in value:
        return [_any_value(item) for item in value["arrayValue"].get("values", [])]
    if "kvlistValue" in value:
        return _attributes(value["kvlistValue"].get("values", []))
    return value


def _attributes(items: list[dict[str, Any]] | None) -> dict[str, Any]:
    return {
        item.get("key", "unknown"): _any_value(item.get("value"))
        for item in (items or [])
    }


def _convenience_fields(record: dict[str, Any]) -> None:
    attrs = record.get("attributes", {})
    body = record.get("body")
    event_name = attrs.get("event.name") or attrs.get("event_name")
    if not event_name and isinstance(body, str):
        event_name = body
    record["event_name"] = event_name
    record["user_id"] = (
        attrs.get("enduser.id")
        or attrs.get("user.email")
        or attrs.get("user.account_uuid")
        or attrs.get("user.id")
        or record.get("resource", {}).get("enduser.id")
        or record.get("resource", {}).get("user.id")
        or "anonymous"
    )
    record["session_id"] = attrs.get("session.id")
    for key in (
        "model",
        "input_tokens",
        "output_tokens",
        "cache_read_tokens",
        "cache_creation_tokens",
        "cost_usd",
        "prompt",
        "prompt_length",
        "tool_name",
        "tool_input",
        "success",
    ):
        if key in attrs:
            record[key] = attrs[key]


def _log_records(payload: dict[str, Any]) -> list[dict[str, Any]]:
    output: list[dict[str, Any]] = []
    for resource_logs in payload.get("resourceLogs", []):
        resource = _attributes(resource_logs.get("resource", {}).get("attributes"))
        for scope_logs in resource_logs.get("scopeLogs", []):
            scope = scope_logs.get("scope", {})
            for item in scope_logs.get("logRecords", []):
                record = {
                    "telemetry_signal": "logs",
                    "resource": resource,
                    "scope_name": scope.get("name"),
                    "scope_version": scope.get("version"),
                    "time_unix_nano": item.get("timeUnixNano"),
                    "observed_time_unix_nano": item.get("observedTimeUnixNano"),
                    "severity_text": item.get("severityText"),
                    "body": _any_value(item.get("body")),
                    "attributes": _attributes(item.get("attributes")),
                    "trace_id": item.get("traceId"),
                    "span_id": item.get("spanId"),
                }
                _convenience_fields(record)
                output.append(record)
    return output


def _metric_records(payload: dict[str, Any]) -> list[dict[str, Any]]:
    output: list[dict[str, Any]] = []
    for resource_metrics in payload.get("resourceMetrics", []):
        resource = _attributes(resource_metrics.get("resource", {}).get("attributes"))
        for scope_metrics in resource_metrics.get("scopeMetrics", []):
            scope = scope_metrics.get("scope", {})
            for metric in scope_metrics.get("metrics", []):
                for metric_type in ("gauge", "sum", "histogram", "exponentialHistogram", "summary"):
                    data = metric.get(metric_type)
                    if not data:
                        continue
                    for point in data.get("dataPoints", []):
                        value = point.get("asInt", point.get("asDouble"))
                        if value is None:
                            value = point.get("sum", point.get("count"))
                        attrs = _attributes(point.get("attributes"))
                        record = {
                            "telemetry_signal": "metrics",
                            "resource": resource,
                            "scope_name": scope.get("name"),
                            "scope_version": scope.get("version"),
                            "metric_name": metric.get("name"),
                            "metric_description": metric.get("description"),
                            "metric_unit": metric.get("unit"),
                            "metric_type": metric_type,
                            "metric_value": value,
                            "time_unix_nano": point.get("timeUnixNano"),
                            "attributes": attrs,
                            "user_id": (
                                attrs.get("enduser.id")
                                or attrs.get("user.email")
                                or attrs.get("user.account_uuid")
                                or attrs.get("user.id")
                                or resource.get("enduser.id")
                                or resource.get("user.id")
                                or "anonymous"
                            ),
                            "session_id": attrs.get("session.id"),
                            "model": attrs.get("model"),
                            "token_type": attrs.get("type"),
                        }
                        output.append(record)
    return output


def _trace_records(payload: dict[str, Any]) -> list[dict[str, Any]]:
    output: list[dict[str, Any]] = []
    for resource_spans in payload.get("resourceSpans", []):
        resource = _attributes(resource_spans.get("resource", {}).get("attributes"))
        for scope_spans in resource_spans.get("scopeSpans", []):
            scope = scope_spans.get("scope", {})
            for span in scope_spans.get("spans", []):
                attrs = _attributes(span.get("attributes"))
                output.append(
                    {
                        "telemetry_signal": "traces",
                        "resource": resource,
                        "scope_name": scope.get("name"),
                        "span_name": span.get("name"),
                        "trace_id": span.get("traceId"),
                        "span_id": span.get("spanId"),
                        "parent_span_id": span.get("parentSpanId"),
                        "start_time_unix_nano": span.get("startTimeUnixNano"),
                        "end_time_unix_nano": span.get("endTimeUnixNano"),
                        "attributes": attrs,
                        "user_id": attrs.get("enduser.id") or attrs.get("user.id") or "anonymous",
                        "session_id": attrs.get("session.id"),
                    }
                )
    return output


def lambda_handler(event: dict[str, Any], _context: Any) -> dict[str, Any]:
    headers = {key.lower(): value for key, value in event.get("headers", {}).items()}
    expected = os.environ.get("OTLP_TOKEN", "")
    supplied = headers.get("authorization", "")
    if not expected or not hmac.compare_digest(supplied, f"Bearer {expected}"):
        return {"statusCode": 401, "body": "unauthorized"}

    content_type = headers.get("content-type", "").lower()
    if "json" not in content_type:
        return {"statusCode": 415, "body": "use OTLP http/json"}

    raw = event.get("body", "")
    if event.get("isBase64Encoded"):
        raw_bytes = base64.b64decode(raw)
    else:
        raw_bytes = raw.encode("utf-8")
    if headers.get("content-encoding", "").lower() == "gzip":
        raw_bytes = gzip.decompress(raw_bytes)

    try:
        payload = json.loads(raw_bytes)
    except (UnicodeDecodeError, json.JSONDecodeError):
        return {"statusCode": 400, "body": "invalid JSON"}

    path = event.get("rawPath") or event.get("path", "")
    if path.endswith("/v1/logs"):
        records = _log_records(payload)
    elif path.endswith("/v1/metrics"):
        records = _metric_records(payload)
    elif path.endswith("/v1/traces"):
        records = _trace_records(payload)
    else:
        return {"statusCode": 404, "body": "expected /v1/logs, /v1/metrics, or /v1/traces"}

    for record in records:
        print(json.dumps(record, separators=(",", ":"), default=str), flush=True)

    return {
        "statusCode": 200,
        "headers": {"content-type": "application/json"},
        "body": json.dumps({"accepted": len(records)}),
    }
