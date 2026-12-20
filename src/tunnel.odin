package orcjo

// An SSH tunnel to a Unix socket on another host, kept up by an ssh child process. Providers use
// it to talk to an API that only listens on a local socket (Podman, libvirt), without opening a
// port.
//
// The child is `ssh -L <local socket>:<remote socket> <destination> cat`, with its stdin a pipe
// held by OrcJo. When OrcJo ends, however it ends, the pipe closes, cat exits, and so does ssh.
// The tunnel is started when first needed and again whenever ssh has exited.

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

TUNNEL_START_TIMEOUT :: 15 * time.Second
TUNNEL_RETRY :: 30 * time.Second // after a failed start: callers get the error at once until then

Ssh_Tunnel :: struct {
	destination: string, // ssh://[user@]host[:port], as ssh takes it (host may be an ssh_config alias)
	remote:      string, // absolute path of the socket on that host
	config:      string, // ssh_config file (ssh -F), or "" for ssh's defaults
	mu:          sync.Mutex, // guards the rest
	dir:         string, // private directory (0700) with the local socket and ssh's messages
	running:     bool,
	process:     os.Process,
	stdin:       ^os.File, // write end of ssh's stdin
	retry_at:    time.Time,
	last_err:    string, // heap
}

// tunnel_socket returns the path of the local socket, starting the tunnel if it isn't up.
tunnel_socket :: proc(t: ^Ssh_Tunnel) -> (path: string, err: string) {
	sync.guard(&t.mu)
	if t.running {
		if _, werr := os.process_wait(t.process, 0); werr == .Timeout {
			return tunnel_path(t, "sock"), ""
		}
		log.warnf("tunnel to %s ended: %s; starting it again", t.destination, tunnel_messages(t))
		os.close(t.stdin)
		t.running = false
	}
	if time.diff(time.now(), t.retry_at) > 0 {
		return "", strings.clone(t.last_err, context.temp_allocator)
	}
	if err = tunnel_start(t); err != "" {
		t.retry_at = time.time_add(time.now(), TUNNEL_RETRY)
		delete(t.last_err)
		t.last_err = strings.clone(err)
		return "", err
	}
	return tunnel_path(t, "sock"), ""
}

// Host_Socket is a provider's Unix socket: a local one, or one on another host through a tunnel.
Host_Socket :: struct {
	local:  string, // path of a local socket, or "" to use the tunnel
	tunnel: Ssh_Tunnel,
}

// host_socket_open reads a provider section's `url` (and `ssh_config`). example is the socket's
// file name, for error messages.
host_socket_open :: proc(hs: ^Host_Socket, s: Provider_Section, example: string) -> (err: string) {
	url := section_get(s, "url")
	switch {
	case strings.has_prefix(url, "unix:///"):
		hs.local = strings.clone(url[len("unix://"):])
	case strings.has_prefix(url, "ssh://"):
		rest := url[len("ssh://"):]
		slash := strings.index_byte(rest, '/')
		// The remote path goes into ssh -L, where ':' separates.
		if slash <= 0 || slash == len(rest) - 1 || strings.contains(rest[slash:], ":") {
			return fmt.tprintf("config: [%s] url: expected ssh://[user@]host[:port]/path/to/%s, got %q", s.section, example, url)
		}
		hs.tunnel.destination = strings.clone(url[:len("ssh://") + slash])
		hs.tunnel.remote = strings.clone(rest[slash:])
		hs.tunnel.config = strings.clone(section_get(s, "ssh_config"))
	case:
		return fmt.tprintf("config: [%s] url must be ssh://host/path/to/%s or unix:///path/to/%s", s.section, example, example)
	}
	return ""
}

// host_socket_path returns the local path to connect to, starting the tunnel if need be.
host_socket_path :: proc(hs: ^Host_Socket) -> (path: string, err: string) {
	if hs.local != "" {
		return hs.local, ""
	}
	return tunnel_socket(&hs.tunnel)
}

// host_socket_forget takes away what a tunnel keeps on the disk, when OrcJo is about to end. ssh ends
// with OrcJo by itself.
host_socket_forget :: proc(hs: ^Host_Socket) {
	if hs.tunnel.dir != "" {
		_ = os.remove_all(hs.tunnel.dir)
	}
}

@(private = "file")
tunnel_path :: proc(t: ^Ssh_Tunnel, name: string) -> string {
	return fmt.tprintf("%s/%s", t.dir, name)
}

// tunnel_messages: what ssh wrote to stderr, on one line.
@(private = "file")
tunnel_messages :: proc(t: ^Ssh_Tunnel) -> string {
	data, rerr := os.read_entire_file_from_path(tunnel_path(t, "log"), context.temp_allocator)
	s := strings.trim_space(string(data))
	if rerr != nil || s == "" {
		return "ssh exited"
	}
	s, _ = strings.replace_all(s, "\r", "", context.temp_allocator)
	s, _ = strings.replace_all(s, "\n", "; ", context.temp_allocator)
	return truncate(s, 300)
}

tunnel_command :: proc(t: ^Ssh_Tunnel, local: string) -> []string {
	cmd := make([dynamic]string, 0, 24, context.temp_allocator)
	append(&cmd, "ssh")
	if t.config != "" {
		append(&cmd, "-F", t.config)
	}
	append(&cmd, "-T", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes", "-o", "ConnectTimeout=10")
	append(&cmd, "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3", "-o", "LogLevel=ERROR")
	// Its own connection: a shared one (ControlMaster) would outlive this process.
	append(&cmd, "-o", "ControlMaster=no", "-o", "ControlPath=none")
	append(&cmd, "-L", fmt.tprintf("%s:%s", local, t.remote), t.destination, "cat")
	return cmd[:]
}

@(private = "file")
tunnel_start :: proc(t: ^Ssh_Tunnel) -> (err: string) {
	if t.dir == "" {
		dir, derr := os.make_directory_temp("", "orcjo-*", context.allocator)
		if derr != nil {
			return fmt.tprintf("tunnel to %s: making a temporary directory: %v", t.destination, derr)
		}
		t.dir = dir
	}
	local := tunnel_path(t, "sock")
	_ = os.remove(local) // left over from a tunnel that ended

	messages, oerr := os.create(tunnel_path(t, "log"))
	if oerr != nil {
		return fmt.tprintf("tunnel to %s: %v", t.destination, oerr)
	}
	defer os.close(messages)
	r, w, perr := os.pipe()
	if perr != nil {
		return fmt.tprintf("tunnel to %s: pipe: %v", t.destination, perr)
	}
	defer os.close(r)
	process, serr := start_process({command = tunnel_command(t, local), stdin = r, stderr = messages})
	if serr != nil {
		os.close(w)
		return fmt.tprintf("tunnel to %s: starting ssh: %v", t.destination, serr)
	}

	// ssh makes the local socket once it has logged in.
	deadline := time.time_add(time.now(), TUNNEL_START_TIMEOUT)
	for !os.exists(local) {
		if _, werr := os.process_wait(process, 0); werr != .Timeout {
			os.close(w)
			return fmt.tprintf("tunnel to %s: %s", t.destination, tunnel_messages(t))
		}
		if time.diff(time.now(), deadline) < 0 {
			_ = os.process_kill(process)
			_, _ = os.process_wait(process)
			os.close(w)
			return fmt.tprintf("tunnel to %s: not up within %v", t.destination, TUNNEL_START_TIMEOUT)
		}
		time.sleep(50 * time.Millisecond)
	}
	t.process = process
	t.stdin = w
	t.running = true
	log.infof("tunnel to %s is up", t.destination)
	return ""
}
