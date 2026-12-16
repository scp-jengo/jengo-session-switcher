# Tests voor de data-functies van JengoSessions.ps1 (geen UI). Gebruik: powershell -NoProfile -File tests\Test-Data.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'JengoSessions.ps1') -NoUi
$fail = 0
function Assert($cond, $msg) { if ($cond) { Write-Host "ok    $msg" } else { Write-Host "FAIL  $msg"; $script:fail++ } }

# --- ConvertFrom-Report
$txt = "SESSION REPORT: Board reports`nSession: claude abc @ board (12345678) | Ended: 2026-12-01T10:00:00Z | Reason: exit`nTasks: [jw-8819](https://tasks.prospergenics.com/task/8819)`n## Done`n- built it`n## Waiting for Martien`n- approve [PR #37](https://github.com/a/b/pull/37)`n## Tasks created`n- (nothing)`n## PRs and deploys`n- https://github.com/a/b/pull/37"
$r = ConvertFrom-Report $txt
Assert ($r.title -eq 'Board reports') 'title'
Assert ($r.session -eq 'claude abc @ board (12345678)' -and $r.reason -eq 'exit') 'session meta'
Assert (@($r.done).Count -eq 1 -and $r.done[0] -eq 'built it') 'done'
Assert (@($r.waiting).Count -eq 1) 'waiting'
Assert (@($r.created).Count -eq 0) '(nothing) is skipped'
Assert (@($r.prs).Count -eq 1) 'prs'
Assert (-not $r.auto) 'not auto'
Assert ((ConvertFrom-Report "SESSION REPORT: x`nNote: written automatically at session end; the session did not write its own report.").auto) 'auto flag'
Assert ((ConvertFrom-Report 'free text only').title -eq '') 'free text does not throw'

# --- Get-AgeText
Assert ((Get-AgeText ([DateTime]::UtcNow.AddMinutes(-5))) -eq '5 min') 'age minutes'
Assert ((Get-AgeText ([DateTime]::UtcNow.AddHours(-3))) -eq '3 u') 'age hours'
Assert ((Get-AgeText ([DateTime]::UtcNow.AddDays(-4))) -eq '4 d') 'age days'

# --- Get-Reports tegen een nep-board (python http.server in de achtergrond)
$tmp = Join-Path $env:TEMP ("jsess-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $tmp | Out-Null
$srv = Join-Path $tmp 'srv.py'
@'
import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        ok = self.headers.get("Authorization") == "Bearer adm_test" and "topic=reports" in self.path
        body = json.dumps({"messages": [
            {"id": 2, "type": "report", "sender_name": "claude b", "created": "2026-12-01T10:00:00.000Z", "text": "SESSION REPORT: second\n## Done\n- x"},
            {"id": 1, "type": "free", "sender_name": "n", "created": "2026-12-01T09:00:00.000Z", "text": "ignored"}]}) if ok else "{}"
        self.send_response(200 if ok else 401); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(body.encode())
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
'@ | Set-Content $srv -Encoding ASCII
$port = Get-Random -Minimum 20000 -Maximum 40000
$p = Start-Process python -ArgumentList $srv, $port -PassThru -WindowStyle Hidden
try {
  Start-Sleep -Milliseconds 800
  $cfg = Join-Path $tmp 'config.json'
  "{`"url`":`"http://127.0.0.1:$port`",`"admin_key`":`"adm_test`"}" | Set-Content $cfg -Encoding ASCII
  $env:BOARD_CONFIG = $cfg
  $res = Get-Reports
  Assert (@($res.items).Count -eq 1 -and $res.items[0].report.title -eq 'second') 'Get-Reports returns only report messages, parsed'
  "{`"url`":`"http://127.0.0.1:$port`",`"admin_key`":`"wrong`"}" | Set-Content $cfg -Encoding ASCII
  Assert ((Get-Reports).note -like 'Board niet bereikbaar*') 'bad key gives a note, no throw'
  "{`"url`":`"http://127.0.0.1:$port`"}" | Set-Content $cfg -Encoding ASCII
  Assert ((Get-Reports).note -like 'Geen admin_key*') 'missing admin_key gives a note'
} finally { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; Remove-Item Env:BOARD_CONFIG -ErrorAction SilentlyContinue }

# --- Get-Queue met een nep approvals_queue.py
$fake = Join-Path $tmp 'approvals_queue.py'
@'
import json, os
print(json.dumps({"count": 2, "items": [
  {"source": "vault", "id": "7", "risk": "HIGH", "what": "SSH prod", "why": "deploy", "who": "agent", "age_min": 130, "link": "https://vault.prospergenics.com/approvals"},
  {"source": "jengowork", "id": "8", "risk": "LOW", "what": "[Acceptance] t", "why": "", "who": "board 3", "age_min": 5, "link": "https://tasks.prospergenics.com/task/8"}],
  "notes": ["key=" + ("set" if os.environ.get("JENGOWORK_KEY") else "missing")]}))
'@ | Set-Content $fake -Encoding ASCII
$env:JENGO_APPROVALS_QUEUE = $fake; $env:JENGOWORK_KEY = 'tm_test'
$q = Get-Queue
Assert (@($q.items).Count -eq 2 -and $q.items[0].risk -eq 'HIGH') 'Get-Queue keeps the ranking of approvals_queue'
Assert ($q.note -eq 'key=set') 'JENGOWORK_KEY reaches approvals_queue, notes are passed on'
$env:JENGO_APPROVALS_QUEUE = Join-Path $tmp 'missing.py'; $saved = $env:JENGO_APPROVALS_QUEUE
Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item Env:JENGOWORK_KEY, Env:JENGO_APPROVALS_QUEUE -ErrorAction SilentlyContinue

# --- Top 3 (jw-8821): Get-Top3 en Get-PinRank
$t3 = Join-Path $env:TEMP ("top3-" + [Guid]::NewGuid().ToString('N') + '.json')
$env:TOP3_JSON = $t3
Assert ((Get-Top3).note -like 'Nog geen Top 3*') 'Get-Top3: missing file gives a note'
@{ generated = [DateTime]::UtcNow.ToString('o'); signature = 'abc'; items = @(
  @{ kind = 'task'; id = '8821'; title = 'Top 3'; score = 60; why = @('value'); link = 'https://tasks.prospergenics.com/task/8821'; keys = @('8821') },
  @{ kind = 'loop'; id = 'loop:1'; title = 'x'; score = 40; why = @(); link = $null; keys = @() },
  @{ kind = 'task'; id = '8500'; title = 'y'; score = 39; why = @(); link = 'https://tasks.prospergenics.com/task/8500'; keys = @('8500') },
  @{ kind = 'task'; id = '9999'; title = 'z'; score = 1; why = @(); link = 'https://tasks.prospergenics.com/task/9999'; keys = @('9999') }) } | ConvertTo-Json -Depth 6 | Set-Content $t3 -Encoding UTF8
$r3 = Get-Top3
Assert (@($r3.items).Count -eq 3 -and $r3.items[0].id -eq '8821' -and $r3.sig -eq 'abc' -and -not $r3.note) 'Get-Top3: reads max 3 items and the signature'
Assert ((Get-PinRank $r3.items 'sessie jw-8821 constante top 3') -eq 1) 'pin: jw-N in the title pins to place 1'
Assert ((Get-PinRank $r3.items 'fix #8500 in repo') -eq 3) 'pin: #N marker, place 3'
Assert ((Get-PinRank $r3.items '2026-12-01 build 88210') -eq 0) 'pin: bare numbers and longer numbers do not pin'
(Get-Content $t3 -Raw | ConvertFrom-Json) | ForEach-Object { $_.generated = [DateTime]::UtcNow.AddHours(-9).ToString('o'); $_ } | ConvertTo-Json -Depth 6 | Set-Content $t3 -Encoding UTF8
Assert ((Get-Top3).note -like '*oud*') 'Get-Top3: stale file is flagged'
'not json' | Set-Content $t3; Assert ((Get-Top3).note -like 'Top 3 niet te lezen*') 'Get-Top3: broken file gives a note, no throw'
Remove-Item $t3 -ErrorAction SilentlyContinue; Remove-Item Env:TOP3_JSON -ErrorAction SilentlyContinue

# --- sessie-scores (waarde x urgentie / inspanning^2)
$env:SESSION_SCORES_JSON = Join-Path ([IO.Path]::GetTempPath()) ("scores-test-" + [guid]::NewGuid().ToString('N') + '.json')
Assert ((Get-PriorityScore 8 5 2) -eq 10) 'priority 8*5/2^2 = 10'
Assert ((Get-PriorityScore 8 5 $null) -eq 0) 'priority is 0 when effort missing'
Assert ((Get-PriorityScore $null 5 2) -eq 0) 'priority is 0 when value missing'
Assert ((Get-SessionScores).Count -eq 0) 'no scores file = empty'
Set-SessionScore 'sid-1' 13 8 3
Set-SessionScore 'sid-2' 1 1 21
$sc = Get-SessionScores
Assert ($sc.Count -eq 2 -and $sc['sid-1'].value -eq 13 -and $sc['sid-1'].effort -eq 3) 'scores round-trip'
Assert ((Get-PriorityScore $sc['sid-1'].value $sc['sid-1'].urgency $sc['sid-1'].effort) -eq 11.56) 'priority from stored scores'
Set-SessionScore 'sid-1' $null $null $null
Assert ((Get-SessionScores).Count -eq 1 -and -not (Get-SessionScores)['sid-1']) 'clearing removes the entry'
Remove-Item $env:SESSION_SCORES_JSON -ErrorAction SilentlyContinue; $env:SESSION_SCORES_JSON = $null

if ($fail) { Write-Host "$fail test(s) failed"; exit 1 } else { Write-Host 'all passed' }
