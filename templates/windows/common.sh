# shellcheck shell=bash
# The parts of build-proxmox.sh and build-libvirt.sh that don't depend on the provider: the answer
# file ISO, SSH into the VM, the tools, the mailbox task, waiting for Windows to settle and sysprep.
# Source it after defining vm_host, which prints the address SSH reaches the VM at
# (nothing while it has none), vm_written, which prints how many bytes the VM has written to its disk,
# and press_enter; add any options that path needs to SSH_OPTS.
#
# The SSH key and the Administrator password are made on the first build and kept in
# ~/.local/share/orcjo-win (mode 700), shared by all builds: build one template at a time.
#
# What the template gets besides Git, Node.js and forgejo-runner, from the environment:
#   TOOLS=        tool lists, with commas or spaces between: the name of one in templates/windows/tools
#                 (odin, rust, ...) or the path of your own (with a slash in it). docs/providers.md,
#                 "Tool lists", has the format
#   PROVISION=    a PowerShell script of yours, for what a list can't do; it runs after the lists
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
read -ra tool_lists <<<"${TOOLS:+${TOOLS//,/ }}"
PROVISION=${PROVISION:-}
IMAGE_NAME="Windows Server 2025 SERVERSTANDARD" # Standard, Desktop Experience
state="${XDG_DATA_HOME:-$HOME/.local/share}/orcjo-win"
key="$state/id_ed25519"
t0=$SECONDS; log(){ printf '[%5ds] %s\n' $((SECONDS - t0)) "$*" >&2; }
die(){ log "$*"; exit 1; }

SSH_OPTS=(-i "$key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10
	-o UserKnownHostsFile="$state/known_hosts" -o StrictHostKeyChecking=accept-new)
vm_ssh() { local h; h=$(vm_host); [[ -n $h ]] || die "no address yet"; ssh "${SSH_OPTS[@]}" "Administrator@$h" "$@"; }
vm_scp() { local h; h=$(vm_host); [[ -n $h ]] || die "no address yet"; scp -q "${SSH_OPTS[@]}" "${@:1:$#-1}" "Administrator@$h:${!#}"; }
ssh_ok() { [[ -n "$(vm_host)" ]] && vm_ssh 'exit 0' 2>/dev/null; }
wait_for_ssh() {
	local deadline=$((SECONDS + $1))
	until ssh_ok; do ((SECONDS < deadline)) || die "no SSH within $1 s"; sleep 15; done
}
# boot_time: when Windows last started (fails while SSH doesn't answer).
boot_time() { vm_ssh '(Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToString("o")' 2>/dev/null | tr -d '\r'; }
# reboot_vm: by the boot time, not by SSH going away: a restart can take seconds.
reboot_vm() {
	log "rebooting"
	local before now deadline=$((SECONDS + 900))
	before=$(boot_time) || die "no boot time"
	vm_ssh 'Restart-Computer -Force' || true
	until now=$( (boot_time) ) && [[ -n $now && $now != "$before" ]]; do
		((SECONDS < deadline)) || die "didn't come back from the reboot"; sleep 10
	done
}

# make_unattend_iso OUT: the answer file, setup.ps1, the key and the password, on a small ISO. The
# caller removes it however the build ends: it holds the password.
make_unattend_iso() {
	local out=$1 u="$state/unattend" xml password
	mkdir -p "$state"; chmod 700 "$state"
	[[ -f $key ]] || ssh-keygen -q -t ed25519 -N '' -C "orcjo-win@$(hostname)" -f "$key"
	# Letters and digits only: it goes into XML and the registry unescaped.
	[[ -f $state/admin-password ]] ||
		(umask 077 && printf 'Oj-%s-7q' "$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)" >"$state/admin-password")
	rm -rf "$u"; (umask 077 && mkdir -p "$u")
	# Substituted in the shell, not with sed: the password mustn't appear in a process's arguments.
	password=$(<"$state/admin-password")
	xml=$(<"$here/autounattend.xml.in")
	xml=${xml//@IMAGE_NAME@/$IMAGE_NAME}; xml=${xml//@COMPUTER_NAME@/ORCJO-WIN2025}; xml=${xml//@ADMIN_PASSWORD@/$password}
	(umask 077 && printf '%s\n' "$xml" >"$u/autounattend.xml")
	cp "$here/setup.ps1" "$u/orcjo-setup.ps1"; cp "$key.pub" "$u/orcjo-ssh.pub"; cp "$state/admin-password" "$u/orcjo-password.txt"
	(umask 077 && xorriso -as mkisofs -quiet -J -r -V ORCJO_UNATTEND -o "$out" "$u")
	rm -rf "$u"
}

# unstick: call it again and again while Setup runs. Setup has a Cancel button, which has the focus:
# when Setup is up before the last key press for the ISO's prompt, Enter presses it, and Setup waits at
# "Are you sure you want to quit?" for ever. It then writes nothing. "No" has the focus, so after three
# minutes without writes this presses Enter.
stall_base=-1 stall_since=$SECONDS
unstick() {
	local now; now=$(vm_written 2>/dev/null) || return 0
	[[ $now =~ ^[0-9]+$ ]] || return 0
	if ((stall_base < 0 || now < stall_base || now - stall_base >= 1048576)); then
		stall_base=$now stall_since=$SECONDS
	elif ((SECONDS - stall_since >= 180)); then
		log "Windows Setup writes nothing any more: it may be asking whether to quit. Pressing Enter"
		press_enter >/dev/null 2>&1 || true
		stall_since=$SECONDS
	fi
}

# wait_for_setup: Setup and setup.ps1 (15-30 min). SSH comes up partway through setup.ps1, which
# writes its marker last.
wait_for_setup() {
	log "installing Windows unattended (15-30 min)"
	local deadline=$((SECONDS + 3600))
	until ssh_ok; do ((SECONDS < deadline)) || die "no SSH within 3600 s"; unstick; sleep 15; done
	deadline=$((SECONDS + 900))
	until vm_ssh 'if (Test-Path C:\orcjo-setup.done) { exit 0 } else { exit 1 }' 2>/dev/null; do
		if ((SECONDS >= deadline)); then vm_ssh 'Get-Content C:\orcjo-setup.log -Tail 40' >&2 || true; die "setup.ps1 didn't finish"; fi
		sleep 10
	done
	log "Windows installed"
}

# tool_list NAME: the file of a list in TOOLS, one of ours by its name or your own by its path.
tool_list() {
	if [[ $1 == */* ]]; then echo "$1"; else echo "$here/tools/$1.ini"; fi
}
# check_tools: before anything is built. (tools.ps1 checks what is in the lists before it installs any.)
check_tools() {
	local list
	for list in "${tool_lists[@]}"; do
		[[ -f $(tool_list "$list") ]] || die "no tool list $list (TOOLS): $(tool_list "$list") is no file"
	done
	((${#tool_lists[@]} <= 9)) || die "at most 9 tool lists (TOOLS)"
	[[ -z $PROVISION || -f $PROVISION ]] || die "no script $PROVISION (PROVISION)"
}

# stage NAME: a stage of build.ps1, as in a build of OrcJo's own. It prints the end of its log; all of
# it is in C:\orcjo-build\NAME.log.
stage() { vm_ssh "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\\orcjo-build\\orcjo-build.ps1 $1"; }

cmd_provision() {
	local files list n=0
	check_tools
	files=$(mktemp -d)
	cp "$here/build.ps1" "$files/orcjo-build.ps1"
	cp "$here/provision.ps1" "$files/orcjo-provision.ps1"
	cp "$here/bootstrap.ps1" "$files/orcjo-bootstrap.ps1"
	cp "$here/install-orcjo.ps1" "$files/orcjo-install.ps1"
	cp "$here/tools.ps1" "$files/orcjo-tools.ps1"
	for list in "${tool_lists[@]}"; do cp "$(tool_list "$list")" "$files/orcjo-tools-$((++n)).ini"; done
	[[ -z $PROVISION ]] || cp "$PROVISION" "$files/orcjo-extra.ps1"
	wait_for_ssh 600
	# The lists of an earlier try may be others.
	vm_ssh 'New-Item -ItemType Directory -Force -Path C:\orcjo-build | Out-Null; Remove-Item -Force C:\orcjo-build\orcjo-*'
	vm_scp "$files"/* 'C:/orcjo-build/'
	rm -rf "$files"
	log "installing Git, Node.js and forgejo-runner"
	stage provision
	if ((n > 0)); then log "installing the tools: ${tool_lists[*]}"; stage tools; fi
	if [[ -n $PROVISION ]]; then log "running $PROVISION"; stage extra; fi
	stage install
	reboot_vm
	local deadline=$((SECONDS + 300))
	until stage check 2>/dev/null; do
		((SECONDS < deadline)) || die "bootstrap task didn't start at logon"; sleep 10
	done
	log "provisioned; the mailbox task is waiting in the interactive session"
}

# settle: wait until Windows has done its one-off work after the installation (component servicing,
# Defender's first scan). What the template hasn't finished, every job's VM would do again. Some of
# it starts eight minutes after boot, so quiet counts only after fifteen.
settle() {
	log "waiting for Windows to settle (15 min or more)"
	local deadline=$((SECONDS + 3600))
	# In a subshell: vm_ssh ends the script if the VM's address can't be read, and once is no reason.
	until (vm_ssh '
		function Busy { (Get-Process TiWorker, MsMpEng, mscorsvw -ErrorAction SilentlyContinue | Measure-Object CPU -Sum).Sum }
		$up = (Get-Counter "\System\System Up Time").CounterSamples[0].CookedValue
		$a = Busy; Start-Sleep 60; $used = (Busy) - $a
		if ($up -ge 900 -and $used -ge 0 -and $used -lt 5) { exit 0 } else { exit 1 }') 2>/dev/null; do
		((SECONDS < deadline)) || die "Windows didn't settle"
		sleep 15
	done
	log "settled"
}

# generalize: start sysprep, which powers the VM off when it is done. Every VM made from the template
# then boots into Windows' specialize and OOBE passes with sysprep.xml: a SID and computer name of
# its own, no OOBE screens, and Administrator's automatic logon, where the mailbox task starts.
# The caller then waits for the VM to stop (generalize_failed if it doesn't).
generalize() {
	local tmp xml password
	password=$(<"$state/admin-password")
	xml=$(<"$here/sysprep.xml.in"); xml=${xml//@ADMIN_PASSWORD@/$password}
	tmp=$(mktemp -d); (umask 077 && printf '%s\n' "$xml" >"$tmp/unattend.xml")
	# Windows reads it from there in the passes after sysprep; /mode:vm takes no /unattend.
	vm_scp "$tmp/unattend.xml" 'C:/Windows/Panther/unattend.xml'
	rm -rf "$tmp"
	# Nothing of the build and of this VM's own boots may be left for the jobs' VMs.
	# (PowerShell's exit status is 1 after an error, even one it was told to ignore.)
	# winget registers its source for the user who runs it, which is Administrator here, and sysprep
	# refuses a Windows that has a package only one user has.
	vm_ssh 'Get-AppxPackage -AllUsers Microsoft.Winget.Source* | Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
		Remove-Item -Force -ErrorAction SilentlyContinue C:\orcjo\bootstrap.log, C:\Windows\System32\Sysprep\Panther\setuperr.log, C:\orcjo-setup.log; Remove-Item -Recurse -Force -ErrorAction SilentlyContinue C:\orcjo-build; exit 0'
	log "sysprep"
	# /mode:vm: the VMs run on the same virtual hardware, so Windows needn't detect it again.
	# It runs inside the SSH session: Windows' sshd ends what a session started when the session
	# ends. The power-off cuts the connection; a failure returns.
	vm_ssh 'Start-Process -Wait -FilePath C:\Windows\System32\Sysprep\sysprep.exe -ArgumentList "/generalize", "/oobe", "/mode:vm", "/shutdown", "/quiet"' 2>/dev/null || true
}
generalize_failed() {
	vm_ssh 'Get-Content -Tail 40 C:\Windows\System32\Sysprep\Panther\setuperr.log' >&2 || true
	die "sysprep didn't power the VM off"
}
