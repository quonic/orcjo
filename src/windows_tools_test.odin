package orcjo

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_tool_lists_of_orcjo :: proc(t: ^testing.T) {
	names := make([dynamic]string, context.temp_allocator)
	for l in win_tool_lists {
		testing.expect_value(t, tool_list_check(l.text), "")
		append(&names, l.name)
	}
	// All of the directory's, and the configuration form names them.
	infos, err := os.read_all_directory_by_path(#directory + "/../templates/windows/tools", context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect_value(t, len(infos), len(win_tool_lists))
	help := ""
	for f in template_fields {
		if f.key == "tools" {
			help = f.help
		}
	}
	testing.expect(t, strings.contains(help, tool_list_names()), help)
	// The lists that link with MSVC install it just as msvc.ini does.
	msvc, _ := tool_list_named("msvc")
	msvc = msvc[strings.index(msvc, "[msvc]"):]
	for name in ([]string{"odin", "rust"}) {
		text, ok := tool_list_named(name)
		testing.expect(t, ok && strings.contains(text, msvc), name)
	}
}

@(test)
test_tool_list_check :: proc(t: ^testing.T) {
	SHA :: "0dc87b5146cae6cc2f7dd73ba0c44d5937cdbb50b3937d6a5bb3b9a8f303876b"
	good := []string {
		"[a]\nwinget = GoLang.Go",
		"\ufeff; mine\r\n\r\n[a-1]\r\nwinget=Notepad++.Notepad++ ; a comment\r\nversion = 8.8.1\r\nscope = any\r\nargs = /D=\"C:\\x y\"\r\n[b]\r\nwinget = B.B\r\n",
		"[a]\nurl = https://example.org/a.msi\nsha256 = " + SHA,
		"[a]\nurl = https://example.org/get?a=b;c#d\nsigner = Example, Inc.\nfile = a.exe\nargs = /S\nenv = A=1, B_2=x=y\npath = C:\\a\\bin, d:\\b\nexpect = C:\\a\\*\\a.exe\ncheck = a --version && b",
		"[a]\ngithub = o/r.x\nasset = a-*.zip\nrelease = v1.0+b\ninto = C:\\a\nrename = a-1.exe=a.exe, b=c",
		"[a]\ngithub = o/r\nasset = a.exe\nsha256 = " + SHA + "\nargs = /S",
	}
	for text in good {
		testing.expect_value(t, tool_list_check(text), "")
	}
	bad := [][2]string {
		{"", "it names no tool"},
		{"; [a]", "it names no tool"},
		{"winget = A.B", "line 1: a setting before the first [name]"},
		{"[a]", "[a]: it needs one of winget, url and github"},
		{"[a]\n[b]\nwinget = B.B", "[a]: it needs one of"},
		{"[a]\nwinget = A.B\ngithub = o/r\nasset = x", "and only one"},
		{"[A]\nwinget = A.B", "line 1: a tool's name may only"},
		{"[a\nwinget = A.B", "line 1: a tool's name may only"},
		{"[a]\nwinget = A.B\n[a]\nwinget = A.B", "line 3: [a] is there twice"},
		{"[a]\nwinget", "line 2: expected [name] or setting = value"},
		{"[a]\nwinget =", "line 2, [a]: winget has no value"},
		{"[a]\nwinget = A.B\nwinget = A.C", "line 3, [a]: winget is there twice"},
		{"[a]\nwinget = A.B\ncolour = red", "there is no setting colour"},
		{"[a]\nwinget = A.B\nname = red", "there is no setting name"},
		{"[a]\nwinget = A.B\nArgs = red", "there is no setting Args"},
		{"[a]\nwinget = A.B\ninto = C:\\a", "into does not go with winget"},
		{"[a]\nurl = https://e.org/a.exe\nversion = 1\nsigner = E", "version does not go with url"},
		{"[a]\nwinget = --all", "not a package's ID"},
		{"[a]\nwinget = A.B\nversion = -x", "not a version"},
		{"[a]\nwinget = A.B\nscope = user", "scope must be machine or any"},
		{"[a]\nurl = https://e.org/a.exe", "url needs sha256, or signer"},
		{"[a]\nurl = http://e.org/a.exe\nsigner = E", "expected an https:// address"},
		{"[a]\nurl = https://e.org\nsigner = E", "expected an https:// address"},
		{"[a]\nurl = https://e.org/a b\nsigner = E", "expected an https:// address"},
		{"[a]\nurl = https://e.org/a.exe\nsha256 = " + SHA + "0", "expected 64 hexadecimal digits"},
		{"[a]\nurl = https://e.org/a\nsigner = E\nfile = ..\\a.exe", "not a file's name"},
		{"[a]\ngithub = o\nasset = a", "expected OWNER/REPOSITORY"},
		{"[a]\ngithub = o/r/s\nasset = a", "expected OWNER/REPOSITORY"},
		{"[a]\ngithub = o/r", "github needs asset"},
		{"[a]\ngithub = o/r\nasset = a\nrelease = a/b", "not a release's tag"},
		{"[a]\ngithub = o/r\nasset = a\ninto = C:\\", "into: expected a directory"},
		{"[a]\ngithub = o/r\nasset = a\ninto = \\\\host\\a", "into: expected a directory"},
		{"[a]\ngithub = o/r\nasset = a\ninto = C:\\a\nargs = /S", "args are for an installer"},
		{"[a]\ngithub = o/r\nasset = a\nrename = a=b", "rename goes with into"},
		{"[a]\ngithub = o/r\nasset = a\ninto = C:\\a\nrename = a", "expected OLD=NEW"},
		{"[a]\ngithub = o/r\nasset = a\ninto = C:\\a\nrename = a=..\\b", "expected OLD=NEW"},
		{"[a]\nwinget = A.B\nenv = 1A=b", "expected NAME=VALUE"},
		{"[a]\nwinget = A.B\nenv = A", "expected NAME=VALUE"},
		{"[a]\nwinget = A.B\nenv = Path=C:\\a", "use path"},
		{"[a]\nwinget = A.B\npath = a\\bin", "path: expected a whole path"},
		{"[a]\nwinget = A.B\nexpect = a.exe", "expect: expected a whole path"},
	}
	for b in bad {
		err := tool_list_check(b[0])
		testing.expectf(t, strings.contains(err, b[1]), "%q: %q does not say %q", b[0], err, b[1])
	}
}

@(test)
test_windows_tool_files :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "orcjo-test-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	own := fmt.tprintf("%s/own.ini", dir)
	testing.expect(t, os.write_entire_file(own, "[a]\nwinget = A.B\n") == nil)
	files, err := windows_tool_files({tools = {own, "go"}})
	testing.expect_value(t, err, "")
	testing.expect(t, len(files) == 2 && files[0].name == "orcjo-tools-1.ini" && string(files[0].data) == "[a]\nwinget = A.B\n", fmt.tprint(files))
	testing.expect(t, files[1].name == "orcjo-tools-2.ini" && strings.contains(string(files[1].data), "GoLang.Go"))
	testing.expect(t, os.write_entire_file(own, "[a]\nwinget = A.B\nfoo = 1\n") == nil)
	_, err = windows_tool_files({tools = {"go", own}})
	testing.expect_value(t, err, fmt.tprintf("the tool list %s: [a]: there is no setting foo", own))
	os.remove(own)
	_, err = windows_tool_files({tools = {own}})
	testing.expect(t, strings.contains(err, "own.ini (the definition's tools)"), err)
	files, err = windows_tool_files({})
	testing.expect(t, err == "" && len(files) == 0, err)
}
