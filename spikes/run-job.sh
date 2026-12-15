#!/usr/bin/env bash
# Spike: run ONE waiting Forgejo job in a fresh linked clone on Proxmox, by hand, the way OrcJo will.
# Usage (repo root): spikes/run-job.sh LABEL [NODE] [TEMPLATE_VMID]
#   e.g. spikes/run-job.sh orcjo-ubuntu-24.04 pve1 9100
set -euo pipefail
. spikes/lib.sh
LABEL=$1 NODE=${2:-pve1} TPL=${3:-9100}
t0=$SECONDS; el(){ printf '[%4ds] %s\n' $((SECONDS - t0)) "$*"; }
cleanup() {
	set +e
	if [[ -n "${ID:-}" ]]; then
		pve POST "nodes/$NODE/qemu/$ID/status/stop" >/dev/null 2>&1; sleep 3
		UPID=$(pve DELETE "nodes/$NODE/qemu/$ID?purge=1&destroy-unreferenced-disks=1") && pve_wait_task "$NODE" "$UPID" && el "VM $ID destroyed"
	fi
	if [[ -n "${RID:-}" ]]; then
		if fj GET "admin/actions/runners/$RID" >/dev/null 2>&1; then
			fj DELETE "admin/actions/runners/$RID" >/dev/null && el "runner $RID deleted by us"
		else el "runner $RID already removed by Forgejo"; fi
	fi
}
trap cleanup EXIT

# 1. Find a waiting job for our label.
JOB=$(fj GET "admin/actions/runners/jobs?labels=$LABEL" | python3 -I -c '
import sys,json; js=[j for j in (json.load(sys.stdin) or []) if j["status"]=="waiting"]
print(json.dumps(js[0]) if js else "")')
[[ -n "$JOB" ]] || { echo "no waiting job for $LABEL"; exit 1; }
HANDLE=$(jget '["handle"]' <<<"$JOB"); el "job $(jget '["id"]' <<<"$JOB") handle $HANDLE runs_on $(jget '["runs_on"]' <<<"$JOB")"

# 2. Ephemeral runner (global scope).
R=$(fj POST admin/actions/runners "{\"name\":\"orcjo-spike-${HANDLE:0:8}\",\"description\":\"orcjo spike\",\"ephemeral\":true}")
RID=$(jget '["id"]' <<<"$R") RUUID=$(jget '["uuid"]' <<<"$R") RTOKEN=$(jget '["token"]' <<<"$R"); unset R
el "ephemeral runner $RID created"

# 3. Linked clone + boot.
ID=$(pve GET cluster/nextid | tr -d '"')
VMNAME=$(tr -c "a-z0-9-\n" - <<<"orcjo-${LABEL#orcjo-}-$ID")   # VM name becomes the hostname: no dots
UPID=$(pve POST "nodes/$NODE/qemu/$TPL/clone" -d newid=$ID -d name=$VMNAME -d full=0 -d pool=orcjo \
	--data-urlencode "description=orcjo handle=$HANDLE runner=$RID")
pve_wait_task "$NODE" "$UPID"; el "linked clone $ID"
pve PUT "nodes/$NODE/qemu/$ID/config" --data-urlencode "tags=orcjo;job" >/dev/null
UPID=$(pve POST "nodes/$NODE/qemu/$ID/status/start"); pve_wait_task "$NODE" "$UPID"; el "started"
until pve POST "nodes/$NODE/qemu/$ID/agent/ping" >/dev/null 2>&1; do
	((SECONDS - t0 < 600)) || { echo "agent never came up" >&2; exit 1; }; sleep 2
done; el "guest agent up"

# 4. Deliver token, start one-job detached; the guest powers off when the job ends.
gx() { local a=(); for x in "$@"; do a+=(--data-urlencode "command=$x"); done; pve POST "nodes/$NODE/qemu/$ID/agent/exec" "${a[@]}" >/dev/null; }
gx install -d -o runner -g runner -m 0700 /run/orcjo; sleep 1
pve POST "nodes/$NODE/qemu/$ID/agent/file-write" -d file=/run/orcjo/token --data-urlencode "content=$RTOKEN" >/dev/null; unset RTOKEN
gx sh -c 'chown runner:runner /run/orcjo/token && chmod 0600 /run/orcjo/token'; sleep 1
el "token delivered"
gx systemd-run --unit=orcjo-job --collect --property=StandardOutput=journal sh -c \
	"runuser -u runner -- /usr/local/bin/forgejo-runner one-job --url '${FORGEJO_URL%/}' --uuid '$RUUID' \
	--token-url file:/run/orcjo/token --label '$LABEL:host' --handle '$HANDLE' --wait; echo orcjo-exit=\$?; systemctl poweroff"
el "one-job started"

# 5. Wait for the guest to power off (job done), max 15 min.
while [[ $(pve GET "nodes/$NODE/qemu/$ID/status/current" | jget '["status"]') == running ]]; do
	((SECONDS - t0 < 900)) || { echo "job timeout" >&2; exit 1; }; sleep 3
done; el "guest powered off (job finished)"
RUN=$(jget '["run_id"]' <<<"$JOB")
fj GET "repos/quonic/orcjo-test/actions/runs/$RUN" | python3 -I -c 'import sys,json;d=json.load(sys.stdin);print("run status:",d.get("status"),"conclusion:",d.get("conclusion"))' || true
