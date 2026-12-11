<!-- markdownlint-disable MD060 -->

# HP Chromebook 13 G1 Linux GitHub AI Bot

Production multi-agent GitHub review and issue triage bot for
**HP Chromebook 13 G1 (Google Chell / Lars platform) Linux Enablement**.

---

## 🌟 Key Features

1. **🔒 Secure Execution Boundary (`pull_request_target`)**:
    - Executes trusted bot code from the default branch (`main` / `master`).
    - Fetches immutable PR commits into isolated refs
      (`refs/chell-bot/review-base`, `refs/chell-bot/review-head`) with SHA validation.
    - Untrusted fork code is never checked out or executed; fork PR diffs are fetched through the
      GitHub API. Automatic `pull_request_target` reviews of fork PRs run only when the PR author's
      association is trusted (OWNER / MEMBER / COLLABORATOR); `/review` via `issue_comment` runs only
      when the commenter's association is trusted, so a trusted commenter can trigger a review of a
      fork PR (API fallback; pinned refs are fetched only when the head repo is this repo).

2. **⚡ Multi-Provider LLM Engine**:
   - Native integration with **OpenCode Zen** (`https://opencode.ai/zen/v1/`) and **CPA** (`responses` API).
   - Reads `CPA_BASE_URL`, `CPA_API_KEY`, and `OPENCODE_API_KEY` from repository secrets.
   - Automatic retry on token truncation with doubled token budgets.

3. **🔍 Deterministic Rule Pre-Scanner**:
   - AST/regex detection of dangerous `rm -rf` without variable checks in shell scripts.
   - Strict `90-chromebook-keyboard.hwdb` single-space indentation verification.
   - udev `==` comparison rule verification.
   - ChromeOS EC `GUINT32_TO_LE()` little-endian wrapper checks in `crfpmoc` C driver code.

4. **📋 Multi-Agent PR Review Pipeline**:
   - `hardware_driver`: C driver, ALSA UCM2, udev, hwdb, EC fan/battery limits.
   - `script_safety`: ShellCheck, root/user separation (`get_real_user`), backup manifest tracking.
   - `docs_public`: Bilingual sync between `README.md` and `README.zh-TW.md`, REUSE/SPDX licensing, MarkdownLint.
   - `explainer_agent`: Plain-language maintainer summary.

5. **🎯 Decision-First Issue Triage (0–100 Quality Scoring)**:
   - Structured checklist with required sections (`CLASSIFICATION`, `ACTIONABILITY`, `ROOT_CAUSE_HYPOTHESES`,
     `QUALITY_BREAKDOWN`, `MISSING_INFO`).
   - Audio Dummy Output (stale UCM PCM index `,1`/`,2` vs device `0`), `/dev/cros_fp` permissions, HWDB DMI mismatch, and S0ix Modern Standby playbooks.
   - Automated label application from allowlisted tags.
   - Sticky comments: updates existing bot comments in-place without timeline spam.

---

## 🚀 Slash Commands

In issue and PR comment threads:

- `/review`: Triggers a fresh multi-agent PR review or issue investigation.
- `/triage`: Runs the issue triage agent to compute quality score and missing-info checklist.
- `/explain`: Generates a non-jargon plain-language summary for maintainers.

---

## 🧪 Local Testing

Run all unit tests locally:

```bash
python3 -m unittest discover -s github_bot/tests -v
```

Dry-run review on local git diff:

```bash
python3 github_bot/src/github_runner.py --mode=review --dry-run
```

Dry-run issue triage on local issue text:

```bash
ISSUE_TITLE="[Bug]: No sound after installing Ubuntu 26.04" \
ISSUE_BODY="Settings show only Dummy Output. wpctl status lists no Built-in Speakers (SSM4567); aplay -l shows SSM4567 [AVS I2S SSM4567] with PCM device 0 only." \
python3 github_bot/src/github_runner.py --mode=triage --dry-run
```

---

## Environment Interface

The runner reads everything from the environment (no CLI overrides for
secrets or target selectors):

| Variable | Used for | Required |
|---|---|---|
| `GITHUB_TOKEN` | GitHub REST API auth (comments, labels, PR metadata) | in CI |
| `GITHUB_REPOSITORY` | Repo slug (`owner/repo`) for API calls | in CI |
| `GITHUB_EVENT_PATH` | JSON event payload from the Actions trigger | in CI |
| `PR_NUMBER` / `ISSUE_NUMBER` | Target selector for slash-command dispatches | in CI |
| `REVIEW_BASE_REF` / `REVIEW_HEAD_REF` | Immutable refs (`refs/chell-bot/review-base` / `refs/chell-bot/review-head`) fetched and SHA-validated by the workflow, which also exports the validated pair as `REVIEW_BASE_SHA` / `REVIEW_HEAD_SHA`. When both refs are set, both are first peeled to commits via `rev-parse --verify <ref>^{commit}` and the diff and changed-file list (`git diff --name-only -z`) are taken from `git diff` between those resolved SHAs — regardless of `GITHUB_TOKEN` — the resolved base/head SHAs are recorded in the report, and a mismatch against the expected SHA fails closed (no review published). Expected SHAs are selected per side independently: workflow-exported SHA first, then event SHA, then (pinned comment-dispatched reviews only) live-API SHA. For pinned comment-dispatched reviews (no event title), live metadata is fetched; if that fetch raises, or the metadata lacks a base/head SHA or base/head ref name, the review fails closed before any git diff (empty body alone does not fail; when both workflow SHAs are exported and the live pair diverges, the existing live-pair mismatch check fires first). Missing ref names are never invented as `main`/`head`; they render as `unknown` in the LLM prompt. Exactly one ref set warns and is cleared in API mode, but is honoured locally (base side defaults to `origin/main`, head side to `HEAD`). When absent (fork PRs / `workflow_dispatch`), the live API fallback snapshots PR metadata (base+head SHA, base+head ref, title/body, expected changed-files count) before and after fetching, fetches diff+files anchored by that SHA pair via the compare endpoint when available (pulls-endpoint fallback is pair-checked best-effort), completeness-checks the file list against the expected count, and retries once if the (base_sha, head_sha, base_ref) triple changed; a snapshot missing a SHA or a ref name is an invalid snapshot (retry once, then fail closed). Compare files are validated: a missing/malformed compare response is rejected to the pulls fallback, invalid/duplicate compare entries flag that listing incomplete (unless a successful pulls fallback replaces it), the 300-file compare cap is proven complete only by matching the expected count, and an empty diff with a known nonzero expected change count fails closed after retry. Provenance is tracked per artifact: mutable-fallback (unverified provenance) snapshots publish UNVERIFIED with APPROVED withheld; verified (anchored) snapshots with an incomplete listing publish INCOMPLETE; NEEDS_CHANGES/BLOCKER dominates both. `get_pr_files` paginates up to 10 pages (1000 files) with a page-11 probe in this API fallback; an incomplete listing (pagination cap, repeated page, dropped invalid/duplicate entries, or a count mismatch vs the snapshot) is flagged in the report. Metadata is taken from the accepted verified snapshot, the report displays reviewed base/head (+merge-base when available) SHAs, and if no verified API snapshot can be obtained it fails closed (`RuntimeError`, nothing published). | in CI (same-repo PRs); optional locally |
| `CPA_BASE_URL`, `CPA_API_KEY` | CPA LLM provider (secrets) | for CPA |
| `OPENCODE_API_KEY` | OpenCode Zen LLM provider (secret) | for OpenCode |
| `.env` | Any of the above; auto-loaded from the repo root or `github_bot/` | optional |

Provider/model definitions live in `github_bot/config/LLM_config.example.json`
(copy it to `LLM_config.json`; `${VAR}` placeholders are interpolated from the
environment). The bot resolves its own identity via `GET /user` with
`GITHUB_TOKEN` to decide which comments are its own sticky comments — the
`GITHUB_ACTOR` of the triggering workflow is never trusted for that purpose.
