# runepad's toolchain for a Windows template that OrcJo builds itself: the Visual Studio Build
# Tools (MSVC and the Windows SDK, which Odin links with), the pinned Odin and the pinned ols. A
# `provision` script (docs/providers.md, "Your own script"): copy it to the host where OrcJo runs
# and name it in the template's definition.
#
#   [template.win2025]
#   base = windows-2025
#   provision = /etc/orcjo/runepad-tools.ps1
#
# OrcJo runs it in the build VM as SYSTEM, after Git, Node.js and forgejo-runner are there. It is
# safe to run again: each step checks whether its tool is already there.
#
# The pins are runepad's own, read from its repository when the template is built: ODIN_VERSION,
# third_party/odin/VERSION and OLS_VERSION. So a rebuild of the template follows the pins, and
# nothing here changes when they move. ols is built by runepad's tools/ci/install-ols.ps1, as in
# its Windows workflow, into the cache that workflow reads (C:\ols): a job then finds the build
# and does not make it again. Until a template with a new Odin pin is built, runepad's `ci` fails
# on the old one; to build a template for a branch that moves the pin, name the branch in $Runepad.
#
# Every download is checked: the Build Tools bootstrapper by its Authenticode signature (it always
# installs the current 17.x), the Odin release by the digest GitHub publishes for it and by the
# commit it reports, ols by its commit (install-ols.ps1).
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# Where the pins are read: a branch (.../raw/branch/NAME), a tag (.../raw/tag/NAME) or a commit
# (.../raw/commit/HASH) of runepad on its Forgejo. The files must be readable without a sign-in.
$Runepad = 'https://git.spyingwind.com/quonic/runepad/raw/branch/main'
$BuildToolsUrl = 'https://aka.ms/vs/17/release/vs_buildtools.exe'
$OdinRoot = 'C:\odin'
$OlsCache = 'C:\ols'
$Work = 'C:\runepad-tools'

# Write-Host, here and below: what a function writes with Write-Output becomes part of what it
# returns.
function Say($message) { Write-Host "runepad-tools: $message" }

# Invoke-Native runs a native command and throws if it fails. Not 'Stop' meanwhile: PowerShell
# would take a line the command writes to stderr for an error.
function Invoke-Native([scriptblock]$command) {
	$ErrorActionPreference = 'Continue'
	# An empty line on stderr comes as an error without a message, which prints as its type's name.
	& $command 2>&1 | ForEach-Object { "$_" -replace '^System\.Management\.Automation\.RemoteException$', '' } |
		ForEach-Object { Write-Host "  $_" }
	$code = $LASTEXITCODE
	$ErrorActionPreference = 'Stop'
	if ($code -ne 0) { throw "status ${code}: $command" }
}

# Get-File downloads with curl, which Windows has: it gives up on a connection that stalls and
# tries again, where Invoke-WebRequest would wait it out.
function Get-File($url, $path) {
	Invoke-Native { & curl.exe -fsSL --http1.1 --retry 5 --retry-all-errors --speed-limit 50000 --speed-time 20 -o $path $url }
}

# Get-Pinned reads a file of runepad's repository into $Work, under the path it has there.
function Get-Pinned($file) {
	$path = Join-Path $Work ($file -replace '/', '\')
	New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
	Get-File "$Runepad/$file" $path
	return $path
}

# Get-Pin returns the value of a `key: value` line.
function Get-Pin($path, $key) {
	foreach ($line in Get-Content $path) {
		if ($line -match "^${key}: *(\S+)") { return $Matches[1] }
	}
	return ''
}

# The machine PATH, read and written through the registry so it stays REG_EXPAND_SZ with its
# %SystemRoot%-style entries unexpanded.
$EnvKey = 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
function Get-MachinePath {
	$key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($EnvKey)
	try { return $key.GetValue('Path', '', 'DoNotExpandEnvironmentNames') } finally { $key.Close() }
}
function Set-MachinePath($value) {
	$key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($EnvKey, $true)
	try { $key.SetValue('Path', $value, 'ExpandString') } finally { $key.Close() }
}
function Same-Dir($a, $b) { return $a.TrimEnd('\') -eq $b.TrimEnd('\') }

# Add-FirstOnPath puts dir first on the machine PATH and on this session's, moving it there if it
# is already on them.
function Add-FirstOnPath($dir) {
	$entries = @((Get-MachinePath) -split ';' | Where-Object { $_ -and -not (Same-Dir $_ $dir) })
	Set-MachinePath ((@($dir) + $entries) -join ';')
	$session = @($env:Path -split ';' | Where-Object { $_ -and -not (Same-Dir $_ $dir) })
	$env:Path = (@($dir) + $session) -join ';'
}

# Test-BuildTools says what is missing of MSVC and the Windows SDK: '' when both are there.
function Test-BuildTools {
	$vswhere = 'C:\Program Files (x86)\Microsoft Visual Studio\Installer\vswhere.exe'
	$haveVC = (Test-Path $vswhere) -and
		(& $vswhere -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath)
	if (-not $haveVC) { return 'the MSVC tools' }
	if (-not (Test-Path 'C:\Program Files (x86)\Windows Kits\10\Lib\*\um\x64\kernel32.lib')) { return 'the Windows SDK' }
	return ''
}

# Install-BuildTools: MSVC and the Windows SDK. Both are checked, so an installation that stopped
# halfway is resumed.
function Install-BuildTools {
	if (-not (Test-BuildTools)) { Say 'the Build Tools are there'; return }
	$bootstrapper = Join-Path $Work 'vs_buildtools.exe'
	Say 'downloading the Visual Studio 2022 Build Tools bootstrapper'
	Get-File $BuildToolsUrl $bootstrapper
	$sig = Get-AuthenticodeSignature $bootstrapper
	if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
		throw "vs_buildtools.exe isn't validly signed by Microsoft: $($sig.Status) $($sig.SignerCertificate.Subject)"
	}
	Say 'installing the Build Tools (C++ workload and Windows SDK); this takes a while'
	$p = Start-Process -FilePath $bootstrapper -Wait -PassThru -ArgumentList @(
		'--quiet', '--wait', '--norestart', '--nocache',
		'--add', 'Microsoft.VisualStudio.Workload.VCTools', '--includeRecommended'
	)
	# 3010: success, a restart is needed (the build restarts the VM after this script).
	if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) {
		throw "the Build Tools installer ended with status $($p.ExitCode) (its logs: C:\Windows\Temp\dd_*.log)"
	}
	$missing = Test-BuildTools
	if ($missing) { throw "the Build Tools installer ended without $missing" }
}

# Install-Odin installs the release $tag into $OdinRoot, puts it first on the machine PATH and
# returns its directory.
function Install-Odin($tag, $commit) {
	$short = $commit.Substring(0, 7)
	$dir = Join-Path $OdinRoot "odin-$tag-$short"
	if (-not (Test-Path (Join-Path $dir 'odin.exe'))) {
		$json = Join-Path $Work 'odin-release.json'
		Get-File "https://api.github.com/repos/odin-lang/Odin/releases/tags/$tag" $json
		$release = Get-Content -Raw $json | ConvertFrom-Json
		# The release's one Windows archive, found by the words in its name: some releases add one
		# (dev-2026-12a's archives end in -christmas).
		$found = @($release.assets | Where-Object {
				$words = ($_.name -replace '\.zip$', '') -split '-'
				$_.name -like '*.zip' -and $words -contains 'odin' -and $words -contains 'windows' -and $words -contains 'amd64'
			})
		if ($found.Count -ne 1) { throw "expected one windows amd64 .zip in Odin $tag, found: $($found.name -join ', ')" }
		$asset = $found[0].name
		$digest = $found[0].digest
		if ($digest -notmatch '^sha256:[0-9a-f]{64}$') { throw "GitHub gives no SHA-256 for $asset (got '$digest')" }
		$zip = Join-Path $Work $asset
		Say "downloading $asset"
		Get-File "https://github.com/odin-lang/Odin/releases/download/$tag/$asset" $zip
		$got = (Get-FileHash -Algorithm SHA256 $zip).Hash
		if ($got -ne $digest.Substring(7).ToUpper()) { throw "$asset has SHA-256 $got, expected $($digest.Substring(7))" }
		Say "installing Odin $tag"
		$tmp = Join-Path $OdinRoot ".extract-$short"
		Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
		New-Item -ItemType Directory -Force -Path $tmp | Out-Null
		# tar, which Windows has and which reads zip: Expand-Archive is slow with many files.
		Invoke-Native { & tar.exe -xf $zip -C $tmp }
		$top = Get-ChildItem $tmp -Directory | Select-Object -First 1 # the archive has one directory
		$reported = (& (Join-Path $top.FullName 'odin.exe') version | Out-String).Trim()
		if ($reported -notmatch ":$short") { throw "$asset reports '$reported', expected commit $short" }
		Move-Item $top.FullName $dir
		Remove-Item -Recurse -Force $tmp
	}
	# Every other Odin comes off PATH, and this one goes first.
	Set-MachinePath ((@((Get-MachinePath) -split ';' | Where-Object { $_ -and -not $_.StartsWith("$OdinRoot\") })) -join ';')
	$env:Path = (@($env:Path -split ';' | Where-Object { $_ -and -not $_.StartsWith("$OdinRoot\") })) -join ';'
	# SDL3.dll for programs Odin builds: Windows finds DLLs on PATH.
	Add-FirstOnPath (Join-Path $dir 'vendor\sdl3')
	Add-FirstOnPath $dir
	return $dir
}

# Test-Linking builds and runs a program: the proof that Odin finds MSVC and the Windows SDK.
function Test-Linking($odin) {
	$src = Join-Path $Work 'hello'
	New-Item -ItemType Directory -Force -Path $src | Out-Null
	Set-Content -Path (Join-Path $src 'hello.odin') -Encoding ASCII -Value @(
		'package main',
		'import "core:fmt"',
		'main :: proc() { fmt.println("linked") }'
	)
	$exe = Join-Path $src 'hello.exe'
	Invoke-Native { & (Join-Path $odin 'odin.exe') build $src "-out:$exe" }
	$said = (& $exe | Out-String).Trim()
	if ($said -ne 'linked') { throw "a program built with Odin printed '$said', expected 'linked'" }
}

# Install-Ols builds the pinned ols with runepad's own recipe and returns its directory. The
# sources come from GitHub, where a connection now and then stalls or fails: three tries.
function Install-Ols($recipe, $commit, $tag, $odinCommit, $odin) {
	# Git does not take SYSTEM for an owner it trusts, and the recipe's checkout is SYSTEM's own.
	$env:GIT_CONFIG_COUNT = '1'
	$env:GIT_CONFIG_KEY_0 = 'safe.directory'
	$env:GIT_CONFIG_VALUE_0 = '*'
	try {
		for ($try = 1; ; $try++) {
			try {
				return (& $recipe -Cache $OlsCache -Commit $commit -OdinTag $tag -OdinCommit $odinCommit -Odin $odin |
					Select-Object -Last 1)
			} catch {
				if ($try -ge 3) { throw }
				Say "building ols failed ($_); trying again"
				Start-Sleep 30
			}
		}
	} finally {
		Remove-Item Env:GIT_CONFIG_COUNT, Env:GIT_CONFIG_KEY_0, Env:GIT_CONFIG_VALUE_0 -ErrorAction SilentlyContinue
	}
}

try {
	# The guest agent's PATH is the one Windows started with: Git came after.
	$env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine')
	New-Item -ItemType Directory -Force -Path $Work, $OdinRoot, $OlsCache | Out-Null
	# Defender scanning every object file makes builds several times slower. (OrcJo excludes
	# C:\runner, where jobs work.)
	Add-MpPreference -ExclusionPath $OdinRoot, $OlsCache, $Work -ErrorAction SilentlyContinue

	$odinTag = (Get-Content -Raw (Get-Pinned 'ODIN_VERSION')).Trim()
	$odinCommit = Get-Pin (Get-Pinned 'third_party/odin/VERSION') 'commit'
	$olsVersion = Get-Pinned 'OLS_VERSION'
	$olsCommit = Get-Pin $olsVersion 'commit'
	$recipe = Get-Pinned 'tools/ci/install-ols.ps1'
	if ($odinTag -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { throw "ODIN_VERSION isn't a release tag: '$odinTag'" }
	if ($odinCommit -notmatch '^[0-9a-f]{40}$') { throw "third_party/odin/VERSION has no full commit: '$odinCommit'" }
	if ($olsCommit -notmatch '^[0-9a-f]{40}$') { throw "OLS_VERSION has no full commit: '$olsCommit'" }
	if ((Get-Pin $olsVersion 'odin') -ne $odinTag) { throw "runepad's OLS_VERSION was checked with another Odin than ODIN_VERSION ($odinTag)" }
	Say "runepad's pins: Odin $odinTag ($($odinCommit.Substring(0, 7))), ols $($olsCommit.Substring(0, 12))"

	Install-BuildTools
	$odin = Install-Odin $odinTag $odinCommit
	Say "Odin: $((& (Join-Path $odin 'odin.exe') version | Out-String).Trim())"
	Test-Linking $odin
	Say 'Odin builds and links a program'
	$ols = Install-Ols $recipe $olsCommit $odinTag $odinCommit $odin
	if (-not $ols -or -not (Test-Path (Join-Path $ols 'ols.exe'))) { throw "install-ols.ps1 left no ols.exe (it named '$ols')" }
	Say "ols: $ols"

	Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
	Remove-MpPreference -ExclusionPath $Work -ErrorAction SilentlyContinue
	Say 'done'
} catch {
	# Last, where the build's log shows it.
	Say "failed: $_"
	exit 1
}
