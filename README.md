# claude-rate-limits-tap

Zero-dependency POSIX `sh` tap for **Claude Code** (`~/.claude/settings.json` `statusLine`) on macOS and Linux.

It captures Anthropic's live `rate_limits` (`five_hour` and `seven_day` plan percentages and reset timestamps) to `~/.claude/latest-rate-limits.json` **without breaking your existing terminal status line**, and includes a `--check` report that calculates your **pace delta** and separates **`cache_read_input_tokens`** from real new tokens in `~/.claude/projects/`.

- **Zero credentials:** No session cookies, no OAuth tokens, no API keys, and zero network requests.
- **Zero hot-path overhead:** Pure POSIX `sh` atomic write (`tmp` + `mv -f`) on every Claude Code render, forwarding `stdin` unchanged to `ccstatusline`, Starship, or your custom script.
- **Accurate token accounting:** Separates cached prefix reads (often 85–92% of raw token sums) from new `input + output + cache_creation` tokens.

---

## Quick Start

### 1. Install the script

```sh
mkdir -p ~/.claude/bin
curl -fsSL https://raw.githubusercontent.com/baveku/claude-rate-limits-tap/main/claude-rate-limits-tap.sh \
  -o ~/.claude/bin/claude-rate-limits-tap.sh
chmod +x ~/.claude/bin/claude-rate-limits-tap.sh
```

### 2. Chain into `~/.claude/settings.json`

If you do not have a custom `statusLine` yet:

```json
{
  "statusLine": {
    "type": "command",
    "command": "~/.claude/bin/claude-rate-limits-tap.sh"
  }
}
```

If you already run a status line (such as `npx -y ccstatusline@latest` or `~/.claude/my-statusline.sh`), pass `--chain` so your terminal bar stays identical:

```json
{
  "statusLine": {
    "type": "command",
    "command": "~/.claude/bin/claude-rate-limits-tap.sh --chain '~/.claude/my-statusline.sh'"
  }
}
```

### 3. Check your live quotas, pace mark, and cache ratio

```sh
~/.claude/bin/claude-rate-limits-tap.sh --check
~/.claude/bin/claude-rate-limits-tap.sh --check --days 30
~/.claude/bin/claude-rate-limits-tap.sh --check --json
```

Pass `--days N` to change the JSONL lookback window (default `7`) or `--json` for machine-readable output suitable for `tmux`, SketchyBar, SwiftBar, or custom scripts. Incomplete JSONL lines written during an active Claude Code turn are skipped safely.

Example output:

```text
Claude Code Quota & Token Report (~/.claude)
============================================================
5-Hour Session :  42.5% used | 55.0% time elapsed | -12.5% (under pace) | resets in 2h 15m
7-Day Weekly   :  58.0% used | 31.2% time elapsed | +26.8% (ahead of pace) | resets in 4d 19h

Local JSONL Tokens (last 7 days):
  New tokens (in + out + cache write) :   3,420,180 ( 9.4%)
  Cache reads (cache_read_input)      :  32,910,440 (90.6%)
  Raw total                           :  36,330,620
```

---

## Why Pace Marks and Cache Splits Matter

1. **Pace marks beat raw percentages:** Being at `58%` of your 7-day Claude Max quota on Saturday evening is safe; being at `58%` on Tuesday afternoon (`31%` of the window elapsed) means you are `+26.8%` ahead of pace and will hit a lockout before Friday. For a full breakdown of how Anthropic's 5-hour and 7-day rolling windows behave, read **[How Claude Code Rate Limits Work](https://getdock.space/how-claude-code-limits-work)**.
2. **Raw JSONL token totals look 10x larger than real spend:** Every tool call in Claude Code re-reads the cached conversation prefix (`cache_read_input_tokens`). Counting cache reads at full weight makes a normal coding afternoon look like 40M+ tokens. Separating new tokens from cache reads gives a realistic picture alongside on-demand CLI analyzers — see **[Live Mac Dock vs CLI Usage Trackers (`ccusage` Comparison)](https://getdock.space/ccusage-alternative)**.

---

## Want This Live in Your Mac Dock Row?

This script powers the local Claude Code status-line tap pattern behind **[Dockspace for Mac (`getdock.space`)](https://getdock.space/how-claude-code-limits-work)** (built by JBer) — a native Swift/AppKit Liquid Glass bar that sits beside or in place of the macOS Dock (and stays visible when MacBook camera notches hide top menu bar icons).

In Dockspace, hovering the AI Limits tile opens a live 13-week spending and activity dashboard across **Claude Code**, **OpenAI Codex CLI**, and **Google Antigravity**, plus a multi-agent session board (`working`, `needs you`, `done`, `idle`).

---

## Testing

Run the POSIX `sh` smoke test suite locally (requires `python3` 3.9+):

```sh
./tests/test_tap.sh
```

---

## License

MIT © JBer
