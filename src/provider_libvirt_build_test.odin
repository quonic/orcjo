package orcjo

import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// A fake libvirt host for builds: a virsh that answers by command, and a download site.
@(private = "file")
Lv_Build_Fake :: struct {
	calls:      [dynamic]string, // "args | stdin", without the stdin of an upload
	image:      string, // what the download site serves
	listed:     string, // the image the checksum list is for
	pool:       string, // pool-dumpxml's answer
	check_code: int, // what GUEST_CHECK ends with
	pid:        int,
	codes:      map[int]int, // exit codes of the guest's commands, by pid
	domain:     string, // dumpxml's answer
	state:      string, // domstate's answer
	unknown:    int, // how often vol-delete by path does not find the volume
}

@(private = "file", thread_local)
lvb: Lv_Build_Fake

@(private = "file")
LVB_POOL :: "<pool type='dir'>\n  <name>pool1</name>\n  <target>\n    <path>/pool/a&amp;b/</path>\n  </target>\n</pool>\n"

@(private = "file")
lvb_virsh :: proc(command: []string, stdin: string, timeout: int) -> (stdout, stderr: string, code: int, err: string) {
	line := strings.join(command, " ", context.temp_allocator)
	_, _, args := strings.partition(line, "libvirt-sock ")
	word := command[6] if len(command) > 6 else ""
	note := stdin
	switch word {
	case "vol-upload":
		note = fmt.tprintf("%d bytes", len(stdin))
		if command[8] != "/dev/stdin" {
			data, _ := os.read_entire_file_from_path(command[8], context.temp_allocator)
			note = fmt.tprintf("file: %s", string(data))
		}
	}
	append(&lvb.calls, fmt.tprintf("%s | %s", args, note))
	switch word {
	case "pool-dumpxml":
		return lvb.pool, "", 0, ""
	case "vol-path":
		return fmt.tprintf("/pool/a&b/%s\n", command[7]), "", 0, ""
	case "vol-delete":
		if strings.has_prefix(command[7], "/") && lvb.unknown > 0 {
			lvb.unknown -= 1
			return "", "error: failed to get vol '/x'\nerror: Storage volume not found: no storage vol with matching path '/x'\n", 1, ""
		}
	case "dumpxml":
		if lvb.domain == "" {
			return "", "error: failed to get domain 'x'\n", 1, ""
		}
		return lvb.domain, "", 0, ""
	case "domstate":
		return lvb.state, "", 0, ""
	case "qemu-agent-command":
		if strings.contains(command[8], "guest-exec-status") {
			pid, _ := strconv.parse_int(between(command[8], `"pid":`, "}"), 10)
			out := base64.encode(transmute([]u8)fmt.tprintf("output of %d\n", pid), allocator = context.temp_allocator)
			return fmt.tprintf(`{{"return":{{"exitcode":%d,"out-data":"%s","exited":true}}}}`, lvb.codes[pid], out), "", 0, ""
		}
		lvb.pid += 1
		switch {
		case strings.contains(command[8], "cloud-init status"): lvb.codes[lvb.pid] = 2
		case strings.contains(command[8], "is-enabled orcjo-bootstrap"): lvb.codes[lvb.pid] = lvb.check_code
		}
		return fmt.tprintf(`{{"return":{{"pid":%d}}}}`, lvb.pid), "", 0, ""
	}
	return "", "", 0, ""
}

@(private = "file")
lvb_site :: proc(req: Http_Request) -> (Http_Response, string) {
	base, _ := distro_by_name("arch")
	switch req.url {
	case base.sums:
		digest: [32]u8
		hash.hash_bytes_to_buffer(.SHA256, transmute([]u8)lvb.listed, digest[:])
		sum, _ := hex.encode(digest[:], context.temp_allocator)
		return {status = 200, body = transmute([]u8)fmt.tprintf("%s  Arch-Linux-x86_64-cloudimg.qcow2\n", string(sum))}, ""
	case base.image:
		if !req.follow || req.stream == nil || req.abort == nil {
			return {}, "the download must follow the site's mirrors, stream, and stop with the build"
		}
		// In two pieces, as a download comes in.
		half := len(lvb.image) / 2
		req.stream(transmute([]u8)lvb.image[:half], req.user)
		if req.abort(req.user) {
			return {}, "aborted"
		}
		req.stream(transmute([]u8)lvb.image[half:], req.user)
		return {status = 200}, ""
	}
	return {status = 404}, ""
}

@(private = "file")
lvb_make :: proc(t: ^testing.T) -> (p: Provider, b: Build, dir: string) {
	derr: os.Error
	dir, derr = os.make_directory_temp("", "orcjo-test-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	lv := new(Libvirt, context.temp_allocator)
	lv^ = Libvirt{socket = {local = "/libvirt-sock"}, mode = "session", storage_pool = "pool1", run = lvb_virsh, transport = lvb_site, scratch = dir}
	lvb = Lv_Build_Fake {
		calls  = make([dynamic]string, context.temp_allocator),
		image  = "an image, in two pieces",
		listed = "an image, in two pieces",
		pool   = LVB_POOL,
		codes  = make(map[int]int, context.temp_allocator),
		state  = "shut off\n",
	}
	base, _ := distro_by_name("arch")
	return Provider{name = "ama", type = &libvirt_provider, data = lv}, Build{def = Definition{name = "arch-t", base = base}, lines = make([dynamic]string, context.temp_allocator)}, dir
}

@(private = "file")
lvb_call :: proc(t: ^testing.T, want: string, from := 0, loc := #caller_location) -> int {
	for c, i in lvb.calls[from:] {
		if strings.has_prefix(c, want) {
			return from + i
		}
	}
	testing.expectf(t, false, "no call %q after call %d in:\n%s", want, from, strings.join(lvb.calls[:], "\n", context.temp_allocator), loc = loc)
	return 0
}

@(private = "file")
lvb_empty :: proc(dir: string) -> bool {
	files, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	return len(files) == 0
}

@(test)
test_libvirt_build :: proc(t: ^testing.T) {
	p, b, dir := lvb_make(t)
	defer os.remove_all(dir)
	id, err := lv_build(&p, &b)
	testing.expect_value(t, err, "")
	testing.expect(t, strings.has_prefix(id, "orcjo-arch-t-20") && len(id) == len("orcjo-arch-t-20261218-213000"), id)
	all := strings.join(lvb.calls[:], "\n", context.temp_allocator)
	disk := fmt.tprintf("%s.qcow2", id)

	// The domain comes first, with the build's tags; then its disk, filled with the checked image.
	at := lvb_call(t, "pool-dumpxml pool1")
	at = lvb_call(t, "define /dev/stdin | <domain type='kvm'>", at)
	build := lvb.calls[at]
	for want in ([]string {
		fmt.tprintf("<name>%s</name>", id),
		"<orcjo:tags xmlns:orcjo='urn:orcjo:tags'>orcjo-build;d-arch-t</orcjo:tags>",
		"<entry name='serial'>build</entry>",
		"<memory unit='MiB'>4096</memory>",
		fmt.tprintf("<source file='/pool/a&amp;b/%s'/>", disk),
		"device='cdrom'",
		"<source file='/pool/a&amp;b/orcjo-seed-arch-t.iso'/>",
		"<interface type='user'><backend type='passt'/>",
	}) {
		testing.expectf(t, strings.contains(build, want), "%q is not in %q", want, build)
	}
	uuid := between(build, "<uuid>", "</uuid>")
	testing.expect(t, len(uuid) == 36 && uuid[14] == '4', uuid)
	at = lvb_call(t, fmt.tprintf("vol-create-as pool1 %s 20G --format qcow2", disk), at)
	at = lvb_call(t, fmt.tprintf("vol-upload %s %s/orcjo-ama-arch-t.img --pool pool1 | file: an image, in two pieces", disk, dir), at)
	at = lvb_call(t, fmt.tprintf("vol-resize %s 20G --pool pool1", disk), at)
	// The seed: one left behind goes first.
	at = lvb_call(t, "vol-delete orcjo-seed-arch-t.iso --pool pool1", at)
	at = lvb_call(t, "vol-create-as pool1 orcjo-seed-arch-t.iso ", at)
	at = lvb_call(t, "vol-upload orcjo-seed-arch-t.iso /dev/stdin --pool pool1 | ", at)
	testing.expect(t, !strings.has_suffix(lvb.calls[at], "| 0 bytes"), lvb.calls[at])
	at = lvb_call(t, fmt.tprintf("start %s", id), at)
	// In the guest: ready, cloud-init's status, the check, the reset. Then down.
	for want in ([]string{"test -f /etc/orcjo/template-ready", "cloud-init status --wait", "is-enabled orcjo-bootstrap", "cloud-init clean"}) {
		at = lvb_call(t, fmt.tprintf("qemu-agent-command %s {{\"execute\":\"guest-exec\"", id), at + 1)
		testing.expectf(t, strings.contains(lvb.calls[at], want) && strings.contains(lvb.calls[at], `"path":"/bin/sh"`) && strings.contains(lvb.calls[at], `"capture-output":true`), "%q is not in %q", want, lvb.calls[at])
	}
	at = lvb_call(t, fmt.tprintf("shutdown %s", id), at)
	at = lvb_call(t, fmt.tprintf("domstate %s", id), at)
	// The template's definition replaces the build's: the same UUID, no seed, the serial number
	// that job VMs need, template tags.
	at = lvb_call(t, "define /dev/stdin | <domain type='kvm'>", at)
	template := lvb.calls[at]
	for want in ([]string {
		fmt.tprintf("<name>%s</name>", id),
		fmt.tprintf("<uuid>%s</uuid>", uuid),
		"<orcjo:tags xmlns:orcjo='urn:orcjo:tags'>orcjo-template;d-arch-t;b-1",
		"<entry name='serial'>ds=nocloud;dsmode=net;h=ORCJO_ID;i=ORCJO_ID</entry>",
		"<description>OrcJo arch template, built by OrcJo on 20",
	}) {
		testing.expectf(t, strings.contains(template, want), "%q is not in %q", want, template)
	}
	testing.expect(t, !strings.contains(template, "cdrom") && !strings.contains(template, "orcjo-build"), template)
	// The seed and the downloaded image are gone; the template is not.
	lvb_call(t, "vol-delete orcjo-seed-arch-t.iso --pool pool1", at)
	testing.expect(t, !strings.contains(all, "undefine") && !strings.contains(all, "destroy") && !strings.contains(all, fmt.tprintf("vol-delete %s", disk)), all)
	testing.expect(t, lvb_empty(dir))
	log := strings.join(b.lines[:], "\n", context.temp_allocator)
	for want in ([]string{"downloading the arch cloud image", "uploading the image to the host", "started; its cloud-config installs the packages", "output of 2", "output of 3", "checked, reset and shut down"}) {
		testing.expectf(t, strings.contains(log, want), "%q is not in %q", want, log)
	}
	// A pool can clone it as it is.
	parsed := lv_machine(strings.concatenate({"<domain type='kvm'>\n  <name>x</name>\n  <metadata>\n    <orcjo:tags xmlns:orcjo=\"urn:orcjo:tags\">", between(template, "urn:orcjo:tags'>", "</orcjo:tags>"), "</orcjo:tags>\n  </metadata>\n"}, context.temp_allocator), 0)
	definition, built, tagged := parse_template_tags(parsed.tags)
	testing.expect(t, parsed.template && tagged && definition == "arch-t" && abs(built - time.time_to_unix(time.now())) < 60, parsed.tags)

	// The host's own libvirt: a network of the host.
	system := lv_build_xml({name = "a", system = true, disk = "/d"})
	testing.expect(t, strings.contains(system, "<interface type='network'><source network='default'/>") && !strings.contains(system, "<backend type='passt'/>") && !strings.contains(system, "cdrom"), system)
}

@(test)
test_libvirt_build_fails :: proc(t: ^testing.T) {
	// The image is not the one the distro's list names: nothing is made on the host.
	p, b, dir := lvb_make(t)
	defer os.remove_all(dir)
	lvb.image = "another image altogether"
	_, err := lv_build(&p, &b)
	testing.expect(t, strings.contains(err, "downloading the arch cloud image: the image from https://") && strings.contains(err, "is not the one its checksum list names"), err)
	all := strings.join(lvb.calls[:], "\n", context.temp_allocator)
	testing.expect(t, !strings.contains(all, "define") && !strings.contains(all, "vol-"), all)
	testing.expect(t, lvb_empty(dir))

	// The VM is not what a template must be: it goes, with its disk and the seed.
	p, b, _ = lvb_make(t)
	lv_of(&p).scratch = dir
	lvb.check_code = 1
	_, err = lv_build(&p, &b)
	testing.expect(t, strings.contains(err, "is not what a template must be"), err)
	at := lvb_call(t, "start orcjo-arch-t-20")
	name := lvb.calls[at][len("start "):strings.index(lvb.calls[at], " |")]
	at = lvb_call(t, fmt.tprintf("destroy %s", name), at)
	at = lvb_call(t, fmt.tprintf("vol-delete %s.qcow2 --pool pool1", name), at)
	at = lvb_call(t, fmt.tprintf("undefine %s --nvram", name), at)
	lvb_call(t, "vol-delete orcjo-seed-arch-t.iso --pool pool1", at)
	all = strings.join(lvb.calls[:], "\n", context.temp_allocator)
	testing.expect(t, strings.count(all, "define /dev/stdin") == 1 && !strings.contains(all, "shutdown"), all)
	testing.expect(t, strings.contains(strings.join(b.lines[:], "\n", context.temp_allocator), "output of 4"), "the log has why") // GUEST_WHY's output
	testing.expect(t, lvb_empty(dir))

	// A stopped build ends in the download.
	p, b, _ = lvb_make(t)
	lv_of(&p).scratch = dir
	b.stop = true
	_, err = lv_build(&p, &b)
	testing.expect_value(t, err, BUILD_STOPPED)
	testing.expect(t, lvb_empty(dir) && !strings.contains(strings.join(lvb.calls[:], "\n", context.temp_allocator), "define"))

	// A storage pool that is no directory can't take the image.
	p, b, _ = lvb_make(t)
	lv_of(&p).scratch = dir
	lvb.pool = "<pool type='logical'>\n  <name>pool1</name>\n  <target>\n    <path>/dev/vg</path>\n  </target>\n</pool>\n"
	_, err = lv_build(&p, &b)
	testing.expect(t, strings.contains(err, "storage pool pool1 must be a directory"), err)
}

@(test)
test_libvirt_remove_template :: proc(t: ^testing.T) {
	template, _ := strings.replace(LV_TEST_TEMPLATE, "  <metadata>", "  <metadata>\n    <orcjo:tags xmlns:orcjo=\"urn:orcjo:tags\">orcjo-template;d-x;b-5</orcjo:tags>", 1, context.temp_allocator)
	p, _, dir := lvb_make(t)
	defer os.remove_all(dir)
	lvb.domain = template
	testing.expect_value(t, lv_remove_template(&p, "", "tpl"), "")
	at := lvb_call(t, "dumpxml tpl --inactive")
	at = lvb_call(t, "domstate tpl", at)
	at = lvb_call(t, "vol-delete /images/a&b.img | ", at) // the disk, not the CD
	lvb_call(t, "undefine tpl --nvram", at)
	testing.expect(t, !strings.contains(strings.join(lvb.calls[:], "\n", context.temp_allocator), "pool-refresh"))

	// A disk libvirt has not seen yet (a script made it): it looks, and finds it.
	p, _, _ = lvb_make(t)
	lvb.domain = template
	lvb.unknown = 1
	testing.expect_value(t, lv_remove_template(&p, "", "tpl"), "")
	at = lvb_call(t, "vol-delete /images/a&b.img | ")
	at = lvb_call(t, "pool-refresh pool1", at)
	at = lvb_call(t, "vol-delete /images/a&b.img | ", at)
	lvb_call(t, "undefine tpl --nvram", at)

	// A disk outside the pool stays; the definition goes all the same.
	p, _, _ = lvb_make(t)
	lvb.domain = template
	lvb.unknown = 2
	testing.expect_value(t, lv_remove_template(&p, "", "tpl"), "")
	lvb_call(t, "undefine tpl --nvram")

	// Not a template, running, or gone already.
	p, _, _ = lvb_make(t)
	lvb.domain = LV_TEST_TEMPLATE
	testing.expect(t, strings.contains(lv_remove_template(&p, "", "tpl"), "is not a template"))
	p, _, _ = lvb_make(t)
	lvb.domain = template
	lvb.state = "running\n"
	testing.expect(t, strings.contains(lv_remove_template(&p, "", "tpl"), "is not shut off"))
	testing.expect(t, !strings.contains(strings.join(lvb.calls[:], "\n", context.temp_allocator), "vol-delete"))
	p, _, _ = lvb_make(t)
	testing.expect_value(t, lv_remove_template(&p, "", "tpl"), "")
	testing.expect_value(t, len(lvb.calls), 1)
}
