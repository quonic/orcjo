package orcjo

// Building a Windows template: the parts that are the same on every provider. The provider makes
// a VM with three CDs (Windows, the virtio-win drivers, and an ISO OrcJo writes with the answer
// file and the build's scripts), presses a key at the installer's prompt, and gives this file a
// way to run commands in the VM through the guest agent. The rest happens in the VM, in stages
// (templates/windows/build.ps1): Windows Update, the tools, the mailbox task, sysprep.
//
// templates/windows/build-*.sh build the same template from a terminal, over SSH. OrcJo has no
// network path into a VM, so its builds use the guest agent alone, and its templates get no SSH
// access (the server that Windows ships stays stopped).

import "core:crypto"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

WIN_BUILD_MEMORY :: 16384 // MiB: a job VM has its template's memory and CPUs
LINUX_BUILD_MEMORY :: 4096 // MiB
WIN_BUILD_CORES :: 8
WIN_BUILD_DISK :: 120 // GiB
WIN_UPDATE_ROUNDS :: 6 // Windows Update is asked again after each restart, at most this often
WIN_STAGES :: `C:\orcjo-build\orcjo-build.ps1` // build.ps1, where setup.ps1 puts it
WIN_KEY_PRESSES :: 25 // one a second, at the "Press any key to boot from CD or DVD" prompt
WIN_BOOT_TRIES :: 3 // how often the VM is started to meet that prompt
WIN_BOOT_CHECKS :: 48 // one every five seconds: has the installer begun to write to the disk? More at each try
WIN_BOOT_WRITTEN :: 16 << 20 // bytes; the firmware alone writes next to nothing

// Windows Setup shows a Cancel button, which has the focus. When Setup is up before the last of the
// WIN_KEY_PRESSES, Enter presses it, and Setup waits at "Are you sure you want to quit?" for ever. It
// then writes nothing, where an installation that goes on writes all the time. (Another key than Enter
// is no way out: it can open the menu of the Windows Boot Manager, which waits for Enter.)
WIN_STALL_CHECKS :: 12 // one every 15 seconds without the guest agent: that often in a row, and it hangs
WIN_STALL_WRITTEN :: 1 << 20 // bytes; less than this is nothing

// Win_Guest: how a Windows build reaches its VM.
Win_Guest :: struct {
	b:       ^Build,
	p:       ^Provider,
	node:    string,
	id:      string,
	// exec runs a program in the VM, as SYSTEM, and waits for it. ran is false if the guest agent
	// did not take the command or lost it: it is not up, or the VM is restarting or off.
	exec:    proc(g: ^Win_Guest, argv: []string, timeout: time.Duration) -> (out: string, code: int, ran: bool, err: string),
	// stopped: whether the VM is powered off.
	stopped: proc(g: ^Win_Guest) -> bool,
	// press presses Enter, written says how much the VM has written to its disks since it started
	// (ok is false if that is not known now), and reset starts it again at once.
	press:   proc(g: ^Win_Guest) -> (err: string),
	written: proc(g: ^Win_Guest) -> (bytes: i64, ok: bool),
	reset:   proc(g: ^Win_Guest) -> (err: string),
}

// windows_password makes the Administrator password of a template and of the VMs made from it.
// Windows keeps it readable in the VM (automatic logon), so it protects nothing; it is new for
// each build and kept nowhere else. Letters, digits and "-": it goes into XML unescaped.
windows_password :: proc() -> string {
	alphabet := "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789"
	r: [24]u8
	crypto.rand_bytes(r[:])
	for &ch in r {
		ch = alphabet[int(ch) % len(alphabet)]
	}
	return fmt.tprintf("Oj-%s-7q", string(r[:]))
}

// windows_unattend makes the ISO a Windows build starts with: the answer file, which Windows
// Setup finds on any drive, and the scripts, which setup.ps1 copies to the disk.
windows_unattend :: proc(def: Definition, password: string, now: time.Time) -> (image: []u8, err: string) {
	fill :: proc(text: string, pairs: ..[2]string) -> []u8 {
		out := text
		for pair in pairs {
			out, _ = strings.replace_all(out, pair[0], pair[1], context.temp_allocator)
		}
		return transmute([]u8)out
	}
	files := make([dynamic]Image_File, 0, 20, context.temp_allocator)
	append(&files,
		Image_File{"autounattend.xml", fill(BUILD_WIN_AUTOUNATTEND, {"@IMAGE_NAME@", def.base.edition}, {"@COMPUTER_NAME@", "ORCJO-BUILD"}, {"@ADMIN_PASSWORD@", password})},
		Image_File{"orcjo-setup.ps1", BUILD_WIN_SETUP},
		Image_File{"orcjo-password.txt", transmute([]u8)password},
		Image_File{"orcjo-build.ps1", BUILD_WIN_STAGES},
		Image_File{"orcjo-provision.ps1", BUILD_WIN_PROVISION},
		Image_File{"orcjo-bootstrap.ps1", BUILD_WIN_BOOTSTRAP},
		Image_File{"orcjo-install.ps1", BUILD_WIN_INSTALL},
		Image_File{"orcjo-unattend.xml", fill(BUILD_WIN_SYSPREP, {"@ADMIN_PASSWORD@", password})},
	)
	if len(def.tools) > 0 {
		lists: []Image_File
		if lists, err = windows_tool_files(def); err != "" {
			return
		}
		append(&files, Image_File{"orcjo-tools.ps1", BUILD_WIN_TOOLS})
		append(&files, ..lists)
	}
	if def.provision != "" {
		extra, rerr := os.read_entire_file_from_path(def.provision, context.temp_allocator)
		if rerr != nil {
			return nil, fmt.tprintf("reading %s (the definition's provision): %v", def.provision, rerr)
		}
		append(&files, Image_File{"orcjo-extra.ps1", extra})
	}
	return iso_image("ORCJO_UNATTEND", files[:], now)
}

@(private = "file")
win_stage :: proc(g: ^Win_Guest, stage: string, timeout: time.Duration) -> (out: string, code: int, ran: bool, err: string) {
	return g.exec(g, {"powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", WIN_STAGES, stage}, timeout)
}

// win_run runs a stage that the guest agent must take: it waits for the agent for a while, as
// after a restart. What the stage wrote goes into the build's log.
@(private = "file")
win_run :: proc(g: ^Win_Guest, stage: string, timeout: time.Duration) -> (code: int, err: string) {
	asked := time.now()
	for {
		out, c, ran, rerr := win_stage(g, stage, timeout)
		if rerr != "" {
			return 0, rerr if rerr == BUILD_STOPPED else fmt.tprintf("stage %s: %s", stage, rerr)
		}
		if ran {
			build_output(g.b, out)
			return c, ""
		}
		if time.since(asked) > 15 * time.Minute {
			return 0, fmt.tprintf("stage %s: the guest agent does not answer", stage)
		}
		if !build_wait(g.b, 10 * time.Second) {
			return 0, BUILD_STOPPED
		}
	}
}

// win_must runs a stage that has to end with status 0.
@(private = "file")
win_must :: proc(g: ^Win_Guest, stage: string, timeout: time.Duration) -> string {
	code, err := win_run(g, stage, timeout)
	if err == "" && code != 0 {
		return fmt.tprintf("stage %s failed (status %d): see the build's log", stage, code)
	}
	return err
}

// windows_restart restarts Windows and waits until it is back: by the time it started, not by
// the agent going away, which a quick restart may never show.
@(private = "file")
windows_restart :: proc(g: ^Win_Guest, limit: time.Duration) -> string {
	before, code, ran, err := win_stage(g, "boot", time.Minute)
	if err != "" || !ran || code != 0 {
		return err if err != "" else "could not read when Windows started"
	}
	if _, _, ran, err = g.exec(g, {"shutdown.exe", "/r", "/t", "5", "/f"}, time.Minute); err != "" || !ran {
		return err if err != "" else "could not restart Windows"
	}
	asked := time.now()
	for {
		if !build_wait(g.b, 10 * time.Second) {
			return BUILD_STOPPED
		}
		now, c, answered, rerr := win_stage(g, "boot", time.Minute)
		if rerr == BUILD_STOPPED {
			return rerr
		}
		if rerr == "" && answered && c == 0 && strings.trim_space(now) != "" && strings.trim_space(now) != strings.trim_space(before) {
			return ""
		}
		if time.since(asked) > limit {
			return "Windows did not come back from a restart"
		}
	}
}

// windows_boot_installer gets a VM that was just started past the prompt of the ISO's loader, "Press
// any key to boot from CD or DVD". It is there for five seconds, at a time that depends on the
// firmware, and once it is missed the VM stays where it is. So this looks whether the installer
// writes to the disk, and starts the VM again if it does not.
windows_boot_installer :: proc(g: ^Win_Guest) -> (err: string) {
	for try := 1;; try += 1 {
		pressed := false
		key_err: string
		for _ in 0 ..< WIN_KEY_PRESSES {
			if perr := g.press(g); perr == "" {
				pressed = true
			} else {
				key_err = perr
			}
			if !build_wait(g.b, time.Second) {
				return BUILD_STOPPED
			}
		}
		if !pressed {
			return fmt.tprintf("could not press a key at the installer's prompt: %s", key_err)
		}
		known := false
		for _ in 0 ..< try * WIN_BOOT_CHECKS { // a slow host may need longer than the first time allows
			bytes, ok := g.written(g)
			if ok && bytes >= WIN_BOOT_WRITTEN {
				return ""
			}
			known |= ok
			if !build_wait(g.b, 5 * time.Second) {
				return BUILD_STOPPED
			}
		}
		if !known {
			return "" // the provider can't say: go on, and wait for Windows
		}
		if try == WIN_BOOT_TRIES {
			return fmt.tprintf("the Windows installer did not start in %d tries: nothing is written to the disk. Is the ISO one to install Windows from?", WIN_BOOT_TRIES)
		}
		build_log(g.b, "the installer did not start: it waits for a key for five seconds only. Starting the VM again")
		if err = g.reset(g); err != "" {
			return fmt.tprintf("starting the VM again: %s", err)
		}
	}
}

// windows_wait_install waits for Windows Setup and setup.ps1, which installs the guest agent
// partway and writes its marker last. Should Setup hang at its question whether to quit, this presses
// Enter: "No" has the focus there. If it was no such question, Enter can open it, and the next one
// closes it again.
windows_wait_install :: proc(g: ^Win_Guest) -> string {
	started := time.now()
	base := i64(-1) // what was written when the installation last went on
	idle := 0 // checks since then
	for {
		_, code, ran, err := g.exec(g, {"cmd.exe", "/c", `if exist C:\orcjo-setup.done (exit 0) else (exit 1)`}, time.Minute)
		if err != "" {
			return err
		}
		if ran && code == 0 {
			return ""
		}
		if time.since(started) > 90 * time.Minute {
			if out, _, shown, _ := g.exec(g, {"powershell.exe", "-NoProfile", "-Command", `Get-Content C:\orcjo-setup.log -Tail 30`}, time.Minute); shown {
				build_output(g.b, out)
			}
			return "Windows was not installed and set up in 90 minutes"
		}
		if ran {
			base, idle = -1, 0 // the agent is there: Setup is over
		} else if bytes, ok := g.written(g); ok {
			// Less than before: the count began again.
			if base < 0 || bytes < base || bytes - base >= WIN_STALL_WRITTEN {
				base, idle = bytes, 0
			} else {
				idle += 1
			}
			if idle >= WIN_STALL_CHECKS {
				build_log(g.b, "Windows Setup writes nothing any more: it may be asking whether to quit. Pressing Enter")
				if perr := g.press(g); perr != "" {
					build_log(g.b, "could not press Enter: %s", perr)
				}
				idle = 0
			}
		}
		if !build_wait(g.b, 15 * time.Second) {
			return BUILD_STOPPED
		}
	}
}

// windows_provision: what makes the installed Windows a runner's machine. Updates come first, so
// that everything after them is installed into the patched system.
windows_provision :: proc(g: ^Win_Guest) -> (err: string) {
	b := g.b
	if b.def.updates {
		for round := 1;; round += 1 {
			build_log(b, "Windows Update, round %d", round)
			code: int
			if code, err = win_run(g, "update", 4 * time.Hour); err != "" {
				return
			}
			if code == 0 {
				break
			}
			if code != 10 {
				return "Windows Update failed: see the build's log"
			}
			build_log(b, "restarting to finish the updates")
			if err = windows_restart(g, 90 * time.Minute); err != "" {
				return
			}
			if round == WIN_UPDATE_ROUNDS {
				build_log(b, "Windows Update still offers updates after %d rounds; going on without them", round)
				break
			}
		}
	}
	build_log(b, "installing Git, Node.js and forgejo-runner")
	if err = win_must(g, "provision", time.Hour); err != "" {
		return
	}
	if len(b.def.tools) > 0 {
		build_log(b, "installing the tools: %s", strings.join(b.def.tools, ", ", context.temp_allocator))
		if err = win_must(g, "tools", 3 * time.Hour); err != "" {
			return
		}
	}
	if b.def.provision != "" {
		build_log(b, "running %s", b.def.provision)
		if err = win_must(g, "extra", 3 * time.Hour); err != "" {
			return
		}
	}
	if err = win_must(g, "install", 10 * time.Minute); err != "" {
		return
	}
	build_log(b, "restarting; the mailbox task must start at the logon")
	if err = windows_restart(g, 30 * time.Minute); err != "" {
		return
	}
	started := time.now()
	for {
		code: int
		if code, err = win_run(g, "check", 2 * time.Minute); err != "" {
			return
		}
		if code == 0 {
			return ""
		}
		if time.since(started) > 10 * time.Minute {
			return "the mailbox task did not start at the logon"
		}
		if !build_wait(b, 10 * time.Second) {
			return BUILD_STOPPED
		}
	}
}

// windows_generalize waits until Windows has done its one-off work, then runs sysprep, which
// powers the VM off. Every VM made from the template then starts as a new machine.
windows_generalize :: proc(g: ^Win_Guest) -> (err: string) {
	b := g.b
	build_log(b, "waiting for Windows to settle")
	started := time.now()
	for {
		code: int
		if code, err = win_run(g, "settle", 5 * time.Minute); err != "" {
			return
		}
		if code == 0 {
			break
		}
		if time.since(started) > time.Hour {
			return "Windows did not settle in an hour"
		}
		if !build_wait(b, 15 * time.Second) {
			return BUILD_STOPPED
		}
	}
	build_log(b, "sysprep")
	// The stage ends with the VM's power, and the agent with it: an answer means it failed.
	out, _, ran, serr := win_stage(g, "sysprep", 40 * time.Minute)
	if serr == BUILD_STOPPED {
		return serr
	}
	if ran && !g.stopped(g) {
		build_output(b, out)
		return "sysprep failed: see the build's log"
	}
	asked := time.now()
	for !g.stopped(g) {
		if time.since(asked) > 30 * time.Minute {
			return "sysprep did not power the VM off"
		}
		if !build_wait(b, 10 * time.Second) {
			return BUILD_STOPPED
		}
	}
	build_log(b, "generalized and powered off")
	return ""
}
