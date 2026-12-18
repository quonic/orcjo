package orcjo

// The two file formats a template build has to write itself: an ISO 9660 image (the NoCloud seed
// a Proxmox build boots with: its API takes an ISO, but no cloud-init snippet) and a tar archive
// (the build context a Podman build is sent). Both hold a few small files in one directory, and
// that is all these writers can do.

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"

Image_File :: struct {
	name: string, // ASCII, no directories
	data: []u8,
}

@(private = "file")
SECTOR :: 2048

// iso_image makes an ISO 9660 image with a Joliet tree, which is where Linux reads the files'
// real names from: plain ISO 9660 has no lower case and no "-". label is the volume's name
// (NoCloud wants "cidata"). The image is allocated with context.temp_allocator.
iso_image :: proc(label: string, files: []Image_File, now: time.Time) -> (image: []u8, err: string) {
	ascii :: proc(s: string) -> bool {
		for ch in transmute([]u8)s {
			if ch < 0x20 || ch > 0x7e || ch == '/' || ch == ';' {
				return false
			}
		}
		return s != ""
	}
	if !ascii(label) || len(label) > 16 {
		return nil, fmt.tprintf("iso: bad volume name %q", label)
	}
	sorted := slice.clone(files, context.temp_allocator)
	slice.sort_by(sorted, proc(a, b: Image_File) -> bool {return a.name < b.name})
	for f, i in sorted {
		if !ascii(f.name) || len(f.name) > 60 || (i > 0 && sorted[i - 1].name == f.name) {
			return nil, fmt.tprintf("iso: bad file name %q", f.name)
		}
	}
	// One sector holds a directory of about 30 files with names as long as "user-data".
	if len(sorted) > 20 {
		return nil, "iso: too many files"
	}

	// Sectors: 0-15 the system area, 16-18 the volume descriptors, 19-22 the path tables (plain
	// and Joliet, each in both byte orders), 23 and 24 the two root directories, then the files.
	PVD, SVD, END, PATH_L, PATH_M, JPATH_L, JPATH_M, ROOT, JROOT, DATA :: 16, 17, 18, 19, 20, 21, 22, 23, 24, 25
	starts := make([]int, len(sorted), context.temp_allocator)
	sectors := DATA
	for f, i in sorted {
		starts[i] = sectors
		sectors += max((len(f.data) + SECTOR - 1) / SECTOR, 1)
	}
	image = make([]u8, sectors * SECTOR, context.temp_allocator)

	le32 :: proc(b: []u8, v: int) {
		b[0], b[1], b[2], b[3] = u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)
	}
	be32 :: proc(b: []u8, v: int) {
		b[0], b[1], b[2], b[3] = u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)
	}
	both32 :: proc(b: []u8, v: int) {
		le32(b, v)
		be32(b[4:], v)
	}
	both16 :: proc(b: []u8, v: int) {
		b[0], b[1], b[2], b[3] = u8(v), u8(v >> 8), u8(v >> 8), u8(v)
	}
	// text fills a field with s and pads it with spaces; wide: as UCS-2, big-endian (Joliet).
	text :: proc(b: []u8, s: string, wide: bool) {
		if wide {
			for i := 0; i + 1 < len(b); i += 2 {
				b[i], b[i + 1] = 0, s[i / 2] if i / 2 < len(s) else ' '
			}
		} else {
			for &c, i in b {
				c = s[i] if i < len(s) else ' '
			}
		}
	}
	year, month, day := time.date(now)
	hour, minute, second := time.clock(now)
	stamp := [7]u8{u8(year - 1900), u8(month), u8(day), u8(hour), u8(minute), u8(second), 0}
	long_stamp := fmt.tprintf("%04d%02d%02d%02d%02d%02d00", year, int(month), day, hour, minute, second)

	// record writes one directory record and returns its length.
	record :: proc(b: []u8, id: []u8, sector, size: int, dir: bool, stamp: [7]u8) -> int {
		n := 33 + len(id)
		n += n % 2
		b[0] = u8(n)
		both32(b[2:], sector)
		both32(b[10:], size)
		s := stamp
		copy(b[18:], s[:])
		b[25] = 2 if dir else 0
		both16(b[28:], 1)
		b[32] = u8(len(id))
		copy(b[33:], id)
		return n
	}
	// A file's name in the two trees: an 8.3 name that nothing reads, and its own with ";1"
	// (the version, which every reader takes off again).
	plain_id :: proc(i: int) -> []u8 {
		return transmute([]u8)fmt.tprintf("F%07d.;1", i)
	}
	joliet_id :: proc(name: string) -> []u8 {
		out := make([]u8, 2 * (len(name) + 2), context.temp_allocator)
		text(out, fmt.tprintf("%s;1", name), true)
		return out
	}

	for joliet in ([]bool{false, true}) {
		root := JROOT if joliet else ROOT
		dir := image[root * SECTOR:][:SECTOR]
		at := record(dir, []u8{0}, root, SECTOR, true, stamp)
		at += record(dir[at:], []u8{1}, root, SECTOR, true, stamp)
		for f, i in sorted {
			at += record(dir[at:], joliet_id(f.name) if joliet else plain_id(i), starts[i], len(f.data), false, stamp)
		}
		// The path table lists the directories: only the root.
		for table, k in ([]int{JPATH_L, JPATH_M} if joliet else []int{PATH_L, PATH_M}) {
			p := image[table * SECTOR:]
			p[0] = 1
			if k == 0 {
				le32(p[2:], root)
				p[6] = 1
			} else {
				be32(p[2:], root)
				p[7] = 1
			}
		}
		d := image[(SVD if joliet else PVD) * SECTOR:][:SECTOR]
		d[0] = 2 if joliet else 1
		copy(d[1:], "CD001")
		d[6] = 1
		text(d[8:40], "LINUX", joliet)
		text(d[40:72], label, joliet)
		both32(d[80:], sectors)
		if joliet {
			copy(d[88:], "%/E") // UCS-2, level 3
		}
		both16(d[120:], 1)
		both16(d[124:], 1)
		both16(d[128:], SECTOR)
		both32(d[132:], 10) // a path table's size
		le32(d[140:], JPATH_L if joliet else PATH_L)
		be32(d[148:], JPATH_M if joliet else PATH_M)
		record(d[156:], []u8{0}, root, SECTOR, true, stamp)
		for field in ([][2]int{{190, 318}, {318, 446}, {446, 574}, {574, 702}, {702, 739}, {739, 776}, {776, 813}}) {
			text(d[field[0]:field[1]], "", joliet && (field[1] - field[0]) % 2 == 0)
		}
		for field in ([]int{813, 830}) { // made, changed
			copy(d[field:], long_stamp)
		}
		for field in ([]int{847, 864}) { // expires, effective: not given
			copy(d[field:], "0000000000000000")
		}
		d[881] = 1
	}
	end := image[END * SECTOR:]
	end[0] = 255
	copy(end[1:], "CD001")
	end[6] = 1
	for f, i in sorted {
		copy(image[starts[i] * SECTOR:], f.data)
	}
	return image, ""
}

// tar_archive makes a tar archive (ustar) of the files, each readable by all and, with exec,
// runnable. It is allocated with context.temp_allocator.
tar_archive :: proc(files: []Image_File, exec: []string, now: time.Time) -> (archive: []u8, err: string) {
	BLOCK :: 512
	size := 2 * BLOCK
	for f in files {
		if f.name == "" || len(f.name) > 99 || strings.contains(f.name, "/") {
			return nil, fmt.tprintf("tar: bad file name %q", f.name)
		}
		size += BLOCK + (len(f.data) + BLOCK - 1) / BLOCK * BLOCK
	}
	archive = make([]u8, size, context.temp_allocator)
	at := 0
	for f in files {
		h := archive[at:][:BLOCK]
		copy(h, f.name)
		copy(h[100:], "0000755" if slice.contains(exec, f.name) else "0000644")
		copy(h[108:], "0000000") // owner: root
		copy(h[116:], "0000000")
		copy(h[124:], fmt.tprintf("%011o", len(f.data)))
		copy(h[136:], fmt.tprintf("%011o", time.time_to_unix(now)))
		h[156] = '0' // a file
		copy(h[257:], "ustar\x0000")
		// The checksum counts its own field as spaces.
		sum := 8 * int(' ')
		for c in h {
			sum += int(c)
		}
		copy(h[148:], fmt.tprintf("%06o\x00 ", sum))
		copy(archive[at + BLOCK:], f.data)
		at += BLOCK + (len(f.data) + BLOCK - 1) / BLOCK * BLOCK
	}
	return archive, ""
}
