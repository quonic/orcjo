package orcjo

// What OrcJo builds templates from: the distros it knows, where their images come from, and the
// files and commands of a build. The scripts in templates/linux and images/ build the same
// templates from a terminal, with the same files: cloud-config.yml, Containerfile and
// orcjo-bootstrap are those files, and the commands below are distro.sh's CHECK, RESET and WHY.
// Keep the two in step.

import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strings"

Distro :: struct {
	name:      string, // a definition's `base`
	image:     string, // the address of its cloud image, for VMs
	sums:      string, // where the image's SHA-256 is published, or
	sum:       string, // the SHA-256 itself, if the address always serves the same image
	container: string, // its base image, for containers
	// A Windows base is installed from an ISO that is on the provider already (windows_builds.odin).
	windows:   bool,
	iso:       string, // the ISO's file name, unless the definition gives one
	edition:   string, // the image in the ISO that is installed
}

@(rodata)
distros := [?]Distro {
	{name = "ubuntu-24.04", image = "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img", sums = "https://cloud-images.ubuntu.com/noble/current/SHA256SUMS", container = "docker.io/library/ubuntu:24.04"},
	{name = "ubuntu-26.04", image = "https://cloud-images.ubuntu.com/resolute/current/resolute-server-cloudimg-amd64.img", sums = "https://cloud-images.ubuntu.com/resolute/current/SHA256SUMS", container = "docker.io/library/ubuntu:26.04"},
	{name = "ubuntu-26.10", image = "https://cloud-images.ubuntu.com/stonking/current/stonking-server-cloudimg-amd64.img", sums = "https://cloud-images.ubuntu.com/stonking/current/SHA256SUMS", container = "docker.io/library/ubuntu:26.10"},
	// Downloads come from any of Fedora's mirrors, so the checksum is pinned. It is from the
	// release's CHECKSUM file, whose signature was checked with the Fedora 45 key.
	{
		name = "fedora-45",
		image = "https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2",
		sum = "50bdc5e70f6a24f540932d15411c1c6ae9fcfa40fb990d876d83c5cc823b2ad0",
		container = "registry.fedoraproject.org/fedora:45",
	},
	{name = "arch", image = "https://geo.mirror.pkgbuild.com/images/latest/Arch-Linux-x86_64-cloudimg.qcow2", sums = "https://geo.mirror.pkgbuild.com/images/latest/Arch-Linux-x86_64-cloudimg.qcow2.SHA256", container = "docker.io/library/archlinux:latest"},
	// Standard, with the Desktop Experience: jobs run in an interactive session.
	{name = "windows-2025", windows = true, iso = "orcjo-windows-server-2025-eval.iso", edition = "Windows Server 2025 SERVERSTANDARD"},
}

distro_by_name :: proc(name: string) -> (^Distro, bool) {
	for &d in distros {
		if d.name == name {
			return &d, true
		}
	}
	return nil, false
}

distro_names :: proc() -> []string {
	out := make([]string, len(distros), context.temp_allocator)
	for d, i in distros {
		out[i] = d.name
	}
	return out
}

// distro_checksum returns the SHA-256 of the distro's cloud image as it is published now.
distro_checksum :: proc(d: ^Distro, transport: proc(req: Http_Request) -> (Http_Response, string)) -> (sum: string, err: string) {
	if d.sum != "" {
		return d.sum, ""
	}
	resp, herr := transport({method = "GET", url = d.sums, timeout = 30})
	if herr != "" {
		return "", herr
	}
	if resp.status != 200 {
		return "", fmt.tprintf("GET %s: HTTP %d", d.sums, resp.status)
	}
	if sum = checksum_of(string(resp.body), d.image[strings.last_index_byte(d.image, '/') + 1:]); sum == "" {
		return "", fmt.tprintf("%s has no SHA-256 for the image", d.sums)
	}
	return sum, ""
}

// Image_Download: where a download's pieces go (distro_download).
@(private = "file")
Image_Download :: struct {
	file:   ^os.File,
	sum:    hash.Context,
	size:   i64,
	failed: bool, // a piece could not be written
	b:      ^Build,
}

DOWNLOAD_TIMEOUT :: 30 * 60 // seconds

// distro_download fetches the distro's cloud image into a file, and compares it with sum, its
// SHA-256 as distro_checksum gave it. For a provider whose host can't fetch it itself. The file
// is the caller's to remove, also after an error.
distro_download :: proc(d: ^Distro, sum, path: string, transport: proc(req: Http_Request) -> (Http_Response, string), b: ^Build) -> (size: i64, err: string) {
	return file_download(d.image, sum, path, transport, b)
}

// file_download fetches a file whose SHA-256 is known, and compares.
file_download :: proc(url, sum, path: string, transport: proc(req: Http_Request) -> (Http_Response, string), b: ^Build) -> (size: i64, err: string) {
	f, oerr := os.open(path, {.Write, .Create, .Trunc}, {.Read_User, .Write_User})
	if oerr != nil {
		return 0, fmt.tprintf("%s: %v", path, oerr)
	}
	dl := Image_Download{file = f, b = b}
	hash.init(&dl.sum, .SHA256)
	piece :: proc(data: []u8, user: rawptr) {
		dl := (^Image_Download)(user)
		if dl.failed {
			return
		}
		if n, werr := os.write(dl.file, data); werr != nil || n != len(data) {
			dl.failed = true
			return
		}
		hash.update(&dl.sum, data)
		dl.size += i64(len(data))
	}
	stop :: proc(user: rawptr) -> bool {
		dl := (^Image_Download)(user)
		return dl.failed || build_stopped(dl.b)
	}
	resp, herr := transport({method = "GET", url = url, timeout = DOWNLOAD_TIMEOUT, follow = true, stream = piece, abort = stop, user = &dl})
	// A transport that does not stream (the tests') gives the answer as a whole.
	if herr == "" && len(resp.body) > 0 {
		piece(resp.body, &dl)
	}
	digest: [32]u8
	hash.final(&dl.sum, digest[:])
	cerr := os.close(f)
	switch {
	case build_stopped(b):
		return 0, BUILD_STOPPED
	case dl.failed || cerr != nil:
		return 0, fmt.tprintf("writing %s failed: is there room for the image?", path)
	case herr != "":
		return 0, herr
	case resp.status != 200:
		return 0, fmt.tprintf("GET %s: HTTP %d", url, resp.status)
	}
	got_hex, _ := hex.encode(digest[:], context.temp_allocator)
	if got := string(got_hex); got != sum {
		return 0, fmt.tprintf("the file from %s is not the one expected (SHA-256 %s, not %s)", url, got, sum)
	}
	return dl.size, ""
}

// checksum_of finds a file's checksum in a list as sha256sum writes it ("<hex>  <name>", or
// "<hex> *<name>"), or "" if it is not there.
checksum_of :: proc(list, file: string) -> string {
	for line in strings.split_lines(list, context.temp_allocator) {
		fields := strings.fields(line, context.temp_allocator)
		if len(fields) != 2 || strings.trim_prefix(fields[1], "*") != file || len(fields[0]) != 64 {
			continue
		}
		for ch in fields[0] {
			switch ch {
			case '0' ..= '9', 'a' ..= 'f':
			case:
				return ""
			}
		}
		return fields[0]
	}
	return ""
}

// ---- a build's files ----

BUILD_CLOUD_CONFIG :: #load("../templates/linux/cloud-config.yml")
BUILD_CONTAINERFILE :: #load("../images/Containerfile")
BUILD_BOOTSTRAP :: #load("../images/orcjo-bootstrap")

// A Windows build's files: templates/windows, which the scripts there use too.
BUILD_WIN_AUTOUNATTEND :: #load("../templates/windows/autounattend.xml.in", string)
BUILD_WIN_SYSPREP :: #load("../templates/windows/sysprep.xml.in", string)
BUILD_WIN_SETUP :: #load("../templates/windows/setup.ps1")
BUILD_WIN_STAGES :: #load("../templates/windows/build.ps1")
BUILD_WIN_PROVISION :: #load("../templates/windows/provision.ps1")
BUILD_WIN_TOOLS :: #load("../templates/windows/tools.ps1")
BUILD_WIN_BOOTSTRAP :: #load("../templates/windows/bootstrap.ps1")
BUILD_WIN_INSTALL :: #load("../templates/windows/install-orcjo.ps1")

// The virtio-win drivers and guest agent for Windows. The archive publishes no checksum for the
// ISO; this is the SHA-256 of the file as first downloaded (2026-11-06).
VIRTIO_ISO :: "orcjo-virtio-win-0.1.302.iso"
VIRTIO_URL :: "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win-0.1.302.iso"
VIRTIO_SHA256 :: "303f7ae40dad495d6ae474fdc571df58958a4dbc5c37a522d80f9a203867949d"

// ---- commands run in a VM that is being built (sh -c) ----

// Fails if the cloud-config did not do its work.
GUEST_CHECK :: `test -f /etc/orcjo/template-ready && systemctl is-enabled orcjo-bootstrap.service &&
	{ for t in bzip2 curl file git hostname jq node podman python3 rsync ssh tar unzip wget xz zstd; do
		command -v $t >/dev/null || { echo "missing: $t"; exit 1; }; done; } &&
	test -f /var/lib/systemd/linger/runner && grep -q ^runner: /etc/subuid &&
	systemctl --global is-enabled podman.socket &&
	/usr/local/bin/forgejo-runner --version && git --version && jq --version && . /etc/os-release && echo "$PRETTY_NAME" && df -h / | tail -1`

// Makes the VM a template: its clones start as new machines.
GUEST_RESET :: `cloud-init clean --logs --machine-id --seed && rm -f /etc/ssh/ssh_host_* &&
	{ apt-get clean; dnf clean all; rm -rf /var/cache/pacman/pkg/*; } >/dev/null 2>&1; sync; fstrim -a`

// What went wrong in the cloud-config. A command's output must stay small (see pve_guest_run).
GUEST_WHY :: `grep -iE -B2 "error|fail" /var/log/cloud-init-output.log | tail -30; tail -20 /var/log/cloud-init-output.log`

GUEST_READY :: `test -f /etc/orcjo/template-ready`

// 2 is "done, with warnings" from the distro's or the host's side of cloud-init; GUEST_CHECK
// covers OrcJo's side.
GUEST_CLOUD_INIT :: `cloud-init status --wait --long`
