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
from pathlib import Path
from typing import Any

from agent_orchestrator import (
    AgentOrchestrator,
    IssueContext,
    ReviewContext,
)
from llm_client import LLMClient

BOT_DIR = Path(__file__).resolve().parents[1]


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

    def get_pr_files(self, pr_number: int) -> list[str]:
        # Paginate: GitHub defaults to 30 files per page, which would
        # silently truncate the changed-file list for larger PRs. Bounded
        # at 10 pages (1000 files) and stops if a page repeats, so a
        # misbehaving API cannot loop forever; both stops log a warning.
        max_pages = 10
        files: list[str] = []
        previous_page_files: list[str] | None = None
        for page in range(1, max_pages + 1):
            data = self._request(f"pulls/{pr_number}/files?per_page=100&page={page}") or []
            page_files = [f.get("filename", "") for f in data if isinstance(f, dict) and f.get("filename")]
            if previous_page_files is not None and page_files == previous_page_files:
                print(f"[GitHubAPI Warning] PR #{pr_number} files page {page} repeats the previous page; stopping pagination.", file=sys.stderr)
                break
            files.extend(page_files)
            previous_page_files = page_files
            if len(data) < 100:
                break
        else:
            print(f"[GitHubAPI Warning] PR #{pr_number} files hit the {max_pages}-page pagination cap; listing may be truncated.", file=sys.stderr)
        return files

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


def _validate_git_ref(ref: str) -> None:
    """Reject refs that could be parsed as git options or smuggle separators."""
    if not ref or ref.startswith("-") or any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in ref):
        raise ValueError(f"Invalid git ref: {ref!r}")


def _resolve_ref_to_sha(ref: str) -> str:
    _validate_git_ref(ref)
    resolved = subprocess.check_output(
        ["git", "rev-parse", "--verify", ref], text=True, errors="replace", timeout=_GIT_TIMEOUT_SECONDS
    ).strip()
    if not _is_valid_sha(resolved):
        raise ValueError(f"Ref {ref!r} did not resolve to a valid SHA: {resolved!r}")
    return resolved


def _git_diff_between_refs(base_ref: str, head_ref: str, expected_head_sha: str = "") -> tuple[str, list[str], str]:
    """Diff text, changed files, and head SHA for one immutable comparison.

    Both refs are first resolved to SHAs (`rev-parse --verify`); the diff
    and name-only calls then run between those SHAs, so a ref moving
    between calls cannot change the compared commits. Any git failure
    propagates so the caller can refuse to review rather than silently
    fall back to a live snapshot that may be a different revision.
    """
    # Validate both refs before any git invocation.
    _validate_git_ref(base_ref)
    _validate_git_ref(head_ref)
    base_sha = _resolve_ref_to_sha(base_ref)
    head_sha = _resolve_ref_to_sha(head_ref)
    if expected_head_sha and head_sha != expected_head_sha:
        raise ValueError(f"Resolved head SHA {head_sha} does not match event head SHA {expected_head_sha}")
    range_spec = f"{base_sha}...{head_sha}"
    diff_text = subprocess.check_output(["git", "diff", range_spec], text=True, errors="replace", timeout=_GIT_TIMEOUT_SECONDS)
    changed_files = _flatten_file_names(
        subprocess.check_output(["git", "diff", "--name-only", range_spec], text=True, errors="replace", timeout=_GIT_TIMEOUT_SECONDS).splitlines()
    )
    return diff_text, changed_files, head_sha


def _fetch_pr_diff_via_api(api_client: GitHubAPIClient, pr_number: int, event_head_sha: str = "") -> tuple[str, list[str], str]:
    """Live-API diff+files with pre/post head-SHA verification.

    Unified for every API-fallback source (event snapshot, live-fetched
    metadata, or verification failure): snapshot the live head SHA via
    `get_pr`, fetch diff+files, then re-snapshot. The SHA is reported as
    reviewed only if pre == post (an event-SHA divergence is logged but
    the verified live SHA is still accurate). On mismatch the whole
    sequence is retried once; if still unverified, '' is returned so no
    unverified SHA is ever labelled as reviewed.
    """
    diff_text = ""
    changed_files: list[str] = []
    verified_sha = ""
    for attempt in (1, 2):
        pre_sha = ""
        try:
            pre_sha = _pr_head_sha(api_client.get_pr(pr_number))
        except Exception as exc:
            print(f"[GitHubAPI Warning] Could not snapshot head SHA before diff fetch for PR #{pr_number} (attempt {attempt}): {exc}", file=sys.stderr)
        diff_text = api_client.get_pr_diff(pr_number)
        changed_files = _flatten_file_names(api_client.get_pr_files(pr_number))
        post_sha = ""
        try:
            post_sha = _pr_head_sha(api_client.get_pr(pr_number))
        except Exception as exc:
            print(f"[GitHubAPI Warning] Could not snapshot head SHA after diff fetch for PR #{pr_number} (attempt {attempt}): {exc}", file=sys.stderr)
        if pre_sha and pre_sha == post_sha:
            verified_sha = pre_sha
            break
        verified_sha = ""
        print(
            f"[GitHubAPI Warning] PR #{pr_number} head SHA unverified on attempt {attempt}: "
            f"pre={pre_sha or 'unknown'} post={post_sha or 'unknown'}; retrying once." if attempt == 1 else
            f"[GitHubAPI Warning] PR #{pr_number} head SHA unverified on attempt {attempt}: "
            f"pre={pre_sha or 'unknown'} post={post_sha or 'unknown'}; reviewed head SHA will be omitted from the report.",
            file=sys.stderr,
        )
    if verified_sha and event_head_sha and event_head_sha != verified_sha:
        print(
            f"[GitHubAPI Warning] PR #{pr_number} head SHA mismatch: event head {event_head_sha} "
            f"!= verified API head {verified_sha}; the event snapshot is stale, reviewing the verified live snapshot.",
            file=sys.stderr,
        )
    return diff_text, changed_files, verified_sha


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

        # For comment-dispatched reviews, fetch full PR metadata through the API
        if api_client and pr_number and not pr_data.get("title"):
            try:
                pr_data = api_client.get_pr(pr_number)
            except Exception as exc:
                print(f"[GitHubAPI Warning] Could not fetch PR #{pr_number} metadata: {exc}", file=sys.stderr)

        diff_text = ""
        changed_files: list[str] = []
        reviewed_head_sha = ""
        title = pr_data.get("title", "")
        body = pr_data.get("body", "")
        base_ref = pr_data.get("base", {}).get("ref", "main")
        head_ref = pr_data.get("head", {}).get("ref", "head")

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

        if review_base_ref and review_head_ref:
            try:
                # Fail closed (RuntimeError, no API fallback) rather than
                # warn-only: these refs were workflow-validated against the
                # event SHAs, so any failure/mismatch means the validated
                # snapshot is unavailable and reviewing would mislabel it.
                diff_text, changed_files, reviewed_head_sha = _git_diff_between_refs(
                    review_base_ref, review_head_ref, expected_head_sha=event_head_sha
                )
            except Exception as exc:
                raise RuntimeError(
                    f"Unable to obtain the PR diff for review (base={review_base_ref}, head={review_head_ref}). "
                    f"Refusing to publish a review without real diff content: {exc}"
                ) from exc
        elif api_client and pr_number:
            # API fallback (fork PRs / workflow_dispatch): no validated refs.
            # Verified pre/post snapshot; reviewed SHA is '' if unverifiable.
            diff_text, changed_files, reviewed_head_sha = _fetch_pr_diff_via_api(api_client, pr_number, event_head_sha=event_head_sha)
        else:
            # Local fallback (dry-run / no token / no PR number): honours a
            # single pinned ref if set, else the previous defaults.
            base_sha = review_base_ref or "origin/main"
            head_sha = review_head_ref or "HEAD"
            try:
                diff_text, changed_files, reviewed_head_sha = _git_diff_between_refs(base_sha, head_sha)
            except Exception as exc:
                raise RuntimeError(
                    f"Unable to obtain the PR diff for review (base={base_sha}, head={head_sha}). "
                    f"Refusing to publish a review without real diff content: {exc}"
                ) from exc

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
        )

        print(f"Running Multi-Agent PR Review on PR #{pr_number}...")
        report = orchestrator.run_pr_review(ctx)
        if reviewed_head_sha and isinstance(report, str) and f"**Reviewed Head SHA**: `{reviewed_head_sha}`" not in report:
            report = report.rstrip() + f"\n\n**Reviewed Head SHA**: `{reviewed_head_sha}`\n"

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
            pinned_diff_used = False
            if explain_base_ref and explain_head_ref:
                try:
                    diff_or_context, _changed_files, _reviewed_sha = _git_diff_between_refs(explain_base_ref, explain_head_ref)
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
