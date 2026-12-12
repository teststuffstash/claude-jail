"""Offline contract tests for tools/jail-metrics.sh and the compose service it drives:
python3 tools/test_jail_metrics.py

docker is a stub on PATH that records its arguments; openssl is the real one. What these pin
is the promise in the README: the exporter never runs without both halves of the trust, and
the compose service has no way to start without the mutual-TLS web config."""

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
SCRIPT = TOOLS / "jail-metrics.sh"
COMPOSE = (TOOLS.parent / "docker-compose.yml").read_text()
WEB_CONFIG = (TOOLS / "node-exporter-web.yml").read_text()


def openssl(*args, cwd):
    subprocess.run(["openssl", *args], cwd=cwd, check=True, capture_output=True)


@unittest.skipUnless(shutil.which("openssl"), "openssl not installed")
class ScriptTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.state = self.tmp / "state"
        self.calls = self.tmp / "docker.calls"
        stub = self.tmp / "bin" / "docker"
        stub.parent.mkdir()
        stub.write_text(f'#!/bin/sh\necho "$@" >> "{self.calls}"\n')
        stub.chmod(0o755)
        self.env = {**os.environ, "PATH": f"{stub.parent}:{os.environ['PATH']}", "JAIL_METRICS_DIR": str(self.state)}

    def run_script(self, *args, stdin=None):
        return subprocess.run(["bash", str(SCRIPT), *args], env=self.env, text=True, capture_output=True, input=stdin)

    def make_ca(self, name="ca"):
        openssl(
            "req",
            "-x509",
            "-newkey",
            "ec",
            "-pkeyopt",
            "ec_paramgen_curve:prime256v1",
            "-nodes",
            "-days",
            "2",
            "-subj",
            f"/CN={name}",
            "-keyout",
            f"{name}.key",
            "-out",
            f"{name}.crt",
            cwd=self.tmp,
        )
        return self.tmp / f"{name}.crt"

    def test_up_refuses_without_server_certificate(self):
        result = self.run_script("up")
        self.assertEqual(result.returncode, 1)
        self.assertIn("jail-metrics.sh init", result.stderr)
        self.assertFalse(self.calls.exists(), "docker must not be reached")

    def test_up_refuses_without_client_ca(self):
        self.assertEqual(self.run_script("init").returncode, 0)
        result = self.run_script("up")
        self.assertEqual(result.returncode, 1)
        self.assertIn("jail-metrics.sh trust", result.stderr)
        self.assertFalse(self.calls.exists(), "docker must not be reached")

    def test_init_makes_a_private_dir_and_a_leaf_server_certificate(self):
        self.assertEqual(self.run_script("init").returncode, 0)
        self.assertEqual(self.state.stat().st_mode & 0o777, 0o700)
        text = subprocess.run(["openssl", "x509", "-noout", "-text", "-in", str(self.state / "server.crt")], text=True, capture_output=True, check=True).stdout
        self.assertIn("DNS:jail-node-exporter", text)
        self.assertIn("CA:FALSE", text)
        self.assertIn("TLS Web Server Authentication", text)
        self.assertEqual(self.run_script("server-cert").stdout, (self.state / "server.crt").read_text())

    def test_init_does_not_replace_a_key_unasked(self):
        self.run_script("init")
        key = (self.state / "server.key").read_text()
        result = self.run_script("init")
        self.assertEqual(result.returncode, 1)
        self.assertIn("--force", result.stderr)
        self.assertEqual((self.state / "server.key").read_text(), key)
        self.assertEqual(self.run_script("init", "--force").returncode, 0)
        self.assertNotEqual((self.state / "server.key").read_text(), key)

    def test_trust_takes_a_ca_certificate_from_a_file_or_stdin(self):
        self.run_script("init")
        ca = self.make_ca()
        self.assertEqual(self.run_script("trust", str(ca)).returncode, 0)
        self.assertEqual((self.state / "client-ca.crt").read_text().strip(), ca.read_text().strip())
        (self.state / "client-ca.crt").unlink()
        self.assertEqual(self.run_script("trust", "-", stdin=ca.read_text()).returncode, 0)
        self.assertTrue((self.state / "client-ca.crt").exists())

    def test_trust_rejects_what_is_not_a_ca_certificate(self):
        self.run_script("init")
        ca = self.make_ca()
        junk = self.tmp / "junk.pem"
        junk.write_text("not a certificate\n")
        with_key = self.tmp / "with-key.pem"
        with_key.write_text(ca.read_text() + (self.tmp / "ca.key").read_text())
        for path, needle in ((self.state / "server.crt", "not a CA certificate"), (junk, "not a PEM certificate"), (with_key, "PRIVATE KEY")):
            result = self.run_script("trust", str(path))
            self.assertEqual(result.returncode, 1, path)
            self.assertIn(needle, result.stderr)
            self.assertFalse((self.state / "client-ca.crt").exists(), path)

    def test_up_recreates_the_named_service_then_stops_it_when_the_check_fails(self):
        self.run_script("init")
        self.run_script("trust", str(self.make_ca()))
        result = self.run_script("up")  # the stub never reports a running container
        self.assertEqual(result.returncode, 1)
        self.assertIn("closed-door check", result.stderr)
        calls = self.calls.read_text().splitlines()
        self.assertRegex(calls[0], r"^compose -f \S+/docker-compose\.yml up -d --quiet-pull --force-recreate node-exporter$")
        self.assertRegex(calls[-1], r"rm -sf node-exporter$")


class ComposeServiceTest(unittest.TestCase):
    def setUp(self):
        match = re.search(r"^  node-exporter:\n((?:    .*\n|\n)+)", COMPOSE, re.M)
        self.assertIsNotNone(match)
        self.service = match.group(1)

    def test_only_ever_started_with_the_mutual_tls_web_config(self):
        self.assertIn("--web.config.file=/etc/node-exporter/web.yml", self.service)
        self.assertIn("source: ./tools/node-exporter-web.yml, target: /etc/node-exporter/web.yml", self.service)
        self.assertIn("client_auth_type: RequireAndVerifyClientCert", WEB_CONFIG)
        for name in ("cert_file: server.crt", "key_file: server.key", "client_ca_file: client-ca.crt"):
            self.assertIn(name, WEB_CONFIG)

    def test_certificate_mounts_never_create_their_source(self):
        mounts = [line for line in self.service.splitlines() if "/etc/node-exporter/" in line and "type: bind" in line]
        self.assertEqual(len(mounts), 4)
        for line in mounts:
            self.assertIn("create_host_path: false", line)
            self.assertIn("read_only: true", line)

    def test_not_started_by_a_jail_launch_and_not_published(self):
        self.assertIn("profiles: [metrics]", self.service)
        self.assertNotIn("ports:", self.service)
        self.assertNotRegex(COMPOSE, r"depends_on:[^#]*node-exporter")


if __name__ == "__main__":
    unittest.main()
