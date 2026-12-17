package orcjo

// Column charts as SVG, drawn here rather than in the browser. Across, everything is in percent, so
// a chart fits any width without its text growing or shrinking. app.js adds the tooltip, which it
// reads from the table under each chart; the table also serves those who can't see the chart.

import "core:fmt"
import "core:strings"

Chart_Series :: struct {
	name, class: string,
}

Chart_Column :: struct {
	label:  string, // in the table and the tooltip
	tick:   string, // under the column; "" for most
	values: [3]int, // one per series, from the bottom up
}

Chart :: struct {
	title, note: string,
	across:      string, // what the columns are: "Day"
	series:      []Chart_Series, // 3 at most
	columns:     []Chart_Column,
}

@(private = "file")
PLOT_TOP :: 12
@(private = "file")
PLOT_HEIGHT :: 180
@(private = "file")
CHART_HEIGHT :: PLOT_TOP + PLOT_HEIGHT + 26

// chart_steps returns the top of an axis for whole numbers up to most, and the step between its
// gridlines: 1, 2 or 5 times a power of ten, and four or so lines.
chart_steps :: proc(most: int) -> (top, step: int) {
	step = 1
	for scale := 1; ; scale *= 10 {
		for m in ([?]int{1, 2, 5}) {
			step = m * scale
			if step * 5 >= most {
				return max((most + step - 1) / step, 1) * step, step
			}
		}
	}
}

render_chart :: proc(b: ^strings.Builder, c: Chart) {
	html(b, `<figure class="card chart"><figcaption><h2>{}</h2><p class="foot">{}</p>`, c.title, c.note)
	if len(c.series) > 1 {
		html(b, `<ul class="legend">`)
		for s in c.series {
			html(b, `<li><span class="key {}"></span>{}</li>`, s.class, s.name)
		}
		html(b, `</ul>`)
	}
	html(b, `</figcaption><div class="plot">`)

	most := 0
	for col in c.columns {
		most = max(most, col.values[0] + col.values[1] + col.values[2])
	}
	top, step := chart_steps(most)
	y_of :: proc(v, top: int) -> f64 {return PLOT_TOP + PLOT_HEIGHT * (1 - f64(v) / f64(top))}

	html(b, `<svg class="scale" width="40" height="{}" aria-hidden="true">`, CHART_HEIGHT)
	for v := 0; v <= top; v += step {
		html(b, `<text x="32" y="{}" text-anchor="end">{}</text>`, px(y_of(v, top) + 4), v)
	}
	html(b, `</svg><svg class="columns" width="100%" height="{}" tabindex="0" role="img" aria-label="{}. The left and right arrow keys read the columns; the table below has them all.">`, CHART_HEIGHT, c.title)
	html(b, `<rect class="cursor" x="0" y="{}" width="0" height="{}"/>`, PLOT_TOP, PLOT_HEIGHT)
	for v := 0; v <= top; v += step {
		y := px(y_of(v, top))
		html(b, `<line class="{}" x1="0" x2="100%" y1="{}" y2="{}"/>`, "base" if v == 0 else "grid", y, y)
	}
	band := 100 / f64(len(c.columns))
	width := min(band * 0.75, 2.1) // 2.1% of the widest chart is 24 pixels
	for col, i in c.columns {
		middle := band * (f64(i) + 0.5)
		last := -1 // the topmost series there is
		for v, s in col.values {
			if v > 0 {
				last = s
			}
		}
		sum := 0
		for v, s in col.values {
			if v == 0 {
				continue
			}
			bottom := y_of(sum, top)
			sum += v
			y := y_of(sum, top)
			gap := 2.0 if s != last else 0.0 // between it and the next one up
			height := max(bottom - y - gap, 1.5)
			// The inner svg cuts off what is rounded but should be square.
			html(
				b,
				`<svg x="{}%" y="{}" width="{}%" height="{}"><rect class="{}" width="100%" height="{}"{}/></svg>`,
				percent(middle - width / 2), px(bottom - height), percent(width), px(height), c.series[s].class, px(height + 8 if s == last else height), Raw(` rx="4"`) if s == last else Raw(""),
			)
		}
		if col.tick != "" {
			html(b, `<text x="{}%" y="{}" text-anchor="middle">{}</text>`, percent(middle), CHART_HEIGHT - 6, col.tick)
		}
	}
	html(b, `</svg></div><details><summary>Show as a table</summary><div class="scroll"><table><thead><tr><th>{}</th>`, c.across)
	for s in c.series {
		html(b, `<th><span class="key {}"></span>{}</th>`, s.class, s.name)
	}
	html(b, `</tr></thead><tbody>`)
	for col in c.columns {
		html(b, `<tr><td>{}</td>`, col.label)
		for _, s in c.series {
			html(b, `<td>{}</td>`, col.values[s])
		}
		html(b, `</tr>`)
	}
	html(b, `</tbody></table></div></details></figure>`)
}

@(private = "file")
px :: proc(v: f64) -> string {
	return fmt.tprintf("%.1f", v)
}

@(private = "file")
percent :: proc(v: f64) -> string {
	return fmt.tprintf("%.3f", v)
}
