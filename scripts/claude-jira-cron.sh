#!/usr/bin/env bash

REPO_ROOT="${1:?Usage: claude-jira-cron.sh <project-dir>}"
DEV_AI_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCK="$REPO_ROOT/.claude-jira.lock"
LOG="$REPO_ROOT/logs/claude-jira.log"
READ_MAIN_SWITCH="$DEV_AI_ROOT/scripts/read-main-switch.sh"

ts()  { date '+%Y-%m-%d %H:%M:%S'; }
log() { echo "[$(ts)] $*" >> "$LOG"; }

mkdir -p "$REPO_ROOT/logs"
cd "$REPO_ROOT"

# Cron has a minimal PATH — extend it with common user install locations
export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && source "$NVM_DIR/nvm.sh" || true

SWITCH="$($READ_MAIN_SWITCH | tr -d '\r\n')"

if [[ "$SWITCH" == "ON" ]]; then
  # continue with the script
  :
else
  log "Main Switch is $SWITCH, quitting"
  exit 0
fi


source "$DEV_AI_ROOT/scripts/session-setup.sh"

# Guard: pro_plan is the intended mode (runs on the Max subscription, free).
# If auth fell back to api_key (e.g. ~/.config/dev-ai-auth-mode went missing),
# ANTHROPIC_API_KEY is set and every build would silently bill prepaid credits.
# Refuse to run unless explicitly allowed via ~/.config/dev-ai-allow-api-key.
if [ -n "$ANTHROPIC_API_KEY" ] && [ ! -f "$HOME/.config/dev-ai-allow-api-key" ]; then
    log "ABORT — api_key auth mode (ANTHROPIC_API_KEY set); would bill prepaid credits. Restore ~/.config/dev-ai-auth-mode=pro_plan, or touch ~/.config/dev-ai-allow-api-key to override."
    exit 1
fi

CLAUDE=$(which claude 2>/dev/null)
if [ -z "$CLAUDE" ]; then
    log "claude not found in PATH"
    exit 1
fi

QUEUE_SH="$DEV_AI_ROOT/scripts/queue.sh"

exec 9>"$LOCK"
if ! flock -n 9; then
    log "skipped — claude already running on this host"
    exit 0
fi

# --- Usage-limit pause -----------------------------------------------------
# When Claude's 5-hour usage window is exhausted every launch fails instantly.
# Cron fires every 2 min, so without this the project would thrash for hours.
# A previous run that hit the limit wrote an epoch "retry after" here; stay
# silent until then (no log spam), then resume. The task was requeued and the
# ~/dev-context file holds the partial state, so work continues where it
# stopped rather than restarting.
LIMIT_FILE="$REPO_ROOT/.claude-usage-limit"
if [ -f "$LIMIT_FILE" ]; then
    RETRY_AT=$(cat "$LIMIT_FILE" 2>/dev/null || echo 0)
    case "$RETRY_AT" in ''|*[!0-9]*) RETRY_AT=0 ;; esac
    if [ "$(date +%s)" -lt "$RETRY_AT" ]; then
        exit 0
    fi
    rm -f "$LIMIT_FILE"
    log "usage-limit pause expired — resuming"
fi

# Recover any in_progress tasks left by a previous crash on this host
# (only reached if the lock was NOT held, meaning no Claude is running)
RECOVERED=$("$QUEUE_SH" recover "$REPO_ROOT")
if [ -n "$RECOVERED" ]; then
    while IFS= read -r line; do
        log "recovered stuck task: $line"
    done <<< "$RECOVERED"
fi

# queue.sh exits 2 when the database itself is unreachable. That must NOT be
# read as "empty queue" — that misreading is exactly what made the 20.7 outage
# silent: every cron tick logged "queue empty" and exited 0 while nothing ran.
QUEUE_COUNT=$("$QUEUE_SH" count "$REPO_ROOT" 2>/dev/null)
QUEUE_RC=$?
if [ "$QUEUE_RC" -ne 0 ]; then
    log "ABORT — queue database unreachable (queue.sh exit $QUEUE_RC). Pipeline is DOWN, not idle."
    exit 1
fi
case "$QUEUE_COUNT" in ''|*[!0-9]*) QUEUE_COUNT=0 ;; esac
if [ "$QUEUE_COUNT" -eq 0 ]; then
    log "queue empty — skipping claude"
    exit 0
fi

# Pre-flight identity guard. The session can pass PROCESS-TASK.md's auth gate
# without doing the work (it just declines and exits 0), which would mark the
# task done and burn its dedup key forever — a silent drop. So refuse to pop a
# task at all when the gh token resolves to the wrong account: log loudly and
# leave the queue untouched so the task is retried once the token is fixed.
EXPECTED_GH_USER=$(jq -r '.agent_gh_login // "ClaudeCodeRoiAgent"' "$REPO_ROOT/.jira-process.json" 2>/dev/null)
ACTUAL_GH_USER=$(GH_TOKEN="$GH_TOKEN" gh api user --jq .login 2>/dev/null || echo "unknown")
if [ "$ACTUAL_GH_USER" != "$EXPECTED_GH_USER" ]; then
    log "ABORT — gh token resolves to '$ACTUAL_GH_USER', expected '$EXPECTED_GH_USER'. Not popping any task (queue left intact). Fix ~/.config/claude-agent-gh-token."
    exit 0
fi

# Host-wide memory gate, before popping. 30.12: for-all-projects.sh starts every
# project in the same second; PAN-347 (DDEV: redis 540 MB + mysqld + web) and
# TRIP-311 (`next dev` 1.3 GB + Playwright Chrome) began together on the 7 GB
# box, swap filled, and the dispatcher stalled 12:28-13:47 (OOM kill 13:03).
# The headroom check below looks at one run alone and both passed it. So a run
# needs a slot: slot 1 is always available; slot 2 only when memory + swap
# headroom is above DEV_AI_PARALLEL_HEADROOM_MB. No slot -> leave the task
# queued and retry next tick. fd 8 is closed for claude so a leftover child
# cannot hold the slot.
SLOT_DIR="$HOME/.cache/dev-ai"
mkdir -p "$SLOT_DIR"
GATE_HEADROOM_MB=$(awk '/^MemAvailable:|^SwapFree:/ {s+=$2} END {print int(s/1024)}' /proc/meminfo)
exec 8>"$SLOT_DIR/task-slot-1.lock"
if ! flock -n 8; then
    if [ "${GATE_HEADROOM_MB:-0}" -ge "${DEV_AI_PARALLEL_HEADROOM_MB:-6000}" ]; then
        exec 8>"$SLOT_DIR/task-slot-2.lock"
        flock -n 8 || { log "waiting — both task slots busy on this host; task left queued"; exit 0; }
    else
        log "waiting — another project's run is active and headroom is ${GATE_HEADROOM_MB} MB (< ${DEV_AI_PARALLEL_HEADROOM_MB:-6000}); task left queued"
        exit 0
    fi
fi

# Pop the next task and export its fields as env vars for Claude
TASK=$("$QUEUE_SH" pop "$REPO_ROOT")
export TASK_JSON="$TASK"

export TASK_ID=$(echo "$TASK"          | jq -r '.id          // ""')
export TASK_TYPE=$(echo "$TASK"        | jq -r '.type        // ""')
export TASK_KEY=$(echo "$TASK"         | jq -r '.key         // ""')
export TASK_SUMMARY=$(echo "$TASK"     | jq -r '.summary     // ""')
export TASK_COMMENT_ID=$(echo "$TASK"  | jq -r '.comment_id  // ""')
export TASK_COMMENT_BODY=$(echo "$TASK"| jq -r '.body        // ""')
export TASK_COMMENT_AUTHOR=$(echo "$TASK" | jq -r '.author   // ""')
export TASK_PR_NUMBER=$(echo "$TASK"   | jq -r '.pr_number   // ""')
export TASK_PR_TITLE=$(echo "$TASK"    | jq -r '.pr_title    // ""')
export TASK_BRANCH=$(echo "$TASK"      | jq -r '.branch      // ""')
export TASK_REVIEW_STATE=$(echo "$TASK"| jq -r '.state       // ""')
export TASK_CONTEXT_DIRECTORY="$HOME/dev-context/$TASK_KEY"
export TASK_CONTEXT_FILE="$TASK_CONTEXT_DIRECTORY/context.txt"


# A human reply on a ticket is the new activity that ends a block. Drop the
# `blocked` label here rather than trusting the agent to (SNP-83, 7.12: the agent
# resumed on Roi's answer, opened the PR, and left the label — the watchdog then
# reported a ticket that was being worked on). If the reply does not unblock it,
# the agent labels it again per PROCESS-TASK.
if [ "$TASK_TYPE" = "jira_comment" ] && [ -n "$TASK_KEY" ]; then
    bash "$DEV_AI_ROOT/scripts/jira.sh" label "$TASK_KEY" remove blocked >/dev/null 2>&1 || true
fi

mkdir -p "$TASK_CONTEXT_DIRECTORY"

GH_USER=$(GH_TOKEN="$GH_TOKEN" gh api user --jq .login 2>/dev/null || echo "unknown")
log "starting claude — task: $TASK_TYPE ${TASK_KEY}${TASK_PR_NUMBER} — gh user: $GH_USER ($CLAUDE)"

# Make room before the run. 24.11: an ssnnaapp run (`next dev` 1.5 GB + Playwright
# Chrome) on a 7 GB box with 4 GB swap already full of idle DDEV databases
# (knesset-events mysqld alone held 1.2 GB) ended in OOM kills of cron and
# 10-minute dispatcher stalls. When memory + swap headroom is short, stop the
# DDEV projects this run does not belong to; `ddev start` brings one back.
# 18.12: 3000 never fired — a run began at ~3000 MB (swap full, 3 GB available)
# and next build + two Chromes froze the box 09:20-09:30. Raised to 4000.
HEADROOM_MB=$(awk '/^MemAvailable:|^SwapFree:/ {s+=$2} END {print int(s/1024)}' /proc/meminfo)
if [ "${HEADROOM_MB:-9999}" -lt "${DEV_AI_MIN_HEADROOM_MB:-4000}" ] && command -v ddev >/dev/null; then
    ddev list -j 2>/dev/null | python3 -c '
import json, sys
for p in json.load(sys.stdin).get("raw") or []:
    if p.get("status") == "running":
        print(p["name"] + "\t" + p["approot"])' 2>/dev/null |
    while IFS=$'\t' read -r DDEV_NAME DDEV_ROOT; do
        case "$DDEV_ROOT/" in "$REPO_ROOT"/*) continue ;; esac
        timeout 120 ddev stop "$DDEV_NAME" >/dev/null 2>&1 \
            && log "low memory (${HEADROOM_MB} MB headroom): stopped idle DDEV project $DDEV_NAME"
    done
fi

CLAUDE_OUTFILE=$(mktemp /tmp/claude-output-XXXXXX)
IDLE_TIMEOUT=900  # 15 minutes
WATCH_DIR="$HOME/dev-context"
MARK=$(mktemp /tmp/claude-mark-XXXXXX)
IDLE=0

# --strict-mcp-config: load ONLY the playwright MCP below, NOT the user-level
# atlassian MCP. That MCP authenticates via Roi's claude.ai OAuth (account
# "Roi Kedem"), so if the agent used it to comment, the comment posted under
# Roi's name. Forcing strict config makes it unavailable — the agent must use
# jira.sh (its own token, "Claude Code Roi's Agent") for all Jira writes.
RUN_ID="$$-$(date +%s)"
# Cap the Node heap of everything the run starts. 10.12: with no NODE_OPTIONS,
# `next dev` gives its server half the box's RAM (--max-old-space-size=3584 on
# 7 GB); SNP-94's dev server reached 2.8 GB, swap filled and cron stalled
# 16:54-17:27. With a cap set, next dev restarts its server near the limit.
export NODE_OPTIONS="${NODE_OPTIONS:+$NODE_OPTIONS }--max-old-space-size=${DEV_AI_NODE_HEAP_MB:-1536}"
DEV_AI_RUN_ID="$RUN_ID" "$CLAUDE" --model sonnet --dangerously-skip-permissions --output-format json \
    --strict-mcp-config \
    --mcp-config "$DEV_AI_ROOT/config/playwright-mcp.json" \
    -p "Follow the Entry Point section in $DEV_AI_ROOT/PROCESS-TASK.md." \
    > "$CLAUDE_OUTFILE" 2>&1 8>&- &
CLAUDE_PID=$!

while kill -0 "$CLAUDE_PID" 2>/dev/null; do
    sleep 60
    if find "$WATCH_DIR" -newer "$MARK" -type f 2>/dev/null | grep -q .; then
        touch "$MARK"
        IDLE=0
    else
        IDLE=$((IDLE + 60))
        if [ "$IDLE" -ge "$IDLE_TIMEOUT" ]; then
            log "timeout — no dev-context write for $((IDLE_TIMEOUT / 60)) min; killing claude (pid $CLAUDE_PID)"
            kill "$CLAUDE_PID"
            break
        fi
    fi
done

wait "$CLAUDE_PID"
EXIT=$?

# Anything the run left behind dies with it. 6.11: FC-29's `next dev` (2.2 GB)
# outlived its run and, with Playwright Chrome, drove the box into OOM kills and
# a 16-min cron stall. Docker containers don't carry the marker and are kept.
for p in /proc/[0-9]*; do
    if grep -qzx "DEV_AI_RUN_ID=$RUN_ID" "$p/environ" 2>/dev/null; then
        kill "${p#/proc/}" 2>/dev/null && log "killed leftover process ${p#/proc/} from this run"
    fi
done

rm -f "$MARK"
CLAUDE_OUTPUT=$(cat "$CLAUDE_OUTFILE")
rm -f "$CLAUDE_OUTFILE"

# Log all output lines with timestamps
while IFS= read -r line; do
    echo "[$(ts)] $line" >> "$LOG"
done <<< "$CLAUDE_OUTPUT"

# Extract token usage, log to file and Neon cost_log
USAGE_JSON=$(echo "$CLAUDE_OUTPUT" | python3 -c "
import sys, json
for line in sys.stdin:
    line = line.strip()
    if not line: continue
    try:
        obj = json.loads(line)
        if obj.get('type') == 'result':
            u = obj.get('usage', {})
            print(json.dumps({
                'in':  u.get('input_tokens', 0),
                'cr':  u.get('cache_read_input_tokens', 0),
                'cw':  u.get('cache_write_input_tokens', 0),
                'out': u.get('output_tokens', 0),
                'cost': obj.get('total_cost_usd', 0)
            }))
            break
    except: pass
" 2>/dev/null)

if [ -n "$USAGE_JSON" ]; then
    _IN=$(echo "$USAGE_JSON"   | jq -r '.in')
    _CR=$(echo "$USAGE_JSON"   | jq -r '.cr')
    _CW=$(echo "$USAGE_JSON"   | jq -r '.cw')
    _OUT=$(echo "$USAGE_JSON"  | jq -r '.out')
    _COST=$(echo "$USAGE_JSON" | jq -r '.cost')
    log "usage: tokens in=$_IN cache_read=$_CR out=$_OUT cost=\$$_COST"

    CONN_PARAMS="$HOME/.config/dev-ai-neon-connection-params"
    if [ -f "$CONN_PARAMS" ]; then
        set -a && source "$CONN_PARAMS" && set +a
        _DIR=$(printf '%s' "$REPO_ROOT"  | sed "s/'/''/g")
        _KEY=$(printf '%s' "$TASK_KEY"   | sed "s/'/''/g")
        _TYP=$(printf '%s' "$TASK_TYPE"  | sed "s/'/''/g")
        psql -q -c "INSERT INTO cost_log
            (agent_type, project_dir, task_key, task_type, model,
             input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, cost_usd)
          VALUES
            ('local','$_DIR','$_KEY','$_TYP','claude-sonnet-4-6',
             $_IN, $_OUT, $_CR, $_CW, $_COST);" 2>/dev/null || true
    fi
fi
log "claude finished (exit $EXIT)"

# --- Detect a usage-limit failure ------------------------------------------
# Only inspected when the run actually FAILED — the model's own prose often
# mentions rate limits (e.g. discussing a Wanderlog import), and matching that
# on a successful run would pause the pipeline for no reason.
LIMIT_UNTIL=""
if [ $EXIT -ne 0 ] || echo "$CLAUDE_OUTPUT" | grep -q '"is_error":[[:space:]]*true'; then
    LIMIT_UNTIL=$(echo "$CLAUDE_OUTPUT" | python3 -c '
import sys, re, time
text = sys.stdin.read()
if not re.search(r"usage limit|rate limit|limit reached|too many requests|\b429\b|quota exceeded", text, re.I):
    raise SystemExit(0)
m = re.search(r"reset[^0-9]{0,25}(\d{10})", text)          # explicit epoch reset, if given
print(int(m.group(1)) + 60 if m else int(time.time()) + 1200)   # else re-probe in 20 min
' 2>/dev/null)
fi

if [ -n "$LIMIT_UNTIL" ]; then
    # Never mark the task done — it did not run. Requeue and pause the project.
    [ -n "$TASK_ID" ] && "$QUEUE_SH" requeue "$REPO_ROOT" "$TASK_ID"
    echo "$LIMIT_UNTIL" > "$LIMIT_FILE"
    log "usage limit hit — task requeued, paused until $(date -d "@$LIMIT_UNTIL" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$LIMIT_UNTIL")"
    exit 0
fi

if [ $EXIT -eq 0 ]; then
    [ -n "$TASK_ID" ] && "$QUEUE_SH" done "$REPO_ROOT" "$TASK_ID"
else
    [ -n "$TASK_ID" ] && "$QUEUE_SH" requeue "$REPO_ROOT" "$TASK_ID"
fi
