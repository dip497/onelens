#!/usr/bin/env bash
# Rebuild one OneLens graph ON THIS SERVER from a clean checkout of a branch,
# and swap it in only if it is verifiably good.
#
#   rebuild-graph.sh <component> [--ref origin/<branch>] [--no-fetch] [--force] [--dry-run]
#   components: the first word of each line of components.conf (see components.example.conf)
#
# Why each step exists (each one is a way this has gone wrong before):
# - Clean detached worktree: shared repos sit on feature branches with local
#   state; a graph built from them encodes someone's branch.
# - An `intellij-web` part gets a generated .idea (src/ as source root): a
#   folder opened without one gives IntelliJ no content root → a "successful",
#   EMPTY export (two 6 KB exports before the real 42 MB one).
# - Per-run export folder: "the newest JSON in ~/onelens-exports" can be
#   another project's stale export.
# - Import into a candidate folder, verify, then rename into place: a bad build
#   never touches the live graph agents are reading.
# - Refuse while a redislite has the live graph open: it saves its in-memory
#   copy on exit, over the file we just put there.
# - .onelens-build.json and .onelens-last-run.json beside the graph: what it
#   was built from and how the last attempt ended (Agentic OS shows both).
#
# A component is built from one or more PARTS, each `<extractor>:<folder>`:
# intellij (Java/Kotlin), intellij-web (Vue/JS/TS), go (go/types), python
# (Jedi), csharp (Roslyn), dart (package:analyzer). Several parts (an agent in
# Go + Python + C#) give one export each, merged into ONE graph; a part that
# exports nothing fails the build rather than leaving a language out.
#
# Settings: ~/onelens-tools/settings.env (written by install.sh) is read first.
# Single IntelliJ licence + one sandbox → one rebuild at a time (flock).
set -euo pipefail

usage() { sed -n '5,7p' "$0" | sed 's/^# \{0,3\}//'; exit 2; }
[[ $# -ge 1 ]] || usage
SIDE=$1; shift
REF= FETCH=1 FORCE=0 DRY=0
while [[ $# -gt 0 ]]; do
  case $1 in
    --ref) REF=${2:?--ref needs a value}; shift 2 ;;
    --no-fetch) FETCH=0; shift ;;
    --force) FORCE=1; shift ;;
    --dry-run) DRY=1; shift ;;
    *) usage ;;
  esac
done

# ---- configuration ----------------------------------------------------------
TOOLS=$(dirname "$(readlink -f "$0")")
SETTINGS=${ONELENS_SETTINGS:-$TOOLS/settings.env}
# shellcheck disable=SC1090
[[ -r $SETTINGS ]] && source "$SETTINGS"
PLUGIN_DIR=${ONELENS_PLUGIN_DIR:-$HOME/onelens-plugin}
ONELENS=${ONELENS_BIN:-$HOME/.onelens/venv/bin/onelens}
GRAPHS=${ONELENS_GRAPHS_DIR:-$HOME/.onelens/graphs}
BUILD_ROOT=${ONELENS_BUILD_ROOT:-$HOME/onelens-build}
PAT_FILE=${ONELENS_GIT_PAT_FILE:-$HOME/.config/onelens-rebuild/git-pat}
export JAVA_HOME=${JAVA_HOME:-/usr/lib/jvm/java-17-openjdk-amd64}
XMX=${ONELENS_XMX:-6g}
KEEP_BACKUPS=${ONELENS_KEEP_BACKUPS:-3}

EXTRACTORS=${ONELENS_EXTRACTORS_DIR:-$HOME/onelens-tools/extractors}
FLUTTER_BIN=${ONELENS_FLUTTER_BIN:-$HOME/.local/flutter/bin}
GO_BIN=${ONELENS_GO_BIN:-$( [[ -x $HOME/.local/go/bin/go ]] && echo "$HOME/.local/go/bin" || echo /usr/local/go/bin )}
CLOUD=${ONELENS_REPOS_DIR:-$HOME/cloud}
COMPONENTS=${ONELENS_COMPONENTS:-$TOOLS/components.conf}
# One line per component in $COMPONENTS: `<key> name=value ...`, e.g.
#   web graph=acme-web url=https://git.example.com/acme/web.git branch=main parts=intellij-web:.
#       min_bytes=5000000 min_live_bytes=1000000 label=Component min_label=1000 edge=IMPORTS
# MIN_BYTES: smallest believable export; MIN_LIVE_BYTES: smallest believable live
# .rdb; at least MIN_LABEL nodes of LABEL and one EDGE, or the build is refused.
[[ -r $COMPONENTS ]] || { echo "no components file at $COMPONENTS (see components.example.conf)" >&2; exit 2; }
LINE=$(awk -v k="$SIDE" '!/^[[:space:]]*(#|$)/ && $1 == k' "$COMPONENTS")
[[ -n $LINE ]] || { echo "no component '$SIDE' in $COMPONENTS; known: $(awk '!/^[[:space:]]*(#|$)/ {printf "%s ", $1}' "$COMPONENTS")" >&2; exit 2; }
GRAPH= REPO_NAME= BRANCH_DEFAULT=master PARTS="intellij:." T_EXPORT=${ONELENS_JAVA_TIMEOUT:-1800}
MIN_BYTES=100000 MIN_LIVE_BYTES=20000 LABEL=Method MIN_LABEL=1 EDGE=CALLS
read -r _ SETTINGS_OF_SIDE <<< "$LINE"
for kv in $SETTINGS_OF_SIDE; do
  k=${kv%%=*} v=${kv#*=}
  [[ $kv == *=* && $v =~ ^[A-Za-z0-9._/:,@+-]+$ ]] || { echo "bad setting '$kv' for $SIDE in $COMPONENTS" >&2; exit 2; }
  case $k in
    graph) GRAPH=$v ;; repo) REPO_NAME=$v ;; url) ;; branch) BRANCH_DEFAULT=$v ;; parts) PARTS=${v//,/ } ;;
    min_bytes) MIN_BYTES=$v ;; min_live_bytes) MIN_LIVE_BYTES=$v ;; label) LABEL=$v ;; min_label) MIN_LABEL=$v ;;
    edge) EDGE=$v ;; timeout) T_EXPORT=$v ;;
    *) echo "unknown setting '$k' for $SIDE in $COMPONENTS" >&2; exit 2 ;;
  esac
done
[[ $GRAPH =~ ^[A-Za-z0-9._-]+$ && $GRAPH != .* ]] || { echo "component $SIDE needs graph=<name>" >&2; exit 2; }
[[ $LABEL =~ ^[A-Za-z_]+$ && $EDGE =~ ^[A-Za-z_]+$ ]] || { echo "label/edge must be plain names" >&2; exit 2; }
for n in "$MIN_BYTES" "$MIN_LIVE_BYTES" "$MIN_LABEL" "$T_EXPORT"; do
  [[ $n =~ ^[0-9]+$ ]] || { echo "min_bytes/min_live_bytes/min_label/timeout must be numbers for $SIDE" >&2; exit 2; }
done
REPO=$CLOUD/${REPO_NAME:-$GRAPH}
REF=${REF:-origin/$BRANCH_DEFAULT}
[[ $REF =~ ^[A-Za-z0-9._/-]+$ && $REF != -* ]] || { echo "bad --ref: $REF" >&2; exit 2; }
for part in $PARTS; do
  [[ $part =~ ^(intellij|intellij-web|go|python|csharp|dart):[A-Za-z0-9._/-]+$ && $part != *..* ]] || { echo "bad part: $part" >&2; exit 2; }
done

TS=$(date -u +%Y%m%dT%H%M%SZ)
RUN=$BUILD_ROOT/runs/$GRAPH-$TS
WT=$BUILD_ROOT/src/$GRAPH
mkdir -p "$GRAPHS"
GRAPHS=$(realpath "$GRAPHS")   # canonical: the holder check compares /proc cwd paths
LIVE_DIR=$GRAPHS/$GRAPH
LIVE=$LIVE_DIR/$GRAPH.rdb
mkdir -p "$BUILD_ROOT/runs" "$BUILD_ROOT/src" "$BUILD_ROOT/backups"
log() { printf '%s [%s] %s\n' "$(date -u +%H:%M:%S)" "$GRAPH" "$*"; }
# How this attempt ended, beside the graph (.onelens-last-run.json). The
# message may be shown to other people (Agentic OS shows it), so $HOME is
# shortened to ~ (full paths stay in the run log). Not written by a dry run.
FETCHED=0   # 1 = the branch was just checked against the remote
RECORDED=0
record_run() {  # $1 = true|false, $2 = message
  RECORDED=1
  [[ ${DRY:-0} == 1 ]] && return 0
  mkdir -p "$LIVE_DIR"
  python3 -c 'import json, os, sys
out, at, ok, fetched, msg, home = sys.argv[1:]
if home: msg = msg.replace(home, "~")
tmp = out + ".tmp"
with open(tmp, "w") as f: json.dump({"at": at, "ok": ok == "true", "fetched": fetched == "1", "message": msg[:300]}, f)
os.replace(tmp, out)' "$LIVE_DIR/.onelens-last-run.json" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$FETCHED" "$2" "${HOME:-}" || true
}
die() { log "FAILED: $*"; record_run false "$*"; exit 1; }
# Anything else that stops the script (a failed command under set -e, a signal)
# still leaves a failure record, so an old "ok" can't stand in for a broken run.
trap '[[ $RECORDED == 1 ]] || record_run false "stopped at line $LINENO (see ~/onelens-build/runs)"' ERR
trap 'record_run false "stopped by a signal"; exit 143' TERM INT

exec 9>"$BUILD_ROOT/.lock"
# Another rebuild holding the lock is not a failure of this graph: no record.
flock -n 9 || { log "FAILED: another rebuild is running (single IntelliJ licence/sandbox)"; exit 1; }

for f in "$ONELENS"; do [[ -x $f ]] || die "missing $f"; done
for part in $PARTS; do
  case ${part%%:*} in
    intellij|intellij-web) need=("$PLUGIN_DIR/gradlew" "$JAVA_HOME/bin/java") ;;
    go)       need=("$EXTRACTORS/go-extractor" "$GO_BIN/go") ;;
    python)   need=("$EXTRACTORS/pyenv/bin/python") ;;
    csharp)   need=("${DOTNET_ROOT:-$HOME/.dotnet}/dotnet") ;;
    dart)     need=("$EXTRACTORS/dart/dart-extractor" "$FLUTTER_BIN/flutter") ;;
  esac
  for f in "${need[@]}"; do [[ -x $f ]] || die "missing $f (needed for ${part%%:*})"; done
done
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || die "$REPO is not a git repo"

# ---- 1. fetch ---------------------------------------------------------------
if [[ $FETCH == 1 ]]; then
  [[ $REF == origin/* ]] || die "--ref must be origin/<branch> when fetching (or pass --no-fetch)"
  BRANCH=${REF#origin/}
  if [[ -r $PAT_FILE ]]; then
    # Token via GIT_CONFIG_* env, never argv (argv is world-readable in ps).
    AUTH=$(printf ':%s' "$(tr -d '\r\n' < "$PAT_FILE")" | base64 -w0)
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader GIT_CONFIG_VALUE_0="Authorization: Basic $AUTH" \
      GIT_TERMINAL_PROMPT=0 timeout 600 git -C "$REPO" fetch --quiet origin "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH" \
      || die "git fetch failed (check the read-only PAT in $PAT_FILE)"
    unset AUTH; FETCHED=1
  else
    # No token of our own. The clone may still fetch through the host's own
    # credentials; if not, something else (Agentic OS does, when a task starts)
    # may have fetched it, so build what was last fetched (its date is logged
    # and recorded as commitDate). Not a check of the remote, so it does not
    # refresh checkedAt.
    # Short timeout: without credentials some hosts hang instead of refusing.
    if FETCH_ERR=$(GIT_TERMINAL_PROMPT=0 timeout "${ONELENS_FETCH_TIMEOUT_NO_PAT:-90}" git -C "$REPO" fetch --quiet origin "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH" 2>&1); then
      FETCHED=1
    else
      log "no PAT at $PAT_FILE and git fetch failed ($(printf '%s' "$FETCH_ERR" | grep -m1 -v '^\s*$' | sed -E 's#(https?://)[^/@]+@#\1***@#g' | cut -c1-200)): building $REF as last fetched"
    fi
  fi
fi
SHA=$(git -C "$REPO" rev-parse --verify --quiet "$REF^{commit}") || die "no such ref $REF in $REPO"
COMMIT_DATE=$(git -C "$REPO" log -1 --format=%cI "$SHA")
log "ref $REF = ${SHA:0:12} ($COMMIT_DATE)"

# First JSON object in a CLI's output (it may print warnings around it).
json_of() { python3 -c 'import json,sys
s=sys.stdin.read(); i=s.find("{")
print(json.dumps(json.JSONDecoder().raw_decode(s[i:])[0]) if i>=0 else "{}")'; }
status_of() { "$ONELENS" call-tool onelens_status --graph "$GRAPH" --db-path "$1" 2>/dev/null | json_of; }
# The first number in the first result row, or "ERR" when the output isn't
# the shape we expect (so it fails loudly, not as a misleading 0).
count_of() { "$ONELENS" call-tool onelens_query --graph "$GRAPH" --db-path "$1" --cypher "$2" 2>/dev/null | json_of |
  python3 -c 'import json,sys
try:
    r=json.load(sys.stdin)["result"][0]; v=list(r.values()) if isinstance(r,dict) else list(r); print(int(v[0]))
except Exception: print("ERR")'; }
field_of() { python3 -c 'import json,sys
try:
    d=json.loads(sys.argv[1]); v=d
    for k in sys.argv[2].split("."): v=v[k]
    print(int(v))
except Exception: print("ERR")' "$1" "$2"; }
isnum() { [[ $1 =~ ^[0-9]+$ ]]; }

# Same sha as the live graph AND the live graph file still holds real data: a
# redislite can save an empty copy over it after a build, and then the metadata
# lies. Judged by file size, not by opening the graph (that would start a second
# redislite on a file an agent's OneLens server may have open).
live_has_data() {
  [[ -s $LIVE ]] && (( $(stat -c %s "$LIVE") >= MIN_LIVE_BYTES ))
}
# Copy the live graph to a team OneLens MCP server when one is configured
# (ONELENS_TEAM_HOST) and its copy is from another commit. Never fails the
# build: the graph here is already fine.
push_to_team() {
  [[ -n ${ONELENS_TEAM_HOST:-} && ${ONELENS_TEAM_PUSH:-1} == 1 && $DRY == 0 ]] || return 0
  ONELENS_GRAPHS=$GRAPHS timeout 2400 python3 "$TOOLS/push-to-team.py" "$GRAPH" $( (( FORCE )) && echo --force) \
    || log "team push failed; see $LIVE_DIR/.onelens-team-push.json (the graph here is fine)"
}
SAME_SHA=0
if [[ $FORCE == 0 && -r $LIVE_DIR/.onelens-build.json ]] &&
   python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("sha")==sys.argv[2] else 1)' "$LIVE_DIR/.onelens-build.json" "$SHA"; then
  if live_has_data; then SAME_SHA=1
  else log "metadata says ${SHA:0:12} but the live graph file is missing or under $MIN_LIVE_BYTES bytes; rebuilding"; fi
fi
if [[ $SAME_SHA == 1 ]]; then
  # Record that it was checked: Agentic OS judges freshness by the later
  # of builtAt and checkedAt, so a branch with no new commits doesn't look old.
  # Only when the remote was actually checked this run.
  [[ $FETCHED == 1 ]] || log "the branch was not checked against the remote; checkedAt not refreshed"
  [[ $DRY == 1 || $FETCHED == 0 ]] || python3 - "$LIVE_DIR/.onelens-build.json" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" <<'PY' || true
import json, os, sys
out, now = sys.argv[1:]
meta = json.load(open(out)); meta["checkedAt"] = now
tmp = out + ".tmp"
with open(tmp, "w") as f: json.dump(meta, f, indent=1)
os.replace(tmp, out)
PY
  if [[ $FETCHED == 1 ]]; then record_run true "${REF#origin/} unchanged (${SHA:0:12})"
  else record_run true "could not fetch ${REF#origin/}; the graph is of ${SHA:0:12} as last fetched"; fi
  log "live graph is already built from ${SHA:0:12}; nothing to do (--force rebuilds anyway)"
  push_to_team; exit 0
fi
[[ $DRY == 1 ]] && { log "dry run: would build ${SHA:0:12} → $LIVE"; exit 0; }

# ---- 2. clean detached worktree ----------------------------------------------
git -C "$REPO" worktree remove --force "$WT" >/dev/null 2>&1 || rm -rf "$WT"
git -C "$REPO" worktree prune
git -C "$REPO" worktree add --quiet --detach "$WT" "$SHA" || die "worktree add failed"
[[ -z $(git -C "$WT" status --porcelain) ]] || die "fresh worktree is not clean"

# ---- 3. headless export into this run's own folder ----------------------------
write_web_idea() {  # $1 = the folder IntelliJ opens
  mkdir -p "$1/.idea"
  cat > "$1/.idea/modules.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<project version="4">
  <component name="ProjectModuleManager">
    <modules>
      <module fileurl="file://$PROJECT_DIR$/.idea/onelens-frontend.iml" filepath="$PROJECT_DIR$/.idea/onelens-frontend.iml" />
    </modules>
  </component>
</project>
XML
  cat > "$1/.idea/onelens-frontend.iml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<module type="WEB_MODULE" version="4">
  <component name="NewModuleRootManager" inherit-compiler-output="true">
    <exclude-output />
    <content url="file://$MODULE_DIR$/..">
      <sourceFolder url="file://$MODULE_DIR$/../src" isTestSource="false" />
      <excludeFolder url="file://$MODULE_DIR$/../node_modules" />
      <excludeFolder url="file://$MODULE_DIR$/../dist" />
    </content>
    <orderEntry type="inheritedJdk" />
    <orderEntry type="sourceFolder" forTests="false" />
  </component>
</module>
XML
}
mkdir -p "$RUN/export" "$RUN/system" "$RUN/graphs"
# On any exit: drop the bulky parts (IntelliJ index GBs, export JSON, candidate
# graph, worktree); keep the logs for 14 days.
cleanup() {
  rm -rf "$RUN/system" "$RUN/graphs" "$RUN/export"
  git -C "$REPO" worktree remove --force "$WT" >/dev/null 2>&1 || true
}
trap cleanup EXIT
# IntelliJ deletes an account-tied idea.key after each session, and without one
# it quits with "No valid license found" before exporting: put it back each run.
restore_idea_key() {
  local KEY_BAK=${ONELENS_IDEA_KEY_BAK:-$HOME/idea.key.bak}
  [[ -s $KEY_BAK ]] || die "no IntelliJ licence backup at $KEY_BAK"
  for d in "$PLUGIN_DIR"/build/idea-sandbox/*/config; do [[ -d $d ]] && cp "$KEY_BAK" "$d/idea.key"; done
}
T_TOOL=${ONELENS_EXTRACTOR_TIMEOUT:-1800}
PART_JSONS=()
i=0
for part in $PARTS; do
  i=$((i + 1)); KIND=${part%%:*} SUB=${part#*:}
  SRC=$WT/$SUB; [[ $SUB == . ]] && SRC=$WT
  [[ -d $SRC ]] || die "part $part: no folder $SUB at ${SHA:0:12}"
  OUT=$RUN/export/part$i-$KIND; PLOG=$RUN/export-part$i-$KIND.log
  mkdir -p "$OUT"
  log "part $i ($part): exporting (log $PLOG)"
  set +e
  case $KIND in
    intellij|intellij-web)
      [[ $KIND == intellij-web ]] && write_web_idea "$SRC"
      restore_idea_key
      ( cd "$PLUGIN_DIR" && ONELENS_SYSTEM_DIR="$RUN/system" timeout "$T_EXPORT" \
          ./gradlew --no-daemon ${ONELENS_GRADLE_OFFLINE:+--offline} headlessExport \
          -PonelensProject="$SRC" -PonelensOutput="$OUT" -PonelensXmx="$XMX" ) > "$PLOG" 2>&1
      RC=$? ;;
    go)
      PATH=$GO_BIN:$PATH GOTOOLCHAIN=auto timeout "$T_TOOL" \
        "$EXTRACTORS/go-extractor" "$SRC" --name "$GRAPH" --goos linux,windows,darwin > "$OUT/export.json" 2> "$PLOG"
      RC=$? ;;
    python)
      timeout "$T_TOOL" "$EXTRACTORS/pyenv/bin/python" -I "$EXTRACTORS/python_extractor.py" "$SRC" --name "$GRAPH" \
        > "$OUT/export.json" 2> "$PLOG"
      RC=$? ;;
    csharp)
      DOTNET_ROOT=${DOTNET_ROOT:-$HOME/.dotnet} PATH=${DOTNET_ROOT:-$HOME/.dotnet}:$PATH DOTNET_CLI_TELEMETRY_OPTOUT=1 \
        timeout "$T_TOOL" "${DOTNET_ROOT:-$HOME/.dotnet}/dotnet" "$EXTRACTORS/csharp/CsharpExtractor.dll" "$SRC" --name "$GRAPH" \
        > "$OUT/export.json" 2> "$PLOG"
      RC=$? ;;
    dart)
      # The analyzer needs the packages resolved, and json_serializable-style
      # generated files (*.g.dart, not in git) or every fromJson call is unresolved.
      PREP=$RUN/export-part$i-dart-prep.log
      if ( cd "$SRC" && export PATH=$FLUTTER_BIN:$PATH FLUTTER_SUPPRESS_ANALYTICS=true
           if grep -qE '^\s+sdk: flutter' pubspec.yaml; then timeout "$T_TOOL" flutter pub get
           else timeout "$T_TOOL" dart pub get; fi ) > "$PREP" 2>&1; then
        if grep -qE '^\s+build_runner:' "$SRC/pubspec.yaml"; then
          ( cd "$SRC" && PATH=$FLUTTER_BIN:$PATH timeout "$T_TOOL" dart run build_runner build --delete-conflicting-outputs ) >> "$PREP" 2>&1 \
            || log "part $i ($part): build_runner failed, generated code is missing from the graph (see $PREP)"
        fi
        PATH=$FLUTTER_BIN:$PATH timeout "$T_TOOL" "$EXTRACTORS/dart/dart-extractor" "$SRC" --name "$GRAPH" \
          > "$OUT/export.json" 2> "$PLOG"
        RC=$?
      else
        log "part $i ($part): pub get failed (see $PREP)"; RC=1
      fi ;;
  esac
  set -e
  mapfile -t FOUND < <(find "$OUT" -maxdepth 1 -name '*.json' -type f -size +0)
  [[ ${#FOUND[@]} -eq 1 ]] || die "part $part: expected 1 export JSON, found ${#FOUND[@]} (rc=$RC; see $PLOG)"
  [[ $KIND == intellij* || $RC == 0 ]] || die "part $part: extractor exited $RC (see $PLOG)"
  SUMMARY=; [[ $KIND == intellij* ]] || SUMMARY="; $(grep -v '^\s*$' "$PLOG" | tail -n 1 | cut -c1-200)"
  log "part $i ($part): $(stat -c %s "${FOUND[0]}") bytes (rc=$RC)$SUMMARY"
  PART_JSONS+=("${FOUND[0]}")
done
if [[ ${#PART_JSONS[@]} -eq 1 ]]; then
  EXPORT=${PART_JSONS[0]}
else
  EXPORT=$RUN/export/$GRAPH-merged.json
  python3 -I "$EXTRACTORS/merge_exports.py" --name "$GRAPH" "$EXPORT" "${PART_JSONS[@]}" 2>> "$RUN/merge.log" \
    || die "merging ${#PART_JSONS[@]} exports failed (see $RUN/merge.log)"
fi
RC=0
BYTES=$(stat -c %s "$EXPORT")
(( BYTES >= MIN_BYTES )) || die "export is $BYTES bytes (< $MIN_BYTES): an empty or partial export"
log "export ok: $(basename "$EXPORT") $BYTES bytes from ${#PART_JSONS[@]} part(s) (teardown warnings are normal)"

# ---- 4. import into the candidate folder, then verify there --------------------
"$ONELENS" call-tool onelens_import --export-path "$EXPORT" --graph "$GRAPH" --db-path "$RUN/graphs" > "$RUN/import.log" 2>&1 \
  || die "import failed (see $RUN/import.log)"


NEW=$(status_of "$RUN/graphs")
N_NODES=$(field_of "$NEW" total_nodes); N_EDGES=$(field_of "$NEW" total_edges)
N_LABEL=$(field_of "$NEW" "counts.$LABEL"); [[ $N_LABEL == ERR ]] && isnum "$N_NODES" && N_LABEL=0
N_EDGE=$(count_of "$RUN/graphs" "MATCH ()-[r:$EDGE]->() RETURN count(r) AS c")
for v in "$N_NODES" "$N_EDGES" "$N_LABEL" "$N_EDGE"; do
  isnum "$v" || die "could not read the candidate's status/counts (onelens output changed?): nodes=$N_NODES edges=$N_EDGES $LABEL=$N_LABEL $EDGE=$N_EDGE"
done
log "candidate: $N_NODES nodes, $N_EDGES edges, $N_LABEL $LABEL, $N_EDGE $EDGE"
(( N_LABEL >= MIN_LABEL )) || die "candidate has $N_LABEL $LABEL nodes (< $MIN_LABEL): wrong or empty export"
(( N_EDGE > 0 )) || die "candidate has no $EDGE edges: relationships were not imported"

L_NODES=0
if [[ -s $LIVE ]]; then
  L_NODES=$(field_of "$(status_of "$GRAPHS")" total_nodes)
  isnum "$L_NODES" || die "could not read the live graph's status"
  if [[ $FORCE == 0 ]] && (( L_NODES > 0 && N_NODES * 10 < L_NODES * 8 )); then
    die "candidate has $N_NODES nodes vs live $L_NODES (>20% drop) — not swapping; --force to accept"
  fi
fi

# ---- 5. swap in ---------------------------------------------------------------
CAND=$(find "$RUN/graphs" -name "$GRAPH.rdb" -type f | head -1)
[[ -n $CAND ]] || die "no $GRAPH.rdb under $RUN/graphs"
holder() {
  local p
  for p in /proc/[0-9]*; do
    [[ $(readlink "$p/cwd" 2>/dev/null) == "$LIVE_DIR" && $(basename "$(readlink "$p/exe" 2>/dev/null)") == redis-server ]] &&
      { echo "${p#/proc/}"; return 0; }
  done
  return 1
}
# An agent's query may have the live graph open (and our own status call's
# redis may still be exiting): wait for it rather than waste the build.
WAIT=${ONELENS_SWAP_WAIT:-900}
for _ in $(seq 1 $((WAIT / 5))); do holder >/dev/null || break; sleep 5; done
if HOLDER=$(holder); then
  die "redis-server pid $HOLDER still has the live graph open after ${WAIT}s; it would save over the new file — retry later"
fi
mkdir -p "$LIVE_DIR"
[[ -s $LIVE ]] && cp -p "$LIVE" "$BUILD_ROOT/backups/$GRAPH-$TS.rdb"
cp "$CAND" "$LIVE_DIR/.$GRAPH.rdb.new"
mv -f "$LIVE_DIR/.$GRAPH.rdb.new" "$LIVE"
# Values go in as argv, never into the Python source.
# fetched=false: built from the ref as last fetched, so a reader
# judges its age by the code's commit date, not by when it was built.
python3 - "$LIVE_DIR/.onelens-build.json" "$GRAPH" "$REPO" "$REF" "$SHA" "$COMMIT_DATE" \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$N_NODES" "$N_EDGES" "$BYTES" "$L_NODES" "$FETCHED" <<'PY'
import json, os, sys
out, graph, repo, ref, sha, commit_date, built_at, nodes, edges, size, prev, fetched = sys.argv[1:]
meta = {"graph": graph, "repo": repo, "ref": ref, "sha": sha, "commitDate": commit_date, "builtAt": built_at,
        "fetched": fetched == "1",
        "nodes": int(nodes), "edges": int(edges), "exportBytes": int(size), "previousNodes": int(prev)}
tmp = out + ".tmp"
with open(tmp, "w") as f: json.dump(meta, f, indent=1)
os.replace(tmp, out)
PY
LIVE_NOW=$(field_of "$(status_of "$GRAPHS")" total_nodes)
[[ $LIVE_NOW == "$N_NODES" ]] || log "WARNING: live graph reports $LIVE_NOW nodes after the swap (expected $N_NODES)"
log "swapped in: ${SHA:0:12}, $N_NODES nodes (was $L_NODES); backup in $BUILD_ROOT/backups/"
record_run true "rebuilt from ${SHA:0:12}: $N_NODES nodes"

# ---- 6. clean up --------------------------------------------------------------
{ ls -1t "$BUILD_ROOT/backups/$GRAPH-"*.rdb 2>/dev/null || true; } | tail -n +$((KEEP_BACKUPS + 1)) | xargs -r rm -f
find "$BUILD_ROOT/runs" -mindepth 1 -maxdepth 1 -type d -mtime +14 -exec rm -rf {} +
push_to_team
log "done"
