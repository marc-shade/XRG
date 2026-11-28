XRG
===

<img width="1080" height="188" alt="AI-Tokens" src="https://github.com/user-attachments/assets/bfb873ea-6564-437f-af2c-315b14b3dfb0" />


A real-time system resource monitor for **macOS and Linux** with customizable floating graphs.

🍎 **macOS**: Native Objective-C/Cocoa implementation
🐧 **Linux**: Native C/GTK3 implementation



Website: https://gaucho.software/xrg/

## Features

XRG displays real-time graphs for:

- **CPU Usage** - Per-core utilization and load averages
- **GPU Usage** - GPU utilization and memory (Apple Silicon & Intel)
- **Memory** - RAM usage, swap, page ins/outs
- **Network** - Upload/download rates per interface
- **Disk Activity** - Read/write operations per volume
- **Battery** - Charge level, time remaining, health
- **Temperature** - CPU, GPU, and system sensors
- **Cooling overview (macOS)** - Mac die temperature, measured internal fan RPM,
  and Razer cooling-pad command status. See [setup and validation](COOLING.md).
- **Weather** - Current conditions and forecast
- **Stock Prices** - Real-time market data
- **AI Token Usage** - Live token consumption and cost tracking for Claude, Codex, Gemini, Ollama, and Hermes agents

## AI Token Monitoring

The macOS and Linux AI Tokens graphs show local clients’ reported token usage. Both include a vertical rate gauge. [Linux sources and setup](xrg-linux/README.md#ai-token-monitoring)

### Supported Providers

| Provider | Data Source | Type | Auto-Detected |
|----------|-------------|------|---------------|
| **Claude Code** | Session and subagent JSONL under `~/.claude/projects/` | Cloud API | ✓ |
| **OpenAI Codex CLI** | Thread counters in `~/.codex/state_*.sqlite`, or older rollout JSONL | Cloud API | ✓ |
| **Google Gemini CLI** | JSON and JSONL under `~/.gemini/tmp/<project>/chats/` | Cloud API | ✓ |
| **Ollama** | Herdr local Codex counters for tokens, loopback REST API for model status | Local inference | ✓ |
| **Hermes agents** | Default and per-profile SQLite databases under `~/.hermes/` | Agent orchestrator | ✓ |

### Features

- **5-Provider Support** - Track Claude, Codex, Gemini, Ollama, and Hermes agents in a single stacked graph
- **Cost Intelligence** - Total cost, $/hour burn rate, and projected daily cost in the right-click menu
- **Per-Provider Costs** - Bundled price estimates for Claude, Codex and Gemini
- **Ollama Integration** - Show installed and loaded models, and measure Herdr local Codex usage
- **Hermes Agent Tracking** - Per-model token breakdown and cost read straight from the Hermes state DB
- **Zero Configuration** - Auto-detects installed AI tools, no setup required
- **Live token gauge** - Shows newly reported tokens per second over the last ten seconds. On macOS, a longer configured refresh interval uses the elapsed time. Returns to zero when idle.
- **Per-Provider Breakdown** - Color-coded visualization shows usage by provider (and per-model for Hermes)
- **Background Parsing** - Incremental reads of Claude transcripts and read-only queries for Codex and Hermes

### How It Works

The macOS monitor reads usage from supported clients for the current user.

1. **Claude Code** (Anthropic) - Cloud API
   - Source: session and nested subagent JSONL under `~/.claude/projects/`
   - Counts input, cache creation, cache reads and output once per reported response
   - Default cost estimate: $3/MTok input, $15/MTok output

2. **OpenAI Codex CLI** - Cloud API
   - Source: `~/.codex/state_*.sqlite`, with rollout JSONL under `~/.codex/sessions/` as a fallback
   - Measures per-thread token increases and excludes history inherited by a fork from its live rate
   - Default cost estimate: $2.50/MTok input, $10/MTok output

3. **Google Gemini CLI** - Cloud API
   - Source: `~/.gemini/tmp/<project>/chats/session-*.json` and `session-*.jsonl`
   - Extracts tokens from message history
   - Uses bundled per-model prices when available

4. **Ollama** - Local Inference
   - Token source: `~/Library/Caches/herdr-control/local-model-usage.sqlite3` for Herdr’s ephemeral local Codex sessions
   - Queries the loopback Ollama endpoint at `localhost:11434/api/tags` for available models
   - Queries `/api/ps` for currently loaded models
   - Zero cost (local inference)

5. **Hermes Agents** - Agent Orchestrator
   - Sources: `~/.hermes/state.db` and `~/.hermes/profiles/<profile>/state.db`
   - Aggregates every model the agent ran (e.g. gpt-5.5, MiniMax, qwen, gemma, claude-opus)
   - Shows a per-model token breakdown under the Hermes line, sorted by usage
   - Cost read directly from Hermes (`actual`/`estimated_cost_usd`), never re-priced

### Quick Start

1. Build and run XRG
2. Open Preferences → Graphs
3. Enable "Show AI Tokens"
4. Use Claude Code in another terminal
5. Watch live token consumption in the graph

For detailed documentation, see [README_AI_TOKENS.md](README_AI_TOKENS.md)

## Building

### macOS

**Requirements:**
- macOS 10.13 or later
- Xcode with Command Line Tools

**Build Commands:**

```bash
# Build
xcodebuild -project XRG.xcodeproj -scheme XRG build

# Clean and rebuild
xcodebuild -project XRG.xcodeproj -scheme XRG clean build

# Open in Xcode
open XRG.xcodeproj
```

### Linux

**Requirements:**
- GTK 3.24+
- Cairo 1.16+
- GLib 2.66+
- json-glib
- CMake 3.16+
- C compiler (gcc/clang)

**Build Commands:**

```bash
cd xrg-linux
mkdir build && cd build
cmake ..
make -j$(nproc)
./xrg-linux
```

**Install System-Wide:**

```bash
sudo make install
```

For detailed Linux documentation, see [xrg-linux/README.md](xrg-linux/README.md)

## License

GNU General Public License v2.0 - see LICENSE file for details

## Credits

- Original XRG by Gaucho Software, LLC
- AI Token Monitoring by marc-shade (2025)

## Gaps / not covered

The cooling overview was validated on one M5 Max MacBook Pro. Pad tachometer
and pad-temperature readings are unavailable; Linux cooling integration and
sleep/reboot recovery were not tested. See [COOLING.md](COOLING.md) for the
executed gates and remaining limits.

The macOS AI Token gauge follows local client reports. Some clients publish totals only when a response finishes. Direct Ollama calls outside the instrumented Herdr launcher have no token counter here.
