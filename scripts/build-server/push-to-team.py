#!/usr/bin/env python3
"""Copy one graph from this build server to a team OneLens MCP server.

  push-to-team.py <graph> [--force]

Needs ONELENS_TEAM_HOST (user@host, key login) and ONELENS_TEAM_MCP
(http://host:8765/mcp). Skips when the team server already has a graph built
from the same commit. Otherwise it uploads <graph>.rdb as <graph>.rdb.incoming
and calls the team server's MCP tool
onelens_replace_graph, which stops the open copy WITHOUT saving (a normal stop
writes the old graph back over the new file) and renames the upload in. Then it
counts nodes over MCP and compares with this server's .onelens-build.json.
Writes <graph dir>/.onelens-team-push.json: {at, ok, sha, message}.
Exit 0 = the team server has this build; 1 = push failed (the graph here is untouched).
"""
import json, os, subprocess, sys, time, urllib.request
from pathlib import Path

TEAM = os.environ.get("ONELENS_TEAM_HOST", "")
MCP = os.environ.get("ONELENS_TEAM_MCP", "")
GRAPHS = Path(os.environ.get("ONELENS_GRAPHS", "~/.onelens/graphs")).expanduser()
SSH = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15"]

def log(graph, msg): print(f"{time.strftime('%H:%M:%S')} [{graph}] team push: {msg}", flush=True)

def remote(cmd, timeout=120):
    return subprocess.run(SSH + [TEAM, cmd], capture_output=True, text=True, timeout=timeout)

class Mcp:
    def __init__(self):
        self.sid, self.n = None, 1
        self.call_raw({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "push-to-team", "version": "1"}}})
        self.call_raw({"jsonrpc": "2.0", "method": "notifications/initialized"})
    def call_raw(self, payload):
        h = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}
        if self.sid: h["mcp-session-id"] = self.sid
        r = urllib.request.urlopen(urllib.request.Request(MCP, json.dumps(payload).encode(), h), timeout=900)
        self.sid = self.sid or r.headers.get("mcp-session-id")
        out = None
        for line in r.read().decode().splitlines():
            if line.startswith("data: "): out = json.loads(line[6:])
        return out
    def tool(self, name, args):
        self.n += 1
        r = self.call_raw({"jsonrpc": "2.0", "id": self.n, "method": "tools/call", "params": {"name": name, "arguments": args}})
        res = (r or {}).get("result", {})
        if not r or "error" in r or res.get("isError"):
            raise RuntimeError(json.dumps(r)[:300])
        return res.get("structuredContent")

def main():
    args = sys.argv[1:]
    force = "--force" in args
    graph = next((a for a in args if not a.startswith("-")), "")
    if not graph or graph != Path(graph).name or graph.startswith(".") or not TEAM or not MCP:
        print(__doc__); return 2
    gdir = GRAPHS / graph
    rdb, meta_file = gdir / f"{graph}.rdb", gdir / ".onelens-build.json"
    status_file = gdir / ".onelens-team-push.json"
    def record(ok, sha, msg):
        tmp = status_file.with_suffix(".tmp")
        tmp.write_text(json.dumps({"at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "ok": ok, "sha": sha, "message": msg[:300]}))
        os.replace(tmp, status_file)
        log(graph, msg)
        return 0 if ok else 1
    if not rdb.is_file() or not meta_file.is_file():
        print(f"no built graph at {gdir}", file=sys.stderr); return 1
    meta = json.loads(meta_file.read_text())
    sha = meta.get("sha", "")
    try:
        r = remote(f"cat ~/.onelens/graphs/{graph}/.onelens-build.json 2>/dev/null; echo; test -s ~/.onelens/graphs/{graph}/{graph}.rdb && echo HAS_RDB")
        if r.returncode != 0 and "HAS_RDB" not in r.stdout:
            if "Permission denied" in r.stderr or "Connection" in r.stderr:
                return record(False, sha, f"cannot reach {TEAM}: {r.stderr.strip()[:200]}")
        team_sha = ""
        try: team_sha = json.loads(r.stdout.split("HAS_RDB")[0].strip() or "{}").get("sha", "")
        except ValueError: pass
        if not force and team_sha == sha and "HAS_RDB" in r.stdout:
            return record(True, sha, f"the team server already has {sha[:12]}")
        head = rdb.open("rb").read(9)
        if not head.startswith(b"REDIS"):
            return record(False, sha, f"{rdb} is not an RDB file")
        team_ver = remote("head -c 9 \"$(ls ~/.onelens/graphs/*/*.rdb | head -1)\"").stdout.strip()
        if team_ver.startswith("REDIS") and head.decode() > team_ver:
            return record(False, sha, f"the team server's engine writes {team_ver}, this graph is {head.decode()}: upgrade falkordblite there first")
        remote(f"mkdir -p ~/.onelens/graphs/{graph}")
        dst = f"{TEAM}:.onelens/graphs/{graph}/"
        cp = subprocess.run(["scp", "-q", "-o", "BatchMode=yes", str(rdb), dst + f"{graph}.rdb.incoming"], capture_output=True, text=True, timeout=1800)
        if cp.returncode:
            return record(False, sha, f"copy failed: {cp.stderr.strip()[:200]}")
        mcp = Mcp()
        rep = mcp.tool("onelens_replace_graph", {"graph": graph})
        got = mcp.tool("onelens_query", {"graph": graph, "cypher": "MATCH (n) UNWIND labels(n) AS l RETURN count(l) AS c"})["result"][0]["c"]
        want = meta.get("nodes")
        if want is not None and got != want:
            return record(False, sha, f"swapped in, but the team server counts {got} nodes and this server {want}; check the graph there")
        cp = subprocess.run(["scp", "-q", "-o", "BatchMode=yes", str(meta_file), dst + ".onelens-build.json"], capture_output=True, text=True, timeout=120)
        return record(True, sha, f"pushed {sha[:12]} ({got} nodes, {rep.get('rdb_bytes')} bytes)" + ("" if not cp.returncode else "; build info not copied"))
    except Exception as e:
        return record(False, sha, f"failed: {e}")

if __name__ == "__main__":
    sys.exit(main())
