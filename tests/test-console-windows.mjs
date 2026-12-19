import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { test } from "node:test";

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "codex-picker-"));
process.on("exit", () => fs.rmSync(tmp, { recursive: true, force: true }));
process.env.CODEX_HOME = tmp;
process.env.PYTHONIOENCODING = "gbk";
const ws = path.join(tmp, "workspace");
fs.mkdirSync(ws);
const title = "中文测试";
execFileSync("python", ["-c", [
  "import sqlite3,sys",
  "db,ws,title=sys.argv[1:]",
  "c=sqlite3.connect(db)",
  "c.execute('CREATE TABLE threads(id, cwd, title, updated_at, archived)')",
  "c.execute('INSERT INTO threads VALUES(?,?,?,?,0)', ('1',ws,title,1))",
  "c.execute('INSERT INTO threads VALUES(?,?,?,?,0)', ('2',ws+'-other','other',2))",
  "c.commit()",
].join("\n"), path.join(tmp, "state_5.sqlite"), path.toNamespacedPath(ws), title]);

// 在临时副本中直接调用控制台逻辑，不监听端口或读取用户会话。
const src = fs.readFileSync(new URL("../plugin/sidecars/codex-console/server.mjs", import.meta.url), "utf8");
const copy = path.join(tmp, "console.mjs");
fs.writeFileSync(copy, src.replace(/\nstart\(\);\s*$/, "\nexport { readPickerOptions, readPickerSessions, checkCodexAuth, selectStateFromStore, buildPayload };"));
const api = await import(pathToFileURL(copy));

test("项目列表与历史面板保持中文标题", () => {
  assert.equal(api.readPickerOptions().projects.flatMap(p => p.sessions).find(s => s.id === "1")?.title, title);
  assert.equal(api.readPickerSessions("", "all").sessions.find(s => s.id === "1")?.title, title);
});

test("按普通路径找到带 Windows 扩展前缀的会话，排除相邻目录", () => {
  assert.deepEqual(api.readPickerSessions(ws, "").sessions.map(s => s.id), ["1"]);
});

test("找不到 CLI 时不能断言账号未登录", async () => {
  process.env.CODEX_BIN = path.join(tmp, "missing.exe");
  await api.checkCodexAuth();
  let result;
  for (let i = 0; i < 50; i++) {
    await new Promise(resolve => setTimeout(resolve, 20));
    result = await api.checkCodexAuth();
    if (result.checkedAt) break;
  }
  assert.ok(result.checkedAt);
  assert.equal(result.loggedIn, null);
  assert.match(result.text, /找不到|未找到/);
});

test("同绑定优先显示最新启动的线程，旧运行晚结束也不覆盖标题", () => {
  const conv = { run_id: "conv-a", binding_id: "b1", session_id: "old", session_title: "旧标题", status: "ready" };
  const old = { conv_id: "conv-a", binding_id: "b1", session_id: "old", started_at: 10, updated_at: 40, status: "running" };
  const next = { ...old, session_id: "new", started_at: 20, updated_at: 30, status: "done" };
  const other = { ...old, binding_id: "b2", started_at: 50, updated_at: 60 };
  const runs = { "conv-a": conv, "run-old": old, "run-new": next, "run-other": other };
  const select = () => api.selectStateFromStore({ runs }, "", "", "conv-a").state;
  assert.equal(select().session_id, "new");
  assert.equal(select().session_title, "");
  old.status = "done";
  next.session_title = "新标题";
  assert.equal(select().session_title, "新标题");
  conv.session_id = "new";
  old.started_at = next.started_at;
  old.updated_at = next.updated_at;
  assert.equal(select().session_id, "new");
  conv.binding_id = "b3";
  assert.equal(select().status, "ready");
  conv.binding_id = "";
  conv.session_id = "legacy";
  assert.equal(select().status, "ready");
});

test("已同步的旧线程自定义标题不能写入新线程", async () => {
  const runs = {
    "conv-a": { binding_id: "b1", session_id: "old", custom_title: "旧名称", custom_title_synced_sid: "old" },
    "run-new": { conv_id: "conv-a", binding_id: "b1", session_id: "1", session_title: title, status: "done" },
  };
  fs.writeFileSync(path.join(tmp, "antigravity-codex-status.json"), JSON.stringify({ schema_version: 2, runs }));
  const payload = await api.buildPayload({ conv: "conv-a" });
  assert.equal(payload.state.session_title, title);
});

test("读取状态时收割死亡进程，保留存活和无法确认的运行", async () => {
  const file = path.join(tmp, "antigravity-codex-status.json");
  const dead = { status: "running", runner_pid: 2147483647, updated_at: 1 };
  const runs = {
    "run-dead": dead,
    "run-stopping": { ...dead, status: "stopping" },
    "run-live": { status: "running", runner_pid: process.pid },
    "run-1-2147483647": { status: "stopping", runner_pid: null },
  };
  fs.writeFileSync(file, JSON.stringify({ schema_version: 2, active_key: "run-dead", runs }));
  const payload = await api.buildPayload({ key: "run-dead" });
  assert.equal(payload.state.status, "cancelled");
  const saved = JSON.parse(fs.readFileSync(file, "utf8"));
  assert.equal(saved.active_key, "run-live");
  for (const key of ["run-dead", "run-stopping"]) {
    const run = saved.runs[key];
    assert.equal(run.status, "cancelled");
    assert.equal(run.runner_pid, null);
    assert.ok(run.finished_at > 1);
    assert.equal(run.finished_at, run.updated_at);
  }
  assert.equal(saved.runs["run-1-2147483647"].status, "stopping");
});

test("锁内复查时保留已被新进程接管的运行", async (t) => {
  const file = path.join(tmp, "antigravity-codex-status.json");
  const run = { status: "running", runner_pid: 2147483647 };
  const store = { schema_version: 2, active_key: "run-a", runs: { "run-a": run } };
  fs.writeFileSync(file, JSON.stringify(store));
  const open = fs.openSync;
  t.mock.method(fs, "openSync", (name, ...args) => {
    if (name === file + ".write.lock") {
      run.runner_pid = process.pid;
      fs.writeFileSync(file, JSON.stringify(store));
    }
    return open(name, ...args);
  });
  const payload = await api.buildPayload({ key: "run-a" });
  assert.equal(payload.state.runner_pid, process.pid);
  assert.deepEqual(JSON.parse(fs.readFileSync(file, "utf8")), store);
});
