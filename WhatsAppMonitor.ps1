# WhatsApp Monitor: venster en planner, geladen door JengoSessions.ps1. Het werk zit in whatsapp\wa_monitor.py.
# Deze file houdt zich aan ASCII (PowerShell 5.1 leest zonder BOM in de ANSI-codepagina).

$script:waScript = Join-Path $PSScriptRoot 'whatsapp\wa_monitor.py'
$script:waHome = $(if ($env:WA_MONITOR_HOME) { $env:WA_MONITOR_HOME } else { Join-Path $env:USERPROFILE '.jengo-wa-monitor' })
$script:waProc = $null      # lopende chats/login-opdracht
$script:waPicked = @{}      # aangevinkte namen (blijven staan bij filteren)
$script:wa = $null          # controls van het open venster

function Read-WaJson([string]$name) {
  $p = Join-Path $script:waHome $name
  if (-not (Test-Path $p)) { return $null }
  try { return (Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Start-Wa([string[]]$waArgs, [switch]$Wait) {
  $py = (Get-Command pythonw, python -ErrorAction SilentlyContinue | Select-Object -First 1).Source
  if (-not $py) { [Windows.MessageBox]::Show('Python niet gevonden.', 'WhatsApp Monitor') | Out-Null; return $null }
  $line = '"' + $script:waScript + '" ' + (($waArgs | ForEach-Object { '"' + $_ + '"' }) -join ' ')
  $p = Start-Process -FilePath $py -ArgumentList $line -WindowStyle Hidden -PassThru
  if ($Wait) { $p.WaitForExit(20000) | Out-Null }
  return $p
}

# is er een job die nu moet draaien? (python houdt zelf bij dat er maar een tegelijk werkt)
function Test-WaDue($jobs, [datetime]$now) {
  foreach ($j in @($jobs)) {
    if (-not $j) { continue }
    if ($j.run_now) { return $true }
    if ($j.periodic -and $j.next_run -and ([datetime]$j.next_run) -le $now) { return $true }
  }
  return $false
}

function Invoke-WaSchedule {
  if (Test-WaDue (Read-WaJson 'jobs.json') (Get-Date)) { Start-Wa @('tick') | Out-Null }
}

function New-WaText($text, $size, $color) {
  $t = New-Object Windows.Controls.TextBlock; $t.Text = $text; $t.FontSize = $size; $t.Foreground = $color; $t.TextWrapping = 'Wrap'
  return $t
}
function New-WaButton($text, $tag, [scriptblock]$click) {
  $b = New-Object Windows.Controls.Button; $b.Content = $text; $b.Padding = '10,3,10,3'; $b.Margin = '0,0,6,0'; $b.Tag = $tag
  $b.Add_Click($click)
  return $b
}

function Update-WaContacts {
  $w = $script:wa
  if (-not $w) { return }
  $names = @(@(Read-WaJson 'chats.json') + @($script:waPicked.Keys) | Where-Object { $_ } | Select-Object -Unique)
  $f = $w.filter.Text.Trim()
  $w.contacts.Children.Clear()
  foreach ($n in $names) {
    if ($f -and $n.IndexOf($f, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
    $c = New-Object Windows.Controls.CheckBox; $c.Content = $n; $c.Tag = $n; $c.Foreground = $fg; $c.Margin = '4,2,4,2'
    $c.IsChecked = [bool]$script:waPicked[$n]
    $c.Add_Click({ param($s, $e) if ($s.IsChecked) { $script:waPicked[$s.Tag] = $true } else { $script:waPicked.Remove($s.Tag) } })
    $w.contacts.Children.Add($c) | Out-Null
  }
  if (-not $names.Count) { $w.contacts.Children.Add((New-WaText 'Nog geen contacten. Koppel WhatsApp of typ een naam hierboven.' 11 $dim)) | Out-Null }
}

function Add-WaJob([bool]$periodic) {
  $w = $script:wa
  $names = @($script:waPicked.Keys)
  if (-not $names.Count -or -not $w.instruction.Text.Trim()) {
    [Windows.MessageBox]::Show('Kies minstens een contact en typ een instructie.', 'WhatsApp Monitor') | Out-Null; return
  }
  $min = 0
  if ($periodic -and (-not [int]::TryParse($w.minutes.Text.Trim(), [ref]$min) -or $min -lt 2)) {
    [Windows.MessageBox]::Show('Vul bij minuten een getal van 2 of hoger in.', 'WhatsApp Monitor') | Out-Null; return
  }
  $spec = @{ contacts = $names; instruction = $w.instruction.Text; interval = $(if ($periodic) { $min } else { 10 }); periodic = $periodic; act = [bool]$w.act.IsChecked }
  New-Item -ItemType Directory -Path $script:waHome -Force | Out-Null
  $tmp = Join-Path $script:waHome "new-$([Guid]::NewGuid().ToString('N')).json"
  [IO.File]::WriteAllText($tmp, ($spec | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
  Start-Wa @('add', $tmp) -Wait | Out-Null
  Remove-Item $tmp -ErrorAction SilentlyContinue
  Invoke-WaSchedule
  Update-WaView
}

function Update-WaView {
  $w = $script:wa
  if (-not $w) { return }
  $jobs = @(Read-WaJson 'jobs.json') | Where-Object { $_ }
  $sig = (@($jobs) | ForEach-Object { "$($_.id)|$($_.status)|$($_.periodic)|$($_.next_run)|$($_.last_run)" }) -join ';'
  if ($sig -ne $w.jobSig) {
    $w.jobSig = $sig
    $w.jobs.Children.Clear()
    foreach ($j in $jobs) {
      $card = New-Object Windows.Controls.Border; $card.Background = $rowBg; $card.CornerRadius = 6; $card.Margin = '0,3,0,3'; $card.Padding = '10,8,10,8'
      $col = New-Object Windows.Controls.StackPanel
      $col.Children.Add((New-WaText (@($j.contacts) -join ', ') 13 $fg)) | Out-Null
      $col.Children.Add((New-WaText $j.instruction 11 $dim)) | Out-Null
      $when = $(if ($j.periodic) { "elke $($j.interval) min" } else { 'eenmalig' })
      if ($j.last_run) { $when += "  -  laatst $(([datetime]$j.last_run).ToString('HH:mm'))" }
      if ($j.periodic -and $j.next_run) { $when += "  -  volgende $(([datetime]$j.next_run).ToString('HH:mm'))" }
      if ($j.act) { $when += '  -  voert uit via Jengo-sessie' }
      $col.Children.Add((New-WaText "$when  -  $($j.status)" 11 $(if ("$($j.status)" -match '^(fout|gestopt)') { $cHigh } else { $cLink }))) | Out-Null
      $bar = New-Object Windows.Controls.StackPanel; $bar.Orientation = 'Horizontal'; $bar.Margin = '0,6,0,0'
      $bar.Children.Add((New-WaButton 'Nu checken' $j.id { param($s, $e) Start-Wa @('check', $s.Tag) -Wait | Out-Null; Invoke-WaSchedule; Update-WaView })) | Out-Null
      if ($j.periodic) { $bar.Children.Add((New-WaButton 'Pauze' $j.id { param($s, $e) Start-Wa @('pause', $s.Tag) -Wait | Out-Null; Update-WaView })) | Out-Null }
      else { $bar.Children.Add((New-WaButton 'Herhalen' $j.id { param($s, $e) Start-Wa @('resume', $s.Tag) -Wait | Out-Null; Invoke-WaSchedule; Update-WaView })) | Out-Null }
      $bar.Children.Add((New-WaButton 'Verwijderen' $j.id { param($s, $e) Start-Wa @('delete', $s.Tag) -Wait | Out-Null; Update-WaView })) | Out-Null
      $col.Children.Add($bar) | Out-Null
      $card.Child = $col
      $w.jobs.Children.Add($card) | Out-Null
    }
  }
  $files = @(Get-ChildItem (Join-Path $script:waHome 'results\*.json') -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 15)
  $rsig = ($files | ForEach-Object { $_.Name }) -join ';'
  if ($rsig -ne $w.resSig) {
    $w.resSig = $rsig
    $w.results.Children.Clear()
    foreach ($f in $files) {
      $r = Read-WaJson "results\$($f.Name)"
      if (-not $r) { continue }
      $card = New-Object Windows.Controls.Border; $card.Background = $rowBg; $card.CornerRadius = 6; $card.Margin = '0,3,0,3'; $card.Padding = '10,8,10,8'
      $col = New-Object Windows.Controls.StackPanel
      $col.Children.Add((New-WaText "$($r.contact)  -  $(([datetime]$r.time).ToString('dd-MM HH:mm'))  -  $(@($r.new).Count) nieuw" 13 $fg)) | Out-Null
      $col.Children.Add((New-WaText $r.summary 12 $fg)) | Out-Null
      foreach ($a in @($r.actions)) { if ($a) { $col.Children.Add((New-WaText "- $a" 12 $dim)) | Out-Null } }
      if ($r.draft_reply) {
        $box = New-Object Windows.Controls.TextBox; $box.Text = $r.draft_reply; $box.TextWrapping = 'Wrap'; $box.AcceptsReturn = $true; $box.Margin = '0,6,0,4'
        $col.Children.Add($box) | Out-Null
        $col.Children.Add((New-WaButton 'Kopieer concept' $box { param($s, $e) if ($s.Tag.Text) { [Windows.Clipboard]::SetText($s.Tag.Text) } })) | Out-Null
      }
      $card.Child = $col
      $w.results.Children.Add($card) | Out-Null
    }
  }
  if ($script:waProc -and $script:waProc.HasExited) {
    $err = Read-WaJson 'last-error.json'
    $w.note.Text = $(if ($script:waProc.ExitCode -and $err) { "Mislukt: $($err.error)" } else { 'Contacten bijgewerkt.' })
    $script:waProc = $null
    Update-WaContacts
  }
}

function Show-WaMonitor {
  if ($script:wa) { $script:wa.win.Activate() | Out-Null; return }
  $d = New-Object Windows.Window
  $d.Title = 'WhatsApp Monitor'; $d.Width = 560; $d.Height = 760; $d.Background = $bg; $d.FontFamily = 'Segoe UI'; $d.WindowStartupLocation = 'CenterScreen'
  $scroll = New-Object Windows.Controls.ScrollViewer; $scroll.VerticalScrollBarVisibility = 'Auto'
  $sp = New-Object Windows.Controls.StackPanel; $sp.Margin = '14,12,14,12'

  $note = New-WaText 'Lezen markeert berichten als gelezen. Er wordt nooit iets verstuurd. Controles lopen zolang het sessie-venster open is.' 11 $dim
  $sp.Children.Add($note) | Out-Null
  $top = New-Object Windows.Controls.StackPanel; $top.Orientation = 'Horizontal'; $top.Margin = '0,8,0,8'
  $top.Children.Add((New-WaButton 'WhatsApp koppelen' $null { $script:waProc = Start-Wa @('login'); $script:wa.note.Text = 'Scan de QR-code in het venster dat opent (WhatsApp op je telefoon > Gekoppelde apparaten).' })) | Out-Null
  $top.Children.Add((New-WaButton 'Contacten verversen' $null { $script:waProc = Start-Wa @('chats'); $script:wa.note.Text = 'Contacten ophalen...' })) | Out-Null
  $sp.Children.Add($top) | Out-Null

  $sp.Children.Add((New-WaText 'Contacten (typ om te zoeken, Enter voegt de exacte naam toe)' 12 $fg)) | Out-Null
  $filter = New-Object Windows.Controls.TextBox; $filter.Margin = '0,3,0,3'
  $filter.Add_TextChanged({ Update-WaContacts })
  $filter.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return' -and $s.Text.Trim()) { $script:waPicked[$s.Text.Trim()] = $true; $s.Text = ''; Update-WaContacts } })
  $sp.Children.Add($filter) | Out-Null
  $cs = New-Object Windows.Controls.ScrollViewer; $cs.Height = 130; $cs.VerticalScrollBarVisibility = 'Auto'; $cs.Background = $rowBg
  $contacts = New-Object Windows.Controls.StackPanel; $cs.Content = $contacts
  $sp.Children.Add($cs) | Out-Null

  $sp.Children.Add((New-WaText 'Wat moet ermee gebeuren?' 12 $fg)) | Out-Null
  $instruction = New-Object Windows.Controls.TextBox; $instruction.AcceptsReturn = $true; $instruction.TextWrapping = 'Wrap'; $instruction.Height = 70; $instruction.Margin = '0,3,0,6'
  $instruction.VerticalScrollBarVisibility = 'Auto'
  $sp.Children.Add($instruction) | Out-Null
  $act = New-Object Windows.Controls.CheckBox; $act.Foreground = $fg; $act.Margin = '0,0,0,8'
  $act.Content = 'Laat een Jengo-sessie het uitvoeren (uit = alleen samenvatting en concept)'
  $sp.Children.Add($act) | Out-Null

  $go = New-Object Windows.Controls.StackPanel; $go.Orientation = 'Horizontal'; $go.Margin = '0,0,0,10'
  $go.Children.Add((New-WaButton 'Nu checken' $null { Add-WaJob $false })) | Out-Null
  $go.Children.Add((New-WaButton 'Periodiek checken' $null { Add-WaJob $true })) | Out-Null
  $go.Children.Add((New-WaText 'elke' 12 $fg)) | Out-Null
  $minutes = New-Object Windows.Controls.TextBox; $minutes.Text = '10'; $minutes.Width = 46; $minutes.Margin = '6,0,6,0'
  $go.Children.Add($minutes) | Out-Null
  $go.Children.Add((New-WaText 'minuten' 12 $fg)) | Out-Null
  $sp.Children.Add($go) | Out-Null

  $sp.Children.Add((New-WaText 'Jobs' 13 $cMed)) | Out-Null
  $jobsPanel = New-Object Windows.Controls.StackPanel; $sp.Children.Add($jobsPanel) | Out-Null
  $sp.Children.Add((New-WaText 'Resultaten' 13 $cMed)) | Out-Null
  $results = New-Object Windows.Controls.StackPanel; $sp.Children.Add($results) | Out-Null

  $scroll.Content = $sp; $d.Content = $scroll
  $script:wa = @{ win = $d; note = $note; filter = $filter; contacts = $contacts; instruction = $instruction; act = $act; minutes = $minutes; jobs = $jobsPanel; results = $results; jobSig = '-'; resSig = '-' }
  $d.Add_Closed({ $script:wa = $null })
  Update-WaContacts
  Update-WaView
  $d.Show()
}
