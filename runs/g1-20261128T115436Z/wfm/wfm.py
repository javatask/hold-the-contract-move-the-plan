#!/usr/bin/env python3
"""margo-lite WFM: static desired-state HTTP server (Python 3.9+ stdlib only)."""
import argparse
import datetime
import hashlib
import json
import os
import re
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MANIFEST_CT = "application/vnd.margo.manifest.v1+json"
STATES = ("pending", "installing", "installed", "removing", "removed", "failed")
SEVERITY = {"failed": 5, "removing": 4, "installing": 3, "pending": 2, "removed": 1, "installed": 0}

LOCK = threading.Lock()
DEPLOYMENTS = {}   # id -> {"yaml": bytes, "digest": str, "name": str, "components": [str]}
MANIFEST_BODY = b""
MANIFEST_ETAG = ""
REPORTS = {}       # id -> {"reports": int, "last": dict, "at": str}


def unquote(v):
    v = v.split(" #", 1)[0].strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        v = v[1:-1]
    return v


def parse_yaml(data):
    """Line-based extraction of metadata.name and spec.components[].name."""
    name, comps = "", []
    section, in_comps, comp_indent = None, False, 0
    for raw in data.decode("utf-8", "replace").splitlines():
        line = raw.rstrip()
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" "))
        s = line.strip()
        if indent == 0:
            section = s.split(":", 1)[0]
            in_comps = False
            continue
        if section == "metadata" and not name:
            m = re.match(r"^name\s*:\s*(.+)$", s)
            if m and indent > 0:
                name = unquote(m.group(1))
        if section == "spec":
            if s == "components:":
                in_comps, comp_indent = True, indent
                continue
            if in_comps:
                if indent <= comp_indent and not s.startswith("-"):
                    in_comps = False
                    continue
                m = re.match(r"^-\s+name\s*:\s*(.+)$", s)
                if m:
                    comps.append(unquote(m.group(1)))
    return name, comps


def load_state(sdir):
    global MANIFEST_BODY, MANIFEST_ETAG
    with open(os.path.join(sdir, "manifest.json"), encoding="utf-8") as f:
        man = json.load(f)
    entries = []
    for d in man.get("deployments", []):
        with open(os.path.join(sdir, "deployments", d["file"]), "rb") as f:
            data = f.read()
        digest = "sha256:" + hashlib.sha256(data).hexdigest()
        name, comps = parse_yaml(data)
        DEPLOYMENTS[d["deploymentId"]] = {"yaml": data, "digest": digest, "name": name, "components": comps}
        entries.append({"deploymentId": d["deploymentId"], "digest": digest,
                        "url": "/api/v1/deployments/%s/%s" % (d["deploymentId"], digest)})
    body = {"manifestVersion": man["manifestVersion"], "deployments": entries}
    MANIFEST_BODY = json.dumps(body, sort_keys=True, separators=(",", ":")).encode("utf-8")
    MANIFEST_ETAG = '"sha256:%s"' % hashlib.sha256(MANIFEST_BODY).hexdigest()


def nonempty_str(v):
    return isinstance(v, str) and v.strip() != ""


def error_ok(err, source=None):
    if not isinstance(err, dict):
        return False
    if not all(nonempty_str(err.get(k)) for k in ("code", "source", "message")):
        return False
    return source is None or err["source"] == source


def validate(path_id, body):
    """Return (http_status, message) for a parsed JSON body; 0 means accepted."""
    if not isinstance(body, dict):
        return 400, "body must be an object"
    dep_id = body.get("deploymentId")
    ver = body.get("adoptedManifestVersion")
    status = body.get("status")
    comps = body.get("components")
    if not isinstance(dep_id, str) or isinstance(ver, bool) or not isinstance(ver, int) \
            or not isinstance(status, dict) or not isinstance(status.get("state"), str) \
            or not isinstance(comps, list):
        return 400, "missing or mistyped required field"
    for c in comps:
        if not isinstance(c, dict) or not isinstance(c.get("name"), str) or not isinstance(c.get("state"), str):
            return 400, "bad component entry"
    if dep_id != path_id:
        return 404, "deploymentId differs from path"
    known = DEPLOYMENTS.get(path_id)
    in_manifest = known is not None
    if not in_manifest and status["state"] not in ("removing", "removed"):
        return 404, "unknown deploymentId"

    names = [c["name"] for c in comps]
    if in_manifest:
        if sorted(names) != sorted(known["components"]):
            return 422, "component set mismatch"
    else:
        if not names or len(set(names)) != len(names) or not all(nonempty_str(n) for n in names):
            return 422, "components must be a non-empty list of distinct names"

    overall = status["state"]
    if overall not in STATES or any(c["state"] not in STATES for c in comps):
        return 422, "invalid state value"
    worst = max((c["state"] for c in comps), key=lambda s: SEVERITY[s]) if comps else overall
    if overall != worst:
        return 422, "overall state is not the most severe component state"
    if overall == "failed":
        if not error_ok(status.get("error"), known["name"] if in_manifest else None):
            return 422, "failed status needs a complete error object"
    for c in comps:
        if c["state"] == "failed" and not error_ok(c.get("error"), c["name"]):
            return 422, "failed component needs a complete error object"
    return 0, ""


class Handler(BaseHTTPRequestHandler):
    server_version = "margo-lite-wfm/1.0"

    def log_message(self, fmt, *args):
        pass

    def _send(self, code, body=b"", ctype=None, etag=None):
        self.send_response(code)
        if ctype:
            self.send_header("Content-Type", ctype)
        if etag:
            self.send_header("ETag", etag)
        if code != 304:
            self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if code != 304 and self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, code, obj):
        self._send(code, json.dumps(obj, sort_keys=True).encode("utf-8"), "application/json")

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/api/v1/deployments":
            inm = self.headers.get("If-None-Match", "")
            if MANIFEST_ETAG in [t.strip() for t in inm.split(",")]:
                return self._send(304, etag=MANIFEST_ETAG)
            return self._send(200, MANIFEST_BODY, MANIFEST_CT, MANIFEST_ETAG)
        if path == "/status":
            with LOCK:
                return self._json(200, REPORTS)
        m = re.match(r"^/api/v1/deployments/([^/]+)/([^/]+)$", path)
        if m and m.group(2) != "status":
            d = DEPLOYMENTS.get(m.group(1))
            if d and d["digest"] == m.group(2):
                return self._send(200, d["yaml"], "application/yaml", '"%s"' % d["digest"])
        self._json(404, {"error": "not found"})

    def do_POST(self):
        m = re.match(r"^/api/v1/deployments/([^/]+)/status$", self.path.split("?", 1)[0])
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length > 0 else b""
        if not m:
            return self._json(404, {"error": "not found"})
        path_id = m.group(1)
        try:
            body = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return self._json(400, {"error": "malformed JSON"})
        code, msg = validate(path_id, body)
        if code:
            return self._json(code, {"error": msg})
        now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        with LOCK:
            first = path_id not in REPORTS
            rec = REPORTS.setdefault(path_id, {"reports": 0})
            rec["reports"] += 1
            rec["last"] = body
            rec["at"] = now
        self._json(201 if first else 200, {"accepted": True})


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int)
    ap.add_argument("--state-dir", "--desired-state", "--dir", "--state", dest="state_dir")
    ap.add_argument("pos", nargs="*")
    ap.add_argument("--host", default="127.0.0.1")
    args = ap.parse_args()
    env = os.environ
    sdir = args.state_dir
    port = args.port
    for p in args.pos:
        if p.isdigit() and port is None:
            port = int(p)
        elif sdir is None:
            sdir = p
    if port is None:
        port = int(env.get("WFM_PORT") or env.get("PORT") or
                   (env.get("WFM_URL", "").rsplit(":", 1)[-1].strip("/") or 8080))
    if sdir is None:
        sdir = env.get("DESIRED_STATE_DIR") or env.get("DESIRED_STATE") or env.get("WFM_STATE_DIR") \
            or env.get("WFM_DIR") or "desired-state"
    load_state(sdir)
    srv = ThreadingHTTPServer((args.host, port), Handler)
    srv.daemon_threads = True
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
