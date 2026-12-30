#!/usr/bin/env python3
"""Upload fault/concurrency checks against the real helper, using disposable directories."""
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
HOST = REPO / "mac/.build/debug/vibe-host"


class InboxIO(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory(prefix="vt-inbox-io-", dir="/tmp")
        cls.addClassCleanup(cls.build.cleanup)
        cls.library = str(Path(cls.build.name) / "faults.dylib")
        subprocess.run(["/usr/bin/clang", "-dynamiclib", "-Wall", "-Werror", str(REPO / "mac/tests/inbox_faults.c"),
                        "-o", cls.library], check=True, capture_output=True, timeout=30)

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="vt-upload-", dir="/tmp")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.inbox = self.root / "state/inbox"
        self.env = dict(os.environ, HOME=str(self.root), VIBETERM_STATE_DIR=str(self.root / "state"),
                        VIBETERM_TMUX_SOCKET=str(self.root / "s"),
                        VIBETERM_AUTHORIZED_KEYS=str(self.root / ".ssh/authorized_keys"))

    def send(self, body=b"upload", name="test.txt", env=None):
        header = json.dumps(dict(v=1, name=name, size=len(body), sha256=hashlib.sha256(body).hexdigest()),
                            ensure_ascii=False).encode() + b"\n"
        result = subprocess.run([HOST, "put"], input=header + body, env=env or self.env,
                                capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout), result.stderr

    def test_disk_full_at_directory_body_sync_and_publication(self):
        for stage in ("mkdir", "write", "fsync", "link"):
            with self.subTest(stage=stage):
                import shutil
                shutil.rmtree(self.inbox, ignore_errors=True)
                env = dict(self.env, DYLD_INSERT_LIBRARIES=self.library,
                           VT_FAULT_ROOT=str(self.inbox), VT_FAULT_STAGE=stage)
                response, error = self.send(env=env)
                self.assertIn(b"VT_IO_FAULT", error, "fault injection never ran")
                self.assertFalse(response["ok"], response)
                self.assertEqual(response["error"]["code"], "disk_full")
                self.assertIn("释放空间后重试", response["error"]["message"])
                self.assertEqual(list(self.inbox.rglob("*.part")), [])
                self.assertEqual(list(self.inbox.rglob("*.txt")), [])
        response, _ = self.send()
        self.assertTrue(response["ok"], "retry after space is freed")

    def test_unwritable_parent_and_non_directory(self):
        # Deny creation in the parent: makeDir intentionally chmods the inbox itself to 0700.
        self.root.joinpath("state").mkdir(mode=0o500)
        try:
            response, _ = self.send()
            self.assertFalse(response["ok"])
            self.assertEqual(response["error"]["code"], "inbox_unwritable")
            self.assertIn("权限", response["error"]["message"])
            result = subprocess.run([HOST, "rpc"], input=b'{"v":1,"op":"doctor"}', env=self.env,
                                    capture_output=True, timeout=30)
            checks = json.loads(result.stdout)["result"]["checks"]
            self.assertTrue(any(c["id"] == "inbox" and c["status"] == "fail" and "权限" in c["message"]
                                for c in checks), "doctor must explain the upload permission failure")
            self.assertEqual(self.root.joinpath("state").stat().st_mode & 0o777, 0o500)
        finally:
            self.root.joinpath("state").chmod(0o700)
        self.inbox.write_text("existing file must survive")
        response, _ = self.send()
        self.assertFalse(response["ok"])
        self.assertEqual(self.inbox.read_text(), "existing file must survive")

    def test_sixteen_overlapping_distinct_uploads_same_unicode_name(self):
        import threading
        barrier = threading.Barrier(16)
        name = "附件" * 80 + ".数据.txt"
        def upload(index):
            body = bytes([index]) * (256 * 1024 + index)
            barrier.wait(timeout=10)
            response, error = self.send(body=body, name=name)
            self.assertEqual(error, b"")
            self.assertTrue(response["ok"], response)
            path = Path(response["result"]["path"])
            self.assertEqual(path.read_bytes(), body)
            self.assertLess(len(path.name.encode()), 255)
            self.assertTrue(path.name.endswith(".txt"))
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            return path
        with concurrent.futures.ThreadPoolExecutor(max_workers=16) as pool:
            paths = list(pool.map(upload, range(16)))
        self.assertEqual(len(set(paths)), 16)
        self.assertEqual(list(self.inbox.rglob("*.part")), [])

    def test_filename_combining_scalars_and_oversized_header(self):
        # One grapheme larger than the byte budget must fall back safely, not overflow NAME_MAX.
        for name in ("a" + "\u0301" * 300 + ".txt", "中文日本語العربية.png"):
            response, _ = self.send(name=name)
            self.assertTrue(response["ok"], response)
            self.assertLess(len(Path(response["result"]["path"]).name.encode()), 255)
        response, _ = self.send(name="中" * 2000 + ".txt")
        self.assertFalse(response["ok"])
        self.assertEqual(response["error"]["code"], "bad_request")
        self.assertEqual(list(self.inbox.rglob("*.part")), [])


if __name__ == "__main__":
    unittest.main()
