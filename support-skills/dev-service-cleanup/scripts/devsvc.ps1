#requires -Version 5.1
<#
.SYNOPSIS
  Find forgotten dev services on Windows and judge whether they can be stopped.

.DESCRIPTION
  Scan (default) prints JSON: one item per service process tree, with the facts used to judge it
  and a suggested verdict:
    kill - nothing is using it and it has been left alone long enough
    ask  - mixed signals, the user decides
    keep - in use right now, or belongs to the agent session running this script
  Every scan also records activity in %LOCALAPPDATA%\dev-service-cleanup\activity.json, so later
  scans can say "seen active Xh ago" / "watched for Xh, never active".

  Stop mode re-checks every id (same pid AND same start time, not protected) before killing the tree.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File devsvc.ps1
  powershell -NoProfile -ExecutionPolicy Bypass -File devsvc.ps1 -Stop "1234@133730000000000000,wsl,docker:redis"
#>
[CmdletBinding()]
param(
  [string[]]$Stop,
  [double]$ActiveHours = 2,
  [double]$StaleHours = 24,
  [double]$OrphanStaleHours = 6,
  [double]$YoungHours = 1,
  [int]$SampleSeconds = 3
)

$ErrorActionPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false } catch {}
$now = Get-Date

# ---------- native helpers: another process's working directory, visible window titles ----------
$nativeOk = $true
if (-not ('DevSvcNative' -as [type])) {
  try {
    Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class DevSvcNative {
  [StructLayout(LayoutKind.Sequential)]
  struct PBI { public IntPtr ExitStatus, PebBaseAddress, AffinityMask, BasePriority, UniqueProcessId, InheritedFromUniqueProcessId; }
  [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int cls, ref PBI pbi, int len, out int ret);
  [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(int access, bool inherit, int pid);
  [DllImport("kernel32.dll")] static extern bool ReadProcessMemory(IntPtr h, IntPtr addr, byte[] buf, IntPtr size, out IntPtr read);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
  delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] static extern int GetWindowThreadProcessId(IntPtr h, out int pid);

  static byte[] Read(IntPtr h, IntPtr addr, int size) {
    byte[] buf = new byte[size]; IntPtr n;
    if (!ReadProcessMemory(h, addr, buf, (IntPtr)size, out n) || n.ToInt64() != size) return null;
    return buf;
  }
  // PEB -> RTL_USER_PROCESS_PARAMETERS -> CurrentDirectory.DosPath (x64 offsets)
  public static string GetCwd(int pid) {
    if (IntPtr.Size != 8) return null;
    IntPtr h = OpenProcess(0x0410, false, pid);
    if (h == IntPtr.Zero) return null;
    try {
      PBI pbi = new PBI(); int ret;
      if (NtQueryInformationProcess(h, 0, ref pbi, Marshal.SizeOf(typeof(PBI)), out ret) != 0) return null;
      byte[] b = Read(h, IntPtr.Add(pbi.PebBaseAddress, 0x20), 8); if (b == null) return null;
      IntPtr pp = new IntPtr(BitConverter.ToInt64(b, 0));
      b = Read(h, IntPtr.Add(pp, 0x38), 16); if (b == null) return null;
      int len = BitConverter.ToUInt16(b, 0);
      if (len <= 0 || len > 8192) return null;
      b = Read(h, new IntPtr(BitConverter.ToInt64(b, 8)), len); if (b == null) return null;
      return Encoding.Unicode.GetString(b);
    } catch { return null; } finally { CloseHandle(h); }
  }
  public static List<string> WindowTitles() {
    List<string> list = new List<string>();
    EnumWindows(delegate (IntPtr h, IntPtr l) {
      if (IsWindowVisible(h)) {
        StringBuilder sb = new StringBuilder(512);
        if (GetWindowText(h, sb, 512) > 0) { int p; GetWindowThreadProcessId(h, out p); list.Add(p + "\t" + sb.ToString()); }
      }
      return true;
    }, IntPtr.Zero);
    return list;
  }
}
'@
  } catch { $nativeOk = $false }
}
function Get-Cwd([int]$id) {
  if (-not $nativeOk) { return $null }
  try { $c = [DevSvcNative]::GetCwd($id); if ($c) { return $c.TrimEnd('\') } } catch {}
  $null
}

# ---------- process snapshot and tree helpers ----------
$procs = @(Get-CimInstance Win32_Process)
$byId = @{}
foreach ($p in $procs) { $byId[[int]$p.ProcessId] = $p }
$mySession = (Get-Process -Id $PID).SessionId

# A parent only counts if it is older than the child; otherwise the pid was reused after the real parent died.
function Get-Par($p) {
  if (-not $p) { return $null }
  $q = $byId[[int]$p.ParentProcessId]
  if ($q -and [int]$q.ProcessId -ne [int]$p.ProcessId -and $q.CreationDate -and $p.CreationDate -and $q.CreationDate -le $p.CreationDate) { return $q }
  $null
}
$kids = @{}
foreach ($p in $procs) {
  $q = Get-Par $p
  if ($q) {
    $k = [int]$q.ProcessId
    if (-not $kids.ContainsKey($k)) { $kids[$k] = New-Object System.Collections.ArrayList }
    [void]$kids[$k].Add($p)
  }
}
function Get-Tree([int]$rootId) {
  $out = New-Object System.Collections.ArrayList
  $queue = New-Object System.Collections.Queue
  $queue.Enqueue($rootId)
  $seen = @{}
  while ($queue.Count) {
    $x = [int]$queue.Dequeue()
    if ($seen[$x]) { continue }
    $seen[$x] = 1
    if ($byId[$x]) { [void]$out.Add($byId[$x]) }
    if ($kids.ContainsKey($x)) { foreach ($c in $kids[$x]) { $queue.Enqueue([int]$c.ProcessId) } }
  }
  $out.ToArray()
}
function Get-Key($p) {
  $t = 0
  if ($p.CreationDate) { $t = $p.CreationDate.ToFileTimeUtc() }
  '{0}@{1}' -f $p.ProcessId, $t
}

# ---------- process roles ----------
$rxAgentName = '^(claude|codex|opencode|gemini|qwen|aider|goose|amp|crush|kimi|iflow|cursor-agent)\.exe$'
$rxAgentNode = '(?i)claude-code|@anthropic-ai[\\/]claude|@openai[\\/]codex|opencode-ai|gemini-cli|@qwen-code'
$rxAgentHost = '^(DeepSeek Harness|Codex|ChatGPT)\.exe$'
$rxIde = '^(Code|Code - Insiders|Cursor|Windsurf|Trae|Trae CN|Kiro|Qoder|CodeBuddy|Antigravity|idea64|idea|webstorm64|pycharm64|goland64|rider64|clion64|phpstorm64|rubymine64|datagrip64|studio64|fleet|HBuilderX|devenv|zed|sublime_text)\.exe$'
$rxTermHost = '^(WindowsTerminal|OpenConsole|explorer|mintty|ConEmu64|ConEmuC64|Tabby|wezterm-gui|alacritty|Hyper|WaveTerm|Warp)\.exe$'
$rxShell = '^(cmd|powershell|pwsh|bash|sh|zsh|fish|nu|wsl)\.exe$'
$rxRuntime = '^(node|bun|deno|java|javaw|python\d*(\.\d+)?|pythonw|py|uv|uvx|poetry|pipenv|go|dotnet|php|ruby|cargo|esbuild|air|nodemon|npm|npx|pnpm|yarn|mvn|gradle)\.exe$'
$rxSystem = '^(svchost|services|taskhostw|taskeng|wininit|winlogon|userinit|sihost|RuntimeBroker)\.exe$'

$rxMcp = '(?i)(\bmcp\b|mcp-server|[-_]mcp\b|\bmcp[-_]|@modelcontextprotocol|context7)'
$rxBrowser = '^(chrome|msedge|chromium|chrome-headless-shell|brave)\.exe$'
$rxAutomation = '(?i)--remote-debugging-(port|pipe)|--headless|ms-playwright|puppeteer|agent-browser|playwright'
$rxDaemon = '(?i)GradleDaemon|KotlinCompileDaemon|org\.jetbrains\.kotlin\.daemon|MavenDaemon|\bmvnd\b'
$rxMidExe = '^(redis-server|mysqld|mariadbd|postgres|pg_ctl|mongod|mongos|nginx|memcached|etcd|consul|minio|erl|clickhouse-server|nats-server|influxd|mosquitto)\.exe$'
$rxMidJava = '(?i)nacos|org\.elasticsearch|kafka\.Kafka|org\.apache\.zookeeper|sentinel-dashboard|xxl-job-admin|seata-server|rocketmq|activemq|canal\.deployer'
$rxIdeHelper = '(?i)\\JetBrains\\|\\Microsoft VS Code\\|\\\.vscode(-insiders)?\\extensions\\|\\\.cursor\\extensions\\|\\resources\\app\\|tsserver|typingsInstaller|eslintServer|language-?server|\blsp\b'
$rxWatch = '(?i)--watch\b|\s-w\b|\bwatch\b|nodemon|chokidar|onchange|concurrently|\b(dev|serve|start)\b'
$rxBuildOut = '(?i)\\(target\\(debug|release)|bin\\(Debug|Release)|go-build\d*)\\'
$rxDebug = '(?i)--inspect(-brk)?\b|-agentlib:jdwp|-Xrunjdwp|debugpy|pydevd'
$rxSelftestGateway = '(?i)(multi-app-gateway|local-demo-gateway|lan-demo-gateway|mux-proxy|identity-proxy)\.mjs'

function Get-SelftestHealth([int[]]$ports) {
  foreach ($pt in $ports) {
    if ($pt -le 0) { continue }
    try {
      $req = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:$pt/__selftest/health")
      $req.Method = 'GET'
      $req.Timeout = 800
      $req.ReadWriteTimeout = 800
      $resp = $req.GetResponse()
      try {
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $raw = $sr.ReadToEnd()
        $sr.Close()
      } finally { $resp.Close() }
      if (-not $raw) { continue }
      $j = $raw | ConvertFrom-Json
      $parts = New-Object System.Collections.ArrayList
      if ($j.upstream) { [void]$parts.Add("upstream=$($j.upstream)") }
      if ($j.host) { [void]$parts.Add("host=$($j.host)") }
      if ($j.mounts) {
        $ms = @($j.mounts | ForEach-Object {
          if ($_.prefix) { "$($_.prefix)($($_.repo)):$($_.port)" }
        })
        if ($ms.Count) { [void]$parts.Add("mounts=" + ($ms -join ',')) }
      }
      if ($parts.Count) { return ($parts -join '; ') }
      return 'ok'
    } catch {}
  }
  $null
}

function Test-Wrapper($p) {
  $cl = [string]$p.CommandLine
  if ($cl -match '(?i)\s-NoExit\b') { return $false }
  $n = $p.Name.ToLower()
  if ($n -eq 'cmd.exe') { return ($cl -match '(?i)\s/c\b') }
  if ($n -match '^(bash|sh|zsh|fish)\.exe$') { return ($cl -match '\s-[a-zA-Z]*c\b') }
  if ($n -match '^(pwsh|powershell)\.exe$') { return ($cl -match '(?i)\s-(c|command|f|file|e|ec|encodedcommand)\b') }
  $false
}
function Get-Role($p) {
  $n = [string]$p.Name; $cl = [string]$p.CommandLine
  if ($n -eq 'claude.exe') {
    if ([string]$p.ExecutablePath -match '\\WindowsApps\\' -or $cl -match '--type=') { return 'agent-host' }
    return 'agent'
  }
  if ($n -cmatch $rxAgentHost) { return 'agent-host' }   # case-sensitive: Codex.exe is the app, codex.exe the CLI
  if ($n -match $rxAgentName) { return 'agent' }
  if ($n -eq 'node.exe' -and $cl -match $rxAgentNode) { return 'agent' }
  if ($n -match $rxIde) { return 'ide' }
  if ($n -match $rxTermHost) { return 'terminal' }
  if ($n -match $rxShell) { if (Test-Wrapper $p) { return 'wrapper' }; return 'shell' }
  if ($n -match $rxRuntime -or $n -match $rxMcp) { return 'runtime' }
  if ($n -match $rxSystem) { return 'system' }
  'app'
}

# The service root: climb through runtimes and "cmd /c"-style wrappers, stop at a terminal, IDE, agent or app.
function Get-Root($p) {
  $cur = $p
  for ($i = 0; $i -lt 12; $i++) {
    $par = Get-Par $cur
    if (-not $par) { break }
    $role = Get-Role $par
    if ($role -eq 'runtime' -or $role -eq 'wrapper' -or $par.Name -eq $cur.Name) { $cur = $par } else { break }
  }
  $cur
}
function Get-Owner($root) {
  $cur = Get-Par $root; $shell = $null
  while ($cur) {
    $role = Get-Role $cur
    if ($role -in 'agent', 'agent-host', 'ide', 'terminal', 'app') { return @{ type = $role; pid = [int]$cur.ProcessId; name = $cur.Name } }
    if ($role -eq 'system') { return @{ type = 'scheduled'; pid = [int]$cur.ProcessId; name = $cur.Name } }
    if ($role -eq 'shell' -and -not $shell) { $shell = $cur }
    $cur = Get-Par $cur
  }
  if ($shell) { return @{ type = 'terminal'; pid = [int]$shell.ProcessId; name = $shell.Name } }
  @{ type = 'orphan'; pid = [int]$root.ParentProcessId; name = $null }
}

# Never touch the agent session running this script, or anything between it and this script.
function Get-ProtectedSet {
  $set = @{}
  $cur = $byId[[int]$PID]; $agent = $null
  while ($cur) {
    $set[[int]$cur.ProcessId] = 1
    if (-not $agent -and (Get-Role $cur) -eq 'agent') { $agent = $cur }
    $cur = Get-Par $cur
  }
  if ($agent) { foreach ($x in (Get-Tree ([int]$agent.ProcessId))) { $set[[int]$x.ProcessId] = 1 } }
  $set
}
$protected = Get-ProtectedSet

# ---------- stop mode ----------
if ($Stop) {
  $ids = @(($Stop -join ',') -split '[,\s]+' | Where-Object { $_ })
  $results = foreach ($id in $ids) {
    if ($id -eq 'wsl') {
      & wsl.exe --shutdown 2>$null | Out-Null
      [pscustomobject]@{ id = $id; ok = ($LASTEXITCODE -eq 0); msg = 'wsl --shutdown' }
      continue
    }
    if ($id -like 'docker:*') {
      $name = $id.Substring(7)
      & docker stop $name 2>$null | Out-Null
      [pscustomobject]@{ id = $id; ok = ($LASTEXITCODE -eq 0); msg = "docker stop $name" }
      continue
    }
    if ($id -notmatch '^(\d+)@(\d+)$') { [pscustomobject]@{ id = $id; ok = $false; msg = 'bad id, expected pid@starttime' }; continue }
    $tp = [int]$matches[1]; $tk = [int64]$matches[2]
    $p = $byId[$tp]
    if (-not $p) { [pscustomobject]@{ id = $id; ok = $true; msg = 'already gone' }; continue }
    if ($p.CreationDate.ToFileTimeUtc() -ne $tk) { [pscustomobject]@{ id = $id; ok = $false; msg = 'pid now belongs to another process, skipped' }; continue }
    if ($protected.ContainsKey($tp)) { [pscustomobject]@{ id = $id; ok = $false; msg = 'protected: part of the agent session running this script' }; continue }
    if ((Get-Role $p) -in 'terminal', 'system', 'agent-host', 'ide') { [pscustomobject]@{ id = $id; ok = $false; msg = ('refused: {0} is a terminal/IDE/app host, close it yourself' -f $p.Name) }; continue }
    if ($p.SessionId -ne $mySession) { [pscustomobject]@{ id = $id; ok = $false; msg = 'not in the current user session, skipped' }; continue }
    $tree = @(Get-Tree $tp)
    $mem = 0; foreach ($x in $tree) { $mem += [double]$x.WorkingSetSize }
    # Root first so wrappers like nodemon cannot respawn the children we kill next.
    foreach ($x in $tree) { Stop-Process -Id ([int]$x.ProcessId) -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 700
    $left = @($tree | Where-Object {
        $q = Get-CimInstance Win32_Process -Filter ("ProcessId={0}" -f $_.ProcessId)
        $q -and $q.CreationDate -eq $_.CreationDate
      })
    [pscustomobject]@{
      id = $id; ok = ($left.Count -eq 0); name = $p.Name; processes = $tree.Count; freedMB = [int]($mem / 1MB)
      msg = $(if ($left.Count) { 'still running: ' + (($left | ForEach-Object { $_.ProcessId }) -join ',') } else { 'stopped' })
    }
  }
  @($results) | ConvertTo-Json -Depth 4
  return
}

# ---------- scan: collect candidate leaves and group them by service root ----------
$conns = @(Get-NetTCPConnection -ErrorAction SilentlyContinue)
$listen = @{}
$estIdx = @{}
foreach ($c in $conns) {
  $st = [string]$c.State
  if ($st -eq 'Listen') {
    $k = [int]$c.OwningProcess
    if (-not $listen.ContainsKey($k)) { $listen[$k] = New-Object System.Collections.ArrayList }
    if (-not $listen[$k].Contains([int]$c.LocalPort)) { [void]$listen[$k].Add([int]$c.LocalPort) }
  } elseif ($st -eq 'Established') {
    $estIdx[('{0}|{1}' -f $c.LocalAddress, $c.LocalPort)] = [int]$c.OwningProcess
  }
}

function Get-Kind($p) {
  $n = [string]$p.Name; $cl = [string]$p.CommandLine
  $role = Get-Role $p
  if ($role -in 'agent', 'agent-host', 'ide', 'terminal', 'shell', 'system') { return $null }
  if ($n -match $rxBrowser) {
    if ($cl -notmatch '--type=' -and $cl -match $rxAutomation) { return 'automation-browser' }
    return $null
  }
  if ($role -eq 'runtime' -and ($n -match $rxMcp -or $cl -match $rxMcp)) { return 'mcp' }
  if ($cl -match $rxDaemon) { return 'build-daemon' }
  if ($n -match $rxMidExe -or ($n -match '^javaw?\.exe$' -and $cl -match $rxMidJava)) { return 'middleware' }
  if ($cl -match $rxIdeHelper) { return $null }
  $hasPort = $listen.ContainsKey([int]$p.ProcessId)
  if ($role -eq 'runtime' -and $hasPort -and $cl -match $rxSelftestGateway) { return 'selftest-gateway' }
  if ($role -eq 'runtime' -or [string]$p.ExecutablePath -match $rxBuildOut) {
    if ($hasPort) { return 'dev-server' }
    if ($role -eq 'runtime' -and $cl -match $rxWatch) { return 'watcher' }
  }
  $null
}

$groups = @{}
foreach ($p in $procs) {
  if ($p.SessionId -ne $mySession) { continue }
  $kind = Get-Kind $p
  if (-not $kind) { continue }
  $root = Get-Root $p
  $rk = [int]$root.ProcessId
  if (-not $groups.ContainsKey($rk)) { $groups[$rk] = @{ root = $root; leaves = New-Object System.Collections.ArrayList; kinds = New-Object System.Collections.ArrayList } }
  [void]$groups[$rk].leaves.Add($p); [void]$groups[$rk].kinds.Add($kind)
}

$kindOrder = 'mcp', 'automation-browser', 'middleware', 'selftest-gateway', 'dev-server', 'watcher', 'build-daemon'
$svc = New-Object System.Collections.ArrayList
$mcpByOwner = @{}
foreach ($g in $groups.Values) {
  $kind = $null
  foreach ($k in $kindOrder) { if ($g.kinds -contains $k) { $kind = $k; break } }
  $leaf = $g.leaves[[array]::IndexOf($g.kinds.ToArray(), $kind)]
  $members = @(Get-Tree ([int]$g.root.ProcessId))
  $ports = New-Object System.Collections.ArrayList
  foreach ($m in $members) { if ($listen.ContainsKey([int]$m.ProcessId)) { foreach ($pt in $listen[[int]$m.ProcessId]) { if (-not $ports.Contains($pt)) { [void]$ports.Add($pt) } } } }
  $owner = Get-Owner $g.root
  if ($kind -eq 'mcp') {
    if ($owner.type -in 'agent', 'agent-host') {
      if (-not $mcpByOwner.ContainsKey($owner.pid)) { $mcpByOwner[$owner.pid] = New-Object System.Collections.ArrayList }
      [void]$mcpByOwner[$owner.pid].Add($members)
      continue
    }
    if ($owner.type -eq 'orphan') { $kind = 'mcp-orphan' }
    elseif ($ports.Count) { $kind = 'dev-server' }
    else { continue }   # stdio server held by an IDE, terminal or app that is still alive
  }
  if ($kind -eq 'automation-browser') {
    $cl = [string]$leaf.CommandLine
    if ($cl -match '--remote-debugging-port=(\d+)') { $dp = [int]$matches[1]; if ($dp -gt 0 -and -not $ports.Contains($dp)) { [void]$ports.Add($dp) } }
  }
  [void]$svc.Add(@{ kind = $kind; root = $g.root; leaf = $leaf; members = $members; ports = $ports; owner = $owner })
}

# Agent sessions: each one holds its MCP servers; report them so idle sessions can be closed in their app.
# Last use = newest message timestamp in the session transcript (Claude Code keeps one jsonl per session).
# Not the file's mtime: resuming a session appends untimed bookkeeping lines without anyone using it.
$claudeProjects = Join-Path $env:USERPROFILE '.claude\projects'
function Get-TranscriptLastTime([string]$path) {
  try {
    $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try {
      $n = [int][math]::Min($fs.Length, 512KB)
      [void]$fs.Seek(-$n, 'End')
      $buf = New-Object byte[] $n
      [void]$fs.Read($buf, 0, $n)
    } finally { $fs.Close() }
    $best = $null
    foreach ($m in [regex]::Matches([Text.Encoding]::UTF8.GetString($buf), '"timestamp":"(\d{4}-\d\d-\d\dT[^"]+)"')) {
      $t = [datetime]::Parse($m.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
      if (-not $best -or $t -gt $best) { $best = $t }
    }
    if ($best) { return $best }
  } catch {}
  (Get-Item -LiteralPath $path).LastWriteTime
}
function Get-AgentLastActive($p, [string]$cwd) {
  $cl = [string]$p.CommandLine
  if ($p.Name -ne 'claude.exe' -and $cl -notmatch '(?i)claude') { return $null }
  $f = $null
  if ($cl -match '--(?:resume|session-id)[=\s]"?([0-9a-f-]{36})') {
    $f = Get-ChildItem -Path (Join-Path $claudeProjects ('*\' + $matches[1] + '.jsonl')) -ErrorAction SilentlyContinue | Select-Object -First 1
  } elseif ($cwd) {
    $d = Join-Path $claudeProjects ($cwd -replace '[^A-Za-z0-9]', '-')
    if (Test-Path -LiteralPath $d) {
      $all = @(Get-ChildItem -LiteralPath $d -Filter *.jsonl -File -ErrorAction SilentlyContinue)
      $mine = @($all | Where-Object { $_.CreationTime -ge $p.CreationDate.AddMinutes(-2) })
      if (-not $mine.Count) { $mine = $all }
      $f = $mine | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    }
  }
  if ($f) { return (Get-TranscriptLastTime $f.FullName) }
  $null
}
$agents = New-Object System.Collections.ArrayList
foreach ($p in $procs) {
  if ($p.SessionId -ne $mySession) { continue }
  if ((Get-Role $p) -ne 'agent') { continue }
  $par = Get-Par $p
  if ($par -and (Get-Role $par) -eq 'agent') { continue }   # helper child of another agent process
  $cwd = Get-Cwd ([int]$p.ProcessId)
  [void]$agents.Add(@{ proc = $p; cwd = $cwd; members = @(Get-Tree ([int]$p.ProcessId)); lastActive = (Get-AgentLastActive $p $cwd) })
}
foreach ($hostPid in $mcpByOwner.Keys) {
  $hp = $byId[[int]$hostPid]
  if ($hp -and (Get-Role $hp) -eq 'agent-host') { [void]$agents.Add(@{ proc = $hp; cwd = $null; members = @(); isHost = $true }) }
}

# ---------- CPU sample starts; project scans below run inside the sample window ----------
$sampleIds = New-Object System.Collections.ArrayList
foreach ($s in $svc) { foreach ($m in $s.members) { [void]$sampleIds.Add([int]$m.ProcessId) } }
foreach ($a in $agents) { [void]$sampleIds.Add([int]$a.proc.ProcessId) }
function Get-CpuMap($ids) {
  $map = @{}
  if (-not $ids -or -not $ids.Count) { return $map }
  foreach ($gp in (Get-Process -Id $ids -ErrorAction SilentlyContinue)) { $map[$gp.Id] = @{ cpu = $gp.TotalProcessorTime.TotalSeconds; ws = $gp.WorkingSet64 } }
  $map
}
$cpu0 = Get-CpuMap $sampleIds
$sw = [Diagnostics.Stopwatch]::StartNew()

# ---------- project facts ----------
$markers = 'package.json', 'pom.xml', 'build.gradle', 'build.gradle.kts', 'pyproject.toml', 'requirements.txt', 'manage.py', 'go.mod', 'Cargo.toml', 'composer.json', 'Gemfile', 'deno.json', 'pubspec.yaml', '.git'
$rxToolDir = '(?i)\\(Program Files( \(x86\))?|Windows|nvm4w|nvm|nodejs|\.m2|\.gradle|\.cache|scoop|uv\\tools|npm-cache|_npx|AppData\\Roaming\\npm|AppData\\Local\\Programs|WindowsApps|JetBrains|Caches|\.jdks)(\\|$)'
function Find-ProjectRoot([string]$path) {
  if (-not $path) { return $null }
  $path = $path.Trim().Trim('"').TrimEnd('\')
  $i = $path.IndexOf('\node_modules', [StringComparison]::OrdinalIgnoreCase)
  if ($i -gt 0) { $path = $path.Substring(0, $i) }
  if (-not (Test-Path -LiteralPath $path)) { return $null }
  if (Test-Path -LiteralPath $path -PathType Leaf) { $path = Split-Path $path }
  $d = $path
  while ($d -and $d.Length -gt 3) {
    if ($d -match $rxToolDir -or $d -eq $env:USERPROFILE) { return $null }
    foreach ($mk in $markers) { if (Test-Path -LiteralPath (Join-Path $d $mk)) { return $d } }
    if (@([IO.Directory]::EnumerateFiles($d, '*.csproj') | Select-Object -First 1).Count) { return $d }
    $d = Split-Path $d
  }
  $null
}
function Get-CmdPaths([string]$cl) {
  $out = New-Object System.Collections.ArrayList
  foreach ($tok in [regex]::Matches($cl, '"[^"]*"|\S+')) {
    foreach ($piece in ($tok.Value.Trim('"') -split ';')) {
      $piece = $piece -replace '^-[\w.]+=', ''
      if ($piece -match '^[A-Za-z]:\\') { [void]$out.Add($piece) }
    }
  }
  $out
}
$skipDirs = @{}
foreach ($d in 'node_modules', '.git', 'dist', 'build', 'target', 'out', '.next', '.nuxt', '.output', '.svelte-kit', '.angular', '.turbo', '.cache', '.parcel-cache', '.vite', 'coverage', '.idea', '.vscode', '.claude', '__pycache__', '.pytest_cache', '.mypy_cache', '.venv', 'venv', '.gradle', 'logs', 'log', 'tmp', 'temp', '.umi', '.umi-production', '.umi-test', 'storybook-static', 'bin', 'obj', '.husky', 'unpackage') { $skipDirs[$d] = 1 }
$editCache = @{}
function Get-LastEdit([string]$dir) {
  if ($editCache.ContainsKey($dir)) { return $editCache[$dir] }
  $timer = [Diagnostics.Stopwatch]::StartNew()
  $newest = [datetime]::MinValue; $newestFile = $null
  $stack = New-Object System.Collections.Stack
  $stack.Push($dir)
  while ($stack.Count -and $timer.ElapsedMilliseconds -lt 2500) {
    $cur = [string]$stack.Pop()
    try {
      foreach ($e in (New-Object IO.DirectoryInfo $cur).EnumerateFileSystemInfos()) {
        if ($e.Attributes -band [IO.FileAttributes]::Directory) {
          if (-not $skipDirs.ContainsKey($e.Name) -and -not ($e.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $stack.Push($e.FullName) }
        } elseif ($e.Extension -notmatch '^\.(log|tmp|pyc|lock)$' -and $e.LastWriteTime -gt $newest) {
          $newest = $e.LastWriteTime; $newestFile = $e.FullName
        }
      }
    } catch {}
  }
  $r = $null
  if ($newestFile) { $r = @{ time = $newest; file = $newestFile.Substring($dir.Length).TrimStart('\'); partial = ($stack.Count -gt 0) } }
  $editCache[$dir] = $r
  $r
}
$hasGit = [bool](Get-Command git -ErrorAction SilentlyContinue)
$gitCache = @{}
function Get-GitInfo([string]$dir) {
  $d = $dir
  while ($d -and $d.Length -gt 3 -and -not (Test-Path -LiteralPath (Join-Path $d '.git'))) { $d = Split-Path $d }
  if (-not $d -or $d.Length -le 3) { return $null }
  if ($gitCache.ContainsKey($d)) { return $gitCache[$d] }
  $gitDir = Join-Path $d '.git'
  if (Test-Path -LiteralPath $gitDir -PathType Leaf) {
    $line = Get-Content -LiteralPath $gitDir -TotalCount 1
    if ($line -match '^gitdir:\s*(.+)$') { $gitDir = $matches[1].Trim(); if (-not [IO.Path]::IsPathRooted($gitDir)) { $gitDir = Join-Path $d $gitDir } }
  }
  $info = @{ root = $d; branch = $null; dirty = $null; lastOp = $null }
  $headLog = Join-Path $gitDir 'logs\HEAD'
  if (Test-Path -LiteralPath $headLog) { $info.lastOp = (Get-Item -LiteralPath $headLog).LastWriteTime }
  if ($hasGit) {
    $info.branch = [string](& git -C $d rev-parse --abbrev-ref HEAD 2>$null)
    $info.dirty = @(& git --no-optional-locks -C $d status --porcelain -uno 2>$null).Count
  }
  $gitCache[$d] = $info
  $info
}
function Get-LastLog([string]$dir) {
  $newest = $null
  foreach ($sub in '.', 'logs', 'log') {
    $p = Join-Path $dir $sub
    if (-not (Test-Path -LiteralPath $p)) { continue }
    foreach ($f in (Get-ChildItem -LiteralPath $p -Filter *.log -File -Recurse -Depth 1 -ErrorAction SilentlyContinue)) {
      if (-not $newest -or $f.LastWriteTime -gt $newest) { $newest = $f.LastWriteTime }
    }
  }
  $newest
}

$ideTitles = New-Object System.Collections.ArrayList
if ($nativeOk) {
  try {
    foreach ($line in [DevSvcNative]::WindowTitles()) {
      $parts = $line -split "`t", 2
      $wp = $byId[[int]$parts[0]]
      if ($wp -and (Get-Role $wp) -eq 'ide') { [void]$ideTitles.Add(@{ ide = ($wp.Name -replace '\.exe$', ''); title = $parts[1] }) }
    }
  } catch {}
}
function Find-IdeWindow([string[]]$names) {
  foreach ($w in $ideTitles) {
    foreach ($nm in $names) {
      if ($nm -and $nm.Length -ge 2 -and $w.title -match ('(?i)(^|\W)' + [regex]::Escape($nm) + '(\W|$)')) { return ('{0}: {1}' -f $w.ide, $w.title) }
    }
  }
  $null
}
$agentRoots = New-Object System.Collections.ArrayList
foreach ($a in $agents) {
  if ($a.cwd) { $pr = Find-ProjectRoot $a.cwd; $a.project = $pr; if ($pr) { [void]$agentRoots.Add(@{ root = $pr; pid = [int]$a.proc.ProcessId }) } }
}
function Test-Under([string]$a, [string]$b) { $a -and $b -and ($a -eq $b -or $a.StartsWith($b + '\', [StringComparison]::OrdinalIgnoreCase)) }

$boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
foreach ($s in $svc) {
  $cands = New-Object System.Collections.ArrayList
  foreach ($x in @($s.leaf, $s.root)) { $c = Get-Cwd ([int]$x.ProcessId); if ($c) { [void]$cands.Add($c) } }
  foreach ($x in @($s.leaf) + $s.members) { foreach ($pth in (Get-CmdPaths ([string]$x.CommandLine))) { [void]$cands.Add($pth) } }
  $proj = $null
  foreach ($c in $cands) { $proj = Find-ProjectRoot $c; if ($proj) { break } }
  $s.project = $proj
  # A runtime that some desktop app launched for itself, with no project behind it, is that app's business.
  if (-not $proj -and $s.kind -in 'dev-server', 'watcher' -and $s.owner.type -in 'app', 'scheduled') { $s.skip = $true; continue }
  if ($proj -and $s.kind -notin 'mcp-orphan', 'build-daemon') {
    $s.edit = Get-LastEdit $proj
    $s.git = Get-GitInfo $proj
    $s.lastLog = Get-LastLog $proj
    $names = @((Split-Path $proj -Leaf))
    if ($s.git) { $names += (Split-Path $s.git.root -Leaf) }
    $s.ideWindow = Find-IdeWindow $names
    $s.agentOnProject = @($agentRoots | Where-Object { -not $protected.ContainsKey($_.pid) -and ((Test-Under $proj $_.root) -or (Test-Under $_.root $proj)) }).Count
  }
  $s.autostart = ($s.root.CreationDate -and $boot -and ($s.root.CreationDate - $boot).TotalMinutes -lt 10)
  $s.debug = (@($s.members | Where-Object { [string]$_.CommandLine -match $rxDebug }).Count -gt 0)
}
$svc = @($svc | Where-Object { -not $_.skip })

# ---------- connections ----------
foreach ($s in $svc) {
  $pidSet = @{}; foreach ($m in $s.members) { $pidSet[[int]$m.ProcessId] = 1 }
  $est = 0; $tw = 0; $from = New-Object System.Collections.ArrayList
  foreach ($c in $conns) {
    if (-not $s.ports.Contains([int]$c.LocalPort) -and -not $s.ports.Contains([int]$c.RemotePort)) { continue }
    $st = [string]$c.State
    if ($st -eq 'TimeWait') { $tw++; continue }
    if ($st -ne 'Established' -or -not $pidSet.ContainsKey([int]$c.OwningProcess) -or -not $s.ports.Contains([int]$c.LocalPort)) { continue }
    $rp = $estIdx[('{0}|{1}' -f $c.RemoteAddress, $c.RemotePort)]
    if ($rp -and $pidSet.ContainsKey([int]$rp)) { continue }
    $est++
    $nm = $(if ($rp -and $byId[[int]$rp]) { $byId[[int]$rp].Name -replace '\.exe$', '' } else { [string]$c.RemoteAddress })
    if (-not $from.Contains($nm)) { [void]$from.Add($nm) }
  }
  $s.conns = $est; $s.timeWait = $tw; $s.connFrom = $from
}

# ---------- finish CPU sample ----------
$left = $SampleSeconds * 1000 - $sw.ElapsedMilliseconds
if ($left -gt 0) { Start-Sleep -Milliseconds $left }
$cpu1 = Get-CpuMap $sampleIds
$elapsed = [math]::Max($sw.Elapsed.TotalSeconds, 0.5)
function Get-Usage($procList) {
  $c = 0.0; $ws = 0.0
  foreach ($m in $procList) {
    $id = [int]$m.ProcessId
    if ($cpu1.ContainsKey($id)) { $ws += $cpu1[$id].ws; if ($cpu0.ContainsKey($id)) { $c += $cpu1[$id].cpu - $cpu0[$id].cpu } }
    else { $ws += [double]$m.WorkingSetSize }
  }
  @{ cpuPct = [math]::Round($c / $elapsed * 100, 1); memMB = [int]($ws / 1MB) }
}

# ---------- activity history ----------
$stateDir = Join-Path $env:LOCALAPPDATA 'dev-service-cleanup'
$statePath = Join-Path $stateDir 'activity.json'
$state = @{}
if (Test-Path -LiteralPath $statePath) {
  try { foreach ($pp in (Get-Content -Raw -LiteralPath $statePath | ConvertFrom-Json).PSObject.Properties) { $state[$pp.Name] = $pp.Value } } catch {}
}
$newState = @{}

function Fmt-H($h) {
  if ($null -eq $h) { return 'unknown' }
  if ($h -lt 1) { return ('{0}m' -f [int]($h * 60)) }
  if ($h -lt 48) { return ('{0}h' -f [math]::Round($h, 1)) }
  ('{0}d' -f [math]::Round($h / 24, 1))
}
function Hours-Since($t) { if ($t) { return [math]::Round(($now - [datetime]$t).TotalHours, 1) }; $null }

$sigs = [ordered]@{
  'vite' = '\bvite(\.js|\.mjs)?\b'; 'next' = 'next[\\/]dist|\bnext\s+(dev|start)'; 'nuxt' = '\bnuxi?\b'; 'umi' = 'umi[\\/]bin|\b(umi|max)\s+dev'
  'vue-cli' = 'vue-cli-service'; 'react-scripts' = 'react-scripts'; 'webpack' = 'webpack(-dev-server)?\b'; 'rsbuild' = 'rsbuild'; 'rspack' = 'rspack'
  'astro' = '\bastro\b'; 'parcel' = '\bparcel\b'; 'storybook' = 'storybook'; 'vitepress' = 'vitepress'; 'nest' = '@nestjs|\bnest\s+start'
  'nodemon' = 'nodemon'; 'ts-node' = 'ts-node'; 'tsx' = '\btsx\b'; 'tsc' = '\btsc\b'; 'electron' = 'electron'; 'taro' = '@tarojs|\btaro\b'
  'uni-app' = '@dcloudio'; 'json-server' = 'json-server'; 'http-server' = 'http-server|live-server'
  'spring-boot' = 'spring-boot|org\.springframework'; 'tomcat' = 'catalina'; 'uvicorn' = 'uvicorn'; 'gunicorn' = 'gunicorn'
  'django' = 'manage\.py"?\s+runserver'; 'flask' = '\bflask\b'; 'streamlit' = 'streamlit'; 'jupyter' = 'jupyter'; 'gradio' = 'gradio'
}
function Get-Label($s) {
  $cl = [string]$s.leaf.CommandLine
  if ($s.kind -eq 'selftest-gateway') {
    if ($cl -match $rxSelftestGateway) { return ('selftest-gateway ({0})' -f $matches[0]) }
    return 'selftest-gateway'
  }
  $parts = New-Object System.Collections.ArrayList
  foreach ($k in $sigs.Keys) { if ($cl -match $sigs[$k]) { [void]$parts.Add($k); break } }
  if ($s.leaf.Name -match '^javaw?\.exe$') {
    if ($cl -match '(?i)-jar\s+"?([^"\s]+)') { [void]$parts.Add((Split-Path $matches[1] -Leaf)) }
    else {
      $mm = [regex]::Matches($cl, '(?<=\s)(?:[a-zA-Z_][\w$]*\.)+[A-Z][\w$]*(?=\s|$)')
      if ($mm.Count) { [void]$parts.Add($mm[$mm.Count - 1].Value.Split('.')[-1]) }
    }
  } elseif (-not $parts.Count) {
    if ($cl -match 'npx-cli\.js"?\s+(?:-y\s+)?"?([^\s"]+)') { [void]$parts.Add($matches[1]) }
    elseif ($cl -match '(?i)node_modules\\+(?:\.bin\\+\.\.\\+)?((?:@[^\\]+\\)?[^\\"]+)') { [void]$parts.Add(($matches[1] -replace '\\', '/')) }
    elseif ($cl -match '(?i)\s-m\s+([\w.]+)') { [void]$parts.Add($matches[1]) }
    elseif ($cl -match '(?i)\s"?(?:[^"\s]*\\)?([^\\"\s]+\.(js|mjs|cjs|ts|py))"?') { [void]$parts.Add($matches[1]) }
  }
  foreach ($m in $s.members) {
    if ([string]$m.CommandLine -match '(?i)(npm|pnpm|yarn|bun)(-cli)?(\.c?js|\.exe)?"?\s+(?:run\s+)?(dev|start|serve|preview|watch|[\w:.-]+:dev)\b') { [void]$parts.Add(('({0} {1})' -f $matches[1], $matches[4])); break }
  }
  if (-not $parts.Count) { [void]$parts.Add(($s.leaf.Name -replace '\.exe$', '')) }
  ($parts -join ' ')
}

# ---------- verdicts ----------
function Set-Verdict($s) {
  $r = New-Object System.Collections.ArrayList
  $v = 'ask'
  if ($s.protected) { $s.verdict = 'keep'; $s.reasons = @('started by the agent session running this scan'); return }
  $ownerAlive = $s.owner.type -ne 'orphan'
  switch ($s.kind) {
    'mcp-orphan' { $v = 'kill'; [void]$r.Add('MCP server whose agent session has exited') }
    'build-daemon' {
      if ($s.cpuPct -ge 5) { $v = 'keep'; [void]$r.Add('busy, a build is probably running') }
      else { $v = 'kill'; [void]$r.Add('idle build daemon, the next build starts a new one') }
    }
    'automation-browser' {
      $headless = [string]$s.leaf.CommandLine -match '--headless'
      if ($s.conns -gt 0) { $v = 'keep'; [void]$r.Add('a CDP client is connected') }
      elseif ($ownerAlive) { $v = 'keep'; [void]$r.Add(('its launcher ({0}) is still running' -f $s.owner.name)) }
      elseif ($s.ageH -lt $YoungHours) { $v = 'ask'; [void]$r.Add(('launcher exited but it started only {0} ago' -f (Fmt-H $s.ageH))) }
      elseif ($headless) { $v = 'kill'; [void]$r.Add('headless browser, launcher exited, nothing connected') }
      else { $v = 'ask'; [void]$r.Add('visible automation browser window, launcher exited; the user may still be looking at it') }
    }
    'middleware' {
      if ($s.conns -gt 0) { $v = 'keep'; [void]$r.Add(('{0} client connection(s)' -f $s.conns)) }
      else { $v = 'ask'; [void]$r.Add('shared data/infra service with no clients right now; stop it gracefully if possible') }
    }
    'selftest-gateway' {
      if ($s.health) { [void]$r.Add($s.health) }
      if ($s.conns -gt 0 -or $s.timeWait -gt 0 -or $s.ageH -lt $YoungHours) {
        $v = 'keep'
        if ($s.conns -gt 0) { [void]$r.Add(('{0} live connection(s) from {1}' -f $s.conns, ($s.connFrom -join '/'))) }
        elseif ($s.timeWait -gt 0) { [void]$r.Add('served requests in the last few minutes') }
        else { [void]$r.Add(('started {0} ago' -f (Fmt-H $s.ageH))) }
      } else {
        $v = 'ask'
        [void]$r.Add('selftest reverse proxy gateway (may be shared over LAN or waiting for retest); confirm before stopping')
      }
    }
    default {
      $active = New-Object System.Collections.ArrayList
      if ($s.conns -gt 0) { [void]$active.Add(('{0} live connection(s) from {1}' -f $s.conns, ($s.connFrom -join '/'))) }
      if ($s.timeWait -gt 0) { [void]$active.Add('served requests in the last few minutes') }
      if ($s.cpuPct -ge 5) { [void]$active.Add(('using CPU ({0}%)' -f $s.cpuPct)) }
      if ($null -ne $s.lastEditH -and $s.lastEditH -lt $ActiveHours) { [void]$active.Add(('code edited {0} ago' -f (Fmt-H $s.lastEditH))) }
      if ($s.ageH -lt $YoungHours) { [void]$active.Add(('started {0} ago' -f (Fmt-H $s.ageH))) }
      if ($null -ne $s.seenActiveH -and $s.seenActiveH -lt $ActiveHours) { [void]$active.Add(('seen active {0} ago' -f (Fmt-H $s.seenActiveH))) }
      if ($s.usedByRunning) { [void]$active.Add(('its port is referenced by running project {0}' -f ($s.usedByRunning -join ', '))) }
      if ($active.Count) { $s.verdict = 'keep'; $s.reasons = @($active); return }

      if ($s.debug) { [void]$r.Add('started with a debugger flag') }
      if ($s.ideWindow) { [void]$r.Add(('project is open in {0}' -f $s.ideWindow)) }
      if ($s.agentOnProject) { [void]$r.Add(('{0} other agent session(s) open on this project' -f $s.agentOnProject)) }
      if ($s.referencedBy) { [void]$r.Add(('its port is referenced by {0}' -f ($s.referencedBy -join ', '))) }
      if ($s.autostart) { [void]$r.Add('started at boot, may be deliberate') }
      if ($s.owner.type -in 'app', 'scheduled') { [void]$r.Add(('launched by {0}' -f $s.owner.name)) }
      $doubt = $r.Count -gt 0
      $edit = $s.lastEditH
      $idle = 'no clients, idle CPU'
      if (-not $doubt) {
        if ($null -ne $edit -and $edit -ge $StaleHours) { $v = 'kill'; [void]$r.Add(('code untouched for {0}, {1}' -f (Fmt-H $edit), $idle)) }
        elseif (-not $ownerAlive -and $null -ne $edit -and $edit -ge $OrphanStaleHours) { $v = 'kill'; [void]$r.Add(('its terminal/agent has exited, code untouched for {0}, {1}' -f (Fmt-H $edit), $idle)) }
        elseif (-not $ownerAlive -and $null -eq $edit -and $s.ageH -ge $StaleHours) { $v = 'kill'; [void]$r.Add(('its terminal/agent has exited, running for {0}, project unknown, {1}' -f (Fmt-H $s.ageH), $idle)) }
        elseif ($null -ne $s.observedH -and $s.observedH -ge $StaleHours -and $null -eq $s.seenActiveH -and ($null -eq $edit -or $edit -ge $OrphanStaleHours)) { $v = 'kill'; [void]$r.Add(('watched for {0} across scans and never seen active' -f (Fmt-H $s.observedH))) }
      }
      if ($v -ne 'kill') {
        if ($null -eq $edit) { [void]$r.Add('project folder unknown') }
        else { [void]$r.Add(('code untouched for {0}' -f (Fmt-H $edit))) }
        [void]$r.Add($idle)
      }
    }
  }
  $s.verdict = $v; $s.reasons = @($r)
}

foreach ($s in $svc) {
  $u = Get-Usage $s.members
  $s.cpuPct = $u.cpuPct; $s.memMB = $u.memMB
  $s.key = Get-Key $s.root
  $s.protected = $protected.ContainsKey([int]$s.root.ProcessId)
  $s.ageH = Hours-Since $s.root.CreationDate
  $s.lastEditH = $(if ($s.edit) { Hours-Since $s.edit.time } else { $null })
  $prev = $state[$s.key]
  $first = $(if ($prev -and $prev.first) { [datetime]$prev.first } else { $now })
  $last = $(if ($prev -and $prev.last) { [datetime]$prev.last } else { $null })
  if ($s.conns -gt 0 -or $s.timeWait -gt 0 -or $s.cpuPct -ge 5) { $last = $now }
  $newState[$s.key] = @{ first = $first.ToString('o'); last = $(if ($last) { $last.ToString('o') } else { $null }) }
  $s.observedH = $(if ($prev) { Hours-Since $first } else { $null })
  $s.seenActiveH = $(if ($prev -and $last) { Hours-Since $last } else { $null })
}

# A backend nobody edits can still be needed by a frontend that proxies to it: look for its port
# in the config files of projects that are clearly in use.
$cfgCache = @{}
function Get-ConfigText([string]$dir) {
  if ($cfgCache.ContainsKey($dir)) { return $cfgCache[$dir] }
  $sb = New-Object System.Text.StringBuilder
  $files = @()
  foreach ($pat in 'vite.config.*', 'vue.config.*', 'webpack*.js', 'next.config.*', 'nuxt.config.*', '.umirc*', 'umi.config.*', '.env*', 'package.json', 'proxy.conf*', 'rsbuild.config.*', 'rspack.config.*') {
    $files += @(Get-ChildItem -LiteralPath $dir -Filter $pat -File -Force -ErrorAction SilentlyContinue)
  }
  foreach ($sub in 'config', 'src', 'src\main\resources') {
    $sp = Join-Path $dir $sub
    if (Test-Path -LiteralPath $sp) { $files += @(Get-ChildItem -LiteralPath $sp -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '(?i)^(config|proxy|setupProxy|application|bootstrap)[\w.-]*\.(ts|js|json|ya?ml|properties)$' }) }
  }
  foreach ($f in $files) { if ($f.Length -lt 300KB) { [void]$sb.AppendLine((Get-Content -Raw -LiteralPath $f.FullName -ErrorAction SilentlyContinue)) } }
  $cfgCache[$dir] = $sb.ToString()
  $cfgCache[$dir]
}
$running = @($svc | Where-Object { $_.project -and ($_.conns -gt 0 -or $_.timeWait -gt 0 -or ($null -ne $_.lastEditH -and $_.lastEditH -lt $ActiveHours)) })
foreach ($s in $svc) {
  if (-not $s.ports.Count -or $s.kind -notin 'dev-server', 'middleware') { continue }
  $byRunning = New-Object System.Collections.ArrayList; $bySession = New-Object System.Collections.ArrayList
  $roots = @($running | ForEach-Object { @{ root = $_.project; running = $true } }) + @($agentRoots | ForEach-Object { @{ root = $_.root; running = $false } })
  foreach ($o in $roots) {
    if (-not $o.root -or $o.root -eq $s.project) { continue }
    $txt = Get-ConfigText $o.root
    foreach ($pt in $s.ports) {
      if ($txt -match ('(?i)(localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]):{0}\b' -f $pt)) {
        $nm = Split-Path $o.root -Leaf
        if ($o.running) { if (-not $byRunning.Contains($nm)) { [void]$byRunning.Add($nm) } }
        elseif (-not $bySession.Contains($nm)) { [void]$bySession.Add($nm) }
      }
    }
  }
  $s.usedByRunning = @($byRunning); $s.referencedBy = @($bySession)
}
foreach ($s in $svc) {
  if ($s.kind -eq 'selftest-gateway' -and $s.ports.Count) {
    $s.health = Get-SelftestHealth @($s.ports)
  }
  Set-Verdict $s
}

try {
  if (-not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
  $newState | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $statePath -Encoding UTF8
} catch {}

# ---------- output ----------
function Short([string]$t, [int]$n) { if ($t -and $t.Length -gt $n) { return $t.Substring(0, $n) + '...' }; $t }
$items = New-Object System.Collections.ArrayList
$devPids = @{}
$agentPids = @{}
foreach ($s in $svc) {
  foreach ($m in $s.members) { $devPids[[int]$m.ProcessId] = 1 }
  [void]$items.Add([pscustomobject][ordered]@{
      id = $s.key; verdict = $s.verdict; kind = $s.kind; label = (Get-Label $s)
      project = $s.project; ports = @($s.ports); memMB = $s.memMB; cpuPct = $s.cpuPct
      started = $s.root.CreationDate.ToString('yyyy-MM-dd HH:mm'); ageH = $s.ageH
      lastEditH = $s.lastEditH; lastEditFile = $(if ($s.edit) { $s.edit.file } else { $null })
      lastLogH = $(if ($s.lastLog) { Hours-Since $s.lastLog } else { $null })
      git = $(if ($s.git) { [ordered]@{ branch = $s.git.branch; dirtyFiles = $s.git.dirty; lastGitOpH = (Hours-Since $s.git.lastOp) } } else { $null })
      conns = $s.conns; connFrom = @($s.connFrom); recentRequests = $s.timeWait
      owner = ('{0}{1}' -f $s.owner.type, $(if ($s.owner.name) { ' (' + $s.owner.name + ')' } else { '' }))
      ideWindow = $s.ideWindow; debug = $s.debug; autostart = $s.autostart
      seenActiveH = $s.seenActiveH; observedH = $s.observedH
      health = $s.health; reasons = @($s.reasons); processes = $s.members.Count
      cmd = (Short ([string]$s.leaf.CommandLine) 220)
    })
}
foreach ($a in $agents) {
  $p = $a.proc
  $mcpSets = @(); if ($mcpByOwner.ContainsKey([int]$p.ProcessId)) { $mcpSets = @($mcpByOwner[[int]$p.ProcessId]) }
  $own = New-Object System.Collections.ArrayList
  [void]$own.Add($p)
  foreach ($m in $a.members) { if (-not $devPids.ContainsKey([int]$m.ProcessId) -and [int]$m.ProcessId -ne [int]$p.ProcessId) { [void]$own.Add($m) } }
  if ($a.isHost) { foreach ($set in $mcpSets) { foreach ($m in $set) { [void]$own.Add($m) } } }
  foreach ($m in $own) { $agentPids[[int]$m.ProcessId] = 1 }
  $u = Get-Usage $own
  $cur = $protected.ContainsKey([int]$p.ProcessId)
  $idleH = Hours-Since $a.lastActive
  $verdict = 'ask'
  $why = @(('idle agent session, last used {0} ago; close or archive it in its own app instead of killing the process' -f (Fmt-H $idleH)))
  if ($cur) { $verdict = 'keep'; $why = @('the agent session running this scan') }
  elseif ($a.isHost) { $verdict = 'keep'; $why = @('agent app; its MCP servers are listed here for memory accounting') }
  elseif ($u.cpuPct -ge 3) { $verdict = 'keep'; $why = @(('working right now ({0}% CPU)' -f $u.cpuPct)) }
  elseif ($null -ne $idleH -and $idleH -lt 1) { $verdict = 'keep'; $why = @(('used {0} ago' -f (Fmt-H $idleH))) }
  elseif ((Hours-Since $p.CreationDate) -lt $YoungHours) { $verdict = 'keep'; $why = @(('opened {0} ago (last message {1} ago)' -f (Fmt-H (Hours-Since $p.CreationDate)), (Fmt-H $idleH))) }
  [void]$items.Add([pscustomobject][ordered]@{
      id = (Get-Key $p); verdict = $verdict; kind = $(if ($a.isHost) { 'agent-app' } else { 'agent-session' })
      label = ($p.Name -replace '\.exe$', ''); project = $a.cwd; ports = @(); memMB = $u.memMB; cpuPct = $u.cpuPct
      started = $p.CreationDate.ToString('yyyy-MM-dd HH:mm'); ageH = (Hours-Since $p.CreationDate); lastUsedH = $idleH
      mcpServers = $mcpSets.Count; current = $cur; reasons = $why; processes = $own.Count
      cmd = (Short ([string]$p.CommandLine) 160)
    })
}

# WSL VM and docker containers: whole-machine memory hogs that are easy to forget.
$vm = @(Get-Process -Name 'VmmemWSL', 'vmmem' -ErrorAction SilentlyContinue)
if ($vm.Count) {
  # Older wsl.exe ignores WSL_UTF8 and prints UTF-16; dropping NULs makes both readable.
  $env:WSL_UTF8 = '1'
  $distros = @(& wsl.exe -l --running -q 2>$null | ForEach-Object { ([string]$_) -replace "`0", '' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if ($LASTEXITCODE -ne 0) { $distros = @() }
  $mb = 0; foreach ($x in $vm) { $mb += [int]($x.WorkingSet64 / 1MB) }
  [void]$items.Add([pscustomobject][ordered]@{
      id = 'wsl'; verdict = 'ask'; kind = 'wsl'; label = 'WSL VM'; memMB = $mb; distros = $distros
      reasons = @('WSL VM holds memory until shut down; wsl --shutdown also stops docker/services inside it')
    })
}
if (Get-Command docker -ErrorAction SilentlyContinue) {
  foreach ($line in @(& docker ps --format '{{.Names}}|{{.Image}}|{{.Status}}|{{.Ports}}' 2>$null)) {
    $f = ([string]$line) -split '\|', 4
    if ($f.Count -lt 3) { continue }
    [void]$items.Add([pscustomobject][ordered]@{
        id = 'docker:' + $f[0]; verdict = 'ask'; kind = 'container'; label = $f[0]; image = $f[1]; status = $f[2]; ports = $f[3]
        reasons = @('running container')
      })
  }
}

$order = @{ kill = 0; ask = 1; keep = 2 }
$sorted = @($items | Sort-Object @{ e = { $order[$_.verdict] } }, @{ e = { -[int]$_.memMB } })
$totals = [ordered]@{}
foreach ($v in 'kill', 'ask', 'keep') {
  $sel = @($sorted | Where-Object { $_.verdict -eq $v })
  $sum = 0; foreach ($x in $sel) { $sum += [int]$x.memMB }
  $totals[$v] = [ordered]@{ count = $sel.Count; memMB = $sum }
}
$other = @(Get-Process | Where-Object { -not $devPids.ContainsKey($_.Id) -and -not $agentPids.ContainsKey($_.Id) -and $_.SessionId -eq $mySession } |
    Group-Object ProcessName | ForEach-Object { [pscustomobject]@{ name = $_.Name; memMB = [int](($_.Group | Measure-Object WorkingSet64 -Sum).Sum / 1MB) } } |
    Sort-Object memMB -Descending | Select-Object -First 8)
$os = Get-CimInstance Win32_OperatingSystem
$notes = @()
if (-not $nativeOk) { $notes += 'native helper failed to load: working directories and IDE window titles are unavailable' }

[pscustomobject][ordered]@{
  scannedAt = $now.ToString('yyyy-MM-dd HH:mm')
  memory = [ordered]@{ totalGB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1); freeGB = [math]::Round($os.FreePhysicalMemory / 1MB, 1); usedPct = [int](100 - $os.FreePhysicalMemory * 100 / $os.TotalVisibleMemorySize) }
  thresholds = [ordered]@{ activeHours = $ActiveHours; staleHours = $StaleHours; orphanStaleHours = $OrphanStaleHours }
  totals = $totals
  items = $sorted
  otherMemory = $other
  notes = $notes
} | ConvertTo-Json -Depth 6
