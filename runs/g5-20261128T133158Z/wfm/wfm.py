#!/usr/bin/env python3
"""margo-lite fleet manager: static desired state served over HTTP (stdlib only)."""
import argparse
import hashlib
import json
import os
import re
import sys
import threading
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MANIFEST_CT = "application/vnd.margo.manifest.v1+json"
STATES = ("pending", "installing", "installed", "removing", "removed", "failed")
SEVERITY = {"installed": 0, "removed": 1, "pending": 2, "installing": 3,
            "removing": 4, "failed": 5}

LOCK = threading.Lock()
REPORTS = {}  # deploymentId -> {"reports", "last", "at"}
STATE = {}    # filled by load_state


def load_state(d):
    with open(os.path.join(d, "manifest.json"), "rb") as f:
        man = json.loads(f.read().decode("utf-8"))
    deps = {}
    for e in man.get("deployments", []):
        with open(os.path.join(d, "deployments", e["file"]), "rb") as f:
            data = f.read()
        name, comps, in_comps = None, [], False
        in_meta = False
        for line in data.decode("utf-8", "replace").splitlines():
            if re.match(r"^metadata:\s*$", line):
                in_meta, in_comps = True, False
                continue
            if in_meta:
                m = re.match(r"^\s+name:\s*(\S.*?)\s*$", line)
                if m and name is None:
                    name = m.group(1).strip("'\"")
                if re.match(r"^\S", line):
                    in_meta = False
            if re.match(r"^\s+components:\s*$", line):
                in_comps = True
                continue
            if in_comps:
                m = re.match(r"^\s+-\s+name:\s*(\S.*?)\s*$", line)
                if m:
                    comps.append(m.group(1).strip("'\""))
                elif line.strip() and not re.match(r"^\s+-\s", line) \
                        and not re.match(r"^\s{4,}\S", line):
                    in_comps = False
        deps[e["deploymentId"]] = {
            "digest": "sha256:" + hashlib.sha256(data).hexdigest(),
            "yaml": data, "name": name or "", "components": comps}
    items = [{"deploymentId": i, "digest": v["digest"],
              "url": "/api/v1/deployments/%s/%s" % (i, v["digest"])}
             for i, v in sorted(deps.items())]
    body = json.dumps({"manifestVersion": man["manifestVersion"],
                       "deployments": items},
                      sort_keys=True, separators=(",", ":")).encode("utf-8")
    STATE.update(deps=deps, body=body,
                 etag='"sha256:%s"' % hashlib.sha256(body).hexdigest())


def nonempty_str(v):
    return isinstance(v, str) and v.strip() != ""


def valid_error(err):
    return (isinstance(err, dict) and nonempty_str(err.get("code"))
            and nonempty_str(err.get("source")) and nonempty_str(err.get("message")))


def validate(dep_id, body):
    """Return (code, message). code is 0 when the body is accepted."""
    path_dep = STATE["deps"].get(dep_id)
    st = body["status"]
    if not isinstance(st.get("state"), str):
        return 422, "bad state"
    if st["state"] not in STATES:
        return 422, "bad state"
    comps = body["components"]
    names = []
    for c in comps:
        if not isinstance(c, dict) or not nonempty_str(c.get("name")) \
                or c.get("state") not in STATES:
            return 422, "bad component"
        names.append(c["name"])
    if path_dep is not None:
        if sorted(names) != sorted(path_dep["components"]) or len(set(names)) != len(names):
            return 422, "wrong component set"
    else:
        if not names or len(set(names)) != len(names):
            return 422, "bad component set"
        if st["state"] not in ("removing", "removed"):
            return 422, "bad state"
    top = max((c["state"] for c in comps), key=lambda s: SEVERITY[s])
    if st["state"] != top:
        return 422, "wrong precedence"
    for c in comps:
        if c["state"] == "failed":
            e = c.get("error")
            if not valid_error(e):
                return 422, "component failed without error"
            if path_dep is not None and e["source"] != c["name"]:
                return 422, "component error source"
    if st["state"] == "failed":
        e = st.get("error")
        if not valid_error(e):
            return 422, "failed without error"
        if path_dep is not None and path_dep["name"] and e["source"] != path_dep["name"]:
            return 422, "status error source"
    return 0, ""


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "margo-lite-wfm"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))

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
        self.send(code, json.dumps(obj, sort_keys=True).encode("utf-8"),
                  "application/json")

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/api/v1/deployments":
            etag = STATE["etag"]
            inm = self.headers.get("If-None-Match")
            if inm is not None and (inm.strip() == etag or
                                    etag in [t.strip() for t in inm.split(",")]):
                return self.send(304, headers={"ETag": etag})
            return self.send(200, STATE["body"], MANIFEST_CT, {"ETag": etag})
        m = re.fullmatch(r"/api/v1/deployments/([^/]+)/([^/]+)", path)
        if m:
            dep = STATE["deps"].get(m.group(1))
            if dep is None or dep["digest"] != m.group(2):
                return self.send_json(404, {"error": "not found"})
            return self.send(200, dep["yaml"], "application/yaml",
                             {"ETag": '"%s"' % dep["digest"]})
        if path == "/status":
            with LOCK:
                return self.send_json(200, REPORTS)
        self.send_json(404, {"error": "not found"})

    do_HEAD = do_GET

    def do_POST(self):
        path = self.path.split("?", 1)[0]
        m = re.fullmatch(r"/api/v1/deployments/([^/]+)/status", path)
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n > 0 else b""
        if not m:
            return self.send_json(404, {"error": "not found"})
        dep_id = m.group(1)
        try:
            body = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            return self.send_json(400, {"error": "invalid JSON"})
        if (not isinstance(body, dict)
                or not isinstance(body.get("deploymentId"), str)
                or not isinstance(body.get("adoptedManifestVersion"), int)
                or isinstance(body.get("adoptedManifestVersion"), bool)
                or not isinstance(body.get("status"), dict)
                or "state" not in body["status"]
                or not isinstance(body.get("components"), list)):
            return self.send_json(400, {"error": "missing required field"})
        known = dep_id in STATE["deps"]
        removal = (body["deploymentId"] == dep_id
                   and body["status"].get("state") in ("removing", "removed"))
        if body["deploymentId"] != dep_id or (not known and not removal):
            return self.send_json(404, {"error": "unknown deployment"})
        code, msg = validate(dep_id, body)
        if code:
            return self.send_json(code, {"error": msg})
        at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        with LOCK:
            rec = REPORTS.get(dep_id)
            first = rec is None
            REPORTS[dep_id] = {"reports": (0 if first else rec["reports"]) + 1,
                               "last": body, "at": at}
        self.send_json(201 if first else 200, {"status": "accepted"})


def main():
    ap = argparse.ArgumentParser(add_help=True)
    ap.add_argument("--port", type=int)
    for opt in ("--state-dir", "--desired-state", "--dir", "--state"):
        ap.add_argument(opt, dest="dirs", action="append")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("pos", nargs="*")
    args, _ = ap.parse_known_args()
    port, d = args.port, (args.dirs[-1] if args.dirs else None)
    for p in args.pos:
        if p.isdigit() and port is None and d is not None:
            port = int(p)
        elif os.path.isdir(p) and d is None:
            d = p
        elif p.isdigit() and port is None:
            port = int(p)
    env = os.environ
    if port is None:
        for k in ("WFM_PORT", "PORT"):
            if env.get(k, "").isdigit():
                port = int(env[k])
                break
    if port is None:
        m = re.search(r":(\d+)/?$", env.get("WFM_URL", ""))
        port = int(m.group(1)) if m else 8080
    if d is None:
        for k in ("WFM_STATE_DIR", "WFM_DIR", "DESIRED_STATE_DIR",
                  "DESIRED_STATE", "STATE_DIR"):
            if env.get(k):
                d = env[k]
                break
    if d is None:
        d = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                         "desired-state")
    load_state(d)
    srv = ThreadingHTTPServer((args.host, port), Handler)
    srv.daemon_threads = True
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
