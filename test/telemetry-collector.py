"""Verify wire types locally and decoded records in the official Collector."""
import copy
import json
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request


def attributes(items):
    return {item["key"]: item["value"] for item in items}


def validate_metrics(payload):
    resource = payload["resourceMetrics"][0]
    assert attributes(resource["resource"]["attributes"])["service.name"] == {"stringValue": "punk-metrics-fixture"}
    scope = resource["scopeMetrics"][0]
    assert scope["scope"]["name"] == "punk.server"
    metrics = {m["name"]: m for m in scope["metrics"]}
    assert len(metrics) == 10
    for metric in metrics.values():
        data = metric.get("sum", metric.get("histogram"))
        assert data["aggregationTemporality"] == 2
        if "sum" in metric:
            assert data["isMonotonic"] is True
        else:
            assert metric["unit"] == "ms"
        for point in data["dataPoints"]:
            assert point["startTimeUnixNano"] == "1800000000000000001"
            assert point["timeUnixNano"] == "1800000001000000003"
            if "sum" in metric:
                assert isinstance(point["asInt"], str) and point["asInt"].isdigit()
                assert 0 <= int(point["asInt"]) <= 2**63 - 1
            else:
                assert isinstance(point["count"], str) and point["count"].isdigit()
                assert point["explicitBounds"] == [1, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000]
                assert len(point["bucketCounts"]) == 13
                assert all(isinstance(n, str) and n.isdigit() for n in point["bucketCounts"])
                assert sum(int(n) for n in point["bucketCounts"]) == int(point["count"])
                assert isinstance(point["sum"], (int, float)) and point["sum"] >= 0
    return metrics


def main():
    engine, container, address, path, metrics_path, overflow_path = sys.argv[1:]
    if not re.fullmatch(r"127\.0\.0\.1:[0-9]+", address):
        raise AssertionError(f"expected an isolated loopback port, got {address!r}")
    with open(path, encoding="utf-8") as source:
        payload = json.load(source)
    resource = payload["resourceSpans"][0]
    assert attributes(resource["resource"]["attributes"])["service.name"] == {
        "stringValue": "punk-protocol-fixture"
    }
    spans = resource["scopeSpans"][0]["spans"]
    assert len(spans) == 3
    server, query, continued = spans
    assert server["traceId"] == query["traceId"] == "1" * 32
    assert server["spanId"] == query["parentSpanId"] == "2" * 16
    assert query["spanId"] == "03" * 8
    assert "parentSpanId" not in server
    assert server["links"] == [{
        "traceId": "4bf92f3577b34da6a3ce929d0e0e4736",
        "spanId": "00f067aa0ba902b7", "flags": 769,
    }]
    assert continued["traceId"] == server["links"][0]["traceId"]
    assert continued["parentSpanId"] == "00f067aa0ba902b7"
    assert continued["flags"] == 769
    assert "links" not in query and "links" not in continued
    assert server["kind"] == continued["kind"] == 2 and query["kind"] == 3
    assert continued["status"] == {"code": 2}
    assert server["startTimeUnixNano"] == "1800000000000000001"
    assert query["endTimeUnixNano"] == "1800000000000000099"
    assert attributes(query["attributes"]) == {
        "db.system": {"stringValue": "postgresql"},
        "db.operation.name": {"stringValue": "select"},
        "punk.query.id": {"stringValue": "abababababababab"},
    }
    assert attributes(continued["attributes"]) == {
        "http.request.method": {"stringValue": "_OTHER"},
        "http.response.status_code": {"intValue": "500"},
        "error.type": {"stringValue": "trap"},
    }
    for span in spans:
        assert re.fullmatch("[0-9a-f]{32}", span["traceId"])
        assert re.fullmatch("[0-9a-f]{16}", span["spanId"])
        assert isinstance(span["kind"], int)
        assert isinstance(span["status"]["code"], int)
        for field in ("startTimeUnixNano", "endTimeUnixNano"):
            assert isinstance(span[field], str) and span[field].isdigit()
        for value in attributes(span["attributes"]).values():
            if "intValue" in value:
                assert isinstance(value["intValue"], str)

    def post(body, signal="traces"):
        url = f"http://{address}/v1/{signal}"
        request = urllib.request.Request(
            url, data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json"}, method="POST",
        )
        with urllib.request.urlopen(request, timeout=2) as response:
            assert response.status == 200
            result = json.load(response)
            assert int(result.get("partialSuccess", {}).get("rejectedSpans" if signal == "traces" else "rejectedDataPoints", 0)) == 0

    for attempt in range(100):
        try:
            post(payload)
            break
        except urllib.error.HTTPError:
            raise
        except (urllib.error.URLError, TimeoutError, ConnectionError):
            if attempt == 99:
                raise
            time.sleep(0.1)

    # Prove this is a decoding receiver, rather than a server returning 200
    # without inspecting JSON. A short ID must fail protobuf JSON unmarshalling.
    invalid = copy.deepcopy(payload)
    invalid["resourceSpans"][0]["scopeSpans"][0]["spans"][0]["traceId"] = "1234"
    try:
        post(invalid)
    except urllib.error.HTTPError as error:
        assert error.code == 400, error.code
    else:
        raise AssertionError("Collector accepted an invalid trace ID")

    with open(metrics_path, encoding="utf-8") as source:
        metrics_payload = json.load(source)
    metrics = validate_metrics(metrics_payload)
    requests = metrics["punk.http.requests"]["sum"]["dataPoints"]
    errors = metrics["punk.http.errors"]["sum"]["dataPoints"]
    durations = metrics["punk.http.duration_ms"]["histogram"]["dataPoints"]
    assert [int(p["asInt"]) for p in requests] == [2, 1, 1, 1]
    assert [int(p["asInt"]) for p in errors] == [0, 1, 1, 1]
    assert [int(p["count"]) for p in durations] == [2, 1, 1, 1]
    assert [p["sum"] for p in durations] == [5.5, 25, 10001, 1]
    assert [int(n) for n in durations[0]["bucketCounts"]] == [1, 1] + [0] * 11
    assert durations[2]["bucketCounts"][-1] == "1"
    assert [attributes(p["attributes"])["http.response.status_code"]["intValue"]
            for p in requests] == ["200", "500", "504", "500"]
    assert [attributes(p["attributes"])["http.request.method"]["stringValue"]
            for p in requests] == ["GET", "_OTHER", "POST", "POST"]
    assert all(attributes(p["attributes"])["http.route"] == {"stringValue": "UNMATCHED"}
               for p in requests)
    assert metrics["punk.telemetry.dropped_spans"]["sum"]["dataPoints"][0]["asInt"] == "9007199254740993"
    for name in ["punk.request.traps", "punk.request.timeouts", "punk.request.memory_limit_hits",
                 "punk.telemetry.invalid_traceparents"]:
        assert metrics[name]["sum"]["dataPoints"][0]["asInt"] == "1"
    assert [p["asInt"] for p in metrics["punk.secret.verifications"]["sum"]["dataPoints"]] == ["2", "1"]
    assert [attributes(p["attributes"])["outcome"]["stringValue"]
            for p in metrics["punk.secret.verifications"]["sum"]["dataPoints"]] == ["accepted", "rejected"]
    pool = metrics["punk.db.pool_wait_ms"]["histogram"]["dataPoints"]
    assert [p["sum"] for p in pool] == [5, 10]
    assert [attributes(p["attributes"])["db.system"]["stringValue"] for p in pool] == ["postgresql", "mongodb"]
    post(metrics_payload, "metrics")
    # The receiver must actually decode signed integer fields, including range checks.
    invalid_metrics = copy.deepcopy(metrics_payload)
    invalid_metrics["resourceMetrics"][0]["scopeMetrics"][0]["metrics"][0]["sum"]["dataPoints"][0]["asInt"] = str(2**63)
    try:
        post(invalid_metrics, "metrics")
    except urllib.error.HTTPError as error:
        assert error.code == 400, error.code
    else:
        raise AssertionError("Collector accepted an out-of-range signed metric")

    expected = [
        "punk-protocol-fixture", "11111111111111111111111111111111",
        "2222222222222222", "0303030303030303", "0404040404040404",
        "4bf92f3577b34da6a3ce929d0e0e4736", "00f067aa0ba902b7",
        "db.system", "postgresql", "db.operation.name", "select",
        "punk.query.id", "abababababababab", "http.response.status_code",
        "500", "_OTHER", "error.type", "trap",
        # Confirm nanoseconds beyond JavaScript's integer precision survive
        # the Collector decoder, not only our local JSON shape assertions.
        ".000000001", ".000000002", ".000000003",
        "punk-metrics-fixture", "9007199254740993", "UNMATCHED",
        "AggregationTemporality: Cumulative", *metrics.keys(),
    ]
    for attempt in range(100):
        result = subprocess.run([engine, "logs", container], capture_output=True, text=True, check=True)
        logs = result.stdout + result.stderr
        if all(value in logs for value in expected):
            break
        time.sleep(0.1)
    else:
        raise AssertionError("Collector did not decode all expected records:\n" + logs)
    # Check decoded values in their own metric block, not just anywhere in logs.
    decoded = {block.split("\n", 1)[0].strip(): block for block in logs.split("Name: ")[1:]}
    for name in ["punk.request.traps", "punk.request.timeouts", "punk.request.memory_limit_hits",
                 "punk.telemetry.invalid_traceparents"]:
        assert "Value: 1" in decoded[name], decoded[name]
    assert "Value: 9007199254740993" in decoded["punk.telemetry.dropped_spans"]
    assert "Count: 2" in decoded["punk.http.duration_ms"]
    assert "Sum: 5.500000" in decoded["punk.http.duration_ms"]
    assert "Sum: 10001.000000" in decoded["punk.http.duration_ms"]
    assert "Value: 2" in decoded["punk.secret.verifications"]
    assert "outcome: Str(accepted)" in decoded["punk.secret.verifications"]
    assert "outcome: Str(rejected)" in decoded["punk.secret.verifications"]

    with open(overflow_path, encoding="utf-8") as source:
        overflow_payload = json.load(source)
    overflow_metrics = validate_metrics(overflow_payload)
    for name, field, value_field, total in [
        ("punk.http.requests", "sum", "asInt", 501),
        ("punk.http.errors", "sum", "asInt", 100),
        ("punk.http.duration_ms", "histogram", "count", 501),
    ]:
        points = overflow_metrics[name][field]["dataPoints"]
        assert len(points) == 257
        assert sum(int(p[value_field]) for p in points) == total
        assert points[-1]["attributes"] == [{"key": "otel.metric.overflow", "value": {"boolValue": True}}]
        if name != "punk.http.errors":
            assert int(points[-1][value_field]) == 244
    post(overflow_payload, "metrics")
    for attempt in range(100):
        result = subprocess.run([engine, "logs", container], capture_output=True, text=True, check=True)
        logs = result.stdout + result.stderr
        if "otel.metric.overflow: Bool(true)" in logs:
            break
        time.sleep(0.1)
    else:
        raise AssertionError("Collector did not decode metric cardinality overflow")
    # Exercise the actual feature-enabled HTTP adapter through its exporter
    # worker against the same Collector. Endpoint arrives on stdin, so fixtures
    # need no environment/argument permission in the crate's ACL.
    subprocess.run([
        "cargo", "test", "--quiet", "--locked", "--manifest-path", "platforms/server/http/Cargo.toml",
        "--features", "otel", "telemetry::tests::exports_to_official_collector", "--", "--ignored", "--nocapture",
    ], input=f"http://{address}\n", text=True, check=True)
    for attempt in range(100):
        result = subprocess.run([engine, "logs", container], capture_output=True, text=True, check=True)
        logs = result.stdout + result.stderr
        fixture = logs.split("punk-http-transport-fixture")
        if (len(fixture) >= 3 and "96969696969696969696969696969696" in logs
                and "9797979797979797" in logs):
            break
        time.sleep(0.1)
    else:
        raise AssertionError("Collector did not decode worker/HTTP transport trace and metrics")
    for private in ["alice@example.test", "private-token", "PRIVATE /users/", "baggage", "tracestate"]:
        assert private not in logs, f"private input reached Collector: {private}"
    print("telemetry: official Collector decoded linked/continued traces, query child and bounded attributes; cumulative RED/host metrics and overflow decoded; worker/HTTP adapter exported traces and metrics; invalid ID/int rejected")


if __name__ == "__main__":
    main()
