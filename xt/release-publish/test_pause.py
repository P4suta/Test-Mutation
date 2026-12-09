# ruff: noqa: ANN001, ANN002, ANN201, ANN202, ANN206, CPY001, D100, D101, D102, INP001, PLW1510, PT009, S603, S607

import gzip
import hashlib
import json
import subprocess
import tempfile
import threading
import unittest
from email import policy
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
FILENAME = "Test-Mutation-0.001.tar.gz"
PUBLISHED = "/authors/id/Y/YA/YASUNOBU/" + FILENAME
CONTENT = b"verified archive\x00\xff\n"
DIGEST = hashlib.sha256(CONTENT).hexdigest()
TOKEN = ":".join(["YASUNOBU", "a" * 32, "b" * 64])
AUTHOR = "/author/YASUNOBU"
PERMISSION = "/permission/Test::Mutation"
MODULE = "/module/Test::Mutation"
PACKAGE_INDEX = "/modules/02packages.details.txt.gz"
PACKAGE_PATH = "Y/YA/YASUNOBU/" + FILENAME
INDEXED = {
    "author": "YASUNOBU",
    "authorized": True,
    "distribution": "Test-Mutation",
    "indexed": True,
    "maturity": "released",
    "release": "Test-Mutation-0.001",
    "version": "0.001",
    "module": [
        {
            "authorized": True,
            "indexed": True,
            "name": "Test::Mutation",
            "version": "0.001",
        },
    ],
}


def _package_index(version: str = "0.001", path: str = PACKAGE_PATH) -> bytes:
    return gzip.compress(
        (
            "File: 02packages.details.txt\n"
            "Columns: package name, version, path\n"
            "\n"
            f"Test::Mutation {version} {path}\n"
        ).encode(),
    )


def _large_package_index() -> bytes:
    rows = "".join(
        f"Fixture::{number:06d} 1.0 A/AU/AUTHOR/Fixture-{number:06d}.tar.gz\n"
        for number in range(100_000)
    )
    return gzip.compress(
        (
            "File: 02packages.details.txt\n"
            "Columns: package name, version, path\n"
            "\n"
            f"{rows}"
            f"Test::Mutation 0.001 {PACKAGE_PATH}\n"
        ).encode(),
    )


class Request(BaseHTTPRequestHandler):
    def do_GET(self):
        self.reply(b"")

    def do_POST(self):
        self.reply(self.rfile.read(int(self.headers["Content-Length"])))

    def reply(self, request_body):
        self.server.requests.append(
            (self.command, self.path, self.headers, request_body),
        )
        response = self.server.replies[self.path]
        if callable(response):
            response = response()
        if response is None:
            self.close_connection = True
            return
        status, body = response
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class Pause(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.build.cleanup)
        cls.binary = Path(cls.build.name) / "pause-fixture"
        subprocess.run(
            [
                "rustc",
                "--edition=2021",
                "-D",
                "warnings",
                HERE / "fixture.rs",
                "-o",
                cls.binary,
            ],
            check=True,
        )

    def setUp(self):
        self.work = tempfile.TemporaryDirectory()
        self.addCleanup(self.work.cleanup)
        self.archive = Path(self.work.name) / FILENAME
        self.archive.write_bytes(CONTENT)
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Request)
        self.server.requests = []
        self.server.replies = {
            MODULE: (200, json.dumps(INDEXED).encode()),
            PACKAGE_INDEX: (200, _package_index()),
        }
        thread = threading.Thread(
            target=self.server.serve_forever,
            kwargs={"poll_interval": 0.01},
        )
        thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(self.server.shutdown)

    def run_adapter(self, *args, token=None, timeout=None):
        env = {"PAUSE_FIXTURE": f"http://127.0.0.1:{self.server.server_port}"}
        if token is not None:
            env["PAUSE_TOKEN"] = token
        return subprocess.run(
            [self.binary, *args],
            cwd=self.work.name,
            env=env,
            capture_output=True,
            timeout=timeout,
        )

    def author(self):
        self.server.replies[AUTHOR] = (200, b'{"pauseid":"YASUNOBU"}')
        self.server.replies[PERMISSION] = (404, b'{"code":404,"message":"Not found"}')

    def test_preflight_checks_first_release_permissions_without_sending_the_token(self):
        self.author()
        result = self.run_adapter("preflight", token=TOKEN)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(b"unclaimed", result.stdout)
        self.assertIn(b"authentication remains unverified", result.stdout)
        self.assertNotIn(TOKEN.encode(), result.stderr + result.stdout)
        self.assertEqual(
            [path for _, path, _, _ in self.server.requests],
            [AUTHOR, PERMISSION],
        )
        for method, _, headers, _ in self.server.requests:
            self.assertEqual(method, "GET")
            self.assertIsNone(headers.get("Authorization"))

    def test_preflight_checks_the_account_and_token_shape_locally(self):
        for token in [
            None,
            "",
            TOKEN.replace("YASUNOBU", "OTHER"),
            TOKEN + "\n",
            TOKEN[:-1],
            TOKEN + ":extra",
        ]:
            with self.subTest(token=bool(token)):
                result = self.run_adapter("preflight", token=token)
                self.assertEqual(result.returncode, 1)
                self.assertIn(b"PAUSE_TOKEN", result.stderr)
                self.assertNotIn(("b" * 32).encode(), result.stderr + result.stdout)
        self.assertEqual(self.server.requests, [])

    def test_preflight_requires_the_named_account_and_an_indexing_permission(self):
        for account, module, owner, maintainers, expected in [
            ("YASUNOBU", "Test::Mutation", "YASUNOBU", [], 0),
            ("YASUNOBU", "Test::Mutation", "OTHER", ["YASUNOBU"], 0),
            ("YASUNOBU", "Test::Mutation", "OTHER", ["NOTME"], 1),
            ("YASUNOBU", "Different", "YASUNOBU", [], 1),
            ("OTHER", "Test::Mutation", "YASUNOBU", [], 1),
        ]:
            with self.subTest(
                account=account,
                module=module,
                owner=owner,
                maintainers=maintainers,
            ):
                self.server.replies[AUTHOR] = (
                    200,
                    json.dumps({"pauseid": account}).encode(),
                )
                body = {
                    "module_name": module,
                    "owner": owner,
                    "co_maintainers": maintainers,
                }
                self.server.replies[PERMISSION] = (200, json.dumps(body).encode())
                result = self.run_adapter("preflight", token=TOKEN)
                self.assertEqual(result.returncode, expected, result.stderr)

    def test_preflight_distinguishes_absent_permission_from_unavailable_metadata(self):
        self.author()
        for status, body in [(404, b"generic error"), (429, b"busy"), (200, b"{}{}")]:
            with self.subTest(status=status):
                self.server.replies[PERMISSION] = (status, body)
                self.assertEqual(
                    self.run_adapter("preflight", token=TOKEN).returncode,
                    1,
                )

    def test_submits_the_approved_bytes_once_using_the_scoped_token(self):
        self.author()

        def absent():
            self.archive.write_bytes(b"replaced after local verification")
            return 404, b""

        self.server.replies[PUBLISHED] = absent
        self.server.replies["/api/upload"] = (200, b'{"result":"Upload succeeded"}')
        result = self.run_adapter("publish", self.archive, DIGEST, token=TOKEN)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(b"accepted", result.stdout)
        self.assertNotIn(TOKEN.encode(), result.stdout + result.stderr)
        posts = [entry for entry in self.server.requests if entry[0] == "POST"]
        self.assertEqual(len(posts), 1)
        _, path, headers, body = posts[0]
        self.assertEqual(path, "/api/upload")
        self.assertEqual(headers["Authorization"], "Bearer " + TOKEN)
        self.assertNotIn(TOKEN.encode(), body)
        message = BytesParser(policy=policy.default).parsebytes(
            b"Content-Type: " + headers["Content-Type"].encode() + b"\r\n\r\n" + body,
        )
        parts = list(message.iter_parts())
        self.assertEqual(len(parts), 1)
        self.assertEqual(
            parts[0].get_param("name", header="Content-Disposition"),
            "file",
        )
        self.assertEqual(parts[0].get_filename(), FILENAME)
        self.assertEqual(parts[0].get_payload(decode=True), CONTENT)
        for method, _, headers, _ in self.server.requests:
            if method != "POST":
                self.assertIsNone(headers.get("Authorization"))

    def test_published_bytes_make_publication_idempotent_before_loading_credentials(
        self,
    ):
        for content, code in [(CONTENT, 0), (b"different original", 6)]:
            with self.subTest(code=code):
                self.server.requests.clear()
                self.server.replies[PUBLISHED] = (200, content)
                result = self.run_adapter("publish", self.archive, DIGEST)
                self.assertEqual(result.returncode, code, result.stderr)
                expected = [("GET", PUBLISHED)]
                if content == CONTENT:
                    expected.append(("GET", PACKAGE_INDEX))
                self.assertEqual(
                    [entry[:2] for entry in self.server.requests],
                    expected,
                )

    def test_an_unconfirmed_submission_never_repeats_the_post(self):
        self.author()
        self.server.replies[PUBLISHED] = (404, b"")
        for response in [
            None,
            (500, b"server error"),
            (409, b'{"error":"Duplicated"}'),
            (200, b"HTML login"),
            (200, b'{"result":"other"}'),
        ]:
            with self.subTest(response=response):
                self.server.requests.clear()
                self.server.replies["/api/upload"] = response
                result = self.run_adapter("publish", self.archive, DIGEST, token=TOKEN)
                self.assertEqual(result.returncode, 5)
                self.assertIn(b"reconcile", result.stderr)
                self.assertNotIn(TOKEN.encode(), result.stdout + result.stderr)
                self.assertEqual([r[0] for r in self.server.requests].count("POST"), 1)

    def test_duplicate_response_converges_only_through_the_exact_public_receipt(self):
        self.author()
        for content, expected in [(CONTENT, 0), (b"different original", 1)]:
            with self.subTest(expected=expected):
                self.server.requests.clear()
                self.server.replies[PUBLISHED] = (404, b"")
                self.server.replies["/api/upload"] = (
                    409,
                    b'{"error":"Duplicated"}',
                )
                submitted = self.run_adapter(
                    "publish",
                    self.archive,
                    DIGEST,
                    token=TOKEN,
                )
                self.assertEqual(submitted.returncode, 5)
                self.server.replies[PUBLISHED] = (200, content)
                reconciled = self.run_adapter("reconcile", self.archive, DIGEST)
                self.assertEqual(reconciled.returncode, expected, reconciled.stderr)
                self.assertEqual(
                    [request[0] for request in self.server.requests].count("POST"),
                    1,
                )

    def test_provider_rejection_is_distinct_from_an_unconfirmed_upload(self):
        self.author()
        self.server.replies[PUBLISHED] = (404, b"")
        for status, error in [(400, ["Invalid token"]), (406, "Not accepted")]:
            with self.subTest(status=status):
                self.server.replies["/api/upload"] = (
                    status,
                    json.dumps({"error": error}).encode(),
                )
                result = self.run_adapter("publish", self.archive, DIGEST, token=TOKEN)
                self.assertEqual(result.returncode, 4)
                self.assertIn(b"rejected", result.stderr)

    def test_publication_checks_permissions_before_submitting(self):
        self.author()
        self.server.replies[PUBLISHED] = (404, b"")
        self.server.replies[PERMISSION] = (
            200,
            b'{"module_name":"Test::Mutation","owner":"OTHER","co_maintainers":[]}',
        )
        result = self.run_adapter("publish", self.archive, DIGEST, token=TOKEN)
        self.assertEqual(result.returncode, 6)
        self.assertEqual(
            [entry[1] for entry in self.server.requests],
            [PUBLISHED, AUTHOR, PERMISSION],
        )

    def test_matches_the_exact_author_archive(self):
        self.server.replies[PUBLISHED] = (200, CONTENT)
        result = self.run_adapter("reconcile", self.archive, DIGEST)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(DIGEST.encode(), result.stdout)
        self.assertEqual(
            [(method, path) for method, path, _, _ in self.server.requests],
            [("GET", PUBLISHED), ("GET", PACKAGE_INDEX)],
        )

    def test_large_main_package_index_does_not_block_subprocess_pipes(self):
        self.server.replies[PUBLISHED] = (200, CONTENT)
        self.server.replies[PACKAGE_INDEX] = (200, _large_package_index())
        result = self.run_adapter(
            "reconcile",
            self.archive,
            DIGEST,
            timeout=5,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(b"Verified Test::Mutation", result.stdout)

    def test_newer_metacpan_release_cannot_block_the_exact_cpan_archive(self):
        self.server.replies[PUBLISHED] = (200, CONTENT)
        newer = {**INDEXED, "release": "Test-Mutation-0.002", "version": "0.002"}
        self.server.replies[MODULE] = (200, json.dumps(newer).encode())
        result = self.run_adapter("reconcile", self.archive, DIGEST)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            [(method, path) for method, path, _, _ in self.server.requests],
            [("GET", PUBLISHED), ("GET", PACKAGE_INDEX)],
        )

    def test_exact_archive_requires_the_authoritative_main_package_index(self):
        self.server.replies[PUBLISHED] = (200, CONTENT)
        for version, path in [
            ("0.000", PACKAGE_PATH),
            ("0.001", "O/OT/OTHER/" + FILENAME),
        ]:
            with self.subTest(version=version, path=path):
                self.server.requests.clear()
                self.server.replies[PACKAGE_INDEX] = (
                    200,
                    _package_index(version, path),
                )
                result = self.run_adapter("reconcile", self.archive, DIGEST)
                self.assertEqual(result.returncode, 3, result.stderr)
                self.assertEqual(
                    [entry[1] for entry in self.server.requests],
                    [PUBLISHED, PACKAGE_INDEX],
                )

    def test_main_package_index_distinguishes_lag_from_invalid_data(self):
        self.server.replies[PUBLISHED] = (200, CONTENT)
        for response, code in [
            ((404, b""), 3),
            ((200, b"not gzip"), 1),
            ((200, gzip.compress(b"not an index")), 1),
            ((503, b"unavailable"), 1),
        ]:
            with self.subTest(status=response[0], code=code):
                self.server.requests.clear()
                self.server.replies[PACKAGE_INDEX] = response
                result = self.run_adapter("reconcile", self.archive, DIGEST)
                self.assertEqual(result.returncode, code, result.stderr)
                self.assertEqual(
                    [entry[1] for entry in self.server.requests],
                    [PUBLISHED, PACKAGE_INDEX],
                )

    def test_public_archive_without_an_index_never_repeats_the_post(self):
        self.server.replies[PUBLISHED] = (200, CONTENT)
        self.server.replies[PACKAGE_INDEX] = (404, b"")
        result = self.run_adapter("publish", self.archive, DIGEST, token=TOKEN)
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertEqual(
            [(method, path) for method, path, _, _ in self.server.requests],
            [("GET", PUBLISHED), ("GET", PACKAGE_INDEX)],
        )

    def test_missing_archive_is_distinct_from_a_conflicting_upload_or_provider_error(
        self,
    ):
        for status, body, code in [
            (404, b"", 3),
            (200, b"other bytes", 1),
            (502, CONTENT, 1),
        ]:
            with self.subTest(status=status):
                self.server.replies[PUBLISHED] = (status, body)
                result = self.run_adapter("reconcile", self.archive, DIGEST)
                self.assertEqual(result.returncode, code, result.stderr)

    def test_refuses_changed_local_bytes_before_accessing_the_registry(self):
        self.archive.write_bytes(CONTENT + b"changed")
        reconciled = self.run_adapter("reconcile", self.archive, DIGEST)
        self.assertEqual(reconciled.returncode, 1, reconciled.stderr)
        published = self.run_adapter("publish", self.archive, DIGEST, token=TOKEN)
        self.assertEqual(published.returncode, 6, published.stderr)
        self.assertEqual(self.server.requests, [])

    def test_refuses_an_empty_archive_even_with_its_expected_digest(self):
        self.archive.write_bytes(b"")
        self.server.replies[PUBLISHED] = (200, b"")
        result = self.run_adapter(
            "reconcile",
            self.archive,
            hashlib.sha256(b"").hexdigest(),
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.server.requests, [])

    def test_refuses_another_distribution_or_a_non_release_version(self):
        for name in [
            "Other-0.001.tar.gz",
            "Test-Mutation-0.001_01.tar.gz",
            "Test-Mutation-.tar.gz",
        ]:
            with self.subTest(name=name):
                path = Path(self.work.name) / name
                path.write_bytes(CONTENT)
                self.assertEqual(
                    self.run_adapter("reconcile", path, DIGEST).returncode,
                    1,
                )
        self.assertEqual(self.server.requests, [])

    def test_an_upload_that_never_starts_sends_no_request(self):
        # The fixture spawns curl for the permission check first.
        # A unit test alone can make the upload fail to start.
        binary = Path(self.build.name) / "pause-units"
        subprocess.run(
            [
                "rustc",
                "--edition=2021",
                "--test",
                "-D",
                "warnings",
                HERE / "fixture.rs",
                "-o",
                binary,
            ],
            check=True,
        )
        result = subprocess.run([binary], capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(b"test result: ok. 2 passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
