# First-logon setup of the OrcJo Windows Server 2025 template. autounattend.xml runs it from the
# unattend ISO (as orcjo-setup.ps1) the first time Administrator logs on. Adapted from runepad's
# tools/vm/windows/setup.ps1, plus the virtio guest tools and the QEMU guest agent, which OrcJo
# needs on Proxmox (IP discovery, file-write for the runner token).
#
# - virtio drivers (incl. vioserial, which the guest agent talks over) and qemu-ga
# - OpenSSH Server, with PowerShell as its shell and the build host's key for Administrator
# - automatic logon for good, with no lock screen, screen saver or sleep: the runner runs in
#   this session so tests can open windows
# - the network as Private, and no Server Manager at logon
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Start-Transcript -Path C:\orcjo-setup.log -Append

# virtio guest tools + guest agent, from whichever CD drive holds the virtio-win ISO.
$virtio = Get-PSDrive -PSProvider FileSystem |
	Where-Object { Test-Path (Join-Path $_.Root 'virtio-win-gt-x64.msi') } | Select-Object -First 1
if (-not $virtio) { throw 'virtio-win ISO not found on any drive' }
foreach ($msi in @('virtio-win-gt-x64.msi', 'guest-agent\qemu-ga-x86_64.msi')) {
	$p = Start-Process msiexec.exe -ArgumentList @('/i', (Join-Path $virtio.Root $msi), '/qn', '/norestart') -Wait -PassThru
	if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { throw "$msi exited with $($p.ExitCode)" }
}
Set-Service -Name QEMU-GA -StartupType Automatic -ErrorAction SilentlyContinue
Start-Service QEMU-GA -ErrorAction SilentlyContinue

# OpenSSH Server. Windows Server 2025 ships it installed but stopped; add it if it isn't there.
$cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
if ($cap.State -ne 'Installed') {
	Add-WindowsCapability -Online -Name $cap.Name
}
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd
New-ItemProperty -Path HKLM:\SOFTWARE\OpenSSH -Name DefaultShell -PropertyType String -Force `
	-Value 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' | Out-Null
if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
	New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' `
		-Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
}

# Administrators log on with keys from administrators_authorized_keys, which must be readable by
# Administrators and SYSTEM only, or sshd ignores it.
$keys = 'C:\ProgramData\ssh\administrators_authorized_keys'
Copy-Item -Path (Join-Path $here 'orcjo-ssh.pub') -Destination $keys -Force
icacls.exe $keys /inheritance:r /grant 'Administrators:F' /grant 'SYSTEM:F' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "icacls on $keys failed ($LASTEXITCODE)" }

# Automatic logon for good, and nothing that locks or sleeps the session. Winlogon keeps the
# password in plain text (DefaultPassword), readable by jobs: the VMs are disposable and the
# password is used nowhere else.
$password = (Get-Content -Path (Join-Path $here 'orcjo-password.txt') -Raw).Trim()
$winlogon = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
Set-ItemProperty -Path $winlogon -Name AutoAdminLogon -Value '1'
Set-ItemProperty -Path $winlogon -Name DefaultUserName -Value 'Administrator'
Set-ItemProperty -Path $winlogon -Name DefaultPassword -Value $password
Remove-ItemProperty -Path $winlogon -Name AutoLogonCount -ErrorAction SilentlyContinue
New-Item -Path HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization -Force | Out-Null
Set-ItemProperty -Path HKLM:\SOFTWARE\Policies\Microsoft\Windows\Personalization -Name NoLockScreen -Value 1 -Type DWord
Set-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -Name ScreenSaveActive -Value '0'
powercfg.exe /change monitor-timeout-ac 0
powercfg.exe /change standby-timeout-ac 0
powercfg.exe /change hibernate-timeout-ac 0

Get-NetConnectionProfile | Set-NetConnectionProfile -NetworkCategory Private
Get-ScheduledTask -TaskName ServerManager -ErrorAction SilentlyContinue | Disable-ScheduledTask | Out-Null

Set-Content -Path C:\orcjo-setup.done -Value (Get-Date -Format o)
Stop-Transcript
