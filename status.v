module grpc

import encoding.utf8

// Code is a gRPC status code, carried in the grpc-status trailer as an integer.
pub enum Code {
	ok                  = 0
	cancelled           = 1
	unknown             = 2
	invalid_argument    = 3
	deadline_exceeded   = 4
	not_found           = 5
	already_exists      = 6
	permission_denied   = 7
	resource_exhausted  = 8
	failed_precondition = 9
	aborted             = 10
	out_of_range        = 11
	unimplemented       = 12
	internal            = 13
	unavailable         = 14
	data_loss           = 15
	unauthenticated     = 16
}

// code_from_int validates a grpc-status value; the spec reserves 0..16.
pub fn code_from_int(v int) !Code {
	if v < 0 || v > 16 {
		return error('grpc: invalid status code ${v}')
	}
	return unsafe { Code(v) }
}

// ErrorDetail is a typed error detail (a google.rpc.* message or any proto)
// carried on the wire as a Connect error `details` entry: type_name is the
// message's fully-qualified proto name, value its serialized bytes.
pub struct ErrorDetail {
pub:
	type_name string
	value     []u8
}

// Status is an RPC outcome: `ok` plus an empty message means success.
pub struct Status {
pub:
	code    Code
	message string
	details []ErrorDetail
}

pub fn (s Status) is_ok() bool {
	return s.code == .ok
}

// StatusError carries a non-OK RPC outcome as a V error
pub struct StatusError {
	Error
pub:
	status Status
}

pub fn (e StatusError) msg() string {
	if e.status.message == '' {
		return 'grpc: ${e.status.code}'
	}
	return 'grpc: ${e.status.code}: ${e.status.message}'
}

// grpc-message decoding (spec "Percent-Encoded"): %XX byte sequences,
// malformed ones pass through untouched
fn percent_decode(s string) string {
	mut out := []u8{cap: s.len}
	mut i := 0
	for i < s.len {
		if s[i] == `%` && i + 2 < s.len {
			hi := hex_val(s[i + 1])
			lo := hex_val(s[i + 2])
			if hi >= 0 && lo >= 0 {
				out << (u8(hi) << 4 | u8(lo))
				i += 3
				continue
			}
		}
		out << s[i]
		i++
	}
	return out.bytestr()
}

// printable_text replaces control characters (C0, DEL, C1) and invalid UTF-8
// with U+FFFD: status messages carry peer text to terminals and logs, where an
// escape sequence would run.
fn printable_text(s string) string {
	mut out := []u8{cap: s.len}
	mut i := 0
	for i < s.len {
		n := utf8_char_len(s[i])
		if i + n <= s.len && utf8.validate_str(s[i..i + n]) {
			c := s[i]
			is_c1 := n == 2 && c == 0xc2 && s[i + 1] < 0xa0
			if !(n == 1 && (c < 0x20 || c == 0x7f)) && !is_c1 {
				for j in 0 .. n {
					out << s[i + j]
				}
				i += n
				continue
			}
			i += n
		} else {
			i++
		}
		out << [u8(0xef), 0xbf, 0xbd]
	}
	return out.bytestr()
}

fn hex_val(c u8) int {
	if c >= `0` && c <= `9` {
		return int(c - `0`)
	}
	if c >= `a` && c <= `f` {
		return int(c - `a`) + 10
	}
	if c >= `A` && c <= `F` {
		return int(c - `A`) + 10
	}
	return -1
}

// percent_encode is the inverse used when a server writes grpc-message:
// printable ASCII (0x20..0x7E) passes through except `%`; every other byte
// becomes %XX with uppercase hex, matching what percent_decode reverses.
fn percent_encode(s string) string {
	mut out := []u8{cap: s.len}
	for i in 0 .. s.len {
		c := s[i]
		if c >= 0x20 && c <= 0x7e && c != `%` {
			out << c
		} else {
			out << `%`
			out << hex_digit(c >> 4)
			out << hex_digit(c & 0x0f)
		}
	}
	return out.bytestr()
}

fn hex_digit(n u8) u8 {
	return if n < 10 { `0` + n } else { `A` + (n - 10) }
}

// An error cannot represent a successful RPC with its response missing.
fn normalize_error_status(s Status) Status {
	return Status{
		...s
		code:    if s.code == .ok { Code.unknown } else { s.code }
		message: safe_status_message(s.message)
	}
}

// Bound reflected errors and keep status protobufs and JSON valid UTF-8.
fn safe_status_message(message string) string {
	mut out := []u8{cap: 8192}
	mut i := 0
	for i < message.len {
		mut r, size := utf8.decode_rune_at(message, i)
		if (r < 0x20 && r !in [`\t`, `\n`, `\r`]) || r == 0x7f { r = 0xfffd }
		encoded := r.str()
		if out.len + encoded.len > 8192 { break }
		out << encoded.bytes()
		i += size
	}
	return out.bytestr()
}
