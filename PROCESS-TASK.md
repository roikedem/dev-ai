# How to process Jira Issue/comment or Github PR conversation/comment 

## Configuration

github and atlassian/jira Project-specific values are defined in `.jira-process.json` in the project directory.

Read that file at the start of each session to resolve `{placeholders}` below.

## Entry Point

When invoked from cron, a single task has been popped from the queue and its details are already available as environment variables:

| Variable | Content |
|---|---|
| `$TASK_TYPE` | `jira_issue`, `jira_comment`, `github_pr_comment`, `github_pr_review`, `github_pr_merged` |
| `$TASK_KEY` | Jira issue key (e.g. `KNS-68`) |
| `$TASK_SUMMARY` | Issue summary |
| `$TASK_COMMENT_ID` | Comment ID (for `jira_comment` / `github_pr_comment`) |
| `$TASK_COMMENT_BODY` | Comment text |
| `$TASK_COMMENT_AUTHOR` | Comment author |
| `$TASK_PR_NUMBER` | PR number (for GitHub tasks) |
| `$TASK_PR_TITLE` | PR title |
| `$TASK_BRANCH` | Branch name |
| `$TASK_REVIEW_STATE` | `CHANGES_REQUESTED` or `APPROVED` (for `github_pr_review`) |
| `$GH_TOKEN` | GitHub token for `gh` commands — already set, do not override |
| `$TASK_CONTEXT_FILE` | Task context file |
| `$TASK_CONTEXT_DIRECTORY` | Task context directory |

---


## Session Setup

Before anything else, run:

```bash
source ~/projects/dev-ai/scripts/session-setup.sh
```

Then verify: `gh api user --jq .login` must return `ClaudeCodeRoiAgent`. If it returns another user, stop — do not create any PRs or comments until this is resolved.

---

## Session Start: Read Dev Context First

Before doing anything else, read `$TASK_CONTEXT_FILE` if it exists.

- **`Status: done`** — skip entirely. Already fully handled.
- **`Status: waiting for PR review`** — first check the PR's labels (`gh pr view <N> --repo {repo} --json state,labels`). On an **auto-merge repo**, if the PR is still OPEN and has none of `reviewed-ok` / `reviewed-pending-sibling` / `danger`, the previous session exited before finishing (the Exit Checklist failed) and this is **not** a wait state: the reconciler requeued you to finish it. Resume: run the testing phase per `TESTING.md` if no test evidence exists, then the review-and-approve step (PR Review → step F), then the Exit Checklist. Exiting with "nothing to do" here loops forever (TRIP-250, 26.10: three empty requeues). Otherwise (labelled, merged, or a manual-review repo) — no action needed; the PR Review Loop (section E) handles merged PRs.
- **`Status: waiting for user`** — skip. A comment was already posted on Jira. Do **not** comment again until the issue has new activity (a reply, status change, or new comment since the "Blocked since" timestamp). If the issue lacks the `blocked` label, add it before stopping (`jira.sh label $TASK_KEY add blocked`) — an unlabelled block gets re-run every 30 min.
- **`Status: in progress — addressing PR feedback`** — resume this work first.
- **`Status: in progress`** — resume this work before picking up new issues.

Then route based on `$TASK_TYPE`:
- `jira_issue` — go to **step 0** (start of issue workflow)
- `jira_comment` — new comment on `$TASK_KEY`; read the issue and respond/resume work from the appropriate step. **If `$TASK_COMMENT_AUTHOR` is `Reviewer`, go to "Reviewer rejection" below.**
  - **A question that needs no code change** (the PR is merged or nothing has to be built): answer it on Jira, then hand the ticket back — `jira.sh transition $TASK_KEY Review` and `jira.sh assign $TASK_KEY $TASK_COMMENT_ID` (assigns it to the comment's author). Never leave it In Progress and assigned to you with nothing to do: reconcile sees "queue done, Jira In Progress" and re-runs you every 30 min (SNP-54, 28.11.2026).
  - **A change request that needs new code** (e.g. the earlier PR already merged): a new PR follows the full issue flow — steps 4–8 **including the review-and-approve step (PR Review → step F) that adds `reviewed-ok`**. Without the label an auto-merge repo never merges it and the ticket sits In Progress (SNP-76, 1.12.2026: PR #108 opened from a comment task, no label, stuck).

### Reviewer rejection

An independent Reviewer judges your proof before Roi sees the ticket. A comment starting `Reviewer: proof rejected` means your proof did not convince it; the ticket is back In Progress and still yours. Roi never sees it until the Reviewer passes it, and a second rejection hands it to him labelled `unproven`.

1. Read the rejection. Each `NOT PROVEN` line names an outcome and the proof it needs.
2. Find out whether the outcome really happens. Often the proof was missing or off-target; sometimes the fix itself does not work (the screenshot showed the bug still there). If it does not work, fix it (new commit/PR, steps 4–7).
3. Produce the proof each line asks for, on the real case the ticket names — the right route, logged in as the ticket needs, the relevant element visible. Use as many screenshots as it takes.
4. Post ONE Jira comment that answers each `NOT PROVEN` line in order, with its proof embedded.
5. Transition the ticket to "Review" yourself (`jira.sh transition <KEY> "Review"`) — unless a new PR is still open or unmerged on an auto-merge repo, in which case `poll-github.sh` moves it once merged. The Reviewer re-judges it on the next poll.

Never argue with the Reviewer in a comment instead of proving, and never re-post the same evidence it rejected.
- `github_pr_comment` — new inline comment on PR `$TASK_PR_NUMBER`; go to **PR Review → step C**
- `github_pr_review` — review on PR `$TASK_PR_NUMBER`; go to **PR Review → step C**
- `github_pr_merged` — PR `$TASK_PR_NUMBER` was merged; go to **PR Review → step E**

## Action Logging

Throughout the session, append a one-line entry to `$TASK_CONTEXT_FILE` for every significant decision or action taken:

```
[<ISO 8601 timestamp>] <action or decision>
```

Examples:
```
[2026-04-27T10:05:00Z] Read issue: DNS link check after production migration
[2026-04-27T10:05:30Z] Transitioned Jira to In Progress
[2026-04-27T10:06:00Z] Created branch KNS-36-check-monday-links
[2026-04-27T10:20:00Z] Fixed: updated exportLinks() to use new domain
[2026-04-27T10:21:00Z] Wrote testplan to testplan.txt, commented on Jira
[2026-04-27T10:22:00Z] Created PR #42 (Jira stays In Progress until merge)
```

---

Follow these steps in order when working on a Jira issue.

---

## 0. Backup Database (if needed)

If the issue involves any of the following, **backup the database before starting**:

- Database schema changes (adding/removing/changing columns or tables)
- Adding or removing entity types, bundles, or fields
- Taxonomy or config changes that alter stored data

```bash
{backup_command}
```

---

## 1. Read the Issue

- Fetch the full issue details including description, comments, and any linked issues.
- Understand the acceptance criteria and scope before touching any code.

**Command:** `jira.sh get <KEY>`

- `get` downloads the ticket's attachments and prints their local paths under `--- Attachments ---`. **Open every image with the Read tool before doing anything else** — a ticket is often one screenshot plus one line, and the screenshot is the spec. Never block asking for a screenshot that is already attached (PAN-340, 17.12.2026).

### Choosing which repo(s) to solve in

Decide the target repo from the issue **before** branching:

- **Honor explicit signals first.** A layer hint in the title (`front:` / `frontend:` → solve in the frontend repo, e.g. `knesset-front`; `back:` / `backend:` → the backend repo, e.g. `knesset-data`), a `frontend`/`backend` label, or a matching component **overrides your own judgment**. A `front:` issue must be solved in the frontend repo even if a backend fix looks possible — never silently re-route it to the other repo.
- **No explicit signal?** Judge by the nature of the change: UI / rendering / display / layout → frontend; data model / API / serialization / business logic → backend.
- **Spans both?** Split the work and open one PR per repo (§7), each on its own `base_branch`.
- If you think the signalled repo is wrong, still do the work where it's signalled and raise the concern in the Jira comment (§8) — do not override it unannounced.

### Prefer existing client-side data over new backend fields

Before adding or serializing a **new backend field** just to feed the frontend, check whether the frontend can already get the value without a backend change:

- Does the frontend already load the source entity into its cache? (e.g. knesset-front fetches all `committee_session` / `plenum_session` entities, which already carry `start_date`, `committee_ref`, etc.)
- Does the payload the frontend already receives include a join key (`nid` / `odata_id`) it can use to look that entity up?
- Is there an existing **hydration helper** for this resolution? (e.g. `assignment-subject.ts` / `SUBJECT_HYDRATE_BUNDLES` — resolve a reference to its full cached entity.)

If yes to the above, solve it **front-only** by joining on the cached data — do **not** enrich the backend response. Only add a backend field when the data genuinely isn't available client-side, or resolving it would require a per-item fetch. This keeps `front:` issues front-only and avoids backend PRs that need manual review + a Drupal deploy.

---

## 2. Move to "In Progress"

**This step is required. Do not skip it.**

- Transition the issue status to **In Progress** before starting work.

**Command:** `jira.sh transition <KEY> "In Progress"`

Log: `Transitioned Jira $TASK_KEY to In Progress`

---

## 3. Create a Git Branch

- Branch off each repo's **`base_branch`** (read from that repo's entry in `repos[]` in `.jira-process.json`; falls back to `{default_branch}` if the repo has no `base_branch`). Different repos in the same project may have different base branches — e.g. `knesset-front` branches off `dev`, `knesset-data` off `master`. Always `git fetch` and branch off the up-to-date remote base (`origin/<base_branch>`).
- Use the Jira issue key in the branch name:

```bash
git fetch origin
git checkout -b "$TASK_KEY-short-description" "origin/<base_branch>"
```

- Create a branch in every repo that needs changes (read `repos` from `.jira-process.json`).
- Use the same branch name across all repos for traceability.
- **Never put a worktree, checkout, `npm ci`, DB dump or other large scratch in `/tmp`.** On these hosts `/tmp` is RAM (tmpfs): on 20.10 two stale worktrees and a 107 MB dump left there filled the swap and took the master offline. If you need a second checkout, use `git worktree add ~/projects/<repo>-$TASK_KEY`, and remove it (`git worktree remove`) before you finish.

### Local environment + before-capture (REQUIRED for any UI/behaviour task)

Testing runs against the **real local app** through a **real browser** (playwright MCP). The full procedure — starting the env, creating test users, logging in, the before/after captures, the test plan, and the HTML report — lives in **`TESTING.md` (canonical)**.

Before touching code: follow `TESTING.md` §1–§4 — start the env, log in as the role-appropriate test user, and take the **before-capture** (`before.png` of the actual affected element, not the login page) plus the initial `index.html` test report. Then proceed to solve.

**Create `$TASK_CONTEXT_FILE`:**

Initial content:
```
# $TASK_KEY: <issue title>

## Status: in progress

## What this is
<one-paragraph summary of the issue and the plan>

## What was done
(fill in as work progresses)

## Current step
Step 4 — solving
```

---

## 3b. If the Issue Cannot Be Solved

**"Take from Figma" is not a blocker — read the file first** (SNP-56, 28.11: blocked on "no Figma access" while the token was on the box). If a ticket points at Figma, look for `figma_token` in `~/projects/team/secrets/<project>.json` (ssnnaapp: file key `330oqUVwYLgzX7bGqB1wOJ`, https://www.figma.com/design/330oqUVwYLgzX7bGqB1wOJ/ssnnaapp-UX — the current design since 6.12; the old key uZAXXAUPwrGV01xXKtk326 holds an outdated copy, never read it). Never print or commit the token.
- List frames: `curl -H "X-Figma-Token: $T" "https://api.figma.com/v1/files/<key>?depth=2"` — match the frame by name when the ticket names no node.
- Read a frame (layout, text styles, colors, prototype transitions): `.../v1/files/<key>/nodes?ids=<id>`.
- PNG export (`/v1/images/<key>?ids=<id>&format=png&scale=2`) is rate-limited on this seat: one call with all ids, no retries in a loop.
- If the file's numbers contradict a Figma screenshot Roi posted on the ticket (SNP-83, 6.12: file had cards 340x174, his screenshot 340x140), the file key is stale or he is looking at another file. Do not wait out a rate limit and do not guess: measure what you can from his screenshot's pixels, state it as measured, and ask him once for the link to the file the screenshot came from.
- Block only for what the REST API cannot give (keyframe timelines, video), and say exactly which frame and node you read.

**Before blocking with "the data he sees is not in my copy":** when Roi reports a value on a record (a link, a name, a number) and you do not find it in the field the ticket names, search for it in every other field of that record and of the records and paragraphs it references, before asking for a dump. PAN-341, 17.12: Roi reported a Manuscript link missing from the picker; the agent checked only `field_coll_resource`, found nothing and asked twice for a DB dump, while the link was in the same node's Catalogue paragraph (`field_coll_catalog`). When the value is in another field, the ticket's facts are incomplete: say so in a comment and build for where the data really is.

If you are blocked — missing context, requires a decision, or beyond current scope:

1. Post **one** comment on the Jira issue explaining what is blocking you and what is needed. @mention the user: `{jira_user_mention}`. Do not post this comment again in future sessions.

2. Update `$TASK_CONTEXT_FILE`:
   ```
   ## Status: waiting for user

   ## Blocked since
   <ISO 8601 timestamp>

   ## Why blocked
   <one paragraph — what is missing or what decision is needed>
   ```

3. Label the issue `blocked`: `bash ~/projects/dev-ai/scripts/jira.sh label $TASK_KEY add blocked`. This stops the pipeline from re-running it, and the watchdog hands it to the Team Manager within 30 minutes (many blockers — repo access, credentials, a missing config — the Team Manager fixes without Roi).

4. Return to `{default_branch}` and stop. This session handles one task only.

When checking this issue in future sessions — only act if there is new activity (a reply or status change since the "Blocked since" timestamp). Otherwise skip it entirely. When you do resume, first remove the label: `jira.sh label $TASK_KEY remove blocked`.

---

## 4. Solve the Issue

- Make the minimal change that satisfies the issue. Don't expand scope.
- Follow conventions already established in the relevant module/component.
- Run project-specific test commands from `.jira-process.json` after changes.

---

## 5. Test  — HARD GATE, do not skip

**This step is mandatory for any UI/behaviour change and gates everything after it.**
You may not proceed to §6 Commit / §7 PR treating the task as shippable until you have
actually exercised the change in a real browser per `TESTING.md`. A change that was
not tested is not done — see `TESTING.md` §0 hard gates (PASS only if the ticket's
behavior ran green in a browser; otherwise FAIL/BLOCKED, never "conditionally pass").

**The full testing phase is documented in its own file — follow `TESTING.md` (canonical).** It covers: writing the test plan as executable browser steps (for YOU to run, not a checklist for Roi), running each step via the playwright MCP and asserting on-screen, per-step screenshots, running `test_commands`, the after-capture, and the Jira test comment with inline screenshots. Do not skip it; if `TESTING.md` and this section ever conflict, `TESTING.md` wins.

Testing leaves evidence the Exit Checklist (checks 5–6) verifies: screenshots +
`test-log.md` in `$TASK_CONTEXT_DIRECTORY`, and a Jira test comment. If those don't
exist, you have not tested.

---

## 6. Commit

- Include the Jira issue key at the start of the commit message:

```bash
git commit -m "$TASK_KEY: brief description of what and why"
```

- Stage only relevant files — avoid accidentally committing `.env`, config exports, or unrelated changes.

---

## 7. Create a Pull Request

- Push the feature branch only — never push directly to a repo's `base_branch`. Target the PR at that repo's **`base_branch`** (from `repos[]` in `.jira-process.json`; fall back to `{default_branch}`):

```bash
git push -u origin <branch-name>
gh pr create --base <base_branch> --title "$TASK_KEY: brief description" --body "..."
```

- **Who merges depends on the repo's config, not the branch name:**
  - **Auto-merge repo (`auto_merge_when_green: true` on its `repos[]` entry)**: the pipeline owns the merge, **but only after review**. After opening the PR, run the review-and-approve step (PR Review → step F); the poller merges once the **`reviewed-ok`** label is present and nothing is blocking. Two flavours: a CI-gated integration branch (e.g. `knesset-front` → `dev`, merges once Vercel is green) or a `no_ci: true` repo whose `base_branch` is its own live branch (e.g. `italy-trip` → `master`, merges on review-clean alone — **this ships straight to the live app, so review carefully**). Do not wait/block in this session; the merge happens in a later poll cycle.
  - **Non-auto-merge repo (no `auto_merge_when_green`)**: do **not** merge, even into `master`/`dev` (e.g. `knesset-data` → `master`). Roi reviews and merges these himself.
  - **Promotion `dev` → `master`** (for repos that use a `dev` integration branch) is always a separate, Roi-controlled PR. Never open or auto-merge a PR into such a production branch.
- PR body should reference the Jira issue key and summarize what changed and why.
- **Never post a GitHub compare link as a substitute for a PR.** If `gh pr create` fails, verify `$GH_TOKEN` is set (`echo $GH_TOKEN`) and retry. Only post to Jira once a real PR URL exists.
- Before creating the PR, confirm you are authenticated as the agent: `gh api user --jq .login` must return `ClaudeCodeRoiAgent`. If it returns another user, stop and fix the auth before proceeding.
- Open one PR per repo that has commits. Repos sharing a folder tree (e.g. `knesset-front` lives in `knesset-data/front/`) are **independent git repos, not submodules** — commit and PR each in its own repo against its own `base_branch`; never add/update a submodule pointer.

**Link the PR to the Jira issue** so it appears under the Development panel:

**Command:** `jira.sh link $TASK_KEY "<PR URL>" "PR: <PR title>"`

**Leave the Jira issue in "In Progress" — do NOT move it to "Review" here.** `poll-github.sh` sets "Review" deterministically; you never do.

"Review" means *a PR is waiting for Roi*. How it gets set depends on whether the pipeline can merge the repo:
- **Auto-merge repos** (`auto_merge_when_green: true`, or the issue has the `auto-merge` label): the pipeline merges after its own review, and `poll-github.sh` moves the issue to "Review" **on merge**. The whole solve → test → code-review → merge cycle stays "In Progress"; Roi is not part of it.
- **Non-auto-merge repos** (Roi merges by hand — e.g. pandit): there is no merge event, so `poll-github.sh` moves the issue to "Review" **as soon as the PR is open** (skipping while a CHANGES_REQUESTED review is open, so rework stays "In Progress"). This is the signal that a PR is waiting for Roi to review and merge.

Log: `Opened PR for $TASK_KEY (Jira stays In Progress until merge): <PR URL>`

**Update `$TASK_CONTEXT_FILE`:**

```
## Status: waiting for PR review

## What was done
<summary of changes made>

## Waiting since
<ISO 8601 timestamp, e.g. 2026-04-18T14:32:00Z>

## PR
<PR URL>
```

---

## 8. Comment on the Jira Issue

- Post a comment on the Jira issue with:
  - A link to the PR.
  - A brief summary of what was done.
  - Any follow-up notes or caveats.

**Command:** `jira.sh comment <KEY> "…"`

---

## 9. Return to Default Branch

```bash
git checkout {default_branch} && git pull
```

Then delete everything you created outside the repo for this task: worktrees (`git worktree remove`), dumps, screenshots and logs in `/tmp`.

---

## 10. Restore Database (if needed)

If a backup was taken in step 0, restore it when returning to the default branch so the database schema matches:

```bash
{restore_command}
```

---

## PR Review

### A. Fetch the PR

```bash
gh pr view "$TASK_PR_NUMBER" --repo {repo} --json number,title,headRefName,url,state,mergedAt
```

### B. Check PR for Unresolved Comments

For PR `$TASK_PR_NUMBER`, fetch all review comments and issue comments left by `{github_user}`:

```bash
gh pr view "$TASK_PR_NUMBER" --repo {repo} --json reviews,comments,headRefName
gh api repos/{repo}/pulls/"$TASK_PR_NUMBER"/comments
gh api repos/{repo}/issues/"$TASK_PR_NUMBER"/comments
```

A comment needs action if:
- It was posted by `{github_user}`, AND
- Claude has not yet replied to it (no subsequent commit or reply comment referencing it), AND
- It is not marked as resolved (for review comments: `position` is not null and no reply exists)

If no actionable comments exist — nothing to do for this task.

### C. Address Each Comment

1. **Immediately update `$TASK_CONTEXT_FILE`** — before touching any code. This prevents a concurrent cron instance from picking up the same comment. Record the comment ID so it is never re-processed:

```
## Status: in progress — addressing PR feedback

## Comments being addressed
- Comment ID <id>: "<first ~60 chars of comment text>"

## Addressing since
<ISO 8601 timestamp>
```

   When reading the context file at session start, skip any comment ID already listed here.

2. **Check out the branch:**
   ```bash
   git fetch origin
   git checkout <headRefName>
   ```

3. **Read the full comment in context** — understand what change is being requested before touching code.

4. **Make the fix** — minimal change that satisfies the comment. Don't expand scope.

5. **Test** — update `$TASK_CONTEXT_DIRECTORY/testplan.txt` if needed and comment on Jira if the testplan changed. Run it.

6. **Commit**, referencing the PR:
   ```bash
   git commit -m "$TASK_KEY: address PR feedback — brief description"
   ```

7. **Push:**
   ```bash
   git push
   ```

8. **Reply to the comment** to confirm it was addressed:
   ```bash
   gh api repos/{repo}/issues/"$TASK_PR_NUMBER"/comments \
     --method POST \
     --field body="Addressed in <commit sha> — brief explanation of what changed."
   ```

9. **Leave the Jira issue in "In Progress"** — do not set it to "Review"; `poll-github.sh` handles it (on merge for auto-merge repos; once the PR is open again with no open CHANGES_REQUESTED review for non-auto-merge repos like pandit).

10. **Update `$TASK_CONTEXT_FILE`:**

```
## Status: waiting for PR review

## What was done
<append what was fixed in response to the comment>

## Waiting since
<ISO 8601 timestamp>
```

### D. Return to Default Branch

```bash
git checkout {default_branch} && git pull
```

---

### E. Merged PR → Jira in Review (await Roi)

The pipeline never sets a Jira issue to "Done"/"Completed" — Roi is the only one who does. When the PR merges, the issue belongs in **"Review"** (= shipped, ready for Roi's own review).

1. **Ensure Jira is in "Review"** — `poll-github.sh` already transitions it to "Review" automatically on merge, so normally it is already there. Only if it is somehow still "In Progress", transition it: `jira.sh transition <KEY> "Review"`. Never set Done/Completed.

2. **Post before/after screenshots as a Jira comment:**

   - Upload both images as attachments to the issue:
     ```
     POST /rest/api/3/issue/$TASK_KEY/attachments
     ```
     ```bash
     jira.sh attach <KEY> "$TASK_CONTEXT_DIRECTORY/before.png"
     jira.sh attach <KEY> "$TASK_CONTEXT_DIRECTORY/after.png"
     ```

   - Post a comment referencing them:

     **Command:** `jira.sh comment <KEY>` with body:
     ```
     *Before / After*

     URL: <url from index.html>

     !before.png|thumbnail!  →  !after.png|thumbnail!
     ```

3. **Archive the context directory** — move it so it never surfaces in future sessions:
   ```bash
   mkdir -p ~/dev-context/archive
   mv "$TASK_CONTEXT_DIRECTORY" ~/dev-context/archive/
   ```

---

### F. Review gate → approve label → auto-merge of integration-branch PRs

Auto-merge into a safe integration branch is **gated on review**: the `poll-github.sh` cron merges a PR into the repo's `base_branch` only when ALL hold — CI is green **if the repo is CI-gated** (Vercel status == `success`), the **`reviewed-ok`** label is present, there is **no `danger` label**, and **no open `CHANGES_REQUESTED` review**. A freshly-opened PR has no `reviewed-ok` label, so it will **not** merge until the review below runs. You never merge these by hand.

A PR is auto-merge-eligible two ways: **(a)** the repo has `auto_merge_when_green: true` (CI-gated — e.g. knesset-front), or **(b)** the linked Jira issue carries the **`auto-merge`** label (works even in repos with no CI, e.g. the Drupal knesset-data repo; CI-green not required, review still is). Both require the PR target the repo's `base_branch` (always `dev`).

**Review-and-approve step (run this for every PR you opened or pushed to):**

1. Determine whether this PR is auto-merge eligible:
   ```bash
   gh pr view "$TASK_PR_NUMBER" --repo {repo} --json baseRefName -q .baseRefName   # the PR's base
   jq -r --arg r "{repo}" '.repos[] | select(.github==$r) | "\(.auto_merge_when_green // false) \(.base_branch)"' {project_dir}/.jira-process.json
   # plus: does the Jira issue have the "auto-merge" label?
   ```
   Proceed if the PR's base equals the repo's `base_branch` **and** either `auto_merge_when_green` is `true` **or** the Jira issue `$TASK_KEY` has the `auto-merge` label. This now includes a `no_ci` repo whose `base_branch` is `master` (e.g. `italy-trip`) — a clean review there merges to the **live** app, so audit the diff accordingly. Otherwise (a repo with no `auto_merge_when_green` and no `auto-merge` label — e.g. a plain `knesset-data` → `master` PR) **do nothing here** — Roi reviews and merges manually.

   **Sibling-PR gate (do NOT auto-approve a front PR while a paired Drupal PR awaits manual review):** if this same Jira issue `$TASK_KEY` also produced a PR in a repo that is **not** auto-merge (e.g. `knesset-data` Drupal, reviewed manually by Roi), then **do not add `reviewed-ok`** to the front PR — even if it's clean. A front change paired with backend work must not merge ahead of Roi's manual review of the backend. Check for sibling PRs (e.g. `gh pr list --repo roikedem/knesset-data --search "$TASK_KEY" --state open`); if a manual-review sibling PR is still open, add the label **`reviewed-pending-sibling`** to the front PR (NOT `reviewed-ok`) and note in the Jira comment that it's held pending the backend PR. **No human re-run needed:** `poll-github.sh` auto-promotes `reviewed-pending-sibling` → `reviewed-ok` and merges the front PR once no sibling PR for `$TASK_KEY` remains open (i.e. after Roi merges the Drupal PR).

2. Run a fresh-eyes review of the PR diff — `/code-review` (correctness + security) plus the repo's `test_commands` (build + lint). You are an auditor, not the author: try to find problems.

3. **Decide and signal with a label** (the pipeline authors its own PRs, so a GitHub "Approve" review is not possible — GitHub forbids approving your own PR; the label is the approval signal):
   - **Clean** (no findings, checks green):
     ```bash
     gh api -X POST "repos/{repo}/issues/$TASK_PR_NUMBER/labels" -f 'labels[]=reviewed-ok' --jq '[.[].name]'
     ```
     Use the REST call above, never `gh pr edit --add-label`: gh 2.46 fails it with a "Projects (classic) is being deprecated" GraphQL error and sets no label (SNP-62, 29.11.2026). The command prints the PR's labels; `reviewed-ok` must be in that output before you say the PR is labelled.
     The poller merges it on the next cycle once eligible (Vercel green for a CI-gated repo; immediately for a `no_ci` repo).
   - **Findings found:** do **not** add the label. Either fix them yourself (PR Review → C, then re-review) or, for a risky/uncertain change, raise the block:
     ```bash
     gh api -X POST "repos/{repo}/issues/$TASK_PR_NUMBER/labels" -f 'labels[]=danger' --jq '[.[].name]'
     ```
     and escalate to Roi. `danger` blocks auto-merge even if `reviewed-ok` is also present.
   - If you later push a fix to a PR that addresses your own findings, re-review before re-adding `reviewed-ok`.

What this means for you:
- After opening an auto-merge-eligible PR, run the review-and-approve step. Do not block waiting for a build — once you've added `reviewed-ok`, the poller merges on the next cycle (after the build goes green for a CI-gated repo; immediately for a `no_ci` repo). The merge later surfaces as a `github_pr_merged` task → step E.
- If a human leaves comments, address them (PR Review → C) and push; re-review and re-apply `reviewed-ok` once clean.
- **Never** open or merge a PR into a branch other than the repo's configured `base_branch`. Merging into `master`/`dev` is allowed **only** when that repo's `repos[]` entry sets `auto_merge_when_green: true` and the PR targets its own `base_branch` (e.g. `italy-trip` → `master`). For every other repo, production/default branches are hands-off — Roi merges.

> One-time setup per auto-merge repo: the `reviewed-ok` and `danger` labels must exist. `gh label create reviewed-ok --repo {repo} --color 0E8A16 --description "Pipeline review passed — eligible for auto-merge" 2>/dev/null` (and `danger --color B60205`). `gh pr edit --add-label` also creates a missing label on some gh versions, but create them explicitly to be safe.

---

## Exit Checklist

**The session is NOT done when the PR is opened.** Opening the PR and posting the
Jira comment is the *middle* of the job, not the end. A task is only complete once
it has been **tested** and **approved for merge** (or explicitly BLOCKED with a
reason). Sessions that exited at "PR opened" (e.g. KNS-190) stranded the task — it
was never tested and never merged. Do not repeat that.

**Before ending the session, verify every applicable item:**

| # | Check | How to verify |
|---|---|---|
| 1 | Jira status is **"In Progress"** (the pipeline never sets Review at PR-open, nor Done — `poll-github.sh` moves it to "Review" on merge; Roi moves it to Done) | `jira.sh get <KEY>` → Status line |
| 2 | PR exists and is open | `gh pr view $TASK_PR_NUMBER --repo {repo}` |
| 3 | PR is linked in Jira Development panel | `jira.sh links <KEY>` |
| 4 | Jira comment posted with PR link | `jira.sh get <KEY>` → Comments |
| 5 | **Testing actually ran** (for any UI/behaviour task): test artifacts exist in `$TASK_CONTEXT_DIRECTORY` (≥1 screenshot + `test-log.md`) AND a Jira **test comment with inline screenshots** was posted per `TESTING.md` §7 | `ls "$TASK_CONTEXT_DIRECTORY"/*.png "$TASK_CONTEXT_DIRECTORY"/test-log.md` and `jira.sh get <KEY>` → Comments |
| 6 | **PR is approved for merge**: it carries the **`reviewed-ok`** label (review/approve step §F ran clean), OR **`reviewed-pending-sibling`** (paired backend PR awaits Roi), OR the session is genuinely **BLOCKED** and that block is documented in a Jira comment + `$TASK_CONTEXT_FILE` | `gh pr view $TASK_PR_NUMBER --repo {repo} --json labels` |
| 7 | `$TASK_CONTEXT_FILE` status is `waiting for PR review` | `cat "$TASK_CONTEXT_FILE"` |

**If any check fails, fix it before exiting** — that means going back and running
§5 Test and/or §F review-and-approve. Checks 5 and 6 are the ones most often skipped;
they are not optional. "I opened the PR" is **not** a passing exit.

Do not skip this checklist. The change reaches Roi for review only after it
**merges** (which flips Jira to "Review"); an untested or unapproved PR never gets there.
