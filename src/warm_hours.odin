package orcjo

// When a pool keeps warm machines (`warm_hours`): outside these hours its warm count is 0.

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

// Warm_Hours is a part of the week by the server's clock.
Warm_Hours :: struct {
	days:     bit_set[0 ..< 7; u8], // 0 = Sunday: the days on which it begins
	from, to: int, // minutes of the day; with to <= from it ends on the next day
}

@(private = "file", rodata)
day_names := [7]string{"sun", "mon", "tue", "wed", "thu", "fri", "sat"}

// parse_warm_hours reads a list such as "Mon-Fri 08:00-18:00, Sat 10:00-14:00" or "07:00-19:00"
// (every day). An end before the start is on the next day.
parse_warm_hours :: proc(list: []string, allocator := context.allocator) -> (hours: []Warm_Hours, ok: bool) {
	hours = make([]Warm_Hours, len(list), allocator)
	for s, i in list {
		h := &hours[i]
		fields := strings.fields(s, context.temp_allocator)
		switch len(fields) {
		case 1:
			h.days = ~{}
		case 2:
			first, dash, last := strings.partition(fields[0], "-")
			a := day_number(first) or_return
			b := day_number(last) or_return if dash != "" else a
			for day := a; ; day = (day + 1) % 7 {
				h.days += {day}
				if day == b {
					break
				}
			}
		case:
			return nil, false
		}
		from, _, to := strings.partition(fields[len(fields) - 1], "-")
		h.from = clock_minute(from) or_return
		h.to = clock_minute(to) or_return
		if h.from == h.to || h.from == 24 * 60 {
			return nil, false
		}
	}
	return hours, true
}

@(private = "file")
day_number :: proc(s: string) -> (day: int, ok: bool) {
	for name, i in day_names {
		if strings.equal_fold(s, name) {
			return i, true
		}
	}
	return
}

// clock_minute reads "8:00" or "24:00" as minutes of the day.
@(private = "file")
clock_minute :: proc(s: string) -> (minute: int, ok: bool) {
	hours, _, minutes := strings.partition(s, ":")
	for c in transmute([]u8)s {
		if c != ':' && (c < '0' || c > '9') {
			return
		}
	}
	h := strconv.parse_int(hours, 10) or_return
	m := strconv.parse_int(minutes, 10) or_return
	if len(hours) > 2 || len(minutes) != 2 || m > 59 || h * 60 + m > 24 * 60 {
		return
	}
	return h * 60 + m, true
}

// warm_hours_now: whether a time is within the hours. offset is what the server's clock is ahead of
// UTC, in seconds. No hours at all means always.
warm_hours_now :: proc(hours: []Warm_Hours, unix, offset: i64) -> bool {
	there := unix + offset
	day := int((there / 86400 + 4) %% 7) // 1 January 1970 was a Thursday
	minute := int(there % 86400 / 60)
	for h in hours {
		if h.from < h.to {
			if day in h.days && minute >= h.from && minute < h.to {
				return true
			}
		} else if (day in h.days && minute >= h.from) || ((day + 6) % 7 in h.days && minute < h.to) {
			return true
		}
	}
	return len(hours) == 0
}

// warm_hours_text writes them as people set them.
warm_hours_text :: proc(hours: []Warm_Hours) -> string {
	b := strings.builder_make(context.temp_allocator)
	for h, i in hours {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		names := [7]string{"Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"}
		if h.days != ~{} {
			for day in 0 ..< 7 { // the one run of days: where it begins, and where it ends
				if day in h.days && (day + 6) % 7 not_in h.days {
					last := day
					for ((last + 1) % 7 in h.days) {
						last = (last + 1) % 7
					}
					strings.write_string(&b, names[day])
					if last != day {
						fmt.sbprintf(&b, "-%s", names[last])
					}
					strings.write_string(&b, " ")
				}
			}
		}
		fmt.sbprintf(&b, "%02d:%02d-%02d:%02d", h.from / 60, h.from % 60, h.to / 60, h.to % 60)
	}
	return strings.to_string(b)
}

// warm_off_now says, for each pool, whether it is outside its warm_hours.
warm_off_now :: proc(d: ^Daemon) -> []bool {
	now := time.time_to_unix(time.now())
	off := make([]bool, len(d.cfg.pools), context.temp_allocator)
	for p, i in d.cfg.pools {
		off[i] = len(p.warm_hours) > 0 && !warm_hours_now(p.warm_hours, now, server_offset(d, now))
	}
	return off
}
