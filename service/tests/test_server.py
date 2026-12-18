import json
import os
import socket
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from unittest import mock

from app import server


class ResolveConfigTest(unittest.TestCase):
    def test_env_only(self):
        env = {"APP_NAME": "a", "VERSION": "1"}
        self.assertEqual(server.resolve_config(env, None), {"app": "a", "version": "1"})

    def test_file_overrides_env(self):
        with tempfile.TemporaryDirectory() as d:
            with open(os.path.join(d, "APP_NAME"), "w") as f:
                f.write("b\n")
            env = {"APP_NAME": "a", "VERSION": "1"}
            self.assertEqual(server.resolve_config(env, d), {"app": "b", "version": "1"})

    def test_missing_values_unknown(self):
        self.assertEqual(
            server.resolve_config({}, "/nonexistent"),
            {"app": "unknown", "version": "unknown"},
        )

    def test_reads_kubernetes_volume_layout(self):
        # Kubelet layout: KEY -> ..data/KEY, ..data -> ..<timestamp>/
        with tempfile.TemporaryDirectory() as d:
            snap = os.path.join(d, "..2026_12_19")
            os.mkdir(snap)
            for key, value in (("APP_NAME", "k"), ("VERSION", "2")):
                with open(os.path.join(snap, key), "w") as f:
                    f.write(value)
                os.symlink(os.path.join("..data", key), os.path.join(d, key))
            os.symlink("..2026_12_19", os.path.join(d, "..data"))
            self.assertEqual(server.resolve_config({}, d), {"app": "k", "version": "2"})


class HttpTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = server.make_server("127.0.0.1", 0)
        cls.thread = threading.Thread(target=cls.srv.serve_forever)
        cls.thread.start()
        cls.base = f"http://127.0.0.1:{cls.srv.server_address[1]}"

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()
        cls.srv.server_close()
        cls.thread.join()

    def setUp(self):
        patcher = mock.patch.dict(os.environ)
        patcher.start()
        self.addCleanup(patcher.stop)
        os.environ.pop("APP_CONFIG_DIR", None)

    def get(self, path):
        try:
            with urllib.request.urlopen(self.base + path, timeout=5) as resp:
                return resp.status, resp.headers["Content-Type"], json.load(resp)
        except urllib.error.HTTPError as err:
            return err.code, err.headers["Content-Type"], json.load(err)

    def test_root_endpoint_follows_env_change(self):
        os.environ.update(APP_NAME="x", VERSION="1")
        status, ctype, body = self.get("/")
        self.assertEqual(status, 200)
        self.assertEqual(ctype, "application/json")
        self.assertEqual(body, {"app": "x", "version": "1", "pod": socket.gethostname()})

        os.environ["APP_NAME"] = "y"
        self.assertEqual(self.get("/")[2]["app"], "y")

    def test_healthz_200(self):
        self.assertEqual(self.get("/healthz"), (200, "application/json", {"status": "ok"}))

    def test_unknown_path_404(self):
        status, ctype, _ = self.get("/nope")
        self.assertEqual((status, ctype), (404, "application/json"))


class ShutdownTest(unittest.TestCase):
    def test_shutdown_is_prompt(self):
        srv = server.make_server("127.0.0.1", 0)
        thread = threading.Thread(target=srv.serve_forever)
        thread.start()
        with socket.create_connection(srv.server_address, timeout=5) as sock:
            sock.sendall(b"GET /healthz HTTP/1.0\r\n")  # headers unfinished: request in flight
            time.sleep(0.2)

            start = time.monotonic()
            srv.shutdown()
            self.assertLess(time.monotonic() - start, 2)

            sock.sendall(b"\r\n")  # the in-flight request still gets its answer
            response = b""
            while chunk := sock.recv(4096):
                response += chunk
        self.assertTrue(response.startswith(b"HTTP/1.0 200"), response)
        srv.server_close()
        thread.join(timeout=2)
        self.assertFalse(thread.is_alive())


if __name__ == "__main__":
    unittest.main()
