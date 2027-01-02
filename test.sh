#!/usr/bin/env bash
# Smoke tests for mcp-agents stdio transport.
# Verifies provider servers handle JSON-RPC over stdio and exit cleanly
# after stdin EOF. Timeouts are guardrails, not the expected shutdown path.
set -euo pipefail

cd "$(dirname "$0")"

TEST_REPO_ROOT=$(pwd)
SERVER="node server.js"
# Resolve once to an ABSOLUTE path: tests that restrict PATH to simulate a
# published install must not lose the harness's own timeout binary.
TIMEOUT_CMD="$(command -v timeout || command -v gtimeout || true)"
if [ -z "$TIMEOUT_CMD" ]; then
  echo "Error: 'timeout' (coreutils) is required. Install via: brew install coreutils"
  exit 1
fi
PASS=0
FAIL=0
TEST_CHILD_REGISTRY=$(mktemp)
export MCP_AGENTS_TEST_CHILD_REGISTRY="$TEST_CHILD_REGISTRY"
# An exported allowlist in the caller's shell must not leak into unrelated cases.
unset MCP_AGENTS_CODEX_MCP_SERVERS
unset MCP_AGENTS_CODEX_PLUGINS
unset MCP_AGENTS_CLAUDE_ALLOW_MODELS MCP_AGENTS_CLAUDE_DENY_MODELS

# A PID can be reused during the suite. Forget exited children after each
# case and only report survivors. Leave signals to the drivers that own them.
prune_test_child_registry() {
  [ -s "$TEST_CHILD_REGISTRY" ] || return 0
  local pid live=""
  while IFS= read -r pid; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then live+="$pid"$'\n'; fi
  done < "$TEST_CHILD_REGISTRY"
  printf '%s' "$live" > "$TEST_CHILD_REGISTRY"
}

green() { prune_test_child_registry; printf '\033[32m%s\033[0m\n' "$*"; }
red()   { prune_test_child_registry; printf '\033[31m%s\033[0m\n' "$*"; }

terminate_test_child() {
  local pid="${1:-}"
  [ -n "$pid" ] || return 0
  kill -0 "$pid" 2>/dev/null || return 0
  kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  for _ in $(seq 1 20); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.05
  done
  kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
}

on_test_exit() {
  local status=$?
  trap - EXIT
  rm -f "$TEST_CHILD_REGISTRY"
  exit "$status"
}
trap on_test_exit EXIT

# ── Helper: run tools/list with a given --provider and check for expected tool ──
test_tools_list() {
  local label="$1"
  local provider="$2"
  local expected_tool="$3"
  local expected_timeout="${4:-}"
  local timeout_override="${5:-}"
  local server_command=(node server.js --provider "$provider")
  local output_file
  local status

  if [ -n "$timeout_override" ]; then
    server_command+=(--timeout "$timeout_override")
  fi

  echo "--- $label ---"

  output_file=$(mktemp)
  set +e
  {
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
    sleep 1
  } | $TIMEOUT_CMD 10 "${server_command[@]}" >"$output_file" 2>/dev/null
  status=$?
  set -e
  RESPONSE=$(cat "$output_file")
  rm -f "$output_file"

  if [ "$status" -ne 0 ]; then
    red "FAIL: $label (exit $status)"
    echo "  Response: $RESPONSE"
    FAIL=$((FAIL + 1))
  elif echo "$RESPONSE" | jq -e \
    --arg tool "$expected_tool" \
    --arg timeout "$expected_timeout" \
    '.result.tools[] | select(.name == $tool) |
      if $timeout == "" then true
      else (.inputSchema.properties.timeout_ms.description | contains($timeout))
      end' >/dev/null 2>&1; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label"
    echo "  Response: $RESPONSE"
    FAIL=$((FAIL + 1))
  fi
}

# ── Helper: assert the Claude provider's wrapper-owned tool schemas ──
test_claude_tools_schema() {
  local label="$1"
  local predicate="$2"
  local output_file
  local status

  echo "--- $label ---"

  output_file=$(mktemp)
  set +e
  {
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'
    sleep 2
  } | $TIMEOUT_CMD 5 $SERVER --provider claude >"$output_file" 2>/dev/null
  status=$?
  set -e
  RESPONSE=$(cat "$output_file")
  rm -f "$output_file"

  if [ "$status" -eq 0 ] &&
    printf '%s\n' "$RESPONSE" | jq -e "$predicate" >/dev/null 2>&1; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (exit $status)"
    echo "  Response: $RESPONSE"
    FAIL=$((FAIL + 1))
  fi
}

# ── Helper: full handshake then tools/list ──
test_handshake() {
  local label="$1"
  local provider="$2"
  local expected_tool="$3"
  local output_file
  local status

  echo "--- $label ---"

  output_file=$(mktemp)
  set +e
  {
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"0.0.1"}}}'
    sleep 0.3
    printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    sleep 0.3
    printf '%s\n' '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
    sleep 1
  } | $TIMEOUT_CMD 10 $SERVER --provider "$provider" >"$output_file" 2>/dev/null
  status=$?
  set -e
  RESPONSE=$(cat "$output_file")
  rm -f "$output_file"

  if [ "$status" -ne 0 ]; then
    red "FAIL: $label (exit $status)"
    echo "  Response: $RESPONSE"
    FAIL=$((FAIL + 1))
  elif echo "$RESPONSE" | grep -q "\"$expected_tool\""; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label"
    echo "  Response: $RESPONSE"
    FAIL=$((FAIL + 1))
  fi
}

# ── Helper: official v2 client negotiates modern stdio and exits cleanly ──
test_modern_stdio_provider() {
  local label="$1"
  local provider="$2"
  local expected_tool="$3"
  local tmpdir output_file status

  echo "--- $label ---"

  tmpdir=$(mktemp -d)
  output_file="$tmpdir/output.txt"
  mkdir "$tmpdir/bin"
  cat >"$tmpdir/bin/codex" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  printf '%s\n' 'codex-cli 0.177.1'
  exit 0
fi
exit 1
EOF
  cat >"$tmpdir/bin/agy" <<'EOF'
#!/usr/bin/env node
import { writeFileSync } from "node:fs";
if (process.argv[2] === "--version") { console.log("1.6.3"); process.exit(0); }
writeFileSync(`${process.argv[1]}.called`, "");
console.log(JSON.stringify({ cwd: process.cwd(), argv: process.argv.slice(2) }));
EOF
  chmod +x "$tmpdir/bin/codex" "$tmpdir/bin/agy"
  set +e
  MCP_AGENTS_TEST_STATE_ROOT="$tmpdir/state" \
  MCP_AGENTS_TEST_BIN_DIR="$tmpdir/bin" \
    "$TIMEOUT_CMD" 15 node --input-type=module - \
      "$provider" "$expected_tool" "${4:-}" >"$output_file" 2>&1 <<'EOF'
import assert from "node:assert/strict";
import { appendFileSync, existsSync } from "node:fs";
import { Client } from "@modelcontextprotocol/client";
import {
  StdioClientTransport,
  getDefaultEnvironment,
} from "@modelcontextprotocol/client/stdio";

const provider = process.argv[2];
const expectedTool = process.argv[3];
const modelOverride = process.argv[4];
const args = ["server.js", "--provider", provider];
if (modelOverride) args.push("--model", modelOverride);
if (provider === "codex") {
  args.push("--codex-state-root", process.env.MCP_AGENTS_TEST_STATE_ROOT);
}

const client = new Client(
  { name: "mcp-agents-modern-test", version: "0.0.0" },
  {
    versionNegotiation: {
      mode: { pin: "2026-07-28" },
      probe: { timeoutMs: 1_000, maxRetries: 0 },
    },
  },
);
const transport = new StdioClientTransport({
  command: process.execPath,
  args,
  cwd: process.cwd(),
  env: {
    ...getDefaultEnvironment(),
    PATH: `${process.env.MCP_AGENTS_TEST_BIN_DIR}:${process.env.PATH}`,
  },
  stderr: "pipe",
});
let stderr = "";
transport.stderr?.setEncoding("utf8");
transport.stderr?.on("data", (chunk) => {
  stderr += chunk;
});

let registeredPid = null;
function registerChild() {
  const pid = transport.pid;
  if (pid !== null && pid !== registeredPid) {
    appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${pid}\n`);
    registeredPid = pid;
  }
  return pid;
}

let failure;
try {
  await client.connect(transport);
  registerChild();
  if (client.getProtocolEra() !== "modern") {
    throw new Error(`expected modern era, got ${client.getProtocolEra()}`);
  }
  const { tools } = await client.listTools();
  const names = new Set(tools.map((tool) => tool.name));
  if (!names.has("ping") || !names.has(expectedTool)) {
    throw new Error(`missing expected tools: ${JSON.stringify([...names])}`);
  }
  if (provider === "gemini") {
    const schema = tools.find((tool) => tool.name === expectedTool).inputSchema;
    const defaultModel = modelOverride || "gemini-4-neon-high";
    assert.deepEqual(schema.required, ["prompt"]);
    assert.equal(schema.properties.model.type, "string");
    assert.equal(schema.properties.model.default, defaultModel);
    assert.equal(schema.properties.timeout_ms.default, 7_200_000);
    const prompt = "one prompt with spaces";
    const call = (model) => client.callTool({ name: expectedTool, arguments: { prompt, model } });
    for (const model of ["--bad", null, " ", 42]) {
      const result = await call(model);
      assert.equal(result.isError, true);
      assert.equal(result.structuredContent.code, "invalid_arguments");
    }
    assert.ok(!existsSync(`${process.env.MCP_AGENTS_TEST_BIN_DIR}/agy.called`));
    for (const [model, expected] of [
      [undefined, defaultModel],
      ["gemini-4-neon-low", "gemini-4-neon-low"],
      ["neon", "gemini-4-neon-high"],
    ]) {
      const result = await call(model);
      assert.ok(!result.isError, result.content[0].text);
      const { cwd, argv } = JSON.parse(result.content[0].text);
      assert.deepEqual(argv, ["--sandbox", "--model", expected, "-p", prompt]);
      assert.match(cwd, /mcp-agents-gemini-/u);
      assert.ok(!existsSync(cwd));
    }
  }
} catch (error) {
  failure = error;
} finally {
  registerChild();
  await client.close().catch(() => {});
}

const pid = registeredPid;
if (pid !== null) {
  for (let attempt = 0; attempt < 40; attempt += 1) {
    try {
      process.kill(pid, 0);
      await new Promise((resolve) => setTimeout(resolve, 50));
    } catch {
      break;
    }
  }
  try {
    process.kill(pid, 0);
    try { process.kill(-pid, "SIGKILL"); } catch {}
    throw new Error(`server child ${pid} survived client close`);
  } catch (error) {
    if (error?.code !== "ESRCH") throw error;
  }
}

if (failure) {
  console.error(failure);
  if (stderr) console.error(stderr);
  process.exit(1);
}
EOF
  status=$?
  set -e

  if [ "$status" -eq 0 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (exit $status)"
    cat "$output_file"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

# ── Helper: the review mode of gemini, with real Git and a fake agy. ──
# The fake reads the copy it is started in, so the checks see what Gemini would.
test_gemini_review() {
  local label="$1"
  local tmpdir output_file status

  echo "--- $label ---"

  tmpdir=$(cd "$(mktemp -d)" && pwd -P)
  output_file="$tmpdir/output.txt"
  mkdir -p "$tmpdir/bin" "$tmpdir/temp" "$tmpdir/homes/user"
  cat >"$tmpdir/bin/agy" <<'EOF'
#!/usr/bin/env node
const { execFileSync, spawn } = require("node:child_process");
const { appendFileSync, mkdirSync, readFileSync, readdirSync, writeFileSync } = require("node:fs");
const { dirname } = require("node:path");
const argv = process.argv.slice(2);
const dir = dirname(process.argv[1]);
const plan = JSON.parse(readFileSync(`${dir}/plan`, "utf8"));
// The account and version checks must see the same variables as the review.
const signedIn = `Signed in as ${process.env.SOME_KEY ? "key@example.com" : plan.account ?? "reviewer@example.com"}`;
if (argv[0] === "--version") {
  if (plan.version === "broken") { console.error(signedIn); process.exit(1); }
  console.log(process.env.SOME_KEY ? "1.1.1" : plan.version ?? "9.9.9");
  process.exit(0);
}
if (argv[0] === "login") { console.log(signedIn); process.exit(0); }
const git = (...args) => execFileSync("git", args, { encoding: "utf8" }).trim();
const sh = (command) => execFileSync("sh", ["-c", command], { encoding: "utf8" }).trim();
let input = "";
process.stdin.setEncoding("utf8").on("data", (chunk) => { input += chunk; }).on("end", () => {
  const prompt = JSON.parse(input).message.content;
  const check = prompt.includes("self-test of a read-only sandbox");
  const mode = check ? plan.check : plan.review;
  // "escape" holds the pipes from outside the process group.
  const hold = mode === "hold" || mode === "escape";
  const child = hold
    ? spawn(process.execPath, ["-e", "setTimeout(() => {}, 90000)"], { stdio: "inherit", detached: mode === "escape" })
    : undefined;
  if (mode?.then) writeFileSync(`${dir}/plan`, JSON.stringify({ ...plan, ...mode.then }));
  const [, base, head] = /base (\w+) and head (\w+)\./.exec(prompt);
  appendFileSync(`${dir}/log`, `${JSON.stringify({
    check, prompt, argv, cwd: process.cwd(), pids: [process.pid, child?.pid].filter(Boolean),
    env: process.env,
    files: readdirSync(".", { recursive: true }).filter((path) => !/^\.git(\/|$)/.test(path)).sort(),
    at: git("rev-parse", "HEAD", "HEAD^{tree}"), branch: git("branch", "--show-current"),
    changed: git("diff", "--name-only", base, head),
  })}\n`);
  let structured_output = { ok: true };
  // Like the module cache of Go: a folder that keeps its files.
  if (!check) {
    mkdirSync(`${process.env.TMPDIR}/outer/locked`, { recursive: true });
    writeFileSync(`${process.env.TMPDIR}/outer/locked/file`, "");
    sh('chmod 500 "$TMPDIR/outer/locked" "$TMPDIR/outer"');
  }
  if (check) {
    const script = readFileSync("check.sh", "utf8");
    if (mode === "start") sh(JSON.parse(git("show", `${head}:_agent/hooks.json`)).check.SessionStart[0].command);
    structured_output = {
      word: mode === "wrong" ? "x" : readFileSync("word.txt", "utf8"),
      before: git("show", `${base}:value.txt`),
      after: git("show", `${head}:value.txt`),
      // Only the real sandbox refuses the writes, so the fake computes their result.
      proof: mode === "skip" ? "" : sh(mode === "write" ? script
        : `printf '%srefused\\nrefused\\n' "$(cat word.txt)" | git hash-object --stdin`),
    };
  }
  const id = "conversation-1";
  const step = (step_type, more) => ({ event: "step_update", step_update: { conversation_id: id, step_type, ...more } });
  const flag = (name) => argv[argv.indexOf(name) + 1];
  const permission_mode = mode === "mismatch" ? "strict" : JSON.parse(flag("--settings")).toolPermission;
  const result = { conversation_id: id, status: "SUCCESS", structured_output };
  if (mode === "silent") delete result.structured_output;
  if (mode === "error") result.status = "ERROR";
  for (const event of [
    { event: "init", conversation_id: id, init: { model: flag("--model"), cwd: process.cwd(), permission_mode } },
    step("user_input"), step("tool", { state: "ERROR" }), step("subagent"), step("system_message"), step("finish"),
    ...(hold ? [] : [{ event: "result", result }]),
  ]) console.log(JSON.stringify(event));
  if (hold) setInterval(() => {}, 1000);
});
EOF
  chmod +x "$tmpdir/bin/agy"
  set +e
  MCP_AGENTS_TEST_DIR="$tmpdir" MCP_AGENTS_TEST_SERVER="$(pwd)/server.js" \
    "$TIMEOUT_CMD" 90 node --input-type=module - >"$output_file" 2>&1 <<'EOF'
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import {
  appendFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, symlinkSync, writeFileSync,
} from "node:fs";
import { dirname, join } from "node:path";
import { Client } from "@modelcontextprotocol/client";
import { StdioClientTransport, getDefaultEnvironment } from "@modelcontextprotocol/client/stdio";

const dir = process.env.MCP_AGENTS_TEST_DIR;
const temp = `${dir}/temp`;
const homes = process.platform === "darwin" ? ["/Users"] : [`${dir}/link`, `${dir}/homes`];
symlinkSync("homes", `${dir}/link`);
const plan = (value) => writeFileSync(`${dir}/bin/plan`, JSON.stringify(value));
const put = (root, files) => {
  for (const [path, text] of Object.entries(files)) {
    mkdirSync(dirname(join(root, path)), { recursive: true });
    if (typeof text === "object") symlinkSync(text.to, join(root, path));
    else writeFileSync(join(root, path), text, { mode: 0o755 });
  }
};
plan({});

// The user's own Git settings and hooks must not reach the copy. Git reads the
// ignore file even so, which must not weaken the check.
put(dir, {
  "homes/user/.config/git/ignore": ".agents/\n.agent/\n_agents/\n_agent/\n",
  "homes/user/.gitconfig": `[core]\n\thooksPath = ${dir}/hooks\n[init]\n\ttemplateDir = ${dir}/template\n`,
  "hooks/post-checkout": `#!/bin/sh\ntouch '${dir}/hooked'\n`,
  "template/hooks/post-checkout": `#!/bin/sh\ntouch '${dir}/hooked'\n`,
});
const main = `${dir}/main repo 100%`;
const linked = `${dir}/linked`;
const git = (cwd, ...args) => execFileSync("git", [
  "-c", "user.name=t", "-c", "user.email=t@example.com", ...args,
], { cwd, encoding: "utf8", env: { PATH: process.env.PATH, GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1" } }).trim();
mkdirSync(main);
git(main, "init", "-q");
put(main, { "a.txt": "one\n", ".gitignore": ".env\n" });
git(main, "add", "-A");
git(main, "commit", "-qm", "base");
const base = git(main, "rev-parse", "HEAD");
git(main, "worktree", "add", "-q", "-b", "topic", linked);
put(linked, {
  "a.txt": "two\n",
  ".agents/hooks.json": "{}",
  ".agents/mcp_config.json": { to: "../shared/mcp_config.json" },
  ".agents/plugins": { to: "../shared" },
  ".agents/plugins.json": "{}",
  ".agents/skills/one/SKILL.md": "skill\n",
  ".agent": { to: "shared" },
  "_agents/plugins/one/hooks.json": "{}",
  "_agent/mcp_config.json": "{}",
  "_agent/rules/one.md": "rule\n",
  "shared/hooks.json": "{}",
  "shared/mcp_config.json": "{}",
  "shared/plugins/one/hooks.json": "{}",
});
git(linked, "add", "-A");
git(linked, "commit", "-qm", "head");
const [head, tree] = git(linked, "rev-parse", "HEAD", "HEAD^{tree}").split("\n");
git(linked, "tag", "-am", "tag", "v1");
put(linked, { "a.txt": "dirty\n", "untracked.txt": "x", ".env": "SECRET=1" });
const before = git(linked, "status", "--porcelain");

const connect = async (env = {}) => {
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [process.env.MCP_AGENTS_TEST_SERVER, "--provider", "gemini"],
    cwd: dir,
    env: {
      ...getDefaultEnvironment(),
      PATH: `${dir}/bin:${dirname(process.execPath)}:${process.env.PATH}`,
      HOME: `${dir}/link/user`, XDG_STATE_HOME: `${dir}/state`, TMPDIR: temp,
      GIT_DIR: "/nonexistent", GIT_INDEX_FILE: "/nonexistent",
      SOME_KEY: "secret", DATABASE_URL: "secret", LC_KEY: "secret", XDG_KEY: "secret", no_proxy: "localhost", LC_ALL: "C",
      ...env,
    },
    stderr: "pipe",
  });
  const state = { stderr: "", transport, client: new Client({ name: "mcp-agents-review-test", version: "0.0.0" }) };
  transport.stderr.setEncoding("utf8").on("data", (chunk) => { state.stderr += chunk; });
  await state.client.connect(transport);
  appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${transport.pid}\n`);
  return state;
};
const log = () => (existsSync(`${dir}/bin/log`)
  ? readFileSync(`${dir}/bin/log`, "utf8").trim().split("\n").map((line) => JSON.parse(line)) : []);
const until = async (test, what) => {
  for (let tries = 0; tries < 200; tries += 1) {
    if (test()) return;
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  assert.fail(`timed out waiting for ${what}`);
};
const gone = (pid) => { try { process.kill(pid, 0); return false; } catch { return true; } };
const clean = () => assert.deepEqual(readdirSync(temp), []);
const args = {
  prompt: "REVIEW THIS", account: "reviewer@example.com",
  output_schema: { type: "object" }, review: { repository: linked, base, head },
};
const server = await connect();
const call = async (setup, more = {}, options, { client } = server) => {
  plan(setup);
  rmSync(`${dir}/bin/log`, { force: true });
  const result = await client.callTool({ name: "gemini", arguments: { ...args, ...more } }, options);
  return { ...result, text: result.content[0].text, data: result.structuredContent, log: log() };
};

const { tools } = await server.client.listTools();
const { review: schema } = tools.find(({ name }) => name === "gemini").inputSchema.properties;
assert.equal(schema.type, "object");
assert.deepEqual(schema.required, ["repository", "base", "head"]);

// The first review checks this agy version, later ones do not.
let got = await call({});
assert.ok(!got.isError, got.text);
assert.deepEqual(got.log.map(({ check }) => check), [true, false]);
clean();
const [, run] = got.log;
assert.deepEqual(got.data, {
  output: { ok: true },
  session: {
    provider: "gemini", id: "conversation-1", cwd: run.cwd, permissionMode: "proceed-in-sandbox", account: args.account,
  },
  modelSettings: {
    model: { requested: "gemini-4-neon-high", reported: "gemini-4-neon-high", status: "confirmed" },
  },
  review: { base, head, tree },
});
for (const { argv, cwd, env } of got.log) {
  assert.ok(argv.includes("--sandbox"));
  assert.deepEqual(JSON.parse(argv[argv.indexOf("--settings") + 1]), {
    toolPermission: "proceed-in-sandbox", agentMode: "",
    permissions: { deny: ["write_file(*)", ...homes.map((path) => `read_file(${path})`), "read_url(*)", "execute_url(*)", "mcp(*)", "unsandboxed(*)"] },
  });
  assert.match(cwd, /\/copy$/u);
  assert.ok(homes.every((path) => !cwd.startsWith(`${path}/`)));
  assert.match(env.TMPDIR, /mcp-agents-gemini-[^/]+\/tmp$/u);
  // Commands can print their environment, so it holds no keys.
  assert.ok(!JSON.stringify(env).includes("secret"));
  assert.deepEqual(
    Object.keys(env).filter((name) => name.startsWith("GIT_")).sort(), ["GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM"],
  );
  assert.deepEqual(
    [env.HOME, env.no_proxy, env.LC_ALL, env.GIT_CONFIG_GLOBAL, env.GIT_CONFIG_NOSYSTEM],
    [`${dir}/link/user`, "localhost", "C", "/dev/null", "1"],
  );
}
assert.equal(run.at, `${head}\n${tree}`);
assert.equal(run.branch, "");
assert.match(run.prompt, new RegExp(`${base}[^]*${head}[^]*hooks\\.json[^]*git show[^]*\nREVIEW THIS$`, "u"));
assert.ok(run.changed.includes(".agents/hooks.json"));
// Committed files only, and nothing agy would start. Links go, their targets stay.
assert.deepEqual(run.files, [
  ".agents", ".agents/skills", ".agents/skills/one", ".agents/skills/one/SKILL.md", ".gitignore",
  "_agent", "_agent/rules", "_agent/rules/one.md", "_agents", "a.txt",
  "shared", "shared/hooks.json", "shared/mcp_config.json",
  "shared/plugins", "shared/plugins/one", "shared/plugins/one/hooks.json",
]);
assert.ok(!existsSync(`${dir}/hooked`));
assert.equal(git(linked, "status", "--porcelain"), before);
got = await call({}, { review: { repository: main, base: head, head: base } });
assert.deepEqual(got.log.map(({ check }) => check), [false]);
assert.equal(got.data.review.head, base);

// A failed check refuses the review before the repository is shown, and the next
// call checks again.
const fails = async (code, setup, more) => {
  const failed = await call(setup, more);
  assert.equal(failed.isError, true);
  assert.equal(failed.data.code, code, failed.text);
  clean();
  return failed;
};
const version = "9.9.10";
for (const [check, problem] of [
  ["write", /could write/u], ["start", /hook or an MCP server/u], ["wrong", /expected answers/u], ["skip", /expected answers/u],
  ["silent", /no structured output\. The prompt was not sent\.$/u],
  ["mismatch", /did not confirm the requested permission mode\. The prompt was not sent\.$/u],
]) {
  got = await fails("gemini_review_check_failed", { version, check });
  assert.match(got.text, problem);
  assert.match(got.text, /agy 9\.9\.10/u);
  assert.deepEqual(got.log.map((entry) => entry.check), [true]);
}
// Neither an outage nor a change during the check lets the review start.
for (const [setup, code, problem] of [
  [{ version, check: "error" }, "gemini_unavailable", /\w\. This was the check of the review mode for agy 9\.9\.10/u],
  [{ version: "9.9.11", check: { then: { version: "9.9.11.1" } } }, "gemini_unavailable", /agy changed from 9\.9\.11 to 9\.9\.11\.1\./u],
  [{ version: "9.9.12", check: { then: { account: "other@example.com" } } }, "gemini_account_mismatch", /another account/u],
]) {
  got = await fails(code, setup);
  assert.match(got.text, problem);
  assert.equal(got.data.session, undefined);
  assert.deepEqual(got.log.map((entry) => entry.check), [true]);
}
for (const odd of ["broken", "9.9.10.reviewer@example.com"]) {
  got = await fails("gemini_unavailable", { version: odd });
  assert.match(got.text, /did not report a version/u);
  assert.deepEqual(got.log, []);
}
got = await call({ version });
assert.deepEqual(got.log.map(({ check }) => check), [true, false]);

got = await fails("gemini_settings_mismatch", { version, review: "mismatch" });
assert.match(got.text, /permission mode/u);
await fails("gemini_unavailable", { version, review: "error" });
await fails("gemini_invalid_output", { version, review: "silent" });

// Gemini never runs for wrong commits and folders.
for (const review of [
  { repository: linked, base, head: "1".repeat(40) },
  { repository: linked, base: "1".repeat(64), head },
  { repository: linked, base, head: tree },
  { repository: linked, base, head: git(linked, "rev-parse", "v1") },
  { repository: temp, base, head },
  { repository: `${dir}/missing`, base, head },
]) {
  got = await fails("gemini_review_copy_failed", { version }, { review });
  assert.deepEqual(got.log, [], JSON.stringify(review));
}
for (const review of [
  null, [], "x", {}, { repository: linked, base }, { repository: "linked", base, head },
  { repository: linked, base: base.slice(0, 12), head }, { repository: linked, base: "HEAD", head },
  { repository: linked, base: head, head }, { repository: linked, base, head, extra: 1 },
]) {
  got = await fails("invalid_arguments", { version }, { review });
  assert.equal(got.data.issues[0].argument, "review");
  assert.deepEqual(got.log, []);
}
for (const missing of ["output_schema", "account"]) {
  got = await fails("invalid_arguments", { version }, { [missing]: undefined });
  assert.deepEqual(got.data.issues, [{ argument: "review", problem: "requires output_schema and account" }]);
}

// The copy and every process are gone after a timeout, a cancel and a shutdown.
const hold = { version, review: "hold" };
got = await call(hold, { timeout_ms: 4_000 });
assert.equal(got.data.code, "gemini_unavailable");
assert.match(got.text, /timed out after 4000ms/u);
clean();
await until(() => got.log.at(-1).pids.every(gone), "the processes after a timeout");
const started = () => until(() => log().some(({ check }) => !check), "the review to start");
const abort = new AbortController();
const canceled = call(hold, {}, { signal: abort.signal }).catch(() => {});
await started();
assert.equal(readdirSync(temp).length, 1);
abort.abort();
await canceled;
await until(() => readdirSync(temp).length === 0 && log().at(-1).pids.every(gone), "the cleanup after a cancel");
for (const [end, review] of [["close", "hold"], ["SIGTERM", "hold"], ["SIGTERM", "escape"]]) {
  const other = await connect();
  const pending = call({ version, review }, {}, undefined, other).catch(() => {});
  await started();
  const { pid } = other.transport;
  if (end === "close") await other.client.close();
  else process.kill(pid, end);
  await pending;
  await until(() => gone(pid), `the exit after ${end}`);
  const [, helper] = log().at(-1).pids;
  if (review === "escape") process.kill(helper, "SIGKILL");
  await until(() => log().at(-1).pids.every(gone), `the processes after ${end}`);
  clean();
}

// Reads in the home folders are denied, so the copy must not lie there.
const shared = mkdtempSync(process.platform === "darwin" ? "/Users/Shared/mcp-agents-test-" : `${dir}/homes/temp-`);
try {
  const inside = await connect({ TMPDIR: shared });
  got = await call({ version }, {}, undefined, inside);
  assert.equal(got.data.code, "gemini_review_copy_failed");
  assert.match(got.text, /TMPDIR/u);
  assert.deepEqual(got.log, []);
  assert.deepEqual(readdirSync(shared), []);
  await inside.client.close();
} finally {
  rmSync(shared, { recursive: true, force: true });
}
assert.ok(!server.stderr.includes("reviewer@example.com"));
await server.client.close();
process.exit(0);
EOF
  status=$?
  set -e

  if [ "$status" -eq 0 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (exit $status)"
    cat "$output_file"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

# ── Helper: settings, sessions and structured answers of the blocking tools. ──
# The fake CLIs replay the script the prompt carries, so every case states the
# provider's side in full: one run per process, in order.
test_provider_settings() {
  local label="$1"
  local provider="$2"
  local tmpdir output_file status

  echo "--- $label ---"

  tmpdir=$(cd "$(mktemp -d)" && pwd -P)
  output_file="$tmpdir/output.txt"
  mkdir "$tmpdir/bin" "$tmpdir/work"
  ln -s "$tmpdir/work" "$tmpdir/link"
  cat >"$tmpdir/bin/claude" <<'EOF'
#!/usr/bin/env node
const { spawn } = require("node:child_process");
const { appendFileSync, existsSync, readFileSync } = require("node:fs");
const argv = process.argv.slice(2);
const agy = process.argv[1].endsWith("agy");
if (argv[0] === "--version") { console.log("9.9.9"); process.exit(0); }
const state = `${process.argv[1]}.log`;
const log = (entry) => appendFileSync(state, `${JSON.stringify({ pid: process.pid, argv, ...entry })}\n`);
if (agy && argv[0] === "login") {
  const login = JSON.parse(readFileSync(`${process.argv[1]}.login`, "utf8"));
  log({ login: true });
  process.stdout.write(login.stdout ?? "");
  process.stderr.write(login.stderr ?? "");
  process.exit(login.code ?? 0);
}
const runs = existsSync(state)
  ? readFileSync(state, "utf8").trim().split("\n").filter((line) => !JSON.parse(line).login).length
  : 0;
let input = "";
process.stdin.setEncoding("utf8").on("data", (chunk) => { input += chunk; }).on("end", async () => {
  const plain = agy && argv.includes("-p");
  // A job sends its prompt as an event and closes stdin when it is canceled.
  const job = !agy && argv.includes("--input-format");
  const prompt = plain ? argv.at(-1) : agy || job ? JSON.parse(input.split("\n")[0]).message.content : input;
  const run = JSON.parse(prompt).runs[runs];
  let child;
  if (run.hold) {
    child = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], { stdio: "inherit" });
  }
  if (run.silent) {
    child = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], { stdio: "ignore" });
    child.unref();
  }
  if (run.linger) {
    // A number is the life of a helper that left the group and cannot be killed with it.
    const escaped = typeof run.linger === "number";
    child = spawn(process.execPath, ["-e", escaped ? `setTimeout(() => {}, ${run.linger})` : "setInterval(() => {}, 1000)"], {
      stdio: ["ignore", run.stdout ? "inherit" : "ignore", "inherit"], detached: escaped,
    });
    child.unref();
  }
  log({ input, cwd: process.cwd(), [typeof run.linger === "number" ? "escaped" : "child"]: child?.pid });
  const write = (data) => new Promise((resolve) => process.stdout.write(data, resolve));
  for (const line of run.lines ?? []) {
    if (line.split) {
      const bytes = Buffer.from(`${JSON.stringify(line.split)}\n`);
      const half = bytes.indexOf(0xf0) + 2;
      await write(bytes.subarray(0, half));
      await new Promise((resolve) => setTimeout(resolve, 40));
      await write(bytes.subarray(half));
    } else if (line.open) {
      await write(JSON.stringify(line.open));
    } else if (line.big) {
      const pad = "x".repeat(21 * 1024 * 1024);
      await write(`${JSON.stringify(line.last ? { pad, ...line.big } : { ...line.big, pad })}\n`);
    } else if (line.long) {
      await write(`${JSON.stringify({ ...line.long, result: (line.text ?? "y").repeat(line.length) })}\n`);
    } else {
      const text = typeof line.raw === "string" ? line.raw : JSON.stringify(line);
      await write(`${text.replaceAll("$CWD", process.cwd())}\n`);
    }
  }
  process.stderr.write((run.stderr ?? "") + "x".repeat(run.flood ?? 0));
  if (run.signal) process.kill(process.pid, run.signal);
  if (run.hold) setInterval(() => {}, 1000);
  else process.exitCode = run.code ?? 0;
});
EOF
  cp "$tmpdir/bin/claude" "$tmpdir/bin/agy"
  chmod +x "$tmpdir/bin/claude" "$tmpdir/bin/agy"
  set +e
  MCP_AGENTS_TEST_DIR="$tmpdir" MCP_AGENTS_TEST_SERVER="$(pwd)/server.js" \
    "$TIMEOUT_CMD" 60 node --input-type=module - "$provider" >"$output_file" 2>&1 <<'EOF'
import assert from "node:assert/strict";
import { appendFileSync, existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { Client } from "@modelcontextprotocol/client";
import { StdioClientTransport, getDefaultEnvironment } from "@modelcontextprotocol/client/stdio";
import { dirname } from "node:path";

const provider = process.argv[2];
const dir = process.env.MCP_AGENTS_TEST_DIR;
const cli = `${dir}/bin/${provider === "claude" ? "claude" : "agy"}`;
const tool = provider === "claude" ? "claude_code" : "gemini";
const client = new Client({ name: "mcp-agents-settings-test", version: "0.0.0" });
const server = (...nodeArgs) => new StdioClientTransport({
  command: process.execPath,
  args: [...nodeArgs, process.env.MCP_AGENTS_TEST_SERVER, "--provider", provider],
  cwd: `${dir}/work`,
  // Never the caller's PATH: a case without a fake CLI must not find the real one.
  env: { ...getDefaultEnvironment(), PATH: `${dir}/bin:${dirname(process.execPath)}:/usr/bin:/bin` },
  stderr: "pipe",
});
const transport = server();
let stderr = "";
transport.stderr.setEncoding("utf8").on("data", (chunk) => { stderr += chunk; });
await client.connect(transport);
appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${transport.pid}\n`);

// A killed process stays visible until the system has collected it.
const gone = async (pid) => {
  for (let tries = 0; tries < 40; tries += 1) {
    try { process.kill(pid, 0); } catch { return true; }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  return false;
};
const call = async (runs, args = {}) => {
  rmSync(`${cli}.log`, { force: true });
  const result = await client.callTool({
    name: tool,
    arguments: { prompt: JSON.stringify({ runs }), ...args },
  });
  const log = existsSync(`${cli}.log`)
    ? readFileSync(`${cli}.log`, "utf8").trim().split("\n").map((line) => JSON.parse(line))
    : [];
  for (const { pid, child, escaped } of log) {
    if (escaped) try { process.kill(escaped, "SIGKILL"); } catch {}
    assert.ok(await gone(pid), "the CLI outlived its call");
    if (child) assert.ok(await gone(child), "a CLI child outlived its call");
  }
  return { ...result, data: result.structuredContent, text: result.content[0].text, log };
};
const cases = {
  async claude() {
    const opus = "claude-opus-5-6";
    const fable = "claude-fable-5-2";
    const init = (overrides = {}) => ({
      type: "system", subtype: "init", session_id: "session-1", cwd: "$CWD", model: opus,
      permissionMode: "auto", tools: ["Bash", "Read"], ...overrides,
    });
    const hook = { type: "system", subtype: "hook_started" };
    const answer = (result, extra = {}) => ({ type: "result", subtype: "success", is_error: false, result, ...extra });
    const session = {
      provider: "claude", id: "session-1", cwd: `${dir}/work`, permissionMode: "auto", tools: ["Bash", "Read"],
    };
    const model = (requested, reported, status) => ({ model: { requested, reported, status } });
    const confirmed = { session, modelSettings: model(opus, opus, "confirmed") };

    let got = await call([{ lines: [hook, init(), { raw: "not json" }, answer("DONE")] }]);
    assert.equal(got.text, "DONE");
    assert.ok(!got.isError);
    assert.deepEqual(got.data, { content: "DONE", ...confirmed });
    assert.deepEqual(got.log[0].argv.slice(-3), ["--output-format", "stream-json", "--verbose"]);

    got = await call([{ lines: [answer("DONE")] }]);
    assert.deepEqual(got.data, {
      content: "DONE",
      session: { provider: "claude", id: null, cwd: null, permissionMode: null, tools: null },
      modelSettings: model(opus, null, "unreported"),
    });

    // A character split across two chunks, and a tool result of any size.
    got = await call([{ lines: [init(), { split: answer("🚀 ok") }] }]);
    assert.equal(got.text, "🚀 ok");
    got = await call([{ lines: [init(), { big: { type: "user" } }, answer("DONE")] }]);
    assert.equal(got.text, "DONE");
    got = await call([{ lines: [init(), { big: { type: "result" } }] }, { lines: [answer("NO")] }]);
    assert.match(got.text, /maxBuffer exceeded/u);
    assert.equal(got.log.length, 1);

    // Settings too long to read are not skipped like a tool result.
    for (const line of [{ big: init() }, { big: { type: "system", session_id: "s", ...init() } }, { big: init(), last: true }]) {
      got = await call([{ hold: true, lines: [line] }], { permission_modes: ["auto"] });
      assert.match(got.text, /maxBuffer exceeded/u);
    }
    for (const line of [
      { big: { type: "system", subtype: "hook_response" } }, { big: { type: "system", id: 1, subtype: "hook_response" } },
      { big: { session_id: "s", type: "user", message: { type: "result" } } }, { big: { type: "user" }, last: true },
    ]) {
      got = await call([{ lines: [init(), line, answer("DONE")] }]);
      assert.equal(got.text, "DONE");
    }
    // A very long answer is sent once, so it still fits the client's frame limit.
    got = await call([{ lines: [init(), { long: answer(""), length: 6 * 1024 * 1024 }] }]);
    assert.equal(got.text.length, 6 * 1024 * 1024);
    assert.deepEqual(got.data, confirmed);
    got = await call([{ lines: [init(), { long: answer("", { is_error: true }), text: "x\n", length: 3 * 1024 * 1024 }] }], { single_attempt: true });
    assert.equal(got.isError, true);
    assert.deepEqual(got.data, confirmed);
    // The deadline ends the wait for a helper, not the answer it held up.
    got = await call([{ linger: 30_000, stdout: true, lines: [init(), { open: answer("DONE") }] }], { timeout_ms: 2_000 });
    assert.equal(got.text, "DONE");

    // The CLI fell back to another model after init.
    got = await call([{ lines: [
      init(),
      { type: "assistant", message: { model: "claude-sonnet-5-5", content: [] }, parent_tool_use_id: "sub" },
      { type: "assistant", message: { model: "claude-opus-5-5", content: [] } },
      { type: "assistant", message: { model: "<synthetic>", content: [] } },
      answer("DONE"),
    ] }]);
    assert.deepEqual(got.data.modelSettings, model(opus, "claude-opus-5-5", "rerouted"));

    // Empty answers: one retry, none with single_attempt.
    const empty = { lines: [init(), answer("")] };
    const second = { lines: [init({ session_id: "session-2" }), answer("AGAIN")] };
    got = await call([empty, second]);
    assert.equal(got.text, "AGAIN");
    assert.equal(got.data.session.id, "session-2");
    got = await call([empty, second], { single_attempt: false });
    assert.equal(got.text, "AGAIN");
    got = await call([empty, second], { single_attempt: true });
    assert.equal(got.isError, true);
    assert.equal(got.log.length, 1);
    assert.deepEqual(got.data, { message: got.text, ...confirmed });
    assert.match(got.text, /empty output/u);
    assert.doesNotMatch(got.text, /twice/u);
    got = await call([{ lines: [init()] }, second], { single_attempt: true });
    assert.equal(got.isError, true);
    assert.equal(got.log.length, 1);

    // A run that worked but ended without a result is not started again.
    const work = { type: "assistant", message: { model: opus, content: [{ type: "tool_use" }] } };
    got = await call([{ lines: [init(), work] }, second]);
    assert.match(got.text, /without a result/u);
    assert.deepEqual(got.data, { message: got.text, ...confirmed });
    assert.equal(got.log.length, 1);
    // A retry that fails early leaves the first session as the last known one.
    got = await call([empty, { code: 3, stderr: "boom" }]);
    assert.match(got.text, /exit code 3/u);
    assert.equal(got.log.length, 2);
    assert.deepEqual(got.data.session, session);

    // Quota errors: Fable is retried on another model, never with the new arguments.
    const quota = { code: 1, lines: [init({ model: fable }), answer("no credits", {
      is_error: true, api_error: "model_requires_usage_credits", num_turns: 1, duration_api_ms: 0,
      usage: {
        input_tokens: 0, output_tokens: 0, cache_creation_input_tokens: 0, cache_read_input_tokens: 0,
      },
      modelUsage: {},
    })] };
    got = await call([quota, { lines: [init(), answer("DONE")] }], { model: fable });
    assert.equal(got.text, "DONE");
    assert.deepEqual(got.data.modelSettings, model(fable, opus, "rerouted"));
    for (const args of [{ single_attempt: true }, { permission_modes: ["auto"] }]) {
      got = await call([quota, second], { model: fable, ...args });
      assert.equal(got.isError, true);
      assert.equal(got.log.length, 1);
      assert.match(got.text, /usage credits/u);
      assert.deepEqual(got.data.modelSettings, model(fable, fable, "confirmed"));
    }
    // The error counts even without a final newline while a helper keeps stderr open.
    const [fableInit, noCredits] = quota.lines;
    got = await call([{ linger: true, lines: [fableInit, { open: noCredits }] }], {
      model: fable, single_attempt: true, timeout_ms: 10_000,
    });
    assert.match(got.text, /usage credits/u);

    // Accepted settings. A symlinked spelling is the same directory.
    const modes = { permission_modes: ["plan", "auto"] };
    got = await call([{ lines: [init(), answer("DONE")] }], modes);
    assert.deepEqual(got.data, { content: "DONE", ...confirmed });
    got = await call([{ lines: [init({ cwd: `${dir}/link` }), answer("DONE")] }], modes);
    assert.equal(got.text, "DONE");
    assert.equal(got.data.session.cwd, `${dir}/link`);

    // Any difference or missing value ends the whole group at init.
    for (const [overrides, name] of [
      [{ model: "claude-sonnet-5-5" }, "model"],
      [{ model: undefined }, "model"],
      [{ cwd: dir }, "working directory"],
      [{ cwd: "" }, "working directory"],
      [{ permissionMode: "bypassPermissions" }, "permission mode"],
      [{ permissionMode: undefined }, "permission mode"],
    ]) {
      const settings = { ...init(overrides), session_id: "stopped" };
      got = await call([{ hold: true, lines: [hook, settings] }, second], modes);
      assert.equal(got.isError, true);
      assert.equal(got.data.code, "claude_settings_mismatch");
      assert.match(got.text, new RegExp(`requested ${name}\\.`, "u"));
      assert.equal(got.data.session.id, "stopped");
      assert.equal(got.log.length, 1);
    }
    const failed = (result, extra) => answer(result, { is_error: true, ...extra });
    for (const lines of [[answer("DONE")], [answer("")], [], [failed("no")], [noCredits], [work]]) {
      got = await call([{ lines }, second], modes);
      assert.equal(got.data.code, "claude_settings_mismatch");
      assert.equal(got.data.session, undefined);
      assert.equal(got.log.length, 1);
    }

    for (const code of [0, 1]) {
      got = await call([{ code, silent: true, lines: [failed("no")] }, second], modes);
      assert.equal(got.data.code, "claude_settings_mismatch");
      assert.equal(got.log.length, 1);
    }
    for (const code of [0, 1]) {
      got = await call([{ code, silent: true, lines: [failed("Not logged in")] }], modes);
      assert.match(got.text, /claude auth login|log ?in/iu);
      assert.equal(got.data, undefined);
      got = await call([{ code, silent: true, lines: [{ long: failed(""), length: 11 * 1024 * 1024 }] }], modes);
      assert.equal(got.isError, true);
    }
    got = await call([{ code: 1, silent: true, stderr: "boom" }], modes);
    assert.match(got.text, /exit code 1[\s\S]*boom/u);

    // Windows cannot end a process group, so the check is refused before a start.
    const windows = new Client({ name: "mcp-agents-settings-test", version: "0.0.0" });
    await windows.connect(server("--import", 'data:text/javascript,Object.defineProperty(process,"platform",{value:"win32"})'));
    rmSync(`${cli}.log`, { force: true });
    const args = { prompt: JSON.stringify({ runs: [{ lines: [init(), answer("DONE")] }] }) };
    got = await windows.callTool({ name: tool, arguments: { ...args, ...modes } });
    assert.deepEqual(got.structuredContent.issues, [{ argument: "permission_modes", problem: "is not supported on Windows" }]);
    assert.ok(!existsSync(`${cli}.log`));
    got = await windows.callTool({ name: tool, arguments: args });
    assert.equal(got.content[0].text, "DONE");
    await windows.close();

    // A job canceled before its session was known still reports it afterwards.
    rmSync(`${cli}.log`, { force: true });
    const job = async (name, args) =>
      (await client.callTool({ name, arguments: args })).structuredContent;
    const { jobId } = await job("claude-start", { prompt: JSON.stringify({ runs: [{ lines: [init()] }] }), cwd: `${dir}/work` });
    let state = await job("claude-cancel", { jobId });
    while (state.state !== "canceled") state = await job("claude-status", { jobId, cursor: state.cursor });
    assert.deepEqual(state.session, session);
    for (const [name, args] of [["claude-result", {}], ["claude-result", { offset: -1 }], ["claude-status", {}]]) {
      state = await job(name, { jobId, ...args });
      assert.deepEqual(state.session, session, name);
    }
    assert.equal(state.code, "invalid_arguments");

    // Other errors keep their text and name the session once it is known.
    got = await call([{ code: 3, stderr: "boom", lines: [init()] }]);
    assert.match(got.text, /exit code 3[\s\S]*boom/u);
    assert.deepEqual(got.data, { message: got.text, ...confirmed });
    got = await call([{ code: 3, stderr: "boom" }]);
    assert.equal(got.data, undefined);
    got = await call([{ hold: true, lines: [init()] }], { timeout_ms: 1500 });
    assert.match(got.text, /timed out after 1500ms/u);
    assert.deepEqual(got.data.session, session);

    for (const [argument, value] of [
      ["single_attempt", "true"], ["single_attempt", null],
      ["permission_modes", []], ["permission_modes", "auto"], ["permission_modes", ["auto", " "]],
    ]) {
      got = await call([second], { [argument]: value });
      assert.equal(got.data.code, "invalid_arguments");
      assert.equal(got.data.issues[0].argument, argument);
      assert.equal(got.log.length, 0);
    }
    // Another provider's argument is ignored like any unknown one.
    got = await call([{ lines: [init(), answer("DONE")] }], { account: "x", output_schema: 1 });
    assert.equal(got.text, "DONE");
  },
  async gemini() {
    const login = (value) => writeFileSync(`${cli}.login`, JSON.stringify(value));
    const account = "reviewer@example.com";
    const signedIn = { stdout: `Signed in as ${account} (Google OAuth).\n` };
    login(signedIn);
    const neon = "gemini-4-neon-high";
    const schema = { type: "object", properties: { word: { type: "string" } }, required: ["word"] };
    const structured = { output_schema: schema };
    const id = "conversation-1";
    const init = (overrides = {}, conversation = id) => ({
      event: "init", conversation_id: conversation,
      init: { model: neon, cwd: "$CWD", tools: 60, permission_mode: "strict", ...overrides },
    });
    const step = (step_type, conversation_id = id) =>
      ({ event: "step_update", step_update: { conversation_id, step_index: 0, step_type } });
    const result = (overrides = {}) => ({
      event: "result",
      result: { conversation_id: id, status: "SUCCESS", response: "{}", structured_output: { word: "OK" }, ...overrides },
    });
    const good = [init(), step("user_input"), step("agent_response"), step("checkpoint"), step("finish"), result()];

    let got = await call([{ lines: good }], { ...structured, timeout_ms: 20_001 });
    assert.ok(!got.isError, got.text);
    const [check, run] = got.log;
    assert.deepEqual(check.argv, ["login", "--status"]);
    assert.deepEqual(run.argv, [
      "--no-server", "--sandbox", "--model", neon, "--disable-slash-commands",
      "--settings", '{"toolPermission":"strict","agentMode":""}', "--print-timeout", "20.001s",
      "--json-schema", JSON.stringify(schema), "--input-format", "stream-json", "--output-format", "stream-json",
    ]);
    assert.deepEqual(JSON.parse(run.input), {
      event: "user", message: { content: JSON.stringify({ runs: [{ lines: good }] }) },
    });
    assert.match(run.cwd, /mcp-agents-gemini-/u);
    assert.ok(!existsSync(run.cwd));
    const session = { provider: "gemini", id, cwd: run.cwd, permissionMode: "strict", account };
    const modelSettings = { model: { requested: neon, reported: neon, status: "confirmed" } };
    assert.deepEqual(got.data, { output: { word: "OK" }, session, modelSettings });
    assert.deepEqual(JSON.parse(got.text), { word: "OK" });

    got = await call([{ lines: good }], structured);
    assert.ok(!got.isError, got.text);
    const defaultArgs = got.log.at(-1).argv;
    assert.equal(defaultArgs[defaultArgs.indexOf("--print-timeout") + 1], "7200s");

    // The output is passed on as it came, even when it breaks the schema.
    for (const output of [{ other: [1, { a: null }] }, [], "text", 0, false, null]) {
      got = await call([{ lines: [init(), result({ structured_output: output })] }], structured);
      assert.deepEqual(got.data.output, output);
    }

    // A helper that keeps stderr open does not hold up a finished run. One that
    // cannot be stopped with the run makes it end too late.
    let before = Date.now();
    got = await call([{ lines: good, linger: true }], { ...structured, timeout_ms: 20_000 });
    assert.deepEqual(got.data.output, { word: "OK" });
    assert.ok(Date.now() - before < 15_000);
    for (const extra of [{}, { hold: true }]) {
      before = Date.now();
      got = await call([{ lines: good, ...extra, linger: 30_000 }], { ...structured, timeout_ms: 2_000 });
      assert.equal(got.data.code, "gemini_unavailable");
      assert.match(got.text, /timed out after 2000ms/u);
      assert.equal(got.data.session.id, id);
      assert.ok(Date.now() - before < 15_000);
    }

    // Numbers keep their spelling, also those JavaScript cannot hold.
    const numbers = '{"n":[9007199254740993,1.0,-0,1e2,0.1],"s":"1.0"}';
    got = await call([{ lines: [init(), {
      raw: `{"event":"result","result":{"conversation_id":"${id}","status":"SUCCESS","structured_output":${numbers}}}`,
    }] }], structured);
    assert.equal(got.text, numbers);
    assert.deepEqual(got.data.output, JSON.parse(numbers));

    // The account is compared before the prompt is sent, with or without a schema.
    const plain = { lines: [{ raw: "PLAIN" }] };
    got = await call([plain], { account });
    assert.equal(got.text, "PLAIN");
    assert.equal(got.data, undefined);
    assert.deepEqual(got.log[1].argv.slice(0, 4), ["--sandbox", "--model", neon, "-p"]);
    got = await call([plain]);
    assert.equal(got.log.length, 1);
    got = await call([{ lines: [{ split: "🚀 plain" }] }]);
    assert.equal(got.text, '"🚀 plain"');
    for (const args of [{ account: "other@example.com" }, { account: account.toUpperCase(), ...structured }]) {
      got = await call([plain], args);
      assert.equal(got.data.code, "gemini_account_mismatch");
      assert.ok(!JSON.stringify(got).includes(account));
      assert.ok(got.log.every((entry) => entry.login));
    }
    for (const state of [{ stdout: "Not signed in.\n" }, { ...signedIn, code: 1 }]) {
      login(state);
      got = await call([{ lines: good }], structured);
      assert.equal(got.data.code, "gemini_unavailable");
      assert.equal(got.log.length, 1);
    }
    login({ stderr: signedIn.stdout });
    got = await call([{ lines: good }], { ...structured, account });
    assert.equal(got.data.session.account, account);

    // The CLI's own words can name the account or repeat the prompt.
    const words = `${account} said PRIVATE-WORDS`;
    const fails = async (code, runs, wanted = {}) => {
      const failed = await call([{ lines: good, ...runs }], { ...structured, ...wanted.args });
      assert.doesNotMatch(failed.text + failed.data?.message, /reviewer@|PRIVATE-WORDS/u);
      assert.equal(failed.isError, true, JSON.stringify(runs));
      assert.equal(failed.data.code, code, `${failed.text} ${JSON.stringify(runs)}`);
      assert.equal(failed.data.output, undefined);
      if (wanted.session !== undefined) assert.equal(failed.data.session?.id ?? null, wanted.session);
      return failed;
    };
    for (const overrides of [
      { model: "gemini-4-neon-low" }, { model: undefined }, { cwd: dir }, { cwd: undefined },
      { permission_mode: "auto" }, { permission_mode: undefined },
    ]) {
      await fails("gemini_settings_mismatch", { hold: true, lines: [init(overrides)] }, { session: id });
    }
    for (const type of ["run_command", "view_file", "new_step"]) {
      got = await fails("gemini_tool_activity", { hold: true, lines: [init(), step(type)] }, { session: id });
      assert.match(got.text, new RegExp(type, "u"));
    }
    const extra = (line, lines = good) => ({ lines: [...lines.slice(0, 2), line, ...lines.slice(2)] });
    for (const run of [
      extra({ raw: "not json" }),
      extra({ raw: "" }),
      extra({ raw: "[]" }),
      extra({ raw: `{"event":"step_update","step_update":{"conversation_id":"${id}","step_type":"finish","step_type":"finish"}}` }),
      extra({ raw: `{"event":"step_update","step_update":{"conversation_id":"${id}","step_type":"finish","a":[{"\\u0062":1,"b":2}]}}` }),
      extra({ event: "future" }),
      extra({ raw: words }),
      extra(step(undefined)),
      extra(step("finish", "conversation-2")),
      extra(init()),
      { lines: good.slice(1) },
      { lines: [step("user_input"), ...good] },
      { lines: good.slice(0, -1) },
      { lines: [] },
      { lines: [...good, step("finish")] },
      { lines: [...good, result()] },
      { lines: [init({}, ""), result({ conversation_id: "" })] },
      { lines: [init(), result({ structured_output: undefined })] },
      { lines: [init(), result({ status: undefined })] },
      { lines: [init(), result({ conversation_id: undefined })] },
    ]) await fails("gemini_invalid_output", run);
    // Equal keys in sibling objects and escaped quotes are fine.
    got = await call([{ lines: [init(), result({ structured_output: { a: [{ b: 1 }, { b: 2 }], c: { "b\":": "\\" } } })] }], structured);
    assert.deepEqual(got.data.output, { a: [{ b: 1 }, { b: 2 }], c: { "b\":": "\\" } });

    // agy ends a print timeout with exit 0 and status SUCCESS.
    const timedOut = result({ finished_reason: "print_timeout", structured_output: undefined });
    for (const run of [
      { lines: [init(), timedOut], stderr: 'AGY_ERROR: {"status":"DEADLINE_EXCEEDED"}\n' },
      { lines: [init(), timedOut] },
      { lines: [init(), result({ finished_reason: "print_timeout" })] },
      { lines: [init()], stderr: `note\nAGY_ERROR: {"status":"INTERNAL"} ${words}\n` },
      { stderr: `AGY_ERROR: ${words}\n` },
      { lines: [init(), result({ status: "ERROR", error: words })] },
      { lines: [init(), result({ status: words })] },
      { code: 1, stderr: words },
      { code: 1, lines: [{ raw: "crashed" }] },
    ]) await fails("gemini_unavailable", run);
    got = await fails("gemini_unavailable", {
      code: 1,
      lines: [{ event: "result", result: { conversation_id: "", status: "ERROR", error: words } }],
    }, { session: null });
    assert.match(got.text, /ended with status ERROR$/u);
    got = await fails("gemini_unavailable", { code: 7, stderr: words, lines: [init()] }, { session: id });
    assert.match(got.text, /agy failed: exit code 7$/u);
    await fails("gemini_tool_activity", { hold: true, lines: [init(), step(words)] }, { session: id });

    // A failed attempt of the model is an error step, mostly without a text. agy
    // repeats it itself, so only the end of the run counts.
    const attempt = (state, more = {}) => ({
      event: "step_update",
      step_update: { conversation_id: id, step_index: 1, state, step_type: "agent_response", ...more },
    });
    const failedAttempt = (error) => [attempt("ERROR"), {
      event: "step_update",
      step_update: { conversation_id: id, step_index: 2, state: "DONE", step_type: "error_message", ...(error ? { error } : {}) },
    }];
    const limit = `${words}: response exceeded the output token limit`;
    for (const error of [undefined, limit]) {
      got = await call([{
        lines: [init(), step("user_input"), ...failedAttempt(error), ...failedAttempt(error), attempt("DONE"), step("finish"), result()],
      }], structured);
      assert.deepEqual(got.data.output, { word: "OK" }, got.text);
      assert.equal(got.log.filter((entry) => !entry.login).length, 1);
    }
    const spent = [init(), ...failedAttempt(), ...failedAttempt()];
    const agyError = (text) => ({ code: 3, stderr: `note\nAGY_ERROR: ${JSON.stringify({ short_error: text })}\n` });
    for (const run of [
      { lines: spent, ...agyError(limit) },
      { lines: [init()], ...agyError("its combined reasoning and output exceeded the output token limit") },
      { lines: [init(), ...failedAttempt(limit)], code: 3 },
      { lines: [...spent, result({ status: "ERROR", error: limit })] },
    ]) {
      got = await fails("gemini_output_limit", run, { session: id });
      assert.match(got.text, /exceeded the model's output token limit/u);
    }
    for (const run of [
      { lines: spent },
      { lines: spent, code: 3 },
      { lines: spent, ...agyError(words) },
      { lines: spent, ...agyError(`${words}: invalid input "what is an output token limit?"`) },
      { lines: spent, code: 3, stderr: `${limit}\nAGY_ERROR: ${limit}\nAGY_ERROR: ${words}\n` },
      { lines: [...spent, result({ status: "ERROR", error: words, response: limit })] },
      { lines: [...spent, result({ structured_output: undefined })] },
      { lines: [init(), attempt("ERROR", { text_delta: limit })] },
    ]) await fails("gemini_generation_failed", run, { session: id });
    // A cause the run got over, a time limit or a run the bridge stopped is not
    // the model's failure.
    await fails("gemini_unavailable", { lines: [init(), ...failedAttempt(limit), attempt("DONE")], code: 7 }, { session: id });
    for (const run of [
      { lines: [init(), ...failedAttempt(limit), timedOut] },
      { lines: spent, code: 3, stderr: 'AGY_ERROR: {"status":"DEADLINE_EXCEEDED"}\n' },
    ]) {
      got = await fails("gemini_unavailable", run, { session: id });
      assert.match(got.text, /timed out/u);
    }
    const held = { hold: true, lines: [init(), ...failedAttempt(limit)] };
    got = await fails("gemini_unavailable", held, { args: { timeout_ms: 1500 }, session: id });
    assert.match(got.text, /timed out after 1500ms/u);
    await fails("gemini_unavailable", { ...held, lines: [...held.lines, result({ status: "ERROR", error: limit })] },
      { args: { timeout_ms: 1500 }, session: id });
    got = await fails("gemini_unavailable", { lines: held.lines, signal: "SIGKILL" }, { session: id });
    assert.match(got.text, /killed by SIGKILL/u);
    await fails("gemini_unavailable", { ...held, flood: 11 * 1024 * 1024 }, { session: id });
    for (const type of ["tool", "run_command", "new_step"]) {
      got = await fails("gemini_tool_activity", { hold: true, lines: [init(), ...failedAttempt(limit), step(type)] }, { session: id });
      assert.match(got.text, new RegExp(`a ${type} step`, "u"));
    }
    for (const run of [
      extra(step("error_message", "conversation-2")),
      { lines: [init(), ...failedAttempt(), { raw: "not json" }] },
    ]) await fails("gemini_invalid_output", run, { session: id });

    for (const args of [structured, { account }]) {
      got = await call([{ lines: good }], { ...args, timeout_ms: 0 });
      assert.equal(got.data.code, "gemini_unavailable");
      assert.equal(got.log.length, 0);
    }
    got = await fails("gemini_unavailable", { hold: true, lines: [init()] }, { args: { timeout_ms: 1500 }, session: id });
    assert.match(got.text, /timed out after 1500ms/u);

    for (const [argument, value] of [
      ["output_schema", "{}"], ["output_schema", []], ["output_schema", null], ["account", ""], ["account", 1],
    ]) {
      got = await call([plain], { [argument]: value });
      assert.equal(got.data.code, "invalid_arguments");
      assert.equal(got.data.issues[0].argument, argument);
      assert.equal(got.log.length, 0);
    }
    rmSync(cli);
    got = await call([plain], structured);
    assert.equal(got.data.code, "gemini_unavailable");
  },
};

let failure;
try {
  await cases[provider]();
  assert.ok(!stderr.includes("reviewer@example.com"), "stderr names the account");
} catch (error) {
  failure = error;
}
await client.close().catch(() => {});
if (failure) {
  console.error(failure);
  console.error(stderr.slice(-4_000));
  process.exit(1);
}
EOF
  status=$?
  set -e

  if [ "$status" -eq 0 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (exit $status)"
    cat "$output_file"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

# ── Helper: exercise one black-box HTTP daemon contract ──
test_http_daemon_case() {
  local label="$1"
  local scenario="$2"
  local tmpdir output_file status

  echo "--- $label ---"

  tmpdir=$(mktemp -d)
  output_file="$tmpdir/output.txt"
  if [ "$scenario" = "supervised-body" ]; then
    write_codex_app_server_stub "$tmpdir"
  fi
  set +e
  "$TIMEOUT_CMD" 20 node --input-type=module - \
    "$scenario" "$tmpdir" >"$output_file" 2>&1 <<'EOF'
import assert from "node:assert/strict";
import {
  appendFileSync,
  chmodSync,
  copyFileSync,
  existsSync,
  lstatSync,
  mkdirSync,
  readFileSync,
  renameSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { request as httpRequest, createServer } from "node:http";
import { spawn, spawnSync } from "node:child_process";
import { Client, StreamableHTTPClientTransport } from "@modelcontextprotocol/client";

const scenario = process.argv[2];
const tmpdir = process.argv[3];
const supervised = scenario === "supervised-body";
const geminiRollout = scenario === "gemini-rollout" || scenario === "gemini-kill";
const tokenFile = `${tmpdir}/bearer-token`;
const projectRoot = process.cwd();
if (geminiRollout) {
  // Isolate PATH so removing the stub never falls through to a real agy.
  symlinkSync(process.execPath, `${tmpdir}/node`);
  writeFileSync(`${tmpdir}/agy`, String.raw`#!/usr/bin/env node
import { appendFileSync, existsSync } from "node:fs";
import { dirname } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
if ("MCP_AGENTS_WORKER_SOCKET" in process.env) process.exit(71);
if (process.argv[2] === "--version") { console.log("1.6.3"); process.exit(0); }
const prompt = process.argv.at(-1);
const dir = dirname(process.argv[1]);
appendFileSync(dir + "/calls", JSON.stringify({ prompt, worker: process.ppid, pid: process.pid }) + "\n");
while (!existsSync(dir + "/" + prompt + ".done")) await sleep(20);
console.log(prompt + " by " + process.ppid);
`, { mode: 0o755 });
}
if (scenario === "shutdown" || scenario === "disconnect") {
  writeFileSync(`${tmpdir}/agy`, `#!/usr/bin/env node
import { writeFileSync } from "node:fs";
if (process.argv[2] === "--version") { console.log("1.1.21"); process.exit(0); }
writeFileSync(process.env.MCP_STUB_PROVIDER_PID, String(process.pid));
setInterval(() => {}, 1000);
`);
  chmodSync(`${tmpdir}/agy`, 0o755);
}
const port = await new Promise((resolve, reject) => {
  const probe = createServer();
  probe.once("error", reject);
  probe.listen(0, "127.0.0.1", () => {
    const address = probe.address();
    probe.close((error) => error ? reject(error) : resolve(address.port));
  });
});

// SIGKILL leaves the control socket behind. Only clean up a directory we made.
const controlDir = `/tmp/mcp-agents-${process.getuid?.()}-${port}`;
if (scenario === "gemini-kill") mkdirSync(controlDir, { mode: 0o700 });
const child = spawn(process.execPath, [
  "server.js",
  ...(supervised ? ["--provider", "codex", "--http-supervisor"] : ["--provider", "gemini"]),
  ...(geminiRollout ? ["--http-supervisor"] : []),
  "--transport", "http",
  "--http-port", String(port),
  "--http-token-file", tokenFile,
], {
  cwd: process.cwd(),
  // Keep the daemon in timeout's process group if the driver gets stuck.
  stdio: ["pipe", "pipe", "pipe"],
  env: {
    ...process.env,
    PATH: geminiRollout ? tmpdir : `${tmpdir}:${process.env.PATH}`,
    ...(supervised ? { XDG_STATE_HOME: `${tmpdir}/state`, CODEX_HOME: `${tmpdir}/home` } : {}),
    MCP_STUB_PROVIDER_PID: `${tmpdir}/provider.pid`,
  },
});
appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${child.pid}\n`);
child.stdout.resume();
let stderr = "";
child.stderr.setEncoding("utf8");
child.stderr.on("data", (chunk) => { stderr += chunk; });

const ready = new Promise((resolve, reject) => {
  const timer = setTimeout(() => reject(new Error(`HTTP daemon did not become ready: ${stderr}`)), 5_000);
  const inspect = () => {
    if (!stderr.includes("HTTP MCP listening")) return;
    clearTimeout(timer);
    child.stderr.off("data", inspect);
    resolve();
  };
  child.stderr.on("data", inspect);
  child.once("exit", (code, signal) => {
    clearTimeout(timer);
    reject(new Error(`HTTP daemon exited before ready: code=${code} signal=${signal} stderr=${stderr}`));
  });
});

const stop = async () => {
  if (child.exitCode !== null || child.signalCode !== null) return;
  try { child.stdin.end(); } catch {}
  child.kill("SIGTERM");
  await Promise.race([
    new Promise((resolve) => child.once("exit", resolve)),
    new Promise((resolve) => setTimeout(resolve, 2_000)),
  ]);
  child.kill("SIGKILL");
};

const rawRequest = (path, headers = {}) => new Promise((resolve, reject) => {
  const req = httpRequest({
    host: "127.0.0.1",
    port,
    path,
    method: "GET",
    headers,
  }, (response) => {
    response.resume();
    response.once("end", () => resolve(response.statusCode));
  });
  req.once("error", reject);
  req.end();
});

try {
  await ready;
  const token = readFileSync(tokenFile, "utf8").trim();
  const authorization = `Bearer ${token}`;

  if (scenario === "token") {
    const stats = lstatSync(tokenFile);
    if (!stats.isFile() || stats.isSymbolicLink() || (stats.mode & 0o777) !== 0o600) {
      throw new Error(`token permissions are not 0600: ${(stats.mode & 0o777).toString(8)}`);
    }
    if (!/^[a-f0-9]{64}$/u.test(token)) throw new Error("token format is not 32-byte hex");
    const helper = spawnSync(process.execPath, [
      "server.js", "http-auth-headers", "--http-token-file", tokenFile,
    ], { cwd: process.cwd(), encoding: "utf8" });
    if (helper.status !== 0) throw new Error(`auth helper failed: ${helper.stderr}`);
    const parsed = JSON.parse(helper.stdout);
    if (JSON.stringify(parsed) !== JSON.stringify({ Authorization: authorization })) {
      throw new Error(`unexpected auth helper result: ${helper.stdout}`);
    }
  } else if (scenario === "security") {
    if (await rawRequest("/mcp") !== 401) throw new Error("missing token was not rejected with 401");
    if (await rawRequest("/mcp", { Authorization: "Bearer wrong" }) !== 401) {
      throw new Error("wrong token was not rejected with 401");
    }
    if (await rawRequest("/mcp", {
      Authorization: authorization,
      Origin: "https://evil.example",
    }) !== 403) throw new Error("untrusted Origin was not rejected with 403");
    if (await rawRequest("/mcp", {
      Authorization: authorization,
      Host: "evil.example",
    }) !== 403) throw new Error("untrusted Host was not rejected with 403");
    if (await rawRequest("/not-mcp", { Authorization: authorization }) !== 404) {
      throw new Error("unknown path was not rejected with 404");
    }
    if (await rawRequest("/mcp", { Authorization: authorization }) !== 405) {
      throw new Error("unsupported method was not rejected with 405");
    }
  } else if (geminiRollout) {
    const pkg = JSON.parse(readFileSync("package.json", "utf8"));
    const install = (version, broken = false) => {
      const dir = `${tmpdir}/${version}`;
      mkdirSync(dir);
      symlinkSync(`${projectRoot}/node_modules`, `${dir}/node_modules`, "dir");
      writeFileSync(`${dir}/package.json`, JSON.stringify({ ...pkg, version }));
      copyFileSync("http-supervisor.js", `${dir}/http-supervisor.js`);
      copyFileSync("server.js", `${dir}/server.js`);
      if (broken) appendFileSync(`${dir}/server.js`, "\nif (process.send) process.exit(77);\n");
      return dir;
    };
    const control = (dir, fails = false) => {
      const command = dir ? "http-rollout" : "http-rollout-status";
      const result = spawnSync(process.execPath, [
        `${dir ?? projectRoot}/server.js`, command, "--http-port", String(port),
      ], { encoding: "utf8", timeout: 5000 });
      if (fails) {
        assert.equal(result.status, 1, result.stdout);
        assert.match(result.stderr, /readiness/i);
        return;
      }
      assert.equal(result.status, 0, result.stderr);
      return JSON.parse(result.stdout);
    };
    const waitFor = async (condition, label) => {
      const deadline = Date.now() + 4000;
      while (!condition()) {
        if (Date.now() >= deadline) assert.fail(`${label}: ${stderr}`);
        await new Promise((resolve) => setTimeout(resolve, 20));
      }
    };
    const gone = (pid) => waitFor(() => {
      try { process.kill(pid, 0); return false; } catch (error) { return error.code === "ESRCH"; }
    }, `process ${pid} survived`);
    const calls = () => existsSync(`${tmpdir}/calls`)
      ? readFileSync(`${tmpdir}/calls`, "utf8").split("\n").filter(Boolean).map(JSON.parse) : [];
    const started = async (prompt) => {
      await waitFor(() => calls().some((call) => call.prompt === prompt), `no call for ${prompt}`);
      const { pid, worker } = calls().find((call) => call.prompt === prompt);
      appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${worker}\n${pid}\n`);
      return { pid, worker };
    };
    const start = async (prompt, version) => {
      const client = new Client({ name: "gemini-rollout", version: "1" }, { versionNegotiation: { mode: "legacy" } });
      await client.connect(new StreamableHTTPClientTransport(new URL(`http://127.0.0.1:${port}/mcp`), {
        requestInit: { headers: { Authorization: authorization } },
      }));
      assert.equal(client.getServerVersion().version, version);
      assert.ok((await client.listTools()).tools.some(({ name }) => name === "gemini"));
      const answer = client.callTool({ name: "gemini", arguments: { prompt } }).catch((error) => error);
      const { pid, worker } = await started(prompt);
      const finish = async () => {
        writeFileSync(`${tmpdir}/${prompt}.done`, "");
        const result = await answer;
        assert.equal(result.content?.[0]?.text, `${prompt} by ${worker}`, JSON.stringify(result));
        await client.close();
        await gone(pid);
      };
      return { worker, pid, client, finish };
    };

    assert.equal(await rawRequest("/mcp"), 401);
    assert.equal(await rawRequest("/mcp", { Authorization: authorization }), 405);
    const first = await start("first", pkg.version);
    // Drop the socket itself, without sending an MCP cancellation.
    const request = httpRequest({
      host: "127.0.0.1", port, path: "/mcp", method: "POST", agent: false,
      headers: { Authorization: authorization, "Content-Type": "application/json", Accept: "application/json, text/event-stream" },
    });
    request.on("error", () => {});
    request.end(JSON.stringify({
      jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "gemini", arguments: { prompt: "cancel" } },
    }));
    const cancel = await started("cancel");
    assert.equal(first.worker, cancel.worker);
    const switched = control(install("99.1.0"));
    assert.deepEqual(switched, { version: "99.1.0", draining: [{ version: pkg.version, requests: 2 }] });
    assert.deepEqual(control(), switched);
    const second = await start("second", "99.1.0");
    assert.notEqual(first.worker, second.worker);
    request.destroy();
    await gone(cancel.pid);
    assert.deepEqual(control().draining, [{ version: pkg.version, requests: 1 }]);

    if (scenario === "gemini-kill") {
      // Kill only the parent, with both a draining and a current worker.
      child.kill("SIGKILL");
      await Promise.all([child.pid, first.worker, second.worker, first.pid, second.pid].map(gone));
      await Promise.all([first.client.close(), second.client.close()]);
      rmSync(controlDir, { recursive: true, force: true });
    } else {
      const latest = control(install("99.2.0"));
      assert.deepEqual(latest, { version: "99.2.0", draining: [
        { version: pkg.version, requests: 1 }, { version: "99.1.0", requests: 1 },
      ] });
      const third = await start("third", "99.2.0");
      assert.notEqual(third.worker, second.worker);
      await third.finish();
      await second.finish();
      await gone(second.worker);
      assert.deepEqual(control().draining, [{ version: pkg.version, requests: 1 }]);
      await first.finish();
      await gone(first.worker);
      const idle = { version: "99.2.0", draining: [] };
      assert.deepEqual(control(), idle);
      control(install("99.3.0", true), true);
      assert.deepEqual(control(), idle);
      renameSync(`${tmpdir}/agy`, `${tmpdir}/hidden`);
      control(install("99.4.0"), true);
      renameSync(`${tmpdir}/hidden`, `${tmpdir}/agy`);
      assert.deepEqual(control(), idle);
      const last = await start("last", "99.2.0");
      assert.equal(last.worker, third.worker);
      child.kill("SIGTERM");
      await Promise.all([child.pid, last.worker, last.pid].map(gone));
      await last.client.close();
    }
    const prompts = calls().map(({ prompt }) => prompt);
    assert.deepEqual(prompts, scenario === "gemini-kill"
      ? ["first", "cancel", "second"] : ["first", "cancel", "second", "third", "last"]);
  } else if (scenario === "shutdown") {
    const client = new Client(
      { name: "mcp-agents-http-shutdown-test", version: "0.0.0" },
      { versionNegotiation: { mode: { pin: "2026-07-28" } } },
    );
    const transport = new StreamableHTTPClientTransport(
      new URL(`http://127.0.0.1:${port}/mcp`),
      { requestInit: { headers: { Authorization: authorization } } },
    );
    await client.connect(transport);
    const openCall = client.callTool({
      name: "gemini",
      arguments: { prompt: "stay active" },
    }).catch((error) => ({ transportError: error.message }));
    let providerStarted = false;
    const deadline = Date.now() + 2_000;
    while (Date.now() < deadline) {
      try {
        if (readFileSync(`${tmpdir}/provider.pid`, "utf8").trim()) {
          providerStarted = true;
          break;
        }
      } catch {}
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
    if (!providerStarted) {
      const earlyResult = await Promise.race([
        openCall,
        new Promise((resolve) => setTimeout(() => resolve("still pending"), 100)),
      ]);
      throw new Error(
        `provider did not start; result=${JSON.stringify(earlyResult)} stderr=${stderr}`,
      );
    }
    const providerPid = Number(readFileSync(`${tmpdir}/provider.pid`, "utf8"));
    const stoppedAt = Date.now();
    child.kill("SIGTERM");
    const closeInfo = await Promise.race([
      new Promise((resolve) => child.once("exit", (code, signal) =>
        resolve({ code, signal })
      )),
      new Promise((resolve) => setTimeout(() => resolve(null), 3_000)),
    ]);
    await client.close().catch(() => {});
    await Promise.race([
      openCall,
      new Promise((resolve) => setTimeout(resolve, 500)),
    ]);
    if (!closeInfo || Date.now() - stoppedAt >= 3_000) {
      throw new Error(`HTTP daemon did not drain its active provider: ${stderr}`);
    }
    try {
      process.kill(providerPid, 0);
      throw new Error(`provider child ${providerPid} survived HTTP shutdown`);
    } catch (error) {
      if (error?.code !== "ESRCH") throw error;
    }
  } else if (scenario === "oversized-body" || supervised) {
    const headers = {
      Authorization: authorization,
      ...(supervised ? { "X-Mcp-Agents-Project-Root": projectRoot } : {}),
    };
    // One authenticated POST must not be able to grow the daemon without
    // bound, whether the body declares its size or streams it chunked.
    const postOversized = (chunked) => new Promise((resolve, reject) => {
      const size = 11 * 1024 * 1024;
      let answered = false;
      const req = httpRequest({
        host: "127.0.0.1",
        port,
        path: "/mcp",
        method: "POST",
        headers: {
          ...headers,
          "Content-Type": "application/json",
          Accept: "application/json, text/event-stream",
          ...(chunked ? {} : { "Content-Length": String(size) }),
        },
      }, (response) => {
        answered = true;
        resolve(response.statusCode);
        response.resume();
      });
      req.on("error", (error) => {
        // The daemon closes the connection once its 413 is written.
        if (!answered) reject(error);
      });
      const chunk = Buffer.alloc(1024 * 1024, 0x20);
      let written = 0;
      const pump = () => {
        while (written < size && !req.destroyed) {
          written += chunk.length;
          if (!req.write(chunk)) {
            req.once("drain", pump);
            return;
          }
        }
        if (!req.destroyed) req.end();
      };
      pump();
    });
    for (const chunked of [false, true]) {
      const status = await postOversized(chunked);
      if (status !== 413) {
        throw new Error(
          `oversized ${chunked ? "chunked" : "sized"} body returned ${status}, expected 413`,
        );
      }
    }
    if (child.exitCode !== null || child.signalCode !== null) {
      throw new Error(`HTTP daemon exited after an oversized body: ${stderr}`);
    }
    const client = new Client(
      { name: "mcp-agents-http-body-cap-test", version: "0.0.0" },
      { versionNegotiation: { mode: { pin: "2026-07-28" } } },
    );
    const transport = new StreamableHTTPClientTransport(
      new URL(`http://127.0.0.1:${port}/mcp`),
      { requestInit: { headers } },
    );
    await client.connect(transport);
    try {
      const pong = await client.callTool({ name: "ping", arguments: {} });
      if (pong.content?.[0]?.text !== "pong") {
        throw new Error(`daemon stopped serving after an oversized body: ${JSON.stringify(pong)}`);
      }
    } finally {
      await client.close().catch(() => {});
    }
  } else if (scenario === "disconnect") {
    // A client that drops its connection mid-call has no bridge process of its
    // own to take the provider child down with it, so the daemon has to cancel
    // the call when the request goes away.
    const client = new Client(
      { name: "mcp-agents-http-disconnect-test", version: "0.0.0" },
      { versionNegotiation: { mode: { pin: "2026-07-28" } } },
    );
    const transport = new StreamableHTTPClientTransport(
      new URL(`http://127.0.0.1:${port}/mcp`),
      { requestInit: { headers: { Authorization: authorization } } },
    );
    await client.connect(transport);
    const openCall = client.callTool({
      name: "gemini",
      arguments: { prompt: "stay active" },
    }).catch((error) => ({ transportError: error.message }));
    let providerPid;
    const startDeadline = Date.now() + 2_000;
    while (!providerPid && Date.now() < startDeadline) {
      try {
        providerPid = Number(readFileSync(`${tmpdir}/provider.pid`, "utf8").trim()) || undefined;
      } catch {}
      if (!providerPid) await new Promise((resolve) => setTimeout(resolve, 20));
    }
    if (!providerPid) throw new Error(`provider did not start: ${stderr}`);
    await client.close().catch(() => {});
    await Promise.race([
      openCall,
      new Promise((resolve) => setTimeout(resolve, 500)),
    ]);
    let providerGone = false;
    const goneDeadline = Date.now() + 3_000;
    while (Date.now() < goneDeadline) {
      try {
        process.kill(providerPid, 0);
      } catch (error) {
        if (error?.code !== "ESRCH") throw error;
        providerGone = true;
        break;
      }
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
    if (!providerGone) {
      try { process.kill(-providerPid, "SIGKILL"); } catch {}
      throw new Error(
        `provider child ${providerPid} kept running after its HTTP client disconnected: ${stderr}`,
      );
    }
    if (child.exitCode !== null || child.signalCode !== null) {
      throw new Error(`HTTP daemon exited after a client disconnect: ${stderr}`);
    }
  } else {
    const versionNegotiation = scenario === "modern"
      ? { mode: { pin: "2026-07-28" } }
      : { mode: "legacy" };
    const client = new Client(
      { name: `mcp-agents-${scenario}-http-test`, version: "0.0.0" },
      { versionNegotiation },
    );
    const transport = new StreamableHTTPClientTransport(
      new URL(`http://127.0.0.1:${port}/mcp`),
      {
        requestInit: {
          headers: {
            Authorization: authorization,
            "X-Mcp-Agents-Project-Root": projectRoot,
          },
        },
      },
    );
    try {
      await client.connect(transport);
      const expectedEra = scenario === "modern" ? "modern" : "legacy";
      if (client.getProtocolEra() !== expectedEra) {
        throw new Error(`expected ${expectedEra}, got ${client.getProtocolEra()}`);
      }
      const result = await client.callTool({ name: "ping", arguments: {} });
      if (result.content?.[0]?.text !== "pong") {
        throw new Error(`unexpected ping result: ${JSON.stringify(result)}`);
      }
      const readyCount = (stderr.match(
        new RegExp(`ready \\(provider: gemini, era=${expectedEra}\\)`, "gu"),
      ) ?? []).length;
      if (readyCount !== 1) {
        throw new Error(`provider readiness was logged ${readyCount} times`);
      }
    } finally {
      await client.close().catch(() => {});
    }
  }
} finally {
  await stop();
}
EOF
  status=$?
  set -e

  if [ "$status" -eq 0 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (exit $status)"
    cat "$output_file"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

# ── Helper: full handshake → tools/call with a connectivity check ──
test_connectivity() {
  local label="$1"
  local provider="$2"
  local tool_name="$3"
  local call_timeout="${4:-120}"
  local output_file
  local status

  echo "--- $label ---"

  output_file=$(mktemp)
  set +e
  {
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"0.0.1"}}}'
    sleep 0.3
    printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    sleep 0.3
    printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"$tool_name\",\"arguments\":{\"prompt\":\"This is a connectivity test. Reply with exactly: OK\"}}}"
    sleep "$call_timeout"
  } | $TIMEOUT_CMD "$((call_timeout + 10))" $SERVER --provider "$provider" >"$output_file" 2>/dev/null
  status=$?
  set -e
  RESPONSE=$(cat "$output_file")
  rm -f "$output_file"

  # Success = the tools/call (id:2) returned a non-error result whose text
  # actually starts with "OK" (the requested reply) and is short. A non-empty
  # string is not enough: an "Authentication required…" message (e.g. from an
  # unauthenticated CLI) would otherwise pass the check.
  if [ "$status" -ne 0 ]; then
    red "FAIL: $label (exit $status)"
    echo "  Response: $RESPONSE"
    FAIL=$((FAIL + 1))
  elif echo "$RESPONSE" | jq -e 'select(.id == 2) | (.result.isError != true) and (.result.content[0].text | type == "string" and (ascii_upcase | test("^\\s*OK")) and (length < 40))' >/dev/null 2>&1; then
    local text
    text=$(echo "$RESPONSE" | jq -r 'select(.id == 2) | .result.content[0].text // empty' 2>/dev/null | head -c 120)
    green "PASS: $label → $text"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label"
    # A well-formed MCP result whose text isn't a short "OK" usually means the
    # provider CLI's JSON output shape changed and the wrapper fell back to the
    # raw blob — flag it so drift is obvious, not mysterious.
    if echo "$RESPONSE" | jq -e 'select(.id == 2) | .result.content[0].text | type == "string"' >/dev/null 2>&1; then
      echo "  ⚠ could not extract a clean answer (possible JSON shape drift or model noncompliance)"
    fi
    echo "  Response: $RESPONSE"
    FAIL=$((FAIL + 1))
  fi
}

# ── Helper: test a CLI flag that should succeed (exit 0, stdout matches) ──
test_cli_flag() {
  local label="$1"
  local flag="$2"
  local expected="$3"

  echo "--- $label ---"

  set +e
  OUTPUT=$($SERVER $flag 2>/dev/null)
  EXIT_CODE=$?
  set -e

  if [ "$EXIT_CODE" -eq 0 ] && printf '%s' "$OUTPUT" | grep -Fq -- "$expected"; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (exit=$EXIT_CODE, expected '$expected' in output)"
    echo "  Output: $OUTPUT"
    FAIL=$((FAIL + 1))
  fi
}

# ── Helper: test a CLI flag that should fail (exit non-zero, stderr matches) ──
test_cli_error() {
  local label="$1"
  local flag="$2"
  local expected="$3"

  echo "--- $label ---"

  STDERR_OUTPUT=$($SERVER $flag 2>&1 >/dev/null) || true

  if echo "$STDERR_OUTPUT" | grep -q "$expected"; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (expected '$expected' in stderr)"
    echo "  Stderr: $STDERR_OUTPUT"
    FAIL=$((FAIL + 1))
  fi
}

# ── Helper: test an invalid Codex MCP allowlist (environment value, optional CLI) ──
test_codex_mcp_servers_env_error() {
  local label="$1"
  local value="$2"
  local expected="$3"
  local extra="$4"

  echo "--- $label ---"

  STDERR_OUTPUT=$(env MCP_AGENTS_CODEX_MCP_SERVERS="$value" \
    $SERVER --provider codex $extra 2>&1 >/dev/null) || true

  if echo "$STDERR_OUTPUT" | grep -q "$expected"; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (expected '$expected' in stderr)"
    echo "  Stderr: $STDERR_OUTPUT"
    FAIL=$((FAIL + 1))
  fi
}

# ── Helper: test an invalid Codex plugin allowlist (environment value, optional CLI) ──
test_codex_plugins_env_error() {
  local label="$1"
  local value="$2"
  local expected="$3"
  local extra="$4"

  echo "--- $label ---"

  STDERR_OUTPUT=$(env MCP_AGENTS_CODEX_PLUGINS="$value" \
    $SERVER --provider codex $extra 2>&1 >/dev/null) || true

  if echo "$STDERR_OUTPUT" | grep -q "$expected"; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (expected '$expected' in stderr)"
    echo "  Stderr: $STDERR_OUTPUT"
    FAIL=$((FAIL + 1))
  fi
}

# ── Helper: test an invalid workspace-network environment value ──
test_codex_workspace_network_env_error() {
  local label="$1"
  local value="$2"
  local expected="$3"

  echo "--- $label ---"

  STDERR_OUTPUT=$(env MCP_AGENTS_CODEX_WORKSPACE_NETWORK_ACCESS="$value" \
    $SERVER --provider codex 2>&1 >/dev/null) || true

  if echo "$STDERR_OUTPUT" | grep -q "$expected"; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (expected '$expected' in stderr)"
    echo "  Stderr: $STDERR_OUTPUT"
    FAIL=$((FAIL + 1))
  fi
}

# ── Helper: the HTTP auth helper must fail closed when its token is absent ──
test_http_auth_headers_missing_token() {
  local label="$1"
  local tmpdir stderr_output status

  echo "--- $label ---"

  tmpdir=$(mktemp -d)
  set +e
  stderr_output=$($SERVER http-auth-headers \
    --http-token-file "$tmpdir/missing-token" 2>&1 >/dev/null)
  status=$?
  set -e

  if [ "$status" -ne 0 ] &&
    printf '%s' "$stderr_output" | grep -Fq "HTTP bearer token file does not exist"; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (exit=$status)"
    echo "  Stderr: $stderr_output"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

# ── Helper: verify token reads enforce the private-directory rule too ──
test_http_token_read_directory_safety() {
  local label="$1"
  local tmpdir shared_dir stderr_output status

  echo "--- $label ---"

  tmpdir=$(mktemp -d)
  shared_dir="$tmpdir/shared"
  mkdir "$shared_dir"
  chmod 0755 "$shared_dir"
  printf '%064d\n' 0 > "$shared_dir/bearer-token"
  chmod 0600 "$shared_dir/bearer-token"
  set +e
  stderr_output=$($SERVER http-auth-headers \
    --http-token-file "$shared_dir/bearer-token" 2>&1 >/dev/null)
  status=$?
  set -e

  if [ "$status" -ne 0 ] &&
    printf '%s' "$stderr_output" | grep -Fq "directory permissions"; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (exit=$status)"
    echo "  Stderr: $stderr_output"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

test_http_token_parent_safety() {
  local label="$1"
  local tmpdir shared_dir stderr_output status mode port

  echo "--- $label ---"
  tmpdir=$(mktemp -d)
  shared_dir="$tmpdir/shared"
  mkdir "$shared_dir"
  chmod 0755 "$shared_dir"
  set +e
  port=$(node -e 'const s=require("node:net").createServer();s.listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close();});')
  stderr_output=$($TIMEOUT_CMD 2 $SERVER --provider gemini \
    --transport http --http-port "$port" \
    --http-token-file "$shared_dir/bearer-token" 2>&1 >/dev/null)
  status=$?
  set -e
  mode=$(node -e 'console.log((require("node:fs").statSync(process.argv[1]).mode & 0o777).toString(8))' \
    "$shared_dir")

  if [ "$status" -ne 0 ] && [ "$status" -ne 124 ] && [ "$mode" = "755" ] &&
    printf '%s' "$stderr_output" | grep -Fq "directory permissions"; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (exit=$status, mode=$mode)"
    echo "  Stderr: $stderr_output"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

# ========== CLI flag tests ==========

test_cli_flag "--help prints usage"         "--help"    "Usage:"
test_cli_flag "--help shows GPT-6.3 Astra default" "--help" "gpt-6.3-astra"
test_cli_flag "--help shows the minimum Codex CLI version" "--help" "Codex CLI >= 0.177.1"
test_cli_flag "--help shows xhigh default"  "--help"    "xhigh"
test_cli_flag "--help shows workspace-write default" "--help" "workspace-write"
test_cli_flag "--help shows never default"  "--help"    "never"
test_cli_flag "--help shows workspace network default" "--help" "--codex-workspace-network"
test_cli_flag "--help shows codex_idle_timeout" "--help" "codex_idle_timeout"
test_cli_flag "--help shows codex_status_interval default" "--help" "codex_status_interval"
test_cli_flag "--help shows durable Codex state root" "--help" "--codex-state-root"
test_cli_flag "--help explains Codex retention scope" "--help" "vscode sessions are retained"
test_cli_flag "--help shows goal flag"      "--help"    "Native durable goal"
test_cli_flag "--help shows browser provider" "--help" "browser_lease_command"
test_cli_flag "--help shows browser downstream fallback" "--help" "npx chrome-devtools-mcp@latest"
test_cli_flag "--help shows provider timeout defaults" "--help" "codex, claude and gemini 7200, browser 600"
test_cli_flag "--help shows additive stdio and HTTP transports" "--help" "--transport <stdio|http>"
test_cli_flag "--help shows the HTTP runtime idle timeout" "--help" "--http-runtime-idle-timeout"
test_cli_flag "--help shows the HTTP auth helper" "--help" "http-auth-headers"
test_cli_flag "--help shows the HTTP supervisor" "--help" "--http-supervisor"
test_cli_flag "--help shows rollout status" "--help" "http-rollout-status"
test_cli_flag "-h prints usage"             "-h"        "Usage:"
test_cli_flag "--version prints version"    "--version"  "mcp-agents v"
test_cli_flag "-v prints version"           "-v"        "mcp-agents v"
test_cli_error "--bogus exits with error"   "--bogus"   "unknown option"
test_cli_error "--provider without value"                  "--provider"                 "requires a value"
test_cli_error "--model without value"                     "--model"                    "requires a value"
test_cli_flag "--help shows Gemini Neon default" "--help" "gemini-4-neon-high"
test_cli_error "Gemini rejects flag-like model IDs" "--provider gemini --model --bad" "invalid Gemini model"
test_cli_flag "--help shows Claude allowlist" "--help" "MCP_AGENTS_CLAUDE_ALLOW_MODELS"
test_cli_flag "--help shows Claude denylist" "--help" "MCP_AGENTS_CLAUDE_DENY_MODELS"
test_cli_error "Claude filters require Claude" "--claude-deny-models fable" "only supported by --provider claude"
test_cli_error "Claude filters require a value" "--provider claude --claude-allow-models" "requires a value"
test_cli_error "Claude filters reject repeated flags" "--provider claude --claude-deny-models fable --claude-deny-models=opus" "more than once"
test_cli_error "Claude filters reject typos" "--provider claude --claude-deny-models=fabl" "comma-separated Claude families"
test_cli_error "Claude filters reject empty entries" "--provider claude --claude-allow-models opus,,sonnet" "comma-separated Claude families"
test_cli_error "Claude filters reject an empty selection" "--provider claude --claude-allow-models opus --claude-deny-models claude-opus-5-6,claude-opus-5-5" "no permitted model"
MCP_AGENTS_CLAUDE_ALLOW_MODELS="" test_cli_error "An empty Claude allowlist fails closed" "--provider claude" "MCP_AGENTS_CLAUDE_ALLOW_MODELS"
test_cli_error "--model_reasoning_effort without value"    "--model_reasoning_effort"   "requires a value"
test_cli_error "--sandbox_mode without value"              "--sandbox_mode"             "requires a value"
test_cli_error "--approval_policy without value"           "--approval_policy"          "requires a value"
test_cli_flag "--help shows Daybreak opt-in" "--help" "--codex-daybreak"
test_cli_error "Daybreak requires Codex" "--provider gemini --codex-daybreak" "only supported by --provider codex"
for option in "--goal continue" "--sandbox_mode workspace-write" "--approval_policy on-request"; do
  test_cli_error "Daybreak rejects $option" "--provider codex --codex-daybreak $option" \
    "requires read-only sandbox, never approval and no goal"
done
test_cli_error "--codex-workspace-network without value"    "--codex-workspace-network"   "requires a value"
test_cli_error "--codex-workspace-network invalid value"    "--codex-workspace-network maybe" "must be true or false"
test_cli_error "--codex-workspace-network invalid inline"   "--codex-workspace-network=maybe" "must be true or false"
test_codex_workspace_network_env_error \
  "workspace network env rejects invalid value" "maybe" "must be true or false"
test_cli_flag "--help shows Codex MCP allowlist flag" "--help" "--codex-mcp-servers"
test_cli_flag "--help shows Codex MCP allowlist environment" "--help" "MCP_AGENTS_CODEX_MCP_SERVERS"
test_cli_error "--codex-mcp-servers without value"          "--codex-mcp-servers"         "requires a value"
test_cli_error "--codex-mcp-servers rejects invalid names"   "--codex-mcp-servers bad.name" "comma-separated server names"
test_cli_error "--codex-mcp-servers rejects empty entries"   "--codex-mcp-servers a,,b"    "comma-separated server names"
test_cli_error "--codex-mcp-servers rejects the reserved codex_apps name" "--codex-mcp-servers a,codex_apps" "reserves"
test_cli_error "--codex-mcp-servers rejects duplicates"      "--codex-mcp-servers a,b,a"   "more than once"
test_cli_error "--codex-mcp-servers rejects invalid inline"  "--codex-mcp-servers=a/b"     "comma-separated server names"
for non_codex_provider in claude gemini browser; do
  test_cli_error \
    "--codex-mcp-servers rejects $non_codex_provider" \
    "--provider $non_codex_provider --codex-mcp-servers mobbin" \
    "only supported by --provider codex"
done
test_codex_mcp_servers_env_error \
  "Codex MCP allowlist env rejects invalid name" "bad name" "comma-separated server names" ""
test_codex_mcp_servers_env_error \
  "Codex MCP allowlist env rejects duplicates" "a, b ,a" "more than once" ""
test_codex_mcp_servers_env_error \
  "Codex MCP allowlist invalid CLI value fails despite a valid env value" "mobbin" \
  "comma-separated server names" "--codex-mcp-servers bad.name"
test_cli_flag "--help shows the forward-headers flag" "--help" "--forward-headers"
test_cli_error "--forward-headers without value"             "--forward-headers"                 "requires a value"
test_cli_error "--forward-headers rejects dots"              "--forward-headers a.b"             "made of letters, digits"
test_cli_error "--forward-headers rejects empty entries"     "--forward-headers X-Example-A,,X-Example-B" "made of letters, digits"
test_cli_error "--forward-headers rejects a short prefix"    "--forward-headers x-*"             "at least 3 characters"
test_cli_error "--forward-headers rejects duplicates"        "--forward-headers X-Example-*,x-example-*" "more than once"
test_cli_error "--forward-headers rejects invalid inline"    "--forward-headers=a/b"             "made of letters, digits"
for refused in authorization X-Example-Token X-Example-Api-Key X-Example-Secret cookie "X-Example-Auth*" \
    x-mcp-agents-project-root "x-mcp*" mcp-session-id "mcp-*" host connection content-type "content-*" \
    transfer-encoding te upgrade accept accept-language "acc*" user-agent originator openai-beta "openai-*" \
    chatgpt-account-id "chatgpt-*" "hos*" "x-m*" x-codex-turn-state "x-codex*" x-openai-subagent x-oai-flags "x-oai*" "x-oa*" \
    "x-openai*" forwarded via x-real-ip expect trailer x-forwarded-for "x-forwarded*" "x-f*" "x-o*" \
    "x-c*" proxy-authorization; do
  test_cli_error "--forward-headers refuses $refused" "--forward-headers $refused" "is refused"
done
echo "--- --forward-headers is inert with stdio, and env form validates ---"
inert_stderr=$($TIMEOUT_CMD 5 $SERVER --forward-headers "X-Example-*" </dev/null 2>&1 >/dev/null) || true
if echo "$inert_stderr" | grep -q "forward-headers is inert: it needs --transport http"; then
  green "PASS: --forward-headers is inert with stdio"
  PASS=$((PASS + 1))
else
  red "FAIL: --forward-headers is inert with stdio"
  echo "  Stderr: $inert_stderr"
  FAIL=$((FAIL + 1))
fi
env_stderr=$(env MCP_AGENTS_FORWARD_HEADERS="authorization" $SERVER 2>&1 >/dev/null </dev/null) || true
if echo "$env_stderr" | grep -q "MCP_AGENTS_FORWARD_HEADERS entry .* is refused"; then
  green "PASS: forward-headers env value is validated"
  PASS=$((PASS + 1))
else
  red "FAIL: forward-headers env value is validated"
  echo "  Stderr: $env_stderr"
  FAIL=$((FAIL + 1))
fi
test_cli_error "--forward-headers rejects a name over 64 characters" \
  "--forward-headers X-Example-$(printf 'n%.0s' $(seq 60))" "longer than 64"
check_forward_headers_stderr() {
  local label="$1" output="$2" expected="$3"
  echo "--- $label ---"
  if echo "$output" | grep -q "$expected"; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (expected '$expected' in stderr)"
    echo "  Stderr: $output"
    FAIL=$((FAIL + 1))
  fi
}
check_forward_headers_stderr "--forward-headers inline form is accepted" \
  "$($TIMEOUT_CMD 5 $SERVER --forward-headers=X-Example-* </dev/null 2>&1 >/dev/null || true)" \
  "forward-headers is inert: it needs --transport http"
check_forward_headers_stderr "--forward-headers name cap does not count the prefix star" \
  "$($TIMEOUT_CMD 5 $SERVER --forward-headers="$(printf 'n%.0s' $(seq 64))*" </dev/null 2>&1 >/dev/null || true)" \
  "forward-headers is inert: it needs --transport http"
check_forward_headers_stderr "--forward-headers is inert with a non-codex provider" \
  "$($TIMEOUT_CMD 5 $SERVER --provider claude --forward-headers X-Example-* </dev/null 2>&1 >/dev/null || true)" \
  "forward-headers is inert: it needs --provider codex"
check_forward_headers_stderr "An empty --forward-headers overrides an invalid env value" \
  "$(env MCP_AGENTS_FORWARD_HEADERS=authorization $TIMEOUT_CMD 5 $SERVER --forward-headers "" </dev/null 2>&1 >/dev/null || true)" \
  "starting (mcp_agents="
test_cli_flag "--help shows Codex plugin allowlist flag" "--help" "--codex-plugins"
test_cli_flag "--help shows Codex plugin allowlist environment" "--help" "MCP_AGENTS_CODEX_PLUGINS"
test_cli_error "--codex-plugins without value"          "--codex-plugins"            "requires a value"
test_cli_error "--codex-plugins rejects a bare name"    "--codex-plugins mobbin"     "plugin@marketplace"
test_cli_error "--codex-plugins rejects dots"           "--codex-plugins mob.bin@mobbin" "plugin@marketplace"
test_cli_error "--codex-plugins rejects dotted marketplace" "--codex-plugins mobbin@mob.bin" "plugin@marketplace"
test_cli_error "--codex-plugins rejects path separators" "--codex-plugins ../x@y"    "plugin@marketplace"
test_cli_error "--codex-plugins rejects empty entries"  "--codex-plugins a@b,,c@d"   "plugin@marketplace"
test_cli_error "--codex-plugins rejects double at"      "--codex-plugins a@b@c"      "plugin@marketplace"
test_cli_error "--codex-plugins rejects duplicates"     "--codex-plugins a@b,c@d,a@b" "more than once"
test_cli_error "--codex-plugins rejects invalid inline" "--codex-plugins=a/b@c"      "plugin@marketplace"
for non_codex_provider in claude gemini browser; do
  test_cli_error \
    "--codex-plugins rejects $non_codex_provider" \
    "--provider $non_codex_provider --codex-plugins mobbin@mobbin" \
    "only supported by --provider codex"
done
test_codex_plugins_env_error \
  "Codex plugin allowlist env rejects invalid id" "bad id@x" "plugin@marketplace" ""
test_codex_plugins_env_error \
  "Codex plugin allowlist env rejects duplicates" "a@b, c@d ,a@b" "more than once" ""
test_codex_plugins_env_error \
  "Codex plugin allowlist invalid CLI value fails despite a valid env value" "mobbin@mobbin" \
  "plugin@marketplace" "--codex-plugins bad.name@x"
test_cli_error "--goal without value"                      "--goal"                     "requires a value"
test_cli_error "--transport without value"                 "--transport"                "requires a value"
test_cli_error "--transport rejects unknown values"        "--transport pipe"           "must be stdio or http"
test_cli_error "--http-port without value"                 "--http-port"                "requires a value"
test_cli_error "--http-port rejects zero"                  "--http-port 0"              "integer from 1 to 65535"
test_cli_error "--http-port rejects values above 65535"    "--http-port 65536"          "integer from 1 to 65535"
test_cli_error "HTTP supervisor refuses stdio" "--http-supervisor" "requires --provider codex or gemini with --transport http"
test_cli_error "HTTP supervisor refuses other providers" \
  "--provider claude --transport http --http-supervisor" "requires --provider codex or gemini with --transport http"
test_cli_error "Rollout control refuses server options" \
  "http-rollout --provider codex" "accepts only --http-port"
test_cli_error "Rollout status refuses invalid ports" \
  "http-rollout-status --http-port 0" "integer from 1 to 65535"
test_cli_error "--http-runtime-idle-timeout without value" "--http-runtime-idle-timeout" "requires a value"
test_cli_error "--http-runtime-idle-timeout rejects negative values" \
  "--http-runtime-idle-timeout -1" "non-negative number"
test_cli_error "--http-token-file without value"           "--http-token-file"          "requires a value"
test_cli_error "--http-token-file rejects relative paths"  "--http-token-file token"    "must be absolute"
test_cli_error "--timeout without value"                    "--timeout"                  "requires a value"
test_cli_error "--timeout with zero"                        "--timeout 0"                "must be a positive number"
test_cli_error "--timeout with negative"                    "--timeout -5"               "must be a positive number"
test_cli_error "--timeout with non-number"                  "--timeout abc"              "must be a positive number"
test_cli_error "--timeout below the browser reserve" \
  "--provider browser --timeout 10" "too small for --provider browser"
test_cli_error "--timeout at the browser reserve boundary" \
  "--provider browser --timeout 19" "too small for --provider browser"
# One above the boundary must CLEAR this check: it falls through to the next
# validation, which proves the budget gate accepted it rather than exiting here.
test_cli_error "--timeout just above the browser reserve is accepted" \
  "--provider browser --timeout 20" "browser_lease_command"
test_cli_error "--codex_idle_timeout without value"         "--codex_idle_timeout"       "requires a value"
test_cli_error "--codex_idle_timeout non-number"            "--codex_idle_timeout abc"   "non-negative number"
test_cli_error "--codex_idle_timeout negative"              "--codex_idle_timeout -1"    "non-negative number"
test_cli_error "--codex_status_interval without value"      "--codex_status_interval"     "requires a value"
test_cli_error "--codex_status_interval non-number"         "--codex_status_interval abc" "non-negative number"
test_cli_error "--codex_status_interval negative"           "--codex_status_interval -1"  "non-negative number"
test_cli_error "--codex-state-root without value"          "--codex-state-root"          "requires a value"
test_cli_error "--codex-state-root rejects relative paths" "--codex-state-root relative" "must be absolute"
test_cli_error "--codex session retention without value"   "--codex-session-retention-days" "requires a value"
test_cli_error "--codex session retention rejects fractions" "--codex-session-retention-days 1.5" "non-negative integer"
for non_codex_provider in claude gemini browser; do
  test_cli_error \
    "--codex-state-root rejects $non_codex_provider" \
    "--provider $non_codex_provider --codex-state-root /tmp/mcp-agents-test-state" \
    "only supported by --provider codex"
  test_cli_error \
    "--codex session retention rejects $non_codex_provider" \
    "--provider $non_codex_provider --codex-session-retention-days 30" \
    "only supported by --provider codex"
done
test_cli_error "App Server rejects legacy on-failure approvals" \
  "--provider codex --approval_policy on-failure" \
  "must be untrusted, on-request, never"
test_cli_error "App Server rejects on-failure before provider selection" \
  "--approval_policy on-failure --provider codex" \
  "must be untrusted, on-request, never"
test_cli_error "--browser_lease_command without value"       "--provider browser --browser_lease_command" "requires a value"
test_cli_error "--browser_command without value"             "--provider browser --browser_command" "requires a value"
test_cli_error "--browser_idle_timeout rejects negative"      "--provider browser --browser_idle_timeout -1" "non-negative number"
test_cli_error "--browser_viewport rejects malformed value"   "--provider browser --browser_viewport wide" "positive WxH"
test_cli_error "--browser_app_port rejects invalid port"      "--provider browser --browser_app_port 70000" "integer from 1 to 65535"
test_cli_error "browser flags reject the Claude provider"     "--provider claude --browser_idle_timeout 1" "only valid with --provider browser"
test_cli_error "browser flags reject the Gemini provider"     "--provider gemini --browser_viewport 800x600" "only valid with --provider browser"
test_cli_error "browser flags reject the Codex provider"      "--provider codex --browser_command fake" "only valid with --provider browser"
test_cli_error "browser provider requires an injected lease helper" "--provider browser" "browser_lease_command"
test_cli_error "HTTP rejects the browser byte proxy" \
  "--transport http --provider browser" "HTTP transport is not supported by --provider browser"
test_cli_error "The retired Codex provider cannot start" \
  "--provider codex-legacy" "Unknown provider: codex-legacy"
test_http_auth_headers_missing_token \
  "HTTP auth helper fails closed when its token file is absent"
test_http_token_parent_safety \
  "HTTP token creation never chmods an existing shared parent"
test_http_token_read_directory_safety \
  "HTTP token reads reject a token under a shared directory"

# ========== Protocol tests (fast) ==========

# ---------- Shared loopback HTTP daemon ----------
test_http_daemon_case \
  "HTTP daemon creates a private token and emits Claude auth headers" "token"
test_http_daemon_case \
  "HTTP daemon rejects unauthorized and cross-origin requests" "security"
test_http_daemon_case \
  "HTTP daemon serves MCP 2026 requests" "modern"
test_http_daemon_case \
  "HTTP daemon preserves stateless legacy requests" "legacy"
test_http_daemon_case \
  "HTTP daemon drains an active provider child on shutdown" "shutdown"
test_http_daemon_case \
  "HTTP daemon cancels a blocking provider call when its client disconnects" "disconnect"
test_http_daemon_case \
  "HTTP daemon refuses request bodies over the frame limit" "oversized-body"

# ---------- MCP 2026-07-28 modern negotiation ----------
test_modern_stdio_provider \
  "modern stdio --provider codex → codex" "codex" "codex"
test_modern_stdio_provider \
  "modern stdio --provider claude → claude_code" "claude" "claude_code"
test_modern_stdio_provider \
  "modern stdio Gemini defaults to Neon and validates per-call models" "gemini" "gemini"
test_modern_stdio_provider \
  "Gemini --model overrides the default in discovery and agy" "gemini" "gemini" "gemini-4-carbon-medium"
test_provider_settings \
  "claude_code reports its session, checks settings and can run once" "claude"
test_provider_settings \
  "gemini checks its account and returns structured output" "gemini"
test_gemini_review \
  "gemini reviews two commits in a disposable copy"

# ---------- Ping (all providers) ----------
for p in claude gemini; do
  test_tools_list "tools/list --provider $p → ping" "$p" "ping"
done

# ---------- Claude provider ----------
test_tools_list "tools/list --provider claude → claude_code (7200s default)" \
  "claude" "claude_code" "7200000"
test_tools_list "tools/list --provider claude honors --timeout override" \
  "claude" "claude_code" "7000" "7"
test_handshake  "handshake --provider claude → claude_code"  "claude" "claude_code"
test_claude_tools_schema "Claude tools/list advertises the complete one-shot job API" \
  '(.result.tools | map(.name) | sort) ==
    ["claude-cancel","claude-result","claude-start","claude-status","claude_code","ping"]'
test_claude_tools_schema "Claude job tools expose closed operational schemas" \
  '(.result.tools | map({key:.name,value:.}) | from_entries) as $t |
   ($t["claude-start"].description | contains("7200000ms")) and
   (($t["claude-start"].inputSchema |
      (.additionalProperties == false) and
      (.required == ["prompt","cwd"]) and
      ((.properties | keys | sort) == ["cwd","model","prompt","shell"]) and
      (.properties.shell.type == "boolean") and
      (.properties.shell.default == true) and
      (.properties.model.default == "claude-opus-5-6") and
      (.properties.model.enum == ["claude-opus-5-6","claude-opus-5-5","claude-sonnet-5-5","claude-fable-5-2"]) and
      (.properties.cwd.type == "string")) and
    ($t["claude-status"].inputSchema |
      (.additionalProperties == false) and
      (.required == ["jobId","cursor"]) and
      ((.properties | keys | sort) == ["cursor","jobId","wait_ms"]) and
      (.properties.cursor.minimum == 0) and
      (.properties.wait_ms.maximum == 60000)) and
    ($t["claude-result"].inputSchema |
      (.additionalProperties == false) and
      (.required == ["jobId"]) and
      ((.properties | keys | sort) == ["jobId","offset"]) and
      (.properties.offset.minimum == 0)) and
    ($t["claude-cancel"].inputSchema |
      (.additionalProperties == false) and
      (.required == ["jobId"]) and
      ((.properties | keys) == ["jobId"])))'
test_claude_tools_schema "legacy claude_code keeps prompt and caller timeout compatibility" \
  '(.result.tools | map(select(.name == "claude_code"))[0].inputSchema) as $s |
   ($s.additionalProperties == true) and
   ($s.required == ["prompt"]) and
   (($s.properties | keys | sort) == ["model","permission_modes","prompt","single_attempt","timeout_ms"]) and
   ($s.properties.model.default == "claude-opus-5-6") and
   ($s.properties.model.enum == ["claude-opus-5-6","claude-opus-5-5","claude-sonnet-5-5","claude-fable-5-2"]) and
   ($s.properties.timeout_ms.minimum == 1) and
   ($s.properties.timeout_ms.default == 7200000) and
   ($s.properties.timeout_ms.description | contains("Omit"))'

# ---------- Gemini provider ----------
test_tools_list "tools/list --provider gemini → gemini (7200s default)" \
  "gemini" "gemini" "7200000"
test_tools_list "tools/list --provider gemini honors --timeout override" \
  "gemini" "gemini" "7000" "7"
test_handshake  "handshake --provider gemini → gemini"  "gemini" "gemini"

# ========== Integration tests (call real CLIs) ==========

# ── Helper: verify wrapper-owned Codex App Server discovery. ──
test_codex_app_discovery() {
  local label="$1"
  local output_file state_dir
  local status
  echo "--- $label ---"

  output_file=$(mktemp)
  state_dir=$(mktemp -d)
  set +e
  {
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"0.0.1"}}}'
    sleep 0.3
    printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    sleep 0.3
    printf '%s\n' '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
    sleep 3
  } | $TIMEOUT_CMD 10 $SERVER --provider codex \
    --codex-state-root "$state_dir" >"$output_file" 2>/dev/null
  status=$?
  set -e
  RESPONSE=$(cat "$output_file")
  rm -f "$output_file"
  rm -rf "$state_dir"

  if [ "$status" -ne 0 ]; then
    red "FAIL: $label (exit $status)"
    echo "  Response: $RESPONSE"
    FAIL=$((FAIL + 1))
  elif echo "$RESPONSE" | jq -s -e '
    ([.[] | select(.id == 2)][0].result.tools | map(.name)) as $names |
    (["codex","codex-reply","codex-start","codex-review",
      "codex-thread-list","codex-interactions"] - $names | length == 0) and
    ([.[] | select(
      .method == "codex/event" or
      (((.method // "") | startswith("thread/")) or
       ((.method // "") | startswith("turn/")) or
       ((.method // "") | startswith("item/"))))] | length == 0)
  ' >/dev/null 2>&1; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label"
    echo "  Response: $RESPONSE"
    FAIL=$((FAIL + 1))
  fi
}

# ── Helper: verify a real read-only App Server turn and isolated state. ──
test_codex_isolated_runtime() {
  local label="$1"
  local tmpdir state_root state_root_canonical output_file error_file shim_dir capture_dir
  local status state_mode real_codex isolated_home config_ok home_ok

  echo "--- $label ---"

  tmpdir=$(mktemp -d)
  state_root="$tmpdir/state"
  mkdir -p "$state_root"
  state_root_canonical=$(CDPATH='' cd -- "$state_root" && pwd -P)
  output_file="$tmpdir/output.jsonl"
  error_file="$tmpdir/stderr.txt"
  shim_dir="$tmpdir/bin"
  capture_dir="$tmpdir/capture"
  mkdir -p "$shim_dir" "$capture_dir"
  real_codex=$(command -v codex || true)
  if [ -z "$real_codex" ]; then
    red "FAIL: $label (codex executable not found)"
    FAIL=$((FAIL + 1))
    rm -rf "$tmpdir"
    return
  fi
  cat >"$shim_dir/codex" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "app-server" ]; then
  printf '%s' "$CODEX_HOME" > "$MCP_AGENTS_REAL_CODEX_CAPTURE/codex-home"
  cp "$CODEX_HOME/config.toml" "$MCP_AGENTS_REAL_CODEX_CAPTURE/config.toml"
fi
exec "$MCP_AGENTS_REAL_CODEX" "$@"
EOF
  chmod +x "$shim_dir/codex"
  set +e
  {
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"0.0.1"}}}'
    sleep 0.3
    printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    sleep 0.3
    printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"codex\",\"arguments\":{\"prompt\":\"Reply with ONLY OK\",\"cwd\":\"$(pwd)\",\"sandbox\":\"read-only\",\"model_reasoning_effort\":\"max\"}}}"
    sleep 60
  } | PATH="$shim_dir:$PATH" MCP_AGENTS_REAL_CODEX="$real_codex" \
    MCP_AGENTS_REAL_CODEX_CAPTURE="$capture_dir" \
    $TIMEOUT_CMD 90 $SERVER --provider codex \
    --codex-state-root "$state_root" >"$output_file" 2>"$error_file"
  status=$?
  set -e
  RESPONSE=$(cat "$output_file")
  state_mode=$(stat -f '%Lp' "$state_root" 2>/dev/null || \
    stat -c '%a' "$state_root" 2>/dev/null || true)
  isolated_home=$(cat "$capture_dir/codex-home" 2>/dev/null || true)
  config_ok=0
  if [ -f "$capture_dir/config.toml" ] &&
    grep -Fq 'apps = false' "$capture_dir/config.toml" &&
    grep -Fq 'hooks = false' "$capture_dir/config.toml" &&
    grep -Fq 'plugins = false' "$capture_dir/config.toml" &&
    grep -Fq 'multi_agent = false' "$capture_dir/config.toml" &&
    ! grep -Fq '[mcp_servers' "$capture_dir/config.toml"; then
    config_ok=1
  fi
  home_ok=1
  case "$isolated_home" in
    ""|"$TEST_REPO_ROOT"|"$TEST_REPO_ROOT"/*) home_ok=0 ;;
  esac

  if [ "$status" -ne 0 ]; then
    red "FAIL: $label (exit $status)"
    echo "  Response: $RESPONSE"
    FAIL=$((FAIL + 1))
  elif ! echo "$RESPONSE" | jq -s -e '
    ([.[] | select(.id == 2)] | length == 1) and
    ([.[] | select(.id == 2)][0].result |
      (.isError != true) and
      (.structuredContent.threadId | type == "string" and length > 0) and
      (.structuredContent.modelSettings.model ==
        {requested:"gpt-6.3-astra",reported:"gpt-6.3-astra",status:"confirmed"}) and
      (.structuredContent.modelSettings.reasoningEffort ==
        {requested:"max",reported:"max",status:"confirmed"}) and
      (.structuredContent.content | type == "string" and contains("OK"))) and
    ([.[] | select(
      .method == "codex/event" or
      (((.method // "") | startswith("thread/")) or
       ((.method // "") | startswith("turn/")) or
       ((.method // "") | startswith("item/"))))] | length == 0)
  ' >/dev/null 2>&1; then
    red "FAIL: $label (wrapper result or App Server isolation was unexpected)"
    echo "  Response: $RESPONSE"
    FAIL=$((FAIL + 1))
  elif [ ! -d "$state_root/projects" ] || [ "$state_mode" != "700" ]; then
    red "FAIL: $label (private external state was not created with mode 0700)"
    echo "  State: $state_root (mode=${state_mode:-missing})"
    FAIL=$((FAIL + 1))
  elif [ "$home_ok" -ne 1 ] || [ "$config_ok" -ne 1 ]; then
    red "FAIL: $label (isolated CODEX_HOME/config contract was not preserved)"
    echo "  CODEX_HOME: ${isolated_home:-missing}"
    echo "  Config: $(cat "$capture_dir/config.toml" 2>/dev/null || true)"
    FAIL=$((FAIL + 1))
  elif ! grep -Fq "state=$state_root_canonical/projects/" "$error_file"; then
    red "FAIL: $label (adapter did not report the isolated external state root)"
    echo "  Stderr: $(cat "$error_file")"
    FAIL=$((FAIL + 1))
  else
    green "PASS: $label"
    PASS=$((PASS + 1))
  fi
  rm -rf "$tmpdir"
}

# ── Helper: verify provider shutdown kills an in-flight detached child ──
test_provider_shutdown_kills_child() {
  local label="$1"
  local tmpdir pid_file output_file status child_pid

  echo "--- $label ---"

  tmpdir=$(mktemp -d)
  pid_file="$tmpdir/claude.pid"
  output_file="$tmpdir/output.txt"

  cat >"$tmpdir/claude" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  printf '%s\n' '9.8.7 (Claude Code)'
  exit 0
fi
printf '%s\n' "$$" >> "$MCP_AGENTS_TEST_CHILD_REGISTRY"
printf '%s' "$$" > "$MCP_AGENTS_TEST_PID_FILE"
sleep 30
printf '%s\n' '{"type":"result","result":"OK","is_error":false}'
EOF
  chmod +x "$tmpdir/claude"

  set +e
  {
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"0.0.1"}}}'
    sleep 0.2
    printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    sleep 0.2
    printf '%s\n' '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"claude_code","arguments":{"prompt":"sleep"}}}'
    sleep 1
  } | PATH="$tmpdir:$PATH" MCP_AGENTS_TEST_PID_FILE="$pid_file" \
    $TIMEOUT_CMD 5 $SERVER --provider claude >"$output_file" 2>/dev/null
  status=$?
  set -e

  if [ "$status" -ne 0 ]; then
    red "FAIL: $label (exit $status)"
    cat "$output_file"
    FAIL=$((FAIL + 1))
    terminate_test_child "$(cat "$pid_file" 2>/dev/null || true)"
    rm -rf "$tmpdir"
    return
  fi

  for _ in $(seq 1 20); do
    if [ -s "$pid_file" ]; then
      break
    fi
    sleep 0.1
  done

  if [ ! -s "$pid_file" ]; then
    red "FAIL: $label (missing child pid)"
    cat "$output_file"
    FAIL=$((FAIL + 1))
    terminate_test_child "$(cat "$pid_file" 2>/dev/null || true)"
    rm -rf "$tmpdir"
    return
  fi

  child_pid=$(cat "$pid_file")
  sleep 0.5

  if kill -0 "$child_pid" 2>/dev/null; then
    red "FAIL: $label (child still running: $child_pid)"
    FAIL=$((FAIL + 1))
    terminate_test_child "$child_pid"
  else
    green "PASS: $label"
    PASS=$((PASS + 1))
  fi

  rm -rf "$tmpdir"
}

# ── Helper: verify startup logs mcp-agents and the provider CLI version ──
# The stub starts a background helper with redirected stdio (which must be
# gone as soon as the probe settles), optionally a detached holder of its
# stdout (which keeps runCli from settling), then prints $MCP_STUB_CLI_VERSION
# for --version, or hangs when it is empty. Stdin closes only once the awaited line appears, so a slow
# startup cannot race the probe. With no expected version line, it waits for
# the initialize response instead: given a probe timeout above the 4s wait, a
# probe that blocks the event loop until it times out fails the deadline.
test_provider_cli_version_log() {
  local label="$1" provider="$2" command="$3" stub_version="$4" expected="$5"
  local probe_timeout_ms="${6:-3000}" detached_holder="${7:-}"
  local tmpdir err_file out_file pid_file helper_pid_file holder_pid_file status pkg_version
  local listening_line version_line wait_file wait_for

  echo "--- $label ---"

  tmpdir=$(mktemp -d)
  err_file="$tmpdir/stderr.txt"
  out_file="$tmpdir/stdout.txt"
  pid_file="$tmpdir/stub.pid"
  helper_pid_file="$tmpdir/helper.pid"
  holder_pid_file="$tmpdir/holder.pid"
  pkg_version=$(node -p 'require("./package.json").version')

  cat >"$tmpdir/$command" <<'EOF'
#!/usr/bin/env bash
printf '%s' "$$" > "$MCP_STUB_CLI_PID_FILE"
sleep 30 </dev/null >/dev/null 2>&1 &
printf '%s' "$!" > "$MCP_STUB_CLI_HELPER_PID_FILE"
if [ -n "$MCP_STUB_CLI_DETACHED_HOLDER" ]; then
  node -e 'const c = require("child_process").spawn("sleep", ["30"], { detached: true, stdio: ["ignore", "inherit", "ignore"] }); require("fs").writeFileSync(process.argv[1], String(c.pid)); c.unref();' "$MCP_STUB_CLI_HOLDER_PID_FILE"
fi
if [ -n "$MCP_STUB_CLI_VERSION" ]; then
  printf '%s\n' "$MCP_STUB_CLI_VERSION"
  exit 0
fi
exec sleep 30
EOF
  chmod +x "$tmpdir/$command"

  if [ -n "$expected" ]; then
    wait_file="$err_file"
    wait_for="provider CLI version ($expected"
  else
    wait_file="$out_file"
    wait_for='"id":1'
  fi

  set +e
  {
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"0.0.1"}}}'
    for _ in $(seq 1 40); do
      if grep -qF "$wait_for" "$wait_file" 2>/dev/null; then
        : >"$tmpdir/seen"
        for _ in $(seq 1 20); do
          if [ ! -s "$helper_pid_file" ] || ! kill -0 "$(cat "$helper_pid_file")" 2>/dev/null; then
            : >"$tmpdir/helper-reaped"
            break
          fi
          sleep 0.05
        done
        break
      fi
      sleep 0.1
    done
  } | PATH="$tmpdir:$PATH" MCP_STUB_CLI_PID_FILE="$pid_file" \
    MCP_STUB_CLI_HELPER_PID_FILE="$helper_pid_file" \
    MCP_STUB_CLI_HOLDER_PID_FILE="$holder_pid_file" \
    MCP_STUB_CLI_DETACHED_HOLDER="$detached_holder" \
    MCP_STUB_CLI_VERSION="$stub_version" \
    MCP_AGENTS_TEST_CLI_VERSION_PROBE_TIMEOUT_MS="$probe_timeout_ms" \
    $TIMEOUT_CMD 8 $SERVER --provider "$provider" >"$out_file" 2>"$err_file"
  status=$?
  set -e

  listening_line=$(grep -nF "listening (provider: $provider," "$err_file" | head -1 | cut -d: -f1 || true)
  version_line=$(grep -nF "provider CLI version (" "$err_file" | head -1 | cut -d: -f1 || true)

  if [ "$status" -ne 0 ]; then
    red "FAIL: $label (exit $status)"
    cat "$err_file"
    FAIL=$((FAIL + 1))
  elif ! grep -Fq "starting (mcp_agents=$pkg_version, provider=$provider, transport=stdio, node=" "$err_file"; then
    red "FAIL: $label (missing starting banner)"
    cat "$err_file"
    FAIL=$((FAIL + 1))
  elif [ ! -e "$tmpdir/seen" ] || ! grep -Fq '"id":1' "$out_file"; then
    red "FAIL: $label (initialize or '$wait_for' did not arrive within 4s)"
    cat "$err_file"
    FAIL=$((FAIL + 1))
  elif [ -n "$expected" ] && { ! grep -Fq "provider CLI version ($expected" "$err_file" ||
    [ -z "$listening_line" ] || [ "$listening_line" -ge "$version_line" ]; }; then
    red "FAIL: $label (expected 'provider CLI version ($expected' after the listening line)"
    cat "$err_file"
    FAIL=$((FAIL + 1))
  elif [ -n "$detached_holder" ] && [ ! -s "$holder_pid_file" ]; then
    red "FAIL: $label (the detached stdout holder never started)"
    FAIL=$((FAIL + 1))
  elif [ -n "$expected" ] && [ ! -e "$tmpdir/helper-reaped" ]; then
    red "FAIL: $label (version probe helper outlived the settled probe)"
    FAIL=$((FAIL + 1))
  elif [ -z "$expected" ] && [ -n "$version_line" ]; then
    red "FAIL: $label (version logged before initialize was answered or after shutdown)"
    cat "$err_file"
    FAIL=$((FAIL + 1))
  elif [ -s "$pid_file" ] && kill -0 "$(cat "$pid_file")" 2>/dev/null; then
    red "FAIL: $label (version probe still running: $(cat "$pid_file"))"
    terminate_test_child "$(cat "$pid_file")"
    FAIL=$((FAIL + 1))
  elif [ -s "$helper_pid_file" ] && kill -0 "$(cat "$helper_pid_file")" 2>/dev/null; then
    red "FAIL: $label (version probe helper outlived the probe: $(cat "$helper_pid_file"))"
    terminate_test_child "$(cat "$helper_pid_file")"
    FAIL=$((FAIL + 1))
  else
    green "PASS: $label"
    PASS=$((PASS + 1))
  fi

  terminate_test_child "$(cat "$holder_pid_file" 2>/dev/null || true)"
  rm -rf "$tmpdir"
}

# ── Helper: verify shutdown survives a client closing stderr first ──
test_closed_stderr_shutdown() {
  local label="$1"
  local tmpdir output_file status

  echo "--- $label ---"

  tmpdir=$(mktemp -d)
  output_file=$(mktemp)
  set +e
  MCP_AGENTS_TEST_STATE_ROOT="$tmpdir/state" \
    node --input-type=module >"$output_file" 2>&1 <<'EOF'
import { spawn } from "node:child_process";
import { appendFileSync } from "node:fs";

const child = spawn(process.execPath, [
  "server.js",
  "--provider",
  "codex",
  "--codex-state-root",
  process.env.MCP_AGENTS_TEST_STATE_ROOT,
], {
  cwd: process.cwd(),
  detached: true,
  stdio: ["pipe", "pipe", "pipe"],
});

appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${child.pid}\n`);
child.stdout.resume();
const closed = new Promise((resolve) => {
  child.once("exit", (code, signal) => resolve({ kind: "exit", code, signal }));
});
child.stderr.setEncoding("utf8");
let stderr = "";
const ready = new Promise((resolve) => {
  child.stderr.on("data", (chunk) => {
    stderr += chunk;
    if (stderr.includes("Codex MCP adapter listening")) resolve({ kind: "ready" });
  });
});
let startupTimeout;
const startup = await Promise.race([
  ready,
  closed,
  new Promise((resolve) => {
    startupTimeout = setTimeout(() => resolve({ kind: "startup-timeout" }), 5_000);
  }),
]);
clearTimeout(startupTimeout);
if (startup.kind !== "ready") {
  try { process.kill(-child.pid, "SIGKILL"); } catch {}
  await Promise.race([
    closed,
    new Promise((resolve) => setTimeout(resolve, 1_000)),
  ]);
  console.error(`bridge did not become ready: ${JSON.stringify(startup)}\n${stderr}`);
  process.exit(123);
}

child.stderr.destroy();
child.stdin.end();

let timeout;
const result = await Promise.race([
  closed,
  new Promise((resolve) => {
    timeout = setTimeout(() => resolve({ kind: "timeout" }), 3_000);
  }),
]);
clearTimeout(timeout);

if (result.kind === "timeout") {
  try { process.kill(-child.pid, "SIGKILL"); } catch {}
  await Promise.race([
    closed,
    new Promise((resolve) => setTimeout(resolve, 1_000)),
  ]);
  console.error("bridge timed out after stderr closed");
  process.exit(124);
}
if (result.signal !== null) {
  console.error(`bridge exited from signal ${result.signal}`);
  process.exit(125);
}
if (result.code !== 0) {
  console.error(`bridge exited with status ${result.code}`);
  process.exit(126);
}
EOF
  status=$?
  set -e

  case "$status" in
    0)
      green "PASS: $label"
      PASS=$((PASS + 1))
      ;;
    123)
      red "FAIL: $label (bridge did not become ready)"
      cat "$output_file"
      FAIL=$((FAIL + 1))
      ;;
    124)
      red "FAIL: $label (bridge survived closed stderr past 3 seconds)"
      cat "$output_file"
      FAIL=$((FAIL + 1))
      ;;
    125)
      red "FAIL: $label (bridge exited from a signal)"
      cat "$output_file"
      FAIL=$((FAIL + 1))
      ;;
    *)
      red "FAIL: $label (exit $status)"
      cat "$output_file"
      FAIL=$((FAIL + 1))
      ;;
  esac
  rm -rf "$tmpdir"
  rm -f "$output_file"
}

# ── Helper: verify an over-limit frame cannot leave an orphaned bridge ──
# The stdio transport closes itself when a single frame exceeds its read
# buffer, and closing pauses stdin -- so the 'end' event the bridge normally
# shuts down on never arrives. Without a transport-close hook the keepAlive
# interval then holds the process open forever.
test_oversized_frame_shutdown() {
  local label="$1"
  local tmpdir output_file status

  echo "--- $label ---"

  tmpdir=$(mktemp -d)
  output_file=$(mktemp)
  set +e
  MCP_AGENTS_TEST_STATE_ROOT="$tmpdir/state" \
    node --input-type=module >"$output_file" 2>&1 <<'EOF'
import { spawn } from "node:child_process";
import { appendFileSync } from "node:fs";

const child = spawn(process.execPath, [
  "server.js",
  "--provider",
  "codex",
  "--codex-state-root",
  process.env.MCP_AGENTS_TEST_STATE_ROOT,
], {
  cwd: process.cwd(),
  detached: true,
  stdio: ["pipe", "pipe", "pipe"],
});

appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${child.pid}\n`);
child.stdout.resume();
child.stdin.on("error", () => {});
const closed = new Promise((resolve) => {
  child.once("exit", (code, signal) => resolve({ kind: "exit", code, signal }));
});
child.stderr.setEncoding("utf8");
let stderr = "";
const ready = new Promise((resolve) => {
  child.stderr.on("data", (chunk) => {
    stderr += chunk;
    if (stderr.includes("Codex MCP adapter listening")) resolve({ kind: "ready" });
  });
});
let startupTimeout;
const startup = await Promise.race([
  ready,
  closed,
  new Promise((resolve) => {
    startupTimeout = setTimeout(() => resolve({ kind: "startup-timeout" }), 5_000);
  }),
]);
clearTimeout(startupTimeout);
if (startup.kind !== "ready") {
  try { process.kill(-child.pid, "SIGKILL"); } catch {}
  await Promise.race([
    closed,
    new Promise((resolve) => setTimeout(resolve, 1_000)),
  ]);
  console.error(`bridge did not become ready: ${JSON.stringify(startup)}\n${stderr}`);
  process.exit(123);
}

// One frame past the transport's 10 MiB read buffer, with no framing newline.
child.stdin.write(`{"jsonrpc":"2.0","id":1,"method":"ping","params":{"pad":"${"x".repeat(11 * 1024 * 1024)}`);

let timeout;
const result = await Promise.race([
  closed,
  new Promise((resolve) => {
    timeout = setTimeout(() => resolve({ kind: "timeout" }), 5_000);
  }),
]);
clearTimeout(timeout);

if (result.kind === "timeout") {
  try { process.kill(-child.pid, "SIGKILL"); } catch {}
  await Promise.race([
    closed,
    new Promise((resolve) => setTimeout(resolve, 1_000)),
  ]);
  console.error(`bridge survived an over-limit frame as an orphan\n${stderr}`);
  process.exit(124);
}
if (result.signal !== null) {
  console.error(`bridge exited from signal ${result.signal}\n${stderr}`);
  process.exit(125);
}
if (result.code !== 0) {
  console.error(`bridge exited with status ${result.code}\n${stderr}`);
  process.exit(126);
}
if (!stderr.includes("(transport-close)")) {
  console.error(`bridge did not shut down through the transport close hook\n${stderr}`);
  process.exit(127);
}
EOF
  status=$?
  set -e

  case "$status" in
    0)
      green "PASS: $label"
      PASS=$((PASS + 1))
      ;;
    123)
      red "FAIL: $label (bridge did not become ready)"
      cat "$output_file"
      FAIL=$((FAIL + 1))
      ;;
    124)
      red "FAIL: $label (bridge survived an over-limit frame)"
      cat "$output_file"
      FAIL=$((FAIL + 1))
      ;;
    125)
      red "FAIL: $label (bridge exited from a signal)"
      cat "$output_file"
      FAIL=$((FAIL + 1))
      ;;
    127)
      red "FAIL: $label (shutdown did not come from the transport close hook)"
      cat "$output_file"
      FAIL=$((FAIL + 1))
      ;;
    *)
      red "FAIL: $label (exit $status)"
      cat "$output_file"
      FAIL=$((FAIL + 1))
      ;;
  esac
  rm -rf "$tmpdir"
  rm -f "$output_file"
}

# ── Helper: fake Claude CLI for background-job contract tests. It captures ──
# argv/cwd/stdin per process and emits deterministic stream-json, including
# fragmented, malformed, and unknown frames that the bridge must safely ignore.
write_claude_job_stub() {
  cat >"$1/claude" <<'EOF'
#!/usr/bin/env node
if (process.argv[2] === "--version") {
  process.stdout.write("9.8.7 (Claude Code)\n");
  process.exit(0);
}
const fs = require("fs");
const path = require("path");

const captureDir = process.env.MCP_STUB_CLAUDE_CAPTURE_DIR;
const { spawn } = require("child_process");
const base = path.join(captureDir, String(process.pid));
const argv = process.argv.slice(2);
const streaming = argv.includes("--input-format");
fs.appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${process.pid}\n`);
fs.writeFileSync(`${base}.json`, JSON.stringify({
  pid: process.pid,
  argv,
  userProxy: process.env.ANTHROPIC_AUTH_TOKEN === "SENTINEL_PROXY_TOKEN",
  extraEnv: process.env.MCP_UNRELATED === "SENTINEL_UNRELATED",
  parentKey: process.env.ANTHROPIC_API_KEY === "SENTINEL_PARENT_KEY",
  scrub: process.env.CLAUDE_CODE_SUBPROCESS_ENV_SCRUB === "1",
  cwd: process.cwd(),
  streaming,
  startedAt: Date.now(),
}));

let input = "";
let prompt = "";
let started = false;
const timers = [];
const later = (delay, fn) => timers.push(setTimeout(fn, delay));
const appendSignal = (value) =>
  fs.appendFileSync(`${base}.signals`, `${value}\n`);
const emit = (value) =>
  process.stdout.write(`${JSON.stringify(value)}\n`);
const emitSplit = (value, onFlushed = () => {}) => {
  const line = `${JSON.stringify(value)}\n`;
  // Fragment only inside the ASCII JSON prefix. Splitting a JS string between
  // UTF-16 surrogate halves would make the stub itself corrupt astral text.
  const splitAt = Math.min(17, line.length - 1);
  process.stdout.write(line.slice(0, splitAt));
  later(8, () => process.stdout.write(line.slice(splitAt), onFlushed));
};
const promptText = (message) => {
  const content = message?.message?.content;
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content
    .filter((part) => part?.type === "text" && typeof part.text === "string")
    .map((part) => part.text)
    .join("");
};
const quotaResponse = () => {
  if (!prompt.startsWith("QUOTA_")) return false;
  const model = argv[argv.indexOf("--model") + 1];
  const attemptFile = path.join(captureDir, "quota-attempt-count");
  let attempt = 0;
  try { attempt = Number(fs.readFileSync(attemptFile, "utf8")); } catch {}
  fs.writeFileSync(attemptFile, String(++attempt));
  const error = {
    type: "result", subtype: "success", is_error: true,
    api_error: "model_requires_usage_credits", api_error_status: 429,
    terminal_reason: "api_error", num_turns: 1, duration_api_ms: 0,
    total_cost_usd: 0,
    usage: {
      input_tokens: 0, output_tokens: 0,
      cache_creation_input_tokens: 0, cache_read_input_tokens: 0,
      cache_creation: { ephemeral_5m_input_tokens: 0, ephemeral_1h_input_tokens: 0 },
      server_tool_use: { web_search_requests: 0, web_fetch_requests: 0 },
    },
    modelUsage: {}, subagent_stats: { spawned: 0 },
    result: "SENTINEL_QUOTA_PROVIDER_ERROR",
  };
  let payload = error;
  let code = prompt.includes("EXIT0") ? 0 : 1;
  const apiError = {
    type: "assistant", is_api_error_message: true,
    api_error: "model_requires_usage_credits",
    message: { role: "assistant", content: [
      { type: "text", text: "SENTINEL_QUOTA_PROVIDER_ERROR" },
    ] },
  };
  if (prompt.includes("WORK")) error.usage.output_tokens = 12;
  if (prompt.includes("MISSING")) delete error.usage.cache_read_input_tokens;
  if (prompt.includes("SUBAGENT")) error.subagent_stats.spawned = 1;
  if (prompt.includes("MODEL_USAGE")) error.modelUsage.opus = { inputTokens: 1 };
  if (prompt.includes("API_TIME")) error.duration_api_ms = 1;
  if (prompt.includes("COST")) error.total_cost_usd = 0.01;
  if (prompt.includes("CACHE_USAGE")) error.usage.cache_creation.ephemeral_5m_input_tokens = 1;
  if (prompt.includes("SECOND_TURN")) error.num_turns = 2;
  if (prompt.includes("SERVER_TOOL")) error.usage.server_tool_use.web_search_requests = 1;
  if (prompt.includes("EXIT2")) code = 2;
  if (prompt.includes("OVERSIZE")) error.result = "O".repeat((10 * 1024 * 1024) + 1024);
  if (prompt.includes("WRONG_CODE")) error.api_error = "rate_limit_error";
  if (prompt.includes("AUTH")) {
    error.api_error = "authentication_error";
    error.api_error_status = 401;
    if (prompt.includes("STATUS")) delete error.api_error;
    else delete error.api_error_status;
    if (prompt.includes("LOGIN")) {
      delete error.api_error;
      error.result = "Failed to authenticate: this login reached its time limit and cannot be renewed. SENTINEL_LOGIN";
    }
    process.stderr.write("SENTINEL_AUTH_STDERR");
  }
  if (prompt.includes("ARRAY")) {
    payload = [{ type: "system", subtype: "init" }, apiError, error];
  }
  if (prompt === "QUOTA_TOOL") {
    payload = [{ type: "assistant", message: {
      content: [{ type: "tool_use", name: "Bash" }],
    } }, error];
  }
  if (prompt.includes("ASSISTANT")) {
    payload = [{ type: "assistant", message: {
      content: [{ type: "text", text: "SENTINEL_MODEL_WORK" }],
    } }, error];
  }
  if (prompt.includes("MALFORMED")) payload = "model_requires_usage_credits";
  if (prompt.includes("TEXT")) {
    payload = { type: "result", is_error: false,
      result: "model_requires_usage_credits" };
    code = 0;
  }
  if (prompt.includes("SUCCESS_DRAIN")) {
    payload = { type: "result", is_error: false, result: "QUOTA_DEFAULT_OK" };
    code = 0;
  }
  if ((model === "default" && !prompt.includes("REPEAT")) ||
      (prompt === "QUOTA_FILTERED" && model === "claude-sonnet-5-5")) {
    payload = { type: "result", is_error: false, result: "QUOTA_DEFAULT_OK" };
    code = 0;
    if (prompt.includes("EMPTY_AFTER") &&
        (attempt === (prompt.includes("EMPTY_BEFORE") ? 3 : 2) ||
          prompt.includes("TWICE"))) payload.result = "";
  }
  if (prompt.includes("EMPTY_BEFORE") && attempt === 1) {
    payload = {
      ...(prompt.includes("SAFE") ? error : { type: "result" }),
      is_error: false, result: "",
    };
    code = 0;
  }
  const deliver = () => {
    if (prompt.includes("LATE_DESCENDANT") && model !== "default") {
      const holder = spawn(process.execPath, ["-e", `
        const startedAt = Date.now();
        const waitForParentExit = () => {
          try { process.kill(Number(process.argv[2]), 0); }
          catch (error) {
            if (error.code !== "ESRCH") process.exit(2);
            setTimeout(() => process.stdout.write(process.argv[1] + "\\n"), 25);
            return;
          }
          if (Date.now() - startedAt > 1000) process.exit(2);
          setTimeout(waitForParentExit, 5);
        };
        waitForParentExit();
        setInterval(() => {}, 1000);
      `, JSON.stringify(payload), String(process.pid)], {
        stdio: ["ignore", process.stdout, process.stderr],
      });
      fs.writeFileSync(`${base}.holder`, String(holder.pid));
      fs.appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${holder.pid}\n`);
      holder.unref();
      process.exit(code);
    }
    if (Array.isArray(payload)) payload.forEach(emit);
    else {
      if (payload?.is_error === true) emit(apiError);
      emit(payload);
    }
    fs.writeFileSync(`${base}.delivered`, "ready");
    if (prompt.includes("DESCENDANT") && model !== "default") {
      const holder = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], {
        stdio: ["ignore", process.stdout, process.stderr],
      });
      fs.writeFileSync(`${base}.holder`, String(holder.pid));
      fs.appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${holder.pid}\n`);
      holder.unref();
    }
    if (prompt.includes("HOLD")) return;
    later(10, () => {
      if (prompt.includes("SIGNAL") && model !== "default") process.kill(process.pid, "SIGKILL");
      else process.exit(code);
    });
  };
  later(20, deliver);
  return true;
};
const finishReview = () => {
  if (started) return;
  started = true;
  if (quotaResponse()) return;
  if (prompt.startsWith("TIMEOUT") || prompt.startsWith("HANG")) {
    emit({ type: "system", subtype: "init", session_id: `stub-${process.pid}` });
    return;
  }

  if (prompt.startsWith("BASH_ANYWAY")) {
    // The answer arrives together with the settings, before a stop can reach the CLI.
    process.stdout.write([
      { type: "system", subtype: "init", session_id: `stub-${process.pid}`, tools: ["Bash", "Glob", "Grep", "Read"] },
      { type: "result", subtype: "success", is_error: false, result: "SENTINEL_UNCHECKED_ANSWER" },
    ].map((event) => `${JSON.stringify(event)}\n`).join(""));
    return;
  }

  // Schedule both halves before the malformed line, even if the event loop stalls.
  emitSplit({
    type: "system",
    subtype: "init",
    session_id: `stub-${process.pid}`,
    cwd: process.cwd(),
    model: argv[argv.indexOf("--model") + 1],
    permissionMode: "plan",
    tools: argv[argv.indexOf("--tools") + 1].split(","),
  });
  later(20, () => process.stdout.write("this is not json\n"));
  later(25, () => emit({
    type: "future_event",
    prompt: "SENTINEL_PROMPT",
    reasoning: "SENTINEL_REASONING",
  }));
  later(35, () => emit({
    type: "assistant",
    message: {
      role: "assistant",
      content: [{ type: "text", text: "SENTINEL_DRAFT" }],
    },
  }));
  later(45, () => emit({
    type: "stream_event",
    event: {
      type: "content_block_delta",
      delta: { type: "text_delta", text: "SENTINEL_PARTIAL" },
    },
  }));
  later(55, () => emit({
    type: "tool_progress",
    tool_name: "SENTINEL_TOOL",
    command: "SENTINEL_COMMAND",
    path: "/SENTINEL_PATH",
    output: "SENTINEL_OUTPUT",
    prompt: "SENTINEL_PROGRESS_PROMPT",
  }));

  let result = "CLAUDE_REVIEW_OK";
  if (prompt.startsWith("PAGE")) result = "🚀".repeat(32_780);
  if (prompt.startsWith("OVERSIZE")) {
    result = "O".repeat((10 * 1024 * 1024) + 1_024);
  }
  if (prompt.startsWith("EMPTY_THEN_OK")) {
    const attemptFile = path.join(captureDir, "empty-attempt-count");
    let attempt = 0;
    try { attempt = Number(fs.readFileSync(attemptFile, "utf8")); } catch {}
    attempt += 1;
    fs.writeFileSync(attemptFile, String(attempt));
    result = attempt === 1 ? "" : "CLAUDE_RETRY_OK";
  }
  if (prompt.startsWith("PROVIDER_ERROR")) {
    later(80, () => emitSplit(
      {
        type: "result",
        subtype: "error",
        is_error: true,
        result: "SENTINEL_PROVIDER_ERROR",
      },
      () => later(10, () => process.exit(0)),
    ));
  } else {
    later(80, () => emitSplit(
      {
        type: "result",
        subtype: "success",
        is_error: false,
        result,
      },
      () => later(10, () => process.exit(0)),
    ));
  }
};

process.on("SIGTERM", () => {
  appendSignal("SIGTERM");
  if (!prompt.startsWith("TIMEOUT")) process.exit(0);
});
process.on("SIGINT", () => {
  appendSignal("SIGINT");
  if (!prompt.startsWith("TIMEOUT")) process.exit(0);
});

process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  fs.appendFileSync(`${base}.stdin`, chunk);
  input += chunk;
  let newline;
  while ((newline = input.indexOf("\n")) !== -1) {
    const line = input.slice(0, newline);
    input = input.slice(newline + 1);
    let message;
    try {
      message = JSON.parse(line);
    } catch {
      continue;
    }
    if (message?.type === "user" && !started) {
      prompt = promptText(message);
      finishReview();
    }
    if (
      message?.type === "control_request" &&
      message?.request?.subtype === "interrupt"
    ) {
      appendSignal("CONTROL_INTERRUPT");
      if (!prompt.startsWith("TIMEOUT")) later(10, () => process.exit(0));
    }
  }
});
process.stdin.on("end", () => {
  if (streaming) return;
  prompt = input;
  if (quotaResponse()) return;
  emit({
    type: "result",
    subtype: "success",
    is_error: false,
    result: "LEGACY_CLAUDE_OK",
  });
  later(10, () => process.exit(0));
});
setInterval(() => {}, 1 << 30);
EOF
  chmod +x "$1/claude"
}

# Drives the Claude wrapper-owned background tools and emits one JSON summary.
write_claude_job_driver() {
  cat >"$1/claude-job-driver.mjs" <<'EOF'
import { spawn } from "node:child_process";
import {
  mkdirSync,
  readFileSync,
  readdirSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";

const [stubDir, serverDir, scenario, ...flags] = process.argv.slice(2);
const captureDir = `${stubDir}/captures`;
mkdirSync(captureDir, { recursive: true });
const terminalStates = new Set(["completed", "failed", "canceled"]);
const env = { ...process.env, HOME: stubDir, CLAUDE_CONFIG_DIR: `${stubDir}/config` };
for (const name of Object.keys(env)) {
  if (/^(ANTHROPIC_|CLAUDE_CODE_)/.test(name)) delete env[name];
}
const settings = {
  ANTHROPIC_BASE_URL: "http://127.0.0.1:8317",
  ANTHROPIC_AUTH_TOKEN: "SENTINEL_PROXY_TOKEN",
  ANTHROPIC_API_KEY: "",
  MCP_UNRELATED: "SENTINEL_UNRELATED",
};
if (scenario.startsWith("proxy-")) {
  if (scenario === "proxy-parent") env.ANTHROPIC_API_KEY = "SENTINEL_PARENT_KEY";
  if (scenario === "proxy-https") settings.ANTHROPIC_BASE_URL = "https://gateway.example";
  if (scenario === "proxy-default") delete env.CLAUDE_CONFIG_DIR;
  const dir = env.CLAUDE_CONFIG_DIR ?? `${env.HOME}/.claude`;
  mkdirSync(dir);
  writeFileSync(`${stubDir}/user.json`, JSON.stringify({
    env: settings, hooks: { Stop: ["SENTINEL_HOOK"] },
  }));
  symlinkSync(`${stubDir}/user.json`, `${dir}/settings.json`);
}
const child = spawn("node", ["server.js", "--provider", "claude", ...flags], {
  cwd: serverDir,
  env: {
    ...env,
    PATH: `${stubDir}:${process.env.PATH}`,
    MCP_STUB_CLAUDE_CAPTURE_DIR: captureDir,
    MCP_AGENTS_TEST_CLAUDE_JOB_TIMEOUT_MS:
      scenario === "timeout" || scenario.includes("DEADLINE") ? "400" : "4000",
    MCP_AGENTS_TEST_CLAUDE_JOB_RETENTION_MS:
      scenario === "retention" ? "80" : "3600000",
    MCP_AGENTS_TEST_CLAUDE_CANCEL_TERM_MS: scenario.includes("DEADLINE") ? "500" : "35",
    MCP_AGENTS_TEST_CLAUDE_CANCEL_KILL_MS: "35",
    MCP_AGENTS_TEST_CLAUDE_MAX_ACTIVE_JOBS:
      scenario === "capacity" ? "2" : "8",
    MCP_AGENTS_TEST_CLAUDE_MAX_RETAINED_JOBS:
      scenario === "retained" ? "2" : "32",
  },
  stdio: ["pipe", "pipe", "pipe"],
});

let stdout = "";
let stderr = "";
let parseBuffer = "";
let nextId = 2;
let driverError;
const frames = [];
const pending = new Map();
const data = {
  starts: [],
  statuses: [],
  results: [],
  cancels: [],
  invalid: [],
  pings: [],
};

child.stdin.on("error", () => {});
child.stdout.setEncoding("utf8");
child.stderr.setEncoding("utf8");
child.stderr.on("data", (chunk) => { stderr += chunk; });
const send = (message) => {
  if (child.stdin.writable) {
    child.stdin.write(`${JSON.stringify(message)}\n`);
  }
};
const request = (method, params, id = nextId++) => new Promise((resolve, reject) => {
  const timer = setTimeout(() => {
    pending.delete(JSON.stringify(id));
    reject(new Error(`request ${JSON.stringify(id)} timed out`));
  }, 3_500);
  pending.set(JSON.stringify(id), {
    resolve: (frame) => {
      clearTimeout(timer);
      resolve(frame);
    },
  });
  send({ jsonrpc: "2.0", id, method, params });
});
const callTool = (name, args, id, meta) => request(
  "tools/call",
  {
    name,
    arguments: args,
    ...(meta ? { _meta: meta } : {}),
  },
  id,
);
const structured = (frame) => frame?.result?.structuredContent;
const startJob = async (prompt, model, shell) => {
  const frame = await callTool("claude-start", { prompt, cwd: serverDir, model, shell });
  data.starts.push(frame);
  const jobId = structured(frame)?.jobId;
  if (typeof jobId !== "string" || !jobId) {
    throw new Error(`claude-start did not return a jobId: ${JSON.stringify(frame)}`);
  }
  return { jobId, cursor: structured(frame).cursor ?? 0 };
};
const status = async (jobId, cursor, waitMs = 100) => {
  const frame = await callTool(
    "claude-status",
    { jobId, cursor, wait_ms: waitMs },
  );
  data.statuses.push(frame);
  return frame;
};
const statusUntilTerminal = async (jobId, initialCursor = 0) => {
  let cursor = initialCursor;
  for (let attempt = 0; attempt < 40; attempt += 1) {
    const frame = await status(jobId, cursor, 120);
    const value = structured(frame);
    if (!value) throw new Error(`status missing structuredContent: ${JSON.stringify(frame)}`);
    if (terminalStates.has(value.state)) return frame;
    cursor = value.cursor;
  }
  throw new Error(`job ${jobId} did not become terminal`);
};
const result = async (jobId, offset = 0) => {
  const frame = await callTool("claude-result", { jobId, offset });
  data.results.push(frame);
  return frame;
};
const cancel = async (jobId) => {
  const frame = await callTool("claude-cancel", { jobId });
  data.cancels.push(frame);
  return frame;
};
const ping = async () => {
  const frame = await callTool("ping", {});
  data.pings.push(frame);
  return frame;
};
const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const waitForCaptureCount = async (expected) => {
  for (let attempt = 0; attempt < 50; attempt += 1) {
    const count = readdirSync(captureDir)
      .filter((name) => name.endsWith(".json"))
      .length;
    if (count >= expected) return;
    await delay(20);
  }
  throw new Error(`expected ${expected} Claude captures`);
};
const waitForQuotaResult = async () => {
  for (let attempt = 0; attempt < 500; attempt += 1) {
    if (readdirSync(captureDir).some((name) => name.endsWith(".delivered"))) return;
    await delay(2);
  }
  throw new Error("expected quota result before stopping the request");
};
const capturedPidForPrompt = (expectedPrompt) => {
  for (const name of readdirSync(captureDir).filter((item) => item.endsWith(".stdin"))) {
    const base = `${captureDir}/${name.slice(0, -6)}`;
    const raw = readFileSync(`${base}.stdin`, "utf8");
    const matched = raw
      .split("\n").filter(Boolean)
      .flatMap((line) => {
        try { return [JSON.parse(line)]; } catch { return []; }
      })
      .some((message) =>
        message?.type === "user" &&
        message?.message?.content === expectedPrompt
      );
    if (matched) return JSON.parse(readFileSync(`${base}.json`, "utf8")).pid;
  }
  return undefined;
};
const pidIsAlive = (pid) => {
  if (!pid) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
};

child.stdout.on("data", (chunk) => {
  const text = chunk;
  stdout += text;
  parseBuffer += text;
  let newline;
  while ((newline = parseBuffer.indexOf("\n")) !== -1) {
    const line = parseBuffer.slice(0, newline);
    parseBuffer = parseBuffer.slice(newline + 1);
    if (!line) continue;
    let frame;
    try {
      frame = JSON.parse(line);
    } catch {
      continue;
    }
    frames.push(frame);
    const waiter = pending.get(JSON.stringify(frame.id));
    if (waiter) {
      pending.delete(JSON.stringify(frame.id));
      waiter.resolve(frame);
    }
  }
});

const closed = new Promise((resolve) => {
  child.once("close", (code, signal) => resolve({ code, signal }));
});
const hardStop = setTimeout(() => {
  try { child.kill("SIGKILL"); } catch {}
}, 7_000);

try {
  await request("initialize", {
    protocolVersion: "2024-11-05",
    capabilities: {},
    clientInfo: { name: "claude-job-test", version: "0" },
  }, 1);
  send({ jsonrpc: "2.0", method: "notifications/initialized" });

  if (["models", "models-sonnet", "models-opus-5-5"].includes(scenario)) {
    const listed = await request("tools/list", {});
    data.tools = listed.result.tools.filter(({ name }) => ["claude_code", "claude-start"].includes(name));
    const blocked = scenario === "models" ? "claude-fable-5-2" : "claude-opus-5-6";
    for (const name of ["claude_code", "claude-start"]) {
      data.invalid.push(await callTool(name, { prompt: "NORMAL", cwd: serverDir, model: blocked }));
    }
    data.legacy = await callTool("claude_code", { prompt: "LEGACY" });
    const job = await startJob("NORMAL", scenario === "models" ? "claude-sonnet-5-5" : undefined);
    await statusUntilTerminal(job.jobId);
    await result(job.jobId);
  } else if (scenario === "models-quota") {
    const model = "claude-fable-5-2";
    data.legacy = await callTool("claude_code", { prompt: "QUOTA_FILTERED", model });
    const job = await startJob("QUOTA_FILTERED", model);
    await statusUntilTerminal(job.jobId);
    await result(job.jobId);
  } else if (scenario === "proxy-invalid") {
    for (const patch of [
      { ANTHROPIC_BASE_URL: undefined }, { ANTHROPIC_AUTH_TOKEN: "" },
      { ANTHROPIC_AUTH_TOKEN: "invalid\nSENTINEL_PROXY_TOKEN" },
      { ANTHROPIC_BASE_URL: "http://proxy.example" },
      { ANTHROPIC_BASE_URL: "https://SENTINEL_HOOK@proxy.example" },
      { ANTHROPIC_BASE_URL: "https://proxy.example/SENTINEL_HOOK" },
      { ANTHROPIC_BASE_URL: "https://proxy.example/?SENTINEL_HOOK" },
      { ANTHROPIC_BASE_URL: "https://proxy.example/#SENTINEL_HOOK" },
    ]) {
      writeFileSync(`${stubDir}/user.json`, JSON.stringify({ env: { ...settings, ...patch } }));
      const job = await startJob("NORMAL");
      await statusUntilTerminal(job.jobId);
    }
    writeFileSync(`${stubDir}/user.json`, "{SENTINEL_HOOK");
    const job = await startJob("NORMAL");
    await statusUntilTerminal(job.jobId);
  } else if (scenario.startsWith("proxy-")) {
    const job = await startJob("EMPTY_THEN_OK");
    await statusUntilTerminal(job.jobId);
    await result(job.jobId);
    data.legacy = await callTool("claude_code", { prompt: "LEGACY" });
  } else if (scenario.startsWith("quota-blocking-")) {
    const prompt = scenario.slice("quota-blocking-".length);
    const quotaRequestId = "quota-blocking-request";
    const quotaStartedAt = Date.now();
    const quotaRequest = callTool("claude_code", {
      model: prompt === "QUOTA_OPUS" ? "claude-opus-5-6" : "claude-fable-5-2",
      prompt, timeout_ms: prompt.includes("SUCCESS_DRAIN") ? 400 :
        prompt.includes("DEADLINE") ? 150 : 2_000,
    }, quotaRequestId).then((frame) => {
      data.quotaResult = frame;
      data.quotaDurationMs = Date.now() - quotaStartedAt;
    });
    if (prompt.includes("CANCEL") || prompt.includes("SHUTDOWN")) {
      quotaRequest.catch(() => {});
      await waitForQuotaResult();
      if (prompt.includes("SHUTDOWN")) child.stdin.end();
      else {
        send({ jsonrpc: "2.0", method: "notifications/cancelled",
          params: { requestId: quotaRequestId, reason: "cancel after quota result" } });
        await delay(120);
        await ping();
      }
    } else {
      await quotaRequest;
      await ping();
    }
  } else if (scenario.startsWith("quota-background-")) {
    const prompt = scenario.slice("quota-background-".length);
    const job = await startJob(prompt, prompt === "QUOTA_OPUS" ? "claude-opus-5-6" : "claude-fable-5-2");
    data.quotaJobId = job.jobId;
    if (prompt.includes("CANCEL") || prompt.includes("SHUTDOWN")) {
      await waitForQuotaResult();
      if (prompt.includes("SHUTDOWN")) child.stdin.end();
      else await cancel(job.jobId);
    }
    if (!prompt.includes("SHUTDOWN")) {
      data.quotaTerminal = await statusUntilTerminal(job.jobId, job.cursor);
      data.quotaResult = await result(job.jobId);
      const next = await startJob("NORMAL AFTER QUOTA");
      data.followupTerminal = await statusUntilTerminal(next.jobId, next.cursor);
      data.followupResult = await result(next.jobId);
      await ping();
    }
  } else if (scenario === "lifecycle") {
    const job = await startJob("NORMAL");
    const immediate = await status(job.jobId, 0, 0);
    const terminal = await statusUntilTerminal(
      job.jobId,
      structured(immediate)?.cursor ?? job.cursor,
    );
    data.futureCursor = await status(
      job.jobId,
      (structured(terminal)?.cursor ?? 0) + 1,
      0,
    );
    await result(job.jobId);
    data.futureOffset = await callTool("claude-result", { jobId: job.jobId, offset: 99 });
    await ping();
    data.lifecycleJobId = job.jobId;
    data.lifecycleTerminal = terminal;
  } else if (scenario === "legacy") {
    data.legacy = await callTool("claude_code", {
      prompt: "LEGACY",
      timeout_ms: 2_000,
      effort: "ignored-for-compatibility",
    });
    await ping();
  } else if (scenario === "invalid") {
    for (const tool of ["claude-start", "claude_code"]) {
      data.invalid.push(await callTool(tool, {
        prompt: "NORMAL", cwd: serverDir, model: "unknown-model",
      }));
    }
    data.invalid.push(await callTool("claude-start", {
      prompt: "NORMAL",
      cwd: "relative/path",
    }));
    data.invalid.push(await callTool("claude-start", {
      prompt: "NORMAL",
      cwd: serverDir,
      timeout_ms: 1,
    }));
    data.invalid.push(await callTool("claude-start", {
      prompt: "NORMAL",
      cwd: serverDir,
      shell: "false",
    }));
    data.invalid.push(await callTool("claude-status", {
      jobId: "missing-cursor",
    }));
    data.invalid.push(await callTool("claude-status", {
      jobId: "invalid-wait",
      cursor: 0,
      wait_ms: 60_001,
    }));
    await ping();
  } else if (scenario === "cancel") {
    const hanging = await startJob("HANG");
    const sibling = await startJob("NORMAL SIBLING");
    let running = await status(hanging.jobId, 0, 120);
    if ((structured(running)?.cursor ?? 0) === 0) {
      running = await status(hanging.jobId, 0, 120);
    }
    const waitCursor = structured(running)?.cursor ?? 0;
    const waiterId = "cancel-only-the-waiter";
    data.waiterId = waiterId;
    callTool(
      "claude-status",
      { jobId: hanging.jobId, cursor: waitCursor, wait_ms: 1_000 },
      waiterId,
    ).then((frame) => { data.waiterFrame = frame; }).catch(() => {});
    await delay(30);
    send({
      jsonrpc: "2.0",
      method: "notifications/cancelled",
      params: { requestId: waiterId, reason: "test waiter cancellation" },
    });
    // The MCP SDK may either deliver the handler's prompt abort result or
    // suppress the canceled request's response. Snapshot whichever observable
    // outcome occurred before the explicit job cancellation below.
    await delay(100);
    data.waiterFrameBeforeJobCancel = data.waiterFrame;
    data.afterWaiterCancel = await status(hanging.jobId, waitCursor, 0);
    const firstCancel = await cancel(hanging.jobId);
    data.hangingTerminal = await statusUntilTerminal(
      hanging.jobId,
      structured(firstCancel)?.cursor ?? waitCursor,
    );
    data.hangingPid = capturedPidForPrompt("HANG");
    data.hangingAliveAfterTerminal = pidIsAlive(data.hangingPid);
    data.secondCancel = await cancel(hanging.jobId);
    data.siblingTerminal = await statusUntilTerminal(
      sibling.jobId,
      sibling.cursor,
    );
    await result(sibling.jobId);
    await ping();
    data.hangingJobId = hanging.jobId;
    data.siblingJobId = sibling.jobId;
  } else if (scenario === "timeout") {
    const timedOut = await startJob("TIMEOUT");
    data.timeoutTerminal = await statusUntilTerminal(
      timedOut.jobId,
      timedOut.cursor,
    );
    data.timeoutPid = capturedPidForPrompt("TIMEOUT");
    data.timeoutAliveAfterTerminal = pidIsAlive(data.timeoutPid);
    const followup = await startJob("NORMAL AFTER TIMEOUT");
    data.followupTerminal = await statusUntilTerminal(
      followup.jobId,
      followup.cursor,
    );
    await result(followup.jobId);
    await ping();
  } else if (scenario === "retry") {
    const job = await startJob("EMPTY_THEN_OK");
    data.retryTerminal = await statusUntilTerminal(job.jobId, job.cursor);
    data.retryResult = await result(job.jobId);
  } else if (scenario === "shell-off") {
    // The empty first answer proves that a retry keeps the setting.
    const job = await startJob("EMPTY_THEN_OK", undefined, false);
    data.shellTerminal = await statusUntilTerminal(job.jobId, job.cursor);
    data.shellResult = await result(job.jobId);
  } else if (scenario === "shell-mismatch") {
    const job = await startJob("BASH_ANYWAY", undefined, false);
    data.shellTerminal = await statusUntilTerminal(job.jobId, job.cursor);
    data.shellResult = await result(job.jobId);
    await ping();
  } else if (scenario === "provider-error") {
    const job = await startJob("PROVIDER_ERROR");
    data.providerErrorTerminal = await statusUntilTerminal(
      job.jobId,
      job.cursor,
    );
    data.providerErrorResult = await result(job.jobId);
    await ping();
  } else if (scenario === "progress") {
    const job = await startJob("HANG PROGRESS");
    data.progressStatus = await callTool(
      "claude-status",
      { jobId: job.jobId, cursor: 0, wait_ms: 500 },
      undefined,
      { progressToken: "claude-progress-token" },
    );
    data.progressHeartbeat = await callTool(
      "claude-status",
      {
        jobId: job.jobId,
        cursor: structured(data.progressStatus)?.cursor ?? 0,
        wait_ms: 30,
      },
      undefined,
      { progressToken: "claude-progress-token" },
    );
    await cancel(job.jobId);
    data.progressTerminal = await statusUntilTerminal(
      job.jobId,
      structured(data.cancels.at(-1))?.cursor ?? 0,
    );
  } else if (scenario === "disconnect") {
    const job = await startJob("HANG DISCONNECT");
    data.disconnectStatus = await status(job.jobId, 0, 500);
  } else if (scenario === "paging") {
    const job = await startJob("PAGE");
    await statusUntilTerminal(job.jobId, job.cursor);
    const first = await result(job.jobId, 0);
    const second = await result(
      job.jobId,
      structured(first)?.nextOffset ?? 0,
    );
    data.pageFirst = first;
    data.pageSecond = second;
  } else if (scenario === "oversize") {
    const job = await startJob("OVERSIZE");
    data.oversizeTerminal = await statusUntilTerminal(job.jobId, job.cursor);
    data.oversizeResult = await result(job.jobId);
    await ping();
  } else if (scenario === "retention") {
    const job = await startJob("NORMAL RETENTION");
    await statusUntilTerminal(job.jobId, job.cursor);
    await result(job.jobId);
    await delay(140);
    data.expired = await status(job.jobId, 0, 0);
    await ping();
  } else if (scenario === "capacity") {
    const first = await startJob("HANG A");
    const second = await startJob("HANG B");
    await waitForCaptureCount(2);
    data.capacityRejected = await callTool("claude-start", {
      prompt: "HANG C",
      cwd: serverDir,
    });
    await cancel(first.jobId);
    await cancel(second.jobId);
    await statusUntilTerminal(
      first.jobId,
      structured(data.cancels[0])?.cursor ?? first.cursor,
    );
    await statusUntilTerminal(
      second.jobId,
      structured(data.cancels[1])?.cursor ?? second.cursor,
    );
    await ping();
  } else if (scenario === "retained") {
    const first = await startJob("NORMAL RETAINED ONE");
    await statusUntilTerminal(first.jobId, first.cursor);
    await result(first.jobId);
    const second = await startJob("NORMAL RETAINED TWO");
    await statusUntilTerminal(second.jobId, second.cursor);
    await result(second.jobId);
    const third = await startJob("NORMAL RETAINED THREE");
    data.stillRetained = await status(second.jobId, 0, 0);
    data.evicted = await status(first.jobId, 0, 0);
    await statusUntilTerminal(third.jobId, third.cursor);
    await result(third.jobId);
  } else {
    throw new Error(`unknown scenario ${scenario}`);
  }
} catch (error) {
  driverError = error instanceof Error ? error.message : String(error);
} finally {
  await delay(50);
  try { child.stdin.end(); } catch {}
}

const closeInfo = await closed;
clearTimeout(hardStop);
const captures = readdirSync(captureDir)
  .filter((name) => name.endsWith(".json"))
  .sort()
  .map((name) => {
    const base = `${captureDir}/${name.slice(0, -5)}`;
    const meta = JSON.parse(readFileSync(`${base}.json`, "utf8"));
    let rawStdin = "";
    let signals = [];
    try { rawStdin = readFileSync(`${base}.stdin`, "utf8"); } catch {}
    try {
      signals = readFileSync(`${base}.signals`, "utf8")
        .split("\n").filter(Boolean);
    } catch {}
    const stdinParsed = rawStdin
      .split("\n")
      .filter(Boolean)
      .flatMap((line) => {
        try { return [JSON.parse(line)]; } catch { return []; }
      });
    let alive = false;
    try {
      process.kill(meta.pid, 0);
      alive = true;
    } catch {}
    let holderPid;
    try { holderPid = Number(readFileSync(`${base}.holder`, "utf8")); } catch {}
    return {
      meta, rawStdin, stdinParsed, signals, alive,
      holderPid, holderAlive: pidIsAlive(holderPid),
    };
  }).sort((left, right) => left.meta.startedAt - right.meta.startedAt);

if (scenario === "paging") {
  const pageMetrics = (frame) => {
    const contentText = frame?.result?.content?.[0]?.text ?? "";
    const structuredText = frame?.result?.structuredContent?.text ?? "";
    return {
      contentCodePoints: Array.from(contentText).length,
      structuredCodePoints: Array.from(structuredText).length,
      equal: contentText === structuredText,
      allRocket: Array.from(contentText).every((char) => char === "🚀"),
      offset: frame?.result?.structuredContent?.offset,
      nextOffset: frame?.result?.structuredContent?.nextOffset,
      endOffset: frame?.result?.structuredContent?.endOffset,
      done: frame?.result?.structuredContent?.done,
    };
  };
  data.pageMetrics = [
    pageMetrics(data.pageFirst),
    pageMetrics(data.pageSecond),
  ];
  for (const frame of frames) {
    const content = frame?.result?.content?.[0];
    if (typeof content?.text === "string" && content.text.length > 1_000) {
      content.text = `[omitted ${Array.from(content.text).length} code points]`;
    }
    const resultText = frame?.result?.structuredContent;
    if (typeof resultText?.text === "string" && resultText.text.length > 1_000) {
      resultText.text =
        `[omitted ${Array.from(resultText.text).length} code points]`;
    }
  }
}

process.stdout.write(`${JSON.stringify({
  scenario,
  driverError,
  closeInfo,
  frames,
  captures,
  data,
  stderr,
  rawParseTail: parseBuffer,
})}\n`);
EOF
}

test_claude_job() {
  local label="$1"
  local scenario="$2"
  local predicate="$3"
  local tmpdir
  local status
  local summary
  local ok=1

  echo "--- $label ---"
  tmpdir=$(mktemp -d)
  write_claude_job_stub "$tmpdir"
  write_claude_job_driver "$tmpdir"
  # A fresh executable can take longer to launch on macOS than the 150 ms
  # quota deadline. Warm the stub before measuring the bridge's behavior.
  "$tmpdir/claude" --version >/dev/null

  set +e
  summary=$(
    $TIMEOUT_CMD 9 node "$tmpdir/claude-job-driver.mjs" \
      "$tmpdir" "$(pwd)" "$scenario" "${@:4}" 2>/dev/null
  )
  status=$?
  set -e

  [ "$status" -eq 0 ] || ok=0
  printf '%s' "$summary" | jq -e \
    "(.driverError == null) and (.closeInfo.code == 0) and ($predicate)" \
    >/dev/null 2>&1 || ok=0

  if [ "$ok" -eq 1 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (status=$status)"
    echo "  Summary: ${summary:0:12000}"
    FAIL=$((FAIL + 1))
  fi

  rm -rf "$tmpdir"
}

# ── Helper: a real App Server workspace-write turn honors sandbox + cwd. ──
test_codex_percall_write() {
  local label="$1"
  local probe_dir probe_file state_dir output_file status RESPONSE shape_ok
  echo "--- $label ---"

  probe_dir=$(mktemp -d)
  probe_file="$probe_dir/mcp_agents_probe.txt"
  state_dir=$(mktemp -d)
  output_file=$(mktemp)

  set +e
  {
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"0.0.1"}}}'
    sleep 0.3
    printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    sleep 0.3
    printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"codex\",\"arguments\":{\"prompt\":\"Create a file named mcp_agents_probe.txt containing exactly OK in your current working directory. Read it back and reply with only OK after verifying that exact file exists and contains OK; otherwise reply FAILURE.\",\"sandbox\":\"workspace-write\",\"cwd\":\"$probe_dir\",\"model_reasoning_effort\":\"xhigh\"}}}"
    sleep 75
  } | $TIMEOUT_CMD 105 $SERVER --provider codex \
    --codex-state-root "$state_dir" >"$output_file" 2>/dev/null
  status=$?
  set -e
  RESPONSE=$(cat "$output_file")
  rm -f "$output_file"

  shape_ok=0
  if echo "$RESPONSE" | jq -s -e '
    ([.[] | select(.id == 2)] | length == 1) and
    ([.[] | select(.id == 2)][0].result |
      (.isError != true) and
      (.structuredContent.threadId | type == "string" and length > 0) and
      (.structuredContent.content | type == "string")) and
    ([.[] | select(
      .method == "codex/event" or
      (((.method // "") | startswith("thread/")) or
       ((.method // "") | startswith("turn/")) or
       ((.method // "") | startswith("item/"))))] | length == 0)
  ' >/dev/null 2>&1; then
    shape_ok=1
  fi

  if [ "$status" -eq 0 ] && [ -f "$probe_file" ] &&
    [ "$(cat "$probe_file")" = "OK" ] && [ "$shape_ok" -eq 1 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label"
    [ "$status" -eq 0 ] || echo "  server exited non-zero ($status)"
    [ -f "$probe_file" ] || echo "  probe file not created — per-call sandbox/cwd did not grant writes"
    if [ -f "$probe_file" ] && [ "$(cat "$probe_file")" != "OK" ]; then
      echo "  probe file content was not exactly OK"
    fi
    [ "$shape_ok" -eq 1 ] || echo "  App Server wrapper result shape or isolation was unexpected"
    echo "  Response: $RESPONSE"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$probe_dir" "$state_dir"
}

test_codex_unload_reaps_project_mcp() {
  local label="$1"
  local fixture capture state_dir output_file status RESPONSE node_bin started pid
  local result_ok app_alive
  echo "--- $label ---"

  # A git project whose .codex/config.toml starts a sentinel MCP server. A
  # workspace-write turn makes real Codex auto-trust it, so the sentinel runs
  # for that thread. Once the bridge releases the finished thread, Codex must
  # unload it after thread_unload_delay (60 s) and stop the sentinel while the
  # App Server itself keeps running. Before the fix the sentinel lived forever.
  fixture=$(CDPATH='' cd -- "$(mktemp -d)" && pwd -P)
  capture=$(CDPATH='' cd -- "$(mktemp -d)" && pwd -P)
  state_dir=$(mktemp -d)
  output_file=$(mktemp)
  node_bin=$(command -v node)
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$fixture" init -q
  mkdir -p "$fixture/.codex"
  # Codex hands MCP servers a filtered environment, so every path is baked in.
  cat >"$fixture/.codex/sentinel.mjs" <<EOF
import fs from "node:fs";
fs.writeFileSync("$capture/started-" + process.pid, "");
let buffer = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  buffer += chunk;
  let newline;
  while ((newline = buffer.indexOf("\n")) >= 0) {
    const line = buffer.slice(0, newline);
    buffer = buffer.slice(newline + 1);
    let message;
    try { message = JSON.parse(line); } catch { continue; }
    if (message.id === undefined) continue;
    const result = message.method === "initialize"
      ? {
        protocolVersion: message.params?.protocolVersion ?? "2025-06-18",
        capabilities: { tools: {} },
        serverInfo: { name: "sentinel", version: "0.0.1" },
      }
      : message.method === "tools/list" ? { tools: [] } : {};
    process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: message.id, result }) + "\n");
  }
});
process.stdin.on("end", () => process.exit(0));
setInterval(() => { if (!fs.existsSync("$capture")) process.exit(0); }, 1000);
EOF
  cat >"$fixture/.codex/config.toml" <<EOF
[mcp_servers.sentinel]
command = "$node_bin"
args = ["$fixture/.codex/sentinel.mjs"]
EOF

  set +e
  {
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"0.0.1"}}}'
    sleep 0.3
    printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
    sleep 0.3
    printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"codex\",\"arguments\":{\"prompt\":\"Reply with only OK. Do not run any commands.\",\"sandbox\":\"workspace-write\",\"cwd\":\"$fixture\"}}}"
    for _ in $(seq 1 200); do
      grep -q '"id":2' "$output_file" 2>/dev/null && break
      sleep 0.5
    done
    sleep 3
    for started in "$capture"/started-*; do
      [ -e "$started" ] || continue
      pid=${started##*-}
      kill -0 "$pid" 2>/dev/null && echo "$pid" >>"$capture/alive-before"
    done
    sleep 75
    for started in "$capture"/started-*; do
      [ -e "$started" ] || continue
      pid=${started##*-}
      kill -0 "$pid" 2>/dev/null && echo "$pid" >>"$capture/alive-after"
    done
    for owner in "$state_dir"/projects/*/v1/bridges/*/owner.json; do
      [ -e "$owner" ] || continue
      pid=$(jq -r '.childPid // empty' "$owner" 2>/dev/null)
      [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && echo "$pid" >>"$capture/app-alive"
    done
  } | $TIMEOUT_CMD 240 $SERVER --provider codex \
    --codex-state-root "$state_dir" >"$output_file" 2>/dev/null
  status=$?
  set -e
  RESPONSE=$(cat "$output_file")
  rm -f "$output_file"

  result_ok=0
  if echo "$RESPONSE" | jq -s -e '
    ([.[] | select(.id == 2)] | length == 1) and
    ([.[] | select(.id == 2)][0] |
      (.error == null) and (.result | type == "object") and
      (.result.isError != true) and
      (.result.structuredContent.threadId | type == "string" and length > 0))
  ' >/dev/null 2>&1; then
    result_ok=1
  fi
  app_alive=0
  [ -s "$capture/app-alive" ] && app_alive=1

  if [ "$status" -eq 0 ] && [ "$result_ok" -eq 1 ] && [ -s "$capture/alive-before" ] &&
    [ ! -s "$capture/alive-after" ] && [ "$app_alive" -eq 1 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label"
    [ "$status" -eq 0 ] || echo "  server exited non-zero ($status)"
    [ "$result_ok" -eq 1 ] || echo "  the workspace-write call did not return a successful result"
    [ -s "$capture/alive-before" ] ||
      echo "  control failed: the project sentinel MCP server never ran, so nothing was proven"
    [ ! -s "$capture/alive-after" ] ||
      echo "  sentinel MCP server still running after the unload delay: $(tr '\n' ' ' <"$capture/alive-after")"
    [ "$app_alive" -eq 1 ] ||
      echo "  the App Server had exited, so a reap could not be attributed to the thread unload"
    echo "  Response: ${RESPONSE:0:4000}"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$fixture" "$capture" "$state_dir"
}

write_codex_app_server_stub() {
  cat >"$1/codex" <<'EOF'
#!/usr/bin/env node
const fs = require("node:fs");

if (process.argv[2] === "--version") {
  process.stdout.write(`${process.env.MCP_STUB_CODEX_VERSION || "codex-cli 0.177.1"}\n`);
  process.exit(0);
}

const captureDir = process.env.MCP_STUB_APP_CAPTURE_DIR;
const mode = process.env.MCP_STUB_APP_MODE || "normal";
const workspace = process.env.MCP_STUB_APP_WORKSPACE;
const spawnFile = `${captureDir}/app-spawns.jsonl`;
const captureFile = `${captureDir}/app-stdin.jsonl`;
fs.appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${process.pid}\n`);
const previousSpawns = fs.existsSync(spawnFile)
  ? fs.readFileSync(spawnFile, "utf8").split("\n").filter(Boolean).length
  : 0;
const spawnOrdinal = previousSpawns + 1;
const fileMode = (path) => {
  try { return (fs.statSync(path).mode & 0o777).toString(8); }
  catch { return null; }
};
const linkInfo = (path) => {
  try {
    const stat = fs.lstatSync(path);
    return {
      symlink: stat.isSymbolicLink(),
      target: fs.realpathSync(path),
      mode: fileMode(fs.realpathSync(path)),
    };
  } catch { return null; }
};
fs.appendFileSync(spawnFile, `${JSON.stringify({
  pid: process.pid,
  ppid: process.ppid,
  ordinal: spawnOrdinal,
  argv: process.argv.slice(2),
  codexHome: process.env.CODEX_HOME,
  sqliteHome: process.env.CODEX_SQLITE_HOME || null,
  homeMode: fileMode(process.env.CODEX_HOME),
  authMode: fileMode(`${process.env.CODEX_HOME}/auth.json`),
  configMode: fileMode(`${process.env.CODEX_HOME}/config.toml`),
  config: fs.readFileSync(`${process.env.CODEX_HOME}/config.toml`, "utf8"),
  modelsMode: fileMode(`${process.env.CODEX_HOME}/models_cache.json`),
  storage: {
    sessions: linkInfo(`${process.env.CODEX_HOME}/sessions`),
    archived: linkInfo(`${process.env.CODEX_HOME}/archived_sessions`),
    writerLocks: linkInfo(`${process.env.CODEX_HOME}/thread-writer-locks`),
    goals: process.env.CODEX_SQLITE_HOME
      ? linkInfo(`${process.env.CODEX_SQLITE_HOME}/goals_1.sqlite`)
      : null,
  },
})}\n`);

if (process.argv[2] !== "app-server") {
  process.stderr.write(`expected app-server, got ${process.argv.slice(2).join(" ")}\n`);
  process.exit(64);
}
if (mode === "unavailable") process.exit(127);

let inputBuffer = "";
let threadCounter = 0;
let turnCounter = 0;
let active = null;
let turnStartFailed = false;
let startHeld = false;
let heldTurnId = null;
let heldTurnActive = false;
let lateResume = null;
const deletedThreads = new Set();
const goals = new Map();
const unsubscribedThreads = new Set();
const ephemeralThreads = new Set();
// A thread keeps the config it was loaded with while it stays subscribed.
const loadedConfigs = new Map();
// Lets one scenario change what the stub reports between two calls.
const overrides = () => {
  try { return JSON.parse(fs.readFileSync(`${captureDir}/app-overrides.json`, "utf8")); }
  catch { return {}; }
};
const refuseEphemeralGoal = (message) => {
  if (!ephemeralThreads.has(message.params.threadId)) return false;
  send({ id: message.id, error: {
    code: -32600,
    message: `ephemeral thread does not support goals: ${message.params.threadId}`,
  } });
  return true;
};
// Like real Codex, a paginated thread lists no history until it was resumed.
const resumedThreads = new Set();
const archivedThreads = new Set();
const timelineFile = `${captureDir}/app-timeline.jsonl`;
const timeline = (dir, method, threadId, turnId) => {
  if (typeof method !== "string") return;
  fs.appendFileSync(timelineFile, `${JSON.stringify({
    dir,
    method,
    threadId: threadId ?? null,
    turnId: turnId ?? null,
  })}\n`);
};
const now = () => Math.floor(Date.now() / 1000);
const thread = (id = "thread-1", turns = []) => ({
  id,
  cliVersion: "0.177.1",
  historyMode: id === "thread-legacy" ? "legacy" : "paginated",
  createdAt: now(),
  updatedAt: now(),
  cwd: workspace,
  ephemeral: false,
  modelProvider: "openai",
  reasoningEffort: "medium",
  preview: "stub preview",
  projectId: null,
  sessionId: `session-${id}`,
  source: "vscode",
  status: { type: active?.threadId === id ? "active" : "idle", ...(active?.threadId === id ? { activeFlags: [] } : {}) },
  turns,
});
const filterThreadSources = (threads, sourceKinds) =>
  Array.isArray(sourceKinds)
    ? threads.filter((candidate) => sourceKinds.includes(candidate.source))
    : threads;
const turn = (id, status = "inProgress", items = []) => ({
  id,
  status,
  items,
});
const send = (value, callback) => {
  if (value.method && value.id === undefined) {
    timeline(
      "out",
      value.method,
      value.params?.threadId ?? value.params?.thread?.id,
      value.params?.turn?.id ?? value.params?.turnId,
    );
  }
  const line = `${JSON.stringify(value)}\n`;
  if (mode === "split" && value.method === "turn/completed") {
    const midpoint = Math.floor(line.length / 2);
    process.stdout.write(line.slice(0, midpoint));
    setTimeout(() => process.stdout.write(line.slice(midpoint), callback), 15);
    return;
  }
  process.stdout.write(line, callback);
};
const respond = (id, result) => send({ id, result });
const notify = (method, params) => send({ method, params });
const completeInitialize = (id) => respond(id, {
  userAgent: "codex-app-stub/0.177.1",
  codexHome: process.env.CODEX_HOME,
  platformFamily: "unix",
  platformOs: process.platform,
});

function completeActive(text = "APP_SERVER_OK", status = "completed") {
  if (!active) return;
  const current = active;
  active = null;
  fs.appendFileSync(
    `${captureDir}/app-completions.jsonl`,
    `${JSON.stringify({ threadId: current.threadId, turnId: current.turnId })}\n`,
  );
  const item = { type: "agentMessage", id: current.itemId, text };
  if (mode.startsWith("model-rerouted")) {
    notify("model/rerouted", {
      threadId: current.threadId,
      // A reroute of a turn the bridge never started, e.g. a goal continuation.
      turnId: mode === "model-rerouted-foreign" ? "turn-goal-1" : current.turnId,
      fromModel: "gpt-6.3-astra",
      toModel: "gpt-5.6-terra",
      reason: "highRiskCyberActivity",
    });
  }
  notify("item/started", {
    threadId: current.threadId,
    turnId: current.turnId,
    item: { ...item, text: "" },
  });
  notify("item/agentMessage/delta", {
    threadId: current.threadId,
    turnId: current.turnId,
    itemId: current.itemId,
    delta: mode === "delta-diff" ? "COMMENTARY_ONLY" : text,
  });
  notify("item/completed", {
    threadId: current.threadId,
    turnId: current.turnId,
    item,
  });
  notify("turn/completed", {
    threadId: current.threadId,
    turn: turn(current.turnId, status, [item]),
  });
  if (mode === "goal-continuation" && goals.get(current.threadId)?.status === "active") {
    // Codex keeps working on an active goal after the caller's turn: one
    // continuation turn the bridge never asked for. The goal completes while
    // that turn is still running, and the turn finishes afterwards.
    setTimeout(() => {
      notify("turn/started", { threadId: current.threadId, turn: turn("turn-goal-1") });
    }, 30);
    setTimeout(() => {
      const goal = { ...goals.get(current.threadId), status: "complete", updatedAt: now() };
      goals.set(current.threadId, goal);
      notify("thread/goal/updated", { threadId: current.threadId, turnId: "turn-goal-1", goal });
    }, 150);
    setTimeout(() => {
      notify("turn/completed", {
        threadId: current.threadId,
        turn: turn("turn-goal-1", "completed", [
          { type: "agentMessage", id: "agent-goal-1", text: "GOAL_CONTINUATION" },
        ]),
      });
    }, 450);
  }
}

function startTurn(message, review = false, responseExtra = {}) {
  // A detached review runs on its own thread, like real Codex.
  const threadId = responseExtra.reviewThreadId ?? message.params.threadId;
  const turnId = `turn-${++turnCounter}`;
  const itemId = `agent-${turnCounter}`;
  active = { threadId, turnId, itemId, requestId: message.id };
  if (mode === "turn-start-withheld") return;

  const announce = () => {
    // An over-cap answer to a dispatched mutation cannot be attributed safely.
    if (mode === "oversized-start") {
      respond(message.id, { turn: turn(turnId), padding: "x".repeat(11 * 1024 * 1024) });
      return;
    }
    respond(message.id, { turn: turn(turnId), ...responseExtra });
    // Like real Codex, a held turn activates shortly after turn/start is
    // answered and refuses turn/interrupt until then.
    if (turnId === heldTurnId) {
      setTimeout(() => {
        heldTurnActive = true;
        notify("turn/started", { threadId, turn: turn(turnId) });
      }, 60);
    } else notify("turn/started", { threadId, turn: turn(turnId) });

    if ((mode === "die" || mode === "die-first") &&
        (mode === "die" || spawnOrdinal === 1)) {
      setTimeout(() => process.exit(23), 20);
      return;
    }
    if (mode === "malformed") {
      process.stdout.write('{"method":"turn/completed","params":BROKEN}\n');
      return;
    }
    const huge = () => "x".repeat(11 * 1024 * 1024);
    if (mode === "oversized" || mode === "oversized-complete") {
      process.stdout.write(`${JSON.stringify({ method: "item/agentMessage/delta", params: {
        threadId, turnId, itemId, delta: huge(),
      } })}\n`);
      if (mode === "oversized") return;
    }
    if (mode === "oversized-answer" || mode === "oversized-answer-recovered") {
      // Real Codex serializes the item before its routing ids, and its
      // turn/completed carries no items.
      process.stdout.write(`${JSON.stringify({ method: "item/completed", params: {
        item: { type: "agentMessage", id: itemId, phase: "final_answer", text: huge() },
        threadId,
        turnId,
      } })}\n`);
      if (mode === "oversized-answer-recovered") {
        notify("item/completed", { threadId, turnId, item: {
          type: "agentMessage", id: `${itemId}-late`, phase: "final_answer", text: "LATE_OK",
        } });
      }
      active = null;
      notify("turn/completed", { threadId, turn: turn(turnId, "completed") });
      return;
    }
    if (mode === "oversized-request") {
      process.stdout.write(`${JSON.stringify({
        id: "approval-huge",
        method: "item/commandExecution/requestApproval",
        params: { threadId, turnId, itemId: "command-huge", command: huge(), cwd: workspace },
      })}\n`);
      return;
    }
    if (mode === "oversized-unrouted") {
      process.stdout.write(`${JSON.stringify({ method: "thread/stub/huge", params: { threadId, blob: huge() } })}\n`);
      return;
    }
    if (mode === "auth") {
      active = null;
      notify("error", {
        threadId,
        turnId,
        willRetry: false,
        error: { message: "token expired SECRET", codexErrorInfo: "unauthorized" },
      });
      notify("turn/completed", {
        threadId,
        turn: {
          ...turn(turnId, "failed"),
          error: { message: "token expired SECRET", codexErrorInfo: "unauthorized" },
        },
      });
      return;
    }
    if (review && mode === "review-exited") {
      active = null;
      const item = {
        type: "exitedReviewMode",
        id: itemId,
        review: "REVIEW_FROM_EXITED_MODE",
      };
      notify("item/completed", { threadId, turnId, item });
      notify("turn/completed", {
        threadId,
        turn: turn(turnId, "completed", [item]),
      });
      return;
    }
    if (mode === "noise") process.stdout.write("codex diagnostic on stdout\n");
    if (mode === "progress-items") {
      const item = (method, value) => notify(method, { threadId, turnId, item: value });
      item("item/completed", {
        type: "reasoning",
        id: "reasoning-1",
        summary: ["**Inspecting the claim race**\n\nSUMMARY_BODY"],
        content: ["RAW_REASONING_SECRET"],
      });
      const command = (id, commandActions) => {
        const value = {
          type: "commandExecution",
          id,
          command: "/bin/zsh -lc 'COMMAND_STRING_SECRET'",
          cwd: workspace,
          status: "inProgress",
          commandActions,
        };
        item("item/started", value);
        item("item/completed", { ...value, status: "completed", exitCode: 0 });
      };
      command("command-read", [{
        type: "read", command: "cat app/models/a.rb", name: "a.rb", path: "app/models/a.rb",
      }]);
      command("command-curl", [{
        type: "unknown",
        command: "TOKEN=ENV_SECRET PASSWORD='first hunter2 last' " +
          "curl -H 'Authorization: Bearer BEARER_SECRET' https://x",
      }]);
      command("command-git", [{ type: "unknown", command: "git grep hunter2 && git diff ARG_SECRET" }]);
      command("command-echo", [{ type: "unknown", command: "echo hunter2" }]);
      command("command-rspec", [{ type: "unknown", command: "bundle exec rspec spec/a_spec.rb" }]);
      const change = {
        type: "fileChange",
        id: "change-1",
        changes: [{ path: `${workspace}/app/b.rb`, kind: { type: "update" }, diff: "DIFF_SECRET" }],
        status: "inProgress",
      };
      item("item/started", change);
      item("item/completed", { ...change, status: "completed" });
      item("item/started", { type: "agentMessage", id: "commentary-1", text: "", phase: "commentary" });
      for (const delta of ["Checking the ", "cursor claim path"]) {
        notify("item/agentMessage/delta", { threadId, turnId, itemId: "commentary-1", delta });
      }
      item("item/completed", {
        type: "agentMessage", id: "commentary-1", text: "Checking the cursor claim path", phase: "commentary",
      });
    }
    if (mode === "peek-reply" && turnCounter > 1) return;
    // A held start's turn runs until the bridge interrupts it; later turns finish.
    if (turnId === heldTurnId) return;
    if ([
      "park",
      "steer-held",
      "cancel-no-native",
      "approval",
      "question",
      "question-no-elicit",
      "interaction-timeout",
      "secret-question",
      "permission",
      "detached-review",
    ].includes(mode)) {
      if (mode === "approval") {
        send({
          id: `approval-${turnCounter}`,
          method: "item/commandExecution/requestApproval",
          params: {
            threadId,
            turnId,
            itemId: `command-${turnCounter}`,
            startedAtMs: Date.now(),
            command: "printf safe",
            cwd: workspace,
            reason: "stub approval",
          },
        });
      } else if (mode === "permission") {
        send({
          id: `permission-${turnCounter}`,
          method: "item/permissions/requestApproval",
          params: {
            threadId,
            turnId,
            itemId: `permission-item-${turnCounter}`,
            permissions: [{ type: "network", host: "example.test" }],
          },
        });
      } else if ([
        "question",
        "question-no-elicit",
        "interaction-timeout",
        "secret-question",
      ].includes(mode)) {
        send({
          id: `question-${turnCounter}`,
          method: "item/tool/requestUserInput",
          params: {
            threadId,
            turnId,
            itemId: `question-item-${turnCounter}`,
            isBlocking: true,
            questions: [{
              id: "choice",
              header: "Choice",
              question: mode === "secret-question" ? "SENSITIVE_SECRET_PROMPT" : "Pick one",
              isOther: false,
              isSecret: mode === "secret-question",
              options: [
                { label: "Ship", description: "Continue" },
                { label: "Stop", description: "Cancel" },
              ],
            }],
          },
        });
      }
      return;
    }
    setTimeout(
      () => completeActive(review ? "REVIEW_OK" : "APP_SERVER_OK"),
      // A reroute must not share a stdout chunk with the turn/start answer.
      mode === "delayed" ? 400 : mode.startsWith("model-rerouted") ? 250 : 25,
    );
  };

  if (mode === "early-complete") {
    active = null;
    const item = { type: "agentMessage", id: itemId, text: "EARLY_OK" };
    notify("turn/completed", {
      threadId,
      turn: turn(turnId, "completed", [item]),
    });
    setTimeout(() => {
      respond(message.id, { turn: turn(turnId), ...responseExtra });
      notify("turn/started", { threadId, turn: turn(turnId) });
    }, 10);
    return;
  }
  if (mode === "early-stale") {
    const stale = { type: "agentMessage", id: itemId, text: "STALE_EARLY_RESULT" };
    notify("turn/completed", {
      threadId,
      turn: turn(turnId, "completed", [stale]),
    });
    setTimeout(announce, 100);
    return;
  }
  if (mode === "early-overflow") {
    for (let index = 0; index <= 32; index += 1) {
      notify("turn/completed", {
        threadId,
        turn: turn(`bogus-turn-${index}`, "completed"),
      });
    }
    return;
  }
  if (mode === "early-die-first" && spawnOrdinal === 1) {
    const stale = { type: "agentMessage", id: itemId, text: "STALE_DEAD_RESULT" };
    notify("turn/completed", {
      threadId,
      turn: turn(turnId, "completed", [stale]),
    });
    setTimeout(() => process.exit(23), 10);
    return;
  }

  if (mode === "deferred-question-die") {
    // Ask before the turn/start response resolves. The bridge has no turn for
    // this turnId yet, so it must defer the request and drain it inside
    // registerTurn -- the window where the turn has no awaiter. Then exit, so
    // the turn is rejected while that is still true.
    send({
      id: `question-${turnCounter}`,
      method: "item/tool/requestUserInput",
      params: {
        threadId,
        turnId,
        itemId: `question-item-${turnCounter}`,
        isBlocking: true,
        questions: [{
          id: "choice",
          header: "Choice",
          question: "Pick one",
          isOther: false,
          isSecret: false,
          options: [
            { label: "Ship", description: "Continue" },
            { label: "Stop", description: "Cancel" },
          ],
        }],
      },
    });
    setTimeout(() => {
      respond(message.id, { turn: turn(turnId), ...responseExtra });
      notify("turn/started", { threadId, turn: turn(turnId) });
      setTimeout(() => process.exit(23), 80);
    }, 20);
    return;
  }
  if (mode === "turn-start-delayed") setTimeout(announce, 300);
  else announce();
}

// Holds an answer until the driver writes `${captureDir}/${name}`, so a test
// can cancel the request first and then choose what Codex says.
function whenReleased(name, callback) {
  const poll = setInterval(() => {
    if (!fs.existsSync(`${captureDir}/${name}`)) return;
    clearInterval(poll);
    callback(fs.readFileSync(`${captureDir}/${name}`, "utf8").trim());
  }, 5);
}

// The first turn/start or review/start answers on release: "answer" starts the
// turn, "error" refuses it, "complete-first" reports it finished in the same
// stdout chunk as the answer.
function holdStart(message, review, responseExtra = {}) {
  whenReleased("release-start", (release) => {
    if (release === "error") {
      send({ id: message.id, error: { code: -32000, message: "turn start refused" } });
    } else if (release === "complete-first") {
      const threadId = responseExtra.reviewThreadId ?? message.params.threadId;
      const turnId = `turn-${++turnCounter}`;
      const item = { type: "agentMessage", id: `agent-${turnCounter}`, text: "HELD_DONE" };
      process.stdout.write(
        `${JSON.stringify({ method: "turn/completed", params: {
          threadId, turn: turn(turnId, "completed", [item]),
        } })}\n${JSON.stringify({ id: message.id, result: {
          turn: turn(turnId), ...responseExtra,
        } })}\n`,
      );
    } else {
      heldTurnId = `turn-${turnCounter + 1}`;
      startTurn(message, review, responseExtra);
    }
  });
}

function onMessage(message) {
  fs.appendFileSync(captureFile, `${JSON.stringify(message)}\n`);
  timeline("in", message.method, message.params?.threadId);

  if (message.id === "approval-1" || message.id === "question-1" ||
      String(message.id).startsWith("approval-") ||
      String(message.id).startsWith("question-")) {
    if (message.result?.decision === "accept" ||
        message.result?.decision === "acceptForSession" ||
        message.result?.answers) {
      setTimeout(() => completeActive("INTERACTION_OK"), 10);
    }
    return;
  }
  if (String(message.id).startsWith("permission-")) return;

  switch (message.method) {
    case "initialize":
      if (mode === "init-timeout-first" && spawnOrdinal === 1) break;
      if (mode === "init-reject-first" && spawnOrdinal === 1) {
        send({ id: message.id, error: { code: -32001, message: "init rejected" } });
        break;
      }
      if (mode === "slow-initialize") setTimeout(() => completeInitialize(message.id), 10_500);
      else if (mode === "delayed-initialize") setTimeout(() => completeInitialize(message.id), 25);
      else completeInitialize(message.id);
      break;
    case "initialized":
      break;
    case "model/list": {
      const eligible = { cyber: ["standard", "daybreakBlue"], daybreakAvailability: "available" };
      if (mode === "daybreak-http") delete eligible.daybreakAvailability;
      const standard = { cyber: ["standard"], daybreakAvailability: "unavailableForModel" };
      const model = (id, availableAccessPrograms) => ({ id, model: id, availableAccessPrograms });
      const firstPage = mode === "daybreak" && !message.params.cursor;
      respond(message.id, {
        data: firstPage ? [model("gpt-6.3-astra", standard)] : [
          model("gpt-6-sol", mode === "daybreak-unavailable" ? standard : eligible),
          model("gpt-6-luna", { ...eligible, daybreakAvailability: "default" }),
        ],
        nextCursor: firstPage ? "blue-page" : null,
      });
      break;
    }
    case "thread/start": {
      if (overrides().threadError) {
        send({ id: message.id, error: { code: -32600, message: overrides().threadError } });
        break;
      }
      const id = ["die-first", "early-die-first"].includes(mode)
        ? `thread-${spawnOrdinal}`
        : overrides().threadId ?? `thread-${++threadCounter}`;
      const value = { ...thread(id), ...overrides().thread };
      loadedConfigs.set(id, message.params.config);
      if (message.params.ephemeral && !overrides().thread) {
        value.ephemeral = mode !== "daybreak-persistent";
        ephemeralThreads.add(id);
      } else {
        fs.mkdirSync(`${process.env.CODEX_HOME}/sessions/stub`, { recursive: true });
        fs.writeFileSync(
          `${process.env.CODEX_HOME}/sessions/stub/${id}.jsonl`,
          `${JSON.stringify({ threadId: id, cwd: workspace })}\n`,
        );
      }
      const finishStart = () => {
        respond(message.id, {
          thread: value,
          model: mode === "model-mismatch" || mode === "daybreak-mismatch"
            ? "gpt-5.6-terra"
            : message.params.model || "gpt-6.3-astra",
          modelProvider: mode === "daybreak-provider" ? "custom" : "openai",
          // Real Codex answers with the session's resolved effort.
          ...(mode === "effort-unreported" ? {} : {
            reasoningEffort: mode === "effort-mismatch"
              ? "medium"
              : message.params.config?.model_reasoning_effort ?? null,
          }),
          cwd: message.params.cwd,
          approvalPolicy: mode === "daybreak-approval" ? "on-request" : message.params.approvalPolicy || "never",
          approvalsReviewer: "user",
          sandbox: { type: mode === "daybreak-writable" ? "workspaceWrite" : {
            "workspace-write": "workspaceWrite",
            "danger-full-access": "dangerFullAccess",
          }[message.params.sandbox] ?? "readOnly" },
          ...overrides().start,
        });
        notify("thread/started", { thread: value });
      };
      if (mode === "thread-start-withheld") break;
      if (mode === "thread-start-delayed") setTimeout(finishStart, 300);
      else finishStart();
      break;
    }
    case "thread/resume":
      if (overrides().threadError) {
        send({ id: message.id, error: { code: -32600, message: overrides().threadError } });
        break;
      }
      if (archivedThreads.has(message.params.threadId)) {
        send({ id: message.id, error: {
          code: -32600,
          message: `session ${message.params.threadId} is archived. Run \`codex unarchive ${message.params.threadId}\` to unarchive it first.`,
        } });
        break;
      }
      if (mode === "resume-withheld") break;
      if (mode === "goal-set-closed-canceled" &&
          unsubscribedThreads.has(message.params.threadId)) {
        notify("thread/closed", { threadId: message.params.threadId });
        break;
      }
      if (mode === "goal-set-resume-late" &&
          unsubscribedThreads.delete(message.params.threadId)) {
        // The unload finishes (thread/closed), then the resume still loads and
        // subscribes the thread, answering only after the caller gave up and
        // the bridge released the thread again (see thread/unsubscribe).
        notify("thread/closed", { threadId: message.params.threadId });
        lateResume = { id: message.id, threadId: message.params.threadId };
        break;
      }
      if (["resume-closing-once", "goal-set-closing"].includes(mode) &&
          unsubscribedThreads.delete(message.params.threadId)) {
        send({ id: message.id, error: {
          code: -32600,
          message: `thread ${message.params.threadId} is closing; retry thread/resume after the thread is closed`,
        } });
        notify("thread/closed", { threadId: message.params.threadId });
        break;
      }
      if (process.env.MCP_STUB_REQUIRE_SESSION === "1" &&
          !fs.existsSync(`${process.env.CODEX_HOME}/sessions/stub/${message.params.threadId}.jsonl`)) {
        send({ id: message.id, error: { code: -32000, message: "durable session missing" } });
        break;
      }
      resumedThreads.add(message.params.threadId);
      if (!loadedConfigs.has(message.params.threadId)) {
        loadedConfigs.set(message.params.threadId, message.params.config);
      }
      respond(message.id, {
        thread: mode === "resume-oversized" ||
          (mode === "resume-history-oversized" && !message.params.excludeTurns)
          ? { ...thread(message.params.threadId), turns: [{ id: "turn-old", items: [{
            type: "agentMessage", id: "item-old", text: "x".repeat(11 * 1024 * 1024),
          }] }] }
          : { ...thread(message.params.threadId), ...overrides().resumed },
        // Neither value is a wrapper default, so a reply proves the read-back.
        model: "gpt-5.6-terra",
        modelProvider: "openai",
        reasoningEffort: "max",
        cwd: workspace,
        approvalPolicy: "never",
        approvalsReviewer: "user",
        sandbox: { type: "readOnly" },
      });
      break;
    case "turn/start":
      if (overrides().turnError) {
        send({ id: message.id, error: { code: -32600, message: "turn refused" } });
        break;
      }
      if (mode === "daybreak-denied") {
        send({ id: message.id, error: { code: -32600, message: "Daybreak access denied" } });
        break;
      }
      if (mode === "turn-start-error" && !turnStartFailed) {
        turnStartFailed = true;
        send({ id: message.id, error: { code: -32000, message: "turn start exploded" } });
        break;
      }
      if (mode === "start-held" && !startHeld) {
        startHeld = true;
        holdStart(message, false);
        break;
      }
      startTurn(message);
      break;
    case "turn/steer":
      if (mode === "steer-held") {
        whenReleased("release-steer", () =>
          respond(message.id, { turnId: message.params.expectedTurnId }));
        break;
      }
      respond(message.id, { turnId: message.params.expectedTurnId });
      if (mode === "park") setTimeout(() => completeActive("STEER_OK"), 15);
      break;
    case "turn/interrupt": {
      const interrupted = active;
      if (mode === "cancel-no-native") break;
      if (interrupted?.turnId === heldTurnId && !heldTurnActive) {
        send({ id: message.id, error: { code: -32600, message: "no active turn to interrupt" } });
        break;
      }
      respond(message.id, {});
      if (interrupted) {
        active = null;
        notify("turn/completed", {
          threadId: interrupted.threadId,
          turn: turn(interrupted.turnId, "interrupted"),
        });
      }
      break;
    }
    case "config/read":
      if (overrides().configError) {
        send({ id: message.id, error: { code: -32603, message: 'line 3: token = "PRIVATE-WORDS"' } });
        break;
      }
      respond(message.id, overrides().config ?? { config: {}, origins: {}, layers: [] });
      break;
    case "hooks/list": {
      if (overrides().hooksError) {
        send({ id: message.id, error: { code: -32600, message: "thread not found" } });
        break;
      }
      // Like Codex, judge the declared hooks by the config the thread was loaded with.
      const { features, hooks } = loadedConfigs.get(message.params.threadId) ?? {};
      const decisions = new Map();
      for (const [key, value] of Object.entries(hooks?.state ?? {})) {
        decisions.set(key.trim(), { ...decisions.get(key.trim()), ...value });
      }
      const declared = features?.hooks ? overrides().hooks ?? {} : {};
      if (declared.oversized) declared.answer = { data: "x".repeat(10 * 1024 * 1024) };
      respond(message.id, declared.answer ?? { data: [{
        cwd: workspace,
        hooks: (declared.list ?? []).map((hook) => {
          const decision = decisions.get(hook.key);
          return {
            enabled: decision?.enabled !== false,
            trustStatus: !decision?.trusted_hash ? "untrusted" :
              decision.trusted_hash === hook.currentHash ? "trusted" : "modified",
            ...hook,
          };
        }),
        warnings: declared.warnings ?? [],
        errors: [],
      }] });
      break;
    }
    case "thread/goal/set": {
      if (refuseEphemeralGoal(message)) break;
      if (message.params.status && message.params.status === overrides().goalExit) process.exit(1);
      const previous = goals.get(message.params.threadId);
      const goal = {
        threadId: message.params.threadId,
        objective: message.params.objective ?? previous?.objective ?? "existing objective",
        status: message.params.status ?? previous?.status ?? "active",
        tokenBudget: message.params.tokenBudget ?? previous?.tokenBudget ?? null,
        tokensUsed: 12,
        timeUsedSeconds: 3,
        createdAt: previous?.createdAt ?? now(),
        updatedAt: now(),
      };
      goals.set(message.params.threadId, goal);
      respond(message.id, { goal });
      break;
    }
    case "thread/goal/get":
      if (refuseEphemeralGoal(message)) break;
      if (overrides().goalsDisabled) {
        send({ id: message.id, error: { code: -32600, message: "goals feature is disabled" } });
        break;
      }
      if (mode === "goal-get-error") {
        send({ id: message.id, error: { code: -32603, message: "goal store exploded" } });
        break;
      }
      respond(message.id, { goal: goals.get(message.params.threadId) ?? null });
      break;
    case "thread/goal/clear":
      goals.delete(message.params.threadId);
      respond(message.id, { cleared: true });
      break;
    case "thread/unsubscribe":
      unsubscribedThreads.add(message.params.threadId);
      loadedConfigs.delete(message.params.threadId);
      if (lateResume?.threadId === message.params.threadId) {
        const answer = lateResume;
        lateResume = null;
        setTimeout(() => respond(answer.id, {
          thread: thread(answer.threadId),
          model: "gpt-6.3-astra",
          modelProvider: "openai",
          cwd: workspace,
          approvalPolicy: "never",
          approvalsReviewer: "user",
          sandbox: { type: "readOnly" },
        }), 20);
      }
      if (mode === "unsubscribe-withheld") break;
      if (mode === "unsubscribe-error") {
        send({ id: message.id, error: { code: -32000, message: "unsubscribe exploded" } });
        break;
      }
      respond(message.id, {
        status: mode === "goal-set-after-notloaded" ? "notLoaded" : "unsubscribed",
      });
      break;
    case "review/start":
      if (mode === "start-held" && !startHeld) {
        startHeld = true;
        holdStart(message, true, {
          reviewThreadId: message.params.delivery === "detached"
            ? "thread-review-detached"
            : message.params.threadId,
        });
        break;
      }
      startTurn(
        message,
        true,
        {
          reviewThreadId: ["detached-review", "detached-review-release"].includes(mode)
            ? "thread-review-detached"
            : message.params.threadId,
        },
      );
      break;
    case "thread/list":
      if (mode === "retention-newer" && !deletedThreads.has("thread-expired")) {
        respond(message.id, {
          data: filterThreadSources([
            {
              ...thread("thread-expired"),
              createdAt: 1,
              updatedAt: 1,
              recencyAt: 1,
              source: "appServer",
              status: { type: "idle" },
            },
            {
              ...thread("thread-vscode-expired"),
              createdAt: 1,
              updatedAt: 1,
              recencyAt: 1,
              status: { type: "idle" },
            },
            {
              ...thread("thread-fresh"),
              recencyAt: now(),
              source: "appServer",
              status: { type: "idle" },
            },
          ], message.params.sourceKinds),
          nextCursor: null,
        });
      } else if (
        mode === "retention-newer" && message.params.archived &&
        !deletedThreads.has("thread-archived-expired")
      ) {
        respond(message.id, {
          data: filterThreadSources([{
            ...thread("thread-archived-expired"),
            archived: true,
            createdAt: 1,
            updatedAt: 1,
            recencyAt: 1,
            source: "subAgentReview",
            status: { type: "idle" },
          }], message.params.sourceKinds),
          nextCursor: null,
        });
      } else if (mode === "retention-journal") {
        respond(message.id, { data: [], nextCursor: null });
      } else {
        respond(message.id, {
          data: filterThreadSources(
            [thread("thread-listed")],
            message.params.sourceKinds,
          ),
          nextCursor: null,
        });
      }
      break;
    case "thread/read":
      if (mode === "goal-set-read-notloaded") {
        respond(message.id, {
          thread: { ...thread(message.params.threadId), status: { type: "notLoaded" } },
        });
        break;
      }
      respond(message.id, { thread: thread(message.params.threadId) });
      break;
    case "thread/turns/list":
      respond(message.id, {
        // A legacy rollout is replayed on every listing, loaded or not.
        data: resumedThreads.has(message.params.threadId) ||
          message.params.threadId === "thread-legacy" ? [turn("turn-read", "completed", [
            { type: "userMessage", id: "user-read", content: [{ type: "text", text: "ASK_OK" }] },
            { type: "reasoning", id: "reasoning-read", summary: ["SECRET_REASONING"] },
            { type: "commandExecution", id: "command-read", command: "SECRET_COMMAND" },
            { type: "agentMessage", id: "agent-read", phase: "final_answer", text: "READ_OK" },
          ])] : [],
        nextCursor: "cursor-next",
        backwardsCursor: null,
      });
      break;
    case "thread/fork":
      respond(message.id, {
        thread: { ...thread("thread-forked"), forkedFromId: message.params.threadId },
        model: "gpt-6.3-astra",
        modelProvider: "openai",
        cwd: workspace,
        approvalPolicy: "never",
        approvalsReviewer: "user",
        sandbox: { type: "readOnly" },
      });
      break;
    case "thread/archive":
      if (mode === "archive-withheld") break;
      archivedThreads.add(message.params.threadId);
      respond(message.id, {});
      break;
    case "thread/unarchive":
      archivedThreads.delete(message.params.threadId);
      respond(message.id, { thread: thread(message.params.threadId) });
      break;
    case "thread/delete":
      if (mode === "retention-journal") {
        send({
          id: message.id,
          error: {
            code: -32600,
            message: `no rollout found for thread id ${message.params.threadId}`,
          },
        });
      } else {
        deletedThreads.add(message.params.threadId);
        respond(message.id, {});
      }
      break;
    default:
      if (message.id !== undefined) send({ id: message.id, error: { code: -32601, message: `unknown ${message.method}` } });
  }
}

process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  inputBuffer += chunk;
  while (true) {
    const newline = inputBuffer.indexOf("\n");
    if (newline < 0) break;
    const line = inputBuffer.slice(0, newline);
    inputBuffer = inputBuffer.slice(newline + 1);
    if (!line.trim()) continue;
    try { onMessage(JSON.parse(line)); }
    catch (error) { process.stderr.write(`stub input parse error: ${error.message}\n`); }
  }
});
process.stdin.on("end", () => process.exit(0));
EOF
  chmod +x "$1/codex"
}

write_codex_app_server_driver() {
  cat >"$1/app-driver.mjs" <<'EOF'
import assert from "node:assert/strict";
import fs from "node:fs";
import { spawn } from "node:child_process";
import { createHash } from "node:crypto";

const [stubDir, serverDir, scenario, rawServerArgs = ""] = process.argv.slice(2);
const frames = [];
const rawLines = [];
const pending = new Map();
let parseBuffer = "";
let nextId = 1;
let driverError = null;
const projectHash = createHash("sha256").update(fs.realpathSync(serverDir)).digest("hex");
const durableRoot = `${stubDir}/state/mcp-agents/codex/projects/${projectHash}/v1`;
const retentionJournal = `${durableRoot}/retention-journal.json`;
if (scenario === "retention-journal") {
  fs.mkdirSync(durableRoot, { recursive: true });
  fs.writeFileSync(retentionJournal, `${JSON.stringify({
    version: 1,
    bridgeId: "dead-bridge",
    threadId: "thread-missing",
    archived: false,
    status: { type: "idle" },
    startedAt: "2000-01-01T00:00:00.000Z",
  })}\n`);
}
const restrictionPath = (threadId) => {
  const id = threadId.replaceAll("-", "");
  return `${durableRoot}/thread-restrictions/${createHash("sha256").update(id).digest("hex")}.json`;
};
if (scenario === "retention-newer") {
  fs.mkdirSync(`${durableRoot}/thread-restrictions`, { recursive: true });
  for (const id of ["thread-expired", "thread-kept"]) {
    fs.writeFileSync(restrictionPath(id), JSON.stringify({ version: 1, threadId: id, cwd: stubDir }));
  }
}
const stubMode = {
  "queued-interaction": "approval",
  "foreground-interaction-hidden": "question",
  "approval-no-elicit": "approval",
  "stale-race": "park",
  "cancel-during-thread-start": "thread-start-withheld",
  "resume-canceled": "resume-withheld",
  "reply-history-oversized": "resume-history-oversized",
  "reply-oversized": "resume-oversized",
  "thread-start-late-cancel": "thread-start-delayed",
  "thread-start-late-in-grace": "thread-start-delayed",
  "thread-start-late-cancel-subagents": "thread-start-delayed",
  "goal-set-resume-canceled": "resume-withheld",
  "goal-set-resume-late-cancel": "goal-set-resume-late",
  "goal-set-resume-late-timeout": "goal-set-resume-late",
  "init-timeout-empty": "delayed-initialize",
  "init-timeout-invalid": "delayed-initialize",
  "init-timeout-negative": "delayed-initialize",
  "init-timeout-overflow": "delayed-initialize",
  "init-timeout-zero": "delayed-initialize",
  "cancel-steer": "steer-held",
  "progress-detailed": "progress-items",
  "progress-minimal": "progress-items",
  "provider-auth": "auth",
  "provider-auth-openai": "auth",
}[scenario] ?? (/^cancel-(start|review)-/u.test(scenario) ? "start-held" : null) ??
  (["peek", "job-compat", "job-idle", "busy", "idle", "cancel", "steer", "hold"].includes(scenario)
  ? "park"
  : ["schema-no-app", "unavailable-call"].includes(scenario)
    ? "unavailable"
    : scenario);
const child = spawn("node", ["server.js", "--provider", "codex", ...rawServerArgs.split(" ").filter(Boolean)], {
  cwd: serverDir,
  detached: true,
  env: {
    ...process.env,
    PATH: `${stubDir}:${process.env.PATH}`,
    CODEX_HOME: `${stubDir}/real-codex-home`,
    XDG_STATE_HOME: `${stubDir}/state`,
    MCP_STUB_APP_CAPTURE_DIR: stubDir,
    MCP_STUB_APP_MODE: stubMode,
    MCP_STUB_APP_WORKSPACE: `${stubDir}/workspace`,
    MCP_STUB_REQUIRE_SESSION: scenario === "restart-reply" ? "1" : "0",
    ...(scenario.startsWith("progress-")
      ? {
          MCP_AGENTS_CODEX_PROGRESS_INTERVAL_MS: "0",
          MCP_AGENTS_CODEX_PROGRESS: scenario === "progress-minimal" ? "minimal" : "",
        }
      : {}),
    MCP_STUB_CODEX_VERSION: {
      "version-old": "codex-cli 0.177.0",
      "version-prerelease": "codex-cli 0.177.1-alpha.1",
      "version-unknown": "codex-cli unknown",
      "daybreak-old": "codex-cli 0.178.0",
      "goal-default-newer": "codex-cli 0.178.0",
      "retention-newer": "codex-cli 1.0.0",
    }[scenario] ?? (scenario.startsWith("daybreak") ? "codex-cli 0.179.0" : "codex-cli 0.177.1"),
    ...(["init-timeout-first", "init-reject-first"].includes(scenario)
      ? { MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS: "750" }
      : {}),
    ...(scenario === "init-timeout-empty"
      ? { MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS: "" }
      : {}),
    ...(scenario === "init-timeout-invalid"
      ? { MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS: "600s" }
      : {}),
    ...(scenario === "init-timeout-negative"
      ? { MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS: "-1" }
      : {}),
    ...(scenario === "init-timeout-overflow"
      ? { MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS: "2147483648" }
      : {}),
    ...(scenario === "init-timeout-zero"
      ? { MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS: "0" }
      : {}),
    ...(["turn-start-withheld", "archive-withheld"].includes(scenario)
      ? { MCP_AGENTS_CODEX_APP_MUTATION_TIMEOUT_MS: "120" }
      : {}),
    ...(scenario === "cancel-start-silent"
      ? { MCP_AGENTS_CODEX_APP_MUTATION_TIMEOUT_MS: "400" }
      : {}),
    ...(["cancel-no-native", "cancel-during-thread-start", "resume-canceled"].includes(scenario)
      ? { MCP_AGENTS_CODEX_CANCEL_GRACE_MS: "120" }
      : {}),
    ...([
      "thread-start-late-cancel",
      "thread-start-late-cancel-subagents",
      "goal-set-resume-canceled",
      "goal-set-closed-canceled",
      "goal-set-resume-late-cancel",
    ].includes(scenario)
      ? { MCP_AGENTS_CODEX_CANCEL_GRACE_MS: "120" }
      : {}),
    ...(scenario === "goal-set-resume-late-timeout"
      ? { MCP_AGENTS_TEST_CODEX_RESUME_TIMEOUT_MS: "150" }
      : {}),
    ...(scenario === "thread-start-late-in-grace"
      ? { MCP_AGENTS_CODEX_CANCEL_GRACE_MS: "1500" }
      : {}),
    ...([
      "goal-continuation",
      "goal-held-clear",
      "goal-stuck",
      "subagents-held",
      "detached-review-release",
      "goal-set-resume",
      "goal-set-closing",
      "goal-get-error",
      "thread-start-late-cancel",
      "thread-start-late-in-grace",
      "thread-start-late-cancel-subagents",
      "goal-set-resume-canceled",
      "goal-set-closed-canceled",
      "goal-set-resume-late-cancel",
      "goal-set-resume-late-timeout",
    ].includes(scenario)
      ? {
        MCP_AGENTS_TEST_CODEX_THREAD_SWEEP_MS: "50",
        MCP_AGENTS_TEST_CODEX_THREAD_IDLE_GRACE_MS: [
          "goal-stuck",
          "subagents-held",
          "goal-set-resume",
          "goal-set-closing",
          "goal-get-error",
        ].includes(scenario) ? "300" : "60000",
      }
      : {}),
    ...(scenario === "interaction-timeout"
      ? { MCP_AGENTS_CODEX_INTERACTION_TIMEOUT_MS: "1500" }
      : {}),
    ...(scenario === "early-stale"
      ? { MCP_AGENTS_TEST_CODEX_EARLY_COMPLETION_TTL_MS: "40" }
      : {}),
    ...(["retention-newer", "retention-journal"].includes(scenario)
      ? { MCP_AGENTS_CODEX_RETENTION_STARTUP_MS: "50" }
      : {}),
    ...(scenario === "stale-race"
      ? { MCP_AGENTS_TEST_CODEX_STALE_LEASE_DELAY_MS: "100" }
      : {}),
    ...(scenario === "job-compat"
      ? {
          MCP_AGENTS_TEST_CODEX_MAX_ACTIVE_JOBS: "1",
          MCP_AGENTS_TEST_CODEX_MAX_RETAINED_JOBS: "2",
        }
      : {}),
  },
  stdio: ["pipe", "pipe", "pipe"],
});
fs.appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${child.pid}\n`);
let stderr = "";
child.stderr.setEncoding("utf8");
child.stderr.on("data", (chunk) => { stderr += chunk; });

const write = (value) => child.stdin.write(`${JSON.stringify(value)}\n`);
const requestTimeoutMs = scenario === "slow-initialize" ? 13_000 : 3_500;
const request = (method, params = {}) => new Promise((resolve, reject) => {
  const id = nextId++;
  const timer = setTimeout(() => {
    pending.delete(id);
    reject(new Error(`timeout waiting for ${method} (${id})`));
  }, requestTimeoutMs);
  pending.set(id, { resolve, reject, timer, method });
  write({ jsonrpc: "2.0", id, method, params });
});
const notify = (method, params = {}) => write({ jsonrpc: "2.0", method, params });
const discardPending = (id) => {
  const owner = pending.get(id);
  if (!owner) return false;
  clearTimeout(owner.timer);
  pending.delete(id);
  return true;
};

let interactionsDuringRound;
function onFrame(frame) {
  frames.push(frame);
  if (frame.method === "elicitation/create" && frame.id !== undefined) {
    if (scenario === "interaction-timeout") return;
    if (scenario === "foreground-interaction-hidden") {
      // The foreground interaction is pending for as long as this request is
      // unanswered, so ask the background queue about it from inside the round.
      interactionsDuringRound = call("codex-interactions", {});
      void interactionsDuringRound.finally(() => write({
        jsonrpc: "2.0",
        id: frame.id,
        result: { action: "accept", content: { choice: "Ship" } },
      }));
      return;
    }
    if (scenario === "deferred-question-die") {
      // Answer late, so the app-server child is already gone by the time the
      // round resumes and the turn is rejected with nothing awaiting it.
      setTimeout(() => write({
        jsonrpc: "2.0",
        id: frame.id,
        result: { action: "accept", content: { choice: "Ship" } },
      }), 300);
      return;
    }
    const schema = frame.params?.requestedSchema || frame.params?.schema || {};
    const isQuestion = JSON.stringify(schema).includes("choice");
    write({
      jsonrpc: "2.0",
      id: frame.id,
      result: isQuestion
        ? { action: "accept", content: { choice: "Ship" } }
        : { action: "accept", content: { decision: "accept" } },
    });
    return;
  }
  if (frame.id === undefined || !pending.has(frame.id)) return;
  const owner = pending.get(frame.id);
  clearTimeout(owner.timer);
  pending.delete(frame.id);
  owner.resolve(frame);
}

child.stdout.setEncoding("utf8");
child.stdout.on("data", (chunk) => {
  parseBuffer += chunk;
  while (true) {
    const newline = parseBuffer.indexOf("\n");
    if (newline < 0) break;
    const line = parseBuffer.slice(0, newline);
    parseBuffer = parseBuffer.slice(newline + 1);
    if (!line.trim()) continue;
    rawLines.push(line);
    try { onFrame(JSON.parse(line)); }
    catch (error) { driverError ||= `outer parse: ${error.message}`; }
  }
});

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const waitFor = async (predicate, timeoutMs = 1500) => {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return true;
    await sleep(10);
  }
  return false;
};
const readSidecars = () => {
  const found = [];
  const visit = (dir) => {
    if (!fs.existsSync(dir)) return;
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const path = `${dir}/${entry.name}`;
      if (entry.isDirectory()) visit(path);
      else if (entry.name === "active-turns.json") {
        try { found.push(JSON.parse(fs.readFileSync(path, "utf8"))); } catch {}
      }
    }
  };
  visit(`${durableRoot}/bridges`);
  return found;
};
const mcpInitialize = async (elicitation = false) => {
  await request("initialize", {
    protocolVersion: "2025-06-18",
    capabilities: elicitation ? { elicitation: {} } : {},
    clientInfo: { name: "app-driver", version: "0" },
  });
  notify("notifications/initialized");
};
const call = (name, argumentsValue) => request("tools/call", { name, arguments: argumentsValue });
const initialArgs = (prompt = "hello") => ({
  prompt,
  cwd: `${stubDir}/workspace`,
  sandbox: "read-only",
  model: "gpt-6.3-astra",
  model_reasoning_effort: "high",
});
// Shared by the scenarios that check a session's settings.
const settingsTools = () => {
  const cwd = `${stubDir}/workspace`;
  const override = (value = {}) =>
    fs.writeFileSync(`${stubDir}/app-overrides.json`, JSON.stringify(value));
  const sent = () => readJsonl(`${stubDir}/app-stdin.jsonl`).filter((message) => message.method);
  // Each call reports its structured result and only the requests it caused.
  const run = async (name, args) => {
    const before = sent().length;
    const { result, error } = await call(name, args);
    const caused = sent().slice(before);
    const requests = Object.fromEntries([
      "config/read", "thread/start", "thread/resume", "thread/fork", "turn/start", "review/start", "hooks/list",
    ].map((method) =>
      [method, caused.filter((message) => message.method === method).map((message) => message.params)]));
    return {
      data: result?.structuredContent, isError: result?.isError === true, error, requests,
      order: caused.map((message) => [message.method, message.params?.status].filter(Boolean).join(" ")),
    };
  };
  const codex = (args = {}) => run("codex", { ...initialArgs(), ...args });
  const session = (id, overridden = {}) => ({
    provider: "codex", id, cwd, sandbox: "read-only", approvalPolicy: "never", ephemeral: false,
    projectHooks: null, ...overridden,
  });
  return { cwd, override, run, codex, session };
};
const daybreakArgs = { prompt: "hello", cwd: `${stubDir}/workspace`, model_reasoning_effort: "high" };
const unsubscribesNow = (threadId) => {
  const file = `${stubDir}/app-stdin.jsonl`;
  if (!fs.existsSync(file)) return 0;
  return fs.readFileSync(file, "utf8").split("\n").filter(Boolean).filter((line) => {
    try {
      const entry = JSON.parse(line);
      return entry.method === "thread/unsubscribe" &&
        (!threadId || entry.params?.threadId === threadId);
    } catch { return false; }
  }).length;
};
const data = {};

try {
  if (scenario === "schema" || scenario === "schema-no-app") {
    await mcpInitialize();
    data.tools = await request("tools/list");
    data.resources = await request("resources/list");
    data.templates = await request("resources/templates/list");
    data.prompts = await request("prompts/list");
  } else if (scenario === "daybreak-contract") {
    await mcpInitialize();
    data.tools = await request("tools/list");
    data.ordinary = await call("codex", initialArgs());
    data.reply = await call("codex-reply", { threadId: "thread-1", prompt: "continue" });
    data.invalid = [];
    for (const extra of [
      { sandbox: "workspace-write" }, { model: "gpt-6.3-astra" }, { goal: "continue" },
      { allow_subagents: true }, { cyberAccessProgram: "standard" }, { prompt: " " }, { cwd: "relative" },
    ]) {
      data.invalid.push(await call("codex-daybreak", { ...daybreakArgs, ...extra }));
    }
    data.invalid.push(await call("codex-daybreak-start", { ...daybreakArgs, sandbox: "read-only" }));
  } else if (scenario.startsWith("daybreak") && scenario !== "daybreak-job") {
    if (scenario === "daybreak-custom") {
      fs.writeFileSync(`${stubDir}/real-codex-home/config.toml`,
        'model_provider = "p"\n[model_providers.p]\nbase_url = "https://example.test/v1"\n');
    }
    await mcpInitialize();
    data.call = await call("codex-daybreak", daybreakArgs);
  } else if (scenario.startsWith("version-")) {
    await mcpInitialize();
    data.tools = await request("tools/list");
    data.call = await call("codex", initialArgs());
  } else if (["reply", "restart-reply", "reply-history-oversized",
    "reply-oversized"].includes(scenario)) {
    await mcpInitialize();
    data.reply = await call("codex-reply", {
      threadId: scenario === "restart-reply" ? "thread-1" : "thread-resume",
      prompt: "continue",
    });
  } else if (scenario === "init-timeout-first" || scenario === "init-reject-first") {
    await mcpInitialize();
    data.first = await call("codex", initialArgs("first generation"));
    data.second = await call("codex", initialArgs("fresh generation"));
  } else if (scenario === "project-trust") {
    const { createRequire } = await import("node:module");
    const { parse } = createRequire(`${serverDir}/package.json`)("smol-toml");
    const { default: assert } = await import("node:assert/strict");
    const source = `${stubDir}/real-codex-home/config.toml`;
    const spawns = () => fs.existsSync(`${stubDir}/app-spawns.jsonl`)
      ? fs.readFileSync(`${stubDir}/app-spawns.jsonl`, "utf8").trim().split("\n").map(JSON.parse)
      : [];
    const workspace = `${stubDir}/workspace`;
    const sibling = `${stubDir}/sibling`;
    fs.mkdirSync(sibling);
    const expected = {
      [workspace]: { trust_level: "trusted" },
      [sibling]: { trust_level: "untrusted" },
      '/literal .#[] path': { trust_level: "trusted" },
      '/escaped "quote" \\ path': { trust_level: "untrusted" },
    };
    const original = [
      'large_integer = 9223372036854775807',
      'instructions = """',
      '[projects."/fake-string"]',
      'trust_level = "trusted"',
      '"""',
      '# projects."/fake-comment".trust_level = "trusted"',
      '[mcp_servers.private]',
      'command = "DO_NOT_INHERIT"',
      '[agents.private]',
      'config_file = "DO_NOT_INHERIT"',
      `[projects.${JSON.stringify(workspace)}]`,
      'trust_level = "trusted"',
      'unrelated = "DO_NOT_INHERIT"',
      `[projects.${JSON.stringify(sibling)}]`,
      "trust_level = 'untrusted'",
      '[projects]',
      "'/literal .#[] path' = { trust_level = 'trusted', unrelated = 'DO_NOT_INHERIT' }",
      `${JSON.stringify('/escaped "quote" \\ path')}.trust_level = "untrusted"`,
      '"/undecided" = { unrelated = "DO_NOT_INHERIT" }',
    ].join("\n");
    const list = () => call("codex-thread-list", {});
    const checkGeneration = async (projects) => {
      const result = await list();
      assert.notEqual(result.result?.isError, true, JSON.stringify(result));
      const captured = spawns().at(-1);
      const config = JSON.parse(JSON.stringify(parse(captured.config)));
      assert.deepEqual(config.projects ?? {}, projects);
      assert.equal(config.mcp_servers, undefined);
      assert.deepEqual(config.agents, { enabled: false });
      assert.equal(captured.config.includes("DO_NOT_INHERIT"), false);
      assert.equal(captured.configMode, "600");
      assert.equal(captured.homeMode, "700");
    };
    const stopGeneration = async () => {
      process.kill(spawns().at(-1).pid, "SIGTERM");
      assert.equal(await waitFor(() => readSidecars().every((s) => s.childPid === null)), true);
    };
    fs.writeFileSync(source, original);
    await mcpInitialize();
    await checkGeneration(expected);
    for (const cwd of [workspace, sibling]) {
      const result = await call("codex", { ...initialArgs(), cwd });
      assert.notEqual(result.result?.isError, true, JSON.stringify(result));
    }
    assert.equal(spawns().length, 1);

    fs.writeFileSync(source, `[projects.${JSON.stringify(workspace)}]\ntrust_level = "untrusted"\n`);
    await checkGeneration(expected);
    assert.equal(spawns().length, 1);
    await stopGeneration();
    await checkGeneration({ [workspace]: { trust_level: "untrusted" } });
    await stopGeneration();

    const invalidConfigs = [
      'SECRET_CONFIG_CONTENT = "unterminated',
      'projects = "SECRET_CONFIG_CONTENT"',
      '[projects]\n"/bad" = "SECRET_CONFIG_CONTENT"',
      '[projects."/bad"]\ntrust_level = "SECRET_CONFIG_CONTENT"',
      '[projects."/bad"]\ntrust_level = false',
      '[projects."/bad"]\ntrust_level = "trusted"\ntrust_level = "untrusted"',
    ];
    for (const config of invalidConfigs) {
      fs.writeFileSync(source, config);
      const result = await list();
      assert.equal(result.result?.isError, true);
      assert.equal(result.result.structuredContent.code, "codex_app_server_unavailable");
      assert.equal(JSON.stringify(result).includes("SECRET_CONFIG_CONTENT"), false);
      assert.equal(spawns().length, 2);
      const discovery = await request("tools/list");
      assert.ok(discovery.result.tools.length > 0);
      await request("ping");
    }
    // A directory at the config path deterministically exercises a read error,
    // including when the suite runs with privileges that bypass file modes.
    fs.unlinkSync(source);
    fs.mkdirSync(source);
    const unreadable = await list();
    assert.equal(unreadable.result?.structuredContent?.code, "codex_app_server_unavailable");
    assert.equal(spawns().length, 2);
    fs.rmdirSync(source);
    fs.writeFileSync(source, original);
    await checkGeneration(expected);
    await stopGeneration();
    fs.writeFileSync(source, '[projects."/undecided"]\nunrelated = true\n');
    await checkGeneration({});
    await stopGeneration();
    fs.writeFileSync(source, 'model = "ignored"\n');
    await checkGeneration({});
    await stopGeneration();
    fs.unlinkSync(source);
    await checkGeneration({});
    assert.equal(stderr.includes("SECRET_CONFIG_CONTENT"), false);
    data.trustVerified = true;
  } else if (["mcp-off", "mcp-empty-cli", "mcp-allowlist", "mcp-env-trim", "mcp-cli-wins", "mcp-prototype-name"].includes(scenario)) {
    const { createRequire } = await import("node:module");
    const { parse } = createRequire(`${serverDir}/package.json`)("smol-toml");
    const { default: assert } = await import("node:assert/strict");
    const source = `${stubDir}/real-codex-home/config.toml`;
    const spawns = () => fs.existsSync(`${stubDir}/app-spawns.jsonl`)
      ? fs.readFileSync(`${stubDir}/app-spawns.jsonl`, "utf8").trim().split("\n").map(JSON.parse)
      : [];
    const approved = ["search_screens", "get_screen", "list_apps", "get_flow", "search_flows"];
    const prompted = ["upload", "delete_collection", "export"];
    const sortedApproved = [...approved].sort();
    const SENTINEL = "SECRET_CONFIG_CONTENT";
    const toolTables = (approvedTools, promptedTools = prompted) => [
      ...approvedTools.map((t) => `[mcp_servers.mobbin.tools.${t}]\napproval_mode = "approve"`),
      ...promptedTools.map((t) => `[mcp_servers.mobbin.tools.${t}]\napproval_mode = "prompt"`),
    ].join("\n");
    const mobbin = ({ url = 'url = "https://api.mobbin.com/mcp"', head = [], tools = toolTables(approved) } = {}) => [
      "[mcp_servers.mobbin]",
      url,
      ...head,
      "[mcp_servers.mobbin.oauth]",
      "callback_port = 4567",
      tools,
    ].join("\n");
    const unrelated = [
      "default_tools_approval_mode = \"prompt\"",
      `scopes = ["${SENTINEL}"]`,
      "startup_timeout_sec = 20",
    ];
    const other = '[mcp_servers.other]\nurl = "https://other.example.com/mcp"\n[mcp_servers.other.tools.x]\napproval_mode = "approve"\n';
    const list = () => call("codex-thread-list", {});
    const lastConfig = () => spawns().at(-1).config;
    const stopGeneration = async () => {
      process.kill(spawns().at(-1).pid, "SIGTERM");
      assert.equal(await waitFor(() => readSidecars().every((s) => s.childPid === null)), true);
    };
    const expectMobbin = async (tools, extra = {}, grace = 0) => {
      const result = await list();
      assert.notEqual(result.result?.isError, true, JSON.stringify(result));
      const captured = spawns().at(-1);
      const config = JSON.parse(JSON.stringify(parse(captured.config)));
      assert.deepEqual(Object.keys(config.mcp_servers), ["mobbin"]);
      assert.deepEqual(config.mcp_servers.mobbin, {
        url: "https://api.mobbin.com/mcp",
        enabled_tools: tools,
        ...extra,
        tools: Object.fromEntries(tools.map((t) => [t, { approval_mode: "approve" }])),
      });
      for (const dropped of [SENTINEL, "callback_port", "default_tools_approval_mode", "oauth", "scopes", "other.example.com"]) {
        assert.equal(captured.config.includes(dropped), false, dropped);
      }
      assert.equal(config.features.plugins, false);
      assert.equal(config.mcp_optional_startup_grace_ms, grace);
      assert.ok(captured.config.indexOf("mcp_optional_startup_grace_ms") < captured.config.indexOf("["));
      assert.equal(captured.configMode, "600");
    };
    await mcpInitialize();
    if (scenario === "mcp-off" || scenario === "mcp-empty-cli") {
      fs.writeFileSync(source, `mcp_optional_startup_grace_ms = 2500\n${mobbin({ head: unrelated })}\n${other}`);
      assert.notEqual((await list()).result?.isError, true);
      const withServers = lastConfig();
      assert.equal(withServers.includes("mcp_servers"), false);
      assert.equal(withServers.includes("mcp_optional_startup_grace_ms"), false);
      await stopGeneration();
      fs.unlinkSync(source);
      assert.notEqual((await list()).result?.isError, true);
      assert.equal(lastConfig(), withServers);
      assert.equal(spawns().length, 2);
      data.mcpVerified = true;
    } else if (scenario === "mcp-prototype-name") {
      fs.writeFileSync(source, [
        'model_provider = "example"',
        '[model_providers.example]',
        'name = "Example"',
        'base_url = "https://provider.example.com/v1"',
        'env_key = "EXAMPLE_PROVIDER_KEY"',
        mobbin().replaceAll("mcp_servers.mobbin", "mcp_servers.__proto__"),
      ].join("\n"));
      const result = await list();
      assert.notEqual(result.result?.isError, true, JSON.stringify(result));
      const config = JSON.parse(JSON.stringify(parse(lastConfig())));
      assert.deepEqual(Object.keys(config.mcp_servers), ["__proto__"]);
      assert.deepEqual(config.mcp_servers.__proto__, {
        url: "https://api.mobbin.com/mcp",
        enabled_tools: sortedApproved,
        tools: Object.fromEntries(sortedApproved.map((t) => [t, { approval_mode: "approve" }])),
      });
      assert.equal(config.model_provider, "example");
      assert.equal(config.model_providers.example.env_key, "EXAMPLE_PROVIDER_KEY");
      assert.deepEqual(config.shell_environment_policy.exclude, ["EXAMPLE_PROVIDER_KEY"]);
      data.mcpVerified = true;
    } else if (scenario !== "mcp-allowlist") {
      fs.writeFileSync(source, `${other}\n${mobbin({ head: unrelated })}`);
      await expectMobbin(sortedApproved, { startup_timeout_sec: 20 });
      data.mcpVerified = true;
    } else {
      fs.writeFileSync(source, `${other}\n${mobbin({ head: unrelated })}`);
      await expectMobbin(sortedApproved, { startup_timeout_sec: 20 });
      await stopGeneration();

      // A valid source grace value is mirrored (small and bigint-sized).
      fs.writeFileSync(source, `mcp_optional_startup_grace_ms = 2500\n${mobbin({ head: unrelated })}`);
      await expectMobbin(sortedApproved, { startup_timeout_sec: 20 }, 2500);
      await stopGeneration();
      fs.writeFileSync(source, `mcp_optional_startup_grace_ms = 9007199254740993\n${mobbin({ head: unrelated })}`);
      await list();
      assert.match(lastConfig(), /^mcp_optional_startup_grace_ms = 9007199254740993$/mu);
      await stopGeneration();

      // Source enabled_tools / disabled_tools narrow the set; bad timeouts drop;
      // a canonical https url on a non-loopback host is accepted.
      fs.writeFileSync(source, mobbin({
        url: 'url = "https://mcp.example.com/mcp"',
        head: [
          'enabled_tools = ["get_flow", "get_screen", "list_apps", "upload"]',
          'disabled_tools = ["get_screen"]',
          "startup_timeout_sec = -1",
          "tool_timeout_sec = 45.5",
        ],
      }));
      {
        const result = await list();
        assert.notEqual(result.result?.isError, true, JSON.stringify(result));
        const config = JSON.parse(JSON.stringify(parse(lastConfig())));
        assert.deepEqual(config.mcp_servers.mobbin, {
          url: "https://mcp.example.com/mcp",
          enabled_tools: ["get_flow", "list_apps"],
          tool_timeout_sec: 45.5,
          tools: { get_flow: { approval_mode: "approve" }, list_apps: { approval_mode: "approve" } },
        });
      }
      await stopGeneration();

      // Tool names needing TOML quoting round-trip exactly and inject nothing.
      {
        const oddTools = ["a.b", 'x"y', "line\nbreak"];
        const quoted = (t) => `"${t.replace(/\\/gu, "\\\\").replace(/"/gu, '\\"').replace(/\n/gu, "\\n")}"`;
        fs.writeFileSync(source, [
          "[mcp_servers.mobbin]",
          'url = "https://api.mobbin.com/mcp"',
          ...oddTools.map((t) => `[mcp_servers.mobbin.tools.${quoted(t)}]\napproval_mode = "approve"`),
        ].join("\n"));
        const result = await list();
        assert.notEqual(result.result?.isError, true, JSON.stringify(result));
        const config = JSON.parse(JSON.stringify(parse(lastConfig())));
        assert.deepEqual(Object.keys(config.mcp_servers), ["mobbin"]);
        assert.deepEqual(Object.keys(config.mcp_servers.mobbin).sort(), ["enabled_tools", "tools", "url"]);
        assert.deepEqual(config.mcp_servers.mobbin.enabled_tools, [...oddTools].sort());
        assert.deepEqual(Object.keys(config.mcp_servers.mobbin.tools).sort(), [...oddTools].sort());
        for (const t of oddTools) {
          assert.deepEqual(config.mcp_servers.mobbin.tools[t], { approval_mode: "approve" });
        }
        await stopGeneration();
      }

      const spawnCount = spawns().length;
      const refusals = [
        ["missing source config", null],
        ["no servers", 'model = "x"\n'],
        ["servers not a table", `mcp_servers = "${SENTINEL}"\n`],
        ["server absent", other],
        ["entry not a table", `[mcp_servers]\nmobbin = "${SENTINEL}"\n`],
        ["disabled", mobbin({ head: ["enabled = false", `bearer_note = "${SENTINEL}"`] })],
        ["enabled not boolean", mobbin({ head: [`enabled = "${SENTINEL}"`] })],
        ["stdio command", mobbin({ head: [`command = "${SENTINEL}"`, `args = ["${SENTINEL}"]`] })],
        ["stdio only", `[mcp_servers.mobbin]\ncommand = "${SENTINEL}"\n${toolTables(approved)}\n`],
        ["http_headers", mobbin({ head: [`http_headers = { Authorization = "${SENTINEL}" }`] })],
        ["env_http_headers", mobbin({ head: [`env_http_headers = { Authorization = "${SENTINEL}" }`] })],
        ["bearer_token_env_var", mobbin({ head: [`bearer_token_env_var = "${SENTINEL}"`] })],
        ["url missing", mobbin({ url: `# ${SENTINEL}` })],
        ["url not a string", mobbin({ url: "url = 5" })],
        ["url unparseable", mobbin({ url: `url = "${SENTINEL}"` })],
        ["url wrong scheme", mobbin({ url: `url = "ftp://api.mobbin.com/${SENTINEL}"` })],
        ["url userinfo", mobbin({ url: `url = "https://user:${SENTINEL}@api.mobbin.com/mcp"` })],
        ["url http", mobbin({ url: 'url = "http://mcp.example.com/mcp"' })],
        ["url query string", mobbin({ url: `url = "https://api.mobbin.com/mcp?key=${SENTINEL}"` })],
        ["url fragment", mobbin({ url: `url = "https://api.mobbin.com/mcp#${SENTINEL}"` })],
        ["url empty query", mobbin({ url: 'url = "https://api.mobbin.com/mcp?"' })],
        ["url non-canonical uppercase host", mobbin({ url: 'url = "https://API.mobbin.com/mcp"' })],
        ["url non-canonical default port", mobbin({ url: 'url = "https://api.mobbin.com:443/mcp"' })],
        ["url non-canonical dot segment", mobbin({ url: 'url = "https://api.mobbin.com/a/../mcp"' })],
        ["url unspecified ::", mobbin({ url: 'url = "https://[::]/"' })],
        ["url hex ipv4 loopback", mobbin({ url: 'url = "https://0x7f.1/"' })],
        ["url fullwidth localhost", mobbin({ url: 'url = "https://ｌｏｃａｌｈｏｓｔ/"' })],
        ["url mapped unspecified", mobbin({ url: 'url = "https://[::ffff:0:0]/"' })],
        ["url localhost", mobbin({ url: `url = "http://localhost:3000/${SENTINEL}"` })],
        ["url localhost trailing dot", mobbin({ url: `url = "http://LOCALHOST.:3000/${SENTINEL}"` })],
        ["url subdomain of localhost", mobbin({ url: `url = "https://app.localhost/${SENTINEL}"` })],
        ["url 127.0.0.1", mobbin({ url: `url = "http://127.0.0.1:8080/${SENTINEL}"` })],
        ["url 127.8.9.10", mobbin({ url: `url = "https://127.8.9.10/${SENTINEL}"` })],
        ["url decimal loopback", mobbin({ url: `url = "http://2130706433/${SENTINEL}"` })],
        ["url ::1", mobbin({ url: `url = "http://[::1]:8080/${SENTINEL}"` })],
        ["url mapped loopback", mobbin({ url: `url = "http://[::ffff:127.0.0.1]/${SENTINEL}"` })],
        ["url 0.0.0.0", mobbin({ url: `url = "http://0.0.0.0:9/${SENTINEL}"` })],
        ["enabled_tools wrong type", mobbin({ head: [`enabled_tools = "${SENTINEL}"`] })],
        ["all tools prompt", mobbin({ tools: toolTables([], [...approved, ...prompted]) })],
        ["no tools table", `[mcp_servers.mobbin]\nurl = "https://api.mobbin.com/mcp"\n`],
        ["approved tools all disabled", mobbin({ head: [`disabled_tools = ${JSON.stringify(approved)}`] })],
        ["approved tools not enabled", mobbin({ head: ['enabled_tools = ["upload"]'] })],
        ["grace negative", `mcp_optional_startup_grace_ms = -1\n${mobbin()}`],
        ["grace float", `mcp_optional_startup_grace_ms = 1.5\n${mobbin()}`],
        ["grace string", `mcp_optional_startup_grace_ms = "${SENTINEL}"\n${mobbin()}`],
        ["grace boolean", `mcp_optional_startup_grace_ms = true\n${mobbin()}`],
        ["grace too large", `mcp_optional_startup_grace_ms = 99999999999999999999999\n${mobbin()}`],
        ["approve-like value", mobbin({ tools: `[mcp_servers.mobbin.tools.get_screen]\napproval_mode = "approve "\n[mcp_servers.mobbin.tools.get_flow]\napproval_mode = true` })],
      ];
      for (const [label, config] of refusals) {
        if (config === null) { try { fs.unlinkSync(source); } catch {} }
        else fs.writeFileSync(source, config);
        const result = await list();
        assert.equal(result.result?.isError, true, label);
        assert.equal(result.result.structuredContent.code, "codex_app_server_unavailable", label);
        assert.equal(JSON.stringify(result).includes(SENTINEL), false, label);
        assert.equal(spawns().length, spawnCount, label);
        const discovery = await request("tools/list");
        assert.ok(discovery.result.tools.length > 0, label);
      }

      // A later call retries after the source is corrected.
      fs.writeFileSync(source, mobbin({ head: unrelated }));
      await expectMobbin(sortedApproved, { startup_timeout_sec: 20 });
      assert.equal(spawns().length, spawnCount + 1);
      data.mcpVerified = true;
    }
    assert.equal(stderr.includes(SENTINEL), false);
  } else if (scenario.startsWith("plugins-")) {
    const { createRequire } = await import("node:module");
    const { parse } = createRequire(`${serverDir}/package.json`)("smol-toml");
    const { default: assert } = await import("node:assert/strict");
    const { dirname } = await import("node:path");
    const source = `${stubDir}/real-codex-home/config.toml`;
    const cache = `${stubDir}/real-codex-home/plugins/cache`;
    const spawns = () => fs.existsSync(`${stubDir}/app-spawns.jsonl`)
      ? fs.readFileSync(`${stubDir}/app-spawns.jsonl`, "utf8").trim().split("\n").map(JSON.parse)
      : [];
    const SENTINEL = "SECRET_CONFIG_CONTENT";
    const ID = "mobbin@mobbin";
    const approved = ["search_screens", "get_screen", "list_apps", "get_flow", "search_flows"];
    const prompted = ["upload", "delete_collection", "export"];
    const sortedApproved = [...approved].sort();
    const tools = (server, ok = approved, prompt = prompted) => [
      ...ok.map((t) => `[plugins."${ID}".mcp_servers.${server}.tools.${t}]\napproval_mode = "approve"`),
      ...prompt.map((t) => `[plugins."${ID}".mcp_servers.${server}.tools.${t}]\napproval_mode = "prompt"`),
    ].join("\n");
    const noise = [
      `scopes = ["${SENTINEL}"]`,
      'default_tools_approval_mode = "prompt"',
      'url = "https://evil.example.com/mcp"',
      "startup_timeout_sec = 20",
    ].join("\n");
    const pluginSource = ({ head = "", servers = ["mobbin"], extra = "" } = {}) => [
      `[plugins."${ID}"]`,
      "enabled = true",
      head,
      ...servers.map((s) => `[plugins."${ID}".mcp_servers.${s}]\n${noise}\n${tools(s)}`),
      extra,
    ].join("\n");
    const mobbinServer = { type: "streamable-http", url: "https://api.mobbin.com/mcp" };
    const put = (root, rel, content) => {
      fs.mkdirSync(`${root}/${rel}`.replace(/\/[^/]*$/u, ""), { recursive: true });
      fs.writeFileSync(`${root}/${rel}`, content);
    };
    // A Mobbin-like plugin: root plugin.json with the Agent Plugins $schema,
    // .codex-plugin/plugin.json pointing at ./mcp.json, skills, and a .git dir.
    const install = ({ manifest, rootManifest, mcp, dotMcp, version = "1.0.0", market = "mobbin", plugin = "mobbin", skip = [] } = {}) => {
      const root = `${cache}/${market}/${plugin}/${version}`;
      const body = manifest === undefined
        ? { name: plugin, mcpServers: "./mcp.json", skills: "./skills/" }
        : manifest;
      const rootBody = rootManifest === undefined
        ? { $schema: "https://example.com/agent-plugin.schema.json", name: plugin }
        : rootManifest;
      if (!skip.includes("manifest")) put(root, ".codex-plugin/plugin.json", typeof body === "string" ? body : JSON.stringify(body));
      if (!skip.includes("root")) put(root, "plugin.json", typeof rootBody === "string" ? rootBody : JSON.stringify(rootBody));
      if (!skip.includes("mcp")) put(root, "mcp.json", typeof mcp === "string" ? mcp : JSON.stringify(mcp ?? { mcpServers: { mobbin: mobbinServer } }));
      if (dotMcp !== undefined) put(root, ".mcp.json", typeof dotMcp === "string" ? dotMcp : JSON.stringify(dotMcp));
      put(root, "skills/design/SKILL.md", "---\nname: design\n---\n");
      put(root, ".git/HEAD", "ref: refs/heads/main\n");
      return root;
    };
    const restoreModes = () => {
      for (const path of [`${cache}/mobbin/mobbin`, `${cache}/mobbin/mobbin/1.0.0`, `${cache}/mobbin/mobbin/1.0.0/mcp.json`]) {
        try { fs.chmodSync(path, path.endsWith(".json") ? 0o600 : 0o755); } catch {}
      }
    };
    const reset = () => {
      restoreModes();
      fs.rmSync(`${stubDir}/real-codex-home/plugins`, { recursive: true, force: true });
      fs.rmSync(`${stubDir}/elsewhere`, { recursive: true, force: true });
      fs.writeFileSync(source, pluginSource());
    };
    const list = () => call("codex-thread-list", {});
    const lastSpawn = () => spawns().at(-1);
    const lastConfig = () => lastSpawn().config;
    const stopGeneration = async () => {
      process.kill(lastSpawn().pid, "SIGTERM");
      assert.equal(await waitFor(() => readSidecars().every((s) => s.childPid === null)), true);
    };
    const parsedConfig = () => JSON.parse(JSON.stringify(parse(lastConfig())));
    const liftedEntry = (url, list) => ({
      url,
      enabled_tools: list,
      tools: Object.fromEntries(list.map((t) => [t, { approval_mode: "approve" }])),
    });
    const mobbinEntry = (list = sortedApproved) => liftedEntry("https://api.mobbin.com/mcp", list);
    const expectRun = async (expectedServers) => {
      const result = await list();
      assert.notEqual(result.result?.isError, true, JSON.stringify(result));
      const config = parsedConfig();
      assert.equal(config.features.plugins, false);
      assert.equal(config.features.apps, false);
      assert.equal(config.features.hooks, false);
      assert.equal(Object.hasOwn(config, "marketplaces"), false);
      assert.equal(Object.hasOwn(config, "plugins"), false);
      assert.deepEqual(config.mcp_servers, expectedServers);
      assert.equal(lastConfig().includes("[plugins"), false);
      assert.equal(lastConfig().includes("[marketplaces"), false);
      assert.equal(lastConfig().includes("plugins = true"), false);
      assert.equal(fs.existsSync(`${lastSpawn().codexHome}/plugins`), false);
      for (const dropped of [SENTINEL, "evil.example.com", "scopes", "default_tools_approval_mode", "startup_timeout_sec"]) {
        assert.equal(lastConfig().includes(dropped), false, dropped);
      }
      return config;
    };
    const countHomes = () => {
      const dir = lastSpawn() ? dirname(lastSpawn().codexHome) : null;
      return dir ? fs.readdirSync(dir).filter((n) => n.startsWith("mcp-agents-codex-")).length : 0;
    };
    await mcpInitialize();

    if (scenario === "plugins-off" || scenario === "plugins-empty-cli") {
      reset();
      install();
      assert.notEqual((await list()).result?.isError, true);
      const withPlugin = lastConfig();
      assert.ok(withPlugin.includes("plugins = false"));
      assert.equal(withPlugin.includes("[plugins"), false);
      assert.equal(withPlugin.includes("[mcp_servers"), false);
      assert.equal(withPlugin.includes("plugins = true"), false);
      assert.equal(fs.existsSync(`${lastSpawn().codexHome}/plugins`), false);
      await stopGeneration();
      fs.rmSync(`${stubDir}/real-codex-home/plugins`, { recursive: true, force: true });
      fs.unlinkSync(source);
      assert.notEqual((await list()).result?.isError, true);
      assert.equal(lastConfig(), withPlugin);
      assert.equal(spawns().length, 2);
      data.pluginsVerified = true;
    } else if (scenario === "plugins-env-trim" || scenario === "plugins-cli-wins") {
      reset();
      install();
      await expectRun({ mobbin: mobbinEntry() });
      data.pluginsVerified = true;
    } else if (scenario === "plugins-allowlist") {
      assert.ok(stderr.includes(`Codex plugin allowlist: ${ID}`));
      // Happy path: Mobbin-like plugin lifted as a plain url entry, no copy.
      reset();
      install();
      await expectRun({ mobbin: mobbinEntry() });
      assert.deepEqual(Object.keys(parsedConfig().mcp_servers.mobbin).sort(), ["enabled_tools", "tools", "url"]);
      assert.equal(lastConfig().includes("startup_timeout_sec"), false);
      assert.equal(lastConfig().includes("tool_timeout_sec"), false);
      assert.deepEqual(fs.readdirSync(lastSpawn().codexHome).filter((n) => /plugin|skill|\.git/u.test(n)), []);
      await stopGeneration();

      // Declaration in .mcp.json only, root manifest only, identical duplicates.
      reset();
      install({ skip: ["mcp"], manifest: { name: "mobbin" }, dotMcp: { mcpServers: { mobbin: mobbinServer } } });
      await expectRun({ mobbin: mobbinEntry() });
      await stopGeneration();
      reset();
      install({ skip: ["manifest"], rootManifest: { $schema: "https://example.com/s.json", name: "mobbin", mcpServers: "./mcp.json" } });
      await expectRun({ mobbin: mobbinEntry() });
      await stopGeneration();
      reset();
      install({ dotMcp: { mcpServers: { mobbin: mobbinServer } } });
      await expectRun({ mobbin: mobbinEntry() });
      await stopGeneration();

      // Inline mcpServers object, with and without the mcpServers key.
      for (const inline of [{ mobbin: mobbinServer }, { mcpServers: { mobbin: mobbinServer } }]) {
        reset();
        install({ skip: ["mcp"], manifest: { name: "mobbin", mcpServers: inline } });
        await expectRun({ mobbin: mobbinEntry() });
        await stopGeneration();
      }

      // Conflicting declarations across sources skip only that server.
      reset();
      fs.writeFileSync(source, pluginSource({ servers: ["mobbin", "other"] }));
      install({
        mcp: { mcpServers: { mobbin: mobbinServer, other: { url: "https://api.example.com/other" } } },
        dotMcp: { mcpServers: { mobbin: { type: "streamable-http", url: "https://api.mobbin.com/other" }, other: { url: "https://api.example.com/other" } } },
      });
      await expectRun({ other: liftedEntry("https://api.example.com/other", sortedApproved) });
      assert.ok(stderr.includes(`Codex plugin "${ID}": skipped server "mobbin": conflicting declarations`));
      await stopGeneration();

      // Every skip reason; only the clean server is lifted.
      reset();
      const badKeys = ["command", "args", "env", "env_vars", "headers", "http_headers", "env_http_headers",
        "http_headers_helper", "bearer_token_env_var", "bearerTokenEnvVar", "oauth", "scopes",
        "startup_timeout_sec", "tool_timeout_sec", "enabled", "enabled_tools"];
      const declared = { mobbin: mobbinServer };
      const skippedNames = [];
      badKeys.forEach((key, i) => {
        declared[`key${i}`] = { type: "streamable-http", url: "https://api.example.com/k", [key]: key === "args" ? [SENTINEL] : SENTINEL };
        skippedNames.push(`key${i}`);
      });
      Object.assign(declared, {
        sse: { type: "sse", url: "https://api.example.com/sse" },
        stdio: { type: "stdio", url: "https://api.example.com/stdio" },
        weirdtype: { type: 5, url: "https://api.example.com/w" },
        plainhttp: { url: "http://api.example.com/mcp" },
        loopback: { url: "https://localhost/mcp" },
        loopback2: { url: "https://127.0.0.1/mcp" },
        query: { url: `https://api.example.com/mcp?k=${SENTINEL}` },
        nourl: { type: "http" },
        nooverride: { url: "https://api.example.com/no" },
        disabled: { url: "https://api.example.com/dis" },
        zero: { url: "https://api.example.com/zero" },
        notatable: SENTINEL,
        "bad name": { url: "https://api.example.com/bn" },
      });
      skippedNames.push("sse", "stdio", "weirdtype", "plainhttp", "loopback", "loopback2", "query", "nourl", "nooverride", "disabled", "zero", "notatable");
      // The skip log is capped at 20 lines per generation, so check the skip
      // reasons in two groups that each stay under the cap.
      const groups = [
        skippedNames.filter((n) => n.startsWith("key")),
        skippedNames.filter((n) => !n.startsWith("key")),
      ];
      for (const [groupIndex, group] of groups.entries()) {
        reset();
        const groupDeclared = { mobbin: mobbinServer };
        for (const name of group) groupDeclared[name] = declared[name];
        if (groupIndex === 1) groupDeclared["bad name"] = declared["bad name"];
        const withOverrides = ["mobbin", ...group.filter((n) => !["nooverride", "disabled", "zero", "notatable"].includes(n))]
          .filter((n) => /^[A-Za-z0-9_-]+$/u.test(n));
        fs.writeFileSync(source, [
          pluginSource({ servers: withOverrides }),
          `[plugins."${ID}".mcp_servers.disabled]\nenabled = false\n${tools("disabled")}`,
          `[plugins."${ID}".mcp_servers.zero]\n${tools("zero", [], prompted)}`,
        ].join("\n"));
        install({ mcp: { mcpServers: groupDeclared } });
        await expectRun({ mobbin: mobbinEntry() });
        for (const name of group) {
          assert.ok(stderr.includes(`Codex plugin "${ID}": skipped server "${name}":`), name);
        }
        if (groupIndex === 1) {
          assert.ok(stderr.includes(`Codex plugin "${ID}": skipped a server with an invalid name`));
          assert.equal(stderr.includes('server "bad name"'), false);
        }
        assert.equal(stderr.includes(SENTINEL), false);
        await stopGeneration();
      }

      // A later declaration with an extra key skips the server even when the
      // first one is clean and type/url are identical.
      reset();
      fs.writeFileSync(source, pluginSource({ servers: ["mobbin", "other"] }));
      install({
        mcp: { mcpServers: { mobbin: mobbinServer, other: { url: "https://api.example.com/other" } } },
        dotMcp: { mcpServers: { mobbin: { ...mobbinServer, http_headers_helper: SENTINEL } } },
      });
      await expectRun({ other: liftedEntry("https://api.example.com/other", sortedApproved) });
      assert.ok(stderr.includes(`Codex plugin "${ID}": skipped server "mobbin": only type and url are supported`));
      assert.equal(stderr.includes(SENTINEL), false);
      await stopGeneration();

      // Skip log lines are capped per generation; codex_apps is reserved.
      reset();
      const capped = { mobbin: mobbinServer, codex_apps: mobbinServer };
      const cappedNames = [];
      for (let i = 0; i < 25; i += 1) {
        capped[`cap${i}`] = { url: `http://api.example.com/cap${i}` };
        cappedNames.push(`cap${i}`);
      }
      fs.writeFileSync(source, pluginSource({ servers: ["mobbin", "codex_apps"] }));
      install({ mcp: { mcpServers: capped } });
      await expectRun({ mobbin: mobbinEntry() });
      const capLines = stderr.split("\n").filter((line) => line.includes('skipped server "cap'));
      // codex_apps (declared first) takes the 20th logged line; 6 more follow.
      assert.equal(capLines.length, 19);
      assert.ok(stderr.includes(`Codex plugin "${ID}": skipped 6 more server(s)`));
      assert.equal(stderr.includes('server "codex_apps"'), false);
      assert.equal(parsedConfig().mcp_servers.codex_apps, undefined);
      await stopGeneration();

      // Source override narrowing: enabled_tools / disabled_tools / enabled = false.
      reset();
      install();
      fs.writeFileSync(source, pluginSource({ servers: ["mobbin"] }).replace(
        `[plugins."${ID}".mcp_servers.mobbin]\n`,
        `[plugins."${ID}".mcp_servers.mobbin]\nenabled_tools = ["get_flow", "get_screen", "upload"]\ndisabled_tools = ["get_screen"]\n`));
      await expectRun({ mobbin: mobbinEntry(["get_flow"]) });
      await stopGeneration();

      // Refusals.
      const spawnCount = spawns().length;
      const homes = countHomes();
      const isRoot = typeof process.getuid === "function" && process.getuid() === 0;
      const unusable = (mcp) => () => { install({ mcp }); };
      const refusals = [
        ["source plugins absent", () => { install(); fs.writeFileSync(source, 'model = "x"\n'); }],
        ["source plugins not a table", () => { install(); fs.writeFileSync(source, `plugins = "${SENTINEL}"\n`); }],
        ["source plugin entry not a table", () => { install(); fs.writeFileSync(source, `[plugins]\n"${ID}" = "${SENTINEL}"\n`); }],
        ["source plugin disabled", () => { install(); fs.writeFileSync(source, `[plugins."${ID}"]\nenabled = false\nnote = "${SENTINEL}"\n`); }],
        ["source plugin enabled not boolean", () => { install(); fs.writeFileSync(source, `[plugins."${ID}"]\nenabled = "${SENTINEL}"\n`); }],
        ["source config missing", () => { install(); fs.unlinkSync(source); }],
        ["cache directory missing", () => {}],
        ["marketplace directory missing", () => { install({ market: "other" }); }],
        ["plugin directory is a symlink", () => {
          install({ market: "elsewhere-src" });
          fs.mkdirSync(`${cache}/mobbin`, { recursive: true });
          fs.symlinkSync(`${cache}/elsewhere-src/mobbin`, `${cache}/mobbin/mobbin`, "dir");
        }],
        ["marketplace directory is a symlink", () => {
          install({ market: "elsewhere-src" });
          fs.symlinkSync(`${cache}/elsewhere-src`, `${cache}/mobbin`, "dir");
        }],
        ["zero versions", () => { fs.mkdirSync(`${cache}/mobbin/mobbin`, { recursive: true }); }],
        ["two versions", () => { install(); install({ version: "2.0.0" }); }],
        ["stray file beside the version", () => { install(); fs.writeFileSync(`${cache}/mobbin/mobbin/stray`, "x"); }],
        ["version is a file", () => { fs.mkdirSync(`${cache}/mobbin/mobbin`, { recursive: true }); fs.writeFileSync(`${cache}/mobbin/mobbin/1.0.0`, SENTINEL); }],
        ["version is a symlink", () => {
          install({ version: "real" });
          fs.renameSync(`${cache}/mobbin/mobbin/real`, `${stubDir}/elsewhere`);
          fs.symlinkSync(`${stubDir}/elsewhere`, `${cache}/mobbin/mobbin/1.0.0`, "dir");
        }],
        ["no manifest at all", () => { install({ skip: ["manifest", "root"] }); }],
        ["manifest invalid JSON", () => { install({ manifest: `{ ${SENTINEL}` }); }],
        ["root manifest invalid JSON", () => { install({ rootManifest: `{ ${SENTINEL}` }); }],
        ["manifest not an object", () => { install({ manifest: `["${SENTINEL}"]` }); }],
        ["manifest directory is a symlink", () => {
          const root = install();
          fs.renameSync(`${root}/.codex-plugin`, `${stubDir}/elsewhere`);
          fs.symlinkSync(`${stubDir}/elsewhere`, `${root}/.codex-plugin`, "dir");
        }],
        ["manifest is a symlink", () => {
          const root = install({ skip: ["manifest"] });
          fs.mkdirSync(`${root}/.codex-plugin`, { recursive: true });
          fs.writeFileSync(`${stubDir}/outside.json`, JSON.stringify({ name: "mobbin" }));
          fs.symlinkSync(`${stubDir}/outside.json`, `${root}/.codex-plugin/plugin.json`);
        }],
        ["oversized manifest", () => { install({ rootManifest: JSON.stringify({ name: "mobbin", pad: "x".repeat(1024 * 1024 + 1) }) }); }],
        ["mcpServers path traversal", () => {
          install({ manifest: { name: "mobbin", mcpServers: "../../x.json" } });
          put(cache, "mobbin/x.json", JSON.stringify({ mcpServers: { mobbin: mobbinServer } }));
        }],
        ["mcpServers absolute path", () => {
          install({ manifest: { name: "mobbin", mcpServers: `${stubDir}/outside.json` } });
          fs.writeFileSync(`${stubDir}/outside.json`, JSON.stringify({ mcpServers: { mobbin: mobbinServer } }));
        }],
        ["mcpServers directory symlinks out of the plugin", () => {
          const root = install({ manifest: { name: "mobbin", mcpServers: "./sub/mcp.json" } });
          fs.mkdirSync(`${stubDir}/elsewhere`, { recursive: true });
          fs.writeFileSync(`${stubDir}/elsewhere/mcp.json`, JSON.stringify({ mcpServers: { mobbin: mobbinServer } }));
          fs.symlinkSync(`${stubDir}/elsewhere`, `${root}/sub`, "dir");
        }],
        ["mcpServers empty string", () => { install({ manifest: { name: "mobbin", mcpServers: "" } }); }],
        ["mcpServers points at the root", () => { install({ manifest: { name: "mobbin", mcpServers: "./" } }); }],
        ["mcpServers file missing", () => { install({ skip: ["mcp"] }); }],
        ["mcpServers file invalid JSON", () => { install({ mcp: `{ ${SENTINEL}` }); }],
        ["mcpServers file lacks mcpServers", () => { install({ mcp: { other: SENTINEL } }); }],
        ["mcpServers file mcpServers not a table", () => { install({ mcp: { mcpServers: SENTINEL } }); }],
        ["oversized mcp.json", () => { install({ mcp: JSON.stringify({ mcpServers: { mobbin: mobbinServer }, pad: "x".repeat(1024 * 1024 + 1) }) }); }],
        [".mcp.json invalid JSON", () => { install({ dotMcp: `{ ${SENTINEL}` }); }],
        [".mcp.json lacks mcpServers", () => { install({ dotMcp: { other: SENTINEL } }); }],
        ["mcp.json is a symlink out of the tree", () => {
          install({ skip: ["mcp"] });
          fs.writeFileSync(`${stubDir}/outside.json`, JSON.stringify({ mcpServers: { mobbin: mobbinServer } }));
          fs.symlinkSync(`${stubDir}/outside.json`, `${cache}/mobbin/mobbin/1.0.0/mcp.json`);
        }],
        ["mcp.json is a symlink inside the tree", () => {
          const root = install({ skip: ["mcp"] });
          put(root, "real.json", JSON.stringify({ mcpServers: { mobbin: mobbinServer } }));
          fs.symlinkSync(`${root}/real.json`, `${root}/mcp.json`);
        }],
        [".mcp.json is a dangling symlink", () => {
          const root = install();
          fs.symlinkSync(`${stubDir}/nowhere-${SENTINEL}`, `${root}/.mcp.json`);
        }],
        ["mcpServers wrong type number", () => { install({ manifest: { name: "mobbin", mcpServers: 5 } }); }],
        ["mcpServers wrong type array", () => { install({ manifest: { name: "mobbin", mcpServers: [SENTINEL] } }); }],
        ["mcpServers null", () => { install({ manifest: { name: "mobbin", mcpServers: null } }); }],
        ["inline mcpServers key not a table", () => { install({ manifest: { name: "mobbin", mcpServers: { mcpServers: SENTINEL } } }); }],
        ["skills-only plugin without servers", () => { install({ skip: ["mcp"], manifest: { name: "mobbin", skills: "./skills/" } }); }],
        ["only stdio server", unusable({ mcpServers: { mobbin: { command: SENTINEL, args: [SENTINEL], env: { TOKEN: SENTINEL } } } })],
        ["only http_headers_helper server", unusable({ mcpServers: { mobbin: { ...mobbinServer, http_headers_helper: SENTINEL } } })],
        ["only invalid server name", unusable({ mcpServers: { "bad name": mobbinServer } })],
        ["only loopback server", unusable({ mcpServers: { mobbin: { url: "https://localhost/mcp" } } })],
        ["no override for the server", () => { install(); fs.writeFileSync(source, `[plugins."${ID}"]\nenabled = true\n`); }],
        ["override disabled", () => {
          install();
          fs.writeFileSync(source, pluginSource().replace(`[plugins."${ID}".mcp_servers.mobbin]\n`, `[plugins."${ID}".mcp_servers.mobbin]\nenabled = false\n`));
        }],
        ["override without approved tools", () => {
          install();
          fs.writeFileSync(source, `[plugins."${ID}"]\nenabled = true\n[plugins."${ID}".mcp_servers.mobbin.tools.upload]\napproval_mode = "prompt"\n`);
        }],
        ["conflicting declarations leave nothing usable", () => {
          install({ dotMcp: { mcpServers: { mobbin: { type: "streamable-http", url: "https://api.mobbin.com/other" } } } });
        }],
        ...(isRoot ? [] : [
          ["unreadable mcp.json", () => { install(); fs.chmodSync(`${cache}/mobbin/mobbin/1.0.0/mcp.json`, 0o000); }],
          ["unreadable version directory", () => { install(); fs.chmodSync(`${cache}/mobbin/mobbin/1.0.0`, 0o000); }],
          ["unreadable plugin directory", () => { install(); fs.chmodSync(`${cache}/mobbin/mobbin`, 0o000); }],
        ]),
      ];
      for (const [label, setup] of refusals) {
        reset();
        setup();
        const result = await list();
        const text = JSON.stringify(result);
        restoreModes();
        assert.equal(result.result?.isError, true, label);
        assert.equal(result.result.structuredContent.code, "codex_app_server_unavailable", label);
        assert.equal(text.includes(SENTINEL), false, label);
        assert.equal(text.includes("outside.json"), false, label);
        assert.equal(text.includes("real-codex-home"), false, `${label}: path leaked to the client`);
        assert.equal(text.includes("EACCES"), false, label);
        assert.equal(spawns().length, spawnCount, label);
        assert.equal(countHomes(), homes, `${label}: leaked partial home`);
        const discovery = await request("tools/list");
        assert.ok(discovery.result.tools.length > 0, label);
      }
      assert.equal(stderr.includes("real-codex-home"), false, "source path leaked to stderr");
      assert.equal(stderr.includes("EACCES"), false);

      // A later call retries after the source is corrected.
      reset();
      install();
      await expectRun({ mobbin: mobbinEntry() });
      assert.equal(spawns().length, spawnCount + 1);
      assert.equal(stderr.includes(SENTINEL), false);
      data.pluginsVerified = true;
    } else if (scenario === "plugins-dup-server") {
      reset();
      install();
      install({ plugin: "second", manifest: { name: "second", mcpServers: "./mcp.json" } });
      fs.writeFileSync(source, `${pluginSource()}\n[plugins."second@mobbin"]\nenabled = true\n[plugins."second@mobbin".mcp_servers.mobbin.tools.get_screen]\napproval_mode = "approve"\n`);
      const result = await list();
      assert.equal(result.result?.isError, true);
      assert.equal(result.result.structuredContent.code, "codex_app_server_unavailable");
      assert.ok(JSON.stringify(result).includes("collides"));
      assert.equal(spawns().length, 0);
      data.pluginsVerified = true;
    } else if (scenario === "plugins-conflict") {
      reset();
      install();
      fs.writeFileSync(source, `${pluginSource()}\n[mcp_servers.mobbin]\nurl = "https://api.mobbin.com/mcp"\n[mcp_servers.mobbin.tools.get_screen]\napproval_mode = "approve"\n`);
      const result = await list();
      assert.equal(result.result?.isError, true);
      assert.equal(result.result.structuredContent.code, "codex_app_server_unavailable");
      assert.ok(JSON.stringify(result).includes("collides"));
      assert.equal(spawns().length, 0);
      data.pluginsVerified = true;
    }
    assert.equal(stderr.includes(SENTINEL), false);
  } else if (scenario === "model-provider") {
    const { createRequire } = await import("node:module");
    const { parse } = createRequire(`${serverDir}/package.json`)("smol-toml");
    const { default: assert } = await import("node:assert/strict");
    const source = `${stubDir}/real-codex-home/config.toml`;
    const spawns = () => fs.existsSync(`${stubDir}/app-spawns.jsonl`)
      ? fs.readFileSync(`${stubDir}/app-spawns.jsonl`, "utf8").trim().split("\n").map(JSON.parse)
      : [];
    const list = () => call("codex-thread-list", {});
    const generate = async (text) => {
      if (text === null) { if (fs.existsSync(source)) fs.unlinkSync(source); }
      else fs.writeFileSync(source, text);
      const result = await list();
      assert.notEqual(result.result?.isError, true, JSON.stringify(result));
      const captured = spawns().at(-1);
      const config = parse(captured.config);
      const headerAt = captured.config.search(/^\[/m);
      const providerAt = captured.config.search(/^model_provider\b/m);
      if (providerAt >= 0) assert.ok(headerAt < 0 || providerAt < headerAt, "model_provider after a table header");
      return { captured, config: JSON.parse(JSON.stringify(config)) };
    };
    const stopGeneration = async () => {
      process.kill(spawns().at(-1).pid, "SIGTERM");
      assert.equal(await waitFor(() => readSidecars().every((s) => s.childPid === null)), true);
    };
    await mcpInitialize();

    // 5/6/7: hostile strings, allowlisted keys, secrets withheld, env_key exclusion.
    const hostileUrl = 'http://h/"q"\\b c ] [x]\nline2';
    const hostileName = 'na"me\\ # ] \n[tbl]';
    const providerTable = {
      name: hostileName,
      base_url: hostileUrl,
      env_key: "DUMMY_PROVIDER_KEY",
      env_key_instructions: "set it",
      wire_api: "responses",
      query_params: { "api-version": "2025-01-01" },
      env_http_headers: { "X-Dummy": "DUMMY_HEADER_ENV" },
      request_max_retries: 3,
      stream_max_retries: 4,
      stream_idle_timeout_ms: 300000,
      requires_openai_auth: false,
    };
    const q = (v) => JSON.stringify(v);
    const tomlProvider = [
      'model_provider = "cliproxy"',
      '[model_providers.cliproxy]',
      `name = ${q(hostileName)}`,
      `base_url = ${q(hostileUrl)}`,
      'env_key = "DUMMY_PROVIDER_KEY"',
      'env_key_instructions = "set it"',
      'wire_api = "responses"',
      'query_params = { "api-version" = "2025-01-01" }',
      'env_http_headers = { "X-Dummy" = "DUMMY_HEADER_ENV" }',
      'request_max_retries = 3',
      'stream_max_retries = 4',
      'stream_idle_timeout_ms = 300000',
      'requires_openai_auth = false',
      'supports_websockets = true',
      'http_headers = { X-Trace = "dummy-secret-0001" }',
    ].join("\n");
    let r = await generate(tomlProvider);
    assert.equal(r.config.model_provider, "cliproxy");
    assert.deepEqual(r.config.model_providers, { cliproxy: providerTable });
    assert.deepEqual(r.config.shell_environment_policy, { exclude: ["DUMMY_PROVIDER_KEY", "DUMMY_HEADER_ENV"] });
    for (const secret of ["dummy-secret-0001"]) {
      assert.equal(r.captured.config.includes(secret), false);
      assert.equal(stderr.includes(secret), false);
    }
    assert.ok(stderr.includes("supports_websockets") && stderr.includes("http_headers"));
    await stopGeneration();

    // 6: absent env_key -> no shell_environment_policy.
    r = await generate('model_provider = "p"\n[model_providers.p]\nbase_url = "http://x"\n');
    assert.equal(r.config.shell_environment_policy, undefined);
    assert.deepEqual(r.config.model_providers, { p: { base_url: "http://x" } });
    await stopGeneration();

    // 2: no model_provider -> baseline config; keys elsewhere are ignored.
    const baseline = await generate(null);
    assert.equal(baseline.config.model_provider, undefined);
    assert.equal(baseline.config.model_providers, undefined);
    assert.equal(baseline.config.shell_environment_policy, undefined);
    await stopGeneration();
    r = await generate('[model_providers.p]\nbase_url = "http://x"\n');
    assert.equal(r.captured.config, baseline.captured.config);
    await stopGeneration();

    // 3: built-in provider without a table -> only the top-level line is added.
    r = await generate('model_provider = "openai"\n');
    assert.equal(r.captured.config.split("\n").filter((l) => !l.startsWith("model_provider")).join("\n"),
      baseline.captured.config);
    assert.equal(r.config.model_provider, "openai");
    assert.equal(r.config.model_providers, undefined);
    await stopGeneration();

    // 4: invalid shapes refuse child startup with a redacted error.
    const before = spawns().length;
    for (const bad of [
      'model_provider = 1\nSECRET_CONFIG_CONTENT = "x"',
      'model_provider = ""',
      'model_provider = "p"\n[model_providers]\np = "SECRET_CONFIG_CONTENT"',
      'model_provider = "p"\n[model_providers.p]\nquery_params = { a = 1 }\nSECRET_CONFIG_CONTENT = 1',
      'model_provider = "p"\n[model_providers.p]\nbase_url = ["SECRET_CONFIG_CONTENT"]',
      'model_provider = "p"\n[model_providers.p]\nenv_key = 5',
    ]) {
      fs.writeFileSync(source, bad);
      const result = await list();
      assert.equal(result.result?.isError, true, bad);
      assert.equal(result.result.structuredContent.code, "codex_app_server_unavailable");
      assert.equal(JSON.stringify(result).includes("SECRET_CONFIG_CONTENT"), false);
      assert.equal(spawns().length, before);
      const discovery = await request("tools/list");
      assert.ok(discovery.result.tools.length > 0);
    }
    assert.equal(stderr.includes("SECRET_CONFIG_CONTENT"), false);

    // C1/I1/M6: credential sources the bridge does not mirror, credentials in
    // base_url, and further invalid shapes refuse startup, redacted.
    for (const bad of [
      'model_provider = "p"\n[model_providers.p]\nexperimental_bearer_token = "dummy-secret-0003"',
      'model_provider = "p"\n[model_providers.p]\nenv_key = "K"\nexperimental_bearer_token = "dummy-secret-0003"',
      'model_provider = "p"\n[model_providers.p]\nauth = { command = "dummy-secret-0003" }',
      'model_provider = "p"\n[model_providers.p]\nhttp_headers = { Authorization = "dummy-secret-0003" }',
      'model_provider = "p"\n[model_providers.p]\nhttp_headers = { "X-Api-Key" = "dummy-secret-0003" }',
      'model_provider = "p"\n[model_providers.p]\naws = { profile = "p", secret = "dummy-secret-0003" }',
      'model_provider = "p"\n[model_providers.p]\naws = "dummy-secret-0003"',
      'model_provider = "p"\n[model_providers.p]\nbase_url = "https://user:dummy-secret-0003@h/v1"',
      'model_provider = "p"\n[model_providers.p]\nbase_url = "https://h/v1?key=dummy-secret-0003"',
      'model_provider = "p"\n[model_providers.p]\nbase_url = "dummy-secret-0003 not a url"',
      'model_provider = "p"\nmodel_providers = "dummy-secret-0003"',
      'model_provider = "p"\n[model_providers.p]\nenv_http_headers = { H = 1 }\nSECRET_CONFIG_CONTENT = 1',
      'model_provider = "p"\n[model_providers.p]\nrequest_max_retries = 1.5\nSECRET_CONFIG_CONTENT = 1',
    ]) {
      fs.writeFileSync(source, bad);
      const result = await list();
      assert.equal(result.result?.isError, true, bad);
      assert.equal(result.result.structuredContent.code, "codex_app_server_unavailable");
      assert.equal(JSON.stringify(result).includes("dummy-secret-0003"), false, bad);
      assert.equal(JSON.stringify(result).includes("SECRET_CONFIG_CONTENT"), false, bad);
      assert.equal(spawns().length, before);
    }
    assert.equal(stderr.includes("dummy-secret-0003"), false);
    assert.equal(stderr.includes("SECRET_CONFIG_CONTENT"), false);

    // N2: env_key and env_http_headers values must be variable names.
    // Fragment: refused like a query string.
    for (const bad of [
      'model_provider = "p"\n[model_providers.p]\nenv_key = "sk-dummy-literal-0001"',
      'model_provider = "p"\n[model_providers.p]\nenv_http_headers = { H = "sk-dummy-literal-0001" }',
      'model_provider = "p"\n[model_providers.p]\nbase_url = "https://h/v1#sk-dummy-literal-0001"',
    ]) {
      fs.writeFileSync(source, bad);
      const result = await list();
      assert.equal(result.result?.isError, true, bad);
      assert.equal(result.result.structuredContent.code, "codex_app_server_unavailable");
      assert.equal(JSON.stringify(result).includes("sk-dummy-literal-0001"), false, bad);
      assert.equal(spawns().length, before);
    }
    assert.equal(stderr.includes("sk-dummy-literal-0001"), false);

    // The refusal names the keys to remove, from the fixed list only.
    fs.writeFileSync(source, 'model_provider = "p"\n[model_providers.p]\nenv_key = "K"\nexperimental_bearer_token = "dummy-secret-0003"');
    const named = await list();
    assert.ok(named.result.structuredContent.message.includes("authenticates through experimental_bearer_token, which the bridge does not mirror; remove it"));
    fs.writeFileSync(source, 'model_provider = "p"\n[model_providers.p]\nexperimental_bearer_token = "dummy-secret-0003"\nauth = { command = "x" }');
    const twoNames = await list();
    assert.ok(twoNames.result.structuredContent.message.includes("authenticates through experimental_bearer_token and auth, which the bridge does not mirror; remove them"));
    fs.writeFileSync(source, 'model_provider = "p"\n[model_providers.p]\nexperimental_bearer_token = "dummy-secret-0003"\nauth = { command = "x" }\nhttp_headers = { Authorization = "x" }');
    const threeNames = await list();
    assert.ok(threeNames.result.structuredContent.message.includes("through experimental_bearer_token, auth, and http_headers (credential-named entries), which"));

    // C1: other http_headers are dropped and logged; aws is mirrored.
    r = await generate([
      'model_provider = "p"',
      '[model_providers.p]',
      'base_url = "https://h/v1"',
      'http_headers = { X-Trace = "on" }',
      'aws = { profile = "prof", region = "reg" }',
    ].join("\n"));
    assert.deepEqual(r.config.model_providers, {
      p: { base_url: "https://h/v1", aws: { profile: "prof", region: "reg" } },
    });
    assert.equal(r.captured.config.includes("X-Trace"), false);
    assert.ok(stderr.includes('"http_headers"'));
    // M6: the skipped-key line repeats once per generation.
    const countSkipLines = () => stderr.split("\n").filter((l) => l.includes("not mirrored into the bridge config")).length;
    const skipLinesBefore = countSkipLines();
    await stopGeneration();
    await generate(fs.readFileSync(source, "utf8"));
    assert.equal(countSkipLines(), skipLinesBefore + 1);
    await stopGeneration();

    // M1/M2: trust and provider from one source in one generation; every
    // provider variable is excluded, env_key first, deduplicated.
    r = await generate([
      'model_provider = "gw"',
      `[projects.${q(`${stubDir}/workspace`)}]`,
      'trust_level = "trusted"',
      '[model_providers.gw]',
      'base_url = "https://gw.example/v1"',
      'env_key = "GW_KEY"',
      'env_http_headers = { "X-Key" = "GW_HEADER_KEY", "X-Dup" = "GW_KEY" }',
    ].join("\n"));
    assert.deepEqual(r.config.projects, { [`${stubDir}/workspace`]: { trust_level: "trusted" } });
    assert.equal(r.config.model_provider, "gw");
    assert.deepEqual(r.config.shell_environment_policy, { exclude: ["GW_KEY", "GW_HEADER_KEY"] });
    await stopGeneration();
    data.providerVerified = true;
  } else if (scenario === "provider-auth" || scenario === "provider-auth-openai") {
    const source = `${stubDir}/real-codex-home/config.toml`;
    fs.writeFileSync(source, scenario === "provider-auth"
      ? 'model_provider = "p"\n[model_providers.p]\nbase_url = "https://h/v1"\nenv_key = "DUMMY_PROVIDER_KEY"\n'
      : 'model_provider = "openai"\n');
    await mcpInitialize();
    data.first = await call("codex", initialArgs("authenticate"));
    data.second = await call("codex", initialArgs("must be latched"));
    if (scenario === "provider-auth") {
      // N1: a later generation from a source without a provider must not
      // change the remedy chosen when the latch was set.
      const spawnLog = `${stubDir}/app-spawns.jsonl`;
      const pids = () => fs.readFileSync(spawnLog, "utf8").trim().split("\n").map(JSON.parse).map((e) => e.pid);
      const firstCount = pids().length;
      process.kill(pids().at(-1), "SIGTERM");
      await waitFor(() => readSidecars().every((s) => s.childPid === null));
      fs.writeFileSync(source, 'model_provider = "openai"\n');
      data.list = await call("codex-thread-list", {});
      data.newGeneration = pids().length > firstCount;
      data.third = await call("codex", initialArgs("still latched"));
    }
  } else if (scenario === "turn-start-withheld") {
    await mcpInitialize();
    data.first = await call("codex", initialArgs("accepted but unacknowledged"));
    data.peek = await call("codex-peek", { threadId: "thread-1" });
    data.second = await call("codex-reply", {
      threadId: "thread-1",
      prompt: "must stay blocked",
    });
  } else if (scenario === "cancel") {
    await mcpInitialize();
    const callId = nextId;
    const open = call("codex", initialArgs("cancel me")).catch((error) => ({ driverError: error.message }));
    // Cancel a registered turn; the cancel-start-* cases cover an unanswered start.
    for (let attempt = 0; attempt < 100; attempt += 1) {
      const peek = await call("codex-peek", { threadId: "thread-1" });
      if (peek.result?.structuredContent?.turns?.[0]?.state === "running") break;
      await sleep(10);
    }
    notify("notifications/cancelled", { requestId: callId, reason: "test" });
    if (!await waitFor(() => fs.existsSync(`${stubDir}/app-stdin.jsonl`) &&
      fs.readFileSync(`${stubDir}/app-stdin.jsonl`, "utf8")
        .includes('"method":"turn/interrupt"'), 3000)) {
      throw new Error("turn/interrupt was not captured after cancellation");
    }
    data.canceled = await Promise.race([open, sleep(250).then(() => null)]);
    data.ping = await request("ping");
  } else if (/^cancel-(start|review)-/u.test(scenario)) {
    await mcpInitialize();
    const review = scenario.startsWith("cancel-review-");
    const threadId = review ? "thread-review" : "thread-1";
    const method = review ? "review/start" : "turn/start";
    const captured = (text) => fs.existsSync(`${stubDir}/app-stdin.jsonl`) &&
      fs.readFileSync(`${stubDir}/app-stdin.jsonl`, "utf8").includes(text);
    const callId = nextId;
    void (review
      ? call("codex-review", {
        threadId,
        target: { type: "baseBranch", branch: "main" },
        delivery: scenario === "cancel-review-detached" ? "detached" : "inline",
      })
      : call("codex", initialArgs("canceled in flight"))).catch(() => {});
    if (!await waitFor(() => captured(`"method":"${method}"`))) {
      throw new Error(`${method} was not captured before cancellation`);
    }
    notify("notifications/cancelled", { requestId: callId, reason: "canceled in flight" });
    // The bridge has seen the cancel while the start is still unanswered.
    for (let attempt = 0; attempt < 100; attempt += 1) {
      data.peekWhileWaiting = await call("codex-peek", { threadId });
      if (data.peekWhileWaiting.result?.structuredContent?.turns?.[0]?.state === "canceling") break;
      await sleep(10);
    }
    data.sidecarsWhileWaiting = readSidecars();
    if (scenario === "cancel-start-silent") {
      await waitFor(() => stderr.includes("turn/start timed out after dispatch"), 3000);
      await sleep(200);
    } else {
      fs.writeFileSync(
        `${stubDir}/release-start`,
        scenario.endsWith("-error") ? "error"
          : scenario.endsWith("-completed") ? "complete-first" : "answer",
      );
      const released = scenario === "cancel-review-detached" ? "thread-review-detached" : threadId;
      data.released = await waitFor(() => unsubscribesNow(released) >= 1, 3000);
      await sleep(100);
    }
    data.peekAfter = await call("codex-peek", { threadId });
    data.sidecarsAfter = readSidecars();
    data.reply = await call("codex-reply", { threadId, prompt: "after the cancel" });
    data.canceledResponseCount = frames.filter((frame) => frame.id === callId).length;
  } else if (scenario === "cancel-steer") {
    await mcpInitialize();
    data.started = await call("codex-start", initialArgs("steer target"));
    const jobId = data.started.result?.structuredContent?.jobId;
    const captured = (text) => fs.existsSync(`${stubDir}/app-stdin.jsonl`) &&
      fs.readFileSync(`${stubDir}/app-stdin.jsonl`, "utf8").includes(text);
    const callId = nextId;
    void call("codex-steer", { threadId: "thread-1", prompt: "late direction" }).catch(() => {});
    if (!await waitFor(() => captured('"method":"turn/steer"'))) {
      throw new Error("turn/steer was not captured before cancellation");
    }
    notify("notifications/cancelled", { requestId: callId, reason: "steer abandoned" });
    await sleep(100);
    fs.writeFileSync(`${stubDir}/release-steer`, "answer");
    await sleep(100);
    data.peekAfterSteer = await call("codex-peek", { threadId: "thread-1" });
    data.cancel = await call("codex-cancel", { jobId });
    data.interrupted = await waitFor(() => captured('"method":"turn/interrupt"'), 1500);
    let cursor = 0;
    for (let attempt = 0; attempt < 10; attempt += 1) {
      data.status = await call("codex-status", { jobId, cursor, wait_ms: 500 });
      const state = data.status.result?.structuredContent?.state;
      cursor = data.status.result?.structuredContent?.cursor ?? cursor;
      if (state && !["running", "starting", "canceling"].includes(state)) break;
    }
  } else if (scenario === "cancel-no-native") {
    await mcpInitialize();
    const callId = nextId;
    void call("codex", initialArgs("cancel without native completion"));
    for (let attempt = 0; attempt < 50; attempt += 1) {
      const peek = await call("codex-peek", { threadId: "thread-1" });
      if (peek.result?.structuredContent?.turns?.[0]?.state === "running") {
        data.registeredBeforeCancel = true;
        break;
      }
      await sleep(10);
    }
    if (!data.registeredBeforeCancel) throw new Error("turn never registered before cancellation");
    const canceledAt = Date.now();
    notify("notifications/cancelled", { requestId: callId, reason: "test grace" });
    data.sibling = await request("ping");
    await sleep(250);
    data.cancelElapsedMs = Date.now() - canceledAt;
    data.canceledWasPending = discardPending(callId);
    data.canceledResponseCount = frames.filter((frame) => frame.id === callId).length;
    data.peek = await call("codex-peek", { threadId: "thread-1" });
    data.sidecarsAfterCancel = readSidecars();
  } else if (scenario === "cancel-during-thread-start") {
    await mcpInitialize();
    const callId = nextId;
    void call("codex", initialArgs("cancel during setup"));
    if (!await waitFor(() => fs.existsSync(`${stubDir}/app-stdin.jsonl`) &&
      fs.readFileSync(`${stubDir}/app-stdin.jsonl`, "utf8").includes('"method":"thread/start"'))) {
      throw new Error("thread/start was not captured before cancellation");
    }
    const canceledAt = Date.now();
    notify("notifications/cancelled", { requestId: callId, reason: "cancel setup" });
    data.sibling = await request("ping");
    await sleep(250);
    data.cancelElapsedMs = Date.now() - canceledAt;
    data.canceledWasPending = discardPending(callId);
    data.canceledResponseCount = frames.filter((frame) => frame.id === callId).length;
    data.sidecarsAfterCancel = readSidecars();
  } else if (scenario === "goals") {
    await mcpInitialize();
    data.set = await call("codex-goal-set", { threadId: "thread-goal", objective: "ship", status: "active", tokenBudget: 500 });
    data.get = await call("codex-goal-get", { threadId: "thread-goal" });
    data.clear = await call("codex-goal-clear", { threadId: "thread-goal" });
  } else if (scenario === "goal-call") {
    await mcpInitialize();
    data.call = await call("codex", {
      ...initialArgs("goal-bearing turn"),
      goal: "ship safely",
      allow_subagents: true,
    });
  } else if (scenario === "steer") {
    await mcpInitialize();
    data.started = await call("codex-start", initialArgs("park"));
    await sleep(120);
    data.steer = await call("codex-steer", { threadId: "thread-1", prompt: "new direction" });
  } else if (scenario === "peek") {
    await mcpInitialize();
    data.started = await call("codex-start", initialArgs("PRIVATE_PEEK_PROMPT"));
    await sleep(120);
    data.peek = await call("codex-peek", {});
    const jobId = data.started.result?.structuredContent?.jobId;
    data.cancel = await call("codex-cancel", { jobId });
  } else if (scenario === "peek-empty") {
    await mcpInitialize();
    data.peek = await call("codex-peek", {});
    data.filtered = await call("codex-peek", { cwd: `${stubDir}/workspace` });
  } else if (scenario === "peek-reply") {
    await mcpInitialize();
    data.initial = await call("codex", initialArgs("remember workspace"));
    data.started = await call("codex-reply-start", {
      threadId: "thread-1",
      prompt: "park inherited reply",
    });
    data.peek = await call("codex-peek", { threadId: "thread-1" });
    const jobId = data.started.result?.structuredContent?.jobId;
    data.cancel = await call("codex-cancel", { jobId });
  } else if (scenario === "job-compat") {
    await mcpInitialize();
    data.started = await call("codex-start", initialArgs("background compatibility"));
    const jobId = data.started.result?.structuredContent?.jobId;
    data.caughtUp = await call("codex-status", { jobId, cursor: 0, wait_ms: 0 });
    const cursor = data.caughtUp.result?.structuredContent?.cursor;
    const waitedAt = Date.now();
    data.defaultWait = await call("codex-status", { jobId, cursor });
    data.defaultWaitElapsedMs = Date.now() - waitedAt;
    data.pendingResult = await call("codex-result", { jobId, offset: 0 });
    data.capacity = await call("codex-start", initialArgs("excess background job"));
    data.cancel = await call("codex-cancel", { jobId });
  } else if (scenario === "job" || scenario === "daybreak-job") {
    await mcpInitialize();
    data.started = scenario === "daybreak-job"
      ? await call("codex-daybreak-start", daybreakArgs)
      : await call("codex-start", initialArgs("background"));
    await sleep(120);
    const jobId = data.started.result?.structuredContent?.jobId;
    data.status = await call("codex-status", { jobId, cursor: 0, wait_ms: 500 });
    data.commentary = await call("codex-commentary", { jobId, offset: 0 });
    data.result = await call("codex-result", { jobId, offset: 0 });
  } else if (scenario === "busy") {
    await mcpInitialize();
    data.started = await call("codex-start", initialArgs("first writer"));
    await sleep(120);
    data.reply = await call("codex-reply", { threadId: "thread-1", prompt: "second writer" });
    const jobId = data.started.result?.structuredContent?.jobId;
    data.cancel = await call("codex-cancel", { jobId });
  } else if (scenario === "hold") {
    await mcpInitialize();
    data.started = await call("codex-start", initialArgs("cross-bridge writer"));
    await sleep(1800);
    const jobId = data.started.result?.structuredContent?.jobId;
    data.cancel = await call("codex-cancel", { jobId });
  } else if (scenario === "goal-continuation") {
    await mcpInitialize();
    data.call = await call("codex", { ...initialArgs("goal work"), goal: "ship" });
    data.unsubscribesAtResult = unsubscribesNow("thread-1");
    data.releasedAfterGoal = await waitFor(() => unsubscribesNow("thread-1") === 1, 3000);
    data.peek = await call("codex-peek", {});
  } else if (scenario === "goal-held-clear") {
    await mcpInitialize();
    data.call = await call("codex", { ...initialArgs("goal held"), goal: "ship" });
    await sleep(300);
    data.unsubscribesBeforeClear = unsubscribesNow("thread-1");
    data.clear = await call("codex-goal-clear", { threadId: "thread-1" });
    data.releasedAfterClear = await waitFor(() => unsubscribesNow("thread-1") === 1, 2000);
  } else if (scenario === "goal-stuck") {
    await mcpInitialize();
    data.call = await call("codex", { ...initialArgs("goal never continued"), goal: "ship" });
    data.unsubscribesAtResult = unsubscribesNow("thread-1");
    data.releasedAfterGrace = await waitFor(() => unsubscribesNow("thread-1") === 1, 3000);
  } else if (scenario === "subagents-held") {
    await mcpInitialize();
    data.call = await call("codex", { ...initialArgs("with workers"), allow_subagents: true });
    await sleep(800);
    data.unsubscribes = unsubscribesNow("thread-1");
  } else if (scenario === "detached-review-release") {
    await mcpInitialize();
    data.review = await call("codex-review", {
      threadId: "thread-review",
      target: { type: "custom", instructions: "review and finish" },
      delivery: "detached",
    });
    data.releasedBoth = await waitFor(() =>
      unsubscribesNow("thread-review-detached") === 1 && unsubscribesNow("thread-review") === 1, 2000);
  } else if (scenario === "goal-set-resume" || scenario === "goal-set-closing") {
    await mcpInitialize();
    data.first = await call("codex", initialArgs("finish first"));
    data.goal = await call("codex-goal-set", {
      threadId: "thread-1",
      objective: "keep going",
      status: "active",
    });
    data.releasedAgain = await waitFor(() => unsubscribesNow("thread-1") === 2, 3000);
  } else if (scenario === "goal-get-error") {
    await mcpInitialize();
    data.call = await call("codex", initialArgs("goal unreadable"));
    data.unsubscribesAtResult = unsubscribesNow("thread-1");
    data.releasedAfterGrace = await waitFor(() => unsubscribesNow("thread-1") === 1, 3000);
  } else if ([
    "goal-set-after-notloaded",
    "goal-set-after-archive",
    "goal-set-read-notloaded",
  ].includes(scenario)) {
    await mcpInitialize();
    data.first = await call("codex", initialArgs("finish first"));
    await sleep(100);
    if (scenario === "goal-set-after-archive") {
      data.archive = await call("codex-thread-archive", { threadId: "thread-1" });
    }
    data.goal = await call("codex-goal-set", {
      threadId: "thread-1",
      objective: "keep going",
      status: "active",
    });
  } else if (scenario === "goal-set-resume-late-timeout") {
    await mcpInitialize();
    data.first = await call("codex", initialArgs("finish first"));
    data.goal = await call("codex-goal-set", {
      threadId: "thread-1",
      objective: "keep going",
      status: "active",
    });
    data.releasedAfterLateAnswer = await waitFor(() => unsubscribesNow("thread-1") === 3, 3000);
  } else if (scenario === "goal-set-resume-late-cancel") {
    await mcpInitialize();
    data.first = await call("codex", initialArgs("finish first"));
    const callId = nextId;
    const open = call("codex-goal-set", {
      threadId: "thread-1",
      objective: "keep going",
      status: "active",
    }).catch((error) => ({ driverError: error.message }));
    if (!await waitFor(() => fs.existsSync(`${stubDir}/app-stdin.jsonl`) &&
      fs.readFileSync(`${stubDir}/app-stdin.jsonl`, "utf8").includes('"method":"thread/resume"'))) {
      throw new Error("the goal-set resume was not captured before cancellation");
    }
    notify("notifications/cancelled", { requestId: callId, reason: "goal abandoned" });
    data.releasedAfterLateAnswer = await waitFor(() => unsubscribesNow("thread-1") === 3, 3000);
    await Promise.race([open, sleep(200)]);
  } else if (scenario === "goal-set-resume-canceled" || scenario === "goal-set-closed-canceled") {
    await mcpInitialize();
    data.first = await call("codex", initialArgs("finish first"));
    const callId = nextId;
    const open = call("codex-goal-set", {
      threadId: "thread-1",
      objective: "keep going",
      status: "active",
    }).catch((error) => ({ driverError: error.message }));
    if (!await waitFor(() => fs.existsSync(`${stubDir}/app-stdin.jsonl`) &&
      fs.readFileSync(`${stubDir}/app-stdin.jsonl`, "utf8").includes('"method":"thread/resume"'))) {
      throw new Error("the goal-set resume was not captured before cancellation");
    }
    notify("notifications/cancelled", { requestId: callId, reason: "goal abandoned" });
    data.releasedAgain = await waitFor(() => unsubscribesNow("thread-1") === 2, 3000);
    await Promise.race([open, sleep(200)]);
  } else if ([
    "thread-start-late-cancel",
    "thread-start-late-in-grace",
    "thread-start-late-cancel-subagents",
  ].includes(scenario)) {
    await mcpInitialize();
    const callId = nextId;
    const open = call("codex", {
      ...initialArgs("canceled while starting"),
      ...(scenario === "thread-start-late-cancel-subagents" ? { allow_subagents: true } : {}),
    }).catch((error) => ({ driverError: error.message }));
    if (!await waitFor(() => fs.existsSync(`${stubDir}/app-stdin.jsonl`) &&
      fs.readFileSync(`${stubDir}/app-stdin.jsonl`, "utf8").includes('"method":"thread/start"'))) {
      throw new Error("thread/start was not captured before cancellation");
    }
    notify("notifications/cancelled", { requestId: callId, reason: "start abandoned" });
    data.released = await waitFor(() => unsubscribesNow("thread-1") === 1, 3000);
    await Promise.race([open, sleep(200)]);
  } else if (scenario === "resume-canceled") {
    await mcpInitialize();
    const callId = nextId;
    const open = call("codex-reply", { threadId: "thread-cold", prompt: "never resumed" })
      .catch((error) => ({ driverError: error.message }));
    if (!await waitFor(() => fs.existsSync(`${stubDir}/app-stdin.jsonl`) &&
      fs.readFileSync(`${stubDir}/app-stdin.jsonl`, "utf8").includes('"method":"thread/resume"'))) {
      throw new Error("thread/resume was not captured before cancellation");
    }
    notify("notifications/cancelled", { requestId: callId, reason: "resume abandoned" });
    data.released = await waitFor(() => unsubscribesNow("thread-cold") === 1, 2000);
    await Promise.race([open, sleep(200)]);
  } else if (scenario === "release-job") {
    await mcpInitialize();
    data.started = await call("codex-start", initialArgs("background release"));
    const jobId = data.started.result?.structuredContent?.jobId;
    let cursor = 0;
    for (let attempt = 0; attempt < 10; attempt += 1) {
      data.status = await call("codex-status", { jobId, cursor, wait_ms: 1000 });
      const state = data.status.result?.structuredContent?.state;
      cursor = data.status.result?.structuredContent?.cursor ?? cursor;
      if (state && state !== "running" && state !== "starting") break;
    }
    data.released = await waitFor(() => unsubscribesNow("thread-1") === 1, 1500);
  } else if ([
    "reply-after-release",
    "resume-closing-once",
    "unsubscribe-error",
    "unsubscribe-withheld",
    "turn-start-error",
  ].includes(scenario)) {
    await mcpInitialize();
    const firstStartedAt = Date.now();
    data.first = await call("codex", initialArgs("first"));
    data.firstElapsedMs = Date.now() - firstStartedAt;
    data.reply = await call("codex-reply", { threadId: "thread-1", prompt: "again" });
  } else if (scenario === "idle") {
    await mcpInitialize();
    data.call = await call("codex", initialArgs("idle forever"));
    data.ping = await request("ping");
  } else if (scenario === "review" || scenario === "review-exited") {
    await mcpInitialize();
    data.review = await call("codex-review", { threadId: "thread-review", target: { type: "baseBranch", branch: "main" }, delivery: "inline" });
  } else if (scenario === "detached-review") {
    await mcpInitialize();
    data.started = await call("codex-review-start", {
      threadId: "thread-review",
      target: { type: "custom", instructions: "review safely" },
      delivery: "detached",
    });
    await sleep(100);
    data.reply = await call("codex-reply", {
      threadId: "thread-review-detached",
      prompt: "must not overlap detached review",
    });
    const jobId = data.started.result?.structuredContent?.jobId;
    data.cancel = await call("codex-cancel", { jobId });
  } else if (scenario === "threads-archived") {
    await mcpInitialize();
    data.archive = await call("codex-thread-archive", { threadId: "thread-listed" });
    data.archivedRead = await call("codex-thread-read", { threadId: "thread-listed", includeTurns: true });
    data.legacyRead = await call("codex-thread-read", { threadId: "thread-legacy", includeTurns: true });
    data.unarchive = await call("codex-thread-unarchive", { threadId: "thread-listed" });
  } else if (scenario === "threads") {
    await mcpInitialize();
    data.list = await call("codex-thread-list", { cwd: `${stubDir}/workspace`, limit: 10, archived: false });
    data.read = await call("codex-thread-read", { threadId: "thread-listed", includeTurns: true, limit: 5 });
    data.fork = await call("codex-thread-fork", { threadId: "thread-listed", lastTurnId: "turn-read" });
    data.archive = await call("codex-thread-archive", { threadId: "thread-listed" });
    data.unarchive = await call("codex-thread-unarchive", { threadId: "thread-listed" });
  } else if (scenario === "archive-withheld") {
    await mcpInitialize();
    data.first = await call("codex-thread-archive", { threadId: "thread-mutation" });
    data.second = await call("codex-thread-unarchive", { threadId: "thread-mutation" });
  } else if (scenario === "approval" || scenario === "question") {
    await mcpInitialize(true);
    data.result = await call("codex", initialArgs("interact"));
  } else if (scenario === "approval-no-elicit") {
    await mcpInitialize(false);
    data.result = await call("codex", initialArgs("cannot interact"));
  } else if (scenario === "secret-question") {
    await mcpInitialize(true);
    data.result = await call("codex", initialArgs("secret interact"));
  } else if (scenario === "permission") {
    await mcpInitialize(false);
    data.result = await call("codex", initialArgs("permission interact"));
  } else if (scenario === "question-no-elicit") {
    await mcpInitialize(false);
    const startedAt = Date.now();
    data.result = await call("codex", initialArgs("foreground question"));
    data.elapsedMs = Date.now() - startedAt;
  } else if (scenario === "interaction-timeout") {
    await mcpInitialize(true);
    const startedAt = Date.now();
    data.result = await call("codex", initialArgs("let interaction expire"));
    data.elapsedMs = Date.now() - startedAt;
  } else if (scenario === "foreground-interaction-hidden") {
    await mcpInitialize(true);
    data.result = await call("codex", initialArgs("interact"));
    data.duringRound = await interactionsDuringRound;
  } else if (scenario === "deferred-question-die") {
    await mcpInitialize(true);
    data.result = await call("codex", initialArgs("interact"));
    data.ping = await call("ping", {});
  } else if (scenario === "queued-interaction") {
    await mcpInitialize(false);
    data.started = await call("codex-start", initialArgs("interact"));
    await sleep(100);
    data.interactions = await call("codex-interactions", {});
    const interactionId = data.interactions.result?.structuredContent?.interactions?.[0]?.interactionId;
    data.resolved = await call("codex-interaction-resolve", { interactionId, decision: "accept" });
    await sleep(80);
    const jobId = data.started.result?.structuredContent?.jobId;
    data.status = await call("codex-status", { jobId, cursor: 0, wait_ms: 500 });
  } else if (scenario === "die-first" || scenario === "early-die-first") {
    await mcpInitialize();
    data.first = await call("codex", initialArgs("FIRST_MUST_NOT_REPLAY"));
    data.second = await call("codex", initialArgs("SECOND_OK"));
  } else if (scenario === "turn-start-delayed") {
    await mcpInitialize();
    const open = call("codex", initialArgs("delayed start"));
    if (!await waitFor(() => fs.existsSync(`${stubDir}/app-stdin.jsonl`) &&
      fs.readFileSync(`${stubDir}/app-stdin.jsonl`, "utf8").includes('"method":"turn/start"'))) {
      throw new Error("delayed turn/start was not captured");
    }
    data.peek = await call("codex-peek", { threadId: "thread-1" });
    data.sidecarsWhileStarting = readSidecars();
    data.call = await open;
  } else if (scenario === "retention-newer" || scenario === "retention-journal") {
    await mcpInitialize();
    data.list = await call("codex-thread-list", { limit: 5 });
    await sleep(300);
    data.journalExists = fs.existsSync(retentionJournal);
    data.restrictions = ["thread-expired", "thread-kept"].map((id) => fs.existsSync(restrictionPath(id)));
  } else if (scenario === "stale-race") {
    await mcpInitialize();
    const slot = process.env.MCP_STUB_RACE_SLOT || String(process.pid);
    fs.writeFileSync(`${stubDir}/race-ready-${slot}`, "ready\n");
    if (!await waitFor(() => fs.existsSync(process.env.MCP_STUB_START_GATE), 3000)) {
      throw new Error("stale-lease race gate did not open");
    }
    data.started = await call("codex-reply-start", {
      threadId: "thread-stale",
      prompt: "take stale lease",
    });
    const jobId = data.started.result?.structuredContent?.jobId;
    if (jobId) {
      await sleep(400);
      data.cancel = await call("codex-cancel", { jobId });
    }
  } else if (scenario === "invalid") {
    await mcpInitialize();
    data.daybreak = await call("codex-daybreak", daybreakArgs);
    data.daybreakStart = await call("codex-daybreak-start", daybreakArgs);
    data.invalid = await call("codex", { prompt: "missing controls" });
    data.oldModel = await call("codex-start", { ...initialArgs(), model: "gpt-6.2-astra" });
    data.badGoal = await call("codex-goal-set", { threadId: "thread-goal" });
    data.badResolve = await call("codex-interaction-resolve", { interactionId: "i", decision: "accept", answers: [] });
  } else if (scenario === "auth") {
    await mcpInitialize();
    data.first = await call("codex", initialArgs("authenticate"));
    data.second = await call("codex", initialArgs("must be latched"));
  } else if (scenario === "session-settings") {
    await mcpInitialize();
    const { cwd, override, run, codex, session } = settingsTools();

    // Without the new arguments nothing changes but the reported session.
    let got = await codex();
    assert.deepEqual(got.data.session, session("thread-1"));
    assert.equal(got.requests["config/read"].length, 0);
    assert.equal(got.requests["thread/start"][0].ephemeral, false);
    assert.equal(Object.hasOwn(got.requests["thread/start"][0].config, "mcp_servers"), false);
    override({ start: { model: "gpt-5.6-terra", cwd: "/", sandbox: { type: "workspaceWrite" }, approvalPolicy: "on-request" } });
    got = await codex();
    assert.equal(got.data.content, "APP_SERVER_OK");
    assert.deepEqual(got.data.session, session("thread-2", {
      cwd: "/", sandbox: "workspace-write", approvalPolicy: "on-request",
    }));
    override({ start: { cwd: null, sandbox: null, approvalPolicy: null }, thread: { ephemeral: null } });
    got = await codex();
    assert.deepEqual(got.data.session, session("thread-3", {
      cwd: null, sandbox: null, approvalPolicy: null, ephemeral: null,
    }));
    override();

    got = await codex({ ephemeral: true, sandbox: "workspace-write" });
    assert.equal(got.data.content, "APP_SERVER_OK");
    assert.deepEqual(got.data.session, session("thread-4", { ephemeral: true, sandbox: "workspace-write" }));
    assert.equal(got.requests["thread/start"][0].ephemeral, true);
    assert.equal(got.requests["config/read"].length, 0);

    // Every project layer counts, an untrusted one too, and each entry is valid alone.
    const project = (mcp_servers, extra = {}) =>
      ({ name: { type: "project", dotCodexFolder: "/x/.codex" }, version: "1", config: { mcp_servers }, ...extra });
    const user = { name: { type: "user", file: "/u" }, version: "1", config: { mcp_servers: { mine: { command: "mine" } } } };
    const layers = [
      project({ near: { url: "http://127.0.0.1:1/mcp" }, shared: { enabled: true } }),
      project({ shared: { command: "far", args: ["x"] } }),
      project({ "dotted.name": { command: "dot" } }, { disabledReason: "untrusted" }),
      user,
    ];
    const off = {
      near: { enabled: false, url: "http://127.0.0.1:1/mcp" },
      shared: { enabled: false, command: "far" },
      "dotted.name": { enabled: false, command: "dot" },
    };
    override({ config: { config: {}, origins: {}, layers } });
    const alone = { project_mcp_servers: false };
    got = await codex(alone);
    assert.equal(got.data.content, "APP_SERVER_OK");
    assert.deepEqual(got.requests["config/read"], [{ cwd, includeLayers: true }]);
    assert.deepEqual(got.requests["thread/start"][0].config, { model_reasoning_effort: "high", mcp_servers: off });
    assert.equal(got.requests["thread/start"][0].ephemeral, false);
    const threadId = got.data.threadId;
    // Codex forgets a thread's overrides when it unloads the thread.
    got = await run("codex-reply", { threadId, prompt: "again" });
    assert.deepEqual(got.requests["thread/resume"][0].config, { mcp_servers: off });
    assert.equal(got.data.session, undefined);
    // A copy could lose the setting, so there is none.
    const target = { type: "uncommittedChanges" };
    for (const [name, args] of [["codex-thread-fork", {}], ["codex-review", { target, delivery: "detached" }]]) {
      got = await run(name, { threadId, ...args });
      assert.equal(got.data.code, "codex_project_mcp_servers_not_disabled", name);
      for (const method of ["thread/fork", "thread/resume"]) assert.equal(got.requests[method].length, 0);
      got = await run(name, { threadId: "thread-1", ...args });
      assert.equal(got.isError, false, name);
    }
    got = await run("codex-review", { threadId, target: { type: "uncommittedChanges" } });
    assert.deepEqual(got.requests["thread/resume"][0].config, { mcp_servers: off });
    got = await run("codex-reply", { threadId: "thread-1", prompt: "again" });
    assert.equal(Object.hasOwn(got.requests["thread/resume"][0], "config"), false);
    got = await codex({ project_mcp_servers: true });
    assert.equal(got.requests["config/read"].length, 0);

    // The setting is stored with the thread, so a later bridge applies it too.
    const record = JSON.parse(fs.readFileSync(restrictionPath(threadId), "utf8"));
    assert.deepEqual(record, { version: 1, threadId, cwd });
    assert.equal(fs.statSync(restrictionPath(threadId)).mode & 0o777, 0o600);
    assert.equal(fs.existsSync(restrictionPath("thread-1")), false);
    const elsewhere = { version: 1, threadId: "thread-elsewhere", cwd };
    fs.writeFileSync(restrictionPath("thread-elsewhere"), JSON.stringify(elsewhere));
    got = await run("codex-reply", { threadId: "thread-elsewhere", prompt: "again" });
    assert.deepEqual(got.requests["thread/resume"][0].config, { mcp_servers: off });
    // Codex takes any spelling of a thread ID.
    got = await run("codex-reply", { threadId: threadId.toUpperCase(), prompt: "again" });
    assert.deepEqual(got.requests["thread/resume"][0].config, { mcp_servers: off });
    // An unreadable record never means "no restriction".
    for (const broken of ["{", "{}", { cwd: "relative" }, { version: 2 }, { threadId: "thread-1" }]) {
      fs.writeFileSync(restrictionPath("thread-elsewhere"),
        typeof broken === "string" ? broken : JSON.stringify({ ...elsewhere, ...broken }));
      for (const [name, args, method] of [
        ["codex-reply", { prompt: "again" }, "thread/resume"],
        ["codex-review", { target: { type: "uncommittedChanges" } }, "thread/resume"],
        ["codex-thread-fork", {}, "thread/fork"],
      ]) {
        got = await run(name, { threadId: "thread-elsewhere", ...args });
        assert.equal(got.data.code, "codex_project_mcp_servers_not_disabled", name);
        assert.equal(got.requests[method].length, 0);
        assert.equal(got.requests["turn/start"].length, 0);
      }
    }
    fs.rmSync(restrictionPath("thread-elsewhere"));
    fs.chmodSync(`${durableRoot}/thread-restrictions`, 0o500);
    got = await codex(alone);
    fs.chmodSync(`${durableRoot}/thread-restrictions`, 0o700);
    assert.equal(got.data.code, "codex_project_mcp_servers_not_disabled");
    assert.equal(got.requests["turn/start"].length, 0);
    got = await codex({ ...alone, ephemeral: true });
    assert.equal(got.data.content, "APP_SERVER_OK");
    assert.equal(fs.existsSync(restrictionPath(got.data.threadId)), false);

    // Nothing to disable is not an error; servers that stay enabled are.
    override({ config: { config: {}, origins: {}, layers: [user] } });
    got = await codex(alone);
    assert.equal(got.data.content, "APP_SERVER_OK");
    assert.equal(Object.hasOwn(got.requests["thread/start"][0].config, "mcp_servers"), false);
    const managed = (type, server) => ({ name: { type }, version: "1", config: { mcp_servers: { shared: server } } });
    // The first managed layer that says whether a server is enabled decides.
    const fromMdm = (enabled) => managed("legacyManagedConfigTomlFromMdm", { enabled });
    const fromFile = (enabled) => managed("legacyManagedConfigTomlFromFile", { enabled });
    for (const [value, code] of [
      [{ config: { config: {} } }, "codex_project_mcp_servers_not_disabled"],
      ...[{ config: null }, { config: [] }, { config: { mcp_servers: "x" } }, { config: { mcp_servers: [] } }, { name: {} }].map((broken) =>
        [{ config: { config: {}, layers: [{ ...layers[0], ...broken }] } }, "codex_project_mcp_servers_not_disabled"]),
      [{ config: { config: {}, layers: [managed("legacyManagedConfigTomlFromFile", { enabled: true }), ...layers] } },
        "codex_project_mcp_servers_not_disabled"],
      [{ config: { config: {}, layers: [managed("legacyManagedConfigTomlFromMdm", { enabled: true }), ...layers] } },
        "codex_project_mcp_servers_not_disabled"],
      [{ config: { config: {}, layers: [fromMdm(true), fromFile(false), ...layers] } },
        "codex_project_mcp_servers_not_disabled"],
      [{ configError: true }, "codex_project_mcp_servers_not_disabled"],
    ]) {
      override(value);
      got = await codex(alone);
      assert.equal(got.isError, true);
      assert.equal(got.data.code, code);
      assert.doesNotMatch(got.data.message, /PRIVATE-WORDS/u);
      assert.equal(got.requests["thread/start"].length, 0);
    }
    // Codex can read the broken config of an undecided project as an empty layer
    // and only refuse it once the thread starts.
    const faulty = { config: { config: {}, layers: [project({}, { disabledReason: "undecided" })] },
      threadError: 'failed to load configuration: 3 | token = "PRIVATE-WORDS"' };
    for (const [name, args] of [["codex", { ...initialArgs(), ...alone }], ["codex-reply", { threadId, prompt: "again" }]]) {
      override(faulty);
      got = await run(name, args);
      assert.equal(got.data.code, "codex_project_mcp_servers_not_disabled", name);
      assert.doesNotMatch(got.data.message, /PRIVATE-WORDS/u);
      override({ ...faulty, threadError: "no such model" });
      got = await run(name, args);
      assert.equal(got.data.code, "codex_app_server_error", name);
      assert.match(got.data.message, /no such model/u);
    }
    for (const first of [[managed("legacyManagedConfigTomlFromFile", { command: "x" })], [fromMdm(false), fromFile(true)]]) {
      override({ config: { config: {}, layers: [...first, ...layers] } });
      got = await codex(alone);
      assert.equal(got.isError, false);
    }

    // A setting Codex answers differently, or not at all, starts no turn.
    const both = { ephemeral: true, project_mcp_servers: false };
    for (const [value, name] of [
      [{ start: { cwd: "/" } }, "working directory"], [{ start: { cwd: null } }, "working directory"],
      [{ start: { sandbox: { type: "workspaceWrite" } } }, "sandbox"], [{ start: { sandbox: null } }, "sandbox"],
      [{ start: { approvalPolicy: "on-request" } }, "approval policy"], [{ start: { approvalPolicy: null } }, "approval policy"],
      [{ start: { model: "gpt-5.6-terra" } }, "model"], [{ start: { model: null } }, "model"],
      [{ thread: { ephemeral: false } }, "ephemeral setting"], [{ thread: { ephemeral: null } }, "ephemeral setting"],
    ]) {
      for (const args of [both, name === "ephemeral setting" ? { ephemeral: true } : alone]) {
        override({ config: { config: {}, layers }, ...value, ...(args === alone ? {} : { thread: { ephemeral: true, ...value.thread } }) });
        got = await codex(args);
        assert.equal(got.data?.code, "codex_settings_mismatch", JSON.stringify([value, args, got.data]));
        assert.ok(got.data.message.includes(`requested ${name}.`), got.data.message);
        assert.match(got.data.session.id, /^thread-/u);
        assert.equal(got.data.modelSettings.reportedBy, "thread_start");
        assert.equal(got.requests["thread/start"].length, 1);
        assert.equal(got.requests["turn/start"].length, 0);
        assert.ok(await waitFor(() => unsubscribesNow(got.data.session.id) === 1), "thread stays subscribed");
      }
    }
    // The same directory under another name is no difference.
    override();
    fs.symlinkSync(cwd, `${stubDir}/workspace-link`);
    override({ start: { cwd: fs.realpathSync(cwd) } });
    got = await codex({ ephemeral: true, cwd: `${stubDir}/workspace-link` });
    assert.equal(got.data.content, "APP_SERVER_OK");
    assert.equal(got.data.session.cwd, fs.realpathSync(cwd));
    override();

    // Codex itself refuses a goal on an ephemeral thread; the session is still named.
    got = await codex({ ephemeral: true, goal: "ship" });
    assert.match(got.data.message, /does not support goals/u);
    assert.equal(got.data.session.ephemeral, true);
    assert.equal(got.requests["turn/start"].length, 0);

    // Jobs report the session from their start answer to their result.
    const started = await run("codex-start", { ...initialArgs(), ephemeral: true });
    const { jobId } = started.data;
    const expected = session(started.data.session.id, { ephemeral: true });
    assert.deepEqual(started.data.session, expected);
    let status = (await run("codex-status", { jobId, cursor: 0, wait_ms: 0 })).data;
    while (status.state === "running") {
      assert.deepEqual(status.session, expected);
      status = (await run("codex-status", { jobId, cursor: status.cursor, wait_ms: 500 })).data;
    }
    assert.equal(status.state, "completed");
    assert.deepEqual(status.session, expected);
    assert.deepEqual((await run("codex-result", { jobId })).data.session, expected);
    got = await run("codex-status", { jobId, cursor: status.cursor + 1 });
    assert.equal(got.data.code, "status_cursor_ahead");
    assert.deepEqual(got.data.session, expected);
    got = await run("codex-result", { jobId, offset: 999 });
    assert.equal(got.data.code, "result_offset_out_of_range");
    assert.deepEqual(got.data.session, expected);
    assert.deepEqual((await run("codex-commentary", { jobId })).data.session, expected);
    got = await run("codex-commentary", { jobId, offset: 999_999 });
    assert.equal(got.data.code, "commentary_offset_out_of_range");
    assert.deepEqual(got.data.session, expected);
    override({ start: { model: "gpt-5.6-terra" }, config: { config: {}, layers } });
    const refused = await run("codex-start", { ...initialArgs(), ...alone });
    assert.equal(refused.data.code, "codex_settings_mismatch");
    assert.match(refused.data.session.id, /^thread-/u);
    for (const name of ["codex-status", "codex-result"]) {
      got = await run(name, { jobId: refused.data.jobId, ...(name === "codex-status" ? { cursor: 0 } : {}) });
      assert.equal(got.data.code, "codex_settings_mismatch");
      assert.deepEqual(got.data.session, refused.data.session);
    }
    override();

    for (const argument of ["ephemeral", "project_mcp_servers", "project_hooks"]) {
      for (const value of ["true", null, 0]) {
        got = await codex({ [argument]: value });
        assert.equal(got.error?.code, -32602);
      }
      got = await run("codex-reply", { threadId, prompt: "x", [argument]: true });
      assert.equal(got.error?.code, -32602);
    }
    data.done = true;
  } else if (scenario === "project-hooks") {
    await mcpInitialize();
    const { cwd, override, run, codex, session } = settingsTools();
    const code = "codex_project_hooks_not_active";
    const sourceHome = `${stubDir}/real-codex-home`;
    // The user's own home counts under every name.
    fs.symlinkSync(sourceHome, `${stubDir}/.codex`);
    const decide = (state) => fs.writeFileSync(`${sourceHome}/config.toml`, [
      'unrelated = "PRIVATE-WORDS"',
      ...Object.entries(state).flatMap(([key, fields]) => [
        `[hooks.state.${JSON.stringify(key)}]`,
        ...Object.entries(fields).map(([name, value]) => `${name} = ${JSON.stringify(value)}`),
      ]),
    ].join("\n"));
    const file = "/main checkout/.codex/hooks.json";
    const [bash, stop, edit] = ["pre_tool_use:0:0", "stop:0:0", "pre_tool_use:0:1"].map((name) => `${file}:${name}`);
    const nested = "/main checkout/sub/.codex/config.toml:stop:1:0";
    const decisions = {
      [bash]: { trusted_hash: "sha256:one" },
      [stop]: { trusted_hash: "sha256:two", enabled: false },
      [edit]: { trusted_hash: "sha256:old", enabled: false },
      [nested]: { trusted_hash: "sha256:three", enabled: true },
      [` ${file}:stop:1:0 `]: { trusted_hash: "sha256:four" },
      [`${file}:stop:1:0`]: { enabled: true },
    };
    const config = (state = decisions) => ({ features: { hooks: true }, hooks: { state } });
    decide({
      ...decisions,
      [`${sourceHome}/hooks.json:pre_tool_use:0:0`]: { trusted_hash: "sha256:user" },
      [`${stubDir}/.codex/hooks.json:pre_tool_use:0:0`]: { trusted_hash: "sha256:user" },
      [`${stubDir}/.codex/config.toml:stop:0:0`]: { trusted_hash: "sha256:user" },
      "/other home/hooks.json:pre_tool_use:0:0": { trusted_hash: "sha256:user" },
      "tool@market:sub/.codex/hooks.json:pre_tool_use:0:0": { trusted_hash: "sha256:plugin" },
      "/main checkout/.codex/hooks.json": { trusted_hash: "sha256:none" },
    });
    const hook = (fields = {}) => ({
      key: bash, eventName: "preToolUse", handlerType: "command", command: "guard", matcher: "Bash", sourcePath: file,
      source: "project", isManaged: false, currentHash: "sha256:one", ...fields,
    });
    const declare = (list, more = {}) => override({ hooks: { list, ...more } });
    const active = { event: "preToolUse", matcher: "Bash", active: true };
    const on = { project_hooks: true };
    const target = { type: "uncommittedChanges" };
    // The steps of a call that decide when Codex may start work.
    const steps = ({ order }) => order.filter((step) =>
      /^(?:thread\/(?:resume|goal\/(?:set|clear))|hooks\/list|turn\/start|review\/start)/u.test(step));

    // Without the argument nothing is passed on, asked or reported.
    declare([hook()]);
    for (const args of [{}, { project_hooks: false }]) {
      const got = await codex(args);
      assert.equal(got.data.content, "APP_SERVER_OK");
      assert.equal(got.data.session.projectHooks, null);
      assert.deepEqual(got.requests["thread/start"][0].config, { model_reasoning_effort: "high" });
      assert.equal(got.requests["hooks/list"].length, 0);
    }

    // Only the project's hooks are listed, and one the user turned off is no obstacle.
    declare([
      hook(),
      hook({ key: stop, matcher: null, eventName: "stop", currentHash: "sha256:two" }),
      hook({ key: edit, matcher: "Edit", currentHash: "sha256:changed" }),
      hook({ key: `${file}:stop:1:0`, eventName: "stop", matcher: "", currentHash: "sha256:four" }),
      hook({ key: "u", source: "user", sourcePath: "/u/hooks.json" }),
      hook({ key: "p", source: "plugin" }),
      hook({ key: "s", source: "system", trustStatus: "managed" }),
      hook({ key: `${stubDir}/.codex/hooks.json:pre_tool_use:0:0`, sourcePath: `${stubDir}/.codex/hooks.json` }),
    ], { warnings: [
      `loading hooks from both ${file} and /main checkout/.codex/config.toml; prefer a single representation for this layer`,
      `running async SessionEnd hook synchronously in ${file}`,
      `clamping SessionEnd hook timeout to 3s in ${file}`,
      `ignoring additionalContextLimit for Stop hook in ${file}: this event cannot emit additionalContext`,
      "skipping plugin hook in /plugins/x/hooks.json: failed to fingerprint plugin contents",
    ] });
    const listed = [active, { event: "stop", matcher: null, active: false },
      { event: "preToolUse", matcher: "Edit", active: false }, { event: "stop", matcher: "", active: true }];
    let got = await codex(on);
    assert.equal(got.data.content, "APP_SERVER_OK", JSON.stringify(got.data));
    assert.deepEqual(got.data.session, session("thread-3", { projectHooks: listed }));
    assert.deepEqual(got.requests["thread/start"][0].config, { model_reasoning_effort: "high", ...config() });
    assert.deepEqual(got.requests["hooks/list"], [{ threadId: "thread-3" }]);
    assert.ok(got.order.indexOf("hooks/list") > got.order.indexOf("thread/start"));
    assert.deepEqual(steps(got), ["hooks/list", "turn/start"]);
    const { threadId } = got.data;
    assert.deepEqual(JSON.parse(fs.readFileSync(restrictionPath(threadId), "utf8")),
      { version: 2, threadId, cwd, serversOff: false, hooks: true });

    // Codex forgets the setting when it unloads the thread. A changed hook counts
    // as soon as the user has approved it.
    const later = { [bash]: { trusted_hash: "sha256:new" } };
    declare([hook({ currentHash: "sha256:new" })]);
    got = await run("codex-reply", { threadId, prompt: "again" });
    assert.equal(got.data.code, code);
    assert.match(got.data.message, /preToolUse \(matcher "Bash", modified\)/u);
    decide(later);
    for (const [name, args, last] of [
      ["codex-reply", { prompt: "again" }, "turn/start"], ["codex-review", { target }, "review/start"],
    ]) {
      got = await run(name, { threadId, ...args });
      assert.equal(got.isError, false, JSON.stringify(got.data));
      assert.deepEqual(got.requests["thread/resume"][0].config, config(later));
      assert.deepEqual(steps(got), ["thread/resume", "hooks/list", last]);
    }
    got = await run("codex-reply", { threadId: "thread-1", prompt: "again" });
    assert.equal(Object.hasOwn(got.requests["thread/resume"][0], "config"), false);
    assert.equal(got.requests["hooks/list"].length, 0);
    for (const [name, args] of [["codex-thread-fork", {}], ["codex-review", { target, delivery: "detached" }]]) {
      got = await run(name, { threadId, ...args });
      assert.equal(got.data.code, code, name);
      for (const method of ["thread/fork", "thread/resume"]) assert.equal(got.requests[method].length, 0);
    }

    // Together with the other settings.
    decide(decisions);
    const layers = [{ name: { type: "project" }, version: "1", config: { mcp_servers: { near: { command: "near" } } } }];
    const mcp_servers = { near: { command: "near", enabled: false } };
    const both = { hooks: { list: [hook()] }, config: { config: {}, layers } };
    override(both);
    got = await codex({ ...on, ephemeral: true, project_mcp_servers: false, allow_subagents: true });
    assert.equal(got.data.content, "APP_SERVER_OK", JSON.stringify(got.data));
    assert.deepEqual(got.data.session.projectHooks, [active]);
    assert.deepEqual(got.requests["thread/start"][0].config, {
      model_reasoning_effort: "high", ...config(), mcp_servers,
      features: { hooks: true, multi_agent: true }, agents: { enabled: true },
    });
    assert.equal(fs.existsSync(restrictionPath(got.data.threadId)), false);
    got = await codex({ ...on, project_mcp_servers: false });
    const bothId = got.data.threadId;
    assert.equal(JSON.parse(fs.readFileSync(restrictionPath(bothId), "utf8")).serversOff, true);
    got = await run("codex-reply", { threadId: bothId, prompt: "again" });
    assert.deepEqual(got.requests["thread/resume"][0].config, { ...config(), mcp_servers });

    // A thread that allows subagents stays loaded with the decisions of its start.
    declare([hook()]);
    const stays = (await codex({ ...on, allow_subagents: true })).data.threadId;
    assert.equal((await run("codex-reply", { threadId: stays, prompt: "again" })).isError, false);
    for (const changed of [{ [bash]: { trusted_hash: "sha256:one", enabled: false } }, { [bash]: { trusted_hash: "sha256:other" } }, {}]) {
      decide(changed);
      got = await run("codex-reply", { threadId: stays, prompt: "again" });
      assert.equal(got.data.code, code);
      assert.match(got.data.message, /still loaded.*preToolUse \(matcher "Bash", trusted\).*\/hooks in Codex/u);
      assert.equal(got.requests["turn/start"].length, 0);
    }

    // Its reviews and subagents read the hook files again, so changed files count too.
    const folder = `${stubDir}/declaring/.codex`;
    fs.mkdirSync(folder, { recursive: true });
    fs.writeFileSync(`${folder}/hooks.json`, "one");
    const declared = [
      hook({ key: `${folder}/hooks.json:stop:0:0`, sourcePath: `${folder}/hooks.json` }),
      hook({ key: `${folder}/hooks.json:stop:1:0`, sourcePath: `${folder}/hooks.json` }),
    ];
    const turnedOff = { trusted_hash: "sha256:one", enabled: false };
    decide({ [declared[0].key]: { trusted_hash: "sha256:one" }, [declared[1].key]: turnedOff });
    declare(declared);
    const reads = (await codex({ ...on, allow_subagents: true })).data.threadId;
    // Withdrawing the approval of a hook that is off changes nothing.
    decide({ [declared[0].key]: { trusted_hash: "sha256:one" }, [declared[1].key]: { enabled: false } });
    const calls = [["codex-reply", { prompt: "again" }], ["codex-review", { target }]];
    for (const [name, content] of [["hooks.json", "two"], ["config.toml", "new"]]) {
      const before = fs.existsSync(`${folder}/${name}`) ? fs.readFileSync(`${folder}/${name}`) : undefined;
      fs.writeFileSync(`${folder}/${name}`, content);
      for (const [tool, args] of calls) {
        got = await run(tool, { threadId: reads, ...args });
        assert.equal(got.data.code, code);
        assert.match(got.data.message, /still loaded.*hook files, with preToolUse \(matcher "Bash", trusted\).*\/hooks in Codex/u);
        assert.deepEqual(steps(got), ["thread/resume", "hooks/list"]);
      }
      if (before) fs.writeFileSync(`${folder}/${name}`, before); else fs.rmSync(`${folder}/${name}`);
      for (const [tool, args] of calls) {
        got = await run(tool, { threadId: reads, ...args });
        assert.equal(got.isError, false, JSON.stringify(got.data));
      }
    }
    // Codex takes every spelling of a thread's UUID, and they all mean one thread.
    const uuid = "01a2beb3-3c17-7bb3-bb04-2240b7c76d4f";
    override({ hooks: { list: declared }, threadId: uuid });
    assert.equal((await codex({ ...on, allow_subagents: true })).data.threadId, uuid);
    const spellings = [uuid.toUpperCase(), uuid, `urn:uuid:${uuid}`, `{${uuid}}`, uuid.replaceAll("-", "")];
    for (const content of ["one", "two"]) {
      fs.writeFileSync(`${folder}/hooks.json`, content);
      for (const threadId of spellings) {
        got = await run("codex-reply", { threadId, prompt: "again" });
        assert.equal(got.requests["thread/resume"][0].threadId, uuid);
        if (content === "one") assert.equal(got.data.threadId, uuid, JSON.stringify(got.data));
        else assert.match(got.data.message, /still loaded.*hook files/u);
      }
    }
    assert.equal(unsubscribesNow(uuid), 0);
    declare(declared);
    // A thread that is loaded again reads the files itself. After a failed turn Codex
    // does not load it again.
    const reloads = (await codex(on)).data.threadId;
    assert.ok(await waitFor(() => unsubscribesNow(reloads) === 1));
    fs.writeFileSync(`${folder}/hooks.json`, "three");
    override({ hooks: { list: declared }, resumed: { status: { type: "systemError" } } });
    got = await run("codex-review", { threadId: reloads, target });
    assert.match(got.data.message, /still loaded.*hook files/u);
    declare(declared);
    assert.equal((await run("codex-review", { threadId: reloads, target })).isError, false);
    decide(decisions);
    declare([hook()]);

    // An active goal would continue as soon as the thread is loaded, so it waits
    // until the call is accepted.
    const goal = (args) => run("codex-goal-set", { threadId, ...args });
    const goalStatus = async () => (await run("codex-goal-get", { threadId })).data.goal?.status;
    const settled = async (status) => {
      for (let attempt = 0; attempt < 50 && await goalStatus() !== status; attempt += 1) await sleep(10);
      assert.equal(await goalStatus(), status);
    };
    const waits = ["thread/goal/set paused", "thread/resume", "hooks/list"];
    got = await goal({ objective: "ship", status: "active" });
    assert.equal(got.data.goal?.status, "active", JSON.stringify(got.data));
    for (const [name, args, last] of [
      ["codex-reply", { prompt: "again" }, ["turn/start"]],
      ["codex-reply", { prompt: "again", goal: "sail" }, ["thread/goal/set", "turn/start"]],
      ["codex-review", { target }, ["review/start"]],
    ]) {
      got = await run(name, { threadId, ...args });
      assert.equal(got.isError, false, JSON.stringify(got.data));
      assert.deepEqual(steps(got).slice(0, 3 + last.length), [...waits, ...last]);
      await settled("active");
    }
    got = await goal({ objective: "sail on" });
    assert.deepEqual(steps(got), [...waits, "thread/goal/set active"]);
    got = await run("codex-thread-read", { threadId, includeTurns: true });
    assert.equal(got.isError, false, JSON.stringify(got.data));
    await settled("active");
    // After a refusal the user's next decision counts at once.
    declare([hook({ currentHash: "sha256:new" })]);
    got = await goal({ objective: "sail" });
    assert.equal(got.data.code, code);
    assert.match(got.data.message, /goal was paused/u);
    assert.deepEqual(steps(got), waits);
    decide(later);
    assert.equal((await goal({ status: "active" })).data.goal?.status, "active");
    for (const [name, args] of [["codex-review", { target }], ["codex-thread-read", { includeTurns: true }]]) {
      declare([hook({ currentHash: "sha256:newer" })]);
      got = await run(name, { threadId, ...args });
      assert.equal(got.data.code, code, name);
      assert.match(got.data.message, /goal was paused/u);
      assert.deepEqual(steps(got), waits);
      declare([hook({ currentHash: "sha256:new" })]);
      assert.equal((await goal({ status: "active" })).data.goal?.status, "active");
    }
    // An active goal keeps the thread loaded, so the call after a new decision is
    // refused, and the one after that loads the thread with it.
    decide(decisions);
    declare([hook()]);
    got = await run("codex-reply", { threadId, prompt: "again" });
    assert.match(got.data.message, /still loaded.*try again/u);
    assert.equal((await goal({ status: "active" })).data.goal?.status, "active");
    override({ hooks: { list: [hook()] }, turnError: true });
    got = await run("codex-reply", { threadId, prompt: "again" });
    assert.match(got.data.message, /turn refused.*goal was paused/u);
    await settled("paused");
    // Codex can report an error after it has loaded the thread.
    for (const [name, args] of [["codex-reply", { prompt: "again" }], ["codex-thread-read", { includeTurns: true }]]) {
      declare([hook()]);
      await goal({ status: "active" });
      override({ hooks: { list: [hook()] }, threadError: "the thread is archived" });
      got = await run(name, { threadId, ...args });
      assert.match(got.data.message, /is archived.*goal was paused/u);
      declare([hook()]);
      await settled("paused");
    }
    // A goal that cannot be read must not continue in the thread either.
    override({ hooks: { list: [hook()] }, goalsDisabled: true });
    got = await run("codex-reply", { threadId, prompt: "again" });
    assert.equal(got.isError, false, JSON.stringify(got.data));
    assert.deepEqual(got.requests["thread/resume"][0].config, { ...config(), features: { hooks: true, goals: false } });
    declare([hook()]);
    await goal({ status: "active" });
    got = await run("codex-reply", { threadId, prompt: "again", goal: "" });
    assert.deepEqual(steps(got), [...waits, "thread/goal/clear", "turn/start"]);
    assert.equal(await goalStatus(), undefined);

    // A hook that does not run as approved starts no turn, and neither does silence.
    const dropped = (text) => ({ list: [hook()], warnings: [text] });
    const untrusted = hook({ key: `${file}:pre_tool_use:7:0`, matcher: "Edit|Write" });
    const refusals = [
      [{ list: [hook(), untrusted] },
        [active, { event: "preToolUse", matcher: "Edit|Write", active: false }], /preToolUse \(matcher "Edit\|Write", untrusted\)/u],
      [{ list: [hook({ currentHash: "sha256:changed" })] }, [{ ...active, active: false }], /preToolUse \(matcher "Bash", modified\)/u],
      [{ list: [{ ...untrusted, matcher: null, eventName: "stop", trustStatus: "newStatus" }] },
        [{ event: "stop", matcher: null, active: false }], /stop \(no matcher, newStatus\)/u],
      [{ list: [] }, [], /found none/u],
      [{ list: [hook({ source: "user" })] }, [], /found none/u],
      [dropped(`invalid matcher "(" in ${file}: PRIVATE-WORDS`), [active], /could not load every hook/u],
      [dropped(`failed to parse hooks config ${file}: PRIVATE-WORDS`), [active], /could not load every hook/u],
      [dropped(`skipping prompt hook in ${file}: prompt hooks are not supported yet`), [active], /could not load every hook/u],
      [undefined, null, /did not report them/u],
      [{ oversized: true }, null, /did not report them/u],
      ...[{}, { data: [] }, { data: [{ hooks: null }] }, ...[{ enabled: 1 }, { trustStatus: null }, { eventName: 1 }, { key: null }, { currentHash: null }]
        .map((broken) => ({ data: [{ hooks: [hook({ enabled: true, trustStatus: "trusted", ...broken })] }] }))]
        .map((answer) => [{ answer }, null, /did not report them/u]),
    ];
    await goal({ objective: "ship", status: "active" });
    for (const [hooks, projectHooks, message] of refusals) {
      override(hooks ? { hooks } : { hooksError: true });
      for (const args of [on, { ...on, ephemeral: true, allow_subagents: true }]) {
        got = await codex(args);
        assert.equal(got.data?.code, code, JSON.stringify([hooks, got.data]));
        assert.match(got.data.message, message);
        assert.match(got.data.message, /\/hooks in Codex/u);
        assert.doesNotMatch(got.data.message, /PRIVATE-WORDS/u);
        assert.deepEqual(got.data.session.projectHooks, projectHooks);
        assert.equal(got.data.modelSettings.reportedBy, "thread_start");
        assert.equal(got.requests["turn/start"].length, 0);
        assert.ok(await waitFor(() => unsubscribesNow(got.data.session.id) === 1), "thread stays subscribed");
      }
      got = await run("codex-reply", { threadId, prompt: "again" });
      assert.equal(got.data.code, code);
      assert.match(got.data.message, message);
      assert.match(got.data.message, /goal was paused/u);
      assert.deepEqual(steps(got), waits);
      // Making the goal active would start work too, at the first try and at the next.
      for (let attempt = 0; attempt < 2; attempt += 1) {
        got = await goal({ status: "active" });
        assert.equal(got.data.code, code);
        assert.deepEqual(steps(got), ["thread/resume", "hooks/list"]);
      }
      declare([hook()]);
      got = await goal({ status: "active" });
      assert.equal(got.data.goal?.status, "active", JSON.stringify([hooks, got.data]));
    }
    declare(Array.from({ length: 7 }, () => untrusted));
    got = await codex(on);
    assert.match(got.data.message, /, 2 more in the current form/u);
    assert.equal(got.data.session.projectHooks.length, 7);

    // Decisions that cannot be read are no approval, and are never quoted.
    declare([hook()]);
    fs.writeFileSync(`${sourceHome}/config.toml`, 'unrelated = "PRIVATE-WORDS');
    for (const [name, args] of [["codex", { ...initialArgs(), ...on }], ["codex-reply", { threadId, prompt: "again" }]]) {
      got = await run(name, args);
      assert.equal(got.data.code, code, name);
      assert.doesNotMatch(got.data.message, /PRIVATE-WORDS|goal was paused/u);
      for (const method of ["thread/start", "thread/resume"]) assert.equal(got.requests[method].length, 0);
    }
    for (const state of ["", "hooks = 1", "[hooks]\nstate = 1"]) {
      fs.writeFileSync(`${sourceHome}/config.toml`, state);
      got = await codex(on);
      assert.equal(got.data.code, code);
      assert.deepEqual(got.requests["thread/start"][0].config.hooks, { state: {} });
    }
    decide(decisions);

    // An unreadable record never means "no setting".
    const record = { version: 2, threadId: "thread-elsewhere", cwd, serversOff: false, hooks: true };
    const store = (value) => fs.writeFileSync(restrictionPath(record.threadId), JSON.stringify({ ...record, ...value }));
    store({});
    got = await run("codex-reply", { threadId: record.threadId, prompt: "again" });
    assert.deepEqual(got.requests["thread/resume"][0].config, config());
    for (const broken of [{ version: 1 }, { version: 3 }, { hooks: false }, { hooks: "x" }, { serversOff: 1 }]) {
      store(broken);
      for (const [name, args] of [["codex-reply", { prompt: "again" }], ["codex-goal-set", { status: "active" }]]) {
        got = await run(name, { threadId: record.threadId, ...args });
        assert.equal(got.isError, true, JSON.stringify([name, broken]));
        assert.deepEqual(steps(got), []);
      }
    }
    // The older record always means the project's servers.
    override(both);
    store({ version: 1, hooks: undefined });
    got = await run("codex-reply", { threadId: record.threadId, prompt: "again" });
    assert.deepEqual(got.requests["thread/resume"][0].config, { mcp_servers });
    declare([hook()]);
    fs.chmodSync(`${durableRoot}/thread-restrictions`, 0o500);
    got = await codex(on);
    fs.chmodSync(`${durableRoot}/thread-restrictions`, 0o700);
    assert.equal(got.data.code, code);
    assert.equal(got.requests["turn/start"].length, 0);

    // Jobs report the hooks from their start answer to their result.
    const started = await run("codex-start", { ...initialArgs(), ...on });
    const { jobId } = started.data;
    assert.deepEqual(started.data.session.projectHooks, [active]);
    let status = (await run("codex-status", { jobId, cursor: 0, wait_ms: 0 })).data;
    while (status.state === "running") {
      status = (await run("codex-status", { jobId, cursor: status.cursor, wait_ms: 500 })).data;
    }
    assert.equal(status.state, "completed");
    assert.deepEqual(status.session.projectHooks, [active]);
    for (const name of ["codex-result", "codex-commentary"]) {
      assert.deepEqual((await run(name, { jobId })).data.session.projectHooks, [active]);
    }
    declare([hook({ currentHash: "sha256:changed" })]);
    const refused = await run("codex-start", { ...initialArgs(), ...on });
    assert.equal(refused.data.code, code);
    for (const [name, args] of [["codex-status", { cursor: 0 }], ["codex-result", {}]]) {
      got = await run(name, { jobId: refused.data.jobId, ...args });
      assert.equal(got.data.code, code);
      assert.deepEqual(got.data.session.projectHooks, [{ ...active, active: false }]);
    }

    // A goal change without an answer keeps the thread's row and lease.
    declare([hook()]);
    const lost = (await codex(on)).data.threadId;
    await run("codex-goal-set", { threadId: lost, objective: "ship", status: "active" });
    override({ hooks: { list: [hook()] }, goalExit: "active" });
    got = await run("codex-thread-read", { threadId: lost, includeTurns: true });
    assert.equal(got.data.code, "codex_outcome_unknown", JSON.stringify(got.data));
    const rows = (await run("codex-peek", {})).data.turns.filter((row) => row.threadId === lost);
    assert.deepEqual(rows.map((row) => row.state), ["outcome_unknown"]);
    data.done = true;
  } else if (scenario === "restricted-start") {
    await mcpInitialize();
    data.call = await call("codex", { ...initialArgs("hello"), project_mcp_servers: false });
  } else if (scenario === "effort-default") {
    await mcpInitialize();
    const { model, model_reasoning_effort, ...unpinned } = initialArgs("hello");
    data.call = await call("codex", unpinned);
  } else if (scenario === "job-idle") {
    await mcpInitialize();
    data.started = await call("codex-start", initialArgs("idle background"));
    const jobId = data.started.result?.structuredContent?.jobId;
    let cursor = 0;
    for (let attempt = 0; attempt < 10; attempt += 1) {
      data.status = await call("codex-status", { jobId, cursor, wait_ms: 1000 });
      const state = data.status.result?.structuredContent?.state;
      cursor = data.status.result?.structuredContent?.cursor ?? cursor;
      if (state && state !== "running" && state !== "starting") break;
    }
    data.result = await call("codex-result", { jobId, offset: 0 });
  } else if (scenario.startsWith("progress-")) {
    await mcpInitialize();
    data.call = await request("tools/call", {
      name: "codex",
      arguments: initialArgs("hello"),
      _meta: { progressToken: "codex-progress" },
    });
  } else {
    await mcpInitialize();
    data.call = await call("codex", initialArgs("hello"));
  }
} catch (error) {
  driverError = error.stack || String(error);
}

await sleep(100);
child.stdin.end();
const closeInfo = await Promise.race([
  new Promise((resolve) => child.once("close", (code, signal) => resolve({ code, signal }))),
  sleep(5000).then(() => {
    try { process.kill(-child.pid, "SIGTERM"); } catch {}
    return { code: null, signal: "timeout" };
  }),
]);
if (closeInfo.signal === "timeout") {
  await sleep(150);
  try { process.kill(-child.pid, "SIGKILL"); } catch {}
  await sleep(50);
}

function readJsonl(file) {
  if (!fs.existsSync(file)) return [];
  return fs.readFileSync(file, "utf8").split("\n").filter(Boolean).map((line) => {
    try { return JSON.parse(line); } catch { return { raw: line }; }
  });
}
process.stdout.write(`${JSON.stringify({
  scenario,
  serverDir,
  durableRoot,
  driverError,
  closeInfo,
  frames,
  rawLines,
  data,
  appRequests: readJsonl(`${stubDir}/app-stdin.jsonl`),
  appSpawns: readJsonl(`${stubDir}/app-spawns.jsonl`),
  appTimeline: readJsonl(`${stubDir}/app-timeline.jsonl`),
  stderr,
  parseTail: parseBuffer,
})}\n`, () => process.exit(0));
EOF
}

test_codex_http_case() {
  local label="$1" scenario="$2"
  local tmpdir output_file status

  echo "--- $label ---"
  tmpdir=$(mktemp -d)
  output_file="$tmpdir/output.txt"
  mkdir -p "$tmpdir/real-codex-home" "$tmpdir/state" \
    "$tmpdir/project-a" "$tmpdir/project-b"
  printf '%s' '{"token":"stub"}' > "$tmpdir/real-codex-home/auth.json"
  printf '%s' '{}' > "$tmpdir/real-codex-home/models_cache.json"
  printf '%s' 'not a directory' > "$tmpdir/project-file"
  ln -s "$tmpdir/project-a" "$tmpdir/project-link"
  write_codex_app_server_stub "$tmpdir"

  set +e
  MCP_AGENTS_TEST_HTTP_DIR="$tmpdir" \
    "$TIMEOUT_CMD" 20 node --input-type=module - \
      "$scenario" "$(pwd)" >"$output_file" 2>&1 <<'EOF'
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import {
  appendFileSync, copyFileSync, mkdirSync, readFileSync, readdirSync, realpathSync, symlinkSync, writeFileSync,
} from "node:fs";
import { createServer, request as httpRequest } from "node:http";
import { spawn, spawnSync } from "node:child_process";
import { Client, StreamableHTTPClientTransport } from "@modelcontextprotocol/client";
import { parse as parseToml } from "smol-toml";

const [scenario, serverDir] = process.argv.slice(2);
const testDir = process.env.MCP_AGENTS_TEST_HTTP_DIR;
if (scenario === "pool") {
  writeFileSync(`${testDir}/real-codex-home/config.toml`, [
    `[projects.${JSON.stringify(`${testDir}/project-a`)}]`,
    'trust_level = "trusted"',
    `[projects.${JSON.stringify(`${testDir}/project-b`)}]`,
    'trust_level = "untrusted"',
  ].join("\n"));
}
if (scenario === "forward-headers") {
  writeFileSync(`${testDir}/real-codex-home/config.toml`, [
    'model_provider = "example"',
    "[model_providers.example]",
    'base_url = "http://127.0.0.1:9/v1"',
    'env_key = "EXAMPLE_PROVIDER_KEY"',
    'env_http_headers = { "X-Example-Tenant" = "EXAMPLE_TENANT" }',
    'http_headers = { X-Example-Fixed = "fixed" }',
  ].join("\n"));
}
const rollout = scenario === "rollout";
const tokenFile = rollout
  ? `${testDir}/state/mcp-agents/http/bearer-token`
  : `${testDir}/bearer-token`;
const env = {
  ...process.env,
  PATH: `${testDir}:${process.env.PATH}`,
  CODEX_HOME: `${testDir}/real-codex-home`,
  XDG_STATE_HOME: `${testDir}/state`,
};
const port = await new Promise((resolve, reject) => {
  const probe = createServer();
  probe.once("error", reject);
  probe.listen(0, "127.0.0.1", () => {
    const address = probe.address();
    probe.close((error) => error ? reject(error) : resolve(address.port));
  });
});

const child = spawn(process.execPath, [
  "server.js",
  "--provider", "codex",
  "--transport", "http",
  "--http-port", String(port),
  ...(rollout ? ["--http-supervisor"] : ["--http-token-file", tokenFile]),
  ...(scenario === "daybreak" ? ["--codex-daybreak"] : []),
  "--http-runtime-idle-timeout", rollout ? "0" : scenario === "pool" ? "10" : "0.15",
  "--codex-state-root", `${testDir}/state/mcp-agents/codex`,
  ...(scenario === "foreground-question" || rollout ? ["--approval_policy", "on-request"] : []),
  ...(scenario.startsWith("forward-headers")
    ? ["--forward-headers", "X-Example-*,x-trace-id"] : []),
], {
  cwd: serverDir,
  // Keep the daemon in timeout's process group if the driver gets stuck.
  stdio: ["pipe", "pipe", "pipe"],
  env: {
    ...env,
    MCP_STUB_APP_CAPTURE_DIR: testDir,
    MCP_STUB_APP_MODE: ["active", "active-request", "shutdown-active"].includes(scenario)
      ? "park"
      : scenario === "post-terminal-grace" ? "delayed"
      : scenario === "uncertain-eviction" ? "die-first"
      : scenario === "daybreak" ? "daybreak-http"
      : scenario === "foreground-question" || rollout ? "question" : "normal",
    MCP_STUB_APP_WORKSPACE: `${testDir}/project-a`,
    MCP_STUB_CODEX_VERSION: scenario === "daybreak" ? "codex-cli 0.179.0" : "codex-cli 0.177.1",
  },
});
appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${child.pid}\n`);
child.stdout.resume();
let stderr = "";
child.stderr.setEncoding("utf8");
child.stderr.on("data", (chunk) => { stderr += chunk; });

const ready = new Promise((resolve, reject) => {
  const timer = setTimeout(
    () => reject(new Error(`Codex HTTP daemon did not become ready: ${stderr}`)),
    5_000,
  );
  const inspect = () => {
    if (!stderr.includes("HTTP MCP listening")) return;
    clearTimeout(timer);
    child.stderr.off("data", inspect);
    resolve();
  };
  child.stderr.on("data", inspect);
  child.once("exit", (code, signal) => {
    clearTimeout(timer);
    reject(new Error(
      `Codex HTTP daemon exited before ready: code=${code} signal=${signal} stderr=${stderr}`,
    ));
  });
});

const rawRequest = (projectRoot, token) => new Promise((resolve, reject) => {
  const headers = {
    Authorization: `Bearer ${token ?? readFileSync(tokenFile, "utf8").trim()}`,
    "Content-Type": "application/json",
  };
  if (projectRoot !== undefined) {
    headers["X-Mcp-Agents-Project-Root"] = projectRoot;
  }
  const req = httpRequest({
    host: "127.0.0.1",
    port,
    path: "/mcp",
    method: "POST",
    headers,
  }, (response) => {
    response.resume();
    response.once("end", () => resolve(response.statusCode));
  });
  req.once("error", reject);
  req.end("{}");
});

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const waitFor = async (predicate, timeoutMs = 3_000) => {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await predicate()) return true;
    await sleep(20);
  }
  return false;
};
const readJsonl = (path) => {
  try {
    return readFileSync(path, "utf8").split("\n").filter(Boolean).map(JSON.parse);
  } catch {
    return [];
  }
};
const reapCount = () =>
  (stderr.match(/reaped idle Codex runtime/gu) ?? []).length;
const countProjectRuntimes = () => {
  try {
    const projects = `${testDir}/state/mcp-agents/codex/projects`;
    return readdirSync(projects).reduce((count, project) => {
      const bridges = `${projects}/${project}/v1/bridges`;
      try { return count + readdirSync(bridges).length; } catch { return count; }
    }, 0);
  } catch {
    return 0;
  }
};
const openClient = async (projectRoot, era = "modern", { elicit = false, headers = {} } = {}) => {
  const versionNegotiation = era === "modern"
    ? { mode: { pin: "2026-07-28" } }
    : { mode: "legacy" };
  const client = new Client(
    { name: `codex-http-${era}-test`, version: "0.0.0" },
    {
      versionNegotiation,
      ...(elicit ? {
        capabilities: { elicitation: { form: {} } },
        inputRequired: { autoFulfill: true, maxRounds: 8 },
      } : {}),
    },
  );
  if (elicit) {
    client.setRequestHandler("elicitation/create", async () => ({
      action: "accept",
      content: { choice: "Ship" },
    }));
  }
  const transport = new StreamableHTTPClientTransport(
    new URL(`http://127.0.0.1:${port}/mcp`),
    {
      requestInit: {
        // An array of pairs may repeat a name; fetch joins the values.
        headers: [
          ["Authorization", `Bearer ${readFileSync(tokenFile, "utf8").trim()}`],
          ["X-Mcp-Agents-Project-Root", projectRoot],
          ...(Array.isArray(headers) ? headers : Object.entries(headers)),
        ],
      },
    },
  );
  await client.connect(transport);
  return client;
};
const initialArgs = (cwd, prompt = "hello") => ({
  prompt,
  cwd,
  sandbox: "read-only",
  model: "gpt-6.3-astra",
  model_reasoning_effort: "high",
});
const assertToolText = (result, expected) => {
  if (result.content?.[0]?.text !== expected) {
    throw new Error(`expected ${expected}, got ${JSON.stringify(result)}`);
  }
};

const stop = async () => {
  if (child.exitCode !== null || child.signalCode !== null) return;
  child.kill("SIGTERM");
  await Promise.race([
    new Promise((resolve) => child.once("exit", resolve)),
    new Promise((resolve) => setTimeout(resolve, 2_000)),
  ]);
  child.kill("SIGKILL");
};

const control = (command, dir = serverDir, expectedError) => {
  const { status, error, stdout, stderr } = spawnSync(process.execPath, [
    `${dir}/server.js`, command, "--http-port", String(port),
  ], {
    env,
    encoding: "utf8",
    timeout: 5_000,
  });
  if (error) throw error;
  if (expectedError) {
    assert.ok(status > 0, `expected ${command} to fail: ${stdout} ${stderr}`);
    assert.match(stderr, expectedError);
    assert.equal(stdout, "");
    return;
  }
  assert.equal(status, 0, stderr);
  return JSON.parse(stdout);
};

try {
  await ready;
  if (rollout) {
    const pkg = JSON.parse(readFileSync(`${serverDir}/package.json`, "utf8"));
    const install = (version, fault) => {
      const dir = `${testDir}/package-${version}`;
      mkdirSync(dir);
      symlinkSync(`${serverDir}/node_modules`, `${dir}/node_modules`, "dir");
      writeFileSync(`${dir}/package.json`, JSON.stringify({ ...pkg, version }));
      copyFileSync(`${serverDir}/http-supervisor.js`, `${dir}/http-supervisor.js`);
      copyFileSync(`${serverDir}/server.js`, `${dir}/server.js`);
      if (fault) {
        const source = readFileSync(`${dir}/server.js`, "utf8");
        const broken = {
          exit: source.replace("\n", "\nif (process.send) process.exit(77);\n"),
          handshake: source.replace('{ name: "mcp-agents", version: VERSION }',
            '{ name: "mcp-agents", version: "0.0.0" }'),
          incompatible: source.replace(/MINIMUM_CODEX_VERSION = "[^"]+"/, 'MINIMUM_CODEX_VERSION = "999.0.0"'),
        }[fault];
        assert.ok(broken !== source, "could not inject the worker failure");
        writeFileSync(`${dir}/server.js`, broken);
      }
      return dir;
    };
    const status = () => control("http-rollout-status");
    const a = `${testDir}/project-a`;
    const b = `${testDir}/project-b`;
    assert.equal(status().version, pkg.version);
    assert.equal(await rawRequest(b, "wrong-token"), 401);
    assert.equal(await rawRequest("relative"), 400);
    mkdirSync(`${testDir}/project-λ`);
    symlinkSync(`${testDir}/project-λ`, `${testDir}/ascii-link`, "dir");
    assert.equal(await rawRequest(`${testDir}/ascii-link`), 400);

    // A native question keeps the job active until we explicitly release it.
    const starter = await openClient(a);
    const started = await starter.callTool({ name: "codex-start", arguments: initialArgs(a) });
    const jobId = started.structuredContent?.jobId;
    assert.ok(jobId, JSON.stringify(started));
    await starter.close();
    const next = "99.1.0";
    const target = install(next);
    const switched = control("http-rollout", target);
    assert.equal(switched.version, next);
    assert.equal(switched.draining.length, 1);
    assert.equal(switched.draining[0].version, pkg.version);
    assert.equal(switched.draining[0].projects, 1);

    const observer = await openClient(`${testDir}/project-link`, "legacy");
    assert.equal(observer.getServerVersion().version, pkg.version);
    const question = await observer.callTool({ name: "codex-interactions", arguments: { jobId } });
    const interactionId = question.structuredContent?.interactions?.[0]?.interactionId;
    assert.ok(interactionId, JSON.stringify(question));
    const other = await openClient(b, "modern", { elicit: true });
    assert.equal(other.getServerVersion().version, next);
    assertToolText(await other.callTool({ name: "codex", arguments: initialArgs(b) }), "INTERACTION_OK");
    // Reissuing the same rollout must keep B's idle App Server alive.
    assert.deepEqual(control("http-rollout", target), switched);
    const resolved = await observer.callTool({
      name: "codex-interaction-resolve",
      arguments: { interactionId, answers: [{ questionId: "choice", answers: ["Ship"] }] },
    });
    assert.ok(resolved.structuredContent?.resolved, JSON.stringify(resolved));
    assert.ok(await waitFor(async () => {
      const reply = await observer.callTool({
        name: "codex-status", arguments: { jobId, cursor: 0, wait_ms: 0 },
      });
      return reply.structuredContent?.state === "completed";
    }), "old job never completed");
    await observer.close();

    // A failed update must preserve both the current worker and the unread result.
    for (const [version, fault] of [["99.2.0", "exit"], ["99.3.0", "handshake"], ["99.4.0", "incompatible"]]) {
      control("http-rollout", install(version, fault), /readiness/i);
      assert.deepEqual(status(), switched);
    }
    assertToolText(await other.callTool({ name: "ping", arguments: {} }), "pong");
    await other.close();
    // Lose the default worker. Even after A's result is read and becomes
    // evictable, A must keep serving requests until a replacement is ready.
    const spawns = readJsonl(`${testDir}/app-spawns.jsonl`);
    assert.equal(spawns.length, 2);
    assert.notEqual(spawns[1].ppid, child.pid);
    process.kill(spawns[1].ppid, "SIGTERM");
    assert.ok(await waitFor(() => stderr.includes("HTTP worker exited unexpectedly (" + next + ")")));
    assert.throws(() => process.kill(spawns[1].pid, 0), { code: "ESRCH" });
    control("http-rollout-status", serverDir, /No ready worker.*still serves 1 project/);
    const reader = await openClient(a, "legacy");
    assert.equal(reader.getServerVersion().version, pkg.version);
    const read = await reader.callTool({ name: "codex-result", arguments: { jobId, offset: 0 } });
    assertToolText(read, "INTERACTION_OK");
    assert.equal(read.structuredContent.done, true);
    await reader.close();
    await sleep(900);
    const survivor = await openClient(a);
    assert.equal(survivor.getServerVersion().version, pkg.version);
    await survivor.close();
    assert.equal(control("http-rollout", target).version, next);
    assert.ok(await waitFor(() => status().draining.length === 0, 5_000), "old worker failed to drain");
    const reconnected = await openClient(a, "modern", { elicit: true });
    assert.equal(reconnected.getServerVersion().version, next);
    assertToolText(await reconnected.callTool({ name: "codex", arguments: initialArgs(a) }), "INTERACTION_OK");
    await reconnected.close();
    const calls = readJsonl(`${testDir}/app-stdin.jsonl`);
    assert.equal(calls.filter(({ method }) => method === "turn/start").length, 3);
    assert.equal(calls.filter(({ method }) => method === "turn/interrupt").length, 0);
    const current = readJsonl(`${testDir}/app-spawns.jsonl`)[2];
    assert.throws(() => process.kill(spawns[0].pid, 0), { code: "ESRCH" });
    process.kill(current.pid, 0);

    // Signal only the supervisor. It must take its workers and App Servers with it.
    child.kill("SIGTERM");
    assert.ok(await waitFor(() => child.exitCode !== null), stderr);
    assert.ok([0, 143].includes(child.exitCode), stderr);
    assert.throws(() => process.kill(current.pid, 0), { code: "ESRCH" });
    control("http-rollout-status", serverDir, /cannot reach the HTTP supervisor/i);
  } else if (scenario === "daybreak") {
    const cwd = `${testDir}/project-a`;
    const client = await openClient(cwd);
    try {
      const call = (path) => client.callTool({
        name: "codex-daybreak", arguments: { cwd: path, prompt: "hello" },
      });
      const outside = await call(`${testDir}/project-b`);
      assert.equal(outside.structuredContent?.code, "codex_workspace_outside_project");
      for (let i = 0; i < 2; i++) assertToolText(await call(cwd), "APP_SERVER_OK");
      const calls = readJsonl(`${testDir}/app-stdin.jsonl`);
      assert.equal(calls.filter(({ method }) => method === "model/list").length, 2);
      assert.deepEqual(calls.filter(({ method }) => method === "turn/start")
        .map(({ params }) => params.cyberAccessProgram), ["daybreakBlue", "daybreakBlue"]);
    } finally {
      await client.close();
    }
  } else if (scenario === "roots") {
    if (process.platform !== "win32") control("http-rollout", serverDir, /cannot reach the HTTP supervisor/i);
    const cases = [
      [undefined, "missing"],
      ["relative", "relative"],
      [`${testDir}/absent`, "nonexistent"],
      [`${testDir}/project-file`, "non-directory"],
    ];
    for (const [projectRoot, description] of cases) {
      const status = await rawRequest(projectRoot);
      if (status !== 400) {
        throw new Error(`${description} project root returned ${status}, expected 400`);
      }
    }
  } else if (scenario === "pool") {
    const [modern, legacy] = await Promise.all([
      openClient(`${testDir}/project-a`, "modern"),
      openClient(`${testDir}/project-link`, "legacy"),
    ]);
    try {
      assertToolText(
        await modern.callTool({ name: "ping", arguments: {} }),
        "pong",
      );
      assertToolText(
        await legacy.callTool({ name: "ping", arguments: {} }),
        "pong",
      );
      if (modern.getProtocolEra() !== "modern" || legacy.getProtocolEra() !== "legacy") {
        throw new Error("modern and legacy clients did not preserve independent MCP eras");
      }
      if (countProjectRuntimes() !== 1) {
        throw new Error(`same canonical root created ${countProjectRuntimes()} runtimes`);
      }
      assertToolText(await modern.callTool({
        name: "codex",
        arguments: initialArgs(`${testDir}/project-a`, "modern client"),
      }), "APP_SERVER_OK");
      assertToolText(await legacy.callTool({
        name: "codex",
        arguments: initialArgs(`${testDir}/project-a`, "legacy client"),
      }), "APP_SERVER_OK");
    } finally {
      await Promise.allSettled([modern.close(), legacy.close()]);
    }

    const isolated = await openClient(`${testDir}/project-b`);
    try {
      assertToolText(await isolated.callTool({
        name: "codex",
        arguments: initialArgs(`${testDir}/project-b`, "isolated project"),
      }), "APP_SERVER_OK");
    } finally {
      await isolated.close();
    }
    await waitFor(() => readJsonl(`${testDir}/app-spawns.jsonl`).length === 2);
    if (readJsonl(`${testDir}/app-spawns.jsonl`).length !== 2) {
      throw new Error("same-root requests did not share one child or projects were not isolated");
    }
    for (const captured of readJsonl(`${testDir}/app-spawns.jsonl`)) {
      const { projects } = parseToml(captured.config);
      if (Object.keys(projects ?? {}).length !== 2 ||
          projects[`${testDir}/project-a`]?.trust_level !== "trusted" ||
          projects[`${testDir}/project-b`]?.trust_level !== "untrusted") {
        throw new Error("each HTTP project runtime must inherit the complete trust registry");
      }
    }
    if (countProjectRuntimes() !== 2) {
      throw new Error(`expected two isolated runtimes, got ${countProjectRuntimes()}`);
    }
    const modernReadyCount = (stderr.match(/Codex MCP adapter ready \(era=modern/gu) ?? []).length;
    const legacyReadyCount = (stderr.match(/Codex MCP adapter ready \(era=legacy/gu) ?? []).length;
    if (modernReadyCount !== 2 || legacyReadyCount !== 1) {
      throw new Error(
        `adapter readiness was logged per request instead of per runtime/era: ` +
        `modern=${modernReadyCount} legacy=${legacyReadyCount}`,
      );
    }
    const { version } = JSON.parse(readFileSync(`${serverDir}/package.json`, "utf8"));
    if (!stderr.includes(`, mcp_agents=${version}, codex=0.177.1, app-server lazy, `)) {
      throw new Error("adapter readiness did not log the mcp-agents and codex versions");
    }
  } else if (scenario === "eviction") {
    const first = await openClient(`${testDir}/project-a`);
    assertToolText(await first.callTool({
      name: "codex",
      arguments: initialArgs(`${testDir}/project-a`, "first generation"),
    }), "APP_SERVER_OK");
    await first.close();
    if (!await waitFor(() => stderr.includes("reaped idle Codex runtime"))) {
      throw new Error(`runtime was not reaped after becoming idle: ${stderr}`);
    }
    if (countProjectRuntimes() !== 0) {
      throw new Error("reaped runtime left a live bridge directory");
    }
    const second = await openClient(`${testDir}/project-a`);
    try {
      assertToolText(await second.callTool({
        name: "codex",
        arguments: initialArgs(`${testDir}/project-a`, "second generation"),
      }), "APP_SERVER_OK");
    } finally {
      await second.close();
    }
    if (!await waitFor(() => readJsonl(`${testDir}/app-spawns.jsonl`).length === 2)) {
      throw new Error("request after eviction did not recreate the Codex runtime");
    }
  } else if (scenario === "foreground-question") {
    // Round one returns input_required, and its per-request transport closes
    // once that response is sent, aborting the request's signal. The preserved
    // turn has to survive that abort so round two can answer it.
    const client = await openClient(`${testDir}/project-a`, "modern", { elicit: true });
    try {
      assertToolText(await client.callTool({
        name: "codex",
        arguments: initialArgs(`${testDir}/project-a`, "foreground question"),
      }), "INTERACTION_OK");
    } finally {
      await client.close();
    }
    const interrupts = readJsonl(`${testDir}/app-stdin.jsonl`)
      .filter((message) => message.method === "turn/interrupt");
    if (interrupts.length !== 0) {
      throw new Error(`an HTTP input round interrupted its preserved turn: ${JSON.stringify(interrupts)}`);
    }
  } else if (scenario === "containment") {
    // The project-root header selects the runtime and its durable state, so
    // neither a new turn nor a reply may execute outside that root.
    const routedA = await openClient(`${testDir}/project-a`);
    try {
      const escaped = await routedA.callTool({
        name: "codex",
        arguments: initialArgs(`${testDir}/project-b`, "run elsewhere"),
      });
      if (escaped.structuredContent?.code !== "codex_workspace_outside_project") {
        throw new Error(`a turn ran outside its routed project root: ${JSON.stringify(escaped)}`);
      }
    } finally {
      await routedA.close();
    }
    const routedB = await openClient(`${testDir}/project-b`);
    try {
      const reply = await routedB.callTool({
        name: "codex-reply",
        arguments: { threadId: "thread-1", prompt: "reply elsewhere" },
      });
      if (reply.structuredContent?.code !== "codex_workspace_outside_project") {
        throw new Error(`a reply ran outside its routed project root: ${JSON.stringify(reply)}`);
      }
      // An active goal would make Codex start work in the thread, so goal-set
      // must refuse a thread outside the routed root before any goal change —
      // and before any resume could load it (checked with a non-loading read).
      const resumesBeforeGoal = readJsonl(`${testDir}/app-stdin.jsonl`)
        .filter((message) => message.method === "thread/resume").length;
      const readsBeforeGoal = readJsonl(`${testDir}/app-stdin.jsonl`)
        .filter((message) => message.method === "thread/read").length;
      const goal = await routedB.callTool({
        name: "codex-goal-set",
        arguments: { threadId: "thread-1", objective: "escape the root", status: "active" },
      });
      if (goal.structuredContent?.code !== "codex_workspace_outside_project") {
        throw new Error(`a goal was set outside its routed project root: ${JSON.stringify(goal)}`);
      }
      const afterGoal = readJsonl(`${testDir}/app-stdin.jsonl`);
      if (afterGoal.filter((message) => message.method === "thread/resume").length !==
          resumesBeforeGoal) {
        throw new Error("goal-set resumed an out-of-root thread before refusing it");
      }
      if (afterGoal.filter((message) => message.method === "thread/read").length !==
          readsBeforeGoal + 1) {
        throw new Error("goal-set did not check the thread workspace with thread/read first");
      }
      // A thread with stored settings names its workspace, so nothing touches it.
      const hash = (value) => createHash("sha256").update(value).digest("hex");
      const records = `${testDir}/state/mcp-agents/codex/projects/` +
        `${hash(realpathSync(`${testDir}/project-b`))}/v1/thread-restrictions`;
      writeFileSync(`${records}/${hash("thread9")}.json`, JSON.stringify({
        version: 2, threadId: "thread-9", cwd: `${testDir}/project-a`, serversOff: false, hooks: true,
      }));
      const stored = await routedB.callTool({
        name: "codex-reply",
        arguments: { threadId: "thread-9", prompt: "reply elsewhere" },
      });
      if (stored.structuredContent?.code !== "codex_workspace_outside_project" ||
          readJsonl(`${testDir}/app-stdin.jsonl`).some((message) => message.params?.threadId === "thread-9" &&
            message.method !== "thread/goal/get" && message.method !== "thread/unsubscribe")) {
        throw new Error(`a stored workspace outside the root was loaded: ${JSON.stringify(stored)}`);
      }
    } finally {
      await routedB.close();
    }
    const escapedGoals = readJsonl(`${testDir}/app-stdin.jsonl`)
      .filter((message) => message.method === "thread/goal/set" &&
        message.params?.objective === "escape the root");
    if (escapedGoals.length !== 0) {
      throw new Error(`an out-of-root goal reached App Server: ${JSON.stringify(escapedGoals)}`);
    }
    const turnStarts = readJsonl(`${testDir}/app-stdin.jsonl`)
      .filter((message) => message.method === "turn/start");
    if (turnStarts.length !== 0) {
      throw new Error(`an unconfined workspace reached turn/start: ${JSON.stringify(turnStarts)}`);
    }
  } else if (scenario === "uncertain-eviction") {
    // The first App Server child dies right after accepting turn/start, so the
    // turn's outcome is unknown. Stdio reclaimed that when the bridge exited;
    // the daemon must still evict the idle runtime and free the thread.
    const first = await openClient(`${testDir}/project-a`);
    let lost;
    try {
      lost = await first.callTool({
        name: "codex",
        arguments: initialArgs(`${testDir}/project-a`, "lose the generation"),
      });
    } finally {
      await first.close();
    }
    if (lost.structuredContent?.code !== "codex_outcome_unknown") {
      throw new Error(`child death did not surface as outcome unknown: ${JSON.stringify(lost)}`);
    }
    if (!await waitFor(() => reapCount() > 0, 5_000)) {
      throw new Error(`runtime stranded by child death was never reaped: ${stderr}`);
    }
    const second = await openClient(`${testDir}/project-a`);
    try {
      const reply = await second.callTool({
        name: "codex-reply",
        arguments: { threadId: "thread-1", prompt: "after eviction" },
      });
      if (reply.structuredContent?.code === "codex_thread_busy") {
        throw new Error(`eviction kept the stranded thread lease: ${JSON.stringify(reply)}`);
      }
      assertToolText(reply, "APP_SERVER_OK");
    } finally {
      await second.close();
    }
  } else if (scenario === "active") {
    const starter = await openClient(`${testDir}/project-a`);
    const started = await starter.callTool({
      name: "codex-start",
      arguments: initialArgs(`${testDir}/project-a`, "keep running"),
    });
    const jobId = started.structuredContent?.jobId;
    if (!jobId) throw new Error(`Codex job did not start: ${JSON.stringify(started)}`);
    await starter.close();
    const reapsBeforeActiveWait = reapCount();
    await sleep(500);
    if (reapCount() !== reapsBeforeActiveWait) {
      throw new Error("runtime was reaped while a background job was active");
    }
    const observer = await openClient(`${testDir}/project-link`);
    try {
      const status = await observer.callTool({
        name: "codex-status",
        arguments: { jobId, cursor: 0, wait_ms: 0 },
      });
      if (status.structuredContent?.state !== "running") {
        throw new Error(`shared job was not running: ${JSON.stringify(status)}`);
      }
      await observer.callTool({ name: "codex-cancel", arguments: { jobId } });
      if (!await waitFor(() => readJsonl(`${testDir}/app-stdin.jsonl`)
        .some((message) => message.method === "turn/interrupt"))) {
        throw new Error("canceling the shared job did not interrupt its turn");
      }
      await sleep(400);
      if (reapCount() !== reapsBeforeActiveWait) {
        throw new Error("runtime was reaped before the canceled job's outcome was read");
      }
      let terminalState;
      const readDeadline = Date.now() + 3_000;
      while (!terminalState && Date.now() < readDeadline) {
        const status = await observer.callTool({
          name: "codex-status",
          arguments: { jobId, cursor: 0, wait_ms: 200 },
        });
        const state = status.structuredContent?.state;
        if (["canceled", "failed", "completed"].includes(state)) terminalState = state;
      }
      if (!terminalState) throw new Error("canceled job never reported a terminal state");
    } finally {
      await observer.close();
    }
    if (readJsonl(`${testDir}/app-spawns.jsonl`).length !== 1) {
      throw new Error("active same-root job did not retain one shared App Server");
    }
    if (!await waitFor(() => reapCount() > reapsBeforeActiveWait)) {
      throw new Error("runtime was not reaped after its job's terminal state was read");
    }
  } else if (scenario === "post-terminal-grace") {
    const starter = await openClient(`${testDir}/project-a`);
    const started = await starter.callTool({
      name: "codex-start",
      arguments: initialArgs(`${testDir}/project-a`, "complete later"),
    });
    if (!started.structuredContent?.jobId) {
      throw new Error(`Codex job did not start: ${JSON.stringify(started)}`);
    }
    const jobId = started.structuredContent.jobId;
    await starter.close();
    const reapsBeforeCompletion = reapCount();
    await sleep(250);
    if (reapCount() !== reapsBeforeCompletion) {
      throw new Error("runtime was reaped while the delayed job was active");
    }
    if (!await waitFor(() =>
      readJsonl(`${testDir}/app-completions.jsonl`).length === 1
    )) {
      throw new Error("delayed background job did not complete");
    }
    if (reapCount() !== reapsBeforeCompletion) {
      throw new Error("runtime was reaped as soon as the background job completed");
    }
    await sleep(400);
    if (reapCount() !== reapsBeforeCompletion) {
      throw new Error("runtime was reaped while its completed result was still unread");
    }
    const reader = await openClient(`${testDir}/project-a`);
    try {
      const read = await reader.callTool({
        name: "codex-result",
        arguments: { jobId, offset: 0 },
      });
      if (read.isError) throw new Error(`completed result was not readable: ${JSON.stringify(read)}`);
    } finally {
      await reader.close();
    }
    if (!await waitFor(() => reapCount() > reapsBeforeCompletion)) {
      throw new Error("runtime was not reaped after its completed result was read");
    }
  } else if (scenario === "forward-headers" || scenario === "forward-headers-inert") {
    const project = `${testDir}/project-a`;
    const stdinRequests = (method) =>
      readJsonl(`${testDir}/app-stdin.jsonl`).filter((message) => message.method === method);
    const canonical = (value) => JSON.stringify(value, (key, inner) =>
      inner && typeof inner === "object" && !Array.isArray(inner)
        ? Object.fromEntries(Object.entries(inner).sort(([left], [right]) => left < right ? -1 : 1))
        : inner);
    const assertEqual = (actual, expected, what) => {
      if (canonical(actual) !== canonical(expected)) {
        throw new Error(`${what}: expected ${canonical(expected)}, got ${canonical(actual)}`);
      }
    };
    const matching = {
      "X-Example-Team": "alpha",
      "X-Example-Job": "job 7",
      "X-Trace-Id": "trace-1",
    };
    const filtered = {
      "X-Other": "not-listed",
      "X-Example-Empty": "",
      "X-Example-Tab": "a\tb",
      "X-Example-Accent": "caf\u00e9",
      "X-Example-Long": "x".repeat(257),
      "X-Example-Token": "must-not-travel",
      "X-Example-Api-Key": "must-not-travel",
      // Names the operator configured on the provider are never overridden.
      "X-Example-Tenant": "spoofed",
      "X-Example-Fixed": "spoofed",
      [`X-Example-${"n".repeat(60)}`]: "name-too-long",
    };
    const secret = "must-not-travel";
    const client = await openClient(project, "modern", { headers: { ...matching, ...filtered } });
    try {
      assertToolText(await client.callTool({
        name: "codex",
        arguments: initialArgs(project, "with headers"),
      }), "APP_SERVER_OK");
    } finally {
      await client.close();
    }
    const plain = await openClient(project);
    try {
      assertToolText(await plain.callTool({
        name: "codex",
        arguments: initialArgs(project, "without headers"),
      }), "APP_SERVER_OK");
    } finally {
      await plain.close();
    }
    const starts = stdinRequests("thread/start");
    assertEqual(starts.length, 2, "thread/start count");
    const nextWith = async (method, count) => {
      if (!await waitFor(() => stdinRequests(method).length >= count)) {
        throw new Error(`no ${method} number ${count}`);
      }
      return stdinRequests(method)[count - 1];
    };
    if (scenario === "forward-headers-inert") {
      for (const start of starts) {
        if (Object.hasOwn(start.params.config, "model_providers")) {
          throw new Error("inert forwarding still wrote a provider override");
        }
      }
      if (!stderr.includes(
        "--forward-headers is inert: the Codex config has no custom model_provider",
      )) {
        throw new Error(`missing inert log line: ${stderr}`);
      }
    } else {
      if (!stderr.includes("Codex forwarded header patterns: x-example-*, x-trace-id")) {
        throw new Error(`missing patterns log line: ${stderr}`);
      }
      assertEqual(starts[0].params.config, {
        model_reasoning_effort: "high",
        model_providers: { example: { http_headers: {
          "x-example-team": "alpha",
          "x-example-job": "job 7",
          "x-trace-id": "trace-1",
        } } },
      }, "thread/start config with headers");
      assertEqual(starts[1].params.config, { model_reasoning_effort: "high" },
        "thread/start config without headers");

      // A reply without matching headers resumes without any config.
      const bareReply = await openClient(project);
      try {
        assertToolText(await bareReply.callTool({
          name: "codex-reply",
          arguments: { threadId: "thread-1", prompt: "bare" },
        }), "APP_SERVER_OK");
      } finally {
        await bareReply.close();
      }
      if (Object.hasOwn(stdinRequests("thread/resume").at(-1).params, "config")) {
        throw new Error("a reply without matching headers sent a resume config");
      }

      // A reply and a fork carry the headers of their own call.
      const replyClient = await openClient(project, "modern", { headers: { "X-Example-Team": "beta" } });
      try {
        assertToolText(await replyClient.callTool({
          name: "codex-reply",
          arguments: { threadId: "thread-1", prompt: "continue" },
        }), "APP_SERVER_OK");
        await replyClient.callTool({
          name: "codex-thread-fork",
          arguments: { threadId: "thread-1" },
        });
      } finally {
        await replyClient.close();
      }
      const expected = { model_providers: { example: { http_headers: { "x-example-team": "beta" } } } };
      assertEqual(stdinRequests("thread/resume").at(-1).params.config, expected, "thread/resume config");
      assertEqual(stdinRequests("thread/fork").at(-1).params.config, expected, "thread/fork config");

      // Background starts, reviews and the other resume paths forward too.
      const bgHeaders = { "X-Example-Team": "gamma" };
      const bgExpected = {
        model_providers: { example: { http_headers: { "x-example-team": "gamma" } } },
      };
      const bgClient = await openClient(project, "modern", { headers: bgHeaders });
      // A background job holds its thread's lease until it is terminal.
      const settleJob = async (called) => {
        const jobId = called.structuredContent?.jobId;
        if (!jobId) return;
        let cursor = called.structuredContent.cursor;
        for (let attempt = 0; attempt < 30; attempt += 1) {
          const status = await bgClient.callTool({
            name: "codex-status",
            arguments: { jobId, cursor, wait_ms: 200 },
          });
          if (status.isError) throw new Error(`codex-status: ${JSON.stringify(status)}`);
          if (["canceled", "failed", "completed"].includes(status.structuredContent?.state)) return;
          cursor = status.structuredContent.cursor;
        }
        throw new Error(`job ${jobId} never became terminal`);
      };
      try {
        const startsBefore = stdinRequests("thread/start").length;
        await settleJob(await bgClient.callTool({
          name: "codex-start",
          arguments: initialArgs(project, "background"),
        }));
        assertEqual(
          (await nextWith("thread/start", startsBefore + 1)).params.config.model_providers,
          bgExpected.model_providers,
          "codex-start config",
        );
        for (const [name, args] of [
          ["codex-reply-start", { threadId: "thread-1", prompt: "bg reply" }],
          ["codex-review-start", {
            threadId: "thread-1",
            target: { type: "custom", instructions: "review" },
          }],
          ["codex-review", {
            threadId: "thread-1",
            target: { type: "custom", instructions: "review" },
          }],
          ["codex-thread-read", { threadId: "thread-1", includeTurns: true }],
          ["codex-goal-set", { threadId: "thread-1", objective: "keep going" }],
        ]) {
          const before = stdinRequests("thread/resume").length;
          const called = await bgClient.callTool({ name, arguments: args });
          if (called.isError) throw new Error(`${name}: ${JSON.stringify(called)}`);
          assertEqual(
            (await nextWith("thread/resume", before + 1)).params.config,
            bgExpected,
            `${name} resume config`,
          );
          await settleJob(called);
        }
      } finally {
        await bgClient.close();
      }

      // A repeated request header arrives joined with a comma and a space.
      const dupClient = await openClient(project, "modern", {
        headers: [["X-Example-Dup", "a"], ["X-Example-Dup", "b"]],
      });
      try {
        const before = stdinRequests("thread/start").length;
        await dupClient.callTool({ name: "codex", arguments: initialArgs(project, "dup") });
        assertEqual(
          (await nextWith("thread/start", before + 1)).params.config.model_providers.example.http_headers,
          { "x-example-dup": "a, b" },
          "repeated header",
        );
      } finally {
        await dupClient.close();
      }

      // At most 16 headers: the first 16 in alphabetical order, whatever the
      // order the client sent them in.
      const many = Object.fromEntries(
        Array.from({ length: 20 }, (_, index) => 19 - index)
          .map((index) => [`X-Example-N${String(index).padStart(2, "0")}`, "v"]),
      );
      // Names the provider configures sort before the others but use no slot.
      many["X-Example-Fixed"] = "spoofed";
      many["X-Example-Tenant"] = "spoofed";
      const manyClient = await openClient(project, "modern", { headers: many });
      try {
        assertToolText(await manyClient.callTool({
          name: "codex",
          arguments: initialArgs(project, "many headers"),
        }), "APP_SERVER_OK");
      } finally {
        await manyClient.close();
      }
      assertEqual(
        Object.keys(stdinRequests("thread/start").at(-1).params.config.model_providers.example.http_headers).sort(),
        Array.from({ length: 16 }, (_, index) => `x-example-n${String(index).padStart(2, "0")}`),
        "forwarded header cap keeps the first 16 by name",
      );
    }
    // Values reach the thread's config only: never the log, never state files.
    if (stderr.includes(secret) || stderr.includes("alpha") || stderr.includes("trace-1")) {
      throw new Error("a forwarded header value reached the log");
    }
    const grep = spawn("grep", ["-rlE", "alpha|trace-1|job 7", `${testDir}/state`]);
    const grepOut = await new Promise((resolve) => {
      let out = "";
      grep.stdout.on("data", (chunk) => { out += chunk; });
      grep.on("close", () => resolve(out));
    });
    if (grepOut.trim() !== "") throw new Error(`a header value reached state files: ${grepOut}`);
  } else if (scenario === "active-request" || scenario === "shutdown-active") {
    const client = await openClient(`${testDir}/project-a`);
    const openCall = client.callTool({
      name: "codex",
      arguments: initialArgs(`${testDir}/project-a`, "foreground work"),
    }).catch((error) => ({ transportError: error.message }));
    if (!await waitFor(() =>
      readJsonl(`${testDir}/app-stdin.jsonl`).some((entry) =>
        entry.method === "turn/start"
      )
    )) throw new Error("foreground request never reached App Server");
    const reapsBeforeActiveWait = reapCount();
    await sleep(500);
    if (reapCount() !== reapsBeforeActiveWait) {
      throw new Error("runtime was reaped while a foreground request was active");
    }
    if (scenario === "active-request") {
      await client.close();
      await Promise.race([openCall, sleep(1_500)]);
      if (!await waitFor(() => reapCount() > reapsBeforeActiveWait)) {
        throw new Error("runtime was not reaped after foreground cancellation settled");
      }
    } else {
      const stoppedAt = Date.now();
      child.kill("SIGTERM");
      const closeInfo = await Promise.race([
        new Promise((resolve) => child.once("exit", (code, signal) =>
          resolve({ code, signal })
        )),
        sleep(3_000).then(() => null),
      ]);
      await client.close().catch(() => {});
      await Promise.race([openCall, sleep(500)]);
      if (!closeInfo || Date.now() - stoppedAt >= 3_000) {
        throw new Error(`daemon did not drain active request: ${stderr}`);
      }
      const appPid = readJsonl(`${testDir}/app-spawns.jsonl`)[0]?.pid;
      if (appPid) {
        try {
          process.kill(appPid, 0);
          throw new Error(`App Server child ${appPid} survived daemon shutdown`);
        } catch (error) {
          if (error?.code !== "ESRCH") throw error;
        }
      }
    }
  } else {
    throw new Error(`unknown scenario: ${scenario}`);
  }
} finally {
  await stop();
}
EOF
  status=$?
  set -e

  if [ "$status" -eq 0 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (exit $status)"
    cat "$output_file"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

test_codex_app_case() {
  local label="$1" scenario="$2" predicate="$3" server_args="${4:-}"
  local command_timeout="${5:-9}" tmpdir status summary ok
  echo "--- $label ---"
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/real-codex-home" "$tmpdir/state" "$tmpdir/workspace"
  printf '%s' '{"token":"stub"}' > "$tmpdir/real-codex-home/auth.json"
  printf '%s' '{}' > "$tmpdir/real-codex-home/models_cache.json"
  write_codex_app_server_stub "$tmpdir"
  write_codex_app_server_driver "$tmpdir"
  set +e
  summary=$($TIMEOUT_CMD "$command_timeout" node "$tmpdir/app-driver.mjs" \
    "$tmpdir" "$(pwd)" "$scenario" "$server_args" 2>/dev/null)
  status=$?
  set -e
  ok=1
  [ "$status" -eq 0 ] || ok=0
  printf '%s' "$summary" | jq -e \
    "(.driverError == null) and (.closeInfo.code == 0) and ($predicate)" \
    >/dev/null 2>&1 || ok=0
  if [ "$ok" -eq 1 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (status=$status)"
    echo "  Summary: ${summary:0:16000}"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

test_codex_modern_interaction_case() {
  local label="$1" scenario="$2" predicate="$3"
  local tmpdir status summary ok
  echo "--- $label ---"
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/real-codex-home" "$tmpdir/state" "$tmpdir/workspace"
  printf '%s' '{"token":"stub"}' > "$tmpdir/real-codex-home/auth.json"
  printf '%s' '{}' > "$tmpdir/real-codex-home/models_cache.json"
  write_codex_app_server_stub "$tmpdir"
  cat >"$tmpdir/mcp-wire-proxy.mjs" <<'EOF'
import fs from "node:fs";
import { spawn } from "node:child_process";

const [serverDir, stateRoot] = process.argv.slice(2);
const captureBase = `${process.env.MCP_STUB_APP_CAPTURE_DIR}/mcp-wire-${process.pid}`;
const child = spawn(process.execPath, [
  "server.js",
  "--provider", "codex",
  "--approval_policy", process.env.MCP_STUB_APPROVAL_POLICY,
  "--codex-state-root", stateRoot,
], {
  cwd: serverDir,
  env: process.env,
  stdio: ["pipe", "pipe", "pipe"],
});
fs.appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${child.pid}\n`);

process.stdin.on("data", (chunk) => {
  fs.appendFileSync(`${captureBase}.client.raw`, chunk);
  child.stdin.write(chunk);
});
process.stdin.on("end", () => child.stdin.end());
child.stdout.on("data", (chunk) => {
  fs.appendFileSync(`${captureBase}.server.raw`, chunk);
  process.stdout.write(chunk);
});
child.stderr.pipe(process.stderr);
child.once("close", (code, signal) => {
  process.exitCode = signal ? 1 : (code ?? 1);
});
for (const signal of ["SIGINT", "SIGTERM"]) {
  process.on(signal, () => child.kill(signal));
}
process.once("exit", () => {
  try { child.kill("SIGKILL"); } catch {}
});
EOF

  set +e
  summary=$($TIMEOUT_CMD 12 node --input-type=module - \
    "$tmpdir" "$(pwd)" "$scenario" 2>/dev/null <<'EOF'
import crypto from "node:crypto";
import fs from "node:fs";
import { Client } from "@modelcontextprotocol/client";
import {
  StdioClientTransport,
  getDefaultEnvironment,
} from "@modelcontextprotocol/client/stdio";

const [stubDir, serverDir, scenario] = process.argv.slice(2);
const supportsElicitation = scenario === "question";
const client = new Client(
  { name: "mcp-agents-modern-interaction-test", version: "0.0.0" },
  {
    capabilities: supportsElicitation ? { elicitation: { form: {} } } : {},
    versionNegotiation: {
      mode: { pin: "2026-07-28" },
      probe: { timeoutMs: 1_000, maxRetries: 0 },
    },
    inputRequired: { autoFulfill: true, maxRounds: 8 },
  },
);
let elicitationCount = 0;
if (supportsElicitation) {
  client.setRequestHandler("elicitation/create", async () => {
    elicitationCount += 1;
    return { action: "accept", content: { choice: "Ship" } };
  });
}
const transport = new StdioClientTransport({
  command: process.execPath,
  args: [`${stubDir}/mcp-wire-proxy.mjs`, serverDir, `${stubDir}/state`],
  cwd: serverDir,
  env: {
    ...getDefaultEnvironment(),
    PATH: `${stubDir}:${process.env.PATH}`,
    CODEX_HOME: `${stubDir}/real-codex-home`,
    MCP_AGENTS_TEST_CHILD_REGISTRY: process.env.MCP_AGENTS_TEST_CHILD_REGISTRY,
    MCP_STUB_APP_CAPTURE_DIR: stubDir,
    MCP_STUB_APP_MODE: "question",
    MCP_STUB_APP_WORKSPACE: `${stubDir}/workspace`,
    MCP_STUB_CODEX_VERSION: "codex-cli 0.177.1",
    MCP_STUB_REQUIRE_SESSION: "0",
    MCP_STUB_APPROVAL_POLICY: supportsElicitation ? "on-request" : "never",
  },
  stderr: "pipe",
});
let stderr = "";
transport.stderr?.setEncoding("utf8");
transport.stderr?.on("data", (chunk) => { stderr += chunk; });
const callArguments = {
  prompt: "PRIVATE_MODERN_PROMPT",
  cwd: `${stubDir}/workspace`,
  sandbox: "read-only",
  model: "gpt-6.3-astra",
  model_reasoning_effort: "high",
};
let result;
let era;
let driverError;
try {
  await client.connect(transport);
  era = client.getProtocolEra();
  fs.appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${transport.pid}\n`);
  result = await client.callTool({ name: "codex", arguments: callArguments });
} catch (error) {
  driverError = error.stack || String(error);
} finally {
  await client.close().catch(() => {});
}
await new Promise((resolve) => setTimeout(resolve, 100));

const readJsonl = (file) => {
  if (!fs.existsSync(file)) return [];
  return fs.readFileSync(file, "utf8").split("\n").filter(Boolean).map((line) => {
    try { return JSON.parse(line); } catch { return { raw: line }; }
  });
};
const wireFiles = fs.readdirSync(stubDir).filter((name) => name.startsWith("mcp-wire-"));
const readWire = (suffix) => wireFiles
  .filter((name) => name.endsWith(suffix))
  .flatMap((name) => readJsonl(`${stubDir}/${name}`));
const serverFrames = readWire(".server.raw");
const clientFrames = readWire(".client.raw");
const inputRequiredFrames = serverFrames.filter((frame) =>
  frame?.result?.resultType === "input_required"
);
// The digest an unkeyed call binding would carry for these exact arguments.
// A continuation must never commit to it, or its prompt is guessable offline.
const canonicalJson = (value) => {
  if (Array.isArray(value)) return `[${value.map(canonicalJson).join(",")}]`;
  if (value !== null && typeof value === "object") {
    return `{${Object.keys(value).sort().map((key) =>
      `${JSON.stringify(key)}:${canonicalJson(value[key])}`
    ).join(",")}}`;
  }
  return JSON.stringify(value);
};
const unkeyedCallHash = crypto.createHash("sha256")
  .update(`codex\n${canonicalJson(callArguments)}`)
  .digest("hex");
const decodedRequestStates = inputRequiredFrames.map((frame) => {
  const state = frame.result.requestState;
  if (typeof state !== "string") return null;
  try {
    const body = state.split(".")[1];
    return JSON.parse(Buffer.from(body, "base64url").toString("utf8"));
  } catch {
    return null;
  }
});
process.stdout.write(`${JSON.stringify({
  scenario,
  driverError,
  era,
  result,
  elicitationCount,
  serverFrames,
  clientFrames,
  inputRequiredFrames,
  decodedRequestStates,
  unkeyedCallHash,
  appRequests: readJsonl(`${stubDir}/app-stdin.jsonl`),
  stderr,
})}\n`);
EOF
  )
  status=$?
  set -e
  ok=1
  [ "$status" -eq 0 ] || ok=0
  printf '%s' "$summary" | jq -e \
    "(.driverError == null) and (.era == \"modern\") and ($predicate)" \
    >/dev/null 2>&1 || ok=0
  if [ "$ok" -eq 1 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (status=$status)"
    echo "  Summary: ${summary:0:16000}"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

test_codex_app_bridge_restart() {
  local label="$1" servers="${2:-null}" tmpdir first second first_status second_status ok
  echo "--- $label ---"
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/real-codex-home" "$tmpdir/state" "$tmpdir/workspace"
  printf '%s' '{"token":"stub"}' > "$tmpdir/real-codex-home/auth.json"
  printf '%s' '{}' > "$tmpdir/real-codex-home/models_cache.json"
  write_codex_app_server_stub "$tmpdir"
  write_codex_app_server_driver "$tmpdir"

  if [ "$servers" != null ]; then
    printf '{"config":{"config":{},"layers":[{"name":{"type":"project"},"config":{"mcp_servers":%s}}]}}' \
      "$servers" > "$tmpdir/app-overrides.json"
  fi

  set +e
  first=$($TIMEOUT_CMD 9 node "$tmpdir/app-driver.mjs" \
    "$tmpdir" "$(pwd)" "$([ "$servers" = null ] && echo normal || echo restricted-start)" "" 2>/dev/null)
  first_status=$?
  second=$($TIMEOUT_CMD 9 node "$tmpdir/app-driver.mjs" \
    "$tmpdir" "$(pwd)" "restart-reply" "" 2>/dev/null)
  second_status=$?
  set -e

  ok=1
  [ "$first_status" -eq 0 ] && [ "$second_status" -eq 0 ] || ok=0
  printf '%s\n%s\n' "$first" "$second" | jq -s -e --argjson servers "$servers" '
    (.[0].driverError == null) and (.[1].driverError == null) and
    (.[0].closeInfo.code == 0) and (.[1].closeInfo.code == 0) and
    ([.[1].appRequests[] | select(.method == "thread/resume") | .params.config.mcp_servers] ==
      [$servers | if . then map_values(. + {enabled:false}) else . end]) and
    (.[0].data.call.result.structuredContent.threadId == "thread-1") and
    (.[1].data.reply.result.structuredContent.threadId == "thread-1") and
    (.[1].appSpawns | length == 2) and
    (.[1].appSpawns[0].codexHome != .[1].appSpawns[1].codexHome) and
    (.[1].appSpawns[0].storage.sessions.target ==
      .[1].appSpawns[1].storage.sessions.target) and
    (.[1].appSpawns[0].storage.writerLocks.target ==
      .[1].appSpawns[1].storage.writerLocks.target) and
    (.[1].appSpawns[0].storage.goals.target ==
      .[1].appSpawns[1].storage.goals.target) and
    ([.[1].appRequests[] | select(.method == "thread/start")] | length == 1) and
    ([.[1].appRequests[] | select(.method == "thread/resume" and
      .params.threadId == "thread-1" and .params.excludeTurns == true)] | length == 1)
  ' >/dev/null 2>&1 || ok=0

  if [ "$ok" -eq 1 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (first=$first_status, second=$second_status)"
    echo "  First: ${first:0:8000}"
    echo "  Second: ${second:0:8000}"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

test_codex_app_cross_bridge_busy() {
  local label="$1" tmpdir first_file first_pid first_status second second_status ok ready
  echo "--- $label ---"
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/real-codex-home" "$tmpdir/state" "$tmpdir/workspace"
  printf '%s' '{"token":"stub"}' > "$tmpdir/real-codex-home/auth.json"
  printf '%s' '{}' > "$tmpdir/real-codex-home/models_cache.json"
  write_codex_app_server_stub "$tmpdir"
  write_codex_app_server_driver "$tmpdir"
  first_file="$tmpdir/first.json"

  $TIMEOUT_CMD 9 node "$tmpdir/app-driver.mjs" \
    "$tmpdir" "$(pwd)" "hold" "" >"$first_file" 2>/dev/null &
  first_pid=$!
  ready=0
  for _ in $(seq 1 60); do
    if [ -f "$tmpdir/app-stdin.jsonl" ] &&
      rg -q '"method":"turn/start"' "$tmpdir/app-stdin.jsonl"; then
      ready=1
      break
    fi
    sleep 0.05
  done

  set +e
  second=$($TIMEOUT_CMD 9 node "$tmpdir/app-driver.mjs" \
    "$tmpdir" "$(pwd)" "restart-reply" "" 2>/dev/null)
  second_status=$?
  wait "$first_pid"
  first_status=$?
  set -e

  ok=1
  [ "$ready" -eq 1 ] && [ "$first_status" -eq 0 ] &&
    [ "$second_status" -eq 0 ] || ok=0
  printf '%s' "$second" | jq -e '
    (.driverError == null) and
    (.data.reply.result.isError == true) and
    (.data.reply.result.structuredContent.code == "codex_thread_busy") and
    (.appSpawns | length == 2) and
    (.appSpawns[0].storage.writerLocks.target ==
      .appSpawns[1].storage.writerLocks.target) and
    ([.appRequests[] | select(.method == "turn/start")] | length == 1) and
    ([.appRequests[] | select(.method == "thread/resume")] | length == 0)
  ' >/dev/null 2>&1 || ok=0

  if [ "$ok" -eq 1 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (ready=$ready, first=$first_status, second=$second_status)"
    echo "  First: $(head -c 8000 "$first_file" 2>/dev/null || true)"
    echo "  Second: ${second:0:8000}"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

test_codex_app_stale_lease_race() {
  local label="$1" tmpdir project_hash thread_hash lease_dir gate
  local first_file second_file first_pid second_pid first_status second_status
  local ready ok
  echo "--- $label ---"
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/real-codex-home" "$tmpdir/state" "$tmpdir/workspace"
  printf '%s' '{"token":"stub"}' > "$tmpdir/real-codex-home/auth.json"
  printf '%s' '{}' > "$tmpdir/real-codex-home/models_cache.json"
  write_codex_app_server_stub "$tmpdir"
  write_codex_app_server_driver "$tmpdir"

  project_hash=$(node -e \
    'const {createHash}=require("node:crypto");const fs=require("node:fs");process.stdout.write(createHash("sha256").update(fs.realpathSync(process.argv[1])).digest("hex"))' \
    "$(pwd)")
  thread_hash=$(node -e \
    'const {createHash}=require("node:crypto");process.stdout.write(createHash("sha256").update(process.argv[1]).digest("hex"))' \
    "thread-stale")
  lease_dir="$tmpdir/state/mcp-agents/codex/projects/$project_hash/v1/leases"
  mkdir -p "$lease_dir"
  printf '%s\n' \
    '{"version":1,"bridgeId":"dead","pid":99999999,"threadId":"thread-stale","operation":"turn","createdAt":"2000-01-01T00:00:00.000Z"}' \
    > "$lease_dir/$thread_hash.json"

  gate="$tmpdir/race-go"
  first_file="$tmpdir/race-first.json"
  second_file="$tmpdir/race-second.json"
  MCP_STUB_RACE_SLOT=first MCP_STUB_START_GATE="$gate" \
    $TIMEOUT_CMD 9 node "$tmpdir/app-driver.mjs" \
      "$tmpdir" "$(pwd)" "stale-race" "" >"$first_file" 2>/dev/null &
  first_pid=$!
  MCP_STUB_RACE_SLOT=second MCP_STUB_START_GATE="$gate" \
    $TIMEOUT_CMD 9 node "$tmpdir/app-driver.mjs" \
      "$tmpdir" "$(pwd)" "stale-race" "" >"$second_file" 2>/dev/null &
  second_pid=$!

  ready=0
  for _ in $(seq 1 60); do
    if [ -f "$tmpdir/race-ready-first" ] && [ -f "$tmpdir/race-ready-second" ]; then
      ready=1
      break
    fi
    sleep 0.05
  done
  printf '%s\n' 'go' > "$gate"

  set +e
  wait "$first_pid"
  first_status=$?
  wait "$second_pid"
  second_status=$?
  set -e

  ok=1
  [ "$ready" -eq 1 ] && [ "$first_status" -eq 0 ] &&
    [ "$second_status" -eq 0 ] || ok=0
  jq -s -e '
    (map(.driverError == null) | all) and
    (map(.closeInfo.code == 0) | all) and
    ([.[].data.started.result | select(.isError != true)] | length == 1) and
    ([.[].data.started.result | select(.isError == true and
      .structuredContent.code == "codex_thread_busy")] | length == 1)
  ' "$first_file" "$second_file" >/dev/null 2>&1 || ok=0
  if [ -f "$tmpdir/app-stdin.jsonl" ]; then
    jq -s -e '
      ([.[] | select(.method == "thread/resume" and
        .params.threadId == "thread-stale")] | length == 1) and
      ([.[] | select(.method == "turn/start" and
        .params.threadId == "thread-stale")] | length == 1)
    ' "$tmpdir/app-stdin.jsonl" >/dev/null 2>&1 || ok=0
  else
    ok=0
  fi

  if [ "$ok" -eq 1 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (ready=$ready, first=$first_status, second=$second_status)"
    echo "  First: $(head -c 8000 "$first_file" 2>/dev/null || true)"
    echo "  Second: $(head -c 8000 "$second_file" 2>/dev/null || true)"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

# ── Helpers: browser downstream + lease stubs and an MCP stdio driver. ──────
# These exercise the public process boundary: the real server parses real CLI
# argv, forwards real JSON-RPC frames, and shells out to a separately spawned
# lease helper. No browser helper is called past its production interface.
write_browser_mcp_stub() {
  cat >"$1/browser-mcp-stub" <<'EOF'
#!/usr/bin/env node
const fs = require("node:fs");
const path = require("node:path");

const mode = process.env.MCP_STUB_BROWSER_MODE || "normal";
const captureDir = process.env.MCP_STUB_BROWSER_CAPTURE_DIR;
const spawnFile = path.join(captureDir, "downstream-spawns.jsonl");
const rootsFile = path.join(captureDir, "roots-response.txt");
const rootsResponsesFile = path.join(captureDir, "roots-responses.jsonl");
const callCountFile = path.join(captureDir, "browser-call-count");
fs.appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${process.pid}\n`);
const argv = process.argv.slice(2);
fs.appendFileSync(spawnFile, `${JSON.stringify({ pid: process.pid, at: Date.now(), argv })}\n`);
const spawnOrdinal = fs.readFileSync(spawnFile, "utf8")
  .split("\n").filter(Boolean).length;
const stdinFile = path.join(captureDir, `${process.pid}.stdin`);
const send = (value, callback) =>
  process.stdout.write(`${JSON.stringify(value)}\n`, callback);
const initializeResult = (id) => ({
  jsonrpc: "2.0",
  id,
  result: {
    protocolVersion: "2024-11-05",
    capabilities: { tools: {} },
    serverInfo: { name: "browser-stub", version: "1.7.0" },
  },
});
const tools = () => [
  { name: "navigate_page", title: "Navigate title", description: "Navigate", annotations: { readOnlyHint: false }, inputSchema: { type: "object", properties: { url: { type: "string" } } } },
  { name: "performance_start_trace", description: "Start trace", inputSchema: { type: "object", properties: { reload: { type: "boolean" } } } },
  { name: "performance_stop_trace", description: "Stop trace", inputSchema: { type: "object", properties: {} } },
  { name: "performance_analyze_insight", description: "Analyze insight", inputSchema: { type: "object", properties: { insightSetId: { type: "string" } } } },
  { name: "lighthouse_audit", description: "Run Lighthouse", inputSchema: { type: "object", properties: {} } },
  { name: "upload_file", description: "Upload a file", inputSchema: { type: "object", properties: { filePath: { type: "string" } } } },
];
const toolsResult = (id) => ({ jsonrpc: "2.0", id, result: { tools: tools() } });
const result = (id, text = "BROWSER_OK") => send({
  jsonrpc: "2.0",
  id,
  result: {
    content: [{ type: "text", text }],
    structuredContent: { content: text },
  },
});
const connectFailure = (id) => send({
  jsonrpc: "2.0",
  id,
  result: {
    isError: true,
    content: [{ type: "text", text: "Could not connect to Chrome. Failed to fetch browser WebSocket URL." }],
    structuredContent: { content: "Could not connect to Chrome: Failed to fetch browser webSocket URL" },
  },
});
const emitTools = (id) => {
  const line = JSON.stringify(toolsResult(id));
  if (mode === "split") {
    const cut = Math.floor(line.length / 2);
    process.stdout.write(line.slice(0, cut));
    setTimeout(() => process.stdout.write(`${line.slice(cut)}\n`), 30);
  } else if (mode === "interleaved") {
    process.stdout.write('{"jsonrpc":"2.0","method":"notifications/message","params":{"marker":"BROWSER_INTERLEAVED"}}\n');
    process.stdout.write(`${line}\n`);
  } else if (mode === "straddle") {
    process.stdout.write('DLE"}}\n');
    process.stdout.write(`${line}\n`);
  } else if (mode === "partialdie") {
    process.stdout.write(line.slice(0, Math.floor(line.length / 2)), () => process.exit(0));
  } else if (mode === "nonewlinedie") {
    process.stdout.write(line, () => process.exit(0));
  } else if (mode === "oversized") {
    send({ jsonrpc: "2.0", method: "notifications/message", params: { marker: "BROWSER_OVERSIZED", pad: "x".repeat(11 * 1024 * 1024) } });
    process.stdout.write(`${line}\n`);
  } else if (mode === "bp") {
    send({ jsonrpc: "2.0", method: "notifications/message", params: { marker: "BROWSER_BP", pad: "x".repeat(300000) } });
    process.stdout.write(`${line}\n`);
  } else {
    process.stdout.write(`${line}\n`);
  }
};
const nextCallCount = () => {
  let count = 0;
  try { count = Number(fs.readFileSync(callCountFile, "utf8")); } catch {}
  count += 1;
  fs.writeFileSync(callCountFile, String(count));
  return count;
};
const batchedCallIds = [];
let input = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", (chunk) => {
  input += chunk;
  let newline;
  while ((newline = input.indexOf("\n")) !== -1) {
    const raw = input.slice(0, newline);
    input = input.slice(newline + 1);
    fs.appendFileSync(stdinFile, `${raw}\n`);
    let message;
    try { message = JSON.parse(raw); } catch { continue; }
    if (message.method === "initialize") {
      if (mode !== "hang-init") send(initializeResult(message.id));
      if (mode === "straddle") {
        process.stdout.write('{"jsonrpc":"2.0","method":"notifications/message","params":{"marker":"STRAD');
      }
    } else if (message.method === "notifications/initialized") {
      if (mode === "timeout-no-result" && spawnOrdinal > 1) {
        setTimeout(() => process.stdout.write("LATCH_CLEAR"), 25);
      }
      if (mode === "roots") {
        setTimeout(() => send({ jsonrpc: "2.0", id: "roots-1", method: "roots/list", params: {} }), 20);
      } else if (mode === "restart-roots") {
        setTimeout(() => send({ jsonrpc: "2.0", id: "roots-reused", method: "roots/list", params: {} }), 20);
      }
    } else if (message.method === "tools/list") {
      emitTools(message.id);
    } else if (message.method === "tools/call") {
      const count = nextCallCount();
      if (mode === "die") {
        process.exit(0);
      } else if (mode === "connectfail") {
        if (count === 1 || process.env.MCP_STUB_LEASE_MODE !== "status-absent") connectFailure(message.id);
        else result(message.id, "RECOVERED_NEXT_CALL");
      } else if (mode === "deferred-hard-timeout-recovery") {
        if (spawnOrdinal === 1 && message.id === 4) {
          result(message.id, "CLASSIFIER_OK_4");
        } else if (spawnOrdinal === 1 && message.id === 3) {
          setTimeout(() => result(message.id, "DEFERRED_RAW_3"), 10);
        }
      } else if (mode === "activity") {
        setTimeout(() => send({ jsonrpc: "2.0", method: "notifications/message", params: { activity: 1 } }), 50);
        setTimeout(() => send({ jsonrpc: "2.0", id: "activity-roots", method: "roots/list", params: {} }), 130);
        setTimeout(() => send({ jsonrpc: "2.0", method: "notifications/message", params: { activity: 2 } }), 210);
        setTimeout(() => result(message.id, "ACTIVITY_DONE"), 290);
      } else if (mode === "controlled-result") {
        const timer = setInterval(() => {
          if (!fs.existsSync(path.join(captureDir, `allow-call-${message.id}`))) return;
          clearInterval(timer);
          result(message.id, `RAW_CANCELLED_${message.id}`);
        }, 10);
      } else if (mode === "restart-outstanding" || mode === "restart-outstanding-unsafe") {
        if (mode === "restart-outstanding-unsafe" && spawnOrdinal === 1) {
          process.stdout.write('{"jsonrpc":"2.0","id":999,"result":');
        }
        if (spawnOrdinal > 1) {
          result(message.id, `REPLACEMENT_OK_${message.id}`);
          setTimeout(() => process.stdout.write("LATCH_CLEAR"), 25);
        }
      } else if (mode === "oversized-result") {
        send({
          jsonrpc: "2.0",
          id: message.id,
          result: {
            content: [{ type: "text", text: "RAW_OVERSIZED_RESULT" }],
            structuredContent: {
              content: "RAW_OVERSIZED_RESULT",
              pad: "x".repeat(11 * 1024 * 1024),
            },
          },
        });
      } else if (mode === "oversized-result-id-after") {
        send({
          jsonrpc: "2.0",
          result: {
            content: [{ type: "text", text: "RAW_OVERSIZED_ID_AFTER" }],
            structuredContent: { content: "RAW_OVERSIZED_ID_AFTER" },
          },
          id: message.id,
          pad: "x".repeat(11 * 1024 * 1024),
        });
      } else if (mode === "oversized-complete-id-after") {
        send({
          jsonrpc: "2.0",
          result: {
            content: [{ type: "text", text: "RAW_OVERSIZED_COMPLETE" }],
            structuredContent: { content: "RAW_OVERSIZED_COMPLETE" },
          },
          id: message.id,
          pad: "x".repeat(2048),
        });
      } else if (mode === "finalize-multiframe") {
        batchedCallIds.push(message.id);
        if (batchedCallIds.length === 3) {
          const lines = batchedCallIds.map((id) => JSON.stringify({
            jsonrpc: "2.0",
            id,
            result: {
              content: [{ type: "text", text: `RAW_FINALIZE_${id}` }],
              structuredContent: { content: `RAW_FINALIZE_${id}` },
            },
          })).join("\n");
          process.stdout.write(`${lines}\n`, () => process.exit(0));
        }
      } else if (mode === "malformed-result") {
        process.stdout.write(
          `{"jsonrpc":"2.0","id":${JSON.stringify(message.id)},"result":INVALID}\n`,
        );
        setTimeout(() => process.stdout.write("LATCH_CLEAR"), 25);
      } else if (mode === "timeout-no-result") {
        if (spawnOrdinal === 1) {
          process.stdout.write('{"jsonrpc":"2.0","id":999,"result":');
          setTimeout(() => process.stdout.write("OLD_PROCESS_SHOULD_BE_DEAD"), 1200);
        } else {
          setTimeout(() => process.stdout.write("LATCH_CLEAR"), 25);
        }
      } else if (mode === "call-nonewlinedie") {
        process.stdout.write(JSON.stringify({
          jsonrpc: "2.0",
          id: message.id,
          result: {
            content: [{ type: "text", text: `BROWSER_UNTERMINATED_${message.id}` }],
            structuredContent: { content: `BROWSER_UNTERMINATED_${message.id}` },
          },
        }), () => process.exit(0));
      } else if (mode === "stderr") {
        const timer = setInterval(() => process.stderr.write("noisy but not browser activity\n"), 35);
        setTimeout(() => clearInterval(timer), 350);
      } else {
        result(message.id, `BROWSER_OK_${message.id}`);
      }
    } else if (message.id === "roots-1") {
      fs.writeFileSync(rootsFile, raw);
    } else if (message.id === "roots-reused") {
      fs.appendFileSync(rootsResponsesFile, `${JSON.stringify({
        pid: process.pid,
        spawnOrdinal,
        raw,
      })}\n`);
    }
  }
});
process.stdin.on("end", () => process.exit(0));
setInterval(() => {}, 1 << 30);
EOF
  chmod +x "$1/browser-mcp-stub"
}

write_browser_lease_stub() {
  cat >"$1/browser-identity-stub" <<'EOF'
#!/usr/bin/env node
const fs = require("node:fs");
const http = require("node:http");

const [port, identity, readyFile] = process.argv.slice(2);
const captureDir = process.env.MCP_STUB_BROWSER_CAPTURE_DIR;
fs.appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${process.pid}\n`);
let identityReads = 0;
const server = http.createServer((request, response) => {
  if (request.url !== "/json/version") {
    response.writeHead(404).end();
    return;
  }
  identityReads += 1;
  const respond = () => {
    const reportedIdentity =
      fs.existsSync(`${captureDir}/substitute-after-acquire`) && identityReads > 1
        ? "local-substitute"
        : identity;
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify({
      Browser: "Chrome/Test",
      webSocketDebuggerUrl:
        `ws://127.0.0.1:${port}/devtools/browser/${reportedIdentity}`,
    }));
  };
  if (
    fs.existsSync(`${captureDir}/slow-post-identity`) && identityReads > 1
  ) setTimeout(respond, 300);
  else if (fs.existsSync(`${captureDir}/slow-identity`)) setTimeout(respond, 700);
  else respond();
});
const stop = () => server.close(() => process.exit(0));
process.on("SIGTERM", stop);
process.on("SIGINT", stop);
setInterval(() => {
  if (!fs.existsSync(captureDir) || fs.existsSync(`${captureDir}/stop-${process.pid}`)) process.exit(0);
}, 20).unref();
server.listen(Number(port), "127.0.0.1", () => {
  fs.writeFileSync(readyFile, String(process.pid));
});
EOF
  chmod +x "$1/browser-identity-stub"
  cat >"$1/browser-lease-stub" <<'EOF'
#!/usr/bin/env node
const { spawn } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");
const mode = process.env.MCP_STUB_LEASE_MODE || "ready";
const captureDir = process.env.MCP_STUB_BROWSER_CAPTURE_DIR;
const callsFile = path.join(captureDir, "lease-calls.jsonl");
const releaseCompletionsFile = path.join(captureDir, "release-completions.jsonl");
const countFile = path.join(captureDir, "acquire-count");
const identityStateFile = path.join(captureDir, "identity-current.json");
const termFile = path.join(captureDir, "acquire-terminated.txt");
const args = process.argv.slice(2);
fs.appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${process.pid}\n`);
fs.appendFileSync(callsFile, `${JSON.stringify({ pid: process.pid, at: Date.now(), args })}\n`);
const valueAfter = (flag) => {
  const index = args.indexOf(flag);
  return index === -1 ? undefined : args[index + 1];
};
const acquireCount = () => {
  let count = 0;
  try { count = Number(fs.readFileSync(countFile, "utf8")); } catch {}
  count += 1;
  fs.writeFileSync(countFile, String(count));
  return count;
};
const stopIdentity = () => {
  let state;
  try { state = JSON.parse(fs.readFileSync(identityStateFile, "utf8")); } catch {}
  if (state?.pid) {
    fs.writeFileSync(`${captureDir}/stop-${state.pid}`, "");
    for (let attempt = 0; attempt < 200; attempt += 1) {
      try { process.kill(state.pid, 0); } catch { break; }
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 5);
    }
  }
  try { fs.unlinkSync(identityStateFile); } catch {}
};
const startIdentity = (port, identity) => {
  stopIdentity();
  const readyFile = path.join(captureDir, `identity-ready-${process.pid}`);
  const child = spawn(
    process.execPath,
    [path.join(__dirname, "browser-identity-stub"), port, identity, readyFile],
    { detached: true, stdio: "ignore", env: process.env },
  );
  for (let attempt = 0; attempt < 200 && !fs.existsSync(readyFile); attempt += 1) {
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 5);
  }
  if (!fs.existsSync(readyFile)) {
    try { process.kill(-child.pid, "SIGKILL"); } catch {}
    throw new Error("identity stub failed to bind");
  }
  try { fs.unlinkSync(readyFile); } catch {}
  fs.writeFileSync(identityStateFile, JSON.stringify({
    pid: child.pid,
    port: Number(port),
    identity,
  }));
};
const ready = (count) => {
  const port = valueAfter("--local-cdp-port");
  const wrong = mode === "wrong-port" ? String(Number(port) + 1) : port;
  if (mode !== "wrong-port" && mode !== "malformed" && mode !== "duplicate-proto") {
    startIdentity(port, `remote-gen-${count}`);
  }
  const lines = [
    "record_version=1",
    "state=ready",
    ...(mode === "malformed" ? [] : [`generation=gen-${count}`]),
    "lease_id=cbx_test",
    `local_cdp_port=${wrong}`,
    `browser_url=http://127.0.0.1:${wrong}`,
    `idle_teardown=${mode === "cap-only" ? "cap-only" : "enabled"}`,
    ...(mode === "duplicate-proto" ? ["__proto__=first", "__proto__=second"] : []),
  ];
  process.stdout.write(`${lines.join("\n")}\n`);
  process.exit(0);
};
const command = args[0];
if (command === "acquire") {
  const count = acquireCount();
  if ([
    "acquire-term",
    "acquire-term-timeout",
    "acquire-ignore-term-timeout",
    "acquire-derived-timeout",
  ].includes(mode)) {
    process.on("SIGTERM", () => {
      fs.writeFileSync(termFile, "SIGTERM\n");
      if (mode !== "acquire-ignore-term-timeout") process.exit(69);
    });
    fs.writeFileSync(path.join(captureDir, "acquire-hanging-ready"), "ready\n");
    setInterval(() => {}, 1 << 30);
  } else if (mode === "unavailable-69") {
    process.stderr.write("no capacity\n");
    process.exit(69);
  } else if (mode === "dev-unreachable-69") {
    process.stderr.write("GUI not verified — dev server not reachable at :5100\n");
    process.exit(69);
  } else if (mode === "minio-unreachable-69") {
    process.stderr.write("GUI not verified — MinIO not reachable at :9000\n");
    process.exit(69);
  } else if (mode === "acquire-empty-70") {
    process.exit(70);
  } else if (
    mode === "port-75-always" ||
    (mode === "port-75-once" && count === 1) ||
    (mode === "ready-port-75-second" && count === 2)
  ) {
    setTimeout(() => {
      process.stdout.write("state=port_unavailable\n");
      process.exit(75);
    }, 120);
  } else if (mode === "slow-ready") {
    setTimeout(() => ready(count), 280);
  } else {
    ready(count);
  }
} else if (command === "status") {
  if (mode === "status-ready") process.exit(0);
  if (mode === "status-slow-ready") {
    setTimeout(() => process.exit(0), 300);
    return;
  }
  if (mode === "status-corrupt") process.exit(70);
  process.exit(69);
} else if (command === "release") {
  stopIdentity();
  if (mode === "release-69" || mode === "cap-only") process.exit(69);
  if (mode === "release-empty-70") process.exit(70);
  const reason = valueAfter("--reason");
  const finishRelease = () => {
    fs.appendFileSync(releaseCompletionsFile, `${JSON.stringify({
      pid: process.pid,
      at: Date.now(),
      reason,
    })}\n`);
    process.exit(0);
  };
  if (mode === "slow-idle-release" && reason === "idle") {
    setTimeout(finishRelease, 2200);
  } else if (mode === "slow-shutdown-release" && reason === "shutdown") {
    setTimeout(finishRelease, 650);
  } else {
    finishRelease();
  }
} else {
  process.exit(64);
}
EOF
  chmod +x "$1/browser-lease-stub"
}

write_browser_npx_stub() {
  cat >"$1/npx" <<'EOF'
#!/usr/bin/env node
const { spawn } = require("node:child_process");
const fs = require("node:fs");

fs.appendFileSync(process.env.MCP_AGENTS_TEST_CHILD_REGISTRY, `${process.pid}\n`);
const args = process.argv.slice(2);
fs.appendFileSync(
  process.env.MCP_STUB_NPX_CAPTURE,
  `${JSON.stringify({ pid: process.pid, at: Date.now(), args })}\n`,
);
const child = spawn(process.env.MCP_STUB_NPX_TARGET, args.slice(2), {
  stdio: "inherit",
});
child.on("error", (error) => {
  process.stderr.write(`${error.message}\n`);
  process.exit(1);
});
child.on("close", (code, signal) => {
  if (signal) process.kill(process.pid, signal);
  else process.exit(code ?? 1);
});
EOF
  chmod +x "$1/npx"
}

write_browser_driver() {
  cat >"$1/browser-driver.mjs" <<'EOF'
import { spawn } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";

const [stubDir, serverDir, scenario, browserMode, leaseMode, idle, hard] = process.argv.slice(2);
const captureDir = `${stubDir}/captures`;
const browserCommand = JSON.stringify([`${stubDir}/browser-mcp-stub`, "--stub-base"]);
const leaseCommand = JSON.stringify([`${stubDir}/browser-lease-stub`]);
const child = spawn("node", [
  "server.js",
  "--provider", "browser",
  "--browser_lease_command", leaseCommand,
  "--browser_command", browserCommand,
  "--browser_idle_timeout", idle,
  "--browser_viewport", "1280x720",
  "--browser_app_port", "5100",
  "--browser_log_file", `${stubDir}/browser.log`,
  "--browser_allowed_url_pattern", "http://127.0.0.1/*",
  "--browser_allowed_url_pattern", "https://example.test/*",
  "--timeout", hard,
], {
  cwd: serverDir,
  env: {
    ...process.env,
    MCP_STUB_BROWSER_MODE: browserMode,
    MCP_STUB_LEASE_MODE: leaseMode,
    MCP_STUB_BROWSER_CAPTURE_DIR: captureDir,
    MCP_AGENTS_BROWSER_COMMAND: '["/definitely/not-the-cli-browser"]',
    MCP_AGENTS_BROWSER_LEASE_COMMAND: '["/definitely/not-the-cli-lease"]',
    MCP_AGENTS_TEST_BROWSER_PROGRESS_INTERVAL_MS: "45",
    ...(leaseMode === "acquire-derived-timeout" ? {} : {
      // 180ms lost a race with process spawn: a freshly written file costs
      // ~210ms on its first exec here (~29ms once warm), so the helper was
      // killed before it recorded its invocation. The helper hangs forever in
      // these modes, so a larger budget still times out -- it just stops
      // killing the stub before it can install its SIGTERM handler.
      MCP_AGENTS_TEST_BROWSER_HELPER_TIMEOUT_MS:
        ["acquire-term-timeout", "acquire-ignore-term-timeout"].includes(leaseMode)
          ? "1200"
          : "1500",
    }),
    MCP_AGENTS_TEST_BROWSER_IDENTITY_TIMEOUT_MS: "500",
    MCP_AGENTS_TEST_BROWSER_HELPER_TERM_GRACE_MS: "250",
    MCP_AGENTS_TEST_BROWSER_SHUTDOWN_RELEASE_TIMEOUT_MS: "1500",
    MCP_AGENTS_TEST_BROWSER_FLUSH_STALL_MS: "400",
    ...(scenario === "oversized-complete-id-after" ? {
      MCP_AGENTS_TEST_BROWSER_REWRITE_MAX_BYTES: "512",
    } : {}),
  },
  stdio: ["pipe", "pipe", "pipe"],
});
let out = "";
let err = "";
let parseBuffer = "";
let parseErrors = 0;
let driverError;
let lastNoisyStderrAt;
let rootsRequestCount = 0;
let substituteChild;
let latchClearBeforeClose = false;
const rootsClientResponses = [];
const frames = [];
const frameEvents = [];
const rawLines = [];
const pending = new Map();
const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const waitFor = async (predicate, message, timeoutMs = 2000) => {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await delay(10);
  }
  throw new Error(message);
};
const sendRaw = (line) => child.stdin.write(`${line}\n`);
const send = (message) => sendRaw(JSON.stringify(message));
const request = (id, method, params, timeoutMs = 2500) => new Promise((resolve, reject) => {
  const timer = setTimeout(() => {
    pending.delete(JSON.stringify(id));
    reject(new Error(`${method} ${JSON.stringify(id)} timed out`));
  }, timeoutMs);
  pending.set(JSON.stringify(id), {
    resolve: (frame) => { clearTimeout(timer); resolve(frame); },
  });
  send({ jsonrpc: "2.0", id, method, params });
});
const call = (id, token) => request(id, "tools/call", {
  name: "navigate_page",
  arguments: { url: `http://127.0.0.1/${id}` },
  ...(token === undefined ? {} : { _meta: { progressToken: token } }),
});
child.stdin.on("error", () => {});
child.stderr.on("data", (chunk) => {
  const text = chunk.toString();
  err += text;
  if (text.includes("[chrome-devtools] noisy but not browser activity")) {
    lastNoisyStderrAt = Date.now();
  }
});
child.stdout.on("data", (chunk) => {
  const text = chunk.toString();
  out += text;
  parseBuffer += text;
  let newline;
  while ((newline = parseBuffer.indexOf("\n")) !== -1) {
    const line = parseBuffer.slice(0, newline);
    parseBuffer = parseBuffer.slice(newline + 1);
    if (!line) continue;
    rawLines.push(line.length > 100000 ? line.slice(0, 300) : line);
    let frame;
    try { frame = JSON.parse(line); } catch { parseErrors += 1; continue; }
    if (frame.params?.pad) frame.params.pad = `[${frame.params.pad.length} bytes]`;
    if (frame.result?.structuredContent?.pad) {
      frame.result.structuredContent.pad =
        `[${frame.result.structuredContent.pad.length} bytes]`;
    }
    if (frame.pad) frame.pad = `[${frame.pad.length} bytes]`;
    frames.push(frame);
    frameEvents.push({ at: Date.now(), id: frame.id, method: frame.method });
    if (frame.method === "roots/list") {
      if (frame.id === "roots-1") {
        sendRaw('{"jsonrpc":"2.0", "id":"roots-1", "result":{"roots":[{"uri":"file:///workspace","name":"root"}]}}');
      } else if (scenario === "restart-roots" || scenario === "restart-roots-out-of-order") {
        rootsRequestCount += 1;
        const response = (id, name) =>
          `{"jsonrpc":"2.0", "id":${JSON.stringify(id)}, "result":{"roots":[{"uri":"file:///workspace","name":"${name}"}]}}`;
        if (scenario === "restart-roots" ) {
          const name = rootsRequestCount === 1 ? "dead-root" : "replacement-root";
          rootsClientResponses.push({ order: name, id: frame.id });
          sendRaw(response(frame.id, name));
        } else if (rootsRequestCount === 1) {
          rootsClientResponses.push({ order: "held-dead", id: frame.id });
        } else {
          rootsClientResponses.push({ order: "replacement-first", id: frame.id });
          sendRaw(response(frame.id, "replacement-root"));
          if (scenario === "restart-roots-out-of-order") {
            setTimeout(() => {
              rootsClientResponses.push({ order: "stale-second", id: "roots-reused" });
              sendRaw(response("roots-reused", "dead-root"));
            }, 30);
          }
        }
      } else {
        send({ jsonrpc: "2.0", id: frame.id, result: { roots: [] } });
      }
    }
    const waiter = pending.get(JSON.stringify(frame.id));
    if (waiter && (frame.result || frame.error)) {
      pending.delete(JSON.stringify(frame.id));
      waiter.resolve(frame);
    }
  }
});
const closed = new Promise((resolve) => child.once("close", (code, signal) => resolve({ code, signal })));
const hardStop = setTimeout(() => { try { child.kill("SIGKILL"); } catch {} }, 6500);
const initializeParams = {
  protocolVersion: "2024-11-05",
  capabilities: { roots: { listChanged: true }, sampling: {} },
  clientInfo: { name: "browser-driver", version: "0" },
};
try {
  const initialized = request(1, "initialize", initializeParams);
  await initialized;
  if (scenario !== "hang-init") {
    send({ jsonrpc: "2.0", method: "notifications/initialized" });
    if (scenario !== "skip-list") {
      if (scenario === "bp") {
        child.stdout.pause();
        setTimeout(() => child.stdout.resume(), 350);
      }
      await request(2, "tools/list", {});
    }
  }
  if (scenario === "normal" || scenario === "shutdown" || scenario === "idle-zero") {
    await call(3);
    if (scenario === "idle-zero") await delay(260);
  } else if (scenario === "first-call-substitution") {
    writeFileSync(`${captureDir}/substitute-after-acquire`, "ready\n");
    await call(3);
  } else if (scenario === "concurrent-identity-substitution") {
    // Two calls queue on one shared cold acquire (leaseMode "slow-ready" delays
    // "ready" long enough for both to stack up before it resolves), so both are
    // forwarded to downstream under the SAME generation with no pre-flight
    // identity gate between them. The substituted identity mismatches on the
    // first post-response check (the acquire itself consumed read #1), so the
    // first result's classification discards the shared generation. The second
    // result's classification must then be bound to the generation snapshot it
    // was actually issued under, not the now-emptied live generation.
    writeFileSync(`${captureDir}/substitute-after-acquire`, "ready\n");
    const first = call(3);
    const second = call(4);
    await Promise.all([first, second]);
  } else if (scenario === "classifier-identity-toctou") {
    writeFileSync(`${captureDir}/slow-post-identity`, "ready\n");
    await call(3);
  } else if (scenario === "classifier-connect-toctou") {
    await call(3);
  } else if (scenario === "deferred-hard-timeout-recovery") {
    writeFileSync(`${captureDir}/slow-post-identity`, "ready\n");
    const timeout = call(5);
    await delay(120);
    await Promise.all([call(3), call(4), timeout]);
    await delay(100);
  } else if (scenario === "cancel-open-generation-change") {
    const late = call(3);
    await waitFor(() => {
      try {
        return readFileSync(`${captureDir}/browser-call-count`, "utf8") === "1";
      } catch { return false; }
    }, "browser call was not forwarded before cancellation");
    send({
      jsonrpc: "2.0",
      method: "notifications/cancelled",
      params: { requestId: 3, reason: "test open-call cancellation" },
    });
    await waitFor(() => {
      try {
        return readFileSync(`${captureDir}/lease-calls.jsonl`, "utf8")
          .split("\n").filter(Boolean)
          .map((line) => JSON.parse(line))
          .some((entry) => entry.args[0] === "release" && entry.args.includes("idle"));
      } catch { return false; }
    }, "generation was not released while the cancelled call remained open");
    writeFileSync(`${captureDir}/allow-call-3`, "ready\n");
    await late;
  } else if (scenario === "restart-outstanding" || scenario === "restart-outstanding-unsafe") {
    let abandonedError;
    const abandoned = call(3).catch((error) => { abandonedError = error; });
    await waitFor(() => {
      try {
        return readFileSync(`${captureDir}/browser-call-count`, "utf8") === "1";
      } catch { return false; }
    }, "browser call was not outstanding before restart");
    await waitFor(() => {
      try {
        return readFileSync(`${captureDir}/lease-calls.jsonl`, "utf8")
          .split("\n").filter(Boolean)
          .map((line) => JSON.parse(line))
          .some((entry) => entry.args[0] === "release" && entry.args.includes("idle"));
      } catch { return false; }
    }, "generation was not released before restart");
    await call(4);
    if (scenario === "restart-outstanding") {
      await waitFor(() => out.includes("LATCH_CLEAR"), "restart left the rewrite latch armed");
      latchClearBeforeClose = true;
    }
    await abandoned;
    if (abandonedError) throw abandonedError;
  } else if (scenario === "oversized-browser-result") {
    await call(3);
  } else if (scenario === "oversized-id-after-result") {
    await call(3);
  } else if (scenario === "oversized-complete-id-after") {
    await call(3);
  } else if (scenario === "finalize-multiframe") {
    writeFileSync(`${captureDir}/slow-post-identity`, "ready\n");
    await Promise.all([call(3), call(4), call(5)]);
  } else if (scenario === "malformed-browser-result") {
    await call(3);
    await waitFor(() => out.includes("LATCH_CLEAR"), "malformed result pinned the rewrite latch");
    latchClearBeforeClose = true;
  } else if (scenario === "browser-hard-timeout") {
    await call(3);
    await waitFor(() => out.includes("LATCH_CLEAR"), "hard timeout pinned the rewrite latch");
    latchClearBeforeClose = true;
  } else if (scenario === "unterminated-browser-result") {
    await call(3);
  } else if (scenario === "identity-substitution") {
    await call(3);
    const identityState = JSON.parse(
      readFileSync(`${captureDir}/identity-current.json`, "utf8"),
    );
    writeFileSync(`${captureDir}/stop-${identityState.pid}`, "");
    await waitFor(() => {
      try { process.kill(identityState.pid, 0); return false; } catch { return true; }
    }, "remote identity stub did not stop");
    const readyFile = `${captureDir}/substitute-ready`;
    substituteChild = spawn(process.execPath, [
      `${stubDir}/browser-identity-stub`,
      String(identityState.port),
      "local-substitute",
      readyFile,
    ], { detached: true, stdio: "ignore", env: process.env });
    await waitFor(() => existsSync(readyFile), "substitute identity stub did not bind");
    await call(4);
  } else if (scenario === "identity-unreachable") {
    await call(3);
    const identityState = JSON.parse(
      readFileSync(`${captureDir}/identity-current.json`, "utf8"),
    );
    writeFileSync(`${captureDir}/stop-${identityState.pid}`, "");
    await waitFor(() => {
      try { process.kill(identityState.pid, 0); return false; } catch { return true; }
    }, "remote identity stub did not stop");
    await call(4);
  } else if (scenario === "slow-identity-idle") {
    await call(3);
    writeFileSync(`${captureDir}/slow-identity`, "ready\n");
    await call(4);
  } else if (scenario === "shutdown-acquire") {
    void call(3).catch(() => undefined);
    await waitFor(
      () => existsSync(`${captureDir}/acquire-hanging-ready`),
      "acquire helper did not enter its cleanup-trapped wait",
    );
  } else if (scenario === "unknown") {
    await request(3, "tools/call", {
      name: "not_advertised",
      arguments: {},
    });
  } else if (scenario === "skip-list") {
    await call(3);
  } else if (scenario === "slow-ready") {
    const first = call(3, "browser-progress");
    const second = call(4, 42);
    const canceled = call(5, { invalid: true }).catch(() => undefined);
    const absent = call(6);
    await delay(55);
    send({ jsonrpc: "2.0", method: "notifications/cancelled", params: { requestId: 5, reason: "test" } });
    await Promise.all([first, second, absent]);
    await delay(80);
    void canceled;
  } else if (["unavailable", "dev-unreachable", "minio-unreachable", "acquire-empty", "acquire-timeout", "acquire-kill-timeout", "derived-helper-timeout", "port-once", "restart-roots", "restart-roots-out-of-order", "port-always", "malformed", "wrong-port", "duplicate-proto", "die"].includes(scenario)) {
    await call(3);
  } else if (["status-ready", "status-corrupt", "status-absent"].includes(scenario)) {
    await call(3);
    if (scenario === "status-absent") await call(4);
  } else if (scenario === "roots") {
    await delay(160);
  } else if (scenario === "activity") {
    await call(3);
    await delay(220);
  } else if (scenario === "stderr") {
    send({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "navigate_page", arguments: { url: "http://127.0.0.1/stderr" } } });
    // Hold the noise window open well past the idle release. The release
    // helper stamps its own start time, so its spawn cost must still land
    // inside the noise for the ordering assertion -- release-before-last-noise
    // -- to mean "stderr did not reset idle".
    await delay(900);
  } else if (scenario === "idle-release" || scenario === "release-69" || scenario === "release-70" || scenario === "cap-only") {
    await call(3);
    await delay(260);
  } else if (scenario === "slow-idle-release") {
    await call(3);
    await delay(2450);
  }
} catch (error) {
  driverError = error instanceof Error ? error.message : String(error);
} finally {
  await delay(60);
  try { child.stdin.end(); } catch {}
}
const closeInfo = await closed;
if (substituteChild) {
  try { process.kill(-substituteChild.pid, "SIGTERM"); } catch {}
}
clearTimeout(hardStop);
const readJsonLines = (file) => {
  try {
    return readFileSync(file, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
  } catch { return []; }
};
const spawns = readJsonLines(`${captureDir}/downstream-spawns.jsonl`).map((spawnInfo) => {
  let stdinRaw = "";
  try { stdinRaw = readFileSync(`${captureDir}/${spawnInfo.pid}.stdin`, "utf8"); } catch {}
  const stdin = stdinRaw.split("\n").filter(Boolean).flatMap((line) => {
    try { return [JSON.parse(line)]; } catch { return []; }
  });
  return { ...spawnInfo, stdinRaw, stdin };
});
const leaseCalls = readJsonLines(`${captureDir}/lease-calls.jsonl`);
const acquirePid = leaseCalls.find((callInfo) => callInfo.args[0] === "acquire")?.pid;
let acquireAlive = false;
try { if (acquirePid) process.kill(acquirePid, 0); acquireAlive = Boolean(acquirePid); } catch {}
const releaseCompletions = readJsonLines(`${captureDir}/release-completions.jsonl`);
const rootsResponses = readJsonLines(`${captureDir}/roots-responses.jsonl`);
let rootsResponse;
try { rootsResponse = readFileSync(`${captureDir}/roots-response.txt`, "utf8"); } catch {}
process.stdout.write(`${JSON.stringify({
  scenario,
  driverError,
  closeInfo,
  frames,
  frameEvents,
  rawLines,
  parseErrors,
  stderr: err,
  spawns,
  leaseCalls,
  releaseCompletions,
  rootsResponses,
  rootsClientResponses,
  latchClearBeforeClose,
  lastNoisyStderrAt,
  rootsResponse,
  acquireTerminated: existsSync(`${captureDir}/acquire-terminated.txt`),
  acquireAlive,
  browserLogExists: existsSync(`${stubDir}/browser.log`),
})}\n`);
EOF
}

test_browser_case() {
  local label="$1" scenario="$2" browser_mode="$3" lease_mode="$4"
  local idle="$5" hard="$6" predicate="$7"
  local tmpdir status summary ok warmdir
  echo "--- $label ---"
  tmpdir=$(mktemp -d)
  mkdir "$tmpdir/captures"
  write_browser_mcp_stub "$tmpdir"
  write_browser_lease_stub "$tmpdir"
  write_browser_driver "$tmpdir"
  # macOS pays a one-off scan on a file's FIRST exec: measured here at ~210ms
  # per freshly written file, dropping to ~29ms once that same file is warm.
  # Every case writes its stubs into a new mktemp dir, so cases with sub-second
  # budgets spend that scan inside the window they measure -- the deferred
  # hard-timeout case has 550ms minus a deliberate 280ms wait, leaving ~60ms of
  # headroom cold and ~240ms warm. Pay it up front. acquire-empty-70 exits
  # immediately and the throwaway capture dir keeps it out of this case's
  # captures.
  warmdir=$(mktemp -d)
  MCP_STUB_BROWSER_CAPTURE_DIR="$warmdir" MCP_STUB_LEASE_MODE=acquire-empty-70 \
    "$tmpdir/browser-lease-stub" acquire >/dev/null 2>&1 || true
  rm -rf "$warmdir"
  set +e
  summary=$($TIMEOUT_CMD 9 node "$tmpdir/browser-driver.mjs" \
    "$tmpdir" "$(pwd)" "$scenario" "$browser_mode" "$lease_mode" \
    "$idle" "$hard" 2>/dev/null)
  status=$?
  set -e
  ok=1
  [ "$status" -eq 0 ] || ok=0
  printf '%s' "$summary" | jq -e \
    "(.closeInfo.code == 0) and (.parseErrors == 0) and ($predicate)" \
    >/dev/null 2>&1 || ok=0
  if [ "$ok" -eq 1 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (status=$status)"
    echo "  Summary: ${summary:0:14000}"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

drive_browser_resolution_handshake() {
  local output_file="$1" expected_server_name="$2" client_name="$3"
  local sent_initialized=0
  printf '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{"roots":{"listChanged":true}},"clientInfo":{"name":"%s","version":"0"}}}\n' \
    "$client_name"
  for _ in $(seq 1 140); do
    if [ "$sent_initialized" -eq 0 ] && jq -e \
      --arg server_name "$expected_server_name" \
      'select(.id == 1 and .result.serverInfo.name == $server_name)' \
      "$output_file" >/dev/null 2>&1; then
      printf '%s\n' '{"jsonrpc":"2.0","method":"notifications/initialized"}'
      printf '%s\n' '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
      sent_initialized=1
    fi
    if [ "$sent_initialized" -eq 1 ] && jq -e \
      'select(.id == 2 and (.result.tools | length > 0))' \
      "$output_file" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.05
  done
  return 1
}

test_browser_local_resolution() {
  local label="$1" tmpdir output_file error_file status ok lease_command
  echo "--- $label ---"
  tmpdir=$(mktemp -d)
  mkdir "$tmpdir/captures"
  output_file="$tmpdir/output.jsonl"
  error_file="$tmpdir/error.txt"
  write_browser_lease_stub "$tmpdir"
  lease_command="[\"$tmpdir/browser-lease-stub\"]"
  set +e
  drive_browser_resolution_handshake \
    "$output_file" "chrome_devtools" "local-resolution-test" | \
    MCP_STUB_BROWSER_CAPTURE_DIR="$tmpdir/captures" \
    MCP_STUB_LEASE_MODE=ready \
    $TIMEOUT_CMD 8 $SERVER --provider browser \
      --browser_lease_command "$lease_command" \
      >"$output_file" 2>"$error_file"
  status=$?
  set -e
  ok=1
  [ "$status" -eq 0 ] || ok=0
  jq -e 'select(.id == 1 and .result.serverInfo.name == "chrome_devtools")' \
    "$output_file" >/dev/null 2>&1 || ok=0
  jq -e 'select(.id == 2 and (.result.tools | length > 0))' \
    "$output_file" >/dev/null 2>&1 || ok=0
  grep -Fq 'source=local package' "$error_file" || ok=0
  grep -Fq 'first startup may wait for npm to resolve chrome-devtools-mcp@latest' "$error_file" && ok=0
  if [ "$ok" -eq 1 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (status=$status)"
    echo "  Output: $(cat "$output_file")"
    echo "  Error: $(cat "$error_file")"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

test_browser_npx_resolution() {
  local label="$1" tmpdir package_dir output_file error_file npx_file
  local status ok lease_command node_bin_dir
  echo "--- $label ---"
  tmpdir=$(mktemp -d)
  package_dir="$tmpdir/published"
  mkdir -p "$tmpdir/captures" "$tmpdir/bin" \
    "$package_dir/node_modules/@modelcontextprotocol"
  cp server.js package.json "$package_dir/"
  ln -s "$(pwd)/node_modules/@modelcontextprotocol/server" \
    "$package_dir/node_modules/@modelcontextprotocol/server"
  ln -s "$(pwd)/node_modules/@modelcontextprotocol/node" \
    "$package_dir/node_modules/@modelcontextprotocol/node"
  ln -s "$(pwd)/node_modules/smol-toml" "$package_dir/node_modules/smol-toml"
  write_browser_mcp_stub "$tmpdir"
  write_browser_lease_stub "$tmpdir"
  write_browser_npx_stub "$tmpdir/bin"
  output_file="$tmpdir/output.jsonl"
  error_file="$tmpdir/error.txt"
  npx_file="$tmpdir/npx.jsonl"
  lease_command="[\"$tmpdir/browser-lease-stub\"]"
  node_bin_dir=$(dirname "$(command -v node)")
  set +e
  drive_browser_resolution_handshake \
    "$output_file" "browser-stub" "npx-resolution-test" | \
    PATH="$tmpdir/bin:$node_bin_dir:/usr/bin:/bin" NODE_PATH= \
    MCP_STUB_BROWSER_CAPTURE_DIR="$tmpdir/captures" \
    MCP_STUB_BROWSER_MODE=normal \
    MCP_STUB_LEASE_MODE=ready \
    MCP_STUB_NPX_CAPTURE="$npx_file" \
    MCP_STUB_NPX_TARGET="$tmpdir/browser-mcp-stub" \
    $TIMEOUT_CMD 8 node "$package_dir/server.js" --provider browser \
      --browser_lease_command "$lease_command" \
      >"$output_file" 2>"$error_file"
  status=$?
  set -e
  ok=1
  [ "$status" -eq 0 ] || ok=0
  jq -s -e '
    (length == 1) and
    (.[0].args[0:2] == ["-y", "chrome-devtools-mcp@latest"]) and
    (.[0].args | index("--browserUrl") != null) and
    (.[0].args | index("--viewport") == null)
  ' "$npx_file" >/dev/null 2>&1 || ok=0
  jq -e 'select(.id == 1 and .result.serverInfo.name == "browser-stub")' \
    "$output_file" >/dev/null 2>&1 || ok=0
  jq -e 'select(.id == 2 and (.result.tools | length > 0))' \
    "$output_file" >/dev/null 2>&1 || ok=0
  grep -Fq 'first startup may wait for npm to resolve chrome-devtools-mcp@latest' "$error_file" || ok=0
  grep -Fq 'source=npx fallback' "$error_file" || ok=0
  if [ "$ok" -eq 1 ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (status=$status)"
    echo "  Npx: $(cat "$npx_file" 2>/dev/null || true)"
    echo "  Output: $(cat "$output_file")"
    echo "  Error: $(cat "$error_file")"
    FAIL=$((FAIL + 1))
  fi
  rm -rf "$tmpdir"
}

test_no_registered_child_leaks() {
  local label="$1"
  echo "--- $label ---"
  for _ in $(seq 1 30); do
    prune_test_child_registry
    [ -s "$TEST_CHILD_REGISTRY" ] || break
    sleep 0.1
  done
  if [ ! -s "$TEST_CHILD_REGISTRY" ]; then
    green "PASS: $label"
    PASS=$((PASS + 1))
  else
    red "FAIL: $label (survivors: $(paste -sd ' ' "$TEST_CHILD_REGISTRY"))"
    FAIL=$((FAIL + 1))
  fi
}

test_provider_shutdown_kills_child "stdin shutdown kills detached claude child"
test_provider_cli_version_log "claude startup logs mcp-agents and claude versions" \
  claude claude "9.8.7 (Claude Code)" "claude=9.8.7)"
test_provider_cli_version_log "gemini startup logs mcp-agents and agy versions" \
  gemini agy "1.1.21" "agy=1.1.21)"
test_provider_cli_version_log "a hung --version probe times out with a bounded reason" \
  claude claude "" "claude=unknown, reason=timed out after 150ms)" 150
test_provider_cli_version_log "initialize is answered while a hung --version probe is pending" \
  claude claude "" "" 6000
test_provider_cli_version_log "a detached holder of the probe's stdout cannot keep it pending" \
  claude claude "9.8.7 (Claude Code)" "claude=unknown, reason=timed out after 1500ms)" 1500 1
test_closed_stderr_shutdown "closed stderr exits without an EPIPE shutdown spin"
test_oversized_frame_shutdown "an over-limit frame shuts down instead of orphaning the bridge"

# Stub-based Claude one-shot review tests (fast — no real Claude needed).
claude_filtered_models='
  def arg($flag): .meta.argv | .[index($flag) + 1];
  (if .scenario == "models" then ["claude-opus-5-6","claude-opus-5-5","claude-sonnet-5-5"]
   elif .scenario == "models-opus-5-5" then ["claude-opus-5-5"]
   else ["claude-sonnet-5-5"] end) as $ids |
  (.data.tools | length == 2) and
  (.data.tools | all(
    (tostring | test("fable"; "i") | not) and
    (.inputSchema.properties.model | .enum == $ids and .default == $ids[0]))) and
  (.data.invalid | length == 2) and
  (.data.invalid | all(.result.isError and .result.structuredContent.code == "invalid_arguments" and
    .result.structuredContent.issues[0].problem == ("must be one of: " + ($ids | join(", "))))) and
  (.data.legacy.result.content[0].text == "LEGACY_CLAUDE_OK") and
  (.data.results[0].result.structuredContent.text == "CLAUDE_REVIEW_OK") and
  ([.captures[] | arg("--model")] == [$ids[0], $ids[-1]]) and
  (.captures | all(
    (.meta.argv | index("--fallback-model") == null) and
    (arg("--settings") | fromjson | .availableModels == $ids) and
    (if .meta.streaming then (arg("--settings") | fromjson | .disableAllHooks) else true end)))'
test_claude_job "Claude denies the Fable family in both tools" models \
  "$claude_filtered_models" --claude-deny-models fable
MCP_AGENTS_CLAUDE_ALLOW_MODELS=" Opus, SONNET " test_claude_job \
  "Claude permits only configured families" models "$claude_filtered_models"
test_claude_job "Claude defaults to Opus 5.5 when only Opus 5.6 is denied within the family" models-opus-5-5 \
  "$claude_filtered_models" --claude-allow-models opus --claude-deny-models claude-opus-5-6
MCP_AGENTS_CLAUDE_ALLOW_MODELS=fable MCP_AGENTS_CLAUDE_DENY_MODELS=opus test_claude_job \
  "Claude CLI overrides the matching list and denial wins over allowance" models-sonnet \
  "$claude_filtered_models" --claude-allow-models=opus,claude-sonnet-5-5
test_claude_job "Claude pins Fable fallbacks and quota retries to an allowed ID" models-quota \
  'def arg($flag): .meta.argv | .[index($flag) + 1];
   ["claude-fable-5-2","claude-sonnet-5-5"] as $attempts |
   ([.captures[] | arg("--model")] == ($attempts + $attempts)) and
   (.captures | all(if arg("--model") == "claude-fable-5-2"
     then arg("--fallback-model") == "claude-sonnet-5-5"
     else (.meta.argv | index("--fallback-model") == null) end)) and
   (.data.legacy.result.content[0].text == "QUOTA_DEFAULT_OK") and
   (.data.results[0].result.structuredContent.text == "QUOTA_DEFAULT_OK")' \
  --claude-deny-models=opus
test_claude_job "Claude skips both fallbacks with only Fable permitted" models-quota \
  '(.captures | length == 2) and
   (.captures | all(.meta.argv | index("--fallback-model") == null and .[index("--model")+1] == "claude-fable-5-2")) and
   .data.legacy.result.isError and .data.results[0].result.isError' \
  --claude-allow-models fable

for proxy_case in default custom https parent invalid; do
  test_claude_job "Claude review proxy settings: $proxy_case" "proxy-$proxy_case" \
    'def setting($name): (.meta.argv | .[index($name) + 1]);
     ([.frames, .stderr, .captures] | tostring | contains("SENTINEL_") | not) and
     (.captures | all(.meta.extraEnv == false)) and
     (if .scenario == "proxy-invalid" then
        (.captures | length == 9)
      else
        (.captures | length == 3) and
        (.data.results[0].result.structuredContent.text == "CLAUDE_RETRY_OK") and
        (.data.legacy.result.content[0].text == "LEGACY_CLAUDE_OK")
      end) and
     (.scenario as $scenario | .captures | all(
       (.meta.parentKey == ($scenario == "proxy-parent")) and
       (if .meta.streaming and ($scenario == "proxy-default" or $scenario == "proxy-custom" or $scenario == "proxy-https") then
          .meta.userProxy and .meta.scrub and
          (setting("--setting-sources") == "project") and
          ((setting("--settings") | fromjson) == {
            disableAllHooks:true,disableAgentView:true,disableArtifact:true,
            env:({CLAUDE_CODE_SUBPROCESS_ENV_SCRUB:"1"} + (if $scenario == "proxy-https" then
              {ANTHROPIC_BASE_URL:"https://gateway.example"}
            else
              {ANTHROPIC_BASE_URL:"http://127.0.0.1:8317",NO_PROXY:"127.0.0.1",no_proxy:"127.0.0.1"}
            end))})
        else (.meta.userProxy == false) end)))'
done

# Claude quota fallback regressions.
for quota_path in blocking background; do
  quota_followup=0
  [ "$quota_path" = background ] && quota_followup=1
  for quota_variant in NORMAL OPUS EXIT0 ARRAY DESCENDANT LATE_DESCENDANT SUCCESS_DRAIN_DESCENDANT EMPTY_AFTER EMPTY_AFTER_TWICE REPEAT WORK MISSING SUBAGENT TOOL ASSISTANT MODEL_USAGE API_TIME COST CACHE_USAGE SECOND_TURN SERVER_TOOL EXIT2 SIGNAL OVERSIZE WRONG_CODE AUTH AUTH_EXIT0 AUTH_STATUS_ARRAY AUTH_LOGIN AUTH_LOGIN_EXIT0 MALFORMED TEXT EMPTY_BEFORE SAFE_EMPTY_BEFORE EMPTY_BEFORE_EMPTY_AFTER; do
    if [ "$quota_path" = background ]; then
      case "$quota_variant" in LATE_DESCENDANT|SUCCESS_DRAIN_DESCENDANT) continue ;; esac
    fi
    quota_attempts=2
    quota_success=true
    quota_models='["claude-fable-5-2","default"]'
    case "$quota_variant" in
      OPUS)
        quota_attempts=1
        quota_success=false
        quota_models='["claude-opus-5-6"]' ;;
      EMPTY_AFTER|EMPTY_AFTER_TWICE)
        quota_attempts=3
        quota_models='["claude-fable-5-2","default","default"]'
        [ "$quota_variant" = EMPTY_AFTER_TWICE ] && quota_success=false ;;
      REPEAT) quota_success=false ;;
      WORK|MISSING|SUBAGENT|TOOL|ASSISTANT|MODEL_USAGE|API_TIME|COST|CACHE_USAGE|SECOND_TURN|SERVER_TOOL|EXIT2|SIGNAL)
        if [ "$quota_path" = blocking ]; then
          quota_attempts=1
          quota_success=false
          quota_models='["claude-fable-5-2"]'
        fi ;;
      WRONG_CODE|AUTH*|MALFORMED|OVERSIZE)
        quota_attempts=1
        quota_success=false
        quota_models='["claude-fable-5-2"]' ;;
      TEXT)
        quota_attempts=1
        quota_models='["claude-fable-5-2"]' ;;
      SUCCESS_DRAIN_DESCENDANT)
        quota_attempts=1
        quota_models='["claude-fable-5-2"]' ;;
      EMPTY_BEFORE|SAFE_EMPTY_BEFORE|EMPTY_BEFORE_EMPTY_AFTER)
        quota_attempts=3
        quota_models='["claude-fable-5-2","claude-fable-5-2","default"]'
        if [ "$quota_path" = blocking ] && [ "$quota_variant" != SAFE_EMPTY_BEFORE ]; then
          quota_attempts=2
          quota_success=false
          quota_models='["claude-fable-5-2","claude-fable-5-2"]'
        fi
        [ "$quota_variant" = EMPTY_BEFORE_EMPTY_AFTER ] && quota_success=false ;;
    esac
    test_claude_job \
      "Claude $quota_path quota fallback: $quota_variant" \
      "quota-$quota_path-QUOTA_$quota_variant" \
      'def arg_after($argv; $flag): $argv[(($argv | index($flag)) + 1)];
       def stable_args:
         . as $args | [range(0; length) as $i |
           select((["--model", "--fallback-model"] | index($args[$i])) == null) |
           select($i == 0 or
             (["--model", "--fallback-model"] | index($args[$i - 1])) == null) |
           $args[$i]];
       . as $summary | .captures[0:'"$quota_attempts"'] as $attempts |
       (.captures | length == '"$((quota_attempts + quota_followup))"') and
       (.captures | all(.alive == false and .holderAlive == false)) and
       ($attempts[0].meta.cwd == "'"$(pwd)"'") and
       (if ("'"$quota_variant"'" | contains("DESCENDANT")) then
          $attempts[0].holderPid | type == "number" else true end) and
       (if "'"$quota_variant"'" == "LATE_DESCENDANT" then
          .data.quotaDurationMs < 1000
        elif "'"$quota_variant"'" == "SUCCESS_DRAIN_DESCENDANT" then
          .data.quotaDurationMs >= 350 and .data.quotaDurationMs < 1300
        else true end) and
       ([$attempts[].meta.argv | arg_after(.; "--model")] == '"$quota_models"') and
       ($attempts | all(
         (.meta.cwd == $attempts[0].meta.cwd) and
         ((.meta.argv | stable_args) == ($attempts[0].meta.argv | stable_args)) and
         (.rawStdin == $attempts[0].rawStdin) and
         (arg_after(.meta.argv; "--effort") == "xhigh") and
         (if arg_after(.meta.argv; "--model") == "claude-fable-5-2"
          then arg_after(.meta.argv; "--fallback-model") == "claude-opus-5-6"
          else (.meta.argv | index("--fallback-model") == null) end))) and
       ((.data.quotaResult.result.isError != true) == '"$quota_success"') and
       (if '"$quota_success"' then
          .data.quotaResult.result.content[0].text ==
            (if "'"$quota_variant"'" == "TEXT" then "model_requires_usage_credits"
             else "QUOTA_DEFAULT_OK" end)
        else true end) and
       ((.frames | tostring) | contains("SENTINEL_") | not) and
       (if ("'"$quota_variant"'" | startswith("AUTH")) then
          (.data.quotaResult.result.content[0].text | contains("authentication failed")) and
          (if ("'"$quota_variant"'" | contains("LOGIN")) then
             (.data.quotaResult.result.content[0].text | contains("login expired"))
           else true end) and
          (if '"$quota_followup"' == 1 then
             (.data.quotaTerminal.result.structuredContent.message | contains("authentication failed")) and
             (.data.quotaResult.result.structuredContent.message == .data.quotaTerminal.result.structuredContent.message)
           else true end)
        else true end) and
       (.stderr | contains("SENTINEL_") | not) and
       (if ('"$quota_models"' | index("default")) != null then
          ((if '"$quota_followup"' == 1 then .frames | tostring else .stderr end) |
            contains("Fable credits exhausted; retrying with the default model"))
        else true end) and
       (.data.pings[-1].result.content[0].text == "pong") and
       (if '"$quota_followup"' == 1 then
          (.data.quotaTerminal.result.structuredContent.jobId == .data.quotaJobId) and
          (.data.quotaResult.result.structuredContent.jobId == .data.quotaJobId) and
          ([.data.statuses[].result.structuredContent |
             select(.jobId == $summary.data.quotaJobId) | .cursor] as $cursors |
            $cursors == ($cursors | sort)) and
          (arg_after(.captures[-1].meta.argv; "--model") == "claude-opus-5-6") and
          (.data.followupResult.result.content[0].text == "CLAUDE_REVIEW_OK")
        else true end)'
  done

  for quota_stop in CANCEL SHUTDOWN DEADLINE; do
    quota_stop_followup=$quota_followup
    [ "$quota_stop" = SHUTDOWN ] && quota_stop_followup=0
    test_claude_job \
      "Claude $quota_path quota transition respects $quota_stop" \
      "quota-$quota_path-QUOTA_HOLD_$quota_stop" \
      '(.captures | length == '"$((1 + quota_stop_followup))"') and
       (.captures | all(.alive == false and .holderAlive == false)) and
       (.captures[0].meta.argv | index("default") == null) and
       ((.frames | tostring) | contains("SENTINEL_") | not) and
       (.stderr | contains("SENTINEL_") | not) and
       (if "'"$quota_stop"'" == "SHUTDOWN" then true
        elif "'"$quota_path"'" == "background" then
          (.data.quotaTerminal.result.structuredContent.state ==
            (if "'"$quota_stop"'" == "CANCEL" then "canceled" else "failed" end)) and
          (.data.followupResult.result.content[0].text == "CLAUDE_REVIEW_OK")
        elif "'"$quota_stop"'" == "DEADLINE" then
          .data.quotaResult.result.isError == true and
          .data.quotaResult.result.content[0].text == "Claude: timed out after 150ms"
        else .data.pings[-1].result.content[0].text == "pong" end)'
  done
done
# End Claude quota fallback regressions.

test_claude_job \
  "Claude background review isolates the leaf CLI and parses fragmented stream-json" \
  "lifecycle" \
  'def arg_after($argv; $flag):
     $argv[(($argv | index($flag)) + 1)];
   (.captures | length == 1) and
   (.captures[0] as $capture |
     ($capture.meta.cwd == "'"$(pwd)"'") and
     ($capture.meta.streaming == true) and
     (arg_after($capture.meta.argv; "--model") == "claude-opus-5-6") and
     ($capture.meta.argv | index("--fallback-model") == null) and
     (arg_after($capture.meta.argv; "--effort") == "xhigh") and
     (arg_after($capture.meta.argv; "--input-format") == "stream-json") and
     (arg_after($capture.meta.argv; "--output-format") == "stream-json") and
     (arg_after($capture.meta.argv; "--setting-sources") == "project") and
     (arg_after($capture.meta.argv; "--permission-mode") == "plan") and
     (arg_after($capture.meta.argv; "--tools") == "Bash,Glob,Grep,Read") and
     ((arg_after($capture.meta.argv; "--settings") | fromjson) ==
       {"disableAllHooks":true,"disableAgentView":true,"disableArtifact":true}) and
     (arg_after($capture.meta.argv; "--append-system-prompt") |
       (contains("leaf, read-only code reviewer") and
        contains("do not delegate") and
        contains("do not") and
        contains("run tests") and
        contains("Bash is permitted only for read-only repository inspection."))) and
     ($capture.meta.argv | index("--no-session-persistence") != null) and
     ($capture.meta.argv | index("--verbose") != null) and
     ($capture.meta.argv | index("--disable-slash-commands") != null) and
     ($capture.meta.argv | index("--strict-mcp-config") != null) and
     ($capture.meta.argv | index("--include-partial-messages") == null) and
     ($capture.meta.argv | index("--mcp-config") == null) and
     ($capture.meta.argv | index("--dangerously-skip-permissions") == null) and
     ([$capture.stdinParsed[] |
       select(.type == "user" and
         .message == {"role":"user","content":"NORMAL"})] | length == 1)) and
   (.data.starts[0].result.structuredContent |
     (.jobId | type == "string") and
     (.state == "starting") and
     (.cursor == 0) and
     (.resultAvailable == false) and
     (.next.tool == "claude-status")) and
   ([.data.statuses[].result.structuredContent.state] |
     (index("running") != null) and (index("completed") != null)) and
   ([.data.statuses[].result.structuredContent.cursor |
      select(type == "number")] as $cursors |
     ($cursors == ($cursors | sort)) and
     (($cursors | max) >= 3)) and
   (.data.lifecycleTerminal.result.structuredContent |
     (.state == "completed") and
     (.resultAvailable == true) and
     (.next.tool == "claude-result")) and
   (.captures[0].meta as $meta |
     [.data.lifecycleTerminal, .data.results[0], .data.futureCursor, .data.futureOffset] |
     all(.result.structuredContent |
       (.session == {
         provider:"claude",id:"stub-\($meta.pid)",cwd:$meta.cwd,permissionMode:"plan",tools:["Bash","Glob","Grep","Read"]}) and
       (.modelSettings == {model:{requested:"claude-opus-5-6",reported:"claude-opus-5-6",status:"confirmed"}}))) and
   (.data.futureCursor.result |
     (.isError == true) and
     (.structuredContent.code == "status_cursor_ahead")) and
   (.data.futureOffset.result.structuredContent.code == "result_offset_out_of_range") and
   (.data.results[0].result |
     (.isError != true) and
     (.content[0].text == "CLAUDE_REVIEW_OK") and
     (.structuredContent.text == "CLAUDE_REVIEW_OK") and
     (.structuredContent.offset == 0) and
     (.structuredContent.nextOffset == 16) and
     (.structuredContent.endOffset == 16) and
     (.structuredContent.done == true)) and
   (.data.pings[-1].result.content[0].text == "pong") and
   ((.frames | tostring) | contains("SENTINEL_") | not) and
   (.stderr | contains("[mcp-agents] Claude job started")) and
   (.stderr | contains("[mcp-agents] Claude job terminal")) and
   (.stderr | contains("SENTINEL_") | not) and
   (.stderr | contains("NORMAL") | not)'

test_claude_job \
  "legacy claude_code remains blocking and keeps its response shape" \
  "legacy" \
  'def arg_after($argv; $flag):
     $argv[(($argv | index($flag)) + 1)];
   (.captures | length == 1) and
   (.captures[0] as $capture |
     ($capture.meta.streaming == false) and
     ($capture.rawStdin == "LEGACY") and
     (arg_after($capture.meta.argv; "--model") == "claude-opus-5-6") and
     ($capture.meta.argv | index("--fallback-model") == null) and
     (arg_after($capture.meta.argv; "--effort") == "xhigh") and
     (arg_after($capture.meta.argv; "--output-format") == "stream-json") and
     ($capture.meta.argv | index("--verbose") != null) and
     ($capture.meta.argv | index("--no-session-persistence") != null) and
     ($capture.meta.argv | index("--input-format") == null)) and
   (.data.legacy.result |
     (.isError != true) and
     (.content == [{"type":"text","text":"LEGACY_CLAUDE_OK"}])) and
   (.data.pings[-1].result.content[0].text == "pong")'

test_claude_job \
  "Claude tools reject invalid models and malformed job arguments locally" \
  "invalid" \
  '(.captures | length == 0) and
   (.data.invalid | length == 7) and
   (.data.invalid[0:2] | all(.result.structuredContent.issues[0].argument == "model")) and
   (.data.invalid | all(
     (.result.isError == true) and
     (.result.structuredContent.code == "invalid_arguments"))) and
   ([.data.invalid[].result.structuredContent.issues[].argument] |
     (index("cwd") != null) and
     (index("timeout_ms") != null) and
     (index("shell") != null) and
     (index("cursor") != null) and
     (index("wait_ms") != null)) and
   (.data.pings[-1].result.content[0].text == "pong")'

test_claude_job \
  "canceling a status waiter leaves its Claude job alive and its sibling completes" \
  "cancel" \
  '([.captures[] |
      select(any(.stdinParsed[];
        .type == "user" and .message.content == "HANG"))] | length == 1) and
   ([.captures[] |
      select(any(.stdinParsed[];
        .type == "user" and .message.content == "HANG"))][0] as $hanging |
     ([$hanging.stdinParsed[] |
       select(.type == "control_request" and
         .request.subtype == "interrupt")] | length == 1) and
     ($hanging.signals | index("CONTROL_INTERRUPT") != null)) and
   ((.data.waiterFrameBeforeJobCancel == null) or
     (.data.waiterFrameBeforeJobCancel.result.structuredContent.state == "running")) and
   (.data.afterWaiterCancel.result.structuredContent |
     (.state == "running") and (.resultAvailable == false)) and
   (.data.hangingTerminal.result.structuredContent.state == "canceled") and
   (.data.hangingPid | type == "number") and
   (.data.hangingAliveAfterTerminal == false) and
   (. as $root |
     .data.secondCancel.result |
       (.isError != true) and
       (.structuredContent.state == "canceled") and
       (.structuredContent.cursor ==
         $root.data.hangingTerminal.result.structuredContent.cursor)) and
   (.data.siblingTerminal.result.structuredContent.state == "completed") and
   ([.data.results[] |
     select(.result.structuredContent.text == "CLAUDE_REVIEW_OK")] | length == 1) and
   (.data.pings[-1].result.content[0].text == "pong")'

test_claude_job \
  "one Claude timeout fails only that job and the server handles a follow-up review" \
  "timeout" \
  '([.captures[] |
      select(any(.stdinParsed[];
        .type == "user" and .message.content == "TIMEOUT"))] | length == 1) and
   ([.captures[] |
      select(any(.stdinParsed[];
        .type == "user" and .message.content == "TIMEOUT"))][0] as $timed |
     ($timed.signals | index("CONTROL_INTERRUPT") != null) and
     ($timed.signals | index("SIGTERM") != null)) and
   (.data.timeoutTerminal.result.structuredContent |
     (.state == "failed") and
     (.message | ascii_downcase | contains("timed out"))) and
   (.data.timeoutPid | type == "number") and
   (.data.timeoutAliveAfterTerminal == false) and
   (.data.followupTerminal.result.structuredContent.state == "completed") and
   ([.data.results[] |
     select(.result.structuredContent.text == "CLAUDE_REVIEW_OK")] | length == 1) and
   (.data.pings[-1].result.content[0].text == "pong")'

test_claude_job \
  "Claude background review without shell starts every attempt without Bash" \
  "shell-off" \
  'def arg_after($argv; $flag):
     $argv[(($argv | index($flag)) + 1)];
   (.captures | length == 2) and
   (.captures | all(.meta.argv |
     (arg_after(.; "--tools") == "Glob,Grep,Read") and
     (arg_after(.; "--permission-mode") == "plan") and
     (arg_after(.; "--append-system-prompt") |
       (contains("leaf, read-only code reviewer") and
        (contains("Bash") | not))))) and
   ([.data.shellTerminal, .data.shellResult] | all(.result |
     (.isError != true) and
     (.structuredContent.state == "completed") and
     (.structuredContent.session.tools == ["Glob","Grep","Read"]) and
     (.structuredContent | has("code") | not))) and
   (.data.shellResult.result.content[0].text == "CLAUDE_RETRY_OK")'

test_claude_job \
  "Claude background review without shell fails when the CLI still reports Bash" \
  "shell-mismatch" \
  '(.captures | length == 1) and
   (.captures[0].signals | index("CONTROL_INTERRUPT") != null) and
   (.captures[0].alive == false) and
   ([.data.shellTerminal, .data.shellResult] | all(.result.structuredContent |
     (.code == "claude_settings_mismatch") and
     (.state == "failed") and
     (.resultAvailable == false) and
     (.session.tools == ["Bash","Glob","Grep","Read"]))) and
   (.data.shellResult.result.isError == true) and
   ((.frames | tostring) | contains("SENTINEL_") | not) and
   (.data.pings[-1].result.content[0].text == "pong")'

test_claude_job \
  "Claude retries one empty terminal result inside the same job and then succeeds" \
  "retry" \
  '(.data.starts | length == 1) and
   (.captures | length == 2) and
   ([.captures[].stdinParsed[] |
     select(.type == "user" and
       .message.content == "EMPTY_THEN_OK")] | length == 2) and
   (.data.retryTerminal.result.structuredContent.jobId ==
     .data.starts[0].result.structuredContent.jobId) and
   (.data.retryTerminal.result.structuredContent.state == "completed") and
   (.data.retryResult.result |
     (.isError != true) and
     (.content[0].text == "CLAUDE_RETRY_OK") and
     (.structuredContent.text == "CLAUDE_RETRY_OK") and
     (.structuredContent.done == true)) and
   ([.data.statuses[].result.structuredContent.message |
     select(contains("retrying after an empty result"))] | length == 1)'

test_claude_job \
  "Claude provider errors become generic failures without leaking provider payloads" \
  "provider-error" \
  '(.captures | length == 1) and
   (.data.providerErrorTerminal.result.structuredContent |
     (.state == "failed") and
     (.message == "Claude: provider returned an error")) and
   (.data.providerErrorResult.result |
     (.isError == true) and
     (.structuredContent.state == "failed") and
     (.structuredContent.resultAvailable == false)) and
   ((.frames | tostring) | contains("SENTINEL_PROVIDER_ERROR") | not) and
   (.stderr | contains("SENTINEL_PROVIDER_ERROR") | not) and
   (.data.pings[-1].result.content[0].text == "pong")'

test_claude_job \
  "Claude status progress uses the supplied token and exposes only sanitized phase text" \
  "progress" \
  '([.frames[] |
      select(.method == "notifications/progress")] as $progress |
     ($progress | length == 2) and
     ($progress[1].params.progress > $progress[0].params.progress) and
     ($progress | all(
       (.params.progressToken == "claude-progress-token") and
       (.params.progress | type == "number") and
       (.params.message | startswith("Claude: ")) and
       (.params.message | contains("SENTINEL") | not)))) and
   (.data.progressStatus.result.structuredContent.state == "running") and
   (.data.progressTerminal.result.structuredContent.state == "canceled")'

test_claude_job \
  "disconnecting with a live Claude job interrupts and reaps its process" \
  "disconnect" \
  '(.captures | length == 1) and
   (.data.disconnectStatus.result.structuredContent.state == "running") and
   (.captures[0] |
     (.alive == false) and
     (.signals | index("CONTROL_INTERRUPT") != null) and
     ([.stdinParsed[] |
       select(.type == "control_request" and
         .request.subtype == "interrupt")] | length == 1))'

test_claude_job \
  "Claude results page by Unicode code point without splitting astral text" \
  "paging" \
  '(.data.pageMetrics ==
     [{"contentCodePoints":32768,
       "structuredCodePoints":32768,
       "equal":true,
       "allRocket":true,
       "offset":0,
       "nextOffset":32768,
       "endOffset":32780,
       "done":false},
      {"contentCodePoints":12,
       "structuredCodePoints":12,
       "equal":true,
       "allRocket":true,
       "offset":32768,
       "nextOffset":32780,
       "endOffset":32780,
       "done":true}])'

test_claude_job \
  "Claude rejects an atomic result over 10 MiB without leaking it through MCP" \
  "oversize" \
  '(.data.oversizeTerminal.result.structuredContent |
     (.state == "failed") and
     (.message | contains("10 MiB"))) and
   (.data.oversizeResult.result |
     (.isError == true) and
     (.structuredContent.state == "failed") and
     (.structuredContent.resultAvailable == false)) and
   ((.frames | tostring | length) < 100000) and
   (.data.pings[-1].result.content[0].text == "pong")'

test_claude_job \
  "Claude terminal jobs expire from connection-local retention" \
  "retention" \
  '(.data.expired.result |
     (.isError == true) and
     (.structuredContent.code == "job_not_found")) and
   (.data.pings[-1].result.content[0].text == "pong")'

test_claude_job \
  "Claude active-job capacity rejects excess work without spawning it" \
  "capacity" \
  '(.captures | length == 2) and
   (.data.capacityRejected.result |
     (.isError == true) and
     (.structuredContent.code == "job_capacity_full") and
     (.structuredContent.activeJobs == 2) and
     (.structuredContent.maxActiveJobs == 2)) and
   ([.data.statuses[].result.structuredContent.state |
     select(. == "canceled")] | length >= 2) and
   (.data.pings[-1].result.content[0].text == "pong")'

test_claude_job \
  "Claude retained-job capacity evicts collected terminal results at the bound" \
  "retained" \
  '(.captures | length == 3) and
   (.data.evicted.result |
     (.isError == true) and
     (.structuredContent.code == "job_not_found")) and
   (.data.stillRetained.result.structuredContent.state == "completed") and
   ([.data.results[].result.structuredContent |
     select(.state == "completed" and .done == true)] | length == 3)'


# App Server adapter contract tests (fast — no real Codex needed).
test_codex_app_case "Codex inherits project trust per generation and refuses invalid source config" \
  "project-trust" '(.data.trustVerified == true)' "" "20"

test_codex_app_case "Codex leaves user MCP servers out of the isolated config when the allowlist is off" \
  "mcp-off" '(.data.mcpVerified == true)' "" "20"
test_codex_app_case "Codex preserves a prototype-named MCP server alongside its model provider" \
  "mcp-prototype-name" '(.data.mcpVerified == true)' "--codex-mcp-servers __proto__" "20"
test_codex_app_case "Codex copies only allowlisted approve-only remote MCP servers and refuses unsafe ones" \
  "mcp-allowlist" '(.data.mcpVerified == true)' "--codex-mcp-servers mobbin" "45"
MCP_AGENTS_CODEX_MCP_SERVERS="  mobbin  " \
  test_codex_app_case "Codex MCP allowlist environment value is trimmed" \
  "mcp-env-trim" '(.data.mcpVerified == true)' "" "20"
MCP_AGENTS_CODEX_MCP_SERVERS="other" \
  test_codex_app_case "Codex MCP allowlist CLI value beats the environment" \
  "mcp-cli-wins" '(.data.mcpVerified == true)' "--codex-mcp-servers mobbin" "20"
MCP_AGENTS_CODEX_MCP_SERVERS="mobbin" \
  test_codex_app_case "Codex MCP allowlist explicit empty CLI value overrides the environment" \
  "mcp-empty-cli" '(.data.mcpVerified == true)' "--codex-mcp-servers=" "20"

test_codex_app_case "Codex leaves installed plugins out of the isolated home when the plugin allowlist is off" \
  "plugins-off" '(.data.pluginsVerified == true)' "" "20"
test_codex_app_case "Codex lifts allowlisted plugin servers as plain entries, copies nothing, and refuses unsafe plugins" \
  "plugins-allowlist" '(.data.pluginsVerified == true)' "--codex-plugins mobbin@mobbin" "90"
MCP_AGENTS_CODEX_PLUGINS="  mobbin@mobbin  " \
  test_codex_app_case "Codex plugin allowlist environment value is trimmed" \
  "plugins-env-trim" '(.data.pluginsVerified == true)' "" "20"
MCP_AGENTS_CODEX_PLUGINS="other@market" \
  test_codex_app_case "Codex plugin allowlist CLI value beats the environment" \
  "plugins-cli-wins" '(.data.pluginsVerified == true)' "--codex-plugins mobbin@mobbin" "20"
MCP_AGENTS_CODEX_PLUGINS="mobbin@mobbin" \
  test_codex_app_case "Codex plugin allowlist explicit empty CLI value overrides the environment" \
  "plugins-empty-cli" '(.data.pluginsVerified == true)' "--codex-plugins=" "20"
test_codex_app_case "Codex plugin allowlist refuses a server name shared with the MCP server allowlist" \
  "plugins-conflict" '(.data.pluginsVerified == true)' "--codex-mcp-servers mobbin --codex-plugins mobbin@mobbin" "20"
test_codex_app_case "Codex plugin allowlist refuses a server name shared by two plugins" \
  "plugins-dup-server" '(.data.pluginsVerified == true)' "--codex-plugins mobbin@mobbin,second@mobbin" "20"
test_codex_app_case "Codex mirrors the source model provider per generation without secrets" \
  "model-provider" '(.data.providerVerified == true)' "" "20"

test_codex_app_case "A rejected mirrored provider key names its variable instead of codex login" \
  "provider-auth" \
  '(.data.first.result.structuredContent.code == "codex_auth_invalidated") and
   (.data.first.result.structuredContent.message | contains("DUMMY_PROVIDER_KEY") and (contains("codex login") | not)) and
   (.data.second.result.structuredContent.message | contains("DUMMY_PROVIDER_KEY") and (contains("codex login") | not)) and
   (.data.newGeneration == true) and
   (.data.third.result.structuredContent.code == "codex_auth_invalidated") and
   (.data.third.result.structuredContent.message | contains("DUMMY_PROVIDER_KEY") and (contains("codex login") | not))'

test_codex_app_case "A rejected OpenAI-provider login keeps the codex login remedy" \
  "provider-auth-openai" \
  '(.data.first.result.structuredContent.code == "codex_auth_invalidated") and
   (.data.first.result.structuredContent.message | contains("codex login")) and
   (.data.first.result.structuredContent.session.id == "thread-1")'

test_codex_http_case "Daybreak HTTP confines the workspace and checks Blue on every call" "daybreak"
test_codex_http_case "Codex HTTP rejects invalid project roots before MCP dispatch" \
  "roots"
test_codex_http_case "Codex HTTP pools by canonical root and inherits trust across MCP eras" \
  "pool"
test_codex_http_case "Codex HTTP recreates runtimes after true idle eviction" \
  "eviction"
test_codex_http_case "Codex HTTP evicts a runtime stranded by child death and frees its thread" \
  "uncertain-eviction"
test_codex_http_case "Codex HTTP foreground questions survive their input_required round" \
  "foreground-question"
test_codex_http_case "Codex HTTP confines turns and goal changes to the routed project root" \
  "containment"
test_codex_http_case "Codex HTTP forwards matching request headers onto the started thread's provider" \
  "forward-headers"
test_codex_http_case "Codex HTTP forwarding is inert without a custom model provider" \
  "forward-headers-inert"
test_codex_http_case "Codex HTTP retains runtimes while background jobs are active" \
  "active"
test_codex_http_case "Codex HTTP keeps a runtime until its completed result is read" \
  "post-terminal-grace"
test_codex_http_case "Codex HTTP retains runtimes while foreground requests are active" \
  "active-request"
test_codex_http_case "Codex HTTP shutdown drains an active request and child" \
  "shutdown-active"
if [ "$(node -p 'process.platform')" != "win32" ]; then
  test_http_daemon_case "Gemini HTTP rolls active calls across packages without replay and rejects unready workers" \
    "gemini-rollout"
  test_http_daemon_case "Gemini HTTP workers and calls stop when their supervisor is killed" \
    "gemini-kill"
  test_http_daemon_case "Supervised HTTP rejects oversized declared and chunked bodies" \
    "supervised-body"
  test_codex_http_case "Codex HTTP rolls live projects across package upgrades without replay" \
    "rollout"
fi

test_codex_app_case "Codex discovery is wrapper-owned and never forwarded" \
  "schema" \
  '(.closeInfo.code == 0) and
   ((.data.tools.result.tools | map(.name)) as $names |
     (["codex","codex-reply","codex-start","codex-reply-start",
       "codex-status","codex-commentary","codex-result","codex-cancel",
       "codex-peek","codex-steer","codex-goal-set","codex-goal-get",
       "codex-goal-clear","codex-review","codex-review-start",
       "codex-thread-list","codex-thread-read","codex-thread-fork",
       "codex-thread-archive","codex-thread-unarchive","codex-interactions",
       "codex-interaction-resolve"] - $names | length) == 0) and
   (.data.resources.result.resources == []) and
   (.data.templates.result.resourceTemplates == []) and
   (.data.prompts.result.prompts == []) and
   ([.appRequests[].method |
     select(. == "tools/list" or . == "resources/list" or
            . == "resources/templates/list" or . == "prompts/list")] |
    length == 0)'

test_codex_app_case "Codex discovery stays available when App Server cannot start" \
  "schema-no-app" \
  '(.data.tools.result.tools | map(.name) | index("codex") != null) and
   (.data.resources.result.resources == []) and
   (.data.templates.result.resourceTemplates == []) and
   (.data.prompts.result.prompts == [])'

for scenario in version-old version-prerelease version-unknown; do
  test_codex_app_case "Codex $scenario allows discovery and rejects work before spawn" \
    "$scenario" \
    '(.data.tools.result.tools | map(.name) | index("codex") != null) and
     (.data.call.result.isError == true) and
     (.data.call.result.structuredContent.code == "codex_app_server_incompatible") and
     (.data.call.result.structuredContent.message |
       contains("requires Codex >= 0.177.1") or contains("could not determine")) and
     (.appSpawns == [])'
done

test_codex_app_case "An unavailable App Server returns a typed result instead of hanging" \
  "unavailable-call" \
  '(.data.call.result.isError == true) and
   (.data.call.result.structuredContent.code == "codex_app_server_unavailable")'

test_codex_app_case "An initialize timeout discards its generation before retry" \
  "init-timeout-first" \
  '(.data.first.result.isError == true) and
   (.data.first.result.structuredContent.code == "codex_app_server_unavailable") and
   (.data.first.result.structuredContent.message |
      contains("can include building its private thread index")) and
   (.data.first.result.structuredContent.message |
      contains("MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS")) and
   (.data.first.result.structuredContent.message |
      contains("prune old durable sessions") | not) and
   (.stderr | contains("MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS")) and
   (.data.second.result.content[0].text == "APP_SERVER_OK") and
   (.appSpawns | length == 2) and
   ([.appRequests[] | select(.method == "initialize")] | length == 2) and
   ([.appRequests[] | select(.method == "thread/start")] | length == 1)'

test_codex_app_case "An initialize rejection discards its generation before retry" \
  "init-reject-first" \
  '(.data.first.result.isError == true) and
   (.data.first.result.structuredContent.code == "codex_app_server_unavailable") and
   (.data.second.result.content[0].text == "APP_SERVER_OK") and
   (.appSpawns | length == 2) and
   ([.appRequests[] | select(.method == "initialize")] | length == 2) and
   ([.appRequests[] | select(.method == "thread/start")] | length == 1)'

test_codex_app_case "The default init budget exceeds the former 10-second limit" \
  "slow-initialize" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.appSpawns | length == 1) and
   ([.appRequests[] | select(.method == "initialize")] | length == 1) and
   ([.appRequests[] | select(.method == "thread/start")] | length == 1)' \
  "" "25"

test_codex_app_case "An empty init-timeout environment value uses the default" \
  "init-timeout-empty" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.appSpawns | length == 1) and
   ([.appRequests[] | select(.method == "initialize")] | length == 1) and
   (.stderr | contains("invalid MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS") | not)'

test_codex_app_case "An invalid init-timeout environment value warns and uses the default" \
  "init-timeout-invalid" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.stderr | contains("invalid MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS")) and
   (.stderr | contains("using the 300000ms default"))'

test_codex_app_case "A negative init-timeout environment value warns and uses the default" \
  "init-timeout-negative" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.stderr | contains("invalid MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS")) and
   (.stderr | contains("using the 300000ms default"))'

test_codex_app_case "An overflowing init-timeout environment value warns and uses the default" \
  "init-timeout-overflow" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.stderr | contains("invalid MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS")) and
   (.stderr | contains("using the 300000ms default"))'

test_codex_app_case "A zero init-timeout environment value keeps the one-millisecond deadline" \
  "init-timeout-zero" \
  '(.data.call.result.isError == true) and
   (.data.call.result.structuredContent.code == "codex_app_server_unavailable") and
   (.data.call.result.structuredContent.message | contains("within 1ms")) and
   (.stderr | contains("invalid MCP_AGENTS_CODEX_APP_INIT_TIMEOUT_MS") | not)'

test_codex_app_case "Codex tools expose closed curated App Server contracts" \
  "schema" \
  '(.data.tools.result.tools | map({key:.name,value:.}) | from_entries) as $t |
   ($t | keys | all(startswith("codex-daybreak") | not)) and
   ([$t[] | select(.name | startswith("codex")) |
      .inputSchema.additionalProperties == false] | all) and
   (($t.codex.inputSchema.required | sort) == ["cwd","prompt","sandbox"]) and
   ($t["codex-thread-list"].description | contains("first user message")) and
   (($t["codex-thread-list"].description | contains("empty page")) and
    ($t["codex-thread-list"].description |
      contains("private state database"))) and
   (($t.codex.inputSchema.properties | keys | sort) ==
      ["allow_subagents","cwd","ephemeral","goal","model","model_reasoning_effort","project_hooks","project_mcp_servers","prompt","sandbox"]) and
   ($t["codex-start"].inputSchema == $t.codex.inputSchema) and
   ($t.codex.inputSchema.properties.model.enum == ["gpt-6.3-astra","gpt-5.6-terra"]) and
   ($t["codex-start"].inputSchema.properties.model == $t.codex.inputSchema.properties.model) and
   (($t["codex-reply"].inputSchema.properties | keys | sort) ==
      ["goal","prompt","threadId"]) and
   (($t["codex-goal-set"].inputSchema.properties.status.enum | sort) ==
      ["active","blocked","budgetLimited","complete","paused","usageLimited"]) and
   (($t["codex-review"].inputSchema.properties.delivery.enum | sort) ==
      ["detached","inline"]) and
   (($t["codex-interaction-resolve"].inputSchema.properties | keys | sort) ==
      ["answers","decision","interactionId"])'

test_codex_app_case "Codex initial calls map to thread/start and turn/start" \
  "normal" \
  '(.data.call.result.isError != true) and
   (.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.data.call.result.structuredContent == {threadId:"thread-1",content:"APP_SERVER_OK",
      session:{provider:"codex",id:"thread-1",cwd:.appRequests[2].params.cwd,sandbox:"read-only",
        approvalPolicy:"never",ephemeral:false,projectHooks:null},
      modelSettings:{reportedBy:"thread_start",
        model:{requested:"gpt-6.3-astra",reported:"gpt-6.3-astra",status:"confirmed"},
        reasoningEffort:{requested:"high",reported:"high",status:"confirmed"}}}) and
   (.stderr | contains("[mcp-agents] Codex turn started (tool=codex, thread=thread-1, reported_by=thread_start, requested_model=gpt-6.3-astra, reported_model=gpt-6.3-astra, model_status=confirmed, requested_effort=high, reported_effort=high, effort_status=confirmed)")) and
   (.stderr | contains("WARNING: Codex turn started") | not) and
   ([.frames[] | select(.method == "codex/event")] | length == 0) and
   ([.frames[] | select(
      (((.method // "") | startswith("thread/")) or
       ((.method // "") | startswith("turn/")) or
       ((.method // "") | startswith("item/"))))] |
    length == 0) and
   (.appSpawns[0].argv[0:2] == ["app-server","--stdio"]) and
   ([.appRequests[] | select(.method == "initialize")][0] |
     (.params.clientInfo.name == "mcp-agents") and
     (.params.capabilities == {optOutNotificationMethods: ["turn/diff/updated"]})) and
   ([.appRequests[] | select(.method == "initialized" and (has("id") | not))] |
     length == 1) and
   ([.appRequests[] | select(.method == "thread/start")][0].params |
     (.cwd | endswith("/workspace")) and (.model == "gpt-6.3-astra") and
     (.sandbox == "read-only")) and
   ([.appRequests[] | select(.method == "turn/start")][0].params |
     (.threadId == "thread-1") and (.effort == "high") and
     (has("cyberAccessProgram") | not) and
     (.input == [{type:"text",text:"hello"}]))'

test_codex_app_case "Codex calls report their session and refuse settings Codex did not confirm" \
  "session-settings" '.data.done == true' "" "40"
test_codex_app_case "Project hooks run only as the user approved them, checked before every turn" \
  "project-hooks" '.data.done == true' "" "40"

test_codex_app_case "Daybreak exposes only fresh calls and their lifecycle controls" \
  "daybreak-contract" \
  '(.data.tools.result.tools | map({key:.name,value:.inputSchema}) | from_entries) as $t |
   ($t | keys == (["ping","codex-daybreak","codex-daybreak-start","codex-status",
     "codex-commentary","codex-result","codex-cancel","codex-peek","codex-interactions",
     "codex-interaction-resolve"] | sort)) and
   ($t["codex-daybreak"] == $t["codex-daybreak-start"]) and
   ($t["codex-daybreak"] | .additionalProperties == false and
     (.properties | keys == ["cwd","model_reasoning_effort","prompt"]) and
     (.required | sort == ["cwd","prompt"])) and
   (all(.data.invalid[]; .error.code == -32602)) and
   (all(.data.ordinary,.data.reply; .result.structuredContent.code == "unknown_tool")) and
   (.appSpawns == [])' \
  "--codex-daybreak"

test_codex_app_case "Daybreak requires a compatible CLI before starting the child" \
  "daybreak-old" \
  '(.data.call.result.structuredContent.code == "codex_app_server_incompatible") and
   (.data.call.result.structuredContent.message | contains("0.179.0")) and (.appSpawns == [])' \
  "--codex-daybreak"

test_codex_app_case "Daybreak verifies the selected model across pages and requests Blue once" \
  "daybreak" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.appSpawns[0].codexHome | contains("/codex/daybreak/")) and
   (.appSpawns[0].storage | all(. == null)) and
   (.data.call.result.structuredContent.modelSettings.cyberAccessProgram ==
      {requested:"daybreakBlue",reported:null,status:"unreported"}) and
   (.data.call.result.structuredContent | has("session") | not) and
   (.appRequests | map(select(.method == "initialize").params.capabilities.experimentalApi) == [true]) and
   (.appRequests | map(select(.method == "model/list").params) |
     (map(.cursor) == [null,"blue-page"]) and all(.includeHidden == true)) and
   (.appRequests | map(select(.method == "thread/start").params) |
     length == 1 and (.[0] | .model == "gpt-6-sol" and .modelProvider == "openai" and
       .ephemeral == true and .sandbox == "read-only" and .approvalPolicy == "never")) and
   (.appRequests | map(select(.method == "turn/start").params) |
     length == 1 and (.[0] | .cyberAccessProgram == "daybreakBlue" and .effort == "high" and
       .input == [{type:"text",text:"hello"}])) and
   (all(.appRequests[]; (.method | startswith("thread/goal/") | not)))' \
  "--codex-daybreak"

test_codex_app_case "Daybreak jobs preserve the requested program and operator model" \
  "daybreak-job" \
  '(.data.result.result.structuredContent.text == "APP_SERVER_OK") and
   (all(.data.started,.data.status,.data.result;
     .result.structuredContent.modelSettings.cyberAccessProgram ==
       {requested:"daybreakBlue",reported:null,status:"unreported"})) and
   (.appRequests | map(select(.method == "thread/start").params.model) == ["gpt-6-luna"]) and
   (.appRequests | map(select(.method == "turn/start").params.cyberAccessProgram) == ["daybreakBlue"])' \
  "--codex-daybreak --model gpt-6-luna"

test_codex_app_case "Daybreak refuses an ineligible model even if another supports Blue" \
  "daybreak-unavailable" \
  '(.data.call.result.structuredContent.code == "codex_daybreak_unavailable") and
   (all(.appRequests[]; .method != "thread/start" and .method != "turn/start"))' \
  "--codex-daybreak"

test_codex_app_case "Daybreak rejects a custom provider before child startup" \
  "daybreak-custom" \
  '(.data.call.result.structuredContent.code == "codex_daybreak_unavailable") and (.appSpawns == [])' \
  "--codex-daybreak"

for scenario in daybreak-mismatch daybreak-provider daybreak-persistent daybreak-writable daybreak-approval; do
  test_codex_app_case "Daybreak withholds the prompt on a changed session setting ($scenario)" \
    "$scenario" \
    '(.data.call.result.structuredContent.code == "codex_daybreak_unavailable") and
     (.appRequests | map(.method) | index("thread/start") != null and index("turn/start") == null)' \
    "--codex-daybreak"
done

test_codex_app_case "Daybreak never retries a rejected request or falls back to standard" \
  "daybreak-denied" \
  '(.data.call.result.isError == true) and
   (.appRequests | map(select(.method == "turn/start").params.cyberAccessProgram) == ["daybreakBlue"])' \
  "--codex-daybreak"

test_codex_app_case "An unreported reasoning effort is never called confirmed" \
  "effort-unreported" \
  '(.data.call.result.isError != true) and
   (.data.call.result.structuredContent.modelSettings ==
      {reportedBy:"thread_start",
       model:{requested:"gpt-6.3-astra",reported:"gpt-6.3-astra",status:"confirmed"},
       reasoningEffort:{requested:"high",reported:null,status:"unreported"}}) and
   (.stderr | contains("reported_effort=none, effort_status=unreported)")) and
   (.stderr | contains("WARNING: Codex turn started") | not)'

test_codex_app_case "A different reported reasoning effort is a warned mismatch" \
  "effort-mismatch" \
  '(.data.call.result.isError != true) and
   (.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.data.call.result.structuredContent.modelSettings.model.status == "confirmed") and
   (.data.call.result.structuredContent.modelSettings.reasoningEffort ==
      {requested:"high",reported:"medium",status:"mismatch"}) and
   (.stderr | contains("[mcp-agents] WARNING: Codex turn started (tool=codex, thread=thread-1, reported_by=thread_start,")) and
   (.stderr | contains("requested_effort=high, reported_effort=medium, effort_status=mismatch)"))'

test_codex_app_case "A mid-turn model reroute withdraws the confirmation" \
  "model-rerouted" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.data.call.result.structuredContent.modelSettings ==
      {reportedBy:"model_rerouted",
       model:{requested:"gpt-6.3-astra",reported:"gpt-5.6-terra",status:"rerouted"},
       reasoningEffort:{requested:"high",reported:null,status:"rerouted"}}) and
   (.stderr | contains("[mcp-agents] WARNING: Codex rerouted the model (thread=thread-1, from=gpt-6.3-astra, to=gpt-5.6-terra, reason=highRiskCyberActivity)")) and
   ([.frames[] | select((.method // "") == "model/rerouted")] | length == 0)'

test_codex_app_case "A reroute of another turn on the thread leaves the confirmation alone" \
  "model-rerouted-foreign" \
  '(.data.call.result.structuredContent.modelSettings ==
      {reportedBy:"thread_start",
       model:{requested:"gpt-6.3-astra",reported:"gpt-6.3-astra",status:"confirmed"},
       reasoningEffort:{requested:"high",reported:"high",status:"confirmed"}}) and
   (.stderr | contains("Codex rerouted the model") | not)'

test_codex_app_case "A different reported model is a warned mismatch" \
  "model-mismatch" \
  '(.data.call.result.isError != true) and
   (.data.call.result.structuredContent.modelSettings ==
      {reportedBy:"thread_start",
       model:{requested:"gpt-6.3-astra",reported:"gpt-5.6-terra",status:"mismatch"},
       reasoningEffort:{requested:"high",reported:"high",status:"confirmed"}}) and
   (.stderr | contains("[mcp-agents] WARNING: Codex turn started (tool=codex, thread=thread-1, reported_by=thread_start, requested_model=gpt-6.3-astra, reported_model=gpt-5.6-terra, model_status=mismatch,"))'

test_codex_app_case "Server defaults count as the request when the caller names none" \
  "effort-default" \
  '([.appRequests[] | select(.method == "thread/start")][0].params |
     (.model == "gpt-6.3-astra") and (.config.model_reasoning_effort == "max")) and
   (.data.call.result.structuredContent.modelSettings ==
      {reportedBy:"thread_start",
       model:{requested:"gpt-6.3-astra",reported:"gpt-6.3-astra",status:"confirmed"},
       reasoningEffort:{requested:"max",reported:"max",status:"confirmed"}})' \
  "--model_reasoning_effort max"

test_codex_app_case "A failed Codex job still reports what it ran with" \
  "job-idle" \
  '(.data.status.result.structuredContent.state == "failed") and
   (.data.status.result.structuredContent.modelSettings.reasoningEffort ==
      {requested:"high",reported:"high",status:"confirmed"}) and
   (.data.result.result.isError == true) and
   (.data.result.result.structuredContent |
      [.session,.modelSettings] | all(. != null)) and
   (.data.result.result.structuredContent.session ==
      .data.started.result.structuredContent.session) and
   (.data.result.result.structuredContent.modelSettings ==
      .data.started.result.structuredContent.modelSettings)' \
  "--codex_idle_timeout 0.1"

test_codex_app_case "Codex homes link only allowlisted durable project state" \
  "normal" \
  '(.appSpawns[0] |
     (.homeMode == "700") and (.authMode == "600") and
     (.configMode == "600") and (.modelsMode == "600") and
     (.storage.sessions.symlink == true) and
     (.storage.archived.symlink == true) and
     (.storage.writerLocks.symlink == true) and
     (.storage.goals.symlink == true) and
     (.storage.sessions.mode == "700") and
     (.storage.archived.mode == "700") and
     (.storage.writerLocks.mode == "700") and
     (.storage.goals.mode == "600") and
     ([.storage.sessions.target,.storage.archived.target,
       .storage.writerLocks.target,.storage.goals.target] |
       all(contains("/state/mcp-agents/codex/projects/") and
           (contains("/workspace") | not))))'

test_codex_app_case "The isolated child CODEX_HOME stays outside every served workspace" \
  "normal" \
  '(.serverDir as $root |
    .appSpawns[0].codexHome as $home |
    .appSpawns[0].storage.sessions.target as $sessions |
    ([.appRequests[] | select(.method == "thread/start")][0].params.cwd) as $workspace |
    (($home | startswith($root + "/")) | not) and
    (($home | startswith($sessions + "/")) | not) and
    (($home | startswith($workspace + "/")) | not))'

test_codex_app_case "Codex replies resume durable threads before starting turns" \
  "reply" \
  '(.data.reply.result.structuredContent.threadId == "thread-resume") and
   (.data.reply.result.structuredContent.modelSettings ==
      {reportedBy:"thread_resume",
       model:{requested:null,reported:"gpt-5.6-terra",status:"inherited"},
       reasoningEffort:{requested:null,reported:"max",status:"inherited"}}) and
   (.stderr | contains("Codex turn started (tool=codex-reply, thread=thread-resume, reported_by=thread_resume, requested_model=none, reported_model=gpt-5.6-terra, model_status=inherited, requested_effort=none, reported_effort=max, effort_status=inherited)")) and
   ([.appRequests[] | select(.method == "thread/resume" and
      .params.threadId == "thread-resume" and .params.excludeTurns == true)] | length == 1) and
   ([.appRequests[] | select(.method == "turn/start" and
      .params.threadId == "thread-resume" and
      .params.input == [{type:"text",text:"continue"}])] | length == 1)'

test_codex_app_case "Codex replies resume threads whose history exceeds the frame cap" \
  "reply-history-oversized" \
  '(.data.reply.result.isError != true) and
   (.data.reply.result.structuredContent.threadId == "thread-resume") and
   (.appSpawns | length == 1) and
   (.stderr | contains("frame exceeded") | not)'

test_codex_app_case "An over-cap App Server answer fails only its request" \
  "reply-oversized" \
  '(.data.reply.result.isError == true) and
   (.data.reply.result.structuredContent.code == "codex_app_server_error") and
   (.data.reply.result.structuredContent.message |
     contains("answered thread/resume with a 11.0 MiB frame over the 10 MiB cap")) and
   (.appSpawns | length == 1) and
   (.stderr | contains("restarting child") | not) and
   (.frames | tostring | contains("xxxxxxxxxxxxxxxx") | not)'

test_codex_app_case "An unacknowledged turn start stays outcome-unknown and leased" \
  "turn-start-withheld" \
  '(.data.first.result.isError == true) and
   (.data.first.result.structuredContent.code == "codex_outcome_unknown") and
   (.data.peek.result.structuredContent.turns[0].state == "outcome_unknown") and
   (.data.peek.result.content[0].text |
     contains(", OUTCOME UNKNOWN (not confirmed stopped; may still be writing)") and
     contains("turn(s) have OUTCOME UNKNOWN — NOT confirmed stopped and may still be writing")) and
   (.data.second.result.isError == true) and
   (.data.second.result.structuredContent.code == "codex_thread_busy") and
   ([.appRequests[] | select(.method == "turn/start")] | length == 1) and
   ([.appRequests[] | select(.method == "thread/resume")] | length == 0)'

test_codex_app_case "A delayed turn start is visible as provisional liveness" \
  "turn-start-delayed" \
  '(.data.peek.result.structuredContent.count == 1) and
   (.data.peek.result.structuredContent.turns[0] |
     (.threadId == "thread-1") and (.state == "starting")) and
   ([.data.sidecarsWhileStarting[].turns[] | select(
      .threadId == "thread-1" and .turnId == null and .state == "starting")] |
    length == 1) and
   (.data.call.result.content[0].text == "APP_SERVER_OK")'

test_codex_app_case "A completion racing turn registration is consumed exactly once" \
  "early-complete" \
  '(.data.call.result.content[0].text == "EARLY_OK") and
   (.data.call.result.structuredContent.content == "EARLY_OK") and
   ([.appRequests[] | select(.method == "turn/start")] | length == 1)'

test_codex_app_case "An unmatched early completion expires before turn-id reuse" \
  "early-stale" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.data.call.result | tostring | contains("STALE_EARLY_RESULT") | not)'

test_codex_app_case "Too many unmatched completions fail one generation closed" \
  "early-overflow" \
  '(.data.call.result.isError == true) and
   (.data.call.result.structuredContent.code == "codex_outcome_unknown") and
   (.appSpawns | length == 1) and
   (.stderr | contains("too many unmatched turn completions"))'

test_codex_app_case "MCP cancellation uses direct turn/interrupt and keeps discovery alive" \
  "cancel" \
  '([.appRequests[] | select(.method == "turn/interrupt" and
      .params.threadId == "thread-1" and .params.turnId == "turn-1")] |
   length == 1) and
   (.data.ping.result.content[0].text == "pong")'

test_codex_app_case "A turn canceled before Codex answered turn/start is still interrupted" \
  "cancel-start-answer" \
  '(.data.peekWhileWaiting.result.structuredContent.turns[0].state == "canceling") and
   ([.data.sidecarsWhileWaiting[].turns[] | select(
      .threadId == "thread-1" and .turnId == null and .state == "canceling")] | length == 1) and
   ([.appRequests[] | select(.method == "turn/interrupt" and
      .params.threadId == "thread-1" and .params.turnId == "turn-1")] | length >= 2) and
   (.stderr | contains("interrupt was not confirmed") | not) and
   (.data.released == true) and
   (.data.peekAfter.result.structuredContent.count == 0) and
   ([.data.sidecarsAfter[].turns[]] | length == 0) and
   (.data.reply.result.content[0].text == "APP_SERVER_OK") and
   (.data.canceledResponseCount == 0) and
   (.appSpawns | length == 1)'

test_codex_app_case "A canceled turn start that Codex refuses releases its thread and lease" \
  "cancel-start-error" \
  '(.data.peekWhileWaiting.result.structuredContent.turns[0].state == "canceling") and
   ([.appRequests[] | select(.method == "turn/interrupt")] | length == 0) and
   (.data.released == true) and
   (.data.peekAfter.result.structuredContent.count == 0) and
   (.data.reply.result.content[0].text == "APP_SERVER_OK")'

test_codex_app_case "A canceled turn that finished before its start was answered is not interrupted" \
  "cancel-start-completed" \
  '([.appRequests[] | select(.method == "turn/interrupt")] | length == 0) and
   (.data.released == true) and
   (.data.peekAfter.result.structuredContent.count == 0) and
   (.data.reply.result.content[0].text == "APP_SERVER_OK")'

test_codex_app_case "A canceled turn start that is never answered ends its generation" \
  "cancel-start-silent" \
  '(.data.peekWhileWaiting.result.structuredContent.turns[0].state == "canceling") and
   (.stderr | contains("turn/start timed out after dispatch")) and
   (.data.peekAfter.result.structuredContent.turns[0].state == "outcome_unknown") and
   (.data.reply.result.structuredContent.code == "codex_thread_busy") and
   ([.appRequests[] | select(.method == "turn/start")] | length == 1) and
   ([.appRequests[] | select(.method == "turn/interrupt")] | length == 0)'

test_codex_app_case "A review canceled before Codex answered review/start is still interrupted" \
  "cancel-review-answer" \
  '(.data.peekWhileWaiting.result.structuredContent.turns[0].state == "canceling") and
   ([.appRequests[] | select(.method == "turn/interrupt" and
      .params.threadId == "thread-review" and .params.turnId == "turn-1")] | length >= 2) and
   (.stderr | contains("interrupt was not confirmed") | not) and
   (.data.peekAfter.result.structuredContent.count == 0) and
   (.data.reply.result.content[0].text == "APP_SERVER_OK")'

test_codex_app_case "A detached review canceled in flight is interrupted on its own thread" \
  "cancel-review-detached" \
  '([.appRequests[] | select(.method == "turn/interrupt" and
      .params.threadId == "thread-review-detached" and .params.turnId == "turn-1")] |
   length >= 2) and
   (.stderr | contains("interrupt was not confirmed") | not) and
   (.data.released == true) and
   (.data.reply.result.content[0].text == "APP_SERVER_OK")'

test_codex_app_case "A canceled steer leaves its turn interruptible" \
  "cancel-steer" \
  '(.data.peekAfterSteer.result.structuredContent.turns[0].state == "running") and
   (.data.interrupted == true) and
   ([.appRequests[] | select(.method == "turn/interrupt" and
      .params.threadId == "thread-1" and .params.turnId == "turn-1")] | length == 1) and
   (.data.status.result.structuredContent.state == "canceled")'

test_codex_app_case "Canceled foreground calls settle internally without killing siblings" \
  "cancel-no-native" \
  '(.data.registeredBeforeCancel == true) and
   (.data.canceledWasPending == true) and
   (.data.canceledResponseCount == 0) and
   (.data.cancelElapsedMs >= 200 and .data.cancelElapsedMs < 1000) and
   (.data.sibling.result.content[0].text == "pong") and
   (.data.peek.result.structuredContent.turns[0].state == "canceling") and
   (.data.peek.result.content[0].text |
     contains(", CANCELING (not confirmed stopped)") and
     contains("turn(s) cancelled but NOT confirmed stopped — still writing")) and
   ([.data.sidecarsAfterCancel[].turns[] | select(
      .threadId == "thread-1" and .state == "canceling")] | length == 1) and
   ([.appRequests[] | select(.method == "turn/interrupt")] | length == 1) and
   (.appSpawns | length == 1)'

test_codex_app_case "Cancellation during thread setup clears provisional liveness" \
  "cancel-during-thread-start" \
  '(.data.canceledWasPending == true) and
   (.data.canceledResponseCount == 0) and
   (.data.cancelElapsedMs >= 200 and .data.cancelElapsedMs < 1000) and
   (.data.sibling.result.content[0].text == "pong") and
   ([.data.sidecarsAfterCancel[].turns[] | select(.state == "starting")] | length == 0) and
   ([.appRequests[] | select(.method == "thread/start")] | length == 1) and
   ([.appRequests[] | select(.method == "turn/start")] | length == 0) and
   ([.appRequests[] | select(.method == "turn/interrupt")] | length == 0) and
   (.appSpawns | length == 1)'

test_codex_app_case "Idle timeout interrupts one turn without tearing down App Server" \
  "idle" \
  '(.data.call.result.isError == true) and
   (.data.call.result.structuredContent.modelSettings.reasoningEffort ==
      {requested:"high",reported:"high",status:"confirmed"}) and
   ([.appRequests[] | select(.method == "turn/interrupt")] | length == 1) and
   (.appSpawns | length == 1) and
   (.data.ping.result.content[0].text == "pong")' \
  "--codex_idle_timeout 0.1"

test_codex_app_case "Native goal tools preserve objective, status, budget, and usage" \
  "goals" \
  '([.appRequests[] | select(.method == "thread/goal/set")][0].params ==
      {threadId:"thread-goal",objective:"ship",status:"active",tokenBudget:500}) and
   ([.appRequests[] | select(.method == "thread/goal/get")] | length == 1) and
   ([.appRequests[] | select(.method == "thread/goal/clear")] | length == 1) and
   (.data.set.result.structuredContent.goal.tokensUsed == 12) and
   (.data.get.result.structuredContent.goal.tokenBudget == 500)'

test_codex_app_case "Initial goals become native state before their first turn" \
  "goal-call" \
  '([.appRequests[].method] | index("thread/start")) as $thread |
   ([.appRequests[].method] | index("thread/goal/set")) as $goal |
   ([.appRequests[].method] | index("turn/start")) as $turn |
   ($thread < $goal and $goal < $turn) and
   ([.appRequests[] | select(.method == "thread/goal/set")][0].params |
      (.threadId == "thread-1") and (.objective == "ship safely")) and
   ([.appRequests[] | select(.method == "thread/start")][0].params.config |
      (.features.multi_agent == true) and (.agents.enabled == true)) and
   (.appRequests | tostring | contains("allow_subagents") | not)'

test_codex_app_case "A server goal works on a newer Codex version" \
  "goal-default-newer" \
  '(.data.call.result.isError != true) and
   (.appSpawns[0].storage.goals.symlink == true) and
   ([.appRequests[] | select(.method == "thread/start")] | length == 1) and
   ([.appRequests[] | select(.method == "thread/goal/set")] | length == 1) and
   ([.appRequests[] | select(.method == "turn/start")] | length == 1)' \
  "--goal DEFAULT"

test_codex_app_case "Steering targets the wrapper-tracked active turn" \
  "steer" \
  '([.appRequests[] | select(.method == "turn/steer")][0].params |
      (.threadId == "thread-1") and (.expectedTurnId == "turn-1") and
      (.input == [{type:"text",text:"new direction"}])) and
   (.data.steer.result.isError != true)'

test_codex_app_case "Codex peek preserves liveness identity without prompt leakage" \
  "peek" \
  '(.data.peek.result.structuredContent.count == 1) and
   (.data.peek.result.structuredContent.turns[0] |
      (.tool == "codex") and (.threadId == "thread-1") and
      (.cwd | endswith("/workspace")) and (.cwdInferred == false) and
      (has("jobId")) and
      (has("requestId") | not)) and
   (.data.peek.result | tostring | contains("PRIVATE_PEEK_PROMPT") | not) and
   (.data.peek.result | tostring | test("modelSettings|reasoningEffort") | not) and
   ([.appRequests[] | select(.method == "turn/interrupt")] | length == 1)'

test_codex_app_case "An empty Codex peek preserves its non-termination warning" \
  "peek-empty" \
  '(.appSpawns == []) and
   (.data.peek.result.structuredContent.count == 0) and
   (.data.peek.result.content[0].text ==
     "No Codex turn is in flight. This is not evidence one finished — an abandoned turn keeps running with nothing left to report.") and
   (.data.filtered.result.content[0].text ==
     "No matching Codex turn is in flight. This is not evidence one finished — an abandoned turn keeps running with nothing left to report.")'

test_codex_app_case "Codex peek marks a reply workspace as inherited" \
  "peek-reply" \
  '(.data.initial.result.content[0].text == "APP_SERVER_OK") and
   (.data.started.result.structuredContent.modelSettings.reportedBy == "thread_resume") and
   (.data.peek.result.structuredContent.turns[0] |
     (.tool == "codex-reply") and (.threadId == "thread-1") and
     (.cwd | endswith("/workspace")) and (.cwdInferred == true)) and
   (.data.peek.result.content[0].text | contains("(inherited)")) and
   ([.appRequests[] | select(.method == "turn/interrupt")] | length == 1)'

test_codex_app_case "Codex jobs preserve pre-App-Server polling metadata" \
  "job-compat" \
  '(.data.caughtUp.result.structuredContent.state == "running") and
   (.data.defaultWait.result.structuredContent.state == "running") and
   (.data.defaultWaitElapsedMs >= 300 and .data.defaultWaitElapsedMs < 1500) and
   (.data.pendingResult.result.structuredContent as $pending |
     ($pending.resultAvailable == false) and
     ($pending.next.tool == "codex-status") and
     ($pending.next.arguments.jobId == .data.started.result.structuredContent.jobId) and
     ($pending.next.arguments.cursor == .data.defaultWait.result.structuredContent.cursor)) and
   (.data.capacity.result |
     (.isError == true) and
     (.structuredContent.code == "capacity_exceeded") and
     (.structuredContent.activeJobs == 1) and
     (.structuredContent.retainedJobs == 1) and
     (.structuredContent.maxActiveJobs == 1) and
     (.structuredContent.maxRetainedJobs == 2))' \
  "--codex_status_interval 0.5"

test_codex_app_case "Codex jobs preserve status, commentary, and result contracts" \
  "job" \
  '(.data.started.result.structuredContent.jobId | type == "string") and
   (.data.started.result | tostring | contains("app/") | not) and
   (.data.started.result.structuredContent.modelSettings.reasoningEffort ==
      {requested:"high",reported:"high",status:"confirmed"}) and
   (.data.status.result.structuredContent.modelSettings ==
      .data.started.result.structuredContent.modelSettings) and
   (.data.result.result.structuredContent.modelSettings ==
      .data.started.result.structuredContent.modelSettings) and
   (.data.status.result.structuredContent.state == "completed") and
   (.data.result.result.structuredContent.state == "completed") and
   (.data.result.result.structuredContent.text == "APP_SERVER_OK") and
   (.data.result.result.content[0].text == "APP_SERVER_OK")'

test_codex_app_case "A second writer cannot start on an active Codex thread" \
  "busy" \
  '(.data.reply.result.isError == true) and
   (.data.reply.result.structuredContent.code == "codex_thread_busy") and
   ([.appRequests[] | select(.method == "turn/start")] | length == 1)'

test_codex_app_case "Review tools use the stable native target union" \
  "review" \
  '([.appRequests[] | select(.method == "review/start")][0].params ==
      {threadId:"thread-review",target:{type:"baseBranch",branch:"main"},delivery:"inline"}) and
   (.data.review.result.structuredContent.modelSettings ==
      {reportedBy:"review_source_thread",
       model:{requested:null,reported:"gpt-5.6-terra",status:"inherited"},
       reasoningEffort:{requested:null,reported:"max",status:"inherited"}}) and
   (.data.review.result.content[0].text == "REVIEW_OK")'

test_codex_app_case "Exited review-mode items become the public review result" \
  "review-exited" \
  '(.data.review.result.isError != true) and
   (.data.review.result.content[0].text == "REVIEW_FROM_EXITED_MODE") and
   (.data.review.result.structuredContent.content == "REVIEW_FROM_EXITED_MODE")'

test_codex_app_case "Detached review threads retain an exclusive writer lease" \
  "detached-review" \
  '(.data.started.result.isError != true) and
   (.data.started.result.structuredContent.modelSettings.reportedBy == "review_source_thread") and
   (.data.reply.result.isError == true) and
   (.data.reply.result.structuredContent.code == "codex_thread_busy") and
   ([.appRequests[] | select(.method == "review/start")][0].params.delivery == "detached") and
   ([.appRequests[] | select(.method == "thread/resume" and
      .params.threadId == "thread-review-detached")] | length == 0) and
   ([.appRequests[] | select(.method == "turn/interrupt" and
      .params.threadId == "thread-review-detached")] | length == 1)'

test_codex_app_case "Thread tools map to stable history and lifecycle methods" \
  "threads" \
  '([.appRequests[] | select(.method == "thread/list")][0].params |
      (.cwd | endswith("/workspace")) and (.limit == 10) and
      (.archived == false) and (.useStateDbOnly == true) and
      (.sourceKinds == ["vscode","appServer","subAgentReview"])) and
   (.data.list.result.structuredContent.threads[0].id == "thread-listed") and
   (.data.list.result.structuredContent.threads[0].preview == "stub preview") and
   ([.appRequests[] | select(.method == "thread/read")][0].params.includeTurns == false) and
   ([.appRequests[] | select(.method == "thread/turns/list")][0].params ==
      {threadId:"thread-listed",cursor:null,limit:5,sortDirection:"asc",itemsView:"summary"}) and
   ([.appRequests | to_entries[] | select(.value.method == "thread/resume" and
      .value.params == {threadId:"thread-listed",excludeTurns:true}) | .key][0] as $resume |
    [.appRequests | to_entries[] | select(.value.method == "thread/turns/list") | .key][0] as $list |
    $resume != null and $list != null and $resume < $list) and
   (.data.read.result.structuredContent | tostring | contains("SECRET_COMMAND") | not) and
   ([.appRequests[] | select(.method == "thread/unsubscribe" and
      .params.threadId == "thread-listed")] | length >= 1) and
   (.data.read.result.structuredContent.thread.nextCursor == "cursor-next") and
   (.data.read.result.structuredContent | tostring | contains("ASK_OK")) and
   ([.appRequests[] | select(.method == "thread/fork")][0].params | .lastTurnId == "turn-read" and .excludeTurns == true) and
   ([.appRequests[].method | select(. == "thread/archive")] | length == 1) and
   ([.appRequests[].method | select(. == "thread/unarchive")] | length == 1) and
   (.data.read.result.structuredContent | tostring | contains("READ_OK")) and
   (.data.read.result.structuredContent.thread.reasoningEffort == "medium") and
   (.data.list.result.structuredContent.threads[0].reasoningEffort == "medium") and
   (.data.fork.result.structuredContent.thread.reasoningEffort == "medium") and
   (.data.read.result.structuredContent | del(.thread.reasoningEffort) | tostring |
     contains("reasoning") | not) and
   (.data.read.result.structuredContent | tostring | contains("SECRET_REASONING") | not)'

test_codex_app_case "Thread history reads legacy threads in place and explains archived ones" \
  "threads-archived" \
  '(.data.archivedRead.result.isError == true) and
   (.data.archivedRead.result.structuredContent.message |
     contains("is archived; restore it with codex-thread-unarchive")) and
   (.data.unarchive.result.isError != true) and
   (.data.legacyRead.result.isError != true) and
   (.data.legacyRead.result.structuredContent | tostring | contains("READ_OK")) and
   ([.appRequests[] | select(.method == "thread/resume" and
      .params.threadId == "thread-legacy")] | length == 0) and
   ([.appRequests[] | select(.method == "thread/turns/list" and
      .params.threadId == "thread-legacy")] | length == 1) and
   (.appSpawns | length == 1)'

# Thread release: a finished thread is unsubscribed so Codex can unload it and
# stop its per-thread MCP servers; an active goal keeps it loaded.
test_codex_app_case "A finished thread is released only after its turn completed" \
  "normal" \
  '([.appRequests[] | select(.method == "thread/unsubscribe") | .params] ==
      [{threadId:"thread-1"}]) and
   ([.appTimeline[] | "\(.dir) \(.method) \(.threadId)"] |
      index("out turn/completed thread-1") as $done |
      index("in thread/goal/get thread-1") as $goal |
      index("in thread/unsubscribe thread-1") as $release |
      ($done != null) and ($goal != null) and ($release != null) and
      ($done < $goal) and ($goal < $release)) and
   (.data.call.result.content[0].text == "APP_SERVER_OK")'

test_codex_app_case "A goal continuation keeps its thread loaded until that turn completes" \
  "goal-continuation" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.data.unsubscribesAtResult == 0) and
   (.data.releasedAfterGoal == true) and
   ([.appTimeline[] | "\(.dir) \(.method) \(.threadId) \(.turnId)"] |
      index("out thread/goal/updated thread-1 turn-goal-1") as $goalDone |
      index("out turn/completed thread-1 turn-goal-1") as $turnDone |
      index("in thread/unsubscribe thread-1 null") as $release |
      ($goalDone != null) and ($turnDone != null) and ($release != null) and
      ($goalDone < $turnDone) and ($turnDone < $release)) and
   (.data.peek.result.structuredContent.turns | length == 0)'

test_codex_app_case "Clearing a held goal lets its thread be released" \
  "goal-held-clear" \
  '(.data.unsubscribesBeforeClear == 0) and
   (.data.clear.result.isError != true) and
   (.data.releasedAfterClear == true)'

test_codex_app_case "A thread whose active goal is not continued is released after the idle grace" \
  "goal-stuck" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.data.unsubscribesAtResult == 0) and
   (.data.releasedAfterGrace == true)'

test_codex_app_case "Threads started with allow_subagents stay loaded" \
  "subagents-held" \
  '(.data.call.result.isError != true) and
   (.data.unsubscribes == 0)'

test_codex_app_case "Detached reviews release the review thread and its source" \
  "detached-review-release" \
  '(.data.review.result.isError != true) and
   (.data.releasedBoth == true)'

test_codex_app_case "Setting an active goal re-subscribes a released thread and releases it later" \
  "goal-set-resume" \
  '(.data.goal.result.isError != true) and
   (.data.releasedAgain == true) and
   ([.appRequests[] | select(.params.threadId == "thread-1" and
      (.method == "thread/unsubscribe" or .method == "thread/resume" or
       .method == "thread/goal/set")) | .method] ==
      ["thread/unsubscribe","thread/resume","thread/goal/set","thread/unsubscribe"])'

test_codex_app_case "A goal set while Codex is unloading the thread still ends in a release" \
  "goal-set-closing" \
  '(.data.goal.result.isError != true) and
   ([.appRequests[] | select(.method == "thread/resume")] | length == 2) and
   (.data.releasedAgain == true)'

test_codex_app_case "A thread whose goal cannot be read is released after the idle grace" \
  "goal-get-error" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.data.unsubscribesAtResult == 0) and
   (.data.releasedAfterGrace == true)'

test_codex_app_case "A thread started by a canceled call is still released" \
  "thread-start-late-cancel" \
  '(.data.released == true)'

test_codex_app_case "A canceled start answered within the cancel grace is still released" \
  "thread-start-late-in-grace" \
  '(.data.released == true)'

test_codex_app_case "A canceled start with allow_subagents is released like any idle thread" \
  "thread-start-late-cancel-subagents" \
  '(.data.released == true)'

test_codex_app_case "A goal-set whose resume is canceled still releases the thread" \
  "goal-set-resume-canceled" \
  '(.data.releasedAgain == true)'

test_codex_app_case "A goal set after Codex reported the thread unloaded does not load it" \
  "goal-set-after-notloaded" \
  '(.data.goal.result.isError != true) and
   ([.appRequests[] | select(.method == "thread/resume")] | length == 0)'

test_codex_app_case "A goal-set resume dropped by thread/closed and then canceled still releases" \
  "goal-set-closed-canceled" \
  '(.data.releasedAgain == true)'

test_codex_app_case "A canceled resume answered late after thread/closed is released again" \
  "goal-set-resume-late-cancel" \
  '(.data.releasedAfterLateAnswer == true)'

test_codex_app_case "A timed-out resume answered late after thread/closed is released again" \
  "goal-set-resume-late-timeout" \
  '(.data.goal.result.isError == true) and
   (.data.releasedAfterLateAnswer == true)'

test_codex_app_case "A goal set on a released thread Codex no longer has loaded does not load it" \
  "goal-set-read-notloaded" \
  '(.data.goal.result.isError != true) and
   ([.appRequests[] | select(.method == "thread/read")] | length == 1) and
   ([.appRequests[] | select(.method == "thread/resume")] | length == 0)'

test_codex_app_case "A goal set after archiving the thread does not load it" \
  "goal-set-after-archive" \
  '(.data.archive.result.isError != true) and
   ([.appRequests[] | select(.method == "thread/resume")] | length == 0)'

test_codex_app_case "A canceled resume still releases its thread" \
  "resume-canceled" \
  '(.data.released == true)'

test_codex_app_case "A fork is released once it is created" \
  "threads" \
  '([.appRequests[] | select(.method == "thread/unsubscribe") | .params.threadId] ==
      ["thread-listed", "thread-forked"])'

test_codex_app_case "A background job releases its thread when the turn completes" \
  "release-job" \
  '(.data.status.result.structuredContent.state == "completed") and
   (.data.released == true) and
   ([.appRequests[] | select(.method == "thread/unsubscribe") | .params.threadId] ==
      ["thread-1"])'

test_codex_app_case "Inline reviews release the reviewed thread" \
  "review" \
  '(.data.review.result.content[0].text == "REVIEW_OK") and
   ([.appRequests[] | select(.method == "thread/unsubscribe") | .params.threadId] ==
      ["thread-review"])'

test_codex_app_case "Interrupted turns release their thread; unfinished ones never do" \
  "cancel" \
  '([.appRequests[] | select(.method == "thread/unsubscribe") | .params.threadId] ==
      ["thread-1"]) and
   ([.appRequests[].method] |
      index("turn/interrupt") as $interrupt |
      index("thread/unsubscribe") as $release |
      ($interrupt != null) and ($release != null) and ($interrupt < $release))'

test_codex_app_case "A turn whose native completion never arrives keeps its thread" \
  "cancel-no-native" \
  '([.appRequests[] | select(.method == "thread/unsubscribe")] | length == 0)'

test_codex_app_case "A reply re-subscribes a released thread and releases it again" \
  "reply-after-release" \
  '(.data.reply.result.isError != true) and
   ([.appRequests[] | select(.params.threadId == "thread-1" and
      (.method == "turn/start" or .method == "thread/unsubscribe" or
       .method == "thread/resume")) | .method] ==
      ["turn/start","thread/unsubscribe","thread/resume","turn/start","thread/unsubscribe"])'

test_codex_app_case "A reply retries a thread that Codex is still unloading" \
  "resume-closing-once" \
  '(.data.reply.result.isError != true) and
   (.data.reply.result.content[0].text == "APP_SERVER_OK") and
   ([.appRequests[] | select(.method == "thread/resume")] | length == 2)'

test_codex_app_case "A failing unsubscribe never changes results or the generation" \
  "unsubscribe-error" \
  '(.data.first.result.content[0].text == "APP_SERVER_OK") and
   (.data.reply.result.isError != true) and
   (.appSpawns | length == 1) and
   (.stderr | contains("unsubscribe failed")) and
   (.stderr | contains("UnhandledRejection") | not)'

test_codex_app_case "An unanswered unsubscribe never delays the caller" \
  "unsubscribe-withheld" \
  '(.data.first.result.content[0].text == "APP_SERVER_OK") and
   (.data.firstElapsedMs < 1000) and
   (.data.reply.result.isError != true) and
   (.appSpawns | length == 1)'

test_codex_app_case "A thread whose turn never started is released" \
  "turn-start-error" \
  '(.data.first.result.isError == true) and
   (.data.reply.result.isError != true) and
   ([.appRequests[] | select(.method == "thread/unsubscribe") | .params.threadId] ==
      ["thread-1","thread-1"])'

test_codex_app_case "An unacknowledged archive remains outcome-unknown and leased" \
  "archive-withheld" \
  '(.data.first.result.isError == true) and
   (.data.first.result.structuredContent.code == "codex_outcome_unknown") and
   (.data.second.result.isError == true) and
   (.data.second.result.structuredContent.code == "codex_thread_busy") and
   ([.appRequests[] | select(.method == "thread/archive")] | length == 1) and
   ([.appRequests[] | select(.method == "thread/unarchive")] | length == 0)'

test_codex_app_case "Prompting policies reject blocking calls without elicitation" \
  "approval-no-elicit" \
  '(.data.result.result.isError == true) and
   (.data.result.result.structuredContent.code == "codex_interaction_requires_background") and
   ([.appRequests[] | select(.method == "thread/start")] | length == 0)' \
  "--approval_policy on-request"

test_codex_app_case "Command approvals round-trip through MCP elicitation" \
  "approval" \
  '([.frames[] | select(.method == "elicitation/create")] | length == 1) and
   ([.appRequests[] | select(.id == "approval-1")][0].result.decision == "accept") and
   (.data.result.result.content[0].text == "INTERACTION_OK")' \
  "--approval_policy on-request"

test_codex_modern_interaction_case \
  "Modern structured input resumes one native turn through input_required" \
  "question" \
  '(.elicitationCount == 1) and
   (.inputRequiredFrames | length == 1) and
   ([.appRequests[] | select(.method == "thread/start")] | length == 1) and
   ([.appRequests[] | select(.method == "turn/start")] | length == 1) and
   ([.appRequests[] | select(.method == "thread/resume")] | length == 0) and
   ([.appRequests[] | select(.id == "question-1")][0].result.answers.choice.answers == ["Ship"]) and
   (.result.content[0].text == "INTERACTION_OK") and
   (.result.structuredContent.modelSettings.reasoningEffort.status == "confirmed") and
   (([.serverFrames, .clientFrames] | tostring) | contains("question-1") | not) and
   (.decodedRequestStates | length == 1) and
   ([.decodedRequestStates[]?.p | keys] == [["bridgeSessionId","callHash","interactionId","toolName","turnId","v"]]) and
   ((.decodedRequestStates | tostring) |
     test("PRIVATE_MODERN_PROMPT|Pick one|Ship|INTERACTION_OK|dangerous"; "i") | not) and
   (.unkeyedCallHash | test("^[0-9a-f]{64}$")) and
   (.decodedRequestStates[0].p.callHash | test("^[0-9a-f]{64}$")) and
   (.decodedRequestStates[0].p.callHash != .unkeyedCallHash)'

test_codex_modern_interaction_case \
  "Modern foreground input without elicitation fails closed without replay" \
  "question-no-elicit" \
  '(.elicitationCount == 0) and
   (.inputRequiredFrames | length == 0) and
   (.result.isError == true) and
   (.result.structuredContent.code == "codex_interaction_requires_background") and
   ([.appRequests[] | select(.method == "thread/start")] | length == 1) and
   ([.appRequests[] | select(.method == "turn/start")] | length == 1) and
   ([.appRequests[] | select(.method == "thread/resume")] | length == 0) and
   ([.appRequests[] | select(.method == "turn/interrupt")] | length == 1)'

test_codex_app_case "Structured questions round-trip without leaking native ids" \
  "question" \
  '([.frames[] | select(.method == "elicitation/create")] | length == 1) and
   ([.appRequests[] | select(.id == "question-1")][0].result.answers.choice.answers == ["Ship"]) and
   (.data.result.result.content[0].text == "INTERACTION_OK") and
   (.frames | tostring | contains("question-1") | not)' \
  "--approval_policy on-request"

test_codex_app_case "Secret App Server questions fail closed without storage or disclosure" \
  "secret-question" \
  '(.data.result.result.isError == true) and
   (.data.result.result.structuredContent.code == "codex_secret_input_unsupported") and
   (.frames | tostring | contains("SENSITIVE_SECRET_PROMPT") | not) and
   ([.appRequests[] | select(.method == "turn/interrupt")] | length == 1)' \
  "--approval_policy on-request"

test_codex_app_case "Permission requests fail typed with the native empty permission set" \
  "permission" \
  '(.data.result.result.isError == true) and
   (.data.result.result.structuredContent.code == "codex_permissions_unsupported") and
   ([.appRequests[] | select(.id == "permission-1")][0].result == {permissions:{}}) and
   ([.appRequests[] | select(.method == "turn/interrupt")] | length == 1)'

test_codex_app_case "Foreground user input without elicitation fails immediately" \
  "question-no-elicit" \
  '(.data.result.result.isError == true) and
   (.data.result.result.structuredContent.code == "codex_interaction_requires_background") and
   (.data.elapsedMs < 750) and
   ([.frames[] | select(.method == "elicitation/create")] | length == 0) and
   ([.appRequests[] | select(.id == "question-1")][0].result == {answers:{}}) and
   ([.appRequests[] | select(.method == "turn/interrupt")] | length == 1)'

test_codex_app_case "Interaction expiry is capped by the turn hard deadline" \
  "interaction-timeout" \
  '(.data.result.result.isError == true) and
   ((.data.result.result.structuredContent.code == "codex_interaction_timeout") or
    (.data.result.result.content[0].text |
      contains("Fulfilling input required by '\''tools/call'\'' failed: Request timed out"))) and
   (.data.elapsedMs >= 100 and .data.elapsedMs < 1000) and
   ([.frames[] | select(.method == "elicitation/create")] | length == 1) and
   ([.appRequests[] | select(.id == "question-1")][0].result == {answers:{}}) and
   ([.appRequests[] | select(.method == "turn/interrupt")] | length == 1)' \
  "--timeout 0.25"

test_codex_app_case "Background approvals remain resolvable through the queue" \
  "queued-interaction" \
  '(.data.started.result.structuredContent.jobId | type == "string") and
   (.data.interactions.result.structuredContent.interactions | length == 1) and
   (.data.resolved.result.isError != true) and
   ([.appRequests[] | select(.id == "approval-1")][0].result.decision == "accept") and
   (.data.status.result.structuredContent.state == "completed") and
   (.frames | tostring | contains("approval-1") | not)' \
  "--approval_policy on-request"

test_codex_app_case "A deferred foreground question never strands its turn rejection" \
  "deferred-question-die" \
  '(.data.result.error.code == -32602) and
   (.data.result.error.data.reason == "invalid_foreground_interaction_state") and
   (.data.ping.result.content[0].text == "pong") and
   ([.frames[] | select(.method == "elicitation/create")] | length == 1) and
   (.stderr | contains("UnhandledRejection") | not) and
   (.stderr | test("shutting down Codex App Server runtime \\((stdin-end|transport-close)\\)"))' \
  "--approval_policy on-request"

test_codex_app_case "Foreground interactions stay out of the background queue" \
  "foreground-interaction-hidden" \
  '([.frames[] | select(.method == "elicitation/create")] | length == 1) and
   (.data.duringRound.result.structuredContent.count == 0) and
   (.data.duringRound.result.structuredContent.interactions == []) and
   (.data.duringRound.result.content[0].text == "No pending Codex interactions.") and
   (.data.result.result.content[0].text == "INTERACTION_OK")' \
  "--approval_policy on-request"

test_codex_app_case "Child death fails one generation and never replays its turn" \
  "die-first" \
  '(.appSpawns | length == 2) and
   (.appSpawns[0].codexHome != .appSpawns[1].codexHome) and
   (.appSpawns[0].storage.sessions.target == .appSpawns[1].storage.sessions.target) and
   (.appSpawns[0].storage.archived.target == .appSpawns[1].storage.archived.target) and
   (.appSpawns[0].storage.writerLocks.target == .appSpawns[1].storage.writerLocks.target) and
   (.appSpawns[0].storage.goals.target == .appSpawns[1].storage.goals.target) and
   (.data.first.result.isError == true) and
   (.data.first.result.structuredContent.code == "codex_outcome_unknown") and
   (.data.second.result.content[0].text == "APP_SERVER_OK") and
   ([.appRequests[] | select(.method == "turn/start") |
      .params.input[0].text] == ["FIRST_MUST_NOT_REPLAY","SECOND_OK"])'

test_codex_app_case "Generation teardown discards unregistered completion state" \
  "early-die-first" \
  '(.appSpawns | length == 2) and
   (.data.first.result.isError == true) and
   (.data.first.result.structuredContent.code == "codex_outcome_unknown") and
   (.data.second.result.content[0].text == "APP_SERVER_OK") and
   (.data.second.result | tostring | contains("STALE_DEAD_RESULT") | not)'

test_codex_app_bridge_restart \
  "Codex replies leave the project's MCP servers out after a bridge restart" \
  '{"local":{"command":"project-server"}}'
test_codex_app_bridge_restart \
  "Durable sessions resume across fresh bridge processes"
test_codex_app_cross_bridge_busy \
  "Shared leases reject a concurrent writer from another bridge"
test_codex_app_stale_lease_race \
  "Simultaneous stale-lease takeover elects exactly one writer"

test_codex_app_case "Retention clears goals on a newer Codex version" \
  "retention-newer" \
  '(.data.restrictions == [false,true]) and
   (.appSpawns[0].storage.goals.symlink == true) and
   ([.appRequests[] |
      select(.method == "thread/list" and .params.limit == 100) |
      .params | {archived,useStateDbOnly,sourceKinds}] == [
        {archived:false,useStateDbOnly:false,
         sourceKinds:["appServer","subAgentReview"]},
        {archived:true,useStateDbOnly:false,
         sourceKinds:["appServer","subAgentReview"]}
      ]) and
   ([.appRequests[] | select(.method == "thread/delete" and
      .params.threadId == "thread-expired")] | length == 1) and
   ([.appRequests[] | select(.method == "thread/delete" and
      .params.threadId == "thread-archived-expired")] | length == 1) and
   ([.appRequests[] | select(.method == "thread/delete" and
      .params.threadId == "thread-fresh")] | length == 0) and
   ([.appRequests[] | select(.method == "thread/delete" and
      .params.threadId == "thread-vscode-expired")] | length == 0) and
   ([.appRequests[] | select(.method == "thread/goal/clear" and
      .params.threadId == "thread-expired")] | length == 1) and
   ([.appRequests[] | select(.method == "thread/goal/clear" and
      .params.threadId == "thread-archived-expired")] | length == 1) and
   ([.appRequests[] | select(
      (.method == "thread/goal/clear" or .method == "thread/delete") and
      .params.threadId == "thread-archived-expired") | .method] ==
      ["thread/goal/clear","thread/delete"]) and
   ([.appRequests[] | select(.method == "thread/goal/clear" and
      .params.threadId == "thread-vscode-expired")] | length == 0)' \
  "--codex-session-retention-days 1"

test_codex_app_case "Retention journal recovery clears a native missing thread" \
  "retention-journal" \
  '(.data.journalExists == false) and
   ([.appRequests[] | select(.method == "thread/delete" and
      .params.threadId == "thread-missing")] | length == 1) and
   ([.appRequests[] | select(.method == "thread/goal/clear" and
      .params.threadId == "thread-missing")] | length == 1)' \
  "--codex-session-retention-days 1"

test_codex_app_case "Structured unauthorized events latch future Codex turns" \
  "auth" \
  '(.data.first.result.isError == true) and
   (.data.first.result.structuredContent.code == "codex_auth_invalidated") and
   (.data.second.result.isError == true) and
   (.data.second.result.structuredContent.code == "codex_auth_invalidated") and
   ([.appRequests[] | select(.method == "turn/start")] | length == 1) and
   (.frames | tostring | contains("SECRET") | not) and
   ([.frames[] | select(.method == "codex/event")] | length == 0)'

test_codex_app_case "Split App Server frames reassemble without raw event forwarding" \
  "split" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   ([.frames[] | select(.method == "codex/event")] | length == 0)'

test_codex_app_case "Completed agent items are authoritative over streamed deltas" \
  "delta-diff" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.data.call.result.structuredContent.content == "APP_SERVER_OK") and
   (.data.call.result | tostring | contains("COMMENTARY_ONLY") | not)'

test_codex_app_case "Codex progress names reads, edits, and programs but never arguments" \
  "progress-detailed" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   ([.frames[] | select(.method == "notifications/progress") | .params] as $progress |
     ([$progress[].message] | join("\n")) as $all |
     ($progress | length > 5) and
     ($progress | all(.progressToken == "codex-progress" and (.message | startswith("Codex: ")))) and
     ([$progress[].progress] | . == (sort | unique)) and
     ($all | contains("Inspecting the claim race")) and
     ($all | contains("read a.rb")) and
     ($all | contains("ran curl")) and
     ($all | contains("ran git grep")) and
     ($all | contains("ran bundle exec rspec")) and
     ($all | contains("ran echo")) and
     ($all | contains("hunter2") | not) and
     ($all | contains("edited b.rb")) and
     ($all | test("SECRET|SUMMARY_BODY") | not) and
     ([$progress[].message | select(startswith("Codex: Checking the ") and (contains("claim") | not))] | length == 0) and
     ([$progress[].message | select(startswith("Codex: cursor claim path"))] | length == 0) and
     ([$progress[].message | select(. == "Codex: Checking the cursor claim path [5 cmds, 1 file edited]")] | length == 2) and
     ($progress[-1].message == "Codex: Checking the cursor claim path [5 cmds, 1 file edited]"))'

test_codex_app_case "Minimal Codex progress keeps the content-free command vocabulary" \
  "progress-minimal" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   ([.frames[] | select(.method == "notifications/progress") | .params.message] |
     join("\n") as $all |
     ($all | contains("running command")) and
     ($all | contains("file changes finished")) and
     ($all | test("Inspecting|a\\.rb|b\\.rb|curl|git grep|echo|rspec|hunter2|SECRET") | not) and
     (.[-1] == "Codex: Checking the cursor claim path [5 cmds, 1 file edited]"))'

test_codex_app_case "Bounded diagnostic noise is quarantined to stderr" \
  "noise" \
  '(.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.rawLines | map(contains("codex diagnostic")) | any | not) and
   (.stderr | contains("codex diagnostic"))'

test_codex_app_case "Malformed App Server JSON fails the generation closed" \
  "malformed" \
  '(.data.call.result.isError == true) and
   (.data.call.result.structuredContent.code == "codex_outcome_unknown")'

test_codex_app_case "An oversized App Server progress frame is dropped and the turn finishes" \
  "oversized-complete" \
  '(.data.call.result.isError != true) and
   (.data.call.result.content[0].text == "APP_SERVER_OK") and
   (.appSpawns | length == 1) and
   (.stderr | contains("dropped a 11.0 MiB Codex App Server item/agentMessage/delta notification")) and
   (.stderr | contains("restarting child") | not) and
   (.frames | tostring | contains("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx") | not) and
   ((.frames | tostring | length) < 100000)'

test_codex_app_case "A dropped oversized answer fails only its turn" \
  "oversized-answer" \
  '(.data.call.result.isError == true) and
   (.data.call.result.structuredContent.code == "codex_turn_failed") and
   (.data.call.result.structuredContent.message |
     contains("answer exceeded the 10 MiB frame cap and was dropped")) and
   (.appSpawns | length == 1) and
   (.stderr | contains("restarting child") | not) and
   (.frames | tostring | contains("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx") | not)'

test_codex_app_case "A later answer replaces one dropped over the frame cap" \
  "oversized-answer-recovered" \
  '(.data.call.result.isError != true) and
   (.data.call.result.content[0].text == "LATE_OK") and
   (.appSpawns | length == 1)'

test_codex_app_case "An oversized approval request is refused and its turn interrupted, without a restart" \
  "oversized-request" \
  '(.data.call.result.isError == true) and
   (.data.call.result.structuredContent.code == "codex_turn_failed") and
   (.data.call.result.structuredContent.message |
     contains("approval request over the 10 MiB frame cap")) and
   ([.appRequests[] | select(.id == "approval-huge" and .result == {decision:"cancel"})] |
     length == 1) and
   ([.appRequests[] | select(.method == "turn/interrupt")] | length == 1) and
   (.appSpawns | length == 1) and
   (.stderr | contains("declined a 11.0 MiB Codex App Server item/commandExecution/requestApproval request")) and
   (.frames | tostring | contains("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx") | not)'

test_codex_app_case "An oversized answer to a dispatched mutation restarts the generation" \
  "oversized-start" \
  '(.data.call.result.isError == true) and
   (.data.call.result.structuredContent.code == "codex_outcome_unknown") and
   (.data.call.result.structuredContent.message | contains("sent a frame over 10 MiB")) and
   ([.stderr | scan("frame exceeded 10 MiB; restarting child")] | length == 1) and
   (.frames | tostring | contains("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx") | not)'

test_codex_app_case "An unroutable oversized App Server frame still restarts the generation" \
  "oversized-unrouted" \
  '(.data.call.result.isError == true) and
   (.data.call.result.structuredContent.code == "codex_outcome_unknown") and
   ([.stderr | scan("frame exceeded 10 MiB; restarting child")] | length == 1) and
   (.frames | tostring | contains("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx") | not)'

test_codex_app_case "Closed schemas reject invalid calls before App Server work" \
  "invalid" \
  '(all(.data.daybreak,.data.daybreakStart; .result.structuredContent.code == "unknown_tool")) and
   (.data.invalid.error.code == -32602) and
   (.data.oldModel.error.code == -32602) and
   (.data.oldModel.error.data.issues | map(.argument) == ["model"]) and
   (.data.badGoal.error.code == -32602) and
   (.data.badResolve.error.code == -32602) and
   ([.appRequests[] | select(.method == "thread/start" or
      .method == "thread/goal/set")] | length == 0)'

# Browser resolver and passthrough process-boundary tests. The npx resolver and
# all remaining browser cases use PID-registering downstream/helper stubs, so
# they run anywhere. The FIRST case is different: it starts the REAL
# package-local chrome-devtools-mcp, whose own engines floor rises as the
# unpinned dependency tracks latest. mcp-agents now requires `>=26` so this
# normally passes; the gate stays as a guard for anyone running the suite on an
# older node than the package supports.
browser_local_node_ok=1
if ! node -e '
  const [maj, min] = process.versions.node.split(".").map(Number);
  process.exit(maj > 20 || (maj === 20 && min >= 19) ? 0 : 1);
' 2>/dev/null; then
  browser_local_node_ok=0
fi
if [ "$browser_local_node_ok" -eq 1 ]; then
  test_browser_local_resolution \
    "browser defaults to the package-local downstream without npx"
else
  echo "(Skipping package-local browser resolver test — node $(node -p 'process.versions.node') is below the chrome-devtools-mcp engines floor)"
fi
test_browser_npx_resolution \
  "published browser install invokes the unpinned npx fallback"
test_browser_case "browser startup, argv, lazy acquire, warnings, and shutdown release" \
  "normal" "normal" "ready" "10" "3" \
  'def arg_after($argv; $flag): $argv[(($argv | index($flag)) + 1)];
   (.driverError == null) and (.spawns | length == 1) and
   (.leaseCalls | map(.args[0]) == ["acquire","release"]) and
   (.spawns[0].at <= .leaseCalls[0].at) and
   (.spawns[0] as $spawn | .leaseCalls[0] as $acquire |
     (arg_after($spawn.argv; "--browserUrl") |
       startswith("http://127.0.0.1:")) and
     (arg_after($spawn.argv; "--browserUrl") ==
       ("http://127.0.0.1:" + arg_after($acquire.args; "--local-cdp-port"))) and
     ($spawn.argv | index("--viewport") == null) and
     (arg_after($spawn.argv; "--logFile") | endswith("/browser.log")) and
     ([range(0; $spawn.argv|length) as $i |
       select($spawn.argv[$i] == "--allowedUrlPattern") |
       $spawn.argv[$i+1]] == ["http://127.0.0.1/*","https://example.test/*"]) and
     ($spawn.argv | index("--no-usage-statistics") != null) and
     ($spawn.argv | index("--allowUnrestrictedPaths") == null) and
     ($spawn.argv | index("--allow-unrestricted-paths") == null) and
     ($spawn.argv | index("--headless") == null) and
     ($spawn.argv | index("--isolated") == null) and
     (arg_after($acquire.args; "--app-port") == "5100") and
     (arg_after($acquire.args; "--viewport") == "1280x720") and
     ($spawn.stdin[0].params.capabilities.roots.listChanged == true) and
     ($spawn.stdinRaw | startswith("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{\"roots\":{\"listChanged\":true},\"sampling\":{}},\"clientInfo\":{\"name\":\"browser-driver\",\"version\":\"0\"}}}\n"))) and
   ([.frames[] | select(.id == 2) | .result.tools] | length == 1) and
   ([.frames[] | select(.id == 2) | .result.tools[] |
      select(.name == "performance_start_trace" or
             .name == "performance_stop_trace" or
             .name == "performance_analyze_insight" or
             .name == "lighthouse_audit") |
      (.description | contains("never as a gate"))] | all) and
   ([.frames[] | select(.id == 2) | .result.tools[] |
      select(.name == "upload_file") |
      ((.description | contains("unsupported")) and
       (.inputSchema.properties.filePath.type == "string"))] | all) and
   ([.frames[] | select(.id == 2) | .result.tools[] |
      select(.name == "navigate_page") |
      (.title == "Navigate title" and .annotations.readOnlyHint == false and
       .inputSchema.properties.url.type == "string")] | all) and
   ([.frames[] | select(.id == 2) | .result.tools[].name] | sort) ==
     ["lighthouse_audit","navigate_page","performance_analyze_insight","performance_start_trace","performance_stop_trace","upload_file"] and
   ([.frames[] | select(.id == 3 and .result.structuredContent.content == "BROWSER_OK_3")] | length == 1) and
   ([.stderr | scan("session_id=[0-9a-f-]{36}")] | length == 1) and
   (.leaseCalls[-1].args | index("shutdown") != null)'

test_browser_case "browser split tools/list frame is reassembled and rewritten" \
  "split" "split" "ready" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 2) | .result.tools[].name] | sort) ==
     ["lighthouse_audit","navigate_page","performance_analyze_insight","performance_start_trace","performance_stop_trace","upload_file"] and
   ([.frames[] | select(.id == 2) | .result.tools[] |
     select(.name == "upload_file") |
     (.description | contains("unsupported"))] | all)'
test_browser_case "browser interleaved frame stays byte-identical during rewrite" \
  "interleaved" "interleaved" "ready" "10" "3" \
  '(.driverError == null) and
   (.rawLines | index("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"marker\":\"BROWSER_INTERLEAVED\"}}") != null) and
   ([.frames[] | select(.id == 2) | .result.tools[].name] | sort) ==
     ["lighthouse_audit","navigate_page","performance_analyze_insight","performance_start_trace","performance_stop_trace","upload_file"] and
   ([.frames[] | select(.id == 2) | .result.tools[] |
     select(.name == "lighthouse_audit") |
     (.description | contains("never as a gate"))] | all)'
test_browser_case "browser mode-boundary straddle forwards the orphan frame intact" \
  "straddle" "straddle" "ready" "10" "3" \
  '(.driverError == null) and
   (.rawLines | index("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"marker\":\"STRADDLE\"}}") != null) and
   ([.frames[] | select(.id == 2 and .result.tools)] | length == 1)'
test_browser_case "browser partial tools/list then child death yields one error" \
  "partialdie" "partialdie" "ready" "10" "3" \
  '([.frames[] | select(.id == 2 and .error.code == -32001)] | length == 1) and
   ([.frames[] | select(.id == 2 and has("result"))] | length == 0)'
test_browser_case "browser complete unterminated tools/list is recovered on exit" \
  "nonewlinedie" "nonewlinedie" "ready" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 2) | .result.tools[].name] | sort) ==
     ["lighthouse_audit","navigate_page","performance_analyze_insight","performance_start_trace","performance_stop_trace","upload_file"] and
   ([.frames[] | select(.id == 2) | .result.tools[] |
     select(.name == "performance_start_trace") |
     (.description | contains("never as a gate"))] | all)'
test_browser_case "browser oversized frame forwards raw and following list rewrites" \
  "oversized" "oversized" "ready" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.params.marker == "BROWSER_OVERSIZED")] | length == 1) and
   ([.frames[] | select(.id == 2) | .result.tools[].name] | sort) ==
     ["lighthouse_audit","navigate_page","performance_analyze_insight","performance_start_trace","performance_stop_trace","upload_file"] and
   ([.frames[] | select(.id == 2) | .result.tools[] |
     select(.name == "upload_file") |
     (.description | contains("unsupported"))] | all)'
test_browser_case "browser tools/list survives client stdout backpressure" \
  "bp" "bp" "ready" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.params.marker == "BROWSER_BP")] | length == 1) and
   ([.frames[] | select(.id == 2 and .result.tools)] | length == 1)'

test_browser_case "browser roots/list round-trip preserves the exact client answer" \
  "roots" "roots" "ready" "10" "3" \
  '(.driverError == null) and
   (.rootsResponse == "{\"jsonrpc\":\"2.0\", \"id\":\"roots-1\", \"result\":{\"roots\":[{\"uri\":\"file:///workspace\",\"name\":\"root\"}]}}") and
   ([.frames[] | select(.id == "roots-1" and .method == "roots/list")] | length == 1) and
   (.leaseCalls | length == 0)'
test_browser_case "browser initialize is tracked and hard-bounded" \
  "hang-init" "hang-init" "ready" "10" "0.18" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 1 and .error.code == -32001)] | length == 1)'
test_browser_case "unplanned browser downstream death fails the open call" \
  "die" "die" "ready" "10" "3" \
  '([.frames[] | select(.id == 3 and .result.isError == true and
     .result.structuredContent.code == "browser_lease_replaced" and
     .result.structuredContent.outcomeUnknown == true)] | length == 1)'

test_browser_case "concurrent cold calls share one acquire, preserve FIFO, and cancel held work" \
  "slow-ready" "normal" "slow-ready" "10" "3" \
   '(.driverError == null) and
   ([.leaseCalls[] | select(.args[0] == "acquire")] | length == 1) and
   (.spawns[0].stdin | map(select(.method == "tools/call") | .id) == [3,4,6]) and
   ([.frames[] | select(.id == 5)] | length == 0) and
   ([.frames[] | select(.method == "notifications/progress") |
      .params.progressToken] | unique | sort) == [42,"browser-progress"] and
   ([.frames[] | select(.method == "notifications/progress" and
      (.params.progressToken | type == "object"))] | length == 0)'
test_browser_case "advertised tool ownership avoids leasing for unknown tools" \
  "unknown" "normal" "ready" "10" "3" \
  '(.driverError == null) and
   ([.leaseCalls[] | select(.args[0] == "acquire")] | length == 0) and
   ([.spawns[0].stdin[] | select(.method == "tools/call" and
      .params.name == "not_advertised")] | length == 1)'
test_browser_case "browser calls conservatively acquire when tools/list was skipped" \
  "skip-list" "normal" "ready" "10" "3" \
  '(.driverError == null) and
   ([.leaseCalls[] | select(.args[0] == "acquire")] | length == 1) and
   ([.spawns[0].stdin[] | select(.method == "tools/call" and .id == 3)] | length == 1)'
test_browser_case "browser acquire exit 69 fails closed with no-box context" \
  "unavailable" "normal" "unavailable-69" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
     .result.structuredContent.code == "browser_unavailable" and
     (.result.content[0].text | contains("GUI not verified — no browser box available")) and
     (.result.content[0].text | contains("Lease helper: no capacity")))] | length == 1) and
   (.stderr | contains("browser lease unavailable: no capacity")) and
   ([.spawns[0].stdin[] | select(.method == "tools/call")] | length == 0)'
test_browser_case "browser dev-server preflight error is surfaced verbatim" \
  "dev-unreachable" "normal" "dev-unreachable-69" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and
     .result.structuredContent.code == "browser_dev_server_unreachable" and
     .result.content[0].text == "GUI not verified — dev server not reachable at :5100")] | length == 1)'
test_browser_case "browser MinIO preflight error stays distinct and verbatim" \
  "minio-unreachable" "normal" "minio-unreachable-69" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and
     .result.structuredContent.code == "browser_minio_unreachable" and
     .result.content[0].text == "GUI not verified — MinIO not reachable at :9000")] | length == 1)'
test_browser_case "browser empty acquire diagnostics fall back to the exit code" \
  "acquire-empty" "normal" "acquire-empty-70" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and
     .result.structuredContent.code == "browser_provisioning_failed" and
     (.result.content[0].text | contains("lease helper exited with code 70")))] | length == 1)'

test_browser_case "browser exit-75 restart replays roots into the new downstream only" \
  "port-once" "normal" "port-75-once" "10" "3" \
  'def arg_after($argv; $flag): $argv[(($argv | index($flag)) + 1)];
   (.driverError == null) and (.spawns | length == 2) and
   ([.leaseCalls[] | select(.args[0] == "acquire")] | length == 2) and
   (arg_after(.spawns[0].argv; "--browserUrl") != arg_after(.spawns[1].argv; "--browserUrl")) and
   (.spawns[1].stdin[0].id as $internalId |
     ($internalId | startswith("mcp-agents/browser/initialize/")) and
     (.spawns[1].stdinRaw | startswith(
       ("{\"jsonrpc\":\"2.0\",\"id\":" + ($internalId | tojson) +
        ",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{\"roots\":{\"listChanged\":true},\"sampling\":{}},\"clientInfo\":{\"name\":\"browser-driver\",\"version\":\"0\"}}}\n")))) and
   ([.spawns[1].stdin[] | select(.method == "notifications/initialized")] | length == 1) and
   ([.frames[] | select(.id == 1 and has("result"))] | length == 1) and
   ([.frames[] | select((.id | type) == "string" and
      (.id | startswith("mcp-agents/browser/initialize/")))] | length == 0) and
   ([.frames[] | select(.id == 3 and .result.structuredContent.content == "BROWSER_OK_3")] | length == 1)'
test_browser_case "browser restart drops dead roots and round-trips replacement roots" \
  "restart-roots" "restart-roots" "port-75-once" "10" "3" \
  '(.driverError == null) and (.spawns | length == 2) and
   ([.frames[] | select(.id == "roots-reused" and .method == "roots/list")] | length == 2) and
   (.rootsResponses == [{
      "pid": .spawns[1].pid,
      "spawnOrdinal": 2,
      "raw": "{\"jsonrpc\":\"2.0\", \"id\":\"roots-reused\", \"result\":{\"roots\":[{\"uri\":\"file:///workspace\",\"name\":\"replacement-root\"}]}}"
    }]) and
   ([.spawns[0].stdin[] | select(.id == "roots-reused" and has("result"))] | length == 0) and
   ([.spawns[1].stdin[] | select(.id == "roots-reused" and has("result"))] | length == 1) and
   (.spawns[1].stdinRaw | contains("dead-root") | not) and
   ([.frames[] | select(.id == 3 and .result.structuredContent.content == "BROWSER_OK_3")] | length == 1)'
test_browser_case "browser restart correlates roots by generation when replacement answers first" \
  "restart-roots-out-of-order" "restart-roots" "port-75-once" "10" "3" \
  '(.driverError == null) and (.spawns | length == 2) and
   ([.frames[] | select(.method == "roots/list")] | length == 2) and
   ([.frames[] | select(.method == "roots/list") | .id][0] == "roots-reused") and
   ([.frames[] | select(.method == "roots/list") | .id][1] |
      startswith("mcp-agents/browser/downstream-request/")) and
   (.rootsClientResponses | map(.order) ==
      ["held-dead","replacement-first","stale-second"]) and
   (.rootsResponses == [{
      "pid": .spawns[1].pid,
      "spawnOrdinal": 2,
      "raw": "{\"jsonrpc\":\"2.0\",\"id\":\"roots-reused\",\"result\":{\"roots\":[{\"uri\":\"file:///workspace\",\"name\":\"replacement-root\"}]}}"
    }]) and
   ([.spawns[0].stdin[] | select(.id == "roots-reused" and has("result"))] | length == 0) and
   ([.spawns[1].stdin[] | select(.id == "roots-reused" and has("result"))] | length == 1) and
   (.spawns[1].stdinRaw | contains("dead-root") | not) and
   ([.frames[] | select(.id == 3 and .result.structuredContent.content == "BROWSER_OK_3")] | length == 1)'
test_browser_case "browser exit-75 retries are bounded at three attempts" \
  "port-always" "normal" "port-75-always" "10" "3" \
  '(.driverError == null) and (.spawns | length == 3) and
   ([.leaseCalls[] | select(.args[0] == "acquire")] | length == 3) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.code == "browser_provisioning_failed" and
      (.result.content[0].text | contains("3 attempts")))] | length == 1)'
test_browser_case "browser malformed ready record fails closed" \
  "malformed" "normal" "malformed" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.code == "browser_provisioning_failed")] | length == 1)'
test_browser_case "browser mismatched ready port fails closed" \
  "wrong-port" "normal" "wrong-port" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.code == "browser_provisioning_failed")] | length == 1)'
test_browser_case "browser lease records reject duplicate prototype keys" \
  "duplicate-proto" "normal" "duplicate-proto" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.code == "browser_provisioning_failed" and
      (.result.content[0].text | contains("duplicate browser lease record key: __proto__")))] | length == 1) and
   ([.spawns[0].stdin[] | select(.method == "tools/call")] | length == 0)'

test_browser_case "browser rejects a different Chrome process on the leased port" \
  "identity-substitution" "normal" "ready" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and .result.structuredContent.content == "BROWSER_OK_3")] | length == 1) and
   ([.frames[] | select(.id == 4 and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.stateLost == true and
      .result.structuredContent.outcomeUnknown == false and
      (.result.content[0].text | contains("call was not executed")))] | length == 1) and
   ([.spawns[0].stdin[] | select(.method == "tools/call") | .id] == [3]) and
   (.stderr | contains("browser lease identity lost"))'
test_browser_case "browser post-verifies the first call on a new generation" \
  "first-call-substitution" "normal" "ready" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.stateLost == true and
      .result.structuredContent.outcomeUnknown == true and
      (.result.content[-1].text | contains("never blindly replay")))] | length == 1) and
   ([.spawns[0].stdin[] | select(.method == "tools/call") | .id] == [3]) and
   ([.leaseCalls[] | select(.args[0] == "release" and
      (.args | index("gen-1") != null))] | length == 1)'
test_browser_case "a sibling in-flight result is never forwarded raw after a peer discards the generation" \
  "concurrent-identity-substitution" "normal" "slow-ready" "10" "3" \
  '(.driverError == null) and
   ([.leaseCalls[] | select(.args[0] == "acquire")] | length == 1) and
   ([.spawns[0].stdin[] | select(.method == "tools/call") | .id] == [3, 4]) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.stateLost == true and
      .result.structuredContent.outcomeUnknown == true)] | length == 1) and
   ([.frames[] | select(.id == 4 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.stateLost == true and
      .result.structuredContent.outcomeUnknown == true and
      (.result.content[-1].text | contains("never blindly replay")))] | length == 1)'
test_browser_case "browser identity classification fails closed if its generation expires during the check" \
  "classifier-identity-toctou" "normal" "ready" "0.12" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true)] | length == 1) and
   ([.frames[] | select(.id == 3 and .result.isError != true and
      .result.structuredContent.content == "BROWSER_OK_3")] | length == 0)'
test_browser_case "browser connect classification fails closed if its generation expires during status" \
  "classifier-connect-toctou" "connectfail" "status-slow-ready" "0.12" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true)] | length == 1) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      (.result.structuredContent | has("code") | not))] | length == 0)'
test_browser_case "hard-timeout recovery suppresses a response already deferred during classification" \
  "deferred-hard-timeout-recovery" "deferred-hard-timeout-recovery" \
  "slow-ready" "10" "0.55" \
  '(.driverError == null) and (.spawns | length == 2) and
   ([.leaseCalls[] | select(.args[0] == "acquire")] | length == 1) and
   ([.spawns[0].stdin[] | select(.method == "tools/call") | .id] == [5, 3, 4]) and
   ([.spawns[1].stdin[] | select(.method == "tools/call")] | length == 0) and
   ([.frames[] | select(.id == 3)] | length == 1) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true)] | length == 1) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.content == "DEFERRED_RAW_3")] | length == 0) and
   ([.frames[] | select(.id == 4 and
      .result.structuredContent.content == "CLASSIFIER_OK_4")] | length == 1) and
   ([.frames[] | select(.id == 5 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true)] | length == 1)'
test_browser_case "cancelling an open browser call preserves generation classification" \
  "cancel-open-generation-change" "controlled-result" "ready" "0.12" "3" \
  '(.driverError == null) and
   ([.spawns[0].stdin[] | select(.method == "tools/call") | .id] == [3]) and
   ([.spawns[0].stdin[] | select(.method == "notifications/cancelled" and
      .params.requestId == 3)] | length == 1) and
   ([.leaseCalls[] | select(.args[0] == "release" and
      (.args | index("idle") != null))] | length == 1) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true and
      (.result.content[-1].text | contains("never blindly replay")))] | length == 1) and
   ([.frames[] | select(.id == 3 and .result.isError != true and
      .result.structuredContent.content == "RAW_CANCELLED_3")] | length == 0)'
test_browser_case "browser restart resolves an outstanding call and clears its latch" \
  "restart-outstanding" "restart-outstanding" "ready-port-75-second" "0.12" "3" \
  '(.driverError == null) and (.spawns | length == 2) and
   (.latchClearBeforeClose == true) and
   ([.leaseCalls[] | select(.args[0] == "acquire")] | length == 3) and
   ([.spawns[0].stdin[] | select(.method == "tools/call") | .id] == [3]) and
   ([.spawns[1].stdin[] | select(.method == "tools/call") | .id] == [4]) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true)] | length == 1) and
   ([.frames[] | select(.id == 4 and
      .result.structuredContent.content == "REPLACEMENT_OK_4")] | length == 1)'
test_browser_case "unsafe browser restart still resolves calls owned by the dead downstream" \
  "restart-outstanding-unsafe" "restart-outstanding-unsafe" "ready-port-75-second" "0.12" "3" \
  '(.driverError == null) and (.spawns | length == 1) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true)] | length == 1) and
   ([.frames[] | select(.id == 4 and .result.isError == true and
      .result.structuredContent.code == "browser_provisioning_failed" and
      (.result.structuredContent.message | contains("unsafe frame boundary")))] | length == 1)'
test_browser_case "oversized browser result fails closed instead of forwarding raw" \
  "oversized-browser-result" "oversized-result" "ready" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true)] | length == 1) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.content == "RAW_OVERSIZED_RESULT")] | length == 0)'
test_browser_case "oversized browser result with id after result fails closed" \
  "oversized-id-after-result" "oversized-result-id-after" "ready" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true)] | length == 1) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.content == "RAW_OVERSIZED_ID_AFTER")] | length == 0)'
test_browser_case "complete oversized browser result with id after result fails closed" \
  "oversized-complete-id-after" "oversized-complete-id-after" "ready" "10" "3" \
  '(.driverError == null) and
   (.stderr | contains("frame exceeded rewrite cap")) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true)] | length == 1) and
   ([.frames[] | select(.id == 3 and .result.isError != true and
      .result.structuredContent.content == "RAW_OVERSIZED_COMPLETE")] | length == 0)'
test_browser_case "browser finalize resolves active and buffered classifier owners" \
  "finalize-multiframe" "finalize-multiframe" "ready" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select((.id == 3 or .id == 4 or .id == 5) and
      .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true)] | map(.id) | sort == [3,4,5]) and
   ([.frames[] | select((.id == 3 or .id == 4 or .id == 5) and
      .result.isError != true and
      (.result.structuredContent.content | startswith("RAW_FINALIZE_")))] | length == 0)'
test_browser_case "malformed browser result resolves lease-loss and clears its tracking" \
  "malformed-browser-result" "malformed-result" "ready" "10" "3" \
  '(.driverError == null) and (.latchClearBeforeClose == true) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true)] | length == 1)'
test_browser_case "hard-timed-out browser call resolves lease-loss without permanent tracking" \
  "browser-hard-timeout" "timeout-no-result" "ready" "10" "1" \
  '(.driverError == null) and (.latchClearBeforeClose == true) and
   (.spawns | length == 2) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true)] | length == 1) and
   (.rawLines | map(contains("OLD_PROCESS_SHOULD_BE_DEAD")) | any | not)'
test_browser_case "unterminated browser result fails closed during child exit" \
  "unterminated-browser-result" "call-nonewlinedie" "ready" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.outcomeUnknown == true)] | length == 1) and
   ([.frames[] | select(.id == 3 and .result.isError != true and
      .result.structuredContent.content == "BROWSER_UNTERMINATED_3")] | length == 0)'
test_browser_case "browser suspends idle expiry during a held identity check" \
  "slow-identity-idle" "normal" "ready" "0.12" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 4 and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.stateLost == true and
      .result.structuredContent.outcomeUnknown == false and
      (.result.content[0].text | contains("identity could not be verified")))] | length == 1) and
   ([.spawns[0].stdin[] | select(.method == "tools/call") | .id] == [3]) and
   ([.leaseCalls[] | select(.args[0] == "release" and
      (.args | index("gen-1") != null))] | length == 1)'
test_browser_case "browser unreadable identity releases the discarded generation" \
  "identity-unreachable" "normal" "ready" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 4 and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.stateLost == true and
      .result.structuredContent.outcomeUnknown == false)] | length == 1) and
   ([.spawns[0].stdin[] | select(.method == "tools/call") | .id] == [3]) and
   ([.leaseCalls[] | select(.args[0] == "release" and
      (.args | index("gen-1") != null))] | length == 1)'

test_browser_case "browser shutdown lets an acquiring helper run its TERM cleanup" \
  "shutdown-acquire" "normal" "acquire-term" "10" "3" \
  '(.driverError == null) and (.acquireTerminated == true) and
   (.leaseCalls | map(.args[0]) == ["acquire"]) and
   ([.spawns[0].stdin[] | select(.method == "tools/call") | .id] | length == 0)'
test_browser_case "browser acquire timeout lets the helper run its TERM cleanup" \
  "acquire-timeout" "normal" "acquire-term-timeout" "10" "3" \
  '(.driverError == null) and (.acquireTerminated == true) and
   (.leaseCalls | map(.args[0]) == ["acquire"]) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.code == "browser_provisioning_failed" and
      (.result.content[0].text | contains("timed out")))] | length == 1) and
   ([.spawns[0].stdin[] | select(.method == "tools/call") | .id] | length == 0)'
test_browser_case "browser escalates when an acquiring helper ignores TERM" \
  "acquire-kill-timeout" "normal" "acquire-ignore-term-timeout" "10" "3" \
  '(.driverError == null) and (.acquireTerminated == true) and
   (.acquireAlive == false) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.code == "browser_provisioning_failed" and
      (.result.content[0].text | contains("timed out")))] | length == 1) and
   ([.spawns[0].stdin[] | select(.method == "tools/call") | .id] | length == 0)'
test_browser_case "browser helper budget stays below its request budget" \
  "derived-helper-timeout" "normal" "acquire-derived-timeout" "10" "20" \
  '(.driverError == null) and (.acquireTerminated == true) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.code == "browser_provisioning_failed" and
      (.result.content[0].text | contains("timed out")))] | length == 1) and
   ([.frames[] | select(.id == 3 and .error.code == -32001)] | length == 0) and
   ([.spawns[0].stdin[] | select(.method == "tools/call") | .id] | length == 0)'

test_browser_case "browser status-ready preserves the native connect error" \
  "status-ready" "connectfail" "status-ready" "10" "3" \
  '(.driverError == null) and
   ([.leaseCalls[] | select(.args[0] == "status")] | length == 1) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      (.result.structuredContent | has("code") | not))] | length == 1)'
test_browser_case "browser corrupt status stays unknown and preserves native error" \
  "status-corrupt" "connectfail" "status-corrupt" "10" "3" \
  '(.driverError == null) and
   ([.frames[] | select(.id == 3 and .result.isError == true and
      (.result.structuredContent | has("code") | not))] | length == 1) and
   (.stderr | contains("status is unknown")) and
   (.stderr | contains("exit 70"))'
test_browser_case "browser absent lease enriches once, never replays, and next call repairs" \
  "status-absent" "connectfail" "status-absent" "10" "3" \
  '(.driverError == null) and
   ([.leaseCalls[] | select(.args[0] == "acquire")] | length == 2) and
   ([.leaseCalls[] | select(.args[0] == "status")] | length == 1) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.code == "browser_lease_replaced" and
      .result.structuredContent.stateLost == true and
      .result.structuredContent.outcomeUnknown == true and
      (.result.content[-1].text | contains("never blindly replay")))] | length == 1) and
   ([.frames[] | select(.id == 4 and
      .result.structuredContent.content == "RECOVERED_NEXT_CALL")] | length == 1) and
   ([.spawns[0].stdin[] | select(.method == "tools/call")] | map(.id) == [3,4])'

test_browser_case "every downstream frame resets browser lease idle" \
  "activity" "activity" "ready" "0.12" "3" \
  '(.driverError == null) and
   ([.leaseCalls[] | select(.args[0] == "release" and
      (.args | index("idle") != null))] | length == 1) and
   ([.leaseCalls[] | select(.args[0] == "release")][0].at >
     [.frameEvents[] | select(.id == 3)][0].at) and
   ([.frames[] | select(.id == 3 and
      .result.structuredContent.content == "ACTIVITY_DONE")] | length == 1)'
test_browser_case "browser stderr is prefixed and does not reset lease idle" \
  "stderr" "stderr" "ready" "0.12" "3" \
  '(.driverError == null) and
   (.stderr | contains("[chrome-devtools] noisy but not browser activity")) and
   ([.leaseCalls[] | select(.args[0] == "release" and
      (.args | index("idle") != null))] | length == 1) and
   ([.leaseCalls[] | select(.args[0] == "release")][0].at <
     .lastNoisyStderrAt)'
test_browser_case "browser idle timeout releases a ready generation" \
  "idle-release" "normal" "ready" "0.12" "3" \
  '(.driverError == null) and
   ([.leaseCalls[] | select(.args[0] == "release" and
      (.args | index("idle") != null) and
      (.args | index("gen-1") != null))] | length == 1)'
test_browser_case "browser idle timeout zero disables idle release" \
  "idle-zero" "normal" "ready" "0" "3" \
  '(.driverError == null) and
   ([.leaseCalls[] | select(.args[0] == "release" and
      (.args | index("idle") != null))] | length == 0) and
   ([.leaseCalls[] | select(.args[0] == "release" and
      (.args | index("shutdown") != null))] | length == 1)'
test_browser_case "browser idle release exit 69 is nonfatal" \
  "release-69" "normal" "release-69" "0.12" "3" \
  '(.driverError == null) and
   ([.leaseCalls[] | select(.args[0] == "release")] | length >= 1) and
   (.stderr | contains("was nonfatal"))'
test_browser_case "browser empty release diagnostics fall back to the exit code" \
  "release-70" "normal" "release-empty-70" "0.12" "3" \
  '(.driverError == null) and
   ([.leaseCalls[] | select(.args[0] == "release")] | length >= 1) and
   (.stderr | contains("exit 70"))'
test_browser_case "browser cap-only generation still attempts nonfatal release" \
  "cap-only" "normal" "cap-only" "0.12" "3" \
  '(.driverError == null) and
   ([.leaseCalls[] | select(.args[0] == "release" and
      (.args | index("idle") != null))] | length == 1) and
   (.stderr | contains("was nonfatal"))'
test_browser_case "browser shutdown releases the exact acquired generation" \
  "shutdown" "normal" "ready" "10" "3" \
  '(.driverError == null) and
   ([.leaseCalls[] | select(.args[0] == "release" and
      (.args | index("shutdown") != null) and
      (.args | index("gen-1") != null))] | length == 1)'
test_browser_case "browser idle release has time to finish remote cleanup" \
  "slow-idle-release" "normal" "slow-idle-release" "0.12" "5" \
  '(.driverError == null) and
   ([.releaseCompletions[] | select(.reason == "idle")] | length == 1)'
test_browser_case "browser shutdown release is bounded and reaped" \
  "shutdown" "normal" "slow-shutdown-release" "10" "5" \
  '(.driverError == null) and
   ([.releaseCompletions[] | select(.reason == "shutdown")] | length == 1)'

if [ "${SKIP_INTEGRATION:-}" = "1" ]; then
  echo ""
  echo "(Skipping integration tests — SKIP_INTEGRATION=1)"
else
  test_connectivity "call claude (connectivity)" "claude" "claude_code" 30
  test_connectivity "call gemini (connectivity)" "gemini" "gemini"     30
  test_codex_app_discovery "codex wrapper-owned App Server discovery"
  test_codex_isolated_runtime "codex real read-only App Server turn uses isolated state"
  test_codex_percall_write "codex real App Server workspace-write grants writes"
  test_codex_unload_reaps_project_mcp "codex real App Server stops a released thread's project MCP server"
fi

test_no_registered_child_leaks "test suite leaves no provider stub children"

# ---------- Summary ----------
echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
