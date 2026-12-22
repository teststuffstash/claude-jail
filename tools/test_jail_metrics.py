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


IMAGE_STUB = """#!/bin/sh
echo "$@" >> "{calls}"
case "$*" in
  *"config --format json") echo '{{"name": "projects", "services": {{"browser": {{"image": "mcr.microsoft.com/playwright/mcp:v0.0.83"}}, "claude": {{"depends_on": {{"browser": {{}}}}}}, "stack": {{}}}}}}' ;;
  "image inspect -f {{{{.Created}}}} projects-claude") echo 2026-12-22T10:00:00.123456789Z ;;
  "image inspect -f {{{{.Created}}}} projects-stack") {stack} ;;
  "run "*projects-claude*" --version") echo "2.1.347 (Claude Code)" ;;
  "run "*projects-stack*" --version") echo "2.1.337 (Claude Code)" ;;
esac
"""


class ImageRecordTest(unittest.TestCase):
    """`image` / `rebuild`: the built claude jail images' claude-code version, for homelab's
    version-set belt, as one node-exporter textfile the exporter (running as nobody) can read."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.state = self.tmp / "state"
        self.calls = self.tmp / "docker.calls"
        self.prom = self.state / "textfile" / "jail-image.prom"

    def run_script(self, *args, stack="echo 2026-12-20T08:30:00Z"):
        stub = self.tmp / "bin" / "docker"
        stub.parent.mkdir(exist_ok=True)
        stub.write_text(IMAGE_STUB.format(calls=self.calls, stack=stack))
        stub.chmod(0o755)
        env = {**os.environ, "PATH": f"{stub.parent}:{os.environ['PATH']}", "JAIL_METRICS_DIR": str(self.state)}
        return subprocess.run(["bash", str(SCRIPT), *args], env=env, text=True, capture_output=True)

    def test_image_writes_one_sample_per_built_image(self):
        result = self.run_script("image")
        self.assertEqual(result.returncode, 0, result.stderr)
        text = self.prom.read_text()
        self.assertIn("# TYPE jail_image_built_timestamp_seconds gauge", text)
        self.assertIn('jail_image_built_timestamp_seconds{service="claude",tool="claude-code",version="2.1.347"} 1797933600\n', text)
        self.assertIn('jail_image_built_timestamp_seconds{service="stack",tool="claude-code",version="2.1.337"} 1797755400\n', text)
        self.assertEqual(self.prom.stat().st_mode & 0o777, 0o644)
        self.assertEqual(self.prom.parent.stat().st_mode & 0o777, 0o755)
        self.assertEqual([p.name for p in self.prom.parent.iterdir()], ["jail-image.prom"], "no temp file left behind")
        runs = [c for c in self.calls.read_text().splitlines() if c.startswith("run ")]
        for call in runs:
            self.assertIn("--rm --pull never --network none", call)

    def test_an_unbuilt_image_is_skipped_not_invented(self):
        result = self.run_script("image", stack="exit 1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("stack: no built image", result.stderr)
        self.assertNotIn('service="stack"', self.prom.read_text())

    def test_no_built_image_keeps_the_last_reading(self):
        self.prom.parent.mkdir(parents=True)
        self.prom.write_text("previous\n")
        stub = self.tmp / "bin" / "docker"
        stub.parent.mkdir()
        stub.write_text(f'#!/bin/sh\necho "$@" >> "{self.calls}"\nexit 1\n')
        stub.chmod(0o755)
        env = {**os.environ, "PATH": f"{stub.parent}:{os.environ['PATH']}", "JAIL_METRICS_DIR": str(self.state)}
        result = subprocess.run(["bash", str(SCRIPT), "image"], env=env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("no claude jail image is built", result.stderr)
        self.assertEqual(self.prom.read_text(), "previous\n")
        self.assertEqual([p.name for p in self.prom.parent.iterdir()], ["jail-image.prom"])

    def test_rebuild_builds_both_claude_images_with_the_flags_then_records(self):
        result = self.run_script("rebuild", "--no-cache")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls.read_text().splitlines()
        self.assertRegex(calls[0], r"^compose -f \S+/docker-compose\.yml build --no-cache claude stack$")
        self.assertTrue(self.prom.exists())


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

    def test_textfile_collector_reads_a_mount_it_never_creates(self):
        self.assertIn("--collector.textfile.directory=/textfile", self.service)
        mounts = [line for line in self.service.splitlines() if "target: /textfile," in line]
        self.assertEqual(len(mounts), 1)
        self.assertIn("create_host_path: false", mounts[0])
        self.assertIn("read_only: true", mounts[0])

    def test_not_started_by_a_jail_launch_and_not_published(self):
        self.assertIn("profiles: [metrics]", self.service)
        self.assertNotIn("ports:", self.service)
        self.assertNotRegex(COMPOSE, r"depends_on:[^#]*node-exporter")


if __name__ == "__main__":
    unittest.main()
