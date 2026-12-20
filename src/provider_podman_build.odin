package orcjo

// Building a runner image on a Podman host through its API, as images/build.sh does over SSH: the
// distro's base image with images/Containerfile on top. The image's orcjo.tags label carries the
// template's tags from the start: an image is only there once its build is done.
//
// Every build gets a name of its own (localhost/orcjo-runner:<definition>-<date>-<time>), so the
// image before it stays until OrcJo removes it.

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"

POD_BUILD_TIMEOUT :: 45 * 60 // seconds

// Pod_Build_Stream reads what a build sends back: lines of JSON, each with a piece of the build's
// output or its error.
Pod_Build_Stream :: struct {
	b:       ^Build,
	pending: [dynamic]u8, // the start of a line whose end has not come yet
	err:     string,
}

@(private = "file")
pod_build_feed :: proc(data: []u8, user: rawptr) {
	context.logger = g_logger
	s := cast(^Pod_Build_Stream)user
	append(&s.pending, ..data)
	for {
		end := strings.index_byte(string(s.pending[:]), '\n')
		if end < 0 {
			return
		}
		pod_build_line(s, string(s.pending[:end]))
		remove_range(&s.pending, 0, end + 1)
	}
}

pod_build_line :: proc(s: ^Pod_Build_Stream, line: string) {
	Line :: struct {
		stream:  string,
		error:   json.Value, // a text, or {"message": ...}
		message: string, // the API's own errors: {"cause": ..., "message": ..., "response": 500}
	}
	l: Line
	if strings.trim_space(line) == "" || json.unmarshal(transmute([]u8)line, &l, allocator = context.temp_allocator) != nil {
		return
	}
	build_output(s.b, l.stream)
	if l.message != "" {
		s.err = strings.clone(l.message, context.temp_allocator)
	}
	#partial switch e in l.error {
	case json.String:
		s.err = strings.clone(string(e), context.temp_allocator)
	case json.Object:
		if m, ok := e["message"].(json.String); ok {
			s.err = strings.clone(string(m), context.temp_allocator)
		}
	}
}

@(private = "file")
pod_build_abort :: proc(user: rawptr) -> bool {
	return build_stopped((cast(^Pod_Build_Stream)user).b)
}

// pod_image_name: the name a build gives its image.
pod_image_name :: proc(definition: string, now: time.Time) -> string {
	year, month, day := time.date(now)
	hour, minute, second := time.clock(now)
	return fmt.tprintf("localhost/orcjo-runner:%s-%04d%02d%02d-%02d%02d%02d", definition, year, int(month), day, hour, minute, second)
}

// pod_build_check: a container shares the host's kernel, so it can't be Windows.
pod_build_check :: proc(p: ^Provider, def: Definition) -> (err: string) {
	if def.base.container == "" {
		return fmt.tprintf("providers: %s can't be built on %s: Podman has Linux images only", def.base.name, p.name)
	}
	return ""
}

pod_build :: proc(p: ^Provider, b: ^Build) -> (id: string, err: string) {
	pod := (^Podman)(p.data)
	now := time.now()
	id = pod_image_name(b.def.name, now)
	untested := strings.concatenate({id, POD_UNTESTED}, context.temp_allocator)
	archive: []u8
	if archive, err = tar_archive({{"Containerfile", BUILD_CONTAINERFILE}, {"orcjo-bootstrap", BUILD_BOOTSTRAP}}, {"orcjo-bootstrap"}, now); err != "" {
		return "", err
	}
	socket: string
	if socket, err = host_socket_path(&pod.socket); err != "" {
		return "", err
	}
	// nocache: the packages come from a line that never changes, so a rebuild for their updates
	// would otherwise take the old ones. pullpolicy=newer: the same for the base image.
	query := form_encode({
		{"dockerfile", "Containerfile"}, {"t", untested}, {"nocache", "true"}, {"pullpolicy", "newer"}, {"rm", "true"}, {"forcerm", "true"},
		{"buildargs", fmt.tprintf(`{{"BASE":"%s"}}`, b.def.base.container)},
		{"labels", fmt.tprintf(`{{"%s":"%s"}}`, POD_LABEL_TAGS, template_tags(b.def.name, time.time_to_unix(now)))},
	})
	// What a crash left in the middle of a test, or of a removal: an image with no name but its marker.
	// Only one build runs on a host, so they are nobody's.
	if left, lerr := pod_images(p); lerr == "" {
		for image in left {
			for name in image.RepoTags {
				marks_nothing := strings.has_suffix(name, POD_REJECTED) && !slice.contains(image.RepoTags, strings.trim_suffix(name, POD_REJECTED))
				if has_template_tag(image.Labels[POD_LABEL_TAGS]) && (strings.has_suffix(name, POD_UNTESTED) || marks_nothing) {
					pod_remove_name(p, name)
				}
			}
		}
	}
	build_log(b, "building image %s from %s", id, b.def.base.container)
	stream := Pod_Build_Stream{b = b}
	stream.pending = make([dynamic]u8, 0, 4096, context.temp_allocator)
	resp, herr := pod.transport({
		method      = "POST",
		url         = fmt.tprintf("http://podman/v4.0.0/libpod/build?%s", query),
		headers     = {"Content-Type: application/x-tar"},
		body        = archive,
		unix_socket = socket,
		timeout     = POD_BUILD_TIMEOUT,
		stream      = pod_build_feed,
		abort       = pod_build_abort,
		user        = &stream,
	})
	// A transport that does not stream (the tests') gives the answer as a whole.
	pod_build_feed(resp.body, &stream)
	pod_build_feed({'\n'}, &stream)
	switch {
	case build_stopped(b):
		return "", BUILD_STOPPED
	case herr != "":
		return "", herr
	case resp.status != 200:
		return "", fmt.tprintf("podman build: HTTP %d: %s", resp.status, stream.err if stream.err != "" else truncate(string(resp.body), 200))
	case stream.err != "":
		return "", fmt.tprintf("podman build: %s", stream.err)
	}
	// From here on there is an image. Its first name goes in any case, and with its last the image.
	defer if derr := pod_remove_name(p, untested); derr != "" {
		build_log(b, "the image's name %s stays: %s", untested, derr)
	}
	// Whatever the stream said: the image must be there, with its label.
	images: []Pod_Image
	if images, err = pod_images(p); err != "" {
		return "", err
	}
	there := false
	for image in images {
		there |= slice.contains(image.RepoTags, untested) && has_template_tag(image.Labels[POD_LABEL_TAGS])
	}
	if !there {
		return "", fmt.tprintf("podman build: it ended without an error, but there is no image %s", untested)
	}
	// Its name without the ending makes pools use it.
	if err = build_trial(p, b, untested); err != "" {
		return "", err
	}
	if err = pod_add_name(p, untested, id); err != "" {
		return "", fmt.tprintf("naming the image: %s", err)
	}
	return id, ""
}

// pod_add_name gives an image another name.
@(private = "file")
pod_add_name :: proc(p: ^Provider, image, name: string) -> (err: string) {
	at := strings.last_index_byte(name, ':')
	_, err = pod_request(p, "POST", fmt.tprintf("images/%s/tag?%s", image, form_encode({{"repo", name[:at]}, {"tag", name[at + 1:]}})), {201})
	return
}

// pod_remove_name takes a name from an image. With its last name the image goes too.
@(private = "file")
pod_remove_name :: proc(p: ^Provider, name: string) -> (err: string) {
	_, err = pod_request(p, "DELETE", fmt.tprintf("images/%s", name), {200, 404}) // 404: already gone
	return
}

// pod_mark_image sets an image aside, or takes that back (see POD_REJECTED).
pod_mark_image :: proc(p: ^Provider, node, id, tags: string, rejected: bool) -> (err: string) {
	marker := strings.concatenate({id, POD_REJECTED}, context.temp_allocator)
	if !rejected {
		return pod_remove_name(p, marker)
	}
	if strings.last_index_byte(id, ':') <= strings.last_index_byte(id, '/') {
		return fmt.tprintf("podman: the image's name %s has no tag", id)
	}
	return pod_add_name(p, id, marker)
}

// pod_remove_image removes an image by one of its names. An image that has other names keeps them.
pod_remove_image :: proc(p: ^Provider, node, id: string) -> (err: string) {
	// Its own name first. If the image then can't go, it gets that back: without one it would be in no
	// list any more, and without the marker pools would use it.
	marker := strings.concatenate({id, POD_REJECTED}, context.temp_allocator)
	if err = pod_remove_name(p, id); err != "" {
		return
	}
	if err = pod_remove_name(p, marker); err != "" {
		pod_add_name(p, marker, id)
	}
	return
}
