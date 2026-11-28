#!/usr/bin/env python3
"""margo-lite fleet manager: static desired state, stdlib only."""
import argparse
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
SEVERITY = {"failed": 5, "removing": 4, "installing": 3, "pending": 2,
            "removed": 1, "installed": 0}


def unquote(v):
    v = v.split(" #", 1)[0].strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        v = v[1:-1]
    return v


def parse_yaml_names(data):
    """Line-based extraction of metadata.name and spec.components[].name."""
    name, comps = "", []
    section, in_comps, comp_ind = None, False, 0
    for raw in data.decode("utf-8", "replace").splitlines():
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        ind = len(raw) - len(raw.lstrip(" "))
        s = raw.strip()
        if ind == 0:
            section = s.rstrip(":") if s.endswith(":") else None
            in_comps = False
            continue
        if section == "metadata" and ind > 0 and not name:
            m = re.match(r"^name\s*:\s*(.+)$", s)
            if m:
                name = unquote(m.group(1))
        if section == "spec":
            if re.match(r"^components\s*:\s*$", s):
                in_comps, comp_ind = True, ind
                continue
            if in_comps:
                if ind <= comp_ind and not s.startswith("-"):
                    in_comps = False
                    continue
                m = re.match(r"^-\s+name\s*:\s*(.+)$", s)
                if m:
                    comps.append(unquote(m.group(1)))
    return name, comps


class State:
    def __init__(self, root):
        with open(os.path.join(root, "manifest.json"), encoding="utf-8") as f:
            man = json.load(f)
        self.deps = {}
        entries = []
        for d in man.get("deployments", []):
            with open(os.path.join(root, "deployments", d["file"]), "rb") as f:
                data = f.read()
            digest = "sha256:" + hashlib.sha256(data).hexdigest()
            name, comps = parse_yaml_names(data)
            did = d["deploymentId"]
            self.deps[did] = {"data": data, "digest": digest, "name": name, "comps": comps}
            entries.append({"deploymentId": did, "digest": digest,
                            "url": "/api/v1/deployments/%s/%s" % (did, digest)})
        body = {"manifestVersion": man["manifestVersion"], "deployments": entries}
        self.manifest = json.dumps(body, sort_keys=True, separators=(",", ":"),
                                   ensure_ascii=False).encode("utf-8")
        self.etag = '"sha256:%s"' % hashlib.sha256(self.manifest).hexdigest()
        self.reports = {}
        self.lock = threading.Lock()


def nonempty_str(v):
    return isinstance(v, str) and v != ""


def error_ok(err, source):
    return (isinstance(err, dict) and nonempty_str(err.get("code"))
            and nonempty_str(err.get("message")) and nonempty_str(err.get("source"))
            and (source is None or err["source"] == source))


def validate(body, dep):
    """Return an error string for a 422, or None."""
    st = body["status"]["state"]
    comps = body["components"]
    if st not in STATES:
        return "bad overall state"
    for c in comps:
        if c["state"] not in STATES:
            return "bad component state"
    if dep is not None:
        names = [c["name"] for c in comps]
        if sorted(names) != sorted(dep["comps"]):
            return "component set mismatch"
    if comps:
        top = max((c["state"] for c in comps), key=lambda x: SEVERITY[x])
        if st != top:
            return "overall state is not the most severe component state"
    for c in comps:
        if c["state"] == "failed" and not error_ok(c.get("error"), c["name"]):
            return "component failed without complete error"
    if st == "failed" and not error_ok(body["status"].get("error"),
                                       dep["name"] if dep else None):
        return "failed without complete error"
    return None


class Handler(BaseHTTPRequestHandler):
    server_version = "margo-lite-wfm"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s\n" % (fmt % args))

    def send(self, code, body=b"", ctype=None, headers=None):
        self.send_response(code)
        if ctype:
            self.send_header("Content-Type", ctype)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        if code != 304:
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if code != 304 and self.command != "HEAD":
            self.wfile.write(body)

    def send_json(self, code, obj):
        self.send(code, json.dumps(obj).encode("utf-8"), "application/json")

    def do_GET(self):
        path = urlparse(self.path).path
        st = self.server.state
        if path == "/api/v1/deployments":
            inm = self.headers.get("If-None-Match", "")
            if st.etag in [t.strip() for t in inm.split(",")]:
                return self.send(304, headers={"ETag": st.etag})
            return self.send(200, st.manifest, "application/vnd.margo.manifest.v1+json",
                             {"ETag": st.etag})
        if path == "/status":
            with st.lock:
                return self.send_json(200, st.reports)
        m = re.match(r"^/api/v1/deployments/([^/]+)/([^/]+)$", path)
        if m and m.group(2) != "status":
            dep = st.deps.get(m.group(1))
            if dep and dep["digest"] == m.group(2):
                return self.send(200, dep["data"], "application/yaml",
                                 {"ETag": '"%s"' % dep["digest"]})
        self.send_json(404, {"error": "not found"})

    def do_POST(self):
        st = self.server.state
        m = re.match(r"^/api/v1/deployments/([^/]+)/status$", urlparse(self.path).path)
        if not m:
            return self.send_json(404, {"error": "not found"})
        did = m.group(1)
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        try:
            body = json.loads(raw.decode("utf-8"))
        except ValueError:
            return self.send_json(400, {"error": "malformed JSON"})
        if not self.shape_ok(body):
            return self.send_json(400, {"error": "missing or invalid required field"})
        dep = st.deps.get(did)
        if body["deploymentId"] != did:
            return self.send_json(404, {"error": "deploymentId mismatch"})
        if dep is None:
            # Deployment dropped from desired state: only removal reports are accepted.
            states = [body["status"]["state"]] + [c["state"] for c in body["components"]]
            if not all(s in ("removing", "removed") for s in states):
                return self.send_json(404, {"error": "unknown deployment"})
        err = validate(body, dep)
        if err:
            return self.send_json(422, {"error": err})
        with st.lock:
            rec = st.reports.get(did)
            code = 200 if rec else 201
            st.reports[did] = {
                "reports": (rec["reports"] if rec else 0) + 1,
                "last": body,
                "at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            }
        self.send_json(code, {"status": "accepted"})

    @staticmethod
    def shape_ok(b):
        if not isinstance(b, dict) or not nonempty_str(b.get("deploymentId")):
            return False
        v = b.get("adoptedManifestVersion")
        if isinstance(v, bool) or not isinstance(v, int):
            return False
        s = b.get("status")
        if not isinstance(s, dict) or not isinstance(s.get("state"), str):
            return False
        c = b.get("components")
        if not isinstance(c, list):
            return False
        return all(isinstance(x, dict) and isinstance(x.get("name"), str)
                   and isinstance(x.get("state"), str) for x in c)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=None)
    ap.add_argument("--state-dir", "--desired-state", "--dir", "--state", dest="dir", default=None)
    ap.add_argument("pos", nargs="*")
    a = ap.parse_args()
    root = a.dir or (a.pos[0] if a.pos else None) or os.environ.get("DESIRED_STATE_DIR") \
        or os.environ.get("DESIRED_STATE") or "desired-state"
    port = a.port
    if port is None and len(a.pos) > 1 and a.pos[1].isdigit():
        port = int(a.pos[1])
    if port is None:
        for k in ("WFM_PORT", "PORT"):
            if os.environ.get(k, "").isdigit():
                port = int(os.environ[k])
                break
    if port is None:
        port = urlparse(os.environ.get("WFM_URL", "http://127.0.0.1:8080")).port or 8080
    srv = ThreadingHTTPServer((a.host, port), Handler)
    srv.state = State(root)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
