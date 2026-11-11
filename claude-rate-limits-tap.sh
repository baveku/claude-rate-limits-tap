#!/bin/sh
# claude-rate-limits-tap.sh
# Zero-dependency POSIX sh statusLine tap and local quota/token inspector for Claude Code.
# MIT License - Copyright (c) 2026 JBer (https://getdock.space)

set -eu

CLAUDE_HOME="${CLAUDE_HOME:-$HOME/.claude}"
SNAPSHOT_FILE="$CLAUDE_HOME/latest-rate-limits.json"
CHAIN_CMD="${CLAUDE_NEXT_STATUSLINE:-}"
MODE="tap"

usage() {
  cat <<'EOF'
Usage:
  claude-rate-limits-tap.sh [--chain '<command>']   Read Claude Code statusLine JSON on stdin, save rate_limits atomically, and forward stdin.
  claude-rate-limits-tap.sh --check                 Print 5h & 7d used %, reset countdowns, pace deltas, and 7-day JSONL cache vs new token split.
  claude-rate-limits-tap.sh --help                  Show this help message.

Environment:
  CLAUDE_HOME              Override ~/.claude directory (default: $HOME/.claude)
  CLAUDE_NEXT_STATUSLINE   Optional fallback command to pipe stdin into during statusLine mode
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --check)
      MODE="check"
      shift
      ;;
    --chain)
      if [ "$#" -lt 2 ]; then
        echo "error: --chain requires a command argument" >&2
        exit 2
      fi
      CHAIN_CMD="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

run_check() {
  if ! command -v python3 >/dev/null 2>&1; then
    echo "error: python3 is required for --check" >&2
    exit 1
  fi

  CLAUDE_HOME="$CLAUDE_HOME" SNAPSHOT_FILE="$SNAPSHOT_FILE" python3 - <<'PY'
import glob
import json
import os
import sys
import time
from datetime import datetime, timezone

claude_home = os.environ["CLAUDE_HOME"]
snapshot_file = os.environ["SNAPSHOT_FILE"]
now = time.time()

def fmt_remaining(seconds: float) -> str:
    if seconds <= 0:
        return "reset"
    mins = int(seconds // 60)
    days, rem_m = divmod(mins, 1440)
    hours, mins = divmod(rem_m, 60)
    if days > 0:
        return f"{days}d {hours}h"
    if hours > 0:
        return f"{hours}h {mins}m"
    return f"{mins}m"

def fmt_window(label: str, win: dict | None, window_minutes: int) -> str:
    if not isinstance(win, dict):
        return f"{label:<15}: unavailable"
    used = win.get("used_percentage")
    resets_at = win.get("resets_at")
    if used is None or resets_at is None:
        return f"{label:<15}: unavailable"
    used_f = float(used)
    resets_f = float(resets_at)
    if now >= resets_f:
        return f"{label:<15}:   0.0% used (window reset; waiting for next Claude Code turn)"
    duration = window_minutes * 60.0
    remaining = resets_f - now
    elapsed_pct = min(max((1.0 - remaining / duration) * 100.0, 0.0), 100.0)
    delta = used_f - elapsed_pct
    state = "ahead of pace" if delta > 2.0 else ("under pace" if delta < -2.0 else "on pace")
    sign = "+" if delta >= 0 else ""
    return (
        f"{label:<15}: {used_f:5.1f}% used | {elapsed_pct:5.1f}% time elapsed | "
        f"{sign}{delta:4.1f}% ({state}) | resets in {fmt_remaining(remaining)}"
    )

print(f"Claude Code Quota & Token Report ({claude_home})")
print("=" * 68)

if os.path.isfile(snapshot_file):
    try:
        with open(snapshot_file, "r", encoding="utf-8") as fh:
            payload = json.load(fh)
        rl = payload.get("rate_limits") or {}
        print(fmt_window("5-Hour Session", rl.get("five_hour"), 300))
        print(fmt_window("7-Day Weekly", rl.get("seven_day"), 10080))
    except Exception as exc:
        print(f"Rate-limit snapshot unreadable ({snapshot_file}): {exc}")
else:
    print(f"No snapshot yet at {snapshot_file} (run one Claude Code turn after configuring statusLine).")

projects_dir = os.path.join(claude_home, "projects")
cutoff = now - 7 * 86400
new_tokens = 0
cache_reads = 0

if os.path.isdir(projects_dir):
    for root, _, files in os.walk(projects_dir):
        for name in files:
            if not name.endswith(".jsonl"):
                continue
            path = os.path.join(root, name)
            try:
                if os.path.getmtime(path) < cutoff:
                    continue
                with open(path, "r", encoding="utf-8", errors="replace") as fh:
                    for line in fh:
                        if '"usage"' not in line:
                            continue
                        obj = json.loads(line)
                        ts = obj.get("timestamp")
                        if isinstance(ts, str):
                            try:
                                dt = datetime.fromisoformat(ts.replace("Z", "+00:00"))
                                if dt.timestamp() < cutoff:
                                    continue
                            except ValueError:
                                pass
                        msg = obj.get("message")
                        usage = msg.get("usage") if isinstance(msg, dict) else None
                        if not isinstance(usage, dict):
                            continue
                        inp = int(usage.get("input_tokens") or 0)
                        out = int(usage.get("output_tokens") or 0)
                        c_write = int(usage.get("cache_creation_input_tokens") or 0)
                        c_read = int(usage.get("cache_read_input_tokens") or 0)
                        new_tokens += inp + out + c_write
                        cache_reads += c_read
            except OSError:
                continue

raw_total = new_tokens + cache_reads
print("")
print("Local JSONL Tokens (last 7 days):")
if raw_total > 0:
    new_pct = (new_tokens / raw_total) * 100.0
    cache_pct = (cache_reads / raw_total) * 100.0
    print(f"  New tokens (in + out + cache write) : {new_tokens:12,d} ({new_pct:4.1f}%)")
    print(f"  Cache reads (cache_read_input)      : {cache_reads:12,d} ({cache_pct:4.1f}%)")
    print(f"  Raw total                           : {raw_total:12,d}")
else:
    print(f"  No JSONL usage records found in {projects_dir} for the last 7 days.")
PY
}

if [ "$MODE" = "check" ]; then
  run_check
  exit 0
fi

# Hot-path statusLine tap: pure POSIX sh, atomic temp-file rename, zero external process unless chained.
input=$(cat)

case "$input" in
  *'"rate_limits"'*)
    mkdir -p "$CLAUDE_HOME"
    tmp="$SNAPSHOT_FILE.tmp.$$"
    if printf '%s\n' "$input" > "$tmp"; then
      mv -f "$tmp" "$SNAPSHOT_FILE"
    else
      rm -f "$tmp"
    fi
    ;;
esac

if [ -n "$CHAIN_CMD" ]; then
  printf '%s' "$input" | sh -c "$CHAIN_CMD"
fi
