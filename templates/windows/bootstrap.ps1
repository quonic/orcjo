# OrcJo mailbox bootstrap for Windows job VMs. A scheduled task starts it at Administrator's
# (automatic) logon, so the runner and its jobs run in the interactive desktop session.
#
# It waits for OrcJo to deliver, through the QEMU guest agent (agent/file-write):
#   C:\orcjo\token      the ephemeral runner's token (written first)
#   C:\orcjo\job.json   {"url", "uuid", "label", "labels": [...], "handle", "cache_url"} (written
#                      last: the trigger); cache_url is optional
# then runs `forgejo-runner one-job` for exactly that job attempt and powers the VM off. OrcJo
# sees the VM stop and destroys it. The template itself idles here forever, which is harmless.
$ErrorActionPreference = 'Stop'
$Mailbox = 'C:\orcjo'
$Log = Join-Path $Mailbox 'bootstrap.log'
function Say($m) { Add-Content -Path $Log -Value "$(Get-Date -Format o) $m" }

Say 'waiting for a job'
$job = $null
while (-not $job) {
	if ((Test-Path "$Mailbox\job.json") -and (Test-Path "$Mailbox\token")) {
		try { $job = Get-Content "$Mailbox\job.json" -Raw | ConvertFrom-Json } catch { Start-Sleep -Milliseconds 200 }
	} else {
		Start-Sleep -Milliseconds 500
	}
}
function Fail($m) { Say $m; shutdown.exe /s /t 0 /f; exit 1 }
foreach ($k in 'url', 'uuid', 'handle') {
	if (-not $job.$k) { Fail "job.json lacks $k" }
}
if ($job.handle -notmatch '^[A-Za-z0-9-]+$') { Fail "job.json has a bad handle" }
# Every runs-on label (labels), or the first one (label) from an OrcJo that predates labels.
$labels = @($job.labels | Where-Object { $_ -is [string] -and $_ -ne '' })
if ($labels.Count -eq 0 -and $job.label) { $labels = @($job.label) }
if ($labels.Count -eq 0) { Fail "job.json has no labels" }
foreach ($l in $labels) {
	if ($l -match '[\x00-\x1f]') { Fail "job.json has a label with a control character" }
}
Say "job handle $($job.handle) labels $($labels -join ', ')"
# One YAML entry per label, single-quoted (a quote inside is doubled).
$labelYaml = ($labels | ForEach-Object { "    - '" + ($_ -replace "'", "''") + ":host'" }) -join "`n"

# The job's own address at OrcJo's cache server.
$envs = ''
if ($job.cache_url -match '^https?://[A-Za-z0-9.:/_\[\]-]+\z') { $envs = "  envs:`n    ACTIONS_CACHE_URL: `"$($job.cache_url)`"" }

# The runner config: host mode in this session, work under C:\runner (excluded from Defender by
# runepad's provision.ps1). --handle and --wait can only be given on the command line.
$config = @"
log:
  level: info
  job_level: info
runner:
  capacity: 1
  timeout: 3h
  shutdown_timeout: 1m
  fetch_timeout: 30s
  fetch_interval: 2s
  labels:
$labelYaml
$envs
cache:
  enabled: false
host:
  workdir_parent: C:\runner\work
server:
  connections:
    forgejo:
      url: $($job.url)
      uuid: $($job.uuid)
      token_url: file:///C:/orcjo/token
"@
# No BOM: PowerShell 5.1's Set-Content -Encoding UTF8 would add one.
[IO.File]::WriteAllText("$Mailbox\config.yml", $config, (New-Object Text.UTF8Encoding $false))
New-Item -ItemType Directory -Force -Path C:\runner\work | Out-Null

# actions/cache packs with the tar of Git for Windows, which looks for gzip on the PATH. Last, so that
# it hides nothing of Windows or of the site's tools.
$gitTools = 'C:\Program Files\Git\usr\bin'
if (Test-Path $gitTools) { $env:Path = "$($env:Path.TrimEnd(';'));$gitTools" }

Say 'starting forgejo-runner one-job'
# Through cmd.exe so runner.log stays UTF-8/ASCII (PowerShell 5.1 redirection writes UTF-16).
& cmd.exe /c "C:\runner\forgejo-runner.exe -c $Mailbox\config.yml one-job --handle $($job.handle) --wait >> $Mailbox\runner.log 2>&1"
Say "forgejo-runner exited with $LASTEXITCODE"
Remove-Item -Force "$Mailbox\token" -ErrorAction SilentlyContinue
shutdown.exe /s /t 0 /f
