#!/bin/sh
# claude-rate-limits-tap.sh
# Zero-dependency POSIX sh statusLine tap and local quota/token inspector for Claude Code.
# MIT License - Copyright (c) 2026 JBer (https://getdock.space)

set -eu

CLAUDE_HOME="${CLAUDE_HOME:-$HOME/.claude}"
SNAPSHOT_FILE="$CLAUDE_HOME/latest-rate-limits.json"
CHAIN_CMD="${CLAUDE_NEXT_STATUSLINE:-}"
MODE="tap"
DAYS="7"
JSON_OUT="0"

usage() {
  cat <<'EOF'
Usage:
  claude-rate-limits-tap.sh [--chain '<command>']              Read Claude Code statusLine JSON on stdin, save rate_limits atomically, and forward stdin.
  claude-rate-limits-tap.sh --check [--days N] [--json]        Print 5h & 7d used %, reset countdowns, pace deltas, and JSONL cache vs new token split.
  claude-rate-limits-tap.sh --help                             Show this help message.

Options:
  --check                  Inspect the latest rate_limits snapshot and local ~/.claude/projects JSONL logs
  --days N                 Lookback window in days for --check JSONL token totals (positive integer, default: 7)
  --json                   Output --check results as machine-readable JSON (for tmux, SketchyBar, SwiftBar, scripts)
  --chain '<command>'      Pipe original stdin unchanged into an existing statusLine command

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
    --days)
      if [ "$#" -lt 2 ]; then
        echo "error: --days requires a positive integer" >&2
        exit 2
      fi
      case "$2" in
        ''|*[!0-9]*|0)
          echo "error: --days must be a positive integer (got: $2)" >&2
          exit 2
          ;;
      esac
      DAYS="$2"
      shift 2
      ;;
    --json)
      JSON_OUT="1"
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

  CLAUDE_HOME="$CLAUDE_HOME" SNAPSHOT_FILE="$SNAPSHOT_FILE" LOOKBACK_DAYS="$DAYS" JSON_OUT="$JSON_OUT" python3 - <<'PY'
from __future__ import annotations

import json
import os
import time
from datetime import datetime

claude_home = os.environ["CLAUDE_HOME"]
snapshot_file = os.environ["SNAPSHOT_FILE"]
days = int(os.environ["LOOKBACK_DAYS"])
json_out = os.environ["JSON_OUT"] == "1"
now = time.time()


def fmt_remaining(seconds: float) -> str:
    if seconds <= 0:
        return "reset"
    mins = int(seconds // 60)
    d, rem_m = divmod(mins, 1440)
    hours, mins = divmod(rem_m, 60)
    if d > 0:
        return f"{d}d {hours}h"
    if hours > 0:
        return f"{hours}h {mins}m"
    return f"{mins}m"


def eval_window(win: dict | None, window_minutes: int) -> dict:
    if not isinstance(win, dict):
        return {"status": "unavailable"}
    used = win.get("used_percentage")
    resets_at = win.get("resets_at")
    if used is None or resets_at is None:
        return {"status": "unavailable"}
    try:
        used_f = float(used)
        resets_f = float(resets_at)
    except (TypeError, ValueError):
        return {"status": "unavailable"}
    if now >= resets_f:
        return {
            "status": "reset",
            "used_percentage": 0.0,
            "resets_at": resets_f,
            "remaining_seconds": 0.0,
        }
    duration = window_minutes * 60.0
    remaining = resets_f - now
    elapsed_pct = min(max((1.0 - remaining / duration) * 100.0, 0.0), 100.0)
    delta = used_f - elapsed_pct
    state = "ahead of pace" if delta > 2.0 else ("under pace" if delta < -2.0 else "on pace")
    return {
        "status": "active",
        "used_percentage": round(used_f, 2),
        "elapsed_percentage": round(elapsed_pct, 2),
        "pace_delta": round(delta, 2),
        "pace_state": state,
        "resets_at": resets_f,
        "remaining_seconds": round(remaining, 1),
        "resets_in": fmt_remaining(remaining),
    }


def fmt_window(label: str, info: dict) -> str:
    status = info.get("status")
    if status == "unavailable":
        return f"{label:<15}: unavailable"
    if status == "reset":
        return f"{label:<15}:   0.0% used (window reset; waiting for next Claude Code turn)"
    used_f = info["used_percentage"]
    elapsed_pct = info["elapsed_percentage"]
    delta = info["pace_delta"]
    state = info["pace_state"]
    sign = "+" if delta >= 0 else ""
    return (
        f"{label:<15}: {used_f:5.1f}% used | {elapsed_pct:5.1f}% time elapsed | "
        f"{sign}{delta:4.1f}% ({state}) | resets in {info['resets_in']}"
    )


snapshot_error = None
snapshot_present = os.path.isfile(snapshot_file)
windows = {
    "five_hour": {"status": "unavailable"},
    "seven_day": {"status": "unavailable"},
}

if snapshot_present:
    try:
        with open(snapshot_file, "r", encoding="utf-8") as fh:
            payload = json.load(fh)
        rl = payload.get("rate_limits") or {}
        windows["five_hour"] = eval_window(rl.get("five_hour"), 300)
        windows["seven_day"] = eval_window(rl.get("seven_day"), 10080)
    except Exception as exc:
        snapshot_error = str(exc)

projects_dir = os.path.join(claude_home, "projects")
cutoff = now - days * 86400
new_tokens = 0
cache_reads = 0
skipped_lines = 0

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
                        try:
                            obj = json.loads(line)
                        except json.JSONDecodeError:
                            skipped_lines += 1
                            continue
                        if not isinstance(obj, dict):
                            continue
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
new_pct = round((new_tokens / raw_total) * 100.0, 2) if raw_total > 0 else 0.0
cache_pct = round((cache_reads / raw_total) * 100.0, 2) if raw_total > 0 else 0.0

if json_out:
    result = {
        "claude_home": claude_home,
        "snapshot_file": snapshot_file,
        "snapshot_present": snapshot_present,
        "snapshot_error": snapshot_error,
        "days": days,
        "windows": windows,
        "tokens": {
            "new_tokens": new_tokens,
            "cache_read_tokens": cache_reads,
            "raw_total": raw_total,
            "new_percentage": new_pct,
            "cache_read_percentage": cache_pct,
            "skipped_malformed_lines": skipped_lines,
        },
    }
    print(json.dumps(result, indent=2))
    raise SystemExit(0)

print(f"Claude Code Quota & Token Report ({claude_home})")
print("=" * 68)

if snapshot_present:
    if snapshot_error is not None:
        print(f"Rate-limit snapshot unreadable ({snapshot_file}): {snapshot_error}")
    else:
        print(fmt_window("5-Hour Session", windows["five_hour"]))
        print(fmt_window("7-Day Weekly", windows["seven_day"]))
else:
    print(f"No snapshot yet at {snapshot_file} (run one Claude Code turn after configuring statusLine).")

day_label = "1 day" if days == 1 else f"{days} days"
print("")
print(f"Local JSONL Tokens (last {day_label}):")
if raw_total > 0:
    print(f"  New tokens (in + out + cache write) : {new_tokens:12,d} ({new_pct:4.1f}%)")
    print(f"  Cache reads (cache_read_input)      : {cache_reads:12,d} ({cache_pct:4.1f}%)")
    print(f"  Raw total                           : {raw_total:12,d}")
else:
    print(f"  No JSONL usage records found in {projects_dir} for the last {day_label}.")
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
    trap 'rm -f "$tmp"' EXIT INT TERM
    if printf '%s\n' "$input" > "$tmp"; then
      mv -f "$tmp" "$SNAPSHOT_FILE"
    fi
    trap - EXIT INT TERM
    ;;
esac

if [ -n "$CHAIN_CMD" ]; then
  printf '%s' "$input" | sh -c "$CHAIN_CMD"
fi
