#!/usr/bin/env bash
# Deterministic Jira REST helper for the autonomous pipeline.
#
# The Atlassian MCP requires an interactive OAuth flow and is unusable in the
# headless cron worker (it silently blocks tasks — see TRIP-1, 2026-07-17).
# This wrapper uses the same static API token the poller already relies on, so
# every session reads/writes Jira the same way instead of improvising curl.
#
# Usage:
#   jira.sh get        <KEY>                 — print issue summary/status/description/comments; downloads attachments and prints their local paths
#   jira.sh raw        <KEY>                 — dump the raw issue JSON (fields=*all)
#   jira.sh transition <KEY> <STATUS_NAME>   — move issue to the named status (e.g. "In Progress", "Review", "Done")
#   jira.sh comment    <KEY> <TEXT>          — add a comment (wiki/markdown markup rendered as ADF; "@Roi" becomes a real mention)
#   jira.sh attach     <KEY> <FILE>          — upload a file attachment
#   jira.sh link       <KEY> <URL> [TITLE]   — add a remote link (PR → Development panel)
#   jira.sh links      <KEY>                 — list remote link URLs
#   jira.sh jql        "<JQL>"               — search, print key + status + summary per line
#   jira.sh label      <KEY> add|remove <L>  — add or remove one label (e.g. "blocked")
#
# Auth: reads ~/.config/atlassian-api-token (same as poll-jira.sh).

set -euo pipefail

CMD="${1:?Usage: jira.sh <get|raw|transition|comment|attach|assign|label|jql> ...}"

TOKEN_FILE="$HOME/.config/atlassian-api-token"
[ -f "$TOKEN_FILE" ] || { echo "jira.sh: missing $TOKEN_FILE" >&2; exit 1; }
TOKEN=$(tr -d '\r\n' < "$TOKEN_FILE")
EMAIL="roikedem+claudecode@gmail.com"
BASE="https://intotodev.atlassian.net/rest/api/3"
AUTH=(-u "$EMAIL:$TOKEN")

api() {  # method path [curl-args...]
    local method="$1" path="$2"; shift 2
    curl -sf "${AUTH[@]}" -X "$method" -H "Accept: application/json" "$BASE$path" "$@"
}

case "$CMD" in
  get)
    KEY="${2:?Usage: jira.sh get <KEY>}"
    # Attachments are downloaded and listed: a ticket whose whole content is a
    # screenshot was invisible to the agent, which then blocked asking for one
    # (PAN-340, 17.12.2026).
    ATT_DIR="${JIRA_ATTACH_DIR:-${TASK_CONTEXT_DIRECTORY:-/tmp/jira-attachments}/$KEY-attachments}"
    api GET "/issue/$KEY?fields=summary,status,description,comment,assignee,attachment" \
      | ATT_DIR="$ATT_DIR" JIRA_AUTH="$EMAIL:$TOKEN" python3 -c '
import json,sys
def text(node):
    # flatten an ADF node tree to plain text
    if node is None: return ""
    if isinstance(node,str): return node
    out=[]
    if isinstance(node,dict):
        if node.get("type")=="text": out.append(node.get("text",""))
        if node.get("type")=="media":
            out.append("\n[attached image: %s — see Attachments below]\n" % (node.get("attrs",{}).get("alt") or "unnamed"))
        if node.get("type") in ("hardBreak","paragraph"): out.append("\n")
        for c in node.get("content",[]) or []: out.append(text(c))
    elif isinstance(node,list):
        for c in node: out.append(text(c))
    return "".join(out)
d=json.load(sys.stdin); f=d["fields"]
print("Key:",d["key"])
print("Summary:",f.get("summary"))
print("Status:",(f.get("status") or {}).get("name"))
a=f.get("assignee"); print("Assignee:", a["displayName"] if a else "UNASSIGNED")
print("\n--- Description ---")
print(text(f.get("description")).strip() or "(empty)")
c=f.get("comment",{}) or {}
print("\n--- Comments (%d) ---"%c.get("total",0))
for cm in c.get("comments",[]):
    print("["+cm["author"]["displayName"]+" @ "+cm["created"]+" id="+cm["id"]+"]")
    print(text(cm.get("body")).strip()); print()
import os,subprocess
atts=f.get("attachment") or []
print("--- Attachments (%d) ---"%len(atts))
if atts:
    d=os.environ["ATT_DIR"]; os.makedirs(d,exist_ok=True)
    for a in atts:
        dest=os.path.join(d,a["id"]+"-"+os.path.basename(a["filename"]))
        if not os.path.exists(dest):
            r=subprocess.run(["curl","-sfL","-u",os.environ["JIRA_AUTH"],"-o",dest,a["content"]])
            if r.returncode!=0: dest="DOWNLOAD FAILED: "+a["content"]
        print("["+a["author"]["displayName"]+" @ "+a["created"]+"] "+a["filename"]+" -> "+dest)
    print("Open every image above with the Read tool before acting — the screenshot is part of the ticket.")
'
    ;;

  raw)
    KEY="${2:?Usage: jira.sh raw <KEY>}"
    api GET "/issue/$KEY?fields=*all"
    ;;

  transition)
    KEY="${2:?Usage: jira.sh transition <KEY> <STATUS_NAME>}"
    TARGET="${3:?Usage: jira.sh transition <KEY> <STATUS_NAME>}"
    TID=$(api GET "/issue/$KEY/transitions" \
      | TARGET="$TARGET" python3 -c 'import json,sys,os
t=os.environ["TARGET"].strip().lower()
d=json.load(sys.stdin)
for tr in d.get("transitions",[]):
    if tr["to"]["name"].strip().lower()==t or tr["name"].strip().lower()==t:
        print(tr["id"]); break
')
    [ -n "$TID" ] || { echo "jira.sh: no transition to '$TARGET' available for $KEY" >&2; exit 2; }
    api POST "/issue/$KEY/transitions" -H "Content-Type: application/json" \
      -d "{\"transition\":{\"id\":\"$TID\"}}"
    echo "jira.sh: $KEY -> $TARGET (transition $TID)"
    ;;

  comment)
    KEY="${2:?Usage: jira.sh comment <KEY> <TEXT>}"
    TEXT="${3:?Usage: jira.sh comment <KEY> <TEXT>}"
    BODY=$(printf '%s' "$TEXT" | python3 "$(dirname "$0")/jira_adf.py")
    api POST "/issue/$KEY/comment" -H "Content-Type: application/json" -d "$BODY" >/dev/null
    echo "jira.sh: commented on $KEY"
    ;;

  link)
    KEY="${2:?Usage: jira.sh link <KEY> <URL> <TITLE>}"
    URL="${3:?Usage: jira.sh link <KEY> <URL> <TITLE>}"
    TITLE="${4:-$URL}"
    BODY=$(URL="$URL" TITLE="$TITLE" python3 -c '
import json,os
print(json.dumps({"object":{"url":os.environ["URL"],"title":os.environ["TITLE"],
  "icon":{"url16x16":"https://github.com/favicon.ico","title":"GitHub"}}}))')
    api POST "/issue/$KEY/remotelink" -H "Content-Type: application/json" -d "$BODY" >/dev/null
    echo "jira.sh: linked $URL to $KEY"
    ;;

  links)
    KEY="${2:?Usage: jira.sh links <KEY>}"
    api GET "/issue/$KEY/remotelink" \
      | python3 -c 'import json,sys
for l in json.load(sys.stdin): print(l.get("object",{}).get("url"))'
    ;;

  attach)
    KEY="${2:?Usage: jira.sh attach <KEY> <FILE>}"
    FILE="${3:?Usage: jira.sh attach <KEY> <FILE>}"
    [ -f "$FILE" ] || { echo "jira.sh: no such file $FILE" >&2; exit 1; }
    # Shrink images before upload. 20.12.2026: the Jira free plan's 500 MB
    # attachment limit was full (689 MB, mostly full-size agent proof PNGs)
    # and nobody could upload. Same filename and format, so `!after.png!`
    # references in comments still work: max 1400 px wide, PNG cut to 256
    # colours, JPEG at quality 80. On any failure the original is sent.
    case "${FILE,,}" in
      *.png|*.jpg|*.jpeg)
        SMALL="$(mktemp -d)/$(basename "$FILE")"
        if python3 - "$FILE" "$SMALL" <<'PY' 2>/dev/null; then FILE="$SMALL"; fi
import sys
from PIL import Image
src, dst = sys.argv[1], sys.argv[2]
im = Image.open(src)
if im.width > 1400:
    im = im.resize((1400, round(im.height * 1400 / im.width)), Image.LANCZOS)
if dst.lower().endswith(".png"):
    im.convert("RGB").quantize(colors=256).save(dst, optimize=True)
else:
    im.convert("RGB").save(dst, quality=80, optimize=True)
PY
        ;;
    esac
    curl -sf "${AUTH[@]}" -X POST -H "X-Atlassian-Token: no-check" \
      -F "file=@$FILE" "$BASE/issue/$KEY/attachments" >/dev/null
    echo "jira.sh: attached $(basename "$FILE") to $KEY"
    ;;

  assign)
    # Hand a ticket to a person: `roi`, or the author of a comment (comment id).
    KEY="${2:?Usage: jira.sh assign <KEY> roi|<COMMENT_ID>}"; WHO="${3:?roi|<COMMENT_ID>}"
    if [ "$WHO" = "roi" ]; then
      ACC="557058:9d9d1c56-8b3e-473c-953f-546715de7f0f"
    else
      ACC=$(api GET "/issue/$KEY/comment/$WHO" | python3 -c 'import json,sys; print(json.load(sys.stdin)["author"]["accountId"])')
    fi
    [ -n "$ACC" ] || { echo "jira.sh: could not resolve assignee '$WHO'" >&2; exit 1; }
    api PUT "/issue/$KEY/assignee" -H "Content-Type: application/json" \
      -d "{\"accountId\":\"$ACC\"}" >/dev/null
    echo "jira.sh: $KEY assigned to $WHO"
    ;;

  label)
    KEY="${2:?Usage: jira.sh label <KEY> add|remove <LABEL>}"; OP="${3:?add|remove}"; L="${4:?label}"
    case "$OP" in add|remove) ;; *) echo "jira.sh: label op must be add or remove" >&2; exit 1 ;; esac
    api PUT "/issue/$KEY" -H "Content-Type: application/json" \
      -d "{\"update\":{\"labels\":[{\"$OP\":\"$L\"}]}}" >/dev/null
    echo "jira.sh: label $OP $L on $KEY"
    ;;
  jql)
    JQL="${2:?Usage: jira.sh jql \"<JQL>\"}"
    ENC=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))' "$JQL")
    # /search/jql caps a page at 100 and returns nextPageToken when there is
    # more. Without following it, a project with >100 matches silently loses
    # the tail — that dropped 18 finished TRIP tickets out of the Roi queue
    # (2026-08-06), because queue-sync sorts oldest-first and never saw them.
    TOKEN_PARAM=""
    while :; do
      PAGE=$(api GET "/search/jql?jql=$ENC&maxResults=100&fields=summary,status$TOKEN_PARAM")
      printf '%s' "$PAGE" | python3 -c 'import json,sys
for i in json.load(sys.stdin).get("issues",[]):
    f=i["fields"]; print(i["key"], "|", f["status"]["name"], "|", f.get("summary"))'
      NEXT=$(printf '%s' "$PAGE" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("nextPageToken") or "")')
      [ -n "$NEXT" ] || break
      TOKEN_PARAM="&nextPageToken=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))' "$NEXT")"
    done
    ;;

  *)
    echo "jira.sh: unknown command '$CMD'" >&2; exit 1;;
esac
