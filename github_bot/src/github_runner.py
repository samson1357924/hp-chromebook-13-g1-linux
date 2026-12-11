# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Samson <https://github.com/samson1357924>
"""GitHub Actions entry point and REST API dispatcher for HP Pro c640 Linux AI Bot."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field, replace
from pathlib import Path
from typing import Any

from agent_orchestrator import (
    AgentOrchestrator,
    IssueContext,
    ReviewContext,
)
from llm_client import LLMClient

BOT_DIR = Path(__file__).resolve().parents[1]

# GitHub compare API returns at most 300 files.
_COMPARE_FILE_LIMIT = 300


class GitHubAPIClient:
    """Lightweight GitHub REST API client using standard library."""

    def __init__(self, repo: str, token: str) -> None:
        self.repo = repo
        self.token = token
        self.base_url = f"https://api.github.com/repos/{repo}"
        self._bot_login: str | None = None

    def _resolve_bot_login(self) -> str | None:
        """Login of the token owner (the bot account posting comments in CI).

        GITHUB_ACTOR is the workflow *triggerer*, not the comment author
        (comments are posted by e.g. github-actions[bot]), so we resolve the
        real identity from the token. Returns None if resolution fails; in
        that case sticky updates are skipped (posting a new comment is safe).
        """
        if self._bot_login is not None:
            return self._bot_login
        try:
            req = urllib.request.Request(
                "https://api.github.com/user",
                headers={
                    "Authorization": f"token {self.token}",
                    "Accept": "application/vnd.github.v3+json",
                    "User-Agent": "hp-pro-c640-linux-ai-bot/1.0",
                },
                method="GET",
            )
            with urllib.request.urlopen(req, timeout=30) as resp:
                me = json.loads(resp.read().decode("utf-8"))
            self._bot_login = (me or {}).get("login")
        except Exception as exc:
            print(f"[GitHubAPI Warning] Could not resolve token identity, sticky updates disabled: {exc}", file=sys.stderr)
        return self._bot_login

    def _request(
        self,
        endpoint: str,
        *,
        method: str = "GET",
        data: dict[str, Any] | None = None,
        headers: dict[str, str] | None = None,
        raw_response: bool = False,
    ) -> Any:
        url = f"{self.base_url}/{endpoint.lstrip('/')}"
        req_headers = {
            "Authorization": f"token {self.token}",
            "Accept": "application/vnd.github.v3+json",
            "User-Agent": "hp-pro-c640-linux-ai-bot/1.0",
        }
        if headers:
            req_headers.update(headers)

        req_data = json.dumps(data).encode("utf-8") if data is not None else None
        req = urllib.request.Request(url, data=req_data, headers=req_headers, method=method)

        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                resp_bytes = resp.read()
                if raw_response:
                    return resp_bytes.decode("utf-8", errors="replace")
                if not resp_bytes:
                    return None
                return json.loads(resp_bytes.decode("utf-8"))
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", errors="replace")
            print(f"[GitHubAPI Error] {method} {url} -> HTTP {exc.code}: {detail}", file=sys.stderr)
            raise

    def get_pr(self, pr_number: int) -> dict[str, Any]:
        return self._request(f"pulls/{pr_number}")

    def get_pr_diff(self, pr_number: int) -> str:
        return self._request(f"pulls/{pr_number}", headers={"Accept": "application/vnd.github.v3.diff"}, raw_response=True)

    def get_pr_files(self, pr_number: int) -> tuple[list[str], bool]:
        # Paginate: GitHub defaults to 30 files per page, which would
        # silently truncate the changed-file list for larger PRs. Bounded
        # at 10 pages (1000 files) and stops if a page repeats, so a
        # misbehaving API cannot loop forever; both stops log a warning.
        # Returns (files, complete): complete is False when entries were
        # dropped (invalid/duplicate), a page repeated, or the page-11
        # probe shows the listing exceeds the 10-page cap.
        def _fetch_page(page: int) -> list:
            raw = self._request(f"pulls/{pr_number}/files?per_page=100&page={page}")
            if raw is None:
                return []
            if not isinstance(raw, list):
                raise RuntimeError(
                    f"Malformed PR files response for PR #{pr_number} page {page}: expected list, got {type(raw).__name__}"
                )
            return raw

        max_pages = 10
        files: list[str] = []
        seen: set[str] = set()
        complete = True
        previous_page_files: list[str] | None = None
        for page in range(1, max_pages + 1):
            data = _fetch_page(page)
            page_files: list[str] = []
            for entry in data:
                if isinstance(entry, dict) and isinstance(entry.get("filename"), str) and entry["filename"]:
                    page_files.append(entry["filename"])
                else:
                    complete = False
            if previous_page_files is not None and page_files == previous_page_files:
                print(f"[GitHubAPI Warning] PR #{pr_number} files page {page} repeats the previous page; stopping pagination.", file=sys.stderr)
                complete = False
                break
            for filename in page_files:
                if filename in seen:
                    complete = False
                    continue
                seen.add(filename)
                files.append(filename)
            previous_page_files = page_files
            if len(data) < 100:
                break
        else:
            probe = _fetch_page(max_pages + 1)
            if probe:
                print(f"[GitHubAPI Warning] PR #{pr_number} files hit the {max_pages}-page pagination cap; listing may be truncated.", file=sys.stderr)
                complete = False
        return files, complete

    def get_compare_diff(self, base_sha: str, head_sha: str) -> str:
        if not (_is_valid_sha(base_sha) and _is_valid_sha(head_sha)):
            raise ValueError(f"Invalid SHA(s) for compare diff: base_sha={base_sha!r}, head_sha={head_sha!r}")
        return self._request(f"compare/{base_sha}...{head_sha}", headers={"Accept": "application/vnd.github.v3.diff"}, raw_response=True)

    def get_compare_files(self, base_sha: str, head_sha: str) -> tuple[list[str], bool]:
        if not (_is_valid_sha(base_sha) and _is_valid_sha(head_sha)):
            raise ValueError(f"Invalid SHA(s) for compare files: base_sha={base_sha!r}, head_sha={head_sha!r}")
        data = self._request(f"compare/{base_sha}...{head_sha}")
        if not isinstance(data, dict):
            raise RuntimeError("Malformed compare response: expected object")
        if "files" not in data:
            raise RuntimeError("Malformed compare response: missing files")
        raw_files = data["files"]
        if not isinstance(raw_files, list):
            raise RuntimeError("Malformed compare response: files is not a list")
        files: list[str] = []
        seen: set[str] = set()
        complete = True
        for entry in raw_files:
            if not (isinstance(entry, dict) and isinstance(entry.get("filename"), str) and entry["filename"]):
                complete = False
                continue
            filename = entry["filename"]
            if filename in seen:
                complete = False
                continue
            seen.add(filename)
            files.append(filename)
        return files, complete

    def get_compare_merge_base(self, base_sha: str, head_sha: str) -> str:
        if not (_is_valid_sha(base_sha) and _is_valid_sha(head_sha)):
            raise ValueError(f"Invalid SHA(s) for compare merge-base: base_sha={base_sha!r}, head_sha={head_sha!r}")
        data = self._request(f"compare/{base_sha}...{head_sha}")
        if not isinstance(data, dict):
            return ""
        mb = data.get("merge_base_commit")
        sha = mb.get("sha") if isinstance(mb, dict) else None
        return sha if _is_valid_sha(sha) else ""

    def get_issue_comments(self, issue_number: int) -> list[dict[str, Any]]:
        # Paginate to avoid missing marker beyond first 30 comments
        # Fallback to no-pagination if per_page query returns empty (API quirk)
        all_comments: list[dict[str, Any]] = []
        page = 1
        while True:
            batch = self._request(f"issues/{issue_number}/comments?per_page=100&page={page}") or []
            if not batch and page == 1:
                # Fallback: some tokens / API versions ignore query string
                batch = self._request(f"issues/{issue_number}/comments") or []
            if not batch:
                break
            all_comments.extend(batch)
            if len(batch) < 100:
                break
            page += 1
        return all_comments

    def publish_sticky_comment(self, issue_number: int, body: str, marker: str) -> None:
        """Find an existing bot comment with the matching marker and update it in-place.

        Prevents spam by editing the previous report instead of posting a new one.
        Falls back to marker-only search when token identity cannot be resolved.
        """
        bot_login = self._resolve_bot_login()
        comments = self.get_issue_comments(issue_number)
        print(f"[Sticky] Fetched {len(comments)} comments for issue #{issue_number}, bot_login={bot_login}, marker={marker}")
        # Strict match: marker + author (when identity is known)
        if bot_login:
            for c in comments:
                c_body = c.get("body", "")
                c_author = (c.get("user") or {}).get("login", "")
                if marker in c_body and c_author == bot_login:
                    cid = c.get("id")
                    if cid:
                        print(f"Updating existing bot comment #{cid} with marker {marker}")
                        self._request(f"issues/comments/{cid}", method="PATCH", data={"body": body})
                        return
        # Fallback: marker-only, patch the most recent matching comment (covers
        # identity-resolution failures and prevents duplicate spam)
        matching = [c for c in comments if marker in c.get("body", "")]
        print(f"[Sticky] Found {len(matching)} matching comments by marker fallback")
        if matching:
            # Patch the latest matching comment to keep history tidy
            latest = matching[-1]
            cid = latest.get("id")
            if cid:
                print(f"Updating existing comment #{cid} by marker fallback {marker}")
                self._request(f"issues/comments/{cid}", method="PATCH", data={"body": body})
                return

        print(f"Publishing new comment on issue/PR #{issue_number}")
        self._request(f"issues/{issue_number}/comments", method="POST", data={"body": body})

    def add_issue_labels(self, issue_number: int, labels: list[str]) -> None:
        if not labels:
            return
        print(f"Applying suggested labels to issue #{issue_number}: {labels}")
        self._request(f"issues/{issue_number}/labels", method="POST", data={"labels": labels})


def parse_event_payload() -> dict[str, Any]:
    event_path = os.environ.get("GITHUB_EVENT_PATH")
    if event_path and Path(event_path).is_file():
        try:
            return json.loads(Path(event_path).read_text(encoding="utf-8"))
        except Exception:
            pass
    return {}


def _comment_body_from_event(payload: dict[str, Any]) -> str:
    """Extract the comment body for issue_comment / review_comment events.

    The comment object lives at the event root for both event types.
    """
    comment = payload.get("comment") or {}
    if isinstance(comment, dict):
        return comment.get("body", "") or ""
    return ""


def _env_int(name: str, default: int = 0) -> int:
    """Read an integer environment variable without crashing on empty or malformed values."""
    try:
        return int(os.environ.get(name, "") or default)
    except ValueError:
        return default


def _flatten_file_names(files: list[str]) -> list[str]:
    """Make filenames safe to embed in a single-line prompt (no newline injection)."""
    return [f.replace("\r", "\\r").replace("\n", "\\n") for f in files]


_SHA_RE = re.compile(r"(?:[0-9a-f]{40}|[0-9a-f]{64})")

# Matches the urllib timeout=30 used throughout the API client above.
_GIT_TIMEOUT_SECONDS = 30


def _is_valid_sha(value: Any) -> bool:
    return isinstance(value, str) and _SHA_RE.fullmatch(value) is not None


def _pr_head_sha(pr_data: Any) -> str:
    """Head SHA from a PR object (event payload or API response), or '' if absent/invalid.

    Non-conforming SHAs are treated as unknown ('') so they are never
    recorded as a reviewed head SHA.
    """
    if not isinstance(pr_data, dict):
        return ""
    head = pr_data.get("head")
    if not isinstance(head, dict):
        return ""
    sha = head.get("sha")
    return sha if _is_valid_sha(sha) else ""


def _pr_base_sha(pr_data: Any) -> str:
    """Base SHA from a PR object (event payload or API response), or '' if absent/invalid."""
    if not isinstance(pr_data, dict):
        return ""
    base = pr_data.get("base")
    if not isinstance(base, dict):
        return ""
    sha = base.get("sha")
    return sha if _is_valid_sha(sha) else ""


def _pr_changed_files_count(pr_data: Any) -> int | None:
    """Expected changed-files count from a PR object, or None if absent/invalid."""
    if not isinstance(pr_data, dict):
        return None
    value = pr_data.get("changed_files")
    if type(value) is int and value >= 0:
        return value
    return None


def _pr_ref_name(pr_data: Any, key: str, default: str) -> str:
    """Ref name (e.g. base.ref / head.ref) from a PR object, or `default` if absent/invalid."""
    if not isinstance(pr_data, dict):
        return default
    obj = pr_data.get(key)
    if not isinstance(obj, dict):
        return default
    ref = obj.get("ref")
    return ref if isinstance(ref, str) and ref else default


@dataclass
class _PRSnapshot:
    title: str = ""
    body: str = ""
    base_ref: str = ""
    head_ref: str = ""
    base_sha: str = ""
    head_sha: str = ""
    diff_text: str = ""
    changed_files: list[str] = field(default_factory=list)
    expected_changed_files: int | None = None
    changed_files_complete: bool = True
    diff_provenance: str = "pulls"
    files_provenance: str = "pulls"
    merge_base_sha: str = ""

    @property
    def provenance(self) -> str:
        return "anchored" if (self.diff_provenance == "compare" and self.files_provenance == "compare") else "unverified"


def _pr_metadata(pr_data: Any) -> _PRSnapshot:
    """Metadata snapshot (no diff/files) extracted defensively from a PR object."""
    if not isinstance(pr_data, dict):
        return _PRSnapshot()
    title = pr_data.get("title")
    body = pr_data.get("body")
    return _PRSnapshot(
        title=title if isinstance(title, str) else "",
        body=body if isinstance(body, str) else "",
        base_ref=_pr_ref_name(pr_data, "base", ""),
        head_ref=_pr_ref_name(pr_data, "head", ""),
        base_sha=_pr_base_sha(pr_data),
        head_sha=_pr_head_sha(pr_data),
        expected_changed_files=_pr_changed_files_count(pr_data),
    )


def _validate_git_ref(ref: str) -> None:
    """Reject refs that could be parsed as git options or smuggle separators."""
    if not ref or ref.startswith("-") or any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in ref):
        raise ValueError(f"Invalid git ref: {ref!r}")


def _resolve_ref_to_sha(ref: str) -> str:
    """Resolve `ref` to the SHA of the commit it points to, peeling tags.

    Uses `rev-parse --verify --end-of-options <ref>^{commit}` so annotated
    tags resolve to the tagged commit; tree/blob refs cannot peel to a
    commit and are rejected by git. `--end-of-options` ensures the peeled
    ref is never parsed as an option.
    """
    _validate_git_ref(ref)
    resolved = subprocess.check_output(
        ["git", "rev-parse", "--verify", "--end-of-options", f"{ref}^{{commit}}"], text=True, errors="replace", timeout=_GIT_TIMEOUT_SECONDS
    ).strip()
    if not _is_valid_sha(resolved):
        raise ValueError(f"Ref {ref!r} did not resolve to a valid SHA: {resolved!r}")
    return resolved


def _git_diff_between_refs(base_ref: str, head_ref: str, expected_head_sha: str = "", expected_base_sha: str = "") -> tuple[str, list[str], str, str, str]:
    """Diff text, changed files, head SHA, base SHA, and merge-base SHA for one immutable comparison.

    Both refs are first resolved to SHAs (`rev-parse --verify`), peeled to
    commits (`<ref>^{commit}`: annotated tags resolve to the tagged commit;
    tree/blob refs are rejected by git); the diff and name-only calls then
    run between those SHAs, so a ref moving between calls cannot change
    the compared commits. The name-only call uses `-z` bytes mode (no
    quoting/splitting on unusual filename characters) and its entries are
    flattened for single-line prompt safety. A best-effort `merge-base`
    between the resolved SHAs is also returned ('' if unavailable). Any
    git failure propagates so the caller can refuse to review rather than
    silently fall back to a live snapshot that may be a different revision.
    """
    # Validate both refs before any git invocation.
    _validate_git_ref(base_ref)
    _validate_git_ref(head_ref)
    base_sha = _resolve_ref_to_sha(base_ref)
    head_sha = _resolve_ref_to_sha(head_ref)
    if expected_base_sha and base_sha != expected_base_sha:
        raise ValueError(f"Resolved base SHA {base_sha} does not match expected base SHA {expected_base_sha}")
    if expected_head_sha and head_sha != expected_head_sha:
        raise ValueError(f"Resolved head SHA {head_sha} does not match expected head SHA {expected_head_sha}")
    range_spec = f"{base_sha}...{head_sha}"
    diff_text = subprocess.check_output(["git", "diff", range_spec], text=True, errors="replace", timeout=_GIT_TIMEOUT_SECONDS)
    raw_names = subprocess.check_output(["git", "diff", "--name-only", "-z", range_spec], timeout=_GIT_TIMEOUT_SECONDS)
    changed_files = _flatten_file_names([n for n in raw_names.decode("utf-8", errors="replace").split("\x00") if n])
    try:
        mb = subprocess.check_output(["git", "merge-base", base_sha, head_sha], text=True, errors="replace", timeout=_GIT_TIMEOUT_SECONDS).strip()
        merge_base_sha = mb if _is_valid_sha(mb) else ""
    except Exception:
        merge_base_sha = ""
    return diff_text, changed_files, head_sha, base_sha, merge_base_sha


def _fetch_pr_diff_via_api(api_client: GitHubAPIClient, pr_number: int, event_head_sha: str = "") -> _PRSnapshot:
    """Verified live-API snapshot with pre/post (base_sha, head_sha, base_ref) verification.

    Diff and files are anchored by the pre-fetch SHA pair via the compare
    endpoint when available; the pulls-endpoint fallback (`get_pr_diff` /
    `get_pr_files`) is pair-checked best-effort only (the post-fetch
    snapshot must still agree) and is not immutable provenance. Provenance
    is tracked per artifact (`diff_provenance` / `files_provenance`):
    snapshots mixing immutable (compare) and live (pulls) artifacts are
    `unverified`, and such snapshots publish an UNVERIFIED-capped verdict
    (handled by the orchestrator) — not fail-closed solely for fallback.
    On any mismatch or failure the whole sequence is retried once; if no
    verified snapshot can be obtained this fails closed with RuntimeError
    rather than returning an empty-SHA snapshot.
    """
    last_exc: Exception | None = None
    for attempt in (1, 2):
        try:
            meta = _pr_metadata(api_client.get_pr(pr_number))
        except Exception as exc:
            print(f"[GitHubAPI Warning] Could not snapshot head SHA before diff fetch for PR #{pr_number} (attempt {attempt}): {exc}", file=sys.stderr)
            last_exc = exc
            continue
        if not (meta.base_sha and meta.head_sha and meta.base_ref and meta.head_ref):
            print(
                f"[GitHubAPI Warning] PR #{pr_number} invalid snapshot on attempt {attempt}: "
                f"base_sha={meta.base_sha or 'unknown'} head_sha={meta.head_sha or 'unknown'} "
                f"base_ref={meta.base_ref or 'unknown'} head_ref={meta.head_ref or 'unknown'} "
                f"(missing base/head SHA or ref name); retrying once." if attempt == 1 else
                f"[GitHubAPI Warning] PR #{pr_number} invalid snapshot on attempt {attempt}: "
                f"base_sha={meta.base_sha or 'unknown'} head_sha={meta.head_sha or 'unknown'} "
                f"base_ref={meta.base_ref or 'unknown'} head_ref={meta.head_ref or 'unknown'} "
                f"(missing base/head SHA or ref name).",
                file=sys.stderr,
            )
            last_exc = ValueError(
                f"PR #{pr_number} snapshot missing a valid base/head SHA or ref name "
                f"(base_sha={meta.base_sha!r}, head_sha={meta.head_sha!r}, base_ref={meta.base_ref!r}, head_ref={meta.head_ref!r})"
            )
            continue
        diff_provenance = "pulls"
        try:
            diff_text = api_client.get_compare_diff(meta.base_sha, meta.head_sha)
            diff_provenance = "compare"
        except Exception as exc:
            print(f"[GitHubAPI Warning] Compare diff unavailable for PR #{pr_number} (attempt {attempt}), falling back to pulls diff: {exc}", file=sys.stderr)
            try:
                diff_text = api_client.get_pr_diff(pr_number)
                diff_provenance = "pulls"
            except Exception as fallback_exc:
                print(f"[GitHubAPI Warning] Pulls diff fallback failed for PR #{pr_number} (attempt {attempt}): {fallback_exc}", file=sys.stderr)
                last_exc = fallback_exc
                continue
        anchored_files: list[str] | None = None
        anchored_shape_complete = False
        files_provenance = "pulls"
        try:
            anchored_files, anchored_shape_complete = api_client.get_compare_files(meta.base_sha, meta.head_sha)
            if anchored_files is not None and len(set(anchored_files)) != len(anchored_files):
                anchored_shape_complete = False
        except Exception as exc:
            print(f"[GitHubAPI Warning] Compare files unavailable for PR #{pr_number} (attempt {attempt}), falling back to pulls files: {exc}", file=sys.stderr)
            anchored_files = None
            anchored_shape_complete = False
        expected_files = meta.expected_changed_files
        anchored_unique = len(set(anchored_files)) if anchored_files is not None else None
        if (
            anchored_files is not None
            and anchored_shape_complete
            and ((expected_files is not None and anchored_unique == expected_files) or (expected_files is None and anchored_unique < _COMPARE_FILE_LIMIT))
        ):
            files: list[str] = anchored_files
            files_provenance = "compare"
            page_complete = True
        elif anchored_files is not None and expected_files is not None and anchored_unique < expected_files:
            print(
                f"[GitHubAPI Warning] Compare files for PR #{pr_number} (attempt {attempt}) listed {anchored_unique} files, "
                f"expected {expected_files}; falling back to pulls files.",
                file=sys.stderr,
            )
            try:
                files, page_complete = api_client.get_pr_files(pr_number)
                files_provenance = "pulls"
            except Exception as fallback_exc:
                print(f"[GitHubAPI Warning] Pulls files fallback failed for PR #{pr_number} (attempt {attempt}): {fallback_exc}", file=sys.stderr)
                files = anchored_files
                files_provenance = "compare"
                page_complete = False
        elif anchored_files is not None:
            files = anchored_files
            files_provenance = "compare"
            page_complete = False
        else:
            files_provenance = "pulls"
            try:
                files, page_complete = api_client.get_pr_files(pr_number)
            except Exception as fallback_exc:
                print(f"[GitHubAPI Warning] Pulls files fallback failed for PR #{pr_number} (attempt {attempt}): {fallback_exc}", file=sys.stderr)
                last_exc = fallback_exc
                continue
        if len(files) != len(set(files)):
            files = list(dict.fromkeys(files))
            page_complete = False
            if files_provenance == "compare":
                anchored_shape_complete = False
        unique_count = len(files)
        files = _flatten_file_names(files)
        if expected_files not in (None, 0) and not (diff_text or "").strip():
            last_exc = RuntimeError(f"empty diff for PR #{pr_number} with {expected_files} expected changed files")
            continue
        try:
            post_meta = _pr_metadata(api_client.get_pr(pr_number))
        except Exception as exc:
            print(f"[GitHubAPI Warning] Could not snapshot head SHA after diff fetch for PR #{pr_number} (attempt {attempt}): {exc}", file=sys.stderr)
            last_exc = exc
            continue
        post_count = post_meta.expected_changed_files
        effective = expected_files if expected_files is not None else post_count
        count_ok = (effective is None or unique_count == effective) and (
            expected_files is None or post_count is None or post_count == expected_files
        )
        if files_provenance == "compare" and anchored_shape_complete and effective is not None and unique_count == effective:
            page_complete = True
        diff_evidence_ok = bool((diff_text or "").strip()) or (effective == 0)
        completeness = page_complete and count_ok and diff_evidence_ok
        if not count_ok:
            print(
                f"[GitHubAPI Warning] PR #{pr_number} changed file count mismatch on attempt {attempt}: "
                f"listed {unique_count} files, expected {expected_files} (post-snapshot expected {post_count}); "
                f"changed-files listing will be flagged incomplete.",
                file=sys.stderr,
            )
        if (post_meta.base_sha, post_meta.head_sha, post_meta.base_ref) == (meta.base_sha, meta.head_sha, meta.base_ref):
            if event_head_sha and event_head_sha != meta.head_sha:
                print(
                    f"[GitHubAPI Warning] PR #{pr_number} head SHA mismatch: event head {event_head_sha} "
                    f"!= verified API head {meta.head_sha}; the event snapshot is stale, reviewing the verified live snapshot.",
                    file=sys.stderr,
                )
            merge_base_sha = ""
            if diff_provenance == "compare":
                try:
                    mb = api_client.get_compare_merge_base(meta.base_sha, meta.head_sha)
                    merge_base_sha = mb if _is_valid_sha(mb) else ""
                except Exception:
                    merge_base_sha = ""
            return replace(meta, diff_text=diff_text, changed_files=files, expected_changed_files=effective if expected_files is None else expected_files, changed_files_complete=completeness, diff_provenance=diff_provenance, files_provenance=files_provenance, merge_base_sha=merge_base_sha)
        print(
            f"[GitHubAPI Warning] PR #{pr_number} snapshot unverified on attempt {attempt}: "
            f"pre=(base_sha={meta.base_sha or 'unknown'}, head_sha={meta.head_sha or 'unknown'}, base_ref={meta.base_ref}) "
            f"post=(base_sha={post_meta.base_sha or 'unknown'}, head_sha={post_meta.head_sha or 'unknown'}, base_ref={post_meta.base_ref}); retrying once." if attempt == 1 else
            f"[GitHubAPI Warning] PR #{pr_number} snapshot unverified on attempt {attempt}: "
            f"pre=(base_sha={meta.base_sha or 'unknown'}, head_sha={meta.head_sha or 'unknown'}, base_ref={meta.base_ref}) "
            f"post=(base_sha={post_meta.base_sha or 'unknown'}, head_sha={post_meta.head_sha or 'unknown'}, base_ref={post_meta.base_ref}).",
            file=sys.stderr,
        )
        last_exc = RuntimeError("PR changed during snapshot")
    raise RuntimeError(f"Unable to obtain a verified PR diff for review (PR #{pr_number}); refusing to publish a review without a verified snapshot: {last_exc}") from last_exc


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="HP Pro c640 Linux GitHub AI Bot Runner")
    parser.add_argument("--mode", choices=["review", "triage", "comment", "explain"], default="review", help="Execution mode")
    parser.add_argument("--dry-run", action="store_true", help="Print review/triage output to stdout without modifying GitHub")
    args = parser.parse_args(argv)

    event_payload = parse_event_payload()
    repo_slug = os.environ.get("GITHUB_REPOSITORY", event_payload.get("repository", {}).get("full_name", "samson1357924/hp-pro-c640-chromebook-linux"))
    gh_token = os.environ.get("GITHUB_TOKEN", "")

    # Initialize components
    llm_config_path = BOT_DIR / "config" / "LLM_config.example.json"
    llm_client = LLMClient(llm_config_path)
    orchestrator = AgentOrchestrator(BOT_DIR, llm_client)

    api_client = GitHubAPIClient(repo_slug, gh_token) if gh_token and not args.dry_run else None

    # Handle execution modes
    if args.mode == "review":
        pr_data = event_payload.get("pull_request") or {}
        if not pr_data:
            # issue_comment events carry the PR reference inside issue.pull_request
            issue_data = event_payload.get("issue") or {}
            if issue_data.get("pull_request"):
                pr_data = {"number": issue_data.get("number")}
        pr_number = pr_data.get("number") or _env_int("PR_NUMBER") or None
        # Event head SHA ('' if absent/invalid), captured before any live
        # API fetch overwrites pr_data. The pinned path fails closed if it
        # diverges from the resolved ref; the API fallback logs divergence
        # from its verified live SHA (see _fetch_pr_diff_via_api).
        event_head_sha = _pr_head_sha(event_payload.get("pull_request") or {})
        event_base_sha = _pr_base_sha(event_payload.get("pull_request") or {})

        # Workflow-validated SHA pair exported by the workflow ('' if absent/invalid).
        _env_base_sha_raw = os.environ.get("REVIEW_BASE_SHA", "").strip()
        env_base_sha = _env_base_sha_raw if _is_valid_sha(_env_base_sha_raw) else ""
        _env_head_sha_raw = os.environ.get("REVIEW_HEAD_SHA", "").strip()
        env_head_sha = _env_head_sha_raw if _is_valid_sha(_env_head_sha_raw) else ""

        # Workflow-validated refs (refs/chell-bot/review-base|head) take
        # precedence over the live API whenever both are set, regardless of
        # token presence. The refs are resolved to SHAs first and the diff
        # runs between those SHAs (see _git_diff_between_refs), so the
        # compared commits cannot change between resolve/diff/name-only.
        review_base_ref = os.environ.get("REVIEW_BASE_REF", "").strip()
        review_head_ref = os.environ.get("REVIEW_HEAD_REF", "").strip()
        # Exactly one pinned ref is incomplete: when the API fallback would
        # be used, warn and clear both; in the purely local branch below a
        # single ref is honoured (other side defaults), as before.
        if bool(review_base_ref) != bool(review_head_ref) and api_client and pr_number:
            print(
                "[GitHubAPI Warning] Only one of REVIEW_BASE_REF/REVIEW_HEAD_REF is set; "
                "ignoring incomplete pinned refs and falling back as if neither was set.",
                file=sys.stderr,
            )
            review_base_ref = ""
            review_head_ref = ""

        # Determine the diff branch first. Live metadata is pre-fetched only
        # for the pinned branch (comment-dispatched reviews carry a stub
        # pr_data with no title); the API branch's verified snapshot supplies
        # its own metadata, so no separate pre-fetch is made there.
        is_pinned_branch = bool(review_base_ref and review_head_ref)
        live_meta: _PRSnapshot | None = None
        live_pair: tuple[str, str] | None = None
        needs_live_meta = bool(is_pinned_branch and api_client and pr_number and not (isinstance(pr_data, dict) and pr_data.get("title")))
        if needs_live_meta:
            try:
                live_meta = _pr_metadata(api_client.get_pr(pr_number))
                live_pair = (live_meta.base_sha, live_meta.head_sha)
            except Exception as exc:
                raise RuntimeError(f"Could not fetch PR #{pr_number} metadata for pinned review; refusing to publish without verified PR metadata: {exc}") from exc

        initial_meta = _pr_metadata(pr_data)
        diff_text = ""
        changed_files: list[str] = []
        # Pinned/local branches list files via unbounded `git --name-only`,
        # so the listing is complete and no expected count is known; the
        # API branch overwrites both from its verified snapshot.
        changed_files_complete = True
        expected_changed_files: int | None = None
        reviewed_head_sha = ""
        reviewed_base_sha = ""
        merge_base_sha = ""
        snapshot_provenance = "unverified"
        title = initial_meta.title
        body = initial_meta.body
        base_ref = initial_meta.base_ref
        head_ref = initial_meta.head_ref

        if is_pinned_branch:
            expected_base_sha = env_base_sha or event_base_sha or (live_meta.base_sha if live_meta else "")
            expected_head_sha = env_head_sha or event_head_sha or (live_meta.head_sha if live_meta else "")
            if live_meta is not None and env_base_sha and env_head_sha and live_pair != (env_base_sha, env_head_sha):
                raise RuntimeError(
                    f"Live PR metadata for PR #{pr_number} diverged from the workflow-validated REVIEW_BASE_SHA/REVIEW_HEAD_SHA pair "
                    f"(live base={live_meta.base_sha or 'unknown'} head={live_meta.head_sha or 'unknown'} vs validated base={env_base_sha} head={env_head_sha}); "
                    f"refusing to publish a review without a verified snapshot."
                )
            if live_meta is not None and not (live_meta.base_sha and live_meta.head_sha and live_meta.base_ref and live_meta.head_ref):
                raise RuntimeError(f"PR #{pr_number} metadata missing base/head SHA or ref names; refusing to publish without verified PR metadata.")
            if live_meta is not None:
                title = live_meta.title
                body = live_meta.body
                base_ref = live_meta.base_ref
                head_ref = live_meta.head_ref
            try:
                # Fail closed (RuntimeError, no API fallback) rather than
                # warn-only: these refs were workflow-validated against the
                # event SHAs, so any failure/mismatch means the validated
                # snapshot is unavailable and reviewing would mislabel it.
                diff_text, changed_files, reviewed_head_sha, reviewed_base_sha, merge_base_sha = _git_diff_between_refs(
                    review_base_ref, review_head_ref, expected_head_sha=expected_head_sha, expected_base_sha=expected_base_sha
                )
                snapshot_provenance = "anchored"
            except Exception as exc:
                raise RuntimeError(
                    f"Unable to obtain the PR diff for review (base={review_base_ref}, head={review_head_ref}). "
                    f"Refusing to publish a review without real diff content: {exc}"
                ) from exc
        elif api_client and pr_number:
            # API fallback (fork PRs / workflow_dispatch): verified snapshot
            # supplies diff, files, reviewed SHA and all metadata; it raises
            # RuntimeError (fail-closed) if no verified snapshot is obtained.
            snapshot = _fetch_pr_diff_via_api(api_client, pr_number, event_head_sha=event_head_sha)
            diff_text = snapshot.diff_text
            changed_files = snapshot.changed_files
            changed_files_complete = snapshot.changed_files_complete
            expected_changed_files = snapshot.expected_changed_files
            reviewed_head_sha = snapshot.head_sha
            reviewed_base_sha = snapshot.base_sha
            merge_base_sha = snapshot.merge_base_sha
            snapshot_provenance = snapshot.provenance
            title = snapshot.title
            body = snapshot.body
            base_ref = snapshot.base_ref
            head_ref = snapshot.head_ref
        else:
            # Local fallback (dry-run / no token / no PR number): honours a
            # single pinned ref if set, else the previous defaults. The
            # locally resolved refs are the source of truth here (no event
            # SHA enforcement), and the resolved SHA is what gets labelled
            # as reviewed.
            local_base_ref = review_base_ref or "origin/main"
            local_head_ref = review_head_ref or "HEAD"
            try:
                diff_text, changed_files, reviewed_head_sha, reviewed_base_sha, merge_base_sha = _git_diff_between_refs(
                    local_base_ref, local_head_ref
                )
                snapshot_provenance = "anchored"
            except Exception as exc:
                raise RuntimeError(
                    f"Unable to obtain the PR diff for review (base={local_base_ref}, head={local_head_ref}). "
                    f"Refusing to publish a review without real diff content: {exc}"
                ) from exc

        if not reviewed_head_sha:
            raise RuntimeError("No verified reviewed head SHA; refusing to publish.")

        if reviewed_head_sha:
            print(f"Reviewed head SHA: {reviewed_head_sha}")

        ctx = ReviewContext(
            pr_number=pr_number,
            base_ref=base_ref,
            head_ref=head_ref,
            diff_text=diff_text,
            changed_files=changed_files,
            title=title,
            body=body,
            reviewed_head_sha=reviewed_head_sha,
            reviewed_base_sha=reviewed_base_sha,
            merge_base_sha=merge_base_sha,
            snapshot_provenance=snapshot_provenance,
            changed_files_complete=changed_files_complete,
            expected_changed_files=expected_changed_files,
        )

        print(f"Running Multi-Agent PR Review on PR #{pr_number}...")
        report = orchestrator.run_pr_review(ctx)
        if reviewed_head_sha and isinstance(report, str) and f"**Reviewed Head SHA**: `{reviewed_head_sha}`" not in report:
            report = report.rstrip() + f"\n\n**Reviewed Head SHA**: `{reviewed_head_sha}`\n"
        if reviewed_base_sha and isinstance(report, str) and f"**Reviewed Base SHA**: `{reviewed_base_sha}`" not in report:
            report = report.rstrip() + f"\n\n**Reviewed Base SHA**: `{reviewed_base_sha}`\n"
        if merge_base_sha and isinstance(report, str) and f"**Merge Base SHA**: `{merge_base_sha}`" not in report:
            report = report.rstrip() + f"\n\n**Merge Base SHA**: `{merge_base_sha}`\n"

        if args.dry_run or not api_client or not pr_number:
            print("\n=== DRY RUN / LOCAL OUTPUT ===\n")
            print(report)
        else:
            marker = orchestrator.config.get("commentMarker", "<!-- C640_LINUX_AI_REVIEW_REPORT -->")
            api_client.publish_sticky_comment(pr_number, report, marker)

    elif args.mode == "triage":
        issue_data = event_payload.get("issue") or {}
        issue_number = issue_data.get("number") or _env_int("ISSUE_NUMBER") or None
        title = issue_data.get("title", "")
        body = issue_data.get("body", "")
        author = issue_data.get("user", {}).get("login", "")

        comments: list[dict[str, Any]] = []
        if api_client and issue_number:
            comments = api_client.get_issue_comments(issue_number)

        ctx = IssueContext(
            issue_number=issue_number,
            title=title,
            body=body,
            comments=comments,
            author=author,
        )

        print(f"Running Issue Triage Agent on Issue #{issue_number}...")
        report, suggested_labels = orchestrator.run_issue_triage(ctx)

        if args.dry_run or not api_client or not issue_number:
            print("\n=== DRY RUN / LOCAL OUTPUT ===\n")
            print(report)
            print(f"\nSuggested Labels: {suggested_labels}")
        else:
            marker = orchestrator.config.get("triageMarker", "<!-- C640_LINUX_AI_TRIAGE_REPORT -->")
            api_client.publish_sticky_comment(issue_number, report, marker)
            if orchestrator.config.get("triage", {}).get("applySuggestedLabels", True) and suggested_labels:
                api_client.add_issue_labels(issue_number, suggested_labels)

    elif args.mode in {"comment", "explain"}:
        comment_body = _comment_body_from_event(event_payload)
        issue_data = event_payload.get("issue") or {}
        issue_number = issue_data.get("number") or _env_int("ISSUE_NUMBER") or None
        is_pr = bool(issue_data.get("pull_request"))

        if "/triage" in comment_body or (not is_pr and "/review" in comment_body):
            # Dispatch to triage
            return main(["--mode=triage"] + (["--dry-run"] if args.dry_run else []))
        elif is_pr and "/review" in comment_body:
            # Dispatch to review, carrying the PR number through the environment
            os.environ["PR_NUMBER"] = str(issue_number or "")
            return main(["--mode=review"] + (["--dry-run"] if args.dry_run else []))
        elif "/explain" in comment_body or args.mode == "explain":
            title = issue_data.get("title", "")
            body = issue_data.get("body", "")
            diff_or_context = ""
            # Title/body come from the event issue payload, while the diff
            # below may be the pinned immutable snapshot (or live API), so
            # metadata and diff can be from different snapshots if the PR
            # moved after queueing. /explain publishes no reviewed SHA, so
            # it is a best-effort summary only, unlike review mode.
            explain_base_ref = os.environ.get("REVIEW_BASE_REF", "").strip()
            explain_head_ref = os.environ.get("REVIEW_HEAD_REF", "").strip()
            _explain_base_sha_raw = os.environ.get("REVIEW_BASE_SHA", "").strip()
            explain_base_sha = _explain_base_sha_raw if _is_valid_sha(_explain_base_sha_raw) else ""
            _explain_head_sha_raw = os.environ.get("REVIEW_HEAD_SHA", "").strip()
            explain_head_sha = _explain_head_sha_raw if _is_valid_sha(_explain_head_sha_raw) else ""
            pinned_diff_used = False
            if explain_base_ref and explain_head_ref:
                try:
                    diff_or_context, _changed_files, _reviewed_sha, _base_sha, _merge_base_sha = _git_diff_between_refs(
                        explain_base_ref, explain_head_ref, expected_head_sha=explain_head_sha, expected_base_sha=explain_base_sha
                    )
                    pinned_diff_used = True
                except Exception as exc:
                    print(f"[GitHubAPI Warning] Pinned-ref diff unavailable for /explain, falling back to API: {exc}", file=sys.stderr)
                    diff_or_context = ""
            if not pinned_diff_used and api_client and issue_number and is_pr:
                diff_or_context = api_client.get_pr_diff(issue_number)
            summary = orchestrator.run_explanation(title, body, diff_or_context)
            if args.dry_run or not api_client or not issue_number:
                print(summary)
            else:
                marker = orchestrator.config.get("commandMarker", "<!-- C640_LINUX_AI_COMMAND_REPORT -->")
                api_client.publish_sticky_comment(issue_number, summary, marker)

    return 0


if __name__ == "__main__":
    sys.exit(main())
