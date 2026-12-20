package orcjo

// Minimal HTTP client on libcurl (vendor:curl). One easy handle per request, so it is safe to
// call from several threads at once (after http_init). Response bodies are allocated with the
// caller's context.temp_allocator.

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import curl "vendor:curl"

Http_Response :: struct {
	status: int,
	body:   []u8,
	sent:   bool, // some of the request went out (on a transport error: the server may have acted on it)
}

Http_Request :: struct {
	method:  string, // GET, POST, PUT, DELETE
	url:     string,
	headers: []string, // "Name: value"
	body:    []u8, // sent as-is (set Content-Type in headers)
	resolve: []string, // curl RESOLVE entries, "host:port:address"
	timeout: int, // seconds, whole transfer; 0 = 60
	unix_socket: string, // connect to this Unix socket instead of the URL's host
	body_max: int, // the most bytes of an answer to take, more is an error; 0 = any
	follow:  bool, // go where the server sends the request on to (https only), as a download site's mirrors need
	// For an answer that comes in over minutes: stream is given each piece as it arrives (the
	// response's body then stays empty), and the transfer ends early once abort says so. Both
	// run with a default context. Optional.
	stream:  proc(data: []u8, user: rawptr),
	abort:   proc(user: rawptr) -> bool,
	user:    rawptr,
}

USER_AGENT :: "orcjo/0.1"

http_init :: proc() -> bool {
	return curl.global_init(curl.GLOBAL_DEFAULT) == .E_OK
}

@(private = "file")
Http_Body :: struct {
	data: [dynamic]u8,
	max:  int,
	over: bool, // there was more
}

@(private = "file")
write_body :: proc "c" (buffer: [^]byte, size: c.size_t, nitems: c.size_t, outstream: rawptr) -> c.size_t {
	context = runtime.default_context()
	in_body := cast(^Http_Body)outstream
	n := int(size * nitems)
	if in_body.max > 0 && len(in_body.data) + n > in_body.max {
		in_body.over = true
		return 0 // ends the transfer
	}
	append(&in_body.data, ..buffer[:n])
	return c.size_t(n)
}

@(private = "file")
write_stream :: proc "c" (buffer: [^]byte, size: c.size_t, nitems: c.size_t, outstream: rawptr) -> c.size_t {
	context = runtime.default_context()
	req := cast(^Http_Request)outstream
	n := int(size * nitems)
	req.stream(buffer[:n], req.user)
	return c.size_t(n)
}

// A value other than 0 ends the transfer.
@(private = "file")
check_abort :: proc "c" (clientp: rawptr, dltotal, dlnow, ultotal, ulnow: curl.off_t) -> c.int {
	context = runtime.default_context()
	req := cast(^Http_Request)clientp
	return 1 if req.abort(req.user) else 0
}

// http_do performs one request. err is empty on transport success, whatever the HTTP status.
// On a transport error resp carries only sent.
http_do :: proc(req: Http_Request) -> (resp: Http_Response, err: string) {
	h := curl.easy_init()
	if h == nil {
		return {}, "curl_easy_init failed"
	}
	defer curl.easy_cleanup(h)

	ta := context.temp_allocator
	body := Http_Body{data = make([dynamic]u8, 0, 4096, ta), max = req.body_max}
	errbuf: [256]u8 // CURL_ERROR_SIZE

	curl.easy_setopt(h, .URL, strings.clone_to_cstring(req.url, ta))
	curl.easy_setopt(h, .USERAGENT, cstring(USER_AGENT))
	curl.easy_setopt(h, .NOSIGNAL, c.long(1)) // required for multi-threaded use
	curl.easy_setopt(h, .CONNECTTIMEOUT, c.long(10))
	curl.easy_setopt(h, .TIMEOUT, c.long(req.timeout if req.timeout > 0 else 60))
	curl.easy_setopt(h, .ERRORBUFFER, &errbuf[0])
	curl.easy_setopt(h, .WRITEFUNCTION, write_body)
	curl.easy_setopt(h, .WRITEDATA, &body)
	stream_req := req
	if req.stream != nil {
		curl.easy_setopt(h, .WRITEFUNCTION, write_stream)
		curl.easy_setopt(h, .WRITEDATA, &stream_req)
	}
	if req.abort != nil {
		curl.easy_setopt(h, .NOPROGRESS, c.long(0))
		curl.easy_setopt(h, .XFERINFOFUNCTION, check_abort)
		curl.easy_setopt(h, .XFERINFODATA, &stream_req)
	}

	if req.follow {
		curl.easy_setopt(h, .FOLLOWLOCATION, c.long(1))
		curl.easy_setopt(h, .MAXREDIRS, c.long(8))
		curl.easy_setopt(h, .REDIR_PROTOCOLS_STR, cstring("https"))
	}
	if req.unix_socket != "" {
		curl.easy_setopt(h, .UNIX_SOCKET_PATH, strings.clone_to_cstring(req.unix_socket, ta))
	}

	method := req.method if req.method != "" else "GET"
	if method != "GET" {
		curl.easy_setopt(h, .CUSTOMREQUEST, strings.clone_to_cstring(method, ta))
	}
	if req.body != nil || method == "POST" || method == "PUT" {
		// POSTFIELDS with an explicit size: binary-safe, and an empty body is still a POST.
		data := req.body if req.body != nil else []u8{}
		curl.easy_setopt(h, .POSTFIELDSIZE, c.long(len(data)))
		curl.easy_setopt(h, .POSTFIELDS, rawptr(raw_data(data)) if len(data) > 0 else rawptr(&errbuf[0]))
	}

	headers: ^curl.slist
	for hdr in req.headers {
		headers = curl.slist_append(headers, strings.clone_to_cstring(hdr, ta))
	}
	defer curl.slist_free_all(headers)
	if headers != nil {
		curl.easy_setopt(h, .HTTPHEADER, headers)
	}

	resolve: ^curl.slist
	for r in req.resolve {
		resolve = curl.slist_append(resolve, strings.clone_to_cstring(r, ta))
	}
	defer curl.slist_free_all(resolve)
	if resolve != nil {
		curl.easy_setopt(h, .RESOLVE, resolve)
	}

	rc := curl.easy_perform(h)
	if body.over {
		return {sent = true}, fmt.tprintf("%s %s: the answer is longer than %d bytes", method, req.url, req.body_max)
	}
	request_size: c.long
	curl.easy_getinfo(h, .REQUEST_SIZE, &request_size)
	if rc != .E_OK {
		msg := string(cstring(&errbuf[0]))
		if msg == "" {
			msg = string(curl.easy_strerror(rc))
		}
		return {sent = request_size > 0}, fmt.tprintf("%s %s: %s", method, req.url, msg)
	}
	status: c.long
	curl.easy_getinfo(h, .RESPONSE_CODE, &status)
	return Http_Response{status = int(status), body = body.data[:], sent = true}, ""
}

// form_encode builds an application/x-www-form-urlencoded body from key/value pairs.
form_encode :: proc(kvs: []Kv, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for kv, i in kvs {
		if i > 0 {
			strings.write_byte(&b, '&')
		}
		url_escape(&b, kv.key)
		strings.write_byte(&b, '=')
		url_escape(&b, kv.value)
	}
	return strings.to_string(b)
}

Kv :: struct {
	key:   string,
	value: string,
}

// url_escape percent-encodes everything except RFC 3986 unreserved characters.
url_escape :: proc(b: ^strings.Builder, s: string) {
	HEX := "0123456789ABCDEF"
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '-', '.', '_', '~':
			strings.write_byte(b, ch)
		case:
			strings.write_byte(b, '%')
			strings.write_byte(b, HEX[ch >> 4])
			strings.write_byte(b, HEX[ch & 0xF])
		}
	}
}

url_escape_string :: proc(s: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	url_escape(&b, s)
	return strings.to_string(b)
}
