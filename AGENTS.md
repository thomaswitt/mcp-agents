# mcp-agents

MCP server that wraps AI CLI tools (Claude Code, Gemini CLI, Codex CLI) as MCP tools for any MCP client.

## Architecture

The primary ESM server lives in `server.js`; there is no build step or
transpilation. `CLI_BACKENDS` defines the blocking Claude/Gemini commands,
while browser and the default Codex provider have dedicated proxy/adapter
runtimes. The Codex provider requires Codex CLI 0.177.1 or later and uses
`codex app-server --stdio` exclusively. Version is read from
`package.json` at runtime via `readFileSync` (not import assertions — the syntax
shifted across Node versions and the runtime read sidesteps that entirely).

## Commands

```sh
# Run server
node server.js --provider claude   # or: gemini, codex (default), browser

# Tests (fast, no real CLI calls)
SKIP_INTEGRATION=1 ./test.sh

# Tests (full, calls real CLIs — requires claude/gemini/codex installed)
./test.sh

# Verify CLI flags
node server.js --help
node server.js --version
```

## Local Install

```sh
npm install && npm link
```

`.tool-versions` pins the checkout's Node for mise. `npm link` puts `mcp-agents`
in the *active* Node's global prefix, so switching Node versions orphans the
link — re-run `npm link` if `mcp-agents` disappears from `$PATH`.

## Critical: stdout is MCP-only

NEVER write to stdout in server mode — it's the MCP JSON-RPC transport. Use `logErr()` (writes to stderr) for all logging. `console.log` is only safe in `printHelp()` / `parseArgs()` which call `process.exit()` before the server starts.

## Gotchas

- For direct `claude_code` calls omit `timeout_ms` to use the 900-second default unless an explicit deadline is required. Use `claude-start` → `claude-status` → `claude-result` for substantial reviews. Keep `--setting-sources project` and the read-only review restrictions. Only inherit a validated user proxy origin and its matching bearer token together. Keep the token out of argv and diagnostics, and return fixed authentication messages on both paths.
- `package.json` must stay in the `files` array — the server reads it at runtime for `VERSION`
- Child process stdin must be closed immediately (`child.stdin?.end()`) or the CLI hangs waiting for EOF
- The `keepAlive` interval prevents premature exit when stdin EOF arrives before async handlers complete
- `engines` requires `>=26` — raised in 0.28.0 so the browser provider's downstream floor is always satisfied. Older providers ran on 18; do not reintroduce a lower floor without checking `chrome-devtools-mcp`
- The `codex` provider is a wrapper-owned MCP server over the documented, version-gated stdio JSONL surface of `codex app-server`; it is NOT a native MCP pass-through. Outer `initialize`, `tools/list`, `ping`, validation, progress, jobs, and local state tools must stay independent of child availability. Never forward raw App Server frames to MCP stdout. Standard Codex must never initialize with `experimentalApi`.
- Only the dedicated `--codex-daybreak` process (CLI >= 0.179.0) enables `experimentalApi` for the documented Blue turn selection. Keep the tool allowlist isolated, with fresh read-only ephemeral threads, no durable session or goal links and separate `daybreak/<project hash>/v1` state. Check the signed-in catalog and resolved session before sending a prompt. Never retry under another program or infer applied access from eligibility. The extra `modelSettings.cyberAccessProgram` field reports the request only.
- Codex tools expose closed wrapper-owned schemas. `codex` requires `prompt`, an **absolute** `cwd`, and `sandbox`, with optional curated model/effort, `allow_subagents`, and native `goal`; `codex-reply` requires `prompt` plus nonblank `threadId`. App Server config/filesystem methods, raw instructions, providers (the only per-call provider input is the operator-enabled forwarded headers below), reply execution settings, and per-call approval policy remain hidden. Validation errors are redacted MCP `-32602` responses and never reach App Server
- App Server children are lazy and generation-scoped. Every pending native request, interaction, and turn carries its generation; late frames from a dead generation are ignored. A child exit rejects already-dispatched turns as `codex_outcome_unknown`, records that state in the sidecar, and NEVER replays them. Only a later safe operation may spawn the next generation
- Completion authority is the stable `turn/completed` notification plus completed `agentMessage` / `exitedReviewMode` items. Deltas are presentation-only. Preserve exactly one MCP result, retain the durable `threadId`, and treat `interrupted` / `failed` as errors even if partial agent text exists
- The Codex progress line (MCP progress and job `statusMessage` alike) is `headline · action [tallies]`, built per turn from item events. It may name parsed reads, searches, listings, edited files, MCP server/tool names, web queries, reasoning-summary headlines, and commentary. It must NEVER carry command arguments, flags, environment assignments, command output, diffs, raw reasoning `content`, MCP tool arguments, prompts, or final-answer drafts. Unparsed commands show only the program (shell-tokenized, so quoted values never split into words), plus one subcommand word for allowlisted tools and the target of `exec` / `run`. `MCP_AGENTS_CODEX_PROGRESS=minimal` keeps the content-free command vocabulary
- Codex run results carry `structuredContent.modelSettings` = `{ reportedBy, model, reasoningEffort }` with `{ requested, reported, status }` per field, also on job start/status/result envelopes and on the error of a registered turn (the fixed-shape auth failure result excepted); every registered turn logs one `Codex turn started (…)` line with the same facts. `requested` is what the wrapper sent (`null` on `codex-reply` / `codex-review`); `reported` comes only from the `thread/start` / `thread/resume` response or a stable `model/rerouted` notification naming that turn. It is session configuration, NOT per-turn telemetry. Status is closed: `confirmed|mismatch|unreported|inherited|rerouted`. Never report `confirmed` without an equal Codex-reported value, never fail a call on a mismatch, and never source the read-back from rollout files, extra `thread/read` round trips, or experimental `thread/settings/*`. It lives in `structuredContent` only (clients show their model that instead of `content[0].text`, which stays exactly the final answer) and never in sidecars or `codex-peek`
- Durable Codex state is external and project-scoped at `${XDG_STATE_HOME:-$HOME/.local/state}/mcp-agents/codex/projects/<sha256(canonical STARTUP_CWD)>/v1` unless overridden. The allowlist is `sessions/`, `archived_sessions/`, native `thread-writer-locks/`, the native goal store, wrapper `leases/`, retention metadata, and content-free `bridges/` sidecars. Reject roots inside the served workspace, set umask `0077`, and keep directories `0700` / files `0600`
- `owner.json` and `active-turns.json` are the external liveness contract. They may expose bridge/child PIDs, generation, thread/turn IDs, cwd, sandbox, timestamps, rollout path, and only these states: `starting|active|waiting_for_input|canceling|terminal_undelivered|outcome_unknown`. They MUST NOT contain prompts, commentary, model output, reasoning, command data, or private native request IDs. Write them atomically and fail liveness toward uncertainty
- Wrapper per-thread leases reject a live OR uncertain competing owner and recover only a PID-proven-dead stale lease. Codex's native writer-lock directory is shared unchanged; do not delete its lock files manually. Turns, reviews, goals, forks, and archive operations on one thread must not race across bridge processes
- Sessions and archived sessions persist across bridge reconnects. App Server initialization gets a 300-second default budget, overridable through `MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS`, to build each generation's private state database. A blank override is unset, invalid values warn and use the default, and zero produces the native request minimum of one millisecond. User-facing thread listing must pass `useStateDbOnly: true` with source kinds `vscode`, `appServer`, and `subAgentReview`; bare `codex app-server` defaults `--session-source` to `vscode`, while `appServer` preserves explicitly MCP-labelled sessions. App Server can collapse private state-database failures into empty state-only pages, so listings must disclose that ambiguity and must not fall back to rescanning session files. Retention keeps its filesystem-backed `appServer` / `subAgentReview` source scope and must not select ordinary `vscode` wrapper threads until native deletion can prove it will not cascade into newer spawned or reverted history. Retention defaults to 30 days, runs at startup and daily, and may delete only an inactive, confidently owned old thread after goal cleanup and native `thread/delete`; live or uncertain bridges, leases, sidecars, malformed retention-journal entries, and partial failures must defer deletion. Background job records remain connection-local
- Native goals use `thread/goal/set|get|clear`, not prompt injection. On POSIX, share only the documented `goals_1.sqlite`, `goals_1.sqlite-wal`, and `goals_1.sqlite-shm` files into isolated `CODEX_SQLITE_HOME`; all other SQLite state remains generation-private. The README owns this compatibility assumption. Preserve SQLite's proven main-DB symlink behavior and validate/chmod the canonical goal DB, WAL, and SHM opportunistically. Durable native goals remain unsupported on Windows
- App Server approvals and structured questions are server-initiated JSON-RPC requests. Approval policy stays server-owned (`never` by default); unexpected approvals under `never` interrupt the turn. Use wrapper interaction IDs, reject secret questions without queueing/logging, resolve once, and cap waiting by the lesser of ten minutes and the turn's remaining hard deadline. Foreground MCP elicitation is allowed only when the client advertises form elicitation; background work falls back to `codex-interactions` / `codex-interaction-resolve`
- `codex-peek` is strictly read-only with respect to observed turns: it starts nothing, arms no observed-turn timer, never returns prompts/model output/commentary or private native IDs, and never converts unknown into absent. A `cwd` filter reports rather than hides a row whose workspace is unknown. The App Server child is multiplexed, so a process-table search cannot prove a particular turn finished
- Native subagents are OFF by default and session-scoped. `allow_subagents: true` enables only Codex's in-process multi-agent gates for that initial thread; replies inherit it. The isolated config still strips the user's external MCP servers and custom roles, except the operator allowlist (`--codex-mcp-servers` / `MCP_AGENTS_CODEX_MCP_SERVERS`), which copies only named remote servers as `url` plus approve-only tools and refuses literal loopback hosts after URL canonicalisation (hostnames are not resolved, so a DNS or `/etc/hosts` alias to loopback is not detected). The plugin allowlist (`--codex-plugins` / `MCP_AGENTS_CODEX_PLUGINS`) lifts the servers of an allowlisted plugin under the same URL rules, without enabling plugins. Re-entry is also blocked because the HTTP daemon binds 127.0.0.1 and requires its bearer token, which the allowlist cannot forward (it refuses headers and `bearer_token_env_var`). The approve-only guarantee covers only the generated user-level config: a trusted project's own `.codex/config.toml` MCP servers are a separate layer that still loads per thread and could define the same name with wider tools or approvals and reuse the same keyring login, and Codex's MCP resource tools (`list_mcp_resources` / `read_mcp_resource`) may not be limited by `enabled_tools`. They share the thread sandbox and approval policy, so shared-workspace concurrency remains the caller's risk
- Isolated `CODEX_HOME` / `CODEX_SQLITE_HOME` generations copy `auth.json` and `models_cache.json`, selectively mirror explicit Fast mode, all explicit project trust decisions, and the source `model_provider` with its allowlisted `[model_providers.<id>]` keys (everything else is dropped with a names-only stderr line, including `http_headers`; only the opt-in `--forward-headers` adds per-thread ones, see its bullet); `base_url` and `query_params` are copied verbatim, so a `base_url` with userinfo, a query string or a fragment is refused; `env_key` and `env_http_headers` values must be variable names; `env_key` and the `env_http_headers` variables go into `shell_environment_policy.exclude`, which a trusted project's own policy can replace), and keep unrelated config, MCP servers, logs, and general SQLite state private. The MCP server exception is the operator allowlist: each generation parses the source config once and copies, for each named top-level `[mcp_servers.<name>]`, only a canonical https `url` without userinfo, query string, or fragment, the tools whose source `approval_mode` is exactly `approve` (as `enabled_tools` and per-tool `approval_mode`), and positive `startup_timeout_sec` / `tool_timeout_sec`. It never copies `command`, headers, bearer variables, `oauth`, or any credential file, and refuses child startup (`codex_app_server_unavailable`, redacted) for stdio or credential-bearing servers, non-https, non-canonical, query-bearing, loopback, or invalid URLs, missing servers, or zero approved tools. OAuth works only from a keyring keyed by the unchanged name plus URL; file-stored credentials are not copied. When any server is allowlisted it also writes a top-level `mcp_optional_startup_grace_ms` (default `0`, or the source's non-negative integer; an invalid source value refuses startup, redacted) so the first turn's tool catalog includes still-starting servers, and writes nothing when none is allowlisted. The second exception is the plugin allowlist, which only lifts servers: `features.plugins` always stays `false`, there is no `[plugins]` or `[marketplaces]` table, and nothing is copied into the isolated home. Each named `plugin@marketplace` id must be enabled in the source config and have exactly one installed version under `plugins/cache/<marketplace>/<plugin>/` (an undocumented Codex layout, fail-closed); the bridge reads the union of `mcp.json`, `.mcp.json` and the manifests' `mcpServers` (opened with `O_NOFOLLOW`, regular file, 1 MiB cap) and writes a plugin server only as a plain top-level `[mcp_servers.<name>]` entry (`url` plus approve-only tools from the source override), and only when it declares nothing besides `type` (HTTP kinds) and a URL passing the server-allowlist rules, so a resolution mismatch with Codex can only make a server missing. The `codex_apps` name is refused by both allowlists (Codex treats it specially), and skip log lines are capped at 20 per plugin per generation. Caveat: `plugins = false` holds only for the generated config; a trusted project's `.codex/config.toml` (Codex's project layer does not deny `features`) or a system `/etc/codex/config.toml` can set `features.plugins = true`, and under ChatGPT auth Codex would then sync account-installed plugins into the isolated home (this pre-dates the feature; such a project can already add stdio servers). `O_NOFOLLOW` applies on POSIX only; Windows keeps the `lstat` checks. Name collisions with the server allowlist or another plugin refuse startup, and refusals never carry paths or raw fs errors. Each generation re-reads the source config's `projects.<path>.trust_level` entries, preserving both `trusted` and `untrusted` with native path matching and no trust write-back. Missing config adds no trust or provider; unreadable or invalid config (including an invalid `model_provider`) or a provider that authenticates through unmirrored settings (`experimental_bearer_token`, `auth`, credential-named `http_headers`) refuses child startup with a redacted `codex_app_server_unavailable` error while MCP discovery stays available. Within `CODEX_SQLITE_HOME`, only the native goal DB/WAL/SHM symlink targets are durable; sessions, archived sessions, and writer locks are linked separately under `CODEX_HOME`. Auth write-back stays conflict-guarded; invalidated, unchanged, or canonically superseded auth must not overwrite the user's current login
- `--forward-headers` (`MCP_AGENTS_FORWARD_HEADERS`) is off by default and active only with the codex provider, `--transport http` and a mirrored custom `model_provider`; otherwise it is inert with one log line. It copies matching headers of the incoming HTTP call into the thread's `config.model_providers.<id>.http_headers` (nested, merged by Codex) on `thread/start`, `thread/resume` and `thread/fork`, through `forwardedConfig` only. Codex applies resume `config` only when it loads the thread cold and does not persist it, so headers bind to the thread's load, not to every call. Invariants: startup refuses entries that look like credentials or reserved names, and every request is filtered again by name (credential words, reserved names and prefixes, name over 64 characters, not counting a prefix's `*`); values must be non-empty printable ASCII or space, at most 256 characters; at most 16 headers (alphabetical); a forwarded header whose name matches a key of the provider's `http_headers` or `env_http_headers` is dropped before the cap (so it uses no slot), even where Codex would send nothing for that name (an unset variable, or `http_headers`, which the mirror does not copy); values are never logged and never written to sidecars, state files or job records; they live only in the thread config. Never add another resume or fork path without passing `forwarded`
- Threads are released with `thread/unsubscribe`; App Server otherwise keeps every subscribed thread loaded for its whole life, with that thread's MCP servers, background terminals, and code-mode session running. Every subscribing request (start, resume, fork, detached review) marks the thread held; the fast path releases it after its work (turn completed, setup failure after start/resume, fork) and a periodic sweep re-checks the rest. Never unsubscribe while an in-process operation owns the thread (active or provisional turn), while Codex runs a native turn on it (`turn/started`/`turn/completed`/`thread/status/changed`), or while its goal is `active` and it has been idle less than the grace period; do the final checks and the unsubscribe write in one synchronous step so a later resume queues behind it in Codex's per-thread order. Never touch trust entries to fix lifetimes: an `untrusted` project skips its AGENTS.md. Before an active goal, `codex-goal-set` runs one non-loading `thread/read` when serving HTTP or when the thread was released: over HTTP it checks containment before any resume, and for a released thread it re-subscribes only if Codex still has it loaded. A thread counts as released-but-loaded only until a confirmed resume, a `notLoaded` answer from `thread/unsubscribe` or `thread/read`, `thread/closed`, archive, retention delete, or a failed unsubscribe being queued for retry. Every resume attempt holds its thread before it is sent and again after it fails (a racing `thread/closed` drops the hold, and a canceled attempt may still subscribe); resumes retry the transient `is closing` refusal. Canceled `thread/resume` requests, and timed-out resumes, record a late answer's thread via `onLateResult` (consumed on the first answer; kept past the cancel grace or timeout until one arrives). A canceled `thread/start` or `review/start` settles from its own answer and releases its thread through the normal path (a canceled start is never tagged `allow_subagents`); a timed-out start or review terminates its generation instead. Threads started with `allow_subagents` are never released
- Cancellation maps to `turn/interrupt` and remains best-effort: settling a request is not proof a write-capable turn stopped. A cancel never discards the answer to a dispatched mutation (`thread/start`, goal set/clear, `turn/start`, `review/start`, `turn/steer`): the request keeps waiting under its mutation deadline while its provisional row reads `canceling`. A `turn/start`/`review/start` answer registers a turn that starts `canceling` and is interrupted at once (unless Codex already reported it finished); an error answer is definitive and releases the thread and lease; no answer is the ordinary unanswered-mutation fault (generation terminated, `outcome_unknown`, never replayed). A request canceled before dispatch rejects at once. Other per-request faults must not tear down sibling turns. Client EOF cancels connection-local jobs/open turns and boundedly reaps the App Server group, while durable sessions remain resumable
- App Server frames are capped at 10 MiB, so never request a payload that grows with history: `thread/resume` and `thread/fork` send `excludeTurns: true`, and `codex-thread-read` pages through `thread/turns/list`. Codex lists no paginated history for a thread it has not loaded, so a read loads an idle paginated thread under its lease and a provisional row, then releases it; legacy threads are listed in place, and archived paginated ones cannot be loaded. An over-cap frame is scanned in constant memory for its routing fields and fails only the request or turn it belongs to (an over-cap approval is refused and its turn interrupted, as Codex aborts it); the answer to a dispatched mutation, or a frame that cannot be attributed, still restarts the generation. The wrapper opts out of the uncapped `turn/diff/updated`, which it never reads

The opt-in POSIX Codex HTTP supervisor in `http-supervisor.js` owns the
loopback port. Its private control socket is the only way to select an
installed package. Keep HTTP authentication, origin and canonical project
validation before routing. One worker owns each canonical checkout until
it confirms release, including outstanding job results and native work.
Never retry a proxied request or move work on a timer alone.

## Testing

`test.sh` uses bash helpers that pipe JSON-RPC to the server over stdio. CLI flag tests (`test_cli_flag`, `test_cli_error`) run first, then protocol tests. All tests use `timeout`/`gtimeout` to cap execution since the keepAlive timer prevents natural exit.

## Changelog

Maintain `CHANGELOG.md` following [Keep a Changelog](https://keepachangelog.com/) format. Every user-facing change must have an entry before release.

## Releasing a New Version

1. Update version in `package.json`
2. Add entry to `CHANGELOG.md`
3. Run `npm install` to sync `package-lock.json`
4. Run tests: `SKIP_INTEGRATION=1 ./test.sh`
5. Commit: `git commit -m "<see commit message instructions below"`
6. Tag: `git tag -a v0.x.y -m "v0.x.y"`
7. Verify the worktree is clean and the tag points at `HEAD`, then rerun
   `SKIP_INTEGRATION=1 ./test.sh` on that exact release commit
8. Push: `git push --follow-tags` (only allowed manually)
9. Publish a GitHub Release for every new version. The manual tag push
   triggers `.github/workflows/release.yml`. It uses the existing tag as
   the title and the matching dated section of the tagged `CHANGELOG.md`
   as the notes. Leave existing releases intact.
10. Verify the published release with `gh release view v0.x.y --json tagName,name,isDraft,isPrerelease,body,url`.
    If the tag is still local, report that publication awaits the manual
    push. If the workflow fails, check the remote tag against the release
    commit, then use `gh release create v0.x.y --verify-tag --title v0.x.y --notes-file release-notes.md`
    with the same notes and verify again. Include the release URL in the
    handoff once published.
11. Publish to npm: `npm publish` (only allowed manually)

## Style

- Follow existing patterns in `server.js` — switch statements for CLI parsing, Promise wrappers for child_process
- Keep new implementation in `server.js` unless there is a strong reason to
  split it.

## Commit Messages

When committing, generate the commit message by running `git diff --cached` on all staged files and applying the following prompt to the diff output:

```
TASK: Create a Git commit message in the following format:

INSTRUCTIONS:
- Use "Conventional Commits" (https://www.conventionalcommits.org/)
   - PR titles follow `[CATEGORY] short description` where CATEGORY is
     `[FIX]`, `[FEATURE]`, `[REFACTOR]`, `[TEST]`, `[DEPLOY]`, `[PERF]`,
     `[DOCS]`
   - First line should be limited to 50 chars, no trailing punctuation
   - Only the FIRST verb MUST be ALL-CAPS and in [SQUARE BRACKETS], the
     rest of the summary is normal case
   - You MUST indicate breaking changes or required migrations in the
     first line
   - Add a blank line afterwards
- All the following should provide information about the what and why of the changes:
   - Use bullet points
   - Wrap lines at 72 chars
   - Use imperative mood, present tense, active voice
   - If changes are self-explanatory, skip them
   - Do NOT mention comment changes or lockfile/Gemfile updates
   - Do NOT mention that test coverage has been added for the changes
   - Do NOT mention file additions/removals in comments
   - Keep it as SHORT and as CONCISE as possible
   - Do NOT include your own attribution
```
