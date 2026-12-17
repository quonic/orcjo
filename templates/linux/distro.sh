# shellcheck shell=bash disable=SC2034
# Which cloud image a distro's template starts from. Sourced by the remote-*.sh scripts.
# fetch_image DISTRO FILE  -> downloads the image to FILE (kept if it is there already), verified.
DISTROS="ubuntu-24.04 ubuntu-26.04 ubuntu-26.10 fedora-45 arch"
fetch_image() {
	local url sum base
	case $1 in
	ubuntu-24.04) base=noble ;;
	ubuntu-26.04) base=resolute ;;
	ubuntu-26.10) base=stonking ;;
	esac
	case $1 in
	ubuntu-*)
		url=https://cloud-images.ubuntu.com/$base/current/$base-server-cloudimg-amd64.img
		sum=$(curl -fsSL "${url%/*}/SHA256SUMS" | awk -v f="*${url##*/}" '$2 == f {print $1}') ;;
	fedora-45)
		# Downloads come from any of Fedora's mirrors, so the checksum is pinned. It is from the
		# release's CHECKSUM file, whose signature was checked with the Fedora 45 key.
		url=https://download.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/x86_64/images/Fedora-Cloud-Base-Generic-45-1.4.x86_64.qcow2
		sum=50bdc5e70f6a24f540932d15411c1c6ae9fcfa40fb990d876d83c5cc823b2ad0 ;;
	arch)
		url=https://geo.mirror.pkgbuild.com/images/latest/Arch-Linux-x86_64-cloudimg.qcow2
		sum=$(curl -fsSL "$url.SHA256" | awk '{print $1}') ;;
	*) echo "unknown distro: $1 (one of: $DISTROS)" >&2; return 1 ;;
	esac
	[[ $sum =~ ^[0-9a-f]{64}$ ]] || { echo "no checksum for $url" >&2; return 1; }
	echo "$sum  $2" | sha256sum -c --status 2>/dev/null || curl -fsSL --retry 3 -o "$2" "$url"
	echo "$sum  $2" | sha256sum -c --status || { echo "checksum mismatch: $url" >&2; return 1; }
	echo "${url##*/} $sum"
}

# Run in the guest by both builds. CHECK fails if the cloud-config did not finish its work; WHY
# prints what went wrong in it.
CHECK='test -f /etc/orcjo/template-ready && systemctl is-enabled orcjo-bootstrap.service &&
	{ for t in bzip2 curl file git hostname jq node podman python3 rsync ssh tar unzip wget xz zstd; do
		command -v $t >/dev/null || { echo "missing: $t"; exit 1; }; done; } &&
	test -f /var/lib/systemd/linger/runner && grep -q ^runner: /etc/subuid &&
	systemctl --global is-enabled podman.socket &&
	/usr/local/bin/forgejo-runner --version && git --version && jq --version && . /etc/os-release && echo "$PRETTY_NAME" && df -h / | tail -1'
RESET='cloud-init clean --logs --machine-id --seed && rm -f /etc/ssh/ssh_host_* &&
	{ apt-get clean; dnf clean all; rm -rf /var/cache/pacman/pkg/*; } >/dev/null 2>&1; sync; fstrim -a'
WHY='grep -iE -B2 "error|fail" /var/log/cloud-init-output.log | tail -30; tail -20 /var/log/cloud-init-output.log'
