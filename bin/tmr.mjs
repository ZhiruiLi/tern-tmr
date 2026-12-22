#!/usr/bin/env node
// `tmr` CLI for the Tern TMR plugin.
//
// Tern plugin packages cannot register a new top-level `tern ctl` command
// family, so this thin CLI talks to the running tern-tmr window half through
// a request/response queue in the plugin data directory.

import crypto from "node:crypto";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import process from "node:process";

const PLUGIN_ID = "tern-tmr";
const VERSION = "0.1.0";
const DEFAULT_TIMEOUT_MS = 30000;

class UsageError extends Error {}

const HELP = `tmr ${VERSION} - TMR multi-repo workspace plugin for Tern

Usage:
  tmr <command> [args...] [--window KEY] [--timeout MS] [--pane ID]

Commands:
  open [<dir>]         Open (or focus) the TMR panel beside the focused pane.
                       Without a directory the CLI's current directory is used.
  refresh              Rescan the workspace and repository status.
  wait                 Wait until the current scan/branch load finishes.
  state                Return the TMR panel state as JSON.
  scope all|current    Switch between all repositories and the current directory.
  select <target>      Select all-changes, branch-changes, or a repository
                       (by name, workspace path or 1-based index).
  changes working|branch
                       Switch the file list between working tree and branch changes.
  mode inline|split|source
                       Switch the file preview between inline diff, split diff and
                       the original file source.
  close-preview        Close the file preview and return to repository details.
  diff <path>          Select a file and wait for its native diff patch.
  open-file <path>     Open a file in Tern's default file block.
  open-git [<repo>]    Open or focus the Git block linked to the TMR panel.
  close-git [<repo>]   Close the TMR panel's linked Git block.
  toggle-git [<repo>]  Open or close the TMR panel's linked Git block.
  update [<repo>|all|scope]
                       Update Git/SVN checkouts and show the report.
  rebase [<repo>|all|scope]
                       Rebase Git checkouts and show the report.
  branches [<repo>]    List local and remote-tracking branches of a Git repo.
  switch <branch> [<repo>]
                       Switch to a local branch or track a remote-tracking one.
  ping                 Check that the tern-tmr window half is listening.

Options:
  --window KEY         Tern window key (default: $TERN_WINDOW_KEY, else "").
  --timeout MS         Wait at most MS milliseconds for the answer (default ${DEFAULT_TIMEOUT_MS}).
  --pane ID            Prefer the TMR block in this pane.
  -h, --help           Show this help.
  -V, --version        Print the CLI version.

Every command prints one JSON object to stdout like \`tern ctl\` and exits 0
when "ok" is not false; errors print JSON (or a usage message) and exit nonzero.`;

function ternStateDir() {
  if (process.env.TERN_CONFIG_DIR) {
    return process.env.TERN_CONFIG_DIR;
  }
  if (process.platform === "win32") {
    const base = process.env.LOCALAPPDATA || path.join(os.homedir(), "AppData", "Local");
    return path.join(base, "Tern");
  }
  if (process.platform === "darwin") {
    return path.join(os.homedir(), "Library", "Application Support", "Tern");
  }
  const base = process.env.XDG_STATE_HOME || path.join(os.homedir(), ".local", "state");
  return path.join(base, "tern");
}

function bridgeDirs() {
  const root = path.join(ternStateDir(), "plugin-data", PLUGIN_ID, "cli");
  return {
    requests: path.join(root, "requests"),
    open: path.join(root, "open"),
    responses: path.join(root, "responses"),
  };
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

let ternExeCache;
function findTernExe() {
  if (ternExeCache !== undefined) {
    return ternExeCache;
  }
  const candidates = [];
  if (process.env.TERN_EXE) {
    candidates.push(process.env.TERN_EXE);
  }
  if (process.platform === "win32") {
    const localApp = process.env.LOCALAPPDATA || path.join(os.homedir(), "AppData", "Local");
    candidates.push(
      path.join(localApp, "Programs", "Tern", "tern.com"),
      path.join(localApp, "Programs", "Tern", "tern.exe"),
      path.join(localApp, "Microsoft", "WinGet", "Links", "tern.com"),
    );
  } else if (process.platform === "darwin") {
    candidates.push(
      "/Applications/Tern.app/Contents/MacOS/tern",
      path.join(os.homedir(), ".local", "bin", "tern"),
    );
  } else {
    candidates.push(path.join(os.homedir(), ".local", "bin", "tern"));
  }
  for (const candidate of candidates) {
    if (candidate && fs.existsSync(candidate)) {
      ternExeCache = candidate;
      return ternExeCache;
    }
  }
  ternExeCache = process.platform === "win32" ? "tern.com" : "tern";
  return ternExeCache;
}

// Tern can pause window-half timers while the window is idle, so the open
// queue's window poller may not run until the window redraws. `tern focus`
// on the pane we came from (or the focused pane) causes a redraw without
// changing focus.
function wakeWindow(options) {
  try {
    const target = process.env.TERN_PANE && process.env.TERN_PANE !== ""
      ? process.env.TERN_PANE
      : "@focused";
    const args = ["focus", target];
    if (options && options.window !== undefined) {
      args.push("--window", String(options.window));
    }
    const child = spawn(findTernExe(), args, {
      stdio: "ignore",
      windowsHide: true,
      detached: process.platform !== "win32",
    });
    child.on("error", () => {});
    if (process.platform !== "win32") {
      child.unref();
    }
  } catch {
    // Waking is only an optimization; the request may still be picked up.
  }
}

function parseArgs(argv) {
  const positionals = [];
  const options = { window: undefined, timeout: undefined, pane: undefined };

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--help" || arg === "-h") {
      return { help: true };
    }
    if (arg === "--version" || arg === "-V") {
      return { version: true };
    }
    if (arg === "--json") {
      continue;
    }
    if (arg === "--window" || arg === "--timeout" || arg === "--pane") {
      const value = argv[i + 1];
      if (value === undefined) {
        throw new UsageError(`${arg} needs a value`);
      }
      i += 1;
      if (arg === "--window") {
        options.window = value;
      } else if (arg === "--timeout") {
        options.timeout = Number(value);
      } else {
        options.pane = Number(value);
      }
      continue;
    }
    if (arg.startsWith("--window=")) {
      options.window = arg.slice("--window=".length);
      continue;
    }
    if (arg.startsWith("--timeout=")) {
      options.timeout = Number(arg.slice("--timeout=".length));
      continue;
    }
    if (arg.startsWith("--pane=")) {
      options.pane = Number(arg.slice("--pane=".length));
      continue;
    }
    if (arg.startsWith("-")) {
      throw new UsageError(`unknown option: ${arg}`);
    }
    positionals.push(arg);
  }

  if (options.timeout !== undefined) {
    if (!Number.isFinite(options.timeout) || options.timeout <= 0) {
      throw new UsageError("--timeout must be a positive number of milliseconds");
    }
  }
  if (options.pane !== undefined && (!Number.isFinite(options.pane) || options.pane <= 0)) {
    throw new UsageError("--pane must be a positive pane id");
  }
  return { positionals, options };
}

function buildRequest(positionals, options) {
  const [cmd, ...rest] = positionals;
  if (!cmd) {
    throw new UsageError("missing command");
  }
  const args = [];
  switch (cmd) {
    case "open": {
      if (rest.length > 1) {
        throw new UsageError("open takes at most one directory");
      }
      args.push(path.resolve(rest[0] ?? process.cwd()));
      break;
    }
    case "refresh":
    case "wait":
    case "state":
    case "ping": {
      if (rest.length > 0) {
        throw new UsageError(`${cmd} takes no arguments`);
      }
      break;
    }
    case "scope": {
      if (rest.length !== 1 || (rest[0] !== "all" && rest[0] !== "current")) {
        throw new UsageError("scope expects 'all' or 'current'");
      }
      args.push(rest[0]);
      break;
    }
    case "select": {
      if (rest.length !== 1) {
        throw new UsageError("select expects one target (all-changes, branch-changes or a repository)");
      }
      args.push(rest[0]);
      break;
    }
    case "changes": {
      if (rest.length !== 1 || (rest[0] !== "working" && rest[0] !== "branch")) {
        throw new UsageError("changes expects 'working' or 'branch'");
      }
      args.push(rest[0]);
      break;
    }
    case "mode": {
      if (rest.length !== 1) {
        throw new UsageError("mode expects 'inline', 'split' or 'source'");
      }
      args.push(rest[0]);
      break;
    }
    case "close-preview": {
      if (rest.length > 0) {
        throw new UsageError("close-preview takes no arguments");
      }
      break;
    }
    case "diff": {
      if (rest.length !== 1) {
        throw new UsageError("diff expects one file path");
      }
      args.push(rest[0]);
      break;
    }
    case "open-file": {
      if (rest.length !== 1) {
        throw new UsageError("open-file expects one file path");
      }
      args.push(rest[0]);
      break;
    }
    case "open-git":
    case "close-git":
    case "toggle-git": {
      if (rest.length > 1) {
        throw new UsageError(`${cmd} takes at most one repository`);
      }
      if (rest.length === 1) {
        args.push(rest[0]);
      }
      break;
    }
    case "update":
    case "rebase": {
      if (rest.length > 1) {
        throw new UsageError(`${cmd} takes at most one target (repo, 'all' or 'scope')`);
      }
      if (rest.length === 1) {
        args.push(rest[0]);
      }
      break;
    }
    case "branches": {
      if (rest.length > 1) {
        throw new UsageError("branches takes at most one repository");
      }
      if (rest.length === 1) {
        args.push(rest[0]);
      }
      break;
    }
    case "switch": {
      if (rest.length < 1 || rest.length > 2) {
        throw new UsageError("switch expects a branch and an optional repository");
      }
      args.push(rest[0]);
      if (rest.length === 2) {
        args.push(rest[1]);
      }
      break;
    }
    default:
      throw new UsageError(`unknown command: ${cmd}`);
  }

  const window = options.window !== undefined
    ? String(options.window)
    : (process.env.TERN_WINDOW_KEY !== undefined ? process.env.TERN_WINDOW_KEY : "");

  const request = { op: cmd, args, window };
  if (options.pane !== undefined) {
    request.pane = options.pane;
  }
  if (options.timeout !== undefined) {
    request.timeout_ms = Math.round(options.timeout);
  }
  return request;
}

async function sendRequest(request, timeoutMs, options) {
  const dirs = bridgeDirs();
  const queueDir = request.op === "open" ? dirs.open : dirs.requests;
  fs.mkdirSync(queueDir, { recursive: true });
  fs.mkdirSync(dirs.responses, { recursive: true });

  const id = `${process.pid}-${Date.now()}-${crypto.randomBytes(4).toString("hex")}`;
  const requestPath = path.join(queueDir, `${id}.json`);
  const temporaryPath = `${requestPath}.tmp`;
  fs.writeFileSync(temporaryPath, JSON.stringify({ id, ...request }), "utf8");
  fs.renameSync(temporaryPath, requestPath);

  const needsWake = request.op === "open";
  if (needsWake) {
    wakeWindow(options);
  }
  let nextWake = Date.now() + 400;
  const responsePath = path.join(dirs.responses, `${id}.json`);
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (fs.existsSync(responsePath)) {
      let text;
      try {
        text = fs.readFileSync(responsePath, "utf8");
      } catch {
        await sleep(15);
        continue;
      }
      let parsed;
      try {
        parsed = JSON.parse(text);
      } catch {
        await sleep(15);
        continue;
      }
      try {
        fs.unlinkSync(responsePath);
      } catch {
        // Another process already cleaned it up.
      }
      return parsed;
    }
    if (needsWake && Date.now() >= nextWake) {
      wakeWindow(options);
      nextWake = Date.now() + 400;
    }
    await sleep(25);
  }

  try {
    fs.unlinkSync(requestPath);
  } catch {
    // The window half may already have consumed it.
  }
  throw new Error(
    `timed out after ${timeoutMs} ms waiting for Tern TMR plugin ` +
    `(is Tern open with the ${PLUGIN_ID} plugin loaded?)`
  );
}

async function main() {
  let parsed;
  try {
    parsed = parseArgs(process.argv.slice(2));
  } catch (err) {
    if (err instanceof UsageError) {
      process.stderr.write(`tmr: ${err.message}\n\n${HELP}\n`);
      return 2;
    }
    throw err;
  }

  if (parsed.help) {
    process.stdout.write(`${HELP}\n`);
    return 0;
  }
  if (parsed.version) {
    process.stdout.write(`${VERSION}\n`);
    return 0;
  }

  let request;
  try {
    request = buildRequest(parsed.positionals, parsed.options);
  } catch (err) {
    if (err instanceof UsageError) {
      process.stderr.write(`tmr: ${err.message}\n\n${HELP}\n`);
      return 2;
    }
    throw err;
  }

  const timeoutMs = parsed.options.timeout ?? DEFAULT_TIMEOUT_MS;
  try {
    const response = await sendRequest(request, timeoutMs, parsed.options);
    process.stdout.write(`${JSON.stringify(response)}\n`);
    if (response && response.ok === false) {
      return 1;
    }
    return 0;
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err);
    process.stdout.write(`${JSON.stringify({ ok: false, error: message })}\n`);
    return 1;
  }
}

process.exitCode = await main();
