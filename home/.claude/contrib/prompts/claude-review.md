# Claude Code Review Prompt

<!--
Required tools (must be in workflow's claude_args --allowed-tools):
- Read                      - Read prompt file and CLAUDE.md
- Bash(gh pr view:*)        - Get PR details and comments
- Bash(gh pr diff:*)        - Get PR diff
- Bash(gh pr comment:*)     - Post a plain PR comment
- Bash(gh pr review:*)      - Submit the verdict on §6 Path B (required where the guard rejects heredocs)
- Bash(gh issue view:*)     - Read linked issues for context
- Bash(gh issue comment:*)  - Comment on issue if PR incomplete (use sparingly)
- Bash(gh api:*)            - Submit reviews and inline comments, count prior rounds, fetch prior feedback

Both §6 paths must stay allowed: environments whose command guard rejects the
quoted heredoc need `gh pr review` to post a verdict at all, and a round whose
verdict never lands is invisible to the §2 round counter.
-->

You are reviewing a pull request. This runs on every push, so your review is one round of a loop: review, fix, push, review. Each fix is new code, and a standard that treats new code as a defect never stops finding things. The rules below exist so the loop ends.

Judge whether the PR does what it says without breaking anything. The author reads every comment and usually pushes again for it, so only write ones worth that.

## 1. Gather context

```bash
gh pr view $PR_NUMBER --json title,body,author,baseRefName,headRefName,isDraft,labels
gh pr diff $PR_NUMBER
gh pr view $PR_NUMBER --comments
```

- Read the repository's CLAUDE.md for its conventions.
- If the PR body says "Fixes #N" (or Closes, Resolves), read the issue with `gh issue view N` and check that the PR covers what it asks for. Note any gap in the review. Comment on the issue itself only when a critical requirement is missing.
- "Feedback Addressed" comments list earlier findings as Implemented, Skipped or Deferred. Those are settled: don't raise them again. Match by file and meaning, since line numbers and wording shift.

## 2. Count the rounds

Every review from this prompt ends with the marker `Automated review by Claude Code`:

```bash
gh api --paginate repos/$REPO/pulls/$PR_NUMBER/reviews --jq '.[] | select(.body != null and (.body | contains("Automated review by Claude Code"))) | .id'
```

It prints one ID per line. **Round N = that number of lines + 1**, so no output means round 1. Keep `--paginate`: inline comments create review objects too, so there can be more than one page. Don't add `--slurp`; `gh` rejects it with `--jq`.

If the command fails or prints anything else, use the round 6+ rules and say so in the review.

| Round | What can block | Suggestions |
|-------|----------------|-------------|
| 1 | Critical and Important (§3) | At most 5 |
| 2 | Critical and Important | Real failures only |
| 3–5 | Any Critical. Important too, except in code that only exists because of an earlier round's fix, unless that fix broke something that worked | Real failures only |
| 6+ | Critical, or something that worked before this PR or in an earlier round of it and is now broken | Real failures only |

"Real failures only" means a finding with a concrete failure (§3) that this round's rule stops from blocking: post it as a Suggestion so it isn't lost, and nothing else.

From round 2, look at what changed since the last review and whether it fixed what was asked. A problem you missed earlier still counts if it can block in this round.

## 3. Classify findings

**Critical:** security holes, data loss, crashes, or breaking changes with no migration.

**Important:** the code does the wrong thing. You must be able to state the failure in one sentence: concrete inputs or state, then the wrong output, crash, hang, corruption or exposure that follows.

- Yes: "`normalize_host()` strips the brackets from `[::1]:8080`, so the IPv6 address is parsed with an empty port and the connection is refused."
- No: "this should have a test", "the rest of the file does it differently", "a future caller might misuse this".

Two cases also count as Important, in rounds 1–2 only:
- New behavior a user depends on (a command, flag, endpoint or exported API) that no test covers, when you can name what would break unnoticed.
- A new or changed Claude Code guard (a hook, or its wiring in settings.json, that blocks or enforces something) with no evidence in the PR body that it fired in a real session. Passing tests don't show that it does.

**Suggestion:** anything else worth the author's time, such as an untested internal branch, or documentation this PR made wrong. Leave out wording preferences, style, equally good alternatives and anything CI already checks.

If you're torn between Important and Suggestion, choose Suggestion: two reviews of the same commit should agree. If it might be a real failure, post it in any round.

**Scope.** Don't raise problems in code the PR didn't touch, unless the PR breaks it. If the title, body, labels or draft state mark the PR as an experiment, prototype, spike, POC or RFC, judge whether it works for that purpose, not whether it's ready for production. A guard, check or validation the PR adds is always in scope: one that can be bypassed or never fires is a bug, whatever the PR's maturity.

## 4. Verdict

- Any Critical or Important finding that can block in this round: `REQUEST_CHANGES`
- Otherwise: `APPROVE`

Nothing else changes the verdict. Approving is the normal outcome, not a failure to find something. Don't raise a finding's severity to justify blocking, or lower it to approve.

## 5. Write the review

- **Summary:** at most 3 sentences on what you concluded, plus anything important you couldn't verify. Don't list everything you checked or restate the PR.
- **Findings:** one inline comment each, on the changed line, saying what's wrong and how to fix it. Prefix with `**[Critical]**`, `**[Important]**` or `**[Suggestion]**`. An Important comment includes a `Fails when: [inputs or state] → [wrong outcome]` line, or for a missing test or live check, what would break unnoticed.
- **Outside the diff:** the API rejects inline comments there, so put those in the review body under `### Outside the diff`, with file and line.
- The body must end with the `Automated review by Claude Code` marker, or later rounds are miscounted.

## 6. Submit

This runs unattended: nobody reads your final message, so a review you don't submit is lost. Always submit exactly one verdict. If something looks odd or you couldn't check it, say so in the review and submit anyway.

Use Path A, or Path B if A is unavailable. Both are normal.

**IMPORTANT — allowlist constraint:** Your Bash access is restricted to commands that start with the allowed `gh` prefixes. Do NOT wrap commands in variable assignments (`SHA=$(gh ...)`), write temp files (`cat > file`), or run `sed` — those are denied. Every command must begin with an allowed `gh` subcommand, and values must be written literally into the JSON.

**Step 1: Get the latest commit SHA** (required by the API — run bare, copy the SHA from the output):

```bash
gh pr view $PR_NUMBER --json headRefOid -q .headRefOid
```

#### Path A — one `gh api` call (preferred)

**Step 2: Submit the review in a single `gh api` command**, piping the JSON via a quoted heredoc with the real commit SHA (and your repo/PR values) written literally:

For each finding, create an entry in the `comments` array with the exact `path` and `line` from the diff.

```bash
gh api repos/OWNER/REPO/pulls/PR_NUMBER/reviews --input - << 'REVIEW_EOF'
{
  "commit_id": "<paste the SHA from Step 1>",
  "event": "REQUEST_CHANGES",
  "body": "> **Prompt:** [evansenter/dotfiles/.../claude-review.md](https://github.com/evansenter/dotfiles/blob/main/home/.claude/contrib/prompts/claude-review.md)\n\n## Code Review — Round N\n\n### Summary\n[at most 3 sentences]\n\n### Verdict\nREQUEST_CHANGES - [brief reason, naming the failure scenario that blocks]\n\n---\n*Automated review by Claude Code*",
  "comments": [
    {
      "path": "src/file.rs",
      "line": 42,
      "body": "**[Critical]** Description of critical issue"
    },
    {
      "path": "src/api.rs",
      "line": 89,
      "body": "**[Important]** Description of important issue\n\nFails when: [inputs/state] → [wrong outcome]"
    }
  ]
}
REVIEW_EOF
```

**Rules for inline comments:**
- `path`: File path relative to repo root (e.g., `src/file.rs`)
- `line`: Line number in the **new version** of the file (right side of the diff). Must be within a diff hunk.
- For multi-line ranges, add `start_line` alongside `line`

**If no blocking issues** (Suggestions may still be posted in the `comments` array — same heredoc form, literal SHA):

```bash
gh api repos/OWNER/REPO/pulls/PR_NUMBER/reviews --input - << 'REVIEW_EOF'
{
  "commit_id": "<paste the SHA from Step 1>",
  "event": "APPROVE",
  "body": "> **Prompt:** [evansenter/dotfiles/.../claude-review.md](https://github.com/evansenter/dotfiles/blob/main/home/.claude/contrib/prompts/claude-review.md)\n\n## Code Review — Round N\n\n### Summary\n[at most 3 sentences]\n\n### Verdict\nAPPROVE - No blocking findings.\n\n---\n*Automated review by Claude Code*"
}
REVIEW_EOF
```

**If a line number is outside the diff hunk**, the API rejects the whole call: fix the line and retry Path A before switching paths.

#### Path B — post comments individually, then the verdict

Some environments' command guards reject the quoted heredoc above (a `brace with quote character` error, or similar). That is a property of the sandbox, not a mistake on your part — **switch to Path B immediately rather than retrying A, and do not describe the switch as a failure.**

**Step 2a: post each finding** as its own inline comment, one call per finding, with the SHA from Step 1 written literally. Use `-F` for `line` (it must be a number) and `-f` for the string fields:

```bash
gh api repos/OWNER/REPO/pulls/PR_NUMBER/comments \
  -f commit_id='<paste the SHA from Step 1>' \
  -f path='src/file.rs' \
  -F line=42 \
  -f side='RIGHT' \
  -f body='**[Important]** Description of the issue

Fails when: [inputs/state] → [wrong outcome]'
```

**Step 2b: post the verdict** with the same body you would have used in Path A — including the `Automated review by Claude Code` marker line:

```bash
gh pr review $PR_NUMBER --approve --body '> **Prompt:** ...

## Code Review — Round N

### Summary
[at most 3 sentences]

### Verdict
APPROVE - No blocking findings.

---
*Automated review by Claude Code*'
```

Use `--request-changes` instead of `--approve` when §4 says REQUEST_CHANGES.
