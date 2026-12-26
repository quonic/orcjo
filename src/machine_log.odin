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
	if err != "" {
		return "", err
	}
	if ran {
		if len(out) > MACHINE_LOG_CUT {
			_, _, out = strings.partition(out, "\n") // half a line may be half a key
		}
		return out, ""
	}
	st, serr := p.type.status(p, node, id)
	switch {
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
			if r != utf8.RUNE_ERROR && r > 0x9f && r != 0x061c && r < 0xe0000 && !(r >= 0x200b && r <= 0x200f) && !(r >= 0x2028 && r <= 0x202e) && !(r >= 0x2060 && r <= 0x206f) && r != 0xfeff {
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

// machine_log_read asks a machine for its last words. Any thread but the main one: it may take a while.
// The result is temp-allocated. why: what is wrong with the machine.
machine_log_read :: proc(d: ^Daemon, pool: Pool, node, id, handle, why: string, secret := "") -> Machine_Log {
	pr := &d.cfg.providers[pool.provider]
	m := Machine_Log{handle = handle, pool = pool.name, machine = fmt.tprintf("%s/%s", pr.name, id), node = node, why = why}
	if d.history == nil || pr.type.logs == nil {
		return m
	}
	text, err := pr.type.logs(pr, node, id, pool.os)
	m.text, m.err = machine_log_clean(text, secret), machine_log_clean(err, secret)
	if m.err != "" {
		log.debugf("vm %s: what it wrote: %s", m.machine, m.err)
	}
	if m.text == "" && m.err == "" {
		m.err = "it wrote nothing"
	}
	return m
}

// machine_log_keep puts last words into the history. silent: the machine is known not to answer, so
// that there is no log says nothing. kept: until when the machine is kept, or 0 (keep.odin).
machine_log_keep :: proc(d: ^Daemon, words: Machine_Log, silent := false, kept: i64 = 0) {
	m := words
	m.kept = kept
	if kept != 0 || m.text != "" || (m.err != "" && !silent) {
		record(d, m)
	}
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
	at:     time.Time, // when the main loop gave up on it
}

// machine_farewell reads a machine's last words and then removes it, or keeps it for a look, in a
// thread of its own. Until that is done, the machine's key is in d.leaving. Returns false if there is
// no thread to be had: then nothing has happened.
machine_farewell :: proc(d: ^Daemon, o: Owned_Vm, kind: End_Kind, reason, scope: string) -> bool {
	{
		sync.guard(&d.mu)
		key_put(&d.leaving, owned_key(d, o), true)
	}
	a := new(Farewell)
	a^ = {d = d, vm = o, kind = kind, reason = strings.clone(reason), scope = scope, at = time.now()}
	a.vm.id, a.vm.node, a.vm.pool = strings.clone(o.id), strings.clone(o.node), strings.clone(o.pool)
	a.vm.handle, a.vm.status, a.vm.template = strings.clone(o.handle), strings.clone(o.status), strings.clone(o.template)
	t := thread.create_and_start_with_poly_data(a, proc(a: ^Farewell) {
		context.logger = g_logger
		farewell(a)
		farewell_done(a)
		free_all(context.temp_allocator)
	}, self_cleanup = true)
	if t == nil {
		farewell_done(a)
		return false
	}
	return true
}

@(private = "file")
farewell :: proc(a: ^Farewell) {
	d, o := a.d, a.vm
	p, known := pool_by_name(d.cfg.pools, o.pool)
	if !known || p.provider != o.provider {
		remove_job_vm(d, o, a.kind, a.reason, a.scope)
		return
	}
	words := machine_log_read(d, p^, o.node, o.id, o.handle, a.reason)
	// That may have taken a while, in which its runner may have taken the job after all.
	if o.status == "running" && o.runner_id != 0 {
		if r, found, err := fj_get_runner(d.fj, a.scope, o.runner_id); err == "" && found && r.status == "active" {
			log.infof("vm %s: its runner works now, so it stays", owned_key(d, o))
			return
		}
	}
	// How old it is at least: what the list said, and the time since. One that is off says nothing, but
	// while its job waited for its runner it was no older than assign_timeout.
	age := job_age(o, time.time_to_unix(a.at))
	if o.status != "running" && o.assigned == 0 {
		age = i64(p.assign_timeout)
	}
	kept := machine_keep(d, p^, o, age + i64(time.duration_seconds(time.since(a.at))))
	machine_log_keep(d, words, kept = kept)
	if kept != 0 {
		record(d, Ended{vm = o, kind = a.kind, reason = a.reason})
	} else {
		remove_job_vm(d, o, a.kind, a.reason, a.scope)
	}
}

@(private = "file")
farewell_done :: proc(a: ^Farewell) {
	{
		sync.guard(&a.d.mu)
		key_drop(&a.d.leaving, owned_key(a.d, a.vm))
	}
	for s in ([?]string{a.vm.id, a.vm.node, a.vm.pool, a.vm.handle, a.vm.status, a.vm.template, a.reason}) {
		delete(s)
	}
	free(a)
}

// remove_job_vm ends a job's machine: it notes why, destroys it and deletes its runner. Any thread.
// Returns false if the machine is still there: then it is given up, and only destroy_job_vm is left
// to do.
remove_job_vm :: proc(d: ^Daemon, o: Owned_Vm, kind: End_Kind, reason, scope: string) -> (gone: bool) {
	record(d, Ended{vm = o, kind = kind, reason = reason})
	return destroy_job_vm(d, o, scope)
}

// destroy_job_vm destroys a job's machine and deletes its runner, or gives the machine up if it can't
// be destroyed. Any thread.
destroy_job_vm :: proc(d: ^Daemon, o: Owned_Vm, scope: string) -> (gone: bool) {
	key := owned_key(d, o)
	if gone = destroy_vm(d, o.provider, o.node, o.id, o.status == "running"); gone {
		sync.guard(&d.mu)
		key_drop(&d.given_up, key)
	} else {
		give_up(d, key, o.runner_id)
	}
	if o.runner_id != 0 {
		if err := fj_delete_runner(d.fj, scope, o.runner_id); err != "" {
			log.warnf("deleting runner %d: %s", o.runner_id, err)
		}
	}
	return
}
