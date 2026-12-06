#!/bin/sh
# POSIX sh smoke test suite for claude-rate-limits-tap.sh

set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SCRIPT="$REPO_ROOT/claude-rate-limits-tap.sh"
TEST_HOME=$(mktemp -d "${TMPDIR:-/tmp}/claude-tap-test.XXXXXX")
trap 'rm -rf "$TEST_HOME"' EXIT INT TERM

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

assert_contains() {
  haystack="$1"
  needle="$2"
  label="$3"
  case "$haystack" in
    *"$needle"*) ;;
    *) fail "$label (expected '$needle' in output)" ;;
  esac
}

# 1. POSIX syntax check
sh -n "$SCRIPT" || fail "sh -n syntax check"

# 2. Hot-path tap saves snapshot atomically and forwards stdin unchanged to --chain
now_epoch=$(python3 -c 'import time; print(int(time.time()))')
reset_5h=$((now_epoch + 8100))
reset_7d=$((now_epoch + 416000))
payload="{\"model\":\"claude-opus-4\",\"rate_limits\":{\"five_hour\":{\"used_percentage\":42.5,\"resets_at\":$reset_5h},\"seven_day\":{\"used_percentage\":58.0,\"resets_at\":$reset_7d}}}"

forwarded=$(printf '%s' "$payload" | CLAUDE_HOME="$TEST_HOME" "$SCRIPT" --chain 'cat')
[ "$forwarded" = "$payload" ] || fail "stdin was not forwarded unchanged to --chain"
[ -f "$TEST_HOME/latest-rate-limits.json" ] || fail "snapshot file was not created"

# 3. Payload without rate_limits forwards without clobbering existing snapshot
other_payload='{"model":"claude-sonnet-4","cost":{"total_cost_usd":0.12}}'
forwarded_other=$(printf '%s' "$other_payload" | CLAUDE_HOME="$TEST_HOME" "$SCRIPT" --chain 'cat')
[ "$forwarded_other" = "$other_payload" ] || fail "non-rate_limits payload not forwarded"
saved_snapshot=$(cat "$TEST_HOME/latest-rate-limits.json")
assert_contains "$saved_snapshot" '"used_percentage":42.5' "existing snapshot preserved"

# 4. --check parses JSONL logs, tolerates partial/malformed lines, and filters by --days
mkdir -p "$TEST_HOME/projects/demo"
recent_ts=$(python3 -c 'from datetime import datetime, timezone; print(datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))')
old_ts="2025-01-01T00:00:00Z"

cat > "$TEST_HOME/projects/demo/session.jsonl" <<EOF
{"timestamp":"$recent_ts","message":{"usage":{"input_tokens":1000,"output_tokens":500,"cache_creation_input_tokens":500,"cache_read_input_tokens":18000}}}
{"timestamp":"$recent_ts","message":{"usage":{"input_tokens":truncated_line_mid_write
{"timestamp":"$old_ts","message":{"usage":{"input_tokens":999999,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}}
EOF

human_out=$(CLAUDE_HOME="$TEST_HOME" "$SCRIPT" --check)
assert_contains "$human_out" "5-Hour Session :  42.5% used" "human 5h percentage"
assert_contains "$human_out" "under pace" "human 5h pace state"
assert_contains "$human_out" "ahead of pace" "human 7d pace state"
assert_contains "$human_out" "2,000 (10.0%)" "human new token count and share"
assert_contains "$human_out" "18,000 (90.0%)" "human cache read count and share"

# 5. --check --json --days 30 returns structured machine-readable JSON
json_out=$(CLAUDE_HOME="$TEST_HOME" "$SCRIPT" --check --days 30 --json)
printf '%s' "$json_out" | python3 -c '
import json, sys
data = json.load(sys.stdin)
assert data["days"] == 30, data
assert data["snapshot_present"] is True, data
assert data["windows"]["five_hour"]["pace_state"] == "under pace", data
assert data["windows"]["seven_day"]["pace_state"] == "ahead of pace", data
assert data["tokens"]["new_tokens"] == 2000, data
assert data["tokens"]["cache_read_tokens"] == 18000, data
assert data["tokens"]["raw_total"] == 20000, data
assert data["tokens"]["skipped_malformed_lines"] == 1, data
' || fail "--check --json verification"

# 6. Invalid --days exits with status 2
if CLAUDE_HOME="$TEST_HOME" "$SCRIPT" --check --days 0 >/dev/null 2>&1; then
  fail "--days 0 should exit non-zero"
fi
if CLAUDE_HOME="$TEST_HOME" "$SCRIPT" --check --days abc >/dev/null 2>&1; then
  fail "--days abc should exit non-zero"
fi

echo "PASS: all 6 claude-rate-limits-tap checks passed."
