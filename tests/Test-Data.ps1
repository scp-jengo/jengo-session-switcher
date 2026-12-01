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

if ($fail) { Write-Host "$fail test(s) failed"; exit 1 } else { Write-Host 'all passed' }
