package orcjo

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// A fake Windows build: a guest that answers the stages as build.ps1 does, behind a Proxmox API
// and behind a virsh.
@(private = "file")
Win_Result :: struct {
	out:  string,
	code: int,
}

@(private = "file")
Win_Fake :: struct {
	calls:           [dynamic]string, // what the platform was asked
	guest:           [dynamic]string, // what ran in the guest
	results:         map[int]Win_Result, // by pid
	pid:             int,
	no_windows:      bool, // the Windows ISO is not there
	no_virtio:       bool, // nor the drivers'
	keys_refused:    bool,
	missed_starts:   int, // how often the VM starts and no key press meets the prompt
	resets:          int,
	presses:         int,
	question:        bool, // Setup asks whether to quit, until one more key press than the prompt gets
	agent_after:     int, // the installation goes on, but the agent is not there for this many asks
	no_disk_stats:   bool, // the provider does not say what a VM has written
	update_restarts: int, // rounds of Windows Update that end with a restart
	sysprep_fails:   bool,
	setup_asks:      int,
	updates:         int,
	settles:         int,
	boots:           int,
	off:             bool, // sysprep powered the VM off
}

@(private = "file", thread_local)
wf: Win_Fake

@(private = "file")
WIN_STAGE :: `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\orcjo-build\orcjo-build.ps1 `

@(private = "file")
win_fake_reset :: proc() {
	wf = Win_Fake {
		calls   = make([dynamic]string, context.temp_allocator),
		guest   = make([dynamic]string, context.temp_allocator),
		results = make(map[int]Win_Result, context.temp_allocator),
	}
}

// win_written: what the VM has written to its disk since it started: nothing, if it is still at the
// prompt of the ISO's loader.
@(private = "file")
win_written :: proc() -> i64 {
	return 4096 if wf.resets < wf.missed_starts else 3 << 30 + i64(wf.setup_asks) * WIN_STALL_WRITTEN if wf.agent_after > 0 else 3 << 30
}

// win_fake_guest runs a command line in the fake guest. ran is false when the agent is not there.
@(private = "file")
win_fake_guest :: proc(line: string) -> (out: string, code: int, ran: bool) {
	append(&wf.guest, line)
	if wf.off {
		return "", 0, false
	}
	stage, is_stage := cut_prefix(line, WIN_STAGE)
	switch {
	case strings.contains(line, "orcjo-setup.done"):
		if wf.question && wf.presses <= WIN_KEY_PRESSES {
			return "", 0, false
		}
		wf.setup_asks += 1
		if wf.setup_asks <= wf.agent_after {
			return "", 0, false
		}
		switch wf.setup_asks - wf.agent_after {
		case 1: return "", 0, false // Windows Setup: no agent yet
		case 2: return "", 1, true // setup.ps1 is not done
		}
		return "", 0, true
	case strings.has_prefix(line, "shutdown.exe /r"):
		wf.boots += 1
		return "", 0, true
	case !is_stage:
		return "no such command\n", 127, true
	}
	switch stage {
	case "boot":
		return fmt.tprintf("2026-12-18 0%d:00:00\n", wf.boots), 0, true
	case "update":
		wf.updates += 1
		return fmt.tprintf("update round %d\n", wf.updates), 10 if wf.updates <= wf.update_restarts else 0, true
	case "settle":
		wf.settles += 1
		return "", 1 if wf.settles == 1 else 0, true
	case "sysprep":
		if wf.sysprep_fails {
			return "sysprep said no\n", 1, true
		}
		wf.off = true
		return "", 0, false // the agent goes with the power
	}
	return fmt.tprintf("did %s\n", stage), 0, true
}

@(private = "file")
cut_prefix :: proc(s, prefix: string) -> (rest: string, ok: bool) {
	if strings.has_prefix(s, prefix) {
		return s[len(prefix):], true
	}
	return s, false
}

unescape :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] == '%' && i + 2 < len(s) {
			if n, ok := strconv.parse_int(s[i + 1:i + 3], 16); ok {
				strings.write_byte(&b, u8(n))
				i += 2
				continue
			}
		}
		strings.write_byte(&b, s[i])
	}
	return strings.to_string(b)
}

@(private = "file")
win_call :: proc(t: ^testing.T, want: string, from := 0, loc := #caller_location) -> int {
	for c, i in wf.calls[from:] {
		if strings.has_prefix(c, want) {
			return from + i
		}
	}
	testing.expectf(t, false, "no call %q after call %d in:\n%s", want, from, strings.join(wf.calls[:], "\n", context.temp_allocator), loc = loc)
	return from
}

@(private = "file")
win_stages :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for line in wf.guest {
		if stage, ok := cut_prefix(line, WIN_STAGE); ok {
			if stage != "boot" {
				fmt.sbprintf(&b, "%s ", stage)
			}
		} else if strings.has_prefix(line, "shutdown.exe /r") {
			strings.write_string(&b, "RESTART ")
		}
	}
	return strings.trim_space(strings.to_string(b))
}

@(private = "file")
win_definition :: proc() -> Definition {
	base, _ := distro_by_name("windows-2025")
	return Definition{name = "win", base = base, net = "bridge=vmbr0", storage = "local-zfs", vga = "std", iso = "win.iso", updates = true}
}

// ---- the configuration and the answer file ----

@(private = "file")
WIN_CONFIG :: `
[forgejo]
url = https://git.example.com/
token_env = FJ

[provider.pve]
type = proxmox
url = https://pve3.example.com:8006/
token_id_env = ID
token_secret_env = SECRET
build_storage = local
template_ids = 9300-9399

[provider.box]
type = podman
url = unix:///run/podman.sock

[pool.win]
provider = pve
os = windows
labels = windows
templates = @win

%s`

@(private = "file")
win_env :: proc(key: string) -> string {
	return "x"
}

@(test)
test_windows_definitions :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir, derr := os.make_directory_temp("", "orcjo-test-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	script := fmt.tprintf("%s/tools.ps1", dir)
	testing.expect(t, os.write_entire_file(script, "Write-Output 'my tools'\n") == nil)

	list := fmt.tprintf("%s/tools.ini", dir)
	testing.expect(t, os.write_entire_file(list, "[a]\nwinget = A.B\n") == nil)

	cfg, err := config_load(fmt.tprintf(WIN_CONFIG, fmt.tprintf("[template.win]\nbase = windows-2025\nproviders = pve\nnodes = pve3\n\n[template.win-own]\nbase = windows-2025\nproviders = pve\nnodes = pve3\niso = Server2025.iso\nupdates = off\ntools = odin, %s\nprovision = %s\nvga = virtio\n", list, script)), win_env)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(cfg.definitions), 2)
	def := cfg.definitions[0]
	testing.expect(t, def.name == "win" && def.base.windows && def.iso == "orcjo-windows-server-2025-eval.iso" && def.updates && len(def.tools) == 0 && def.provision == "" && def.vga == "std", fmt.tprint(def))
	def = cfg.definitions[1]
	testing.expect(t, def.iso == "Server2025.iso" && !def.updates && len(def.tools) == 2 && def.tools[0] == "odin" && def.tools[1] == list && def.provision == script && def.vga == "virtio", fmt.tprint(def))

	bad :: proc(t: ^testing.T, section, want: string, loc := #caller_location) {
		_, err := config_load(fmt.tprintf(WIN_CONFIG, section), win_env)
		testing.expectf(t, strings.contains(err, want), "%q does not say %q", err, want, loc = loc)
	}
	WIN :: "[template.win]\nbase = windows-2025\nproviders = pve\nnodes = pve3\n"
	bad(t, WIN + "iso = ../win.iso", "iso: expected the file name of the Windows ISO")
	bad(t, WIN + "iso = local:iso/win.iso", "iso: expected the file name of the Windows ISO")
	bad(t, WIN + "updates = sometimes", "updates must be on or off")
	bad(t, WIN + "provision = tools.ps1", "provision: no file")
	bad(t, fmt.tprintf("%sprovision = %s/none.ps1", WIN, dir), "provision: no file")
	bad(t, WIN + "tools = odin, cobol", `tools: OrcJo has no list "cobol". It has: dotnet, go,`)
	bad(t, WIN + "tools = odin, go, odin", "tools: odin is there twice")
	bad(t, fmt.tprintf("%stools = %s/none.ini", WIN, dir), "tools: no file")
	bad(t, WIN + "tools = a, b, c, d, e, f, g, h, i, j", "tools: at most 9 lists")
	bad(t, "[template.win]\nbase = windows-2025\nproviders = box", "windows-2025 can't be built on box: Podman has Linux images only")
	for line in ([]string{"iso = win.iso", "updates = on", "tools = odin", fmt.tprintf("provision = %s", script)}) {
		bad(t, fmt.tprintf("[template.win]\nbase = fedora-45\nproviders = pve\nnodes = pve3\n%s", line), "is for a Windows base only")
	}
	// The form knows the settings.
	for key in ([]string{"iso", "updates", "tools", "provision"}) {
		found := false
		for f in template_fields {
			found |= f.key == key
		}
		testing.expect(t, found, key)
	}
}

@(test)
test_windows_unattend :: proc(t: ^testing.T) {
	passwords := make(map[string]bool, context.temp_allocator)
	for _ in 0 ..< 20 {
		pw := windows_password()
		testing.expect(t, len(pw) == 30 && strings.has_prefix(pw, "Oj-") && strings.has_suffix(pw, "-7q") && !passwords[pw], pw)
		for ch in pw {
			switch ch {
			case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-':
			case:
				testing.expectf(t, false, "%q can't go into XML as it is", pw)
			}
		}
		passwords[pw] = true
	}

	dir, derr := os.make_directory_temp("", "orcjo-test-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	def := win_definition()
	image, err := windows_unattend(def, "Oj-secret-7q", time.unix(1797626600, 0))
	testing.expect_value(t, err, "")
	text := string(image)
	// The answer files have what the build chose, the scripts are whole, nothing is left to fill in.
	for want in ([]string {
		"CD001",
		"ORCJO_UNATTEND",
		"<Value>Windows Server 2025 SERVERSTANDARD</Value>",
		"<ComputerName>ORCJO-BUILD</ComputerName>",
		"<Value>Oj-secret-7q</Value>",
		"orcjo-setup.done",
		"Microsoft.Update.Session",
		"forgejo-runner.exe",
		"/generalize",
	}) {
		testing.expectf(t, strings.contains(text, want), "%q is not in the image", want)
	}
	testing.expect(t, !strings.contains(text, "@ADMIN_PASSWORD@") && !strings.contains(text, "@IMAGE_NAME@") && !strings.contains(text, "@COMPUTER_NAME@"))
	testing.expect(t, !strings.contains(text, "my own tools"))
	// A site's own script goes in as it is.
	def.provision = fmt.tprintf("%s/tools.ps1", dir)
	testing.expect(t, os.write_entire_file(def.provision, "Write-Output 'my own tools'\n") == nil)
	image, err = windows_unattend(def, "Oj-secret-7q", time.unix(1797626600, 0))
	testing.expect(t, err == "" && strings.contains(string(image), "Write-Output 'my own tools'"), err)
	testing.expect(t, !strings.contains(string(image), "Install-FromWinget"))
	// The tool lists, with the script that reads them.
	def.tools = {"go", "odin"}
	image, err = windows_unattend(def, "Oj-secret-7q", time.unix(1797626600, 0))
	testing.expect(t, err == "" && strings.contains(string(image), "Install-FromWinget") && strings.contains(string(image), "winget = GoLang.Go") && strings.contains(string(image), "github = odin-lang/Odin"), err)
	def.provision = fmt.tprintf("%s/gone.ps1", dir)
	_, err = windows_unattend(def, "Oj-secret-7q", time.unix(1797626600, 0))
	testing.expect(t, strings.contains(err, "gone.ps1 (the definition's provision)"), err)
}

// ---- Proxmox ----

@(private = "file")
win_pve :: proc(req: Http_Request) -> (Http_Response, string) {
	reply :: proc(body: string) -> (Http_Response, string) {
		return {status = 200, sent = true, body = transmute([]u8)body}, ""
	}
	_, _, path := strings.partition(req.url, "/api2/json/")
	path = unescape(path)
	body := string(req.body)
	if strings.has_suffix(path, "/upload") {
		ok := strings.contains(body, "\r\n\r\niso\r\n") && strings.contains(body, `name="filename"; filename="orcjo-unattend-win.iso"`) && strings.contains(body, "CD001") && strings.contains(body, "ORCJO_UNATTEND")
		body = "multipart ok" if ok else "multipart BAD"
	}
	append(&wf.calls, fmt.tprintf("%s %s %s", req.method, path, unescape(body)))
	switch {
	case strings.has_suffix(path, "/content?content=iso"):
		list := strings.builder_make(context.temp_allocator)
		strings.write_string(&list, `{"data":[{"volid":"local:iso/other.iso"}`)
		if !wf.no_windows {
			strings.write_string(&list, `,{"volid":"local:iso/win.iso"}`)
		}
		if !wf.no_virtio {
			fmt.sbprintf(&list, `,{{"volid":"local:iso/%s"}}`, VIRTIO_ISO)
		}
		strings.write_string(&list, "]}")
		return reply(strings.to_string(list))
	case strings.contains(path, "/tasks/") && !strings.contains(path, "nodes/pve3/tasks/UPID:pve3:") && !strings.contains(path, "nodes/pve1/tasks/UPID:pve1:"):
		return {status = 400, sent = true, body = transmute([]u8)string(`{"errors":{"upid":"no such task"}}`)}, "" // another node's
	case strings.contains(path, "/tasks/"):
		return reply(`{"data":{"status":"stopped","exitstatus":"OK"}}`)
	case strings.has_prefix(path, "cluster/resources"):
		return reply(`{"data":[{"vmid":9300,"name":"orcjo-win","node":"pve3","status":"stopped","template":1,"pool":"orcjo","tags":"orcjo"}]}`)
	case strings.has_prefix(path, "cluster/nextid"):
		return reply(`{"data":"9301"}`)
	case strings.has_suffix(path, "/sendkey"):
		if wf.keys_refused {
			return {status = 403, sent = true, body = transmute([]u8)string(`{"data":null,"message":"Permission check failed (/vms/9301, VM.Console)"}`)}, ""
		}
		wf.presses += 1
		return reply(`{"data":null}`)
	case strings.has_suffix(path, "/agent/exec"):
		argv := make([dynamic]string, context.temp_allocator)
		for pair in strings.split(body, "&", context.temp_allocator) {
			arg, is_arg := cut_prefix(pair, "command=")
			if !is_arg {
				return {status = 400, sent = true}, ""
			}
			append(&argv, unescape(arg))
		}
		out, code, ran := win_fake_guest(strings.join(argv[:], " ", context.temp_allocator))
		if !ran {
			return {status = 500, sent = true, body = transmute([]u8)string(`{"data":null,"message":"QEMU guest agent is not running"}`)}, ""
		}
		wf.pid += 1
		wf.results[wf.pid] = {out, code}
		return reply(fmt.tprintf(`{{"data":{{"pid":%d}}}}`, wf.pid))
	case strings.contains(path, "/agent/exec-status?pid="):
		_, _, number := strings.partition(path, "pid=")
		pid, _ := strconv.parse_int(number, 10)
		Status :: struct {
			data: struct {
				exited:   int,
				exitcode: int,
				out_data: string `json:"out-data"`,
			},
		}
		answer, _ := json.marshal(Status{{1, wf.results[pid].code, wf.results[pid].out}}, allocator = context.temp_allocator)
		return reply(string(answer))
	case strings.has_suffix(path, "/status/current"):
		written := "" if wf.no_disk_stats else fmt.tprintf(`,"diskwrite":%d`, win_written())
		return reply(fmt.tprintf(`{{"data":{{"status":"%s"%s}}}}`, "stopped" if wf.off else "running", written))
	case strings.has_suffix(path, "/status/reset"):
		wf.resets += 1
		return reply(`{"data":"UPID:pve3:0001:qmreset"}`)
	case req.method == "PUT":
		return reply(`{"data":null}`)
	}
	if strings.contains(path, "/upload") {
		return reply(`{"data":"UPID:pve1:0001:imgcopy"}`) // of the node that took the file
	}
	return reply(`{"data":"UPID:pve3:0001:task"}`)
}

@(private = "file")
win_pve_make :: proc() -> (Provider, Build) {
	pp := new(Pve_Provider, context.temp_allocator)
	pp.api = pve_make({"https://pve3:8006"}, "id", "s", nil, context.temp_allocator)
	pp.api.transport = win_pve
	pp.pool, pp.build_storage, pp.template_ids = "orcjo", "local", {9300, 9310}
	win_fake_reset()
	return Provider{name = "pve", type = &proxmox_provider, data = pp}, Build{def = win_definition(), node = "pve3", quick = true, lines = make([dynamic]string, context.temp_allocator)}
}

@(test)
test_pve_windows_build :: proc(t: ^testing.T) {
	p, b := win_pve_make()
	wf.no_virtio = true
	wf.update_restarts = 2
	id, err := pve_build(&p, &b)
	testing.expect_value(t, err, "")
	testing.expect_value(t, id, "9301")
	all := strings.join(wf.calls[:], "\n", context.temp_allocator)
	contains :: proc(t: ^testing.T, text, want: string, loc := #caller_location) {
		testing.expectf(t, strings.contains(text, want), "%q is not in %q", want, text, loc = loc)
	}

	// The drivers are fetched by the node, with their checksum; the answer file is uploaded.
	at := win_call(t, "GET nodes/pve3/storage/local/content?content=iso")
	at = win_call(t, fmt.tprintf("POST nodes/pve3/storage/local/download-url content=iso&filename=%s&url=%s&checksum-algorithm=sha256&checksum=%s", VIRTIO_ISO, VIRTIO_URL, VIRTIO_SHA256), at)
	at = win_call(t, "POST nodes/pve3/storage/local/upload multipart ok", at)
	// The VM: as the script's, with the three CDs, and the disk first in the boot order.
	at = win_call(t, "POST nodes/pve3/qemu vmid=9301&name=orcjo-build-win&pool=orcjo&ostype=win11&", at)
	for want in ([]string {
		"&localtime=0&machine=q35&bios=ovmf&cpu=host&cores=8&memory=16384&balloon=0&agent=1&vga=std&",
		"&efidisk0=local-zfs:1,efitype=4m,pre-enrolled-keys=0&tpmstate0=local-zfs:1,version=v2.0&",
		"&scsihw=virtio-scsi-single&scsi0=local-zfs:120,discard=on,iothread=1,ssd=1&",
		fmt.tprintf("&sata0=local:iso/win.iso,media=cdrom&sata1=local:iso/%s,media=cdrom&sata2=local:iso/orcjo-unattend-win.iso,media=cdrom&", VIRTIO_ISO),
		"&net0=virtio,bridge=vmbr0&boot=order=scsi0;sata0",
	}) {
		contains(t, wf.calls[at], want)
	}
	testing.expect(t, !strings.contains(wf.calls[at], "tags"))
	at = win_call(t, "PUT nodes/pve3/qemu/9301/config tags=orcjo;windows;orcjo-build;d-win", at)
	at = win_call(t, "POST nodes/pve3/qemu/9301/status/start", at)
	at = win_call(t, "PUT nodes/pve3/qemu/9301/sendkey key=ret", at)
	testing.expect_value(t, strings.count(all, "/sendkey key=ret"), WIN_KEY_PRESSES)
	// Once Windows is set up, the answer file leaves the drive and the storage.
	at = win_call(t, `POST nodes/pve3/qemu/9301/agent/exec command=cmd.exe&command=/c&command=if exist C:\orcjo-setup.done (exit 0) else (exit 1)`, at)
	at = win_call(t, "PUT nodes/pve3/qemu/9301/config sata2=none,media=cdrom", at)
	gone := win_call(t, "DELETE nodes/pve3/storage/local/content/local:iso/orcjo-unattend-win.iso", at)
	at = win_call(t, `POST nodes/pve3/qemu/9301/agent/exec command=powershell.exe&command=-NoProfile&command=-NonInteractive&command=-ExecutionPolicy&command=Bypass&command=-File&command=C:\orcjo-build\orcjo-build.ps1&command=update`, gone)
	testing.expect_value(t, strings.count(all, "DELETE nodes/pve3/storage/local/content/local:iso/orcjo-unattend-win.iso"), 1)
	// In the guest: updates until none are left, the tools, the task, the check, then sysprep.
	testing.expect_value(t, win_stages(), "update RESTART update RESTART update provision install RESTART check settle settle sysprep")
	// The media go, and it becomes a template, tagged as one last.
	at = win_call(t, "GET nodes/pve3/qemu/9301/status/current", at)
	at = win_call(t, "PUT nodes/pve3/qemu/9301/config delete=sata0,sata1,sata2&boot=order=scsi0&name=orcjo-win&description=OrcJo windows-2025 template, built by OrcJo on 20", at)
	contains(t, wf.calls[at], "&tags=orcjo;template;windows;orcjo-build;d-win")
	testing.expect(t, !strings.contains(wf.calls[at], "orcjo-template"))
	at = win_call(t, "POST nodes/pve3/qemu/9301/template", at)
	at = win_call(t, "PUT nodes/pve3/qemu/9301/config tags=orcjo;template;windows;orcjo-template;d-win;b-1", at)
	testing.expect(t, !strings.contains(wf.calls[at], "orcjo-build"))
	testing.expect(t, !strings.contains(all, "DELETE nodes/pve3/qemu/9301") && !strings.contains(all, "status/stop") && !strings.contains(all, "win.iso?"), all)
	log := strings.join(b.lines[:], "\n", context.temp_allocator)
	for want in ([]string{"downloading the virtio-win drivers", "VM 9301 started; Windows installs itself", "Windows is installed", "Windows Update, round 3", "update round 3", "did provision", "did install", "did check", "generalized and powered off"}) {
		contains(t, log, want)
	}
	testing.expect(t, !strings.contains(log, "Oj-") && !strings.contains(all, "Oj-"), "the password is in neither the log nor a request's form")

	// No updates, a script of the site's own, and the drivers are there already.
	dir, derr := os.make_directory_temp("", "orcjo-test-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	p, b = win_pve_make()
	b.def.updates = false
	b.def.provision = fmt.tprintf("%s/tools.ps1", dir)
	testing.expect(t, os.write_entire_file(b.def.provision, "Write-Output 'tools'\n") == nil)
	id, err = pve_build(&p, &b)
	testing.expect(t, err == "" && id == "9301", err)
	testing.expect_value(t, win_stages(), "provision extra install RESTART check settle settle sysprep")
	p, b = win_pve_make()
	b.def.updates, b.def.tools = false, {"odin"}
	id, err = pve_build(&p, &b)
	testing.expect(t, err == "" && id == "9301", err)
	testing.expect_value(t, win_stages(), "provision tools install RESTART check settle settle sysprep")
	contains(t, strings.join(b.lines[:], "\n", context.temp_allocator), "installing the tools: odin")
	testing.expect(t, !strings.contains(strings.join(wf.calls[:], "\n", context.temp_allocator), "download-url"))

	// Windows Update that never has enough: the build goes on after the last round.
	p, b = win_pve_make()
	wf.update_restarts = 100
	id, err = pve_build(&p, &b)
	testing.expect(t, err == "" && id == "9301", err)
	testing.expect_value(t, wf.updates, WIN_UPDATE_ROUNDS)
	contains(t, strings.join(b.lines[:], "\n", context.temp_allocator), "still offers updates after 6 rounds")
}

@(test)
test_pve_windows_build_fails :: proc(t: ^testing.T) {
	// No Windows ISO: nothing is made or uploaded.
	p, b := win_pve_make()
	wf.no_windows = true
	_, err := pve_build(&p, &b)
	testing.expect_value(t, err, "the Windows ISO win.iso is not on storage local of node pve3: put it there as an ISO image")
	testing.expect_value(t, len(wf.calls), 1)

	// Stopped: the same.
	p, b = win_pve_make()
	b.stop = true
	_, err = pve_build(&p, &b)
	testing.expect_value(t, err, BUILD_STOPPED)
	testing.expect_value(t, len(wf.calls), 1)

	// The token may not press keys: the error says what it needs; the VM goes, then the answer file.
	p, b = win_pve_make()
	wf.keys_refused = true
	_, err = pve_build(&p, &b)
	testing.expect(t, strings.contains(err, "the token needs VM.Console") && strings.contains(err, "HTTP 403"), err)
	at := win_call(t, "POST nodes/pve3/qemu/9301/status/stop")
	at = win_call(t, "DELETE nodes/pve3/qemu/9301?", at)
	win_call(t, "DELETE nodes/pve3/storage/local/content/local:iso/orcjo-unattend-win.iso", at)
	testing.expect_value(t, len(wf.guest), 0)

	// The key presses miss the prompt: the VM is started again, up to three times in all.
	presses :: proc() -> int {
		return strings.count(strings.join(wf.calls[:], "\n", context.temp_allocator), "/sendkey key=ret")
	}
	p, b = win_pve_make()
	wf.missed_starts = 1
	_, err = pve_build(&p, &b)
	testing.expect_value(t, err, "")
	testing.expect(t, presses() == 2 * WIN_KEY_PRESSES && wf.resets == 1)
	testing.expect(t, strings.contains(strings.join(b.lines[:], "\n", context.temp_allocator), "Starting the VM again"))
	p, b = win_pve_make()
	wf.missed_starts = 100
	_, err = pve_build(&p, &b)
	testing.expect(t, strings.contains(err, "the Windows installer did not start in 3 tries"), err)
	testing.expect(t, presses() == 3 * WIN_KEY_PRESSES && wf.resets == 2)
	looks := strings.count(strings.join(wf.calls[:], "\n", context.temp_allocator), "GET nodes/pve3/qemu/9301/status/current")
	testing.expect(t, looks >= (1 + 2 + 3) * WIN_BOOT_CHECKS, "a later try allows more time")
	win_call(t, "DELETE nodes/pve3/qemu/9301?")

	// Where nobody says what is written, the build goes on as if all were well.
	p, b = win_pve_make()
	wf.missed_starts, wf.no_disk_stats = 100, true
	_, err = pve_build(&p, &b)
	testing.expect_value(t, err, "")
	testing.expect(t, presses() == WIN_KEY_PRESSES && wf.resets == 0)

	// A key press met Setup's Cancel button: it asks whether to quit and writes nothing. One Enter.
	HANGS :: "Windows Setup writes nothing any more"
	p, b = win_pve_make()
	wf.question = true
	_, err = pve_build(&p, &b)
	testing.expect_value(t, err, "")
	testing.expect_value(t, presses(), WIN_KEY_PRESSES + 1)
	testing.expect(t, strings.contains(strings.join(b.lines[:], "\n", context.temp_allocator), HANGS))

	// A long installation that goes on writing gets none.
	p, b = win_pve_make()
	wf.agent_after = 4 * WIN_STALL_CHECKS
	_, err = pve_build(&p, &b)
	testing.expect_value(t, err, "")
	testing.expect_value(t, presses(), WIN_KEY_PRESSES)
	testing.expect(t, !strings.contains(strings.join(b.lines[:], "\n", context.temp_allocator), HANGS))

	// Sysprep that comes back has failed: no template, and the log has what it said.
	p, b = win_pve_make()
	wf.sysprep_fails = true
	_, err = pve_build(&p, &b)
	testing.expect_value(t, err, "sysprep failed: see the build's log")
	all := strings.join(wf.calls[:], "\n", context.temp_allocator)
	at = win_call(t, "POST nodes/pve3/qemu/9301/status/stop")
	win_call(t, "DELETE nodes/pve3/qemu/9301?", at)
	testing.expect(t, !strings.contains(all, "/template") && !strings.contains(all, "orcjo-template"), all)
	testing.expect(t, strings.contains(strings.join(b.lines[:], "\n", context.temp_allocator), "sysprep said no"))
}

// ---- libvirt ----

@(private = "file")
win_virsh :: proc(command: []string, stdin: string, timeout: int) -> (stdout, stderr: string, code: int, err: string) {
	line := strings.join(command, " ", context.temp_allocator)
	_, _, args := strings.partition(line, "libvirt-sock ")
	word := command[6] if len(command) > 6 else ""
	note := stdin
	if word == "vol-upload" {
		note = fmt.tprintf("%d bytes%s", len(stdin), " of an image with the answer file" if strings.contains(stdin, "ORCJO_UNATTEND") else "")
	}
	append(&wf.calls, fmt.tprintf("%s | %s", args, note))
	switch word {
	case "pool-dumpxml":
		return "<pool type='dir'>\n  <name>pool1</name>\n  <target>\n    <path>/pool</path>\n  </target>\n</pool>\n", "", 0, ""
	case "vol-path":
		name := command[7]
		if (name == "win.iso" && wf.no_windows) || (name == VIRTIO_ISO && wf.no_virtio) {
			return "", fmt.tprintf("error: failed to get vol '%s'\nerror: Storage volume not found: no storage vol with matching path '%s'\n", name, name), 1, ""
		}
		return fmt.tprintf("/pool/%s\n", name), "", 0, ""
	case "domstate":
		return "shut off\n" if wf.off else "running\n", "", 0, ""
	case "domblkstat":
		return fmt.tprintf("vda rd_req 10\nvda rd_bytes 5000\nvda wr_req 2\nvda wr_bytes %d\nvda flush_operations 0\n\n", win_written()), "", 0, ""
	case "reset":
		wf.resets += 1
	case "send-key":
		wf.presses += 1
	case "qemu-agent-command":
		Exec :: struct {
			execute:   string,
			arguments: struct {
				path: string,
				arg:  []string,
				pid:  int,
			},
		}
		asked: Exec
		if json.unmarshal(transmute([]u8)command[8], &asked, allocator = context.temp_allocator) != nil {
			return "", "error: bad JSON\n", 1, ""
		}
		if asked.execute == "guest-exec-status" {
			r := wf.results[asked.arguments.pid]
			out := base64.encode(transmute([]u8)r.out, allocator = context.temp_allocator)
			return fmt.tprintf(`{{"return":{{"exitcode":%d,"out-data":"%s","exited":true}}}}`, r.code, out), "", 0, ""
		}
		argv := make([dynamic]string, context.temp_allocator)
		append(&argv, asked.arguments.path)
		append(&argv, ..asked.arguments.arg)
		out, exit, ran := win_fake_guest(strings.join(argv[:], " ", context.temp_allocator))
		if !ran {
			return "", "error: Guest agent is not responding: QEMU guest agent is not connected\n", 1, ""
		}
		wf.pid += 1
		wf.results[wf.pid] = {out, exit}
		return fmt.tprintf(`{{"return":{{"pid":%d}}}}`, wf.pid), "", 0, ""
	}
	return "", "", 0, ""
}

@(private = "file")
win_site :: proc(req: Http_Request) -> (Http_Response, string) {
	append(&wf.calls, fmt.tprintf("GET %s", req.url))
	if req.url != VIRTIO_URL || !req.follow || req.stream == nil {
		return {status = 404}, ""
	}
	req.stream(transmute([]u8)string("not the drivers"), req.user)
	return {status = 200}, ""
}

@(private = "file")
win_lv_make :: proc(t: ^testing.T) -> (p: Provider, b: Build, dir: string) {
	derr: os.Error
	dir, derr = os.make_directory_temp("", "orcjo-test-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	lv := new(Libvirt, context.temp_allocator)
	lv^ = Libvirt{socket = {local = "/libvirt-sock"}, mode = "session", storage_pool = "pool1", run = win_virsh, transport = win_site, scratch = dir}
	win_fake_reset()
	return Provider{name = "ama", type = &libvirt_provider, data = lv}, Build{def = win_definition(), quick = true, lines = make([dynamic]string, context.temp_allocator)}, dir
}

@(test)
test_libvirt_windows_build :: proc(t: ^testing.T) {
	p, b, dir := win_lv_make(t)
	defer os.remove_all(dir)
	wf.update_restarts = 1
	id, err := lv_build(&p, &b)
	testing.expect_value(t, err, "")
	testing.expect(t, strings.has_prefix(id, "orcjo-win-20") && len(id) == len("orcjo-win-20261218-213000"), id)
	all := strings.join(wf.calls[:], "\n", context.temp_allocator)
	disk := fmt.tprintf("%s.qcow2", id)

	// Both ISOs are in the pool. The domain comes first, with the build's tags and the three CDs.
	at := win_call(t, "vol-path win.iso --pool pool1")
	at = win_call(t, fmt.tprintf("vol-path %s --pool pool1", VIRTIO_ISO), at)
	at = win_call(t, "define /dev/stdin | <domain type='kvm'>", at)
	build := wf.calls[at]
	for want in ([]string {
		fmt.tprintf("<name>%s</name>", id),
		"<orcjo:tags xmlns:orcjo='urn:orcjo:tags'>orcjo-build;d-win</orcjo:tags>",
		"<memory unit='MiB'>16384</memory>",
		"<vcpu>8</vcpu>",
		"<os firmware='efi'>",
		"<feature enabled='no' name='secure-boot'/>",
		"<hyperv mode='custom'>",
		"<clock offset='utc'>",
		fmt.tprintf("<source file='/pool/%s'/>\n      <target dev='vda' bus='virtio'/>\n      <boot order='1'/>", disk),
		"<source file='/pool/win.iso'/>\n      <target dev='sda' bus='sata'/>\n      <readonly/>\n      <boot order='2'/>",
		fmt.tprintf("<source file='/pool/%s'/>\n      <target dev='sdb' bus='sata'/>\n      <readonly/>\n    </disk>", VIRTIO_ISO),
		"<source file='/pool/orcjo-unattend-win.iso'/>\n      <target dev='sdc' bus='sata'/>",
		"<interface type='user'><backend type='passt'/><model type='virtio'/>",
		"org.qemu.guest_agent.0",
		"<video><model type='vga'/></video>",
	}) {
		testing.expectf(t, strings.contains(build, want), "%q is not in %q", want, build)
	}
	testing.expect(t, !strings.contains(build, "tpm"), "a clone could not have the template's TPM")
	uuid := between(build, "<uuid>", "</uuid>")
	testing.expect(t, len(uuid) == 36, uuid)
	at = win_call(t, fmt.tprintf("vol-create-as pool1 %s 120G --format qcow2", disk), at)
	// The answer file: one left behind goes first.
	at = win_call(t, "vol-delete orcjo-unattend-win.iso --pool pool1", at)
	at = win_call(t, "vol-create-as pool1 orcjo-unattend-win.iso ", at)
	at = win_call(t, "vol-upload orcjo-unattend-win.iso /dev/stdin --pool pool1 | ", at)
	testing.expect(t, strings.has_suffix(wf.calls[at], "of an image with the answer file"), wf.calls[at])
	at = win_call(t, fmt.tprintf("start %s", id), at)
	at = win_call(t, fmt.tprintf("send-key %s KEY_ENTER", id), at)
	testing.expect_value(t, strings.count(all, "KEY_ENTER"), WIN_KEY_PRESSES)
	// Windows is set up: the answer file leaves the drive and the pool, before anything else runs.
	at = win_call(t, fmt.tprintf("change-media %s sdc --eject --live --config", id), at)
	at = win_call(t, "vol-delete orcjo-unattend-win.iso --pool pool1", at)
	testing.expect_value(t, win_stages(), "update RESTART update provision install RESTART check settle settle sysprep")
	at = win_call(t, fmt.tprintf("domstate %s", id), at)
	// The template's definition: the same UUID, no CDs, the build's tags until the very end.
	at = win_call(t, "define /dev/stdin | <domain type='kvm'>", at)
	template := wf.calls[at]
	for want in ([]string {
		fmt.tprintf("<name>%s</name>", id),
		fmt.tprintf("<uuid>%s</uuid>", uuid),
		"<orcjo:tags xmlns:orcjo='urn:orcjo:tags'>orcjo-build;d-win<",
		"<description>OrcJo windows-2025 template, built by OrcJo on 20",
		fmt.tprintf("<source file='/pool/%s'/>", disk),
	}) {
		testing.expectf(t, strings.contains(template, want), "%q is not in %q", want, template)
	}
	testing.expect(t, !strings.contains(template, "cdrom") && !strings.contains(template, "orcjo-template") && !strings.contains(template, ".iso"), template)
	at = win_call(t, fmt.tprintf("metadata %s urn:orcjo:tags --live --config --key orcjo --set <tags>orcjo-template;d-win;b-1", id), at)
	testing.expect_value(t, strings.count(all, "vol-delete orcjo-unattend-win.iso"), 2)
	testing.expect(t, !strings.contains(all, "undefine") && !strings.contains(all, "destroy") && !strings.contains(all, fmt.tprintf("vol-delete %s", disk)) && !strings.contains(all, "GET https://"), all)
	log := strings.join(b.lines[:], "\n", context.temp_allocator)
	for want in ([]string{"Windows installs itself", "Windows is installed", "Windows Update, round 2", "did provision", "did check", "generalized and powered off"}) {
		testing.expectf(t, strings.contains(log, want), "%q is not in %q", want, log)
	}
	testing.expect(t, !strings.contains(log, "Oj-") && strings.count(all, "Oj-") == 0, "the password is in neither the log nor a command line")
	// A pool can use it as it is.
	definition, built, tagged := parse_template_tags(between(wf.calls[at], "<tags>", "</tags>"))
	testing.expect(t, tagged && definition == "win" && abs(built - time.time_to_unix(time.now())) < 60, wf.calls[at])

	// The host's own libvirt: a network of the host.
	system := lv_windows_xml({name = "a", system = true, disk = "/d"}, nil)
	testing.expect(t, strings.contains(system, "<interface type='network'><source network='default'/>") && !strings.contains(system, "<backend type='passt'/>"), system)
}

@(test)
test_libvirt_windows_build_fails :: proc(t: ^testing.T) {
	// No Windows ISO, also after libvirt looked again: nothing is made.
	p, b, dir := win_lv_make(t)
	defer os.remove_all(dir)
	wf.no_windows = true
	_, err := lv_build(&p, &b)
	testing.expect_value(t, err, "the Windows ISO win.iso is not in storage pool pool1 (/pool): put it there")
	all := strings.join(wf.calls[:], "\n", context.temp_allocator)
	testing.expect(t, strings.count(all, "vol-path win.iso") == 2 && strings.count(all, "pool-refresh pool1") == 1 && !strings.contains(all, "define"), all)

	// The drivers are missing, and what the site serves is not them: nothing is made, nothing stays.
	p, b, _ = win_lv_make(t)
	lv_of(&p).scratch = dir
	wf.no_virtio = true
	_, err = lv_build(&p, &b)
	testing.expect(t, strings.has_prefix(err, fmt.tprintf("downloading the virtio-win drivers: the file from %s is not the one expected", VIRTIO_URL)), err)
	all = strings.join(wf.calls[:], "\n", context.temp_allocator)
	testing.expect(t, strings.contains(all, fmt.tprintf("GET %s", VIRTIO_URL)) && !strings.contains(all, "define") && !strings.contains(all, "vol-create-as"), all)
	files, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	testing.expect_value(t, len(files), 0)

	// The key presses miss the prompt once: the VM is started again.
	p, b, _ = win_lv_make(t)
	lv_of(&p).scratch = dir
	wf.missed_starts = 1
	id: string
	id, err = lv_build(&p, &b)
	testing.expect_value(t, err, "")
	win_call(t, fmt.tprintf("domblkstat %s vda", id))
	win_call(t, fmt.tprintf("reset %s", id))
	testing.expect_value(t, strings.count(strings.join(wf.calls[:], "\n", context.temp_allocator), "KEY_ENTER"), 2 * WIN_KEY_PRESSES)

	// Setup asks whether to quit: one more Enter.
	p, b, _ = win_lv_make(t)
	lv_of(&p).scratch = dir
	wf.question = true
	_, err = lv_build(&p, &b)
	testing.expect_value(t, err, "")
	testing.expect_value(t, wf.presses, WIN_KEY_PRESSES + 1)

	// Sysprep fails: the domain goes with its disk, and the answer file's image is not left.
	p, b, _ = win_lv_make(t)
	lv_of(&p).scratch = dir
	wf.sysprep_fails = true
	_, err = lv_build(&p, &b)
	testing.expect_value(t, err, "sysprep failed: see the build's log")
	at := win_call(t, "start orcjo-win-20")
	name := wf.calls[at][len("start "):strings.index(wf.calls[at], " |")]
	at = win_call(t, fmt.tprintf("destroy %s", name), at)
	at = win_call(t, fmt.tprintf("vol-delete %s.qcow2 --pool pool1", name), at)
	win_call(t, fmt.tprintf("undefine %s --nvram", name), at)
	all = strings.join(wf.calls[:], "\n", context.temp_allocator)
	testing.expect(t, strings.count(all, "define /dev/stdin") == 1, all)

	// Stopped: nothing is made.
	p, b, _ = win_lv_make(t)
	lv_of(&p).scratch = dir
	b.stop = true
	_, err = lv_build(&p, &b)
	testing.expect_value(t, err, BUILD_STOPPED)
	all = strings.join(wf.calls[:], "\n", context.temp_allocator)
	testing.expect(t, !strings.contains(all, "define"), all)
}
