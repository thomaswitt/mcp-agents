# Codex isolation rules

These rules apply to the Codex adapter in `server.js`. Read them alongside
the [project instructions](../AGENTS.md) before changing any of these paths.

## Generation storage and trust

Each App Server generation has a private `CODEX_HOME` and `CODEX_SQLITE_HOME`.
Copy `auth.json` and `models_cache.json`. Mirror explicit Fast mode, project
trust decisions and the selected provider under the rules below. Keep all
unrelated config, MCP servers, logs and general SQLite state private.

- Parse the source config once per generation; only hook approvals are read
  again for each thread (see below). Re-read all explicit
  `projects.<path>.trust_level` entries, preserving both `trusted` and
  `untrusted` with native path matching and no trust write-back.
- Missing config adds no trust or provider. Unreadable or invalid config,
  including an invalid `model_provider`, must fail child startup with a
  redacted `codex_app_server_unavailable` error. MCP discovery stays available.
- For durable sessions, link sessions, archived sessions and writer locks
  under `CODEX_HOME`. Only native goal DB, WAL and SHM symlink targets are
  durable under `CODEX_SQLITE_HOME`. Daybreak uses ephemeral threads without
  these links.
- Guard auth write-back against conflicts. Invalidated, unchanged or
  canonically superseded auth must never overwrite the user's current login.

## Subagents and project settings

Native subagents are off by default. Only `allow_subagents: true` on the
initial call enables Codex's in-process multi-agent gates for that thread.
Replies inherit the choice. The isolated config still strips custom roles
and external MCP servers except for the operator allowlists below. Subagents
share the sandbox and approval policy. The caller manages concurrent access
to the workspace.

The generated user config can restrict external tools, but a trusted
project's own `.codex/config.toml` loads separately for each thread. It can
define a server with the same name, wider tools or approvals and the same
keyring login. Codex resource tools (`list_mcp_resources` and
`read_mcp_resource`) may operate outside `enabled_tools`.

`project_mcp_servers: false` sets `mcp_servers.<name>.enabled = false` in the
thread's config for every `[mcp_servers]` entry of the project layers that
`config/read` reports. It leaves project trust and the other project settings
alone, and does not cover servers from plugins a project turns on.

- Count layers marked disabled as well. Starting a writable thread trusts an
  undecided project and loads them.
- Repeat the project's `command` or `url` in each entry. Codex rejects an entry
  without a transport while the project layer is not loaded.
- Refuse the call when the layers are missing or a managed layer, which
  outranks thread config, enables one of the servers.
- Codex does not store thread config. `resumeThread` must supply it whenever it
  loads such a thread. The bridge keeps one private record per thread under
  `thread-restrictions/`, written before the first turn and removed with the
  thread by retention. A record that exists but cannot be read must refuse the
  load, never fall back to the project's servers.
- Refuse forks and detached reviews of such a thread. Codex stores the copy
  before the bridge could write a record for it.
- Never pass on Codex's config errors for such a thread. They quote the faulty
  line, which can hold a secret.

`project_hooks: true` sets `features.hooks = true` in the thread's config and
passes on the source config's `[hooks.state]` entries for project hook files.
Codex accepts approvals only from user config and thread config.

- Never write, change or invent an approval. Leave out the entries for the
  user's own hooks and for plugins; without an entry Codex skips those hooks.
- Leave the matching to Codex. It applies an entry only to the hook with the
  same file, event and position, and it validates which main checkout a linked
  worktree belongs to.
- Read the approvals for every thread load, so a decision made with `/hooks`
  counts without a bridge restart. Config that cannot be read is no approval.
- Codex skips an unapproved, changed or broken hook without an error. Ask
  `hooks/list` for the loaded thread before every turn, and refuse when a hook
  that is not turned off is not `trusted`, when a warning says that Codex
  dropped one, or when there is none.
- Keep the setting in the thread's record and refuse copies, as above. The
  record has version 2, which bridges before 0.56.0 refuse to load.
- Codex continues an active goal right after `thread/resume`. Pause the goal
  before loading such a thread and reactivate it only once Codex has accepted
  the turn, review or goal change. Leave it paused after a failed load, since
  Codex may have loaded the thread anyway, and say so in the error. When the
  goal cannot be read, load the thread with `features.goals = false`.
- Codex ignores new config for a thread that is still loaded. Compare the
  reported state and hash of each hook with the current approvals, and refuse
  when they differ. Reviews and subagents in such a thread read the hook files
  again, so refuse as well when those files changed since the thread was loaded.
- Check the workspace in the record against the project root before touching
  the goal or loading the thread.

## Remote server allowlist

Use `--codex-mcp-servers` or `MCP_AGENTS_CODEX_MCP_SERVERS`. For each named
top-level `[mcp_servers.<name>]`, copy only these settings.

- A canonical HTTPS `url` without userinfo, query string or fragment. Reject
  literal loopback hosts after URL canonicalization. There is no DNS lookup,
  so a DNS or `/etc/hosts` alias to loopback can go undetected.
- Tools whose source `approval_mode` is exactly `approve`, as both
  `enabled_tools` and per-tool `approval_mode`.
- Positive `startup_timeout_sec` and `tool_timeout_sec` values.

Reject missing servers, stdio servers, invalid or disallowed URLs, credential
settings and servers with zero approved tools. Fail child startup with
redacted `codex_app_server_unavailable`. Never copy `command`, headers,
`bearer_token_env_var`, `oauth` or credential files. OAuth works only through
a keyring keyed by the unchanged server name and URL. The loopback HTTP
daemon requires a bearer token that the allowlist cannot forward.

When either allowlist adds servers, write top-level
`mcp_optional_startup_grace_ms` so the first turn can see still-starting
servers. Use the source's non-negative integer or default to `0`. Reject
invalid values with a redacted startup error. Omit the key without servers.

## Plugin allowlist

Use `--codex-plugins` or `MCP_AGENTS_CODEX_PLUGINS` to expose approved remote
servers from installed plugins. Keep `features.plugins = false` in the
generated config, omit `[plugins]` and `[marketplaces]`, and never copy
plugin files into the isolated home.

1. Require each named `plugin@marketplace` to be enabled in the source config
   with exactly one installed version under `plugins/cache/<marketplace>/<plugin>/`.
   Fail closed if this undocumented Codex layout changes.
2. Read the union of `mcp.json`, `.mcp.json` and the manifests' `mcpServers`.
   Require regular files of at most 1 MiB. Use `O_NOFOLLOW` on POSIX and
   keep the `lstat` checks on Windows.
3. Accept only declarations containing a URL and optional HTTP `type`.
   Apply the same URL rules as for remote servers. Write a plain top-level
   `[mcp_servers.<name>]` entry with just the URL and approved tools from the
   source override. A difference in server resolution with Codex may omit
   a server but must never grant additional access.
4. Reject `codex_apps` in both allowlists because Codex handles it specially.
   Reject name collisions across plugins or with the server allowlist at
   startup. Limit skip logs to 20 per plugin per generation. Keep paths and
   raw filesystem errors out of refusal messages.

A trusted project or system `/etc/codex/config.toml` can set
`features.plugins = true`. With ChatGPT auth, Codex could then sync
account-installed plugins into the isolated home. Trusted projects can
also add stdio servers.

## Provider settings

Mirror only allowlisted keys from the source `[model_providers.<id>]`
selected by `model_provider`. Drop the rest, including `http_headers`, and
log only the names to stderr. Refuse child startup with a redacted
`codex_app_server_unavailable` when authentication depends on unmirrored
`experimental_bearer_token`, `auth` or credential-named `http_headers`.

- Copy `base_url` and `query_params` verbatim. Reject a `base_url` containing
  userinfo, a query string or a fragment.
- Require variable names for `env_key` and `env_http_headers` values.
  Add those names to `shell_environment_policy.exclude`. A trusted project
  can replace this policy.

## Forwarded headers

`--forward-headers` or `MCP_AGENTS_FORWARD_HEADERS` is off by default.
It requires the Codex provider, `--transport http` and a mirrored custom
`model_provider`. Otherwise it stays inert with one log line.

Use only `forwardedConfig` to merge matching incoming headers into the
thread's nested `config.model_providers.<id>.http_headers` on `thread/start`,
`thread/resume` and `thread/fork`. Pass `forwarded` through every new
resume or fork path. Codex applies resume config only on cold load and
does not persist it. Headers therefore bind to the thread's load.

- Refuse credential-like or reserved patterns at startup. Filter again
  per request for credential words, reserved names and prefixes, and names
  over 64 characters, excluding a prefix pattern's trailing `*`.
- Require nonempty values of at most 256 printable ASCII characters,
  including spaces.
- Drop names already present in provider `http_headers` or `env_http_headers`
  before taking the first 16 matches alphabetically. This applies even when
  the variable is unset or the bridge omits the original header.
- Keep values only in thread config. Never log them or write them to
  sidecars, state files or job records.
