# OneLens build server

Turn a Linux box into a server that rebuilds your code graphs every night,
from a clean checkout of each repo, and swaps a graph in only when it is
verifiably good. No IDE window and no one at the keyboard.

```bash
git clone https://github.com/dip497/onelens.git ~/onelens-src
cp ~/onelens-src/scripts/build-server/components.example.conf ~/my-components.conf   # edit it
~/onelens-src/scripts/build-server/install.sh --components ~/my-components.conf            # check: what is missing
~/onelens-src/scripts/build-server/install.sh --install --components ~/my-components.conf  # install it
~/onelens-tools/rebuild-graph.sh web                                                        # first build, now
```

## What gets installed

`install.sh` installs only what your components' `parts=` need:

| For | Installed |
|---|---|
| every server | `git curl python3 util-linux unzip xz-utils` (apt, sudo), `uv`, OneLens in `~/.onelens/venv` (kept if it exists), the scripts in `~/onelens-tools/`, a cron line |
| `intellij` / `intellij-web` (Java, Kotlin, Vue, JS, TS) | `openjdk-17-jdk-headless`; the OneLens IntelliJ plugin from `~/onelens-src/plugin` (Gradle downloads IntelliJ IDEA Ultimate on the first build) |
| `go` | Go into `~/.local/go`, then `go-extractor` |
| `python` | a Jedi environment |
| `csharp` | the .NET 8 SDK into `~/.dotnet`, then the Roslyn extractor |
| `dart` | Flutter (stable) into `~/.local/flutter`, then `dart-extractor` |

Two things only you can provide; the check lists them until they are there:

- **An IntelliJ IDEA Ultimate licence key**, for `intellij` parts: copy your
  `idea.key` to `~/.onelens/idea.key.bak`. It is put back before every export
  (IntelliJ deletes an account-tied key after each session). One seat is
  single-concurrent-use: two servers sharing a key need build windows that do
  not overlap (`ONELENS_IDLE_WINDOW` in `settings.env`).
- **Read access to each repo**: an SSH key the git host accepts, or a read-only
  token in `~/.config/onelens-rebuild/git-pat` (sent as a header, never on the
  command line). Without it, builds use whatever was fetched last.

## How a night goes

1. Cron runs `rebuild-when-idle.sh` every 30 minutes. Inside the window
   (default 22–07), when no agent is running, load is low and 10 GB is free,
   each component due (no attempt in 20 h) is built, in `components.conf` order.
2. `rebuild-graph.sh <component>` fetches the branch. Same commit as the live
   graph → nothing to do.
3. Otherwise: a clean detached worktree, one export per part (merged when there
   are several), import into a candidate folder, size and label checks, a
   >20% node-drop guard, then the swap. The live graph is never touched by a
   failed build.
4. Beside each graph: `.onelens-build.json` (commit, dates, counts) and
   `.onelens-last-run.json` (how the last attempt ended).
5. With `ONELENS_TEAM_HOST` / `ONELENS_TEAM_MCP` set, `push-to-team.py` copies
   a new graph to a shared OneLens MCP server and swaps it in with that
   server's `onelens_replace_graph` tool (stops the open copy without saving).
   Its falkordblite must read this server's graph format (`head -c 9 x.rdb`).

Logs: `~/onelens-build/idle.log`, and `~/onelens-build/runs/<graph>-<time>/` per build (kept 14 days).
