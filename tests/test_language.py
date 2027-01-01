"""The language is chosen correctly, and it changes nothing but the text.

Run: python3 -m unittest discover -s tests

The script works on a throwaway home folder. Commands that would look at the real
machine (ps, docker, nix ...) are replaced by harmless stand-ins.
"""

import os
import pty
import re
import select
import subprocess
import sys
import tempfile
import time
import unicodedata
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "mac-cleaner.sh"
JA, EN = "--level には", "--level must be"
CARGO_TAG = "Signature: 8a477f597d28d172789f06886806bc55\n"
ABSENT = ["ps", "pgrep", "lsof", "docker", "pip", "pip3", "brew", "npm", "uv", "go", "gh", "orca", "limactl"]


def write(path, text="x" * 5000):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


class Sandbox(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.bin = self.root / "bin"
        for name in ABSENT:
            self.stub(name, "exit 1")
        self.stub("getconf", f"echo '{self.root}/darwin/T/'")
        self.stub("defaults", "exit 1")

    def stub(self, name, body):
        write(self.bin / name, f"#!/bin/sh\n{body}\n")
        (self.bin / name).chmod(0o755)

    def home(self, name):
        home = self.root / name
        write(home / ".cache/uv/wheel")
        write(home / ".cache/torch/model")
        write(home / ".cache/huggingface/hub/models--org--keep/blob")
        write(home / ".cache/huggingface/hub/models--org--drop/blob")
        write(home / "workspace/app/target/CACHEDIR.TAG", CARGO_TAG)
        write(home / "workspace/app/src/main.rs")
        write(home / ".Trash/old")
        return home

    def env(self, home=None, **extra):
        path = f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin"
        return {"PATH": path, "HOME": str(home or self.root), "TMPDIR": str(self.root), "TERM": "xterm", **extra}

    def run_script(self, *args, home=None, **extra):
        return subprocess.run([str(SCRIPT), *args], env=self.env(home, **extra), stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8")

    def on_terminal(self, answer, *args, home, **extra):
        """Run on a pseudo-terminal; answer(question) gives the reply to each prompt."""
        pid, fd = pty.fork()
        if pid == 0:
            os.execve(SCRIPT, [str(SCRIPT), *args], self.env(home, **extra))
        out, seen, deadline = b"", 0, time.monotonic() + 60
        while time.monotonic() < deadline:
            if not select.select([fd], [], [], 1)[0]:
                continue
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
            reply = answer(out[seen:].decode("utf-8", "ignore"))
            if reply is not None:
                seen = len(out)
                os.write(fd, reply.encode())
        else:
            os.kill(pid, 9)
        os.close(fd)
        status = os.waitpid(pid, 0)[1]
        return os.WEXITSTATUS(status), out.decode("utf-8")


class Choice(Sandbox):
    def shown(self, *args, **env):
        done = self.run_script("--level", "9", *args, **env)
        self.assertEqual(done.returncode, 2, done.stdout)
        return "ja" if JA in done.stdout else "en" if EN in done.stdout else done.stdout

    def test_locale(self):
        for env, want in [
            ({"LANG": "ja_JP.UTF-8"}, "ja"),
            ({"LANG": "en_US.UTF-8"}, "en"),
            ({"LANG": "fr_FR.UTF-8"}, "en"),
            ({"LANG": "C"}, "en"),
            ({"LANG": "C.UTF-8", "LANGUAGE": "ja"}, "en"),
            ({"LANG": "en_US.UTF-8", "LC_MESSAGES": "ja_JP.UTF-8"}, "ja"),
            ({"LANG": "ja_JP.UTF-8", "LC_ALL": "en_US.UTF-8"}, "en"),
            ({"LANG": "en_US.UTF-8", "LANGUAGE": "ja:en"}, "ja"),
            ({}, "en"),
        ]:
            with self.subTest(env):
                self.assertEqual(self.shown(**env), want)

    def test_macos_language_without_a_locale(self):
        self.stub("defaults", "printf '(\\n    \"ja-JP\",\\n    \"en-JP\"\\n)\\n'")
        self.assertEqual(self.shown(), "ja")
        self.assertEqual(self.shown(LANG="en_US.UTF-8"), "en")
        self.stub("defaults", "printf '(\\n    en,\\n    \"ja-JP\"\\n)\\n'")
        self.assertEqual(self.shown(), "en")

    def test_explicit_choice_wins(self):
        self.assertEqual(self.shown("--lang", "ja", LANG="en_US.UTF-8"), "ja")
        self.assertEqual(self.shown("--lang=en", LANG="ja_JP.UTF-8", MAC_CLEANER_LANG="ja"), "en")
        self.assertEqual(self.shown(LANG="ja_JP.UTF-8", MAC_CLEANER_LANG="en"), "en")
        self.assertEqual(self.shown("--lang", "auto", LANG="ja_JP.UTF-8"), "ja")
        self.assertEqual(self.shown("--lang", "auto", LANG="ja_JP.UTF-8", MAC_CLEANER_LANG="en"), "en")
        self.assertEqual(self.shown(LANG="ja_JP.UTF-8", MAC_CLEANER_LANG="auto"), "ja")

    def test_other_values_are_refused(self):
        for args in (["--lang", "fr"], ["--lang="], ["--lang"]):
            with self.subTest(args):
                done = self.run_script(*args)
                self.assertEqual(done.returncode, 2)
                self.assertIn("--lang must be ja, en or auto", done.stdout)

    def test_help(self):
        for lang, text in (("ja", "使い方:"), ("en", "Usage:")):
            for args in (["--help", "--lang", lang], [f"--lang={lang}", "-h"]):
                done = self.run_script(*args)
                self.assertEqual(done.returncode, 0)
                self.assertIn(text, done.stdout)
                self.assertIn("--lang", done.stdout)


class SameWork(Sandbox):
    def both(self, run):
        """run(home, lang) for each language; what is left must be the same."""
        results = {}
        for lang in ("en", "ja"):
            home = self.home(lang)
            code, out = run(home, lang)
            left = sorted(str(p.relative_to(home)) for p in home.rglob("*"))
            results[lang] = (code, left, out)
        self.assertEqual(results["en"][0], results["ja"][0])
        self.assertEqual(results["en"][1], results["ja"][1])
        self.assertIsNone(re.search("[ぁ-んァ-ヶ一-龠]", results["en"][2]))
        return results

    def test_dry_run_deletes_nothing(self):
        def run(home, lang):
            before = sorted(home.rglob("*"))
            done = self.run_script("--dry-run", "--lang", lang, home=home)
            self.assertEqual(before, sorted(home.rglob("*")))
            return done.returncode, done.stdout

        results = self.both(run)
        self.assertIn("何も削除しません", results["ja"][2])
        self.assertIn("nothing will be deleted", results["en"][2])

    def test_level_1(self):
        def run(home, lang):
            self.stub("uv", "rm -rf \"$HOME/.cache/uv\"")
            done = self.run_script("--level", "1", "--lang", lang, home=home)
            return done.returncode, done.stdout

        left = self.both(run)["ja"][1]
        self.assertNotIn(".cache/torch", left)
        self.assertNotIn(".cache/uv", left)
        self.assertIn("workspace/app/target", left)

    def test_answers(self):
        """y removes and everything else keeps, at every question and in the menu."""
        def run(home, lang):
            def answer(text):
                if text.endswith("[y/N] "):
                    question = text.splitlines()[-1]
                    return "y\n" if "drop" in question else "n\n" if "keep" in question else "\n"
                return "c\n" if text.endswith("  > ") else "19 27 32\n" if re.search(r"(separated\)|区切る）): $", text) else None

            return self.on_terminal(answer, home=home, MAC_CLEANER_LANG=lang)

        results = self.both(run)
        left = results["ja"][1]
        self.assertNotIn(".cache/huggingface/hub/models--org--drop", left)
        self.assertIn(".cache/huggingface/hub/models--org--keep", left)
        self.assertIn("workspace/app/target", left)
        self.assertIn(".Trash/old", left)
        self.assertIn("を削除しますか？ [y/N]", results["ja"][2])

    @unittest.skipUnless(sys.platform == "darwin", "uses the stat of macOS")
    def test_generation_picker(self):
        def run(home, lang):
            profiles = self.root / f"nix-{lang}" / "profiles"
            for n in (1, 2, 3):
                write(profiles / f"store-{n}")
                (profiles / f"system-{n}-link").symlink_to(profiles / f"store-{n}")
            (profiles / "system").symlink_to("system-3-link")
            self.stub("nix-env", f"echo \"$@\" | sed 's/nix-{lang}/nix/' > '{self.root}/called-{lang}'")

            keys = ["jt\n"]  # down one row, keep up to there, go on

            def answer(text):
                if text.endswith("[y/N] "):
                    return "y\n"
                if keys and re.search("q (cancel|キャンセル)", text):
                    return keys.pop()
                return "c\n" if text.endswith("  > ") else "18\n" if re.search(r"(separated\)|区切る）): $", text) else None

            return self.on_terminal(answer, "--lang", lang, home=home, MAC_CLEANER_NIX_STATE=str(profiles.parent))

        self.both(run)
        called = [(self.root / f"called-{lang}").read_text() for lang in ("en", "ja")]
        self.assertEqual(called[0], called[1])
        self.assertTrue(called[0].rstrip().endswith("--delete-generations 1"), called[0])


class Layout(Sandbox):
    def test_columns_line_up(self):
        for locale in ("C", "en_US.UTF-8"):
            for lang in ("en", "ja"):
                done = self.run_script("--dry-run", "--lang", lang, home=self.home(f"{lang}-{locale}"), LC_ALL=locale)
                rows = re.findall(r"^  \[[ \d]\d\].*?(?=[█▏▎▍▌▋▊▉·]{2})", done.stdout, re.M)
                widths = {sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in row) for row in rows}
                self.assertGreater(len(rows), 25)
                self.assertEqual(len(widths), 1, (lang, locale, widths))


if __name__ == "__main__":
    unittest.main()
