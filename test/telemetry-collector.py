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


def main():
    engine, container, address, path = sys.argv[1:]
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

    url = f"http://{address}/v1/traces"

    def post(body):
        request = urllib.request.Request(
            url, data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json"}, method="POST",
        )
        with urllib.request.urlopen(request, timeout=2) as response:
            assert response.status == 200
            result = json.load(response)
            assert int(result.get("partialSuccess", {}).get("rejectedSpans", 0)) == 0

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
    ]
    for attempt in range(100):
        result = subprocess.run([engine, "logs", container], capture_output=True, text=True, check=True)
        logs = result.stdout + result.stderr
        if all(value in logs for value in expected):
            break
        time.sleep(0.1)
    else:
        raise AssertionError("Collector did not decode all expected records:\n" + logs)
    for private in ["alice@example.test", "private-token", "PRIVATE /users/", "baggage", "tracestate"]:
        assert private not in logs, f"private input reached Collector: {private}"
    print("telemetry: official Collector decoded linked/continued traces, query child and bounded attributes; invalid ID rejected")


if __name__ == "__main__":
    main()
