package orcjo

import "core:encoding/ini"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

TEST_INI :: `; my servers
[forgejo]
url = https://git.example.com/
token_env = T

[provider.p] ; the cluster
type = proxmox
url = https://a:8006/
token_id_env = T
token_secret_env = T

; small jobs
[pool.a]
labels = a
max = 2   ; keep me
templates = n:1
; max_lifetime = 100
`

@(private = "file")
env :: proc(key: string) -> string {return "x"}

@(test)
test_ini_set :: proc(t: ^testing.T) {
	expect :: proc(t: ^testing.T, got, old, new: string, loc := #caller_location) {
		want, _ := strings.replace(TEST_INI, old, new, 1, context.temp_allocator)
		testing.expect_value(t, got, want, loc = loc)
	}
	expect(t, ini_set(TEST_INI, "pool.a", "max", "3"), "max = 2 ", "max = 3 ")
	expect(t, ini_set(TEST_INI, "pool.a", "max", "12"), "max = 2   ;", "max = 12  ;") // the comment keeps its column
	expect(t, ini_set(TEST_INI, "pool.a", "max", "123456"), "max = 2   ;", "max = 123456 ;")
	expect(t, ini_set(TEST_INI, "pool.a", "max", ""), "max = 2   ; keep me\n", "")
	expect(t, ini_set(TEST_INI, "pool.a", "warm", ""), "", "")
	expect(t, ini_set(TEST_INI, "pool.a", "warm", "1"), "templates = n:1\n", "templates = n:1\nwarm = 1\n")
	expect(t, ini_set(TEST_INI, "provider.p", "pool", "q"), "token_secret_env = T\n", "token_secret_env = T\npool = q\n")
	testing.expect_value(t, ini_set(TEST_INI, "orcjo", "warm", "off"), TEST_INI + "\n[orcjo]\nwarm = off\n")
	testing.expect_value(t, ini_set("", "a", "b", "c"), "[a]\nb = c\n")
	// Of two, the last one counts; taking the setting out takes both.
	testing.expect_value(t, ini_set("[a]\nb=1\nb=2\n", "a", "b", "3"), "[a]\nb=1\nb= 3\n")
	testing.expect_value(t, ini_set("[a]\nb=1\nb=2\n", "a", "b", ""), "[a]\n")
}

@(test)
test_ini_remove_section :: proc(t: ^testing.T) {
	got := ini_remove_section(TEST_INI, "provider.p")
	testing.expect(t, !strings.contains(got, "provider") && !strings.contains(got, "8006"), got)
	testing.expect(t, strings.contains(got, "token_env = T\n\n; small jobs\n[pool.a]"), got)
	got = ini_remove_section(TEST_INI, "pool.a")
	testing.expect(t, strings.has_suffix(got, "token_secret_env = T\n\n"), got) // its comments went too
	testing.expect_value(t, ini_remove_section(TEST_INI, "pool.b"), TEST_INI)
}

@(test)
test_config_warnings :: proc(t: ^testing.T) {
	testing.expect_value(t, len(config_warnings(TEST_INI)), 0)
	list := config_warnings("early = 1\n[pool.a]\nmax = 1\nMax = 2\nmax = 3\nlables = x\nnonsense\n[pools.b]\nx = 1\n[provider.p]\ntype = podman\ntoken_id_env = X\n")
	all := strings.join(list, "\n", context.temp_allocator)
	for want in ([]string{"line 1: early is above", "line 4: [pool.a] has no setting Max", "line 5: [pool.a] already has max in line 3", "has no setting lables", "line 7: not a setting", "no section [pools.b]", "line 12: [provider.p] has no setting token_id_env"}) {
		testing.expectf(t, strings.contains(all, want), "want %q in:\n%s", want, all)
	}
	testing.expect_value(t, len(list), 7)
}

// Every setting the example explains has a field in the forms.
@(test)
test_config_fields_cover_the_example :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	for line in strings.split_lines(string(#load("../orcjo.example.ini")), context.temp_allocator) {
		l := line
		if rest, ok := strings.substring_from(l, 2); ok && strings.has_prefix(l, "; ") {
			word, _, after := strings.partition(rest, " ")
			if strings.has_prefix(rest, "[") && strings.has_suffix(rest, "]") || strings.has_prefix(after, "= ") && word != "" {
				l = rest
			}
		}
		fmt.sbprintln(&b, l)
	}
	for w in config_warnings(strings.to_string(b)) {
		testing.expect(t, false, w)
	}
	testing.expect(t, strings.contains(strings.to_string(b), "\n[provider.kvm]\n") && strings.contains(strings.to_string(b), "\npids = "))
}

@(test)
test_config_needs_password :: proc(t: ^testing.T) {
	testing.expect(t, !config_needs_password(TEST_INI, ini_set(TEST_INI, "pool.a", "max", "9")))
	testing.expect(t, !config_needs_password(TEST_INI, ini_set(TEST_INI, "orcjo", "warm", "off")))
	testing.expect(t, !config_needs_password(TEST_INI, "; a comment\n" + TEST_INI))
	testing.expect(t, config_needs_password(TEST_INI, ini_set(TEST_INI, "forgejo", "url", "https://evil.test/")))
	testing.expect(t, config_needs_password(TEST_INI, ini_set(TEST_INI, "provider.p", "url", "https://evil.test/")))
	testing.expect(t, config_needs_password(TEST_INI, ini_set(TEST_INI, "web", "listen", "0.0.0.0:80")))
	testing.expect(t, config_needs_password(TEST_INI, TEST_INI + "[forgejo]\nurl = https://evil.test/\n")) // the same section twice
}

@(test)
test_config_try :: proc(t: ^testing.T) {
	o, err := config_try(TEST_INI, env)
	testing.expect(t, err == "" && len(o.pools) == 1 && o.pools[0] == "a" && o.providers[0] == "p" && !o.web.enabled, err)
	_, err = config_try(ini_set(TEST_INI, "pool.a", "templates", ""), env)
	testing.expect(t, strings.contains(err, "templates"), err)
	_, err = config_try("", env)
	testing.expect(t, err != "")
}

@(test)
test_diff_lines :: proc(t: ^testing.T) {
	show :: proc(old, new: string) -> string {
		b := strings.builder_make(context.temp_allocator)
		marks := [Diff_Kind]string{.Same = " ", .Removed = "-", .Added = "+"}
		for l in diff_lines(old, new) {
			fmt.sbprintf(&b, "%s%s|", marks[l.kind], l.text)
		}
		return strings.to_string(b)
	}
	testing.expect_value(t, show("a\nb\nc\n", "a\nb\nc\n"), " a| b| c|")
	testing.expect_value(t, show("a\nb\nc\n", "a\nx\nc\n"), " a|-b|+x| c|")
	testing.expect_value(t, show("a\nb\nc\nd\n", "b\nc\nx\nd\ne\n"), "-a| b| c|+x| d|+e|")
	testing.expect_value(t, show("a\na\n", "a\na\na\n"), " a| a|+a|")
	testing.expect_value(t, show("a\nb\n", "\n"), "-a|-b|+|")
}

@(test)
test_config_save :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "orcjo-test-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/orcjo.ini", dir)
	testing.expect(t, config_editable(path) && !os.exists(path))
	testing.expect(t, !config_editable("/proc/orcjo.ini"))
	testing.expect_value(t, config_save(path, "one\n", "two\n"), "")
	text, err := config_read(path)
	testing.expect(t, err == "" && text == "two\n", err)
	text, err = config_read(fmt.tprintf("%s.old", path))
	testing.expect(t, err == "" && text == "one\n", err)
	testing.expect(t, !os.exists(fmt.tprintf("%s.new", path)))
	testing.expect(t, config_save("/proc/orcjo.ini", "a", "b") != "")
	testing.expect_value(t, normal_text("a\r\nb\r\n\r\n"), "a\nb\n")
}

@(test)
test_config_versions :: proc(t: ^testing.T) {
	db, err := db_open(":memory:")
	testing.expect_value(t, err, "")
	defer db_close(&db)
	for v, i in ([]string{"a", "a", "b", "a"}) {
		testing.expect_value(t, config_note_version(db, v, "jo" if i > 1 else "", i64(i)), "")
	}
	list: []Config_Version
	list, err = config_versions(db, 10)
	testing.expect(t, err == "" && len(list) == 3 && list[0].at == 3 && list[0].user == "jo" && list[2].user == "", err)
	v, found, verr := config_version(db, list[1].id)
	testing.expect(t, found && verr == "" && v.text == "b")
	_, found, _ = config_version(db, 99)
	testing.expect(t, !found)
	for i in 0 ..< VERSIONS_KEPT + 5 {
		config_note_version(db, fmt.tprint(i), "", i64(i))
	}
	list, _ = config_versions(db, 1000)
	testing.expect_value(t, len(list), VERSIONS_KEPT)
}

@(test)
test_config_forms :: proc(t: ^testing.T) {
	file := Config_File{path = "/x/orcjo.ini", editable = true, supervised = true}
	c := Config_State{file = &file, text = TEST_INI}
	c.m, _ = ini.load_map_from_string(TEST_INI, context.temp_allocator)
	sent := make(map[string]string, context.temp_allocator)
	sent["f_labels"] = " b, c "
	sent["f_templates"] = "n:2"
	sent["f_max"] = ""
	f := Config_Form{section = "pool.", adding = true, name = "b", sent = sent}
	text, problem := form_apply(c, f)
	testing.expect(t, problem == "" && text == TEST_INI + "\n[pool.b]\nlabels = b, c\ntemplates = n:2\n", text)
	f.name = "a"
	_, problem = form_apply(c, f)
	testing.expect_value(t, problem, "There already is a pool a.")
	f.name = "x]\ny = 1"
	_, problem = form_apply(c, f)
	testing.expect(t, strings.contains(problem, "only use"), problem)
	f.name = "b"
	for bad in ([]string{"b ; c", "b\nmax = 100", `"b"`, "b\r"}) {
		sent["f_labels"] = bad
		f.sent = sent
		_, problem = form_apply(c, f)
		testing.expect(t, strings.contains(problem, "Labels") || bad == "b\r", fmt.tprintf("%q: %s", bad, problem))
	}

	// A provider gets its type, and a page only shows what its type has.
	page, ok := form_view(c, {section = "provider.", adding = true, type = "podman"})
	testing.expect(t, ok && strings.contains(page.live, `name="f_pids"`) && !strings.contains(page.live, `name="f_token_id_env"`))
	_, ok = form_view(c, {section = "provider.", adding = true, type = "<x>"})
	testing.expect(t, !ok)
	page, ok = form_view(c, {section = "pool.a"})
	testing.expect(t, ok && strings.contains(page.live, "p (default)"), page.live)

	// Consequences.
	s := Shared_Snapshot{}
	cur := Snapshot{}
	cur.pools = make([]Pool_View, 1, context.temp_allocator)
	cur.pools[0] = {name = "a", jobs = 2}
	s.cur = &cur
	old := Config_Outline{pools = {"a"}, scopes = {"admin"}, providers = {"p"}, web = {enabled = true, url = "https://a"}}
	new := Config_Outline{pools = {"b"}, scopes = {"admin"}, providers = {"p"}, web = {enabled = true, url = "https://b"}}
	list := config_consequences(old, new, &s)
	testing.expect(t, len(list) == 2 && strings.contains(list[0], "the 2 jobs it has now are cut off") && strings.contains(list[1], ".old"))
	testing.expect_value(t, len(config_consequences(old, old, &s)), 0)
	new = old
	new.scopes = {"orgs/x"}
	list = config_consequences(old, new, &s)
	testing.expect(t, len(list) == 1 && strings.contains(list[0], "another scope, and the 2 jobs"))
}

// The [notify] section: the form makes it, and it can be removed again.
@(test)
test_config_notify_form :: proc(t: ^testing.T) {
	file := Config_File{path = "/x/orcjo.ini", editable = true, supervised = true}
	c := Config_State{file = &file, text = TEST_INI}
	c.m, _ = ini.load_map_from_string(TEST_INI, context.temp_allocator)
	page, ok := form_view(c, {section = "notify"})
	testing.expect(t, ok && strings.contains(page.live, `name="f_url_env"`) && strings.contains(page.live, "json (default)") && !strings.contains(page.live, `name="remove"`), page.live)
	sent := make(map[string]string, context.temp_allocator)
	sent["f_url_env"] = "NOTIFY_URL"
	sent["f_format"] = "ntfy"
	text, problem := form_apply(c, {section = "notify", sent = sent})
	testing.expect(t, problem == "" && text == TEST_INI + "\n[notify]\nurl_env = NOTIFY_URL\nformat = ntfy\n", text)
	testing.expect(t, config_needs_password(TEST_INI, text))

	c.text = text
	c.m, _ = ini.load_map_from_string(text, context.temp_allocator)
	page, ok = form_view(c, {section = "notify"})
	testing.expect(t, ok && strings.contains(page.live, `name="remove"`), page.live)
	sent["remove"] = "1"
	text, problem = form_apply(c, {section = "notify", sent = sent})
	testing.expect(t, problem == "" && !strings.contains(text, "notify"), text)
	testing.expect(t, config_needs_password(c.text, text))
}

// A [template.NAME] section: added and changed with a form like a pool, but not without the
// password, and not while a build runs.
@(test)
test_config_template_forms :: proc(t: ^testing.T) {
	file := Config_File{path = "/x/orcjo.ini", editable = true, supervised = true}
	c := Config_State{file = &file, text = TEST_INI}
	c.m, _ = ini.load_map_from_string(TEST_INI, context.temp_allocator)
	page, ok := form_view(c, {section = "template.", adding = true})
	testing.expect(t, ok && strings.contains(page.live, "Add a template") && strings.contains(page.live, "<option>fedora-45</option>") && strings.contains(page.live, `name="f_rebuild"`) && strings.contains(page.live, "pools name it as @name"), page.live)

	sent := make(map[string]string, context.temp_allocator)
	sent["f_base"] = "fedora-45"
	sent["f_providers"] = "p"
	sent["f_nodes"] = "n"
	sent["f_rebuild"] = "Sun 03:00"
	sent["f_keep"] = ""
	text, problem := form_apply(c, {section = "template.", adding = true, name = "fedora-45", sent = sent})
	testing.expect(t, problem == "" && text == TEST_INI + "\n[template.fedora-45]\nbase = fedora-45\nproviders = p\nnodes = n\nrebuild = Sun 03:00\n", text)
	testing.expect(t, config_needs_password(TEST_INI, text))
	testing.expect_value(t, len(config_warnings(text)), 0)
	// The provider can't build yet: OrcJo would not start with it.
	_, err := config_try(text, env)
	testing.expect(t, strings.contains(err, "needs build_storage"), err)
	text = ini_set(ini_set(text, "provider.p", "build_storage", "local"), "provider.p", "template_ids", "9300-9399")
	outline, terr := config_try(text, env)
	testing.expect_value(t, terr, "")
	testing.expect(t, len(outline.definitions) == 1 && outline.definitions[0] == "fedora-45" && outline.scheduled[0] && outline.keep[0] == 1)
	testing.expect(t, strings.contains(config_warnings(ini_set(text, "template.fedora-45", "memory", "1"))[0], "has no setting memory"))

	// Changing and removing one.
	c.text = text
	c.m, _ = ini.load_map_from_string(text, context.temp_allocator)
	page, ok = form_view(c, {section = "template.fedora-45"})
	testing.expect(t, ok && strings.contains(page.live, "Template fedora-45") && strings.contains(page.live, `value="Sun 03:00"`) && strings.contains(page.live, "<option selected>fedora-45</option>") && strings.contains(page.live, "Remove this template"), page.live)
	clear(&sent)
	sent["f_rebuild"] = ""
	sent["f_keep"] = "3"
	changed, cproblem := form_apply(c, {section = "template.fedora-45", sent = sent})
	testing.expect(t, cproblem == "" && strings.contains(changed, "keep = 3") && !strings.contains(changed, "rebuild"), changed)
	sent["remove"] = "1"
	removed, rproblem := form_apply(c, {section = "template.fedora-45", sent = sent})
	testing.expect(t, rproblem == "" && !strings.contains(removed, "[template.") && strings.contains(removed, "template_ids"), removed)

	// The Configuration page lists it.
	view := config_view(c, "", "", nil, env, Zone{})
	testing.expect(t, strings.contains(view.live, "Templates OrcJo builds") && strings.contains(view.live, "<code>@fedora-45</code>") && strings.contains(view.live, "p (nodes n)") && strings.contains(view.live, `href="/config/edit?section=template.fedora-45"`) && strings.contains(view.live, `href="/config/add?kind=template"`), view.live)
	c.text = TEST_INI
	c.m, _ = ini.load_map_from_string(TEST_INI, context.temp_allocator)
	view = config_view(c, "", "", nil, env, Zone{})
	testing.expect(t, strings.contains(view.live, "None: the templates are built with the scripts"), view.live)

	// What a new definition and a removed one do.
	s := Shared_Snapshot{}
	old, _ := config_try(TEST_INI, env)
	list := config_consequences(old, outline, &s)
	// (and that this test's configuration has no web interface)
	testing.expect(t, len(list) == 2 && strings.contains(list[0], "OrcJo builds template fedora-45 right after the restart") && strings.contains(list[0], "with 1 before it"), list[0])
	list = config_consequences(outline, old, &s)
	testing.expect(t, len(list) == 2 && strings.contains(list[0], "OrcJo no longer builds template fedora-45"), list[0])
	manual, _ := config_try(ini_set(text, "template.fedora-45", "rebuild", ""), env)
	list = config_consequences(old, manual, &s)
	testing.expect(t, strings.contains(list[0], "when someone asks for it on the Templates page"), list[0])

	// While a template is being built the review has no button to save, but one to stop the build.
	review := review_view(c, {text = text, title = "Review the change"}, {}, &s, env)
	testing.expect(t, strings.contains(review.live, `action="/config/save"`) && strings.contains(review.live, `name="password"`), review.live)
	cur := Snapshot{}
	cur.targets = {{definition = "fedora-45", provider = "p", node = "n", building = "ab12cd34"}}
	s.cur = &cur
	review = review_view(c, {text = text, title = "Review the change"}, {}, &s, env)
	testing.expect(t, !strings.contains(review.live, `action="/config/save"`) && strings.contains(review.live, `action="/templates/builds/stop"`) && strings.contains(review.live, "Template fedora-45 is being built on p, n."), review.live)
}
