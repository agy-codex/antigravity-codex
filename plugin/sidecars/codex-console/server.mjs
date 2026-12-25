import http from "node:http";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import zlib from "node:zlib";
import { execFile, execFileSync, spawn } from "node:child_process";

const CODEX_DIR = process.env.CODEX_HOME || path.join(os.homedir(), ".codex");
const SESSIONS_DIR = path.join(CODEX_DIR, "sessions");
const STATE_DB = path.join(CODEX_DIR, "state_5.sqlite");
const STATUS_FILE = path.join(CODEX_DIR, "antigravity-codex-status.json");
const CONFIG_FILE = path.join(CODEX_DIR, "config.toml");
const HTML_PATH = new URL("./index.html", import.meta.url);

const MAX_RETURN_ITEMS = 400;
let cachedAuth = { checkedAt: 0, loggedIn: null, text: "检测中..." };
let cachedQuota = { checkedAt: 0, data: null };
const rolloutPathCache = new Map();
const parsedFileCache = new Map();

function readHtml() {
  return fs.readFileSync(HTML_PATH, "utf8");
}

function isWindowsBatchFile(filePath) {
  return process.platform === "win32" && /\.(cmd|bat)$/i.test(String(filePath || "").trim());
}

function resolveNativeCodexFromShim(cmdPath) {
  if (!isWindowsBatchFile(cmdPath)) return null;
  try {
    const st = fs.statSync(cmdPath);
    if (!st.isFile() || st.size > 16384) return null;
    const raw = fs.readFileSync(cmdPath, "utf8");
    const m = raw.match(/(?:%dp0%|%~dp0)[\\/]+([^"'\r\n]+?[\\/]codex\.js)/i);
    if (!m) return null;
    const jsPath = path.resolve(path.dirname(cmdPath), m[1]);
    if (!fs.existsSync(jsPath)) return null;
    const pkgRoot = fs.realpathSync(path.dirname(path.dirname(jsPath)));
    const target = process.arch === "arm64"
      ? { pkg: "codex-win32-arm64", triple: "aarch64-pc-windows-msvc" }
      : (process.arch === "x64" ? { pkg: "codex-win32-x64", triple: "x86_64-pc-windows-msvc" } : null);
    if (!target) return null;
    const candidates = [
      path.join(pkgRoot, "node_modules", "@openai", target.pkg, "vendor", target.triple, "bin", "codex.exe"),
      path.join(path.dirname(pkgRoot), target.pkg, "vendor", target.triple, "bin", "codex.exe"),
      path.join(pkgRoot, "vendor", target.triple, "bin", "codex.exe"),
    ];
    for (const exe of candidates) {
      if (fs.existsSync(exe) && fs.statSync(exe).isFile()) return exe;
    }
  } catch {}
  return null;
}

function quoteWindowsCmdArg(arg, forceQuote = false) {
  const s = String(arg || "").replace(/[\r\n]/g, "");
  if (!forceQuote && s.length > 0 && !/[\s"&()^|<>!%]/.test(s)) return s;
  return `"${s.replace(/"/g, '""')}"`;
}

function buildCodexSpawnSpec(cmd, args = []) {
  const rawCmd = String(cmd || "").trim();
  if (!isWindowsBatchFile(rawCmd)) {
    return { file: rawCmd, args, options: {}, viaShell: false, missing: false };
  }
  const hasPathSep = /[\\/]/.test(rawCmd) || path.isAbsolute(rawCmd);
  if (hasPathSep && !fs.existsSync(rawCmd)) {
    return { file: rawCmd, args, options: {}, viaShell: false, missing: true };
  }
  const nativeExe = resolveNativeCodexFromShim(rawCmd);
  if (nativeExe) {
    return { file: nativeExe, args, options: {}, viaShell: false, missing: false };
  }
  const parts = [quoteWindowsCmdArg(rawCmd, true), ...args.map((a) => quoteWindowsCmdArg(a, false))];
  return {
    file: process.env.ComSpec || "cmd.exe",
    args: ["/d", "/s", "/c", `"${parts.join(" ")}"`],
    options: { windowsVerbatimArguments: true },
    viaShell: true,
    missing: false,
  };
}

function execAsync(cmd, args, timeoutMs = 5000) {
  return new Promise((resolve) => {
    const spec = buildCodexSpawnSpec(cmd, args);
    if (spec.missing) {
      return resolve({ ok: false, code: "ENOENT", stdout: "", stderr: "" });
    }
    try {
      execFile(spec.file, spec.args, { cwd: os.homedir(), windowsHide: true, timeout: timeoutMs, maxBuffer: 256 * 1024, ...spec.options }, (err, stdout, stderr) => {
        resolve({
          ok: !err,
          code: err?.code,
          stdout: (stdout || "").toString().trim(),
          stderr: (stderr || "").toString().trim(),
        });
      });
    } catch (err) {
      resolve({
        ok: false,
        code: err?.code,
        stdout: "",
        stderr: String(err?.message || err),
      });
    }
  });
}

function readTomlDefaults() {
  const defaults = { model: "", effort: "", tier: "" };
  try {
    const raw = fs.readFileSync(CONFIG_FILE, "utf8");
    for (const line of raw.split(/\r?\n/)) {
      const trimmed = line.trim();
      if (trimmed.startsWith("[")) break;
      const mModel = trimmed.match(/^model\s*=\s*"([^"]+)"/);
      if (mModel) defaults.model = mModel[1];
      const mEff = trimmed.match(/^model_reasoning_effort\s*=\s*"([^"]+)"/);
      if (mEff) defaults.effort = mEff[1];
      const mTier = trimmed.match(/^service_tier\s*=\s*"([^"]+)"/);
      if (mTier) defaults.tier = mTier[1];
    }
  } catch {}
  return defaults;
}

function normalizeWsKey(p) {
  if (!p) return "";
  let s = String(p).trim();
  if (s.startsWith("file://")) {
    try {
      s = decodeURIComponent(new URL(s).pathname);
      if (process.platform === "win32" && /^\/[A-Za-z]:/.test(s)) s = s.slice(1);
    } catch {}
  }
  try {
    s = fs.realpathSync(s);
  } catch {}
  return s.replace(/[\\/]+$/, "");
}

function readStatusStore() {
  try {
    if (!fs.existsSync(STATUS_FILE)) return { active_key: "", runs: {} };
    const raw = JSON.parse(fs.readFileSync(STATUS_FILE, "utf8"));
    if (!raw || typeof raw !== "object") return { active_key: "", runs: {} };
    if (raw.schema_version === 2 && raw.runs && typeof raw.runs === "object") {
      return { active_key: raw.active_key || "", runs: raw.runs };
    }
    const k0 = normalizeWsKey(raw.workspace || "") || "__default__";
    return { active_key: k0, runs: { [k0]: raw } };
  } catch {
    return { active_key: "", runs: {} };
  }
}

const SLEEP_SAB = new Int32Array(new SharedArrayBuffer(4));
function sleepMsSync(ms) {
  try {
    Atomics.wait(SLEEP_SAB, 0, 0, Math.max(1, ms));
  } catch {}
}

/**
 * Serialized read-modify-write for antigravity-codex-status.json.
 * Acquires an exclusive lock file, re-reads fresh disk state inside the lock,
 * applies the localized mutation, and atomically replaces the status file so
 * concurrent updates from other chats/runners are never clobbered.
 */
function mutateStatusStore(mutator) {
  const lockPath = STATUS_FILE + ".write.lock";
  fs.mkdirSync(path.dirname(STATUS_FILE), { recursive: true });
  let lockFd = null;
  const rawTimeout = Number(process.env.CODEX_STATUS_LOCK_TIMEOUT_MS || 2500);
  const timeoutMs = Number.isFinite(rawTimeout) && rawTimeout >= 50 ? rawTimeout : 2500;
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      lockFd = fs.openSync(lockPath, "wx");
      fs.writeSync(lockFd, `${process.pid}\n`);
      break;
    } catch (err) {
      if (err && err.code === "EEXIST") {
        try {
          const st = fs.statSync(lockPath);
          if (Date.now() - st.mtimeMs > 15000) {
            try { fs.unlinkSync(lockPath); } catch {}
            continue;
          }
        } catch {}
        sleepMsSync(20);
        continue;
      }
      break;
    }
  }
  if (lockFd === null) {
    return { ok: false, locked: true, error: "Timed out acquiring status lock" };
  }
  try {
    const store = readStatusStore();
    if (!store.runs || typeof store.runs !== "object") store.runs = {};
    const outcome = mutator(store);
    if (outcome && outcome.save) {
      const now = Math.floor(Date.now() / 1000);
      const out = {
        schema_version: 2,
        active_key: outcome.activeKey !== undefined ? outcome.activeKey : (store.active_key || ""),
        updated_at: now,
        runs: store.runs,
      };
      const tmp = `${STATUS_FILE}.tmp.${process.pid}.${Date.now()}`;
      fs.writeFileSync(tmp, JSON.stringify(out, null, 2), "utf8");
      fs.renameSync(tmp, STATUS_FILE);
    }
    return outcome ? outcome.result : { ok: true };
  } finally {
    if (lockFd !== null) {
      try { fs.closeSync(lockFd); } catch {}
      try { fs.unlinkSync(lockPath); } catch {}
    }
  }
}

function selectStateFromStore(store, requestedWs, pinnedKey, requestedConv) {
  const runs = store.runs || {};
  const entries = Object.entries(runs).filter(([, v]) => v && typeof v === "object");
  const workspaces = entries
    .map(([key, v]) => ({
      key,
      project_name: v.project_name || path.basename(v.workspace || key) || key,
      workspace: v.workspace || key,
      status: v.status || "ready",
      session_title: v.session_title || "",
      updated_at: v.updated_at || v.finished_at || v.started_at || 0,
    }))
    .sort((a, b) => {
      const ra = a.status === "running" ? 1 : 0;
      const rb = b.status === "running" ? 1 : 0;
      if (ra !== rb) return rb - ra;
      return (b.updated_at || 0) - (a.updated_at || 0);
    });

  if (entries.length === 0) {
    return { state: null, selectedKey: "", matchScope: "none", workspaces: [] };
  }

  if (pinnedKey && runs[pinnedKey]) {
    return { state: runs[pinnedKey], selectedKey: pinnedKey, matchScope: "pinned", workspaces };
  }

  const normReq = normalizeWsKey(requestedWs);
  const normConv = String(requestedConv || "").trim();

  // Exact host conversation binding takes top priority (even if the user opened chat in workspace A
  // and explicitly picked Codex project B via /codex in this conversation).
  if (normConv) {
    if (runs[normConv] && typeof runs[normConv] === "object") {
      const e = runs[normConv];
      // Merge live or latest child execution record (conv_id === normConv) so the monitor streams
      // real-time progress and transcript immediately while keeping selectedKey bound to normConv.
      const eWs = normalizeWsKey(e.ws_key || e.workspace || "");
      const eSid = String(e.session_id || "").trim();
      const eBid = String(e.binding_id || "").trim();
      const eUpdated = e.updated_at || 0;
      const childRuns = Object.values(runs)
        .filter((v) => {
          if (!v || typeof v !== "object" || v.run_id === normConv || v.conv_id !== normConv) return false;
          const vBid = String(v.binding_id || "").trim();
          const exactBinding = !!(eBid && vBid && vBid === eBid);
          if (eBid && vBid && !exactBinding) return false;
          const vWs = normalizeWsKey(v.ws_key || v.workspace || "");
          // Allow cross-directory runs when binding_id matches this exact binding;
          // only require matching workspace for legacy entries without binding_id.
          if (!exactBinding && eWs && vWs && vWs !== eWs) return false;
          const vSid = String(v.session_id || "").trim();
          if (!exactBinding && eSid && vSid && vSid !== eSid) return false;
          // If the binding was reset/rebound after this child run started and doesn't match the same session, ignore stale child
          const vStarted = v.started_at || v.updated_at || 0;
          if ((!eSid || !vSid) && !exactBinding && eUpdated > 0 && vStarted > 0 && vStarted < eUpdated) return false;
          return true;
        })
        .sort((a, b) => {
          const exactA = eBid && String(a.binding_id || "").trim() === eBid;
          const exactB = eBid && String(b.binding_id || "").trim() === eBid;
          if (exactA !== exactB) return exactA ? -1 : 1;
          if (exactA) {
            return (b.started_at || 0) - (a.started_at || 0)
              || (b.updated_at || 0) - (a.updated_at || 0)
              || Number(b.session_id === eSid) - Number(a.session_id === eSid);
          }
          const ra = a.status === "running" ? 1 : 0;
          const rb = b.status === "running" ? 1 : 0;
          if (ra !== rb) return rb - ra;
          return (b.updated_at || b.finished_at || b.started_at || 0) - (a.updated_at || a.finished_at || a.started_at || 0);
        });
      let merged = e;
      if (childRuns.length > 0 && e.status !== "exited") {
        const child = childRuns[0];
        const childIsNewer = (child.updated_at || child.started_at || 0) >= (e.updated_at || 0);
        const exactChildBinding = !!(eBid && child.binding_id && String(child.binding_id).trim() === eBid);
        if (child.status === "running" || childIsNewer || exactChildBinding) {
          merged = {
            ...e,
            status: child.status || e.status,
            mode: child.mode || e.mode,
            workspace: child.workspace || e.workspace,
            session_id: child.session_id || e.session_id,
            session_title: child.session_id && child.session_id !== eSid ? (child.session_title || "") : e.session_title,
            started_at: child.started_at ?? e.started_at,
            finished_at: child.status === "running" ? null : (child.finished_at ?? e.finished_at),
            duration_s: child.duration_s ?? e.duration_s,
            exit_code: child.exit_code ?? e.exit_code,
            usage: child.usage || e.usage,
            git_status: child.git_status || e.git_status,
            git_diff_stat: child.git_diff_stat || e.git_diff_stat,
            summary_preview: child.summary_preview || e.summary_preview,
            events_file: child.events_file || e.events_file,
            updated_at: Math.max(e.updated_at || 0, child.updated_at || 0),
          };
        }
      }
      return { state: merged, selectedKey: normConv, matchScope: "workspace", workspaces };
    }
    // Recover gracefully if the conv-* binding was evicted by older LRU logic but child runs still exist
    const orphanChildren = Object.values(runs)
      .filter((v) => v && typeof v === "object" && v.conv_id === normConv)
      .sort((a, b) => {
        const ra = a.status === "running" ? 1 : 0;
        const rb = b.status === "running" ? 1 : 0;
        if (ra !== rb) return rb - ra;
        return (b.updated_at || b.finished_at || b.started_at || 0) - (a.updated_at || a.finished_at || a.started_at || 0);
      });
    if (orphanChildren.length > 0) {
      return { state: orphanChildren[0], selectedKey: normConv, matchScope: "workspace", workspaces };
    }
    // If host conversation ID was provided but has no binding of its own, never auto-bind to
    // another conv-* entry OR to a child run-* entry explicitly owned by another conversation.
    if (normReq) {
      const nonConvMatched = workspaces.filter((w) => {
        if (w.key.startsWith("conv-")) return false;
        const entry = runs[w.key];
        if (entry && entry.conv_id && String(entry.conv_id).trim() !== normConv) return false;
        const eWs = (entry && entry.ws_key) ? normalizeWsKey(entry.ws_key) : normalizeWsKey(w.workspace);
        return eWs === normReq || normalizeWsKey(w.key) === normReq;
      });
      if (nonConvMatched.length > 0) {
        const best = nonConvMatched[0];
        return { state: runs[best.key], selectedKey: best.key, matchScope: "workspace", workspaces };
      }
    }
    return { state: null, selectedKey: "", matchScope: "unmatched", workspaces };
  }

  if (normReq) {
    const matched = workspaces.filter((w) => {
      const entry = runs[w.key];
      const eWs = (entry && entry.ws_key) ? normalizeWsKey(entry.ws_key) : normalizeWsKey(w.workspace);
      return eWs === normReq || normalizeWsKey(w.key) === normReq;
    });
    if (matched.length > 0) {
      const best = matched[0];
      return { state: runs[best.key], selectedKey: best.key, matchScope: "workspace", workspaces };
    }
    // Never auto-display another workspace's conversation when the current workspace has no task
    return { state: null, selectedKey: "", matchScope: "unmatched", workspaces };
  }

  // Never leak another project's transcript when neither workspace nor pinned task key is specified
  return { state: null, selectedKey: "", matchScope: "unscoped", workspaces };
}

let authCheckInFlight = false;
function refreshCodexAuthInBackground() {
  if (authCheckInFlight) return;
  authCheckInFlight = true;
  (async () => {
    try {
      const codexBin = resolveCodexBinary();
      const res = await execAsync(codexBin, ["login", "status"]);
      const combined = [res.stdout, res.stderr].filter(Boolean).join(" ").trim();
      // 仅明确的未登录响应才显示登录提示，启动错误和超时单独报告。
      if (/\bnot logged in\b/i.test(combined)) {
        cachedAuth = { checkedAt: Date.now(), loggedIn: false, text: "请在终端运行 codex login" };
      } else if (res.ok) {
        cachedAuth = { checkedAt: Date.now(), loggedIn: true, text: "已登录" };
      } else {
        const text = res.code === "ENOENT" ? "未找到 Codex CLI，请检查 PATH 或 CODEX_BIN" : "无法检查 Codex CLI 登录状态，请运行 codex login status";
        cachedAuth = { checkedAt: Date.now(), loggedIn: null, text };
      }
    } catch {
      cachedAuth = { checkedAt: Date.now(), loggedIn: null, text: "无法检查 Codex CLI 登录状态" };
    } finally {
      authCheckInFlight = false;
    }
  })();
}

async function checkCodexAuth() {
  const now = Date.now();
  if (now - cachedAuth.checkedAt >= (cachedAuth.loggedIn === null ? 10_000 : 60_000)) {
    refreshCodexAuthInBackground();
  }
  return cachedAuth;
}

function cleanUserText(text) {
  const s = String(text || "").trim();
  const m = s.match(/<stdin>\s*([\s\S]*?)\s*<\/stdin>/);
  if (m && m[1] && s.startsWith("You are the Principal Software Engineer")) {
    return m[1].trim();
  }
  return s;
}

function clampText(text, maxLen) {
  const s = String(text || "").trim();
  if (s.length <= maxLen) return s;
  return s.slice(0, maxLen) + "…";
}

function extractTextFromContent(content) {
  if (!Array.isArray(content)) return typeof content === "string" ? content.trim() : "";
  const parts = [];
  for (const part of content) {
    if (!part) continue;
    if (typeof part === "string") {
      parts.push(part);
    } else if (typeof part.text === "string") {
      parts.push(part.text);
    }
  }
  return parts.join("\n").trim();
}

function formatCommand(item) {
  if (Array.isArray(item.parsed_cmd) && item.parsed_cmd.length > 0) {
    const first = item.parsed_cmd[0];
    if (first && first.cmd) return clampText(first.cmd, 240);
  }
  if (Array.isArray(item.command)) {
    const arr = item.command;
    if (arr.length >= 3 && (arr[1] === "-lc" || arr[1] === "-c")) {
      return clampText(arr[2], 240);
    }
    return clampText(arr.join(" "), 240);
  }
  if (typeof item.command === "string") {
    return clampText(item.command, 240);
  }
  return "";
}

function findRolloutPath(sessionId) {
  if (!sessionId) return null;
  const cached = rolloutPathCache.get(sessionId);
  if (cached && cached.checkedAt > Date.now() - 10_000 && fs.existsSync(cached.path)) {
    return cached.path;
  }

  let bestPath = null;
  let bestMtime = -1;
  try {
    if (!fs.existsSync(SESSIONS_DIR)) return null;
    const years = fs.readdirSync(SESSIONS_DIR).sort().reverse();
    for (const y of years) {
      const yDir = path.join(SESSIONS_DIR, y);
      let months;
      try {
        months = fs.readdirSync(yDir).sort().reverse();
      } catch {
        continue;
      }
      for (const m of months) {
        const mDir = path.join(yDir, m);
        let days;
        try {
          days = fs.readdirSync(mDir).sort().reverse();
        } catch {
          continue;
        }
        for (const d of days) {
          const dDir = path.join(mDir, d);
          let files;
          try {
            files = fs.readdirSync(dDir).sort().reverse();
          } catch {
            continue;
          }
          for (const f of files) {
            if ((f.endsWith(".jsonl") || f.endsWith(".jsonl.zst")) && f.includes(sessionId)) {
              const full = path.join(dDir, f);
              try {
                const st = fs.statSync(full);
                if (st.size > 0 && st.mtimeMs > bestMtime) {
                  bestMtime = st.mtimeMs;
                  bestPath = full;
                }
              } catch {}
            }
          }
          if (bestPath) {
            rolloutPathCache.set(sessionId, { path: bestPath, checkedAt: Date.now() });
            return bestPath;
          }
        }
      }
    }
  } catch {}
  return bestPath;
}

function readRolloutText(filePath) {
  if (!filePath.endsWith(".zst")) {
    return fs.readFileSync(filePath, "utf8");
  }
  if (typeof zlib.zstdDecompressSync === "function") {
    return zlib.zstdDecompressSync(fs.readFileSync(filePath)).toString("utf8");
  }
  const bins = process.platform === "win32"
    ? ["zstd", "zstd.exe"]
    : ["zstd", "/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"];
  for (const bin of bins) {
    try {
      return execFileSync(bin, ["-dc", filePath], { encoding: "utf8", maxBuffer: 256 * 1024 * 1024 });
    } catch {}
  }
  return "";
}

function parseRolloutFile(filePath, fullMode = false) {
  let stat;
  try {
    stat = fs.statSync(filePath);
  } catch {
    return null;
  }
  const cacheKey = fullMode ? (filePath + "::full") : filePath;
  const cached = parsedFileCache.get(cacheKey);
  if (cached && cached.mtimeMs === stat.mtimeMs && cached.size === stat.size) {
    return cached;
  }

  let raw = "";
  try {
    raw = (typeof readRolloutText === "function") ? readRolloutText(filePath) : fs.readFileSync(filePath, "utf8");
  } catch {
    return null;
  }

  const lines = raw.split(/\r?\n/);
  const items = [];
  let turnActive = false;
  const recentMsgSeen = new Map();

  function isDuplicateMsg(kind, text, lineIdx, ts) {
    const key = kind + "|" + text.slice(0, 120);
    const prev = recentMsgSeen.get(key);
    const tsMs = ts ? Date.parse(ts) : NaN;
    if (prev) {
      const closeInLines = lineIdx - prev.lineIdx <= 20;
      const closeInTime = !isNaN(tsMs) && !isNaN(prev.tsMs) && Math.abs(tsMs - prev.tsMs) <= 5000;
      if (closeInLines || closeInTime) return true;
    }
    recentMsgSeen.set(key, { lineIdx, tsMs });
    if (recentMsgSeen.size > 64) {
      const oldest = recentMsgSeen.keys().next().value;
      recentMsgSeen.delete(oldest);
    }
    return false;
  }

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (!line || line[0] !== "{") continue;
    if (line.indexOf('"event_msg"') === -1 && line.indexOf('"response_item"') === -1) continue;
    let d;
    try {
      d = JSON.parse(line);
    } catch {
      continue;
    }
    const ts = d.timestamp || "";
    const pl = d.payload;
    if (!pl || typeof pl !== "object") continue;

    if (d.type === "event_msg") {
      if (pl.type === "task_started") {
        turnActive = true;
      } else if (pl.type === "task_complete" || pl.type === "turn_aborted") {
        turnActive = false;
      } else if (pl.type === "item_completed" && pl.item && typeof pl.item === "object") {
        const item = pl.item;
        const it = item.type;
        if (it === "UserMessage") {
          const text = cleanUserText(extractTextFromContent(item.content));
          if (text && !isDuplicateMsg("user", text, i, ts)) {
            items.push({ id: item.id || ("u-" + i), kind: "user", text: clampText(text, 3500), ts });
          }
        } else if (it === "AgentMessage") {
          const text = extractTextFromContent(item.content);
          if (text) {
            const kind = item.phase === "commentary" ? "commentary" : "assistant";
            if (!isDuplicateMsg(kind, text, i, ts)) {
              items.push({ id: item.id || ("a-" + i), kind, text: clampText(text, 4000), ts });
            }
          }
        } else if (it === "CommandExecution") {
          const cmd = formatCommand(item);
          if (cmd) {
            const exitCode = typeof item.exit_code === "number" ? item.exit_code : null;
            const failed = item.status === "failed" || (exitCode !== null && exitCode !== 0);
            items.push({
              id: item.id || ("c-" + i),
              kind: "command",
              cmd,
              status: failed ? "failed" : (item.status || "completed"),
              exitCode,
              output: clampText(item.aggregated_output || item.output || "", 600),
              ts,
            });
          }
        } else if (it === "FileChange") {
          const changes = Array.isArray(item.changes) ? item.changes : [];
          const summary = changes.map((c) => c.path || c.file || "").filter(Boolean).slice(0, 6).join(", ");
          if (summary) {
            items.push({ id: item.id || ("f-" + i), kind: "file", summary: clampText(summary, 240), ts });
          }
        } else if (it === "McpToolCall") {
          if (item.tool === "update_running_summary") continue;
          const toolName = item.tool || item.server || "MCP 工具";
          items.push({
            id: item.id || ("m-" + i),
            kind: "tool",
            name: clampText(toolName, 100),
            status: item.status || "completed",
            ts,
          });
        }
      }
    } else if (d.type === "response_item" && pl.type === "message" && (pl.role === "user" || pl.role === "assistant")) {
      const rawText = extractTextFromContent(pl.content);
      const text = pl.role === "user" ? cleanUserText(rawText) : rawText;
      if (!text) continue;
      if (pl.role === "user" && (/^#\s*AGENTS\.md/i.test(text) || /^<environment_context>/i.test(text) || /^<INSTRUCTIONS>/i.test(text) || /^<permissions instructions>/i.test(text) || /^<app-context>/i.test(text) || /^<collaboration_mode>/i.test(text))) {
        continue;
      }
      const kind = pl.role === "user" ? "user" : (pl.phase === "commentary" ? "commentary" : "assistant");
      if (!isDuplicateMsg(kind, text, i, ts)) {
        items.push({ id: pl.id || ("r-" + i), kind, text: clampText(text, 3500), ts });
      }
    }
  }

  const totalCount = items.length;
  const dialogueCount = items.filter((it) => it.kind === "user" || it.kind === "assistant").length;
  const shouldTrunc = !fullMode && totalCount > MAX_RETURN_ITEMS;
  const sliced = shouldTrunc ? items.slice(-MAX_RETURN_ITEMS) : items;
  const result = {
    mtimeMs: stat.mtimeMs,
    size: stat.size,
    totalCount,
    dialogueCount,
    truncated: shouldTrunc,
    turnActive,
    items: sliced,
  };
  parsedFileCache.set(cacheKey, result);
  if (parsedFileCache.size > 16) {
    const firstKey = parsedFileCache.keys().next().value;
    parsedFileCache.delete(firstKey);
  }
  return result;
}

function parseLiveEventsFile(eventsPath) {
  if (!eventsPath || !fs.existsSync(eventsPath)) return null;
  let raw = "";
  try {
    raw = fs.readFileSync(eventsPath, "utf8");
  } catch {
    return null;
  }
  const lines = raw.split(/\r?\n/);
  let threadId = "";
  let liveStep = "";
  const items = [];

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (!line || line[0] !== "{") continue;
    let d;
    try {
      d = JSON.parse(line);
    } catch {
      continue;
    }
    if (d.type === "thread.started" && d.thread_id) {
      threadId = d.thread_id;
    } else if (d.type === "turn.started") {
      liveStep = "正在分析任务与上下文…";
    } else if (d.type === "item.started" && d.item) {
      const it = d.item;
      if (it.type === "command_execution" && it.command) {
        liveStep = "正在运行命令：" + clampText(it.command, 90);
      } else if (it.type === "reasoning") {
        liveStep = "正在思考推理…";
      } else if (it.type === "mcp_tool_call") {
        liveStep = "正在调用工具：" + clampText(it.tool || it.server || "", 60);
      } else if (it.type === "file_change") {
        liveStep = "正在修改文件…";
      }
    } else if (d.type === "item.completed" && d.item) {
      const it = d.item;
      if (it.type === "agent_message" && it.text) {
        items.push({ id: it.id || ("ev-a-" + i), kind: "assistant", text: clampText(it.text, 4000), ts: "" });
        liveStep = "已输出阶段结果，继续处理中…";
      } else if (it.type === "command_execution" && it.command) {
        const failed = it.status === "failed" || (typeof it.exit_code === "number" && it.exit_code !== 0);
        items.push({
          id: it.id || ("ev-c-" + i),
          kind: "command",
          cmd: clampText(it.command, 240),
          status: failed ? "failed" : "completed",
          exitCode: typeof it.exit_code === "number" ? it.exit_code : null,
          output: clampText(it.aggregated_output || "", 600),
          ts: "",
        });
      } else if (it.type === "file_change" && Array.isArray(it.changes)) {
        const summary = it.changes.map((c) => c.path || "").filter(Boolean).slice(0, 6).join(", ");
        if (summary) {
          items.push({ id: it.id || ("ev-f-" + i), kind: "file", summary: clampText(summary, 240), ts: "" });
        }
      }
    } else if (d.type === "turn.completed") {
      liveStep = "";
    }
  }

  return { threadId, liveStep, items: items.slice(-MAX_RETURN_ITEMS) };
}

function buildTranscript(state, fullMode = false) {
  if (!state || state.status === "exited") {
    return { sessionId: "", source: "none", totalCount: 0, truncated: false, liveStep: "", items: [] };
  }

  let sessionId = state.session_id || "";
  let liveStep = "";
  let liveEvents = null;

  if (state.events_file) {
    liveEvents = parseLiveEventsFile(state.events_file);
    if (liveEvents) {
      if (!sessionId && liveEvents.threadId) sessionId = liveEvents.threadId;
      if (state.status === "running" && liveEvents.liveStep) liveStep = liveEvents.liveStep;
    }
  }

  if (sessionId) {
    const rolloutPath = findRolloutPath(sessionId);
    if (rolloutPath) {
      const parsed = parseRolloutFile(rolloutPath, fullMode);
      if (parsed && parsed.items.length > 0) {
        return {
          sessionId,
          source: "rollout",
          totalCount: parsed.totalCount,
          dialogueCount: parsed.dialogueCount,
          truncated: parsed.truncated,
          liveStep: liveStep || (state.status === "running" ? "Codex 正在执行中…" : ""),
          items: parsed.items,
        };
      }
    }
  }

  if (liveEvents && liveEvents.items.length > 0) {
    return {
      sessionId,
      source: "events",
      totalCount: liveEvents.items.length,
      truncated: false,
      liveStep: liveStep || (state.status === "running" ? "Codex 正在执行中…" : ""),
      items: liveEvents.items,
    };
  }

  return {
    sessionId,
    source: sessionId ? "missing_local" : "none",
    totalCount: 0,
    truncated: false,
    liveStep: state.status === "running" ? (liveStep || "Codex 正在启动并读取工作区…") : "",
    items: [],
  };
}

function extractQueryParams(req) {
  const empty = { workspace: "", key: "", conv: "", all: "", full: "", project: "", session_id: "", session_title: "", model: "", effort: "", tier: "", title: "" };
  try {
    if (req && typeof req === "object") {
      if (req.query && typeof req.query === "object") {
        const q = req.query;
        return {
          workspace: q.workspace || "",
          key: q.key || "",
          conv: q.conv || "",
          all: q.all || "",
          full: q.full || "",
          project: q.project || "",
          session_id: q.session_id || "",
          session_title: q.session_title || "",
          model: q.model || "",
          effort: q.effort || "",
          tier: q.tier || "",
          title: q.title || "",
        };
      }
      if (typeof req.url === "string") {
        const u = new URL(req.url, "http://127.0.0.1");
        return {
          workspace: u.searchParams.get("workspace") || "",
          key: u.searchParams.get("key") || "",
          conv: u.searchParams.get("conv") || "",
          all: u.searchParams.get("all") || "",
          full: u.searchParams.get("full") || "",
          project: u.searchParams.get("project") || "",
          session_id: u.searchParams.get("session_id") || "",
          session_title: u.searchParams.get("session_title") || "",
          model: u.searchParams.get("model") || "",
          effort: u.searchParams.get("effort") || "",
          tier: u.searchParams.get("tier") || "",
          title: u.searchParams.get("title") || "",
        };
      }
      // Antigravity sidecar_sdk passes a flat object merged from URL searchParams & JSON body
      const s = (v) => (typeof v === "string" ? v : "");
      return {
        workspace: s(req.workspace),
        key: s(req.key),
        conv: s(req.conv),
        all: typeof req.all === "string" ? req.all : (req.all === true ? "1" : ""),
        full: typeof req.full === "string" ? req.full : (req.full === true ? "1" : ""),
        project: s(req.project),
        session_id: s(req.session_id),
        session_title: s(req.session_title),
        model: s(req.model),
        effort: s(req.effort),
        tier: s(req.tier),
        title: s(req.title),
      };
    }
    return empty;
  } catch {
    return empty;
  }
}

let cachedOptionsData = null;
let cachedOptionsAt = 0;

function readPickerOptions(forceFresh = false) {
  const now = Date.now();
  if (!forceFresh && cachedOptionsData && now - cachedOptionsAt < 5000) {
    return cachedOptionsData;
  }
  const defaults = readTomlDefaults();
  const models = [];
  const effortSet = new Set();
  const cachePath = path.join(CODEX_DIR, "models_cache.json");
  try {
    if (fs.existsSync(cachePath)) {
      const parsed = JSON.parse(fs.readFileSync(cachePath, "utf8"));
      for (const m of (parsed.models || [])) {
        if (m && m.visibility === "list" && m.slug) {
          models.push({ slug: m.slug, name: m.display_name || m.slug });
          for (const lvl of (m.supported_reasoning_levels || [])) {
            if (lvl && lvl.effort) effortSet.add(lvl.effort);
          }
        }
      }
    }
  } catch {}
  const effortOrder = ["low", "medium", "high", "xhigh", "max", "ultra"];
  const efforts = effortSet.size > 0
    ? effortOrder.filter((e) => effortSet.has(e))
    : ["low", "medium", "high", "xhigh"];

  let projects = [];
  let unassigned = [];
  if (fs.existsSync(STATE_DB)) {
    const pyCode = [
      "import datetime, json, os, sqlite3, sys",
      "sdb, codex_dir = sys.argv[1], sys.argv[2]",
      "tpa, legacy_to_app, projectless = {}, {}, set()",
      "gdb = os.path.join(codex_dir, '.codex-global-state.sqlite')",
      "gjson = os.path.join(codex_dir, '.codex-global-state.json')",
      "if os.path.exists(gdb):",
      "  try:",
      "    try:",
      "      gconn = sqlite3.connect(f'file:{gdb}?mode=ro', uri=True)",
      "      gconn.execute('SELECT 1 FROM sqlite_master LIMIT 1').fetchone()",
      "    except sqlite3.OperationalError:",
      "      gconn = sqlite3.connect(f'file:{gdb}?mode=ro&immutable=1', uri=True)",
      "    gtables = {r[0] for r in gconn.execute(\"SELECT name FROM sqlite_master WHERE type='table'\").fetchall()}",
      "    if 'settings' in gtables:",
      "      for k, v in gconn.execute(\"SELECT key, value FROM settings WHERE key IN ('thread-project-assignments','app-server-project-id-by-legacy-project-id-by-host','projectless-thread-ids')\").fetchall():",
      "        try: val = json.loads(v)",
      "        except Exception: continue",
      "        if k == 'thread-project-assignments' and isinstance(val, dict): tpa = val",
      "        elif k == 'app-server-project-id-by-legacy-project-id-by-host' and isinstance(val, dict):",
      "          for hm in val.values():",
      "            if isinstance(hm, dict): legacy_to_app.update(hm)",
      "        elif k == 'projectless-thread-ids' and isinstance(val, list): projectless = set(val)",
      "    gconn.close()",
      "  except Exception: pass",
      "elif os.path.exists(gjson):",
      "  try:",
      "    gd = json.load(open(gjson, 'r', encoding='utf-8'))",
      "    if isinstance(gd.get('thread-project-assignments'), dict): tpa = gd['thread-project-assignments']",
      "    if isinstance(gd.get('app-server-project-id-by-legacy-project-id-by-host'), dict):",
      "      for hm in gd['app-server-project-id-by-legacy-project-id-by-host'].values():",
      "        if isinstance(hm, dict): legacy_to_app.update(hm)",
      "    if isinstance(gd.get('projectless-thread-ids'), list): projectless = set(gd['projectless-thread-ids'])",
      "  except Exception: pass",
      "try:",
      "  conn = sqlite3.connect(f'file:{sdb}?mode=ro', uri=True)",
      "  conn.execute('SELECT 1 FROM sqlite_master LIMIT 1').fetchone()",
      "except sqlite3.OperationalError:",
      "  conn = sqlite3.connect(f'file:{sdb}?mode=ro&immutable=1', uri=True)",
      "cur = conn.cursor()",
      "tables = {r[0] for r in cur.execute(\"SELECT name FROM sqlite_master WHERE type='table'\").fetchall()}",
      "projects = []",
      "app_id_to_idx, legacy_id_to_idx, root_to_idx = {}, {}, {}",
      "def norm_ws(p):",
      "  s = (p or '')",
      "  if s.startswith('\\\\\\\\?\\\\') and len(s) >= 6 and s[5] == ':': s = s[4:]",
      "  s = s.rstrip('\\\\/')",
      "  return os.path.normcase(s) if os.name == 'nt' else s",
      "if {'projects','project_roots'}.issubset(tables):",
      "  p_cols = {r[1] for r in cur.execute('PRAGMA table_info(projects)').fetchall()}",
      "  pr_cols = {r[1] for r in cur.execute('PRAGMA table_info(project_roots)').fetchall()}",
      "  p_ord = 'ORDER BY p.position ASC' if 'position' in p_cols else 'ORDER BY p.name ASC'",
      "  pr_ord = 'ORDER BY pr.position ASC' if 'position' in pr_cols else ''",
      "  meta_expr = \"COALESCE(p.metadata, '{}')\" if 'metadata' in p_cols else \"'{}'\"",
      "  p_rows = cur.execute(f'SELECT p.id, p.name, {meta_expr} FROM projects p {p_ord}').fetchall()",
      "  pr_rows = cur.execute(f'SELECT pr.project_id, pr.path FROM project_roots pr {pr_ord}').fetchall()",
      "  roots_by_pid = {}",
      "  for pid, rp in pr_rows:",
      "    if rp: roots_by_pid.setdefault(pid, []).append(rp)",
      "  for pid, name, meta_s in p_rows:",
      "    rps = roots_by_pid.get(pid, [])",
      "    if not name or not rps: continue",
      "    idx = len(projects)",
      "    projects.append({'name': name, 'path': rps[0], 'sessions': [], '_pos': idx, '_latest': 0})",
      "    app_id_to_idx[pid] = idx",
      "    try:",
      "      lid = json.loads(meta_s or '{}').get('codex.localProjectId')",
      "      if lid: legacy_id_to_idx[lid] = idx",
      "    except Exception: pass",
      "    rp0 = rps[0]",
      "    root_to_idx[rp0.rstrip('\\\\/')] = idx",
      "    root_to_idx[norm_ws(rp0)] = idx",
      "    try:",
      "      rp0_real = os.path.realpath(rp0)",
      "      root_to_idx[rp0_real.rstrip('\\\\/')] = idx",
      "      root_to_idx[norm_ws(rp0_real)] = idx",
      "    except Exception: pass",
      "for lid, aid in legacy_to_app.items():",
      "  if aid in app_id_to_idx: legacy_id_to_idx[lid] = app_id_to_idx[aid]",
      "has_desktop_projects = len(projects) > 0",
      "home_raw = os.path.expanduser('~').rstrip('\\\\/')",
      "try: home_real = os.path.realpath(home_raw).rstrip('\\\\/') if home_raw else ''",
      "except Exception: home_real = home_raw",
      "unassigned = []",
      "if 'threads' in tables:",
      "  cols = {r[1] for r in cur.execute('PRAGMA table_info(threads)').fetchall()}",
      "  title_parts = [f\"NULLIF({c}, '')\" for c in ('name', 'title', 'preview') if c in cols]",
      "  title_expr = f\"COALESCE({', '.join(title_parts)}, '')\" if title_parts else \"''\"",
      "  ts_expr = 'COALESCE(NULLIF(recency_at, 0), updated_at)' if 'recency_at' in cols else 'updated_at'",
      "  pid_expr = \"COALESCE(project_id, '')\" if 'project_id' in cols else \"''\"",
      "  flts = []",
      "  if 'model' in cols: flts.append(\"COALESCE(model, '') != 'codex-auto-review'\")",
      "  if 'thread_source' in cols: flts.append(\"COALESCE(thread_source, '') NOT IN ('guardian_review', 'subagent')\")",
      "  if 'source' in cols:",
      "    flts.append(\"COALESCE(source, '') NOT LIKE '%subagent%'\")",
      "    if 'name' in cols: flts.append(\"(COALESCE(source, '') != 'exec' OR COALESCE(name, '') != '')\")",
      "    else: flts.append(\"COALESCE(source, '') != 'exec'\")",
      "  flt_sql = ('AND ' + ' AND '.join(flts)) if flts else ''",
      "  rows = cur.execute(f\"SELECT id, {ts_expr}, COALESCE(cwd, ''), {title_expr}, {pid_expr} FROM threads WHERE archived = 0 {flt_sql} ORDER BY {ts_expr} DESC\").fetchall()",
      "  for sid, ts, cwd_v, title, t_pid in rows:",
      "    pidx = -1",
      "    a = tpa.get(sid)",
      "    if isinstance(a, dict) and a.get('projectId'):",
      "      if a.get('projectKind') == 'remote': continue",
      "      pidx = legacy_id_to_idx.get(a['projectId'], app_id_to_idx.get(a['projectId'], -1))",
      "    if pidx < 0 and t_pid:",
      "      pidx = app_id_to_idx.get(t_pid, legacy_id_to_idx.get(t_pid, -1))",
      "    if pidx < 0 and sid not in projectless:",
      "      n1 = (cwd_v or '').rstrip('\\\\/')",
      "      n1_key = norm_ws(cwd_v)",
      "      try: n2_raw = os.path.realpath(cwd_v) if cwd_v else ''",
      "      except Exception: n2_raw = cwd_v or ''",
      "      n2 = n2_raw.rstrip('\\\\/')",
      "      n2_key = norm_ws(n2_raw)",
      "      pidx = root_to_idx.get(n1, root_to_idx.get(n1_key, root_to_idx.get(n2, root_to_idx.get(n2_key, -1))))",
      "      if pidx < 0 and (not has_desktop_projects) and n1_key and n1_key not in ('/', norm_ws(home_raw), norm_ws(home_real)) and n2_key not in ('/', norm_ws(home_raw), norm_ws(home_real)):",
      "        display_path = n1[4:] if (n1.startswith('\\\\\\\\?\\\\') and len(n1) >= 6 and n1[5] == ':') else n1",
      "        pname = os.path.basename(display_path) or display_path",
      "        if pname and not pname.endswith(':'):",
      "          pidx = len(projects)",
      "          projects.append({'name': pname, 'path': display_path, 'sessions': [], '_pos': pidx, '_latest': 0})",
      "          root_to_idx[n1] = pidx",
      "          root_to_idx[n1_key] = pidx",
      "          if n2: root_to_idx[n2] = pidx",
      "          if n2_key: root_to_idx[n2_key] = pidx",
      "    dt = datetime.datetime.fromtimestamp(ts).strftime('%m-%d %H:%M') if isinstance(ts, (int, float)) and ts > 0 else ''",
      "    item = {'id': sid, 'time': dt, 'cwd': cwd_v or '', 'title': ' '.join(str(title or '').split())[:64] or sid[:12]}",
      "    if pidx >= 0:",
      "      projects[pidx]['sessions'].append(item)",
      "      if isinstance(ts, (int, float)) and ts > projects[pidx]['_latest']:",
      "        projects[pidx]['_latest'] = ts",
      "    elif len(unassigned) < 500:",
      "      unassigned.append(item)",
      "projects.sort(key=lambda p: (-(p['_latest'] or 0), p['_pos']))",
      "for p in projects:",
      "  p.pop('_pos', None)",
      "  p.pop('_latest', None)",
      "conn.close()",
      "print(json.dumps({'projects': projects, 'unassigned': unassigned}))",
    ].join("\n");
    for (const pyBin of (process.platform === "win32" ? ["python", "python3"] : ["python3", "/usr/bin/python3"])) {
      try {
        const res = execFileSync(pyBin, ["-c", pyCode, STATE_DB, CODEX_DIR], { encoding: "utf8", timeout: 4000, cwd: os.homedir() });
        const parsed = JSON.parse(res.trim() || "{}");
        projects = Array.isArray(parsed.projects) ? parsed.projects : [];
        unassigned = Array.isArray(parsed.unassigned) ? parsed.unassigned : [];
        break;
      } catch {}
    }
  }
  cachedOptionsData = { defaults, models: models.slice(0, 8), efforts, projects, unassigned };
  cachedOptionsAt = now;
  return cachedOptionsData;
}

function readPickerSessions(workspacePath, modeFlag) {
  if (!fs.existsSync(STATE_DB)) return { sessions: [] };
  const mode = (modeFlag === "unassigned") ? "unassigned" : ((modeFlag === "1" || modeFlag === "true" || !workspacePath) ? "all" : "ws");
  const pyCode = [
    "import datetime, json, os, sqlite3, sys",
    "db, ws, mode = sys.argv[1], sys.argv[2], sys.argv[3]",
    "try:",
    "  conn = sqlite3.connect(f'file:{db}?mode=ro', uri=True)",
    "  conn.execute('SELECT 1 FROM sqlite_master LIMIT 1').fetchone()",
    "except sqlite3.OperationalError:",
    "  conn = sqlite3.connect(f'file:{db}?mode=ro&immutable=1', uri=True)",
    "cur = conn.cursor()",
    "tables = {r[0] for r in cur.execute(\"SELECT name FROM sqlite_master WHERE type='table'\").fetchall()}",
    "if 'threads' not in tables: conn.close(); print('[]'); sys.exit(0)",
    "cols = {r[1] for r in cur.execute('PRAGMA table_info(threads)').fetchall()}",
    "title_parts = [f\"NULLIF({c}, '')\" for c in ('name', 'title', 'preview') if c in cols]",
    "title_expr = f\"COALESCE({', '.join(title_parts)}, '')\" if title_parts else \"''\"",
    "ts_expr = 'COALESCE(NULLIF(recency_at, 0), updated_at)' if 'recency_at' in cols else 'updated_at'",
    "m_flt = \"AND COALESCE(model, '') != 'codex-auto-review'\" if 'model' in cols else ''",
    "if mode == 'unassigned':",
    "  proj_paths = set()",
    "  if 'project_roots' in tables:",
    "    for r in cur.execute('SELECT path FROM project_roots').fetchall():",
    "      if r and r[0]: proj_paths.add(r[0].rstrip('\\\\/')); proj_paths.add(os.path.realpath(r[0]).rstrip('\\\\/'))",
    "  all_r = cur.execute(f\"SELECT id, {ts_expr}, COALESCE(cwd, ''), {title_expr} FROM threads WHERE archived = 0 {m_flt} ORDER BY {ts_expr} DESC\").fetchall()",
    "  rows = [x for x in all_r if (x[2] or '').rstrip('\\\\/') not in proj_paths and (os.path.realpath(x[2]).rstrip('\\\\/') if x[2] else '') not in proj_paths][:500]",
    "elif mode == 'all':",
    "  rows = cur.execute(f\"SELECT id, {ts_expr}, COALESCE(cwd, ''), {title_expr} FROM threads WHERE archived = 0 {m_flt} ORDER BY {ts_expr} DESC LIMIT 500\").fetchall()",
    "else:",
    "  norm = os.path.realpath(ws).rstrip('\\\\/')",
    "  paths = (ws.rstrip('\\\\/'), norm, sys.argv[4].rstrip('\\\\/'))",
    "  rows = cur.execute(f\"SELECT id, {ts_expr}, COALESCE(cwd, ''), {title_expr} FROM threads WHERE archived = 0 {m_flt} AND rtrim(rtrim(cwd, '/'), '\\\\') IN (?, ?, ?) ORDER BY {ts_expr} DESC LIMIT 500\", paths).fetchall()",
    "conn.close()",
    "out = []",
    "for sid, ts, cwd_v, title in rows:",
    "  dt = datetime.datetime.fromtimestamp(ts).strftime('%m-%d %H:%M') if isinstance(ts, (int, float)) and ts > 0 else ''",
    "  out.append({'id': sid, 'time': dt, 'cwd': cwd_v or '', 'title': ' '.join(str(title or '').split())[:64] or sid[:12]})",
    "print(json.dumps(out))",
  ].join("\n");
  for (const pyBin of (process.platform === "win32" ? ["python", "python3"] : ["python3", "/usr/bin/python3"])) {
    try {
      const res = execFileSync(pyBin, ["-c", pyCode, STATE_DB, workspacePath || "", mode, path.toNamespacedPath(workspacePath || "")], { encoding: "utf8", timeout: 3000, cwd: os.homedir() });
      return { sessions: JSON.parse(res.trim() || "[]") };
    } catch {}
  }
  return { sessions: [] };
}

function renameSessionInDb(sessionId, newTitle) {
  if (!sessionId || !newTitle || !fs.existsSync(STATE_DB)) return { ok: false, updated: 0 };
  const pyCode = [
    "import json, sqlite3, sys",
    "db, sid, title = sys.argv[1], sys.argv[2], sys.argv[3]",
    "conn = sqlite3.connect(db, timeout=3.0)",
    "conn.execute('PRAGMA busy_timeout = 3000')",
    "cols = {r[1] for r in conn.execute('PRAGMA table_info(threads)').fetchall()}",
    "updated = 0",
    "if 'name' in cols:",
    "  cur = conn.execute('UPDATE threads SET name = ? WHERE id = ?', (title, sid))",
    "  updated = cur.rowcount or 0",
    "  conn.commit()",
    "elif 'title' in cols:",
    "  cur = conn.execute('UPDATE threads SET title = ? WHERE id = ?', (title, sid))",
    "  updated = cur.rowcount or 0",
    "  conn.commit()",
    "conn.close()",
    "print(json.dumps({'ok': True, 'updated': updated}))",
  ].join("\n");
  for (const pyBin of (process.platform === "win32" ? ["python", "python3"] : ["python3", "/usr/bin/python3"])) {
    try {
      const res = execFileSync(pyBin, ["-c", pyCode, STATE_DB, sessionId, newTitle], { encoding: "utf8", timeout: 4000, cwd: os.homedir() });
      const parsed = JSON.parse(res.trim() || "{}");
      if (parsed.ok) {
        cachedOptionsAt = 0;
        return { ok: true, updated: parsed.updated || 0 };
      }
    } catch {}
  }
  return { ok: false, updated: 0 };
}

function syncPendingCustomTitle(store, selectedKey, state) {
  try {
    if (!selectedKey || !state || !state.session_id || !state.custom_title) return;
    // 已同步的自定义标题只属于原线程，切换线程后不能再次写入。
    if (state.custom_title_synced_sid) return;
    const dbRes = renameSessionInDb(state.session_id, state.custom_title);
    if (dbRes.ok && dbRes.updated > 0) {
      mutateStatusStore((fresh) => {
        const runs = fresh.runs || {};
        if (runs[selectedKey] && typeof runs[selectedKey] === "object") {
          runs[selectedKey].custom_title_synced_sid = state.session_id;
          runs[selectedKey].session_title = state.custom_title;
          state.custom_title_synced_sid = state.session_id;
          state.session_title = state.custom_title;
          return { save: true, activeKey: fresh.active_key || selectedKey };
        }
        return { save: false };
      });
    }
  } catch {}
}

function formatQuotaWindow(mins, slot) {
  const m = Number(mins);
  if (Number.isFinite(m) && m > 0) {
    if (m >= 1440 && m % 1440 === 0) return `${Math.round(m / 1440)}d`;
    if (m >= 60 && m % 60 === 0) return `${Math.round(m / 60)}h`;
    return `${Math.round(m)}m`;
  }
  return slot === "secondary" ? "7d" : "5h";
}

function normalizeRateLimits(raw, source, sampledAtEpoch = null) {
  if (!raw || typeof raw !== "object") return null;
  const bucket = (raw.rateLimits && typeof raw.rateLimits === "object")
    ? raw.rateLimits
    : ((raw.rate_limits && typeof raw.rate_limits === "object") ? raw.rate_limits : raw);
  const windows = [];
  for (const slot of ["primary", "secondary"]) {
    const w = bucket[slot];
    if (!w || typeof w !== "object") continue;
    const used = Number(w.used_percent ?? w.usedPercent);
    if (!Number.isFinite(used)) continue;
    const rem = Math.max(0, Math.min(100, Math.round(100 - used)));
    const mins = w.window_minutes ?? w.windowDurationMins ?? w.window_duration_mins;
    const resetsAt = Number(w.resets_at ?? w.resetsAt ?? 0) || 0;
    windows.push({
      label: formatQuotaWindow(mins, slot),
      remaining_percent: rem,
      used_percent: Math.round(used),
      resets_at: resetsAt,
    });
  }
  if (windows.length === 0) return null;
  const sampledAt = (typeof sampledAtEpoch === "number" && Number.isFinite(sampledAtEpoch) && sampledAtEpoch > 0)
    ? Math.floor(sampledAtEpoch)
    : (source === "live" ? Math.floor(Date.now() / 1000) : null);
  return {
    windows,
    plan_type: bucket.plan_type || bucket.planType || "",
    source: source || "rollout",
    sampled_at: sampledAt,
    updated_at: sampledAt,
  };
}

function readQuotaFromLatestRollout() {
  try {
    if (!fs.existsSync(SESSIONS_DIR)) return null;
    const candidates = [];
    const years = fs.readdirSync(SESSIONS_DIR).sort().reverse().slice(0, 2);
    for (const y of years) {
      const yDir = path.join(SESSIONS_DIR, y);
      if (!fs.statSync(yDir).isDirectory()) continue;
      const months = fs.readdirSync(yDir).sort().reverse().slice(0, 2);
      for (const m of months) {
        const mDir = path.join(yDir, m);
        if (!fs.statSync(mDir).isDirectory()) continue;
        const days = fs.readdirSync(mDir).sort().reverse().slice(0, 3);
        for (const d of days) {
          const dDir = path.join(mDir, d);
          if (!fs.statSync(dDir).isDirectory()) continue;
          for (const fn of fs.readdirSync(dDir)) {
            if (!fn.endsWith(".jsonl")) continue;
            const fp = path.join(dDir, fn);
            try {
              const st = fs.statSync(fp);
              candidates.push({ fp, mtime: st.mtimeMs, size: st.size });
            } catch {}
          }
        }
      }
    }
    candidates.sort((a, b) => b.mtime - a.mtime);
    for (const c of candidates.slice(0, 4)) {
      try {
        const readBytes = Math.min(c.size, 98304);
        const fd = fs.openSync(c.fp, "r");
        const buf = Buffer.alloc(readBytes);
        fs.readSync(fd, buf, 0, readBytes, Math.max(0, c.size - readBytes));
        fs.closeSync(fd);
        const lines = buf.toString("utf8").split(/\r?\n/);
        for (let i = lines.length - 1; i >= 0; i--) {
          const ln = lines[i].trim();
          if (!ln || !ln.includes("rate_limits")) continue;
          try {
            const obj = JSON.parse(ln);
            const rl = obj?.payload?.rate_limits;
            let sampleSec = null;
            if (typeof obj?.timestamp === "string" && obj.timestamp) {
              const parsedMs = Date.parse(obj.timestamp);
              if (Number.isFinite(parsedMs) && parsedMs > 0) sampleSec = Math.floor(parsedMs / 1000);
            } else if (typeof obj?.timestamp === "number" && obj.timestamp > 0) {
              sampleSec = obj.timestamp > 1e12 ? Math.floor(obj.timestamp / 1000) : Math.floor(obj.timestamp);
            }
            const norm = normalizeRateLimits(rl, "rollout", sampleSec);
            if (norm) return norm;
          } catch {}
        }
      } catch {}
    }
  } catch {}
  return null;
}

let desktopCodex;
let desktopCodexCheckedAt = 0;
function resolveCodexBinary() {
  if (process.env.CODEX_BIN) {
    return process.env.CODEX_BIN;
  }
  const pathEnv = process.env.PATH || "";
  const sep = process.platform === "win32" ? ";" : ":";
  const exeNames = process.platform === "win32" ? ["codex.exe", "codex.cmd", "codex.bat", "codex"] : ["codex"];
  for (const dir of pathEnv.split(sep)) {
    const cleanDir = process.platform === "win32" ? dir.trim().replace(/^"+|"+$/g, "") : dir;
    if (!cleanDir) continue;
    for (const name of exeNames) {
      const full = path.join(cleanDir, name);
      try {
        if (fs.existsSync(full) && fs.statSync(full).isFile()) return full;
      } catch {}
    }
  }
  const fallbacks = [
    "/opt/homebrew/bin/codex",
    "/usr/local/bin/codex",
    path.join(os.homedir(), ".npm-global", "bin", process.platform === "win32" ? "codex.cmd" : "codex"),
    path.join(os.homedir(), ".codex", "packages", "standalone", "current", "bin", process.platform === "win32" ? "codex.exe" : "codex"),
    process.env.LOCALAPPDATA ? path.join(process.env.LOCALAPPDATA, "Programs", "OpenAI", "Codex", "bin", "codex.exe") : "",
    process.env.APPDATA ? path.join(process.env.APPDATA, "npm", "codex.cmd") : "",
    "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
    "/Applications/Codex.app/Contents/Resources/codex",
  ].filter(Boolean);
  for (const c of fallbacks) {
    try {
      if (fs.existsSync(c) && fs.statSync(c).isFile()) return c;
    } catch {}
  }
  // Store 桌面版的 CLI 可能只在应用内部的 PATH 中可见。
  if (process.platform === "win32") {
    if (desktopCodex && fs.existsSync(desktopCodex)) return desktopCodex;
    if (Date.now() - desktopCodexCheckedAt >= 60_000) {
      desktopCodexCheckedAt = Date.now();
      try {
        const root = execFileSync("powershell.exe", [
          "-NoProfile", "-NonInteractive", "-Command",
          "(Get-AppxPackage -Name OpenAI.Codex).InstallLocation",
        ], { encoding: "utf8", windowsHide: true, timeout: 6000 }).trim();
        const exe = path.join(root, "app", "resources", "codex.exe");
        if (root && fs.existsSync(exe)) {
          desktopCodex = exe;
          return exe;
        }
      } catch {}
    }
  }
  return "codex";
}

function queryCodexQuotaLive(timeoutMs = 6000) {
  return new Promise((resolve) => {
    const spec = buildCodexSpawnSpec(resolveCodexBinary(), ["app-server", "--listen", "stdio://"]);
    if (spec.missing) return resolve(null);
    let settled = false;
    let proc;
    const finish = (val) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { proc?.stdin?.end(); } catch {}
      if (spec.viaShell && process.platform === "win32" && proc?.pid) {
        try {
          execFile("taskkill", ["/T", "/F", "/PID", String(proc.pid)], { windowsHide: true }, () => {});
        } catch {
          try { proc.kill("SIGTERM"); } catch {}
        }
      } else {
        try { proc?.kill("SIGTERM"); } catch {}
      }
      resolve(val);
    };
    try {
      proc = spawn(spec.file, spec.args, {
        cwd: os.homedir(),
        windowsHide: true,
        stdio: ["pipe", "pipe", "ignore"],
        ...spec.options,
      });
    } catch {
      return resolve(null);
    }
    proc.stdin?.on("error", () => {});
    const timer = setTimeout(() => finish(null), timeoutMs);
    let buf = "";
    const send = (obj) => {
      try { proc.stdin.write(JSON.stringify(obj) + "\n"); } catch {}
    };
    proc.stdout.on("data", (chunk) => {
      buf += chunk.toString("utf8");
      let nl;
      while ((nl = buf.indexOf("\n")) !== -1) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        if (!line || !line.startsWith("{")) continue;
        let msg;
        try { msg = JSON.parse(line); } catch { continue; }
        if (msg.id === 1 && !msg.error) {
          send({ method: "initialized" });
          send({ id: 2, method: "account/rateLimits/read" });
        } else if (msg.id === 2) {
          const norm = msg.result ? normalizeRateLimits(msg.result, "live") : null;
          finish(norm);
        }
      }
    });
    proc.on("error", () => finish(null));
    proc.on("exit", () => finish(null));
    send({ id: 1, method: "initialize", params: { clientInfo: { name: "antigravity-codex", version: "1.4.0" } } });
  });
}

let quotaLiveInFlight = false;
let quotaLiveCheckedAt = 0;
const QUOTA_LIVE_TTL_MS = Number(process.env.CODEX_QUOTA_LIVE_TTL_MS) > 0
  ? Number(process.env.CODEX_QUOTA_LIVE_TTL_MS)
  : 300_000;

function isQuotaNewerOrEqual(candidate, current) {
  if (!candidate) return false;
  if (!current) return true;
  const candTs = Number(candidate.sampled_at || 0);
  const currTs = Number(current.sampled_at || 0);
  if (candidate.source !== "live" && current.source === "live") {
    return candTs > 0 && currTs > 0 && candTs > currTs;
  }
  if (candidate.source === "live" && current.source !== "live") {
    return !currTs || !candTs || candTs >= currTs;
  }
  return candTs >= currTs;
}

function hasExpiredQuotaWindow(quota, nowSec) {
  if (!quota || !Array.isArray(quota.windows)) return false;
  return quota.windows.some((w) => Number(w && w.resets_at) > 0 && Number(w.resets_at) <= nowSec);
}

function refreshCodexQuotaInBackground() {
  if (quotaLiveInFlight) return;
  quotaLiveInFlight = true;
  quotaLiveCheckedAt = Date.now();
  (async () => {
    try {
      const live = await queryCodexQuotaLive();
      if (live && isQuotaNewerOrEqual(live, cachedQuota.data)) {
        cachedQuota = { checkedAt: Date.now(), data: live };
      }
    } catch {} finally {
      quotaLiveInFlight = false;
    }
  })();
}

async function getCodexQuota(forceRefresh = false) {
  const now = Date.now();
  const nowSec = Math.floor(now / 1000);
  if (forceRefresh) {
    quotaLiveCheckedAt = now;
    const live = await queryCodexQuotaLive();
    if (live) {
      cachedQuota = { checkedAt: now, data: live };
      return { quota: live, liveFailed: false };
    }
    const fromRollout = readQuotaFromLatestRollout();
    const fallback = isQuotaNewerOrEqual(fromRollout, cachedQuota.data)
      ? fromRollout
      : (cachedQuota.data || fromRollout || null);
    if (fallback) {
      cachedQuota = { checkedAt: now, data: fallback };
    }
    return { quota: fallback, liveFailed: true };
  }
  if (!cachedQuota.data || now - cachedQuota.checkedAt >= 60_000) {
    const fromRollout = readQuotaFromLatestRollout();
    if (fromRollout && isQuotaNewerOrEqual(fromRollout, cachedQuota.data)) {
      cachedQuota = { checkedAt: now, data: fromRollout };
    } else if (cachedQuota.data) {
      cachedQuota = { checkedAt: now, data: cachedQuota.data };
    }
  }
  const shouldRefreshLive = !quotaLiveInFlight && (
    !quotaLiveCheckedAt ||
    (now - quotaLiveCheckedAt >= QUOTA_LIVE_TTL_MS) ||
    (cachedQuota.data && cachedQuota.data.source !== "live" && hasExpiredQuotaWindow(cachedQuota.data, nowSec) && now - quotaLiveCheckedAt >= 30_000)
  );
  if (shouldRefreshLive) {
    refreshCodexQuotaInBackground();
  }
  return { quota: cachedQuota.data, liveFailed: false };
}

function reapDeadRuns(store) {
  const isDead = ([key, run]) => {
    if (!key.startsWith("run-") || !["running", "stopping"].includes(run?.status)) return false;
    const pid = Number(run.runner_pid);
    return Number.isInteger(pid) && pid > 1 && pid !== process.pid && !isProcessAlive(pid);
  };
  if (!Object.entries(store.runs).some(isDead)) return store;

  // 轮询期间状态可能已变化，只收割锁内复查后仍确认退出的进程。
  const result = mutateStatusStore((fresh) => {
    const dead = Object.entries(fresh.runs).filter(isDead);
    if (!dead.length) return { result: fresh };
    const now = Math.floor(Date.now() / 1000);
    for (const [, run] of dead) {
      Object.assign(run, { status: "cancelled", runner_pid: null, finished_at: now, updated_at: now });
    }
    if (dead.some(([key]) => key === fresh.active_key)) {
      fresh.active_key = Object.keys(fresh.runs).find(key => fresh.runs[key]?.status === "running") || "";
    }
    return { save: true, result: fresh };
  });
  return result.runs ? result : store;
}

async function buildPayload(req) {
  const { workspace, key, conv, full } = extractQueryParams(req);
  const auth = await checkCodexAuth();
  const quotaRes = await getCodexQuota(false);
  const quota = quotaRes.quota;
  const defaults = readTomlDefaults();
  const store = reapDeadRuns(readStatusStore());
  const selected = selectStateFromStore(store, workspace, key, conv);
  syncPendingCustomTitle(store, selected.selectedKey, selected.state);
  if (selected.state && selected.state.workspace) {
    const stWsNorm = normalizeWsKey(selected.state.workspace);
    const curName = String(selected.state.project_name || "").trim();
    const baseName = path.basename(stWsNorm || selected.state.workspace);
    if (!curName || curName === baseName) {
      const opts = readPickerOptions();
      const matchedProj = (opts.projects || []).find((p) => p && p.path && normalizeWsKey(p.path) === stWsNorm);
      if (matchedProj && matchedProj.name) {
        selected.state = { ...selected.state, project_name: matchedProj.name };
      }
    }
  }
  const transcript = buildTranscript(selected.state, full === "1" || full === "true");
  return {
    now: Math.floor(Date.now() / 1000),
    defaults,
    state: selected.state,
    selectedKey: selected.selectedKey,
    matchScope: selected.matchScope,
    workspaces: selected.workspaces,
    auth,
    quota,
    transcript,
  };
}

function resolveEntryPid(key, entry) {
  if (entry && typeof entry === "object") {
    const rp = Number(entry.runner_pid || 0);
    if (Number.isInteger(rp) && rp > 1) return rp;
  }
  const k = String(key || "");
  if (k.startsWith("run-")) {
    const idx = k.lastIndexOf("-");
    if (idx > 3) {
      const tail = k.slice(idx + 1);
      if (/^\d+$/.test(tail)) {
        const rp = Number(tail);
        if (Number.isInteger(rp) && rp > 1) return rp;
      }
    }
  }
  return 0;
}

function isEntryActivelyRunning(key, entry, now) {
  if (!entry || typeof entry !== "object") return false;
  if (entry.status !== "running" && entry.status !== "stopping") return false;
  const pid = resolveEntryPid(key, entry);
  if (pid > 1 && pid !== process.pid && !isProcessAlive(pid)) {
    entry.status = "cancelled";
    entry.runner_pid = null;
    entry.finished_at = now;
    entry.updated_at = now;
    return false;
  }
  return true;
}

function hasRunningChildTask(runs, targetKey, targetEntry, now = Math.floor(Date.now() / 1000)) {
  const targetWs = targetEntry ? normalizeWsKey(targetEntry.ws_key || targetEntry.workspace) : "";
  const targetSid = targetEntry ? String(targetEntry.session_id || "").trim() : "";
  for (const [k, v] of Object.entries(runs || {})) {
    if (k === targetKey || !v || typeof v !== "object" || (v.status !== "running" && v.status !== "stopping")) continue;
    const vConv = String(v.conv_id || "").trim();
    let matched = false;
    if (vConv && vConv === targetKey) {
      matched = true;
    } else if (!vConv && targetSid && String(v.session_id || "").trim() === targetSid) {
      const vWs = normalizeWsKey(v.ws_key || v.workspace);
      if (!targetWs || !vWs || vWs === targetWs) matched = true;
    }
    if (matched && isEntryActivelyRunning(k, v, now)) return true;
  }
  return false;
}

function markWorkspaceExited(targetKey, requestedWs) {
  try {
    const normKey = String(targetKey || "").trim();
    const normWs = normalizeWsKey(requestedWs);
    return mutateStatusStore((store) => {
      const runs = store.runs;
      const now = Math.floor(Date.now() / 1000);
      let mutated = false;

      if (normKey) {
        if (runs[normKey] && typeof runs[normKey] === "object") {
          if (isEntryActivelyRunning(normKey, runs[normKey], now) || hasRunningChildTask(runs, normKey, runs[normKey], now)) {
            return { save: false, result: { ok: false, running: true, error: "Task is still running" } };
          }
          runs[normKey].status = "exited";
          runs[normKey].updated_at = now;
          runs[normKey].finished_at = now;
          mutated = true;
        } else {
          const orphanChildren = Object.entries(runs).filter(([, v]) => v && typeof v === "object" && v.conv_id === normKey);
          if (orphanChildren.length > 0) {
            if (orphanChildren.some(([ck, cv]) => isEntryActivelyRunning(ck, cv, now))) {
              return { save: false, result: { ok: false, running: true, error: "Task is still running" } };
            }
            runs[normKey] = {
              run_id: normKey,
              status: "exited",
              workspace: orphanChildren[0][1].workspace || "",
              ws_key: orphanChildren[0][1].ws_key || "",
              updated_at: now,
              finished_at: now,
            };
            mutated = true;
          } else {
            return { save: false, result: { ok: false, notFound: true, error: "Task key no longer exists" } };
          }
        }
      } else if (normWs) {
        let foundRunning = false;
        for (const k of Object.keys(runs)) {
          const entry = runs[k];
          if (!entry || typeof entry !== "object") continue;
          const eWs = entry.ws_key ? normalizeWsKey(entry.ws_key) : normalizeWsKey(entry.workspace);
          if (eWs === normWs) {
            if (isEntryActivelyRunning(k, entry, now) || hasRunningChildTask(runs, k, entry, now)) {
              foundRunning = true;
            } else {
              entry.status = "exited";
              entry.updated_at = now;
              entry.finished_at = now;
              mutated = true;
            }
          }
        }
        if (!mutated) {
          if (foundRunning) {
            return { save: false, result: { ok: false, running: true, error: "Task is still running" } };
          }
          return { save: false, result: { ok: false, notFound: true, error: "No matching non-running task for workspace" } };
        }
      } else {
        return { save: false, result: { ok: false, notFound: true, error: "Missing target key or workspace" } };
      }

      const runningKeys = Object.keys(runs).filter((k) => runs[k] && (runs[k].status === "running" || runs[k].status === "stopping"));
      const activeKey = runningKeys.length > 0 ? runningKeys[0] : (normKey || store.active_key || "");
      return { save: true, activeKey, result: { ok: true } };
    });
  } catch (err) {
    return { ok: false, error: String(err?.message || err) };
  }
}

function stripUserWrapper(rawText) {
  let txt = String(rawText || "").trim();
  if (/^#\s*(?:Files mentioned by the user|Context from my IDE setup)\s*:/m.test(txt)) {
    const m = txt.match(/\n##\s*My request\s*:\s*\r?\n([\s\S]*)$/);
    if (m) txt = m[1].trim();
  }
  return txt.replace(/\s+/g, " ").trim();
}

function readGitLiveSnapshot(workspacePath) {
  if (!workspacePath || !fs.existsSync(workspacePath)) return "";
  try {
    const branch = execFileSync("git", ["-C", workspacePath, "rev-parse", "--abbrev-ref", "HEAD"], { encoding: "utf8", timeout: 800, stdio: ["ignore", "pipe", "ignore"] }).trim();
    const st = execFileSync("git", ["-C", workspacePath, "status", "--short"], { encoding: "utf8", timeout: 800, stdio: ["ignore", "pipe", "ignore"] }).trim();
    const lines = st ? st.split(/\r?\n/).slice(0, 10) : [];
    const stSummary = lines.length > 0 ? (`未提交改动(${lines.length}${st.split(/\r?\n/).length > 10 ? "+" : ""}): ` + lines.join("; ")) : "工作区干净";
    return `Git 分支: ${branch || "HEAD"} | ${stSummary}`;
  } catch {
    return "";
  }
}

function extractCompactHistoryContext(sessionId, opts = {}) {
  if (!sessionId) return { turns: 0, context: "" };
  const rolloutPath = findRolloutPath(sessionId);
  if (!rolloutPath) return { turns: 0, context: "" };
  const isAgyOnly = Boolean(opts.isAgyOnly);
  const parsed = parseRolloutFile(rolloutPath, isAgyOnly);
  if (!parsed || !Array.isArray(parsed.items)) return { turns: 0, context: "" };
  const dialogues = parsed.items.filter((it) => it && (it.kind === "user" || it.kind === "assistant") && it.text);
  if (dialogues.length === 0) return { turns: 0, context: "" };

  // Tiered [P0/P1/P2] zero-memory-tax handoff when pure Antigravity takes over a long Codex conversation
  if (isAgyOnly && dialogues.length > 8) {
    const sections = [];
    const users = dialogues.filter((it) => it.kind === "user");
    const assistants = dialogues.filter((it) => it.kind === "assistant");
    const touchedFiles = [];
    const fileSeen = new Set();
    for (const it of parsed.items) {
      if (it && it.kind === "file" && it.summary) {
        for (const p of String(it.summary).split(",")) {
          const clean = p.trim();
          if (clean && !fileSeen.has(clean)) {
            fileSeen.add(clean);
            touchedFiles.push(clean);
          }
        }
      }
    }

    const p0 = ["[P0 初始目标与工作区实时状态]"];
    if (users.length > 0) {
      const firstQ = stripUserWrapper(users[0].text);
      if (firstQ) p0.push("- 初始需求: " + (firstQ.length > 260 ? firstQ.slice(0, 260) + "…" : firstQ));
    }
    const gitSnap = readGitLiveSnapshot(opts.workspace || "");
    if (gitSnap) p0.push("- " + gitSnap);
    if (touchedFiles.length > 0) {
      p0.push("- 会话涉及文件: " + touchedFiles.slice(-10).join(", "));
    }
    sections.push(p0.join("\n"));

    const p1 = ["[P1 全部用户提问轨迹（共 " + users.length + " 条）]"];
    let uBudget = 1600;
    for (let idx = 0; idx < users.length; idx++) {
      const uTxt = stripUserWrapper(users[idx].text);
      if (!uTxt) continue;
      const line = `${idx + 1}. ` + (uTxt.length > 140 ? uTxt.slice(0, 140) + "…" : uTxt);
      if (line.length > uBudget && idx < users.length - 3) continue;
      p1.push(line);
      uBudget -= line.length;
      if (uBudget <= 0 && idx < users.length - 3) {
        p1.push("…（中间省略，仅保留末尾最新诉求）");
        break;
      }
    }
    p1.push("\n[P1 最近 5 轮 Codex 最终结论]");
    let aBudget = 2200;
    for (const a of assistants.slice(-5)) {
      const aTxt = stripUserWrapper(a.text);
      if (!aTxt) continue;
      const row = "[Codex] " + (aTxt.length > 420 ? aTxt.slice(0, 420) + "…" : aTxt);
      if (row.length > aBudget && p1.length > 2) break;
      p1.push(row);
      aBudget -= row.length;
    }
    sections.push(p1.join("\n"));

    sections.push(`[P2 原始记录按需回查]\n- 完整对话数: ${dialogues.length} 条 | 本地文件: ${rolloutPath}`);
    return { turns: dialogues.length, context: sections.join("\n\n") };
  }

  const recent = dialogues.slice(-8);
  const lines = [];
  let budget = 2600;
  for (const it of recent) {
    let txt = stripUserWrapper(it.text);
    if (!txt) continue;
    if (txt.length > 420) txt = txt.slice(0, 420) + "…";
    const row = (it.kind === "user" ? "[用户] " : "[Codex] ") + txt;
    if (row.length > budget && lines.length > 0) break;
    lines.push(row);
    budget -= row.length;
  }
  return { turns: dialogues.length, context: lines.join("\n") };
}

/**
 * Extract compact cross-session project memory (up to 3 recent sibling threads in the same project,
 * optional memories_1.sqlite summaries, and optional .agents/state.md snippet) with a strict
 * <= 1200-char budget so switching projects or handing off to Antigravity carries project context
 * with negligible latency (~30-120ms) and token overhead (~500-800 tokens, first turn only).
 */
function extractProjectCrossSessionMemory(workspace, excludeSessionId) {
  const normWs = normalizeWsKey(workspace);
  if (!normWs) return "";
  const homeRaw = normalizeWsKey(os.homedir());
  if (normWs === "/" || normWs === homeRaw) return "";

  const pyCode = [
    "import datetime, json, os, sqlite3, sys",
    "sdb, mem_db, target_ws, excl_sid = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]",
    "norm_target = target_ws.rstrip('\\\\/')",
    "try: real_target = os.path.realpath(norm_target).rstrip('\\\\/')",
    "except Exception: real_target = norm_target",
    "def norm_p(p):",
    "  s = (p or '').rstrip('\\\\/')",
    "  if not s: return '', ''",
    "  try: r = os.path.realpath(s).rstrip('\\\\/')",
    "  except Exception: r = s",
    "  return s, r",
    "def extract_tail_assistant(rp):",
    "  if not rp or not rp.endswith('.jsonl') or not os.path.isfile(rp): return ''",
    "  try:",
    "    sz = os.path.getsize(rp)",
    "    with open(rp, 'rb') as f:",
    "      if sz > 65536: f.seek(sz - 65536)",
    "      chunk = f.read().decode('utf-8', errors='replace')",
    "    last_txt = ''",
    "    for line in chunk.splitlines():",
    "      line = line.strip()",
    "      if not line.startswith('{'): continue",
    "      try: obj = json.loads(line)",
    "      except Exception: continue",
    "      t = obj.get('type')",
    "      pl = obj.get('payload') or {}",
    "      if t == 'event_msg' and pl.get('type') == 'task_complete' and pl.get('last_agent_message'):",
    "        last_txt = str(pl.get('last_agent_message') or '').strip()",
    "      elif t == 'response_item' and pl.get('type') == 'message' and pl.get('role') == 'assistant':",
    "        parts = []",
    "        for c in (pl.get('content') or []):",
    "          if isinstance(c, dict) and c.get('type') in ('output_text', 'text') and c.get('text'):",
    "            parts.append(str(c['text']).strip())",
    "        joined = ' '.join(p for p in parts if p).strip()",
    "        if joined: last_txt = joined",
    "    return ' '.join(last_txt.split())",
    "  except Exception: return ''",
    "mem_by_tid = {}",
    "if os.path.exists(mem_db):",
    "  try:",
    "    try:",
    "      mc = sqlite3.connect(f'file:{mem_db}?mode=ro', uri=True)",
    "      mc.execute('SELECT 1 FROM sqlite_master LIMIT 1').fetchone()",
    "    except sqlite3.OperationalError:",
    "      mc = sqlite3.connect(f'file:{mem_db}?mode=ro&immutable=1', uri=True)",
    "    mtabs = {r[0] for r in mc.execute(\"SELECT name FROM sqlite_master WHERE type='table'\").fetchall()}",
    "    if 'stage1_outputs' in mtabs:",
    "      mcols = {r[1] for r in mc.execute('PRAGMA table_info(stage1_outputs)').fetchall()}",
    "      if 'thread_id' in mcols:",
    "        sum_expr = \"COALESCE(NULLIF(rollout_summary, ''), NULLIF(raw_memory, ''), '')\" if {'rollout_summary','raw_memory'}.issubset(mcols) else (\"COALESCE(rollout_summary, '')\" if 'rollout_summary' in mcols else \"''\")",
    "        for tid, summ in mc.execute(f'SELECT thread_id, {sum_expr} FROM stage1_outputs').fetchall():",
    "          if tid and summ: mem_by_tid[str(tid)] = ' '.join(str(summ).split())",
    "    mc.close()",
    "  except Exception: pass",
    "items = []",
    "if os.path.exists(sdb):",
    "  try:",
    "    try:",
    "      conn = sqlite3.connect(f'file:{sdb}?mode=ro', uri=True)",
    "      conn.execute('SELECT 1 FROM sqlite_master LIMIT 1').fetchone()",
    "    except sqlite3.OperationalError:",
    "      conn = sqlite3.connect(f'file:{sdb}?mode=ro&immutable=1', uri=True)",
    "    cur = conn.cursor()",
    "    tables = {r[0] for r in cur.execute(\"SELECT name FROM sqlite_master WHERE type='table'\").fetchall()}",
    "    if 'threads' in tables:",
    "      cols = {r[1] for r in cur.execute('PRAGMA table_info(threads)').fetchall()}",
    "      title_parts = [f\"NULLIF({c}, '')\" for c in ('name', 'title', 'preview') if c in cols]",
    "      title_expr = f\"COALESCE({', '.join(title_parts)}, '')\" if title_parts else \"''\"",
    "      ts_expr = 'COALESCE(NULLIF(recency_at, 0), updated_at)' if 'recency_at' in cols else ('updated_at' if 'updated_at' in cols else '0')",
    "      rp_expr = \"COALESCE(rollout_path, '')\" if 'rollout_path' in cols else \"''\"",
    "      flts = []",
    "      if 'archived' in cols: flts.append('archived = 0')",
    "      if 'model' in cols: flts.append(\"COALESCE(model, '') != 'codex-auto-review'\")",
    "      if 'thread_source' in cols: flts.append(\"COALESCE(thread_source, '') NOT IN ('guardian_review', 'subagent')\")",
    "      if 'source' in cols: flts.append(\"COALESCE(source, '') NOT LIKE '%subagent%'\")",
    "      where_sql = ('WHERE ' + ' AND '.join(flts)) if flts else ''",
    "      rows = cur.execute(f\"SELECT id, {ts_expr}, COALESCE(cwd, ''), {title_expr}, {rp_expr} FROM threads {where_sql} ORDER BY {ts_expr} DESC LIMIT 80\").fetchall()",
    "      for sid, ts, cwd_v, title, rp in rows:",
    "        if not sid or (excl_sid and str(sid) == excl_sid): continue",
    "        c1, c2 = norm_p(cwd_v)",
    "        if c1 not in (norm_target, real_target) and c2 not in (norm_target, real_target): continue",
    "        dt = datetime.datetime.fromtimestamp(ts).strftime('%m-%d %H:%M') if isinstance(ts, (int, float)) and ts > 0 else ''",
    "        clean_title = ' '.join(str(title or '').split())[:60] or str(sid)[:12]",
    "        summ = mem_by_tid.get(str(sid), '') or extract_tail_assistant(rp)",
    "        if len(summ) > 200: summ = summ[:200] + '…'",
    "        items.append({'id': str(sid), 'time': dt, 'title': clean_title, 'summary': summ})",
    "        if len(items) >= 3: break",
    "    conn.close()",
    "  except Exception: pass",
    "print(json.dumps(items))",
  ].join("\n");

  const memDb = path.join(CODEX_DIR, "memories_1.sqlite");
  let siblingItems = [];
  for (const pyBin of (process.platform === "win32" ? ["python", "python3"] : ["python3", "/usr/bin/python3"])) {
    try {
      const res = execFileSync(pyBin, ["-c", pyCode, STATE_DB, memDb, normWs, String(excludeSessionId || "")], {
        encoding: "utf8",
        timeout: 2500,
        cwd: os.homedir(),
      });
      const parsed = JSON.parse(res.trim() || "[]");
      if (Array.isArray(parsed)) siblingItems = parsed;
      break;
    } catch {}
  }

  const lines = [];
  let budget = 1150;
  for (const it of siblingItems) {
    const timePart = it.time ? `[${it.time}] ` : "";
    const sidShort = it.id ? ` (${it.id.slice(0, 8)}…)` : "";
    const sumPart = it.summary ? ` — ${it.summary}` : "";
    const row = `- ${timePart}${it.title}${sidShort}${sumPart}`;
    if (row.length > budget && lines.length > 0) break;
    lines.push(row);
    budget -= row.length;
  }

  // Optional repo-local .agents/state.md snapshot if space remains
  try {
    const stateMd = path.join(normWs, ".agents", "state.md");
    if (budget > 160 && fs.existsSync(stateMd) && fs.statSync(stateMd).isFile()) {
      const raw = fs.readFileSync(stateMd, "utf8").trim();
      if (raw) {
        const compact = raw.replace(/\s+/g, " ").slice(0, Math.min(280, budget - 40));
        lines.push(`- [共享状态 .agents/state.md] ${compact}${raw.length > compact.length ? "…" : ""}`);
      }
    }
  } catch {}

  if (lines.length === 0) return "";
  return "[同项目近期其他对话记忆（背景参考，非当前指令）]\n" + lines.join("\n");
}

function bindConversation(params) {
  try {
    const conv = String(params.conv || "").trim();
    const wsRaw = String(params.workspace || "").trim();
    const normWs = normalizeWsKey(wsRaw);
    const targetKey = conv || normWs;
    if (!targetKey) {
      return { ok: false, error: "Missing conversation id or workspace" };
    }
    const defaults = readTomlDefaults();
    const model = String(params.model || "").trim() || defaults.model || "";
    const isAgOnly = model === "antigravity-only";
    const effort = isAgOnly ? "" : (String(params.effort || "").trim() || defaults.effort || "medium");
    const tier = isAgOnly ? "" : (String(params.tier || "").trim() || defaults.tier || "priority");
    const sessionId = String(params.session_id || "").trim();
    const sessionTitle = String(params.session_title || "").trim();
    const project = String(params.project || "").trim() || (normWs ? path.basename(normWs) : "当前工作区");
    const bindingId = "bind-" + Date.now() + "-" + process.pid;
    const hist = extractCompactHistoryContext(sessionId, { workspace: normWs || wsRaw, isAgyOnly: isAgOnly });
    const projectMemory = extractProjectCrossSessionMemory(normWs || wsRaw, sessionId);

    return mutateStatusStore((store) => {
      const runs = store.runs;
      const now = Math.floor(Date.now() / 1000);
      const existing = runs[targetKey];
      if (existing && typeof existing === "object" && (isEntryActivelyRunning(targetKey, existing, now) || hasRunningChildTask(runs, targetKey, existing, now))) {
        return { save: false, result: { ok: false, running: true, error: "Task is still running" } };
      }
      runs[targetKey] = {
        status: "ready",
        mode: sessionId ? "resume" : "locked",
        workspace: normWs || wsRaw,
        ws_key: normWs || wsRaw,
        project,
        project_name: project,
        session_id: sessionId,
        session_title: sessionTitle,
        model,
        effort,
        tier,
        imported_turns: hist.turns,
        binding_id: bindingId,
        started_at: now,
        updated_at: now,
        finished_at: now,
      };
      const runningKeys = Object.keys(runs).filter((k) => runs[k] && (runs[k].status === "running" || runs[k].status === "stopping"));
      const activeKey = runningKeys.length > 0 ? runningKeys[0] : targetKey;
      return {
        save: true,
        activeKey,
        result: {
          ok: true,
          key: targetKey,
          binding_id: bindingId,
          history_turns: hist.turns,
          history_context: hist.context,
          project_memory: projectMemory,
        },
      };
    });
  } catch (err) {
    return { ok: false, error: String(err?.message || err) };
  }
}

function renameConversation(params) {
  try {
    const newTitle = String(params.title || "").replace(/\s+/g, " ").trim().slice(0, 80);
    if (!newTitle) return { ok: false, error: "Title cannot be empty" };
    const key = String(params.key || "").trim();
    const conv = String(params.conv || "").trim();
    const ws = normalizeWsKey(params.workspace || "");

    // Mutate status.json inside the exclusive lock FIRST so a lock timeout (HTTP 503)
    // never leaves partial mutations in state_5.sqlite, and we never hold .write.lock
    // across a potentially slow synchronous SQLite subprocess call.
    const lockRes = mutateStatusStore((store) => {
      const runs = store.runs;
      let targetKey = key && runs[key] ? key : (conv && runs[conv] ? conv : (ws && runs[ws] ? ws : ""));
      if (!targetKey && ws) {
        for (const k of Object.keys(runs)) {
          const e = runs[k];
          if (e && e.status !== "exited" && normalizeWsKey(e.ws_key || e.workspace) === ws) {
            targetKey = k;
            break;
          }
        }
      }
      const entry = targetKey ? runs[targetKey] : null;
      if (!targetKey || !entry || typeof entry !== "object") {
        return { save: false, result: { ok: false, notFound: true, error: "Active binding not found" } };
      }
      const now = Math.floor(Date.now() / 1000);
      entry.session_title = newTitle;
      entry.custom_title = newTitle;
      entry.updated_at = now;
      entry.custom_title_synced_sid = "";
      return {
        save: true,
        activeKey: store.active_key || targetKey,
        result: {
          ok: true,
          key: targetKey,
          title: newTitle,
          targetSid: String(entry.session_id || "").trim(),
        },
      };
    });

    if (!lockRes || !lockRes.ok) {
      return lockRes || { ok: false, error: "Failed to persist status file" };
    }

    let dbUpdated = false;
    const targetSid = lockRes.targetSid || "";
    if (targetSid) {
      const dbRes = renameSessionInDb(targetSid, newTitle);
      if (dbRes.ok && dbRes.updated > 0) {
        dbUpdated = true;
        // Best-effort mark synced; if lock is briefly contended, buildPayload() will reconcile lazily.
        mutateStatusStore((store) => {
          const entry = store.runs && store.runs[lockRes.key];
          if (entry && entry.custom_title === newTitle && entry.session_id === targetSid) {
            entry.custom_title_synced_sid = targetSid;
            return { save: true, activeKey: store.active_key || lockRes.key, result: { ok: true } };
          }
          return { save: false, result: { ok: false } };
        });
      }
    }

    return { ok: true, key: lockRes.key, title: newTitle, dbUpdated };
  } catch (err) {
    return { ok: false, error: String(err?.message || err) };
  }
}

function isProcessAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (err) {
    return err?.code !== "ESRCH";
  }
}

function verifyRunnerProcessIdentity(pid) {
  if (!Number.isInteger(pid) || pid <= 1 || pid === process.pid) {
    return { ok: false, dead: false, reason: "缺少有效运行进程 PID，无法安全中止。" };
  }
  if (!isProcessAlive(pid)) {
    return { ok: false, dead: true, reason: "原进程已退出，已清理残留运行状态。" };
  }
  if (process.platform === "win32") {
    let cmdline = "";
    try {
      const psQuery = `(Get-CimInstance Win32_Process -Filter "ProcessId=${pid}" -EA SilentlyContinue).CommandLine`;
      cmdline = execFileSync("powershell", ["-NoProfile", "-Command", psQuery], { encoding: "utf8", timeout: 2500 }).trim();
    } catch {}
    if (!cmdline) {
      return { ok: false, dead: false, reason: "无法读取目标进程命令行，拒绝伪造中止状态。" };
    }
    if (!/run-codex|codex/i.test(cmdline)) {
      return { ok: false, dead: false, reason: "目标 PID 已不属于 Codex 执行器，已拒绝终止无关进程。" };
    }
    return { ok: true, dead: false, cmdline };
  }
  let cmdline = "";
  try {
    cmdline = execFileSync("ps", ["-p", String(pid), "-o", "command="], { encoding: "utf8", timeout: 1500 }).trim();
  } catch {}
  if (!cmdline) {
    return { ok: false, dead: false, reason: "无法读取目标进程命令行，拒绝伪造中止状态。" };
  }
  if (!/run-codex|codex/i.test(cmdline)) {
    return { ok: false, dead: false, reason: "目标 PID 已不属于 Codex 执行器，已拒绝终止无关进程。" };
  }
  return { ok: true, dead: false, cmdline };
}

function stopRunningTask(params) {
  try {
    const key = String(params.key || "").trim();
    const conv = String(params.conv || "").trim();
    const ws = normalizeWsKey(params.workspace || "");
    const initialStore = readStatusStore();
    const initRuns = initialStore.runs || {};

    // Locate the active running/stopping entry (either directly keyed or a child whose conv_id matches)
    const isActiveSt = (e) => e && typeof e === "object" && (e.status === "running" || e.status === "stopping");
    let runKey = "";
    if (key && isActiveSt(initRuns[key])) {
      runKey = key;
    } else if (conv && isActiveSt(initRuns[conv])) {
      runKey = conv;
    } else {
      const parentKey = key || conv;
      for (const [k, v] of Object.entries(initRuns)) {
        if (!isActiveSt(v)) continue;
        if (parentKey && String(v.conv_id || "").trim() === parentKey) {
          runKey = k;
          break;
        }
        if (!parentKey && ws && normalizeWsKey(v.ws_key || v.workspace) === ws) {
          runKey = k;
          break;
        }
      }
    }
    if (!runKey || !initRuns[runKey]) {
      return { ok: false, notFound: true, error: "No running Codex task found" };
    }

    const pid = resolveEntryPid(runKey, initRuns[runKey]);
    const idCheck = verifyRunnerProcessIdentity(pid);
    if (idCheck.dead) {
      return mutateStatusStore((store) => {
        const entry = store.runs && store.runs[runKey];
        if (!entry || typeof entry !== "object") {
          return { save: false, result: { ok: false, notFound: true, error: "No running Codex task found" } };
        }
        const now = Math.floor(Date.now() / 1000);
        entry.status = "cancelled";
        entry.runner_pid = null;
        entry.finished_at = now;
        entry.updated_at = now;
        return {
          save: true,
          activeKey: store.active_key || runKey,
          result: { ok: true, key: runKey, pid, killed: false, cleanedStale: true, message: idCheck.reason },
        };
      });
    }
    if (!idCheck.ok) {
      return { ok: false, killed: false, error: idCheck.reason };
    }

    let signaled = false;
    if (process.platform === "win32") {
      try {
        execFileSync("taskkill", ["/T", "/F", "/PID", String(pid)], { stdio: "ignore", timeout: 3000 });
        signaled = true;
      } catch {}
      try {
        const psSweep = `$q=[System.Collections.Generic.Queue[int]]::new();$q.Enqueue(${pid});$seen=@{};while($q.Count -gt 0){$p=$q.Dequeue();if($seen[$p]){continue};$seen[$p]=$true;Get-CimInstance Win32_Process -Filter "ParentProcessId=$p" -EA SilentlyContinue | ForEach-Object{$q.Enqueue([int]$_.ProcessId)};Stop-Process -Id $p -Force -EA SilentlyContinue}`;
        execFileSync("powershell", ["-NoProfile", "-Command", psSweep], { stdio: "ignore", timeout: 3500 });
        signaled = true;
      } catch {}
    } else {
      try { execFileSync("pkill", ["-TERM", "-P", String(pid)], { stdio: "ignore", timeout: 1500 }); } catch {}
      try { process.kill(-pid, "SIGTERM"); signaled = true; } catch {}
      try { process.kill(pid, "SIGTERM"); signaled = true; } catch {}
    }

    if (!signaled) {
      return { ok: false, killed: false, error: "发送停止信号失败，任务状态未变更。" };
    }

    // Mark as 'stopping' first inside lock (never clobbering concurrent updates to other runs)
    mutateStatusStore((store) => {
      const e = store.runs[runKey];
      if (!e || typeof e !== "object" || e.status !== "running") return { save: false };
      e.status = "stopping";
      e.updated_at = Math.floor(Date.now() / 1000);
      e.summary_preview = "正在停止 Codex 进程…";
      return { save: true };
    });

    // Wait briefly (up to 1.2s) for confirmed OS process exit before committing terminal state
    let exited = false;
    for (let i = 0; i < 12; i++) {
      if (!isProcessAlive(pid)) {
        exited = true;
        break;
      }
      sleepMsSync(100);
    }

    if (!exited) {
      return { ok: true, key: runKey, killed: true, status: "stopping" };
    }

    return mutateStatusStore((store) => {
      const e = store.runs[runKey];
      if (!e || typeof e !== "object") {
        return { save: false, result: { ok: true, key: runKey, killed: true, status: "stopped" } };
      }
      // Only transition to terminal aborted state if runner hasn't already written its own final status
      if (e.status === "stopping" || e.status === "running") {
        const now = Math.floor(Date.now() / 1000);
        e.status = "error";
        e.exit_code = 130;
        e.finished_at = now;
        e.updated_at = now;
        e.runner_pid = null;
        e.summary_preview = "已由用户在控制台手动中止。";
        const runningKeys = Object.keys(store.runs).filter((k) => store.runs[k] && store.runs[k].status === "running");
        const activeKey = runningKeys.length > 0 ? runningKeys[0] : (e.conv_id || runKey);
        return { save: true, activeKey, result: { ok: true, key: runKey, killed: true, status: "stopped" } };
      }
      return { save: false, result: { ok: true, key: runKey, killed: true, status: e.status } };
    });
  } catch (err) {
    return { ok: false, error: String(err?.message || err) };
  }
}

const MAX_DIFF_BYTES = 131072;

function getWorkspaceDiff(workspaceParam) {
  const ws = normalizeWsKey(workspaceParam);
  if (!ws || !fs.existsSync(ws)) {
    return { ok: false, isGit: false, error: "Workspace directory not found" };
  }
  const runGit = (args, maxBuf = 2 * 1024 * 1024) => {
    try {
      const out = execFileSync("git", args, {
        cwd: ws,
        encoding: "utf8",
        timeout: 3500,
        maxBuffer: maxBuf,
        stdio: ["ignore", "pipe", "pipe"],
      });
      return { ok: true, stdout: out || "" };
    } catch (err) {
      return { ok: false, stdout: (err && err.stdout ? String(err.stdout) : ""), stderr: (err && err.stderr ? String(err.stderr) : "") };
    }
  };

  const chk = runGit(["rev-parse", "--is-inside-work-tree"]);
  if (!chk.ok || chk.stdout.trim() !== "true") {
    return { ok: true, isGit: false, summary: { files: 0, added: 0, deleted: 0 }, files: [], truncated: false };
  }

  const hasHead = runGit(["rev-parse", "--verify", "HEAD"]).ok;
  const stRes = runGit(["status", "--porcelain=v1", "-uall"]);
  const statusMap = new Map();
  const untracked = [];
  for (const rawLine of (stRes.stdout || "").split(/\r?\n/)) {
    if (!rawLine || rawLine.length < 4) continue;
    const xy = rawLine.slice(0, 2);
    let filePath = rawLine.slice(3).trim();
    if (filePath.includes(" -> ")) filePath = filePath.split(" -> ").pop().trim();
    if (filePath.startsWith('"') && filePath.endsWith('"')) {
      try { filePath = JSON.parse(filePath); } catch {}
    }
    if (!filePath) continue;
    if (xy === "??") {
      statusMap.set(filePath, "?");
      untracked.push(filePath);
    } else if (xy.includes("D")) {
      statusMap.set(filePath, "D");
    } else if (xy.includes("A")) {
      statusMap.set(filePath, "A");
    } else if (xy.includes("R")) {
      statusMap.set(filePath, "R");
    } else {
      statusMap.set(filePath, "M");
    }
  }

  const numstatArgs = hasHead ? ["diff", "HEAD", "--numstat"] : ["diff", "--numstat"];
  const numRes = runGit(numstatArgs);
  const statsMap = new Map();
  for (const line of (numRes.stdout || "").split(/\r?\n/)) {
    if (!line) continue;
    const parts = line.split("\t");
    if (parts.length < 3) continue;
    const added = parts[0] === "-" ? null : (parseInt(parts[0], 10) || 0);
    const deleted = parts[1] === "-" ? null : (parseInt(parts[1], 10) || 0);
    const fp = parts.slice(2).join("\t");
    statsMap.set(fp, { added, deleted, binary: parts[0] === "-" && parts[1] === "-" });
  }

  const diffArgs = hasHead ? ["diff", "HEAD", "--unified=3", "--no-color"] : ["diff", "--unified=3", "--no-color"];
  const diffRes = runGit(diffArgs, 4 * 1024 * 1024);
  const rawDiff = diffRes.stdout || "";
  const patchMap = new Map();
  if (rawDiff) {
    const chunks = rawDiff.split(/(?=^diff --git )/m);
    for (const chunk of chunks) {
      if (!chunk.startsWith("diff --git ")) continue;
      const firstLine = chunk.split(/\r?\n/, 1)[0] || "";
      const m = firstLine.match(/^diff --git a\/(.+?) b\/(.+)$/);
      const fp = m ? m[2] : "";
      if (fp) patchMap.set(fp, chunk.trimEnd());
    }
  }

  const allPaths = Array.from(new Set([...statusMap.keys(), ...statsMap.keys(), ...patchMap.keys()]));
  const files = [];
  let totalAdded = 0;
  let totalDeleted = 0;
  let usedBytes = 0;
  let truncated = false;

  for (const fp of allPaths) {
    const st = statusMap.get(fp) || "M";
    const stat = statsMap.get(fp) || { added: 0, deleted: 0, binary: false };
    let added = stat.added;
    let deleted = stat.deleted;
    let patch = patchMap.get(fp) || "";
    const binary = !!stat.binary;

    if (!patch && st === "?") {
      try {
        const abs = path.join(ws, fp);
        const fstat = fs.statSync(abs);
        if (fstat.isFile() && fstat.size <= 16384) {
          const buf = fs.readFileSync(abs);
          if (!buf.includes(0)) {
            const lines = buf.toString("utf8").split(/\r?\n/);
            added = lines.length;
            deleted = 0;
            patch = `@@ -0,0 +1,${lines.length} @@ (新文件)\n` + lines.map((l) => "+" + l).join("\n");
          } else {
            patch = "(二进制新文件)";
          }
        } else if (fstat.isFile()) {
          patch = `(新文件，${Math.round(fstat.size / 1024)} KB，已跳过正文预览)`;
        }
      } catch {}
    }

    if (typeof added === "number") totalAdded += added;
    if (typeof deleted === "number") totalDeleted += deleted;

    let fileTruncated = false;
    if (patch) {
      const remaining = MAX_DIFF_BYTES - usedBytes;
      if (remaining <= 0) {
        patch = "";
        fileTruncated = true;
        truncated = true;
      } else if (Buffer.byteLength(patch, "utf8") > remaining) {
        patch = patch.slice(0, Math.max(512, Math.floor(remaining * 0.85))) + "\n... (已截断)";
        fileTruncated = true;
        truncated = true;
        usedBytes = MAX_DIFF_BYTES;
      } else {
        usedBytes += Buffer.byteLength(patch, "utf8");
      }
    }

    files.push({
      path: fp,
      status: st,
      added: typeof added === "number" ? added : 0,
      deleted: typeof deleted === "number" ? deleted : 0,
      binary,
      patch,
      truncated: fileTruncated,
    });
  }

  return {
    ok: true,
    isGit: true,
    summary: { files: files.length, added: totalAdded, deleted: totalDeleted },
    files,
    truncated,
  };
}

async function start() {
  if (process.env.ANTIGRAVITY_LS_ADDRESS && process.env.ANTIGRAVITY_CSRF_TOKEN && process.env.ANTIGRAVITY_SIDECAR_WEB_PORT) {
    const { SidecarApp } = await import("sidecar_sdk");
    const app = new SidecarApp();
    app.page("/", () => readHtml());
    app.api("/api/status", async (req) => buildPayload(req), "GET");
    app.api("/api/options", () => readPickerOptions(), "GET");
    app.api("/api/sessions", (req) => {
      const { workspace, all } = extractQueryParams(req);
      return readPickerSessions(workspace, all);
    }, "GET");
    app.api("/api/diff", (req) => {
      const { workspace } = extractQueryParams(req);
      return getWorkspaceDiff(workspace);
    }, "GET");
    app.api("/api/quota", async (req) => {
      const q = (req && req.query) || req || {};
      const force = q.refresh === "1" || q.refresh === "true" || q.refresh === true;
      const res = await getCodexQuota(force);
      return { ok: !!res.quota && !res.liveFailed, liveFailed: !!res.liveFailed, quota: res.quota };
    }, "GET");
    app.api("/api/bind", async (req) => bindConversation(extractQueryParams(req)), "POST");
    app.api("/api/rename", async (req) => renameConversation(extractQueryParams(req)), "POST");
    app.api("/api/stop", async (req) => stopRunningTask(extractQueryParams(req)), "POST");
    app.api("/api/exit", async (req) => {
      const { key, workspace } = extractQueryParams(req);
      return markWorkspaceExited(key, workspace);
    }, "POST");
    app.api("/healthz", () => ({ ok: true }), "GET");
    await app.run();
    return;
  }

  if (process.env.CODEX_CONSOLE_STANDALONE !== "1") {
    console.error("[codex-console] Antigravity sidecar_sdk environment not detected. Refusing to start unauthenticated standalone HTTP server (set CODEX_CONSOLE_STANDALONE=1 for local debugging).");
    process.exit(1);
  }

  const PORT = Number(process.env.ANTIGRAVITY_SIDECAR_WEB_PORT || process.env.PORT || 18765);
  const server = http.createServer(async (req, res) => {
    const urlPath = (req.url || "/").split("?")[0];
    if ((urlPath === "/api/status" || urlPath.endsWith("/api/status")) && req.method === "GET") {
      const payload = await buildPayload(req);
      res.writeHead(200, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
      res.end(JSON.stringify(payload));
      return;
    }
    if ((urlPath === "/api/options" || urlPath.endsWith("/api/options")) && req.method === "GET") {
      res.writeHead(200, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
      res.end(JSON.stringify(readPickerOptions()));
      return;
    }
    if ((urlPath === "/api/sessions" || urlPath.endsWith("/api/sessions")) && req.method === "GET") {
      const { workspace, all } = extractQueryParams(req);
      res.writeHead(200, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
      res.end(JSON.stringify(readPickerSessions(workspace, all)));
      return;
    }
    if ((urlPath === "/api/diff" || urlPath.endsWith("/api/diff")) && req.method === "GET") {
      const { workspace } = extractQueryParams(req);
      res.writeHead(200, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
      res.end(JSON.stringify(getWorkspaceDiff(workspace)));
      return;
    }
    if ((urlPath === "/api/quota" || urlPath.endsWith("/api/quota")) && req.method === "GET") {
      const u = new URL(req.url || "/api/quota", "http://127.0.0.1");
      const force = u.searchParams.get("refresh") === "1" || u.searchParams.get("refresh") === "true";
      const qRes = await getCodexQuota(force);
      res.writeHead(200, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
      res.end(JSON.stringify({ ok: !!qRes.quota && !qRes.liveFailed, liveFailed: !!qRes.liveFailed, quota: qRes.quota }));
      return;
    }
    if (urlPath === "/api/bind" || urlPath.endsWith("/api/bind")) {
      if (req.method !== "POST") {
        res.writeHead(405, { "Content-Type": "application/json; charset=utf-8" });
        res.end(JSON.stringify({ ok: false, error: "Method Not Allowed" }));
        return;
      }
      const out = bindConversation(extractQueryParams(req));
      const statusCode = out.locked ? 503 : (out.running ? 409 : (out.ok ? 200 : 400));
      res.writeHead(statusCode, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
      res.end(JSON.stringify(out));
      return;
    }
    if (urlPath === "/api/rename" || urlPath.endsWith("/api/rename")) {
      if (req.method !== "POST") {
        res.writeHead(405, { "Content-Type": "application/json; charset=utf-8" });
        res.end(JSON.stringify({ ok: false, error: "Method Not Allowed" }));
        return;
      }
      const out = renameConversation(extractQueryParams(req));
      const statusCode = out.locked ? 503 : (out.notFound ? 404 : (out.ok ? 200 : 400));
      res.writeHead(statusCode, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
      res.end(JSON.stringify(out));
      return;
    }
    if (urlPath === "/api/stop" || urlPath.endsWith("/api/stop")) {
      if (req.method !== "POST") {
        res.writeHead(405, { "Content-Type": "application/json; charset=utf-8" });
        res.end(JSON.stringify({ ok: false, error: "Method Not Allowed" }));
        return;
      }
      const out = stopRunningTask(extractQueryParams(req));
      const statusCode = out.locked ? 503 : (out.notFound ? 404 : (out.ok ? 200 : 500));
      res.writeHead(statusCode, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
      res.end(JSON.stringify(out));
      return;
    }
    if (urlPath === "/api/exit" || urlPath.endsWith("/api/exit")) {
      if (req.method !== "POST") {
        res.writeHead(405, { "Content-Type": "application/json; charset=utf-8" });
        res.end(JSON.stringify({ ok: false, error: "Method Not Allowed" }));
        return;
      }
      const { key, workspace } = extractQueryParams(req);
      const out = markWorkspaceExited(key, workspace);
      const statusCode = out.locked ? 503 : (out.notFound ? 404 : (out.running ? 409 : (out.ok ? 200 : 500)));
      res.writeHead(statusCode, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
      res.end(JSON.stringify(out));
      return;
    }
    if (urlPath === "/healthz" || urlPath.endsWith("/healthz")) {
      res.writeHead(200, { "Content-Type": "text/plain" });
      res.end("ok");
      return;
    }
    res.writeHead(200, { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store" });
    res.end(readHtml());
  });

  server.listen(PORT, "127.0.0.1", () => {
    console.log("Codex Console standalone listening on http://127.0.0.1:" + PORT);
  });
}

start();
