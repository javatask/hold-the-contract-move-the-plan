#!/usr/bin/env python3
"""margo-lite fleet manager (static desired state). Python 3.9+ stdlib only."""
import hashlib
import json
import os
import re
import sys
import threading
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATES = ("pending", "installing", "installed", "removing", "removed", "failed")
SEVERITY = {"failed": 5, "removing": 4, "installing": 3, "pending": 2,
            "removed": 1, "installed": 0}
MANIFEST_CT = "application/vnd.margo.manifest.v1+json"
LOCK = threading.Lock()


def parse_yaml_names(text):
    """Line-based read of metadata.name and spec.components[].name."""
    meta, comps = None, []
    section, in_comps = None, False
    for raw in text.splitlines():
        line = raw.split(" #")[0].rstrip()
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip())
        s = line.strip()
        if indent == 0:
            section = s.rstrip(":") if s.endswith(":") else None
            in_comps = False
            continue
        if section == "metadata" and indent > 0 and meta is None:
            m = re.match(r"name:\s*(.+)$", s)
            if m:
                meta = m.group(1).strip().strip("'\"")
        elif section == "spec":
            if re.match(r"components:\s*$", s):
                in_comps = True
                comp_indent = indent
                continue
            if in_comps:
                if indent <= comp_indent and not s.startswith("-"):
                    in_comps = False
                    continue
                m = re.match(r"-\s*name:\s*(.+)$", s)
                if m:
                    comps.append(m.group(1).strip().strip("'\""))
    return meta or "", comps


class State:
    def __init__(self, sdir):
        with open(os.path.join(sdir, "manifest.json"), "rb") as f:
            man = json.loads(f.read().decode("utf-8"))
        self.version = man["manifestVersion"]
        self.deps = {}  # id -> dict(digest, data, name, components)
        entries = []
        for d in man["deployments"]:
            with open(os.path.join(sdir, "deployments", d["file"]), "rb") as f:
                data = f.read()
            name, comps = parse_yaml_names(data.decode("utf-8", "replace"))
            digest = "sha256:" + hashlib.sha256(data).hexdigest()
            self.deps[d["deploymentId"]] = {"digest": digest, "data": data,
                                            "name": name, "components": comps}
            entries.append({"deploymentId": d["deploymentId"], "digest": digest,
                            "url": "/api/v1/deployments/%s/%s" % (d["deploymentId"], digest)})
        entries.sort(key=lambda e: e["deploymentId"])
        self.body = json.dumps({"manifestVersion": self.version, "deployments": entries},
                               sort_keys=True, separators=(",", ":")).encode("utf-8")
        self.etag = '"sha256:%s"' % hashlib.sha256(self.body).hexdigest()
        self.status = {}


def nonempty_str(v):
    return isinstance(v, str) and v != ""


def valid_error(e):
    return isinstance(e, dict) and all(nonempty_str(e.get(k)) for k in ("code", "source", "message"))


def validate(st, dep_id, body):
    """Return (code, msg). code 0 = OK."""
    removal = dep_id not in st.deps
    status = body["status"]
    if not isinstance(status, dict) or not isinstance(body["components"], list):
        return 400, "bad types"
    if not isinstance(body["adoptedManifestVersion"], int) or isinstance(body["adoptedManifestVersion"], bool):
        return 400, "bad adoptedManifestVersion"
    state = status.get("state")
    if not isinstance(state, str):
        return 400, "missing status.state"
    if state not in STATES:
        return 422, "bad state"
    if removal and state not in ("removing", "removed"):
        return 404, "unknown deployment"
    names, comp_states = [], []
    for c in body["components"]:
        if not isinstance(c, dict) or not isinstance(c.get("name"), str) or "state" not in c:
            return 400, "bad component"
        if c["state"] not in STATES:
            return 422, "bad component state"
        names.append(c["name"])
        comp_states.append(c["state"])
    if removal:
        if not names or len(set(names)) != len(names) or not all(names):
            return 422, "bad component list"
    elif sorted(names) != sorted(st.deps[dep_id]["components"]):
        return 422, "wrong component set"
    for c in body["components"]:
        if c["state"] == "failed":
            e = c.get("error")
            if not valid_error(e):
                return 422, "component failed without error"
            if e["source"] != c["name"]:
                return 422, "component error source"
    if comp_states:
        want = max(comp_states, key=lambda s: SEVERITY[s])
        if state != want:
            return 422, "wrong precedence"
    if state == "failed":
        e = status.get("error")
        if not valid_error(e):
            return 422, "failed without error"
        if not removal and e["source"] != st.deps[dep_id]["name"]:
            return 422, "error source"
    return 0, ""


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "margo-lite-wfm"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))

    def _send(self, code, body=b"", ctype=None, headers=None):
        self.send_response(code)
        if ctype:
            self.send_header("Content-Type", ctype)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body and self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, code, obj):
        self._send(code, json.dumps(obj, sort_keys=True).encode("utf-8"), "application/json")

    def do_GET(self):
        st = self.server.state
        path = self.path.split("?")[0]
        if path == "/api/v1/deployments":
            inm = self.headers.get("If-None-Match")
            if inm is not None and (inm.strip() == st.etag or
                                    st.etag in [t.strip() for t in inm.split(",")]):
                return self._send(304, b"", None, {"ETag": st.etag})
            return self._send(200, st.body, MANIFEST_CT, {"ETag": st.etag})
        m = re.fullmatch(r"/api/v1/deployments/([^/]+)/([^/]+)", path)
        if m:
            d = st.deps.get(m.group(1))
            if d is None or d["digest"] != m.group(2):
                return self._json(404, {"error": "not found"})
            return self._send(200, d["data"], "application/yaml", {"ETag": '"%s"' % d["digest"]})
        if path == "/status":
            with LOCK:
                return self._json(200, st.status)
        self._json(404, {"error": "not found"})

    def do_POST(self):
        st = self.server.state
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            n = 0
        raw = self.rfile.read(n) if n > 0 else b""
        m = re.fullmatch(r"/api/v1/deployments/([^/]+)/status", self.path.split("?")[0])
        if not m:
            return self._json(404, {"error": "not found"})
        dep_id = m.group(1)
        try:
            body = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return self._json(400, {"error": "invalid JSON"})
        if not isinstance(body, dict) or any(
                k not in body for k in ("deploymentId", "adoptedManifestVersion", "status", "components")):
            return self._json(400, {"error": "missing required field"})
        if body["deploymentId"] != dep_id:
            return self._json(404, {"error": "deploymentId mismatch"})
        if not isinstance(body["status"], dict) or "state" not in body["status"]:
            return self._json(400, {"error": "missing status.state"})
        code, msg = validate(st, dep_id, body)
        if code:
            return self._json(code, {"error": msg})
        with LOCK:
            prev = st.status.get(dep_id)
            st.status[dep_id] = {
                "reports": (prev["reports"] if prev else 0) + 1,
                "last": body,
                "at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            }
        self._json(200 if prev else 201, {"status": "accepted"})


def main(argv):
    port = None
    sdir = None
    flags_port = ("--port", "-p")
    flags_dir = ("--state-dir", "--desired-state", "--dir", "--state")
    i = 0
    while i < len(argv):
        a = argv[i]
        if "=" in a and a.startswith("--"):
            k, v = a.split("=", 1)
            argv[i:i + 1] = [k, v]
            continue
        if a in flags_port and i + 1 < len(argv):
            port = argv[i + 1]
            i += 2
        elif a in flags_dir and i + 1 < len(argv):
            sdir = argv[i + 1]
            i += 2
        elif not a.startswith("-"):
            if a.isdigit():
                port = port or a
            else:
                sdir = sdir or a
            i += 1
        else:
            i += 1
    if port is None:
        port = os.environ.get("WFM_PORT") or os.environ.get("PORT")
    if port is None:
        m = re.search(r":(\d+)/?$", os.environ.get("WFM_URL", ""))
        port = m.group(1) if m else "8080"
    if sdir is None:
        for k in ("WFM_STATE_DIR", "STATE_DIR", "DESIRED_STATE_DIR", "DESIRED_STATE", "WFM_DIR"):
            if os.environ.get(k):
                sdir = os.environ[k]
                break
    sdir = sdir or "desired-state"
    state = State(sdir)
    ThreadingHTTPServer.allow_reuse_address = True
    ThreadingHTTPServer.daemon_threads = True
    srv = ThreadingHTTPServer(("127.0.0.1", int(port)), Handler)
    srv.state = state
    sys.stderr.write("wfm listening on 127.0.0.1:%s state=%s\n" % (port, sdir))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main(sys.argv[1:])
