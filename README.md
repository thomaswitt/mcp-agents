# mcp-agents

**Use Codex from Claude Code. Use Claude Code from Codex. One MCP bridge, either direction.**

## TL;DR

> ⚡ `mcp-agents` exposes Claude Code, Codex CLI and Google Gemini as MCP tools.
> Delegate work, request a second opinion or run an independent review from
> your MCP client.

**We support only the latest releases of Codex CLI and Google Chrome.**
Keep Codex CLI up to date on the bridge host and Chrome on the browser host.

> **Running a shared Codex or Gemini HTTP daemon?** Enable
> [rolling upgrades](#rolling-upgrades-for-codex-and-gemini) once with
> `--http-supervisor`. After each package upgrade, run `mcp-agents http-rollout`
> with the daemon's port to switch versions while active calls finish.

Install one package, then add one MCP server entry per agent you want to expose.
Each provider has its own tool surface. A client can start it over stdio or
connect to an operator-run HTTP daemon; one process never dynamically routes
every backend.

## Table of contents

- [Why mcp-agents?](#why-mcp-agents)
- [Quickstart](#quickstart)
  - [Claude Code calls Codex](#claude-code-calls-codex)
  - [Codex calls Claude Code](#codex-calls-claude-code)
  - [Codex calls Google Gemini](#codex-calls-google-gemini)
- [Transport modes](#transport-modes)
  - [Rolling upgrades for Codex and Gemini](#rolling-upgrades-for-codex-and-gemini)
- [Providers](#providers)
- [Client configuration](#client-configuration)
- [Provider reference](#provider-reference)
  - [Daybreak Blue for authorized defensive work](#daybreak-blue-for-authorized-defensive-work)
- [Development](#development)
- [How it works](#how-it-works)
- [License](#license)

## Why mcp-agents?

- **Claude ↔ Codex, both ways.** Ask the other agent to implement, review,
  investigate, or challenge a plan without leaving your current client.
- **One MCP integration pattern.** Install one executable and select the agent
  behind each server entry with `--provider`.
- **Long-running work without wishful thinking.** Claude reviews and Codex turns
  have background jobs, bounded result paging, cancellation, and privacy-safe
  progress.
- **Codex App Server integration.** The bridge exposes a focused set of MCP
  tools and manages the App Server connection for each workspace.
- **Durable Codex sessions.** Threads, goals, recovery state, leases, and
  liveness survive clean bridge reconnects.
- **Optional remote browser access.** The browser provider can proxy Chrome
  DevTools MCP through an operator-owned, fail-closed browser lease.

## Quickstart

🚀 Install the bridge once, then configure either or both directions.

### Prerequisites

- **Node.js 26 or newer**
- For Claude Code → Codex, install the latest
  [Codex CLI](https://github.com/openai/codex), authenticate it and make it
  available on Claude Code's `PATH`.
- For Codex → Claude Code, install
  [Claude Code](https://docs.anthropic.com/en/docs/claude-code), authenticate
  it and make it available on Codex's `PATH`.
- For Google Gemini, install [Antigravity CLI](https://antigravity.google/docs/cli/reference/),
  sign in with `agy login` and check available model IDs with `agy models`.
- For the browser provider, run the latest Google Chrome on the browser host.

Only configured providers need their corresponding CLI. The browser provider
has separate lease-helper requirements described in its
[advanced reference](#browser-advanced-remote-chrome-pass-through).

### Install with Mise (recommended)

Add `mcp-agents` to the project's `.tool-versions`:

```text
npm:mcp-agents            latest
```

Then install it through the project's normal Mise setup:

```bash
mise install
mcp-agents --version
```

This keeps the installation and update policy in the project while MCP clients
still launch the direct `mcp-agents` executable. The `latest` value
intentionally tracks the newest published release.

Make sure the MCP client inherits the activated Mise `PATH`. If a GUI client
cannot resolve the shim, use the absolute path reported by
`command -v mcp-agents`.

### Claude Code calls Codex

Add `mcp-agents` to the project's `.mcp.json`:

```json
{
  "mcpServers": {
    "codex": {
      "command": "mcp-agents",
      "args": ["--provider", "codex"],
      "timeout": 7500000
    }
  }
}
```

Restart Claude Code, then verify the server is connected:

```bash
claude mcp list
```

Ask Claude to use Codex for a task, for example:

> Ask Codex to review this implementation plan and identify the riskiest
> assumption.

The `codex` tool starts a durable thread. Its returned `threadId` can be used
with `codex-reply` for follow-up work.

### Codex calls Claude Code

Add the Claude provider to `~/.codex/config.toml`:

```toml
[mcp_servers.claude-code]
command = "mcp-agents"
args = ["--provider", "claude"]
tool_timeout_sec = 7500
```

Restart Codex, then verify the server is listed:

```bash
codex mcp list
```

Ask Codex for an independent Claude review, for example:

> Ask Claude for a second opinion on this diff. Focus on correctness and
> regressions.

For substantial reviews, Codex should use `claude-start` →
`claude-status` → `claude-result`. For short requests, call `claude_code` with
just the prompt. Omit `timeout_ms` to use the two-hour default.
To [restrict Claude models](#restricting-claude-models), add a filter to
`args`, for example `["--provider", "claude", "--claude-deny-models", "fable"]`.

This quickstart uses the default client-managed stdio transport. The optional
[shared HTTP mode](#shared-http-daemon) avoids one bridge process per client.

### Codex calls Google Gemini

Add the Gemini provider to `~/.codex/config.toml` and restart Codex.

```toml
[mcp_servers.gemini]
command = "mcp-agents"
args = ["--provider", "gemini"]
tool_timeout_sec = 7500
```

Ask Codex to call `gemini` with the prompt `/model` to check the selected
model. The default is Gemini Neon (High).

## Transport modes

Both modes expose the same MCP tools. The difference is process ownership and
lifetime.

| Mode | Process lifecycle | Trade-off |
| --- | --- | --- |
| Client-managed stdio (default) | Each MCP client starts and stops its own provider process. | No service setup; every concurrent connection pays its own process, memory, and startup cost. |
| Shared HTTP daemon (optional) | The operator keeps one provider daemon running and clients connect to `http://127.0.0.1:<port>/mcp`. | Faster reconnects and fewer adapter processes; requires service and local-auth configuration. |

Stdio uses
[JSON-RPC over stdio](https://modelcontextprotocol.io/docs/concepts/transports#stdio).
Because the protocol era is chosen by the opening exchange, the bridge logs
twice to stderr: `[mcp-agents] listening (provider: <name>, awaiting protocol
era)` once the transport accepts input, then `[mcp-agents] ready (provider:
<name>, era=<era>)` once an era is pinned. The `codex` provider
logs the same pair as `[mcp-agents] Codex MCP adapter listening` and
`[mcp-agents] Codex MCP adapter ready`. Wait for the listening line, not the
ready line, to know the bridge accepts traffic. stdout remains MCP-only.

Every provider first logs `[mcp-agents] starting (mcp_agents=<version>,
provider=<name>, transport=<stdio|http>, node=<version>)`, and the Codex ready
line carries `mcp_agents=` and `codex=`. The `claude` and `gemini` providers
run `claude --version` / `agy --version` once in the background and log
`[mcp-agents] provider CLI version (<claude|agy>=<x.y.z>)`. On failure the
probe reports `unknown` with a reason within four seconds (a three-second
timeout plus a one-second grace). Only supervised Gemini workers wait for
this check to pass before accepting traffic. The `codex` provider also
logs one `[mcp-agents] Codex turn started (tool=…, thread=…, reported_by=…,
requested_model=…, reported_model=…, model_status=…, requested_effort=…,
reported_effort=…, effort_status=…)` line for every turn it starts, prefixed
`WARNING:` when Codex reports a different model or effort than requested, and
`[mcp-agents] WARNING: Codex rerouted the model (…)` when Codex reroutes the
model of such a turn. Turns Codex starts on its own, such as goal
continuations, are not logged.
Use the Quickstart configuration above if you prefer this mode.

### Shared HTTP daemon

HTTP is additive and opt-in. Each daemon serves one of the `codex`, `claude`,
or `gemini` providers. Use a separate port and service for each additional
provider. The `browser` provider supports stdio only.

Test the Codex daemon in a terminal first:

```bash
mcp-agents --provider codex --transport http --http-port 8765
```

It listens only on loopback at `http://127.0.0.1:8765/mcp` and creates a
private bearer-token file. Point Claude Code at it with:

```json
{
  "mcpServers": {
    "codex": {
      "type": "http",
      "url": "http://127.0.0.1:8765/mcp",
      "headers": {
        "X-Mcp-Agents-Project-Root": "${PWD}"
      },
      "headersHelper": "/absolute/path/to/mcp-agents http-auth-headers",
      "timeout": 7500000
    }
  }
}
```

Use the same `mcp-agents` installation for the daemon and `headersHelper`.
Claude Code runs the helper on every connection; it reads the token file and
returns the `Authorization` header without storing the token in `.mcp.json`.
The project-root header is required by the Codex provider so one daemon can
isolate and pool runtimes by canonical project path.

The root is also a boundary: a Codex call, reply, or review whose workspace
resolves outside it is refused with `codex_workspace_outside_project`. Request
bodies over 10 MiB, the same limit as a stdio frame, are refused with `413`. A
blocking `claude` or `gemini` call is canceled, and its CLI process group
killed, when its client disconnects. An idle runtime is reaped only after every
finished background job has been read with `codex-status` or `codex-result`, or
has passed its one-hour retention. `--http-runtime-idle-timeout 0` disables
idle reaping. A rollout can still release an inactive runtime.

<a id="rolling-upgrades-for-the-codex-http-daemon"></a>

#### Rolling upgrades for Codex and Gemini

On POSIX, add `--http-supervisor` to the service command for each Codex or
Gemini daemon. An existing daemon needs **one restart** to switch modes.
Let running calls finish and collect outstanding Codex results
before that restart.

```bash
mcp-agents --provider codex --transport http --http-port 8765 --http-supervisor
mcp-agents --provider gemini --transport http --http-port 8767 --http-supervisor
```

For subsequent upgrades, open a second terminal under the same account.
With `npm:mcp-agents` set to `latest`, start by updating just the bridge.

```bash
mise up npm:mcp-agents
```

If you normally update **all configured tools**, use this command instead.
It clears the cached mcp-agents version list and shared npm metadata so
Mise can pick up a freshly published release.

```bash
mise cache clear npm:mcp-agents npm-meta && mise up
```

After either update succeeds, switch each daemon and check progress.
Both commands identify the daemon by port alone.

```bash
mcp-agents http-rollout --http-port 8765
mcp-agents http-rollout-status --http-port 8765
mcp-agents http-rollout --http-port 8767
mcp-agents http-rollout-status --http-port 8767
```

The supervisor keeps the URL, bearer token and port. The rollout command
selects the package it runs from. The new worker must pass an authenticated
MCP `initialize` and a CLI version check in the daemon's environment
(`codex --version` on a scratch project or `agy --version` for Gemini).
These checks do not run a model turn or verify provider login. A failed
check leaves the default worker unchanged. The control socket is private
to the local account and separate from the MCP endpoint. Requests are
never replayed.

**Gemini** sends every new request to the default worker. Clients need no
`X-Mcp-Agents-Project-Root` header. Each earlier worker finishes its own
requests and stops, even across several upgrades. Only the usual call
timeouts apply. Both commands show the default version and the number of
open requests on each older worker, for example
`{"version":"0.62.0","draining":[{"version":"0.61.0","requests":2}]}`.
Once those requests finish, `draining` is empty.

**Codex** reports the number of checkouts (`projects`) remaining on each
draining worker. New checkouts use the default immediately. Connections
to the same canonical project directory, including symlinks, stay together.
Active requests, native work, pending interactions and unread job outcomes
keep that checkout on its worker. Read completed results with
`codex-result` or wait for retention to expire. Once the worker releases
the runtime, the next request goes to the default version. A draining worker
stops when it releases its last checkout.

Use a stable executable path for services and helpers. The supervisor reuses
its original Node executable, flags and environment. If `mise up` also
upgrades Node or the provider CLI, schedule a quiet restart to pick up
those changes. The same applies to upgrades of the supervisor itself.

If a worker crashes, its in-memory jobs are lost. Check `http-rollout-status`
and run `http-rollout` if there is no default worker. Check any interrupted
operation's outcome before submitting it again.

#### Running as a service

Service managers do not load interactive shell initialization. The examples
below use the absolute path from `command -v mise` and a working directory
whose `.tool-versions` contains `mcp-agents` and its provider CLI. Without
Mise, invoke the absolute `mcp-agents` path directly and set `PATH` for Node.js
and the provider CLI in the service definition.

<details>
<summary>Linux: systemd user service</summary>

Create `~/.config/systemd/user/mcp-agents-codex.service`:

```ini
[Unit]
Description=mcp-agents Codex HTTP daemon

[Service]
Type=simple
WorkingDirectory=/absolute/path/to/project-with-tool-versions
ExecStart=/absolute/path/to/mise exec -- mcp-agents --provider codex --transport http --http-port 8765
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
```

Enable it for the current user:

```bash
systemctl --user daemon-reload
systemctl --user enable --now mcp-agents-codex.service
systemctl --user status mcp-agents-codex.service
```

The user service starts at login. To start it at boot and keep it running after
logout, additionally enable lingering with `loginctl enable-linger "$USER"`
(some distributions require `sudo`). Read logs with
`journalctl --user -u mcp-agents-codex.service`.

</details>

<details>
<summary>macOS: launchd user service</summary>

Create `~/Library/LaunchAgents/dev.mcp-agents.codex.plist`, replacing every
absolute path:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>dev.mcp-agents.codex</string>
  <key>ProgramArguments</key>
  <array>
    <string>/absolute/path/to/mise</string>
    <string>exec</string>
    <string>--</string>
    <string>mcp-agents</string>
    <string>--provider</string>
    <string>codex</string>
    <string>--transport</string>
    <string>http</string>
    <string>--http-port</string>
    <string>8765</string>
  </array>
  <key>WorkingDirectory</key>
  <string>/absolute/path/to/project-with-tool-versions</string>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
</dict>
</plist>
```

Load and inspect the service:

```bash
launchctl bootstrap "gui/$(id -u)" \
  "$HOME/Library/LaunchAgents/dev.mcp-agents.codex.plist"
launchctl print "gui/$(id -u)/dev.mcp-agents.codex"
```

A LaunchAgent starts at login and stays running for that user's session.

</details>

### Forwarding request headers to the model gateway

With `--provider codex --transport http`, `--forward-headers <patterns>` (or
`MCP_AGENTS_FORWARD_HEADERS`) copies selected headers of each incoming MCP
request onto the model requests of the Codex thread that call loads. A gateway
between Codex and the model can then attribute traffic to the calling client.
It is off by default. A CLI value, even an empty one, overrides the
environment variable.

`<patterns>` is comma-separated. An entry is an exact header name or a prefix
ending in `*`, matched case-insensitively. Names use letters, digits and `-`,
are at most 64 characters (not counting a final `*`), and a prefix needs at least three characters before
the `*`. Two layers refuse credential and protocol headers:

- At startup the server refuses an entry whose own text contains a credential
  word (`auth`, `key`, `token`, `secret`, `cookie`, `passw`, `credential`,
  `bearer`, `signature`), or that is, or is a prefix of, a reserved name or
  prefix: `host`, `connection`, `keep-alive`, `transfer-encoding`, `te`,
  `upgrade`, `user-agent`, `originator`, `forwarded`, `via`, `x-real-ip`,
  `expect`, `trailer`, and the prefixes `x-mcp-agents-`, `mcp-`, `content-`,
  `accept`, `openai-`, `chatgpt-`, `proxy-`, `x-codex-`, `x-openai-`, `x-oai-`
  and `x-forwarded-`. Startup cannot catch every prefix: `X-Example-*` is accepted
  even though it could match `X-Example-Api-Key`.
- On every request the server drops a matching header whose name contains a
  credential word, is reserved, or is longer than 64 characters.

A forwarded header is dropped when its name matches a key of the provider's
`http_headers` or `env_http_headers` in `config.toml`, so a client never sets
or overrides a header you configured. This holds even where Codex would send
nothing for that name: the bridge does not mirror `http_headers`, and Codex
skips an `env_http_headers` entry whose variable is unset. In those cases no
header of that name is sent.

Per call, at most 16 headers are sent. Names dropped for the provider reason
above use no slot; when more than 16 remain, the first 16 in alphabetical
order by lowercase name are kept. Empty values, values over 256
characters and values with a tab, a control character or a non-ASCII character
inside are dropped. A header repeated in the request arrives joined with `, `. Values
are never logged and never written to bridge state files.

The values come from the caller, and every client of the daemon shares one
bearer token. Treat forwarded headers as attribution, not authentication. Do
not forward a gateway vendor's whole prefix (the headers it reads for
routing, caching or upstream selection); list exact names or a dedicated
attribution prefix.

Codex does not persist forwarded headers, and applies them only when it loads
the thread:

- `codex`, `codex-start` and `codex-thread-fork` pass the headers of their call.
  The bridge releases a fork at once, so the first call that loads it decides
  its headers.
- `codex-reply`, `codex-reply-start`, `codex-review`, `codex-review-start`,
  `codex-goal-set` and `codex-thread-read` pass their own headers on the resume
  they trigger. That resume loads the thread only if Codex does not still have
  it loaded (the bridge releases idle threads, and a daemon restart unloads all
  of them).
- A thread Codex still has loaded keeps the headers of whichever call loaded it,
  including for a reply from another client. A reload by a call without
  matching headers sends none. Threads started with `allow_subagents`, and forks
  of them, stay loaded and keep the headers of the call that created them.

The option needs a custom `model_provider` in your Codex `config.toml` (see the
provider mirroring in the `codex` reference). Without one, and with the stdio
transport or another provider, the option is accepted and inert, and the server
logs one line saying why. With a custom provider, each project runtime logs
the patterns once, when its Codex child first starts.

```bash
mcp-agents --provider codex --transport http --http-port 8765 \
  --forward-headers 'X-Example-*,X-Trace-Id'
```

```json
{
  "mcpServers": {
    "codex": {
      "type": "http",
      "url": "http://127.0.0.1:8765/mcp",
      "headers": {
        "X-Mcp-Agents-Project-Root": "${PWD}",
        "X-Example-Team": "platform",
        "X-Example-Job": "nightly-review"
      },
      "headersHelper": "/absolute/path/to/mcp-agents http-auth-headers",
      "timeout": 7500000
    }
  }
}
```

With a provider such as `base_url = "https://llm-gateway.example.com/v1"`, the
gateway receives `x-example-team: platform` and `x-example-job: nightly-review`
on the thread's model requests.

## Providers

### Primary providers

| Provider | Best for | Under the hood | State model |
| --- | --- | --- | --- |
| `codex` | Implementation, reviews, steering, goals, and resumable sessions | Wrapper-owned MCP adapter over `codex app-server --stdio` | Durable threads and native goals |
| `claude` | One-shot help and independent read-only reviews | Claude Code CLI at `xhigh` effort, with Opus 5.6 by default and optional Opus 5.5, Sonnet 5.5 or Fable 5.2 | Blocking calls and connection-local review jobs |

### Also supported

| Provider | What it does | Under the hood |
| --- | --- | --- |
| `gemini` | Runs a Google Gemini prompt with Neon (High) by default | `agy --sandbox --model <model> -p <prompt>` |
| `browser` | Proxies Chrome DevTools MCP to an operator-leased remote browser | `chrome-devtools-mcp --browserUrl <leased-loopback-CDP-url>` |

The browser provider is an advanced operational capability, not part of the
normal Claude ↔ Codex setup.

## Client configuration

### Mise, npm, or npx

The [Mise installation](#install-with-mise-recommended) is recommended. It
keeps the shared tool and its update policy in `.tool-versions` without adding a
Mise wrapper to every MCP process launch. If you do not use Mise,
`npm install -g mcp-agents` works just as well at runtime and launches the same
executable.

<details>
<summary>Global npm alternative</summary>

```bash
npm install -g mcp-agents
```

Continue to configure clients with `"command": "mcp-agents"`. Add the npm
install to the project setup script so new developers receive it automatically.

</details>

<details>
<summary>Zero-install npx alternative</summary>

```json
{
  "mcpServers": {
    "codex": {
      "command": "npx",
      "args": ["-y", "mcp-agents", "--provider", "codex"],
      "timeout": 7500000
    }
  }
}
```

`npx` only affects startup; connected tool-call behavior is identical. Every
launch and reconnect still resolves the package through npm, with no offline
fallback. Slow networks, registry failures, or stale cache state such as
`ETARGET` can therefore remove the tools for that session. Pinning
`mcp-agents@x.y.z` prevents `@latest` from changing unexpectedly but does not
remove the launch-time registry dependency.

</details>

### Claude Code configuration

The [quickstart](#claude-code-calls-codex) is the recommended project
configuration. To override Codex defaults at server startup:

```json
{
  "mcpServers": {
    "codex": {
      "command": "mcp-agents",
      "args": [
        "--provider",
        "codex",
        "--model",
        "gpt-6.3-astra",
        "--model_reasoning_effort",
        "xhigh",
        "--codex-workspace-network=false"
      ],
      "timeout": 7500000
    }
  }
}
```

Every initial `codex` call may select `gpt-6.3-astra` or `gpt-5.6-terra` and
`medium`, `high`, `xhigh`, or `max`. Omitted selectors use the server defaults;
replies inherit the thread's model, effort, sandbox, and subagent policy. Other
models, raw `config`, and per-call approval-policy arguments are rejected before
Codex runs. Add `"--goal", "<text>"` to the server args to provide a default
native durable objective.

Claude Code interprets the per-server `timeout` in milliseconds as a hard
wall-clock cap; progress does not extend it. Keep it above the wrapper's
`--timeout`, which defaults to 7,200 seconds for Codex, including response
headroom. A project `.mcp.json` entry can override a user-level entry of the
same name, so configure the timeout on the project entry.

### OpenAI Codex configuration

The [quickstart](#codex-calls-claude-code) is enough for blocking Claude calls.
For frictionless background reviews, explicitly approve the connection-local
review tools:

```toml
[mcp_servers.claude-code]
command = "mcp-agents"
args = ["--provider", "claude"]
tool_timeout_sec = 7500

[mcp_servers.claude-code.tools.claude-start]
approval_mode = "approve"

[mcp_servers.claude-code.tools.claude-status]
approval_mode = "approve"

[mcp_servers.claude-code.tools.claude-result]
approval_mode = "approve"

[mcp_servers.claude-code.tools.claude-cancel]
approval_mode = "approve"
```

Claude, Gemini and Codex calls and background jobs default to two hours.
Set `tool_timeout_sec = 7500` on each MCP server in Codex to allow five
extra minutes for the response. Background jobs return immediately with a
job ID. Each `claude-status` poll lasts at most 60 seconds.

### Run from a source checkout

For a personal bridge launched directly from a checkout:

```json
{
  "mcpServers": {
    "codex": {
      "type": "stdio",
      "command": "node",
      "args": [
        "/absolute/path/to/mcp-agents/server.js",
        "--provider",
        "codex",
        "--codex_idle_timeout",
        "0"
      ],
      "env": {},
      "timeout": 7500000
    }
  }
}
```

Bare `node` resolves against the MCP client's `PATH`. If the client does not
initialize nvm, fnm, asdf, or another version manager, use the absolute Node path
reported by `command -v node`.

## Provider reference

### `codex`: App Server-backed MCP

The default provider requires the latest Codex CLI. It communicates with
`codex app-server` over stdio using JSONL. OpenAI labels App Server
experimental and unsupported for production workloads. The bridge keeps the
App Server protocol private and exposes its own MCP tools to clients.

The outer MCP connection owns initialization, discovery, validation, progress,
jobs, and results. The bridge starts App Server only when needed.

`initialize`, `tools/list`, `ping`, and wrapper-local status tools do not depend
on a healthy Codex child. If a child exits, a later safe operation starts a new
generation against the same durable sessions. A dispatched turn is reported as
`codex_outcome_unknown` and is never replayed automatically because it may
already have changed the workspace.

App Server frames are capped at 10 MiB. The bridge requests only metadata when
resuming or forking a thread because its full history can exceed that cap.
An oversized response fails only the corresponding request or turn.
Progress-only frames are dropped, and an approval request over the cap
is refused, which interrupts its turn. Only a frame that cannot be attributed
safely, or the answer to a dispatched mutation, still restarts the child.

#### Daybreak Blue for authorized defensive work

For tasks such as verifying an approved fix against a documented requirement,
add a **separate** MCP server alongside your regular Codex entry. The flag
selects a dedicated tool set for the whole process. Regular Codex calls keep
their existing model, tools and initialization.

```json
{
  "mcpServers": {
    "daybreak": {
      "command": "mcp-agents",
      "args": ["--provider", "codex", "--codex-daybreak"],
      "timeout": 7500000
    }
  }
}
```

Use Codex CLI 0.179.0 or later with the built-in OpenAI provider and
[Daybreak Blue access](https://help.openai.com/en/articles/20001607-using-daybreak-in-codex-cli).
The server defaults to `gpt-6-sol`. An operator can select another eligible
model with `--model`. For HTTP, use a separate listener and port.

Call `codex-daybreak` to wait for the answer or `codex-daybreak-start` to
get a job ID for `codex-status` and `codex-result`. Both accept the same
arguments. Only `model_reasoning_effort` is optional.

```json
{
  "cwd": "/absolute/path/to/your/project",
  "prompt": "Verify that the approved logging change removes personal data from the examples in our redaction policy.",
  "model_reasoning_effort": "high"
}
```

Each call starts a fresh, ephemeral thread with the read-only sandbox and
`approval_policy=never`. Its thread ID is for correlation only. Replies,
forks, goals, native reviews and subagent opt-ins are unavailable. Job controls,
interaction tools and `codex-peek` remain available. The read-only sandbox
governs local commands. Review any external MCP tools configured by the
operator or trusted project separately.

Only this mode enables the experimental App Server capability required for
Blue. It checks the signed-in model catalog before starting a thread, then
checks the resolved session settings before sending the prompt. An ineligible
model or incompatible session returns `codex_daybreak_unavailable`. The bridge
never falls back to another program or retries a refusal. OpenAI still
decides access for each turn. In `structuredContent.modelSettings`,
`cyberAccessProgram.requested` is `daybreakBlue` and its status is
`unreported` because App Server does not confirm the applied program.

<details>
<summary>Tool contracts and curated tools</summary>

#### Core calls

| Tool | Purpose |
| --- | --- |
| `codex` | Start a thread and block until its turn completes |
| `codex-reply` | Resume a durable thread and block for the next turn |
| `codex-start`, `codex-reply-start` | Start the equivalent work as a connection-local background job |
| `codex-status`, `codex-commentary`, `codex-result`, `codex-cancel` | Poll, read, collect, or cancel a job |
| `codex-peek` | Read content-free liveness for turns owned by this bridge |

`codex` accepts:

| Parameter | Type | Required | Description |
| --- | --- | --- | --- |
| `prompt` | string | yes | Initial user prompt |
| `cwd` | absolute path | yes | Working directory |
| `sandbox` | string | yes | `read-only`, `workspace-write`, or `danger-full-access` |
| `model` | string | no | `gpt-6.3-astra` or `gpt-5.6-terra` |
| `model_reasoning_effort` | string | no | `medium`, `high`, `xhigh`, or `max` |
| `allow_subagents` | boolean | no | Enable native in-process Codex subagents for this thread; default `false` |
| `ephemeral` | boolean | no | Keep the thread in memory only; default `false` |
| `project_mcp_servers` | boolean | no | `false` starts the thread without the MCP servers from the project's `.codex/config.toml`; default `true` |
| `project_hooks` | boolean | no | `true` runs the project's Codex hooks that you approved with `/hooks`; default `false` |
| `goal` | string | no | Set the native durable objective; `""` suppresses the server default |

`codex-reply` requires `prompt` and a nonblank `threadId`. It may accept `goal`
to replace or clear the native thread goal. Model, effort, sandbox, and subagent
policy are inherited. Both schemas set `additionalProperties: false`; raw App
Server config, instructions, provider selection, and per-call approval policy
remain unavailable.

An `ephemeral` thread is never stored. It cannot be continued with
`codex-reply`, and Codex refuses a goal on it. If the server has a default
goal, pass `goal: ""`.

With `project_mcp_servers: false`, project instructions and rules still load;
project hooks run only with `project_hooks: true`. The bridge returns `codex_project_mcp_servers_not_disabled` and starts no
turn if Codex does not report its config layers or if managed configuration
keeps a server enabled. The setting is stored with the thread, so replies and
reviews leave the servers out too, also after a bridge restart. If the stored
setting is unreadable, the bridge refuses to load the thread. Such a thread
cannot be forked or reviewed with `delivery: "detached"`, because the copy could
lose the setting.

Codex runs a project hook only after you approved it with `/hooks`, and by
default the bridge does not pass your approvals on, so no project hook runs.
With `project_hooks: true` it hands Codex the project hook entries under
`[hooks.state]` in your own `config.toml`, unchanged and for this thread only.
It never approves a hook, and your own hooks and plugin hooks stay off. In a
linked Git worktree Codex uses the hooks and approvals of the main checkout.

Before the turn starts, the bridge asks Codex which project hooks the thread
runs with. It returns `codex_project_hooks_not_active` and starts no turn if a
hook is new or has changed since you approved it, if Codex could not load one,
or if Codex reports none, for example because you have not trusted the project.
A hook you turned off is no error: it stays off and is reported with
`active: false`.

The setting is stored with the thread. Every reply and review reads your
approvals again and repeats the check, also after a bridge restart. So does
`codex-thread-read` when it has to load the thread. Such a thread cannot be
forked or reviewed with `delivery: "detached"`.

Codex continues an active goal as soon as it loads a thread, before the bridge
can check the hooks. So the bridge pauses the goal and makes it active again
once Codex has accepted the reply or review. If the call fails, the goal can
stay paused, and the error message says so.

A thread that is still loaded keeps its hooks as they were. If you have changed
your approvals or the project's hook files since then, the bridge refuses the
call. Try again, or start a new thread if this one was started with
`allow_subagents: true`, because such a thread stays loaded.

With `ephemeral: true` or `project_mcp_servers: false`, the bridge compares
Codex's answer with the request before it sends the prompt: working directory,
sandbox, approval policy, ephemeral setting and model. A different or missing
value returns `codex_settings_mismatch` and starts no turn.

Run results report which model and reasoning effort were requested and which
Codex reported, in `structuredContent.modelSettings`:

```json
{
  "reportedBy": "thread_start",
  "model": { "requested": "gpt-6.3-astra", "reported": "gpt-6.3-astra", "status": "confirmed" },
  "reasoningEffort": { "requested": "max", "reported": "max", "status": "confirmed" }
}
```

| `status` | Meaning |
| --- | --- |
| `confirmed` | Codex reported exactly the requested value |
| `mismatch` | Codex reported a different value; the call still succeeds, except for a model difference with `ephemeral` or `project_mcp_servers: false` |
| `unreported` | Codex reported nothing for this field |
| `inherited` | Nothing was requested (`codex-reply`, `codex-review`); `reported` is what Codex resumed with |
| `rerouted` | Codex rerouted the model during the turn; the effort is no longer known |

`reportedBy` names the Codex answer behind `reported`: `thread_start`,
`thread_resume`, `review_source_thread` (Codex reports nothing for a review
itself, so this is its source thread), or `model_rerouted`. The read-back is
Codex's session configuration, not per-turn execution telemetry. The same
object appears on `codex-start`, `codex-status`, and a finished job's
`codex-result`, and on the error result of a turn that started and then
failed, except an authentication failure.

`codex` and `codex-start` also report the new thread as Codex answered it, in
`structuredContent.session`:

```json
{
  "provider": "codex",
  "id": "019b…",
  "cwd": "/Users/me/project",
  "sandbox": "read-only",
  "approvalPolicy": "never",
  "ephemeral": false,
  "projectHooks": [{ "event": "preToolUse", "matcher": "Bash", "active": true }]
}
```

`projectHooks` lists the project's hooks as Codex reported them, and is `null`
without `project_hooks: true`. A value Codex did not report is `null`. The object is on the blocking result, on
the start, status and result answers of a job, and on any error after the
thread was started.

#### Curated App Server tools

| Tool | Required arguments | Purpose |
| --- | --- | --- |
| `codex-steer` | `threadId`, `prompt` | Add input to the active turn with the wrapper-supplied native turn precondition |
| `codex-goal-set` | `threadId` plus one of `objective`, `status`, `tokenBudget` | Create or update the native durable goal |
| `codex-goal-get`, `codex-goal-clear` | `threadId` | Read counters or clear the goal |
| `codex-review`, `codex-review-start` | `threadId`, `target` | Run a native inline or detached review, blocking or as a job |
| `codex-thread-list` | — | List active or archived durable threads with cursor pagination; rows include prompt previews |
| `codex-thread-read` | `threadId` | Read sanitized metadata and optionally bounded turn history |
| `codex-thread-fork` | `threadId` | Fork all history or through `lastTurnId` |
| `codex-thread-archive`, `codex-thread-unarchive` | `threadId` | Move a thread into or out of the archive |
| `codex-interactions` | — | List unresolved approvals or structured questions |
| `codex-interaction-resolve` | `interactionId` | Resolve with one decision or a set of question answers |

Review targets are closed objects:

```text
{"type":"uncommittedChanges"}
{"type":"baseBranch","branch":"main"}
{"type":"commit","sha":"...","title":"..."}
{"type":"custom","instructions":"..."}
```

Delivery is `inline` by default or `detached`. Thread reads and listings are
bounded to 100 records per call.
`codex-thread-read` pages history through Codex, oldest turn first, with each
turn's request and final answer, and its `cursor` is opaque. A page too large
for one result is shrunk; a single turn too large on its own is skipped and
flagged `historyTruncated`. Threads with unpaginated history are read in place.
Reading an idle paginated thread briefly loads it under its thread lease.
During the read, replies, reviews, goal tools, forks and archiving on that
thread return `codex_thread_busy`, even on the same bridge. The read itself
returns `codex_thread_busy` while another operation holds the lease.
Restore an archived paginated thread with `codex-thread-unarchive` to read its
history. A listing's `preview` is usually the first user message, so treat
thread-list output as conversation content. Returned history
is otherwise sanitized; the bridge does not expose raw App Server frames,
hidden reasoning, config, arbitrary filesystem operations, or private native
request IDs. Thread metadata carries Codex's configured `model` and
`reasoningEffort` when the installed Codex reports them: current or
last-persisted configuration, not per-turn telemetry.

</details>

<details>
<summary>Durable state and recovery</summary>

Each startup working directory gets a project namespace beneath:

```text
${XDG_STATE_HOME:-$HOME/.local/state}/mcp-agents/codex/
  projects/<sha256-of-canonical-startup-cwd>/v1/
```

The durable allowlist contains sessions, archived sessions, Codex's native
thread-writer locks, the native goal store, wrapper operation leases, retention
metadata, content-free bridge sidecars, and `thread-restrictions/`, which names
the threads started with `project_mcp_servers: false` or `project_hooks: true`. General App Server SQLite state,
logs, config, cache, and auth snapshots remain in private per-generation homes
and are removed after the child exits.

App Server initialization gets a 300,000-millisecond budget by default so a
generation can build its private thread index from a large durable session
history. `MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS` is measured in milliseconds;
an unset or blank value uses the default, while an invalid value logs a warning
and also uses the default. Zero clamps to one millisecond and does not disable
the timeout. Initialization must succeed before retention starts. If indexing
exceeds the budget, raise the environment value. The first App-backed Codex
tool call's hard deadline includes this lazy initialization and setup time.

Bare `codex app-server` defaults `--session-source` to `vscode`. User-facing
thread listing requests `vscode`, `appServer`, and `subAgentReview` with
`useStateDbOnly`, preserving explicitly MCP-labelled sessions while avoiding
another session-file scan after initialization. Each bridge therefore reads the
index snapshot built for its current App Server generation. Threads created,
resumed, archived, or unarchived by a sibling bridge appear after this child
reconnects or restarts. App Server also returns an empty state-only page when
its private state database is unavailable, so an empty `codex-thread-list`
result does not prove the durable history is empty. The wrapper does not rescan
session files in that case; restart the bridge to build a fresh private index.

| Setting | Default | Environment |
| --- | --- | --- |
| `--codex-state-root <path>` | XDG state path above | `MCP_AGENTS_CODEX_STATE_ROOT` |
| `--codex-session-retention-days <days>` | `30` for eligible `appServer` / `subAgentReview` sessions; `0` disables expiry | `MCP_AGENTS_CODEX_SESSION_RETENTION_DAYS` |
| App Server initialization | `300000` ms; blank uses the default; invalid warns and uses the default; `0` clamps to `1` ms | `MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS` |
| Progress detail | `detailed`; `minimal` keeps content-free command and file-change wording; blank uses the default; invalid warns and uses the default | `MCP_AGENTS_CODEX_PROGRESS` |
| `--model <model>` | `gpt-6.3-astra` | — |
| [`--codex-daybreak`](#daybreak-blue-for-authorized-defensive-work) | Off. Dedicated Blue mode defaults to `gpt-6-sol` | — |
| `--model_reasoning_effort <effort>` | `xhigh` | — |
| `--codex-workspace-network=true\|false` | `true` | `MCP_AGENTS_CODEX_WORKSPACE_NETWORK_ACCESS` |
| `--codex-mcp-servers <names>` | none; comma-separated names of remote MCP servers to copy into isolated sessions ([details](#codex-app-server-backed-mcp)) | `MCP_AGENTS_CODEX_MCP_SERVERS` |
| `--codex-plugins <ids>` | none; comma-separated `plugin@marketplace` ids of installed Codex plugins whose remote MCP servers are lifted into isolated sessions; plugins stay off ([details](#operator-allowlist-of-codex-plugins)) | `MCP_AGENTS_CODEX_PLUGINS` |
| `--forward-headers <patterns>` | none; comma-separated header names or `Prefix-*` patterns copied from each HTTP call onto its Codex thread's model requests; HTTP transport and a custom `model_provider` only ([details](#forwarding-request-headers-to-the-model-gateway)) | `MCP_AGENTS_FORWARD_HEADERS` |
| `--codex_idle_timeout <seconds>` | `600`; `0` disables | — |
| `--codex_cancel_grace <seconds>` | `30` | `MCP_AGENTS_CODEX_CANCEL_GRACE_MS` |
| `--codex_status_interval <seconds>` | `30` | `MCP_AGENTS_CODEX_STATUS_INTERVAL_MS` |

A custom state root must be absolute and outside the served workspace.
Directories use mode `0700`, files use `0600`, and the process sets umask `0077`
before creating credential-bearing or durable state. Retention runs at startup
and daily, skips live or uncertain ownership, and removes only eligible inactive
thread state older than the configured window. Retention keeps its existing
`appServer` and `subAgentReview` source scope; ordinary `vscode` wrapper threads
remain ineligible because native deletion can also remove spawned descendants
and reverted history.

Multiple bridge processes may share the project store, but wrapper operations
take a per-thread lease and Codex keeps its native writer lock. A live or
uncertain competing owner returns `codex_thread_busy`. Stale wrapper leases are
recovered only after their owner PID is proven dead.

Bridge sidecars contain IDs, PIDs, generation, workspace, sandbox, timestamps,
rollout path, and lifecycle state—never prompts, commentary, model output, or
native request IDs. The lifecycle distinguishes `starting`, `active`,
`waiting_for_input`, `canceling`, `terminal_undelivered`, and
`outcome_unknown`.

Native goals use App Server's thread goal methods rather than prompt
conditioning. Goal status, token budget, usage, and elapsed time survive bridge
restarts. On POSIX, `mcp-agents` shares only Codex's current `goals_1.sqlite`,
`goals_1.sqlite-wal`, and `goals_1.sqlite-shm` files between otherwise isolated
App Server SQLite homes. If Codex changes the layout, `mcp-agents` must be
updated to preserve goals across bridge restarts. Durable native goals are
currently unsupported on Windows.

</details>

<details>
<summary>Isolation, approvals, and interactions</summary>

Each App Server generation receives an isolated `CODEX_HOME` and
`CODEX_SQLITE_HOME`. The bridge links only the durable native goal files into
the SQLite home, copies authentication and the model cache, writes a minimal
config, strips external MCP servers and unrelated preferences, and selectively
mirrors an explicit Fast-mode opt-in, project trust decisions, and the source
model provider.

Before starting each App Server generation, the bridge reads the source
`$CODEX_HOME/config.toml` (default: `~/.codex/config.toml`) and copies only
`projects.<path>.trust_level` entries into the private config. Both `trusted`
and `untrusted` decisions are preserved for all projects and worktrees; Codex
applies its own path matching. For example, an existing source entry such as
this now survives bridge restarts:

```toml
[projects."/absolute/path/to/project"]
trust_level = "trusted"
```

Source trust changes take effect in the next generation; restart the bridge
when idle to apply them immediately. Runtime trust changes are never written
back to the source config. A missing source config or absent trust decision
adds no trust. An unreadable or malformed source config, or invalid project
trust settings, refuses child startup with `codex_app_server_unavailable`;
MCP initialization and discovery remain available, and a later call retries
after the source is corrected. Error messages never include config values;
they may name a setting or the environment variable a provider reads.

Each generation also mirrors the source `model_provider` and that provider's
`[model_providers.<id>]` table, so a custom provider keeps working in the
bridge instead of falling back to the built-in `openai` provider. Only these
keys are copied: `name`, `base_url`, `env_key`, `env_key_instructions`,
`wire_api`, `query_params`, `env_http_headers`, `request_max_retries`,
`stream_max_retries`, `stream_idle_timeout_ms`, `requires_openai_auth`, and
`aws` (string `profile` and `region` only). `env_key` and the `env_http_headers`
values must be environment variable names; a value that is not refuses startup
with a redacted error. Every other key is never copied;
the bridge logs the skipped key names (never values) to stderr. A provider
with no `[model_providers.<id>]` table, such as the built-in `openai` or
`oss`, is mirrored as the `model_provider` line alone.

`base_url` and `query_params` are copied verbatim and must not hold
credentials: a `base_url` with userinfo, a query string, or a fragment is
refused. Codex error text can include the request URL and reaches the MCP
caller, so put keys in `env_key` or `env_http_headers` instead. A provider that authenticates
through `experimental_bearer_token`, an `auth` table, or an `http_headers`
entry whose name contains `auth`, `key`, `token`, or `secret` is refused with
the same `codex_app_server_unavailable` error, because the bridge does not
mirror those settings and Codex could use the copied `auth.json` login for
the provider's host when `requires_openai_auth = true`. Use `env_key` or
`env_http_headers`.

The variable named by `env_key` must be set in the bridge's own environment,
because the child inherits it; a missing variable fails each turn with
"Missing environment variable", and a key the provider rejects reports that
variable instead of `codex login`. The private config adds `env_key` and every
variable named in `env_http_headers` to `shell_environment_policy.exclude`, so
commands Codex runs do not see them by default; a trusted project's own
`shell_environment_policy` can replace that exclusion.

The bridge model (`--model`, the per-call `model`, or the default
`gpt-6.3-astra` when the call names none) must be one the provider serves.
Profiles (`profile = "x"`) and `openai_base_url` are not mirrored.

The minimal config strips the MCP servers of the user's own Codex config, unless
the operator names them in the allowlist described below. A
served project's `.codex/config.toml` is a separate layer: once Codex trusts the
project (through inherited trust or its native trust behavior),
that project's MCP servers and rules load for its threads, and every loaded
thread runs its own MCP server processes. Its hooks run only with
`project_hooks: true`. The bridge therefore releases
each thread whose work is finished; see
[Progress, cancellation, and jobs](#codex-app-server-backed-mcp).

#### Operator allowlist of user MCP servers

By default no server from your own `config.toml` reaches bridge threads. To make
one specific, safe remote MCP server available (for example a read-only design
reference service), name it with `--codex-mcp-servers <names>` or
`MCP_AGENTS_CODEX_MCP_SERVERS`. The value is a comma-separated list of server
names; surrounding whitespace is trimmed, and an empty or unset value keeps the
isolation exactly as before. The CLI flag wins over the environment variable
(an explicit empty flag turns the feature off). Each name must match
`[A-Za-z0-9_-]+`, appear once, and not be `codex_apps` (a name Codex treats
specially); an invalid setting is a startup error. The
setting applies to `--provider codex` only: the flag is rejected for
`claude`, `gemini`, and `browser`, and the environment variable
is ignored there. With `--transport http`, the allowlist applies to every
project root the daemon serves.

When any server is allowlisted (by either allowlist), the generated config also
sets the top-level `mcp_optional_startup_grace_ms`. Codex builds each turn's tool
catalog without optional MCP servers that are still connecting, waiting only
this grace period (default 1000 ms), so a freshly started thread otherwise lacks
the allowlisted tools on its first turn. The bridge writes `0` (wait for each
server's `startup_timeout_sec`, default 10 s) unless the source config sets its
own non-negative integer `mcp_optional_startup_grace_ms`, which is mirrored. A
negative, non-integer, or non-numeric source value refuses child startup
(`codex_app_server_unavailable`, value not echoed). The trade-off: a thread start
may wait up to the server's startup timeout when the server is slow or
unreachable. The server stays optional, so the thread then continues without it.
With no allowlisted server the key is not written and the source value is
ignored.

Each generation reads the top-level `[mcp_servers.<name>]` tables of the source
config (servers that an installed plugin declares are covered by the plugin allowlist below) and writes into the isolated
config only:

- `url`, which must be `https`, in canonical form (`new URL(url).href` equals
  the source string), with no user information, query string, or fragment. A
  query string is refused because a static key could ride in it. Literal
  loopback hosts (`localhost`, `*.localhost`, `127.0.0.0/8`, `0.0.0.0`, `::`,
  `::1`, and IPv4-mapped forms) are refused after WHATWG URL canonicalisation.
  Hostnames are not resolved, so a DNS name or `/etc/hosts` alias that resolves
  to loopback is not detected, and whether redirects are followed is Codex's
  HTTP client behavior. The re-entry barrier is that the HTTP daemon binds
  `127.0.0.1` and requires its bearer token, and the allowlist cannot forward
  any token because it refuses headers and `bearer_token_env_var`.
- `enabled_tools` and `tools.<tool>.approval_mode = "approve"`, derived from the
  source tools whose `approval_mode` is exactly `"approve"`, intersected with
  the source `enabled_tools` when present, minus the source `disabled_tools`.
  Bridge threads run with approval policy `never` by default and cannot ask, so
  they get only the tools you pre-approved.
- `startup_timeout_sec` and `tool_timeout_sec`, only when finite and positive.

Nothing else is copied: not `command`, `args`, `env`, `env_vars`, `cwd`,
`http_headers`, `env_http_headers`, `bearer_token_env_var`, `oauth`, `scopes`,
`default_tools_approval_mode`, or any other key. The bridge refuses child
startup with `codex_app_server_unavailable` (the message names only the server
and a fixed reason, never values) when a named server is missing from the
source config, is not a table or is disabled, has a `command` (stdio servers
would inherit the bridge environment, which can carry provider credentials), has
`http_headers`, `env_http_headers`, or `bearer_token_env_var` (static and
environment-sourced credentials are not forwarded), has a missing, invalid,
non-https, non-canonical, loopback, or credential-, query-, or
fragment-bearing `url`, or has no tools left after the
approve-only derivation.

Caveats on scope: the approve-only guarantee covers the user-level config the
bridge generates. A trusted project's own `.codex/config.toml` is a separate
layer that still loads per thread and could define the same server name with
wider tools or approvals and reuse the same keyring login. Codex's MCP resource
tools (`list_mcp_resources` / `read_mcp_resource`) may also not be limited by
`enabled_tools`.

Authentication works only through OAuth logins that Codex stores outside
`CODEX_HOME`, such as the OS keyring, or through unauthenticated servers. Codex
keys those credentials by server name plus URL, so the copied server keeps its
exact source name and URL; a different name with the same URL reports
`Not logged in`. OAuth credentials kept in a file
(`mcp_oauth_credentials_store = "file"`) live under the source `CODEX_HOME`,
are not copied, and do not work.

Example:

```sh
MCP_AGENTS_CODEX_MCP_SERVERS=mobbin mcp-agents
```

```toml
# ~/.codex/config.toml
[mcp_servers.mobbin]
url = "https://api.mobbin.com/mcp"

[mcp_servers.mobbin.tools.search_screens]
approval_mode = "approve"

[mcp_servers.mobbin.tools.get_screen]
approval_mode = "approve"
```

#### Operator allowlist of Codex plugins

By default no installed Codex plugin reaches bridge threads. To use the remote
MCP servers of one specific plugin, name its id (`<plugin>@<marketplace>`, as in
`codex plugin add mobbin@mobbin`) with `--codex-plugins <ids>` or
`MCP_AGENTS_CODEX_PLUGINS`. The value is a comma-separated list; surrounding
whitespace is trimmed, and an empty or unset value keeps the isolation exactly as
before. The CLI flag wins over the environment variable (an explicit empty flag
turns the feature off). Each id must match `^[A-Za-z0-9_-]+@[A-Za-z0-9_-]+$` (no
dots, so ids are safe path segments) and appear once; an invalid setting is a
startup error. The setting applies to `--provider codex` only, like the server
allowlist. With `--transport http`, the allowlist applies to every project root
the daemon serves.

Lifted plugin servers get the same `mcp_optional_startup_grace_ms` handling as
described under the server allowlist above.

**Plugins stay off.** `features.plugins` is always `false` in the generated
config (other config layers can still change it; see the caveats), and the isolated
config has no `[plugins]` or `[marketplaces]` table. Nothing is copied into the
isolated home: it never gets a `plugins/` directory. Turning plugins on would be
unsafe and hard to control (with ChatGPT auth Codex enables every
account-installed plugin, Codex resolves plugin server declarations differently
from the bridge, and a plugin server's `http_headers_helper` makes Codex run a
shell command outside the sandbox). Instead the bridge only READS the installed
plugin and writes its usable servers as plain top-level
`[mcp_servers.<name>]` entries, exactly the shape of the server allowlist above:
`url`, approve-only `enabled_tools`, and per-tool `approval_mode = "approve"`
(no timeouts). Because Codex never reads the plugin files, a mismatch between
the bridge and Codex can only make a server missing, never unrestricted. A
plugin's skills do not load in bridge threads.

Each generation, for every named plugin, the bridge:

- requires `[plugins."<id>"]` with `enabled = true` in the source config;
- requires `<CODEX_HOME>/plugins/cache/<marketplace>/<plugin>/` to be a real
  directory (not a symlink) holding exactly one entry, a real directory (the
  installed version), and at least one manifest in it: `plugin.json` or
  `.codex-plugin/plugin.json`;
- collects server declarations from the union of every place Codex might read:
  `mcp.json` and `.mcp.json` in the version root, and the `mcpServers` entry of
  each existing manifest (a path relative to the version root that must stay
  inside it, or an inline object, using its `mcpServers` key when present). Each
  file is opened with `O_NOFOLLOW` (POSIX only; on Windows the `lstat`-based
  symlink checks remain), checked on the open descriptor (regular file,
  at most 1 MiB), and must be a JSON object with an `mcpServers` object; a file
  that is present but unreadable or invalid refuses the plugin.

A declared server is lifted only if **all** of these hold; otherwise it is skipped
with one stderr line (`Codex plugin "<id>": skipped server "<name>": <fixed reason>`;
an invalid name is reported as "a server with an invalid name"). At most the
first 20 skip lines are logged per plugin per generation, followed by one
`Codex plugin "<id>": skipped <n> more server(s)` line:

- the name matches `^[A-Za-z0-9_-]{1,64}$` and is not `codex_apps` (Codex treats
  that name specially, so both allowlists refuse it);
- every declaration of that name across the sources has the same `type` and `url`;
- every declaration has no key besides `type` and `url` (`command`, `args`, `env`,
  `env_vars`, headers, `http_headers_helper`, bearer-token variables, `oauth`,
  `scopes`, timeouts, and anything else all skip it);
- `type`, in every declaration, is absent or one of `http`, `streamable-http`, `streamable_http`;
- the `url` passes the same rules as the server allowlist (https, canonical form,
  no credentials, query, fragment, or literal loopback host);
- the source override table `plugins."<id>".mcp_servers.<server>` exists, has no
  `enabled` other than `true`, and leaves at least one tool with
  `tools.<tool>.approval_mode = "approve"` (intersected with its `enabled_tools`,
  minus its `disabled_tools`). Only those tools are enabled.

Child startup is refused (`codex_app_server_unavailable`, naming only the plugin
id and a fixed reason, never paths, values, or raw file system errors) when the
plugin is not enabled in the source config, its cache directory is missing or a
symlink, it does not have exactly one installed version, it has no manifest, a
manifest or declaration file is unreadable, invalid, oversized, or a symlink,
`mcpServers` is malformed or escapes the version root, the plugin yields no
usable server, or a lifted server name equals a name in `--codex-mcp-servers` or
one lifted from another allowlisted plugin (two servers with one name in one
Codex config is undefined behavior).

Caveats:

- Codex keys MCP OAuth credentials in the OS keyring by server name plus URL.
  The lifted entry preserves both so Codex can reuse your login. A changed
  name or URL needs a new login. The bridge does not copy credentials kept
  in a file under the source `CODEX_HOME`.
- The cache layout (`plugins/cache/<marketplace>/<plugin>/<version>/`) is not
  documented by Codex. If the layout changes or the directory is absent, the
  bridge refuses to start the child.
- The approve-only guarantee covers only the generated user-level config. A
  trusted project's own `.codex/config.toml` is a separate layer and could define
  the same server name with wider tools or approvals; see the server allowlist
  above.
- Plugins can still be turned on by another config layer. The generated config
  always writes `plugins = false`, but a trusted project's `.codex/config.toml`
  (Codex's project layer does not deny `features`) or a system
  `/etc/codex/config.toml` can set `features.plugins = true`, and under ChatGPT
  auth Codex would then sync account-installed plugins into the isolated home.
  This boundary pre-dates the plugin allowlist: such a project can already add
  stdio servers.
- Lifted entries are plain config servers to Codex, so Codex's same-origin
  redirect handling for config servers applies.

Example:

```sh
MCP_AGENTS_CODEX_PLUGINS=mobbin@mobbin mcp-agents
```

```toml
# ~/.codex/config.toml
[plugins."mobbin@mobbin"]
enabled = true

[plugins."mobbin@mobbin".mcp_servers.mobbin.tools.search_screens]
approval_mode = "approve"

[plugins."mobbin@mobbin".mcp_servers.mobbin.tools.get_screen]
approval_mode = "approve"

[plugins."mobbin@mobbin".mcp_servers.mobbin.tools.upload]
approval_mode = "prompt"   # not lifted: the bridge thread does not get this tool
```

Fast mode is inherited only when both of these settings are present in the
source Codex config:

```toml
service_tier = "fast"

[features]
fast_mode = true
```

Apart from project trust and explicit Fast mode, normal source config settings
remain private to the user's regular Codex sessions. Native subagents stay off
unless the initial call sets `allow_subagents: true`; even then they are
Codex-only in-process workers and cannot re-enter this MCP bridge (the operator
allowlist above accepts only https servers and refuses literal loopback hosts
for that reason).

Workspace-write network access defaults to `true` so commands can reach local
services. Codex does not provide a localhost-only switch: enabling it permits
general outbound access while filesystem writes remain sandbox-bounded.

Approval policy is server-owned and defaults to `never`. Accepted startup values
are `untrusted`, `on-request`, and `never`.

App Server approvals and structured questions are correlated to their turn,
assigned wrapper-owned interaction IDs, and resolved exactly once. A client that
advertises MCP form elicitation can answer foreground requests inline. A
foreground call from a non-eliciting client fails with
`codex_interaction_requires_background`; start that work as a background job,
then use `codex-interactions` and `codex-interaction-resolve`. Secret-input
requests are rejected rather than queued or logged. Interaction waiting does
not trigger the idle watchdog, but the immutable hard call deadline continues
to run.

For inline elicitation over stdio, the bridge allows up to eight input or
approval rounds per foreground Codex call. A form containing several
questions counts as one round.
A call requiring a ninth round returns a tool error. Use a background job for
longer question sequences.

</details>

<details>
<summary>Progress, cancellation, and jobs</summary>

Blocking calls remain the preferred path, including for long builds. When the
caller supplies an MCP progress token, the adapter sends a throttled status
line, at most once per second, that reads like the Codex TUI:

```text
Codex: Checking the claim race · search grant_epoch in app/models [14 cmds, 2 files edited]
```

The line keeps Codex's latest commentary sentence or reasoning-summary headline,
the current action, and running tallies. Reads, searches, and listings show the
file name, path, or query exactly as Codex typed it, so a searched-for literal
appears verbatim. File edits show file names. Other commands show only their
program, plus one subcommand word for known tools (`git diff`), and the script
or tool that `exec` / `run` starts (`bundle exec rspec`, `npm run test`). The
line never carries prompts, final-answer drafts, raw reasoning, command output,
diffs, MCP tool arguments, flags, or other command arguments. A background
job's status message is the same line, so `codex-status` returns it to the
polling caller. Set
`MCP_AGENTS_CODEX_PROGRESS=minimal` to drop reasoning headlines and show every
command and file change only as `running command` or `applying file changes`.

Background jobs remain connection-local. At most eight are active and 32 are
retained for one hour; commentary and final results are read in bounded pages.
Use jobs when work must outlive the caller or a client cannot render MCP
progress.

Cancellation maps to native `turn/interrupt` and is best-effort. A canceled or
timed-out write-capable turn may still have changed the workspace, so inspect
state before retrying. MCP deliberately emits no response after the client has
canceled that request; the bridge still settles its local handler after the
configured grace while retaining liveness and ownership for any native turn
that may still be writing. A cancel that arrives before Codex has answered a
request that changes state, such as starting a turn, waits for that answer:
a turn Codex started anyway is interrupted at once, and a request Codex never
answers is treated like any unanswered one, so its App Server generation is
terminated.

While the MCP connection remains open, elapsed time alone never releases
ownership: native completion or generation termination must prove the writer
stopped. Client disconnect cancels connection-local jobs and open turns, then
reaps the private App Server process group within a bounded grace period.

Once the bridge no longer needs a thread it unsubscribes, and App Server
unloads it after `thread_unload_delay_secs` (60 seconds by default), stopping
that thread's MCP servers, background terminals, and code-mode session. That
happens right after a turn completes and its result is captured, after a fork,
and when a thread was started or resumed but its turn never began. A thread
stays loaded while Codex is still running a turn on it (such as a goal
continuation) and while its native goal is `active`; the bridge re-checks held
threads every 10 seconds and releases them once the goal has completed, paused,
blocked, hit a limit, or been cleared, or once the thread has been idle for 30
seconds (nothing is continuing the goal then, and it resumes at the next
`codex-reply`). A later `codex-reply` resumes a released thread normally; after
the unload it pays the thread's startup cost again, and a reply that arrives
while the unload is still finishing is retried. `codex-goal-set` re-subscribes a
released thread that App Server still has loaded before setting an active goal,
so a continuation Codex starts there stays tracked; on a thread App Server has
already unloaded, an active goal is stored and continues at the next
`codex-reply`. Over HTTP, `codex-goal-set` checks that the thread belongs to the
served project before it can start anything. Threads started with
`allow_subagents` stay loaded for the life of the App Server, as their spawned
workers do.

</details>

### `claude`: blocking help and background reviews

For substantial second opinions and code reviews:

1. Call `claude-start` with the complete review prompt and an absolute `cwd`.
2. Call `claude-status` with the returned `jobId` and `cursor`, repeating with
   each new cursor until the state is terminal.
3. When the state is `completed`, call `claude-result` and continue from
   `nextOffset` until `done` is `true`.
4. Call `claude-cancel` if the verdict is no longer needed.

Use the blocking `claude_code` tool for small prompts that can comfortably
finish inside one MCP request. Omit `timeout_ms` unless you need a specific
deadline. An explicit value replaces the server default. If that limit
expires, the error reports the timeout in milliseconds. The MCP client can
still end the request earlier.

#### Restricting Claude models

Set a filter when starting the Claude server over stdio or HTTP. This
example blocks the Fable family.

```bash
mcp-agents --provider claude --claude-deny-models fable
```

This example allows only Opus and Sonnet, even if the bridge adds more
families later.

```bash
mcp-agents --provider claude --claude-allow-models opus,sonnet
```

Both flags accept comma-separated family names or exact IDs from the table.
The first permitted model in table order is the default for both tools.

| Family | Tool argument `model` |
| --- | --- |
| `opus` | `claude-opus-5-6` |
| `opus` | `claude-opus-5-5` |
| `sonnet` | `claude-sonnet-5-5` |
| `fable` | `claude-fable-5-2` |

Use [Claude Code v2.1.354 or later for Opus 5.6](https://code.claude.com/docs/en/model-config#model-aliases)
and v2.1.284 or later for Sonnet 5.5. To pin Opus 5.5, use
`--claude-allow-models claude-opus-5-5`. The `opus` family includes both versions.

Each flag overrides its matching environment variable,
`MCP_AGENTS_CLAUDE_ALLOW_MODELS` or `MCP_AGENTS_CLAUDE_DENY_MODELS`. Denials
win over allowances. The server refuses to start if a name is unknown, an
entry is empty or the filters exclude every model. Omit both filters to
offer the whole table.

`claude_code` and `claude-start` advertise only permitted IDs and reject other
IDs before launching a request. The bridge applies the same filters to its
fallbacks and passes the permitted IDs to Claude Code as `availableModels`.
Claude Code can merge settings from other sources. For account-wide controls
and restrictions on internal model use, see
[Claude Code model configuration](https://code.claude.com/docs/en/model-config#restrict-model-selection).

#### Using a Claude proxy for background reviews

If you already use a gateway with Claude Code, `claude-start` can reuse the
`ANTHROPIC_BASE_URL` and `ANTHROPIC_AUTH_TOKEN` pair from the `env` section
of `~/.claude/settings.json` (or `$CLAUDE_CONFIG_DIR/settings.json`). The
bridge reads this file before each attempt, including retries. Keep your
token there. No change to your MCP client configuration is required.

- Use a canonical HTTPS origin such as `https://gateway.example.com` or
  local HTTP such as `http://127.0.0.1:8317`. A trailing slash is fine.
  Paths, credentials in the URL, queries and fragments are excluded.
- The bridge skips inheritance if its environment already selects an
  endpoint, credential or cloud provider. A missing, unreadable, incomplete
  or conflicting configuration leaves the usual project-only launch in
  place. An empty `ANTHROPIC_API_KEY` is compatible with a bearer token.
- Reviews keep `--setting-sources project`. The bridge pins the origin
  through `--settings`, passes the token through the Claude process
  environment and enables Claude Code's
  [subprocess credential scrub](https://code.claude.com/docs/en/env-vars#what-the-subprocess-environment-scrub-removes).
  Local gateway traffic bypasses HTTP proxies. Review only trusted projects.
  Project settings still apply, and the scrub depends on the installed Claude
  Code version.

Both tools report recognized authentication failures with a fixed message.
For an expired login, run `claude auth login`. If you use a proxy, check the
URL and token together. Background jobs include the message in
`claude-status` and `claude-result`. Claude Code can retry individual HTTP
requests. Once it reports an authentication failure, the bridge stops.

<details>
<summary>Claude tool contracts, limits, and isolation</summary>

| Tool | Required arguments | Optional arguments |
| --- | --- | --- |
| `claude-start` | `prompt`, absolute `cwd` | `model`, `shell` |
| `claude-status` | `jobId`, `cursor` | `wait_ms` |
| `claude-result` | `jobId` | `offset` |
| `claude-cancel` | `jobId` | — |

`claude-status` long-polls for 10 seconds by default and accepts `wait_ms` up to
60 seconds. Canceling a status poll does not cancel its job. Jobs are one-shot
and local to the current MCP connection: there are no reply sessions, and a
disconnect cancels active work.

The server allows eight active and 32 retained jobs, keeps terminal jobs for
one hour, pages results at 32,768 Unicode code points, and rejects a final
result over 10 MiB. At startup, `--timeout <seconds>` overrides the two-hour
default for both `claude_code` and `claude-start`.
To change just one direct call, pass `timeout_ms` on that call.

`claude_code` and `claude-start` use `xhigh` effort. To select a model for one
call, pass its exact ID, for example `"model": "claude-sonnet-5-5"`.

Without filters, Fable falls back to Opus 5.6 on overload or unavailability.
If Fable returns `model_requires_usage_credits`, the bridge can retry once with
`--model default`, which Claude resolves using the account's current default.
With filters, both fallback paths use an explicit permitted ID, preferring
Opus and then Sonnet. If only Fable is allowed, the bridge skips both.
Blocking calls use the replay guard below. Background reviews keep their prompt,
working directory, job ID, and deadline. The quota switch and one empty-result
retry allow at most three CLI attempts within the original timeout. After a
quota switch, any empty-result retry stays on the retry model.

Background reviews run as leaf reviewers. They keep project instructions and
repository context but disable
hooks, subagents, skills, slash commands, external MCP servers, and mutation
tools. Only `Read`, `Glob`, `Grep`, and `Bash` in plan mode are available. The
leaf instruction limits `Bash` to read-only inspection and also forbids test
execution, installs, delegation, and external side effects.

Plan mode does not limit `Bash` to reading. It can still run a command such as
`python3 -c …`, and with hooks disabled no command guard of the project runs. For
a job that must change nothing, pass `"shell": false` to `claude-start`. Claude
then starts with only `Glob`, `Grep`, and `Read`, and `session.tools` shows what
the CLI reported. If it still names `Bash`, the bridge stops the job, discards
any answer and returns `claude_settings_mismatch` from `claude-status` and
`claude-result`. The CLI already has the prompt by then, so a command may have
run. The default is `true`.

Intermediate model output, tool inputs and results, paths, and reasoning are
not forwarded through MCP. Only sanitized phase status, the final verdict, and
the CLI's reported `session` and model are exposed. The session names the
working directory and the available tools.

#### `claude_code` parameters

| Parameter | Type | Required | Description |
| --- | --- | --- | --- |
| `prompt` | `string` | yes | Prompt sent to Claude Code |
| `model` | `string` | no | One of the [permitted model IDs](#restricting-claude-models), defaulting to Opus 5.6 when permitted |
| `timeout_ms` | `integer` | no | Timeout in milliseconds, default 7,200,000 (two hours) |
| `single_attempt` | `boolean` | no | Start the CLI once and return an empty answer or quota error as an error; default `false` |
| `permission_modes` | `string[]` | no | Permission modes the caller accepts, such as `["plan"]`; not supported on Windows |

Additional `tools/call` arguments such as `effort` or `config` are
ignored. Calls run with `--output-format stream-json --verbose`; the bridge
returns the assistant `result` text or an MCP error when `is_error=true`.

`structuredContent` carries the answer as `content` next to what the CLI
reported when it started. An answer of several megabytes is only in the text
block.

```json
{
  "content": "…",
  "session": {
    "provider": "claude",
    "id": "6c7d…",
    "cwd": "/Users/me/project",
    "permissionMode": "plan",
    "tools": ["Bash", "Read"]
  },
  "modelSettings": {
    "model": { "requested": "claude-opus-5-6", "reported": "claude-opus-5-6", "status": "confirmed" }
  }
}
```

The `status` values are those of the [Codex results](#core-calls), except that
`rerouted` means another model took over after an overload or a quota error.
Errors name the session too, once the CLI has reported it. When a retry fails
before it reports its own, they name the one before it. `claude-status` and
`claude-result` return the same `session` and `modelSettings`.

`permission_modes` does not set a mode. The mode still comes from your Claude
settings. The bridge compares the CLI's first report with the requested model,
its own working directory and the accepted modes. On a different or missing
value it ends the CLI and returns `claude_settings_mismatch`. The CLI already
has the prompt by then, so a tool may have run. A quota error is not retried
on another model.

Blocking quota retries require explicit first-turn metadata showing zero API
duration and token usage, empty model usage, and no reported tool or subagent
activity. Missing or contradictory evidence, or model work in an earlier
attempt, withholds automatic replay and returns a sanitized quota error.
Blocking calls preserve their hooks and MCP integrations: startup hooks and MCP
initialization may run again even when no model work occurred. Cancellation,
shutdown, output limits, and the original deadline take precedence over retry.

</details>

### `gemini`: Antigravity prompt runner

The `gemini` tool runs a single blocking prompt through Google's Antigravity
CLI (`agy`). Each call runs with `--sandbox` in a fresh temporary directory
that the bridge removes afterwards. Include any relevant code in the prompt or
pass [`review`](#review-a-change).

| Parameter | Type | Required | Description |
| --- | --- | --- | --- |
| `prompt` | `string` | yes | Prompt sent to `agy` |
| `model` | `string` | no | A `gemini-*` ID from `agy models` or the alias `neon` for `gemini-4-neon-high` |
| `timeout_ms` | `integer` | no | Timeout in milliseconds, default 7,200,000 (two hours) |
| `output_schema` | `object` | no | JSON Schema for the answer; see [structured output](#structured-output) |
| `account` | `string` | no | Account `agy` must be signed in with |
| `review` | `object` | no | `{ repository, base, head }`: [review a change](#review-a-change) with read access to its repository |

The default is `gemini-4-neon-high`. To change it for a server, use
`mcp-agents --provider gemini --model gemini-4-neon-low`. The per-call
`model` takes precedence. The bridge ignores additional arguments.

With `account`, the bridge first compares the exact name with the one
`agy login --status` reports. Another account returns
`gemini_account_mismatch`, and the prompt is not sent.

#### Structured output

With `output_schema`, the prompt goes to `agy` on stdin, and the run may only
answer, unless `review` is set. The result has these parts:

- `structuredContent.output` is the CLI's structured output, unchanged. The
  bridge does not check it against the schema.
- `structuredContent.session` is
  `{ provider: "gemini", id, cwd, permissionMode, account }` as reported by the
  CLI. `id` is the conversation ID.
- `structuredContent.modelSettings.model` compares the requested model with the
  reported one, like the [Codex results](#core-calls).
- `structuredContent.review`, only with `review`, is `{ base, head, tree }` as
  the bridge checked them out.

| Error code | Meaning |
| --- | --- |
| `gemini_account_mismatch` | `agy` is signed in with another account; nothing was sent |
| `gemini_settings_mismatch` | The CLI reported another model, working directory or permission mode than `strict` (`proceed-in-sandbox` with `review`) |
| `gemini_tool_activity` | A run without `review` did something other than answer |
| `gemini_output_limit` | The answer exceeded the model's output token limit, and the retries of `agy` did not help. Ask for less in one answer |
| `gemini_generation_failed` | The model failed to generate an answer, and `agy` did not name the output limit as the cause |
| `gemini_invalid_output` | The event stream was incomplete, out of order or not strict JSON, or had no structured output |
| `gemini_unavailable` | The CLI is missing, not signed in, timed out or ended with an error. The CLI's own message can name the account, so the bridge leaves it out; run `agy` directly to see it |
| `gemini_review_copy_failed` | The two commits of a `review` could not be copied; your prompt was not sent |
| `gemini_review_check_failed` | The review mode failed its check with this version of `agy`; your prompt was not sent |

#### Review a change

With `review`, Gemini reads a change and the whole repository around it instead
of a pasted diff. It can run commands such as `git diff`, use subagents and
search the web. It cannot edit the copy, and its commands have no network.

```json
{
  "prompt": "Review this change for bugs. Read the changed files and their callers, then answer.",
  "review": {
    "repository": "/absolute/path/to/repository",
    "base": "<full commit ID>",
    "head": "<full commit ID>"
  },
  "output_schema": { "type": "object" },
  "account": "<account name>",
  "timeout_ms": 1800000
}
```

`review` requires `output_schema` and `account`. Gemini compares the two
commits directly, so pass the merge base as `base` to review a branch. A large
change took 15 to 18 minutes in our tests.

- **Copy.** The bridge fetches the two commits into a temporary folder, checks
  out `head` and always deletes the folder afterwards. Ignored and uncommitted
  files, other history, submodules and Git LFS content are not in it. The
  temporary folder must lie outside the users' home folders.
- **Removed files.** `agy` starts the hooks and MCP servers of a repository
  outside its sandbox. The copy therefore lacks `hooks.json`, `mcp_config.json`,
  `plugins` and `plugins.json` in `.agents`, `.agent`, `_agents` and `_agent`.
  The prompt says so, and Gemini can read them with `git show`. Hooks and MCP
  servers in your own `agy` settings still run.
- **Limits.** Gemini's file tools cannot read the users' home folders, and its
  commands cannot either. Commands can still write to `/tmp` and to the scratch
  folder of `agy`. A `command(...)` allow rule in your own `agy` settings lets
  that command run outside the sandbox.
- **Environment.** Gemini and its commands get only basic variables: `PATH`,
  `HOME`, the user, shell, language, XDG folders, proxy and certificate settings.
  Other variables of the bridge, such as API keys, are not passed on. A password
  in a proxy URL is.
- **Check.** `agy` updates itself. The first review with a new version of `agy`
  or of the bridge therefore starts with a live test on a synthetic repository,
  which takes about a minute. Gemini must read and compare two commits and fail
  to write, and planted hooks and MCP servers must not start. The pass is stored
  in `${XDG_STATE_HOME:-$HOME/.local/state}/mcp-agents/gemini/review-check.json`.
  If `agy` is unavailable during the check, the call returns
  `gemini_unavailable` and the next review checks again.

Clients can tell from `review` in the tool's input schema whether a bridge has
this mode. It is not available on Windows.

### `browser`: advanced remote Chrome pass-through

The browser host must run the latest Google Chrome.
The browser provider starts a local `chrome-devtools-mcp` process and lazily
acquires a remote Chrome lease on the first browser tool call. The MCP server
and every file it writes remain local; only Chrome DevTools Protocol traffic
crosses the operator-provided loopback tunnel.

There are no wrapper-owned acquire, status, release, job, or cancellation
tools. Calls arriving during acquisition share one provisioning attempt and
remain in FIFO order.

<details>
<summary>Browser lease protocol, setup, and safety model</summary>

#### Quick setup with crabbox

The provider pairs well with **crabbox**: ephemeral, single-tenant boxes that
terminate on their own caps.

The injected `acquire` helper leases a box, starts Chrome with a remote
debugging port, opens a matching SSH loopback tunnel, and waits for
`/json/version` on the local port. When ready, it prints inert UTF-8
`key=value` data:

```text
record_version=1
state=ready
generation=<opaque token>
local_cdp_port=<the port you were given>
browser_url=http://127.0.0.1:<that same port>
```

Use a matching SSH `-R` tunnel for `--app-port` when the page under test is
served on the local machine. `status` rechecks the lease, `release` tears it
down, and exit `69` keeps the lane fail-closed.

The provider itself has no cloud or SSH knowledge. The injected command owns
the lease and receives:

```text
acquire --session <id> --local-cdp-port <port> --viewport <WxH> [--app-port <port>]
status --session <id> [--generation <token>]
release --session <id> --generation <token> --reason idle|shutdown
```

Successful acquire output must contain a version-1 ready record, generation,
selected local CDP port, and matching browser URL. Exit `69` returns “GUI not
verified — no browser box available” and never launches a local browser. A
helper-reported local dev-server preflight error is preserved verbatim.

Exit `75` reports a loopback bind race. `mcp-agents` chooses a new port,
restarts the downstream, replays the original MCP initialize capabilities and
initialized notification, and retries at most three times without exposing a
duplicate initialize result.

#### Chrome DevTools MCP resolution

`chrome-devtools-mcp` is deliberately not pinned. Resolution is deterministic:

1. `--browser_command` or `MCP_AGENTS_BROWSER_COMMAND`
2. A package-local resolvable `chrome-devtools-mcp`, then
   `node_modules/.bin/chrome-devtools-mcp`
3. `npx -y chrome-devtools-mcp@latest`

The third path may delay initialization while npm resolves the package.
For faster startup, install `chrome-devtools-mcp@latest` beside `mcp-agents`
or provide an explicit command and keep that installation up to date.

The dependency is development-only. A checkout uses the package-local path;
published consumers use the `npx` fallback unless they install it separately or
provide a command.

| CLI flag | Default | Environment |
| --- | --- | --- |
| `--browser_lease_command <command-or-json-argv>` | required | `MCP_AGENTS_BROWSER_LEASE_COMMAND` |
| `--browser_command <command-or-json-argv>` | resolution order above | `MCP_AGENTS_BROWSER_COMMAND` |
| `--browser_idle_timeout <seconds>` | `600`; `0` disables | `MCP_AGENTS_BROWSER_IDLE_TIMEOUT` |
| `--browser_viewport <WxH>` | `1440x900` | `MCP_AGENTS_BROWSER_VIEWPORT` |
| `--browser_app_port <port>` | omitted | `MCP_AGENTS_BROWSER_APP_PORT` |
| `--browser_log_file <path>` | omitted | `MCP_AGENTS_BROWSER_LOG_FILE` |
| `--browser_allowed_url_pattern <pattern>` | omitted; repeatable | `MCP_AGENTS_BROWSER_ALLOWED_URL_PATTERN` |

The viewport is passed to the lease helper. Chrome DevTools MCP's `--viewport`
is intentionally omitted because it is inert when attaching through
`--browserUrl`.

#### Lease lifecycle and failure semantics

Every complete downstream JSON-RPC frame resets the generation idle timer;
stderr and partial output do not. Idle release has a 60-second cleanup bound,
while shutdown release uses a separate 15-second bound. Both are best-effort
cost optimizations.

If Chrome disappears, the interrupted native connect error is not replayed. A
helper status of `69` enriches it with `browser_lease_replaced`, warning that
the browser was replaced, state was lost, the interrupted outcome is unknown,
and callers must inspect state before retrying. Status `0` preserves the native
error; status `70` remains unknown. The next browser call reacquires and uses
Chrome DevTools MCP's reconnect path.

The client initialize frame and downstream `roots/list` request and response
are forwarded without ID or URI rewriting. After a downstream restart,
responses owed to the terminated process are discarded and old correlations
are retired before a replacement can reuse an ID. This preserves Chrome
DevTools MCP's local file-write allowlist, so `--allowUnrestrictedPaths` is
never passed.

Performance trace and Lighthouse descriptions warn that measurements over a
remote link are not gates. `upload_file` warns that a local path cannot be
handed directly to remote Chrome.

URL restrictions are opt-in because a loopback-only default would break OAuth
and third-party assets. A hardened deployment can repeat:

```bash
--browser_allowed_url_pattern 'http://127.0.0.1/*' \
--browser_allowed_url_pattern 'https://127.0.0.1/*'
```

Use the narrowest patterns compatible with the application. The provider does
not enable experimental page-ID routing: one process owns one lease, profile,
and port.

</details>

## Development

```bash
npm install
npm link
```

`npm link` symlinks `mcp-agents` into the active Node installation. Edits to
`server.js` then take effect immediately without a rebuild or reinstall.

Benchmark launch through real temporary-project MCP configurations:

```bash
npm run bench:mcp-startup
```

The benchmark measures `initialize` through `tools/list` and does not call an
agent model or tool.

Run the deterministic suite without real CLI calls:

```bash
SKIP_INTEGRATION=1 ./test.sh
```

For a real Claude background smoke check, call `claude-start` with a short
review prompt and this repository as `cwd`, poll `claude-status` with every new
cursor, and read the verdict with `claude-result`. For the inverse direction,
have Claude Code call `codex-start`, poll `codex-status`, and read
`codex-result`.

## How it works

1. An MCP client either starts `mcp-agents` over stdio or connects to an
   authenticated loopback HTTP daemon.
2. The server selects one `--provider <name>` at startup; the default is
   `codex`.
3. The selected provider registers its own tools:
   - Claude exposes one blocking tool plus one-shot review jobs.
   - Codex exposes a wrapper-owned MCP surface and lazily starts App Server.
   - Gemini exposes one blocking prompt tool through Antigravity CLI.
   - Browser proxies a downstream Chrome DevTools MCP server.
4. The client calls a tool with provider-specific arguments.
5. The bridge normalizes lifecycle and results without leaking vendor protocols
   onto MCP stdout.

Claude review jobs parse stream JSON. The Codex adapter correlates documented
thread, turn, and item events into privacy-safe progress, durable thread IDs,
and retained result pages. The browser provider validates every result against
its lease generation.

A small keepalive prevents a stdio bridge from exiting when stdin reaches EOF
before an asynchronous subprocess registers an active handle. When that MCP
connection closes, active Claude and Codex work receives a native interrupt
where available, followed by bounded TERM/KILL fallback. Remaining tracked
detached process groups are reaped before the bridge exits. The HTTP Codex host
instead pools one lazy App Server runtime per canonical project root and reaps
it after the configured idle period.

## License

MIT
