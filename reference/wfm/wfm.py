# SPDX-License-Identifier: Apache-2.0
"""Static Workload Fleet Manager (margo-lite)."""

import argparse
from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import signal
import sys
import threading
from typing import Any, Dict, FrozenSet, List, Optional, Tuple
from urllib.parse import unquote, urlsplit

MANIFEST_CT = "application/vnd.margo.manifest.v1+json"
STATES = ("failed", "removing", "installing", "pending", "removed", "installed")
PRECEDENCE = {state: idx for idx, state in enumerate(STATES)}


def _parse_scalar(raw: str) -> str:
    val = raw.strip()
    if not val:
        return ""
    if val[0] in ("'", '"'):
        end = val.find(val[0], 1)
        return val[1:end] if end != -1 else val[1:]
    for i, ch in enumerate(val):
        if ch == "#" and (i == 0 or val[i - 1].isspace()):
            return val[:i].rstrip()
    return val


def parse_deployment_yaml(text: str) -> Tuple[str, List[str]]:
    section: Optional[str] = None
    meta_indent = comp_indent = item_indent = prop_indent = None
    meta_name = ""
    components: List[str] = []
    for raw_line in text.splitlines():
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(raw_line) - len(raw_line.lstrip(" "))
        if indent == 0:
            comp_indent = item_indent = prop_indent = None
            if stripped.startswith("metadata:"):
                section, meta_indent = "metadata", None
            elif stripped.startswith("spec:"):
                section = "spec"
            else:
                section = None
            continue
        if section == "metadata":
            if meta_indent is None:
                meta_indent = indent
            if indent == meta_indent and stripped.startswith("name:"):
                meta_name = _parse_scalar(stripped[5:])
            continue
        if section != "spec":
            continue
        if comp_indent is not None and (
            indent < comp_indent
            or (indent == comp_indent and not stripped.startswith("-"))
        ):
            comp_indent = item_indent = prop_indent = None
        if comp_indent is None:
            if stripped == "components:" or stripped.startswith("components: "):
                if _parse_scalar(stripped[11:]) != "[]":
                    comp_indent = indent
            continue
        if item_indent is None and stripped.startswith("-"):
            item_indent = indent
        if item_indent is None:
            continue
        if indent == item_indent and stripped.startswith("-"):
            after = stripped[1:]
            after_s = after.lstrip(" ")
            if after_s:
                prop_indent = indent + 1 + (len(after) - len(after_s))
                if after_s.startswith("name:"):
                    val = _parse_scalar(after_s[5:])
                    if val:
                        components.append(val)
            else:
                prop_indent = None
        elif indent > item_indent:
            if prop_indent is None:
                prop_indent = indent
            if indent == prop_indent and stripped.startswith("name:"):
                val = _parse_scalar(stripped[5:])
                if val:
                    components.append(val)
    if not meta_name:
        raise ValueError("YAML missing metadata.name")
    if not components:
        raise ValueError("YAML missing spec.components[].name")
    return meta_name, components


@dataclass(frozen=True)
class Deployment:
    deployment_id: str
    name: str
    components: FrozenSet[str]
    digest: str
    raw_bytes: bytes


class WfmState:
    def __init__(self, state_dir: Path) -> None:
        raw = json.loads((state_dir / "manifest.json").read_text(encoding="utf-8"))
        self.deployments: Dict[str, Deployment] = {}
        entries: List[Dict[str, str]] = []
        for item in raw["deployments"]:
            dep_id = item["deploymentId"]
            yaml_path = state_dir / "deployments" / item["file"]
            if not yaml_path.is_file():
                yaml_path = state_dir / item["file"]
            raw_bytes = yaml_path.read_bytes()
            digest = f"sha256:{hashlib.sha256(raw_bytes).hexdigest()}"
            meta_name, comp_names = parse_deployment_yaml(raw_bytes.decode("utf-8"))
            self.deployments[dep_id] = Deployment(
                dep_id, meta_name, frozenset(comp_names), digest, raw_bytes
            )
            entries.append(
                {
                    "deploymentId": dep_id,
                    "digest": digest,
                    "url": f"/api/v1/deployments/{dep_id}/{digest}",
                }
            )
        manifest = {"manifestVersion": raw["manifestVersion"], "deployments": entries}
        self.manifest_bytes = json.dumps(
            manifest, sort_keys=True, separators=(",", ":")
        ).encode("utf-8")
        self.manifest_etag = (
            f'"sha256:{hashlib.sha256(self.manifest_bytes).hexdigest()}"'
        )
        self.statuses: Dict[str, Dict[str, Any]] = {}
        self.lock = threading.Lock()


def _valid_error(obj: Dict[str, Any], expected_source: Optional[str]) -> bool:
    err = obj.get("error")
    if not isinstance(err, dict):
        return False
    for key in ("code", "source", "message"):
        val = err.get(key)
        if not isinstance(val, str) or not val.strip():
            return False
    return expected_source is None or err["source"] == expected_source


def validate_status(
    state: WfmState, path_id: str, raw_body: bytes
) -> Tuple[int, Any]:
    try:
        body = json.loads(raw_body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return 400, "invalid JSON"
    if not isinstance(body, dict):
        return 400, "body must be a JSON object"
    dep = state.deployments.get(path_id)
    if dep is None:
        st = body.get("status")
        is_removal = (
            body.get("deploymentId") == path_id
            and isinstance(st, dict)
            and st.get("state") in ("removing", "removed")
        )
        if not is_removal:
            return 404, "unknown deploymentId"
    dep_id = body.get("deploymentId")
    ver = body.get("adoptedManifestVersion")
    status = body.get("status")
    components = body.get("components")
    if (
        not isinstance(dep_id, str)
        or not dep_id
        or isinstance(ver, bool)
        or not isinstance(ver, int)
        or not isinstance(status, dict)
        or not isinstance(status.get("state"), str)
        or not isinstance(components, list)
    ):
        return 400, "missing or invalid required field"
    for comp in components:
        if (
            not isinstance(comp, dict)
            or not isinstance(comp.get("name"), str)
            or not comp["name"]
            or not isinstance(comp.get("state"), str)
        ):
            return 400, "missing or invalid component field"
    if dep_id != path_id:
        return 404, "deploymentId mismatch"
    overall = status["state"]
    if overall not in PRECEDENCE:
        return 422, f"invalid state: {overall}"
    seen: List[str] = []
    for comp in components:
        if comp["state"] not in PRECEDENCE:
            return 422, f"invalid component state: {comp['state']}"
        seen.append(comp["name"])
    if dep is not None:
        if len(seen) != len(dep.components) or set(seen) != dep.components:
            return 422, "component set mismatch"
    elif not seen or len(seen) != len(set(seen)):
        return 422, "invalid component set"
    expected = min((c["state"] for c in components), key=PRECEDENCE.__getitem__)
    if overall != expected:
        return 422, f"state precedence mismatch: expected {expected}"
    if overall == "failed" and not _valid_error(status, dep.name if dep else None):
        return 422, "invalid or missing status error"
    for comp in components:
        if comp["state"] == "failed" and not _valid_error(comp, comp["name"]):
            return 422, f"invalid or missing error on component {comp['name']}"
    return 0, body


class WfmHandler(BaseHTTPRequestHandler):
    server: "WfmServer"

    def log_message(self, fmt: str, *args: Any) -> None:
        pass

    def log_request(self, code: Any = "-", size: Any = "-") -> None:
        ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        cmd = getattr(self, "command", "-")
        path = getattr(self, "path", "-")
        sys.stderr.write(f"{ts} {cmd} {path} {code}\n")
        sys.stderr.flush()

    def _send_bytes(
        self, code: int, ct: str, data: bytes, extra: Optional[Dict[str, str]] = None
    ) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ct)
        self.send_header("Content-Length", str(len(data)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _send_json(self, code: int, obj: Any) -> None:
        self._send_bytes(code, "application/json", json.dumps(obj).encode("utf-8"))

    def do_GET(self) -> None:
        state = self.server.state
        path = urlsplit(self.path).path
        if path == "/api/v1/deployments":
            inm = self.headers.get("If-None-Match", "")
            if inm and any(t.strip() == state.manifest_etag for t in inm.split(",")):
                self.send_response(304)
                self.send_header("ETag", state.manifest_etag)
                self.end_headers()
                return
            self._send_bytes(
                200, MANIFEST_CT, state.manifest_bytes, {"ETag": state.manifest_etag}
            )
            return
        if path == "/status":
            with state.lock:
                snapshot = dict(state.statuses)
            self._send_json(200, snapshot)
            return
        parts = [unquote(p) for p in path.split("/")]
        if len(parts) == 6 and parts[:4] == ["", "api", "v1", "deployments"]:
            dep = state.deployments.get(parts[4])
            if dep is not None and dep.digest == parts[5]:
                self._send_bytes(
                    200, "application/yaml", dep.raw_bytes, {"ETag": f'"{dep.digest}"'}
                )
                return
        self._send_json(404, {"error": "not found"})

    def do_POST(self) -> None:
        path = urlsplit(self.path).path
        parts = [unquote(p) for p in path.split("/")]
        if not (
            len(parts) == 6
            and parts[:4] == ["", "api", "v1", "deployments"]
            and parts[5] == "status"
        ):
            self._send_json(404, {"error": "not found"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length < 0:
                raise ValueError
        except ValueError:
            self._send_json(400, {"error": "invalid Content-Length"})
            return
        raw_body = self.rfile.read(length) if length else b""
        err_code, result = validate_status(self.server.state, parts[4], raw_body)
        if err_code:
            self._send_json(err_code, {"error": result})
            return
        dep_id = parts[4]
        now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        with self.server.state.lock:
            prev = self.server.state.statuses.get(dep_id)
            code = 201 if prev is None else 200
            reports = 1 if prev is None else prev["reports"] + 1
            self.server.state.statuses[dep_id] = {
                "reports": reports,
                "last": result,
                "at": now,
            }
        self._send_json(code, {"status": "accepted"})


class WfmServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, addr: Tuple[str, int], state: WfmState) -> None:
        self.state = state
        super().__init__(addr, WfmHandler)


def main() -> None:
    parser = argparse.ArgumentParser(description="margo-lite WFM server")
    parser.add_argument("--state", required=True, help="desired-state directory")
    parser.add_argument("--host", default="127.0.0.1", help="bind host")
    parser.add_argument("--port", type=int, default=8080, help="bind port")
    args = parser.parse_args()
    server = WfmServer((args.host, args.port), WfmState(Path(args.state)))
    stopping = threading.Event()

    def _handle_sig(_signum: int, _frame: Any) -> None:
        if not stopping.is_set():
            stopping.set()
            threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _handle_sig)
    signal.signal(signal.SIGINT, _handle_sig)
    try:
        server.serve_forever(poll_interval=0.2)
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
