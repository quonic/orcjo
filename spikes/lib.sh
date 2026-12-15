# Shared helpers for OrcJo spikes. Source from the repo root: `. spikes/lib.sh`
# Needs .env with PROXMOX_URL, PROXMOX_TOKEN_ID, PROXMOX_TOKEN_SECRET, FORGEJO_URL, FORGEJO_TOKEN.
set -a; . ./.env; set +a
PVE_HOST=pve1.spyingwind.com
PVE_IP=$(sed -E 's#https?://([^:/]+).*#\1#' <<<"$PROXMOX_URL")
PVE="https://$PVE_HOST:8006/api2/json"
FJ="${FORGEJO_URL%/}/api/v1"

# pve METHOD PATH [curl args...]  -> prints .data as JSON (TLS verified; name pinned to the IP)
pve() {
	set -o pipefail
	local m=$1 p=$2; shift 2
	curl -sS -m 60 --fail-with-body --resolve "$PVE_HOST:8006:$PVE_IP" -X "$m" \
		-H "Authorization: PVEAPIToken=${PROXMOX_TOKEN_ID}=${PROXMOX_TOKEN_SECRET}" "$PVE/$p" "$@" |
		python3 -I -c 'import sys,json; print(json.dumps(json.load(sys.stdin).get("data")))'
}
# fj METHOD PATH [json-body]
fj() {
	set -o pipefail
	local m=$1 p=$2 body=${3:-}
	if [[ -n "$body" ]]; then
		curl -sS -m 30 --fail-with-body -X "$m" -H "Authorization: token $FORGEJO_TOKEN" \
			-H 'Content-Type: application/json' --data-binary "$body" "$FJ/$p"
	else
		curl -sS -m 30 --fail-with-body -X "$m" -H "Authorization: token $FORGEJO_TOKEN" "$FJ/$p"
	fi
}
# pve_wait_task NODE UPID  -> waits for a PVE task, fails if exitstatus != OK
pve_wait_task() {
	local node=$1 upid=$2 st
	upid=${upid//\"/}
	for _ in $(seq 1 300); do
		st=$(pve GET "nodes/$node/tasks/$(python3 -I -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$upid")/status")
		if grep -q '"status": "stopped"' <<<"$st"; then
			grep -q '"exitstatus": "OK"' <<<"$st" && return 0
			echo "task failed: $st" >&2; return 1
		fi
		sleep 1
	done
	echo "task timeout: $upid" >&2; return 1
}
jget() { python3 -I -c "import sys,json; d=json.load(sys.stdin); print(eval('d'+sys.argv[1]))" "$1"; }
