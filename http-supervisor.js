// The stable listener assigns whole checkouts to Codex workers and individual
// requests to Gemini workers. All provider state stays in the workers.
import { fork } from "node:child_process";
import {
  lstatSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmdirSync, rmSync, unlinkSync,
} from "node:fs";
import { request, validateHeaderValue } from "node:http";
import { createConnection, createServer } from "node:net";
import { basename, dirname, isAbsolute, join } from "node:path";

const READY_MS = 10_000;
const ROOT = "x-mcp-agents-project-root";

// Only the local account can select an executable. Neither /mcp nor its
// bearer token grants access to the control channel.
function controlPath(port, create = false) {
  const dir = join(realpathSync("/tmp"), "mcp-agents-" + process.getuid() + "-" + port);
  if (create) mkdirSync(dir, { mode: 0o700, recursive: true });
  const stat = lstatSync(dir);
  if (!stat.isDirectory() || stat.uid !== process.getuid() || (stat.mode & 0o077)) {
    throw new Error("Unsafe HTTP supervisor control directory");
  }
  return join(dir, "control.sock");
}

function readMessage(socket) {
  return new Promise((resolve, reject) => {
    let line = "";
    socket.setEncoding("utf8");
    socket.setTimeout(READY_MS + 5_000, () => socket.destroy());
    socket.on("error", reject);
    socket.once("close", () => reject(new Error("Control connection closed")));
    const receive = (chunk) => {
      line += chunk;
      if (line.length > 16_384) return socket.destroy();
      if (!line.includes("\n")) return;
      socket.off("data", receive);
      try { resolve(JSON.parse(line)); } catch (error) { reject(error); }
    };
    socket.on("data", receive);
  });
}

export async function requestRollout(port, target) {
  let socket;
  let reply;
  try {
    socket = createConnection(controlPath(port));
    const response = readMessage(socket);
    socket.write(JSON.stringify(target ?? {}) + "\n");
    reply = await response;
  } catch {
    throw new Error("Cannot reach the HTTP supervisor on port " + port + ". Check http-rollout-status.");
  } finally {
    socket?.destroy();
  }
  if (reply.error) {
    const remaining = (reply.draining ?? []).map(({ version, projects, requests }) =>
      " Worker " + version + " still serves " +
      (requests === undefined ? projects + " project(s)." : requests + " request(s)."));
    throw new Error(reply.error + remaining.join(""));
  }
  return reply;
}

// Exercise the same authenticated MCP path as clients, with a scratch project
// only for Codex. Discovery must work without starting a model turn.
function probe(worker, port, token) {
  return new Promise((resolve, reject) => {
    const req = request({
      socketPath: worker.socketPath, method: "POST", path: "/mcp", agent: false,
      headers: {
        host: "127.0.0.1:" + port, authorization: "Bearer " + token,
        ...(worker.probeRoot ? { [ROOT]: worker.probeRoot } : {}),
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
      },
    }, (res) => {
      let body = "";
      res.setEncoding("utf8");
      res.on("error", reject);
      res.on("data", (chunk) => {
        body += chunk;
        if (body.length > 65_536) res.destroy(new Error("Oversized worker handshake"));
      });
      res.on("end", () => {
        try {
          const data = body.split("\n").find((line) => line.startsWith("data:"));
          const { id, result } = JSON.parse(data ? data.slice(5) : body);
          if (res.statusCode !== 200 || id !== 1 || result?.serverInfo?.name !== "mcp-agents" ||
              result.serverInfo.version !== worker.version) throw new Error("Unexpected worker handshake");
          resolve();
        } catch (error) { reject(error); }
      });
    });
    req.on("error", reject);
    req.end(JSON.stringify({
      jsonrpc: "2.0", id: 1, method: "initialize",
      params: {
        protocolVersion: "2025-06-18", capabilities: {},
        clientInfo: { name: "mcp-agents-supervisor", version: "1" },
      },
    }));
  });
}

function proxyHeaders(headers) {
  const result = { ...headers };
  for (const key of ["connection", "keep-alive", "transfer-encoding", "upgrade",
    "proxy-connection", "te", "trailer", "expect"]) delete result[key];
  return result;
}

function fail(res, status, message) {
  if (res.destroyed || res.writableEnded) return;
  if (res.headersSent) return res.destroy();
  res.writeHead(status, { "Content-Type": "text/plain", Connection: "close" });
  res.end(message);
}

function proxy(req, res, worker) {
  // Stream both ways, including SSE and client disconnects. Never retry a
  // request, even if the worker dies before writing response headers.
  const upstream = request({
    socketPath: worker.socketPath, method: req.method, path: "/mcp",
    headers: proxyHeaders(req.headers), agent: false,
  }, (response) => {
    response.on("error", () => res.destroy());
    res.writeHead(response.statusCode, proxyHeaders(response.headers));
    response.pipe(res);
  });
  upstream.on("error", () => {
    if (!res.destroyed && !res.writableEnded) fail(res, 502, "Worker unavailable, outcome unknown");
  });
  res.once("close", () => upstream.destroy());
  req.pipe(upstream);
}

export async function runSupervisor({ provider, port, script, version, token, listen, log, onFatal }) {
  process.umask(0o077);
  const gemini = provider === "gemini";
  const control = controlPath(port, true);
  const routes = new Map();
  const workers = new Set();
  let active;
  let switching = false;
  let stopping = false;
  let host;
  let sweep;
  let admin;

  const stopWorker = (worker) => {
    if (worker.stopping) return;
    worker.stopping = true;
    worker.child.kill("SIGTERM");
    const force = setTimeout(() => worker.child.kill("SIGKILL"), 10_000);
    worker.closed.then(() => clearTimeout(force));
  };

  function drain() {
    // Keep serving older checkouts if the default worker has crashed.
    // Resume handoffs only after a replacement passes readiness.
    if (stopping || !active) return;
    const busy = new Set();
    for (const [root, route] of routes) {
      const { worker } = route;
      busy.add(worker);
      if (worker === active || route.inFlight || route.gate || !worker.child.connected) continue;
      // Queue new requests for just this root until the old worker either
      // refuses or confirms shutdown. A missing reply never transfers ownership.
      route.gate = new Promise((resolve) => {
        const timer = setTimeout(() => resolve(false), READY_MS);
        route.finish = (released) => {
          clearTimeout(timer);
          if (released) routes.delete(root);
          route.gate = route.finish = undefined;
          resolve(true);
        };
      });
      worker.child.send({ release: root }, (error) => {
        if (error) route.finish?.(false);
      });
    }
    for (const worker of workers) {
      if (worker.draining && !worker.requests && !busy.has(worker)) stopWorker(worker);
    }
  }

  function forward(req, res) {
    if (res.destroyed) return;
    const send = (worker) => {
      try { proxy(req, res, worker); } catch {
        fail(res, 502, "Cannot forward HTTP request");
      }
    };
    if (gemini) {
      const worker = active;
      if (stopping || !worker) return fail(res, 503, "HTTP worker unavailable");
      // One request can run several agy processes in succession.
      worker.requests++;
      res.once("close", () => {
        worker.requests--;
        if (worker.draining && !worker.requests) stopWorker(worker);
      });
      return send(worker);
    }
    const root = req.headers[ROOT];
    // An ASCII symlink can resolve to a path HTTP headers cannot represent.
    try { validateHeaderValue(ROOT, root); } catch {
      return fail(res, 400, "Invalid project root header");
    }
    let route = routes.get(root);
    if (route?.gate) {
      route.gate.then((answered) => {
        if (answered) forward(req, res);
        else fail(res, 503, "Worker release unconfirmed");
      }).catch(() => fail(res, 502, "Cannot forward HTTP request"));
      return;
    }
    if (stopping || (!route && !active)) return fail(res, 503, "HTTP worker unavailable");
    if (!route) {
      route = { worker: active, inFlight: 0 };
      routes.set(root, route);
    }
    route.inFlight++;
    res.once("close", () => { route.inFlight--; });
    send(route.worker);
  }

  async function stage(target) {
    const { script, version } = target;
    if (!isAbsolute(script) || basename(script) !== "server.js") throw new Error("Invalid target");
    const pkg = JSON.parse(readFileSync(join(dirname(script), "package.json"), "utf8"));
    if (pkg.name !== "mcp-agents" || !version || pkg.version !== version) throw new Error("Invalid package");
    if (active?.script === script && active.version === version) return;

    const dir = mkdtempSync(join(dirname(control), "w-"));
    const socketPath = join(dir, "worker.sock");
    const probeRoot = gemini ? undefined : join(dir, "probe");
    let child;
    try {
      if (probeRoot) mkdirSync(probeRoot);
      child = fork(script, process.argv.slice(2), {
        execArgv: [], stdio: ["ignore", "ignore", "inherit", "ipc"],
        env: { ...process.env, MCP_AGENTS_WORKER_SOCKET: socketPath },
      });
    } catch (error) {
      rmSync(dir, { recursive: true, force: true });
      throw error;
    }
    const worker = { child, script, version, probeRoot, socketPath, requests: 0 };
    workers.add(worker);
    let timer;
    try {
      await new Promise((resolve, reject) => {
        timer = setTimeout(() => reject(new Error("Worker readiness timeout")), READY_MS);
        child.on("error", reject);
        worker.closed = new Promise((closed) => child.once("close", () => {
          workers.delete(worker);
          if (worker === active) active = undefined;
          for (const [root, route] of routes) {
            if (route.worker !== worker) continue;
            routes.delete(root);
            route.finish?.(false);
          }
          if (!worker.stopping) log("[mcp-agents] HTTP worker exited unexpectedly (" + version + ")");
          try { rmSync(dir, { recursive: true, force: true }); } catch {}
          reject(new Error("Worker exited during startup"));
          closed();
        }));
        child.on("message", (message) => {
          if (message.ready === 1 && message.version === version) {
            probe(worker, port, token).then(resolve, reject);
          } else if (typeof message.root === "string") {
            const route = routes.get(message.root);
            if (route?.worker === worker) route.finish?.(message.released === true);
          }
        });
      });
      if (stopping || !child.connected) throw new Error("Worker disconnected");
    } catch (error) {
      if (workers.has(worker)) stopWorker(worker);
      throw error;
    } finally {
      clearTimeout(timer);
    }
    if (active) active.draining = true;
    active = worker;
    drain();
  }

  function status() {
    const counts = new Map();
    for (const { worker } of routes.values()) {
      if (worker !== active) counts.set(worker, (counts.get(worker) ?? 0) + 1);
    }
    return {
      ...(active ? { version: active.version } : { error: "No ready worker. Run http-rollout to start one." }),
      draining: gemini
        ? [...workers].filter((worker) => worker.draining && worker.requests)
          .map(({ version, requests }) => ({ version, requests }))
        : [...counts].map(([worker, projects]) => ({ version: worker.version, projects })),
    };
  }

  async function handleControl(target) {
    if (stopping) return { error: "Supervisor shutting down" };
    if (!Object.keys(target).length) return status();
    if (switching) return { error: "Rollout already in progress" };
    switching = true;
    try {
      await stage(target);
      return status();
    } finally {
      switching = false;
    }
  }

  async function shutdown(reason, code = 0) {
    if (stopping) return;
    stopping = true;
    process.exitCode = code;
    clearInterval(sweep);
    admin?.close();
    void host?.stopAccepting();
    for (const worker of workers) stopWorker(worker);
    await host?.close();
    await Promise.all([...workers].map((worker) => worker.closed));
    try { rmdirSync(dirname(control)); } catch {}
  }

  try {
    host = await listen(forward);
    onFatal(shutdown);
    for (const signal of ["SIGTERM", "SIGINT", "SIGHUP"]) {
      process.once(signal, () => { void shutdown(signal); });
    }
    await stage({ script, version });
    // Claim the TCP port first. A second launcher must never unlink the
    // running supervisor's control socket when it loses the bind race.
    const stale = lstatSync(control, { throwIfNoEntry: false });
    if (stale?.isSocket()) unlinkSync(control);
    admin = createServer((socket) => {
      readMessage(socket).then(handleControl).catch(() => ({
        error: "Worker failed readiness. The default worker was not changed.",
      })).then((reply) => socket.end(JSON.stringify(reply) + "\n"));
    });
    await new Promise((resolve, reject) => {
      admin.once("error", reject);
      admin.listen(control, resolve);
    });
    if (!gemini) sweep = setInterval(drain, 400);
    log("[mcp-agents] HTTP MCP listening on http://127.0.0.1:" + port + "/mcp (provider=" + provider + ", supervisor)");
  } catch (error) {
    await shutdown("startup failed", 1);
    if (process.exitCode) throw error;
  }
}
