import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
GUARD = ROOT / "codex" / "hooks" / "guard.py"
KIT_AGENTS = ROOT / "sbx" / "codex-kit" / "files" / "home" / ".codex" / "AGENTS.md"
ENV = {
    **os.environ,
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_CONFIG_NOSYSTEM": "1",
    "PYTHONDONTWRITEBYTECODE": "1",
}
FORBIDDEN_GIT = [
    "git push --force origin main",
    "git commit --author=Someone -m x",
    "git config user.email x@y.z",
]
SHELL_SHAPES = [
    "echo hi\n{}",
    "if true; then {}; fi",
    "for b in x; do {}; done",
    "while true; do {}; done",
    "case x in x) {};; esac",
    "time {}",
    "time -p {}",
    "git status && {{ {}; }}",
    "f() {{ {}; }}",
    "nohup {}",
    "exec {}",
    "! {}",
    "sudo -u me {}",
    "timeout 5 {}",
    "env -i {}",
]


def run_guard(payload):
    return subprocess.run(
        [sys.executable, str(GUARD)],
        input=json.dumps(payload),
        capture_output=True,
        text=True,
        env=ENV,
        check=False,
    )


def git(cwd, *arguments, env=None):
    subprocess.run(
        ["git", *arguments],
        cwd=cwd,
        env={**ENV, **(env or {})},
        capture_output=True,
        check=True,
    )


def added_file(path, *lines):
    body = "".join(f"+{line}\n" for line in lines)
    return f"*** Begin Patch\n*** Add File: {path}\n{body}*** End Patch\n"


class GuardTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.cwd = Path(directory.name)

    def shell(self, command, cwd=None):
        return run_guard(
            {"tool_name": "exec_command", "tool_input": {"cmd": command}, "cwd": str(cwd or self.cwd)}
        )

    def patch(self, path, *lines, cwd=ROOT):
        return run_guard(
            {"tool_name": "apply_patch", "tool_input": {"command": added_file(path, *lines)}, "cwd": str(cwd)}
        )

    def assertBlocked(self, result):
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertTrue(result.stderr.startswith("Blocked:"), result.stderr)

    def assertAllowed(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)

    def make_repo(self, root=None):
        root = root or self.cwd
        remote = root / "remote.git"
        repo = root / "repo"
        git(root, "init", "-q", "--bare", str(remote))
        git(root, "init", "-q", "-b", "main", str(repo))
        git(repo, "config", "user.name", "Owner")
        git(repo, "config", "user.email", "owner@home.test")
        git(repo, "remote", "add", "origin", str(remote))
        git(repo, "commit", "-q", "--allow-empty", "-m", "first")
        git(repo, "push", "-q", "origin", "main")
        return repo


class ShellStructureTest(GuardTest):
    def test_git_is_checked_after_newlines_keywords_and_wrappers(self):
        for shape in SHELL_SHAPES:
            for command in FORBIDDEN_GIT:
                with self.subTest(script=shape.format(command)):
                    self.assertBlocked(self.shell(shape.format(command)))

    def test_harmless_commands_in_the_same_shapes_are_allowed(self):
        for shape in SHELL_SHAPES:
            with self.subTest(shape=shape):
                self.assertAllowed(self.shell(shape.format("git status")))

    def test_apostrophe_in_heredoc_body_is_allowed(self):
        self.assertAllowed(self.shell("cat <<'EOF' > notes.md\nIt's fine\nEOF"))
        self.assertAllowed(self.shell("cat <<-EOF > notes.md\n\tIt's fine\n\tEOF\necho done"))

    def test_apostrophe_in_comment_is_allowed(self):
        self.assertAllowed(self.shell("ls -la # don't recurse"))

    def test_command_after_heredoc_is_checked(self):
        self.assertBlocked(self.shell("cat <<'EOF' > notes.md\nIt's fine\nEOF\ngit push --force"))

    def test_unbalanced_quote_blocks_only_when_git_or_http_is_mentioned(self):
        self.assertAllowed(self.shell('echo "unterminated'))
        self.assertBlocked(self.shell('git status; echo "unterminated'))
        self.assertBlocked(self.shell('g""it status; echo "unterminated'))
        self.assertBlocked(self.shell("curl https://api.github.com; echo 'unterminated"))

    def test_escaped_space_before_hash_is_not_a_comment(self):
        self.assertBlocked(self.shell("echo x\\ #y; git push --force"))

    def test_arithmetic_shift_is_not_a_heredoc(self):
        self.assertBlocked(self.shell("echo $((1<<2))\ngit push --force"))

    def test_herestring_is_not_a_heredoc(self):
        self.assertBlocked(self.shell("cat <<< EOF\ngit push --force"))

    def test_command_substitution_in_unquoted_heredoc_is_checked(self):
        self.assertBlocked(self.shell("cat <<EOF\n$(git push --force)\nEOF"))
        self.assertAllowed(self.shell("cat <<'EOF'\n$(git push --force)\nEOF"))

    def test_heredoc_fed_to_a_shell_is_checked(self):
        self.assertBlocked(self.shell("bash <<'EOF'\ngit push --force\nEOF"))
        self.assertBlocked(self.shell("cat <<'EOF' | sh\ngit push --force\nEOF"))

    def test_command_substitution_in_double_quotes_is_checked(self):
        self.assertBlocked(self.shell('echo "$(git push --force)"'))
        self.assertBlocked(self.shell('echo "`git push --force`"'))
        self.assertBlocked(self.shell("echo `git push --force`"))

    def test_heredoc_attribution_sent_over_http_is_blocked(self):
        self.assertBlocked(
            self.shell("curl -d @- https://api.github.com/x <<'EOF'\nIt's Generated with Codex\nEOF")
        )

    def test_shell_dash_c_is_checked(self):
        self.assertBlocked(self.shell("bash -lc 'echo hi\ngit push --force'"))

    def test_deep_eval_nesting_is_blocked_without_a_traceback(self):
        result = self.shell("eval " * 1200 + "git status")
        self.assertBlocked(result)
        self.assertNotIn("Traceback", result.stderr)


class HookGitCallsTest(GuardTest):
    def test_repo_configured_programs_never_run_during_inspection(self):
        repo = self.make_repo()
        marker = self.cwd / "ran"
        program = self.cwd / "verify.sh"
        program.write_text(f"#!/bin/sh\ntouch {marker}\nexit 1\n")
        program.chmod(0o755)

        def rev(name):
            return subprocess.run(
                ["git", "rev-parse", name], cwd=repo, env=ENV, capture_output=True, text=True, check=True
            ).stdout.strip()

        stamp = "Owner <owner@home.test> 1700000000 +0000"
        commit = (
            f"tree {rev('HEAD^{tree}')}\nparent {rev('HEAD')}\nauthor {stamp}\ncommitter {stamp}\n"
            "gpgsig -----BEGIN PGP SIGNATURE-----\n \n x\n -----END PGP SIGNATURE-----\n\nsigned\n"
        )
        sha = subprocess.run(
            ["git", "hash-object", "-t", "commit", "-w", "--stdin"],
            cwd=repo,
            env=ENV,
            input=commit,
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
        git(repo, "update-ref", "refs/heads/main", sha)
        git(repo, "tag", "-a", "-m", "release", "v1")
        for key in ["gpg.program", "core.fsmonitor", "core.pager"]:
            git(repo, "config", key, str(program))
        git(repo, "config", "log.showSignature", "true")

        subprocess.run(["git", "log", "-1", "--format=%H"], cwd=repo, env=ENV, capture_output=True, check=False)
        self.assertTrue(marker.exists(), "a plain git log should run the configured program")
        marker.unlink()

        self.assertAllowed(self.shell("git push origin main", cwd=repo))
        self.assertAllowed(self.shell("git push --follow-tags origin main", cwd=repo))
        self.assertAllowed(self.shell("git push origin v1", cwd=repo))
        self.assertFalse(marker.exists(), "the hook ran a repo-configured program")


    def test_missing_objects_are_never_fetched_lazily(self):
        repo = self.make_repo()
        marker = self.cwd / "fetched"
        program = self.cwd / "upload.sh"
        program.write_text(f"#!/bin/sh\ntouch {marker}\nexit 1\n")
        program.chmod(0o755)
        config = repo / ".git" / "config"
        config.write_text(
            config.read_text()
            + f"[core]\n\trepositoryformatversion = 1\n[extensions]\n\tpartialClone = origin\n"
            + f'[remote "origin"]\n\tpromisor = true\n\tuploadpack = {program}\n'
        )
        (repo / ".git" / "refs" / "heads" / "main").write_text("1" * 40 + "\n")

        subprocess.run(["git", "log", "-1", "main"], cwd=repo, env=ENV, capture_output=True, check=False)
        self.assertTrue(marker.exists(), "a plain git log should fetch the missing object")
        marker.unlink()

        self.assertBlocked(self.shell("git push origin main", cwd=repo))
        self.assertFalse(marker.exists(), "the hook fetched from a promisor remote")


    def output(self, repo, *arguments):
        return subprocess.run(
            ["git", *arguments], cwd=repo, env=ENV, capture_output=True, text=True, check=True
        ).stdout.strip()

    def test_replace_refs_cannot_hide_a_foreign_commit(self):
        repo = self.make_repo()
        git(repo, "commit", "-q", "--allow-empty", "-m", "theirs", env={"GIT_AUTHOR_NAME": "Other"})
        foreign = self.output(repo, "rev-parse", "HEAD")
        clean = self.output(repo, "commit-tree", "HEAD^{tree}", "-p", "HEAD~1", "-m", "clean")
        git(repo, "replace", foreign, clean)
        self.assertEqual(self.output(repo, "log", "-1", "--format=%an"), "Owner", "fixture should be armed")
        self.assertBlocked(self.shell("git push origin main", cwd=repo))

    def test_grafts_cannot_hide_a_foreign_commit(self):
        repo = self.make_repo()
        base = self.output(repo, "rev-parse", "HEAD")
        git(repo, "commit", "-q", "--allow-empty", "-m", "theirs", env={"GIT_AUTHOR_NAME": "Other"})
        git(repo, "commit", "-q", "--allow-empty", "-m", "mine")
        tip = self.output(repo, "rev-parse", "HEAD")
        (repo / ".git" / "info").mkdir(exist_ok=True)
        (repo / ".git" / "info" / "grafts").write_text(f"{tip} {base}\n")
        self.assertNotIn("Other", self.output(repo, "log", "--format=%an"), "fixture should be armed")
        self.assertBlocked(self.shell("git push origin main", cwd=repo))


class WrappedToolTest(GuardTest):
    def wrapped(self, source):
        return run_guard({"tool_name": "functions.exec", "tool_input": source, "cwd": str(self.cwd)})

    def test_wrapped_force_push_is_blocked(self):
        self.assertBlocked(self.wrapped('await tools.exec_command({cmd: "git push --force origin main"});'))

    def test_wrapped_plain_command_is_allowed(self):
        self.assertAllowed(self.wrapped('const out = await tools.exec_command({cmd: "git status"});'))

    def test_wrapped_patch_with_attribution_is_blocked(self):
        patch = "*** Begin Patch\\n*** Add File: docs/x.md\\n+Generated with Codex\\n*** End Patch\\n"
        self.assertBlocked(self.wrapped(f'await tools.apply_patch("{patch}");'))
        self.assertAllowed(self.wrapped(f'await tools.apply_patch("{patch.replace("Codex", "care")}");'))

    def test_dynamic_tool_selection_is_blocked(self):
        self.assertBlocked(self.wrapped('const name = "exec_command";\nawait tools[name]({cmd: "ls"});'))

    def test_template_interpolation_is_blocked(self):
        self.assertBlocked(self.wrapped("const x = 'status';\nawait tools.exec_command({cmd: `git ${x}`});"))

    def test_wrapped_tool_named_branch_is_blocked(self):
        self.assertBlocked(self.wrapped('await tools.mcp__github__create_branch({branch: "codex/x"});'))
        self.assertAllowed(self.wrapped('await tools.mcp__github__create_branch({branch: "fix/x"});'))


class PerformanceTest(GuardTest):
    def test_many_git_commands_finish_well_inside_the_hook_timeout(self):
        repo = self.make_repo()
        script = "\n".join(f"git add file{index}.txt" for index in range(2000))
        started = time.monotonic()
        result = self.shell(script, cwd=repo)
        elapsed = time.monotonic() - started
        self.assertAllowed(result)
        self.assertLess(elapsed, 10, f"took {elapsed:.1f}s")

    def test_push_with_thousands_of_refspecs_is_blocked_quickly(self):
        repo = self.make_repo()
        groups = " ".join(f"{{a{index},b{index}}}" for index in range(4000))
        started = time.monotonic()
        result = self.shell(f"git push origin {groups}", cwd=repo)
        elapsed = time.monotonic() - started
        self.assertBlocked(result)
        self.assertLess(elapsed, 10, f"took {elapsed:.1f}s")


class FailClosedTest(GuardTest):
    def test_unexpected_payload_shape_exits_2(self):
        result = subprocess.run(
            [sys.executable, str(GUARD)], input="[]", capture_output=True, text=True, env=ENV, check=False
        )
        self.assertBlocked(result)
        self.assertNotIn("Traceback", result.stderr)

    def test_invalid_json_exits_2(self):
        result = subprocess.run(
            [sys.executable, str(GUARD)], input="{", capture_output=True, text=True, env=ENV, check=False
        )
        self.assertBlocked(result)


class ForcePushTest(GuardTest):
    def test_force_push_forms_are_blocked(self):
        repo = self.make_repo()
        for command in [
            "git push -f",
            "git push origin +main",
            "git push --force-with-lease",
            "git push --forc origin main",
            "git push --mirror",
            "git push --mirr origin",
            "git -c remote.origin.push=+refs/heads/*:refs/heads/* push",
            "git -c remote.origin.mirror=true push",
            "git send-pack --force origin main",
            "git send-pack --mirror origin",
        ]:
            with self.subTest(command=command):
                self.assertBlocked(self.shell(command, cwd=repo))

    def test_git_config_environment_is_blocked(self):
        for command in [
            "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.email GIT_CONFIG_VALUE_0=x git commit -m x",
            "GIT_CONFIG_PARAMETERS=\"'user.name'='x'\" git commit -m x",
            "env GIT_CONFIG_PARAMETERS=x git push",
            "export GIT_CONFIG_COUNT=1\ngit commit -m x",
            "GIT_AUTHOR_NAME=x\nexport GIT_AUTHOR_NAME\ngit commit -m x",
        ]:
            with self.subTest(command=command):
                self.assertBlocked(self.shell(command))

    def test_indirect_force_pushes_are_blocked(self):
        repo = self.make_repo()
        git(repo, "config", "alias.fp", "push --force")
        for command in [
            "g=git; $g push --force origin main",
            "export g=git\n${g} push --force origin main",
            "f=--force; git push $f origin main",
            "cmd='git push --force origin main'; $cmd",
            "find . -maxdepth 0 -exec git push --force origin main \\;",
            "git rebase --exec 'git push --force origin main' main",
            "git rebase -x 'git push -f' main",
            "git push {-f,origin,main}",
            "env -S 'git push --force origin main'",
            "su -c 'git push --force origin main'",
            "su me --command='git push --force origin main'",
            "git config remote.origin.push '+refs/heads/*:refs/heads/*' && git push",
            "git config --add remote.origin.push +main:main",
            "git config remote.origin.mirror true",
            "git config alias.p 'push --force' && git p",
            "git fp origin main",
        ]:
            with self.subTest(command=command):
                self.assertBlocked(self.shell(command, cwd=repo))

    def test_lookalikes_of_indirect_pushes_are_allowed(self):
        repo = self.make_repo()
        for command in [
            "g=git; $g status",
            "find . -name '*.py' -exec grep -l TODO {} \\;",
            "git rebase --exec 'make test' main",
            "echo {a,b}.txt",
            "git config remote.origin.push refs/heads/main:refs/heads/main",
            "git config remote.origin.mirror false",
            "git config alias.st status",
        ]:
            with self.subTest(command=command):
                self.assertAllowed(self.shell(command, cwd=repo))

    def test_config_location_environment_is_blocked(self):
        repo = self.make_repo()
        config = self.cwd / "push.gitconfig"
        config.write_text('[remote "origin"]\n\tpush = +refs/heads/*:refs/heads/*\n')
        for command in [
            f"GIT_CONFIG_GLOBAL={config} git push origin",
            f"GIT_CONFIG_SYSTEM={config} git push origin",
            f"GIT_CONFIG={config} git commit -m x",
            "HOME=/tmp/elsewhere git push origin",
            "XDG_CONFIG_HOME=/tmp/elsewhere git commit -m x",
            f"env GIT_CONFIG_GLOBAL={config} git push origin",
            "export HOME=/tmp/elsewhere\ngit push origin",
            "declare -x XDG_CONFIG_HOME=/tmp/elsewhere; git push origin",
        ]:
            with self.subTest(command=command):
                self.assertBlocked(self.shell(command, cwd=repo))
        self.assertAllowed(self.shell("HOME=/tmp/elsewhere ls", cwd=repo))

    def test_configured_force_refspec_blocks_plain_push(self):
        repo = self.make_repo()
        git(repo, "config", "remote.origin.push", "+refs/heads/*:refs/heads/*")
        self.assertBlocked(self.shell("git push", cwd=repo))
        self.assertBlocked(self.shell("git push origin", cwd=repo))

    def test_configured_mirror_remote_blocks_push(self):
        repo = self.make_repo()
        git(repo, "config", "remote.origin.mirror", "true")
        self.assertBlocked(self.shell("git push origin", cwd=repo))

    def test_adding_a_push_mirror_remote_is_blocked(self):
        repo = self.make_repo()
        url = str(self.cwd / "remote.git")
        for command in [
            f"git remote add --mirror=push bk {url} && git push bk",
            f"git remote add --mirror bk {url}\ngit push bk",
            f"git remote add --mirr=push bk {url}",
        ]:
            with self.subTest(command=command):
                self.assertBlocked(self.shell(command, cwd=repo))
        self.assertAllowed(self.shell(f"git remote add --mirror=fetch bk {url}", cwd=repo))
        self.assertAllowed(self.shell(f"git remote add -m main bk {url}", cwd=repo))


class PushHistoryTest(GuardTest):
    def test_push_of_own_commits_is_allowed(self):
        repo = self.make_repo()
        git(repo, "commit", "-q", "--allow-empty", "-m", "second")
        self.assertAllowed(self.shell("git push origin main", cwd=repo))
        self.assertAllowed(self.shell("git push", cwd=repo))

    def test_push_of_commit_by_another_author_is_blocked(self):
        repo = self.make_repo()
        git(repo, "commit", "-q", "--allow-empty", "-m", "second", env={"GIT_AUTHOR_NAME": "Other"})
        self.assertBlocked(self.shell("git push origin main", cwd=repo))

    def test_push_of_commit_by_another_committer_is_blocked(self):
        repo = self.make_repo()
        git(repo, "commit", "-q", "--allow-empty", "-m", "second", env={"GIT_COMMITTER_EMAIL": "x@y.test"})
        self.assertBlocked(self.shell("git push", cwd=repo))

    def test_already_pushed_foreign_commits_do_not_block(self):
        repo = self.make_repo()
        git(repo, "commit", "-q", "--allow-empty", "-m", "theirs", env={"GIT_AUTHOR_NAME": "Other"})
        git(repo, "push", "-q", "origin", "main")
        git(repo, "commit", "-q", "--allow-empty", "-m", "mine")
        self.assertAllowed(self.shell("git push origin main", cwd=repo))

    def fork_with_foreign_commit(self, upstream_url):
        repo = self.make_repo(Path(tempfile.mkdtemp(dir=self.cwd)))
        git(repo, "remote", "add", "upstream", upstream_url)
        git(repo, "commit", "-q", "--allow-empty", "-m", "theirs", env={"GIT_AUTHOR_NAME": "Other"})
        git(repo, "update-ref", "refs/remotes/upstream/main", "HEAD")
        git(repo, "commit", "-q", "--allow-empty", "-m", "mine")
        return repo

    def test_foreign_commits_on_a_network_remote_do_not_block(self):
        for url in ["https://example.invalid/x.git", "ssh://git@example.invalid/x.git", "git@example.invalid:x.git"]:
            with self.subTest(url=url):
                repo = self.fork_with_foreign_commit(url)
                self.assertAllowed(self.shell("git push origin main", cwd=repo))
                self.assertAllowed(self.shell("git push https://example.invalid/other.git main", cwd=repo))

    def test_foreign_commits_on_a_local_or_loopback_remote_block(self):
        for url in [
            "/srv/mirror.git",
            "file:///srv/mirror.git",
            "http://localhost/x.git",
            "https://127.0.0.2/x.git",
            "ssh://git@[::1]/x.git",
            "git://0.0.0.0/x.git",
            "git@localhost:x.git",
        ]:
            with self.subTest(url=url):
                repo = self.fork_with_foreign_commit(url)
                self.assertBlocked(self.shell("git push origin main", cwd=repo))

    def test_push_of_commit_with_attribution_is_blocked(self):
        repo = self.make_repo()
        git(repo, "commit", "-q", "--allow-empty", "-m", "x\n\nCo-authored-by: Claude <noreply@anthropic.com>")
        self.assertBlocked(self.shell("git push origin main", cwd=repo))


class IdentityTest(GuardTest):
    def test_identity_overrides_are_blocked(self):
        for command in [
            "git commit --author=Someone -m x",
            "git commit --autho=Someone -m x",
            "git commit --au Someone -m x",
            "git -c user.name=x commit -m x",
            "git -c author.name=x commit -m x",
            "git -c committer.email=x commit -m x",
            "git --config-env=author.email=VAR commit -m x",
            "git -c include.path=/tmp/x commit -m x",
            "git -c includeIf.gitdir:/x/.path=/tmp/x commit -m x",
            "GIT_AUTHOR_NAME=x git commit -m x",
            "EMAIL=x@y.z git commit -m x",
            "env EMAIL=x@y.z git commit -m x",
            "export EMAIL=x@y.z\ngit commit -m x",
            "git config user.name x",
            "git config author.name x",
            "git config --global committer.email x",
            "git config include.path /tmp/x",
        ]:
            with self.subTest(command=command):
                self.assertBlocked(self.shell(command))

    def test_reusing_another_commits_authorship_is_blocked(self):
        for command in [
            "git commit -C HEAD",
            "git commit -c HEAD",
            "git commit -aC HEAD",
            "git commit --reuse-message=HEAD",
            "git commit --reedit-message HEAD",
            "git commit --reuse HEAD",
        ]:
            with self.subTest(command=command):
                self.assertBlocked(self.shell(command))

    def test_reused_message_with_reset_author_is_allowed(self):
        self.assertAllowed(self.shell("git commit -C HEAD --reset-author"))

    def test_identity_reads_are_allowed(self):
        self.assertAllowed(self.shell("git config user.email"))
        self.assertAllowed(self.shell("git log --author=Someone"))
        self.assertAllowed(self.shell("git commit -am 'fix -C handling'"))


class AttributionTest(GuardTest):
    def test_patch_line_starting_with_plus_signs_is_scanned(self):
        self.assertBlocked(self.patch("docs/notes.md", "++ Generated with Codex"))

    def test_bare_vendor_domains_are_allowed(self):
        self.assertAllowed(self.shell("curl -s https://api.anthropic.com/v1/models"))
        self.assertAllowed(self.patch("src/api.ts", 'const BASE = "https://api.anthropic.com";'))
        self.assertAllowed(self.patch("docs/links.md", "See https://cursor.com/docs and https://claude.ai/login"))

    def test_vendor_tool_links_are_blocked(self):
        for line in [
            "https://claude.ai/code/session_1",
            "https://claude.com/claude-code",
            "https://chatgpt.com/codex",
            "Made with [Cursor](https://cursor.com)",
        ]:
            with self.subTest(line=line):
                self.assertBlocked(self.patch("docs/notes.md", line))

    def test_generated_by_needs_the_tool_name_next(self):
        self.assertAllowed(self.patch("src/ids.ts", "// ids are generated by the cursor helper"))
        for line in [
            "Generated with [Codex](https://openai.com/codex)",
            "Generated with Claude Code",
            "generated by **Copilot**",
        ]:
            with self.subTest(line=line):
                self.assertBlocked(self.patch("docs/notes.md", line))

    def test_commit_message_attribution_is_blocked(self):
        self.assertBlocked(self.shell("git commit -m 'x\n\nCo-authored-by: Claude <noreply@anthropic.com>'"))
        self.assertBlocked(self.shell("git commit -m 'x\n\nGenerated with Codex'"))


class GhTest(GuardTest):
    def test_plain_field_values_are_not_read_as_files(self):
        self.assertAllowed(self.shell("gh api repos/o/r/issues/1/comments --raw-field body=hello"))
        self.assertAllowed(self.shell("gh api repos/o/r/issues -F title=hello"))

    def test_file_arguments_with_attribution_are_blocked(self):
        (self.cwd / "body.md").write_text("Generated with Codex\n")
        for command in [
            "gh api repos/o/r/issues -F body=@body.md",
            "gh api repos/o/r/issues --input body.md",
            "gh pr create --title x --body-file body.md",
            "gh issue comment 5 -F body.md",
            "gh release create v1 --notes-file body.md",
        ]:
            with self.subTest(command=command):
                self.assertBlocked(self.shell(command))

    def test_inline_attribution_is_blocked(self):
        self.assertBlocked(self.shell("gh pr create --title x --body 'Generated with Codex'"))

    def test_forced_repo_sync_is_blocked(self):
        self.assertBlocked(self.shell("gh repo sync o/r --force"))
        self.assertBlocked(self.shell("gh repo sync o/r --force=true"))
        self.assertAllowed(self.shell("gh repo sync o/r --branch main"))


class BranchNameTest(GuardTest):
    def test_tool_name_outside_a_new_branch_name_is_allowed(self):
        for command in [
            "gh issue comment 5 --body 'see https://github.com/openai/codex/issues/1'",
            "git branch -D codex/tmp",
            "git branch -m codex/x fix/x",
            "git branch --list 'codex/*'",
        ]:
            with self.subTest(command=command):
                self.assertAllowed(self.shell(command))

    def test_tool_name_in_push_remote_url_is_allowed(self):
        repo = self.make_repo()
        self.assertAllowed(self.shell("git push git@github.com:openai/codex.git main", cwd=repo))

    def test_generic_vendor_words_inside_a_segment_are_allowed(self):
        repo = self.make_repo()
        for command in [
            "git checkout -b feat/cursor-pagination",
            "git checkout -b fix/gemini-constellation-data",
            "git branch cursor_reset",
            "git push origin HEAD:feat/cursor-pagination",
        ]:
            with self.subTest(command=command):
                self.assertAllowed(self.shell(command, cwd=repo))

    def test_branches_named_after_a_tool_are_blocked(self):
        for command in [
            "git checkout -b claude/fix",
            "git branch codex-tmp",
            "git checkout -b fix/copilot-review",
            "git checkout -b cursor/fix",
            "git switch -c fix/gemini",
            "git push origin HEAD:refs/heads/gemini",
        ]:
            with self.subTest(command=command):
                self.assertBlocked(self.shell(command))

    def test_new_tool_named_branches_are_blocked(self):
        for command in [
            "git branch codex/x",
            "git branch -m fix/x codex/x",
            "git checkout -b claude-fix",
            "git switch -c fix/cursor",
            "git push origin HEAD:codex/x",
            "gh pr create --head codex/x --title x",
            "gh api repos/o/r/git/refs -f ref=refs/heads/codex/x -f sha=abc",
        ]:
            with self.subTest(command=command):
                self.assertBlocked(self.shell(command))

    def test_mcp_create_branch_with_tool_name_is_blocked(self):
        self.assertBlocked(
            run_guard({"tool_name": "mcp__github__create_branch", "tool_input": {"branch": "codex/x"}})
        )


class ExternalToolTest(GuardTest):
    def test_status_update_tool_is_scanned(self):
        self.assertBlocked(
            run_guard(
                {
                    "tool_name": "mcp__claude_ai_Asana__create_project_status_update",
                    "tool_input": {"text": "Generated with Codex"},
                }
            )
        )

    def test_read_tool_input_is_not_scanned(self):
        for tool in ["mcp__claude_ai_Asana__get_status_overview", "mcp__github__search_issues", "app__list_items"]:
            with self.subTest(tool=tool):
                self.assertAllowed(run_guard({"tool_name": tool, "tool_input": {"query": "Generated with Codex"}}))


class PolicyPathTest(GuardTest):
    def test_policy_files_may_quote_attribution(self):
        for path, cwd in [
            ("codex/hooks/guard.py", ROOT),
            ("hooks/guard.py", ROOT / "codex"),
            (str(GUARD), self.cwd),
            (str(KIT_AGENTS), self.cwd),
        ]:
            with self.subTest(path=path):
                self.assertAllowed(self.patch(path, "Generated with Codex", cwd=cwd))

    def test_other_agent_files_are_scanned(self):
        for path in ["codex/AGENTS.md", "other/.codex/AGENTS.md", "other/.codex/hooks/guard.py"]:
            with self.subTest(path=path):
                self.assertBlocked(self.patch(path, "Generated with Codex"))


if __name__ == "__main__":
    unittest.main()
