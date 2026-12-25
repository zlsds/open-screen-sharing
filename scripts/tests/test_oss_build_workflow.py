#!/usr/bin/env python3
"""Lightweight unit & stubbed-subprocess --execute tests for oss-build-workflow.py."""

from __future__ import annotations

import datetime as dt
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest
from zoneinfo import ZoneInfo

SCRIPT = Path(__file__).resolve().parent.parent / "oss-build-workflow.py"


def _load():
    spec = importlib.util.spec_from_file_location("oss_build_workflow", SCRIPT)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


ow = _load()


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(cwd), *args], text=True, capture_output=True, check=True).stdout.strip()


def _write_stub(path: Path, body: str) -> None:
    path.write_text(f"#!/usr/bin/env python3\n{body}\n", encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class OSSBuildWorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="oss-wf-test-"))
        self.repo = self.tmp / "oss-repo"
        self.repo.mkdir()
        git(self.repo, "init", "-b", "main")
        git(self.repo, "config", "user.email", "test@example.com")
        git(self.repo, "config", "user.name", "Test")
        (self.repo / "go.sum").write_text("sum-v1\n", encoding="utf-8")
        (self.repo / "ffi.json").write_text("{}\n", encoding="utf-8")
        git(self.repo, "add", ".")
        git(self.repo, "commit", "-m", "base")
        self.base_sha = git(self.repo, "rev-parse", "HEAD")

        (self.repo / "a.txt").write_text("ok\n", encoding="utf-8")
        git(self.repo, "add", ".")
        git(self.repo, "commit", "-m", "approved")
        self.approved_sha = git(self.repo, "rev-parse", "HEAD")

        self.wt = self.tmp / "oss-release-build"
        self.cache_root = self.tmp / "oss-build-cache"
        self.lock = self.tmp / "global.lock"

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _args(self, **overrides):
        ns = ow.build_arg_parser().parse_args([
            "--dev-repo", str(self.repo),
            "--worktree", str(self.wt),
            "--cache-root", str(self.cache_root),
            "--sha", self.approved_sha,
            "--base-ref", "main",
            "--lock-file", str(self.lock),
            "--min-free-gb", "0.1",
        ])
        for k, v in overrides.items():
            setattr(ns, k, v)
        return ns

    def test_defaults_point_to_private_tmp(self) -> None:
        self.assertEqual(str(ow.DEFAULT_RELEASE_WORKTREE), "/private/tmp/oss-release-build")
        self.assertEqual(str(ow.DEFAULT_CACHE_ROOT), "/private/tmp/oss-build-cache")

    def test_dry_run_ok_and_rejects_bad_paths(self) -> None:
        rep = ow.run_workflow(self._args())
        self.assertEqual(rep["status"], "ok")
        self.assertFalse(self.wt.exists())
        self.assertEqual(rep["cache"]["derived_data"], str((self.cache_root / "DerivedData-iOS").resolve()))
        self.assertEqual(rep["cache"]["source_packages"], str((self.cache_root / "SourcePackages").resolve()))
        self.assertEqual(rep["cache"]["gocache"], str((self.cache_root / "gocache").resolve()))

        with self.assertRaisesRegex(ow.GuardError, "dev repo"):
            ow.run_workflow(self._args(worktree=self.repo))
        with self.assertRaisesRegex(ow.GuardError, "per-version"):
            ow.run_workflow(self._args(worktree=self.tmp / "oss-228-wt"))

    def test_global_lock_contention_with_cilicili(self) -> None:
        self.lock.write_text('{"app":"cilicili","pid":42}', encoding="utf-8")
        fd = os.open(self.lock, os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaisesRegex(ow.GuardError, "busy.*cilicili"):
                ow.run_workflow(self._args())
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)

    def test_night_window_and_cache_key_change(self) -> None:
        night = dt.datetime(2026, 12, 26, 23, 30, tzinfo=ZoneInfo("Asia/Shanghai"))
        with self.assertRaisesRegex(ow.GuardError, "quiet window"):
            ow.check_time_window(now=night, approved_window=True, override_night=False, dry_run=False)

        dd = self.cache_root / "DerivedData-iOS"
        k1 = ow.compute_cache_key(
            go_sum_sha="aaa", worktree=self.wt, platform="ios",
            configuration="Release", xcode_ver="Xcode 27.3", sdk_ver="27.3",
        )
        ow.write_cache_key(dd, "ios", k1)
        self.assertTrue(ow.check_cache_key(dd, "ios", k1)["cache_hit"])
        k2 = ow.compute_cache_key(
            go_sum_sha="bbb", worktree=self.wt, platform="ios",
            configuration="Release", xcode_ver="Xcode 27.3", sdk_ver="27.3",
        )
        self.assertFalse(ow.check_cache_key(dd, "ios", k2)["cache_hit"])

    def test_execute_with_stubbed_go_and_xcodebuild(self) -> None:
        bin_dir = self.tmp / "stub-bin"
        bin_dir.mkdir()
        record = self.tmp / "calls.jsonl"
        _write_stub(
            bin_dir / "go",
            f"import json, os, sys\nwith open({str(record)!r}, 'a') as f:\n"
            "  f.write(json.dumps({'tool':'go','argv':sys.argv[1:],'gocache':os.environ.get('GOCACHE'),'tmpdir':os.environ.get('TMPDIR'),'global_held':os.environ.get('SIDELOAD_GLOBAL_LOCK_HELD')}) + '\\n')\n",
        )
        _write_stub(
            bin_dir / "xcodebuild",
            f"import json, os, sys\nif '-version' in sys.argv:\n  print('Xcode 27.3\\nBuild version 27C47')\n  sys.exit(0)\n"
            f"with open({str(record)!r}, 'a') as f:\n"
            "  f.write(json.dumps({'tool':'xcodebuild','argv':sys.argv[1:],'global_held':os.environ.get('SIDELOAD_GLOBAL_LOCK_HELD')}) + '\\n')\n",
        )
        old_path = os.environ.get("PATH", "")
        os.environ["PATH"] = f"{bin_dir}:{old_path}"
        try:
            rep = ow.run_workflow(self._args(
                execute=True,
                i_am_in_approved_window=True,
                override_night_window=True,
            ))
        finally:
            os.environ["PATH"] = old_path

        self.assertEqual(rep["mode"], "execute")
        self.assertTrue(self.wt.exists())
        calls = [json.loads(line) for line in record.read_text(encoding="utf-8").splitlines()]
        self.assertEqual([c["tool"] for c in calls], ["go", "xcodebuild"])
        self.assertEqual(calls[0]["argv"], ["tool", "sing-ffi", "build", "--platform", "apple"])
        self.assertEqual(calls[0]["gocache"], str((self.cache_root / "gocache").resolve()))
        self.assertEqual(calls[0]["tmpdir"], str((self.cache_root / "tmp").resolve()))
        self.assertEqual(calls[0]["global_held"], str(self.lock))
        self.assertIn("-derivedDataPath", calls[1]["argv"])
        self.assertIn(str((self.cache_root / "DerivedData-iOS").resolve()), calls[1]["argv"])
        self.assertIn("-clonedSourcePackagesDirPath", calls[1]["argv"])
        self.assertIn(str((self.cache_root / "SourcePackages").resolve()), calls[1]["argv"])
        self.assertTrue((self.cache_root / "DerivedData-iOS/.oss-cache-key-ios.json").is_file())
        self.assertTrue((self.cache_root / "staging/oss-build-metrics-ios.json").is_file())


if __name__ == "__main__":
    unittest.main(verbosity=2)
