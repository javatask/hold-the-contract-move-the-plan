#!/usr/bin/env python3
"""margo-lite fleet manager (wfm): static desired state over a small HTTP API.

Python 3.9+ standard library only.
"""
import hashlib
import json
import os
import re
import sys
import threading
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlparse

MANIFEST_CT = "application/vnd.margo.manifest.v1+json"
STATES = ("pending", "installing", "installed", "removing", "removed", "failed")
RANK = {"failed": 5, "removing": 4, "installing": 3, "pending": 2, "removed": 1, "installed": 0}
MAX_BODY = 1024 * 1024

DIR_FLAGS = ("--state-dir", "--desired-state", "--dir", "--state")
DIR_ENVS = ("WFM_STATE_DIR", "DESIRED_STATE_DIR", "DESIRED_STATE", "WFM_DIR", "STATE_DIR")
PORT_ENVS = ("WFM_PORT", "PORT")


def die(msg):
    sys.stderr.write("wfm: %s\n" % msg)
    sys.exit(1)


def parse_args(argv):
    """Hand-written parsing; unknown arguments are ignored."""
    flags = {}
    positional = []
    i = 0
    while i < len(argv):
        a = argv[i]
        if a.startswith("--"):
            if "=" in a:
                k, v = a.split("=", 1)
                flags[k] = v
            elif i + 1 < len(argv) and not argv[i + 1].startswith("--"):
                flags[a] = argv[i + 1]
                i += 1
            else:
                flags[a] = None
        else:
            positional.append(a)
        i += 1

    port = flags.get("--port")
    if port is None:
        for e in PORT_ENVS:
            if os.environ.get(e):
                port = os.environ[e]
                break
    sdir = None
    for f in DIR_FLAGS:
        if flags.get(f):
            sdir = flags[f]
            break
    for p in positional:
        if p.isdigit():
            if port is None:
                port = p
        elif sdir is None:
            sdir = p
    if port is None:
        url = os.environ.get("WFM_URL", "")
        try:
            port = urlparse(url).port
        except ValueError:
            port = None
    if sdir is None:
        for e in DIR_ENVS:
            if os.environ.get(e):
                sdir = os.environ[e]
                break
    if sdir is None:
        sdir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "desired-state")
    host = flags.get("--host") or os.environ.get("WFM_HOST") or "127.0.0.1"
    try:
        port = int(port) if port is not None else 8080
    except ValueError:
        die("invalid port: %r" % (port,))
    return host, port, sdir


def _unquote(v):
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        return v[1:-1]
    return v


def parse_yaml_names(text):
    """Line-based extraction of metadata.name and spec.components[].name."""
    meta_name = None
    comps = []
    in_meta = False
    in_comps = False
    comps_indent = 0
    item_indent = None
    for raw in text.splitlines():
        line = re.sub(r"(^|\s)#.*$", "", raw).rstrip()
        if not line.strip():
            continue
        ind = len(line) - len(line.lstrip(" "))
        s = line.strip()
        if ind == 0:
            in_meta = s == "metadata:"
            in_comps = False
            continue
        if in_meta and meta_name is None:
            m = re.match(r"^name\s*:\s*(.+)$", s)
            if m:
                meta_name = _unquote(m.group(1))
        if in_comps:
            if ind <= comps_indent and not s.startswith("-"):
                in_comps = False
            elif ind < comps_indent:
                in_comps = False
            else:
                m = re.match(r"^-\s+name\s*:\s*(.+)$", s)
                if m:
                    comps.append(_unquote(m.group(1)))
                    item_indent = ind + 2
                    continue
                if s.startswith("-"):
                    item_indent = ind + 2
                    continue
                m = re.match(r"^name\s*:\s*(.+)$", s)
                if m and item_indent is not None and ind == item_indent:
                    comps.append(_unquote(m.group(1)))
                    item_indent = None
                continue
        if re.match(r"^components\s*:\s*$", s):
            in_comps = True
            comps_indent = ind
            item_indent = None
    return meta_name, comps


def sha256_hex(b):
    return hashlib.sha256(b).hexdigest()


class Desired:
    def __init__(self, sdir):
        mpath = os.path.join(sdir, "manifest.json")
        try:
            with open(mpath, "rb") as f:
                man = json.loads(f.read().decode("utf-8"))
            version = int(man["manifestVersion"])
            entries = man["deployments"]
        except (OSError, ValueError, KeyError, TypeError) as e:
            die("cannot read %s: %s" % (mpath, e))
        self.version = version
        self.deployments = []
        self.by_id = {}
        for ent in entries:
            ypath = os.path.join(sdir, "deployments", ent["file"])
            try:
                with open(ypath, "rb") as f:
                    data = f.read()
            except OSError as e:
                die("cannot read %s: %s" % (ypath, e))
            name, comps = parse_yaml_names(data.decode("utf-8", "replace"))
            if not name:
                die("%s: metadata.name not found" % ypath)
            dep = {
                "id": ent["deploymentId"],
                "name": name,
                "components": comps,
                "yaml": data,
                "digest": "sha256:" + sha256_hex(data),
            }
            self.deployments.append(dep)
            self.by_id[dep["id"]] = dep
        body = {
            "manifestVersion": self.version,
            "deployments": [
                {
                    "deploymentId": d["id"],
                    "digest": d["digest"],
                    "url": "/api/v1/deployments/%s/%s" % (d["id"], d["digest"]),
                }
                for d in self.deployments
            ],
        }
        self.manifest_body = json.dumps(
            body, sort_keys=True, separators=(",", ":"), ensure_ascii=False
        ).encode("utf-8")
        self.manifest_etag = '"sha256:%s"' % sha256_hex(self.manifest_body)


def _nonempty_str(v):
    return isinstance(v, str) and v != ""


def _error_ok(err, source):
    return (
        isinstance(err, dict)
        and _nonempty_str(err.get("code"))
        and _nonempty_str(err.get("source"))
        and _nonempty_str(err.get("message"))
        and err["source"] == source
    )


def validate_report(dep, path_id, raw):
    """Return (code, message); code 0 means accepted (message is the parsed body)."""
    try:
        body = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return 400, "body is not valid JSON"
    if not isinstance(body, dict):
        return 400, "body must be an object"
    bid = body.get("deploymentId")
    ver = body.get("adoptedManifestVersion")
    status = body.get("status")
    comps = body.get("components")
    if not isinstance(bid, str):
        return 400, "deploymentId missing"
    if isinstance(ver, bool) or not isinstance(ver, int):
        return 400, "adoptedManifestVersion missing"
    if not isinstance(status, dict) or not isinstance(status.get("state"), str):
        return 400, "status.state missing"
    if not isinstance(comps, list):
        return 400, "components missing"
    for c in comps:
        if not isinstance(c, dict) or not isinstance(c.get("name"), str) or not isinstance(c.get("state"), str):
            return 400, "component needs name and state"
    if bid != path_id:
        return 404, "deploymentId differs from path"
    if dep is None:
        # A deployment dropped from the manifest is no longer known, but the device
        # must still be able to report its removal (C-10). Only removing/removed
        # reports are accepted for such ids; its component set cannot be checked.
        if status["state"] not in ("removing", "removed"):
            return 404, "unknown deploymentId"
        dep = {"name": path_id, "components": [c["name"] for c in comps]}

    if status["state"] not in STATES:
        return 422, "invalid status.state"
    for c in comps:
        if c["state"] not in STATES:
            return 422, "invalid component state"
    names = [c["name"] for c in comps]
    if len(names) != len(set(names)) or sorted(names) != sorted(dep["components"]):
        return 422, "components must match the deployment's component set"
    if comps:
        worst = max((c["state"] for c in comps), key=lambda s: RANK[s])
        if status["state"] != worst:
            return 422, "overall state must be the most severe component state"
    if status["state"] == "failed" and not _error_ok(status.get("error"), dep["name"]):
        return 422, "failed status needs a complete error with source = metadata.name"
    for c in comps:
        if c["state"] == "failed" and not _error_ok(c.get("error"), c["name"]):
            return 422, "failed component needs a complete error with source = component name"
    return 0, body


class Store:
    def __init__(self):
        self.lock = threading.Lock()
        self.data = {}

    def accept(self, dep_id, body):
        at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        with self.lock:
            ent = self.data.get(dep_id)
            first = ent is None
            n = 1 if first else ent["reports"] + 1
            self.data[dep_id] = {"reports": n, "last": body, "at": at}
        return 201 if first else 200

    def dump(self):
        with self.lock:
            return json.dumps(self.data, sort_keys=True, separators=(",", ":")).encode("utf-8")


def make_handler(desired, store):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "margo-lite-wfm/1"

        def log_message(self, fmt, *args):
            sys.stderr.write("wfm: %s\n" % (fmt % args))

        def _send(self, code, body=b"", ctype=None, headers=None):
            try:
                self.send_response(code)
                if ctype:
                    self.send_header("Content-Type", ctype)
                for k, v in (headers or {}).items():
                    self.send_header(k, v)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if body and self.command != "HEAD":
                    self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                self.close_connection = True

        def _json(self, code, obj):
            self._send(code, json.dumps(obj, sort_keys=True).encode("utf-8"), "application/json")

        def _segments(self):
            path = urlparse(self.path).path
            return [unquote(p) for p in path.split("/")[1:]] if path.startswith("/") else []

        def do_GET(self):
            try:
                self._get()
            except (BrokenPipeError, ConnectionResetError):
                self.close_connection = True
            except Exception as e:  # keep serving
                sys.stderr.write("wfm: error: %r\n" % (e,))
                self._json(500, {"error": "internal error"})

        def _get(self):
            seg = self._segments()
            if seg == ["api", "v1", "deployments"]:
                inm = self.headers.get("If-None-Match", "")
                tags = [t.strip() for t in inm.split(",")]
                tags = [t[2:] if t.startswith("W/") else t for t in tags]
                if inm.strip() == "*" or desired.manifest_etag in tags:
                    self._send(304, b"", None, {"ETag": desired.manifest_etag})
                else:
                    self._send(200, desired.manifest_body, MANIFEST_CT, {"ETag": desired.manifest_etag})
            elif len(seg) == 5 and seg[:3] == ["api", "v1", "deployments"]:
                dep = desired.by_id.get(seg[3])
                if dep is None or dep["digest"] != seg[4]:
                    self._json(404, {"error": "not found"})
                else:
                    self._send(200, dep["yaml"], "application/yaml", {"ETag": '"%s"' % dep["digest"]})
            elif seg == ["status"]:
                self._send(200, store.dump(), "application/json")
            else:
                self._json(404, {"error": "not found"})

        def do_POST(self):
            try:
                self._post()
            except (BrokenPipeError, ConnectionResetError):
                self.close_connection = True
            except Exception as e:
                sys.stderr.write("wfm: error: %r\n" % (e,))
                self._json(500, {"error": "internal error"})

        def _post(self):
            seg = self._segments()
            try:
                length = int(self.headers.get("Content-Length", ""))
                if length < 0 or length > MAX_BODY:
                    raise ValueError
            except ValueError:
                self.close_connection = True
                self._json(400, {"error": "missing or bad Content-Length"})
                return
            raw = self.rfile.read(length)
            if not (len(seg) == 5 and seg[:3] == ["api", "v1", "deployments"] and seg[4] == "status"):
                self._json(404, {"error": "not found"})
                return
            dep = desired.by_id.get(seg[3])
            code, res = validate_report(dep, seg[3], raw)
            if code:
                self._json(code, {"error": res})
                return
            self._json(store.accept(seg[3], res), {"accepted": True})

    return Handler


def main():
    host, port, sdir = parse_args(sys.argv[1:])
    if not os.path.isdir(sdir):
        die("desired-state directory not found: %s" % sdir)
    desired = Desired(sdir)
    store = Store()
    try:
        srv = ThreadingHTTPServer((host, port), make_handler(desired, store))
    except OSError as e:
        die("cannot bind %s:%s: %s" % (host, port, e))
    srv.daemon_threads = True
    sys.stderr.write("wfm: serving %s on %s:%d (manifestVersion %d)\n" % (sdir, host, port, desired.version))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


if __name__ == "__main__":
    main()
