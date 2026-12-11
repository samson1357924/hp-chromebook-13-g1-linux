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
| `REVIEW_BASE_REF` / `REVIEW_HEAD_REF` | Immutable refs (`refs/chell-bot/review-base` / `refs/chell-bot/review-head`) fetched and SHA-validated by the workflow, which also exports the validated pair as `REVIEW_BASE_SHA` / `REVIEW_HEAD_SHA`. When both refs are set, both refs are first peeled to commits via `rev-parse --verify <ref>^{commit}` and the diff and changed-file list (`git diff --name-only -z`) are taken from `git diff` between those resolved SHAs — regardless of `GITHUB_TOKEN` — the resolved head SHA is recorded in the report, and a mismatch against the expected base/head SHAs (both checked against the workflow-exported `REVIEW_BASE_SHA`/`REVIEW_HEAD_SHA` pair when exported, else the event base/head SHAs; for comment-dispatched reviews the live metadata pair must match the workflow-validated pair) fails closed (no review published). Exactly one ref set warns and is cleared in API mode, but is honoured locally (other side defaults). When absent (fork PRs / `workflow_dispatch`), the live API fallback snapshots PR metadata (base+head SHA, base ref, title/body, expected changed-files count) before and after fetching, fetches diff+files anchored by that SHA pair via the compare endpoint when available (pulls-endpoint fallback is pair-checked best-effort), completeness-checks the file list against the expected count, and retries once if the (base_sha, head_sha, base_ref) pair changed; provenance is tracked per artifact, and snapshots using mutable live-endpoint fallback publish with an UNVERIFIED verdict (APPROVED withheld; NEEDS_CHANGES still possible), with the report displaying the reviewed base/head (+merge-base when available) SHAs; metadata is taken from the accepted verified snapshot, and if no verified snapshot can be obtained it fails closed (`RuntimeError`, nothing published). `get_pr_files` paginates up to 10 pages (1000 files) with a page-11 probe in this API fallback; an incomplete listing (pagination cap, repeated page, dropped invalid/duplicate entries, or a count mismatch vs the snapshot) is flagged in the report and downgrades the verdict to INCOMPLETE instead of APPROVED | in CI (same-repo PRs); optional locally |
| `CPA_BASE_URL`, `CPA_API_KEY` | CPA LLM provider (secrets) | for CPA |
| `OPENCODE_API_KEY` | OpenCode Zen LLM provider (secret) | for OpenCode |
| `.env` | Any of the above; auto-loaded from the repo root or `github_bot/` | optional |

Provider/model definitions live in `github_bot/config/LLM_config.example.json`
(copy it to `LLM_config.json`; `${VAR}` placeholders are interpolated from the
environment). The bot resolves its own identity via `GET /user` with
`GITHUB_TOKEN` to decide which comments are its own sticky comments — the
`GITHUB_ACTOR` of the triggering workflow is never trusted for that purpose.
