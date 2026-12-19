# What every Windows template that OrcJo builds itself has, as the Linux templates do: Git, Node.js
# (JavaScript actions such as actions/checkout need it) and forgejo-runner. build.ps1 runs it as
# SYSTEM, from C:\orcjo-build\orcjo-provision.ps1. A site's own tools come after it, from the
# script the template's definition names (`provision`).
#
# Every download is pinned by its SHA-256. Forgejo publishes no runner for Windows, so it is built
# here from the release tag, checked against its commit, with a Go that is removed afterwards. The
# version is the one of the Linux templates (templates/linux/cloud-config.yml): keep them in step.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$GitVersion = '2.56.0.4'
$GitUrl = 'https://github.com/git-for-windows/git/releases/download/v2.56.0.windows.4/Git-2.56.0.4-64-bit.exe'
$GitSha256 = '4961a4a8cc778d8b6e00a5819e5fe4d078b754555aff7aedc2d77a5d74c2de80'
$NodeVersion = '26.13.0'
$NodeUrl = 'https://nodejs.org/dist/v26.13.0/node-v26.13.0-x64.msi'
$NodeSha256 = '0e5ee99c7cbf922887f04af268e3665990748945336a44956f47cc0df695b6df'
$RunnerVersion = '13.3.0'
$RunnerCommit = '141cae9de4e13c32c489d99b94bdffa38ca0a431'
$GoVersion = '1.26.11' # the toolchain the runner's go.mod names
$GoUrl = "https://go.dev/dl/go$GoVersion.windows-amd64.zip"
$GoSha256 = '71ae086f0137e665f855a811cc119152b6a783e0bbc1b906e709f46d80141eb0'

$Work = 'C:\orcjo-build\work'
$RunnerDir = 'C:\runner'

# Write-Host, here and below: what a function writes with Write-Output becomes part of what it
# returns. build.ps1 gets either from this script's output.
function Say($message) { Write-Host "provision: $message" }

function Invoke-Installer($path, $arguments) {
	$p = Start-Process -FilePath $path -ArgumentList $arguments -Wait -PassThru
	# 3010: success, a restart is needed (the build restarts the VM after this script).
	if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) { throw "$path exited with $($p.ExitCode)" }
}

# Invoke-Native runs a native command and throws if it fails. Not 'Stop' meanwhile: PowerShell
# would take a line the command writes to stderr for an error.
function Invoke-Native([scriptblock]$command, [string]$skip = '') {
	$ErrorActionPreference = 'Continue'
	# An empty line on stderr comes as an error without a message, which prints as its type's name.
	& $command 2>&1 | ForEach-Object { "$_" -replace '^System\.Management\.Automation\.RemoteException$', '' } |
		Where-Object { -not $skip -or $_ -notmatch $skip } | ForEach-Object { Write-Host "  $_" }
	$code = $LASTEXITCODE
	$ErrorActionPreference = 'Stop'
	if ($code -ne 0) { throw "status ${code}: $command" }
}

# Get-Checked downloads a file and compares its SHA-256. With curl, which Windows has: it gives up
# on a connection that stalls and tries again, where Invoke-WebRequest would wait it out.
function Get-Checked($url, $file, $sha256) {
	$path = Join-Path $Work $file
	Say "downloading $file"
	Invoke-Native { & curl.exe -fsSL --http1.1 --retry 5 --retry-all-errors --speed-limit 50000 --speed-time 20 -o $path $url }
	$got = (Get-FileHash -Algorithm SHA256 $path).Hash
	if ($got -ne $sha256.ToUpper()) {
		Remove-Item $path
		throw "$file has SHA-256 $got, expected $sha256"
	}
	return $path
}

# The machine PATH, read and written through the registry so it stays REG_EXPAND_SZ with its
# %SystemRoot%-style entries unexpanded.
$EnvKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
function Add-MachinePath($dir) {
	$key = Get-Item -Path $EnvKey
	$current = $key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
	$entries = @($current -split ';' | Where-Object { $_ -ne '' })
	if (-not ($entries | Where-Object { $_.TrimEnd('\') -eq $dir.TrimEnd('\') })) {
		Set-ItemProperty -Path $EnvKey -Name Path -Type ExpandString -Value (($entries + $dir) -join ';')
	}
	if (-not (($env:Path -split ';') -contains $dir)) { $env:Path = "$env:Path;$dir" }
}

New-Item -ItemType Directory -Force -Path $Work, $RunnerDir | Out-Null
# Defender scanning every file a build writes makes jobs several times slower.
Add-MpPreference -ExclusionPath $RunnerDir, $Work -ErrorAction SilentlyContinue

$git = Get-Checked $GitUrl "Git-$GitVersion-64-bit.exe" $GitSha256
Say "installing Git $GitVersion"
Invoke-Installer $git @('/VERYSILENT', '/NORESTART', '/NOCANCEL', '/SP-', '/SUPPRESSMSGBOXES', '/COMPONENTS=gitlfs')
Add-MachinePath 'C:\Program Files\Git\cmd'

$node = Get-Checked $NodeUrl "node-v$NodeVersion-x64.msi" $NodeSha256
Say "installing Node.js $NodeVersion"
Invoke-Installer 'msiexec.exe' @('/i', $node, '/qn', '/norestart')
Add-MachinePath 'C:\Program Files\nodejs'

$zip = Get-Checked $GoUrl "go$GoVersion.windows-amd64.zip" $GoSha256
Say "unpacking Go $GoVersion"
# tar, which Windows has and which reads zip: Expand-Archive takes minutes for Go's 15,000 files.
Invoke-Native { & tar.exe -xf $zip -C $Work }
$source = Join-Path $Work 'runner'
$gitExe = 'C:\Program Files\Git\cmd\git.exe'
Invoke-Native { & $gitExe -c advice.detachedHead=false clone -q --depth 1 --branch "v$RunnerVersion" https://code.forgejo.org/forgejo/runner.git $source }
# safe.directory: the clone is SYSTEM's own, but Git does not take SYSTEM for an owner it trusts.
$got = (& $gitExe -c safe.directory=* -C $source rev-parse HEAD)
if ($got -ne $RunnerCommit) { throw "forgejo-runner v$RunnerVersion is $got, expected $RunnerCommit" }
Say "building forgejo-runner $RunnerVersion"
$env:GOPATH = Join-Path $Work 'gopath'
$env:GOCACHE = Join-Path $Work 'gocache'
$env:GOTOOLCHAIN = 'local'
$env:GOFLAGS = '-buildvcs=false'
$env:CGO_ENABLED = '0'
$go = Join-Path $Work 'go\bin\go.exe'
$version = "code.forgejo.org/forgejo/runner/v13/internal/pkg/ver.version=v$RunnerVersion"
Push-Location $source
try {
	Invoke-Native { & $go build -trimpath -tags 'netgo osusergo' -ldflags "-s -w -X $version" -o "$RunnerDir\forgejo-runner.exe" . } '^go: downloading '
} finally {
	Pop-Location
}
Invoke-Native { & "$RunnerDir\forgejo-runner.exe" --version }
# Go removes its own caches best (read-only files, long paths). The build removes what is left of
# C:\orcjo-build before sysprep, so a file that stays here is not worth failing for.
Invoke-Native { & $go clean -cache -modcache }
Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
if (Test-Path $Work) { Say "some of $Work could not be removed yet" }
Say 'done'
