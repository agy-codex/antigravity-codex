#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="${REPO_ROOT}/plugin/install.sh"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/antigravity-codex-test.XXXXXX")"
trap 'rm -rf "$TMP_ROOT" 2>/dev/null || true' EXIT

# Copy plugin into an isolated temp copy so running tests NEVER modifies tracked repo files
cp -R "${REPO_ROOT}/plugin" "${TMP_ROOT}/plugin"
RUNNER="${TMP_ROOT}/plugin/skills/codex/scripts/run-codex.sh"
chmod +x "$RUNNER"

PASS_COUNT=0
FAIL_COUNT=0

assert_eq() {
  local name="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "  [PASS] $name"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "  [FAIL] $name: expected='$expected' actual='$actual'" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

assert_contains() {
  local name="$1" needle="$2" haystack="$3"
  if grep -Fq -- "$needle" <<<"$haystack"; then
    echo "  [PASS] $name"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "  [FAIL] $name: expected to find '$needle' in:" >&2
    printf '%s\n' "$haystack" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

assert_not_contains() {
  local name="$1" needle="$2" haystack="$3"
  if ! grep -Fq -- "$needle" <<<"$haystack"; then
    echo "  [PASS] $name"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "  [FAIL] $name: did NOT expect to find '$needle' in:" >&2
    printf '%s\n' "$haystack" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

# Create mock codex CLI
MOCK_BIN="${TMP_ROOT}/bin"
mkdir -p "$MOCK_BIN"
ARGS_LOG="${TMP_ROOT}/mock_codex_args.log"

cat > "${MOCK_BIN}/codex" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "--version" ]]; then
  echo "codex-cli 0.171.0-mock"
  exit 0
fi

if [[ "${1:-}" == "login" ]] && [[ "${2:-}" == "status" ]]; then
  if [[ "${MOCK_LOGIN_FAIL:-0}" == "1" ]]; then
    echo "Not logged in" >&2
    exit 1
  fi
  echo "Logged in using Mock"
  exit 0
fi

if [[ "${1:-}" == "exec" ]] && [[ "${2:-}" == "--help" ]]; then
  echo "Usage: codex exec [OPTIONS] [PROMPT]"
  echo "  --approve-for-me"
  echo "  --ignore-user-config"
  if [[ "${MOCK_NO_JSON:-0}" != "1" ]]; then
    echo "  --json"
  fi
  if [[ "${MOCK_NO_SCHEMA:-0}" != "1" ]]; then
    echo "  --output-schema <FILE>"
  fi
  if [[ "${MOCK_NO_WORKTREE:-0}" != "1" ]]; then
    echo "  --worktree"
  fi
  exit 0
fi

if [[ "${1:-}" == "queue" ]] && [[ "${2:-}" == "--help" ]]; then
  if [[ "${MOCK_SUPPORT_QUEUE:-0}" == "1" ]]; then
    echo "Usage: codex queue --resume --thread <THREAD> --message <TEXT>"
    exit 0
  fi
  echo "error: unrecognized subcommand 'queue'" >&2
  exit 2
fi

# Record all arguments for assertions
printf '%s\n' "$*" >> "${MOCK_ARGS_LOG}"

# Extract -o <file> and detect --json
OUT_FILE=""
IS_JSON=0
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-o" ]]; then
    OUT_FILE="$arg"
  fi
  if [[ "$arg" == "--json" ]]; then
    IS_JSON=1
  fi
  prev="$arg"
done

# Consume stdin and fail if prompt is missing (catches stdin-exhausted retry bugs)
STDIN_DATA="$(cat || true)"
if [[ "${MOCK_REQUIRE_STDIN:-0}" == "1" ]] && [[ -z "$STDIN_DATA" ]]; then
  echo "No prompt provided via stdin." >&2
  exit 1
fi

# Optional simulated thread writer lock on first attempt
if [[ -n "${MOCK_LOCK_FLAG_FILE:-}" ]] && [[ -f "${MOCK_LOCK_FLAG_FILE}" ]]; then
  echo "ERROR: thread ${MOCK_SESSION_ID:-test} already has an active writer" >&2
  exit 1
fi

# Optional tiny delay for concurrency testing
if [[ -n "${MOCK_SLEEP:-}" ]]; then
  sleep "${MOCK_SLEEP}"
fi

SID="${MOCK_SESSION_ID:-11111111-2222-3333-4444-555555555555}"
if [[ "${MOCK_NO_SESSION:-0}" != "1" ]]; then
  if [[ "$IS_JSON" -eq 1 ]]; then
    printf '{"type":"thread.started","thread_id":"%s"}\n' "$SID"
  else
    echo "session id: ${SID}"
  fi
fi
if [[ -n "${MOCK_EXTRA_LOG:-}" ]]; then
  printf '%s\n' "${MOCK_EXTRA_LOG}"
fi
if [[ "$IS_JSON" -eq 1 ]] && [[ "${MOCK_EMIT_USAGE:-0}" == "1" ]]; then
  printf '{"type":"turn.completed","usage":{"input_tokens":1200,"cached_input_tokens":800,"output_tokens":350}}\n'
fi
if [[ -n "${MOCK_STDERR:-}" ]]; then
  printf '%s\n' "${MOCK_STDERR}" >&2
fi
if [[ -n "$OUT_FILE" ]] && [[ "${MOCK_NO_SUMMARY:-0}" != "1" ]]; then
  echo "Mock summary completed." > "$OUT_FILE"
fi
exit 0
EOF
chmod +x "${MOCK_BIN}/codex"

export PATH="${MOCK_BIN}:${PATH}"
export MOCK_ARGS_LOG="$ARGS_LOG"

WORKSPACE="${TMP_ROOT}/workspace"
mkdir -p "$WORKSPACE"
PLAN_FILE="${TMP_ROOT}/plan.md"
echo "# Test Plan" > "$PLAN_FILE"

echo "=== Test 1: TOML top-level vs [profiles.*] & [features] scoping ==="
CODEX_HOME_1="${TMP_ROOT}/codex_home_1"
mkdir -p "$CODEX_HOME_1"
cat > "${CODEX_HOME_1}/config.toml" <<'EOF'
# No top-level model set!
service_tier = "priority"

[profiles.dev]
model = "profile-only-model"
model_reasoning_effort = "xhigh"

[other_table]
respect_system_proxy = true
EOF
cat > "${CODEX_HOME_1}/models_cache.json" <<'EOF'
{
  "models": [
    {"slug": "gpt-6.2-sol", "display_name": "GPT-6.2-Sol", "visibility": "list", "supported_reasoning_levels": [{"effort": "low"}, {"effort": "high"}]},
    {"slug": "hidden-model", "display_name": "Hidden", "visibility": "hide", "supported_reasoning_levels": [{"effort": "medium"}]}
  ]
}
EOF

OPTS_OUT="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" list-options)"
assert_contains "top-level default_model is default (not profile model)" "- default_model: default" "$OPTS_OUT"
assert_not_contains "profile model does not leak" "profile-only-model" "$OPTS_OUT"
assert_contains "visible model listed" "gpt-6.2-sol (GPT-6.2-Sol)" "$OPTS_OUT"
assert_not_contains "hidden model excluded" "hidden-model" "$OPTS_OUT"

: > "$ARGS_LOG"
CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$WORKSPACE" "$PLAN_FILE" "${TMP_ROOT}/t1_out.md" >/dev/null
T1_ARGS="$(cat "$ARGS_LOG")"
assert_contains "isolation enabled" "--ignore-user-config" "$T1_ARGS"
assert_not_contains "profile model not forwarded" "profile-only-model" "$T1_ARGS"
assert_not_contains "respect_system_proxy outside [features] ignored" "respect_system_proxy" "$T1_ARGS"

echo "=== Test 2: Concurrent runs without OUTPUT_FILE (macOS BSD mktemp fix) ==="
: > "$ARGS_LOG"
MOCK_SLEEP=0.2 CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$WORKSPACE" "$PLAN_FILE" >/dev/null &
PID1=$!
MOCK_SLEEP=0.2 CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$WORKSPACE" "$PLAN_FILE" >/dev/null &
PID2=$!
RC1=0; wait "$PID1" || RC1=$?
RC2=0; wait "$PID2" || RC2=$?
assert_eq "concurrent run 1 exits 0" "0" "$RC1"
assert_eq "concurrent run 2 exits 0" "0" "$RC2"

echo "=== Test 3: --worktree fail-closed checks ==="
: > "$ARGS_LOG"
set +e
WT_NOGIT_ERR="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$WORKSPACE" "$PLAN_FILE" --worktree 2>&1)"
WT_NOGIT_RC=$?
set -e
assert_eq "--worktree fails on non-git dir" "2" "$WT_NOGIT_RC"
assert_contains "--worktree non-git error message" "requires a Git repository" "$WT_NOGIT_ERR"
assert_eq "codex not invoked on non-git worktree failure" "" "$(cat "$ARGS_LOG")"

GIT_WS="${TMP_ROOT}/git_ws"
mkdir -p "$GIT_WS"
(cd "$GIT_WS" && git init -q)
: > "$ARGS_LOG"
set +e
WT_UNSUP_ERR="$(MOCK_NO_WORKTREE=1 CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$GIT_WS" "$PLAN_FILE" --worktree 2>&1)"
WT_UNSUP_RC=$?
set -e
assert_eq "--worktree fails closed when CLI unsupported" "2" "$WT_UNSUP_RC"
assert_contains "--worktree unsupported error message" "Refusing to fall back" "$WT_UNSUP_ERR"
assert_eq "codex not invoked when --worktree unsupported" "" "$(cat "$ARGS_LOG")"

: > "$ARGS_LOG"
CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$GIT_WS" "$PLAN_FILE" --worktree >/dev/null
assert_contains "--worktree passed when supported in git repo" "--worktree" "$(cat "$ARGS_LOG")"

echo "=== Test 4: Session ID capture, stale artifact reset, & fail-closed resume ==="
: > "$ARGS_LOG"
SESS_OUT="${TMP_ROOT}/pinned/last.md"
MOCK_SESSION_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$WORKSPACE" "$PLAN_FILE" "$SESS_OUT" >/dev/null
SAVED_SID="$(cat "${TMP_ROOT}/pinned/last.session_id")"
assert_eq "session ID saved cleanly" "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" "$SAVED_SID"

: > "$ARGS_LOG"
CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$WORKSPACE" "$PLAN_FILE" "$SESS_OUT" >/dev/null
RES_ARGS="$(cat "$ARGS_LOG")"
assert_contains "resume uses pinned session ID" "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" "$RES_ARGS"
assert_not_contains "resume does not use --last when session ID pinned" "--last" "$RES_ARGS"

# Task B reuses same output path without emitting session ID or summary -> stale artifacts must be cleared
TASK_B_OUT="$(MOCK_NO_SESSION=1 MOCK_NO_SUMMARY=1 CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$WORKSPACE" "$PLAN_FILE" "$SESS_OUT")"
assert_not_contains "stale summary is not reprinted" "Mock summary completed." "$TASK_B_OUT"
assert_eq "stale session_id file removed" "0" "$( [[ -f "${TMP_ROOT}/pinned/last.session_id" ]] && echo 1 || echo 0 )"

# Resume without pinned session ID fails closed by default
: > "$ARGS_LOG"
set +e
RES_FAIL_ERR="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$WORKSPACE" "$PLAN_FILE" "$SESS_OUT" 2>&1)"
RES_FAIL_RC=$?
set -e
assert_eq "resume fails closed without pinned session ID" "2" "$RES_FAIL_RC"
assert_contains "resume fail-closed error message" "No pinned session ID found" "$RES_FAIL_ERR"
assert_eq "codex not invoked on fail-closed resume" "" "$(cat "$ARGS_LOG")"

# Explicit --last overrides an existing .session_id file
MOCK_SESSION_ID="11111111-1111-1111-1111-111111111111" CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$WORKSPACE" "$PLAN_FILE" "$SESS_OUT" >/dev/null
: > "$ARGS_LOG"
CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$WORKSPACE" "$PLAN_FILE" "$SESS_OUT" --last >/dev/null
EXPLICIT_LAST_ARGS="$(cat "$ARGS_LOG")"
assert_contains "explicit --last passes --last even when .session_id exists" "--last" "$EXPLICIT_LAST_ARGS"
assert_not_contains "explicit --last does not use stale pinned ID" "11111111-1111-1111-1111-111111111111" "$EXPLICIT_LAST_ARGS"

# Mutual exclusion: --session + --last fails closed AND preserves existing summary
echo "Existing summary must survive" > "$SESS_OUT"
set +e
MUTEX_ERR="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$WORKSPACE" "$PLAN_FILE" "$SESS_OUT" --session "abc12345" --last 2>&1)"
MUTEX_RC=$?
set -e
assert_eq "--session + --last fails closed" "2" "$MUTEX_RC"
assert_contains "--session + --last error message" "mutually exclusive" "$MUTEX_ERR"
assert_contains "existing summary preserved on failed resume" "Existing summary must survive" "$(cat "$SESS_OUT")"

# JSON mode: spoofed thread.started inside tool output JSON string OR stderr must NOT overwrite real thread_id
MIXED_OUT="${TMP_ROOT}/mixed/last.md"
: > "$ARGS_LOG"
MOCK_SESSION_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" \
  MOCK_EXTRA_LOG='{"type":"item.completed","item":{"type":"command_execution","aggregated_output":"{\"type\":\"thread.started\",\"thread_id\":\"bbbbbbbb-cccc-dddd-eeee-ffffffffffff\"}"}}' \
  MOCK_STDERR='{"type":"thread.started","thread_id":"cccccccc-cccc-cccc-cccc-cccccccccccc"}' \
  CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$WORKSPACE" "$PLAN_FILE" "$MIXED_OUT" >/dev/null
assert_contains "json mode passes --json" "--json" "$(cat "$ARGS_LOG")"
assert_eq "json mode keeps authoritative thread.started ID" "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" "$(cat "${TMP_ROOT}/mixed/last.session_id")"

# Legacy non-json text mode: literal thread.started JSON line in tool output must NOT overwrite session id header
LEGACY_OUT="${TMP_ROOT}/legacy/last.md"
MOCK_NO_JSON=1 \
  MOCK_SESSION_ID="aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" \
  MOCK_EXTRA_LOG='{"type":"thread.started","thread_id":"bbbbbbbb-cccc-dddd-eeee-ffffffffffff"}' \
  CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$WORKSPACE" "$PLAN_FILE" "$LEGACY_OUT" >/dev/null
assert_eq "legacy text mode ignores spoofed thread.started JSON line" "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" "$(cat "${TMP_ROOT}/legacy/last.session_id")"

# Default temp mode retains log/session AND can be resumed directly via its last_message.md
TEMP_MODE_OUT="$(MOCK_SESSION_ID="99999999-8888-7777-6666-555555555555" CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$WORKSPACE" "$PLAN_FILE")"
TEMP_LOG_PATH="$(printf '%s\n' "$TEMP_MODE_OUT" | sed -n 's/.*Full process log: //p' | head -n 1)"
TEMP_MD_PATH="${TEMP_LOG_PATH%.log}.md"
assert_eq "temp-mode log file still exists after exit" "1" "$( [[ -n "$TEMP_LOG_PATH" && -f "$TEMP_LOG_PATH" ]] && echo 1 || echo 0 )"
: > "$ARGS_LOG"
CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$WORKSPACE" "$PLAN_FILE" "$TEMP_MD_PATH" >/dev/null
assert_contains "temp-mode run can be resumed via its last_message.md" "99999999-8888-7777-6666-555555555555" "$(cat "$ARGS_LOG")"
if [[ -n "$TEMP_LOG_PATH" ]]; then
  rm -rf "$(dirname "$TEMP_LOG_PATH")"
fi

echo "=== Test 5: Read-only review & custom provider fallback ==="
: > "$ARGS_LOG"
CODEX_HOME="$CODEX_HOME_1" "$RUNNER" review "$WORKSPACE" "$PLAN_FILE" >/dev/null
REV_ARGS="$(cat "$ARGS_LOG")"
assert_contains "review uses -s read-only" "-s read-only" "$REV_ARGS"
assert_not_contains "review never uses workspace-write" "workspace-write" "$REV_ARGS"

CODEX_HOME_CUSTOM="${TMP_ROOT}/codex_home_custom"
mkdir -p "$CODEX_HOME_CUSTOM"
cat > "${CODEX_HOME_CUSTOM}/config.toml" <<'EOF'
model = "deepseek-coder"
model_provider = "deepseek"

[features]
respect_system_proxy = true
EOF
: > "$ARGS_LOG"
CODEX_HOME="$CODEX_HOME_CUSTOM" "$RUNNER" execute "$WORKSPACE" "$PLAN_FILE" >/dev/null
assert_not_contains "custom provider skips --ignore-user-config" "--ignore-user-config" "$(cat "$ARGS_LOG")"

echo "=== Test 6: End-to-end install.sh ==="
FAKE_HOME="${TMP_ROOT}/fake_home"
mkdir -p "$FAKE_HOME"
TARGET_HOME="$FAKE_HOME" CODEX_HOME="$CODEX_HOME_1" "$INSTALLER" >/dev/null
INSTALLED_SKILL="${FAKE_HOME}/.gemini/config/plugins/codex-collaborator/skills/codex/SKILL.md"
INSTALLED_RULES="${FAKE_HOME}/.gemini/config/plugins/codex-collaborator/rules/AGENTS.md"
assert_contains "installer replaced <USER_HOME>" "${FAKE_HOME}/.gemini/config/plugins/codex-collaborator/skills/codex/scripts/run-codex.sh" "$(cat "$INSTALLED_SKILL")"
assert_not_contains "no <USER_HOME> placeholder left" "<USER_HOME>" "$(cat "$INSTALLED_SKILL")"
assert_contains "installer synced live model cache" "gpt-6.2-sol (GPT-6.2-Sol)" "$(cat "$INSTALLED_SKILL")"
assert_not_contains "no <USER_HOME> left in rules/AGENTS.md" "<USER_HOME>" "$(cat "$INSTALLED_RULES")"
assert_contains "installer synced live options into rules/AGENTS.md" "gpt-6.2-sol (GPT-6.2-Sol)" "$(cat "$INSTALLED_RULES")"
assert_contains "tracked repo SKILL.md template stayed clean" "(not synced yet)" "$(cat "${REPO_ROOT}/plugin/skills/codex/SKILL.md")"
assert_contains "tracked repo rules/AGENTS.md template stayed clean" "(not synced yet)" "$(cat "${REPO_ROOT}/plugin/rules/AGENTS.md")"

echo "=== Test 7: Shared workspace (init-shared, list-sessions, fork) ==="
SHARED_WS="${TMP_ROOT}/shared_ws"
mkdir -p "$SHARED_WS"
(cd "$SHARED_WS" && git init -q)
"$RUNNER" init-shared "$SHARED_WS" --exclude-state >/dev/null
assert_eq "init-shared created AGENTS.md" "1" "$( [[ -f "${SHARED_WS}/AGENTS.md" ]] && echo 1 || echo 0 )"
assert_eq "init-shared created .agents/state.md" "1" "$( [[ -f "${SHARED_WS}/.agents/state.md" ]] && echo 1 || echo 0 )"
assert_eq "init-shared created .agents/hooks.json" "1" "$( [[ -f "${SHARED_WS}/.agents/hooks.json" ]] && echo 1 || echo 0 )"
assert_eq "init-shared created session-context.sh" "1" "$( [[ -x "${SHARED_WS}/.agents/hooks/session-context.sh" ]] && echo 1 || echo 0 )"
assert_contains "init-shared added state.md to .git/info/exclude" ".agents/state.md" "$(cat "${SHARED_WS}/.git/info/exclude")"

# Idempotency: existing AGENTS.md must not be overwritten
echo "CUSTOM_AGENTS_CONTENT" > "${SHARED_WS}/AGENTS.md"
"$RUNNER" init-shared "$SHARED_WS" --exclude-state >/dev/null
assert_contains "init-shared preserves existing AGENTS.md" "CUSTOM_AGENTS_CONTENT" "$(cat "${SHARED_WS}/AGENTS.md")"

# Session context hook runs cleanly and prints state.md
HOOK_OUT="$(bash "${SHARED_WS}/.agents/hooks/session-context.sh")"
assert_contains "session-context hook prints shared state" "Shared Workspace State" "$HOOK_OUT"

# list-sessions against a read-only SQLite fixture
if command -v python3 >/dev/null 2>&1; then
  SHARED_WS_REAL="$(cd "$SHARED_WS" && pwd -P)"
  ROLLOUT_FIXTURE="${TMP_ROOT}/rollout-fixture.jsonl"
  cat > "$ROLLOUT_FIXTURE" <<'EOF'
{"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"SECRET_SYSTEM_PROMPT"}]}}
{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"# AGENTS.md instructions for /tmp"}]}}
{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Please optimize the widget refresh interval"}]}}
{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Updated refresh interval to 5 minutes."}]}}
EOF
  python3 - "${CODEX_HOME_1}/state_5.sqlite" "$SHARED_WS_REAL" "$ROLLOUT_FIXTURE" <<'PY'
import sqlite3, sys
db, cwd, rollout = sys.argv[1], sys.argv[2], sys.argv[3]
conn = sqlite3.connect(db)
conn.execute("CREATE TABLE projects (id TEXT PRIMARY KEY, name TEXT, position INTEGER)")
conn.execute("CREATE TABLE project_roots (project_id TEXT, position INTEGER, path TEXT)")
conn.execute("INSERT INTO projects VALUES ('proj-1', 'Desktop Widgets', 0)")
conn.execute("INSERT INTO project_roots VALUES ('proj-1', 0, ?)", (cwd,))
conn.execute("CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, cwd TEXT, updated_at INTEGER, recency_at INTEGER, archived INTEGER, model TEXT, name TEXT, title TEXT, preview TEXT)")
conn.execute("INSERT INTO threads VALUES ('sess-active-1', ?, ?, 1700000200, 1700000500, 0, 'gpt-6.2-sol', 'Sidebar Custom Name', '# Files mentioned by user', '')", (rollout, cwd))
conn.execute("INSERT INTO threads VALUES ('sess-guard-4', '', ?, 1700000250, 1700000250, 0, 'codex-auto-review', 'Guardian', 'Guardian review', '')", (cwd,))
conn.execute("INSERT INTO threads VALUES ('sess-archived-2', '', ?, 1700000300, 1700000300, 1, 'gpt-6.2-sol', 'Archived', 'Old archived', '')", (cwd,))
conn.execute("INSERT INTO threads VALUES ('sess-other-3', '', '/other/dir', 1700000400, 1700000400, 0, 'gpt-6.2-sol', 'Other', 'Other project', '')")
conn.commit()
conn.close()
PY
  PROJ_OUT="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" list-projects)"
  assert_contains "list-projects returns Codex project" "Desktop Widgets | ${SHARED_WS_REAL}" "$PROJ_OUT"
  OPTS_WITH_PROJ="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" list-options)"
  assert_contains "list-options embeds Codex projects" "Desktop Widgets | ${SHARED_WS_REAL}" "$OPTS_WITH_PROJ"
  LS_OUT="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" list-sessions "$SHARED_WS" --limit 5)"
  assert_contains "list-sessions returns active workspace thread" "sess-active-1" "$LS_OUT"
  assert_contains "list-sessions prefers Codex sidebar name over raw title" "Sidebar Custom Name" "$LS_OUT"
  assert_not_contains "list-sessions excludes codex-auto-review noise" "sess-guard-4" "$LS_OUT"
  assert_not_contains "list-sessions excludes archived thread" "sess-archived-2" "$LS_OUT"
  assert_not_contains "list-sessions excludes other workspace thread" "sess-other-3" "$LS_OUT"
  SHOW_OUT="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" show-session "sess-active-1" --turns 6)"
  assert_contains "show-session includes real user message" "Please optimize the widget refresh interval" "$SHOW_OUT"
  assert_contains "show-session includes real assistant reply" "Updated refresh interval to 5 minutes." "$SHOW_OUT"
  assert_not_contains "show-session strips developer prompt" "SECRET_SYSTEM_PROMPT" "$SHOW_OUT"
  assert_not_contains "show-session strips AGENTS.md boilerplate" "AGENTS.md instructions" "$SHOW_OUT"

  # sync-options embeds project_sessions into SKILL.md but keeps rules/AGENTS.md compact
  CODEX_HOME="$CODEX_HOME_1" "$RUNNER" sync-options
  assert_contains "sync-options embeds project_sessions into SKILL.md" "Sidebar Custom Name" "$(cat "${TMP_ROOT}/plugin/skills/codex/SKILL.md")"
  assert_not_contains "sync-options keeps rules/AGENTS.md free of project_sessions" "project_sessions:" "$(cat "${TMP_ROOT}/plugin/rules/AGENTS.md")"
fi

# fork fails closed without session ID, and passes fork <id> - when provided
set +e
FORK_FAIL_ERR="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" fork "$SHARED_WS" "$PLAN_FILE" "${TMP_ROOT}/fork_no_sid.md" 2>&1)"
FORK_FAIL_RC=$?
set -e
assert_eq "fork fails closed without session ID" "2" "$FORK_FAIL_RC"
assert_contains "fork error mentions source session ID" "source session ID" "$FORK_FAIL_ERR"

: > "$ARGS_LOG"
FORK_OUT="${TMP_ROOT}/forked/last.md"
MOCK_SESSION_ID="ffffffff-eeee-dddd-cccc-bbbbbbbbbbbb" CODEX_HOME="$CODEX_HOME_1" "$RUNNER" fork "$SHARED_WS" "$PLAN_FILE" "$FORK_OUT" --session "sess-active-1" >/dev/null
FORK_ARGS="$(cat "$ARGS_LOG")"
assert_contains "fork invokes codex exec fork with source ID" "fork" "$FORK_ARGS"
assert_contains "fork passes source session ID" "sess-active-1" "$FORK_ARGS"
assert_eq "fork saves new forked session ID" "ffffffff-eeee-dddd-cccc-bbbbbbbbbbbb" "$(cat "${TMP_ROOT}/forked/last.session_id")"

echo "=== Test 8: doctor, --structured schema, telemetry, git diff summary, cleanup-worktree ==="
DOC_OK="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" doctor)"
assert_contains "doctor passes on healthy mock env" "Doctor passed" "$DOC_OK"
assert_contains "doctor reports --output-schema capability" "--output-schema" "$DOC_OK"

set +e
DOC_FAIL="$(MOCK_LOGIN_FAIL=1 CODEX_HOME="$CODEX_HOME_1" "$RUNNER" doctor 2>&1)"
DOC_FAIL_RC=$?
set -e
assert_eq "doctor fails with exit 1 when not logged in" "1" "$DOC_FAIL_RC"
assert_contains "doctor failure mentions codex auth" "codex auth" "$DOC_FAIL"

# Structured output schema + telemetry + git workspace changes
: > "$ARGS_LOG"
echo "dirty change" > "${SHARED_WS}/demo.txt"
STRUCT_OUT_FILE="${TMP_ROOT}/structured/last.md"
STRUCT_STDOUT="$(MOCK_EMIT_USAGE=1 CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$SHARED_WS" "$PLAN_FILE" "$STRUCT_OUT_FILE" --structured)"
STRUCT_ARGS="$(cat "$ARGS_LOG")"
assert_contains "--structured passes --output-schema" "--output-schema" "$STRUCT_ARGS"
assert_contains "--structured uses bundled report.schema.json" "report.schema.json" "$STRUCT_ARGS"
assert_contains "runtime config reports schema=on" "schema=on" "$STRUCT_STDOUT"
assert_contains "telemetry prints aggregated token usage" "tokens: input=1200 (cached=800) output=350 total=1550" "$STRUCT_STDOUT"
assert_contains "git workspace changes section printed" "=== Git Workspace Changes ===" "$STRUCT_STDOUT"
assert_contains "git workspace changes lists demo.txt" "demo.txt" "$STRUCT_STDOUT"

# Fail closed when --structured is used with resume or unsupported CLI
set +e
STRUCT_RES_ERR="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$SHARED_WS" "$PLAN_FILE" "$STRUCT_OUT_FILE" --structured 2>&1)"
STRUCT_RES_RC=$?
STRUCT_NOSCHEMA_ERR="$(MOCK_NO_SCHEMA=1 CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$SHARED_WS" "$PLAN_FILE" "$STRUCT_OUT_FILE" --structured 2>&1)"
STRUCT_NOSCHEMA_RC=$?
set -e
assert_eq "--structured rejected on resume" "2" "$STRUCT_RES_RC"
assert_contains "--structured resume error message" "only supported with 'execute' or 'review'" "$STRUCT_RES_ERR"
assert_eq "--structured fails closed when CLI lacks --output-schema" "2" "$STRUCT_NOSCHEMA_RC"
assert_contains "--structured unsupported CLI error message" "does not support --output-schema" "$STRUCT_NOSCHEMA_ERR"

# cleanup-worktree safety checks & clean teardown
WT_REPO="${TMP_ROOT}/wt_repo"
WT_LINKED="${TMP_ROOT}/wt_linked"
mkdir -p "$WT_REPO"
(
  cd "$WT_REPO"
  git init -q
  git config user.email "test@example.com"
  git config user.name "Test User"
  echo "init" > README.md
  git add README.md
  git commit -q -m "init"
  git worktree add -q -b codex/test-wt "$WT_LINKED"
)

set +e
MAIN_CLEAN_ERR="$("$RUNNER" cleanup-worktree "$WT_REPO" 2>&1)"
MAIN_CLEAN_RC=$?
set -e
assert_eq "cleanup-worktree refuses main repo checkout" "2" "$MAIN_CLEAN_RC"
assert_contains "cleanup-worktree main repo error message" "Refusing to remove main Git repository" "$MAIN_CLEAN_ERR"

echo "uncommitted" > "${WT_LINKED}/dirty.txt"
set +e
DIRTY_CLEAN_ERR="$("$RUNNER" cleanup-worktree "$WT_LINKED" 2>&1)"
DIRTY_CLEAN_RC=$?
set -e
assert_eq "cleanup-worktree refuses dirty worktree without --force" "2" "$DIRTY_CLEAN_RC"
assert_contains "cleanup-worktree dirty error message" "uncommitted changes" "$DIRTY_CLEAN_ERR"

rm -f "${WT_LINKED}/dirty.txt"
CLEAN_OK="$("$RUNNER" cleanup-worktree "$WT_LINKED" --delete-branch)"
assert_contains "cleanup-worktree removes clean worktree" "Removed worktree" "$CLEAN_OK"
assert_contains "cleanup-worktree deletes merged branch" "Deleted branch: codex/test-wt" "$CLEAN_OK"
assert_eq "linked worktree directory removed" "0" "$( [[ -d "$WT_LINKED" ]] && echo 1 || echo 0 )"
assert_not_contains "merged branch removed from git" "codex/test-wt" "$(git -C "$WT_REPO" branch --list)"

echo "=== Test 9: Opt-in release of Codex Desktop writer lock on resume ==="
LOCK_FLAG="${TMP_ROOT}/active_writer.lock"
touch "$LOCK_FLAG"
LOCK_OUT="${TMP_ROOT}/lock_resume/last.md"
set +e
LOCK_DEFAULT_OUT="$(MOCK_LOCK_FLAG_FILE="$LOCK_FLAG" CODEX_RELEASE_LOCK_CMD="rm -f '$LOCK_FLAG'" CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$SHARED_WS" "$PLAN_FILE" "$LOCK_OUT" --session "sess-active-1" 2>&1)"
LOCK_DEFAULT_RC=$?
set -e
assert_eq "default resume fails closed without quitting Codex App" "1" "$LOCK_DEFAULT_RC"
assert_contains "default resume prints HINT_THREAD_LOCKED" "HINT_THREAD_LOCKED" "$LOCK_DEFAULT_OUT"
assert_eq "lock flag untouched without --quit-app-on-lock" "1" "$( [[ -f "$LOCK_FLAG" ]] && echo 1 || echo 0 )"

LOCK_RES_OUT="$(MOCK_REQUIRE_STDIN=1 MOCK_LOCK_FLAG_FILE="$LOCK_FLAG" CODEX_RELEASE_LOCK_CMD="rm -f '$LOCK_FLAG'" CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$SHARED_WS" "$PLAN_FILE" "$LOCK_OUT" --session "sess-active-1" --quit-app-on-lock 2>&1)"
assert_contains "--quit-app-on-lock closes app upfront before resuming" "Closing Codex Desktop App gracefully before resuming" "$LOCK_RES_OUT"
assert_eq "lock flag cleared when --quit-app-on-lock passed" "0" "$( [[ -f "$LOCK_FLAG" ]] && echo 1 || echo 0 )"

# Inline --prompt fast path (no separate plan file needed) & mutual exclusion check
INLINE_OUT="$(MOCK_REQUIRE_STDIN=1 CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$SHARED_WS" --session "sess-active-1" --prompt "Start all 5 widgets" 2>&1)"
assert_contains "--prompt fast path runs resume cleanly" "Completed cleanly" "$INLINE_OUT"

set +e
INLINE_MUTEX_ERR="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$SHARED_WS" "$PLAN_FILE" --prompt "Conflicting prompt" 2>&1)"
INLINE_MUTEX_RC=$?
set -e
assert_eq "input file + --prompt fails closed" "2" "$INLINE_MUTEX_RC"
assert_contains "input file + --prompt error message" "mutually exclusive" "$INLINE_MUTEX_ERR"

echo "=== Test 10: Adversarial review, --base diff review, installer --dry-run & --uninstall ==="
: > "$ARGS_LOG"
ADV_OUT="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" review "$WT_REPO" --base HEAD --adversarial 2>&1)"
ADV_ARGS="$(cat "$ARGS_LOG")"
assert_contains "adversarial review runs in read-only sandbox" "-s read-only" "$ADV_ARGS"
assert_contains "adversarial review uses Red-Team prompt header" "Red-Team Adversarial" "$ADV_ARGS"
assert_contains "adversarial review runtime config reports adversarial=on" "adversarial=on" "$ADV_OUT"
assert_contains "adversarial review runtime config reports base=HEAD" "base=HEAD" "$ADV_OUT"

set +e
ADV_EXEC_ERR="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute "$WT_REPO" "$PLAN_FILE" --adversarial 2>&1)"
ADV_EXEC_RC=$?
BAD_BASE_ERR="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" review "$WT_REPO" --base nonexistent-branch-xyz 2>&1)"
BAD_BASE_RC=$?
set -e
assert_eq "--adversarial rejected on execute" "2" "$ADV_EXEC_RC"
assert_contains "--adversarial execute error message" "only supported with 'review'" "$ADV_EXEC_ERR"
assert_eq "--base fails closed on nonexistent ref" "2" "$BAD_BASE_RC"
assert_contains "--base nonexistent ref error message" "does not exist" "$BAD_BASE_ERR"

DRY_HOME="${TMP_ROOT}/dry_home"
mkdir -p "$DRY_HOME"
DRY_OUT="$(TARGET_HOME="$DRY_HOME" CODEX_HOME="$CODEX_HOME_1" "$INSTALLER" --dry-run)"
assert_contains "install.sh --dry-run prints DRY-RUN preview" "[DRY-RUN]" "$DRY_OUT"
assert_eq "install.sh --dry-run creates nothing on disk" "0" "$( [[ -d "${DRY_HOME}/.gemini" ]] && echo 1 || echo 0 )"

UNINST_OUT="$(TARGET_HOME="$FAKE_HOME" "$INSTALLER" --uninstall)"
assert_contains "install.sh --uninstall confirms removal" "Uninstalled antigravity-codex" "$UNINST_OUT"
assert_eq "install.sh --uninstall removed plugin dir" "0" "$( [[ -d "${FAKE_HOME}/.gemini/config/plugins/codex-collaborator" ]] && echo 1 || echo 0 )"

echo "=== Test 11: Safety boundary fault-injection tests (detached commit, fork ID, targeted lock release) ==="
# 11a. Detached worktree with unique unreferenced commit must be refused without --force
WT_DETACHED="${TMP_ROOT}/wt_detached"
git -C "$WT_REPO" worktree add --detach "$WT_DETACHED" HEAD >/dev/null 2>&1
echo "unique detached work" > "${WT_DETACHED}/detached.txt"
git -C "$WT_DETACHED" add detached.txt
git -C "$WT_DETACHED" commit -m "detached unique commit" >/dev/null 2>&1
set +e
DETACHED_ERR="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" cleanup-worktree "$WT_DETACHED" 2>&1)"
DETACHED_RC=$?
set -e
assert_eq "cleanup-worktree refuses detached worktree with unreferenced commit" "2" "$DETACHED_RC"
assert_contains "detached worktree error mentions not reachable" "not reachable" "$DETACHED_ERR"
assert_eq "detached worktree directory preserved on refusal" "1" "$( [[ -d "$WT_DETACHED" ]] && echo 1 || echo 0 )"

# With --force, detached worktree cleanup succeeds
DETACHED_FORCE_OUT="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" cleanup-worktree "$WT_DETACHED" --force 2>&1)"
assert_contains "cleanup-worktree --force removes detached worktree" "Removed worktree" "$DETACHED_FORCE_OUT"
assert_eq "detached worktree directory removed with --force" "0" "$( [[ -d "$WT_DETACHED" ]] && echo 1 || echo 0 )"

# 11b. --delete-branch with unmerged branch must fail BEFORE removing worktree directory
WT_UNMERGED="${TMP_ROOT}/wt_unmerged"
git -C "$WT_REPO" worktree add -b "codex/unmerged-wt" "$WT_UNMERGED" >/dev/null 2>&1
echo "unmerged commit" > "${WT_UNMERGED}/unmerged.txt"
git -C "$WT_UNMERGED" add unmerged.txt
git -C "$WT_UNMERGED" commit -m "unmerged feature" >/dev/null 2>&1
set +e
UNMERGED_ERR="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" cleanup-worktree "$WT_UNMERGED" --delete-branch 2>&1)"
UNMERGED_RC=$?
set -e
assert_eq "cleanup-worktree --delete-branch refuses unmerged branch" "2" "$UNMERGED_RC"
assert_contains "unmerged branch error mentions Merge it first" "Merge it first" "$UNMERGED_ERR"
assert_eq "unmerged worktree directory preserved before removal" "1" "$( [[ -d "$WT_UNMERGED" ]] && echo 1 || echo 0 )"
CODEX_HOME="$CODEX_HOME_1" "$RUNNER" cleanup-worktree "$WT_UNMERGED" --delete-branch --force >/dev/null 2>&1

# 11c. fork without a distinct new session ID clears stale .session_id and fails closed
FORK_FAULT_OUT="${TMP_ROOT}/fork_fault/last.md"
FORK_FAULT_SID="${FORK_FAULT_OUT%.*}.session_id"
mkdir -p "$(dirname "$FORK_FAULT_OUT")"
printf '%s\n' "source-sess-AAA" > "$FORK_FAULT_SID"
set +e
FORK_NO_ID_OUT="$(MOCK_NO_SESSION=1 CODEX_HOME="$CODEX_HOME_1" "$RUNNER" fork "$SHARED_WS" "$PLAN_FILE" "$FORK_FAULT_OUT" 2>&1)"
FORK_NO_ID_RC=$?
set -e
assert_eq "fork without new session ID exits non-zero" "1" "$FORK_NO_ID_RC"
assert_contains "fork without new session ID reports clear error" "without a distinct new session ID" "$FORK_NO_ID_OUT"
assert_eq "stale source .session_id deleted when fork returns no new ID" "0" "$( [[ -f "$FORK_FAULT_SID" ]] && echo 1 || echo 0 )"

# Same-ID fork must also fail closed and clear stale .session_id
printf '%s\n' "source-sess-AAA" > "$FORK_FAULT_SID"
set +e
FORK_SAME_ID_OUT="$(MOCK_SESSION_ID="source-sess-AAA" CODEX_HOME="$CODEX_HOME_1" "$RUNNER" fork "$SHARED_WS" "$PLAN_FILE" "$FORK_FAULT_OUT" 2>&1)"
FORK_SAME_ID_RC=$?
set -e
assert_eq "fork returning identical source ID exits non-zero" "1" "$FORK_SAME_ID_RC"
assert_eq "stale source .session_id deleted when fork returns identical ID" "0" "$( [[ -f "$FORK_FAULT_SID" ]] && echo 1 || echo 0 )"

# 11d. macOS targeted lock release: Codex.app, ChatGPT.app, unknown attribution, and multi-app coexistence
if [[ "$(uname -s 2>/dev/null || echo unknown)" == "Darwin" ]]; then
  STUB_BIN="${TMP_ROOT}/stub_lock_bin"
  OSA_LOG="${TMP_ROOT}/osascript.log"
  PS_OUT_FILE="${TMP_ROOT}/ps_mock.txt"
  mkdir -p "$STUB_BIN"
  cat > "${STUB_BIN}/ps" <<EOF
#!/usr/bin/env bash
if [[ ! -s "$OSA_LOG" ]]; then
  cat "$PS_OUT_FILE"
fi
EOF
  cat > "${STUB_BIN}/osascript" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$OSA_LOG"
exit 0
EOF
  chmod +x "${STUB_BIN}/ps" "${STUB_BIN}/osascript"

  # Case 1: Codex.app only -> quits Codex, never ChatGPT
  : > "$OSA_LOG"
  printf '%s\n' "/Applications/Codex.app/Contents/Resources/codex app-server" > "$PS_OUT_FILE"
  PATH="${STUB_BIN}:${PATH}" CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$SHARED_WS" "$PLAN_FILE" "${TMP_ROOT}/stub_lock1/last.md" --session "sess-stub-1" --quit-app-on-lock >/dev/null 2>&1
  OSA_CALLED="$(cat "$OSA_LOG")"
  assert_contains "targeted lock release quits Codex when Codex.app holds app-server" 'tell application "Codex" to quit' "$OSA_CALLED"
  assert_not_contains "targeted lock release does NOT quit ChatGPT when Codex.app holds app-server" 'ChatGPT' "$OSA_CALLED"

  # Case 2: ChatGPT.app only -> quits ChatGPT, never Codex
  : > "$OSA_LOG"
  printf '%s\n' '"/Applications/ChatGPT.app/Contents/Resources/codex-cli/codex" app-server' > "$PS_OUT_FILE"
  PATH="${STUB_BIN}:${PATH}" CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$SHARED_WS" "$PLAN_FILE" "${TMP_ROOT}/stub_lock2/last.md" --session "sess-stub-2" --quit-app-on-lock >/dev/null 2>&1
  OSA_CALLED="$(cat "$OSA_LOG")"
  assert_contains "targeted lock release quits ChatGPT when ChatGPT.app holds app-server" 'tell application "ChatGPT" to quit' "$OSA_CALLED"
  assert_not_contains "targeted lock release does NOT quit Codex when ChatGPT.app holds app-server" 'tell application "Codex"' "$OSA_CALLED"

  # Case 3: Unknown standalone /usr/local/bin/codex app-server -> refuses to quit any desktop app
  : > "$OSA_LOG"
  printf '%s\n' "/usr/local/bin/codex app-server" > "$PS_OUT_FILE"
  PATH="${STUB_BIN}:${PATH}" CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$SHARED_WS" "$PLAN_FILE" "${TMP_ROOT}/stub_lock3/last.md" --session "sess-stub-3" --quit-app-on-lock >/dev/null 2>&1
  assert_eq "unknown app-server attribution invokes osascript zero times" "0" "$(wc -l < "$OSA_LOG" | tr -d ' ')"

  # Case 4: Both Codex.app and ChatGPT.app running -> refuses to guess
  : > "$OSA_LOG"
  printf '%s\n%s\n' "/Applications/Codex.app/Contents/Resources/codex app-server" "/Applications/ChatGPT.app/Contents/Resources/codex app-server" > "$PS_OUT_FILE"
  PATH="${STUB_BIN}:${PATH}" CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$SHARED_WS" "$PLAN_FILE" "${TMP_ROOT}/stub_lock4/last.md" --session "sess-stub-4" --quit-app-on-lock >/dev/null 2>&1
  assert_eq "multi-app coexistence invokes osascript zero times" "0" "$(wc -l < "$OSA_LOG" | tr -d ' ')"

  # Case 5: Codex.app + unknown standalone app-server -> refuses to guess
  : > "$OSA_LOG"
  printf '%s\n%s\n' "/Applications/Codex.app/Contents/Resources/codex app-server" "/usr/local/bin/codex app-server" > "$PS_OUT_FILE"
  PATH="${STUB_BIN}:${PATH}" CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$SHARED_WS" "$PLAN_FILE" "${TMP_ROOT}/stub_lock5/last.md" --session "sess-stub-5" --quit-app-on-lock >/dev/null 2>&1
  assert_eq "Codex.app + unknown app-server invokes osascript zero times" "0" "$(wc -l < "$OSA_LOG" | tr -d ' ')"

  # Case 6: ChatGPT.app + unknown standalone app-server -> refuses to guess
  : > "$OSA_LOG"
  printf '%s\n%s\n' '"/Applications/ChatGPT.app/Contents/Resources/codex-cli/codex" app-server' "/usr/local/bin/codex app-server" > "$PS_OUT_FILE"
  PATH="${STUB_BIN}:${PATH}" CODEX_HOME="$CODEX_HOME_1" "$RUNNER" resume "$SHARED_WS" "$PLAN_FILE" "${TMP_ROOT}/stub_lock6/last.md" --session "sess-stub-6" --quit-app-on-lock >/dev/null 2>&1
  assert_eq "ChatGPT.app + unknown app-server invokes osascript zero times" "0" "$(wc -l < "$OSA_LOG" | tr -d ' ')"
fi

# 11e. Incompatible state_5.sqlite schema degrades gracefully in doctor and list-projects
BAD_DB_HOME="${TMP_ROOT}/bad_schema_home"
mkdir -p "$BAD_DB_HOME"
cp "${CODEX_HOME_1}/config.toml" "${BAD_DB_HOME}/config.toml"
/usr/bin/python3 - "${BAD_DB_HOME}/state_5.sqlite" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("CREATE TABLE unrelated_only (id TEXT)")
c.commit()
c.close()
PY
BAD_DOC_OUT="$(CODEX_HOME="$BAD_DB_HOME" "$RUNNER" doctor 2>&1)"
assert_contains "doctor prints plugin version" "plugin: antigravity-codex v" "$BAD_DOC_OUT"
assert_contains "doctor reports incompatible state_5.sqlite schema gracefully" "schema incompatible" "$BAD_DOC_OUT"
BAD_PROJ_OUT="$(CODEX_HOME="$BAD_DB_HOME" "$RUNNER" list-projects 2>&1)"
assert_contains "list-projects degrades gracefully on incompatible schema" "No Codex projects found" "$BAD_PROJ_OUT"

echo "=== Test 12: P2 hardening (schema column parity, atomic rollback, parallel console isolation, PS1 terminal status) ==="
# 12a. Tables exist, but threads is missing updated_at -> doctor AND list-sessions both degrade gracefully
PARTIAL_DB_HOME="${TMP_ROOT}/partial_schema_home"
mkdir -p "$PARTIAL_DB_HOME"
cp "${CODEX_HOME_1}/config.toml" "${PARTIAL_DB_HOME}/config.toml"
python3 - "${PARTIAL_DB_HOME}/state_5.sqlite" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("CREATE TABLE projects (id TEXT, name TEXT)")
c.execute("CREATE TABLE project_roots (project_id TEXT, path TEXT)")
c.execute("CREATE TABLE threads (id TEXT, cwd TEXT, archived INTEGER)")
c.commit()
c.close()
PY
PARTIAL_DOC_OUT="$(CODEX_HOME="$PARTIAL_DB_HOME" "$RUNNER" doctor 2>&1)"
assert_contains "doctor flags missing threads.updated_at column" "schema incompatible" "$PARTIAL_DOC_OUT"
assert_contains "doctor mentions updated_at in missing columns" "updated_at" "$PARTIAL_DOC_OUT"
set +e
PARTIAL_SESS_OUT="$(CODEX_HOME="$PARTIAL_DB_HOME" "$RUNNER" list-sessions "$SHARED_WS" 2>&1)"
PARTIAL_SESS_RC=$?
set -e
assert_eq "list-sessions exits 0 on missing updated_at column (no OperationalError crash)" "0" "$PARTIAL_SESS_RC"
assert_contains "list-sessions prints graceful degradation warning" "schema incompatible" "$PARTIAL_SESS_OUT"

# 12b. Atomic install/rollback removes stale files from other versions
ROLLBACK_HOME="${TMP_ROOT}/rollback_home"
mkdir -p "$ROLLBACK_HOME"
TARGET_HOME="$ROLLBACK_HOME" CODEX_HOME="$CODEX_HOME_1" "$INSTALLER" >/dev/null 2>&1
STALE_DIR="${ROLLBACK_HOME}/.gemini/config/plugins/codex-collaborator/sidecars/future-only"
mkdir -p "$STALE_DIR"
printf 'stale\n' > "${STALE_DIR}/server.mjs"
printf 'stale\n' > "${ROLLBACK_HOME}/.gemini/config/plugins/codex-collaborator/obsolete-v2.txt"
TARGET_HOME="$ROLLBACK_HOME" CODEX_HOME="$CODEX_HOME_1" "$INSTALLER" >/dev/null 2>&1
if [[ ! -e "$STALE_DIR" ]] && [[ ! -e "${ROLLBACK_HOME}/.gemini/config/plugins/codex-collaborator/obsolete-v2.txt" ]]; then
  echo "  [PASS] atomic install removes stale files from previous/newer versions"
  PASS_COUNT=$((PASS_COUNT + 1))
else
  echo "  [FAIL] atomic install left stale files behind"
  FAIL_COUNT=$((FAIL_COUNT + 1))
fi
assert_contains "atomic install preserves valid plugin.json" "codex-collaborator" "$(cat "${ROLLBACK_HOME}/.gemini/config/plugins/codex-collaborator/plugin.json")"

# 12c. Parallel workspace console status isolation & scoped exit
ISO_HOME="${TMP_ROOT}/iso_console_home"
WS_A="${TMP_ROOT}/proj_a"
WS_B="${TMP_ROOT}/proj_b"
mkdir -p "$ISO_HOME" "$WS_A" "$WS_B"
cp "${CODEX_HOME_1}/config.toml" "${ISO_HOME}/config.toml"
CODEX_HOME="$ISO_HOME" "$RUNNER" set-status --status running --workspace "$WS_B" --project "ProjB" --session "sess-b" --session-title "Task B"
CODEX_HOME="$ISO_HOME" "$RUNNER" execute "$WS_A" "$PLAN_FILE" "${TMP_ROOT}/iso_a/last.md" >/dev/null 2>&1
ISO_CHECK_1="$(python3 - "${ISO_HOME}/antigravity-codex-status.json" "$WS_A" "$WS_B" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1]))
ka = os.path.realpath(sys.argv[2]).rstrip("/")
kb = os.path.realpath(sys.argv[3]).rstrip("/")
runs = d.get("runs", {})
def status_for(ws):
    vals = [v for v in runs.values() if isinstance(v, dict) and (v.get("ws_key") or os.path.realpath(v.get("workspace","")).rstrip("/")) == ws]
    vals.sort(key=lambda v: v.get("updated_at") or 0, reverse=True)
    return vals[0].get("status") if vals else None
act = runs.get(d.get("active_key"), {})
act_ws = act.get("ws_key") or (os.path.realpath(act["workspace"]).rstrip("/") if act.get("workspace") else "")
print(f"schema={d.get('schema_version')}|a={status_for(ka)}|b={status_for(kb)}|active_is_b={act_ws == kb}")
PY
)"
assert_contains "console status uses schema v2" "schema=2" "$ISO_CHECK_1"
assert_contains "project A recorded as done" "a=done" "$ISO_CHECK_1"
assert_contains "parallel running project B is NOT overwritten by A finishing" "b=running" "$ISO_CHECK_1"
assert_contains "active_key stays on still-running project B" "active_is_b=True" "$ISO_CHECK_1"

CODEX_HOME="$ISO_HOME" "$RUNNER" set-status --status exited --workspace "$WS_A"
ISO_CHECK_2="$(python3 - "${ISO_HOME}/antigravity-codex-status.json" "$WS_A" "$WS_B" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1]))
ka = os.path.realpath(sys.argv[2]).rstrip("/")
kb = os.path.realpath(sys.argv[3]).rstrip("/")
runs = d.get("runs", {})
def status_for(ws):
    vals = [v for v in runs.values() if isinstance(v, dict) and (v.get("ws_key") or os.path.realpath(v.get("workspace","")).rstrip("/")) == ws]
    vals.sort(key=lambda v: v.get("updated_at") or 0, reverse=True)
    return vals[0].get("status") if vals else None
print(f"a={status_for(ka)}|b={status_for(kb)}")
PY
)"
assert_contains "exiting project A marks A exited" "a=exited" "$ISO_CHECK_2"
assert_contains "exiting project A preserves running project B" "b=running" "$ISO_CHECK_2"

# 12d. Static parity check: run-codex.ps1 writes error terminal status on failure & finally
PS1_CONTENT="$(cat "${REPO_ROOT}/plugin/skills/codex/scripts/run-codex.ps1")"
assert_contains "run-codex.ps1 initializes consoleStatusFinalized guard" '$consoleStatusFinalized = $false' "$PS1_CONTENT"
assert_contains "run-codex.ps1 writes error status on failure/interruption" 'Write-ConsoleStatus -Status "error"' "$PS1_CONTENT"

echo "=== Test 13: v1.2.0 P1/P2 hardening (review output guard, same-ws parallel runs, show-session missing title, rel path, worktree exclude, sidecar isolation) ==="
# 13a. review refuses to overwrite an existing non-plugin user file
USER_FILE="${TMP_ROOT}/precious_user_doc.md"
printf 'DO NOT DELETE MY DATA\n' > "$USER_FILE"
set +e
REV_GUARD_OUT="$(CODEX_HOME="$CODEX_HOME_1" "$RUNNER" review "$SHARED_WS" "$PLAN_FILE" "$USER_FILE" 2>&1)"
REV_GUARD_RC=$?
set -e
assert_eq "review refuses overwriting existing non-plugin file" "2" "$REV_GUARD_RC"
assert_contains "review overwrite refusal prints clear error" "Refusing to overwrite existing file" "$REV_GUARD_OUT"
assert_eq "existing user file remains completely untouched" "DO NOT DELETE MY DATA" "$(cat "$USER_FILE")"

# 13b. Same-workspace parallel runs do NOT clobber each other (keyed by run_id)
SAME_WS_HOME="${TMP_ROOT}/same_ws_home"
mkdir -p "$SAME_WS_HOME"
cp "${CODEX_HOME_1}/config.toml" "${SAME_WS_HOME}/config.toml"
# Seed a simulated in-flight running task B in WS_A
python3 - "${SAME_WS_HOME}/antigravity-codex-status.json" "$WS_A" <<'PY'
import json, os, sys, time
ws = os.path.realpath(sys.argv[2]).rstrip("/")
doc = {
    "schema_version": 2,
    "active_key": "run-other-999999",
    "updated_at": int(time.time()),
    "runs": {
        "run-other-999999": {
            "run_id": "run-other-999999",
            "ws_key": ws,
            "status": "running",
            "mode": "resume",
            "workspace": sys.argv[2],
            "project_name": "ProjA",
            "session_id": "sess-parallel-B",
            "updated_at": int(time.time()),
        }
    }
}
json.dump(doc, open(sys.argv[1], "w"))
PY
CODEX_HOME="$SAME_WS_HOME" "$RUNNER" execute "$WS_A" "$PLAN_FILE" "${TMP_ROOT}/same_ws_a/last.md" >/dev/null 2>&1
SAME_WS_CHECK="$(python3 - "${SAME_WS_HOME}/antigravity-codex-status.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
runs = d.get("runs", {})
b = runs.get("run-other-999999", {})
done_entries = [v for k, v in runs.items() if k != "run-other-999999" and v.get("status") == "done"]
print(f"b_status={b.get('status')}|b_sid={b.get('session_id')}|done_count={len(done_entries)}|active_is_b={d.get('active_key') == 'run-other-999999'}")
PY
)"
assert_contains "same-workspace parallel B stays running when A finishes" "b_status=running" "$SAME_WS_CHECK"
assert_contains "same-workspace parallel B keeps its session_id" "b_sid=sess-parallel-B" "$SAME_WS_CHECK"
assert_contains "same-workspace parallel A recorded in its own run_id slot" "done_count=1" "$SAME_WS_CHECK"
assert_contains "active_key remains on still-running B in same workspace" "active_is_b=True" "$SAME_WS_CHECK"

# 13c. show-session works cleanly on threads table with name column and NO title column
NO_TITLE_HOME="${TMP_ROOT}/no_title_home"
mkdir -p "$NO_TITLE_HOME"
cp "${CODEX_HOME_1}/config.toml" "${NO_TITLE_HOME}/config.toml"
NO_TITLE_ROLLOUT="${NO_TITLE_HOME}/rollout.jsonl"
printf '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Hello without title col"}]}}\n' > "$NO_TITLE_ROLLOUT"
python3 - "${NO_TITLE_HOME}/state_5.sqlite" "$NO_TITLE_ROLLOUT" "$WS_A" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("CREATE TABLE projects (id TEXT, name TEXT)")
c.execute("CREATE TABLE project_roots (project_id TEXT, path TEXT)")
c.execute("CREATE TABLE threads (id TEXT, cwd TEXT, archived INTEGER, updated_at INTEGER, name TEXT, rollout_path TEXT)")
c.execute("INSERT INTO threads VALUES ('sid-notitle', ?, 0, 1795900000, 'Sidebar Only Name', ?)", (sys.argv[3], sys.argv[2]))
c.commit()
c.close()
PY
NO_TITLE_OUT="$(CODEX_HOME="$NO_TITLE_HOME" "$RUNNER" show-session sid-notitle --turns 5 2>&1)"
assert_contains "show-session succeeds without title column" "Title: Sidebar Only Name" "$NO_TITLE_OUT"
assert_contains "show-session reads rollout content without title column" "Hello without title col" "$NO_TITLE_OUT"

# 13d. Relative INPUT_FILE path resolves before cd into workspace
REL_PARENT="${TMP_ROOT}/rel_parent"
mkdir -p "${REL_PARENT}/ws_rel"
printf 'relative plan content\n' > "${REL_PARENT}/rel_plan.md"
set +e
REL_OUT="$(cd "$REL_PARENT" && CODEX_HOME="$CODEX_HOME_1" "$RUNNER" execute ./ws_rel ./rel_plan.md ./rel_out.md 2>&1)"
REL_RC=$?
set -e
assert_eq "relative INPUT_FILE and OUTPUT_FILE execute cleanly" "0" "$REL_RC"

# 13e. init-shared --exclude-state works inside a linked git worktree
WT_BASE="${TMP_ROOT}/wt_exclude_base"
WT_LINK="${TMP_ROOT}/wt_exclude_link"
mkdir -p "$WT_BASE"
git -C "$WT_BASE" init -q
git -C "$WT_BASE" config user.name "test"
git -C "$WT_BASE" config user.email "test@example.com"
printf 'init\n' > "${WT_BASE}/README.md"
git -C "$WT_BASE" add README.md
git -C "$WT_BASE" commit -q -m "init"
git -C "$WT_BASE" worktree add -q -b wt-exclude-branch "$WT_LINK"
CODEX_HOME="$CODEX_HOME_1" "$RUNNER" init-shared "$WT_LINK" --exclude-state >/dev/null 2>&1
set +e
git -C "$WT_LINK" check-ignore -q .agents/state.md
WT_IGN_RC=$?
set -e
assert_eq "init-shared --exclude-state makes git check-ignore succeed in linked worktree" "0" "$WT_IGN_RC"
git -C "$WT_BASE" worktree remove --force "$WT_LINK" >/dev/null 2>&1 || true

# 13f. Sidecar server refuses unauthenticated standalone HTTP by default & never leaks other workspace transcripts
if command -v node >/dev/null 2>&1; then
  set +e
  NO_SDK_OUT="$(CODEX_HOME="$SAME_WS_HOME" node "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" 2>&1)"
  NO_SDK_RC=$?
  set -e
  assert_eq "sidecar server refuses unauthenticated standalone mode without explicit opt-in" "1" "$NO_SDK_RC"
  assert_contains "sidecar server prints opt-in diagnostic" "CODEX_CONSOLE_STANDALONE=1" "$NO_SDK_OUT"
fi

echo "=== Test 14: Review file hash preservation (existing report, sibling logs, temp path) & relative workspace ==="
REV_GUARD_DIR="${TMP_ROOT}/review_guard_ws"
mkdir -p "$REV_GUARD_DIR"
REV_REPORT="${REV_GUARD_DIR}/existing_report.md"
REV_SIBLING_LOG="${REV_GUARD_DIR}/existing_report.log"
REV_SIBLING_SID="${REV_GUARD_DIR}/existing_report.session_id"
printf 'ORIGINAL USER REPORT\n' > "$REV_REPORT"
printf 'ORIGINAL USER LOG\n' > "$REV_SIBLING_LOG"
printf 'user-own-sid\n' > "$REV_SIBLING_SID"
H_REP_BEFORE="$(shasum -a 256 "$REV_REPORT" | awk '{print $1}')"
H_LOG_BEFORE="$(shasum -a 256 "$REV_SIBLING_LOG" | awk '{print $1}')"
H_SID_BEFORE="$(shasum -a 256 "$REV_SIBLING_SID" | awk '{print $1}')"

set +e
CODEX_HOME="$CODEX_HOME_1" "$RUNNER" review "$REV_GUARD_DIR" "$PLAN_FILE" "$REV_REPORT" >/dev/null 2>&1
REV_EXIST_RC=$?
set -e
assert_eq "review refuses existing output even when sibling .log/.session_id exist" "2" "$REV_EXIST_RC"
assert_eq "existing report hash unchanged" "$H_REP_BEFORE" "$(shasum -a 256 "$REV_REPORT" | awk '{print $1}')"
assert_eq "existing sibling .log hash unchanged" "$H_LOG_BEFORE" "$(shasum -a 256 "$REV_SIBLING_LOG" | awk '{print $1}')"
assert_eq "existing sibling .session_id hash unchanged" "$H_SID_BEFORE" "$(shasum -a 256 "$REV_SIBLING_SID" | awk '{print $1}')"

# Non-existent report path whose sibling .log/.session_id already exist: review succeeds without touching sibling files
REV_NEW_REPORT="${REV_GUARD_DIR}/fresh_report.md"
REV_NEW_SIB_LOG="${REV_GUARD_DIR}/fresh_report.log"
REV_NEW_SIB_SID="${REV_GUARD_DIR}/fresh_report.session_id"
printf 'DO NOT TOUCH SIBLING LOG\n' > "$REV_NEW_SIB_LOG"
printf 'DO NOT TOUCH SIBLING SID\n' > "$REV_NEW_SIB_SID"
H_NLOG_BEFORE="$(shasum -a 256 "$REV_NEW_SIB_LOG" | awk '{print $1}')"
H_NSID_BEFORE="$(shasum -a 256 "$REV_NEW_SIB_SID" | awk '{print $1}')"
CODEX_HOME="$CODEX_HOME_1" "$RUNNER" review "$REV_GUARD_DIR" "$PLAN_FILE" "$REV_NEW_REPORT" >/dev/null 2>&1
assert_eq "fresh review report created" "1" "$( [[ -f "$REV_NEW_REPORT" ]] && echo 1 || echo 0 )"
assert_eq "sibling .log untouched when review writes new report" "$H_NLOG_BEFORE" "$(shasum -a 256 "$REV_NEW_SIB_LOG" | awk '{print $1}')"
assert_eq "sibling .session_id untouched when review writes new report" "$H_NSID_BEFORE" "$(shasum -a 256 "$REV_NEW_SIB_SID" | awk '{print $1}')"

# Explicit path inside system temp dir that already exists must also be refused
REV_TMP_EXISTING="${TMP_ROOT}/explicit_tmp_existing.md"
printf 'TEMP USER FILE\n' > "$REV_TMP_EXISTING"
H_TMP_BEFORE="$(shasum -a 256 "$REV_TMP_EXISTING" | awk '{print $1}')"
set +e
CODEX_HOME="$CODEX_HOME_1" "$RUNNER" review "$REV_GUARD_DIR" "$PLAN_FILE" "$REV_TMP_EXISTING" >/dev/null 2>&1
REV_TMP_RC=$?
set -e
assert_eq "review refuses existing explicit output even inside temp dir" "2" "$REV_TMP_RC"
assert_eq "existing explicit temp file hash unchanged" "$H_TMP_BEFORE" "$(shasum -a 256 "$REV_TMP_EXISTING" | awk '{print $1}')"

# Relative WORKSPACE_DIR from parent directory must not double-append directory name in status file
REL_HOME="${TMP_ROOT}/rel_ws_home"
mkdir -p "$REL_HOME"
(cd "$TMP_ROOT" && CODEX_HOME="$REL_HOME" "$RUNNER" review "review_guard_ws" "$PLAN_FILE" >/dev/null 2>&1)
REL_WS_KEY="$(python3 -c '
import json, os, sys
d = json.load(open(sys.argv[1]))
ws = [v.get("ws_key", "") for v in d.get("runs", {}).values()]
print(ws[0] if ws else "")
' "${REL_HOME}/antigravity-codex-status.json")"
EXPECTED_REV_REAL="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$REV_GUARD_DIR")"
assert_eq "relative workspace path resolves once without duplication" "$EXPECTED_REV_REAL" "$REL_WS_KEY"

echo "=== Test 15: Sidecar首屏 privacy, unscoped empty state, stale exit zero-impact & UI race guard ==="
SIDECAR_HTML="$(cat "${REPO_ROOT}/plugin/sidecars/codex-console/index.html")"
assert_contains "sidecar UI waits for hostWorkspaceReady" "hostWorkspaceReady" "$SIDECAR_HTML"
assert_contains "sidecar UI guards against stale out-of-order responses with pollSeq" "seq !== pollSeq" "$SIDECAR_HTML"

if command -v node >/dev/null 2>&1; then
  PRIV_HOME="${TMP_ROOT}/priv_sidecar_home"
  mkdir -p "${PRIV_HOME}/sessions/2026/11/29"
  WS_PA="${TMP_ROOT}/proj_alpha"
  WS_PB="${TMP_ROOT}/proj_beta"
  mkdir -p "$WS_PA" "$WS_PB"
  cat > "${PRIV_HOME}/sessions/2026/11/29/rollout-2026-11-29T10-00-00-sess-alpha.jsonl" <<'EOF'
{"timestamp":"2026-11-29T10:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"ALPHA SECRET PROMPT"}]}}
{"timestamp":"2026-11-29T10:00:02Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ALPHA SECRET REPLY"}]}}
EOF
  cat > "${PRIV_HOME}/sessions/2026/11/29/rollout-2026-11-29T10-00-05-sess-beta.jsonl" <<'EOF'
{"timestamp":"2026-11-29T10:00:06Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"BETA SECRET PROMPT"}]}}
{"timestamp":"2026-11-29T10:00:07Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"BETA SECRET REPLY"}]}}
EOF
  CODEX_HOME="$PRIV_HOME" "$RUNNER" set-status --status ready --workspace "$WS_PA" --project "Alpha" --session "sess-alpha" >/dev/null 2>&1
  CODEX_HOME="$PRIV_HOME" "$RUNNER" set-status --status ready --workspace "$WS_PB" --project "Beta" --session "sess-beta" >/dev/null 2>&1

  TEST_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
  CODEX_HOME="$PRIV_HOME" CODEX_CONSOLE_STANDALONE=1 PORT="$TEST_PORT" \
    node "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" >/dev/null 2>&1 &
  SC_PID=$!
  for _ in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${TEST_PORT}/healthz" >/dev/null 2>&1; then break; fi
    sleep 0.1
  done

  UNSCOPED_JSON="$(curl -fsS "http://127.0.0.1:${TEST_PORT}/api/status")"
  UNSCOPED_CHECK="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
tr = d.get("transcript") or {}
print(d.get("matchScope"), d.get("state") is None, len(tr.get("items") or []) == 0, "SECRET" in sys.argv[1])
' "$UNSCOPED_JSON")"
  assert_eq "unscoped /api/status returns empty state with zero transcript leak" "unscoped True True False" "$UNSCOPED_CHECK"

  UNMATCHED_JSON="$(curl -fsS "http://127.0.0.1:${TEST_PORT}/api/status?workspace=/nonexistent/other/repo")"
  UNMATCHED_CHECK="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
tr = d.get("transcript") or {}
print(d.get("matchScope"), d.get("state") is None, len(tr.get("items") or []) == 0, "SECRET" in sys.argv[1])
' "$UNMATCHED_JSON")"
  assert_eq "unmatched workspace /api/status returns empty state with zero transcript leak" "unmatched True True False" "$UNMATCHED_CHECK"

  MATCH_A_JSON="$(curl -fsS "http://127.0.0.1:${TEST_PORT}/api/status?workspace=${WS_PA}")"
  assert_contains "matched workspace A returns Alpha transcript" "ALPHA SECRET REPLY" "$MATCH_A_JSON"
  assert_not_contains "matched workspace A never leaks Beta transcript" "BETA SECRET" "$MATCH_A_JSON"

  STALE_EXIT_HTTP="$(curl -s -o /dev/null -w "%{http_code}" -X POST "http://127.0.0.1:${TEST_PORT}/api/exit?key=stale-evicted-key")"
  assert_eq "stale /api/exit returns 404" "404" "$STALE_EXIT_HTTP"

  STALE_AFTER="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
sts = sorted(v.get("status") for v in d.get("runs", {}).values())
print(",".join(sts))
' "${PRIV_HOME}/antigravity-codex-status.json")"
  assert_eq "stale /api/exit leaves all other tasks untouched (ready,ready)" "ready,ready" "$STALE_AFTER"

  kill "$SC_PID" >/dev/null 2>&1 || true
  wait "$SC_PID" >/dev/null 2>&1 || true
fi

echo "=== Test 16: Same-repo dual-session binding, isolated exit & interleaved execution ==="
DUAL_HOME="${TMP_ROOT}/dual_sess_home"
DUAL_WS="${TMP_ROOT}/dual_sess_ws"
mkdir -p "$DUAL_HOME" "$DUAL_WS"
CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status ready --workspace "$DUAL_WS" --project "DualRepo" --session "sess-A" --session-title "Session A" >/dev/null 2>&1
CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status ready --workspace "$DUAL_WS" --project "DualRepo" --session "sess-B" --session-title "Session B" >/dev/null 2>&1

DUAL_READY_CHECK="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
by_sid = {v.get("session_id"): v.get("status") for v in d.get("runs", {}).values()}
print(by_sid.get("sess-A"), by_sid.get("sess-B"))
' "${DUAL_HOME}/antigravity-codex-status.json")"
assert_eq "same-repo dual set-status preserves both sess-A and sess-B bindings" "ready ready" "$DUAL_READY_CHECK"

# Exit only sess-A; sess-B must stay ready
CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status exited --workspace "$DUAL_WS" --session "sess-A" >/dev/null 2>&1
DUAL_EXIT_A_CHECK="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
by_sid = {v.get("session_id"): v.get("status") for v in d.get("runs", {}).values()}
print(by_sid.get("sess-A"), by_sid.get("sess-B"))
' "${DUAL_HOME}/antigravity-codex-status.json")"
assert_eq "exiting sess-A leaves sess-B intact in same repo" "exited ready" "$DUAL_EXIT_A_CHECK"

# Stale session exit must return exit 3 and NOT affect sess-B
set +e
CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status exited --workspace "$DUAL_WS" --session "sess-NONEXISTENT" >/dev/null 2>&1
STALE_SESS_RC=$?
set -e
assert_eq "exiting nonexistent session returns exit 3" "3" "$STALE_SESS_RC"
DUAL_STALE_CHECK="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
by_sid = {v.get("session_id"): v.get("status") for v in d.get("runs", {}).values()}
print(by_sid.get("sess-A"), by_sid.get("sess-B"))
' "${DUAL_HOME}/antigravity-codex-status.json")"
assert_eq "exiting nonexistent session leaves sess-B untouched" "exited ready" "$DUAL_STALE_CHECK"

# Running task exit must return exit 4 and NOT mark it exited
CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status running --run-id "conv-running-1" --workspace "$DUAL_WS" --project "DualRepo" >/dev/null 2>&1
set +e
CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status exited --run-id "conv-running-1" --workspace "$DUAL_WS" >/dev/null 2>&1
RUNNING_EXIT_RC=$?
set -e
assert_eq "exiting still-running task returns exit 4" "4" "$RUNNING_EXIT_RC"

# Two chats in same repo sharing the EXACT same Codex session_id: exiting conv-share-A must NOT touch conv-share-B
CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status ready --run-id "conv-share-A" --workspace "$DUAL_WS" --project "DualRepo" --session "shared-sid-1" >/dev/null 2>&1
CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status ready --run-id "conv-share-B" --workspace "$DUAL_WS" --project "DualRepo" --session "shared-sid-1" >/dev/null 2>&1
CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status exited --run-id "conv-share-A" --workspace "$DUAL_WS" --session "shared-sid-1" >/dev/null 2>&1
DUAL_SHARED_CHECK="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
runs = d.get("runs", {})
print(runs.get("conv-share-A", {}).get("status"), runs.get("conv-share-B", {}).get("status"))
' "${DUAL_HOME}/antigravity-codex-status.json")"
assert_eq "exiting conv-share-A leaves conv-share-B ready even when sharing same session_id" "exited ready" "$DUAL_SHARED_CHECK"

# Two brand-new conversations without Codex session_id stay isolated via stable --run-id
CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status ready --run-id "conv-new-1" --workspace "$DUAL_WS" --project "DualRepo" >/dev/null 2>&1
CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status ready --run-id "conv-new-2" --workspace "$DUAL_WS" --project "DualRepo" >/dev/null 2>&1
CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status exited --run-id "conv-new-1" --workspace "$DUAL_WS" >/dev/null 2>&1
DUAL_NEW_CHECK="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
runs = d.get("runs", {})
print(runs.get("conv-new-1", {}).get("status"), runs.get("conv-new-2", {}).get("status"))
' "${DUAL_HOME}/antigravity-codex-status.json")"
assert_eq "exiting new conversation conv-new-1 leaves conv-new-2 ready in same repo" "exited ready" "$DUAL_NEW_CHECK"

# Sidecar conv scoping: chat A opening sidecar when chat B is newer in same repo still selects & exits conv-A only
if command -v node >/dev/null 2>&1; then
  CONV_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
  CODEX_HOME="$DUAL_HOME" CODEX_CONSOLE_STANDALONE=1 PORT="$CONV_PORT" \
    node "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" >/dev/null 2>&1 &
  CONV_SC_PID=$!
  for _ in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${CONV_PORT}/healthz" >/dev/null 2>&1; then break; fi
    sleep 0.1
  done
  CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status ready --run-id "conv-chat-A" --workspace "$DUAL_WS" --project "DualRepo" --session "sid-A" >/dev/null 2>&1
  sleep 1
  CODEX_HOME="$DUAL_HOME" "$RUNNER" set-status --status ready --run-id "conv-chat-B" --workspace "$DUAL_WS" --project "DualRepo" --session "sid-B" >/dev/null 2>&1
  CONV_A_SEL="$(curl -fsS "http://127.0.0.1:${CONV_PORT}/api/status?workspace=${DUAL_WS}&conv=conv-chat-A" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("selectedKey"))')"
  assert_eq "sidecar with conv=conv-chat-A selects conv-chat-A even when conv-chat-B is newer" "conv-chat-A" "$CONV_A_SEL"
  CONV_CROSS_WS_SEL="$(curl -fsS "http://127.0.0.1:${CONV_PORT}/api/status?workspace=/other/host/workspace&conv=conv-chat-A" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("selectedKey"))')"
  assert_eq "sidecar honors exact conv-chat-A even when host workspace differs from chosen Codex project" "conv-chat-A" "$CONV_CROSS_WS_SEL"
  curl -fsS -X POST "http://127.0.0.1:${CONV_PORT}/api/exit?key=${CONV_A_SEL}" >/dev/null 2>&1
  CONV_AB_AFTER="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
r = d.get("runs", {})
print(r.get("conv-chat-A", {}).get("status"), r.get("conv-chat-B", {}).get("status"))
' "${DUAL_HOME}/antigravity-codex-status.json")"
  assert_eq "exiting conv-chat-A via sidecar leaves newer conv-chat-B ready" "exited ready" "$CONV_AB_AFTER"
  kill "$CONV_SC_PID" >/dev/null 2>&1 || true
  wait "$CONV_SC_PID" >/dev/null 2>&1 || true
fi

echo "=== Test 17: Sidecar frontend event-order behavioral tests (switch-before-init, late init after timeout, exit rejection) ==="
if command -v node >/dev/null 2>&1; then
  UI_BEHAVIOR_OUT="$(node - "${REPO_ROOT}/plugin/sidecars/codex-console/index.html" <<'NODE'
const fs = require("fs");
const vm = require("vm");

const html = fs.readFileSync(process.argv[2], "utf8");
const m = html.match(/<script>([\s\S]*?)<\/script>/);
if (!m) { console.error("no script tag"); process.exit(1); }
const scriptCode = m[1];

function makeHarness({ exitResponse }) {
  const els = new Map();
  function getEl(id) {
    if (!els.has(id)) {
      const listeners = {};
      els.set(id, {
        id,
        style: {},
        textContent: "",
        innerHTML: "",
        className: "",
        disabled: false,
        scrollHeight: 0,
        scrollTop: 0,
        clientHeight: 100,
        addEventListener(ev, fn) { (listeners[ev] = listeners[ev] || []).push(fn); },
        async dispatchClick() {
          for (const fn of (listeners.click || [])) await fn({ currentTarget: this, target: this });
        },
        closest() { return null; }
      });
    }
    return els.get(id);
  }

  let resolveInitWs = null;
  let onWsChangeCb = null;
  const fetchedUrls = [];
  const sentMessages = [];
  const timers = [];

  const sandbox = {
    console: { log() {}, error() {} },
    encodeURIComponent,
    Date,
    Math,
    Array,
    String,
    Object,
    JSON,
    Promise,
    setTimeout(fn, ms) { const t = { fn, ms, cleared: false }; timers.push(t); return t; },
    clearTimeout(t) { if (t) t.cleared = true; },
    setInterval() { return 0; },
    navigator: { clipboard: { async writeText() {} } },
    document: { getElementById: getEl },
    window: {
      sidecar: {
        conversationId: "conv-test",
        getWorkspaceUris() { return new Promise((res) => { resolveInitWs = res; }); },
        onWorkspaceChange(cb) { onWsChangeCb = cb; },
        agent: { async sendMessage(msg) { sentMessages.push(msg); } },
        async fetch(url, opts) {
          fetchedUrls.push({ url, method: (opts && opts.method) || "GET" });
          if (url.startsWith("/api/exit")) {
            return exitResponse;
          }
          return {
            ok: true,
            async json() {
              return {
                defaults: {},
                state: { status: "ready", workspace: "/ws/B", project_name: "B" },
                selectedKey: "key-B",
                matchScope: "workspace",
                workspaces: [],
                auth: { loggedIn: true },
                transcript: { items: [], total: 0 }
              };
            }
          };
        }
      }
    }
  };
  vm.createContext(sandbox);
  vm.runInContext(scriptCode, sandbox);
  return {
    getEl,
    fetchedUrls,
    sentMessages,
    timers,
    triggerWsChange: (uris) => onWsChangeCb(uris),
    resolveInit: (uris) => resolveInitWs(uris),
    fireFallbackTimer: () => { for (const t of timers) { if (!t.cleared && t.ms === 1500) t.fn(); } }
  };
}

(async () => {
  // Case 1: onWorkspaceChange(B) arrives before late getWorkspaceUris() -> A
  const h1 = makeHarness({ exitResponse: { ok: true, async json() { return { ok: true }; } } });
  const initialCount = h1.fetchedUrls.length;
  h1.triggerWsChange(["file:///ws/B"]);
  await new Promise((r) => setImmediate(r));
  h1.resolveInit(["file:///ws/A"]);
  await new Promise((r) => setImmediate(r));
  const urls1 = h1.fetchedUrls.map((x) => x.url);
  const leakedA = urls1.some((u) => u.includes("ws%2FA"));

  // Case 2: 1.5s timeout fires first (empty scope), then late getWorkspaceUris() -> A arrives with no switch
  const h2 = makeHarness({ exitResponse: { ok: true, async json() { return { ok: true }; } } });
  h2.fireFallbackTimer();
  await new Promise((r) => setImmediate(r));
  h2.resolveInit(["file:///ws/A"]);
  await new Promise((r) => setImmediate(r));
  const urls2 = h2.fetchedUrls.map((x) => x.url);
  const acceptedLateA = urls2.some((u) => u.includes("ws%2FA"));

  // Case 3: exitBtn receives 404 rejection -> must NOT switch to exitedView or send chat message
  const h3 = makeHarness({ exitResponse: { ok: false, status: 404, async json() { return { ok: false, notFound: true }; } } });
  h3.triggerWsChange(["file:///ws/B"]);
  await new Promise((r) => setImmediate(r));
  h3.getEl("exitedView").style.display = "none";
  h3.getEl("activeView").style.display = "flex";
  await h3.getEl("exitBtn").dispatchClick();
  const stayedActive = h3.getEl("exitedView").style.display === "none" && h3.sentMessages.length === 0;

  // Case 4: Switching A -> B while B response is pending clears A content immediately
  let releaseBFetch = null;
  let releaseAExit = null;
  const h4 = (() => {
    const els = new Map();
    function getEl(id) {
      if (!els.has(id)) {
        const listeners = {};
        els.set(id, {
          id, style: {}, textContent: "", innerHTML: "", className: "", disabled: false,
          scrollHeight: 0, scrollTop: 0, clientHeight: 100,
          addEventListener(ev, fn) { (listeners[ev] = listeners[ev] || []).push(fn); },
          dispatchClick() { return Promise.all((listeners.click || []).map((fn) => fn({ currentTarget: this, target: this }))); },
          closest() { return null; }
        });
      }
      return els.get(id);
    }
    let onWsChangeCb = null;
    const sentMessages = [];
    const sandbox = {
      console: { log() {}, error() {} },
      encodeURIComponent, Date, Math, Array, String, Object, JSON, Promise,
      setTimeout() { return 0; }, clearTimeout() {}, setInterval() { return 0; },
      navigator: { clipboard: { async writeText() {} } },
      document: { getElementById: getEl },
      window: {
        sidecar: {
          conversationId: "chat-A",
          getWorkspaceUris() { return Promise.resolve(["file:///ws/A"]); },
          onWorkspaceChange(cb) { onWsChangeCb = cb; },
          agent: { async sendMessage(msg) { sentMessages.push(msg); } },
          fetch(url) {
            if (url.startsWith("/api/exit")) {
              return new Promise((res) => { releaseAExit = () => res({ ok: true, async json() { return { ok: true }; } }); });
            }
            if (url.includes("ws%2FB")) {
              return new Promise((res) => {
                releaseBFetch = () => res({
                  ok: true,
                  async json() {
                    return {
                      defaults: {},
                      state: { status: "ready", workspace: "/ws/B", project_name: "B" },
                      selectedKey: "conv-chat-B",
                      matchScope: "workspace",
                      workspaces: [],
                      auth: { loggedIn: true },
                      transcript: { items: [{ id: "b1", role: "assistant", text: "B_ONLY_TEXT" }], total: 1 }
                    };
                  }
                });
              });
            }
            return Promise.resolve({
              ok: true,
              async json() {
                return {
                  defaults: {},
                  state: { status: "ready", workspace: "/ws/A", project_name: "A" },
                  selectedKey: "conv-chat-A",
                  matchScope: "workspace",
                  workspaces: [],
                  auth: { loggedIn: true },
                  transcript: { items: [{ id: "a1", role: "assistant", text: "A_SECRET_TEXT" }], total: 1 }
                };
              }
            });
          }
        }
      }
    };
    vm.createContext(sandbox);
    vm.runInContext(scriptCode, sandbox);
    return { getEl, sentMessages, triggerWsChange: (u) => onWsChangeCb(u) };
  })();
  await new Promise((r) => setImmediate(r));
  await new Promise((r) => setImmediate(r));
  // Click exit on A (in-flight), then immediately switch to B while B fetch is still pending
  const exitPromise = h4.getEl("exitBtn").dispatchClick();
  h4.triggerWsChange(["file:///ws/B"]);
  const clearedWhileLoadingB = h4.getEl("feed").innerHTML === "" && h4.getEl("activeView").style.display === "none";
  // Let B finish rendering, then release late exit receipt from A
  releaseBFetch();
  await new Promise((r) => setImmediate(r));
  await new Promise((r) => setImmediate(r));
  releaseAExit();
  await exitPromise;
  const bProtectedFromLateAExit = h4.getEl("activeView").style.display === "flex" && h4.getEl("exitedView").style.display === "none" && h4.sentMessages.length === 0;

  console.log([initialCount === 0, !leakedA, acceptedLateA, stayedActive, clearedWhileLoadingB, bProtectedFromLateAExit].join(" "));
})();
NODE
  )"
  assert_eq "frontend handles all 6 race/privacy/exit invariants" "true true true true true true" "$UI_BEHAVIOR_OUT"
  assert_not_contains "Sidecar UI no longer exposes cross-project task switcher" "otherTasksBox" "$SIDECAR_HTML"
fi

echo "=== Test 18: Full Skill flow (new chat execute -> resume with --conv-id; active A blocked, idle shared-history B exits cleanly) ==="
SKILL_TPL_CONTENT="$(cat "${REPO_ROOT}/plugin/skills/codex/SKILL.md")"
assert_contains "SKILL.md execute example includes --conv-id" 'run-codex.sh execute /absolute/path/to/workspace /absolute/path/to/implementation_plan.md /absolute/path/to/artifact_dir/scratch/codex_last_message.md --conv-id' "$SKILL_TPL_CONTENT"
assert_contains "SKILL.md resume example includes --conv-id" 'run-codex.sh resume /absolute/path/to/workspace /absolute/path/to/artifact_dir/scratch/codex_fix_instructions.md /absolute/path/to/artifact_dir/scratch/codex_last_message.md --conv-id' "$SKILL_TPL_CONTENT"

LIVE_HOME="${TMP_ROOT}/live_resume_home"
LIVE_WS="${TMP_ROOT}/live_resume_ws"
LIVE_OUT="${TMP_ROOT}/live_resume_last.md"
mkdir -p "$LIVE_HOME" "$LIVE_WS"
cp "${CODEX_HOME_1}/config.toml" "${LIVE_HOME}/config.toml"

# 1) New chat A binds without session_id, runs first execute with --conv-id -> backfills live-sid-A
CODEX_HOME="$LIVE_HOME" "$RUNNER" set-status --status ready --run-id "conv-live-A" --workspace "$LIVE_WS" --project "LiveRepo" >/dev/null 2>&1
MOCK_SESSION_ID="live-sid-A" CODEX_HOME="$LIVE_HOME" \
  "$RUNNER" execute "$LIVE_WS" "$PLAN_FILE" "$LIVE_OUT" --conv-id "conv-live-A" >/dev/null 2>&1
BACKFILLED_SID="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("runs",{}).get("conv-live-A",{}).get("session_id",""))' "${LIVE_HOME}/antigravity-codex-status.json")"
assert_eq "first execute with --conv-id backfills session_id onto conv-live-A binding" "live-sid-A" "$BACKFILLED_SID"

SYNC_HOME="${TMP_ROOT}/sync-home"
SYNC_FILE="$SYNC_HOME/antigravity-codex-status.json"
SYNC_OUT="${TMP_ROOT}/sync.md"
mkdir -p "$SYNC_HOME"
cat >"$SYNC_FILE" <<JSON
{"schema_version":2,"active_key":"run-dead","runs":{
  "conv-sync":{"binding_id":"b1","status":"ready","session_id":"original","session_title":"旧标题","updated_at":1},
  "run-other":{"conv_id":"conv-sync","binding_id":"b2","started_at":4102444800,"status":"done"},
  "run-dead":{"status":"running","runner_pid":2147483647},
  "run-stopping":{"status":"stopping","runner_pid":2147483647}
}}
JSON
MOCK_SESSION_ID="sync-execute" CODEX_HOME="$SYNC_HOME" "$RUNNER" execute "$LIVE_WS" "$PLAN_FILE" "$SYNC_OUT" --conv-id conv-sync >/dev/null
SYNC_CHECK="$(python3 - "$SYNC_FILE" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
r = d["runs"]
c = r["conv-sync"]
print(c["session_id"], repr(c["session_title"]), r[d["active_key"]]["status"])
for k in ("run-dead", "run-stopping"):
    v = r[k]
    print(v["status"], v["runner_pid"], v.get("finished_at", 0) > 0 and v["finished_at"] == v["updated_at"])
PY
)"
assert_eq "同绑定 execute 重置标题，隔离其他绑定并收割死亡进程" "sync-execute '' done
cancelled None True
cancelled None True" "$SYNC_CHECK"
MOCK_SESSION_ID="sync-fork" CODEX_HOME="$SYNC_HOME" "$RUNNER" fork "$LIVE_WS" "$PLAN_FILE" "$SYNC_OUT" --session sync-execute --conv-id conv-sync >/dev/null
SYNC_SID="$(python3 - "$SYNC_FILE" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(d["runs"]["conv-sync"]["session_id"])
# 将未来启动的子运行改为同绑定，模拟旧运行延迟落盘。
d["runs"]["run-other"]["binding_id"] = "b1"
json.dump(d, open(sys.argv[1], "w"))
PY
)"
assert_eq "同绑定 fork 写入新线程" "sync-fork" "$SYNC_SID"
MOCK_SESSION_ID="sync-late" CODEX_HOME="$SYNC_HOME" "$RUNNER" execute "$LIVE_WS" "$PLAN_FILE" "$SYNC_OUT" --conv-id conv-sync >/dev/null
assert_eq "晚结束的旧运行不覆盖新线程" "sync-fork" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runs"]["conv-sync"]["session_id"])' "$SYNC_FILE")"
python3 - "$SYNC_FILE" "$LIVE_WS" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1]))
d["runs"]["conv-sync"].update(binding_id="", ws_key=os.path.realpath(sys.argv[2]))
json.dump(d, open(sys.argv[1], "w"))
PY
MOCK_SESSION_ID="sync-legacy" CODEX_HOME="$SYNC_HOME" "$RUNNER" execute "$LIVE_WS" "$PLAN_FILE" "$SYNC_OUT" --conv-id conv-sync >/dev/null
assert_eq "无绑定 ID 时同工作区的新运行可切换线程" "sync-legacy" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["runs"]["conv-sync"]["session_id"])' "$SYNC_FILE")"

# 2) Sibling idle chat B shares the exact same Codex history live-sid-A in the same repo
CODEX_HOME="$LIVE_HOME" "$RUNNER" set-status --status ready --run-id "conv-live-B" --workspace "$LIVE_WS" --project "LiveRepo" --session "live-sid-A" >/dev/null 2>&1

# 3) Chat A resumes via the same output file + --conv-id while sleeping
MOCK_SLEEP=2 MOCK_SESSION_ID="live-sid-A" CODEX_HOME="$LIVE_HOME" \
  "$RUNNER" resume "$LIVE_WS" "$PLAN_FILE" "$LIVE_OUT" --conv-id "conv-live-A" >/dev/null 2>&1 &
LIVE_PID=$!

# Wait until the live run entry appears as running
for _ in $(seq 1 30); do
  IS_LIVE_RUNNING="$(python3 -c '
import json, os, sys
p = sys.argv[1]
if not os.path.isfile(p):
    print("0"); raise SystemExit(0)
d = json.load(open(p))
print("1" if any(v.get("status") == "running" and v.get("conv_id") == "conv-live-A" for v in d.get("runs", {}).values()) else "0")
' "${LIVE_HOME}/antigravity-codex-status.json")"
  if [[ "$IS_LIVE_RUNNING" == "1" ]]; then break; fi
  sleep 0.1
done

set +e
CODEX_HOME="$LIVE_HOME" "$RUNNER" set-status --status exited --run-id "conv-live-A" --workspace "$LIVE_WS" >/dev/null 2>&1
LIVE_EXIT_RC=$?
set -e
assert_eq "CLI set-status exited returns 4 while live resume for conv-live-A is running" "4" "$LIVE_EXIT_RC"

# Idle sibling chat B sharing the same session_id MUST still be able to exit cleanly
CODEX_HOME="$LIVE_HOME" "$RUNNER" set-status --status exited --run-id "conv-live-B" --workspace "$LIVE_WS" >/dev/null 2>&1
LIVE_B_EXIT_RC=$?
assert_eq "idle shared-history conv-live-B can exit cleanly while conv-live-A is running" "0" "$LIVE_B_EXIT_RC"

if command -v node >/dev/null 2>&1; then
  LIVE_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
  CODEX_HOME="$LIVE_HOME" CODEX_CONSOLE_STANDALONE=1 PORT="$LIVE_PORT" \
    node "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" >/dev/null 2>&1 &
  LIVE_SC_PID=$!
  for _ in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${LIVE_PORT}/healthz" >/dev/null 2>&1; then break; fi
    sleep 0.05
  done
  LIVE_HTTP_CODE="$(curl -s -o /dev/null -w "%{http_code}" -X POST "http://127.0.0.1:${LIVE_PORT}/api/exit?key=conv-live-A")"
  assert_eq "Sidecar POST /api/exit returns 409 while live resume for conv-live-A is running" "409" "$LIVE_HTTP_CODE"
  kill "$LIVE_SC_PID" >/dev/null 2>&1 || true
  wait "$LIVE_SC_PID" >/dev/null 2>&1 || true
fi

wait "$LIVE_PID" || true
CODEX_HOME="$LIVE_HOME" "$RUNNER" set-status --status exited --run-id "conv-live-A" --workspace "$LIVE_WS" >/dev/null 2>&1
LIVE_AFTER_RC=$?
assert_eq "CLI set-status exited succeeds after live resume finishes" "0" "$LIVE_AFTER_RC"

echo "=== Test 19: Context-Only Antigravity handoff mode (hard CLI block, zero calls, re-enable & UI count) ==="
RULES_TPL_CONTENT="$(cat "${REPO_ROOT}/plugin/rules/AGENTS.md")"
assert_contains "rules/AGENTS.md includes Context-Only Antigravity option" "仅用 Antigravity" "$RULES_TPL_CONTENT"
assert_contains "SKILL.md includes Context-Only Antigravity option" "仅用 Antigravity" "$SKILL_TPL_CONTENT"
assert_contains "SKILL.md records antigravity-only model marker" '--model "antigravity-only"' "$SKILL_TPL_CONTENT"
assert_contains "SKILL.md enforces single set-status write in Phase 0" "严禁再执行第二次通用" "$SKILL_TPL_CONTENT"
assert_contains "Sidecar UI recognizes antigravity-only mode" 'antigravity-only' "$SIDECAR_HTML"

CODEX_HOME="$LIVE_HOME" "$RUNNER" set-status --status ready --run-id "conv-agy-only" --workspace "$LIVE_WS" --project "LiveRepo" --session "live-sid-A" --model "antigravity-only" >/dev/null 2>&1
AGY_MODEL="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("runs",{}).get("conv-agy-only",{}).get("model",""))' "${LIVE_HOME}/antigravity-codex-status.json")"
assert_eq "set-status stores antigravity-only model marker cleanly" "antigravity-only" "$AGY_MODEL"

# Verify runner hard-blocks execute & review with exit 5 and ZERO mock CLI invocations
: > "$ARGS_LOG"
set +e
CODEX_HOME="$LIVE_HOME" "$RUNNER" execute "$LIVE_WS" "$PLAN_FILE" --conv-id "conv-agy-only" >/dev/null 2>&1
AGY_EXEC_RC=$?
CODEX_HOME="$LIVE_HOME" "$RUNNER" review "$LIVE_WS" "$PLAN_FILE" --conv-id "conv-agy-only" >/dev/null 2>&1
AGY_REV_RC=$?
set -e
AGY_CLI_CALLS="$(wc -l < "$ARGS_LOG" | tr -d ' ')"
assert_eq "execute is hard-blocked (exit 5) when conversation is antigravity-only" "5" "$AGY_EXEC_RC"
assert_eq "review is hard-blocked (exit 5) when conversation is antigravity-only" "5" "$AGY_REV_RC"
assert_eq "zero Codex CLI invocations occurred while locked to antigravity-only" "0" "$AGY_CLI_CALLS"

# Switching back to a Codex model re-enables Codex CLI execution
CODEX_HOME="$LIVE_HOME" "$RUNNER" set-status --status ready --run-id "conv-agy-only" --workspace "$LIVE_WS" --project "LiveRepo" --session "live-sid-A" --model "gpt-6.2-sol" >/dev/null 2>&1
CODEX_HOME="$LIVE_HOME" "$RUNNER" execute "$LIVE_WS" "$PLAN_FILE" --conv-id "conv-agy-only" >/dev/null 2>&1
assert_eq "execute succeeds after switching back from antigravity-only to Codex model" "0" "$?"
AGY_CLI_CALLS_AFTER="$(wc -l < "$ARGS_LOG" | tr -d ' ')"
assert_eq "Codex CLI invoked once after switching back to collaboration" "1" "$AGY_CLI_CALLS_AFTER"

CODEX_HOME="$LIVE_HOME" "$RUNNER" set-status --status exited --run-id "conv-agy-only" --workspace "$LIVE_WS" >/dev/null 2>&1
assert_eq "exiting antigravity-only binding succeeds cleanly" "0" "$?"

# Sidecar UI counts only user/assistant messages (ignoring tool events) and caps at 15 turns
if command -v node >/dev/null 2>&1; then
  AGY_UI_OUT="$(node - "${REPO_ROOT}/plugin/sidecars/codex-console/index.html" <<'NODE'
const fs = require("fs");
const vm = require("vm");
const html = fs.readFileSync(process.argv[2], "utf8");
const scriptCode = html.match(/<script>([\s\S]*?)<\/script>/)[1];

async function renderModePill(items) {
  const els = new Map();
  function getEl(id) {
    if (!els.has(id)) {
      els.set(id, {
        id, style: {}, textContent: "", innerHTML: "", className: "", disabled: false,
        scrollHeight: 0, scrollTop: 0, clientHeight: 100,
        addEventListener() {}, closest() { return null; }
      });
    }
    return els.get(id);
  }
  const sandbox = {
    console: { log() {}, error() {} },
    encodeURIComponent, Date, Math, Array, String, Object, JSON, Promise,
    setTimeout() { return 0; }, clearTimeout() {}, setInterval() { return 0; },
    navigator: { clipboard: { async writeText() {} } },
    document: { getElementById: getEl },
    window: {
      sidecar: {
        conversationId: "agy-ui-test",
        getWorkspaceUris() { return Promise.resolve(["file:///ws/agy"]); },
        onWorkspaceChange() {},
        async fetch() {
          return {
            ok: true,
            async json() {
              return {
                defaults: {},
                state: { status: "ready", workspace: "/ws/agy", project_name: "Agy", session_id: "sid-1", model: "antigravity-only" },
                selectedKey: "conv-agy-ui-test",
                matchScope: "workspace",
                workspaces: [],
                auth: { loggedIn: true },
                transcript: { items, total: items.length }
              };
            }
          };
        }
      }
    }
  };
  vm.createContext(sandbox);
  vm.runInContext(scriptCode, sandbox);
  await new Promise((r) => setImmediate(r));
  await new Promise((r) => setImmediate(r));
  return getEl("modePill").innerHTML;
}

(async () => {
  const toolOnlyHtml = await renderModePill([{ id: "t1", kind: "command", cmd: "ls -la" }]);
  const twoMsgHtml = await renderModePill([
    { id: "m1", kind: "user", text: "hi" },
    { id: "m2", kind: "assistant", text: "hello" }
  ]);
  const thirtyItems = Array.from({ length: 30 }, (_, i) => ({ id: "m" + i, kind: i % 2 === 0 ? "user" : "assistant", text: "msg " + i }));
  const thirtyMsgHtml = await renderModePill(thirtyItems);
  console.log([
    toolOnlyHtml.includes("未导入历史"),
    twoMsgHtml.includes("已导入 2 条历史"),
    thirtyMsgHtml.includes("已导入 15 条历史")
  ].join(" "));
})();
NODE
  )"
  assert_eq "Sidecar UI shows 未导入历史 for tool-only, 2 for 2 msgs, and 15 for 30 msgs" "true true true" "$AGY_UI_OUT"
fi

# One-shot show-session --sync-run-id syncs console status without a second set-status call
ONESHOT_HOME="${TMP_ROOT}/oneshot_show_home"
mkdir -p "$ONESHOT_HOME"
ONESHOT_ROLLOUT="${ONESHOT_HOME}/rollout.jsonl"
printf '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"ONESHOT_HELLO"}]}}\n' > "$ONESHOT_ROLLOUT"
python3 - "${ONESHOT_HOME}/state_5.sqlite" "$ONESHOT_ROLLOUT" "$LIVE_WS" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, cwd TEXT, name TEXT, title TEXT, model TEXT)")
c.execute("INSERT INTO threads VALUES (?, ?, ?, ?, ?, ?)", ("sid-oneshot-1", sys.argv[2], sys.argv[3], "Friendly Sidebar Name", "Raw Title", "gpt-6.2-sol"))
c.commit(); c.close()
PY
CODEX_HOME="$ONESHOT_HOME" "$RUNNER" show-session "sid-oneshot-1" --turns 5 --sync-run-id "conv-oneshot-1" --model "antigravity-only" >/dev/null 2>&1
ONESHOT_CHECK="$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
v = d.get("runs", {}).get("conv-oneshot-1", {})
print(v.get("status"), v.get("session_id"), v.get("model"), v.get("session_title"))
' "${ONESHOT_HOME}/antigravity-codex-status.json")"
assert_eq "show-session --sync-run-id writes ready status in one command" "ready sid-oneshot-1 antigravity-only Friendly Sidebar Name" "$ONESHOT_CHECK"

# Verify extractQueryParams handles Antigravity sidecar_sdk flat data objects { workspace, key, conv }
if command -v node >/dev/null 2>&1; then
  SDK_FLAT_OUT="$(node - "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" <<'NODE'
const fs = require("fs");
const src = fs.readFileSync(process.argv[2], "utf8");
const m = src.match(/function extractQueryParams\(req\) \{[\s\S]*?\n\}/);
const fn = new Function("URL", m[0] + "; return extractQueryParams;")(URL);
const r1 = fn({ workspace: "file:///ws/a", conv: "conv-123", key: "k-1" });
const r2 = fn({ url: "/api/status?workspace=file%3A%2F%2F%2Fws%2Fb&conv=conv-456" });
console.log(r1.workspace, r1.conv, r1.key, r2.workspace, r2.conv);
NODE
  )"
  assert_eq "extractQueryParams parses both sidecar_sdk flat object and HTTP req.url" "file:///ws/a conv-123 k-1 file:///ws/b conv-456" "$SDK_FLAT_OUT"
fi

# Verify list-sessions pagination (--limit / --offset + more footer) and __more__ in sync-options
PAGE_HOME="${TMP_ROOT}/page_sessions_home"
PAGE_WS="${TMP_ROOT}/page_ws"
mkdir -p "$PAGE_HOME" "$PAGE_WS"
python3 - "${PAGE_HOME}/state_5.sqlite" "$PAGE_WS" <<'PY'
import os, sqlite3, sys
db_path, ws = sys.argv[1], os.path.realpath(sys.argv[2])
c = sqlite3.connect(db_path)
c.execute("CREATE TABLE projects (id TEXT PRIMARY KEY, name TEXT, position INTEGER)")
c.execute("CREATE TABLE project_roots (project_id TEXT, path TEXT, position INTEGER)")
c.execute("CREATE TABLE threads (id TEXT PRIMARY KEY, cwd TEXT, archived INTEGER, updated_at INTEGER, name TEXT, title TEXT, preview TEXT, model TEXT)")
c.execute("INSERT INTO projects VALUES ('p1', 'PaginatedProj', 0)")
c.execute("INSERT INTO project_roots VALUES ('p1', ?, 0)", (ws,))
for i in range(1, 11):
    c.execute("INSERT INTO threads VALUES (?, ?, 0, ?, ?, '', '', 'gpt-6.1-sol')", (f"sid-{i:02d}", ws, 1700000000 + i * 60, f"Session {i:02d}"))
c.execute("INSERT INTO threads VALUES ('sid-outside-1', '/tmp/unregistered_adhoc_dir', 0, 1700009999, 'Outside Project Chat', '', '', 'gpt-6.1-sol')")
c.commit(); c.close()
PY
PAGE1_OUT="$(CODEX_HOME="$PAGE_HOME" "$RUNNER" list-sessions "$PAGE_WS" --limit 6 --offset 0)"
PAGE2_OUT="$(CODEX_HOME="$PAGE_HOME" "$RUNNER" list-sessions "$PAGE_WS" --limit 7 --offset 6)"
ALL1_OUT="$(CODEX_HOME="$PAGE_HOME" "$RUNNER" list-sessions --all --limit 6 --offset 0)"
UNASSIGNED_OUT="$(CODEX_HOME="$PAGE_HOME" "$RUNNER" list-sessions --unassigned --limit 10 --offset 0)"
assert_contains "list-sessions page 1 shows newest session" "sid-10 |" "$PAGE1_OUT"
assert_contains "list-sessions page 1 shows remaining count and next_offset" "... (more: 4, next_offset: 6, total: 10)" "$PAGE1_OUT"
assert_contains "list-sessions page 2 shows oldest session" "sid-01 |" "$PAGE2_OUT"
assert_not_contains "list-sessions page 2 omits more footer on last page" "... (more:" "$PAGE2_OUT"
assert_contains "list-sessions --all includes outside-project thread with cwd" "sid-outside-1 |" "$ALL1_OUT"
assert_contains "list-sessions --all includes outside-project cwd path" "/tmp/unregistered_adhoc_dir | Outside Project Chat" "$ALL1_OUT"
assert_contains "list-sessions --all paginates across all 11 threads" "... (more: 5, next_offset: 6, total: 11)" "$ALL1_OUT"
assert_contains "list-sessions --unassigned includes outside-project thread" "sid-outside-1 |" "$UNASSIGNED_OUT"
assert_not_contains "list-sessions --unassigned excludes in-project threads" "sid-10 |" "$UNASSIGNED_OUT"
set +e
CODEX_HOME="$PAGE_HOME" "$RUNNER" list-sessions "$PAGE_WS" --offset -1 >/dev/null 2>&1
BAD_OFF_RC=$?
set -e
assert_eq "list-sessions rejects negative --offset with exit 2" "2" "$BAD_OFF_RC"
SYNC_MORE_OUT="$(CODEX_HOME="$PAGE_HOME" "$RUNNER" list-options 2>/dev/null || true)"
assert_contains "list-options runs cleanly with paginated db" "PaginatedProj" "$SYNC_MORE_OUT"

# Verify Sidecar parseRolloutFile handles mixed response_item + item_completed without dropping older turns or duplicating messages
if command -v node >/dev/null 2>&1; then
  MIXED_ROLLOUT="${TMP_ROOT}/mixed_rollout.jsonl"
  cat > "$MIXED_ROLLOUT" <<'JSONL'
{"timestamp":"2026-11-27T10:00:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"First old user turn"}]}}
{"timestamp":"2026-11-27T10:00:05Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"First old assistant reply"}]}}
{"timestamp":"2026-11-27T12:44:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Second newer turn"}]}}
{"timestamp":"2026-11-27T12:44:00Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","id":"u2","content":[{"type":"input_text","text":"Second newer turn"}]}}}
{"timestamp":"2026-11-27T12:45:00Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"c1","command":"ls","status":"completed","exit_code":0}}}
{"timestamp":"2026-11-27T12:46:00Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","id":"a2","content":[{"type":"output_text","text":"Second newer reply"}]}}}
{"timestamp":"2026-11-27T12:46:00Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Second newer reply"}]}}
JSONL
  MIXED_OUT="$(node - "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" "$MIXED_ROLLOUT" <<'NODE'
const fs = require("fs");
const src = fs.readFileSync(process.argv[2], "utf8");
const m = src.match(/function parseRolloutFile[\s\S]*?\n\}/);
const helpers = [
  src.match(/const MAX_RETURN_ITEMS = \d+;/)[0],
  "const parsedFileCache = new Map();",
  src.match(/function clampText\([\s\S]*?\n\}/)[0],
  src.match(/function extractTextFromContent\([\s\S]*?\n\}/)[0],
  src.match(/function cleanUserText\([\s\S]*?\n\}/)[0],
  src.match(/function formatCommand\([\s\S]*?\n\}/)[0],
  m[0],
  "return parseRolloutFile;"
].join("\n");
const parseFn = new Function("fs", helpers)(fs);
const res = parseFn(process.argv[3]);
console.log(res.dialogueCount, res.totalCount, res.items.map(x => x.kind).join(","));
NODE
  )"
  assert_eq "parseRolloutFile preserves mixed-format turns and deduplicates back-to-back events" "4 5 user,assistant,user,command,assistant" "$MIXED_OUT"

  # E2E regression: real rollout JSONL -> server.mjs parseRolloutFile() -> index.html render() badge accuracy
  E2E_DIR="${TMP_ROOT}/e2e_rollouts"
  mkdir -p "$E2E_DIR"
  printf '{"timestamp":"2026-11-30T10:00:00Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"CommandExecution","id":"c1","command":"ls","status":"completed","exit_code":0}}}\n' > "${E2E_DIR}/tool_only.jsonl"
  printf '{"timestamp":"2026-11-30T10:00:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Hi"}]}}\n{"timestamp":"2026-11-30T10:00:02Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Hello"}]}}\n' > "${E2E_DIR}/two_msgs.jsonl"
  python3 - "${E2E_DIR}/thirty_msgs.jsonl" <<'PY'
import json, sys
with open(sys.argv[1], "w", encoding="utf-8") as f:
    for i in range(15):
        f.write(json.dumps({"timestamp": f"2026-11-30T10:{i:02d}:00Z", "type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": f"Q{i}"}]}}) + "\n")
        f.write(json.dumps({"timestamp": f"2026-11-30T10:{i:02d}:30Z", "type": "response_item", "payload": {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": f"A{i}"}]}}) + "\n")
PY
  E2E_BADGE_OUT="$(node - "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" "${REPO_ROOT}/plugin/sidecars/codex-console/index.html" "$E2E_DIR" <<'NODE'
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const srv = fs.readFileSync(process.argv[2], "utf8");
const html = fs.readFileSync(process.argv[3], "utf8");
const dir = process.argv[4];
const helpers = [
  srv.match(/const MAX_RETURN_ITEMS = \d+;/)[0],
  "const parsedFileCache = new Map();",
  srv.match(/function clampText\([\s\S]*?\n\}/)[0],
  srv.match(/function extractTextFromContent\([\s\S]*?\n\}/)[0],
  srv.match(/function cleanUserText\([\s\S]*?\n\}/)[0],
  srv.match(/function formatCommand\([\s\S]*?\n\}/)[0],
  srv.match(/function parseRolloutFile[\s\S]*?\n\}/)[0],
  "return parseRolloutFile;"
].join("\n");
const parseFn = new Function("fs", helpers)(fs);
const scriptCode = html.match(/<script>([\s\S]*?)<\/script>/)[1];
async function check(file) {
  const parsed = parseFn(path.join(dir, file));
  const els = {};
  const getEl = (id) => {
    if (!els[id]) els[id] = { id, style: {}, textContent: "", innerHTML: "", className: "", scrollTop: 0, scrollHeight: 0, clientHeight: 100, addEventListener() {} };
    return els[id];
  };
  const sandbox = {
    document: { getElementById: getEl, addEventListener() {} },
    window: { sidecar: null },
    setInterval() { return 0; },
    setTimeout() { return 0; },
    clearTimeout() {},
    Date,
    Math,
    Array,
    Object,
    String,
    Number,
    Boolean,
    console,
    fetch: async () => ({
      ok: true,
      json: async () => ({
        state: { status: "ready", model: "antigravity-only", session_id: "sid-e2e", project_name: "Demo", workspace: "/tmp/demo" },
        transcript: { sessionId: "sid-e2e", source: "rollout", totalCount: parsed.totalCount, dialogueCount: parsed.dialogueCount, truncated: parsed.truncated, liveStep: "", items: parsed.items },
        defaults: {},
        workspaces: [],
        auth: { loggedIn: true },
        matchScope: "workspace"
      })
    })
  };
  vm.createContext(sandbox);
  vm.runInContext(scriptCode, sandbox);
  await new Promise((r) => setImmediate(r));
  await new Promise((r) => setImmediate(r));
  return getEl("modePill").innerHTML;
}
(async () => {
  console.log(
    (await check("tool_only.jsonl")).includes("未导入历史 · 已转交 Antigravity"),
    (await check("two_msgs.jsonl")).includes("已导入 2 条历史 · 已转交 Antigravity"),
    (await check("thirty_msgs.jsonl")).includes("已导入 15 条历史 · 已转交 Antigravity")
  );
})();
NODE
  )"
  assert_eq "E2E real parseRolloutFile -> render() shows 0/2/15 accurately for antigravity-only" "true true true" "$E2E_BADGE_OUT"

  # Regression: rebinding same host chat from Project A to Project B never merges A's running/completed child into B
  REBIND_OUT="$(node - "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" <<'NODE'
const fs = require("fs");
const srv = fs.readFileSync(process.argv[2], "utf8");
const helpers = [
  srv.match(/function normalizeWsKey\([\s\S]*?\n\}/)[0],
  srv.match(/function selectStateFromStore\([\s\S]*?\n\}/)[0],
  "return selectStateFromStore;"
].join("\n");
const selectFn = new Function("fs", "process", helpers)(fs, process);
const store = {
  schema_version: 2,
  runs: {
    "conv-rebind-1": { run_id: "conv-rebind-1", ws_key: "/tmp/projB", workspace: "/tmp/projB", project_name: "ProjB", session_id: "sess-B", status: "ready", updated_at: 200 },
    "run-child-A": { run_id: "run-child-A", conv_id: "conv-rebind-1", ws_key: "/tmp/projA", workspace: "/tmp/projA", project_name: "ProjA", session_id: "sess-A", status: "running", started_at: 150, updated_at: 250 }
  }
};
const res = selectFn(store, "/tmp/projB", "", "conv-rebind-1");
console.log(res.state.project_name, res.state.workspace, res.state.session_id, res.state.status);
NODE
  )"
  assert_eq "Rebinding conv-rebind-1 from ProjA to ProjB keeps ProjB pure without leaking ProjA child" "ProjB /tmp/projB sess-B ready" "$REBIND_OUT"

  # E2E regression (P1): A finishes AFTER conv-rebind-new is rebound to ProjB NEW chat (empty session_id)
  # Disk record for ProjB must stay empty session_id, and Sidecar must show ProjB with no transcript from A.
  REBIND_HOME="${TMP_ROOT}/rebind_new_home"
  REBIND_WSA="${TMP_ROOT}/rebind_wsA"
  REBIND_WSB="${TMP_ROOT}/rebind_wsB"
  mkdir -p "$REBIND_HOME" "$REBIND_WSA" "$REBIND_WSB"
  CODEX_HOME="$REBIND_HOME" "$RUNNER" set-status --status ready --run-id "conv-rebind-new" --workspace "$REBIND_WSA" --project "ProjA" --session "sess-A-live" >/dev/null 2>&1
  # Start a slow mock resume on ProjA in background
  REBIND_BIN="${TMP_ROOT}/rebind_bin"
  mkdir -p "$REBIND_BIN"
  cat > "${REBIND_BIN}/codex" <<'MOCK'
#!/usr/bin/env bash
sleep 2
echo '{"type":"thread.started","thread_id":"sess-A-live"}'
echo '{"type":"turn.completed","usage":{"input_tokens":1,"cached_input_tokens":0,"output_tokens":1}}'
exit 0
MOCK
  chmod +x "${REBIND_BIN}/codex"
  PATH="${REBIND_BIN}:${PATH}" CODEX_HOME="$REBIND_HOME" "$RUNNER" resume "$REBIND_WSA" --conv-id "conv-rebind-new" --session "sess-A-live" --prompt "slow A" >/dev/null 2>&1 &
  REBIND_BG_PID=$!
  sleep 0.5
  # Rebind same host chat to ProjB NEW conversation (session_id empty) while A is running
  CODEX_HOME="$REBIND_HOME" "$RUNNER" set-status --status ready --run-id "conv-rebind-new" --workspace "$REBIND_WSB" --project "ProjB" >/dev/null 2>&1
  wait "$REBIND_BG_PID" || true
  REBIND_DISK_AND_SIDECAR="$(node - "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" "${REBIND_HOME}/antigravity-codex-status.json" "$REBIND_WSB" <<'NODE'
const fs = require("fs");
const srv = fs.readFileSync(process.argv[2], "utf8");
const store = JSON.parse(fs.readFileSync(process.argv[3], "utf8"));
const wsB = process.argv[4];
const helpers = [
  srv.match(/function normalizeWsKey\([\s\S]*?\n\}/)[0],
  srv.match(/function selectStateFromStore\([\s\S]*?\n\}/)[0],
  "return selectStateFromStore;"
].join("\n");
const selectFn = new Function("fs", "process", helpers)(fs, process);
const disk = store.runs["conv-rebind-new"] || {};
const res = selectFn(store, wsB, "", "conv-rebind-new");
console.log(
  disk.project_name,
  disk.session_id === "" ? "EMPTY" : disk.session_id,
  res.state.project_name,
  res.state.session_id === "" ? "EMPTY" : res.state.session_id,
  res.state.status
);
NODE
  )"
  assert_eq "Late completion of ProjA does NOT backfill session_id into rebound ProjB new chat (disk + sidecar)" "ProjB EMPTY ProjB EMPTY ready" "$REBIND_DISK_AND_SIDECAR"

  # Regression: imported_turns snapshot stays at 2 even if rollout later grows to 3 messages
  SNAP_HOME="${TMP_ROOT}/snap_turns_home"
  mkdir -p "$SNAP_HOME"
  SNAP_ROLLOUT="${SNAP_HOME}/rollout_snap.jsonl"
  printf '{"timestamp":"2026-11-30T10:00:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"M1"}]}}\n{"timestamp":"2026-11-30T10:00:01Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"M2"}]}}\n' > "$SNAP_ROLLOUT"
  python3 - "${SNAP_HOME}/state_5.sqlite" "$SNAP_ROLLOUT" "$REBIND_WSA" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, cwd TEXT, name TEXT, title TEXT, model TEXT)")
c.execute("INSERT INTO threads VALUES (?, ?, ?, ?, ?, ?)", ("sid-snap-1", sys.argv[2], sys.argv[3], "Snap Chat", "", "gpt-6.1-sol"))
c.commit(); c.close()
PY
  CODEX_HOME="$SNAP_HOME" "$RUNNER" show-session "sid-snap-1" --turns 15 --sync-run-id "conv-snap-1" --model "antigravity-only" >/dev/null 2>&1
  # Append a 3rd message AFTER import without re-importing
  printf '{"timestamp":"2026-11-30T10:05:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"M3 added later"}]}}\n' >> "$SNAP_ROLLOUT"
  SNAP_BADGE_OUT="$(node - "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" "${REPO_ROOT}/plugin/sidecars/codex-console/index.html" "${SNAP_HOME}/antigravity-codex-status.json" "$SNAP_ROLLOUT" <<'NODE'
const fs = require("fs");
const vm = require("vm");
const srv = fs.readFileSync(process.argv[2], "utf8");
const html = fs.readFileSync(process.argv[3], "utf8");
const store = JSON.parse(fs.readFileSync(process.argv[4], "utf8"));
const rolloutPath = process.argv[5];
const helpers = [
  srv.match(/const MAX_RETURN_ITEMS = \d+;/)[0],
  "const parsedFileCache = new Map();",
  srv.match(/function clampText\([\s\S]*?\n\}/)[0],
  srv.match(/function extractTextFromContent\([\s\S]*?\n\}/)[0],
  srv.match(/function cleanUserText\([\s\S]*?\n\}/)[0],
  srv.match(/function formatCommand\([\s\S]*?\n\}/)[0],
  srv.match(/function parseRolloutFile[\s\S]*?\n\}/)[0],
  "return parseRolloutFile;"
].join("\n");
const parseFn = new Function("fs", helpers)(fs);
const parsed = parseFn(rolloutPath);
const st = store.runs["conv-snap-1"];
const scriptCode = html.match(/<script>([\s\S]*?)<\/script>/)[1];
const els = {};
const getEl = (id) => {
  if (!els[id]) els[id] = { id, style: {}, textContent: "", innerHTML: "", className: "", scrollTop: 0, scrollHeight: 0, clientHeight: 100, addEventListener() {} };
  return els[id];
};
const sandbox = {
  document: { getElementById: getEl, addEventListener() {} },
  window: { sidecar: null },
  setInterval() { return 0; },
  setTimeout() { return 0; },
  clearTimeout() {},
  Date, Math, Array, Object, String, Number, Boolean, console,
  fetch: async () => ({
    ok: true,
    json: async () => ({
      state: st,
      transcript: { sessionId: "sid-snap-1", source: "rollout", totalCount: parsed.totalCount, dialogueCount: parsed.dialogueCount, truncated: parsed.truncated, liveStep: "", items: parsed.items },
      defaults: {}, workspaces: [], auth: { loggedIn: true }, matchScope: "workspace"
    })
  })
};
vm.createContext(sandbox);
vm.runInContext(scriptCode, sandbox);
(async () => {
  await new Promise((r) => setImmediate(r));
  await new Promise((r) => setImmediate(r));
  console.log(st.imported_turns, parsed.dialogueCount, getEl("modePill").innerHTML.includes("已导入 2 条历史 · 已转交 Antigravity"));
})();
NODE
  )"
  assert_eq "imported_turns stays 2 when rollout later grows to 3 messages" "2 3 true" "$SNAP_BADGE_OUT"
fi

# Verify inline git diff HEAD preview and >64KB CLI --help caching
PERF_HOME="${TMP_ROOT}/perf_opt_home"
PERF_WS="${TMP_ROOT}/perf_opt_ws"
PERF_BIN="${TMP_ROOT}/perf_opt_bin"
mkdir -p "$PERF_HOME" "$PERF_WS" "$PERF_BIN"
(
  cd "$PERF_WS"
  git init -q
  git config user.email "test@example.com"
  git config user.name "Test"
  echo "line1" > app.txt
  git add app.txt
  git commit -qm "init"
)
HELP_COUNT_FILE="${TMP_ROOT}/help_calls.count"
: > "$HELP_COUNT_FILE"
cat > "${PERF_BIN}/codex" <<MOCK
#!/usr/bin/env bash
if [[ "\${1:-}" == "exec" ]] && [[ "\${2:-}" == "--help" ]]; then
  echo "1" >> "$HELP_COUNT_FILE"
  echo "Usage: codex exec --json --approve-for-me --ignore-user-config"
  exit 0
fi
echo "line2" >> app.txt
echo '{"type":"thread.started","thread_id":"sid-perf-1"}'
echo '{"type":"turn.completed","usage":{"input_tokens":5,"cached_input_tokens":0,"output_tokens":5}}'
exit 0
MOCK
# Pad mock binary above 65536 bytes so native-binary --help cache engages
python3 -c 'import sys; f=open(sys.argv[1],"ab"); f.write(b"\n#" + b"x"*66000 + b"\n"); f.close()' "${PERF_BIN}/codex"
chmod +x "${PERF_BIN}/codex"

PERF_OUT1="$(PATH="${PERF_BIN}:${PATH}" CODEX_HOME="$PERF_HOME" "$RUNNER" execute "$PERF_WS" --prompt "add line2")"
PERF_OUT2="$(PATH="${PERF_BIN}:${PATH}" CODEX_HOME="$PERF_HOME" "$RUNNER" execute "$PERF_WS" --prompt "add line2 again")"
HELP_CALLS="$(wc -l < "$HELP_COUNT_FILE" | tr -d ' ')"
assert_contains "execute prints inline git diff HEAD preview" "--- git diff HEAD (inline preview) ---" "$PERF_OUT1"
assert_contains "inline git diff HEAD contains added line" "+line2" "$PERF_OUT1"
assert_eq ">64KB codex binary caches exec --help across runs (1 call for 2 runs)" "1" "$HELP_CALLS"

echo "=== Test 22: codex queue auto-fallback on write lock & /api/diff endpoint ==="
Q_HOME="${TMP_ROOT}/queue_home"
Q_WS="${TMP_ROOT}/queue_ws"
Q_BIN="${TMP_ROOT}/queue_bin"
Q_ROLLOUT_DIR="${Q_HOME}/sessions/2026/12/01"
Q_ROLLOUT="${Q_ROLLOUT_DIR}/rollout-2026-12-01T10-00-00-sess-queue-1.jsonl"
Q_ARGS_LOG="${TMP_ROOT}/queue_args.log"
mkdir -p "$Q_HOME" "$Q_WS" "$Q_BIN" "$Q_ROLLOUT_DIR"
printf '%s\n' '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"initial"}]}}' > "$Q_ROLLOUT"
: > "$Q_ARGS_LOG"
cat > "${Q_BIN}/codex" <<MOCK
#!/usr/bin/env bash
if [[ "\${1:-}" == "exec" ]] && [[ "\${2:-}" == "--help" ]]; then
  echo "Usage: codex exec --json --approve-for-me --ignore-user-config"
  exit 0
fi
if [[ "\${1:-}" == "queue" ]] && [[ "\${2:-}" == "--help" ]]; then
  echo "Usage: codex queue --resume --thread <THREAD> --message <TEXT>"
  exit 0
fi
if [[ "\${1:-}" == "queue" ]]; then
  printf '%s\n' "\$*" >> "$Q_ARGS_LOG"
  # Extract the exact --message payload (with unique [agy-q:<nonce>]) passed by run-codex.sh
  Q_MSG=""
  _prev=""
  for _a in "\$@"; do
    if [[ "\$_prev" == "--message" ]]; then Q_MSG="\$_a"; fi
    _prev="\$_a"
  done
  # Simulate an IDENTICAL-TEXT earlier turn ("Fix header", different turn_id, no nonce) completing BEFORE our queued turn
  printf '%s\n' '{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-same-text-old"}}' >> "$Q_ROLLOUT"
  printf '%s\n' '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Fix header"}]}}' >> "$Q_ROLLOUT"
  printf '%s\n' '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-same-text-old","last_agent_message":"OTHER_RESULT"}}' >> "$Q_ROLLOUT"
  printf '%s\n' '{"type":"event_msg","payload":{"type":"turn_aborted","turn_id":"turn-old-A2"}}' >> "$Q_ROLLOUT"
  # Now emit our actual queued turn carrying the unique [agy-q:<nonce>] tag
  printf '%s\n' '{"type":"event_msg","payload":{"type":"task_started","turn_id":"turn-new-B"}}' >> "$Q_ROLLOUT"
  python3 -c 'import json,sys; print(json.dumps({"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":sys.argv[1]}]}}))' "\$Q_MSG" >> "$Q_ROLLOUT"
  printf '%s\n' '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-new-B","last_agent_message":"Queued reply from Desktop!"}}' >> "$Q_ROLLOUT"
  echo "Queued message"
  exit 0
fi
echo "ERROR: thread sess-queue-1 already has an active writer" >&2
exit 1
MOCK
chmod +x "${Q_BIN}/codex"

Q_OUT_FILE="${TMP_ROOT}/queue_out/last.md"
Q_RUN_OUT="$(PATH="${Q_BIN}:${PATH}" CODEX_HOME="$Q_HOME" CODEX_QUEUE_POLL_MS=50 "$RUNNER" resume "$Q_WS" --session "sess-queue-1" --prompt "Fix header" --output "$Q_OUT_FILE" 2>&1)"
Q_RUN_RC=$?
assert_eq "resume auto-queues locked thread via codex queue and exits 0" "0" "$Q_RUN_RC"
assert_contains "resume announces codex queue wait" "queued message via 'codex queue'" "$Q_RUN_OUT"
assert_contains "queued reply written to output file" "Queued reply from Desktop!" "$(cat "$Q_OUT_FILE")"
assert_not_contains "queued reply never delivers identical-text OTHER_RESULT" "OTHER_RESULT" "$(cat "$Q_OUT_FILE")"
assert_contains "codex queue received --thread sess-queue-1" "--thread sess-queue-1" "$(cat "$Q_ARGS_LOG")"

set +e
Q_NOQ_OUT="$(PATH="${Q_BIN}:${PATH}" CODEX_HOME="$Q_HOME" "$RUNNER" resume "$Q_WS" --session "sess-queue-1" --prompt "Fix header" --no-queue-on-lock 2>&1)"
Q_NOQ_RC=$?
set -e
assert_eq "--no-queue-on-lock skips codex queue and exits 1" "1" "$Q_NOQ_RC"
assert_contains "--no-queue-on-lock prints HINT_THREAD_LOCKED" "HINT_THREAD_LOCKED" "$Q_NOQ_OUT"

# Image-aware queue fallback:
# Case A: codex queue --help does NOT advertise --image -> must fail closed (never silently drop image)
Q_IMG_FILE="${TMP_ROOT}/queue_ref.png"
printf 'PNGDATA' > "$Q_IMG_FILE"
Q_IMG_ABS="$(cd "$(dirname "$Q_IMG_FILE")" && pwd)/$(basename "$Q_IMG_FILE")"
rm -f "$Q_ARGS_LOG"
set +e
Q_IMG_FAIL_OUT="$(PATH="${Q_BIN}:${PATH}" CODEX_HOME="$Q_HOME" CODEX_QUEUE_POLL_MS=50 "$RUNNER" resume "$Q_WS" --session "sess-queue-1" --prompt "Fix per screenshot" --image "$Q_IMG_FILE" 2>&1)"
Q_IMG_FAIL_RC=$?
set -e
assert_eq "resume with --image fails closed when codex queue lacks --image support" "1" "$Q_IMG_FAIL_RC"
assert_contains "resume with --image prints HINT_THREAD_LOCKED explaining --image refusal" "does not support --image" "$Q_IMG_FAIL_OUT"
assert_not_contains "codex queue is NOT invoked when --image is unsupported" "--thread sess-queue-1" "$(cat "$Q_ARGS_LOG" 2>/dev/null || true)"

# Case B: codex queue --help DOES advertise --image -> forwards --image to codex queue and succeeds
Q_BIN_IMG="${TMP_ROOT}/queue_bin_img"
mkdir -p "$Q_BIN_IMG"
sed 's/--resume --thread <THREAD> --message <TEXT>/--resume --thread <THREAD> --message <TEXT> --image <FILE>/' "${Q_BIN}/codex" > "${Q_BIN_IMG}/codex"
chmod +x "${Q_BIN_IMG}/codex"
rm -f "$Q_ARGS_LOG"
Q_IMG_OK_OUT_FILE="${TMP_ROOT}/queue_out/last_img.md"
Q_IMG_OK_OUT="$(PATH="${Q_BIN_IMG}:${PATH}" CODEX_HOME="$Q_HOME" CODEX_QUEUE_POLL_MS=50 "$RUNNER" resume "$Q_WS" --session "sess-queue-1" --prompt "Fix per screenshot" --image "$Q_IMG_FILE" --output "$Q_IMG_OK_OUT_FILE" 2>&1)"
Q_IMG_OK_RC=$?
assert_eq "resume with --image succeeds when codex queue supports --image" "0" "$Q_IMG_OK_RC"
assert_contains "codex queue receives --image <abs_path>" "--image ${Q_IMG_ABS}" "$(cat "$Q_ARGS_LOG")"
assert_contains "image-queued reply written to output file" "Queued reply from Desktop!" "$(cat "$Q_IMG_OK_OUT_FILE")"

# Verify server.mjs resolveCodexBinary() falls through empty PATH to standalone Codex install path
if command -v node >/dev/null 2>&1; then
  FAKE_STAND_HOME="${TMP_ROOT}/fake_standalone_home"
  FAKE_STAND_BIN="${FAKE_STAND_HOME}/.codex/packages/standalone/current/bin/codex"
  mkdir -p "$(dirname "$FAKE_STAND_BIN")"
  printf '#!/bin/sh\necho ok\n' > "$FAKE_STAND_BIN"
  chmod +x "$FAKE_STAND_BIN"
  NODE_BIN_PATH="$(command -v node)"
  RESOLVE_OUT="$(HOME="$FAKE_STAND_HOME" PATH="/nonexistent_empty_path_xyz" CODEX_BIN="" "$NODE_BIN_PATH" - "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" <<'NODE'
const fs = require("fs");
const path = require("path");
const os = require("os");
const src = fs.readFileSync(process.argv[2], "utf8");
const start = src.indexOf("function resolveCodexBinary()");
const end = src.indexOf("function queryCodexQuotaLive");
const fn = new Function("fs", "path", "os", src.slice(start, end) + "\nreturn resolveCodexBinary;");
console.log(fn(fs, path, os)());
NODE
  )"
  # On hosts where /opt/homebrew/bin/codex or /Applications/ChatGPT.app/... exists, resolveCodexBinary returns a real existing file (never bare "codex")
  assert_eq "resolveCodexBinary returns an existing absolute path when PATH lacks codex" "1" "$( [[ "$RESOLVE_OUT" != "codex" && -f "$RESOLVE_OUT" ]] && echo 1 || echo 0 )"
fi

if command -v node >/dev/null 2>&1; then
  printf 'hello new\nsecond line\n' > "${PERF_WS}/new_file.txt"
  DIFF_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
  CODEX_HOME="$Q_HOME" CODEX_CONSOLE_STANDALONE=1 PORT="$DIFF_PORT" \
    node "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" >/dev/null 2>&1 &
  DIFF_PID=$!
  for _ in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${DIFF_PORT}/healthz" >/dev/null 2>&1; then break; fi
    sleep 0.1
  done
  DIFF_JSON="$(curl -fsS "http://127.0.0.1:${DIFF_PORT}/api/diff?workspace=${PERF_WS}")"
  DIFF_CHECK="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
by_p = {f["path"]: f for f in d.get("files", [])}
app = by_p.get("app.txt", {})
nf = by_p.get("new_file.txt", {})
print(d.get("ok"), d.get("isGit"), d.get("summary", {}).get("files"), "+line2" in app.get("patch", ""), nf.get("status"), "+hello new" in nf.get("patch", ""))
' "$DIFF_JSON")"
  assert_eq "/api/diff returns modified and untracked colored patches" "True True 2 True ? True" "$DIFF_CHECK"
  kill "$DIFF_PID" >/dev/null 2>&1 || true
  wait "$DIFF_PID" >/dev/null 2>&1 || true

  # Verify cross-directory child run merging under exact binding_id & orphan recovery
  XDIR_OUT="$(node - "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" <<'NODE'
const fs = require("fs");
const path = require("path");
const src = fs.readFileSync(process.argv[2], "utf8");
const normFn = src.slice(src.indexOf("function normalizeWsKey"), src.indexOf("function readStatusStore"));
const selFn = src.slice(src.indexOf("function selectStateFromStore"), src.indexOf("function extractQueryParams"));
const fn = new Function("fs", "path", normFn + "\n" + selFn + "\nreturn selectStateFromStore;");
const selectStateFromStore = fn(fs, path);

const store1 = {
  active_key: "run-2",
  runs: {
    "conv-xdir": { run_id: "conv-xdir", binding_id: "b-1", status: "ready", workspace: "/tmp/dir-a", ws_key: "/tmp/dir-a", session_id: "", updated_at: 100 },
    "run-2": { run_id: "run-2", conv_id: "conv-xdir", binding_id: "b-1", status: "running", workspace: "/tmp/dir-b", ws_key: "/tmp/dir-b", session_id: "sid-b", updated_at: 120 },
  },
};
const r1 = selectStateFromStore(store1, "/tmp/dir-a", "", "conv-xdir");
const store2 = {
  active_key: "run-2",
  runs: {
    "run-2": { run_id: "run-2", conv_id: "conv-xdir", binding_id: "b-1", status: "done", workspace: "/tmp/dir-b", ws_key: "/tmp/dir-b", session_id: "sid-b", updated_at: 130 },
  },
};
const r2 = selectStateFromStore(store2, "/tmp/dir-a", "", "conv-xdir");
console.log(r1.state.status, r1.state.workspace, r1.state.session_id, r2.state.status, r2.state.session_id);
NODE
  )"
  assert_eq "cross-dir child run merges under exact binding_id and recovers if conv-* evicted" "running /tmp/dir-b sid-b done sid-b" "$XDIR_OUT"

  echo "=== Test 23: Codex quota parser, zero-token PreInvocation telemetry hook & --symlink install ==="
  QUOTA_HOME="${TMP_ROOT}/quota_hook_home"
  QUOTA_SESS_DIR="${QUOTA_HOME}/sessions/2026/12/02"
  mkdir -p "$QUOTA_SESS_DIR"
  printf '%s\n' '{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":22.0,"window_minutes":10080,"resets_at":1796388354},"secondary":{"used_percent":15.0,"window_minutes":300,"resets_at":1796200000},"plan_type":"prolite"}}}' > "${QUOTA_SESS_DIR}/rollout-2026-12-02T01-00-00-sid-q.jsonl"
  NOW_TS="$(date +%s)"
  cat > "${QUOTA_HOME}/antigravity-codex-status.json" <<EOF
{
  "schema_version": 2,
  "active_key": "run-hook-1",
  "updated_at": ${NOW_TS},
  "runs": {
    "run-hook-1": {
      "run_id": "run-hook-1",
      "conv_id": "conv-hook-abc",
      "status": "done",
      "model": "gpt-6.1-sol",
      "effort": "medium",
      "duration_s": 18,
      "git_status": " M app.txt",
      "usage": "tokens: input=100 output=20",
      "finished_at": ${NOW_TS},
      "updated_at": ${NOW_TS}
    }
  }
}
EOF
  HOOK_OUT1="$(printf '{"hookEventName":"PreInvocation","conversationId":"hook-abc"}' | CODEX_HOME="$QUOTA_HOME" node "${REPO_ROOT}/plugin/skills/codex/scripts/telemetry-hook.mjs")"
  HOOK_OUT2="$(printf '{"hookEventName":"PreInvocation","conversationId":"hook-abc"}' | CODEX_HOME="$QUOTA_HOME" node "${REPO_ROOT}/plugin/skills/codex/scripts/telemetry-hook.mjs")"
  HOOK_OTHER="$(printf '{"hookEventName":"PreInvocation","conversationId":"unrelated-chat"}' | CODEX_HOME="$QUOTA_HOME" node "${REPO_ROOT}/plugin/skills/codex/scripts/telemetry-hook.mjs")"
  HOOK_BARE_CODEX="$(printf '{"hookEventName":"PreInvocation","conversationId":"new-chat","lastUserInput":"<USER_REQUEST>\\n/codex \\n</USER_REQUEST>\\n<ADDITIONAL_METADATA>time</ADDITIONAL_METADATA>"}' | CODEX_HOME="$QUOTA_HOME" node "${REPO_ROOT}/plugin/skills/codex/scripts/telemetry-hook.mjs")"
  HOOK_FORM_CODEX="$(printf '{"hookEventName":"PreInvocation","conversationId":"new-chat","lastUserInput":"<USER_REQUEST>\\n/codex [表单已选]\\n</USER_REQUEST>"}' | CODEX_HOME="$QUOTA_HOME" node "${REPO_ROOT}/plugin/skills/codex/scripts/telemetry-hook.mjs")"
  assert_contains "PreInvocation hook emits banner on first wakeup" "Codex 执行完成" "$HOOK_OUT1"
  assert_contains "PreInvocation hook includes model and duration" "gpt-6.1-sol" "$HOOK_OUT1"
  assert_eq "PreInvocation hook deduplicates repeated wakeup for same run_id" "{}" "$HOOK_OUT2"
  assert_eq "PreInvocation hook stays silent for non-/codex chats" "{}" "$HOOK_OTHER"
  assert_eq "PreInvocation hook passes bare /codex through so model reply auto-opens sidecar" "{}" "$HOOK_BARE_CODEX"
  assert_eq "PreInvocation hook stays silent on /codex [表单已选]" "{}" "$HOOK_FORM_CODEX"

  Q_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
  CODEX_HOME="$QUOTA_HOME" CODEX_CONSOLE_STANDALONE=1 PORT="$Q_PORT" \
    node "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" >/dev/null 2>&1 &
  Q_PID=$!
  for _ in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${Q_PORT}/healthz" >/dev/null 2>&1; then break; fi
    sleep 0.1
  done
  QUOTA_JSON="$(curl -fsS "http://127.0.0.1:${Q_PORT}/api/quota")"
  QUOTA_CHECK="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
ws = (d.get("quota") or {}).get("windows") or []
print(d.get("ok"), [(w["label"], w["remaining_percent"]) for w in ws])
' "$QUOTA_JSON")"
  assert_eq "/api/quota reads 7d and 5h remaining percentages from latest rollout" "True [('7d', 78), ('5h', 85)]" "$QUOTA_CHECK"
  kill "$Q_PID" >/dev/null 2>&1 || true
  wait "$Q_PID" >/dev/null 2>&1 || true

  SYM_HOME="${TMP_ROOT}/sym_home"
  mkdir -p "$SYM_HOME"
  TARGET_HOME="$SYM_HOME" CODEX_HOME="$QUOTA_HOME" "${REPO_ROOT}/plugin/install.sh" --symlink >/dev/null 2>&1
  SYM_SERVER="${SYM_HOME}/.gemini/config/plugins/codex-collaborator/sidecars/codex-console/server.mjs"
  SYM_SKILL="${SYM_HOME}/.gemini/config/plugins/codex-collaborator/skills/codex/SKILL.md"
  assert_eq "install.sh --symlink creates symlink for server.mjs" "1" "$( [[ -L "$SYM_SERVER" ]] && echo 1 || echo 0 )"
  assert_eq "install.sh --symlink keeps SKILL.md as rendered regular file (not symlink)" "0" "$( [[ -L "$SYM_SKILL" ]] && echo 1 || echo 0 )"

  echo "=== Test 24: P1/P2 reliability hardening (stop safety, concurrent status lock, honest quota refresh) ==="
  P1_HOME="${TMP_ROOT}/p1_hardening_home"
  P1_SESS_DIR="${P1_HOME}/sessions/2026/12/01"
  mkdir -p "$P1_SESS_DIR"
  printf '%s\n' '{"timestamp":"2026-12-01T08:00:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":35.0,"window_minutes":10080,"resets_at":1796388354}}}}' > "${P1_SESS_DIR}/rollout-2026-12-01T08-00-00-sid-old.jsonl"

  # Spawn an unrelated non-codex sleep process to prove /api/stop refuses to kill wrong PIDs
  sleep 30 &
  UNRELATED_PID=$!
  cat > "${P1_HOME}/antigravity-codex-status.json" <<EOF
{
  "schema_version": 2,
  "active_key": "run-null-pid",
  "updated_at": 1796100000,
  "runs": {
    "run-null-pid": { "run_id": "run-null-pid", "status": "running", "runner_pid": null, "workspace": "/tmp/ws-a", "updated_at": 1796100000 },
    "run-wrong-pid": { "run_id": "run-wrong-pid", "status": "running", "runner_pid": ${UNRELATED_PID}, "workspace": "/tmp/ws-b", "updated_at": 1796100000 },
    "conv-race-a": { "run_id": "conv-race-a", "status": "ready", "session_title": "orig-a", "workspace": "/tmp/ws-a", "updated_at": 1796100000 },
    "conv-race-b": { "run_id": "conv-race-b", "status": "ready", "session_title": "orig-b", "workspace": "/tmp/ws-b", "updated_at": 1796100000 }
  }
}
EOF

  P1_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
  CODEX_HOME="$P1_HOME" CODEX_BIN="/nonexistent/codex-missing" CODEX_CONSOLE_STANDALONE=1 CODEX_STATUS_LOCK_TIMEOUT_MS=400 PORT="$P1_PORT" \
    node "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" >/dev/null 2>&1 &
  P1_PID=$!
  for _ in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${P1_PORT}/healthz" >/dev/null 2>&1; then break; fi
    sleep 0.1
  done

  STOP_NULL_RES="$(curl -s -X POST "http://127.0.0.1:${P1_PORT}/api/stop?key=run-null-pid")"
  STOP_WRONG_RES="$(curl -s -X POST "http://127.0.0.1:${P1_PORT}/api/stop?key=run-wrong-pid")"
  UNRELATED_ALIVE="$(kill -0 "$UNRELATED_PID" 2>/dev/null && echo 1 || echo 0)"
  kill "$UNRELATED_PID" >/dev/null 2>&1 || true
  wait "$UNRELATED_PID" >/dev/null 2>&1 || true

  STOP_CHECK="$(python3 -c '
import json, sys
r1 = json.loads(sys.argv[1])
r2 = json.loads(sys.argv[2])
st = json.load(open(sys.argv[3]))["runs"]
print(r1.get("ok"), r1.get("killed"), st["run-null-pid"]["status"], r2.get("ok"), r2.get("killed"), st["run-wrong-pid"]["status"])
' "$STOP_NULL_RES" "$STOP_WRONG_RES" "${P1_HOME}/antigravity-codex-status.json")"
  assert_eq "stop refuses null PID and unrelated PID without fabricating aborted state" "False False running False False running" "$STOP_CHECK"
  assert_eq "unrelated process remains alive after rejected /api/stop" "1" "$UNRELATED_ALIVE"

  # Quota live refresh failure returns liveFailed=true and preserves real historical timestamp
  QFAIL_RES="$(curl -fsS "http://127.0.0.1:${P1_PORT}/api/quota?refresh=1")"
  QFAIL_CHECK="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
q = d.get("quota") or {}
# 2026-12-01T08:00:00Z == 1796112000
print(d.get("ok"), d.get("liveFailed"), q.get("source"), q.get("sampled_at"))
' "$QFAIL_RES")"
  assert_eq "failed live quota refresh reports liveFailed=true and real rollout sample timestamp" "False True rollout 1796112000" "$QFAIL_CHECK"

  # Concurrent rename on conv-race-a and conv-race-b preserves both mutations via status lock
  curl -fsS -X POST "http://127.0.0.1:${P1_PORT}/api/rename?key=conv-race-a&title=TitleA" >/dev/null &
  R_PID1=$!
  curl -fsS -X POST "http://127.0.0.1:${P1_PORT}/api/rename?key=conv-race-b&title=TitleB" >/dev/null &
  R_PID2=$!
  wait "$R_PID1" "$R_PID2"
  RACE_CHECK="$(python3 -c '
import json, sys
r = json.load(open(sys.argv[1]))["runs"]
print(r["conv-race-a"]["session_title"], r["conv-race-b"]["session_title"])
' "${P1_HOME}/antigravity-codex-status.json")"
  assert_eq "concurrent sidecar mutations preserve both conv-race-a and conv-race-b" "TitleA TitleB" "$RACE_CHECK"

  # Cross-process barrier test: Node mutateStatusStore holds .write.lock while Bash set-status writes conv-bash-B
  BARRIER_FILE="${TMP_ROOT}/cross_proc.barrier"
  rm -f "$BARRIER_FILE"
  CODEX_HOME="$P1_HOME" node - "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" "$BARRIER_FILE" <<'NODE' &
const fs = require("fs");
const path = require("path");
const os = require("os");
const src = fs.readFileSync(process.argv[2], "utf8");
const barrier = process.argv[3];
const CODEX_DIR = process.env.CODEX_HOME;
const STATUS_FILE = path.join(CODEX_DIR, "antigravity-codex-status.json");
const normFn = src.slice(src.indexOf("function normalizeWsKey"), src.indexOf("function selectStateFromStore"));
const factory = new Function("fs", "path", "os", "STATUS_FILE", normFn + "\nreturn mutateStatusStore;");
const mutateStatusStore = factory(fs, path, os, STATUS_FILE);
mutateStatusStore((store) => {
  fs.writeFileSync(barrier, "locked", "utf8");
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 220);
  store.runs["conv-race-a"].session_title = "LockedNodeA";
  return { save: true, activeKey: "conv-race-a" };
});
NODE
  NODE_BARRIER_PID=$!
  for _ in $(seq 1 40); do
    if [[ -f "$BARRIER_FILE" ]]; then break; fi
    sleep 0.02
  done
  CODEX_HOME="$P1_HOME" "$RUNNER" set-status --status ready --run-id "conv-bash-B" --workspace "/tmp/ws-bash-b" --project "BashProjB" >/dev/null 2>&1
  wait "$NODE_BARRIER_PID"
  CROSS_CHECK="$(python3 -c '
import json, sys
r = json.load(open(sys.argv[1]))["runs"]
print(r.get("conv-race-a", {}).get("session_title"), r.get("conv-bash-B", {}).get("project_name"))
' "${P1_HOME}/antigravity-codex-status.json")"
  assert_eq "cross-process Node+Bash barrier preserves both LockedNodeA and BashProjB" "LockedNodeA BashProjB" "$CROSS_CHECK"

  # Fail-closed lock-timeout tests: pre-held .write.lock must cause Bash set-status, Bash show-session --sync-run-id,
  # and Node /api/rename to fail closed while leaving antigravity-codex-status.json byte-for-byte identical.
  LOCK_FILE="${P1_HOME}/antigravity-codex-status.json.write.lock"
  STATUS_FILE_P1="${P1_HOME}/antigravity-codex-status.json"
  BEFORE_HASH="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$STATUS_FILE_P1")"
  printf '%s\n' "999999" > "$LOCK_FILE"

  set +e
  CODEX_HOME="$P1_HOME" CODEX_STATUS_LOCK_TIMEOUT_S=0.25 "$RUNNER" set-status --status ready --run-id "conv-locked-fail" --workspace "/tmp/ws-fail" --project "ShouldNotWrite" >/dev/null 2>&1
  BASH_LOCK_RC=$?
  set -e
  AFTER_BASH_HASH="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$STATUS_FILE_P1")"
  assert_eq "Bash set-status fails closed (non-zero) when .write.lock is held past timeout" "1" "$( [[ "$BASH_LOCK_RC" -ne 0 ]] && echo 1 || echo 0 )"
  assert_eq "Bash set-status lock timeout leaves status.json byte-for-byte unchanged" "$BEFORE_HASH" "$AFTER_BASH_HASH"
  assert_eq "Bash set-status lock timeout preserves pre-held .write.lock" "1" "$( [[ -f "$LOCK_FILE" ]] && echo 1 || echo 0 )"

  # Prepare a minimal SQLite DB in P1_HOME and bind conv-race-a to sid-lock-test for show-session & SQLite rename atomicity tests
  rm -f "$LOCK_FILE"
  python3 - "${P1_HOME}/state_5.sqlite" "${P1_SESS_DIR}/rollout-2026-12-01T08-00-00-sid-old.jsonl" "$STATUS_FILE_P1" <<'PY'
import json, sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("CREATE TABLE IF NOT EXISTS threads (id TEXT PRIMARY KEY, rollout_path TEXT, cwd TEXT, title TEXT, model TEXT)")
c.execute("INSERT OR REPLACE INTO threads VALUES (?, ?, ?, ?, ?)", ("sid-lock-test", sys.argv[2], "/tmp/ws-lock", "LockTitle", "gpt-6.2-sol"))
c.commit()
c.close()
d = json.load(open(sys.argv[3], "r", encoding="utf-8"))
d["runs"]["conv-race-a"]["session_id"] = "sid-lock-test"
with open(sys.argv[3], "w", encoding="utf-8") as f:
    json.dump(d, f, ensure_ascii=False, indent=2)
PY
  BEFORE_HASH="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$STATUS_FILE_P1")"
  printf '%s\n' "999999" > "$LOCK_FILE"
  set +e
  CODEX_HOME="$P1_HOME" CODEX_STATUS_LOCK_TIMEOUT_S=0.25 "$RUNNER" show-session "sid-lock-test" --sync-run-id "conv-sync-locked" >/dev/null 2>&1
  SYNC_LOCK_RC=$?
  set -e
  AFTER_SYNC_HASH="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$STATUS_FILE_P1")"
  assert_eq "Bash show-session --sync-run-id fails closed when .write.lock is held" "1" "$( [[ "$SYNC_LOCK_RC" -ne 0 ]] && echo 1 || echo 0 )"
  assert_eq "Bash show-session lock timeout leaves status.json byte-for-byte unchanged" "$BEFORE_HASH" "$AFTER_SYNC_HASH"

  NODE_LOCK_HTTP="$(curl -s -o "${TMP_ROOT}/node_lock_body.json" -w "%{http_code}" -X POST "http://127.0.0.1:${P1_PORT}/api/rename?key=conv-race-a&title=ShouldNotRename")"
  NODE_LOCK_CHECK="$(python3 -c 'import json, sys; d=json.load(open(sys.argv[1])); print(d.get("ok"), d.get("locked"))' "${TMP_ROOT}/node_lock_body.json")"
  AFTER_NODE_HASH="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$STATUS_FILE_P1")"
  SQLITE_TITLE_LOCKED="$(python3 -c 'import sqlite3, sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT title FROM threads WHERE id=?", ("sid-lock-test",)).fetchone()[0]); c.close()' "${P1_HOME}/state_5.sqlite")"
  assert_eq "Node /api/rename returns HTTP 503 when .write.lock is held past timeout" "503" "$NODE_LOCK_HTTP"
  assert_eq "Node /api/rename reports ok=False locked=True on lock timeout" "False True" "$NODE_LOCK_CHECK"
  assert_eq "Node /api/rename lock timeout leaves status.json byte-for-byte unchanged" "$BEFORE_HASH" "$AFTER_NODE_HASH"
  assert_eq "Node /api/rename lock timeout leaves state_5.sqlite title unchanged" "LockTitle" "$SQLITE_TITLE_LOCKED"
  assert_eq "Node /api/rename lock timeout preserves pre-held .write.lock" "1" "$( [[ -f "$LOCK_FILE" ]] && echo 1 || echo 0 )"

  # After releasing the lock, both Bash and Node writes succeed cleanly (including SQLite sync)
  rm -f "$LOCK_FILE"
  CODEX_HOME="$P1_HOME" "$RUNNER" set-status --status ready --run-id "conv-after-unlock" --workspace "/tmp/ws-ok" --project "AfterUnlock" >/dev/null 2>&1
  UNLOCK_NODE_HTTP="$(curl -s -o /dev/null -w "%{http_code}" -X POST "http://127.0.0.1:${P1_PORT}/api/rename?key=conv-race-a&title=AfterUnlockTitle")"
  SQLITE_TITLE_UNLOCKED="$(python3 -c 'import sqlite3, sys; c=sqlite3.connect(sys.argv[1]); print(c.execute("SELECT title FROM threads WHERE id=?", ("sid-lock-test",)).fetchone()[0]); c.close()' "${P1_HOME}/state_5.sqlite")"
  assert_eq "Node /api/rename succeeds (HTTP 200) once .write.lock is released" "200" "$UNLOCK_NODE_HTTP"
  assert_eq "Node /api/rename updates state_5.sqlite title after lock is released" "AfterUnlockTitle" "$SQLITE_TITLE_UNLOCKED"

  # Same-project cross-conversation isolation: a run-* child owned by conv-chat-1 must never leak into conv-chat-2
  python3 - "$STATUS_FILE_P1" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, "r", encoding="utf-8"))
d["runs"]["conv-chat-1"] = {
    "run_id": "conv-chat-1",
    "status": "ready",
    "workspace": "/tmp/shared-proj",
    "ws_key": "/tmp/shared-proj",
    "project_name": "SharedProj",
    "session_id": "sid-chat-1",
    "session_title": "Chat1Thread",
    "updated_at": 1796200000,
}
d["runs"]["run-1796200001-9999"] = {
    "run_id": "run-1796200001-9999",
    "conv_id": "conv-chat-1",
    "status": "done",
    "workspace": "/tmp/shared-proj",
    "ws_key": "/tmp/shared-proj",
    "project_name": "SharedProj",
    "session_id": "sid-chat-1",
    "session_title": "Chat1Thread",
    "updated_at": 1796200001,
}
with open(p, "w", encoding="utf-8") as f:
    json.dump(d, f, ensure_ascii=False, indent=2)
PY
  ISO_RES="$(curl -fsS "http://127.0.0.1:${P1_PORT}/api/status?workspace=/tmp/shared-proj&conv=conv-chat-2")"
  ISO_CHECK="$(python3 -c 'import json, sys; d=json.loads(sys.argv[1]); print(d.get("matchScope"), d.get("state") is None, d.get("selectedKey"))' "$ISO_RES")"
  assert_eq "same-project conv-chat-2 never inherits conv-chat-1 child run-*" "unmatched True " "$ISO_CHECK"

  # --image forwarding & missing-image fail-closed
  IMG_WS="${TMP_ROOT}/img_ws"
  mkdir -p "$IMG_WS"
  IMG_FILE="${TMP_ROOT}/mockup.png"
  printf 'PNGDATA' > "$IMG_FILE"
  IMG_SPEC="${TMP_ROOT}/img_spec.md"
  printf 'Implement UI from mockup\n' > "$IMG_SPEC"
  rm -f "$MOCK_ARGS_LOG"
  CODEX_HOME="$P1_HOME" "$RUNNER" execute "$IMG_WS" "$IMG_SPEC" --image "$IMG_FILE" >/dev/null 2>&1
  IMG_EXEC_RC=$?
  IMG_FILE_ABS="$(cd "$(dirname "$IMG_FILE")" && pwd)/$(basename "$IMG_FILE")"
  assert_eq "execute with --image exits 0" "0" "$IMG_EXEC_RC"
  assert_contains "execute forwards --image with resolved path" "--image ${IMG_FILE_ABS}" "$(cat "$MOCK_ARGS_LOG")"
  set +e
  CODEX_HOME="$P1_HOME" "$RUNNER" execute "$IMG_WS" "$IMG_SPEC" --image "${TMP_ROOT}/nonexistent.png" >/dev/null 2>&1
  IMG_MISS_RC=$?
  set -e
  assert_eq "execute with missing --image fails closed with exit 2" "2" "$IMG_MISS_RC"

  # Headless Linux / Remote SSH fallback: when projects/project_roots tables are empty,
  # group threads by cwd into projects (keeping bare $HOME in unassigned).
  HL_HOME="${TMP_ROOT}/headless_codex_home"
  mkdir -p "$HL_HOME"
  python3 - "${HL_HOME}/state_5.sqlite" "$HOME" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("CREATE TABLE projects (id TEXT PRIMARY KEY, name TEXT, position INTEGER)")
c.execute("CREATE TABLE project_roots (project_id TEXT, path TEXT, position INTEGER)")
c.execute("CREATE TABLE threads (id TEXT PRIMARY KEY, updated_at INTEGER, cwd TEXT, title TEXT, archived INTEGER DEFAULT 0)")
c.execute("INSERT INTO threads VALUES ('t-thesis-1', 1796400200, '/home/dev/Project/Thesis', 'Thesis Chat 1', 0)")
c.execute("INSERT INTO threads VALUES ('t-thesis-2', 1796400100, '/home/dev/Project/Thesis', 'Thesis Chat 2', 0)")
c.execute("INSERT INTO threads VALUES ('t-ocr-1',    1796400150, '/home/dev/Project/OCR',    'OCR Chat 1', 0)")
c.execute("INSERT INTO threads VALUES ('t-home-1',   1796400050, ?,                        'Home Scratch', 0)", (sys.argv[2],))
c.commit()
c.close()
PY
  HL_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
  CODEX_HOME="$HL_HOME" CODEX_CONSOLE_STANDALONE=1 PORT="$HL_PORT" \
    node "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" >/dev/null 2>&1 &
  HL_PID=$!
  for _ in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${HL_PORT}/healthz" >/dev/null 2>&1; then break; fi
    sleep 0.1
  done
  HL_OPTS="$(curl -fsS "http://127.0.0.1:${HL_PORT}/api/options")"
  HL_CHECK="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
projs = [(p["name"], len(p.get("sessions") or [])) for p in (d.get("projects") or [])]
unassigned = [u["id"] for u in (d.get("unassigned") or [])]
print(projs, unassigned)
' "$HL_OPTS")"
  assert_eq "headless server auto-groups threads by cwd and keeps bare HOME unassigned" "[('Thesis', 2), ('OCR', 1)] ['t-home-1']" "$HL_CHECK"
  HL_LP="$(CODEX_HOME="$HL_HOME" "$RUNNER" list-projects)"
  assert_contains "headless list-projects falls back to cwd grouping (Thesis)" "Thesis | /home/dev/Project/Thesis" "$HL_LP"
  assert_contains "headless list-projects falls back to cwd grouping (OCR)" "OCR | /home/dev/Project/OCR" "$HL_LP"
  kill "$HL_PID" >/dev/null 2>&1 || true
  wait "$HL_PID" >/dev/null 2>&1 || true

  # Project cross-session memory in /api/bind: summarizes up to 3 sibling threads + memories_1.sqlite, excludes self & other projects & bare HOME
  MEM_HOME="${TMP_ROOT}/mem_codex_home"
  MEM_WS="${TMP_ROOT}/mem_proj_ws"
  mkdir -p "$MEM_HOME" "$MEM_WS"
  printf '%s\n' '{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Conclusion from thread 1"}]}}' > "${MEM_HOME}/r1.jsonl"
  printf '%s\n' '{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Conclusion from thread 2"}]}}' > "${MEM_HOME}/r2.jsonl"
  printf '%s\n' '{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"Final result from thread 3"}}' > "${MEM_HOME}/r3.jsonl"
  printf '%s\n' '{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"Old thread 4 should be excluded"}}' > "${MEM_HOME}/r4.jsonl"
  python3 - "${MEM_HOME}/state_5.sqlite" "${MEM_HOME}/memories_1.sqlite" "$MEM_WS" "$MEM_HOME" "$HOME" <<'PY'
import sqlite3, sys
sdb, mdb, ws, mhome, home = sys.argv[1:6]
c = sqlite3.connect(sdb)
c.execute("CREATE TABLE threads (id TEXT PRIMARY KEY, updated_at INTEGER, cwd TEXT, title TEXT, rollout_path TEXT, archived INTEGER DEFAULT 0)")
c.execute("INSERT INTO threads VALUES ('t-m1', 1796500400, ?, 'Auth Refactor', ?, 0)", (ws, f"{mhome}/r1.jsonl"))
c.execute("INSERT INTO threads VALUES ('t-m2', 1796500300, ?, 'Dark Mode UI',  ?, 0)", (ws, f"{mhome}/r2.jsonl"))
c.execute("INSERT INTO threads VALUES ('t-m3', 1796500200, ?, 'CI Fix',        ?, 0)", (ws, f"{mhome}/r3.jsonl"))
c.execute("INSERT INTO threads VALUES ('t-m4', 1796500100, ?, 'Ancient Chat',  ?, 0)", (ws, f"{mhome}/r4.jsonl"))
c.execute("INSERT INTO threads VALUES ('t-other', 1796500500, '/tmp/other-proj', 'Other Project', '', 0)")
c.execute("INSERT INTO threads VALUES ('t-home',  1796500500, ?, 'Home Scratch', '', 0)", (home,))
c.commit()
c.close()
mc = sqlite3.connect(mdb)
mc.execute("CREATE TABLE stage1_outputs (thread_id TEXT PRIMARY KEY, rollout_summary TEXT, raw_memory TEXT)")
mc.execute("INSERT INTO stage1_outputs VALUES ('t-m2', 'MemoryDB summary for Dark Mode', '')")
mc.commit()
mc.close()
PY
  MEM_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
  CODEX_HOME="$MEM_HOME" CODEX_CONSOLE_STANDALONE=1 PORT="$MEM_PORT" \
    node "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" >/dev/null 2>&1 &
  MEM_PID=$!
  for _ in $(seq 1 30); do
    if curl -fsS "http://127.0.0.1:${MEM_PORT}/healthz" >/dev/null 2>&1; then break; fi
    sleep 0.1
  done
  BIND_NEW_JSON="$(curl -fsS -X POST "http://127.0.0.1:${MEM_PORT}/api/bind?conv=conv-mem-new&workspace=${MEM_WS}&project=MemProj&model=antigravity-only")"
  BIND_NEW_CHECK="$(python3 -c '
import json, sys
pm = json.loads(sys.argv[1]).get("project_memory") or ""
print(
  "同项目近期其他对话记忆" in pm,
  "Auth Refactor" in pm and "Conclusion from thread 1" in pm,
  "Dark Mode UI" in pm and "MemoryDB summary for Dark Mode" in pm,
  "CI Fix" in pm and "Final result from thread 3" in pm,
  "Ancient Chat" not in pm,
  "Other Project" not in pm,
)
' "$BIND_NEW_JSON")"
  assert_eq "/api/bind new chat includes top 3 sibling threads + memories_1.sqlite and excludes 4th/other project" "True True True True True True" "$BIND_NEW_CHECK"

  BIND_RES_JSON="$(curl -fsS -X POST "http://127.0.0.1:${MEM_PORT}/api/bind?conv=conv-mem-res&workspace=${MEM_WS}&project=MemProj&session_id=t-m1&model=gpt-6.2-sol")"
  BIND_RES_CHECK="$(python3 -c '
import json, sys
pm = json.loads(sys.argv[1]).get("project_memory") or ""
print("Auth Refactor" not in pm, "Dark Mode UI" in pm, "Ancient Chat" in pm)
' "$BIND_RES_JSON")"
  assert_eq "/api/bind resuming t-m1 excludes self and pulls next 3 sibling threads" "True True True" "$BIND_RES_CHECK"

  BIND_HOME_JSON="$(curl -fsS -X POST "http://127.0.0.1:${MEM_PORT}/api/bind?conv=conv-mem-home&workspace=${HOME}&project=Home")"
  BIND_HOME_PM="$(python3 -c 'import json, sys; print(json.loads(sys.argv[1]).get("project_memory") or "")' "$BIND_HOME_JSON")"
  assert_eq "/api/bind on bare HOME returns empty project_memory" "" "$BIND_HOME_PM"
  kill "$MEM_PID" >/dev/null 2>&1 || true
  wait "$MEM_PID" >/dev/null 2>&1 || true

  # Zombie running-state deadlock recovery:
  # 1) Dead-PID running task -> POST /api/stop reaps it to cancelled (ok=true, cleanedStale=true)
  # 2) Dead-PID running child -> Bash set-status --status exited & POST /api/exit reap child and exit cleanly
  # 3) --force escape hatch exits a runner_pid=null stuck entry
  # 4) SIGTERM during execute triggers trap and writes status=cancelled
  python3 - "$STATUS_FILE_P1" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, "r", encoding="utf-8"))
d["runs"]["conv-zombie-stop"] = {"run_id": "conv-zombie-stop", "status": "ready", "workspace": "/tmp/ws-z1", "updated_at": 1796600000}
d["runs"]["run-1796600001-999991"] = {"run_id": "run-1796600001-999991", "conv_id": "conv-zombie-stop", "status": "running", "runner_pid": 999991, "workspace": "/tmp/ws-z1", "updated_at": 1796600001}
d["runs"]["conv-zombie-exit-bash"] = {"run_id": "conv-zombie-exit-bash", "status": "ready", "workspace": "/tmp/ws-z2", "updated_at": 1796600000}
d["runs"]["run-1796600002-999992"] = {"run_id": "run-1796600002-999992", "conv_id": "conv-zombie-exit-bash", "status": "running", "runner_pid": 999992, "workspace": "/tmp/ws-z2", "updated_at": 1796600002}
d["runs"]["conv-zombie-exit-node"] = {"run_id": "conv-zombie-exit-node", "status": "ready", "workspace": "/tmp/ws-z3", "updated_at": 1796600000}
d["runs"]["run-1796600003-999993"] = {"run_id": "run-1796600003-999993", "conv_id": "conv-zombie-exit-node", "status": "running", "runner_pid": 999993, "workspace": "/tmp/ws-z3", "updated_at": 1796600003}
d["runs"]["conv-force-exit"] = {"run_id": "conv-force-exit", "status": "running", "runner_pid": None, "workspace": "/tmp/ws-z4", "updated_at": 1796600000}
with open(p, "w", encoding="utf-8") as f:
    json.dump(d, f, ensure_ascii=False, indent=2)
PY
  Z_STOP_RES="$(curl -fsS -X POST "http://127.0.0.1:${P1_PORT}/api/stop?key=conv-zombie-stop")"
  Z_STOP_CHECK="$(python3 -c '
import json, sys
r = json.loads(sys.argv[1])
st = json.load(open(sys.argv[2]))["runs"]["run-1796600001-999991"]
print(r.get("ok"), r.get("cleanedStale"), r.get("killed"), st.get("status"))
' "$Z_STOP_RES" "$STATUS_FILE_P1")"
  assert_eq "POST /api/stop reaps dead-PID zombie running child to cancelled" "True True False cancelled" "$Z_STOP_CHECK"

  CODEX_HOME="$P1_HOME" "$RUNNER" set-status --status exited --run-id "conv-zombie-exit-bash" >/dev/null 2>&1
  Z_BASH_RC=$?
  Z_BASH_CHECK="$(python3 -c 'import json, sys; r=json.load(open(sys.argv[1]))["runs"]; print(r["conv-zombie-exit-bash"]["status"], r["run-1796600002-999992"]["status"])' "$STATUS_FILE_P1")"
  assert_eq "Bash set-status exited reaps dead-PID child and exits 0" "0" "$Z_BASH_RC"
  assert_eq "Bash set-status exited marks parent exited and dead child cancelled" "exited cancelled" "$Z_BASH_CHECK"

  Z_NODE_HTTP="$(curl -s -o /dev/null -w "%{http_code}" -X POST "http://127.0.0.1:${P1_PORT}/api/exit?key=conv-zombie-exit-node")"
  Z_NODE_CHECK="$(python3 -c 'import json, sys; r=json.load(open(sys.argv[1]))["runs"]; print(r["conv-zombie-exit-node"]["status"], r["run-1796600003-999993"]["status"])' "$STATUS_FILE_P1")"
  assert_eq "POST /api/exit reaps dead-PID child and returns HTTP 200" "200" "$Z_NODE_HTTP"
  assert_eq "POST /api/exit marks parent exited and dead child cancelled" "exited cancelled" "$Z_NODE_CHECK"

  CODEX_HOME="$P1_HOME" "$RUNNER" set-status --status exited --run-id "conv-force-exit" --force >/dev/null 2>&1
  assert_eq "Bash set-status exited --force clears runner_pid=null stuck entry" "0" "$?"

  # SIGTERM trap writes cancelled status when run-codex.sh is terminated mid-run
  SIG_HOME="${TMP_ROOT}/sig_codex_home"
  SIG_BIN="${TMP_ROOT}/sig_bin"
  SIG_WS="${TMP_ROOT}/sig_ws"
  mkdir -p "$SIG_HOME" "$SIG_BIN" "$SIG_WS"
  cat > "${SIG_BIN}/codex" <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == "exec" && "${2:-}" == "--help" ]]; then
  echo "Usage: codex exec --json --output-last-message --skip-git-repo-check"
  exit 0
fi
sleep 15
MOCK
  chmod +x "${SIG_BIN}/codex"
  PATH="${SIG_BIN}:${PATH}" CODEX_HOME="$SIG_HOME" "$RUNNER" execute "$SIG_WS" --conv-id "conv-sig-1" --prompt "long task" >/dev/null 2>&1 &
  SIG_RUNNER_PID=$!
  for _ in $(seq 1 40); do
    if [[ -f "${SIG_HOME}/antigravity-codex-status.json" ]] && grep -q '"status": "running"' "${SIG_HOME}/antigravity-codex-status.json" 2>/dev/null; then
      break
    fi
    sleep 0.05
  done
  kill -TERM "$SIG_RUNNER_PID" 2>/dev/null || true
  wait "$SIG_RUNNER_PID" 2>/dev/null || true
  SIG_STATUS="$(python3 -c 'import json, sys; r=json.load(open(sys.argv[1]))["runs"]; vals=[v.get("status") for k,v in r.items() if k.startswith("run-")]; print(vals[0] if vals else "")' "${SIG_HOME}/antigravity-codex-status.json" 2>/dev/null || true)"
  assert_eq "SIGTERM during run-codex.sh writes cancelled status via signal trap" "cancelled" "$SIG_STATUS"

  kill "$P1_PID" >/dev/null 2>&1 || true
  wait "$P1_PID" >/dev/null 2>&1 || true
fi

if command -v node >/dev/null 2>&1; then
  echo "=== Test 34: Quota background live refresh & non-regression + auth not-logged-in priority ==="
  Q_HOME="${TMP_ROOT}/quota_fresh_home"
  Q_BIN="${TMP_ROOT}/quota_fresh_bin"
  mkdir -p "${Q_HOME}/sessions/2026/12/12" "$Q_BIN"
  cat > "${Q_HOME}/sessions/2026/12/12/rollout-old.jsonl" <<'JSONL'
{"timestamp":"2026-12-12T01:02:06.570Z","payload":{"rate_limits":{"primary":{"used_percent":1,"window_minutes":10080,"resets_at":1797556564},"secondary":null,"plan_type":"prolite"}}}
JSONL
  cat > "${Q_BIN}/codex" <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == "login" && "${2:-}" == "status" ]]; then
  echo "Not logged in"
  exit 0
fi
if [[ "${1:-}" == "app-server" ]]; then
  while IFS= read -r line; do
    if [[ "$line" == *'"id":1'* ]]; then
      echo '{"id":1,"result":{"serverInfo":{"name":"mock"}}}'
    elif [[ "$line" == *'"id":2'* ]]; then
      echo '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":0,"windowDurationMins":10080,"resetsAt":1897656156},"secondary":null,"planType":"prolite"}}}'
      exit 0
    fi
  done
fi
MOCK
  chmod +x "${Q_BIN}/codex"
  Q_TEST_OUT="$(CODEX_HOME="$Q_HOME" CODEX_BIN="${Q_BIN}/codex" node --input-type=module -e '
    import fs from "node:fs";
    import path from "node:path";
    import { pathToFileURL } from "node:url";
    const src = fs.readFileSync(process.argv[1], "utf8");
    const tmpMod = path.join(process.argv[2], "server_quota_test.mjs");
    fs.writeFileSync(tmpMod, src.replace(/\nstart\(\);\s*$/, "\nexport { getCodexQuota, checkCodexAuth, isQuotaNewerOrEqual };"));
    const api = await import(pathToFileURL(tmpMod));
    const first = await api.getCodexQuota(false);
    let live = first.quota;
    for (let i = 0; i < 40; i++) {
      await new Promise((r) => setTimeout(r, 50));
      const next = await api.getCodexQuota(false);
      if (next.quota && next.quota.source === "live") { live = next.quota; break; }
    }
    // Older rollout must NOT replace newer live snapshot
    const oldRollout = { source: "rollout", sampled_at: Math.floor(Date.now() / 1000) - 3600 };
    const newerLive = { source: "live", sampled_at: Math.floor(Date.now() / 1000) };
    const allowDowngrade = api.isQuotaNewerOrEqual(oldRollout, newerLive);
    // Auth check with exit 0 + "Not logged in" must still report loggedIn=false
    await api.checkCodexAuth();
    let auth = null;
    for (let i = 0; i < 40; i++) {
      await new Promise((r) => setTimeout(r, 50));
      auth = await api.checkCodexAuth();
      if (auth.checkedAt) break;
    }
    console.log(JSON.stringify({
      liveSource: live && live.source,
      liveRem: live && live.windows && live.windows[0] && live.windows[0].remaining_percent,
      allowDowngrade,
      authLoggedIn: auth && auth.loggedIn,
    }));
  ' "${REPO_ROOT}/plugin/sidecars/codex-console/server.mjs" "$TMP_ROOT" 2>/dev/null || true)"
  assert_contains "Background live quota refresh upgrades stale rollout to live" '"liveSource":"live"' "$Q_TEST_OUT"
  assert_contains "Background live quota refresh reflects reset 100%" '"liveRem":100' "$Q_TEST_OUT"
  assert_contains "Older rollout never downgrades newer live quota" '"allowDowngrade":false' "$Q_TEST_OUT"
  assert_contains "Exit-0 Not logged in still reports loggedIn=false" '"authLoggedIn":false' "$Q_TEST_OUT"
fi

echo ""
echo "Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed."
if [[ "$FAIL_COUNT" -ne 0 ]]; then
  exit 1
fi
