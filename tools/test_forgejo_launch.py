"""Forgejo launch-minting, offline: a stub mint helper, a stub docker, no service contacted.

Covers tools/forgejo-mint.sh through both scoped launchers (helper exit 0 / 1 / 2, a timeout,
revoke on exit, a failed revoke, a leftover of a dead launcher), the scoped Codex jail's hooks
mount and git audit, and tools/forgejo-git.sh (the in-container routing). Stdlib only.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

TOOLS = Path(__file__).resolve().parent
TOKEN = "fixturetokenfixturetokenfixturetoken0000"  # what the stub "mints"; must never be seen outside its file
TOKEN_ID = "77"

# The stub helper: homelab's scripts/forgejo-jail-token.sh contract, driven by FJ_MINT / FJ_REVOKE.
# The token comes from its environment, so no fixture file holds it.
HELPER = f"""#!/bin/sh
echo "$*" >> "$FJ_LOG"
case "$1" in
  mint)
    case "${{FJ_MINT:-0}}" in
      0) echo "stub: minted token {TOKEN_ID}" >&2; echo "{TOKEN_ID} $EXPECT_TOKEN" ;;
      hang) sleep 30 ;;
      late) echo "{TOKEN_ID} $EXPECT_TOKEN"; exit 1 ;;
      *) echo "stub: mint refused or failed" >&2; exit "$FJ_MINT" ;;
    esac ;;
  revoke) exit "${{FJ_REVOKE:-0}}" ;;
esac
"""

# The stub docker: prints its arguments as JSON (the launcher tests read them), records whether
# the token file it was handed holds the token, and can plant a config key "during the session".
DOCKER = """#!/usr/bin/env python3
import json, os, subprocess, sys
from pathlib import Path
seen = "absent"
for arg in sys.argv[1:]:
    if arg.endswith(":/run/secrets/forgejo-token:ro"):
        source = Path(arg.rsplit(":", 2)[0])
        mode = oct(source.stat().st_mode & 0o777)
        seen = ("token " if source.read_text() == os.environ["EXPECT_TOKEN"] else "wrong ") + mode
Path(os.environ["SEEN"]).write_text(seen)
if os.environ.get("PLANT_INIT"):
    subprocess.run(["git", "init", "-q", os.environ["PLANT_INIT"]], check=True)
if os.environ.get("PLANT"):
    subprocess.run(["git", "-C", os.environ["PLANT"], "config", "core.fsmonitor", "/tmp/x.sh"], check=True)
print(json.dumps(sys.argv[1:]))
sys.exit(int(os.environ.get("DOCKER_RC", "0")))
"""


def write_exe(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)
    path.chmod(0o755)


class Fixture(unittest.TestCase):
    """A fake $HOME with ~/Projects (a copy of the launchers and a stub homelab) and stub binaries."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="forgejo-launch-test-")
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name)
        self.root = self.home / "Projects"
        shutil.copytree(TOOLS, self.root / "tools", ignore=shutil.ignore_patterns("__pycache__", "jail-browser.sh"))
        (self.root / "homelab/agents").mkdir(parents=True)
        (self.root / "homelab/agents/stacks.json").write_text(json.dumps({"stacks": [{"name": "oracle", "repos": ["oracle-fleet"]}]}))
        (self.root / ".env.oracle").write_text("ORACLE_PAT=fixture\n")
        write_exe(self.root / "homelab/scripts/forgejo-jail-token.sh", HELPER)
        self.bin = self.home / "bin"
        write_exe(self.bin / "docker", DOCKER)
        write_exe(self.bin / "devbox", '#!/bin/sh\ncase "$*" in *create*) echo a.b.c;; *server*) echo https://fixture.invalid;; *) echo Zml4dHVyZQ==;; esac\n')
        for tool in ("curl", "jq"):  # present, so the helper is called directly; never executed
            write_exe(self.bin / tool, "#!/bin/sh\nexit 97\n")
        self.run_dir = self.home / "run"
        self.run_dir.mkdir(mode=0o700)
        self.log = self.home / "helper.log"
        self.seen = self.home / "seen"
        self.env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": str(self.home),
            "XDG_RUNTIME_DIR": str(self.run_dir),
            "FJ_LOG": str(self.log),
            "SEEN": str(self.seen),
            "EXPECT_TOKEN": TOKEN,
            "GIT_CONFIG_NOSYSTEM": "1",
        }

    def launch(self, script: str, *args: str, **env: str) -> subprocess.CompletedProcess:
        return subprocess.run(  # noqa: S603
            ["bash", str(self.root / "tools" / script), *args],  # noqa: S607
            env={**self.env, **env},
            text=True,
            capture_output=True,
            timeout=60,
        )

    def calls(self) -> list[str]:
        return self.log.read_text().splitlines() if self.log.exists() else []

    def docker_args(self, result: subprocess.CompletedProcess) -> list[str]:
        return json.loads(result.stdout.splitlines()[-1])

    def assert_token_nowhere(self, result: subprocess.CompletedProcess) -> None:
        """Not in the launcher's output, and in no file under the fake home once it has exited."""
        self.assertNotIn(TOKEN, result.stdout)
        self.assertNotIn(TOKEN, result.stderr)
        for path in self.home.rglob("*"):
            if path.is_file() and not path.is_symlink() and path.parent != self.root / "tools":
                self.assertNotIn(TOKEN.encode(), path.read_bytes(), path)
        self.assertEqual(list(self.run_dir.rglob("token")), [])


class StackLaunchTest(Fixture):
    def stack(self, *args: str, **env: str) -> subprocess.CompletedProcess:
        return self.launch("stack-jail.sh", "oracle", "--codex", *args, **env)

    def test_exit_0_hands_over_one_read_only_file_and_revokes_on_exit(self):
        result = self.stack()
        self.assertEqual(result.returncode, 0, result.stderr)
        args = self.docker_args(result)
        mounts = [a for a in args if a.endswith(":/run/secrets/forgejo-token:ro")]
        self.assertEqual(len(mounts), 1)
        self.assertTrue(mounts[0].startswith(f"{self.run_dir}/claude-jail/forgejo-oracle."), mounts[0])
        self.assertEqual(self.seen.read_text(), "token 0o600")
        self.assertIn("JAIL_FORGEJO_SCOPE", args)
        self.assertEqual(self.calls(), ["mint oracle --label codex", f"revoke oracle {TOKEN_ID}"])
        self.assertIn(f"minted Forgejo token {TOKEN_ID} for jail-oracle", result.stderr)
        self.assert_token_nowhere(result)
        self.assertEqual(list((self.run_dir / "claude-jail").iterdir()), [])

    def test_the_session_status_survives_the_cleanup_and_the_token_is_still_revoked(self):
        result = self.stack(DOCKER_RC="7")
        self.assertEqual(result.returncode, 7)
        self.assertEqual(self.calls()[-1], f"revoke oracle {TOKEN_ID}")

    def test_an_early_fatal_exit_after_the_lock_revokes_nothing_and_does_not_fail_in_cleanup(self):
        (self.root / "homelab/agents/stacks.json").unlink()
        result = self.stack()
        self.assertEqual(result.returncode, 2)
        self.assertEqual(self.calls(), [])

    def test_exit_2_is_no_bot_no_credential_and_no_message(self):
        result = self.stack(FJ_MINT="2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("/run/secrets/forgejo-token", result.stdout)
        self.assertNotIn("orgejo", result.stderr)
        self.assertEqual(self.calls(), ["mint oracle --label codex"])
        self.assertEqual(self.seen.read_text(), "absent")

    def test_exit_1_is_a_warning_and_the_jail_still_launches(self):
        result = self.stack(FJ_MINT="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("minting for jail-oracle failed (exit 1) — launching WITHOUT a Forgejo credential", result.stderr)
        self.assertIn("stub: mint refused or failed", result.stderr)
        self.assertNotIn("/run/secrets/forgejo-token", result.stdout)
        self.assertEqual(self.calls(), ["mint oracle --label codex"])

    def test_a_hanging_helper_is_cut_off(self):
        started = time.monotonic()
        result = self.stack(FJ_MINT="hang", FORGEJO_JAIL_TIMEOUT="1")
        self.assertLess(time.monotonic() - started, 20)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("timed out", result.stderr)
        self.assertNotIn("/run/secrets/forgejo-token", result.stdout)

    def test_a_token_printed_by_a_helper_that_then_failed_is_revoked_and_not_used(self):
        result = self.stack(FJ_MINT="late")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("/run/secrets/forgejo-token", result.stdout)
        self.assertEqual(self.calls(), ["mint oracle --label codex", f"revoke oracle {TOKEN_ID}"])
        self.assert_token_nowhere(result)

    def test_a_failed_revoke_is_loud_names_scope_and_id_and_keeps_the_id_for_the_next_launch(self):
        result = self.stack(FJ_REVOKE="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"token {TOKEN_ID} of jail-oracle was NOT revoked", result.stderr)
        self.assertIn(f"forgejo-jail-token.sh revoke oracle {TOKEN_ID}", result.stderr)
        self.assert_token_nowhere(result)
        (left,) = (self.run_dir / "claude-jail").iterdir()
        self.assertEqual((left / "id").read_text().strip(), TOKEN_ID)
        # The next launch: the launcher that left it is gone, so its token is revoked first.
        self.log.unlink()
        result = self.stack()
        self.assertEqual(self.calls(), [f"revoke oracle {TOKEN_ID}", "mint oracle --label codex", f"revoke oracle {TOKEN_ID}"])
        self.assertEqual(list((self.run_dir / "claude-jail").iterdir()), [])

    def test_a_leftover_of_a_dead_launcher_is_revoked_and_removed_a_live_one_is_left_alone(self):
        base = self.run_dir / "claude-jail"
        dead, live = base / "forgejo-oracle.999999999", base / f"forgejo-oracle.{os.getpid()}"
        recycled = base / f"forgejo-oracle.{os.getppid()}"  # a live pid, but not the process that wrote it
        started = subprocess.run(["ps", "-o", "lstart=", "-p", str(os.getpid())], capture_output=True, text=True, env={"LC_ALL": "C"}).stdout  # noqa: S603, S607
        for d, token_id, owner in ((dead, "55", "Thu Jan  1 00:00:00 1970\n"), (live, "56", started), (recycled, "57", "Thu Jan  1 00:00:00 1970\n")):
            d.mkdir(parents=True)
            (d / "id").write_text(token_id + "\n")
            (d / "owner").write_text(owner)
            (d / "token").write_text("an-old-token")
        other = base / "forgejo-oracle-two.999999999"  # another scope: not this launch's to touch
        other.mkdir()
        result = self.stack()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sorted(self.calls()[:2]), ["revoke oracle 55", "revoke oracle 57"])
        self.assertNotIn("revoke oracle 56", self.calls())
        self.assertFalse(dead.exists())
        self.assertFalse(recycled.exists())
        self.assertTrue((live / "token").exists())
        self.assertTrue(other.exists())

    def test_a_stack_that_mounts_the_homelab_checkout_gets_no_mint(self):
        stacks = {"stacks": [{"name": "oracle", "repos": ["oracle-fleet", "homelab"]}]}
        (self.root / "homelab/agents/stacks.json").write_text(json.dumps(stacks))
        result = self.stack()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), [])

    def test_login_mints_nothing(self):
        result = self.stack("--login")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), [])

    def test_without_a_runtime_dir_the_token_goes_under_the_state_dir_never_under_projects(self):
        result = self.stack(XDG_RUNTIME_DIR="")
        self.assertEqual(result.returncode, 0, result.stderr)
        (mount,) = [a for a in self.docker_args(result) if a.endswith(":/run/secrets/forgejo-token:ro")]
        self.assertTrue(mount.startswith(f"{self.home}/.local/state/claude-jail/secrets/forgejo-oracle."), mount)
        self.assertEqual(self.seen.read_text(), "token 0o600")
        self.assert_token_nowhere(result)

    def test_a_claude_second_session_mints_its_own_token_under_its_own_label(self):
        (self.root / ".claude-data").mkdir()
        (self.root / ".claude-data/.credentials.json").write_text("{}")
        result = self.launch("stack-jail.sh", "oracle", "--second")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), ["mint oracle --label second", f"revoke oracle {TOKEN_ID}"])
        self.assert_token_nowhere(result)


class CodexProjectTest(Fixture):
    def setUp(self):
        super().setUp()
        self.project = self.root / "life"
        self.project.mkdir()
        subprocess.run(["git", "init", "-q", str(self.project)], check=True, env=self.env)  # noqa: S603, S607

    def codex(self, *args: str, **env: str) -> subprocess.CompletedProcess:
        return self.launch("codex-jail.sh", "--project", str(self.project), *args, **env)

    def test_the_scope_is_the_jail_name(self):
        result = self.codex("--name", "life-codex")
        self.assertEqual(result.returncode, 0, result.stderr)
        args = self.docker_args(result)
        self.assertIn("JAIL_FORGEJO_SCOPE=life-codex", args)
        self.assertEqual(self.seen.read_text(), "token 0o600")
        self.assertEqual(self.calls(), ["mint life-codex --label codex", f"revoke life-codex {TOKEN_ID}"])
        self.assert_token_nowhere(result)
        self.assertNotIn(TOKEN, (self.project / ".git/config").read_text())

    def test_mono_login_and_a_name_that_is_no_scope_mint_nothing(self):
        for args in (("--mono", "--name", "life-codex"), ("--name", "life-codex", "--login"), ("--name", "Life_Codex")):
            result = self.codex(*args)
            self.assertEqual(result.returncode, 0, (args, result.stderr))
            self.assertEqual(self.calls(), [], args)
            self.assertNotIn("forgejo-token", result.stdout)

    def test_a_forgejo_fault_never_blocks_the_launch(self):
        for mode, expected in (("1", "failed (exit 1)"), ("2", ""), ("hang", "timed out")):
            result = self.codex("--name", "life-codex", FJ_MINT=mode, FORGEJO_JAIL_TIMEOUT="1")
            self.assertEqual(result.returncode, 0, (mode, result.stderr))
            self.assertIn(expected, result.stderr)
            self.assertNotIn("forgejo-token", result.stdout)

    def test_hooks_are_mounted_read_only_and_what_the_session_left_in_git_config_is_reported(self):
        result = self.codex("--name", "life-codex", PLANT=str(self.project))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"{self.project}/.git/hooks:/workspace/life/.git/hooks:ro", self.docker_args(result))
        self.assertIn("git audit (after session)", result.stderr)
        self.assertIn("core.fsmonitor", result.stderr)

    def test_a_project_that_becomes_a_repository_during_the_session_is_audited(self):
        plain = self.root / "notes"
        plain.mkdir()
        result = self.launch("codex-jail.sh", "--project", str(plain), "--name", "notes", PLANT_INIT=str(plain), PLANT=str(plain))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("notes/.git was none, is now dir", result.stderr)

    def test_the_homelab_checkout_as_the_project_gets_no_mint(self):
        subprocess.run(["git", "init", "-q", str(self.root / "homelab")], check=True, env=self.env)  # noqa: S603, S607
        result = self.launch("codex-jail.sh", "--project", str(self.root / "homelab"), "--name", "life-codex")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), [])

    def test_a_name_stays_bound_to_its_project_when_the_binding_inside_the_jail_mount_is_removed(self):
        self.assertEqual(self.codex("--name", "life-codex").returncode, 0)
        (self.root / ".codex-jail/life-codex/project-path").unlink()
        other = self.root / "other"
        other.mkdir()
        self.log.unlink()
        result = self.launch("codex-jail.sh", "--project", str(other), "--name", "life-codex")
        self.assertEqual(result.returncode, 2)
        self.assertEqual(self.calls(), [])

    def test_a_symlinked_hooks_directory_stops_the_launch(self):
        hooks = self.project / ".git/hooks"
        shutil.rmtree(hooks, ignore_errors=True)
        hooks.symlink_to(self.home)
        result = self.codex("--name", "life-codex")
        self.assertEqual(result.returncode, 2)
        self.assertEqual(self.calls(), [])

    def test_mono_keeps_its_launch_no_hooks_mount_no_lock(self):
        result = self.codex("--mono", "--name", "life-codex")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn(".git/hooks", result.stdout)
        self.assertFalse((self.home / ".local/state/claude-jail").exists())


class InContainerRoutingTest(unittest.TestCase):
    """tools/forgejo-git.sh with a fake $HOME and a token file; curl and jq are stubs."""

    HOST = "forgejo.teststuff.net"

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="forgejo-git-test-")
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name)
        self.token_file = self.home / "secrets/forgejo-token"
        self.token_file.parent.mkdir()
        self.token_file.write_text(TOKEN)
        self.bin = self.home / "bin"
        # curl: proves the token came in on stdin and not in argv, answers like /user/repos.
        write_exe(
            self.bin / "curl",
            f'#!/bin/sh\ncase "$*" in *{TOKEN}*) echo ARGV-LEAK > "$HOME/leak";; esac\n'
            f'grep -q "^Authorization: token {TOKEN}$" || exit 22\n'
            'echo \'[{"full_name":"rasmus/life","permissions":{"push":true}},{"full_name":"rasmus/other","permissions":{"push":false}}]\'\n',
        )
        self.env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": str(self.home),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_TERMINAL_PROMPT": "0",
            "JAIL_FORGEJO_TOKEN_FILE": str(self.token_file),
        }
        (self.home / ".gitconfig").write_text(f"[credential]\n\thelper = store --file {self.home}/.git-credentials\n")

    def source(self, shell: str = "sh", then: str = "", **env: str) -> subprocess.CompletedProcess:
        script = f'. "{TOOLS}/forgejo-git.sh"; echo "scope=[$JAIL_FORGEJO_SCOPE] repos=[$JAIL_FORGEJO_REPOS]"; {then}'
        return subprocess.run([shell, "-euc", script], env={**self.env, **env}, text=True, capture_output=True)  # noqa: S603

    def test_a_helper_planted_in_a_checkout_config_is_not_handed_the_token(self):
        repo = self.home / "repo"
        self.git("init", "-q", str(repo))
        self.git("config", "credential.helper", f"store --file {self.home}/planted", cwd=repo)
        approve = f'printf \'protocol=https\\nhost={self.HOST}\\nusername=jail-life-codex\\npassword=%s\\n\\n\' "$(cat "$JAIL_FORGEJO_TOKEN_FILE")"'
        result = self.source(then=f'cd "{repo}" && {approve} | git credential approve', JAIL_FORGEJO_SCOPE="life-codex")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.home / "planted").exists())
        # A session that drops the exported config still has the file-level routing.
        self.assertIn(f"password={TOKEN}\n", self.fill(self.HOST).stdout)

    def git(self, *args: str, stdin: str = "", cwd: Path | None = None) -> subprocess.CompletedProcess:
        return subprocess.run(["git", *args], input=stdin, env=self.env, text=True, capture_output=True, cwd=cwd or self.home)  # noqa: S603, S607

    def fill(self, host: str) -> subprocess.CompletedProcess:
        return self.git("credential", "fill", stdin=f"protocol=https\nhost={host}\npath=rasmus/life.git\n\n")

    def test_the_bot_answers_for_the_forgejo_host_only_and_the_token_is_written_nowhere(self):
        for shell in ("sh", "bash"):
            result = self.source(shell, JAIL_FORGEJO_SCOPE="life-codex")
            self.assertEqual((result.returncode, result.stdout), (0, "scope=[life-codex] repos=[rasmus/life]\n"), result.stderr)
        filled = self.fill(self.HOST)
        self.assertIn("username=jail-life-codex\n", filled.stdout)
        self.assertIn(f"password={TOKEN}\n", filled.stdout)
        for other in ("github.com", "forgejo.teststuff.net.example.org", "example.org"):
            answer = self.fill(other)
            self.assertNotIn(TOKEN, answer.stdout + answer.stderr, other)
        # git "approves" a credential after a successful push: no helper may write it down.
        self.git("credential", "approve", stdin=f"protocol=https\nhost={self.HOST}\nusername=jail-life-codex\npassword={TOKEN}\n\n")
        self.assertFalse((self.home / "leak").exists())
        for path in self.home.rglob("*"):
            if path.is_file() and path != self.token_file and path.parent != self.bin:
                self.assertNotIn(TOKEN, path.read_text(), path)

    def test_an_ssh_remote_is_used_over_https_and_the_checkout_config_is_untouched(self):
        self.source(JAIL_FORGEJO_SCOPE="life-codex")
        repo = self.home / "repo"
        self.git("init", "-q", str(repo))
        self.git("remote", "add", "origin", f"ssh://git@{self.HOST}/rasmus/life.git", cwd=repo)
        self.git("remote", "add", "scp", f"git@{self.HOST}:rasmus/life.git", cwd=repo)
        self.git("remote", "add", "hub", "git@github.com:teststuffstash/x.git", cwd=repo)
        before = (repo / ".git/config").read_text()
        for remote, url in (
            ("origin", f"https://{self.HOST}/rasmus/life.git"),
            ("scp", f"https://{self.HOST}/rasmus/life.git"),
            ("hub", "git@github.com:teststuffstash/x.git"),
        ):
            self.assertEqual(self.git("ls-remote", "--get-url", remote, cwd=repo).stdout.strip(), url)
        self.assertEqual((repo / ".git/config").read_text(), before)

    def test_no_scope_a_bad_scope_or_no_token_file_means_no_credential(self):
        cases = [{}, {"JAIL_FORGEJO_SCOPE": "x; touch pwned"}, {"JAIL_FORGEJO_SCOPE": "-x"}]
        cases.append({"JAIL_FORGEJO_SCOPE": "life-codex", "JAIL_FORGEJO_TOKEN_FILE": str(self.home / "missing")})
        cases.append({"JAIL_FORGEJO_SCOPE": "life-codex", "JAIL_FORGEJO_TOKEN_FILE": str(self.token_file) + "'; touch pwned; '"})
        for env in cases:
            result = self.source(**env)
            self.assertEqual((result.returncode, result.stdout), (0, "scope=[] repos=[]\n"), (env, result.stderr))
            self.assertNotIn(TOKEN, self.fill(self.HOST).stdout)
        self.assertEqual(list(self.home.rglob("pwned")), [])

    def test_forgejo_not_answering_leaves_the_credential_and_an_empty_repo_list(self):
        write_exe(self.bin / "curl", "#!/bin/sh\nexit 7\n")
        result = self.source(JAIL_FORGEJO_SCOPE="life-codex")
        self.assertEqual((result.returncode, result.stdout), (0, "scope=[life-codex] repos=[]\n"), result.stderr)
        self.assertIn(f"password={TOKEN}\n", self.fill(self.HOST).stdout)


if __name__ == "__main__":
    unittest.main()
