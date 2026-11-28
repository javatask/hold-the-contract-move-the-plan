#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""margo-lite WFM: static desired-state HTTP server (Python stdlib only)."""
import argparse
import hashlib
import json
import os
import re
import threading
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATES = ("pending", "installing", "installed", "removing", "removed", "failed")
# higher number = more severe
SEVERITY = {"installed": 0, "removed": 1, "pending": 2, "installing": 3, "removing": 4, "failed": 5}
MANIFEST_CT = "application/vnd.margo.manifest.v1+json"
DIGEST_RE = re.compile(r"^sha256:[0-9a-f]{64}$")


def parse_yaml_names(text):
    """Line-based extraction of metadata.name and spec.components[].name."""
    meta_name = None
    comps = []
    section = None  # "metadata" | "components" | None
    comp_indent = 0
    for raw in text.splitlines():
        line = raw.split("#", 1)[0].rstrip()
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip(" "))
        s = line.strip()
        if indent == 0:
            section = "metadata" if s == "metadata:" else None
            continue
        if section == "metadata" and meta_name is None:
            m = re.match(r"^name\s*:\s*(.+)$", s)
            if m and indent > 0:
                meta_name = m.group(1).strip().strip("\"'")
                continue
        if s == "components:":
            section = "components"
            comp_indent = indent
            continue
        if section == "components":
            if indent < comp_indent or (indent == comp_indent and not s.startswith("-")):
                section = None
                continue
            m = re.match(r"^-\s+name\s*:\s*(.+)$", s)
            if m:
                comps.append(m.group(1).strip().strip("\"'"))
    return meta_name, comps


class State:
    def __init__(self, state_dir):
        with open(os.path.join(state_dir, "manifest.json"), encoding="utf-8") as f:
            man = json.load(f)
        self.version = man["manifestVersion"]
        self.deps = {}
        entries = []
        for d in man.get("deployments", []):
            with open(os.path.join(state_dir, "deployments", d["file"]), "rb") as f:
                data = f.read()
            digest = "sha256:" + hashlib.sha256(data).hexdigest()
            name, comps = parse_yaml_names(data.decode("utf-8"))
            did = d["deploymentId"]
            self.deps[did] = {"data": data, "digest": digest, "name": name, "components": comps}
            entries.append({"deploymentId": did, "digest": digest,
                            "url": "/api/v1/deployments/%s/%s" % (did, digest)})
        self.manifest_body = json.dumps(
            {"manifestVersion": self.version, "deployments": entries},
            sort_keys=True, separators=(",", ":")).encode("utf-8")
        self.etag = '"sha256:%s"' % hashlib.sha256(self.manifest_body).hexdigest()
        self.reports = {}
        self.lock = threading.Lock()


def valid_error(e):
    return (isinstance(e, dict) and all(isinstance(e.get(k), str) and e.get(k)
                                        for k in ("code", "source", "message")))


class Bad(Exception):
    def __init__(self, code, msg):
        Exception.__init__(self, msg)
        self.code = code
        self.msg = msg


def validate_report(state, dep_id, body):
    """Returns nothing, raises Bad(400|404|422)."""
    if not isinstance(body, dict):
        raise Bad(400, "body must be a JSON object")
    for k in ("deploymentId", "adoptedManifestVersion", "status", "components"):
        if k not in body:
            raise Bad(400, "missing field " + k)
    if not isinstance(body["deploymentId"], str):
        raise Bad(400, "deploymentId must be a string")
    v = body["adoptedManifestVersion"]
    if not isinstance(v, int) or isinstance(v, bool):
        raise Bad(400, "adoptedManifestVersion must be an integer")
    st = body["status"]
    if not isinstance(st, dict) or "state" not in st:
        raise Bad(400, "status.state missing")
    comps = body["components"]
    if not isinstance(comps, list):
        raise Bad(400, "components must be a list")
    for c in comps:
        if not isinstance(c, dict) or "name" not in c or "state" not in c:
            raise Bad(400, "component needs name and state")
        if not isinstance(c["name"], str):
            raise Bad(400, "component name must be a string")
    if body["deploymentId"] != dep_id:
        raise Bad(404, "deploymentId differs from path")

    dep = state.deps.get(dep_id)
    if dep is None:
        # Deployment dropped from the manifest: only its teardown may be reported.
        if not comps or not all(c["state"] in ("removing", "removed") for c in comps):
            raise Bad(404, "unknown deployment")
    if not isinstance(st["state"], str) or st["state"] not in STATES:
        raise Bad(422, "bad overall state")
    for c in comps:
        if not isinstance(c["state"], str) or c["state"] not in STATES:
            raise Bad(422, "bad component state")
    names = [c["name"] for c in comps]
    if dep is not None and sorted(names) != sorted(dep["components"]):
        raise Bad(422, "component set does not match deployment")
    if len(set(names)) != len(names) or not names:
        raise Bad(422, "duplicate or empty component set")
    worst = max((c["state"] for c in comps), key=lambda s: SEVERITY[s])
    if st["state"] != worst:
        raise Bad(422, "overall state must be %s" % worst)
    if st["state"] == "failed" and not valid_error(st.get("error")):
        raise Bad(422, "failed status needs a complete error")
    if st["state"] == "failed" and dep is not None and st["error"]["source"] != dep["name"]:
        raise Bad(422, "status.error.source must be metadata.name")
    for c in comps:
        if c["state"] == "failed":
            if not valid_error(c.get("error")):
                raise Bad(422, "failed component needs a complete error")
            if c["error"]["source"] != c["name"]:
                raise Bad(422, "component error.source must be the component name")


class Handler(BaseHTTPRequestHandler):
    server_version = "margo-lite-wfm/1"

    def log_message(self, fmt, *args):
        pass

    def _send(self, code, body=b"", ctype=None, headers=None):
        self.send_response(code)
        if ctype:
            self.send_header("Content-Type", ctype)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        if code != 304:
            self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        if code != 304 and self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, code, obj):
        self._send(code, json.dumps(obj, sort_keys=True).encode("utf-8"), "application/json")

    def do_GET(self):
        st = self.server.state
        path = self.path.split("?", 1)[0]
        if path == "/api/v1/deployments":
            inm = self.headers.get("If-None-Match")
            if inm is not None and st.etag in [t.strip() for t in inm.split(",")]:
                return self._send(304, headers={"ETag": st.etag})
            return self._send(200, st.manifest_body, MANIFEST_CT, {"ETag": st.etag})
        if path == "/status":
            with st.lock:
                return self._json(200, st.reports)
        m = re.match(r"^/api/v1/deployments/([^/]+)/([^/]+)$", path)
        if m and m.group(2) != "status":
            dep = st.deps.get(m.group(1))
            if dep is not None and dep["digest"] == m.group(2):
                return self._send(200, dep["data"], "application/yaml", {"ETag": '"%s"' % dep["digest"]})
        self._json(404, {"error": "not found"})

    def do_POST(self):
        st = self.server.state
        path = self.path.split("?", 1)[0]
        m = re.match(r"^/api/v1/deployments/([^/]+)/status$", path)
        if not m:
            return self._json(404, {"error": "not found"})
        dep_id = m.group(1)
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        raw = self.rfile.read(length) if length > 0 else b""
        try:
            try:
                body = json.loads(raw.decode("utf-8"))
            except (ValueError, UnicodeDecodeError):
                raise Bad(400, "body is not valid JSON")
            # A path id unknown to the manifest is a 404 unless it is a teardown report.
            validate_report(st, dep_id, body)
        except Bad as e:
            return self._json(e.code, {"error": e.msg})
        with st.lock:
            prev = st.reports.get(dep_id)
            st.reports[dep_id] = {
                "reports": (prev["reports"] if prev else 0) + 1,
                "last": body,
                "at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            }
        self._json(200 if prev else 201, {"accepted": True})


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int)
    ap.add_argument("--state-dir")
    args, _ = ap.parse_known_args()
    port = args.port
    if port is None:
        port = int(os.environ.get("WFM_PORT") or os.environ.get("PORT") or 8080)
    sdir = args.state_dir or "desired-state"
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    srv.daemon_threads = True
    srv.state = State(sdir)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
