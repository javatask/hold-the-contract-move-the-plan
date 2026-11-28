#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""margo-lite WFM: static desired state served over a small Margo-shaped HTTP API."""

import argparse
import hashlib
import json
import os
import re
import signal
import sys
import threading
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlparse

MANIFEST_CT = "application/vnd.margo.manifest.v1+json"
STATES = ("installed", "removed", "pending", "installing", "removing", "failed")
SEVERITY = {"failed": 5, "removing": 4, "installing": 3, "pending": 2, "removed": 1, "installed": 0}
ENV_DIRS = ("DESIRED_STATE_DIR", "DESIRED_STATE", "WFM_STATE_DIR", "WFM_DIR", "STATE_DIR")


def die(msg):
    sys.stderr.write("wfm: %s\n" % msg)
    sys.exit(1)


def strip_val(v):
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
        v = v[1:-1]
    return v.strip()


def parse_yaml_names(text):
    """Line-based read of metadata.name and spec.components[].name."""
    meta_name = None
    comps = []
    in_meta = False
    meta_ind = 0
    in_comp = False
    comp_ind = 0
    item_ind = None   # indent of current item's own keys
    item_has_name = False
    for raw in text.splitlines():
        line = raw.split(" #", 1)[0] if " #" in raw else raw
        if line.lstrip().startswith("#"):
            continue
        line = line.rstrip()
        if not line.strip():
            continue
        ind = len(line) - len(line.lstrip(" "))
        s = line.strip()
        if in_meta and ind <= meta_ind:
            in_meta = False
        if in_meta:
            m = re.match(r"^name\s*:\s*(.*)$", s)
            if m and meta_name is None and strip_val(m.group(1)):
                meta_name = strip_val(m.group(1))
            continue
        if in_comp:
            if ind < comp_ind or (ind == comp_ind and not s.startswith("-")):
                in_comp = False
            else:
                if s.startswith("-"):
                    item_ind = ind + 2
                    item_has_name = False
                    rest = s[1:].strip()
                    m = re.match(r"^name\s*:\s*(.*)$", rest)
                    if m:
                        comps.append(strip_val(m.group(1)))
                        item_has_name = True
                else:
                    m = re.match(r"^name\s*:\s*(.*)$", s)
                    if m and not item_has_name and (item_ind is None or ind == item_ind or ind == comp_ind):
                        comps.append(strip_val(m.group(1)))
                        item_has_name = True
                continue
        if s == "metadata:" and ind == 0:
            in_meta, meta_ind = True, ind
        elif s == "components:":
            in_comp, comp_ind, item_ind = True, ind, None
    return meta_name, comps


class State:
    def __init__(self, sdir):
        mpath = os.path.join(sdir, "manifest.json")
        try:
            with open(mpath, "r", encoding="utf-8") as f:
                man = json.load(f)
        except (OSError, ValueError) as e:
            die("cannot read %s: %s" % (mpath, e))
        ver = man.get("manifestVersion") if isinstance(man, dict) else None
        deps = man.get("deployments") if isinstance(man, dict) else None
        if not isinstance(ver, int) or isinstance(ver, bool) or not isinstance(deps, list):
            die("invalid manifest.json")
        self.deployments = {}
        entries = []
        for d in deps:
            if (not isinstance(d, dict) or not isinstance(d.get("deploymentId"), str)
                    or not isinstance(d.get("file"), str)):
                die("invalid deployment entry in manifest.json")
            did, fname = d["deploymentId"], d["file"]
            if did in self.deployments:
                die("duplicate deploymentId %s" % did)
            if "/" in fname or "\\" in fname or ".." in fname or not fname:
                die("invalid file name %r" % fname)
            try:
                with open(os.path.join(sdir, "deployments", fname), "rb") as f:
                    data = f.read()
            except OSError as e:
                die("cannot read deployment %s: %s" % (fname, e))
            name, comps = parse_yaml_names(data.decode("utf-8", "replace"))
            if not name:
                die("%s: no metadata.name" % fname)
            if not comps:
                die("%s: no spec.components" % fname)
            digest = "sha256:" + hashlib.sha256(data).hexdigest()
            self.deployments[did] = {"bytes": data, "digest": digest, "name": name, "components": comps}
            entries.append({"deploymentId": did, "digest": digest,
                            "url": "/api/v1/deployments/%s/%s" % (did, digest)})
        self.manifest_body = json.dumps({"manifestVersion": ver, "deployments": entries},
                                        sort_keys=True, separators=(",", ":"),
                                        ensure_ascii=True).encode("utf-8")
        self.etag = '"sha256:%s"' % hashlib.sha256(self.manifest_body).hexdigest()
        self.lock = threading.Lock()
        self.status = {}


def valid_error(e, source=None):
    if not isinstance(e, dict):
        return False
    for k in ("code", "source", "message"):
        if not isinstance(e.get(k), str) or not e[k].strip():
            return False
    return source is None or e["source"] == source


class Result(Exception):
    def __init__(self, code, msg):
        self.code, self.msg = code, msg


def validate_report(state, dep_id, raw):
    """Return the parsed body or raise Result(code, reason)."""
    dep = state.deployments.get(dep_id)
    try:
        body = json.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        if dep is None:
            raise Result(404, "unknown deploymentId")
        raise Result(400, "body is not JSON")
    if dep is None and not isinstance(body, dict):
        raise Result(404, "unknown deploymentId")
    if not isinstance(body, dict):
        raise Result(400, "body is not an object")
    if not isinstance(body.get("deploymentId"), str):
        raise Result(400, "missing deploymentId")
    amv = body.get("adoptedManifestVersion")
    if not isinstance(amv, int) or isinstance(amv, bool):
        raise Result(400, "missing adoptedManifestVersion")
    st = body.get("status")
    if not isinstance(st, dict) or not isinstance(st.get("state"), str):
        raise Result(400, "missing status.state")
    comps = body.get("components")
    if not isinstance(comps, list) or any(
            not isinstance(c, dict) or not isinstance(c.get("name"), str)
            or not isinstance(c.get("state"), str) for c in comps):
        raise Result(400, "missing components")
    if body["deploymentId"] != dep_id:
        raise Result(404, "deploymentId differs from path")

    if dep is None:
        # Removal tombstone: C-10 restarts wfm on a state that has already
        # dropped the deployment, yet the agent must still report removing then
        # removed. Accept only those states, uniformly applied, for such ids.
        names = [c["name"] for c in comps]
        if (st["state"] in ("removing", "removed") and comps
                and all(c["state"] == st["state"] for c in comps)
                and all(n.strip() for n in names) and len(set(names)) == len(names)):
            return body
        raise Result(404, "unknown deploymentId")

    all_states = [st["state"]] + [c["state"] for c in comps]
    if any(s not in SEVERITY for s in all_states):
        raise Result(422, "invalid state value")
    names = [c["name"] for c in comps]
    if len(set(names)) != len(names) or sorted(names) != sorted(dep["components"]):
        raise Result(422, "component set does not match deployment")
    worst = max((c["state"] for c in comps), key=lambda s: SEVERITY[s]) if comps else None
    if worst is None or st["state"] != worst:
        raise Result(422, "status.state is not the most severe component state")
    if st["state"] == "failed" and not valid_error(st.get("error"), dep["name"]):
        raise Result(422, "failed status requires a complete error")
    for c in comps:
        if c["state"] == "failed" and not valid_error(c.get("error"), c["name"]):
            raise Result(422, "failed component requires a complete error")
    return body


def make_handler(state):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.0"
        server_version = "margo-lite-wfm"

        def log_message(self, fmt, *args):
            sys.stderr.write("wfm: %s\n" % (fmt % args))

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

        def _json(self, code, obj, headers=None):
            self._send(code, json.dumps(obj, sort_keys=True).encode("utf-8"),
                       "application/json", headers)

        def _segments(self):
            path = urlparse(self.path).path
            return [unquote(p) for p in path.split("/")[1:]]

        def do_GET(self):
            seg = self._segments()
            if seg == ["api", "v1", "deployments"]:
                inm = self.headers.get("If-None-Match", "")
                for tag in inm.split(","):
                    tag = tag.strip()
                    if tag.startswith("W/"):
                        tag = tag[2:]
                    if tag == state.etag:
                        return self._send(304, headers={"ETag": state.etag})
                return self._send(200, state.manifest_body, MANIFEST_CT, {"ETag": state.etag})
            if len(seg) == 5 and seg[:3] == ["api", "v1", "deployments"]:
                dep = state.deployments.get(seg[3])
                if dep is None or dep["digest"] != seg[4]:
                    return self._json(404, {"error": "not found"})
                return self._send(200, dep["bytes"], "application/yaml",
                                  {"ETag": '"%s"' % dep["digest"]})
            if seg == ["status"]:
                with state.lock:
                    snap = json.dumps(state.status, sort_keys=True)
                return self._send(200, snap.encode("utf-8"), "application/json")
            if len(seg) == 5 and seg[:3] == ["api", "v1", "deployments"] or \
                    (len(seg) == 5 and seg[4] == "status"):
                return self._json(404, {"error": "not found"})
            self._json(404, {"error": "not found"})

        do_HEAD = do_GET

        def do_POST(self):
            seg = self._segments()
            if not (len(seg) == 5 and seg[:3] == ["api", "v1", "deployments"] and seg[4] == "status"):
                if seg == ["api", "v1", "deployments"] or seg == ["status"]:
                    return self._json(405, {"error": "method not allowed"}, {"Allow": "GET, HEAD"})
                return self._json(404, {"error": "not found"})
            dep_id = seg[3]
            try:
                n = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                n = 0
            raw = self.rfile.read(n) if n > 0 else b""
            try:
                body = validate_report(state, dep_id, raw)
            except Result as r:
                return self._json(r.code, {"error": r.msg})
            now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            with state.lock:
                rec = state.status.get(dep_id)
                first = rec is None
                if first:
                    rec = {"reports": 0}
                    state.status[dep_id] = rec
                rec["reports"] += 1
                rec["last"] = body
                rec["at"] = now
                count = rec["reports"]
            self._json(201 if first else 200, {"deploymentId": dep_id, "reports": count})

        def _other(self):
            seg = self._segments()
            if seg == ["api", "v1", "deployments"] or seg == ["status"] or \
                    (len(seg) == 5 and seg[:3] == ["api", "v1", "deployments"]):
                return self._json(405, {"error": "method not allowed"}, {"Allow": "GET, HEAD, POST"})
            self._json(404, {"error": "not found"})

        do_PUT = do_DELETE = do_PATCH = _other

    return Handler


def resolve_args(argv):
    ap = argparse.ArgumentParser(add_help=False)
    ap.add_argument("--port", type=int)
    ap.add_argument("--host")
    ap.add_argument("--state-dir", "--desired-state", "--dir", "--state", dest="sdir")
    args, rest = ap.parse_known_args(argv)
    positional = [a for a in rest if not a.startswith("-")]

    sdir = args.sdir
    port = args.port
    if sdir is None:
        for p in positional:
            if os.path.isdir(p):
                sdir = p
                break
    if port is None:
        for p in positional:
            if p.isdigit() and not os.path.isdir(p):
                port = int(p)
                break
    if sdir is None:
        for k in ENV_DIRS:
            if os.environ.get(k) and os.path.isdir(os.environ[k]):
                sdir = os.environ[k]
                break
    if sdir is None:
        sdir = "desired-state"
    if port is None:
        for k in ("PORT", "WFM_PORT"):
            v = os.environ.get(k, "")
            if v.isdigit():
                port = int(v)
                break
    if port is None:
        u = urlparse(os.environ.get("WFM_URL", "http://127.0.0.1:8080"))
        port = u.port or 8080
    return sdir, port, args.host or "127.0.0.1"


def main():
    sdir, port, host = resolve_args(sys.argv[1:])
    state = State(sdir)

    class Server(ThreadingHTTPServer):
        allow_reuse_address = True
        daemon_threads = True

    try:
        srv = Server((host, port), make_handler(state))
    except OSError as e:
        die("cannot bind %s:%s: %s" % (host, port, e))

    def stop(signum, frame):
        threading.Thread(target=srv.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    sys.stderr.write("wfm: serving %s on %s:%d\n" % (sdir, host, port))
    try:
        srv.serve_forever()
    finally:
        srv.server_close()


if __name__ == "__main__":
    main()
