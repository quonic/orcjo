# The stages of a Windows template build. In a build that OrcJo runs itself (src/windows_builds.odin)
# there is no SSH into the VM: OrcJo runs this script through the QEMU guest agent, as SYSTEM, one stage
# a call. setup.ps1 copies it from the unattend ISO to C:\orcjo-build, with the scripts it runs. The
# build-*.sh scripts copy the same files there over SSH, and run provision to check as Administrator.
#
#   build.ps1 <stage>
#   boot       prints when Windows last started (to see that a restart happened)
#   update     one round of Windows Update. Exit 0: nothing left. 10: installed some; restart and
#              run it again
#   provision  orcjo-provision.ps1: Git, Node.js, forgejo-runner
#   tools      orcjo-tools.ps1: what the template's tool lists name, if it has any
#   extra      orcjo-extra.ps1, the site's own script, if the template's definition names one
#   install    the mailbox task (orcjo-install.ps1)
#   check      after a restart: the mailbox task waits for a job. Exit 1: not yet
#   settle     exit 0 once Windows has done its one-off work after the installation. Takes a minute
#   sysprep    generalize and power off
#
# What a stage writes goes to C:\orcjo-build\<stage>.log. The end of it is printed, for the build's
# log: the guest agent holds a command's whole output in memory, so that must stay small.
param([Parameter(Mandatory = $true)][string]$Stage)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Build = 'C:\orcjo-build'
$Log = Join-Path $Build "$Stage.log"
function Say($message) { Add-Content -Path $Log -Value "$(Get-Date -Format HH:mm:ss) $message" }
# A stage that runs again adds to its log: only what this run wrote is printed.
$Had = if (Test-Path $Log) { @(Get-Content -Path $Log).Count } else { 0 }
function Tail {
	if (Test-Path $Log) {
		Get-Content -Path $Log | Select-Object -Skip $Had | Select-Object -Last 30 |
			ForEach-Object { if ($_.Length -gt 200) { $_.Substring(0, 200) } else { $_ } }
	}
}

# Run-Script runs one of the build's scripts in a PowerShell of its own, with all it writes in the
# stage's log. Not 'Stop' meanwhile: a line the script writes to stderr is no error of this one.
function Run-Script($name) {
	$script = Join-Path $Build $name
	if (-not (Test-Path $script)) { throw "$script is missing" }
	$ErrorActionPreference = 'Continue'
	# An empty line on stderr comes as an error without a message, which prints as its type's name.
	& powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script 2>&1 |
		ForEach-Object { Add-Content -Path $Log -Value ("$_" -replace '^System\.Management\.Automation\.RemoteException$', '') }
	$code = $LASTEXITCODE
	$ErrorActionPreference = 'Stop'
	if ($code -ne 0) { throw "$name ended with status $code" }
}

function Update-Windows {
	$session = New-Object -ComObject Microsoft.Update.Session
	$found = $session.CreateUpdateSearcher().Search("IsInstalled=0 and IsHidden=0 and Type='Software'")
	$wanted = New-Object -ComObject Microsoft.Update.UpdateColl
	foreach ($u in $found.Updates) {
		# Previews are not for production, and nobody is there to answer an update's questions.
		if ($u.Title -match 'Preview' -or $u.InstallationBehavior.CanRequestUserInput) { Say "left out: $($u.Title)"; continue }
		if (-not $u.EulaAccepted) { $u.AcceptEula() }
		Say "to install: $($u.Title)"
		[void]$wanted.Add($u)
	}
	if ($wanted.Count -eq 0) { Say 'Windows Update: nothing left to install'; return 0 }
	$downloader = $session.CreateUpdateDownloader()
	$downloader.Updates = $wanted
	[void]$downloader.Download()
	$installer = $session.CreateUpdateInstaller()
	$installer.Updates = $wanted
	$result = $installer.Install()
	# 2: succeeded. 3: succeeded with errors: the next round takes what is left.
	Say "Windows Update: $($wanted.Count) installed, result $($result.ResultCode), restart needed: $($result.RebootRequired)"
	if ($result.ResultCode -ne 2 -and $result.ResultCode -ne 3) { throw "installing the updates failed (result $($result.ResultCode))" }
	return 10
}

# The Store updates its apps for the user who is logged on, and sysprep refuses a Windows that has
# an app only one user has. A build with updates gives it hours to do so; install-orcjo.ps1 sets
# the same for the job VMs.
function Stop-StoreUpdates {
	$key = 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore'
	if (-not (Test-Path $key)) { New-Item -Path $key -Force | Out-Null }
	Set-ItemProperty -Path $key -Name AutoDownload -Value 2 -Type DWord
}

# Settled: what the template has not finished, every job's VM would do again. Some of it starts
# eight minutes after a start, so quiet counts only after fifteen.
function Test-Settled {
	function Busy { (Get-Process TiWorker, MsMpEng, mscorsvw -ErrorAction SilentlyContinue | Measure-Object CPU -Sum).Sum }
	$up = (Get-Counter '\System\System Up Time').CounterSamples[0].CookedValue
	$before = Busy
	Start-Sleep 60
	$used = (Busy) - $before
	Say ("up {0:N0} s, servicing used {1:N1} s of CPU in the last minute" -f $up, $used)
	return ($up -ge 900 -and $used -ge 0 -and $used -lt 5)
}

$status = 0
try {
	switch ($Stage) {
		'boot' { Write-Output (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString('o'); exit 0 }
		'update' { Stop-StoreUpdates; $status = [int](Update-Windows | Select-Object -Last 1) }
		'provision' { Stop-StoreUpdates; Run-Script 'orcjo-provision.ps1' }
		'tools' { Run-Script 'orcjo-tools.ps1' }
		'extra' { Run-Script 'orcjo-extra.ps1' }
		'install' {
			New-Item -ItemType Directory -Force -Path C:\orcjo | Out-Null
			Copy-Item -Path (Join-Path $Build 'orcjo-bootstrap.ps1') -Destination C:\orcjo\bootstrap.ps1 -Force
			Run-Script 'orcjo-install.ps1'
		}
		'check' {
			if (-not (Select-String -Quiet -Path C:\orcjo\bootstrap.log -Pattern 'waiting for a job' -ErrorAction SilentlyContinue)) { exit 1 }
			$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
			Say ((& C:\runner\forgejo-runner.exe --version) -join ' ')
			Say ((& git.exe --version) -join ' ')
			Say "node $((& node.exe --version) -join ' ')"
			Say (Get-CimInstance Win32_OperatingSystem | ForEach-Object { "$($_.Caption) $($_.Version)" })
		}
		'settle' { if (-not (Test-Settled)) { $status = 1 } }
		'sysprep' {
			# Windows reads the answers from there in the passes after sysprep; /mode:vm takes no /unattend.
			Copy-Item -Path (Join-Path $Build 'orcjo-unattend.xml') -Destination C:\Windows\Panther\unattend.xml -Force
			# Nothing of this VM's own starts, and nothing of the build, may be left for the jobs' VMs.
			Remove-Item -Force -ErrorAction SilentlyContinue C:\orcjo\bootstrap.log, C:\Windows\System32\Sysprep\Panther\setuperr.log, C:\orcjo-setup.log
			Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $Build
			# winget registers its source for the user who runs it, unless that is SYSTEM, and sysprep refuses a
			# Windows that has a package only one user has.
			Get-AppxPackage -AllUsers 'Microsoft.Winget.Source*' | Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
			# /mode:vm: the VMs run on the same virtual hardware, so Windows needn't detect it again.
			# It powers the VM off when it is done; if it returns, it failed.
			Start-Process -Wait -FilePath C:\Windows\System32\Sysprep\sysprep.exe -ArgumentList '/generalize', '/oobe', '/mode:vm', '/shutdown', '/quiet'
			Start-Sleep 120
			Get-Content -Tail 20 -ErrorAction SilentlyContinue C:\Windows\System32\Sysprep\Panther\setuperr.log
			exit 1
		}
		default { throw "unknown stage $Stage" }
	}
} catch {
	Say "failed: $_"
	$status = 1
}
Tail
exit $status
