# XRG AI Token Monitoring

Track reported AI token usage and estimated costs for the current macOS user in XRG’s AI Tokens graph.

## Quick Start (Zero Configuration)

```bash
# 1. Build and run XRG
xcodebuild -project XRG.xcodeproj -scheme XRG build
open ~/Library/Developer/Xcode/DerivedData/XRG-*/Build/Products/Debug/XRG.app

# 2. Enable in XRG: Preferences → Graphs → Show AI Tokens

# 3. Complete a request in a supported client and watch the AI Tokens graph.
```

The right-side gauge shows the current combined rate. Its colored segments and the stacked history show which clients contributed. Large totals on the initial scan establish a baseline and leave the live gauge idle.

## What It Tracks

**5 Providers Supported:**
- ✅ **Claude Code** - All sessions, all subagents (`~/.claude/projects/`)
- ✅ **OpenAI Codex CLI** - Persistent thread counters, with older session rollouts as a fallback
- ✅ **Google Gemini CLI** - Chat sessions (`~/.gemini/tmp/`)
- ✅ **Ollama** - Herdr’s ephemeral local Codex usage, plus installed and running model status
- ✅ **Hermes agents** - Agent-orchestrator activity in the default and named-profile SQLite databases

**Metrics Tracked:**
- ✅ Reported token counts per provider
- ✅ Real-time token rate (tokens/sec)
- ✅ Estimated API costs using XRG’s bundled prices
- ✅ Total cost in USD with per-provider breakdown
- ✅ Hourly burn rate ($/hour)
- ✅ Projected daily cost
- ✅ Ollama model availability and status

## Per-Model Pricing (Bundled Estimates)

The tables list prices bundled with this XRG version. Claude and Gemini use available model names. Codex currently uses its default price and can estimate the input/output split.

### Claude (Anthropic) Models
| Model | Input $/MTok | Output $/MTok |
|-------|--------------|---------------|
| Opus 4.5 | $15.00 | $75.00 |
| Opus 4 / Opus 3 | $15.00 | $75.00 |
| Sonnet 4 | $3.00 | $15.00 |
| Sonnet 3.5 v2 | $3.00 | $15.00 |
| Haiku 3.5 | $0.80 | $4.00 |
| Haiku 3 | $0.25 | $1.25 |

### OpenAI/Codex Models
| Model | Input $/MTok | Output $/MTok |
|-------|--------------|---------------|
| o1-preview | $15.00 | $60.00 |
| o1-mini | $3.00 | $12.00 |
| o3-mini | $1.10 | $4.40 |
| GPT-4o | $2.50 | $10.00 |
| GPT-4o-mini | $0.15 | $0.60 |
| GPT-4 Turbo | $10.00 | $30.00 |
| GPT-4 | $30.00 | $60.00 |
| GPT-3.5 Turbo | $0.50 | $1.50 |

### Gemini (Google) Models
| Model | Input $/MTok | Output $/MTok |
|-------|--------------|---------------|
| Gemini 2.0 Flash | $0.10 | $0.40 |
| Gemini 1.5 Pro | $1.25 | $5.00 |
| Gemini 1.5 Flash | $0.075 | $0.30 |
| Gemini Ultra | $10.00 | $30.00 |

### Ollama (Local)
- **Cost**: $0.00 (local inference)
- Shows model availability and running status

### Hermes (Agent Orchestrator)
- **Source**: the `sessions` table in `~/.hermes/state.db` and `~/.hermes/profiles/<profile>/state.db`
- Tracks every model the agent dispatched to, with a per-model token breakdown
- **Cost**: XRG reads Hermes’ `actual_cost_usd`, falling back to `estimated_cost_usd`.

**Note for Max/Subscription Users**: The displayed API costs are for reference only - they show what your usage *would* cost at API rates. Great for understanding the value of your subscription!

## Architecture

```
Claude/Gemini     → session files             ┐
Codex/Hermes      → local state databases     ├─→ XRG Parser → Graph
Herdr local Codex → numeric Ollama counters   ┘
```

**Benefits:**
- Updates as clients publish usage and XRG samples their counters
- Zero configuration - auto-detects installed AI tools
- Per-provider cost estimates and recorded Hermes costs
- Background file parsing
- Local processing of usage records

## Requirements

- macOS 10.13+ (XRG requirement)
- XRG application
- One or more AI coding tools:
  - Claude Code (`~/.claude/projects/` must exist)
  - OpenAI Codex CLI (a compatible state database or older session rollouts)
  - Gemini CLI (`~/.gemini/tmp/` must exist)
  - Ollama (loopback API for model status, instrumented Herdr launcher for token usage)
  - Hermes agents (a default or named-profile state database)

XRG detects these local sources automatically when they are present.

## How It Works

1. **AI tools** write session usage records or update thread counters.
2. **XRG Parser** tails Claude usage records in the background and samples local client sources.
3. **Per-Model Pricing** uses model names where available.
4. **Cost Calculation** applies bundled estimates or reads the cost supplied by Hermes.
5. **Graph** displays real-time stacked area chart with token rates and costs

### Data Sources

| Provider | Source Path | Format |
|----------|-------------|--------|
| Claude Code | `~/.claude/projects/`, including nested subagents | JSONL assistant usage. Input includes cache reads and writes. Repeated response blocks contribute only increases. |
| Codex CLI | `~/.codex/state_*.sqlite`, or older rollout JSONL in `~/.codex/sessions/` | Persistent per-thread token counters. Forked sessions exclude inherited history from the live rate. |
| Gemini CLI | `~/.gemini/tmp/<project>/chats/session-*.json` and `session-*.jsonl` | Session usage records |
| Ollama | `~/Library/Caches/herdr-control/local-model-usage.sqlite3` | Herdr’s local Codex launcher records input and output in `codex_usage`. Ollama’s loopback REST API supplies model status. |
| Hermes agents | `~/.hermes/state.db` and `~/.hermes/profiles/<profile>/state.db` | Read-only SQLite queries include committed WAL updates. |

## XRG Integration

The AI Token module appears in XRG alongside other system monitors:
- **5-layer stacked area graph** (Claude, Codex, Gemini, Ollama, Hermes)
- **Live rate indicator** and a vertical gauge in both full and compact modes. Enable **Show token rate (tokens/second)** to see the number.
- **Provider legend** (C=Claude, X=Codex, G=Gemini, O=Ollama, H=Hermes)
- **Per-model Hermes breakdown** - lists every model the agent ran, sorted by token count
- **Token totals** with smart B/M/K formatting
- **Cost Intelligence menu** - right-click the graph for total cost, $/hour burn rate, projected 24-hour cost, and per-provider costs (cost lives in the menu, not drawn on the graph)
- **Mini-mode support** for compact display

Colors follow XRG's theme (customizable in Preferences → Appearance).

At refresh intervals of ten seconds or less, the gauge divides tokens reported during the trailing ten seconds by ten. One token registers as 0.1 tok/s. Slower refresh settings use the actual elapsed sample interval. The fill is scaled to the visible history peak and returns to idle after the last report ages out.

## Performance

- **CPU**: Background queues handle session-file parsing.
- **Memory**: The parser keeps per-file cursors and response identifiers for incremental updates.
- **Disk I/O**: Claude reads appended records and checks changed files.
- **Update latency**: Depends on when clients publish usage and when XRG next samples the source.

Efficient caching avoids re-parsing unchanged files.

## FAQ

**Q: Does this track ALL AI usage on my Mac?**
A: XRG reads the five supported local sources above. The Ollama layer records Herdr’s instrumented local Codex calls (`hrdr local code` and `hrdr codex`).

**Q: Are the costs accurate?**
A: Costs use the bundled rates above, except for Hermes, which reports its own cost. Your provider invoice may differ.

**Q: I use Max/subscription - why show API costs?**
A: The costs are for reference - they show what your usage would cost at API rates. Great for understanding the value you're getting from your subscription!

**Q: Does it work across multiple sessions?**
A: Yes. Each provider contributes the sessions visible in the current macOS user’s supported files or counters.

**Q: Does this send data to the cloud?**
A: The meter reads local session files, SQLite databases and the loopback Ollama API.

**Q: What about privacy?**
A: XRG parses local transcript records to extract usage and model data. Herdr’s local counter stores aggregate input and output numbers.

## Support

- **XRG Issues**: https://gaucho.software/xrg/
- **Claude Code Docs**: https://docs.anthropic.com/en/docs/claude-code
- **Codex CLI Docs**: https://github.com/openai/codex

## License

XRG is licensed under GNU GPL v2.

## Credits

- **XRG**: Gaucho Software
- **AI Token Monitoring**: marc-shade (2025)
- **Claude Code**: Anthropic
- **Codex CLI**: OpenAI
- **Gemini CLI**: Google

---

To check the native full and compact meter from a source checkout, run `Tools/verify_ai_token_meter.sh <Release-DerivedData-directory>` after building XRG.

**Last Updated:** November 27, 2026

## Gaps / not covered

Batched usage reports cannot resolve when individual tokens arrived. Direct Ollama calls outside Herdr’s instrumented local Codex launcher and clients on other machines are outside the meter’s coverage. The macOS rendering check does not exercise Linux.
