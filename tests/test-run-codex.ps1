#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Regression test suite for run-codex.ps1 and install.ps1 on Windows.
#>

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$installer = Join-Path $repoRoot "plugin\install.ps1"

$tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("antigravity-codex-ps-test-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmpRoot -Force | Out-Null

# Copy plugin into temp dir so running tests never modifies tracked repo files
Copy-Item -Path (Join-Path $repoRoot "plugin") -Destination (Join-Path $tmpRoot "plugin") -Recurse -Force
$runner = Join-Path $tmpRoot "plugin\skills\codex\scripts\run-codex.ps1"

$script:pass = 0
$script:fail = 0

function Assert-Eq([string]$Name, [string]$Expected, [string]$Actual) {
  if ($Expected -eq $Actual) {
    Write-Output "  [PASS] $Name"
    $script:pass++
  } else {
    Write-Error "  [FAIL] $Name : expected='$Expected' actual='$Actual'" -ErrorAction Continue
    $script:fail++
  }
}

function Assert-Contains([string]$Name, [string]$Needle, [string]$Haystack) {
  if ($Haystack -and $Haystack.Contains($Needle)) {
    Write-Output "  [PASS] $Name"
    $script:pass++
  } else {
    Write-Error "  [FAIL] $Name : expected '$Needle' in '$Haystack'" -ErrorAction Continue
    $script:fail++
  }
}

function Assert-NotContains([string]$Name, [string]$Needle, [string]$Haystack) {
  if (-not ($Haystack -and $Haystack.Contains($Needle))) {
    Write-Output "  [PASS] $Name"
    $script:pass++
  } else {
    Write-Error "  [FAIL] $Name : did NOT expect '$Needle' in '$Haystack'" -ErrorAction Continue
    $script:fail++
  }
}

try {
  if ((Get-Command node -ErrorAction SilentlyContinue) -and (Get-Command python -ErrorAction SilentlyContinue)) {
    & node --test (Join-Path $PSScriptRoot "test-console-windows.mjs")
    Assert-Eq "Windows console regression tests" "0" "$LASTEXITCODE"
  }

  $mockBin = Join-Path $tmpRoot "bin"
  New-Item -ItemType Directory -Path $mockBin -Force | Out-Null
  $argsLog = Join-Path $tmpRoot "mock_args.log"

  $mockCodex = @'
@echo off
setlocal enabledelayedexpansion
if "%~1"=="--version" (
  echo codex-cli 0.171.0-mock
  exit /b 0
)
if "%~1"=="login" if "%~2"=="status" (
  if "%MOCK_LOGIN_FAIL%"=="1" (
    echo Not logged in 1>&2
    exit 1
  )
  echo Logged in using Mock
  exit 0
)
if "%~1"=="exec" if "%~2"=="--help" (
  echo Usage: codex exec [OPTIONS] [PROMPT]
  echo   --approve-for-me
  echo   --ignore-user-config
  if not "%MOCK_NO_JSON%"=="1" echo   --json
  if not "%MOCK_NO_SCHEMA%"=="1" echo   --output-schema
  if not "%MOCK_NO_WORKTREE%"=="1" echo   --worktree
  exit 0
)
echo %*>>"%MOCK_ARGS_LOG%"
set "OUT_FILE="
set "IS_JSON=0"
set "PREV="
for %%A in (%*) do (
  if "!PREV!"=="-o" set "OUT_FILE=%%~A"
  if "%%~A"=="--json" set "IS_JSON=1"
  set "PREV=%%~A"
)
set "SID=11111111-2222-3333-4444-555555555555"
if defined MOCK_SESSION_ID set "SID=%MOCK_SESSION_ID%"
if not "%MOCK_NO_SESSION%"=="1" (
  if "!IS_JSON!"=="1" (
    echo {"type":"thread.started","thread_id":"!SID!"}
  ) else (
    echo session id: !SID!
  )
)
if defined MOCK_EXTRA_LOG (
  echo !MOCK_EXTRA_LOG!
)
if "!IS_JSON!"=="1" if "%MOCK_EMIT_USAGE%"=="1" (
  echo {"type":"turn.completed","usage":{"input_tokens":1200,"cached_input_tokens":800,"output_tokens":350}}
)
if not "!OUT_FILE!"=="" if not "%MOCK_NO_SUMMARY%"=="1" (
  echo Mock summary completed.>"!OUT_FILE!"
)
exit 0
'@
  $mockCodexCrlf = ($mockCodex -replace "`r?`n", "`r`n")
  [System.IO.File]::WriteAllText((Join-Path $mockBin "codex.cmd"), $mockCodexCrlf, [System.Text.UTF8Encoding]::new($false))

  $origPath = $env:Path
  $env:Path = "$mockBin;$env:Path"
  $env:MOCK_ARGS_LOG = $argsLog

  $workspace = Join-Path $tmpRoot "workspace"
  New-Item -ItemType Directory -Path $workspace -Force | Out-Null
  $planFile = Join-Path $tmpRoot "plan.md"
  [System.IO.File]::WriteAllText($planFile, "# Test Plan`n", [System.Text.UTF8Encoding]::new($false))

  Write-Output "=== Test 1: TOML top-level vs [profiles.*] scoping ==="
  $codexHome1 = Join-Path $tmpRoot "codex_home_1"
  New-Item -ItemType Directory -Path $codexHome1 -Force | Out-Null
  $toml1 = @"
service_tier = "priority"

[profiles.dev]
model = "profile-only-model"

[other_table]
respect_system_proxy = true
"@
  [System.IO.File]::WriteAllText((Join-Path $codexHome1 "config.toml"), $toml1, [System.Text.UTF8Encoding]::new($false))
  $cache1 = '{"models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","visibility":"list","supported_reasoning_levels":[{"effort":"low"},{"effort":"high"}]}]}'
  [System.IO.File]::WriteAllText((Join-Path $codexHome1 "models_cache.json"), $cache1, [System.Text.UTF8Encoding]::new($false))

  $env:CODEX_HOME = $codexHome1
  $optsOut = (& $runner list-options) -join "`n"
  Assert-Contains "top-level default_model is default" "- default_model: default" $optsOut
  Assert-NotContains "profile model does not leak" "profile-only-model" $optsOut
  Assert-Contains "visible model listed" "gpt-6.2-sol (GPT-6.2-Sol)" $optsOut

  Write-Output "=== Test 2: Fail-closed -Worktree ==="
  if (Test-Path $argsLog) { Remove-Item $argsLog -Force }
  $env:MOCK_NO_WORKTREE = "1"
  $wtOut = (& pwsh -NoProfile -File $runner execute $workspace $planFile -Worktree 2>&1) -join "`n"
  $wtRc = $LASTEXITCODE
  $env:MOCK_NO_WORKTREE = ""
  Assert-Eq "-Worktree fails on non-git dir" "2" "$wtRc"
  Assert-Contains "-Worktree error message" "requires a Git repository" $wtOut

  Write-Output "=== Test 3: Session ID capture & pinned resume ==="
  $pinnedOut = Join-Path $tmpRoot "pinned\last.md"
  $env:MOCK_SESSION_ID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
  & $runner execute $workspace $planFile $pinnedOut | Out-Null
  $savedSid = (Get-Content -LiteralPath (Join-Path $tmpRoot "pinned\last.session_id") -Raw).Trim()
  Assert-Eq "session ID saved" "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" $savedSid

  if (Test-Path $argsLog) { Remove-Item $argsLog -Force }
  & $runner resume $workspace $planFile $pinnedOut | Out-Null
  $resArgs = (Get-Content -LiteralPath $argsLog -Raw)
  Assert-Contains "resume uses pinned session ID" "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" $resArgs
  Assert-NotContains "resume omits --last when pinned" "--last" $resArgs

  # Stale session & summary reset on new execute without session/summary
  $env:MOCK_NO_SESSION = "1"
  $env:MOCK_NO_SUMMARY = "1"
  $taskBOut = (& $runner execute $workspace $planFile $pinnedOut) -join "`n"
  $env:MOCK_NO_SESSION = ""
  $env:MOCK_NO_SUMMARY = ""
  Assert-NotContains "stale summary not reprinted" "Mock summary completed." $taskBOut
  Assert-Eq "stale session_id removed" "False" "$(Test-Path -LiteralPath (Join-Path $tmpRoot 'pinned\last.session_id'))"

  # Resume fails closed without pinned session ID unless -Last is passed
  $resFailOut = (& pwsh -NoProfile -File $runner resume $workspace $planFile $pinnedOut 2>&1) -join "`n"
  $resFailRc = $LASTEXITCODE
  Assert-Eq "resume fails closed without pinned session ID" "2" "$resFailRc"
  Assert-Contains "resume fail-closed message" "No pinned session ID found" $resFailOut

  # Explicit -Last overrides an existing .session_id file
  $env:MOCK_SESSION_ID = "11111111-1111-1111-1111-111111111111"
  & $runner execute $workspace $planFile $pinnedOut | Out-Null
  if (Test-Path $argsLog) { Remove-Item $argsLog -Force }
  & $runner resume $workspace $planFile $pinnedOut -Last | Out-Null
  $lastArgs = Get-Content -LiteralPath $argsLog -Raw
  Assert-Contains "resume with -Last passes --last" "--last" $lastArgs
  Assert-NotContains "resume with -Last ignores pinned ID" "11111111-1111-1111-1111-111111111111" $lastArgs

  # Mutual exclusion: -Session + -Last fails closed and preserves summary
  [System.IO.File]::WriteAllText($pinnedOut, "Keep this summary", [System.Text.UTF8Encoding]::new($false))
  $mutexOut = (& pwsh -NoProfile -File $runner resume $workspace $planFile $pinnedOut -Session "abc12345" -Last 2>&1) -join "`n"
  $mutexRc = $LASTEXITCODE
  Assert-Eq "-Session + -Last fails closed" "2" "$mutexRc"
  Assert-Contains "-Session + -Last error message" "mutually exclusive" $mutexOut
  Assert-Contains "summary preserved on failed resume" "Keep this summary" (Get-Content -LiteralPath $pinnedOut -Raw)

  # JSON mode: spoofed thread.started in tool output does not overwrite real thread_id
  $mixedOut = Join-Path $tmpRoot "mixed\last.md"
  $env:MOCK_SESSION_ID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
  $env:MOCK_EXTRA_LOG = '{"type":"item.completed","item":{"aggregated_output":"thread.started bbbbbbbb-cccc-dddd-eeee-ffffffffffff"}}'
  & $runner execute $workspace $planFile $mixedOut | Out-Null
  $env:MOCK_EXTRA_LOG = ""
  Assert-Eq "json mode keeps authoritative thread.started ID" "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" ((Get-Content -LiteralPath (Join-Path $tmpRoot "mixed\last.session_id") -Raw).Trim())

  # Legacy non-json text mode: literal thread.started line does not overwrite session id header
  $legacyOut = Join-Path $tmpRoot "legacy\last.md"
  $env:MOCK_NO_JSON = "1"
  $env:MOCK_SESSION_ID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
  $env:MOCK_EXTRA_LOG = '{"type":"thread.started","thread_id":"bbbbbbbb-cccc-dddd-eeee-ffffffffffff"}'
  & $runner execute $workspace $planFile $legacyOut | Out-Null
  $env:MOCK_NO_JSON = ""
  $env:MOCK_EXTRA_LOG = ""
  Assert-Eq "legacy text mode ignores spoofed thread.started JSON" "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" ((Get-Content -LiteralPath (Join-Path $tmpRoot "legacy\last.session_id") -Raw).Trim())

  Write-Output "=== Test 4: Strict read-only review ==="
  if (Test-Path $argsLog) { Remove-Item $argsLog -Force }
  & $runner review $workspace $planFile | Out-Null
  $revArgs = (Get-Content -LiteralPath $argsLog -Raw)
  Assert-Contains "review uses -s read-only" "-s read-only" $revArgs
  Assert-NotContains "review omits workspace-write" "workspace-write" $revArgs

  Write-Output "=== Test 5: End-to-end install.ps1 ==="
  $fakeHome = Join-Path $tmpRoot "fake_home"
  New-Item -ItemType Directory -Path $fakeHome -Force | Out-Null
  & $installer -TargetHome $fakeHome | Out-Null
  $installedSkill = Get-Content -LiteralPath (Join-Path $fakeHome ".gemini\config\plugins\codex-collaborator\skills\codex\SKILL.md") -Raw
  $installedRules = Get-Content -LiteralPath (Join-Path $fakeHome ".gemini\config\plugins\codex-collaborator\rules\AGENTS.md") -Raw
  Assert-NotContains "no <USER_HOME> placeholder left" "<USER_HOME>" $installedSkill
  Assert-Contains "switched to run-codex.ps1" "run-codex.ps1" $installedSkill
  Assert-Contains "synced live model cache" "gpt-6.2-sol (GPT-6.2-Sol)" $installedSkill
  Assert-NotContains "no <USER_HOME> left in rules/AGENTS.md" "<USER_HOME>" $installedRules
  Assert-Contains "synced live options into rules/AGENTS.md" "gpt-6.2-sol (GPT-6.2-Sol)" $installedRules

  Assert-NotContains "Windows examples use native parameter names" "--conv-id" $installedSkill
  if (Get-Command python -ErrorAction SilentlyContinue) {
    $pickerHome = Join-Path $tmpRoot "picker_home"
    New-Item -ItemType Directory -Path $pickerHome | Out-Null
    $oldEncoding = $env:PYTHONIOENCODING
    try {
      $env:CODEX_HOME = $pickerHome
      $env:PYTHONIOENCODING = "gbk"
      $fixture = @"
import sqlite3, sys
db, ws = sys.argv[1:3]
c = sqlite3.connect(db)
c.execute("CREATE TABLE threads(id, cwd, title, updated_at, archived)")
c.execute("CREATE TABLE project_roots(project_id, path, position)")
c.execute("CREATE TABLE projects(id, name, position)")
c.execute("INSERT INTO projects VALUES(1, 'project', 0)")
c.execute("INSERT INTO project_roots VALUES(1, ?, 0)", (ws,))
c.execute("INSERT INTO threads VALUES('s1', ?, '中文标题', 1, 0)", (sys.argv[3],))
c.execute("INSERT INTO threads VALUES('s2', ?, 'Other', 2, 0)", (ws+'-other',))
c.commit()
"@
      & python -c $fixture (Join-Path $pickerHome "state_5.sqlite") $workspace ("\\?\" + $workspace)
      $sessions = (& pwsh -NoProfile -File $runner list-sessions $workspace) -join "`n"
      Assert-Contains "extended Windows path resolves the original title" "中文标题" $sessions
      Assert-NotContains "exclude sibling workspace" "s2 |" $sessions
      $outside = (& pwsh -NoProfile -File $runner list-sessions -Unassigned) -join "`n"
      Assert-Contains "unassigned retains unrelated sessions" "s2 |" $outside
      Assert-NotContains "project history stays assigned" "s1 |" $outside
      $cache = @{ models = @(1..100 | ForEach-Object { @{slug="example-$_"; display_name="model-$_"; visibility="list"} }) }
      $cache | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $pickerHome "models_cache.json")
      $installedDir = Join-Path $fakeHome ".gemini\config\plugins\codex-collaborator"
      & pwsh -NoProfile -File (Join-Path $installedDir "skills\codex\scripts\run-codex.ps1") sync-options | Out-Null
      $body = (Get-Content (Join-Path $installedDir "skills\codex\SKILL.md") -Raw) -replace '(?s)^---\r?\n.*?\r?\n---\r?\n', ''
      Assert-Eq "large catalog fits skill budget" "True" "$([Text.Encoding]::UTF8.GetByteCount($body) -le 24000)"
      Assert-Contains "review phase retained" "Phase 4" $body
    } finally {
      $env:CODEX_HOME = $codexHome1
      $env:PYTHONIOENCODING = $oldEncoding
    }
  }

  Write-Output "=== Test 6: Shared workspace (init-shared & fork) ==="
  $sharedWs = Join-Path $tmpRoot "shared_ws"
  New-Item -ItemType Directory -Path $sharedWs -Force | Out-Null
  & $runner init-shared $sharedWs | Out-Null
  Assert-Eq "init-shared created AGENTS.md" "True" "$(Test-Path -LiteralPath (Join-Path $sharedWs 'AGENTS.md'))"
  Assert-Eq "init-shared created .agents/state.md" "True" "$(Test-Path -LiteralPath (Join-Path $sharedWs '.agents\state.md'))"
  Assert-Eq "init-shared created .agents/hooks.json" "True" "$(Test-Path -LiteralPath (Join-Path $sharedWs '.agents\hooks.json'))"

  $forkFailOut = (& pwsh -NoProfile -File $runner fork $sharedWs $planFile (Join-Path $tmpRoot "fork_no_sid.md") 2>&1) -join "`n"
  $forkFailRc = $LASTEXITCODE
  Assert-Eq "fork fails closed without session ID" "2" "$forkFailRc"
  Assert-Contains "fork fail-closed message" "source session ID" $forkFailOut

  if (Test-Path $argsLog) { Remove-Item $argsLog -Force }
  $forkOut = Join-Path $tmpRoot "forked\last.md"
  $env:MOCK_SESSION_ID = "ffffffff-eeee-dddd-cccc-bbbbbbbbbbbb"
  & $runner fork $sharedWs $planFile $forkOut -Session "sess-active-1" | Out-Null
  $forkArgs = Get-Content -LiteralPath $argsLog -Raw
  Assert-Contains "fork invokes codex exec fork" "fork" $forkArgs
  Assert-Contains "fork passes source session ID" "sess-active-1" $forkArgs
  Assert-Eq "fork saves new session ID" "ffffffff-eeee-dddd-cccc-bbbbbbbbbbbb" ((Get-Content -LiteralPath (Join-Path $tmpRoot "forked\last.session_id") -Raw).Trim())

  $env:CODEX_HOME = Join-Path $tmpRoot "sync-home"
  New-Item -ItemType Directory -Path $env:CODEX_HOME | Out-Null
  $syncFile = Join-Path $env:CODEX_HOME "antigravity-codex-status.json"
  $syncOut = Join-Path $tmpRoot "sync.md"
  $syncRuns = @{
    "conv-sync" = @{ binding_id = "b1"; ws_key = $workspace; status = "ready"; session_id = "original"; session_title = "旧标题"; updated_at = 1 }
    "run-other" = @{ conv_id = "conv-sync"; binding_id = "b2"; started_at = 4102444800; status = "done" }
    "run-dead" = @{ status = "running"; runner_pid = 2147483647 }
    "run-stopping" = @{ status = "stopping"; runner_pid = 2147483647 }
  }
  @{ schema_version = 2; active_key = "run-dead"; runs = $syncRuns } | ConvertTo-Json -Depth 4 | Set-Content $syncFile
  $env:MOCK_SESSION_ID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
  & $runner execute $workspace $planFile $syncOut -ConvId "conv-sync" | Out-Null
  $sync = Get-Content $syncFile -Raw | ConvertFrom-Json
  Assert-Eq "同绑定 execute 切换线程，不受其他绑定影响" $env:MOCK_SESSION_ID $sync.runs.'conv-sync'.session_id
  Assert-Eq "新线程清空旧标题" "" $sync.runs.'conv-sync'.session_title
  foreach ($key in "run-dead", "run-stopping") {
    $dead = $sync.runs.$key
    Assert-Eq "收割 $key" "cancelled" $dead.status
    Assert-Eq "清理 $key 的 PID 和时间戳" "True" ($null -eq $dead.runner_pid -and $dead.finished_at -gt 0 -and $dead.finished_at -eq $dead.updated_at)
  }
  Assert-Eq "死亡进程不占用 active_key" "done" $sync.runs.($sync.active_key).status
  $env:MOCK_SESSION_ID = "ffffffff-eeee-dddd-cccc-bbbbbbbbbbbb"
  & $runner fork $workspace $planFile $syncOut -Session "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" -ConvId "conv-sync" | Out-Null
  $sync = Get-Content $syncFile -Raw | ConvertFrom-Json
  Assert-Eq "同绑定 fork 写入新线程" $env:MOCK_SESSION_ID $sync.runs.'conv-sync'.session_id
  # 将未来启动的子运行改为同绑定，模拟旧运行延迟落盘。
  $sync.runs.'run-other'.binding_id = "b1"
  $sync | ConvertTo-Json -Depth 6 | Set-Content $syncFile
  $env:MOCK_SESSION_ID = "11111111-2222-3333-4444-555555555555"
  & $runner execute $workspace $planFile $syncOut -ConvId "conv-sync" | Out-Null
  Assert-Eq "晚结束的旧运行不覆盖新线程" "ffffffff-eeee-dddd-cccc-bbbbbbbbbbbb" (Get-Content $syncFile -Raw | ConvertFrom-Json).runs.'conv-sync'.session_id
  $sync.runs.'conv-sync'.binding_id = ""
  $sync | ConvertTo-Json -Depth 6 | Set-Content $syncFile
  & $runner execute $workspace $planFile $syncOut -ConvId "conv-sync" | Out-Null
  Assert-Eq "无绑定 ID 时同工作区的新运行可切换线程" $env:MOCK_SESSION_ID (Get-Content $syncFile -Raw | ConvertFrom-Json).runs.'conv-sync'.session_id
  $env:CODEX_HOME = $codexHome1

  Write-Output "=== Test 7: doctor, -Structured, telemetry, cleanup-worktree ==="
  $docOk = (& pwsh -NoProfile -File $runner doctor 2>&1) -join "`n"
  Assert-Contains "doctor passes on healthy mock env" "Doctor passed" $docOk
  Assert-Contains "doctor reports --output-schema" "--output-schema" $docOk

  $env:MOCK_LOGIN_FAIL = "1"
  $docFail = (& pwsh -NoProfile -File $runner doctor 2>&1) -join "`n"
  $docFailRc = $LASTEXITCODE
  $env:MOCK_LOGIN_FAIL = ""
  Assert-Eq "doctor fails with exit 1 when not logged in" "1" "$docFailRc"
  Assert-Contains "doctor failure mentions codex auth" "[FAIL] codex auth" $docFail

  if (Test-Path $argsLog) { Remove-Item $argsLog -Force }
  $structOut = Join-Path $tmpRoot "structured\last.md"
  $env:MOCK_EMIT_USAGE = "1"
  $structStdout = (& pwsh -NoProfile -File $runner execute $workspace $planFile $structOut -Structured 2>&1) -join "`n"
  $env:MOCK_EMIT_USAGE = ""
  $structArgs = Get-Content -LiteralPath $argsLog -Raw
  Assert-Contains "-Structured passes --output-schema" "--output-schema" $structArgs
  Assert-Contains "-Structured uses bundled report.schema.json" "report.schema.json" $structArgs
  Assert-Contains "telemetry prints aggregated tokens" "tokens: input=1200 (cached=800) output=350 total=1550" $structStdout

  $wtRepo = Join-Path $tmpRoot "wt_repo"
  $wtLinked = Join-Path $tmpRoot "wt_linked"
  New-Item -ItemType Directory -Path $wtRepo -Force | Out-Null
  & git -C $wtRepo init -q
  & git -C $wtRepo config user.email "test@example.com"
  & git -C $wtRepo config user.name "Test User"
  [System.IO.File]::WriteAllText((Join-Path $wtRepo "README.md"), "init`n", [System.Text.UTF8Encoding]::new($false))
  & git -C $wtRepo add README.md
  & git -C $wtRepo commit -q -m "init"
  & git -C $wtRepo worktree add -q -b codex/test-wt $wtLinked

  $mainCleanOut = (& pwsh -NoProfile -File $runner cleanup-worktree $wtRepo 2>&1) -join "`n"
  $mainCleanRc = $LASTEXITCODE
  Assert-Eq "cleanup-worktree refuses main repo checkout" "2" "$mainCleanRc"
  Assert-Contains "cleanup-worktree main repo error" "Refusing to remove main Git repository" $mainCleanOut

  [System.IO.File]::WriteAllText((Join-Path $wtLinked "dirty.txt"), "uncommitted`n", [System.Text.UTF8Encoding]::new($false))
  $dirtyCleanOut = (& pwsh -NoProfile -File $runner cleanup-worktree $wtLinked 2>&1) -join "`n"
  $dirtyCleanRc = $LASTEXITCODE
  Assert-Eq "cleanup-worktree refuses dirty worktree" "2" "$dirtyCleanRc"
  Assert-Contains "cleanup-worktree dirty error" "uncommitted changes" $dirtyCleanOut

  Remove-Item -LiteralPath (Join-Path $wtLinked "dirty.txt") -Force
  $cleanOk = (& pwsh -NoProfile -File $runner cleanup-worktree $wtLinked -DeleteBranch 2>&1) -join "`n"
  Assert-Contains "cleanup-worktree removes clean worktree" "Removed worktree" $cleanOk
  Assert-Contains "cleanup-worktree deletes merged branch" "Deleted branch: codex/test-wt" $cleanOk
  Assert-Eq "linked worktree directory removed" "False" "$(Test-Path -LiteralPath $wtLinked)"

  # Inline -Prompt fast path (no separate plan file needed) & mutual exclusion
  $inlineOut = (& pwsh -NoProfile -File $runner resume $workspace -Session "sess-active-1" -Prompt "Start all 5 widgets" 2>&1) -join "`n"
  Assert-Contains "-Prompt fast path runs resume cleanly" "Completed cleanly" $inlineOut

  $inlineMutexOut = (& pwsh -NoProfile -File $runner execute $workspace $planFile -Prompt "Conflicting prompt" 2>&1) -join "`n"
  $inlineMutexRc = $LASTEXITCODE
  Assert-Eq "input file + -Prompt fails closed" "2" "$inlineMutexRc"
  Assert-Contains "input file + -Prompt error" "mutually exclusive" $inlineMutexOut

  Write-Output "=== Test 8: Adversarial review, -Base, install.ps1 -DryRun & -Uninstall ==="
  if (Test-Path $argsLog) { Remove-Item $argsLog -Force }
  $advOut = (& pwsh -NoProfile -File $runner review $wtRepo -Base HEAD -Adversarial 2>&1) -join "`n"
  $advArgs = Get-Content -LiteralPath $argsLog -Raw
  Assert-Contains "-Adversarial runs in read-only sandbox" "-s read-only" $advArgs
  Assert-Contains "-Adversarial uses Red-Team header" "Red-Team Adversarial" $advArgs
  Assert-Contains "-Adversarial reports adversarial=on" "adversarial=on" $advOut
  Assert-Contains "-Base reports base=HEAD" "base=HEAD" $advOut

  $dryHome = Join-Path $tmpRoot "dry_home"
  New-Item -ItemType Directory -Path $dryHome -Force | Out-Null
  $dryOut = (& pwsh -NoProfile -File $installer -TargetHome $dryHome -DryRun 2>&1) -join "`n"
  Assert-Contains "install.ps1 -DryRun prints preview" "[DRY-RUN]" $dryOut
  Assert-Eq "install.ps1 -DryRun creates nothing" "False" "$(Test-Path -LiteralPath (Join-Path $dryHome '.gemini'))"

  $uninstOut = (& pwsh -NoProfile -File $installer -TargetHome $fakeHome -Uninstall 2>&1) -join "`n"
  Assert-Contains "install.ps1 -Uninstall confirms removal" "Uninstalled antigravity-codex" $uninstOut
  Assert-Eq "install.ps1 -Uninstall removed plugin dir" "False" "$(Test-Path -LiteralPath (Join-Path $fakeHome '.gemini\config\plugins\codex-collaborator'))"

  Write-Output "=== Test 9: Safety boundary fault-injection tests (detached worktree & unmerged branch) ==="
  $wtDetached = Join-Path $tmpRoot "wt_detached"
  $prevEap9 = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  & git -C $wtRepo worktree add --detach $wtDetached HEAD *> $null
  Set-Content -LiteralPath (Join-Path $wtDetached "detached.txt") -Value "unique detached work" -Encoding UTF8
  & git -C $wtDetached add detached.txt *> $null
  & git -C $wtDetached commit -m "detached unique commit" *> $null
  $ErrorActionPreference = $prevEap9

  $detOut = (& pwsh -NoProfile -File $runner cleanup-worktree $wtDetached 2>&1) -join "`n"
  $detRc = $LASTEXITCODE
  Assert-Eq "cleanup-worktree refuses detached worktree with unreferenced commit" "2" "$detRc"
  Assert-Contains "detached worktree error mentions not reachable" "not reachable" $detOut
  Assert-Eq "detached worktree directory preserved on refusal" "True" "$(Test-Path -LiteralPath $wtDetached)"

  $detForceOut = (& pwsh -NoProfile -File $runner cleanup-worktree $wtDetached -Force 2>&1) -join "`n"
  Assert-Contains "cleanup-worktree -Force removes detached worktree" "Removed worktree" $detForceOut
  Assert-Eq "detached worktree directory removed with -Force" "False" "$(Test-Path -LiteralPath $wtDetached)"

  Write-Output "=== Test 10: Review file hash preservation (existing report, sibling logs, temp path) & relative workspace ==="
  $revGuardDir = Join-Path $tmpRoot "review_guard_ws"
  New-Item -ItemType Directory -Path $revGuardDir -Force | Out-Null
  $revRep = Join-Path $revGuardDir "existing_report.md"
  $revLog = Join-Path $revGuardDir "existing_report.log"
  $revSid = Join-Path $revGuardDir "existing_report.session_id"
  Set-Content -LiteralPath $revRep -Value "ORIGINAL USER REPORT" -Encoding UTF8
  Set-Content -LiteralPath $revLog -Value "ORIGINAL USER LOG" -Encoding UTF8
  Set-Content -LiteralPath $revSid -Value "user-own-sid" -Encoding UTF8
  $hRep0 = (Get-FileHash -LiteralPath $revRep -Algorithm SHA256).Hash
  $hLog0 = (Get-FileHash -LiteralPath $revLog -Algorithm SHA256).Hash
  $hSid0 = (Get-FileHash -LiteralPath $revSid -Algorithm SHA256).Hash

  $revExistOut = (& pwsh -NoProfile -File $runner review $revGuardDir $planFile $revRep 2>&1) -join "`n"
  $revExistRc = $LASTEXITCODE
  Assert-Eq "review refuses existing output even when sibling .log/.session_id exist" "2" "$revExistRc"
  Assert-Eq "existing report hash unchanged" $hRep0 (Get-FileHash -LiteralPath $revRep -Algorithm SHA256).Hash
  Assert-Eq "existing sibling .log hash unchanged" $hLog0 (Get-FileHash -LiteralPath $revLog -Algorithm SHA256).Hash
  Assert-Eq "existing sibling .session_id hash unchanged" $hSid0 (Get-FileHash -LiteralPath $revSid -Algorithm SHA256).Hash

  $revFreshRep = Join-Path $revGuardDir "fresh_report.md"
  $revFreshLog = Join-Path $revGuardDir "fresh_report.log"
  Set-Content -LiteralPath $revFreshLog -Value "DO NOT TOUCH SIBLING LOG" -Encoding UTF8
  $hFLog0 = (Get-FileHash -LiteralPath $revFreshLog -Algorithm SHA256).Hash
  & pwsh -NoProfile -File $runner review $revGuardDir $planFile $revFreshRep *> $null
  Assert-Eq "fresh review report created" "True" "$(Test-Path -LiteralPath $revFreshRep)"
  Assert-Eq "sibling .log untouched when review writes new report" $hFLog0 (Get-FileHash -LiteralPath $revFreshLog -Algorithm SHA256).Hash

  $revTmpExisting = Join-Path ([System.IO.Path]::GetTempPath()) ("codex-rev-guard-" + [guid]::NewGuid().ToString("N") + ".md")
  try {
    Set-Content -LiteralPath $revTmpExisting -Value "TEMP USER FILE" -Encoding UTF8
    $hTmp0 = (Get-FileHash -LiteralPath $revTmpExisting -Algorithm SHA256).Hash
    & pwsh -NoProfile -File $runner review $revGuardDir $planFile $revTmpExisting *> $null
    $revTmpRc = $LASTEXITCODE
    Assert-Eq "review refuses existing explicit output even inside system temp dir" "2" "$revTmpRc"
    Assert-Eq "existing explicit temp file hash unchanged" $hTmp0 (Get-FileHash -LiteralPath $revTmpExisting -Algorithm SHA256).Hash
  } finally {
    if (Test-Path -LiteralPath $revTmpExisting) { Remove-Item -LiteralPath $revTmpExisting -Force -ErrorAction SilentlyContinue }
  }

  Write-Output "=== Test 11: Same-repo dual-session binding & isolated exit ==="
  $dualWs = Join-Path $tmpRoot "dual_sess_ws"
  New-Item -ItemType Directory -Path $dualWs -Force | Out-Null
  $statusFile = Join-Path $env:CODEX_HOME "antigravity-codex-status.json"
  if (Test-Path -LiteralPath $statusFile) { Remove-Item -LiteralPath $statusFile -Force }
  & pwsh -NoProfile -File $runner set-status -Status ready -WorkspaceDir $dualWs -Project "DualRepo" -Session "sess-A" -SessionTitle "Session A" *> $null
  & pwsh -NoProfile -File $runner set-status -Status ready -WorkspaceDir $dualWs -Project "DualRepo" -Session "sess-B" -SessionTitle "Session B" *> $null
  $stAfterReady = Get-Content -LiteralPath $statusFile -Raw -Encoding UTF8 | ConvertFrom-Json
  $bySidReady = @{}
  foreach ($p in $stAfterReady.runs.PSObject.Properties) { $bySidReady[[string]$p.Value.session_id] = [string]$p.Value.status }
  Assert-Eq "same-repo dual set-status preserves sess-A" "ready" "$($bySidReady['sess-A'])"
  Assert-Eq "same-repo dual set-status preserves sess-B" "ready" "$($bySidReady['sess-B'])"

  & pwsh -NoProfile -File $runner set-status -Status exited -WorkspaceDir $dualWs -Session "sess-A" *> $null
  $stAfterExitA = Get-Content -LiteralPath $statusFile -Raw -Encoding UTF8 | ConvertFrom-Json
  $bySidExitA = @{}
  foreach ($p in $stAfterExitA.runs.PSObject.Properties) { $bySidExitA[[string]$p.Value.session_id] = [string]$p.Value.status }
  Assert-Eq "exiting sess-A marks sess-A exited" "exited" "$($bySidExitA['sess-A'])"
  Assert-Eq "exiting sess-A leaves sess-B ready" "ready" "$($bySidExitA['sess-B'])"

  # Shared session_id across two chats: -RunId must exit only conv-share-A
  & pwsh -NoProfile -File $runner set-status -Status ready -RunId "conv-share-A" -WorkspaceDir $dualWs -Project "DualRepo" -Session "shared-sid" *> $null
  & pwsh -NoProfile -File $runner set-status -Status ready -RunId "conv-share-B" -WorkspaceDir $dualWs -Project "DualRepo" -Session "shared-sid" *> $null
  & pwsh -NoProfile -File $runner set-status -Status exited -RunId "conv-share-A" -WorkspaceDir $dualWs -Session "shared-sid" *> $null
  $stShared = Get-Content -LiteralPath $statusFile -Raw -Encoding UTF8 | ConvertFrom-Json
  Assert-Eq "exiting conv-share-A marks conv-share-A exited" "exited" "$($stShared.runs.'conv-share-A'.status)"
  Assert-Eq "exiting conv-share-A leaves conv-share-B ready despite shared session_id" "ready" "$($stShared.runs.'conv-share-B'.status)"

  # Nonexistent target returns exit 3; running target returns exit 4
  & pwsh -NoProfile -File $runner set-status -Status exited -RunId "conv-missing" -WorkspaceDir $dualWs *> $null
  Assert-Eq "exiting missing run-id returns exit 3" "3" "$LASTEXITCODE"
  & pwsh -NoProfile -File $runner set-status -Status running -RunId "conv-run-1" -WorkspaceDir $dualWs -Project "DualRepo" *> $null
  & pwsh -NoProfile -File $runner set-status -Status exited -RunId "conv-run-1" -WorkspaceDir $dualWs *> $null
  Assert-Eq "exiting running task returns exit 4" "4" "$LASTEXITCODE"

  Write-Output "=== Test 12: antigravity-only hard block & show-session missing title column ==="
  & pwsh -NoProfile -File $runner set-status -Status ready -RunId "conv-agy-ps" -WorkspaceDir $dualWs -Project "DualRepo" -Model "antigravity-only" *> $null
  if (Test-Path $argsLog) { Remove-Item $argsLog -Force }
  $agyBlockOut = (& pwsh -NoProfile -File $runner execute $dualWs $planFile -ConvId "conv-agy-ps" 2>&1) -join "`n"
  $agyBlockRc = $LASTEXITCODE
  Assert-Eq "PS1 execute hard-blocked (exit 5) in antigravity-only mode" "5" "$agyBlockRc"
  Assert-Eq "PS1 zero Codex CLI calls in antigravity-only mode" "False" "$(Test-Path -LiteralPath $argsLog)"

  $pyForDb = Get-Command python -ErrorAction SilentlyContinue
  if (-not $pyForDb) { $pyForDb = Get-Command python3 -ErrorAction SilentlyContinue }
  if ($pyForDb) {
    $noTitleHome = Join-Path $tmpRoot "codex_home_notitle"
    New-Item -ItemType Directory -Path $noTitleHome -Force | Out-Null
    $noTitleRollout = Join-Path $noTitleHome "rollout-nt.jsonl"
    Set-Content -LiteralPath $noTitleRollout -Value '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"HELLO_WITHOUT_TITLE_COL"}]}}' -Encoding UTF8
    $noTitleDb = Join-Path $noTitleHome "state_5.sqlite"
    & $pyForDb.Source -c "import sqlite3, sys; c=sqlite3.connect(sys.argv[1]); c.execute('CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, cwd TEXT, name TEXT, model TEXT)'); c.execute('INSERT INTO threads VALUES (?, ?, ?, ?, ?)', ('sid-nt', sys.argv[2], sys.argv[3], 'SidebarOnlyName', 'gpt-6.2-sol')); c.commit(); c.close()" $noTitleDb $noTitleRollout $dualWs
    $origCodexHome = $env:CODEX_HOME
    $env:CODEX_HOME = $noTitleHome
    $ntOut = (& pwsh -NoProfile -File $runner show-session "sid-nt" 2>&1) -join "`n"
    $ntRc = $LASTEXITCODE
    $env:CODEX_HOME = $origCodexHome
    Assert-Eq "PS1 show-session succeeds without title column" "0" "$ntRc"
    Assert-Contains "PS1 show-session reads message without title column" "HELLO_WITHOUT_TITLE_COL" $ntOut

    Write-Output "=== Test 13: fail-closed status lock timeout (set-status & show-session -RunId) ==="
    $lockHome = Join-Path $tmpRoot "codex_home_lock"
    New-Item -ItemType Directory -Path $lockHome -Force | Out-Null
    $lockStatusFile = Join-Path $lockHome "antigravity-codex-status.json"
    $lockWriteLock = "$lockStatusFile.write.lock"
    $lockRollout = Join-Path $lockHome "rollout-lock.jsonl"
    Set-Content -LiteralPath $lockRollout -Value '{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"LOCK_TEST_MSG"}]}}' -Encoding UTF8
    $lockDb = Join-Path $lockHome "state_5.sqlite"
    & $pyForDb.Source -c "import sqlite3, sys; c=sqlite3.connect(sys.argv[1]); c.execute('CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, cwd TEXT, title TEXT, model TEXT)'); c.execute('INSERT INTO threads VALUES (?, ?, ?, ?, ?)', ('sid-lock-ps', sys.argv[2], sys.argv[3], 'LockTitle', 'gpt-6.2-sol')); c.commit(); c.close()" $lockDb $lockRollout $dualWs

    $env:CODEX_HOME = $lockHome
    & pwsh -NoProfile -File $runner set-status -Status ready -RunId "conv-base" -WorkspaceDir $dualWs -Project "BaseProj" *> $null
    $beforeHash = (Get-FileHash -LiteralPath $lockStatusFile -Algorithm SHA256).Hash
    Set-Content -LiteralPath $lockWriteLock -Value "999999" -Encoding ASCII

    $env:CODEX_STATUS_LOCK_TIMEOUT_MS = "300"
    $env:CODEX_STATUS_LOCK_TIMEOUT_S = "0.3"
    & pwsh -NoProfile -File $runner set-status -Status ready -RunId "conv-blocked-ps" -WorkspaceDir $dualWs -Project "BlockedProj" *> $null
    $psLockRc = $LASTEXITCODE
    $afterSetHash = (Get-FileHash -LiteralPath $lockStatusFile -Algorithm SHA256).Hash
    Assert-Eq "PS1 set-status fails closed (non-zero) when .write.lock is held" "True" "$($psLockRc -ne 0)"
    Assert-Eq "PS1 set-status lock timeout leaves status.json byte-for-byte unchanged" $beforeHash $afterSetHash
    Assert-Eq "PS1 set-status lock timeout preserves pre-held .write.lock" "True" "$(Test-Path -LiteralPath $lockWriteLock)"

    & pwsh -NoProfile -File $runner show-session "sid-lock-ps" -RunId "conv-sync-blocked-ps" *> $null
    $psSyncLockRc = $LASTEXITCODE
    $afterSyncHash = (Get-FileHash -LiteralPath $lockStatusFile -Algorithm SHA256).Hash
    Assert-Eq "PS1 show-session -RunId fails closed (non-zero) when .write.lock is held" "True" "$($psSyncLockRc -ne 0)"
    Assert-Eq "PS1 show-session -RunId lock timeout leaves status.json byte-for-byte unchanged" $beforeHash $afterSyncHash
    Assert-Eq "PS1 show-session -RunId lock timeout preserves pre-held .write.lock" "True" "$(Test-Path -LiteralPath $lockWriteLock)"

    Remove-Item -LiteralPath $lockWriteLock -Force -ErrorAction SilentlyContinue
    & pwsh -NoProfile -File $runner show-session "sid-lock-ps" -RunId "conv-sync-ok-ps" *> $null
    $psSyncOkRc = $LASTEXITCODE
    Assert-Eq "PS1 show-session -RunId succeeds once .write.lock is released" "0" "$psSyncOkRc"
    Remove-Item Env:CODEX_STATUS_LOCK_TIMEOUT_MS, Env:CODEX_STATUS_LOCK_TIMEOUT_S -ErrorAction SilentlyContinue
    $env:CODEX_HOME = $origCodexHome
  }

  Write-Output "=== Test 14: -Image forwarding & missing-image fail-closed ==="
  $imgFile = Join-Path $tmpRoot "mockup.png"
  Set-Content -LiteralPath $imgFile -Value "PNGDATA" -Encoding ASCII
  if (Test-Path $argsLog) { Remove-Item $argsLog -Force }
  & pwsh -NoProfile -File $runner execute $dualWs $planFile -Image $imgFile *> $null
  Assert-Eq "PS1 execute with -Image exits 0" "0" "$LASTEXITCODE"
  Assert-Contains "PS1 execute forwards --image path" "--image" (Get-Content -LiteralPath $argsLog -Raw)
  & pwsh -NoProfile -File $runner execute $dualWs $planFile -Image (Join-Path $tmpRoot "missing.png") *> $null
  Assert-Eq "PS1 execute with missing -Image fails closed with exit 2" "2" "$LASTEXITCODE"

  $env:Path = $origPath
  Write-Output ""
  Write-Output "Summary: $script:pass passed, $script:fail failed."
  if ($script:fail -ne 0) { exit 1 }
} finally {
  if (Test-Path $tmpRoot) {
    Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
  }
}
