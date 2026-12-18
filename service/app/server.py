"""Small HTTP service: GET / returns app, version and pod; GET /healthz returns 200."""

import json
import os
import socket
import sys
import threading
import time
from collections.abc import Mapping
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

KEYS = ("APP_NAME", "VERSION")
_log_lock = threading.Lock()


def log(**fields) -> None:
    # One JSON object per line on stdout; the lock stops request threads interleaving lines.
    line = json.dumps({"ts": time.time(), **fields}) + "\n"
    with _log_lock:
        sys.stdout.write(line)
        sys.stdout.flush()


def _read_config_dir(config_dir: str) -> dict[str, str]:
    # Kubelet updates a ConfigMap volume by atomically swapping the "..data" symlink.
    # Reading both keys through one resolved target means we never mix old and new values.
    for _ in range(2):
        snapshot = os.path.realpath(os.path.join(config_dir, "..data"))
        base = snapshot if os.path.isdir(snapshot) else config_dir
        found = {}
        try:
            for key in KEYS:
                path = os.path.join(base, key)
                if os.path.isfile(path):
                    with open(path, encoding="utf-8") as f:
                        value = f.read().strip()
                    if value:  # an empty file must not blank out the env value
                        found[key] = value
            return found
        except FileNotFoundError:
            continue  # old snapshot deleted while reading: resolve "..data" again
        except (OSError, ValueError) as err:  # ValueError: file is not valid UTF-8
            log(level="warn", msg="config dir unreadable, using env", error=repr(err))
            break
    return {}


def resolve_config(env: Mapping[str, str], config_dir: str | None) -> dict[str, str]:
    """Env vars are the base; files in config_dir (a mounted ConfigMap) win."""
    values = {key: env.get(key, "") for key in KEYS}
    if config_dir:
        values.update(_read_config_dir(config_dir))
    return {"app": values["APP_NAME"] or "unknown", "version": values["VERSION"] or "unknown"}


class Handler(BaseHTTPRequestHandler):
    timeout = 5  # a slow or idle client cannot hold a thread forever

    def do_GET(self) -> None:
        try:
            self._route()
        except (BrokenPipeError, ConnectionResetError):
            pass  # client went away; nobody to answer
        except Exception as err:
            log(level="error", msg="request failed", path=self.path, error=repr(err))
            self._send_json(500, {"error": "internal"})

    def _route(self) -> None:
        path = urlsplit(self.path).path
        if path == "/healthz":
            self._send_json(200, {"status": "ok"})
        elif path == "/":
            # Read per request, not at startup: a ConfigMap change must show up without a restart.
            body = resolve_config(os.environ, os.environ.get("APP_CONFIG_DIR"))
            body["pod"] = socket.gethostname()
            self._send_json(200, body)
        else:
            self._send_json(404, {"error": "not found"})

    def _send_json(self, status: int, body: dict) -> None:
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_request(self, code="-", size="-") -> None:
        path = getattr(self, "path", "")
        if path != "/healthz":  # probes would flood the log
            log(level="info", method=self.command, path=path, status=int(code), client=self.client_address[0])

    def log_message(self, format, *args) -> None:
        log(level="error", msg=format % args)


def make_server(host: str, port: int) -> ThreadingHTTPServer:
    server = ThreadingHTTPServer((host, port), Handler)
    # Non-daemon request threads: server_close() waits for in-flight requests on shutdown.
    server.daemon_threads = False
    return server
