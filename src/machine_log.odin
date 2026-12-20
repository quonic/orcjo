package orcjo

// The last words of machines that failed (#44): before OrcJo destroys a machine whose launch failed,
// or whose runner never took its job, it reads the end of what the machine wrote, and the job's page
// in the web interface shows it.
//
// Reading takes as long as a sick machine makes it take, so it happens in the launch's own thread, or
// in one made for it: the poll never waits. The machine counts against its pool until it is gone.
// What comes back is a machine's word, which a job may have written: it is kept short, and cleaned
// (machine_log_clean).

import "core:fmt"
import "core:log"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

MACHINE_LOG_MAX :: 8000 // bytes kept of one machine
MACHINE_LOGS_PER_JOB :: 3 // the newest are kept
MACHINE_LOG_TIMEOUT :: 20 * time.Second // for the command in the machine
SECRET_DIGITS :: 32 // so many hexadecimal digits in a row may be a key

// Machine_Log: what a machine wrote last, or why that can't be known.
Machine_Log :: struct {
	handle, pool, machine, node: string,
	why:                         string, // what was wrong with the machine
	text:                        string,
	err:                         string,
	kept:                        i64, // until when the machine is kept (unix time), or 0 (keep.odin)
}

// What the logs procedure of a provider with VMs runs in them. The output must stay small (see
// pve_guest_run), and is cut where it may be in the middle of a line (see machine_log_result).
MACHINE_LOG_LINUX :: `{ echo "# addresses"; ip -br addr; echo "# failed units"; systemctl --failed --no-legend --plain | head -n 5; echo "# orcjo-bootstrap"; journalctl -u orcjo-bootstrap -b -n 40 --no-pager -o short-iso; } 2>&1 | tail -c 3900`
MACHINE_LOG_WINDOWS :: `$t = foreach ($f in 'bootstrap.log', 'runner.log') { if (Test-Path C:\orcjo\$f) { '# ' + $f; Get-Content C:\orcjo\$f -Tail 20 } }; $t = ($t -join [char]10); if ($t.Length -gt 3900) { $t = $t.Substring($t.Length - 3900) }; $t`
MACHINE_LOG_CUT :: 3800 // bytes; with more than this, the start may have been cut off

machine_log_command :: proc(kind: Os_Kind) -> []string {
	argv := make([dynamic]string, 0, 5, context.temp_allocator)
	switch kind {
	case .Linux: append(&argv, "/bin/sh", "-c", MACHINE_LOG_LINUX)
	case .Windows: append(&argv, "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", MACHINE_LOG_WINDOWS)
	}
	return argv[:]
}

// machine_log_result puts what a guest agent's command came to into the result of a logs procedure.
machine_log_result :: proc(p: ^Provider, node, id, output: string, ran: bool, err: string) -> (text, failed: string) {
	out := output
	st, serr := p.type.status(p, node, id)
	switch {
	case err != "": return "", err
	case ran:
		if len(out) > MACHINE_LOG_CUT {
			_, _, out = strings.partition(out, "\n") // half a line may be half a key
		}
		return out, ""
	case serr == "" && st.status == "stopped": return "", "it is off"
	case p.type.agent_ping(p, node, id): return "", "the guest agent answers, but did not take the command (on Proxmox, OrcJo's token needs VM.GuestAgent.Unrestricted for it)"
	}
	return "", "the guest agent does not answer"
}

// machine_log_clean makes a machine's output fit to keep and to show: no control characters, nothing
// that may be a key, and only the end if it is long. secret is a text that must not be in it.
machine_log_clean :: proc(text: string, secret := "", allocator := context.temp_allocator) -> string {
	text := text
	b := strings.builder_make(0, len(text), context.temp_allocator)
	for i := 0; i < len(text); {
		c := text[i]
		switch {
		case c == 0x1b: // a terminal's escape sequence: ESC [ ... letter
			i += 1
			if i < len(text) && text[i] == '[' {
				i += 1
				for i < len(text) && text[i] >= 0x20 && text[i] < 0x40 {
					i += 1
				}
				if i < len(text) && text[i] >= 0x40 && text[i] < 0x7f {
					i += 1
				}
			}
		case c == '\n' || c == '\t' || (c >= 0x20 && c < 0x7f):
			strings.write_byte(&b, c)
			i += 1
		case c < 0x80:
			i += 1
		case:
			r, n := utf8.decode_rune(text[i:])
			// Not the controls that Unicode adds, nor what turns the direction of a line around.
			if r != utf8.RUNE_ERROR && r > 0x9f && !(r >= 0x200b && r <= 0x200f) && !(r >= 0x2028 && r <= 0x202e) && !(r >= 0x2060 && r <= 0x206f) && r != 0xfeff {
				strings.write_rune(&b, r)
			}
			i += n
		}
	}
	// Only now, or what was taken out could hide a key: the runner's token and the signature in a
	// cache address are hexadecimal, and so are commits.
	text = strings.to_string(b)
	if secret != "" {
		text, _ = strings.replace_all(text, secret, "…", context.temp_allocator)
	}
	b = strings.builder_make(0, len(text), context.temp_allocator)
	for i := 0; i < len(text); {
		end := i
		for end < len(text) && hex_digit(text[end]) {
			end += 1
		}
		if end - i >= SECRET_DIGITS {
			strings.write_string(&b, "…")
			i = end
			continue
		}
		end = min(end + 1, len(text)) // with the byte after them
		strings.write_string(&b, text[i:end])
		i = end
	}
	out := strings.trim_space(strings.to_string(b))
	if len(out) > MACHINE_LOG_MAX {
		out = out[len(out) - MACHINE_LOG_MAX:]
		_, _, rest := strings.partition(out, "\n")
		out = rest if rest != "" else strings.trim_left_proc(out, proc(r: rune) -> bool {return r == utf8.RUNE_ERROR})
	}
	return strings.clone(out, allocator)
}

@(private = "file")
hex_digit :: proc(c: u8) -> bool {
	switch c {
	case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F': return true
	}
	return false
}

// machine_log_take reads the last words of a machine into the history. Any thread but the main one:
// it may take a while. silent: the machine is known not to answer, so that there is no log says nothing.
// kept: until when it is kept, or 0.
machine_log_take :: proc(d: ^Daemon, pool: Pool, node, id, handle, why: string, secret := "", silent := false, kept: i64 = 0) {
	pr := &d.cfg.providers[pool.provider]
	if d.history == nil || pr.type.logs == nil {
		return
	}
	text, err := pr.type.logs(pr, node, id, pool.os)
	text = machine_log_clean(text, secret)
	if err != "" {
		log.debugf("vm %s/%s: what it wrote: %s", pr.name, id, err)
	}
	if text == "" && silent && kept == 0 {
		return
	}
	if text == "" && err == "" {
		err = "it wrote nothing"
	}
	record(d, Machine_Log{handle = handle, pool = pool.name, machine = fmt.tprintf("%s/%s", pr.name, id), node = node, why = why, text = text, err = machine_log_clean(err, secret), kept = kept})
}

// ---- machines that the main loop gives up on ----

// machine_log_wanted: whether a machine that is removed for this reason failed at its job, so that
// what it wrote may say why. job_waiting: its job still waits for a runner.
machine_log_wanted :: proc(kind: End_Kind, job_waiting: bool) -> bool {
	#partial switch kind {
	case .Not_Taken, .Runner_Gone, .Offline: return true
	case .Finished: return job_waiting // it switched itself off without its job
	}
	return false
}

@(private = "file")
Farewell :: struct {
	d:      ^Daemon,
	vm:     Owned_Vm, // strings on the heap
	kind:   End_Kind,
	reason: string, // heap
	scope:  string, // the config's
}

// machine_farewell reads a machine's last words and then removes it, or keeps it for a look, in a
// thread of its own. Until that is done, the machine's key is in d.leaving.
machine_farewell :: proc(d: ^Daemon, o: Owned_Vm, kind: End_Kind, reason, scope: string) {
	{
		sync.guard(&d.mu)
		key_put(&d.leaving, owned_key(d, o), true)
	}
	a := new(Farewell)
	a^ = {d = d, vm = o, kind = kind, reason = strings.clone(reason), scope = scope}
	a.vm.id, a.vm.node, a.vm.pool = strings.clone(o.id), strings.clone(o.node), strings.clone(o.pool)
	a.vm.handle, a.vm.status, a.vm.template = strings.clone(o.handle), strings.clone(o.status), strings.clone(o.template)
	thread.create_and_start_with_poly_data(a, proc(a: ^Farewell) {
		context.logger = g_logger
		d, o := a.d, a.vm
		kept: i64
		if p, known := pool_by_name(d.cfg.pools, o.pool); known && p.provider == o.provider {
			kept = machine_keep(d, p^, o, job_age(o, time.time_to_unix(time.now())))
			machine_log_take(d, p^, o.node, o.id, o.handle, a.reason, kept = kept)
		}
		if kept != 0 {
			record(d, Ended{vm = o, kind = a.kind, reason = a.reason})
		} else {
			remove_job_vm(d, o, a.kind, a.reason, a.scope)
		}
		{
			sync.guard(&d.mu)
			key_drop(&d.leaving, owned_key(d, o))
		}
		for s in ([?]string{o.id, o.node, o.pool, o.handle, o.status, o.template, a.reason}) {
			delete(s)
		}
		free(a)
		free_all(context.temp_allocator)
	}, self_cleanup = true)
}

// remove_job_vm destroys a job's machine and deletes its runner. Any thread.
remove_job_vm :: proc(d: ^Daemon, o: Owned_Vm, kind: End_Kind, reason, scope: string) {
	record(d, Ended{vm = o, kind = kind, reason = reason})
	destroy_vm(d, o.provider, o.node, o.id, o.status == "running")
	if o.runner_id != 0 {
		if err := fj_delete_runner(d.fj, scope, o.runner_id); err != "" {
			log.warnf("deleting runner %d: %s", o.runner_id, err)
		}
	}
}
