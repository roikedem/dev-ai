#!/usr/bin/env python3
"""
Reconciler — detect and fix pipeline inconsistencies the normal flow leaves behind.

Deterministic, no LLM. Runs on a cron. For each enabled project it checks:

  1. Stuck Jira status — a queue task is `done` and a PR exists for the issue, but
     Jira is still "Work in progress"/"In Progress" (never advanced to Review).
     FIX: transition the Jira issue to "Review".
  2. Missing reviewed-ok — an open dev-targeted PR is mergeable/clean but has no
     `reviewed-ok` (and isn't held as `reviewed-pending-sibling`): the solver exited
     before its test + review/approve steps (the KNS-190 failure: stopped at "PR
     opened"). We do NOT approve unreviewed work; instead REQUEUE the issue so a
     fresh session completes test + review-and-approve (idempotent; skip-if-live).
  3. Stray repo PNGs / dirty tree — test screenshots left in a project repo working
     tree. FIX: move stray *.png at repo root into ~/dev-context/_reconciled/ and
     report. (Conservative: only untracked PNGs directly in a repo root.)
  4. Orphaned / stale tasks — queue task `done` but NO PR and Jira not advanced
     (silent drop); or `in_progress` with no live session on this host. FLAG.

Safe by design: only the high-confidence fixes (1, 3) auto-apply; the rest are
logged and emailed. Read-mostly; every write is idempotent.

Usage: reconcile.py [--dry-run]
"""

import json
import html
import os
import re
import shlex
import subprocess
import sys
import time
import urllib.parse
from datetime import datetime, timezone
from pathlib import Path

DRY = "--dry-run" in sys.argv

HOME = Path.home()
DEV_AI = Path(__file__).resolve().parent.parent
REGISTRY = HOME / ".config" / "dev-ai.json"
JIRA_TOKEN = (HOME / ".config" / "atlassian-api-token").read_text().strip()
JIRA_EMAIL = "roikedem+claudecode@gmail.com"
JIRA_BASE = "https://intotodev.atlassian.net/rest/api/3"
AGENT_JIRA_ID = "712020:5fe763f6-0c14-4439-aa98-f55d5ee09cb7"  # the agent — to tell its comments from Roi's
GH_TOKEN = (HOME / ".config" / "claude-agent-gh-token").read_text().strip()
NEON = HOME / ".config" / "dev-ai-neon-connection-params"
RECONCILED_DIR = HOME / "dev-context" / "_reconciled"
# How recently a dirty file must have been touched to count as a live edit
# rather than orphaned work (see the uncommitted-edits check below).
DIRTY_FRESH_SECONDS = 6 * 3600
LOG = DEV_AI / "logs" / "reconcile.log"

findings = []   # (severity, project, msg) — severity: FIX|FLAG
details = {}    # "{project}|{msg}" -> extra HTML (e.g. a diff) shown in the email only


def log(msg):
    LOG.parent.mkdir(parents=True, exist_ok=True)
    line = f"[{datetime.now().isoformat(timespec='seconds')}] {msg}"
    with open(LOG, "a") as f:
        f.write(line + "\n")
    print(line)


def sh(cmd, env=None, check=False):
    e = os.environ.copy()
    if env:
        e.update(env)
    return subprocess.run(cmd, shell=True, capture_output=True, text=True, env=e, check=check)


def jira_get(path):
    cmd = (f'curl -sf -u "{JIRA_EMAIL}:{JIRA_TOKEN}" -H "Accept: application/json" '
           f'"{JIRA_BASE}/{path}"')
    r = sh(cmd)
    if r.returncode != 0:
        return None
    try:
        return json.loads(r.stdout)
    except Exception:
        return None


def jira_status(key):
    d = jira_get(f"issue/{key}?fields=status")
    if not d:
        return None
    return d["fields"]["status"]["name"]


_AGENT_ID = None


def assigned_to_agent(key):
    """True if the issue's assignee is the pipeline agent (the account these
    creds authenticate as). A ticket blocked on Roi is reassigned to him; the
    pipeline must leave it alone until it is handed back. Without this,
    reconcile requeued Roi-blocked tickets every 30 min (6.10-11.10.2026:
    ~240 cycles of agents re-reading context only to exit 'waiting for user').
    Unknown (API failure) counts as agent, preserving the old behaviour."""
    global _AGENT_ID
    if _AGENT_ID is None:
        me = jira_get("myself")
        _AGENT_ID = (me or {}).get("accountId", "")
    d = jira_get(f"issue/{key}?fields=assignee,labels,issuelinks")
    if not d or not _AGENT_ID:
        return True
    # Same dependency gate as poll-jira.sh: a "Blocks" link carrying
    # `outwardIssue` is a prerequisite, finished once it reaches Review/Done.
    # Re-running before then only makes the agent stop and label it blocked
    # again (FC-5, 25.10.2026: queued while FC-2/FC-3/FC-4 were unmerged).
    for l in d["fields"].get("issuelinks") or []:
        o = l.get("outwardIssue")
        if (l.get("type") or {}).get("name") == "Blocks" and o and \
                o["fields"]["status"]["name"] not in ("Review", "Done"):
            return False
    # A `blocked` label (PROCESS-TASK 3b) means the agent is waiting on someone:
    # re-running it only re-reads context and exits (FC-1/FC-2, 25.10.2026: 10
    # one-minute runs in 5h while the bot lacked repo access). The watchdog
    # hands it to the Team Manager instead.
    if "blocked" in (d["fields"].get("labels") or []):
        return False
    # Same, for an agent that recorded the block only in its context file and
    # never labelled it (PAN-42/PAN-236/TRIP-123/FT-12, 25.10.2026: re-run every
    # 30 min for hours, each run "still waiting on you"). A reply from Roi still
    # reaches the agent as a jira_comment task. Backfill the label so the
    # watchdog hands it to the Team Manager.
    ctx = Path.home() / "dev-context" / key / "context.txt"
    if ctx.exists() and re.search(r"^##\s*Status:\s*waiting for user", ctx.read_text(),
                                  re.M | re.I) and not tm_answered(key) \
            and not unblocked_since(key, ctx.stat().st_mtime):
        if not DRY:
            sh(f'bash "{DEV_AI}/scripts/jira.sh" label "{key}" add blocked')
        return False
    # An open Roi-queue item for this ticket (source_key jira-blocked:<KEY>) means
    # the Team Manager already handed the blocker to Roi, even if the label was
    # removed. Re-running only exits "waiting on Roi" (SNAP-2, 12.11.2026: label
    # dropped after triage, requeued every 30 min).
    if roi_queue_blocked(key):
        return False
    a = d["fields"].get("assignee") or {}
    return a.get("accountId") == _AGENT_ID


def tm_answered(key):
    """True if the newest comment on the ticket is the Team Manager's ruling
    (it posts as the agent account, prefixed "Team Manager:"). The context file
    still says "waiting for user" until the agent's next run rewrites it, so the
    backfill above re-labelled a ticket the TM had just unblocked and requeued
    (PAN-297, 16.11.2026: label removed 15:14, re-added 15:37, alerted again)."""
    d = jira_get(f"issue/{key}/comment?orderBy=-created&maxResults=1")
    cs = (d or {}).get("comments") or []
    return bool(cs) and "Team Manager:" in json.dumps(cs[0].get("body"))[:400]


def unblocked_since(key, ts):
    """True if someone took the `blocked` label off after the agent wrote its
    "waiting for user" context (epoch `ts`). That removal is the unblock itself,
    whatever the comment says: an answer posted without the "Team Manager:"
    prefix was re-labelled 28 min later and alerted again (FC-31, 28.12.2026).
    Unknown (API failure) counts as not unblocked, the old behaviour."""
    d = jira_get(f"issue/{key}/changelog?maxResults=100")
    for h in reversed((d or {}).get("values") or []):
        for i in h.get("items") or []:
            if i.get("field") != "labels":
                continue
            was = "blocked" in (i.get("fromString") or "").split()
            now = "blocked" in (i.get("toString") or "").split()
            if was != now:
                # newest change of the label decides: a removal after `ts`
                return was and _epoch(re.sub(r"([+-]\d\d)(\d\d)$", r"\1:\2",
                                             h["created"])) > ts
    return False


ROI_QUEUE = HOME / "projects" / "team" / "agents" / "team-manager" / "roi-queue.json"


def roi_queue_blocked(key):
    """True if Roi's queue holds an open item keyed jira-blocked:<key>."""
    try:
        items = json.loads(ROI_QUEUE.read_text()).get("items", [])
    except (OSError, ValueError):
        return False
    return any(i.get("source_key") == f"jira-blocked:{key}" and
               i.get("state") == "open" for i in items)


def jira_transition_to_review(key):
    """Move a Jira issue to 'Review'. Idempotent enough — caller checks status first."""
    d = jira_get(f"issue/{key}/transitions")
    tid = next((t["id"] for t in (d or {}).get("transitions", [])
                if t["name"].lower() == "review"), None)
    if not tid:
        return False
    body = shlex.quote(json.dumps({"transition": {"id": tid}}))
    cmd = (f'curl -sf -u "{JIRA_EMAIL}:{JIRA_TOKEN}" -H "Content-Type: application/json" '
           f'-X POST "{JIRA_BASE}/issue/{key}/transitions" -d {body}')
    return sh(cmd).returncode == 0


def repo_auto_merge(cfg, repo):
    """True if this repo auto-merges (front); False = needs Roi's manual review (Drupal)."""
    return any(r.get("auto_merge_when_green")
               for r in cfg.get("repos", []) if r["github"] == repo)


def _epoch(s):
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except Exception:
        return 0.0


def rework_pending(key, repo, pr_num):
    """Roi requests changes by commenting on the Jira ticket and moving it to
    In Progress — NOT by a GitHub review. Rework is pending only if his latest
    non-agent comment is newer than the PR's LAST COMMIT: once the agent reworks
    and pushes, the commit moves past the comment and the ticket may advance.
    Mirrors poll-github.sh's guard."""
    commits = gh(f"repos/{repo}/pulls/{pr_num}/commits?per_page=100") or []
    last_commit = max((c.get("commit", {}).get("committer", {}).get("date")
                       for c in commits if c.get("commit")), default=None)
    c = jira_get(f"issue/{key}/comment?orderBy=-created&maxResults=30") or {}
    human = [cm["created"] for cm in c.get("comments", [])
             if (cm.get("author") or {}).get("accountId") != AGENT_JIRA_ID]
    if not last_commit or not human:
        return False
    return max(_epoch(t) for t in human) > _epoch(last_commit)


def gh(path):
    r = sh(f'GH_TOKEN={GH_TOKEN} gh api "{path}" 2>/dev/null')
    if r.returncode != 0 or not r.stdout.strip():
        return None
    try:
        return json.loads(r.stdout)
    except Exception:
        return None


def issue_has_pr(repos, key):
    """Return (state, number, repo, labels) of the most relevant PR for this key, or None."""
    for repo in repos:
        prs = gh(f"search/issues?q=" + urllib.parse.quote(f"repo:{repo} is:pr {key} in:title"))
        if prs and prs.get("items"):
            it = prs["items"][0]
            labels = [l["name"] for l in it.get("labels", [])]
            return ("MERGED" if it.get("pull_request", {}).get("merged_at") else it["state"].upper(),
                    it["number"], repo, labels)
    return None


class QueueDBError(RuntimeError):
    """The queue database is unreachable — findings would be meaningless."""


def psql(query):
    if not NEON.exists():
        raise QueueDBError(f"missing connection params: {NEON}")
    # source connection params then run psql
    cmd = f'set -a; . "{NEON}"; set +a; psql -t -A -F "|" -c "{query}"'
    # The Supabase pooler drops ~1 in 12 TLS handshakes ("SSL error: unexpected
    # eof while reading", 16.12.2026). A connection that never opened ran no
    # SQL, so retrying it is safe (same rule as queue.sh); a SQL error is not
    # retried, and a DB that stays down still aborts the run below.
    for attempt in (1, 2, 3):
        r = sh(cmd)
        if not (r.returncode == 2 and re.search(r"connection to server .* failed", r.stderr or "")):
            break
        if attempt < 3:
            time.sleep(attempt * 2)
    if r.returncode != 0:
        # Previously this returned [] — so a total outage produced zero rows,
        # zero findings, and a cheerful "clean". Reconcile was blind and said so
        # in the affirmative. Never again: this aborts the whole run loudly.
        raise QueueDBError((r.stderr or r.stdout or "").strip()[:300])
    return [line.split("|") for line in r.stdout.strip().splitlines() if line.strip()]


def check_project(proj):
    pdir = proj["dir"]
    cfg_path = Path(pdir) / ".jira-process.json"
    if not cfg_path.exists():
        return
    cfg = json.loads(cfg_path.read_text())
    repos = [r["github"] for r in cfg.get("repos", [])]
    name = Path(pdir).name

    # ---- 1 & 4: queue tasks: done/in_progress reconciliation -------------------
    rows = psql(
        "SELECT task_key, status, task_pr_number FROM tasks "
        f"WHERE project_dir='{pdir}' AND task_type='jira_issue' "
        "AND task_key IS NOT NULL AND task_key <> '' "
        "AND queued_at > now() - interval '14 days' ORDER BY id DESC"
    )
    seen = set()
    for row in rows:
        if len(row) < 2:
            continue
        key, status = row[0], row[1]
        if key in seen:
            continue
        seen.add(key)
        if status != "done":
            # in_progress with no live session is suspicious, but the cron's own
            # recover() handles crashes; only flag tasks stuck in_progress > 1h.
            continue
        jstatus = jira_status(key)
        if jstatus is None:
            continue
        jlow = jstatus.lower()
        if jlow in ("review", "in review", "completed", "done", "canceled", "closed"):
            continue  # already advanced or closed — fine
        if not assigned_to_agent(key):
            continue  # handed to Roi (blocked on him) — not the pipeline's to re-run
        # A task marked `done` whose Jira never reached Review/Done is STUCK: the
        # session exited (e.g. hit the turn limit) before finishing its final
        # steps (merge / transition / post report). The right fix is NOT to patch
        # Jira ourselves — that would advance Jira ahead of an unmerged PR. Instead
        # REQUEUE the task so the pipeline re-runs it and finishes it properly
        # (idempotent: a re-run resumes from $TASK_CONTEXT_FILE, merges if needed,
        # transitions Jira). The `done` flag was the lie; undo it by re-enqueuing.
        pr = issue_has_pr(repos, key)
        pr_desc = f"PR #{pr[1]} {pr[0]}" if pr else "no PR yet"

        # Don't pile up: skip if a non-done task for this key is already queued/running.
        live = psql(
            "SELECT count(*) FROM tasks "
            f"WHERE project_dir='{pdir}' AND task_key='{key}' AND status <> 'done'"
        )
        if live and live[0] and int(live[0][0]) > 0:
            continue

        # An open PR on a manual-review repo (Drupal) is waiting on ROI, not the
        # pipeline — set Jira to 'Review' so it surfaces on his board. Auto-merge
        # repos (front) instead requeue so the pipeline finishes its own review.
        manual_review = bool(pr) and pr[0] == "OPEN" and not repo_auto_merge(cfg, pr[2])

        # Requeueing already failed to move it: two reconcile re-runs of this key
        # finished in the last 12h and Jira still isn't in Review. A third run
        # only re-reads the context and exits "nothing to do" (SNP-54,
        # 28.11.2026: Roi reassigned a merged, `unproven` ticket to ask a
        # question; the agent answered and left it In Progress; requeued every
        # 30-60 min). Flag it for the Team Manager instead.
        spins = psql(
            "SELECT count(*) FROM tasks "
            f"WHERE project_dir='{pdir}' AND task_key='{key}' AND status='done' "
            f"AND dedup_key LIKE 'reconcile:{key}:%' "
            "AND queued_at > now() - interval '12 hours'"
        )
        if spins and spins[0] and int(spins[0][0]) >= 2:
            findings.append(("FLAG", name,
                f"{key}: queue 'done' but Jira still '{jstatus}' ({pr_desc}) after "
                f"{spins[0][0]} reconcile re-runs in 12h — NOT requeued again; the agent "
                f"has nothing to do. Hand the ticket back (Review + assignee) or fix its state."))
            continue

        # Already-reviewed open PR: the pipeline has finished its part, so
        # requeueing cannot help — the blocker is the merge, not the build.
        # Without this guard the dedup key (which carries a fresh timestamp)
        # requeues on EVERY run: TRIP-45 burned a pipeline cycle every 30 min
        # for 14h on 2026-07-28 while its PR sat un-mergeable. Section 2b below
        # already flags a wedged reviewed-ok PR, so the signal isn't lost.
        if bool(pr) and pr[0] == "OPEN" and not manual_review and "reviewed-ok" in (pr[3] or []):
            findings.append(("FLAG", name,
                f"{key}: PR #{pr[1]} is reviewed-ok but still open and Jira is '{jstatus}' — "
                f"NOT requeued (re-running the solver cannot merge it). Merge is wedged; "
                f"check {pr[2]} logs/poll-github.log for the auto-merge error."))
            continue

        if DRY:
            findings.append(("FIX", name,
                f"{key}: queue 'done' but Jira '{jstatus}' ({pr_desc}) → "
                f"{'would set Review' if manual_review else 'would requeue'} [dry-run]"))
        elif manual_review:
            if rework_pending(key, pr[2], pr[1]):
                findings.append(("SKIP", name,
                    f"{key}: In Progress with a human comment newer than PR #{pr[1]} — "
                    f"rework requested, leaving In Progress (not bounced to Review)"))
                continue
            ok = jira_transition_to_review(key)
            findings.append(("FIX", name,
                f"{key}: open PR #{pr[1]} awaiting manual review → "
                f"{'Jira set to Review' if ok else 'Review transition FAILED'}"))
        else:
            payload = json.dumps({"type": "jira_issue", "key": key})
            dedup = f"reconcile:{key}:{datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S')}"
            r = sh(f'''bash "{DEV_AI}/scripts/queue.sh" push "{pdir}" '{payload}' "{dedup}"''')
            ok = r.returncode == 0
            findings.append(("FIX", name,
                f"{key}: queue 'done' but Jira still '{jstatus}' ({pr_desc}) → "
                f"{'requeued for the pipeline to finish' if ok else 'requeue FAILED'}"))

    # ---- 2: open PRs missing reviewed-ok --------------------------------------
    for repo in repos:
        base = next((r.get("base_branch") for r in cfg.get("repos", []) if r["github"] == repo), None)
        prs = gh(f"repos/{repo}/pulls?state=open&per_page=30") or []
        for pr in prs:
            if base and pr.get("base", {}).get("ref") != base:
                continue
            labels = [l["name"] for l in pr.get("labels", [])]
            if "reviewed-ok" in labels or "danger" in labels:
                continue
            if "reviewed-pending-sibling" in labels:
                continue  # intentionally held for a paired backend PR — poll-github promotes it
            num = pr["number"]
            # mergeable + clean check (cheap signal: mergeable_state)
            detail = gh(f"repos/{repo}/pulls/{num}")
            mstate = (detail or {}).get("mergeable_state", "unknown")
            if mstate not in ("clean", "unstable"):  # unstable = checks pending but mergeable
                continue
            # An open, clean, dev-targeted PR with no reviewed-ok means the solver
            # session exited before running its test + review/approve steps (the
            # KNS-190 failure: ended at "PR opened"). Don't approve unreviewed work
            # ourselves — instead REQUEUE the issue so a fresh session completes the
            # test + review-and-approve steps (the hardened Exit Checklist forces it).
            key = (pr.get("head", {}).get("ref") or "").upper()
            m = re.match(r"([A-Z]+-\d+)", key)
            key = m.group(1) if m else None
            if not key:
                findings.append(("FLAG", name,
                    f"{repo} PR #{num} ('{pr['title'][:50]}') open, {mstate}, no reviewed-ok — "
                    f"can't derive Jira key from branch; needs manual review/label"))
                continue
            # Only requeue issues that are NOT already finished. If Roi has marked the
            # Jira Done/Closed/Canceled, the open PR is a leftover, not work to finish —
            # don't reopen it. Unknown status (None) → skip too (can't verify).
            jstatus = jira_status(key)
            if jstatus is None or jstatus.lower() in (
                "done", "completed", "closed", "canceled", "cancelled"
            ):
                continue
            if not assigned_to_agent(key):
                continue  # handed to Roi (blocked on him) — not the pipeline's to re-run
            # Don't pile up: skip if a non-done task for this key is already queued/running.
            live = psql(
                "SELECT count(*) FROM tasks "
                f"WHERE project_dir='{pdir}' AND task_key='{key}' AND status <> 'done'"
            )
            if live and live[0] and int(live[0][0]) > 0:
                continue
            # Manual-review repo (Drupal): no reviewed-ok ever — it waits on Roi, so
            # set Jira to 'Review'. Auto-merge repo (front): requeue to finish review.
            manual_review = not repo_auto_merge(cfg, repo)
            if manual_review and jstatus.lower() in ("review", "in review"):
                continue  # already on Roi's review board — nothing to do
            if DRY:
                findings.append(("FIX", name,
                    f"{key}: {repo} PR #{num} no reviewed-ok → "
                    f"{'would set Review' if manual_review else 'would requeue'} [dry-run]"))
            elif manual_review:
                ok = jira_transition_to_review(key)
                findings.append(("FIX", name,
                    f"{key}: {repo} PR #{num} awaiting manual review → "
                    f"{'Jira set to Review' if ok else 'Review transition FAILED'}"))
            else:
                payload = json.dumps({"type": "jira_issue", "key": key})
                dedup = f"reconcile:{key}:{datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S')}"
                r = sh(f'''bash "{DEV_AI}/scripts/queue.sh" push "{pdir}" '{payload}' "{dedup}"''')
                ok = r.returncode == 0
                findings.append(("FIX", name,
                    f"{key}: {repo} PR #{num} open, {mstate}, no reviewed-ok (review-approve step "
                    f"didn't run) → {'requeued to finish test+review' if ok else 'requeue FAILED'}"))

    # ---- 2b: reviewed-ok PRs that can't merge (wedged) ------------------------
    # A PR that is reviewed-ok + green but NOT cleanly mergeable never merges: the
    # auto-merge gate (poll-github) requires `mergeable` and silently skips it on
    # every poll. (KNS-191 #128: shared the branch a prior PR was rebase-merged
    # from, so dev diverged → permanent conflict.) Nothing else surfaces this, so
    # it sits wedged forever while Jira stays in Review. Flag it for Roi.
    for repo in repos:
        base = next((r.get("base_branch") for r in cfg.get("repos", []) if r["github"] == repo), None)
        prs = gh(f"repos/{repo}/pulls?state=open&per_page=30") or []
        for pr in prs:
            if base and pr.get("base", {}).get("ref") != base:
                continue
            labels = [l["name"] for l in pr.get("labels", [])]
            if "reviewed-ok" not in labels:
                continue
            num = pr["number"]
            detail = gh(f"repos/{repo}/pulls/{num}")
            mstate = (detail or {}).get("mergeable_state", "unknown")
            # clean = ready; unstable = checks pending but mergeable; behind = base
            # moved (poll-github updates it). Anything else with reviewed-ok is stuck.
            if mstate not in ("clean", "unstable", "behind"):
                findings.append(("FLAG", name,
                    f"{repo} PR #{num} ('{pr['title'][:50]}') is reviewed-ok but "
                    f"mergeable_state={mstate} — auto-merge can't merge it; needs a "
                    f"rebase/conflict-fix or close"))

    # ---- 3: stray PNGs in repo working trees ----------------------------------
    for repo in cfg.get("repos", []):
        local = Path(repo["local"])
        if not (local / ".git").exists() and not (local / ".git"):
            continue
        # untracked PNGs at repo root (test screenshots wrongly written here)
        r = sh(f'git -C "{local}" status --porcelain --untracked-files=all')
        strays = [ln[3:] for ln in r.stdout.splitlines()
                  if ln.startswith("?? ") and ln[3:].lower().endswith(".png") and "/" not in ln[3:]]
        if strays:
            RECONCILED_DIR.mkdir(parents=True, exist_ok=True)
            moved = []
            for f in strays:
                src = local / f
                if not src.exists():
                    continue
                if DRY:
                    moved.append(f)
                    continue
                dst = RECONCILED_DIR / f"{name}-{datetime.now().strftime('%Y%m%d-%H%M%S')}-{f}"
                try:
                    src.rename(dst)
                    moved.append(f)
                except Exception:
                    pass
            if moved:
                findings.append(("FIX", name,
                    f"{repo}: moved {len(moved)} stray screenshot(s) out of repo root → {RECONCILED_DIR}"
                    f"{' [dry-run]' if DRY else ''}: {', '.join(moved)}"))

    # ---- 3b: uncommitted tracked edits left in a repo (orphaned work) ----------
    # An agent that edits files but exits without committing leaves the change
    # stranded — invisible, never pushed, lost on the next checkout. (KNS-191: a
    # review-comment run edited assignment-teaser.tsx and exited 'done' with the
    # edit uncommitted.) --untracked-files=no so this won't double-fire on the
    # stray .png case handled above; only real modified/deleted tracked files.
    for repo in cfg.get("repos", []):
        local = Path(repo["local"])
        if not (local / ".git").exists():
            continue
        r = sh(f'git -C "{local}" status --porcelain --untracked-files=no')
        dirty = [ln for ln in r.stdout.splitlines() if ln.strip()]
        # Skip paths the repo itself lists in .gitignore but that are still
        # tracked — those are machine-written runtime state (e.g. the odata
        # fetcher's production.state.json, rewritten every 15 min by cron), not
        # orphaned agent work. Left in, they re-flag every single night forever.
        if dirty:
            paths = [ln[3:].strip().strip('"') for ln in dirty]
            ign = sh(f'git -C "{local}" check-ignore --no-index -- '
                     + " ".join(f'"{p}"' for p in paths))
            ignored = {ln.strip() for ln in ign.stdout.splitlines() if ln.strip()}
            if ignored:
                dirty = [ln for ln in dirty
                         if ln[3:].strip().strip('"') not in ignored]
        # Skip edits a live session is still making. This check is for ORPHANED
        # work — an agent that exited leaving the change stranded. A remote-control
        # session mid-task (e.g. vayisu-design-rc rewriting globals.css) is not
        # orphaned, and flagging it turns a live edit into a nightly false alarm
        # (2026-08-06: italy-trip theme work flagged while the Designer session
        # was actively editing it). Anything touched inside the window is still
        # someone's open work; it will be flagged for real once it goes quiet.
        if dirty:
            fresh_cutoff = time.time() - DIRTY_FRESH_SECONDS
            still = []
            for ln in dirty:
                p = local / ln[3:].strip().strip('"')
                try:
                    if p.stat().st_mtime >= fresh_cutoff:
                        continue          # live edit — leave it alone
                except OSError:
                    pass                  # deleted/unreadable — treat as stranded
                still.append(ln)
            dirty = still
        if dirty:
            files = ", ".join(ln[3:] for ln in dirty[:5])
            more = f" (+{len(dirty)-5} more)" if len(dirty) > 5 else ""
            msg = (f"{repo['github']} ({local}): {len(dirty)} uncommitted tracked "
                   f"change(s) — an agent edited but never committed: {files}{more}")
            findings.append(("FLAG", name, msg))
            # Attach the actual diff so the email is self-explanatory (path + what changed).
            diff = sh(f'git -C "{local}" diff HEAD').stdout
            if diff.strip():
                shown = html.escape(diff[:4000])
                if len(diff) > 4000:
                    shown += f"\n…(truncated — full diff: git -C {local} diff HEAD)"
                details[f"{name}|{msg}"] = (
                    '<pre style="font-size:12px;white-space:pre-wrap;background:#f6f6f6;'
                    f'border:1px solid #ddd;padding:8px;overflow:auto">{shown}</pre>')


def main():
    if not REGISTRY.exists():
        log("no dev-ai.json registry — nothing to do")
        return 0
    projects = [p for p in json.loads(REGISTRY.read_text()).get("projects", []) if p.get("enabled")]
    for proj in projects:
        try:
            check_project(proj)
        except QueueDBError as e:
            # Not a per-project finding — the pipeline itself is down. Abort the
            # run rather than reporting on projects we cannot actually inspect.
            msg = (f"QUEUE DB UNREACHABLE — reconcile aborted, pipeline is DOWN "
                   f"and its state is UNKNOWN (not clean). psql: {e}")
            log(msg)
            if not DRY:
                sh(f'''bash "{HOME}/projects/team/scripts/log.sh" '''
                   f'''"Reconcile" ERROR "{str(msg).replace('"', "'")}"''')
            return 1
        except Exception as e:
            findings.append(("FLAG", Path(proj["dir"]).name, f"reconcile error: {e}"))

    fixes = [f for f in findings if f[0] == "FIX"]
    flags = [f for f in findings if f[0] == "FLAG"]
    for sev, proj, msg in findings:
        log(f"{sev} [{proj}] {msg}")
    if not findings:
        log("clean — no inconsistencies found")

    # Notification policy: a DAILY DIGEST. Email at most once per calendar day, and
    # only when something actually needs attention (a flag is open). Auto-fixes are
    # NEVER emailed — they need no action and are already in the log. State tracks the
    # flag set as of the last email (to mark items new since you were last told) and
    # the date we last emailed, so standing flags nudge at most once a day.
    state_file = DEV_AI / "logs" / ".reconcile-flagged.json"
    emailed = set()
    last_email_date = ""
    try:
        st = json.loads(state_file.read_text())
        if isinstance(st, dict):
            emailed = set(st.get("emailed_flags", []))
            last_email_date = st.get("last_email_date", "")
        else:  # legacy: bare list of flag keys
            emailed = set(st)
    except Exception:
        pass

    cur_flags = {f"{p}|{m}" for _, p, m in flags}
    new_flags = cur_flags - emailed
    today = datetime.now().strftime("%Y-%m-%d")

    # Daily digest to the SHARED TEAM LOG (not Roi's inbox). Reconcile flags are
    # pipeline items needing attention, but Roi told the Team Manager twice he
    # doesn't know what to do with raw pipeline emails — so they go to internal
    # triage instead: the Project Manager's daily pass and the Team Manager's
    # briefing read the team log and decide if anything actually reaches Roi.
    # Log at most once per calendar day per flag-set, same digest cadence as before.
    should_email = bool(flags) and last_email_date != today

    if should_email and not DRY:
        n_new = len(new_flags)
        summary = "; ".join(f"[{p}] {m}{' (new)' if p+'|'+m in new_flags else ''}"
                            for _, p, m in flags)
        msg = (f"Reconcile: {len(flags)} pipeline item(s) need attention"
               + (f" ({n_new} new)" if n_new else "") + f" — {summary}")
        sh(f'''bash "{HOME}/projects/team/scripts/log.sh" '''
           f'''"Team Manager" WARN "{msg}"''')

    if not DRY:
        state_file.write_text(json.dumps({
            "emailed_flags": sorted(cur_flags if should_email else emailed),
            "last_email_date": today if should_email else last_email_date,
        }))
    return 0


if __name__ == "__main__":
    sys.exit(main())
