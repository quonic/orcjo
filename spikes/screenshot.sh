#!/usr/bin/env bash
# Screenshot a PVE VM's display (QEMU monitor screendump over SSH to the node) as PNG.
# Usage: spikes/screenshot.sh NODE_IP VMID OUT.png
set -euo pipefail
ip=$1 id=$2 out=$3 tmp=$(mktemp)
ssh -o BatchMode=yes "root@$ip" "echo 'screendump /tmp/orcjo-shot-$id.ppm' | qm monitor $id >/dev/null 2>&1; cat /tmp/orcjo-shot-$id.ppm; rm -f /tmp/orcjo-shot-$id.ppm" 2>/dev/null >"$tmp"
python3 -I - "$tmp" "$out" <<'PY'
import sys,zlib,struct
d=open(sys.argv[1],'rb').read(); parts=d.split(b'\n',3); w,h=map(int,parts[1].split()); px=parts[3]
raw=b''.join(b'\x00'+px[y*w*3:(y+1)*w*3] for y in range(h))
ch=lambda t,b: struct.pack('>I',len(b))+t+b+struct.pack('>I',zlib.crc32(t+b)&0xffffffff)
open(sys.argv[2],'wb').write(b'\x89PNG\r\n\x1a\n'+ch(b'IHDR',struct.pack('>IIBBBBB',w,h,8,2,0,0,0))+ch(b'IDAT',zlib.compress(raw,6))+ch(b'IEND',b''))
PY
rm -f "$tmp"
