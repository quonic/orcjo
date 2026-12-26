# shellcheck shell=bash
# Shared helpers for the spikes and for templates/windows/build-proxmox.sh. Source from the repo root:
# `. spikes/lib.sh`. Settings, from the environment or the file .env (which wins):
#   PROXMOX_URL=https://pve1.example.com:8006   a node, by the name in its certificate
#   PROXMOX_IP=                                 that node's address, if its name does not resolve here
#   PROXMOX_TOKEN_ID= PROXMOX_TOKEN_SECRET=     an API token
#   FORGEJO_URL= FORGEJO_TOKEN=                 only for the spikes that run a job
if [[ -f .env ]]; then set -a; . ./.env; set +a; fi
for v in PROXMOX_URL PROXMOX_TOKEN_ID PROXMOX_TOKEN_SECRET; do
	[[ -n ${!v:-} ]] || { echo "set $v in the environment or in .env (see spikes/lib.sh)" >&2; exit 1; }
done
PVE="${PROXMOX_URL%/}/api2/json"
PVE_OPTS=()
if [[ -n ${PROXMOX_IP:-} ]]; then
	PVE_AT=${PROXMOX_URL#https://}; PVE_AT=${PVE_AT%%/*}
	[[ $PVE_AT == *:* ]] || PVE_AT+=:443
	PVE_OPTS=(--resolve "$PVE_AT:$PROXMOX_IP")
fi
FJ="${FORGEJO_URL:-}"; FJ="${FJ%/}/api/v1"

# pve METHOD PATH [curl args...]  -> prints .data as JSON (TLS verified; name pinned to the IP)
pve() {
	set -o pipefail
	local m=$1 p=$2; shift 2
	curl -sS -m 60 --fail-with-body "${PVE_OPTS[@]}" -X "$m" \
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
