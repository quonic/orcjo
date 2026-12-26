# Installs what the tool lists of a Windows template name: from winget, from a URL or from a GitHub
# release. build.ps1 runs it as SYSTEM (the build-*.sh scripts: as Administrator, over SSH), after Git,
# Node.js and forgejo-runner are there. The lists lie next to it: orcjo-tools-1.ini, orcjo-tools-2.ini,
# and so on, in that order. It is safe to run again.
#
# docs/providers.md, "Tool lists", has the format. src/windows_tools.odin checks a list by the same
# rules before a build starts: keep the two in step.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Not below C:\orcjo-build: what is moved from here keeps its permissions, and those are for
# Administrators only.
$Work = 'C:\orcjo-tools'
$Tar = Join-Path $env:SystemRoot 'System32\tar.exe'

# winget's own answers that are no failure.
$WingetFine = @{
	-1978335135 = 'it is there already'      # 0x8A150061
	-1978335189 = 'it is there already'      # 0x8A15002B: and there is no newer one
	-1978334967 = 'it needs a restart'       # 0x8A150109: the build restarts the VM after this script
}

# A download that failed, or no answer from the source: worth another try.
$WingetAgain = -1978335224, -1978335217, -2147012894, -2147012889, -2147012867, -2147012866

# Write-Host, here and below: what a function writes with Write-Output becomes part of what it returns.
function Say($message) { Write-Host "tools: $message" }

# ---- The lists ----

$Sources = 'winget', 'url', 'github'
$Keys = @{ # each with the sources it goes with
	winget  = @('winget')
	version = @('winget')
	scope   = @('winget')
	url     = @('url')
	signer  = @('url')
	github  = @('github')
	release = @('github')
	asset   = @('github')
	sha256  = @('url', 'github')
	file    = @('url')
	into    = @('url', 'github')
	rename  = @('url', 'github')
	args    = @('winget', 'url', 'github')
	env     = $Sources
	path    = $Sources
	expect  = $Sources
	check   = $Sources
}

function Split-List($value) { @("$value" -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }

# Test-Tool says what is wrong with a tool: '' if nothing is.
function Test-Tool($tool) {
	$from = @($Sources | Where-Object { $tool[$_] })
	if ($from.Count -ne 1) { return 'it needs one of winget, url and github, and only one' }
	foreach ($key in $tool.Keys) {
		if ($key -eq 'name') { continue }
		if (-not $Keys.ContainsKey($key)) { return "there is no setting $key" }
		if ($Keys[$key] -notcontains $from[0]) { return "$key does not go with $($from[0])" }
	}
	if ($tool.winget -and $tool.winget -notmatch '^[A-Za-z0-9][A-Za-z0-9.+_-]*\z') { return "winget: not a package's ID: $($tool.winget)" }
	if ($tool.version -and $tool.version -notmatch '^[A-Za-z0-9][A-Za-z0-9.+_-]*\z') { return "version: not a version: $($tool.version)" }
	if ($tool.scope -and $tool.scope -cnotin 'machine', 'any') { return 'scope must be machine or any' }
	if ($tool.sha256 -and $tool.sha256 -notmatch '^[0-9A-Fa-f]{64}\z') { return 'sha256: expected 64 hexadecimal digits' }
	if ($tool.url) {
		if ($tool.url -notmatch '^https://[^/\s"]+/[^\s"]*\z') { return "url: expected an https:// address, got $($tool.url)" }
		if (-not $tool.sha256 -and -not $tool.signer) { return 'url needs sha256, or signer for a file that changes' }
	}
	if ($tool.github) {
		if ($tool.github -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9._-]+\z') { return "github: expected OWNER/REPOSITORY, got $($tool.github)" }
		if (-not $tool.asset) { return 'github needs asset: the name of the file, with * for what changes' }
		if ($tool.release -and $tool.release -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*\z') { return "release: not a release's tag: $($tool.release)" }
	}
	if ($tool.file -and $tool.file -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*\z') { return "file: not a file's name: $($tool.file)" }
	if ($tool.into) {
		if ($tool.into -notmatch '^[A-Za-z]:\\[^\\]') { return "into: expected a directory such as C:\tool, got $($tool.into)" }
		if ($tool.args) { return 'args are for an installer, and into says that the file is none' }
	} elseif ($tool.rename) { return 'rename goes with into' }
	foreach ($pair in Split-List $tool.rename) {
		if ($pair -notmatch '^[^=\\/:]+=[^=\\/:]+\z') { return "rename: expected OLD=NEW, got $pair" }
	}
	foreach ($pair in Split-List $tool.env) {
		if ($pair -notmatch '^[A-Za-z_][A-Za-z0-9_]*=.') { return "env: expected NAME=VALUE, got $pair" }
		if ($pair -match '^path=') { return 'env can not set PATH: use path' }
	}
	foreach ($key in 'path', 'expect') {
		foreach ($p in Split-List $tool[$key]) {
			if ($p -notmatch '^[A-Za-z]:\\[^\\]') { return "${key}: expected a whole path such as C:\tool\bin, got $p" }
		}
	}
	return ''
}

# Read-Lists returns the tools of all lists, in order. A tool that an earlier list has is left out:
# several lists may need the same compiler, and a site's own list can go before one of OrcJo's.
function Read-Lists($files) {
	$tools = New-Object System.Collections.ArrayList
	$seen = @{}
	foreach ($file in $files) {
		$tool = $null
		$here = @{}
		$at = 0
		foreach ($line in [IO.File]::ReadAllLines($file)) {
			$at++
			$where = "$(Split-Path -Leaf $file), line $at"
			$text = $line.Trim()
			if ($text -eq '' -or $text[0] -eq ';' -or $text[0] -eq '#') { continue }
			$text = ($text -replace '(?<=[ \t])[;#].*$', '').Trim() # a comment after a value
			if ($text -cmatch '^\[([a-z0-9-]{1,32})\]\z') {
				$name = $Matches[1]
				if ($here[$name]) { throw "${where}: [$name] is there twice" }
				$here[$name] = $true
				$tool = @{ name = $name }
				if ($seen[$name]) { Say "$name is in more than one list: the first one counts" } else { [void]$tools.Add($tool) }
				continue
			}
			$equal = $text.IndexOf('=')
			if ($text[0] -eq '[' -or $equal -lt 1) { throw "${where}: expected [name], with a-z, 0-9 and - only, or setting = value, got $text" }
			if (-not $tool) { throw "${where}: a setting before the first [name]" }
			$key = $text.Substring(0, $equal).Trim()
			if ($key -ceq 'name' -or $key -cne $key.ToLowerInvariant()) { throw "$where, [$($tool.name)]: there is no setting $key" }
			if ($tool.ContainsKey($key)) { throw "$where, [$($tool.name)]: $key is there twice" }
			$value = $text.Substring($equal + 1).Trim()
			if ($value -eq '') { throw "$where, [$($tool.name)]: $key has no value" }
			$tool[$key] = $value
		}
		if ($here.Count -eq 0) { throw "$(Split-Path -Leaf $file) names no tool" }
		foreach ($name in $here.Keys) { $seen[$name] = $true }
	}
	foreach ($tool in $tools) {
		$wrong = Test-Tool $tool
		if ($wrong) { throw "[$($tool.name)]: $wrong" }
	}
	return , $tools
}

# ---- What an installation needs ----

# Invoke-Native runs a native command and returns its status; what it writes goes to $script:Said.
# Not 'Stop' meanwhile: PowerShell would take a line the command writes to stderr for an error.
$Said = @()
function Invoke-Native([scriptblock]$command) {
	$ErrorActionPreference = 'Continue'
	$script:Said = @(& $command 2>&1 | ForEach-Object { "$_" -replace '^System\.Management\.Automation\.RemoteException$', '' })
	return $LASTEXITCODE
}

# Show-Said prints the end of what the last command wrote, without the bars and spinners.
function Show-Said($most) {
	$script:Said | ForEach-Object { ($_ -split "`r")[-1].TrimEnd() } | Where-Object { $_ -match '[A-Za-z0-9]{2}' -and $_ -notmatch '[0-9] [KMG]?B / [0-9.]+ [KMG]?B' } |
		Select-Object -Last $most | ForEach-Object { Write-Host "  $_" }
}

# Get-File downloads with curl, which Windows has: it gives up on a connection that stalls and tries
# again, where Invoke-WebRequest would wait it out.
function Get-File($url, $path) {
	$code = Invoke-Native { & curl.exe -fsSL --proto '=https' --proto-redir '=https' --http1.1 --retry 5 --retry-all-errors --speed-limit 50000 --speed-time 20 -o $path $url }
	if ($code -ne 0) { Show-Said 5; throw "downloading $url failed (curl: $code)" }
}

function Test-Sha256($path, $want) {
	$got = (Get-FileHash -Algorithm SHA256 $path).Hash
	if ($got -ne $want) { throw "$(Split-Path -Leaf $path) has SHA-256 $($got.ToLower()), expected $($want.ToLower())" }
}

# Test-Signer: Windows trusts the file's signature, and it is that organization's.
function Test-Signer($path, $signer) {
	$sig = Get-AuthenticodeSignature $path
	$name = Split-Path -Leaf $path
	if ($sig.Status -ne 'Valid') { throw "$name has no valid signature: $($sig.Status)" }
	$parts = $sig.SignerCertificate.SubjectName.Format($true) -split '[\r\n]+' | ForEach-Object { $_.Trim() }
	$owner = @($parts | Where-Object { $_ -like 'O=*' } | ForEach-Object { $_.Substring(2).Trim('"') })
	if ($owner -cnotcontains $signer) { throw "$name is signed by $($owner -join ', '), expected $signer" }
}

# The machine's environment, read and written through the registry so that PATH stays REG_EXPAND_SZ
# with its %SystemRoot%-style entries unexpanded.
$EnvKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
function Add-MachinePath($dir) {
	$current = (Get-Item -Path $EnvKey).GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
	$entries = @($current -split ';' | Where-Object { $_ })
	if (@($entries | Where-Object { $_.TrimEnd('\') -eq $dir.TrimEnd('\') }).Count -eq 0) {
		Set-ItemProperty -Path $EnvKey -Name Path -Type ExpandString -Value (($entries + $dir) -join ';')
	}
}

# Update-Session takes over what installers changed in the machine's environment since this process
# started, so that the next tool finds the ones before it.
function Update-Session {
	$machine = [Environment]::GetEnvironmentVariables('Machine')
	foreach ($name in $machine.Keys) {
		if ($name -notin 'Path', 'TEMP', 'TMP', 'USERNAME', 'PSModulePath') { [Environment]::SetEnvironmentVariable($name, $machine[$name], 'Process') }
	}
	$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
}

# ---- The three sources ----

# Find-Package returns the directory of a package's newest version.
function Find-Package($name) {
	Get-ChildItem "C:\Program Files\WindowsApps\${name}_*_x64__8wekyb3d8bbwe" -Directory -ErrorAction SilentlyContinue |
		Sort-Object { [version]($_.Name -split '_')[1] } | Select-Object -Last 1 | ForEach-Object { $_.FullName }
}

# Install-FromWinget runs the winget that Windows has by its path: as a command it is there only for
# users who have signed in, and SYSTEM never does. Started that way it does not find its C++ runtime,
# a package next to it, and ends without a word (0xC0000135); so that goes on PATH for it.
function Install-FromWinget($tool) {
	$winget = Join-Path "$(Find-Package 'Microsoft.DesktopAppInstaller')" 'winget.exe'
	if (-not (Test-Path $winget)) { throw 'this Windows has no winget' }
	$runtime = Find-Package 'Microsoft.VCLibs.140.00.UWPDesktop'
	$options = @('install', '--id', $tool.winget, '--exact', '--source', 'winget', '--silent', '--no-upgrade',
		'--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
	if ($tool.scope -ne 'any') { $options += '--scope', 'machine' }
	if ($tool.version) { $options += '--version', $tool.version }
	if ($tool.args) { $options += '--custom', ($tool.args -replace '"', '\"') }
	for ($try = 1; ; $try++) {
		$path = $env:Path
		if ($runtime) { $env:Path = "$runtime;$path" }
		$code = Invoke-Native { & $winget $options }
		$env:Path = $path
		if ($try -ge 3 -or $WingetAgain -notcontains $code) { break }
		Say "$($tool.name): winget's download failed; trying again"
		Start-Sleep 20
	}
	if ($code -eq 0) { return }
	if ($WingetFine.ContainsKey($code)) { Say "$($tool.name): $($WingetFine[$code])"; return }
	Show-Said 15
	throw ('winget ended with status 0x{0:X8}' -f $code)
}

# Get-FromGitHub downloads the one file of a release that fits `asset`, and checks it against the
# SHA-256 that GitHub has of it, or the list's own.
function Get-FromGitHub($tool) {
	$json = Join-Path $Work 'release.json'
	$which = if ($tool.release) { "tags/$($tool.release)" } else { 'latest' }
	Get-File "https://api.github.com/repos/$($tool.github)/releases/$which" $json
	$release = [IO.File]::ReadAllText($json) | ConvertFrom-Json
	$found = @($release.assets | Where-Object { $_.name -like $tool.asset })
	if ($found.Count -ne 1) { throw "$($tool.github) $($release.tag_name): $($found.Count) files fit $($tool.asset), expected one. It has: $($release.assets.name -join ', ')" }
	$asset = $found[0]
	if ($asset.name -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*\z') { throw "not a file's name: $($asset.name)" }
	$sha256 = $tool.sha256
	if (-not $sha256) {
		if ($asset.digest -notmatch '^sha256:[0-9a-f]{64}\z') { throw "GitHub has no SHA-256 of $($asset.name): give it in the list, as sha256" }
		$sha256 = $asset.digest.Substring(7)
	}
	Say "$($tool.name): $($release.tag_name), $($asset.name)"
	$path = Join-Path $Work $asset.name
	Get-File $asset.browser_download_url $path
	Test-Sha256 $path $sha256
	return $path
}

function Get-FromUrl($tool) {
	$name = $tool.file
	if (-not $name) { $name = ([uri]$tool.url).Segments[-1] }
	if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*\z') { throw "the address has no plain file name at its end: give one, as file" }
	$path = Join-Path $Work $name
	Get-File $tool.url $path
	if ($tool.sha256) { Test-Sha256 $path $tool.sha256 }
	if ($tool.signer) { Test-Signer $path $tool.signer }
	return $path
}

# Install-File runs a downloaded installer.
function Install-File($path, $arguments) {
	$name = Split-Path -Leaf $path
	switch -Wildcard ($name) {
		'*.msi' { $program = 'msiexec.exe'; $arguments = "/i `"$path`" /qn /norestart $arguments".Trim() }
		'*.exe' { $program = $path }
		default { throw "$name is no installer (.msi or .exe): give the directory it belongs in, as into" }
	}
	$options = @{ FilePath = $program; Wait = $true; PassThru = $true }
	if ($arguments) { $options.ArgumentList = $arguments }
	$p = Start-Process @options
	# 3010: success, a restart is needed (the build restarts the VM after this script).
	if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { throw "$name ended with status $($p.ExitCode)" }
}

# Expand-Into puts a file into a directory: unpacked if it is an archive, else as it is. An archive
# that holds one directory and nothing else is unpacked without it.
function Expand-Into($path, $dir, $renames) {
	$from = Join-Path $Work 'unpacked'
	Remove-Item -Recurse -Force $from -ErrorAction SilentlyContinue
	New-Item -ItemType Directory -Force -Path $from | Out-Null
	if ($path -match '\.(zip|7z|tar|tgz|tar\.[a-z0-9]+)\z') {
		# tar, which Windows has and which reads them all: Expand-Archive is slow with many files.
		$code = Invoke-Native { & $Tar -xf $path -C $from }
		if ($code -ne 0) { Show-Said 5; throw "unpacking $(Split-Path -Leaf $path) failed (tar: $code)" }
		$top = @(Get-ChildItem -Force $from)
		if ($top.Count -eq 1 -and $top[0].PSIsContainer) { $from = $top[0].FullName }
	} else {
		Move-Item $path $from
	}
	foreach ($pair in Split-List $renames) {
		$old, $new = $pair -split '='
		if (-not (Test-Path -LiteralPath (Join-Path $from $old))) { throw "rename: there is no $old. There is: $((Get-ChildItem -Force $from).Name -join ', ')" }
		Move-Item -Force -LiteralPath (Join-Path $from $old) (Join-Path $from $new)
	}
	# Defender scanning every file a compiler reads makes builds several times slower.
	Add-MpPreference -ExclusionPath $dir -ErrorAction SilentlyContinue
	if (-not (Test-Path $dir)) {
		$parent = Split-Path -Parent $dir
		if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null } # it refuses C:\
		Move-Item -LiteralPath $from $dir
		return
	}
	$code = Invoke-Native { & robocopy.exe $from $dir /E /MOVE /NP /NFL /NDL /NJH /NJS /R:2 /W:2 }
	if ($code -ge 8) { Show-Said 5; throw "copying into $dir failed (robocopy: $code)" }
}

function Install-Tool($tool) {
	foreach ($pair in Split-List $tool.env) {
		$name, $value = $pair -split '=', 2
		[Environment]::SetEnvironmentVariable($name, $value, 'Machine')
		[Environment]::SetEnvironmentVariable($name, $value, 'Process')
	}
	if ($tool.winget) {
		Install-FromWinget $tool
	} else {
		$path = if ($tool.github) { Get-FromGitHub $tool } else { Get-FromUrl $tool }
		if ($tool.into) { Expand-Into $path $tool.into $tool.rename } else { Install-File $path $tool.args }
		Remove-Item -Force $path -ErrorAction SilentlyContinue
	}
	foreach ($p in Split-List $tool.expect) {
		if (-not (Test-Path $p)) { throw "it is installed, but there is no $p" }
	}
	foreach ($p in Split-List $tool.path) {
		$dirs = @(Resolve-Path $p -ErrorAction SilentlyContinue)
		if ($dirs.Count -ne 1) { throw "path: $($dirs.Count) directories are $p, expected one" }
		Add-MachinePath $dirs[0].Path
	}
	Update-Session
	if ($tool.check) {
		# Through a file: Windows PowerShell can't pass every command line on as it is.
		$file = Join-Path $Work 'check.cmd'
		[IO.File]::WriteAllText($file, "@echo off`r`n$($tool.check)`r`n")
		$code = Invoke-Native { & cmd.exe /d /c $file }
		if ($code -ne 0) { Show-Said 10; throw "its check ended with status ${code}: $($tool.check)" }
		Show-Said 2
	}
}

$doing = 'the tool lists'
try {
	$lists = @(Get-ChildItem (Join-Path $PSScriptRoot 'orcjo-tools-*.ini') | Sort-Object Name)
	if ($lists.Count -eq 0) { throw "there is no orcjo-tools-*.ini in $PSScriptRoot" }
	$tools = Read-Lists @($lists.FullName)
	Say "to install: $(($tools | ForEach-Object { $_.name }) -join ', ')"
	New-Item -ItemType Directory -Force -Path $Work | Out-Null
	Add-MpPreference -ExclusionPath $Work -ErrorAction SilentlyContinue
	Update-Session # the guest agent's PATH is the one Windows started with: Git came after
	foreach ($tool in $tools) {
		$doing = "[$($tool.name)]"
		Say "installing $($tool.name)"
		Install-Tool $tool
	}
	$doing = 'cleaning up'
	Set-Location C:\
	# winget keeps what it downloaded.
	Remove-Item -Recurse -Force $Work, (Join-Path $env:TEMP 'WinGet') -ErrorAction SilentlyContinue
	Remove-MpPreference -ExclusionPath $Work -ErrorAction SilentlyContinue
	Say 'done'
} catch {
	# Last, where the build's log shows it.
	Say "failed: ${doing}: $_"
	exit 1
}
