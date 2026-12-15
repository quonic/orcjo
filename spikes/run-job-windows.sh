#!/usr/bin/env bash
# Spike: run ONE waiting Forgejo job in a fresh linked clone of the Windows template.
# The VM auto-logs on; its orcjo-bootstrap task waits for the mailbox (C:\orcjo\token, then
# C:\orcjo\job.json), runs `forgejo-runner one-job --handle` in the interactive session and
# powers off. OrcJo only writes two files through the guest agent; it never execs in the guest.
# Usage (repo root): spikes/run-job-windows.sh LABEL [NODE] [TEMPLATE_VMID]
set -euo pipefail
. spikes/lib.sh
LABEL=$1 NODE=${2:-pve3} TPL=${3:-9200}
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

JOB=$(fj GET "admin/actions/runners/jobs?labels=$LABEL" | python3 -I -c '
import sys,json; js=[j for j in (json.load(sys.stdin) or []) if j["status"]=="waiting"]
print(json.dumps(js[0]) if js else "")')
[[ -n "$JOB" ]] || { echo "no waiting job for $LABEL"; exit 1; }
HANDLE=$(jget '["handle"]' <<<"$JOB"); el "job $(jget '["id"]' <<<"$JOB") handle $HANDLE"

R=$(fj POST admin/actions/runners "{\"name\":\"orcjo-spike-${HANDLE:0:8}\",\"description\":\"orcjo spike (windows)\",\"ephemeral\":true}")
RID=$(jget '["id"]' <<<"$R") RUUID=$(jget '["uuid"]' <<<"$R") RTOKEN=$(jget '["token"]' <<<"$R"); unset R
el "ephemeral runner $RID created"

ID=$(pve GET cluster/nextid | tr -d '"')
VMNAME=$(tr -c "a-z0-9-\n" - <<<"orcjo-${LABEL#orcjo-}-$ID")
UPID=$(pve POST "nodes/$NODE/qemu/$TPL/clone" -d newid=$ID -d name=$VMNAME -d full=0 -d pool=orcjo \
	--data-urlencode "description=orcjo handle=$HANDLE runner=$RID")
pve_wait_task "$NODE" "$UPID"; el "linked clone $ID"
pve PUT "nodes/$NODE/qemu/$ID/config" --data-urlencode "tags=orcjo;job;windows" >/dev/null
UPID=$(pve POST "nodes/$NODE/qemu/$ID/status/start"); pve_wait_task "$NODE" "$UPID"; el "started"
until pve POST "nodes/$NODE/qemu/$ID/agent/ping" >/dev/null 2>&1; do
	((SECONDS - t0 < 900)) || { echo "agent never came up" >&2; exit 1; }; sleep 2
done; el "guest agent up"

pve POST "nodes/$NODE/qemu/$ID/agent/file-write" --data-urlencode 'file=C:\orcjo\token' --data-urlencode "content=$RTOKEN" >/dev/null; unset RTOKEN
JOBJSON=$(python3 -I -c 'import json,sys;print(json.dumps(dict(zip(("url","uuid","label","handle"),sys.argv[1:]))))' "${FORGEJO_URL%/}" "$RUUID" "$LABEL" "$HANDLE")
pve POST "nodes/$NODE/qemu/$ID/agent/file-write" --data-urlencode 'file=C:\orcjo\job.json' --data-urlencode "content=$JOBJSON" >/dev/null
el "mailbox delivered (token, job.json)"

while [[ $(pve GET "nodes/$NODE/qemu/$ID/status/current" | jget '["status"]') == running ]]; do
	((SECONDS - t0 < 3600)) || { echo "job timeout" >&2; exit 1; }; sleep 5
done; el "guest powered off (job finished)"
RUN=$(jget '["run_id"]' <<<"$JOB") JID=$(jget '["id"]' <<<"$JOB")
fj GET "repos/quonic/orcjo-test/actions/jobs/$JID/logs" | grep -vE '^\s*$' | tail -40 || true
