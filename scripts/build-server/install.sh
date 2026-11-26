#!/usr/bin/env bash
# Set up a OneLens build server: a Linux box that rebuilds code graphs every
# night from the repos listed in components.conf, and swaps each one in only if
# it is verifiably good (rebuild-graph.sh, rebuild-when-idle.sh).
#
#   install.sh                       check only: what is there, what is missing
#   install.sh --install             install what the components need, then check again
#   install.sh --components FILE     use FILE as components.conf (copied into the tools folder)
#
# Installs ONLY what the configured parts need: Java + the OneLens IntelliJ
# plugin for intellij parts, Go for go, Jedi for python, .NET 8 for csharp,
# Flutter for dart. Everything goes under $HOME except the apt packages.
# Never recreates an existing ~/.onelens/venv: its falkordblite version decides
# the graph file format, and changing it makes existing graphs unreadable.
#
# Needs from you (the script cannot make these):
#   - an IntelliJ IDEA Ultimate licence key file, for intellij parts
#     (ONELENS_IDEA_KEY_BAK, default ~/.onelens/idea.key.bak)
#   - read access to every repo in components.conf: an SSH key the git host
#     accepts, or a read-only token in ~/.config/onelens-rebuild/git-pat
set -euo pipefail

MODE=check COMPONENTS_IN=
while [[ $# -gt 0 ]]; do
  case $1 in
    --install) MODE=install; shift ;;
    --check) MODE=check; shift ;;
    --components) COMPONENTS_IN=${2:?--components needs a file}; shift 2 ;;
    *) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
done

HERE=$(dirname "$(readlink -f "$0")")
TOOLS=${ONELENS_TOOLS_DIR:-$HOME/onelens-tools}
SETTINGS=$TOOLS/settings.env
[[ -r $SETTINGS ]] && source "$SETTINGS"   # shellcheck disable=SC1090
SRC=${ONELENS_SRC_DIR:-$HOME/onelens-src}
SRC_URL=${ONELENS_SRC_URL:-https://github.com/dip497/onelens.git}
VENV=${ONELENS_VENV:-$HOME/.onelens/venv}
PLUGIN_DIR=${ONELENS_PLUGIN_DIR:-$SRC/plugin}
EXTRACTORS=${ONELENS_EXTRACTORS_DIR:-$TOOLS/extractors}
CLOUD=${ONELENS_REPOS_DIR:-$HOME/cloud}
KEY=${ONELENS_IDEA_KEY_BAK:-$HOME/.onelens/idea.key.bak}
PAT_FILE=${ONELENS_GIT_PAT_FILE:-$HOME/.config/onelens-rebuild/git-pat}
GO_VERSION=${ONELENS_GO_VERSION:-1.22.12}
GO_ROOT=$HOME/.local/go
FLUTTER_DIR=$HOME/.local/flutter
DOTNET_DIR=${DOTNET_ROOT:-$HOME/.dotnet}
JAVA_HOME=${JAVA_HOME:-/usr/lib/jvm/java-17-openjdk-amd64}
CRON_LINE="*/30 * * * * $TOOLS/rebuild-when-idle.sh >> \$HOME/onelens-build/idle.log 2>&1"

ok=0 missing=0
pass() { printf '  \033[32mok\033[0m       %s\n' "$*"; ok=$((ok + 1)); }
miss() { printf '  \033[31mmissing\033[0m  %s\n' "$*"; missing=$((missing + 1)); }
step() { printf '\n== %s\n' "$*"; }
doing() { printf '  ...      %s\n' "$*"; }

# ---- components: which extractors are needed -----------------------------------
mkdir -p "$TOOLS"
if [[ -n $COMPONENTS_IN ]]; then
  [[ -r $COMPONENTS_IN ]] || { echo "cannot read $COMPONENTS_IN" >&2; exit 2; }
  [[ $MODE == install ]] && cp "$COMPONENTS_IN" "$TOOLS/components.conf"
fi
COMPONENTS=${COMPONENTS_IN:-$TOOLS/components.conf}
[[ -r $COMPONENTS ]] || { echo "no components file: pass --components FILE (see $HERE/components.example.conf)" >&2; exit 2; }
lines() { awk '!/^[[:space:]]*(#|$)/' "$COMPONENTS"; }
setting() { tr ' ' '\n' <<< "$1" | sed -n "s/^$2=//p" | head -1; }
KINDS=$(lines | while read -r line; do p=$(setting "$line" parts); echo "${p:-intellij:.}"; done | tr ', ' '\n\n' | cut -d: -f1 | sort -u | tr '\n' ' ')
need() { [[ " $KINDS " == *" $1 "* ]]; }
needs_intellij() { need intellij || need intellij-web; }
printf 'components: %s\nextractors needed: %s\nmode: %s\n' "$(lines | awk '{printf "%s ", $1}')" "$KINDS" "$MODE"

as_root() { if [[ $(id -u) == 0 ]]; then "$@"; else sudo "$@"; fi; }

# ---- 1. system packages ------------------------------------------------------------
step "system packages"
PKGS=(git curl python3 util-linux unzip xz-utils ca-certificates)
needs_intellij && PKGS+=(openjdk-17-jdk-headless)
MISSING_PKGS=()
for p in "${PKGS[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || MISSING_PKGS+=("$p"); done
if [[ ${#MISSING_PKGS[@]} -gt 0 && $MODE == install ]]; then
  doing "apt-get install ${MISSING_PKGS[*]} (sudo)"
  as_root apt-get update -qq && as_root apt-get install -y -qq "${MISSING_PKGS[@]}"
  MISSING_PKGS=(); for p in "${PKGS[@]}"; do dpkg -s "$p" >/dev/null 2>&1 || MISSING_PKGS+=("$p"); done
fi
[[ ${#MISSING_PKGS[@]} -eq 0 ]] && pass "${PKGS[*]}" || miss "apt packages: ${MISSING_PKGS[*]}"
if needs_intellij; then [[ -x $JAVA_HOME/bin/java ]] && pass "JDK 17 at $JAVA_HOME" || miss "JDK 17 at $JAVA_HOME (set JAVA_HOME)"; fi

# ---- 2. uv + OneLens -----------------------------------------------------------------
step "OneLens"
UV=$(command -v uv || echo "$HOME/.local/bin/uv")
if [[ ! -x $UV && $MODE == install ]]; then
  doing "install uv into ~/.local/bin"
  curl -LsSf https://astral.sh/uv/install.sh | env UV_NO_MODIFY_PATH=1 sh >/dev/null
fi
if [[ -x $UV ]]; then pass "uv ($("$UV" --version))"
elif [[ ! -x $VENV/bin/onelens ]] || need python; then miss "uv (needed to create Python environments)"; fi
if [[ ! -d $SRC/.git && $MODE == install ]]; then
  doing "clone $SRC_URL into $SRC"
  git clone --quiet "$SRC_URL" "$SRC"
fi
[[ -d $SRC/.git ]] && pass "OneLens source at $SRC ($(git -C "$SRC" log -1 --format='%h %cs'))" || miss "OneLens source at $SRC"
if [[ ! -x $VENV/bin/onelens && $MODE == install && -x $UV && -d $SRC/python ]]; then
  doing "create $VENV with OneLens${ONELENS_FALKORDBLITE:+ and falkordblite==$ONELENS_FALKORDBLITE}"
  "$UV" venv --quiet --python 3.12 "$VENV"
  "$UV" pip install --quiet --python "$VENV/bin/python" -e "$SRC/python" ${ONELENS_FALKORDBLITE:+"falkordblite==$ONELENS_FALKORDBLITE"}
fi
if [[ -x $VENV/bin/onelens ]]; then
  FDBL=$("$VENV/bin/python" -c 'import importlib.metadata as m; print(m.version("falkordblite"))' 2>/dev/null || echo "?")
  pass "OneLens CLI at $VENV/bin/onelens (falkordblite $FDBL)"
else
  miss "OneLens CLI at $VENV/bin/onelens"
fi

# ---- 3. extractors ----------------------------------------------------------------------
step "extractors"
mkdir -p "$EXTRACTORS"
if needs_intellij; then
  [[ -x $PLUGIN_DIR/gradlew ]] && pass "IntelliJ plugin at $PLUGIN_DIR" || miss "IntelliJ plugin (gradlew) at $PLUGIN_DIR"
  [[ -s $KEY ]] && pass "IntelliJ licence key at $KEY" \
    || miss "IntelliJ IDEA Ultimate licence key at $KEY: copy your idea.key there (only you can)"
fi
if need go; then
  GO=$GO_ROOT/bin/go; [[ -x $GO ]] || GO=$(command -v go || echo /usr/local/go/bin/go)
  if [[ ! -x $GO && $MODE == install ]]; then
    doing "download Go $GO_VERSION into $GO_ROOT"
    mkdir -p "$HOME/.local" && curl -fsSL "https://go.dev/dl/go$GO_VERSION.linux-amd64.tar.gz" | tar -xz -C "$HOME/.local"
    GO=$GO_ROOT/bin/go
  fi
  [[ -x $GO ]] && pass "Go ($("$GO" version | cut -d' ' -f3))" || miss "Go toolchain"
  if [[ -x $GO && $MODE == install && -d $SRC/tools/extractors/go ]]; then
    doing "build go-extractor"
    ( cd "$SRC/tools/extractors/go" && GOTOOLCHAIN=auto "$GO" build -o "$EXTRACTORS/go-extractor" . )
  fi
  [[ -x $EXTRACTORS/go-extractor ]] && pass "go-extractor" || miss "go-extractor in $EXTRACTORS"
fi
if need python; then
  if [[ ! -x $EXTRACTORS/pyenv/bin/python && $MODE == install && -x $UV ]]; then
    doing "create the Jedi environment"
    "$UV" venv --quiet --python 3.12 "$EXTRACTORS/pyenv" && "$UV" pip install --quiet --python "$EXTRACTORS/pyenv/bin/python" jedi
  fi
  [[ -x $EXTRACTORS/pyenv/bin/python ]] && pass "Jedi environment" || miss "Jedi environment at $EXTRACTORS/pyenv"
fi
if need csharp; then
  if [[ ! -x $DOTNET_DIR/dotnet && $MODE == install ]]; then
    doing "install the .NET 8 SDK into $DOTNET_DIR"
    curl -fsSL https://dot.net/v1/dotnet-install.sh -o "$EXTRACTORS/dotnet-install.sh"
    bash "$EXTRACTORS/dotnet-install.sh" --channel 8.0 --install-dir "$DOTNET_DIR" >/dev/null
  fi
  [[ -x $DOTNET_DIR/dotnet ]] && pass ".NET SDK ($("$DOTNET_DIR/dotnet" --version))" || miss ".NET 8 SDK at $DOTNET_DIR"
  if [[ -x $DOTNET_DIR/dotnet && $MODE == install && -d $SRC/tools/extractors/csharp ]]; then
    doing "build the C# extractor"
    DOTNET_CLI_TELEMETRY_OPTOUT=1 "$DOTNET_DIR/dotnet" build --nologo -v q -c Release \
      -o "$EXTRACTORS/csharp" "$SRC/tools/extractors/csharp" >/dev/null
  fi
  [[ -f $EXTRACTORS/csharp/CsharpExtractor.dll ]] && pass "C# extractor" || miss "C# extractor in $EXTRACTORS/csharp"
fi
if need dart; then
  if [[ ! -x $FLUTTER_DIR/bin/flutter && $MODE == install ]]; then
    doing "clone Flutter (stable) into $FLUTTER_DIR"
    git clone --quiet --depth 1 -b stable https://github.com/flutter/flutter.git "$FLUTTER_DIR"
    "$FLUTTER_DIR/bin/flutter" --disable-analytics >/dev/null 2>&1 || true
    "$FLUTTER_DIR/bin/flutter" --version >/dev/null
  fi
  [[ -x $FLUTTER_DIR/bin/flutter ]] && pass "Flutter" || miss "Flutter at $FLUTTER_DIR"
  if [[ -x $FLUTTER_DIR/bin/dart && $MODE == install && -d $SRC/tools/extractors/dart ]]; then
    doing "build dart-extractor"
    mkdir -p "$EXTRACTORS/dart"
    ( cd "$SRC/tools/extractors/dart" && "$FLUTTER_DIR/bin/dart" pub get >/dev/null &&
      "$FLUTTER_DIR/bin/dart" compile exe -o "$EXTRACTORS/dart/dart-extractor" bin/dart_extractor.dart >/dev/null )
  fi
  [[ -x $EXTRACTORS/dart/dart-extractor ]] && pass "dart-extractor" || miss "dart-extractor in $EXTRACTORS/dart"
fi
if [[ $MODE == install && -d $SRC/tools/extractors ]]; then
  cp "$SRC/tools/extractors/merge_exports.py" "$SRC/tools/extractors/python_extractor.py" "$EXTRACTORS/"
fi
[[ -f $EXTRACTORS/merge_exports.py ]] && pass "merge_exports.py" || miss "merge_exports.py in $EXTRACTORS"

# ---- 4. build scripts + settings ------------------------------------------------------
step "build scripts"
if [[ $MODE == install ]]; then
  for f in rebuild-graph.sh rebuild-when-idle.sh push-to-team.py; do install -m 755 "$HERE/$f" "$TOOLS/$f"; done
  if [[ ! -e $SETTINGS ]]; then
    doing "write $SETTINGS"
    cat > "$SETTINGS" <<EOF
# Read by rebuild-graph.sh and rebuild-when-idle.sh. Plain shell assignments.
ONELENS_PLUGIN_DIR=$PLUGIN_DIR
ONELENS_BIN=$VENV/bin/onelens
ONELENS_IDEA_KEY_BAK=$KEY
ONELENS_REPOS_DIR=$CLOUD
ONELENS_EXTRACTORS_DIR=$EXTRACTORS
JAVA_HOME=$JAVA_HOME
# Hours [start, end) when nightly builds may run. Servers sharing ONE IntelliJ
# licence must not overlap: e.g. 22-3 on one and 3-7 on the other.
ONELENS_IDLE_WINDOW=22-7
# Push each new graph to a team OneLens MCP server (off when empty). Its
# falkordblite must read this server's graph format.
ONELENS_TEAM_HOST=
ONELENS_TEAM_MCP=
EOF
  fi
fi
for f in rebuild-graph.sh rebuild-when-idle.sh push-to-team.py; do
  [[ -x $TOOLS/$f ]] && cmp -s "$HERE/$f" "$TOOLS/$f" && pass "$TOOLS/$f" || miss "$TOOLS/$f (missing or older than $HERE/$f)"
done
[[ -r $SETTINGS ]] && pass "$SETTINGS" || miss "$SETTINGS"
[[ -r $TOOLS/components.conf ]] && pass "$TOOLS/components.conf" || miss "$TOOLS/components.conf (pass --components FILE)"

# ---- 5. repos ----------------------------------------------------------------------------
step "repos in $CLOUD"
mkdir -p "$CLOUD"
git_auth() {
  if [[ -r $PAT_FILE ]]; then
    local auth; auth=$(printf ':%s' "$(tr -d '\r\n' < "$PAT_FILE")" | base64 -w0)
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader GIT_CONFIG_VALUE_0="Authorization: Basic $auth" \
      GIT_TERMINAL_PROMPT=0 "$@"
  else
    GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new" "$@"
  fi
}
while read -r line; do
  key=${line%% *}; graph=$(setting "$line" graph); repo=$(setting "$line" repo); url=$(setting "$line" url)
  branch=$(setting "$line" branch); branch=${branch:-master}; dir=$CLOUD/${repo:-$graph}
  if [[ ! -d $dir/.git && -n $url && $MODE == install ]]; then
    doing "clone $key from $url"
    t=1800; [[ -r $PAT_FILE ]] || t=${ONELENS_FETCH_TIMEOUT_NO_PAT:-90}   # without credentials some hosts hang
    git_auth timeout "$t" git clone --quiet --no-checkout "$url" "$dir" < /dev/null 2>&1 | sed -E 's#(https?://)[^/@]+@#\1***@#g' | tail -2 || true
  fi
  if [[ ! -d $dir/.git ]]; then miss "$key: no clone at $dir${url:+ (url=$url)}"; continue; fi
  if git_auth timeout 60 git -C "$dir" ls-remote --exit-code origin "refs/heads/$branch" < /dev/null >/dev/null 2>&1; then
    pass "$key: $dir, can fetch $branch"
  else
    miss "$key: $dir cannot fetch $branch (put a read-only token in $PAT_FILE, or an SSH key the git host accepts)"
  fi
done < <(lines)

# ---- 6. schedule -----------------------------------------------------------------------
step "schedule"
mkdir -p "$HOME/onelens-build"
if ! crontab -l 2>/dev/null | grep -qF "$TOOLS/rebuild-when-idle.sh" && [[ $MODE == install ]]; then
  doing "add the cron line"
  { crontab -l 2>/dev/null || true; echo "$CRON_LINE"; } | crontab -
fi
crontab -l 2>/dev/null | grep -qF "$TOOLS/rebuild-when-idle.sh" && pass "cron: rebuild-when-idle.sh every 30 min (window ${ONELENS_IDLE_WINDOW:-22-7})" \
  || miss "cron line: $CRON_LINE"

printf '\n%d ok, %d missing.\n' "$ok" "$missing"
if (( missing == 0 )); then
  echo "Build one now:   $TOOLS/rebuild-graph.sh $(lines | awk 'NR==1{print $1}')"
elif [[ $MODE == check ]]; then
  echo "Install:         $0 --install${COMPONENTS_IN:+ --components $COMPONENTS_IN}"
fi
(( missing == 0 ))
