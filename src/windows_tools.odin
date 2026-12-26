package orcjo

// Tool lists: what a Windows template gets besides Git, Node.js and forgejo-runner. A definition names
// them (`tools = odin, /etc/orcjo/our-tools.ini`): the ones OrcJo brings by their name, a site's own by
// their path. templates/windows/tools.ps1 reads them in the build VM and does the work. Here they are
// only checked, by the same rules (keep the two in step), so that a mistake shows before Windows is
// installed and not half an hour later. docs/providers.md, "Tool lists", has the format.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

WIN_TOOL_LISTS_MAX :: 9 // their file names in the VM have one digit

Tool_List :: struct {
	name: string,
	text: string,
}

win_tool_lists := []Tool_List {
	{"dotnet", #load("../templates/windows/tools/dotnet.ini", string)},
	{"go", #load("../templates/windows/tools/go.ini", string)},
	{"java", #load("../templates/windows/tools/java.ini", string)},
	{"msvc", #load("../templates/windows/tools/msvc.ini", string)},
	{"odin", #load("../templates/windows/tools/odin.ini", string)},
	{"python", #load("../templates/windows/tools/python.ini", string)},
	{"rust", #load("../templates/windows/tools/rust.ini", string)},
}

// tool_list_named: a list that OrcJo brings.
tool_list_named :: proc(name: string) -> (text: string, ok: bool) {
	for l in win_tool_lists {
		if l.name == name {
			return l.text, true
		}
	}
	return "", false
}

tool_list_names :: proc() -> string {
	names := make([]string, len(win_tool_lists), context.temp_allocator)
	for l, i in win_tool_lists {
		names[i] = l.name
	}
	return strings.join(names, ", ", context.temp_allocator)
}

// tool_list_exists says what is wrong with the name of a list in a definition: "" if nothing is.
tool_list_exists :: proc(name: string) -> (err: string) {
	if _, own := tool_list_named(name); own {
		return ""
	}
	if !strings.has_prefix(name, "/") {
		return fmt.tprintf("OrcJo has no list %q. It has: %s. Give a list of your own with its whole path", name, tool_list_names())
	}
	if !os.is_file(name) {
		return fmt.tprintf("no file %q on OrcJo's host", name)
	}
	return ""
}

// windows_tool_files reads the lists of a definition and checks them.
windows_tool_files :: proc(def: Definition) -> (files: []Image_File, err: string) {
	out := make([]Image_File, len(def.tools), context.temp_allocator)
	for name, i in def.tools {
		text, own := tool_list_named(name)
		if !own {
			data, rerr := os.read_entire_file_from_path(name, context.temp_allocator)
			if rerr != nil {
				return nil, fmt.tprintf("reading %s (the definition's tools): %v", name, rerr)
			}
			text = string(data)
		}
		if err = tool_list_check(text); err != "" {
			return nil, fmt.tprintf("the tool list %s: %s", name, err)
		}
		out[i] = {fmt.tprintf("orcjo-tools-%d.ini", i + 1), transmute([]u8)text}
	}
	return out, ""
}

@(private = "file")
Tool_Source :: enum {
	Winget,
	Url,
	Github,
}

@(private = "file")
Tool_Key :: struct {
	name: string,
	with: bit_set[Tool_Source], // the sources it goes with
}

@(private = "file")
tool_keys := []Tool_Key {
	{"winget", {.Winget}},
	{"version", {.Winget}},
	{"scope", {.Winget}},
	{"url", {.Url}},
	{"signer", {.Url}},
	{"github", {.Github}},
	{"release", {.Github}},
	{"asset", {.Github}},
	{"sha256", {.Url, .Github}},
	{"file", {.Url}},
	{"into", {.Url, .Github}},
	{"rename", {.Url, .Github}},
	{"args", {.Winget, .Url, .Github}},
	{"env", {.Winget, .Url, .Github}},
	{"path", {.Winget, .Url, .Github}},
	{"expect", {.Winget, .Url, .Github}},
	{"check", {.Winget, .Url, .Github}},
}

// tool_list_check says what is wrong with a list: "" if nothing is.
tool_list_check :: proc(text: string) -> (err: string) {
	Tool :: map[string]string
	seen := make([dynamic]string, context.temp_allocator)
	tool: Tool
	name := ""
	for line, i in strings.split_lines(strings.trim_prefix(text, "\ufeff"), context.temp_allocator) {
		t := strings.trim_space(line)
		if t == "" || t[0] == ';' || t[0] == '#' {
			continue
		}
		t = strip_comment(t)
		if t[0] == '[' {
			if name != "" {
				if err = tool_check(tool); err != "" {
					return fmt.tprintf("[%s]: %s", name, err)
				}
			}
			if t[len(t) - 1] != ']' || !valid_name(t[1:len(t) - 1]) {
				return fmt.tprintf("line %d: a tool's name may only have a-z, 0-9 and -, got %s", i + 1, t)
			}
			name = t[1:len(t) - 1]
			if slice.contains(seen[:], name) {
				return fmt.tprintf("line %d: [%s] is there twice", i + 1, name)
			}
			append(&seen, name)
			tool = make(Tool, context.temp_allocator)
			continue
		}
		equal := strings.index_byte(t, '=')
		if equal < 1 {
			return fmt.tprintf("line %d: expected [name] or setting = value, got %s", i + 1, t)
		}
		if name == "" {
			return fmt.tprintf("line %d: a setting before the first [name]", i + 1)
		}
		key, value := strings.trim_space(t[:equal]), strings.trim_space(t[equal + 1:])
		if key in tool {
			return fmt.tprintf("line %d, [%s]: %s is there twice", i + 1, name, key)
		}
		if value == "" {
			return fmt.tprintf("line %d, [%s]: %s has no value", i + 1, name, key)
		}
		tool[key] = value
	}
	if name == "" {
		return "it names no tool"
	}
	if err = tool_check(tool); err != "" {
		return fmt.tprintf("[%s]: %s", name, err)
	}
	return ""
}

@(private = "file")
tool_check :: proc(tool: map[string]string) -> (err: string) {
	context.allocator = context.temp_allocator
	// word: letters, digits and more, the first one a letter or digit.
	word :: proc(s, more: string) -> bool {
		for ch, i in s {
			switch ch {
			case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9':
			case:
				if i == 0 || !strings.contains_rune(more, ch) {
					return false
				}
			}
		}
		return s != ""
	}
	hex64 :: proc(s: string) -> bool {
		for ch in s {
			switch ch {
			case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F':
			case:
				return false
			}
		}
		return len(s) == 64
	}
	windows_path :: proc(s: string) -> bool {
		return len(s) > 3 && (s[0] | 0x20) >= 'a' && (s[0] | 0x20) <= 'z' && s[1:3] == `:\` && s[3] != '\\'
	}
	from: bit_set[Tool_Source]
	for source, name in ([Tool_Source]string{.Winget = "winget", .Url = "url", .Github = "github"}) {
		if source in tool {
			from += {name}
		}
	}
	if card(from) != 1 {
		return "it needs one of winget, url and github, and only one"
	}
	keys: for key in tool {
		for k in tool_keys {
			if k.name == key {
				if k.with & from == {} {
					return fmt.tprintf("%s does not go with %s", key, "winget" if .Winget in from else "url" if .Url in from else "github")
				}
				continue keys
			}
		}
		return fmt.tprintf("there is no setting %s", key)
	}
	if v, ok := tool["winget"]; ok && !word(v, ".+_-") {
		return fmt.tprintf("winget: not a package's ID: %s", v)
	}
	if v, ok := tool["version"]; ok && !word(v, ".+_-") {
		return fmt.tprintf("version: not a version: %s", v)
	}
	if v, ok := tool["scope"]; ok && v != "machine" && v != "any" {
		return "scope must be machine or any"
	}
	if v, ok := tool["sha256"]; ok && !hex64(v) {
		return "sha256: expected 64 hexadecimal digits"
	}
	if v, ok := tool["url"]; ok {
		host, _, path := strings.partition(strings.trim_prefix(v, "https://"), "/")
		if !strings.has_prefix(v, "https://") || host == "" || path == "" || strings.contains_any(v, " \t\"") {
			return fmt.tprintf("url: expected an https:// address, got %s", v)
		}
		if !("sha256" in tool) && !("signer" in tool) {
			return "url needs sha256, or signer for a file that changes"
		}
	}
	if v, ok := tool["github"]; ok {
		owner, _, repo := strings.partition(v, "/")
		if !word(owner, "._-") || repo == "" || !word(fmt.tprintf("x%s", repo), "._-") {
			return fmt.tprintf("github: expected OWNER/REPOSITORY, got %s", v)
		}
		if !("asset" in tool) {
			return "github needs asset: the name of the file, with * for what changes"
		}
		if r, has := tool["release"]; has && !word(r, "._+-") {
			return fmt.tprintf("release: not a release's tag: %s", r)
		}
	}
	if v, ok := tool["file"]; ok && !word(v, "._-") {
		return fmt.tprintf("file: not a file's name: %s", v)
	}
	if v, ok := tool["into"]; ok {
		if !windows_path(v) {
			return fmt.tprintf(`into: expected a directory such as C:\tool, got %s`, v)
		}
		if "args" in tool {
			return "args are for an installer, and into says that the file is none"
		}
	} else if "rename" in tool {
		return "rename goes with into"
	}
	for pair in split_list(tool["rename"]) {
		old, _, new := strings.partition(pair, "=")
		if old == "" || new == "" || strings.contains_any(old, `\/:`) || strings.contains_any(new, `=\/:`) {
			return fmt.tprintf("rename: expected OLD=NEW, got %s", pair)
		}
	}
	for pair in split_list(tool["env"]) {
		name, _, value := strings.partition(pair, "=")
		if value == "" || !word(fmt.tprintf("x%s", name), "_") || name == "" || (name[0] >= '0' && name[0] <= '9') {
			return fmt.tprintf("env: expected NAME=VALUE, got %s", pair)
		}
		if strings.equal_fold(name, "path") {
			return "env can not set PATH: use path"
		}
	}
	for key in ([]string{"path", "expect"}) {
		for p in split_list(tool[key]) {
			if !windows_path(p) {
				return fmt.tprintf(`%s: expected a whole path such as C:\tool\bin, got %s`, key, p)
			}
		}
	}
	return ""
}
