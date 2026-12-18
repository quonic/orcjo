package orcjo

import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
test_iso_image :: proc(t: ^testing.T) {
	files := []Image_File{{"user-data", transmute([]u8)string("#cloud-config\n")}, {"meta-data", transmute([]u8)strings.repeat("x", 3000, context.temp_allocator)}}
	image, err := iso_image("cidata", files, time.unix(1797626600, 0))
	testing.expect(t, err == "", err)
	testing.expect_value(t, len(image), 28 * 2048) // 25 sectors, then 2 for meta-data and 1 for user-data
	text := string(image)
	testing.expect(t, text[16 * 2048:][:6] == "\x01CD001" && text[17 * 2048:][:6] == "\x02CD001" && text[18 * 2048:][:6] == "\xffCD001")
	testing.expect(t, text[16 * 2048 + 40:][:8] == "cidata  ")
	testing.expect(t, text[17 * 2048 + 40:][:14] == "\x00c\x00i\x00d\x00a\x00t\x00a\x00 ")
	// The Joliet directory names both files, in order, and says where they are.
	dir := text[24 * 2048:][:2048]
	meta := strings.index(dir, "\x00m\x00e\x00t\x00a\x00-\x00d\x00a\x00t\x00a\x00;\x001")
	user := strings.index(dir, "\x00u\x00s\x00e\x00r\x00-\x00d\x00a\x00t\x00a\x00;\x001")
	testing.expect(t, meta > 0 && user > meta)
	testing.expect(t, dir[meta - 33 + 2] == 25 && dir[user - 33 + 2] == 27 && dir[user - 33 + 10] == 14)
	testing.expect(t, text[27 * 2048:][:14] == "#cloud-config\n" && text[25 * 2048:][:3000] == string(files[1].data))

	_, err = iso_image("cidata", {{"a/b", nil}}, time.now())
	testing.expect(t, err != "")
	_, err = iso_image("cidata", {{"a", nil}, {"a", nil}}, time.now())
	testing.expect(t, err != "")
	if path := os.get_env("ORCJO_TEST_ISO", context.temp_allocator); path != "" { // to look at it with other tools
		_ = os.write_entire_file(path, image)
	}
}

@(test)
test_tar_archive :: proc(t: ^testing.T) {
	files := []Image_File{{"Containerfile", transmute([]u8)string("FROM scratch\n")}, {"orcjo-bootstrap", transmute([]u8)strings.repeat("y", 600, context.temp_allocator)}}
	archive, err := tar_archive(files, {"orcjo-bootstrap"}, time.unix(1797626600, 0))
	testing.expect(t, err == "", err)
	testing.expect_value(t, len(archive), 512 + 512 + 512 + 1024 + 1024)
	text := string(archive)
	testing.expect(t, strings.has_prefix(text, "Containerfile\x00") && text[100:107] == "0000644" && text[124:135] == "00000000015" && text[257:265] == "ustar\x0000")
	testing.expect(t, text[512:][:13] == "FROM scratch\n" && text[1024:][:15] == "orcjo-bootstrap" && text[1024 + 100:][:7] == "0000755")
	_, err = tar_archive({{"a/b", nil}}, nil, time.now())
	testing.expect(t, err != "")
	if path := os.get_env("ORCJO_TEST_TAR", context.temp_allocator); path != "" {
		_ = os.write_entire_file(path, archive)
	}
}
