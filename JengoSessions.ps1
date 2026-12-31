# Jengo Sessions - Jengo-venster (Windows Terminal) in drie tabbladen: Wachtrij / Sessies / Verslagen.
# Sessies: lijst van alle Jengo-vensters. Klik een rij = venster naar voren. Knop "Stash" = vraagt die sessie zichzelf te stashen.
#   Indicatoren: A = luistert op agent board (board.py wait), W = pollt WhatsApp, M = pollt meeting.
# Wachtrij: alles wat op Martien wacht, op prioriteit (bron: approvals_queue.py van jengo-agent-board: vault-goedkeuringen + JengoWork-taken in een menselijke poort-lane).
# Top 3 (jw-8821): bovenaan elk tabblad de drie belangrijkste dingen (top3.json van jengo-agent-board client/top3.py); sessies op die onderwerpen staan vastgepind (ster + plek) bovenaan Sessies.
# Verslagen: sessieverslagen van het agent board (topic reports, zie jengo-agent-board client/report.py).
# Sessie-scores: elke sessie krijgt waarde/urgentie/inspanning; de prioriteit (zoals in JengoWork) bepaalt de volgorde binnen Sessies; klik op het getal voor de details.
# -NoUi laadt alleen de functies (voor tests).
param([switch]$NoUi)
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, UIAutomationClient, UIAutomationTypes, System.Windows.Forms
Add-Type @"
using System; using System.Runtime.InteropServices;
public static class Win32 {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int n);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] public static extern bool AllowSetForegroundWindow(int pid);
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, int flags, int extra);
}
"@

# ---------------- data-functies (ook in de achtergrond-runspaces gebruikt: alleen function-definities hier) ----------------
$dataFns = {
  function Get-AgeText($when) {
    if (-not $when) { return '?' }
    $m = [int][Math]::Max(0, ([DateTime]::UtcNow - ([DateTime]$when).ToUniversalTime()).TotalMinutes)
    if ($m -lt 1) { return 'nu' }
    if ($m -lt 120) { return "$m min" }
    if ($m -lt 2880) { return "$([int][Math]::Floor($m / 60)) u" }
    return "$([int][Math]::Floor($m / 1440)) d"
  }

  # Verslagtekst (formaat van jengo-agent-board client/report.py) -> object. Tolerant voor vrije tekst.
  function ConvertFrom-Report([string]$text) {
    $r = [pscustomobject]@{ title = ''; session = ''; ended = ''; reason = ''; tasks = ''; auto = $false
                            done = @(); waiting = @(); created = @(); prs = @() }
    $map = @{ 'done' = 'done'; 'waiting for martien' = 'waiting'; 'tasks created' = 'created'; 'prs and deploys' = 'prs' }
    $cur = $null
    foreach ($ln in ($text -split "`r?`n")) {
      $s = $ln.Trim()
      if ($s.StartsWith('SESSION REPORT:')) { $r.title = $s.Substring(15).Trim() }
      elseif ($s -match '^Session:\s*(.*?)\s*\|\s*Ended:\s*(.*?)\s*\|\s*Reason:\s*(.*)$') { $r.session = $Matches[1]; $r.ended = $Matches[2]; $r.reason = $Matches[3] }
      elseif ($s.StartsWith('Tasks:')) { $r.tasks = $s.Substring(6).Trim() }
      elseif ($s.StartsWith('Note: written automatically')) { $r.auto = $true }
      elseif ($s.StartsWith('## ')) { $cur = $map[$s.Substring(3).Trim().ToLower()] }
      elseif ($cur -and $s.StartsWith('- ') -and $s.Substring(2).Trim() -ne '(nothing)') { $r.$cur += $s.Substring(2).Trim() }
    }
    return $r
  }

  function Get-BoardConfig {
    foreach ($p in @($env:BOARD_CONFIG, (Join-Path $env:USERPROFILE '.jengo-board\config.json'), 'C:\ops\agent-board\config.json')) {
      if ($p -and (Test-Path $p)) { try { return (Get-Content $p -Raw | ConvertFrom-Json) } catch {} }
    }
    return $null
  }

  # Laatste sessieverslagen van het board. Geeft @{ items = @(...); note = '' }
  function Get-Reports([int]$limit = 40) {
    $c = Get-BoardConfig
    if (-not $c -or -not $c.url) { return @{ items = @(); note = 'Geen board-config (~/.jengo-board/config.json).' } }
    $key = $c.admin_key
    if (-not $key) { return @{ items = @(); note = 'Geen admin_key in de board-config: verslagen kunnen niet gelezen worden.' } }
    try {
      $u = $c.url.TrimEnd('/') + "/api/messages?topic=reports&newest=true&limit=$limit"
      $res = Invoke-RestMethod -Uri $u -Headers @{ Authorization = "Bearer $key" } -TimeoutSec 8
    } catch { return @{ items = @(); note = "Board niet bereikbaar: $($_.Exception.Message)" } }
    $items = @()
    foreach ($m in @($res.messages)) {
      if ($m.type -ne 'report') { continue }
      $p = ConvertFrom-Report $m.text
      $items += [pscustomobject]@{ id = $m.id; created = [DateTime]::Parse($m.created, [Globalization.CultureInfo]::InvariantCulture, 'AdjustToUniversal,AssumeUniversal'); sender = $m.sender_name; report = $p }
    }
    return @{ items = @($items | Sort-Object id -Descending); note = '' }
  }

  # Sessie-scores (zelfde model als JengoWork): Value, Urgency, Effort (Fibonacci). Prioriteit = Value x Urgency / Effort^2,
  # nooit opgeslagen maar afgeleid; 0/leeg zolang een van de drie ontbreekt. Opslag: ~/.jengo-board/session-scores.json (per sessie-id).
  function Get-ScoresPath { if ($env:SESSION_SCORES_JSON) { return $env:SESSION_SCORES_JSON } else { return (Join-Path (Join-Path $env:USERPROFILE '.jengo-board') 'session-scores.json') } }
  function Get-PriorityScore($v, $u, $e) {
    if ($v -and $u -and $e -and ([double]$e) -gt 0) { return [math]::Round(([double]$v * [double]$u) / ([double]$e * [double]$e), 2) }
    return 0
  }
  function Get-SessionScores {
    $p = Get-ScoresPath; $h = @{}
    if (-not (Test-Path $p)) { return $h }
    try { $j = Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $h }
    foreach ($prop in $j.PSObject.Properties) {
      $x = $prop.Value
      $h[$prop.Name] = @{ value = $x.value; urgency = $x.urgency; effort = $x.effort }
    }
    return $h
  }
  # alle drie leeg = score wissen
  function Set-SessionScore([string]$sid, $v, $u, $e) {
    $all = Get-SessionScores
    if ($v -or $u -or $e) { $all[$sid] = @{ value = $v; urgency = $u; effort = $e } } else { $all.Remove($sid) }
    $p = Get-ScoresPath; $dir = Split-Path $p -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $o = [ordered]@{}; foreach ($k in ($all.Keys | Sort-Object)) { $o[$k] = $all[$k] }
    $tmp = "$p.tmp"
    [IO.File]::WriteAllText($tmp, ($o | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding($false)))
    Move-Item $tmp $p -Force
  }

  # Constante Top 3 (jw-8821): ~/.jengo-board/top3.json, geschreven door jengo-agent-board client/top3.py (job: elk uur en bij wijziging).
  function Get-Top3 {
    $p = $(if ($env:TOP3_JSON) { $env:TOP3_JSON } else { Join-Path $env:USERPROFILE '.jengo-board\top3.json' })
    if (-not (Test-Path $p)) { return @{ items = @(); note = 'Nog geen Top 3 (jengo-agent-board client/top3.py run).'; sig = '' } }
    try { $j = Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return @{ items = @(); note = "Top 3 niet te lezen: $($_.Exception.Message)"; sig = '' } }
    $age = [DateTime]::UtcNow - ([DateTime]$j.generated).ToUniversalTime()
    return @{ items = @($j.items | Select-Object -First 3); note = $(if ($age.TotalHours -gt 6) { "Top 3 is $([int]$age.TotalHours) u oud: job draait niet?" } else { '' }); sig = [string]$j.signature }
  }

  # Hoort een sessie bij een top-3-onderwerp? Zelfde regel als top3.py matches(): taaknummer met marker (jw-N, #N, task N).
  # Geeft de plek (1..3) of 0. Tekst = sessietitel + map.
  function Get-PinRank($items, [string]$text) {
    $i = 0
    foreach ($it in @($items)) {
      $i++
      foreach ($k in @($it.keys)) {
        if ($k -and $text -match ('(?i)(?:jw-|#|task |taak |taken |tasks )' + [regex]::Escape([string]$k) + '(?!\d)')) { return $i }
      }
    }
    return 0
  }

  # Wat wacht op Martien: approvals_queue.py --json (jengo-agent-board). Geeft @{ items; note }
  function Get-Queue {
    $cands = @($env:JENGO_APPROVALS_QUEUE, 'F:\projects\jengo-agent-board\client\approvals_queue.py', 'E:\projects\jengo-agent-board\client\approvals_queue.py')
    $script = $cands | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
    if (-not $script) { return @{ items = @(); note = 'approvals_queue.py niet gevonden (zet JENGO_APPROVALS_QUEUE).' } }
    $py = (Get-Command python -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (-not $py) { return @{ items = @(); note = 'python niet gevonden.' } }
    if (-not $env:JENGOWORK_KEY) {
      foreach ($kf in @((Join-Path $env:USERPROFILE '.jengo-board\jengowork.key'), (Join-Path $env:USERPROFILE '.prospergenics\jengowork.key'))) {
        if (Test-Path $kf) { $env:JENGOWORK_KEY = (Get-Content $kf -Raw).Trim(); break }
      }
    }
    try {
      $env:PYTHONIOENCODING = 'utf-8'
      $raw = & $py -X utf8 $script --json 2>$null | Out-String
      $j = $raw | ConvertFrom-Json
    } catch { return @{ items = @(); note = "Wachtrij niet te lezen: $($_.Exception.Message)" } }
    return @{ items = @($j.items); note = (@($j.notes) -join '; ') }
  }
}
. $dataFns

$collect = {
  if (-not $global:JC) { $global:JC = @{ title = @{}; path = @{}; stamp = @{} } }
  function Get-Tail([string]$p, [int]$bytes) {
    $fs = [IO.File]::Open($p, 'Open', 'Read', 'ReadWrite')
    try {
      $len = $fs.Length; $start = [Math]::Max(0, $len - $bytes); $null = $fs.Seek($start, 'Begin')
      $buf = New-Object byte[] ($len - $start); $null = $fs.Read($buf, 0, $buf.Length)
      return [Text.Encoding]::UTF8.GetString($buf)
    } finally { $fs.Dispose() }
  }
  function Unesc([string]$s) { try { return (('"' + $s + '"') | ConvertFrom-Json) } catch { return $s } }

  $procs = Get-CimInstance Win32_Process
  $byPid = @{}; foreach ($p in $procs) { $byPid[[int]$p.ProcessId] = $p }

  # sessies uit ~/.claude/sessions met levend claude-proces
  $sess = @()
  foreach ($f in Get-ChildItem "$env:USERPROFILE\.claude\sessions\*.json" -ErrorAction SilentlyContinue) {
    try { $j = Get-Content $f.FullName -Raw | ConvertFrom-Json } catch { continue }
    $pr = $byPid[[int]$j.pid]
    if (-not $pr -or $pr.Name -ne 'claude.exe') { continue }
    if ($j.kind -ne 'interactive') { continue }
    $sess += $j
  }
  $sessByPid = @{}; foreach ($s in $sess) { $sessByPid[[int]$s.pid] = $s }

  # per sessie: nakomelingen-commandlines + board-wait
  $desc = @{}; foreach ($s in $sess) { $desc[$s.sessionId] = New-Object Collections.Generic.List[string] }
  $waitSid = @{}
  foreach ($p in $procs) {
    $cl = $p.CommandLine; if (-not $cl) { continue }
    if ($cl -match 'board\.py\s+wait\s+([0-9a-f-]{36})') { $waitSid[$Matches[1]] = $true }
    $cur = [int]$p.ParentProcessId; $d = 0
    while ($cur -and $d -lt 10) {
      if ($sessByPid.ContainsKey($cur)) { $desc[$sessByPid[$cur].sessionId].Add($cl); break }
      $nx = $byPid[$cur]; if (-not $nx) { break }; $cur = [int]$nx.ParentProcessId; $d++
    }
  }

  # vensters (Windows Terminal) via UI Automation
  $root = [Windows.Automation.AutomationElement]::RootElement
  $cond = New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::ClassNameProperty, 'CASCADIA_HOSTING_WINDOW_CLASS')
  $wins = @()
  foreach ($w in $root.FindAll('Children', $cond)) {
    $t = $w.Current.Name
    $wins += [pscustomobject]@{ hwnd = [int64]$w.Current.NativeWindowHandle; title = $t; clean = ($t -replace '^\S+\s+', '') }
  }

  $now = [DateTime]::UtcNow
  $out = @()
  foreach ($s in $sess) {
    $sid = $s.sessionId
    # transcript + titel (cache)
    if (-not $global:JC.path[$sid]) {
      $g = Get-ChildItem "$env:USERPROFILE\.claude\projects\*\$sid.jsonl" -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($g) { $global:JC.path[$sid] = $g.FullName }
    }
    $tp = $global:JC.path[$sid]
    $tail = ''
    if ($tp) { try { $tail = Get-Tail $tp 400000 } catch {} }
    $title = $null
    if ($tail) {
      $m = [regex]::Matches($tail, '"customTitle":"((?:[^"\\]|\\.)*)"'); if ($m.Count) { $title = Unesc $m[$m.Count - 1].Groups[1].Value }
      if (-not $title) { $m = [regex]::Matches($tail, '"aiTitle":"((?:[^"\\]|\\.)*)"'); if ($m.Count) { $title = Unesc $m[$m.Count - 1].Groups[1].Value } }
    }
    if ($title) { $global:JC.title[$sid] = $title } else { $title = $global:JC.title[$sid] }
    if (-not $title) { $title = $s.name }

    # recente activiteit in transcript: poller-scripts met tijdstempel
    $recent = { param($rx)
      $best = [DateTime]::MinValue
      foreach ($mm in [regex]::Matches($tail, $rx)) {
        $ts = [regex]::Match($tail.Substring($mm.Index, [Math]::Min(6000, $tail.Length - $mm.Index)), '"timestamp":"([^"]+)"')
        if ($ts.Success) { $d = [DateTime]::MinValue; if ([DateTime]::TryParse($ts.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture, 'AdjustToUniversal,AssumeUniversal', [ref]$d) -and $d -gt $best) { $best = $d } }
      }
      return (($now - $best).TotalMinutes -lt 6)
    }
    $dj = ($desc[$sid] -join "`n")
    $wa = ($dj -match 'wa_team_poll|wa-poll|whatsapp_poll') -or ($tail -and (& $recent '"command":"[^"]*wa_team_poll\.py'))
    $me = ($dj -match 'meeting_poll') -or ($tail -and (& $recent '"command":"[^"]*meeting_poll\.py'))
    $ag = [bool]$waitSid[$sid]

    $win = $wins | Where-Object { $_.clean -eq $title } | Select-Object -First 1
    $out += [pscustomobject]@{
      sid = $sid; pid = [int]$s.pid; title = $title; status = $s.status; cwd = $s.cwd
      hwnd = $(if ($win) { $win.hwnd } else { 0 }); winTitle = $(if ($win) { $win.title } else { '' })
      agents = [bool]$ag; wa = [bool]$wa; meet = [bool]$me
    }
  }
  return ($out | Sort-Object title)
}

# ---------------- UI ----------------
if ($NoUi) { return }
$brush = { param($h) (New-Object Windows.Media.BrushConverter).ConvertFromString($h) }
$bg = & $brush '#14171c'; $rowBg = & $brush '#1d222a'; $rowHover = & $brush '#262d38'
$fg = & $brush '#e6e9ef'; $dim = & $brush '#7d8794'; $off = & $brush '#2c333d'
$cA = & $brush '#3fb950'; $cW = & $brush '#25d366'; $cM = & $brush '#58a6ff'; $cBusy = & $brush '#f0b429'; $cIdle = & $brush '#8b949e'
$cHigh = & $brush '#f85149'; $cMed = & $brush '#f0b429'; $cLow = & $brush '#8b949e'; $cLink = & $brush '#58a6ff'

$win = New-Object Windows.Window
$win.Title = 'Jengo sessies'; $win.Width = 520; $win.Height = 560; $win.Background = $bg
$win.FontFamily = 'Segoe UI'; $win.Topmost = $true; $win.WindowStartupLocation = 'Manual'
$win.Left = [Windows.SystemParameters]::WorkArea.Right - 540; $win.Top = 60

$dock = New-Object Windows.Controls.DockPanel
$head = New-Object Windows.Controls.DockPanel; $head.Margin = '12,10,12,6'
[Windows.Controls.DockPanel]::SetDock($head, 'Top')
$hTitle = New-Object Windows.Controls.TextBlock; $hTitle.Text = 'Jengo sessies'; $hTitle.Foreground = $fg; $hTitle.FontSize = 16; $hTitle.FontWeight = 'SemiBold'
$cnt = New-Object Windows.Controls.TextBlock; $cnt.Foreground = $dim; $cnt.HorizontalAlignment = 'Right'; $cnt.VerticalAlignment = 'Center'
[Windows.Controls.DockPanel]::SetDock($cnt, 'Right')
. (Join-Path $PSScriptRoot 'WhatsAppMonitor.ps1')
$waBtn = New-Object Windows.Controls.Button; $waBtn.Content = 'WhatsApp Monitor'; $waBtn.Padding = '10,2,10,2'; $waBtn.Margin = '0,0,10,0'
$waBtn.Add_Click({ Show-WaMonitor })
[Windows.Controls.DockPanel]::SetDock($waBtn, 'Right')
$head.Children.Add($cnt) | Out-Null; $head.Children.Add($waBtn) | Out-Null; $head.Children.Add($hTitle) | Out-Null
$dock.Children.Add($head) | Out-Null

# tabbalk
$tabBar = New-Object Windows.Controls.StackPanel; $tabBar.Orientation = 'Horizontal'; $tabBar.Margin = '12,0,12,6'
[Windows.Controls.DockPanel]::SetDock($tabBar, 'Top')
$dock.Children.Add($tabBar) | Out-Null

# elk tabblad: kop (uitleg/noot) + top3-plek + scrollbare lijst
$tabs = [ordered]@{}
function New-Tab($name) {
  $t = @{}
  $t.name = $name
  $t.root = New-Object Windows.Controls.DockPanel
  $t.note = New-Object Windows.Controls.TextBlock; $t.note.Foreground = $dim; $t.note.FontSize = 11; $t.note.Margin = '14,0,12,6'; $t.note.TextWrapping = 'Wrap'
  [Windows.Controls.DockPanel]::SetDock($t.note, 'Top')
  # PLEK VOOR "TOP 3": later vullen met max. 3 kaarten bovenaan het tabblad ($tabs[<naam>].top3.Children.Add(...) en Visibility = 'Visible').
  $t.top3 = New-Object Windows.Controls.StackPanel; $t.top3.Margin = '8,0,8,4'; $t.top3.Visibility = 'Collapsed'
  [Windows.Controls.DockPanel]::SetDock($t.top3, 'Top')
  $t.scroll = New-Object Windows.Controls.ScrollViewer; $t.scroll.VerticalScrollBarVisibility = 'Auto'
  $t.list = New-Object Windows.Controls.StackPanel; $t.list.Margin = '8,0,8,8'
  $t.scroll.Content = $t.list
  $t.root.Children.Add($t.note) | Out-Null; $t.root.Children.Add($t.top3) | Out-Null; $t.root.Children.Add($t.scroll) | Out-Null
  $t.root.Visibility = 'Collapsed'
  $t.label = ''; $t.sig = ''
  $btn = New-Object Windows.Controls.Border; $btn.Padding = '10,5,10,5'; $btn.Margin = '0,0,4,0'; $btn.CornerRadius = 5; $btn.Cursor = 'Hand'
  $btn.Child = New-Object Windows.Controls.TextBlock; $btn.Child.FontSize = 13; $btn.Child.FontWeight = 'SemiBold'
  $btn.Tag = $name
  $t.btn = $btn
  $btn.Add_MouseLeftButtonUp({ param($s, $e) Select-Tab $s.Tag })
  $tabBar.Children.Add($btn) | Out-Null
  $tabs[$name] = $t
}
function Set-TabLabel($name, $text) { $tabs[$name].label = $text; $tabs[$name].btn.Child.Text = $text }
function Select-Tab($name) {
  $script:activeTab = $name
  foreach ($k in $tabs.Keys) {
    $on = ($k -eq $name)
    $tabs[$k].root.Visibility = $(if ($on) { 'Visible' } else { 'Collapsed' })
    $tabs[$k].btn.Background = $(if ($on) { $rowHover } else { $rowBg })
    $tabs[$k].btn.Child.Foreground = $(if ($on) { $fg } else { $dim })
  }
  Update-Count
}
New-Tab 'Wachtrij'; New-Tab 'Sessies'; New-Tab 'Verslagen'
foreach ($k in $tabs.Keys) { Set-TabLabel $k $k; $dock.Children.Add($tabs[$k].root) | Out-Null }
$win.Content = $dock
$script:activeTab = 'Sessies'
$script:counts = @{ Wachtrij = 0; Sessies = 0; Verslagen = 0 }
function Update-Count {
  $cnt.Text = switch ($script:activeTab) {
    'Wachtrij' { "$($script:counts.Wachtrij) wachten op jou" }
    'Verslagen' { "$($script:counts.Verslagen) $(if ($script:counts.Verslagen -eq 1) { 'verslag' } else { 'verslagen' })" }
    default { "$($script:counts.Sessies) sessies" }
  }
}

$tabs['Sessies'].note.Text = 'A = luistert op agent board   W = pollt WhatsApp   M = pollt meeting   Getal = prioriteit (waarde x urgentie / inspanning^2), klik voor de drie scores'
$tabs['Wachtrij'].note.Text = 'laden...'
$tabs['Verslagen'].note.Text = 'laden...'

function Focus-Window([int64]$h) {
  $p = [IntPtr]$h
  if ([Win32]::IsIconic($p)) { [Win32]::ShowWindow($p, 9) | Out-Null }
  [Win32]::keybd_event(0x12, 0, 0, 0); [Win32]::keybd_event(0x12, 0, 2, 0)   # alt-tik: foreground-lock omzeilen
  [Win32]::SetForegroundWindow($p) | Out-Null
}

function New-Badge($letter, $on, $color) {
  $b = New-Object Windows.Controls.Border; $b.Width = 24; $b.Height = 22; $b.CornerRadius = 4; $b.Margin = '3,0,0,0'
  $t = New-Object Windows.Controls.TextBlock; $t.Text = $letter; $t.FontSize = 12; $t.FontWeight = 'Bold'
  $t.HorizontalAlignment = 'Center'; $t.VerticalAlignment = 'Center'
  if ($on) { $b.Background = $color; $t.Foreground = & $brush '#0b0e12' } else { $b.Background = $off; $t.Foreground = & $brush '#4a535f' }
  $b.Child = $t; return $b
}

# prioriteitskleur: logaritmisch rood (laag) -> geel -> groen (hoog), net als scoreColor in JengoWork (bereik 0.1 .. 100)
function Get-ScoreBrush([double]$score) {
  $t = ([math]::Log([math]::Max(0.1, [math]::Min(100, $score))) - [math]::Log(0.1)) / ([math]::Log(100) - [math]::Log(0.1))
  if ($t -lt 0.5) { $r = 240; $g = [int](80 + 160 * ($t / 0.5)) } else { $r = [int](240 - 170 * (($t - 0.5) / 0.5)); $g = 200 }
  return (& $brush ('#{0:x2}{1:x2}3a' -f $r, $g))
}

$fib = @(1, 2, 3, 5, 8, 13, 21)
function Get-DlgValue([string]$k) { $x = $script:dlg.boxes[$k].SelectedItem; if ($x -and $x -ne '-') { return [int]$x } else { return $null } }
function Update-ScoreDialog {
  $sc = Get-PriorityScore (Get-DlgValue 'value') (Get-DlgValue 'urgency') (Get-DlgValue 'effort')
  $script:dlg.res.Text = $(if ($sc -gt 0) { "Prioriteit: $sc" } else { 'Prioriteit: nog niet gescoord (vul alle drie in)' })
}
# klik op de prioriteitsscore: toon/wijzig de drie deelscores (Waarde, Urgentie, Inspanning); prioriteit rekent live mee
function Show-ScoreDialog($item) {
  $cur = (Get-SessionScores)[$item.sid]
  $d = New-Object Windows.Window
  $d.Title = 'Score: ' + $item.title; $d.Width = 360; $d.SizeToContent = 'Height'; $d.Background = $bg; $d.FontFamily = 'Segoe UI'
  $d.Topmost = $true; $d.Owner = $win; $d.WindowStartupLocation = 'CenterOwner'; $d.ResizeMode = 'NoResize'
  $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = '16,14,16,14'
  $h = New-Object Windows.Controls.TextBlock; $h.Text = $item.title; $h.Foreground = $fg; $h.FontSize = 14; $h.FontWeight = 'SemiBold'; $h.TextWrapping = 'Wrap'; $h.Margin = '0,0,0,10'
  $sp.Children.Add($h) | Out-Null
  $boxes = @{}
  foreach ($def in @(@('value', 'Waarde (value)', 'Hoeveel levert dit op?'), @('urgency', 'Urgentie (urgency)', 'Hoe snel moet het?'), @('effort', 'Inspanning (effort)', 'Hoeveel werk is het?'))) {
    $g = New-Object Windows.Controls.Grid; $g.Margin = '0,3,0,3'
    foreach ($w in @('*', '70')) { $cd = New-Object Windows.Controls.ColumnDefinition; $cd.Width = $w; $g.ColumnDefinitions.Add($cd) }
    $lp = New-Object Windows.Controls.StackPanel
    $l1 = New-Object Windows.Controls.TextBlock; $l1.Text = $def[1]; $l1.Foreground = $fg; $l1.FontSize = 13
    $l2 = New-Object Windows.Controls.TextBlock; $l2.Text = $def[2]; $l2.Foreground = $dim; $l2.FontSize = 11
    $lp.Children.Add($l1) | Out-Null; $lp.Children.Add($l2) | Out-Null
    $cb = New-Object Windows.Controls.ComboBox; $cb.VerticalAlignment = 'Center'
    $cb.Items.Add('-') | Out-Null; foreach ($f in $fib) { $cb.Items.Add([string]$f) | Out-Null }
    $cv = if ($cur) { $cur[$def[0]] } else { $null }
    $cb.SelectedItem = $(if ($cv) { [string]$cv } else { '-' })
    [Windows.Controls.Grid]::SetColumn($cb, 1)
    $g.Children.Add($lp) | Out-Null; $g.Children.Add($cb) | Out-Null
    $sp.Children.Add($g) | Out-Null
    $boxes[$def[0]] = $cb
  }
  $res = New-Object Windows.Controls.TextBlock; $res.Foreground = $fg; $res.FontSize = 13; $res.Margin = '0,10,0,0'
  $frm = New-Object Windows.Controls.TextBlock; $frm.Foreground = $dim; $frm.FontSize = 11; $frm.Text = 'Prioriteit = Waarde x Urgentie / Inspanning^2 (zoals in JengoWork)'; $frm.TextWrapping = 'Wrap'
  $script:dlg = @{ item = $item; boxes = $boxes; res = $res; win = $d }
  foreach ($cb in $boxes.Values) { $cb.Add_SelectionChanged({ Update-ScoreDialog }) }
  Update-ScoreDialog
  $sp.Children.Add($res) | Out-Null; $sp.Children.Add($frm) | Out-Null
  $bp = New-Object Windows.Controls.StackPanel; $bp.Orientation = 'Horizontal'; $bp.HorizontalAlignment = 'Right'; $bp.Margin = '0,12,0,0'
  $ok = New-Object Windows.Controls.Button; $ok.Content = 'Opslaan'; $ok.Padding = '14,4,14,4'; $ok.Margin = '0,0,6,0'; $ok.IsDefault = $true
  $cn = New-Object Windows.Controls.Button; $cn.Content = 'Annuleren'; $cn.Padding = '14,4,14,4'; $cn.IsCancel = $true
  $ok.Add_Click({
    $x = $script:dlg
    Set-SessionScore $x.item.sid (Get-DlgValue 'value') (Get-DlgValue 'urgency') (Get-DlgValue 'effort')
    $tabs['Sessies'].sig = ''
    if ($script:lastSessions.Count) { Render-Sessions $script:lastSessions }
    $x.win.Close()
  })
  $bp.Children.Add($ok) | Out-Null; $bp.Children.Add($cn) | Out-Null; $sp.Children.Add($bp) | Out-Null
  $d.Content = $sp
  $d.ShowDialog() | Out-Null
}

$stashPrompt = 'Stash deze sessie nu: sla met de stash MCP (stash_save) een handoff op met waar je mee bezig bent, de stand van zaken, wat nog openstaat en hoe iemand verder kan. Meld daarna de stash-id.'
function Send-Stash($item) {
  $r = [Windows.MessageBox]::Show("Sessie '$($item.title)' vragen zichzelf te stashen?", 'Stash sessie', 'YesNo', 'Question')
  if ($r -ne 'Yes') { return }
  Focus-Window $item.hwnd
  Start-Sleep -Milliseconds 400
  $old = $null; try { $old = [Windows.Clipboard]::GetText() } catch {}
  [Windows.Clipboard]::SetText($stashPrompt)
  [Windows.Forms.SendKeys]::SendWait('^v'); Start-Sleep -Milliseconds 250; [Windows.Forms.SendKeys]::SendWait('{ENTER}')
  Start-Sleep -Milliseconds 300
  if ($old) { try { [Windows.Clipboard]::SetText($old) } catch {} }
}

# ---- tabblad Sessies
function Render-Sessions($items) {
  $t = $tabs['Sessies']
  $script:counts.Sessies = @($items).Count
  $script:lastSessions = $items
  # vastgepind = sessie op een top-3-onderwerp: bovenaan, met plek-nummer
  $scores = Get-SessionScores
  $items = @($items | ForEach-Object {
      $sc = $scores[$_.sid]
      $pv = $(if ($sc) { Get-PriorityScore $sc.value $sc.urgency $sc.effort } else { 0 })
      $_ | Add-Member -NotePropertyName pin -NotePropertyValue (Get-PinRank $script:top3Items "$($_.title) $($_.cwd)") -Force -PassThru |
        Add-Member -NotePropertyName prio -NotePropertyValue $pv -Force -PassThru |
        Add-Member -NotePropertyName sc -NotePropertyValue $sc -Force -PassThru } |
    Sort-Object @{ e = { if ($_.pin) { $_.pin } else { 99 } } }, @{ e = { $_.prio }; Descending = $true }, title)
  $sig = ($items | ForEach-Object { "$($_.sid)|$($_.title)|$($_.status)|$($_.hwnd)|$($_.agents)|$($_.wa)|$($_.meet)|$($_.pin)|$($_.prio)|$($_.sc.value)/$($_.sc.urgency)/$($_.sc.effort)" }) -join ';'
  Set-TabLabel 'Sessies' 'Sessies'
  Update-Count
  if ($sig -eq $t.sig) { return }
  $t.sig = $sig
  $list = $t.list
  $list.Children.Clear()
  foreach ($it in $items) {
    $row = New-Object Windows.Controls.Border; $row.Background = $rowBg; $row.CornerRadius = 6; $row.Margin = '0,3,0,3'; $row.Padding = '10,8,8,8'
    $row.Cursor = $(if ($it.hwnd) { 'Hand' } else { 'Arrow' }); $row.Opacity = $(if ($it.hwnd) { 1.0 } else { 0.55 })
    $g = New-Object Windows.Controls.Grid
    foreach ($w in @('Auto', '*', 'Auto', 'Auto', 'Auto')) { $cd = New-Object Windows.Controls.ColumnDefinition; $cd.Width = $w; $g.ColumnDefinitions.Add($cd) }
    $dot = New-Object Windows.Shapes.Ellipse; $dot.Width = 10; $dot.Height = 10; $dot.Margin = '0,0,10,0'; $dot.VerticalAlignment = 'Center'
    $dot.Fill = $(if ($it.status -eq 'busy') { $cBusy } else { $cIdle })
    $sp = New-Object Windows.Controls.StackPanel; $sp.VerticalAlignment = 'Center'
    $n = New-Object Windows.Controls.TextBlock; $n.Text = $(if ($it.pin) { [string][char]0x2605 + " $($it.pin)  $($it.title)" } else { $it.title }); $n.Foreground = $(if ($it.pin) { $cMed } else { $fg }); $n.FontSize = 13.5; $n.TextTrimming = 'CharacterEllipsis'
    $leaf = if ($it.cwd) { Split-Path $it.cwd -Leaf } else { '' }
    $s2 = New-Object Windows.Controls.TextBlock; $s2.Foreground = $dim; $s2.FontSize = 11
    $s2.Text = "$leaf  -  $($it.sid.Substring(0,8))  -  $(if ($it.status -eq 'busy') {'bezig'} else {'wacht'})" + $(if (-not $it.hwnd) { '  -  geen venster' } else { '' })
    $sp.Children.Add($n) | Out-Null; $sp.Children.Add($s2) | Out-Null
    $bp = New-Object Windows.Controls.StackPanel; $bp.Orientation = 'Horizontal'; $bp.VerticalAlignment = 'Center'; $bp.Margin = '8,0,8,0'
    $bp.Children.Add((New-Badge 'A' $it.agents $cA)) | Out-Null
    $bp.Children.Add((New-Badge 'W' $it.wa $cW)) | Out-Null
    $bp.Children.Add((New-Badge 'M' $it.meet $cM)) | Out-Null
    $btn = New-Object Windows.Controls.Button; $btn.Content = 'Stash'; $btn.Padding = '10,3,10,3'; $btn.VerticalAlignment = 'Center'
    $btn.IsEnabled = [bool]$it.hwnd; $btn.ToolTip = 'Vraag deze sessie zichzelf te stashen'
    $btn.Tag = $it
    $btn.Add_Click({ param($s, $e) $e.Handled = $true; Send-Stash $s.Tag })
    # prioriteitsscore: klikbaar, opent de drie deelscores (leeg = nog niet gescoord)
    $sb = New-Object Windows.Controls.Border; $sb.Width = 40; $sb.Height = 24; $sb.CornerRadius = 5; $sb.Margin = '8,0,0,0'; $sb.Cursor = 'Hand'; $sb.VerticalAlignment = 'Center'
    $st = New-Object Windows.Controls.TextBlock; $st.FontSize = 12; $st.FontWeight = 'Bold'; $st.HorizontalAlignment = 'Center'; $st.VerticalAlignment = 'Center'
    if ($it.prio -gt 0) {
      $sb.Background = Get-ScoreBrush $it.prio; $st.Foreground = & $brush '#0b0e12'; $st.Text = $(if ($it.prio -lt 10) { '{0:0.##}' -f $it.prio } else { '{0:0.#}' -f $it.prio })
      $sb.ToolTip = "Prioriteit $($it.prio) = waarde $($it.sc.value) x urgentie $($it.sc.urgency) / inspanning $($it.sc.effort)^2 (klik om te wijzigen)"
    } else {
      $sb.Background = $off; $st.Foreground = & $brush '#7d8794'; $st.Text = [string][char]0x2013
      $sb.ToolTip = 'Nog niet gescoord: klik om waarde, urgentie en inspanning in te vullen'
    }
    $sb.Child = $st; $sb.Tag = $it
    $sb.Add_MouseLeftButtonUp({ param($s, $e) $e.Handled = $true; Show-ScoreDialog $s.Tag })
    [Windows.Controls.Grid]::SetColumn($sp, 1); [Windows.Controls.Grid]::SetColumn($sb, 2); [Windows.Controls.Grid]::SetColumn($bp, 3); [Windows.Controls.Grid]::SetColumn($btn, 4)
    $g.Children.Add($dot) | Out-Null; $g.Children.Add($sp) | Out-Null; $g.Children.Add($sb) | Out-Null; $g.Children.Add($bp) | Out-Null; $g.Children.Add($btn) | Out-Null
    $row.Child = $g; $row.Tag = $it
    $row.Add_MouseEnter({ param($s, $e) $s.Background = $rowHover }); $row.Add_MouseLeave({ param($s, $e) $s.Background = $rowBg })
    $row.Add_MouseLeftButtonUp({ param($s, $e) if ($s.Tag.hwnd) { Focus-Window $s.Tag.hwnd } })
    $list.Children.Add($row) | Out-Null
  }
}

# tekst met klikbare links ([tekst](url) en kale https-urls)
function Add-LinkedText($tb, [string]$text) {
  $rx = '\[([^\]]+)\]\((https?://[^)\s]+)\)|(https?://[^\s)]+)'
  $pos = 0
  foreach ($m in [regex]::Matches($text, $rx)) {
    if ($m.Index -gt $pos) { $tb.Inlines.Add((New-Object Windows.Documents.Run($text.Substring($pos, $m.Index - $pos)))) }
    $url = $(if ($m.Groups[2].Success) { $m.Groups[2].Value } else { $m.Groups[3].Value })
    $label = $(if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[3].Value })
    $h = New-Object Windows.Documents.Hyperlink((New-Object Windows.Documents.Run($label)))
    $h.Foreground = $cLink; $h.ToolTip = $url; $h.Tag = $url
    $h.Add_Click({ param($s, $e) try { Start-Process $s.Tag } catch {} })
    $tb.Inlines.Add($h)
    $pos = $m.Index + $m.Length
  }
  if ($pos -lt $text.Length) { $tb.Inlines.Add((New-Object Windows.Documents.Run($text.Substring($pos)))) }
}

# ---- tabblad Wachtrij
function Render-Queue($res) {
  $t = $tabs['Wachtrij']
  $items = @($res.items)
  $script:counts.Wachtrij = $items.Count
  Set-TabLabel 'Wachtrij' $(if ($items.Count) { "Wachtrij ($($items.Count))" } else { 'Wachtrij' })
  Update-Count
  $t.note.Text = $(if ($res.note) { "Hoogste risico en langst wachtend eerst. Let op: $($res.note)" } else { 'Hoogste risico en langst wachtend eerst. Klik op een rij om het te beslissen.' })
  $sig = ($items | ForEach-Object { "$($_.source)|$($_.id)|$($_.risk)|$($_.age_min)" }) -join ';'
  if ($sig -eq $t.sig) { return }
  $t.sig = $sig
  $t.list.Children.Clear()
  if (-not $items.Count) {
    $e = New-Object Windows.Controls.TextBlock; $e.Text = 'Niets wacht op jou.'; $e.Foreground = $dim; $e.Margin = '10,10,10,10'
    $t.list.Children.Add($e) | Out-Null
    return
  }
  foreach ($it in $items) {
    $row = New-Object Windows.Controls.Border; $row.Background = $rowBg; $row.CornerRadius = 6; $row.Margin = '0,3,0,3'; $row.Padding = '10,8,8,8'; $row.Cursor = 'Hand'
    $g = New-Object Windows.Controls.Grid
    foreach ($w in @('Auto', '*', 'Auto')) { $cd = New-Object Windows.Controls.ColumnDefinition; $cd.Width = $w; $g.ColumnDefinitions.Add($cd) }
    $chip = New-Object Windows.Controls.Border; $chip.CornerRadius = 4; $chip.Padding = '6,1,6,1'; $chip.Margin = '0,0,10,0'; $chip.VerticalAlignment = 'Center'
    $chip.Background = $(switch ($it.risk) { 'HIGH' { $cHigh } 'MEDIUM' { $cMed } default { $cLow } })
    $ct = New-Object Windows.Controls.TextBlock; $ct.Text = [string]$it.risk; $ct.FontSize = 10; $ct.FontWeight = 'Bold'; $ct.Foreground = & $brush '#0b0e12'
    $chip.Child = $ct
    $sp = New-Object Windows.Controls.StackPanel; $sp.VerticalAlignment = 'Center'
    $n = New-Object Windows.Controls.TextBlock; $n.Text = [string]$it.what; $n.Foreground = $fg; $n.FontSize = 13; $n.TextWrapping = 'Wrap'
    $s2 = New-Object Windows.Controls.TextBlock; $s2.Foreground = $dim; $s2.FontSize = 11; $s2.TextWrapping = 'Wrap'
    $s2.Text = "$($it.source)#$($it.id)  -  $(if ($it.why) { $it.why } else { 'geen reden opgegeven' })  -  $($it.who)"
    $sp.Children.Add($n) | Out-Null; $sp.Children.Add($s2) | Out-Null
    $age = New-Object Windows.Controls.TextBlock; $age.Foreground = $dim; $age.FontSize = 11; $age.VerticalAlignment = 'Center'; $age.Margin = '8,0,0,0'
    $age.Text = $(if ($null -ne $it.age_min) { "wacht " + $(if ($it.age_min -lt 120) { "$($it.age_min) min" } else { "$([int][Math]::Floor($it.age_min / 60)) u" }) } else { '' })
    [Windows.Controls.Grid]::SetColumn($sp, 1); [Windows.Controls.Grid]::SetColumn($age, 2)
    $g.Children.Add($chip) | Out-Null; $g.Children.Add($sp) | Out-Null; $g.Children.Add($age) | Out-Null
    $row.Child = $g; $row.Tag = $it.link
    $row.Add_MouseEnter({ param($s, $e) $s.Background = $rowHover }); $row.Add_MouseLeave({ param($s, $e) $s.Background = $rowBg })
    $row.Add_MouseLeftButtonUp({ param($s, $e) if ($s.Tag) { try { Start-Process $s.Tag } catch {} } })
    $t.list.Children.Add($row) | Out-Null
  }
}

# ---- tabblad Verslagen
$script:openReports = @{}
function Render-Reports($res) {
  $t = $tabs['Verslagen']
  $items = @($res.items)
  $script:counts.Verslagen = $items.Count
  Update-Count
  $t.note.Text = $(if ($res.note) { $res.note } else { 'Sessieverslagen van het agent board, nieuwste eerst. Klik een verslag om het te openen.' })
  $sig = ($items | ForEach-Object { "$($_.id)" }) -join ';'
  if ($sig -eq $t.sig) { return }
  $t.sig = $sig
  $t.list.Children.Clear()
  if (-not $items.Count) {
    $e = New-Object Windows.Controls.TextBlock; $e.Text = $(if ($res.note) { '' } else { 'Nog geen verslagen.' }); $e.Foreground = $dim; $e.Margin = '10,10,10,10'
    $t.list.Children.Add($e) | Out-Null
    return
  }
  foreach ($it in $items) {
    $r = $it.report
    $card = New-Object Windows.Controls.Border; $card.Background = $rowBg; $card.CornerRadius = 6; $card.Margin = '0,3,0,3'; $card.Padding = '10,8,10,8'; $card.Cursor = 'Hand'
    $col = New-Object Windows.Controls.StackPanel
    $title = New-Object Windows.Controls.TextBlock; $title.Foreground = $fg; $title.FontSize = 13.5; $title.TextWrapping = 'Wrap'
    $title.Text = $(if ($r.title) { $r.title } else { '(zonder titel)' })
    $meta = New-Object Windows.Controls.TextBlock; $meta.Foreground = $dim; $meta.FontSize = 11; $meta.TextWrapping = 'Wrap'
    $nWait = @($r.waiting).Count
    $meta.Text = "$(Get-AgeText $it.created) geleden  -  $($it.sender)" + $(if ($r.auto) { '  -  automatisch' } else { '' }) + $(if ($nWait) { "  -  $nWait wacht op jou" } else { '' })
    $col.Children.Add($title) | Out-Null; $col.Children.Add($meta) | Out-Null
    $detail = New-Object Windows.Controls.StackPanel; $detail.Margin = '0,6,0,0'
    $detail.Visibility = $(if ($script:openReports[$it.id]) { 'Visible' } else { 'Collapsed' })
    foreach ($sec in @(@('Gedaan', $r.done), @('Wacht op Martien', $r.waiting), @('Taken aangemaakt', $r.created), @('PRs en deploys', $r.prs))) {
      $h = New-Object Windows.Controls.TextBlock; $h.Text = $sec[0]; $h.Foreground = $fg; $h.FontWeight = 'SemiBold'; $h.FontSize = 12; $h.Margin = '0,6,0,2'
      $detail.Children.Add($h) | Out-Null
      $lines = @($sec[1])
      if (-not $lines.Count) { $z = New-Object Windows.Controls.TextBlock; $z.Text = '-'; $z.Foreground = $dim; $z.FontSize = 12; $detail.Children.Add($z) | Out-Null }
      foreach ($l in $lines) {
        $tb = New-Object Windows.Controls.TextBlock; $tb.Foreground = $dim; $tb.FontSize = 12; $tb.TextWrapping = 'Wrap'; $tb.Margin = '8,0,0,1'
        $tb.Inlines.Add((New-Object Windows.Documents.Run('- ')))
        Add-LinkedText $tb $l
        $detail.Children.Add($tb) | Out-Null
      }
    }
    if ($r.session) { $sx = New-Object Windows.Controls.TextBlock; $sx.Text = "Sessie: $($r.session)  -  $($r.ended)"; $sx.Foreground = $dim; $sx.FontSize = 10.5; $sx.Margin = '0,8,0,0'; $detail.Children.Add($sx) | Out-Null }
    $col.Children.Add($detail) | Out-Null
    $card.Child = $col; $card.Tag = @{ detail = $detail; id = $it.id }
    $card.Add_MouseEnter({ param($s, $e) $s.Background = $rowHover }); $card.Add_MouseLeave({ param($s, $e) $s.Background = $rowBg })
    $card.Add_MouseLeftButtonUp({ param($s, $e)
      if ($e.OriginalSource -is [Windows.Documents.Run] -and $e.OriginalSource.Parent -is [Windows.Documents.Hyperlink]) { return }
      $d = $s.Tag.detail; $open = ($d.Visibility -ne 'Visible')
      $d.Visibility = $(if ($open) { 'Visible' } else { 'Collapsed' }); $script:openReports[$s.Tag.id] = $open })
    $t.list.Children.Add($card) | Out-Null
  }
}

# ---- Top 3 (jw-8821): gereserveerde plek bovenaan elk tabblad; klik = taak openen. Sessies op die onderwerpen worden vastgepind.
$script:top3Items = @(); $script:top3Sig = ''; $script:lastSessions = @()
function Render-Top3($res) {
  $items = @($res.items)
  $sig = "$($res.sig)|$($res.note)"
  if ($sig -eq $script:top3Sig) { return }
  $script:top3Sig = $sig; $script:top3Items = $items
  foreach ($k in $tabs.Keys) {
    $panel = $tabs[$k].top3
    $panel.Children.Clear()
    if (-not $items.Count -and -not $res.note) { $panel.Visibility = 'Collapsed'; continue }
    $panel.Visibility = 'Visible'
    $h = New-Object Windows.Controls.TextBlock; $h.Text = 'TOP 3'; $h.Foreground = $cMed; $h.FontSize = 11; $h.FontWeight = 'Bold'; $h.Margin = '2,0,0,2'
    $panel.Children.Add($h) | Out-Null
    $i = 0
    foreach ($it in $items) {
      $i++
      $card = New-Object Windows.Controls.Border; $card.Background = $rowBg; $card.CornerRadius = 5; $card.Margin = '0,1,0,1'; $card.Padding = '8,4,8,4'
      $tb = New-Object Windows.Controls.TextBlock; $tb.Foreground = $fg; $tb.FontSize = 12; $tb.TextTrimming = 'CharacterEllipsis'
      $ref = $(if ($it.link) { "jw-$($it.id)" } else { 'open punt' })
      $tb.Text = "$i  $ref  $($it.title)"
      $card.Child = $tb; $card.ToolTip = "score $($it.score) ($((@($it.why)) -join ', '))"
      if ($it.link) { $card.Cursor = 'Hand'; $card.Tag = $it.link; $card.Add_MouseLeftButtonUp({ param($s, $e) Start-Process $s.Tag }) }
      $panel.Children.Add($card) | Out-Null
    }
    if ($res.note) {
      $n = New-Object Windows.Controls.TextBlock; $n.Text = $res.note; $n.Foreground = $dim; $n.FontSize = 10.5; $n.Margin = '2,2,0,0'; $n.TextWrapping = 'Wrap'
      $panel.Children.Add($n) | Out-Null
    }
  }
  # sessies opnieuw tekenen: vastpinnen hangt van de Top 3 af
  $tabs['Sessies'].sig = ''
  if ($script:lastSessions.Count) { Render-Sessions $script:lastSessions }
}

# ---- achtergrond-jobs: elk eigen runspace, zodat de UI niet hapert (sessies elke 2 s, verslagen 30 s, wachtrij 60 s)
function New-Job($name, [string]$body, [int]$every, $render) {
  $rs = [runspacefactory]::CreateRunspace(); $rs.ApartmentState = 'STA'; $rs.Open()
  return @{ name = $name; rs = $rs; body = $body; every = $every; render = $render; ps = $null; h = $null; last = [DateTime]::MinValue }
}
$jobs = @(
  (New-Job 'sessies' ($collect.ToString()) 2 { param($r) Render-Sessions @($r) }),
  (New-Job 'wachtrij' 'Get-Queue' 60 { param($r) Render-Queue (@($r)[0]) }),
  (New-Job 'verslagen' 'Get-Reports' 30 { param($r) Render-Reports (@($r)[0]) }),
  (New-Job 'top3' 'Get-Top3' 30 { param($r) Render-Top3 (@($r)[0]) })
)
function Tick-Jobs {
  foreach ($j in $jobs) {
    if ($j.h -and $j.h.IsCompleted) {
      try { $res = $j.ps.EndInvoke($j.h); & $j.render @($res) } catch {}
      $j.ps.Dispose(); $j.ps = $null; $j.h = $null
    }
    if (-not $j.h -and (([DateTime]::UtcNow - $j.last).TotalSeconds -ge $j.every)) {
      $j.last = [DateTime]::UtcNow
      $j.ps = [powershell]::Create(); $j.ps.Runspace = $j.rs
      $null = $j.ps.AddScript($dataFns.ToString() + "`n" + $j.body)
      $j.h = $j.ps.BeginInvoke()
    }
  }
}
$timer = New-Object Windows.Threading.DispatcherTimer; $timer.Interval = [TimeSpan]::FromSeconds(2)
$timer.Add_Tick({ Tick-Jobs; if (([DateTime]::UtcNow - $script:waLast).TotalSeconds -ge 20) { $script:waLast = [DateTime]::UtcNow; Invoke-WaSchedule }; Update-WaView })
$win.Add_Closed({ $timer.Stop(); foreach ($j in $jobs) { try { $j.rs.Close() } catch {} } })
$script:waLast = [DateTime]::MinValue
Select-Tab 'Sessies'
Tick-Jobs; $timer.Start()
$win.ShowDialog() | Out-Null
