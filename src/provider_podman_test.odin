package orcjo

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(private = "file", thread_local)
pod_seen: [dynamic]Http_Request
@(private = "file", thread_local)
pod_reply: Http_Response

@(private = "file")
pod_fake :: proc(req: Http_Request) -> (Http_Response, string) {
	append(&pod_seen, req)
	return pod_reply, ""
}

@(private = "file")
pod_test_provider :: proc() -> Provider {
	pod := new(Podman, context.temp_allocator)
	pod^ = Podman{socket = {local = "/run/p.sock"}, memory = 4 << 30, cpus = 1.5, pids = 100, transport = pod_fake}
	pod_seen = make([dynamic]Http_Request, context.temp_allocator)
	return Provider{name = "ama", type = &podman_provider, data = pod}
}

@(test)
test_podman_list :: proc(t: ^testing.T) {
	p := pod_test_provider()
	// Shortened from a real answer of Podman 5.8.
	pod_reply = {status = 200, sent = true, body = transmute([]u8)string(`[
{"Command":null,"ExitedAt":-62135596800,"Labels":{"io.buildah.version":"1.43.5","orcjo.tags":"orcjo-job;p-x;h-a"},"Mounts":[],"Names":["orcjo-x-1"],"StartedAt":1000,"State":"running"},
{"Labels":{"orcjo.tags":"orcjo-job;p-x;h-b"},"Names":["orcjo-x-2"],"StartedAt":-62135596800,"State":"created"},
{"Labels":{"orcjo.tags":"orcjo-job;p-x;h-c"},"Names":["orcjo-x-3"],"StartedAt":900,"State":"exited"},
{"Labels":{"orcjo.tags":"orcjo-job;p-x;h-d"},"Names":["orcjo-x-4"],"StartedAt":900,"State":"removing"}]`)}
	ms, err := pod_list(&p)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(ms), 4)
	testing.expect_value(t, ms[0].id, "orcjo-x-1")
	testing.expect_value(t, ms[0].tags, "orcjo-job;p-x;h-a")
	testing.expect(t, ms[0].status == "running" && ms[0].uptime > 0)
	testing.expect(t, ms[1].status == "stopped" && ms[1].uptime == 0)
	testing.expect_value(t, ms[2].status, "stopped")
	testing.expect_value(t, ms[3].status, "removing") // already being destroyed: not reaped again
	testing.expect_value(t, pod_seen[0].unix_socket, "/run/p.sock")
	testing.expect(t, strings.contains(pod_seen[0].url, "all=true&filters=%7B%22label%22%3A%5B%22orcjo.tags%22%5D%7D"), pod_seen[0].url)

	pod_reply = {status = 200, sent = true, body = transmute([]u8)string("[]")}
	testing.expect(t, !pod_ping(&p, "", "orcjo-x-9"))
	_, err = pod_status(&p, "", "orcjo-x-9")
	testing.expect(t, strings.contains(err, "no container"), err)
}

@(test)
test_podman_templates :: proc(t: ^testing.T) {
	// Shortened from a real answer of Podman 5.8. The second image lost its name to a newer build.
	body := `[
{"Id":"17c3","RepoTags":["localhost/orcjo-runner:fedora-45","localhost/orcjo-runner:latest"],"Created":1797465793,"Labels":{"io.buildah.version":"1.43.5","orcjo.tags":"orcjo-template;d-fedora-45;b-1797465793"}},
{"Id":"25a6","RepoTags":null,"Labels":{"orcjo.tags":"orcjo-template;d-fedora-45;b-1797000000"}},
{"Id":"63bf","RepoTags":["registry.fedoraproject.org/fedora:45"],"Labels":{"org.opencontainers.image.version":"45"}},
{"Id":"8d4a","RepoTags":["localhost/other:1"],"Labels":null}]`
	images: []Pod_Image
	testing.expect(t, json.unmarshal(transmute([]u8)string(body), &images, allocator = context.temp_allocator) == nil)
	ms := pod_templates(images)
	testing.expect_value(t, len(ms), 2)
	testing.expect_value(t, ms[0], Machine{id = "localhost/orcjo-runner:fedora-45", status = "stopped", tags = "orcjo-template;d-fedora-45;b-1797465793", template = true})
	testing.expect_value(t, ms[1].id, "localhost/orcjo-runner:latest")
	name, built, ok := template_of(ms[0])
	testing.expect(t, ok && name == "fedora-45" && built == 1797465793)

	// Names that say what OrcJo thinks of an image.
	tags := make(map[string]string, context.temp_allocator)
	tags["orcjo.tags"] = "orcjo-template;d-x;b-5"
	ms = pod_templates({{RepoTags = {"h/i:a", "h/i:a.rejected"}, Labels = tags}, {RepoTags = {"h/i:b.untested"}, Labels = tags}, {RepoTags = {"h/i:c"}, Labels = tags}})
	testing.expect_value(t, len(ms), 2)
	testing.expect(t, ms[0].id == "h/i:a" && template_rejected(ms[0].tags) && ms[1].id == "h/i:c" && !template_rejected(ms[1].tags))

	// pod_list asks for the containers, then for the images.
	p := pod_test_provider()
	pod_reply = {status = 200, sent = true, body = transmute([]u8)string(body)}
	_, err := pod_list(&p)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(pod_seen), 2)
	testing.expect(t, strings.contains(pod_seen[1].url, "/libpod/images/json?filters=%7B%22label%22%3A%5B%22orcjo.tags%22%5D%7D"), pod_seen[1].url)
}

@(test)
test_podman_create :: proc(t: ^testing.T) {
	p := pod_test_provider()
	pod_reply = {status = 201, sent = true, body = transmute([]u8)string(`{"Id":"x"}`)}
	err := pod_create(&p, {template = {id = "localhost/img:1"}, id = "orcjo-x-1", pool = "x", tags = "orcjo-job;p-x", description = "a\nb"})
	testing.expect_value(t, err, "")
	Spec :: struct {
		name, hostname, image:   string,
		init, no_new_privileges: bool,
		labels:                  map[string]string,
		resource_limits:         struct {
			memory: struct {limit, swap: i64},
			cpu:    struct {quota, period: i64},
			pids:   struct {limit: i64},
		},
	}
	s: Spec
	testing.expect(t, json.unmarshal(pod_seen[0].body, &s, allocator = context.temp_allocator) == nil)
	testing.expect(t, s.name == "orcjo-x-1" && s.hostname == "orcjo-x-1" && s.image == "localhost/img:1")
	testing.expect(t, s.init && s.no_new_privileges)
	testing.expect_value(t, s.labels["orcjo.tags"], "orcjo-job;p-x")
	testing.expect(t, s.resource_limits.memory.limit == 4 << 30 && s.resource_limits.memory.swap == 4 << 30)
	testing.expect(t, s.resource_limits.cpu.quota == 150_000 && s.resource_limits.pids.limit == 100)

	pod_reply = {status = 404, sent = true, body = transmute([]u8)string(`{"cause":"image not known","message":"no such image: localhost/nope:1: image not known","response":404}`)}
	err = pod_create(&p, {template = {id = "localhost/nope:1"}, id = "orcjo-x-2"})
	testing.expect(t, strings.contains(err, "no such image"), err)
	// Gone is as good as destroyed, but nothing can be started.
	testing.expect_value(t, pod_destroy(&p, "", "orcjo-x-2"), "")
	testing.expect(t, pod_start(&p, "", "orcjo-x-2") != "")

	a, _ := random_machine_id(&p, "lin")
	b, _ := random_machine_id(&p, "lin")
	testing.expect(t, strings.has_prefix(a, "orcjo-lin-") && len(a) == len("orcjo-lin-") + 8 && a != b, a)
}

@(test)
test_podman_write_file :: proc(t: ^testing.T) {
	p := pod_test_provider()
	pod_reply = {status = 200, sent = true}
	testing.expect_value(t, pod_write_file(&p, "", "orcjo-x-1", "/run/orcjo/token", "tok"), "")
	testing.expect(t, strings.has_suffix(pod_seen[0].url, "/containers/orcjo-x-1/archive?path=%2Frun%2Forcjo"), pod_seen[0].url)
	tar := pod_seen[0].body
	testing.expect_value(t, len(tar), 2048)
	testing.expect_value(t, string(tar[:6]), "token\x00")
	testing.expect_value(t, string(tar[124:136]), "00000000003\x00")
	testing.expect_value(t, string(tar[257:265]), "ustar\x0000")
	testing.expect_value(t, string(tar[512:515]), "tok")
	testing.expect(t, pod_write_file(&p, "", "x", "token", "") != "")
	full, ok := tar_one_file("f", make([]u8, 512, context.temp_allocator), 0)
	testing.expect(t, ok && len(full) == 4 * 512)
}

@(test)
test_podman_config :: proc(t: ^testing.T) {
	getenv :: proc(key: string) -> string {return "x"}
	load :: proc(provider, pool: string) -> (Config, string) {
		src := strings.concatenate({"[forgejo]\nurl = x\ntoken_env = FJ\n[provider.ama]\ntype = podman\n", provider, "\n[pool.a]\nlabels = a\ntemplates = localhost/orcjo-runner:ubuntu-24.04\n", pool, "\n"}, context.temp_allocator)
		return config_load(src, getenv, context.temp_allocator)
	}
	URL :: "url = ssh://orcjo@ama:2222/run/user/1001/podman/podman.sock"
	cfg, err := load(URL + "\nssh_config = /etc/orcjo/ssh_config\nmemory = 512m\ncpus = 0.5", "repos = quonic/orcjo, acme/*")
	testing.expect_value(t, err, "")
	pod := (^Podman)(cfg.providers[0].data)
	testing.expect_value(t, pod.socket.tunnel.destination, "ssh://orcjo@ama:2222")
	testing.expect_value(t, pod.socket.tunnel.remote, "/run/user/1001/podman/podman.sock")
	testing.expect_value(t, pod.memory, 512 << 20)
	testing.expect_value(t, pod.cpus, 0.5)
	testing.expect_value(t, len(cfg.pools[0].repos), 2)
	testing.expect_value(t, cfg.pools[0].templates[0].id, "localhost/orcjo-runner:ubuntu-24.04")
	cmd := strings.join(tunnel_command(&pod.socket.tunnel, "/tmp/s"), " ", context.temp_allocator)
	testing.expect(t, strings.has_prefix(cmd, "ssh -F /etc/orcjo/ssh_config ") && strings.has_suffix(cmd, "-L /tmp/s:/run/user/1001/podman/podman.sock ssh://orcjo@ama:2222 cat"), cmd)

	cfg, err = load("url = unix:///run/podman.sock", "scope = org:acme") // the scope already limits it
	testing.expect_value(t, err, "")
	testing.expect_value(t, (^Podman)(cfg.providers[0].data).socket.local, "/run/podman.sock")

	Case :: struct {
		provider, pool, want: string,
	}
	for c in ([]Case{
		{URL, "", "repos is required"},
		{URL, "repos = */*", "owner/name or owner/*"},
		{URL, "repos = a/b\nos = windows", "only runs linux"},
		{URL, "repos = a/b\nwarm = 1", "does not support warm"},
		{"url = tcp://ama:1234", "repos = a/b", "url must be"},
		{"url = ssh://ama", "repos = a/b", "expected ssh://"},
		{URL + "\nmemory = lots", "repos = a/b", "memory"},
		{URL + "\ncpus = -1", "repos = a/b", "cpus"},
	}) {
		_, err = load(c.provider, c.pool)
		testing.expectf(t, strings.contains(err, c.want), "want %q in %q", c.want, err)
	}
}

@(test)
test_podman_logs :: proc(t: ^testing.T) {
	p := pod_test_provider()
	pod_reply = {status = 200, sent = true, body = transmute([]u8)string("\x01\x00\x00\x00\x00\x00\x00\x04one\n\x02\x00\x00\x00\x00\x00\x00\x04two\n\x01\x00\x00\x00\x00\x00\xff\xffcut")}
	text, err := pod_logs(&p, "", "orcjo-x-1", .Linux)
	testing.expect(t, err == "" && text == "one\ntwo\ncut", text)
	testing.expect(t, strings.has_suffix(pod_seen[0].url, "/containers/orcjo-x-1/logs?stdout=true&stderr=true&tail=60"), pod_seen[0].url)
	testing.expect(t, pod_seen[0].body_max > 0)
	testing.expect_value(t, pod_log_text(transmute([]u8)string("plain text, longer than a header")), "plain text, longer than a header")
	testing.expect_value(t, pod_log_text(nil), "")
	pod_reply = {status = 404, sent = true, body = transmute([]u8)string(`{"message":"no such container"}`)}
	_, err = pod_logs(&p, "", "orcjo-x-1", .Linux)
	testing.expect(t, strings.contains(err, "no such container"), err)
}
