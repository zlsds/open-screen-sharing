#!/usr/bin/env python3
"""Lightweight unit tests for scripts/oss-build-workflow.py."""

from __future__ import annotations

import datetime as dt
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shutil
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


class OSSBuildWorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="oss-wf-test-"))
        self.repo = self.tmp / "oss-repo"
        self.repo.mkdir()
        git(self.repo, "init", "-b", "main")
        git(self.repo, "config", "user.email", "test@example.com")
        git(self.repo, "config", "user.name", "Test")
        (self.repo / "go.sum").write_text("sum-v1\n", encoding="utf-8")
        git(self.repo, "add", ".")
        git(self.repo, "commit", "-m", "base")
        self.base_sha = git(self.repo, "rev-parse", "HEAD")

        (self.repo / "a.txt").write_text("ok\n", encoding="utf-8")
        git(self.repo, "add", ".")
        git(self.repo, "commit", "-m", "approved")
        self.approved_sha = git(self.repo, "rev-parse", "HEAD")

        self.wt = self.tmp / "oss-release-build"
        self.lock = self.tmp / "global.lock"

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _args(self, **overrides):
        ns = ow.build_arg_parser().parse_args([
            "--dev-repo", str(self.repo),
            "--worktree", str(self.wt),
            "--sha", self.approved_sha,
            "--base-ref", "main",
            "--lock-file", str(self.lock),
            "--min-free-gb", "0.1",
        ])
        for k, v in overrides.items():
            setattr(ns, k, v)
        return ns

    def test_dry_run_ok_and_rejects_bad_paths(self) -> None:
        rep = ow.run_workflow(self._args())
        self.assertEqual(rep["status"], "ok")
        self.assertFalse(self.wt.exists())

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

        dd = self.repo / "build/DerivedData-iOS"
        dd.mkdir(parents=True)
        k1 = ow.compute_cache_key(
            dev_repo=self.repo, worktree=self.wt, platform="ios",
            configuration="Release", xcode_ver="Xcode 27.3", sdk_ver="27.3",
        )
        (dd / ".oss-cache-key-ios.json").write_text(json.dumps(k1), encoding="utf-8")
        self.assertTrue(ow.check_cache_key(dd, "ios", k1)["cache_hit"])
        (self.repo / "go.sum").write_text("sum-v2\n", encoding="utf-8")
        k2 = ow.compute_cache_key(
            dev_repo=self.repo, worktree=self.wt, platform="ios",
            configuration="Release", xcode_ver="Xcode 27.3", sdk_ver="27.3",
        )
        self.assertFalse(ow.check_cache_key(dd, "ios", k2)["cache_hit"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
