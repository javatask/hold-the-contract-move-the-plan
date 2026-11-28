#!/usr/bin/env python3
"""margo-lite fleet manager: static desired state over HTTP (stdlib only)."""
import hashlib
import json
import os
import re
import sys
import threading
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

STATES = ("pending", "installing", "installed", "removing", "removed", "failed")
RANK = {"failed": 5, "removing": 4, "installing": 3, "pending": 2, "removed": 1, "installed": 0}
DIR_FLAGS = ("--state-dir", "--desired-state", "--dir", "--state")
MANIFEST_CT = "application/vnd.margo.manifest.v1+json"


def parse_args(argv, env):
    port = host = directory = None
    positional = []
    i = 0
    while i < len(argv):
        a = argv[i]
        val = None
        flag = a
        if a.startswith("--") and "=" in a:
            flag, val = a.split("=", 1)
        if flag in ("--port", "--listen-port", "--host") + DIR_FLAGS:
            if val is None and i + 1 < len(argv):
                i += 1
                val = argv[i]
            if val is not None:
                if flag in ("--port", "--listen-port"):
                    port = val
                elif flag == "--host":
                    host = val
                else:
                    directory = val
        elif not a.startswith("-"):
            positional.append(a)
        i += 1
    if directory is None:
        for p in positional:
            if os.path.isdir(p):
                directory = p
                break
    if directory is None:
        for k in ("DESIRED_STATE_DIR", "DESIRED_STATE", "WFM_STATE_DIR", "WFM_DIR", "STATE_DIR"):
            if env.get(k):
                directory = env[k]
                break
    if directory is None:
        directory = "desired-state"
    if port is None:
        for p in positional:
            if p.isdigit():
                port = p
                break
    if port is None:
        port = env.get("WFM_PORT") or env.get("PORT")
    if port is None and env.get("WFM_URL"):
        try:
            port = urlparse(env["WFM_URL"]).port
        except ValueError:
            port = None
    try:
        port = int(port) if port is not None else 8080
    except ValueError:
        port = 8080
    host = host or env.get("WFM_HOST") or "127.0.0.1"
    return host, port, directory


def _unquote(v):
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
        v = v[1:-1]
    return v


def parse_yaml_names(raw):
    """Line-based extraction of metadata.name and spec.components[].name."""
    text = raw.decode("utf-8", errors="replace")
    meta_name = None
    comps = []
    in_meta = False
    in_comp = False
    comp_ind = 0
    key_ind = None
    for line in text.splitlines():
        line = line.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        ind = len(line) - len(line.lstrip(" "))
        s = line.strip()
        if ind == 0:
            in_meta = s == "metadata:"
        elif in_meta and meta_name is None:
            m = re.match(r"^name\s*:\s*(.+)$", s)
            if m:
                meta_name = _unquote(m.group(1))
        if in_comp:
            if ind < comp_ind or (ind == comp_ind and not s.startswith("-")):
                in_comp = False
            else:
                m = re.match(r"^-\s+name\s*:\s*(.+)$", s)
                if m:
                    comps.append(_unquote(m.group(1)))
                    key_ind = ind + 2
                elif s.startswith("-"):
                    key_ind = None
                else:
                    m = re.match(r"^name\s*:\s*(.+)$", s)
                    if m and key_ind is not None and ind == key_ind:
                        comps.append(_unquote(m.group(1)))
        if s == "components:":
            in_comp, comp_ind, key_ind = True, ind, None
    return meta_name, comps


def load_desired_state(directory):
    mpath = os.path.join(directory, "manifest.json")
    with open(mpath, "rb") as f:
        man = json.loads(f.read().decode("utf-8"))
    deps, by_id, entries = [], {}, []
    for d in man.get("deployments", []):
        with open(os.path.join(directory, "deployments", d["file"]), "rb") as f:
            raw = f.read()
        name, comps = parse_yaml_names(raw)
        if not name:
            raise ValueError("no metadata.name in %s" % d["file"])
        digest = "sha256:" + hashlib.sha256(raw).hexdigest()
        dep = {"id": d["deploymentId"], "name": name, "components": comps,
               "raw": raw, "digest": digest}
        deps.append(dep)
        by_id[dep["id"]] = dep
        entries.append({"deploymentId": dep["id"], "digest": digest,
                        "url": "/api/v1/deployments/%s/%s" % (dep["id"], digest)})
    body = json.dumps({"manifestVersion": man["manifestVersion"], "deployments": entries},
                      sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    etag = '"sha256:%s"' % hashlib.sha256(body).hexdigest()
    return {"manifestVersion": man["manifestVersion"], "deployments": deps, "by_id": by_id,
            "manifest_body": body, "manifest_etag": etag}


def _nonempty_str(v):
    return isinstance(v, str) and v != ""


def _valid_error(e):
    return isinstance(e, dict) and all(_nonempty_str(e.get(k)) for k in ("code", "source", "message"))


def validate_status_report(path_id, body, desired):
    """Return (http_code, message) on rejection, or (None, "") when accepted."""
    if not isinstance(body, dict):
        return 400, "body must be an object"
    for k in ("deploymentId", "adoptedManifestVersion", "status", "components"):
        if k not in body:
            return 400, "missing " + k
    status, comps = body["status"], body["components"]
    if not isinstance(status, dict) or not isinstance(status.get("state"), str):
        return 400, "bad status"
    if not isinstance(comps, list) or not all(
            isinstance(c, dict) and isinstance(c.get("name"), str) and isinstance(c.get("state"), str)
            for c in comps):
        return 400, "bad components"
    if body["deploymentId"] != path_id:
        return 404, "deploymentId mismatch"
    dep = desired["by_id"].get(path_id)
    if dep is None and status["state"] not in ("removing", "removed"):
        return 404, "unknown deployment"
    v = body["adoptedManifestVersion"]
    if isinstance(v, bool) or not isinstance(v, int):
        return 422, "adoptedManifestVersion must be an integer"
    if status["state"] not in STATES or any(c["state"] not in STATES for c in comps):
        return 422, "bad state value"
    names = [c["name"] for c in comps]
    if len(set(names)) != len(names):
        return 422, "duplicate components"
    if dep is not None:
        if sorted(names) != sorted(dep["components"]):
            return 422, "component set mismatch"
    elif not names:
        return 422, "components must be non-empty"
    worst = max((c["state"] for c in comps), key=lambda s: RANK[s]) if comps else None
    if worst is None or status["state"] != worst:
        # equal-rank is impossible for distinct states, so compare by name
        return 422, "overall state must be most severe component state"
    if status["state"] == "failed":
        if not _valid_error(status.get("error")):
            return 422, "failed requires complete error"
        if dep is not None and status["error"]["source"] != dep["name"]:
            return 422, "status error source must be metadata.name"
    for c in comps:
        if c["state"] == "failed":
            if not _valid_error(c.get("error")):
                return 422, "failed component requires complete error"
            if c["error"]["source"] != c["name"]:
                return 422, "component error source must be its name"
    return None, ""


class ReportStore:
    def __init__(self):
        self._lock = threading.Lock()
        self._data = {}

    def accept(self, dep_id, body):
        at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        with self._lock:
            ent = self._data.get(dep_id)
            code = 200 if ent else 201
            n = ent["reports"] + 1 if ent else 1
            self._data[dep_id] = {"reports": n, "last": body, "at": at}
            return code

    def snapshot(self):
        with self._lock:
            return json.loads(json.dumps(self._data))


def make_handler(desired, store):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "margo-lite-wfm"

        def log_message(self, fmt, *args):
            sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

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
                pass

        def _json(self, code, obj):
            self._send(code, json.dumps(obj, sort_keys=True).encode("utf-8"), "application/json")

        def _parts(self):
            return [p for p in self.path.split("?", 1)[0].split("/") if p != ""]

        def do_GET(self):
            try:
                parts = self._parts()
                if parts == ["api", "v1", "deployments"]:
                    inm = (self.headers.get("If-None-Match") or "").strip()
                    etag = desired["manifest_etag"]
                    if inm == etag:
                        return self._send(304, b"", None, {"ETag": etag})
                    return self._send(200, desired["manifest_body"], MANIFEST_CT, {"ETag": etag})
                if len(parts) == 5 and parts[:3] == ["api", "v1", "deployments"]:
                    dep = desired["by_id"].get(parts[3])
                    if dep is not None and dep["digest"] == parts[4]:
                        return self._send(200, dep["raw"], "application/yaml",
                                          {"ETag": '"%s"' % dep["digest"]})
                    return self._json(404, {"error": "not found"})
                if parts == ["status"]:
                    return self._json(200, store.snapshot())
                if len(parts) == 5 and parts[:3] == ["api", "v1", "deployments"] or \
                        (len(parts) == 4 and parts[:3] == ["api", "v1", "deployments"] and parts[3] == "status"):
                    return self._json(405, {"error": "method not allowed"})
                return self._json(404, {"error": "not found"})
            except Exception as e:  # noqa: BLE001
                self._json(500, {"error": str(e)})

        def do_POST(self):
            try:
                parts = self._parts()
                if len(parts) == 5 and parts[:3] == ["api", "v1", "deployments"] and parts[4] == "status":
                    pass
                else:
                    return self._json(404, {"error": "not found"})
                try:
                    n = int(self.headers.get("Content-Length") or 0)
                except ValueError:
                    n = 0
                raw = self.rfile.read(n) if n > 0 else b""
                path_id = parts[3]
                try:
                    body = json.loads(raw.decode("utf-8"))
                except (ValueError, UnicodeDecodeError):
                    return self._json(400, {"error": "invalid JSON"})
                code, msg = validate_status_report(path_id, body, desired)
                if code is not None:
                    return self._json(code, {"error": msg})
                return self._json(store.accept(path_id, body), {"accepted": True})
            except Exception as e:  # noqa: BLE001
                self._json(500, {"error": str(e)})

    return Handler


def main():
    host, port, directory = parse_args(sys.argv[1:], os.environ)
    try:
        desired = load_desired_state(directory)
    except (OSError, ValueError, KeyError) as e:
        sys.stderr.write("wfm: cannot load desired state from %s: %s\n" % (directory, e))
        return 1
    ThreadingHTTPServer.allow_reuse_address = True
    ThreadingHTTPServer.daemon_threads = True
    srv = ThreadingHTTPServer((host, port), make_handler(desired, ReportStore()))
    sys.stderr.write("wfm: serving %s on %s:%d\n" % (directory, host, port))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
