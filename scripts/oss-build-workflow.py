#!/usr/bin/env python3
"""Fixed-path build workflow & cache guard for Open Screen Sharing.

Does NOT touch app business code, OSS228 candidates, or credentials.
Provides:
- Single fixed absolute release worktree path (default: /private/tmp/oss-release-build)
  or explicit reuse of an existing clean main repo checkout.
- Exact 40-char approved SHA + fast-forward ancestry check.
- Shared cross-project global flock lock coordinating OSS & Cilicili heavy builds.
- Stable DerivedData & SourcePackages paths with deterministic cache-key manifest.
- Disk low-water mark checks (warn 50 GiB / block 25 GiB).
- Strict --dry-run default; real heavy rebuilds require --execute AND
  --i-am-in-approved-window (quiet window 23:00-08:30 CST blocked by default).
"""

from __future__ import annotations

import argparse
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
from typing import Any
from zoneinfo import ZoneInfo

REPO_ROOT_DEFAULT = Path(__file__).resolve().parent.parent
DEFAULT_RELEASE_WORKTREE = Path("/private/tmp/oss-release-build")
DEFAULT_GLOBAL_LOCK_PATH = Path.home() / "Library/Application Support/SideloadBuildLocks/global-heavy-build.lock"
DEFAULT_SOURCE_PACKAGES_CACHE = Path.home() / "Library/Caches/oss/SourcePackages"
PER_VERSION_PATH_RE = re.compile(r"(?:^|/)oss[-_]\d+[-_]wt|(?:^|/)(?:wt-)?release[-_]?build[-_]?\d+", re.IGNORECASE)
SHA40_RE = re.compile(r"^[0-9a-fA-F]{40}$")
LOCAL_TZ = ZoneInfo("Asia/Shanghai")
NIGHT_START_MIN = 23 * 60
NIGHT_END_MIN = 8 * 60 + 30
WARN_FREE_GB = 50.0
MIN_FREE_GB = 25.0


class GuardError(RuntimeError):
    """Raised when an OSS build safety guard rejects an operation."""


def canonical_path(path: Path) -> Path:
    return path.expanduser().resolve()


def global_lock_path() -> Path:
    override = os.environ.get("SIDELOAD_GLOBAL_BUILD_LOCK", "").strip()
    return Path(override).expanduser() if override else DEFAULT_GLOBAL_LOCK_PATH


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def run_git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(["git", "-C", str(repo), *args], text=True, capture_output=True, timeout=30)
    if check and proc.returncode != 0:
        raise GuardError(f"git {' '.join(args)} failed ({proc.returncode}): {proc.stderr.strip()}")
    return proc


def check_time_window(
    *,
    now: dt.datetime | None = None,
    approved_window: bool,
    override_night: bool,
    dry_run: bool,
) -> dict[str, Any]:
    current = (now or dt.datetime.now(LOCAL_TZ)).astimezone(LOCAL_TZ)
    minutes = current.hour * 60 + current.minute
    is_night = minutes >= NIGHT_START_MIN or minutes < NIGHT_END_MIN
    info = {
        "local_time": current.isoformat(timespec="seconds"),
        "is_night_quiet_window": is_night,
        "approved_window": approved_window,
        "override_night": override_night,
    }
    if not dry_run:
        if not approved_window:
            raise GuardError("Refusing real heavy build without --i-am-in-approved-window")
        if is_night and not override_night:
            raise GuardError(
                f"Refusing heavy build during quiet window ({current.strftime('%H:%M')} CST; "
                "blocked 23:00-08:30). Pass --override-night-window only with explicit approval."
            )
    return info


def disk_space_info(target: Path, *, min_free_gb: float = MIN_FREE_GB, warn_free_gb: float = WARN_FREE_GB) -> dict[str, Any]:
    probe = target
    while not probe.exists() and probe != probe.parent:
        probe = probe.parent
    usage = shutil.disk_usage(probe)
    free_gb = usage.free / (1024 ** 3)
    total_gb = usage.total / (1024 ** 3)
    status = "blocked" if free_gb < min_free_gb else ("warn" if free_gb < warn_free_gb else "ok")
    return {
        "probe_path": str(probe),
        "free_gb": round(free_gb, 2),
        "total_gb": round(total_gb, 2),
        "used_pct": round((1 - usage.free / usage.total) * 100, 1) if usage.total else None,
        "min_free_gb": min_free_gb,
        "status": status,
    }


class GlobalHeavyBuildLock:
    """Shared cross-project lock coordinating OSS & Cilicili heavy builds/resigns."""

    def __init__(self, path: Path, *, read_only: bool = False):
        self.path = path
        self.read_only = read_only
        self.fd: int | None = None

    def _read_owner(self) -> str:
        try:
            return self.path.read_text(encoding="utf-8", errors="replace").strip()[:200] or "unknown owner"
        except OSError:
            return "unknown owner"

    def __enter__(self) -> "GlobalHeavyBuildLock":
        no_follow = getattr(os, "O_NOFOLLOW", 0)
        if self.read_only:
            if self.path.exists():
                if self.path.is_symlink():
                    raise GuardError(f"Refusing symlinked global build lock: {self.path}")
                fd = os.open(self.path, os.O_RDONLY | no_follow)
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    fcntl.flock(fd, fcntl.LOCK_UN)
                except BlockingIOError as exc:
                    raise GuardError(f"Global heavy-build lock busy ({self.path}): {self._read_owner()}") from exc
                finally:
                    os.close(fd)
            return self

        self.path.parent.mkdir(parents=True, exist_ok=True)
        if self.path.is_symlink():
            raise GuardError(f"Refusing symlinked global build lock: {self.path}")
        self.fd = os.open(self.path, os.O_CREAT | os.O_RDWR | no_follow, 0o600)
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            owner = self._read_owner()
            os.close(self.fd)
            self.fd = None
            raise GuardError(f"Global heavy-build lock busy ({self.path}): {owner}") from exc
        os.ftruncate(self.fd, 0)
        payload = json.dumps({"pid": os.getpid(), "app": "oss", "ts": time.time()})
        os.write(self.fd, payload.encode("utf-8"))
        return self

    def __exit__(self, *_: object) -> None:
        if self.fd is not None:
            try:
                fcntl.flock(self.fd, fcntl.LOCK_UN)
            finally:
                os.close(self.fd)
                self.fd = None


def validate_worktree_path(worktree: Path, dev_repo: Path) -> Path:
    resolved_wt = canonical_path(worktree)
    resolved_dev = canonical_path(dev_repo)
    if resolved_wt == resolved_dev:
        raise GuardError(f"Refusing to overwrite dev repo as release worktree: {resolved_wt}")
    if resolved_dev in resolved_wt.parents:
        raise GuardError(f"Refusing release worktree nested inside dev repo: {resolved_wt}")
    if PER_VERSION_PATH_RE.search(str(worktree)):
        raise GuardError(
            f"Refusing per-version OSS worktree path '{worktree}'. "
            f"Use one fixed path such as {DEFAULT_RELEASE_WORKTREE}."
        )
    return resolved_wt


def verify_sha_and_ancestry(dev_repo: Path, exact_sha: str, base_ref: str) -> dict[str, Any]:
    if not SHA40_RE.match(exact_sha):
        raise GuardError(f"--sha must be an exact 40-char hex commit SHA, got: {exact_sha!r}")
    ctype = run_git(dev_repo, "cat-file", "-t", exact_sha, check=False)
    if ctype.returncode != 0 or ctype.stdout.strip() != "commit":
        raise GuardError(f"SHA {exact_sha} does not exist as a commit in {dev_repo}")
    resolved_base = run_git(dev_repo, "rev-parse", "--verify", f"{base_ref}^{{commit}}").stdout.strip()
    anc = run_git(dev_repo, "merge-base", "--is-ancestor", resolved_base, exact_sha, check=False)
    if anc.returncode != 0:
        raise GuardError(
            f"SHA {exact_sha[:12]} is NOT a fast-forward descendant of {base_ref} ({resolved_base[:12]})."
        )
    ahead = int(run_git(dev_repo, "rev-list", "--count", f"{resolved_base}..{exact_sha}").stdout.strip())
    return {"exact_sha": exact_sha, "base_ref": base_ref, "base_sha": resolved_base, "commits_ahead": ahead}


def check_worktree_clean(worktree: Path) -> None:
    if not worktree.exists():
        return
    if not (worktree / ".git").exists():
        raise GuardError(f"Existing path {worktree} is not a git worktree.")
    st = run_git(worktree, "status", "--porcelain")
    if st.stdout.strip():
        raise GuardError(f"Release worktree {worktree} is DIRTY; refusing checkout.")


def toolchain_info(sdk: str) -> tuple[str, str]:
    def _run(*cmd: str) -> str:
        try:
            p = subprocess.run(cmd, text=True, capture_output=True, timeout=15)
            return " ".join(x.strip() for x in p.stdout.splitlines() if x.strip()) if p.returncode == 0 else "unknown"
        except (OSError, subprocess.TimeoutExpired):
            return "unknown"

    return _run("xcodebuild", "-version"), _run("xcrun", "--sdk", sdk, "--show-sdk-version")


def resolve_source_packages(dev_repo: Path, override: Path | None) -> Path:
    if override is not None:
        return override
    existing = dev_repo / "build/SourcePackages"
    if existing.is_dir():
        return existing
    return DEFAULT_SOURCE_PACKAGES_CACHE


def compute_cache_key(
    *,
    dev_repo: Path,
    worktree: Path,
    platform: str,
    configuration: str,
    xcode_ver: str,
    sdk_ver: str,
) -> dict[str, Any]:
    go_sum = dev_repo / "go.sum"
    go_sum_sha = sha256_file(go_sum) if go_sum.is_file() else "missing"
    payload = {
        "go_sum_sha256": go_sum_sha,
        "xcode_version": xcode_ver,
        "platform": platform,
        "sdk_version": sdk_ver,
        "configuration": configuration,
        "worktree_path": str(canonical_path(worktree)),
    }
    digest = hashlib.sha256(json.dumps(payload, sort_keys=True).encode("utf-8")).hexdigest()
    return {"digest": digest, "inputs": payload}


def check_cache_key(dd_path: Path, platform: str, key: dict[str, Any]) -> dict[str, Any]:
    mpath = dd_path / f".oss-cache-key-{platform}.json"
    if not mpath.is_file():
        return {"cache_hit": False, "reason": "no_manifest", "digest": key["digest"], "manifest_path": str(mpath)}
    try:
        prev = json.loads(mpath.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {"cache_hit": False, "reason": "corrupt_manifest", "digest": key["digest"], "manifest_path": str(mpath)}
    if prev.get("digest") == key["digest"]:
        return {"cache_hit": True, "reason": "exact_match", "digest": key["digest"], "manifest_path": str(mpath)}
    prev_in = prev.get("inputs", {}) if isinstance(prev.get("inputs"), dict) else {}
    changed = sorted(k for k, v in key["inputs"].items() if prev_in.get(k) != v)
    return {"cache_hit": False, "reason": "key_mismatch", "changed_fields": changed, "digest": key["digest"], "manifest_path": str(mpath)}


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--dev-repo", type=Path, default=REPO_ROOT_DEFAULT)
    p.add_argument("--worktree", type=Path, default=DEFAULT_RELEASE_WORKTREE)
    p.add_argument("--sha", required=True, help="Exact 40-char approved commit SHA")
    p.add_argument("--base-ref", default="main")
    p.add_argument("--platform", choices=("ios", "macos"), default="ios")
    p.add_argument("--configuration", choices=("Release", "Debug"), default="Release")
    p.add_argument("--source-packages", type=Path, default=None)
    p.add_argument("--lock-file", type=Path, default=None)
    p.add_argument("--min-free-gb", type=float, default=MIN_FREE_GB)
    p.add_argument("--execute", action="store_true")
    p.add_argument("--i-am-in-approved-window", action="store_true")
    p.add_argument("--override-night-window", action="store_true")
    p.add_argument("--json", action="store_true")
    return p


def run_workflow(args: argparse.Namespace) -> dict[str, Any]:
    dry_run = not args.execute
    window = check_time_window(
        approved_window=args.i_am_in_approved_window,
        override_night=args.override_night_window,
        dry_run=dry_run,
    )
    dd_name = "DerivedData-iOS" if args.platform == "ios" else "DerivedData-macOS"
    dd_path = args.dev_repo / "build" / dd_name
    sp_path = resolve_source_packages(args.dev_repo, args.source_packages)
    lock_file = args.lock_file or global_lock_path()

    disk = disk_space_info(dd_path, min_free_gb=args.min_free_gb)
    if disk["status"] == "blocked":
        raise GuardError(f"Disk free space too low ({disk['free_gb']} GiB < {args.min_free_gb} GiB floor).")

    wt = validate_worktree_path(args.worktree, args.dev_repo)
    check_worktree_clean(wt)
    git_guard = verify_sha_and_ancestry(args.dev_repo, args.sha, args.base_ref)

    with GlobalHeavyBuildLock(lock_file, read_only=dry_run):
        sdk = "iphoneos" if args.platform == "ios" else "macosx"
        xcode_ver, sdk_ver = toolchain_info(sdk)
        key = compute_cache_key(
            dev_repo=args.dev_repo,
            worktree=wt,
            platform=args.platform,
            configuration=args.configuration,
            xcode_ver=xcode_ver,
            sdk_ver=sdk_ver,
        )
        cache_status = check_cache_key(dd_path, args.platform, key)
        if not dry_run:
            raise GuardError("Real OSS heavy build delegates to /Users/zeng/Scripts/oss-resign.py inside an approved window.")

    return {
        "mode": "dry-run",
        "status": "ok",
        "window": window,
        "disk": disk,
        "worktree": {"path": str(wt), "exists": wt.exists()},
        "git_guard": git_guard,
        "cache": {
            "derived_data": str(dd_path),
            "source_packages": str(sp_path),
            "reuse": cache_status,
        },
        "global_lock": str(lock_file),
    }


def main() -> int:
    args = build_arg_parser().parse_args()
    try:
        report = run_workflow(args)
    except GuardError as exc:
        print(json.dumps({"status": "rejected", "error": str(exc)}, indent=2, ensure_ascii=False), file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
    else:
        print(f"[DRY-RUN OK] sha={args.sha[:12]} platform={args.platform} wt={report['worktree']['path']}")
        print(f"  disk: {report['disk']['free_gb']} GiB free ({report['disk']['used_pct']}% used) [{report['disk']['status']}]")
        print(f"  derivedData: {report['cache']['derived_data']}")
        print(f"  sourcePackages: {report['cache']['source_packages']}")
        print(f"  globalLock: {report['global_lock']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
