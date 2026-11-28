#!/usr/bin/env python3
"""margo-lite WFM: static desired-state HTTP server (stdlib only)."""
import argparse
import hashlib
import json
import os
import re
import sys
import threading
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATES = ("pending", "installing", "installed", "removing", "removed", "failed")
# higher number = more severe
SEVERITY = {"installed": 0, "removed": 1, "pending": 2, "installing": 3,
            "removing": 4, "failed": 5}
MANIFEST_CT = "application/vnd.margo.manifest.v1+json"


def _unquote(v):
    return v.strip().strip("\"'").strip()


def parse_yaml_names(text):
    """Line-based extraction of metadata.name and spec.components[].name."""
    meta_name = ""
    comps = []
    in_meta = False
    in_c = False
    c_ind = 0
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        ind = len(line) - len(line.lstrip(" "))
        s = line.strip()
        if in_meta and ind == 0:
            in_meta = False
        if in_meta and not meta_name:
            m = re.match(r"^name\s*:\s*(.*)$", s)
            if m:
                meta_name = _unquote(m.group(1))
        if ind == 0 and s == "metadata:":
            in_meta = True
        if in_c and (ind < c_ind or (ind == c_ind and not s.startswith("-"))):
            in_c = False
        if in_c:
            m = re.match(r"^-\s+name\s*:\s*(.*)$", s)
            if m:
                comps.append(_unquote(m.group(1)))
        elif s == "components:":
            in_c = True
            c_ind = ind
    return meta_name, comps


def sha256_hex(b):
    return hashlib.sha256(b).hexdigest()


class State:
    def __init__(self, sdir):
        self.lock = threading.Lock()
        self.reports = {}
        with open(os.path.join(sdir, "manifest.json"), encoding="utf-8") as f:
            man = json.load(f)
        self.version = man["manifestVersion"]
        self.deps = {}
        order = []
        for d in man.get("deployments", []):
            path = os.path.join(sdir, "deployments", d["file"])
            try:
                with open(path, "rb") as f:
                    data = f.read()
            except OSError as e:
                sys.stderr.write("skip %s: %s\n" % (d["file"], e))
                continue
            name, comps = parse_yaml_names(data.decode("utf-8", "replace"))
            did = d["deploymentId"]
            self.deps[did] = {"yaml": data, "digest": "sha256:" + sha256_hex(data),
                              "name": name, "components": comps}
            order.append(did)
        entries = [{"deploymentId": i, "digest": self.deps[i]["digest"],
                    "url": "/api/v1/deployments/%s/%s" % (i, self.deps[i]["digest"])}
                   for i in order]
        self.manifest_body = json.dumps(
            {"manifestVersion": self.version, "deployments": entries},
            sort_keys=True, separators=(",", ":")).encode("utf-8")
        self.etag = '"sha256:%s"' % sha256_hex(self.manifest_body)


def _is_err(e):
    return (isinstance(e, dict) and
            all(isinstance(e.get(k), str) and e.get(k) for k in ("code", "source", "message")))


class Bad(Exception):
    def __init__(self, code):
        self.code = code


def validate_report(st, path_id, body):
    """Return None if acceptable, else raise Bad(code)."""
    if not isinstance(body, dict):
        raise Bad(400)
    bid = body.get("deploymentId")
    ver = body.get("adoptedManifestVersion")
    status = body.get("status")
    comps = body.get("components")
    if (not isinstance(bid, str) or isinstance(ver, bool) or not isinstance(ver, int)
            or not isinstance(status, dict) or "state" not in status
            or not isinstance(comps, list)):
        raise Bad(400)
    for c in comps:
        if not isinstance(c, dict) or "name" not in c or "state" not in c:
            raise Bad(400)
    dep = st.deps.get(path_id)
    if bid != path_id:
        raise Bad(404)
    overall = status["state"]
    if dep is None and overall not in ("removing", "removed"):
        raise Bad(404)
    # semantic checks
    if not isinstance(overall, str) or overall not in STATES:
        raise Bad(422)
    names = []
    for c in comps:
        if not isinstance(c["name"], str) or not c["name"]:
            raise Bad(422)
        if not isinstance(c["state"], str) or c["state"] not in STATES:
            raise Bad(422)
        names.append(c["name"])
    if dep is None:
        if not names or len(set(names)) != len(names):
            raise Bad(422)
    else:
        if sorted(names) != sorted(dep["components"]):
            raise Bad(422)
    worst = max((c["state"] for c in comps), key=lambda s: SEVERITY[s])
    if overall != worst:
        raise Bad(422)
    if overall == "failed":
        err = status.get("error")
        if not _is_err(err):
            raise Bad(422)
        if dep is not None and err["source"] != dep["name"]:
            raise Bad(422)
    for c in comps:
        if c["state"] == "failed":
            err = c.get("error")
            if not _is_err(err) or err["source"] != c["name"]:
                raise Bad(422)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "margo-lite-wfm"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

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
        self._send(code, json.dumps(obj, sort_keys=True).encode("utf-8"),
                   "application/json")

    def do_GET(self):
        st = self.server.st
        path = self.path.split("?", 1)[0]
        if path == "/api/v1/deployments":
            inm = self.headers.get("If-None-Match")
            if inm is not None and st.etag in [t.strip() for t in inm.split(",")]:
                return self._send(304, b"", None, {"ETag": st.etag})
            return self._send(200, st.manifest_body, MANIFEST_CT, {"ETag": st.etag})
        if path == "/status":
            with st.lock:
                out = json.dumps(st.reports, sort_keys=True).encode("utf-8")
            return self._send(200, out, "application/json")
        m = re.match(r"^/api/v1/deployments/([^/]+)/([^/]+)$", path)
        if m and m.group(2) != "status":
            dep = st.deps.get(m.group(1))
            if dep and dep["digest"] == m.group(2):
                return self._send(200, dep["yaml"], "application/yaml",
                                  {"ETag": '"%s"' % dep["digest"]})
        return self._json(404, {"error": "not found"})

    def do_POST(self):
        st = self.server.st
        path = self.path.split("?", 1)[0]
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            n = 0
        raw = self.rfile.read(n) if n > 0 else b""
        m = re.match(r"^/api/v1/deployments/([^/]+)/status$", path)
        if not m:
            return self._json(404, {"error": "not found"})
        pid = m.group(1)
        try:
            try:
                body = json.loads(raw.decode("utf-8"))
            except (ValueError, UnicodeDecodeError):
                raise Bad(400)
            validate_report(st, pid, body)
        except Bad as b:
            return self._json(b.code, {"error": "rejected", "code": b.code})
        with st.lock:
            prev = st.reports.get(pid)
            st.reports[pid] = {
                "reports": (prev["reports"] if prev else 0) + 1,
                "last": body,
                "at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            }
        return self._json(200 if prev else 201, {"ok": True})


def main():
    ap = argparse.ArgumentParser(add_help=True)
    ap.add_argument("--port", type=int)
    ap.add_argument("--host", default="127.0.0.1")
    for f in ("--state-dir", "--desired-state", "--dir", "--state"):
        ap.add_argument(f, dest="sdir_opt")
    ap.add_argument("pos", nargs="*")
    a = ap.parse_args()
    sdir = a.sdir_opt
    port = a.port
    for p in a.pos:  # positional: directory and/or port in any order
        if p.isdigit() and port is None and not os.path.isdir(p):
            port = int(p)
        elif sdir is None:
            sdir = p
    env = os.environ
    if sdir is None:
        for k in ("DESIRED_STATE", "DESIRED_STATE_DIR", "WFM_STATE_DIR", "WFM_DIR", "STATE_DIR"):
            if env.get(k):
                sdir = env[k]
                break
    if sdir is None:
        sdir = "desired-state"
    if port is None:
        for k in ("WFM_PORT", "PORT"):
            if env.get(k, "").isdigit():
                port = int(env[k])
                break
    if port is None:
        m = re.search(r":(\d+)/?$", env.get("WFM_URL", ""))
        port = int(m.group(1)) if m else 8080
    st = State(sdir)
    srv = ThreadingHTTPServer((a.host, port), Handler)
    srv.daemon_threads = True
    srv.st = st
    sys.stderr.write("wfm listening on %s:%d state=%s\n" % (a.host, port, sdir))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
