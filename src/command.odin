package orcjo

// Running a command and collecting what it prints, for providers that drive a CLI tool.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/linux"

// process_mu: os.process_start may not be called from two threads at once.
process_mu: sync.Mutex

start_process :: proc(desc: os.Process_Desc) -> (os.Process, os.Error) {
	sync.guard(&process_mu)
	return os.process_start(desc)
}

// run_command runs a command with the given stdin and waits for it; after timeout seconds it is
// killed. err is set only when it could not be run or took too long; a command that fails has
// code != 0 and says why in stderr. Results use context.temp_allocator.
run_command :: proc(command: []string, stdin: string, timeout: int) -> (stdout, stderr: string, code: int, err: string) {
	name := command[0]
	// stdin is a file in memory: unlike a pipe it never blocks the writer, needs no reader (SIGPIPE),
	// and keeps secrets off the disk.
	fd, errno := linux.memfd_create("stdin", {.CLOEXEC})
	if errno != .NONE {
		return "", "", 0, fmt.tprintf("%s: memfd_create: %v", name, errno)
	}
	input := os.new_file(uintptr(fd), "stdin")
	defer os.close(input)
	if _, werr := os.write_string(input, stdin); werr != nil {
		return "", "", 0, fmt.tprintf("%s: writing its input: %v", name, werr)
	}
	if _, serr := os.seek(input, 0, .Start); serr != nil {
		return "", "", 0, fmt.tprintf("%s: writing its input: %v", name, serr)
	}
	out_r, out_w, e2 := os.pipe()
	if e2 != nil {
		return "", "", 0, fmt.tprintf("%s: pipe: %v", name, e2)
	}
	err_r, err_w, e3 := os.pipe()
	if e3 != nil {
		os.close(out_r); os.close(out_w)
		return "", "", 0, fmt.tprintf("%s: pipe: %v", name, e3)
	}
	defer os.close(out_r)
	defer os.close(err_r)

	full := make([dynamic]string, 0, len(command) + 3, context.temp_allocator)
	append(&full, "timeout", "--kill-after=2", fmt.tprintf("%d", timeout))
	append(&full, ..command)
	process, serr := start_process({command = full[:], stdin = input, stdout = out_w, stderr = err_w})
	os.close(out_w)
	os.close(err_w)
	if serr != nil {
		return "", "", 0, fmt.tprintf("%s: cannot start: %v", name, serr)
	}
	// One after the other: a command that fills stderr's pipe first would wait for us, and be
	// ended by the timeout. Those used here print a few lines there at most.
	stdout = read_to_end(out_r)
	stderr = read_to_end(err_r)
	state, perr := os.process_wait(process)
	switch {
	case perr != nil:
		return stdout, stderr, 0, fmt.tprintf("%s: wait: %v", name, perr)
	case state.exit_code == 124 || state.exit_code == 137: // timeout(1): ended, killed
		return stdout, stderr, state.exit_code, fmt.tprintf("%s: no answer within %d s", name, timeout)
	}
	return stdout, stderr, state.exit_code, ""
}

@(private = "file")
read_to_end :: proc(f: ^os.File) -> string {
	b := strings.builder_make(context.temp_allocator)
	buf: [4096]u8
	for {
		n, rerr := os.read(f, buf[:])
		strings.write_bytes(&b, buf[:max(n, 0)])
		if rerr != nil || n <= 0 {
			return strings.to_string(b)
		}
	}
}
