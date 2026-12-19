# Install the OrcJo mailbox task into the template. The build scripts copy this, bootstrap.ps1 and
# forgejo-runner.exe in over SSH and run it as Administrator; OrcJo's own build runs it as SYSTEM
# (build.ps1).
$ErrorActionPreference = 'Stop'
$Mailbox = 'C:\orcjo'
New-Item -ItemType Directory -Force -Path $Mailbox, C:\runner | Out-Null
# Administrators and SYSTEM only (qemu-ga writes as SYSTEM; the task runs as Administrator).
icacls.exe $Mailbox /inheritance:r /grant 'Administrators:(OI)(CI)F' /grant 'SYSTEM:(OI)(CI)F' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "icacls on $Mailbox failed ($LASTEXITCODE)" }
Add-MpPreference -ExclusionPath $Mailbox, C:\runner -ErrorAction SilentlyContinue

# Windows' own background work, off: a job's VM would start on it within minutes of every boot and
# throw it away with itself. Automatic Maintenance is the heavy part (component servicing, .NET
# native images, and Defender scanning what they write: several cores for over five minutes, in the
# middle of the job). A new template is how these VMs get updates.
function Set-Dword($Key, $Name, $Value) {
	if (-not (Test-Path $Key)) { New-Item -Path $Key -Force | Out-Null }
	Set-ItemProperty -Path $Key -Name $Name -Value $Value -Type DWord
}
Set-Dword 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\Maintenance' MaintenanceDisabled 1
Set-Dword 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' NoAutoUpdate 1
Set-Dword 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore' AutoDownload 2 # Microsoft Store: never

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
