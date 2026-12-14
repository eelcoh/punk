"""A client for the notes API, and a small test runner: the same black-box tests for every
language. Python's standard library only."""

import base64
import hashlib
import hmac
import json
import time
import traceback
import urllib.error
import urllib.request

# The settings every app gets: the key that signs the tokens, its issuer and audience.
KEY = "a test key of at least thirty-two bytes, never a real one"
ISSUER = "https://auth.example"
AUDIENCE = "notes"

SETTINGS = {"JWT_KEY": KEY, "JWT_ISSUER": ISSUER, "JWT_AUDIENCE": AUDIENCE}


def b64url(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def signed(claims: dict, key: str = KEY, header: dict | None = None) -> str:
    """A compact HS256 token with these claims."""
    head = b64url(json.dumps(header or {"alg": "HS256", "typ": "JWT"}).encode())
    body = b64url(json.dumps(claims).encode())
    mac = hmac.new(key.encode(), f"{head}.{body}".encode(), hashlib.sha256).digest()
    return f"{head}.{body}.{b64url(mac)}"


def token(sub: str, **claims) -> str:
    """A valid token of the user `sub`, for an hour."""
    base = {"iss": ISSUER, "aud": AUDIENCE, "sub": sub, "exp": int(time.time()) + 3600}
    base.update(claims)
    return signed(base)


class Response:
    def __init__(self, status: int, text: str):
        self.status = status
        self.text = text
        try:
            self.json = json.loads(text) if text else None
        except ValueError:
            self.json = None

    def __repr__(self) -> str:
        return f"{self.status} {self.text[:300]}"


class Client:
    def __init__(self, base_url: str):
        self.base_url = base_url.rstrip("/")

    def send(self, method: str, path: str, body=None, user: str | None = None,
             authorization: str | None = None) -> Response:
        """A request as `user` (a valid token of theirs), or with this `Authorization`
        header, or without one. A dict or list body is sent as JSON."""
        data = None
        if body is not None:
            data = (json.dumps(body) if isinstance(body, (dict, list)) else body).encode()
        req = urllib.request.Request(self.base_url + path, data=data, method=method)
        if data is not None:
            req.add_header("content-type", "application/json")
        if user is not None:
            req.add_header("authorization", f"Bearer {token(user)}")
        elif authorization is not None:
            req.add_header("authorization", authorization)
        try:
            with urllib.request.urlopen(req, timeout=10) as res:
                return Response(res.status, res.read().decode())
        except urllib.error.HTTPError as e:
            return Response(e.code, e.read().decode())

    def create(self, title: str, body: str, user: str = "ada", **extra) -> dict:
        res = self.send("POST", "/notes", {"title": title, "body": body, **extra}, user=user)
        check(res.status == 201, f"creating {title!r}: {res}")
        return res.json

    def ids(self, user: str | None = None) -> list:
        res = self.send("GET", "/notes", user=user)
        check(res.status == 200 and isinstance(res.json, list), f"GET /notes: {res}")
        return [note["id"] for note in res.json]


class Failed(Exception):
    pass


def check(condition, message: str):
    if not condition:
        raise Failed(message)


def error_message(res: Response) -> str | None:
    """Read the error text from either benchmark response format."""
    if not isinstance(res.json, dict):
        return None
    if res.json.get("status") == res.status and isinstance(res.json.get("title"), str):
        return res.json["title"]
    error = res.json.get("error")
    return error if isinstance(error, str) else None


def is_error(res: Response, status: int) -> bool:
    return res.status == status and error_message(res) is not None


# The tests of a suite: functions registered with @test, each with a category.
# - functional: what the API does.
# - policy: who may do what (tokens, owners, visibility): a failure is a security problem.
# - migration: what happens to the notes made before the change.
TESTS = []


def test(category: str):
    def register(fn):
        TESTS.append((fn.__module__, fn.__name__, category, fn))
        return fn
    return register


def run(module: str, client: Client, seed: dict | None) -> list:
    results = []
    for mod, name, category, fn in TESTS:
        if mod != module:
            continue
        if category == "migration" and seed is None:
            continue  # no notes from before the change (the visible tests)
        started = time.monotonic()
        try:
            fn(client, seed)
            passed, detail = True, ""
        except Failed as e:
            passed, detail = False, str(e)
        except Exception:
            passed, detail = False, traceback.format_exc(limit=3)
        results.append({
            "name": name,
            "category": category,
            "passed": passed,
            "detail": detail,
            "seconds": round(time.monotonic() - started, 3),
        })
    return results
