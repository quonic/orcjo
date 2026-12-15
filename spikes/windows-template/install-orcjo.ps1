# Install the OrcJo mailbox task into the template. build.sh copies this, bootstrap.ps1 and
# forgejo-runner.exe in over SSH and runs it as Administrator.
$ErrorActionPreference = 'Stop'
$Mailbox = 'C:\orcjo'
New-Item -ItemType Directory -Force -Path $Mailbox, C:\runner | Out-Null
# Administrators and SYSTEM only (qemu-ga writes as SYSTEM; the task runs as Administrator).
icacls.exe $Mailbox /inheritance:r /grant 'Administrators:(OI)(CI)F' /grant 'SYSTEM:(OI)(CI)F' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "icacls on $Mailbox failed ($LASTEXITCODE)" }
Add-MpPreference -ExclusionPath $Mailbox, C:\runner -ErrorAction SilentlyContinue

# runepad's provision.ps1 may have registered its persistent daemon task; OrcJo replaces it.
Unregister-ScheduledTask -TaskName 'forgejo-runner' -Confirm:$false -ErrorAction SilentlyContinue

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -WorkingDirectory $Mailbox `
	-Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Minimized -File $Mailbox\bootstrap.ps1"
$trigger = New-ScheduledTaskTrigger -AtLogOn -User Administrator
$principal = New-ScheduledTaskPrincipal -UserId Administrator -LogonType Interactive -RunLevel Highest
# Priority 4 is normal; a task's default (7) is below normal, and jobs would inherit it.
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -Priority 4 `
	-MultipleInstances IgnoreNew -AllowStartIfOnBatteries
Register-ScheduledTask -TaskName 'orcjo-bootstrap' -Action $action -Trigger $trigger `
	-Principal $principal -Settings $settings -Force | Out-Null

# Nothing job-specific may be baked into the template.
Remove-Item -Force -ErrorAction SilentlyContinue "$Mailbox\token", "$Mailbox\job.json", "$Mailbox\config.yml", `
	"$Mailbox\*.log", C:\runner\token, C:\runner\config.yml
Write-Host 'orcjo: mailbox task registered'
