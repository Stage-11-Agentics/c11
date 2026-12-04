#!/usr/bin/env python3
"""A staged app replaces an earlier copy of itself on the Tart host.

c11h's app carries a read-only Helpers folder. When a run stopped after staging it, the next run
with the same id could not extract over that copy, and the migration e2e failed before any check.
Runs scripts/sandbox-common.sh's sandbox_stage_tar under a throwaway HOME, with the Tart host
set to `local` and to a host reached through a stand-in `ssh`, so no real ~/.c11-sandbox state or
remote host is touched. The stand-in joins its arguments and hands them to a login shell (zsh, as
on a Mac, where zsh exists) with stdin forwarded, all of it, unless given -n, as ssh does. The
guest's clear line is checked through the same quoting run.sh gives it.
"""
import os
import pathlib
import shutil
import stat
import subprocess
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parents[1]
REL = ".c11-sandbox/mig-apps/run-1"
LOGIN_SHELL = shutil.which("zsh") or "/bin/sh"

FAKE_SSH = r'''#!/usr/bin/env python3
import subprocess, sys
args = sys.argv[1:]
no_stdin = "-n" in args
while args and args[0].startswith("-"):
    args = args[2:] if args[0] == "-o" else args[1:]
command = " ".join(args[1:])  # args[0] is the host; ssh joins the rest into one command line
data = b"" if no_stdin else sys.stdin.buffer.read()
sys.exit(subprocess.run([LOGIN_SHELL, "-c", command], input=data).returncode)
'''


class StageTarTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.src = self.root / "src"
        self.src.mkdir()

    def tearDown(self):
        for dirpath, dirnames, _ in os.walk(self.root):
            for d in dirnames:
                p = os.path.join(dirpath, d)
                if not os.path.islink(p):
                    os.chmod(p, 0o755)
        self.tmp.cleanup()

    host = "local"

    def env(self):
        env = {k: v for k, v in os.environ.items() if not k.startswith(("C11_", "CMUX_"))}
        env.update(HOME=str(self.home), C11_SANDBOX_HOST=self.host)
        if self.host != "local":
            bin_dir = self.root / "bin"
            bin_dir.mkdir(exist_ok=True)
            ssh = bin_dir / "ssh"
            if not ssh.exists():
                ssh.write_text(FAKE_SSH.replace("LOGIN_SHELL", repr(LOGIN_SHELL)))
                ssh.chmod(0o755)
            env["PATH"] = f"{bin_dir}:{env.get('PATH', '/usr/bin:/bin')}"
        return env

    def make_app(self, name, text):
        helpers = self.src / name / "Contents" / "Helpers"
        if helpers.exists():
            os.chmod(helpers, 0o755)
        helpers.mkdir(parents=True, exist_ok=True)
        (helpers / "herdr-core").write_text(text)
        os.chmod(helpers, 0o555)

    def stage(self, name, function="sandbox_stage_tar"):
        pack = subprocess.Popen(["tar", "-C", str(self.src), "-cf", "-", name], stdout=subprocess.PIPE,
                                env={**self.env(), "COPYFILE_DISABLE": "1"})
        run = subprocess.run(["bash", "-c", f'source scripts/sandbox-common.sh; {function} "$1" "$2"', "_", REL, name],
                             stdin=pack.stdout, cwd=REPO, env=self.env(), capture_output=True, text=True)
        pack.stdout.close()
        self.assertEqual(pack.wait(), 0)
        return run

    def staged(self, name):
        return self.home / REL / name / "Contents" / "Helpers" / "herdr-core"

    def test_a_second_staging_over_a_read_only_copy_replaces_it(self):
        for name in ("c11h.app", "c11 DEV c11-716.app"):
            with self.subTest(name=name):
                self.make_app(name, "first")
                first = self.stage(name)
                self.assertEqual(first.returncode, 0, first.stderr)
                self.assertEqual(self.staged(name).read_text(), "first")
                self.assertFalse(os.stat(self.staged(name).parent).st_mode & stat.S_IWUSR,
                                 "the staged Helpers folder should stay read-only, as the stopped run left it")
                if os.geteuid() != 0:
                    self.make_app(name, "old path")
                    old = self.stage(name, function='sandbox_extract_tar "$1" #')
                    self.assertNotEqual(old.returncode, 0, "extracting over a read-only copy was expected to fail")
                self.make_app(name, "second")
                second = self.stage(name)
                self.assertEqual(second.returncode, 0, second.stderr)
                self.assertEqual(self.staged(name).read_text(), "second")

    def test_a_link_at_the_staged_name_is_removed_without_touching_its_target(self):
        outside = self.root / "outside"
        outside.mkdir()
        (outside / "keep").write_text("keep")
        os.chmod(outside, 0o555)
        parent = self.home / REL
        parent.mkdir(parents=True)
        (parent / "c11h.app").symlink_to(outside)
        self.make_app("c11h.app", "fresh")
        run = self.stage("c11h.app")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse((parent / "c11h.app").is_symlink())
        self.assertEqual(self.staged("c11h.app").read_text(), "fresh")
        self.assertEqual(stat.S_IMODE(os.stat(outside).st_mode), 0o555)
        self.assertEqual((outside / "keep").read_text(), "keep")

    def test_a_dangling_link_at_the_staged_name_is_removed(self):
        parent = self.home / REL
        parent.mkdir(parents=True)
        (parent / "c11h.app").symlink_to(self.root / "gone")
        self.make_app("c11h.app", "fresh")
        run = self.stage("c11h.app")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.staged("c11h.app").read_text(), "fresh")

    def test_a_link_inside_the_earlier_copy_leaves_its_target_alone(self):
        outside = self.root / "outside"
        outside.mkdir()
        (outside / "keep").write_text("keep")
        os.chmod(outside / "keep", 0o444)
        os.chmod(outside, 0o555)
        self.make_app("c11h.app", "first")
        self.assertEqual(self.stage("c11h.app").returncode, 0)
        contents = self.home / REL / "c11h.app" / "Contents"
        (contents / "Frameworks").symlink_to(outside)
        os.chmod(contents, 0o555)
        self.make_app("c11h.app", "second")
        run = self.stage("c11h.app")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.staged("c11h.app").read_text(), "second")
        self.assertEqual(stat.S_IMODE(os.stat(outside).st_mode), 0o555)
        self.assertEqual(stat.S_IMODE(os.stat(outside / "keep").st_mode), 0o444)

    def test_the_guests_clear_line_survives_run_shs_quoting(self):
        # run.sh (zsh) writes the line into the Tart host's bash script with printf %q, and the
        # guest's login shell runs what ssh hands it.
        guest = self.root / "migw-apps"
        app = guest / "c11 DEV (2).app" / "Contents" / "Helpers"
        app.mkdir(parents=True)
        (app / "herdr-core").write_text("old")
        os.chmod(app, 0o555)
        line = subprocess.run(["bash", "-c", 'source scripts/sandbox-common.sh; sandbox_clear_command "$1" "$2"', "_",
                               str(guest), "c11 DEV (2).app"], cwd=REPO, env=self.env(), capture_output=True, text=True)
        self.assertEqual(line.returncode, 0, line.stderr)
        quoter = shutil.which("zsh") or "bash"
        quoted = subprocess.run([quoter, "-c", 'printf %q "$1"', "_", line.stdout.rstrip("\n")],
                                capture_output=True, text=True, check=True).stdout
        host = f'guest_ssh_run() {{ {LOGIN_SHELL} -c "$2"; }}; guest_ssh_run ip {quoted} </dev/null'
        run = subprocess.run(["bash", "-c", host], capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertFalse((guest / "c11 DEV (2).app").exists())
        self.assertTrue(guest.is_dir())

    def test_names_outside_the_staging_folder_are_refused(self):
        self.make_app("c11h.app", "x")
        for rel, name in ((".c11-sandbox/../escape", "c11h.app"), (REL, ".."), (REL, "a/b"), (REL, "a\nb"), (REL, "")):
            with self.subTest(rel=rel, name=name):
                run = subprocess.run(["bash", "-c", 'source scripts/sandbox-common.sh; sandbox_stage_tar "$1" "$2" </dev/null',
                                      "_", rel, name], cwd=REPO, env=self.env(), capture_output=True, text=True)
                self.assertNotEqual(run.returncode, 0)
                self.assertIn("refusing", run.stderr)


class StageTarThroughSSHTests(StageTarTests):
    host = "tart-host.invalid"


if __name__ == "__main__":
    unittest.main()
