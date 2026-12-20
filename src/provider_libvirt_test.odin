package orcjo

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

// A fake virsh: answers with lv_reply in order, and keeps the commands and their stdin.
Lv_Reply :: struct {
	out, errors: string,
	code:        int,
}
@(private = "file", thread_local)
lv_replies: []Lv_Reply
@(private = "file", thread_local)
lv_seen: [dynamic]string // "args | stdin"

@(private = "file")
lv_fake :: proc(command: []string, stdin: string, timeout: int) -> (stdout, stderr: string, code: int, err: string) {
	line := strings.join(command, " ", context.temp_allocator)
	_, _, args := strings.partition(line, "libvirt-sock ")
	append(&lv_seen, fmt.tprintf("%s | %s", args, stdin))
	if len(lv_replies) == 0 {
		return "", "", 0, "no more replies"
	}
	r := lv_replies[0]
	lv_replies = lv_replies[1:]
	return r.out, r.errors, r.code, ""
}

@(private = "file")
lv_test_provider :: proc(replies: ..Lv_Reply) -> Provider {
	lv := new(Libvirt, context.temp_allocator)
	lv^ = Libvirt{socket = {local = "/libvirt-sock"}, mode = "session", storage_pool = "pool1", run = lv_fake}
	lv_replies = make([]Lv_Reply, len(replies), context.temp_allocator)
	copy(lv_replies, replies)
	lv_seen = make([dynamic]string, context.temp_allocator)
	return Provider{name = "ama", type = &libvirt_provider, data = lv}
}

// Shortened from `virsh dumpxml --inactive` of libvirt 12.6.
LV_TEST_TEMPLATE :: `<domain type='kvm'>
  <name>tpl</name>
  <uuid>c2271b6b-dc1a-4b5d-b25a-217a0e8a4af7</uuid>
  <title>one &lt;line&gt;</title>
  <description>two
  lines</description>
  <metadata>
    <other:x xmlns:other="urn:other">
      <other:metadata>y</other:metadata>
    </other:x>
  </metadata>
  <memory unit='KiB'>4194304</memory>
  <sysinfo type='smbios'>
    <system>
      <entry name='serial'>ds=nocloud;h=ORCJO_ID;i=ORCJO_ID</entry>
    </system>
  </sysinfo>
  <devices>
    <disk type='file' device='disk'>
      <driver name='qemu' type='raw' discard='unmap'/>
      <source file='/images/a&amp;b.img'/>
      <target dev='vda' bus='virtio'/>
    </disk>
    <disk type='file' device='cdrom'>
      <driver name='qemu' type='raw'/>
      <source file='/images/tools.iso'/>
    </disk>
    <interface type='user'>
      <mac address='52:54:00:80:0d:2a'/>
      <backend type='passt'/>
    </interface>
  </devices>
</domain>
`

@(test)
test_libvirt_clone :: proc(t: ^testing.T) {
	req := Create_Request{template = {id = "tpl"}, id = "orcjo-x-1", tags = "orcjo-job;p-x;rp-a/b", description = "job <1> & \x01co"}
	domain, volume, err := lv_clone(LV_TEST_TEMPLATE, "pool1", req)
	testing.expect_value(t, err, "")
	testing.expect_value(t, domain, `<domain type='kvm'>
  <name>orcjo-x-1</name>
  <description>job &lt;1&gt; &amp; co</description>
  <metadata>
    <orcjo:tags xmlns:orcjo="urn:orcjo:tags">orcjo-job;p-x;rp-a/b</orcjo:tags>
  </metadata>
  <memory unit='KiB'>4194304</memory>
  <sysinfo type='smbios'>
    <system>
      <entry name='serial'>ds=nocloud;h=orcjo-x-1;i=orcjo-x-1</entry>
    </system>
  </sysinfo>
  <devices>
    <disk type='volume' device='disk'>
      <driver name='qemu' type='qcow2' discard='unmap'/>
      <source pool='pool1' volume='orcjo-x-1.qcow2'/>
      <target dev='vda' bus='virtio'/>
    </disk>
    <disk type='file' device='cdrom'>
      <driver name='qemu' type='raw'/>
      <source file='/images/tools.iso'/>
    </disk>
    <interface type='user'>
      <backend type='passt'/>
    </interface>
  </devices>
</domain>
`)
	testing.expect_value(t, volume, `<volume>
  <name>orcjo-x-1.qcow2</name>
  <target><format type='qcow2'/></target>
  <backingStore><path>/images/a&amp;b.img</path><format type='raw'/></backingStore>
</volume>
`)

	Case :: struct {
		from, to, want: string,
	}
	for c in ([]Case{
		{"device='cdrom'", "device='disk'", "one disk"},
		{"device='disk'", "device='cdrom'", "one disk"},
		{"type='file' device='disk'", "type='block' device='disk'", "must be a file"},
		{"<target dev='vda'", "<backingStore/><target dev='vda'", "backingStore"},
		{"<target dev='vda'", "<tpm model='tpm-crb'/><target dev='vda'", "TPM"},
		{"<memory", "<nvram type='file'>\n<source file='/x'/>\n</nvram>\n<memory", "must be a path"},
	}) {
		from, to := c.from, c.to
		if strings.has_prefix(c.to, "<backingStore/>") {
			to = "<backingStore/>\n      <target dev='vda'"
		}
		xml, _ := strings.replace(LV_TEST_TEMPLATE, from, to, 1, context.temp_allocator)
		_, _, err = lv_clone(xml, "pool1", req)
		testing.expectf(t, strings.contains(err, c.want), "want %q in %q", c.want, err)
	}
}

@(test)
test_libvirt_clone_uefi :: proc(t: ^testing.T) {
	// From `virsh dumpxml --inactive` of a domain defined with <os firmware='efi'> (libvirt 12).
	os := `  <os firmware='efi'>
    <type arch='x86_64' machine='pc-q35-10.2'>hvm</type>
    <loader readonly='yes' type='pflash' format='qcow2'>/usr/share/edk2/ovmf/OVMF_CODE_4M.qcow2</loader>
    <nvram template='/usr/share/edk2/ovmf/OVMF_VARS_4M.qcow2' templateFormat='qcow2' format='qcow2'>/home/orcjo/.config/libvirt/qemu/nvram/tpl_VARS.qcow2</nvram>
    <boot dev='hd'/>
  </os>
  <memory`
	xml, _ := strings.replace(LV_TEST_TEMPLATE, "  <memory", os, 1, context.temp_allocator)
	req := Create_Request{template = {id = "tpl"}, id = "orcjo-x-1", tags = "orcjo-job;p-x"}
	domain, _, err := lv_clone(xml, "pool1", req)
	testing.expect_value(t, err, "")
	testing.expect(t, strings.contains(domain, "\n    <nvram template='/usr/share/edk2/ovmf/OVMF_VARS_4M.qcow2' templateFormat='qcow2' format='qcow2'/>\n    <boot dev='hd'/>\n"), domain)
	testing.expect(t, !strings.contains(domain, "tpl_VARS"), domain)
	testing.expect(t, strings.contains(domain, "OVMF_CODE_4M.qcow2</loader>"), domain)

	// One without a path stays as it is.
	bare, _ := strings.replace(xml, ">/home/orcjo/.config/libvirt/qemu/nvram/tpl_VARS.qcow2</nvram>", "/>", 1, context.temp_allocator)
	domain, _, err = lv_clone(bare, "pool1", req)
	testing.expect(t, err == "" && strings.contains(domain, "format='qcow2'/>\n    <boot"), domain)
}

// lv_test_dump is what `virsh dumpxml` prints for a job VM.
@(private = "file")
lv_test_dump :: proc(uuid, name, attrs, desc, tags: string, started: i64) -> string {
	return fmt.tprintf("<domain type='kvm'%s>\n  <name>%s</name>\n  <uuid>%s</uuid>\n  <description>%s</description>\n  <metadata>\n    <orcjo:tags xmlns:orcjo=\"urn:orcjo:tags\">%s</orcjo:tags>\n    <orcjo-started:started xmlns:orcjo-started=\"urn:orcjo:started\">%d</orcjo-started:started>\n  </metadata>\n  <memory unit='KiB'>4194304</memory>\n  <currentMemory unit='KiB'>1048576</currentMemory>\n  <devices>\n  </devices>\n</domain>\n\n", attrs, name, uuid, desc, tags, started)
}

@(test)
test_libvirt_list :: proc(t: ^testing.T) {
	started := time.time_to_unix(time.now()) - 100
	dumps := strings.concatenate({
		lv_test_dump("u-1", "orcjo-x-1", " id='7'", "urn:orcjo:tags&gt;evil", "orcjo-job;p-x;h-a", started),
		"<domain type='kvm' id='3'>\n  <name>someone else's</name>\n  <uuid>u-2</uuid>\n</domain>\n\n",
		lv_test_dump("u-3", "orcjo-x-3", "", "d", "orcjo-job;p-x;rp-a&amp;b", started),
	}, context.temp_allocator)
	p := lv_test_provider({out = "u-1\nu-2\nu-3\nu-4\n\n"}, {out = dumps, errors = "error: failed to get domain 'u-4'\n", code = 1})
	ms, err := lv_list(&p)
	testing.expect(t, err == "" && !ms[0].template, err)
	// A shut-off domain with a template's tags is a template.
	tpl := lv_machine(lv_test_dump("u-9", "orcjo-fedora-45", "", "d", "orcjo-template;d-fedora-45;b-100", 0), started)
	testing.expect(t, tpl.template && tpl.id == "orcjo-fedora-45" && tpl.status == "stopped")
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(ms), 3) // u-4 went away in between
	testing.expect_value(t, ms[1].tags, "") // not OrcJo's
	testing.expect_value(t, ms[0].mem, 4 << 30)
	testing.expect_value(t, ms[1].mem, 0)
	testing.expect_value(t, ms[0].id, "orcjo-x-1")
	testing.expect_value(t, ms[0].tags, "orcjo-job;p-x;h-a")
	testing.expect(t, ms[0].status == "running" && ms[0].uptime >= 100 && ms[0].uptime < 110)
	testing.expect_value(t, ms[2].tags, "orcjo-job;p-x;rp-a&b")
	testing.expect(t, ms[2].status == "stopped" && ms[2].uptime == 0)
	testing.expect_value(t, lv_seen[1], "dumpxml u-1; dumpxml u-2; dumpxml u-3; dumpxml u-4;  | ")

	// A domain that can't be read must not look like one that is gone.
	p = lv_test_provider({out = "u-1\n"}, {errors = "error: Disconnected from qemu:///session due to end of file\n", code = 1})
	_, err = lv_list(&p)
	testing.expect(t, strings.contains(err, "reading domain u-1: Disconnected"), err)
	p = lv_test_provider({errors = "error: failed to connect to the hypervisor\nerror: Connection refused\n", code = 1})
	_, err = lv_list(&p)
	testing.expect_value(t, err, "libvirt: virsh list: failed to connect to the hypervisor; Connection refused")
	p = lv_test_provider({out = "\n"})
	ms, err = lv_list(&p)
	testing.expect(t, err == "" && len(ms) == 0)
}

@(test)
test_libvirt_commands :: proc(t: ^testing.T) {
	req := Create_Request{template = {id = "tpl"}, id = "orcjo-x-1", tags = "orcjo-job;p-x"}
	p := lv_test_provider({out = LV_TEST_TEMPLATE}, {}, {errors = "error: no space", code = 1}, {errors = "error: failed to get vol\nerror: Storage volume not found: x", code = 1}, {})
	testing.expect_value(t, lv_create(&p, req), "libvirt: virsh vol-create: no space")
	testing.expect_value(t, len(lv_seen), 5) // and it has cleaned up
	testing.expect(t, strings.has_prefix(lv_seen[1], "define /dev/stdin | <domain type='kvm'>\n  <name>orcjo-x-1<"), lv_seen[1])
	testing.expect_value(t, lv_seen[3], "vol-delete orcjo-x-1.qcow2 --pool pool1 | ")
	testing.expect_value(t, lv_seen[4], "undefine orcjo-x-1 --nvram | ")

	p = lv_test_provider({errors = "error: Failed to destroy domain 'a'\nerror: Requested operation is not valid: domain is not running", code = 1})
	testing.expect_value(t, lv_stop(&p, "", "a"), "")
	p = lv_test_provider({errors = "error: volume busy", code = 1})
	testing.expect_value(t, lv_destroy(&p, "", "a"), "libvirt: virsh vol-delete: volume busy") // the domain stays

	// The content only ever goes to stdin.
	p = lv_test_provider({out = `{"return":1007}`}, {out = "virsh # x\n{\"return\":{\"count\":3,\"eof\":false}}\nvirsh # y\n{\"return\":{}}\n"})
	testing.expect_value(t, lv_write_file(&p, "", "a", "/run/orcjo/token", "tok"), "")
	testing.expect_value(t, lv_seen[0], `qemu-agent-command a {"execute":"guest-file-open","arguments":{"path":"/run/orcjo/token","mode":"w"}} --timeout 10 | `)
	testing.expect_value(t, lv_seen[1], ` | qemu-agent-command a --timeout 10 '{"execute":"guest-file-write","arguments":{"handle":1007,"buf-b64":"dG9r"}}'
qemu-agent-command a --timeout 10 '{"execute":"guest-file-close","arguments":{"handle":1007}}'
`)
	p = lv_test_provider({out = `{"return":1007}`}, {out = "virsh # buf-b64:dG9r\n", errors = "error: guest agent is not connected\n"})
	err := lv_write_file(&p, "", "a", "/run/orcjo/token", "tok")
	testing.expect(t, strings.contains(err, "guest agent is not connected") && !strings.contains(err, "dG9r"), err)
}

@(test)
test_libvirt_config :: proc(t: ^testing.T) {
	getenv :: proc(key: string) -> string {return "x"}
	load :: proc(provider, templates: string) -> (Config, string) {
		src := strings.concatenate({"[forgejo]\nurl = x\ntoken_env = FJ\n[provider.ama]\ntype = libvirt\n", provider, "\n[pool.a]\nlabels = a\nwarm = 1\ntemplates = ", templates, "\n"}, context.temp_allocator)
		return config_load(src, getenv, context.temp_allocator)
	}
	URL :: "url = ssh://ama/run/user/1001/libvirt/libvirt-sock"
	cfg, err := load(URL, "orcjo-ubuntu-2404")
	testing.expect_value(t, err, "")
	lv := (^Libvirt)(cfg.providers[0].data)
	testing.expect_value(t, lv.socket.tunnel.remote, "/run/user/1001/libvirt/libvirt-sock")
	testing.expect_value(t, lv.mode, "session")
	testing.expect_value(t, lv.storage_pool, "orcjo")
	Case :: struct {
		provider, templates, want: string,
	}
	cfg, err = load(URL, "@ubuntu-2604")
	testing.expect(t, err == "" && cfg.pools[0].named[0].name == "ubuntu-2604", err)
	for c in ([]Case{
		{URL, "--all", "expected a domain name"},
		{URL, "a b", "expected a domain name"},
		{URL, "ama:@ubuntu-2604", "has no nodes: write @ubuntu-2604"},
		{URL + "\nmode = root", "a", "session or system"},
		{URL + "\nstorage_pool = a'b", "a", "storage_pool"},
		{"url = qemu:///system", "a", "url must be"},
	}) {
		_, err = load(c.provider, c.templates)
		testing.expectf(t, strings.contains(err, c.want), "want %q in %q", c.want, err)
	}
}

@(test)
test_run_command :: proc(t: ^testing.T) {
	out, errors, code, err := run_command({"sh", "-c", "cat; echo oops >&2; exit 3"}, "hello", 10)
	testing.expect(t, out == "hello" && errors == "oops\n" && code == 3 && err == "", err)
	big := strings.repeat("x", 300_000, context.temp_allocator) // more than a pipe holds
	_, _, code, err = run_command({"true"}, big, 10)
	testing.expect(t, code == 0 && err == "", err)
	out, _, _, err = run_command({"cat", "/dev/stdin"}, big, 10)
	testing.expect(t, out == big && err == "", err)
	start := time.tick_now()
	_, _, _, err = run_command({"sleep", "30"}, "", 1)
	testing.expect(t, strings.contains(err, "no answer within 1 s") && time.tick_since(start) < 5 * time.Second, err)
}

@(test)
test_libvirt_set_tags :: proc(t: ^testing.T) {
	p := lv_test_provider({}, {})
	testing.expect_value(t, lv_set_tags(&p, "", "a", "x;y", "why"), "")
	testing.expect(t, strings.contains(lv_seen[0], "--live --config") && strings.contains(lv_seen[1], "desc a --live --config"))
	// One that is off has no live definition.
	off := Lv_Reply{errors = "error: Requested operation is not valid: domain is not running", code = 1}
	p = lv_test_provider(off, {}, {})
	testing.expect_value(t, lv_set_tags(&p, "", "a", "x;y", "why"), "")
	testing.expect_value(t, len(lv_seen), 3)
	testing.expect(t, strings.contains(lv_seen[1], "x;y") && !strings.contains(lv_seen[1], "--live") && !strings.contains(lv_seen[2], "--live"), lv_seen[1])
	p = lv_test_provider({errors = "error: no domain", code = 1})
	testing.expect(t, strings.contains(lv_set_tags(&p, "", "a", "x", "why"), "no domain"))
}

@(test)
test_libvirt_logs :: proc(t: ^testing.T) {
	running, off := Lv_Reply{out = "<domain type='kvm' id='3'>\n  <name>a</name>\n</domain>\n"}, Lv_Reply{out = "<domain type='kvm'>\n  <name>a</name>\n</domain>\n"}
	p := lv_test_provider({out = `{"return":{"pid":7}}`}, {out = `{"return":{"exited":true,"exitcode":0,"out-data":"b25lCnR3bwo="}}`}, running)
	text, err := lv_logs(&p, "", "a", .Linux)
	testing.expect(t, err == "" && text == "one\ntwo\n", text)
	testing.expect(t, strings.contains(lv_seen[0], "orcjo-bootstrap"), lv_seen[0])

	// With as much as this, the first line is half a line.
	long := strings.concatenate({"half a key\n", strings.repeat("x", MACHINE_LOG_CUT, context.temp_allocator)}, context.temp_allocator)
	text, err = machine_log_result(&p, "", "a", long, true, "")
	testing.expect_value(t, len(text), MACHINE_LOG_CUT)

	none := Lv_Reply{errors = "error: guest agent is not connected", code = 1}
	p = lv_test_provider(none, off)
	_, err = lv_logs(&p, "", "a", .Windows)
	testing.expect_value(t, err, "it is off")
	testing.expect(t, strings.contains(lv_seen[0], `bootstrap.log`), lv_seen[0])
	p = lv_test_provider(none, running, none)
	_, err = lv_logs(&p, "", "a", .Linux)
	testing.expect_value(t, err, "the guest agent does not answer")
	p = lv_test_provider(none, running, {out = `{"return":{}}`})
	_, err = lv_logs(&p, "", "a", .Linux)
	testing.expect(t, strings.contains(err, "did not take the command"), err)
}
