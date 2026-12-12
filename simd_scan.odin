package regenx

import "base:intrinsics"
import "base:runtime"
import "core:bytes"
import "core:c"
import "core:math/bits"
import "core:simd"

foreign import libc_scan "system:c"

@(private = "file")
foreign libc_scan {
	memchr :: proc(s: rawptr, c_val: c.int, n: c.size_t) -> rawptr ---
}

when ODIN_OS == .Linux || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD {
	@(private = "file")
	foreign libc_scan {
		memrchr :: proc(s: rawptr, c_val: c.int, n: c.size_t) -> rawptr ---
	}
}

// Inverted ASCII frequency rank (higher = rarer in typical English text, logs, and source code).
@(private = "file")
@(rodata)
ASCII_RARITY := [256]u8 {
	// 0x00..0x1f: control characters (very rare except \t, \n, \r)
	250, 250, 250, 250, 250, 250, 250, 250, 250, 120,  15, 245, 245, 110, 250, 250,
	250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250,
	// 0x20..0x2f: ' ' ! " # $ % & ' ( ) * + , - . /
	  5, 220, 165, 215, 230, 220, 215, 195, 150, 150, 200, 210, 130, 115, 105, 115,
	// 0x30..0x3f: 0..9 : ; < = > ?
	125, 125, 135, 145, 145, 145, 155, 160, 155, 155, 120, 165, 195, 140, 190, 225,
	// 0x40..0x4f: @ A..O
	235, 165, 185, 170, 175, 165, 185, 190, 185, 165, 225, 215, 180, 180, 175, 175,
	// 0x50..0x5f: P..Z [ \ ] ^ _
	175, 240, 170, 165, 165, 190, 210, 195, 230, 205, 235, 180, 220, 180, 235, 115,
	// 0x60..0x6f: ` a..o
	235,  30,  95,  55,  65,  10,  90,  95,  70,  25, 205, 135,  50,  75,  30,  30,
	// 0x70..0x7f: p..z { | } ~ DEL
	 75, 225,  25,  30,  15,  60, 125, 105, 175, 100, 215, 175, 205, 175, 230, 250,
	// 0x80..0xff: non-ASCII bytes
	240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240,
	240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240,
	240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240,
	240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240,
	240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240,
	240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240,
	240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240,
	240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240, 240,
}

ascii_byte_rarity :: #force_inline proc "contextless" (b: u8, ci: bool) -> int #no_bounds_check {
	if ci && ((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')) {
		lo := b | 0x20
		// Case-insensitive match hits both upper & lower; slightly less selective than exact lowercase
		return max(5, int(ASCII_RARITY[lo]) - 8)
	}
	return int(ASCII_RARITY[b])
}

score_literal_selectivity :: proc "contextless" (lit: []u8, ci: bool) -> int #no_bounds_check {
	if len(lit) == 0 {
		return 0
	}
	max_r := 0
	second_r := 0
	sum_r := 0
	for b in lit {
		r := ascii_byte_rarity(b, ci)
		sum_r += r
		if r >= max_r {
			second_r = max_r
			max_r = r
		} else if r > second_r {
			second_r = r
		}
	}
	// Primary driver is the rarest anchor + second guard byte, plus modest length bonus
	score := max_r * 4 + second_r * 2 + min(len(lit), 16) * 18 + sum_r / 8
	if ci {
		// Exact case-sensitive `memchr` scans faster than folded SIMD when scores are close
		score -= 40
	}
	return score
}

select_needle_anchors :: proc "contextless" (needle: string, ci := false) -> (rare_off: int, guard_off: int) #no_bounds_check {
	n := len(needle)
	if n <= 1 {
		return 0, 0
	}
	best_r := -1
	for i in 0 ..< n {
		b := needle[i]
		r := ascii_byte_rarity(b, ci)
		// In CI mode, non-alpha bytes are case-invariant and can use hardware `memchr` directly!
		if ci && !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')) {
			r += 300
		}
		if r >= best_r {
			best_r = r
			rare_off = i
		}
	}
	best_g := -1
	guard_off = rare_off == 0 ? n - 1 : 0
	for i in 0 ..< n {
		if i == rare_off {
			continue
		}
		dist_bonus := abs(i - rare_off) * 2
		g := ascii_byte_rarity(needle[i], ci) + min(dist_bonus, 24)
		if needle[i] != needle[rare_off] {
			g += 32
		}
		if g > best_g {
			best_g = g
			guard_off = i
		}
	}
	return rare_off, guard_off
}

fast_index_byte :: #force_inline proc "contextless" (s: string, b: u8) -> int #no_bounds_check {
	if len(s) == 0 {
		return -1
	}
	base := raw_data(s)
	p := memchr(base, c.int(b), c.size_t(len(s)))
	if p == nil {
		return -1
	}
	return int(uintptr(p) - uintptr(base))
}

fast_last_index_byte :: #force_inline proc "contextless" (s: string, b: u8) -> int #no_bounds_check {
	if len(s) == 0 {
		return -1
	}
	when ODIN_OS == .Linux || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD {
		base := raw_data(s)
		p := memrchr(base, c.int(b), c.size_t(len(s)))
		if p == nil {
			return -1
		}
		return int(uintptr(p) - uintptr(base))
	} else {
		return bytes.last_index_byte(transmute([]u8)s, b)
	}
}

fast_has_zero_byte :: #force_inline proc "contextless" (data: []u8) -> bool {
	if len(data) == 0 {
		return false
	}
	return memchr(raw_data(data), 0, c.size_t(len(data))) != nil
}

// Fast exact substring search using rarest-byte `memchr` + guard byte + `memory_compare`.
fast_index :: #force_inline proc "contextless" (haystack, needle: string) -> int #no_bounds_check {
	n := len(needle)
	if n == 0 {
		return 0
	}
	if n == 1 {
		return fast_index_byte(haystack, needle[0])
	}
	rare_off, guard_off := select_needle_anchors(needle, false)
	return fast_index_anchored(haystack, needle, rare_off, guard_off)
}

fast_index_anchored :: proc "contextless" (
	haystack, needle: string,
	rare_off, guard_off: int,
) -> int #no_bounds_check {
	n := len(needle)
	h_len := len(haystack)
	if n == 0 {
		return 0
	}
	if n > h_len {
		return -1
	}
	if n == 1 {
		return fast_index_byte(haystack, needle[0])
	}

	h_ptr := raw_data(haystack)
	n_ptr := raw_data(needle)
	rare_b := c.int(needle[rare_off])
	guard_b := needle[guard_off]
	max_start := h_len - n

	search_pos := rare_off
	search_end := max_start + rare_off + 1

	for search_pos < search_end {
		rem := search_end - search_pos
		p := memchr(h_ptr[search_pos:], rare_b, c.size_t(rem))
		if p == nil {
			return -1
		}
		hit_rare := int(uintptr(p) - uintptr(h_ptr))
		cand := hit_rare - rare_off
		if h_ptr[cand + guard_off] == guard_b {
			if n == 2 || runtime.memory_compare(h_ptr[cand:], n_ptr, n) == 0 {
				return cand
			}
		}
		search_pos = hit_rare + 1
	}
	return -1
}

@(private = "file")
match_ci_at :: #force_inline proc "contextless" (h_ptr, n_lower_ptr: [^]u8, n: int) -> bool #no_bounds_check {
	for i in 0 ..< n {
		nc := n_lower_ptr[i]
		hb := h_ptr[i]
		if nc >= 'a' && nc <= 'z' {
			if (hb | 0x20) != nc {
				return false
			}
		} else {
			if hb != nc {
				return false
			}
		}
	}
	return true
}

fast_has_prefix_ci :: #force_inline proc "contextless" (s, prefix_lower: string) -> bool #no_bounds_check {
	if len(s) < len(prefix_lower) {
		return false
	}
	return match_ci_at(raw_data(s), raw_data(prefix_lower), len(prefix_lower))
}

// Fast ASCII case-insensitive substring search (`needle_lower` must have 'A'..'Z' folded to 'a'..'z').
fast_index_ci :: #force_inline proc "contextless" (haystack, needle_lower: string) -> int #no_bounds_check {
	n := len(needle_lower)
	if n == 0 {
		return 0
	}
	if n == 1 {
		b := needle_lower[0]
		if b >= 'a' && b <= 'z' {
			return fast_index_byte2(haystack, b, b - 0x20)
		}
		return fast_index_byte(haystack, b)
	}
	rare_off, guard_off := select_needle_anchors(needle_lower, true)
	return fast_index_ci_anchored(haystack, needle_lower, rare_off, guard_off)
}

fast_index_ci_anchored :: proc "contextless" (
	haystack, needle_lower: string,
	rare_off, guard_off: int,
) -> int #no_bounds_check {
	n := len(needle_lower)
	h_len := len(haystack)
	if n == 0 {
		return 0
	}
	if n > h_len {
		return -1
	}
	if n == 1 {
		b := needle_lower[0]
		if b >= 'a' && b <= 'z' {
			return fast_index_byte2(haystack, b, b - 0x20)
		}
		return fast_index_byte(haystack, b)
	}

	h_ptr := raw_data(haystack)
	n_ptr := raw_data(needle_lower)
	rare_c := needle_lower[rare_off]
	guard_c := needle_lower[guard_off]
	max_start := h_len - n

	// Path A: `rare_c` is case-invariant (digit, '_', '=', ':', '-', ' ', etc.) -> hardware `memchr`!
	if !(rare_c >= 'a' && rare_c <= 'z') {
		guard_is_alpha := guard_c >= 'a' && guard_c <= 'z'
		search_pos := rare_off
		search_end := max_start + rare_off + 1
		for search_pos < search_end {
			p := memchr(h_ptr[search_pos:], c.int(rare_c), c.size_t(search_end - search_pos))
			if p == nil {
				return -1
			}
			hit_rare := int(uintptr(p) - uintptr(h_ptr))
			cand := hit_rare - rare_off
			gb := h_ptr[cand + guard_off]
			guard_ok := guard_is_alpha ? ((gb | 0x20) == guard_c) : (gb == guard_c)
			if guard_ok && match_ci_at(h_ptr[cand:], n_ptr, n) {
				return cand
			}
			search_pos = hit_rare + 1
		}
		return -1
	}

	// Path B: Both `rare_c` and `guard_c` are ASCII lowercase letters ('a'..'z').
	// Use SIMD packed-pair case-folded scan: ((v_rare | 0x20) == rare_c) & ((v_guard | 0x20) == guard_c).
	rare_vec: simd.u8x16 = rare_c
	guard_vec: simd.u8x16 = guard_c
	case_bit: simd.u8x16 = 0x20

	i := 0
	// Safe bound so both `i + rare_off + 16 <= h_len` and `i + guard_off + 16 <= h_len` and `i + 15 <= max_start`
	simd_limit := max_start - 15
	for i + 48 <= simd_limit {
		#unroll for k in 0 ..< 4 {
			base := i + k * 16
			vr := intrinsics.unaligned_load(cast(^simd.u8x16)(&h_ptr[base + rare_off]))
			vg := intrinsics.unaligned_load(cast(^simd.u8x16)(&h_ptr[base + guard_off]))
			eq_r := simd.lanes_eq(vr | case_bit, rare_vec)
			eq_g := simd.lanes_eq(vg | case_bit, guard_vec)
			m := transmute(u16)simd.extract_msbs(eq_r & eq_g)
			for m != 0 {
				lane := int(bits.count_trailing_zeros(m))
				cand := base + lane
				if match_ci_at(h_ptr[cand:], n_ptr, n) {
					return cand
				}
				m &= m - 1
			}
		}
		i += 64
	}
	for i <= simd_limit {
		vr := intrinsics.unaligned_load(cast(^simd.u8x16)(&h_ptr[i + rare_off]))
		vg := intrinsics.unaligned_load(cast(^simd.u8x16)(&h_ptr[i + guard_off]))
		eq_r := simd.lanes_eq(vr | case_bit, rare_vec)
		eq_g := simd.lanes_eq(vg | case_bit, guard_vec)
		m := transmute(u16)simd.extract_msbs(eq_r & eq_g)
		for m != 0 {
			lane := int(bits.count_trailing_zeros(m))
			cand := i + lane
			if match_ci_at(h_ptr[cand:], n_ptr, n) {
				return cand
			}
			m &= m - 1
		}
		i += 16
	}
	for ; i <= max_start; i += 1 {
		if (h_ptr[i + rare_off] | 0x20) == rare_c &&
		   (h_ptr[i + guard_off] | 0x20) == guard_c &&
		   match_ci_at(h_ptr[i:], n_ptr, n) {
			return i
		}
	}
	return -1
}

// Fast 2-byte SIMD scan: finds first index in `s` equal to `b0` or `b1`.
fast_index_byte2 :: proc "contextless" (s: string, b0, b1: u8) -> int #no_bounds_check {
	n := len(s)
	if n == 0 {
		return -1
	}
	if b0 == b1 {
		return fast_index_byte(s, b0)
	}
	ptr := raw_data(s)
	lo0 := b0 | 0x20
	lo1 := b1 | 0x20
	is_case_pair := (lo0 == lo1) && (lo0 >= 'a' && lo0 <= 'z')

	i := 0
	if is_case_pair {
		target_vec: simd.u8x16 = lo0
		case_bit: simd.u8x16 = 0x20
		for i + 64 <= n {
			#unroll for k in 0 ..< 4 {
				base := i + k * 16
				v := intrinsics.unaligned_load(cast(^simd.u8x16)(&ptr[base]))
				m := transmute(u16)simd.extract_msbs(simd.lanes_eq(v | case_bit, target_vec))
				if m != 0 {
					return base + int(bits.count_trailing_zeros(m))
				}
			}
			i += 64
		}
		for i + 16 <= n {
			v := intrinsics.unaligned_load(cast(^simd.u8x16)(&ptr[i]))
			m := transmute(u16)simd.extract_msbs(simd.lanes_eq(v | case_bit, target_vec))
			if m != 0 {
				return i + int(bits.count_trailing_zeros(m))
			}
			i += 16
		}
	} else {
		v0: simd.u8x16 = b0
		v1: simd.u8x16 = b1
		for i + 64 <= n {
			#unroll for k in 0 ..< 4 {
				base := i + k * 16
				v := intrinsics.unaligned_load(cast(^simd.u8x16)(&ptr[base]))
				hit := simd.lanes_eq(v, v0) | simd.lanes_eq(v, v1)
				m := transmute(u16)simd.extract_msbs(hit)
				if m != 0 {
					return base + int(bits.count_trailing_zeros(m))
				}
			}
			i += 64
		}
		for i + 16 <= n {
			v := intrinsics.unaligned_load(cast(^simd.u8x16)(&ptr[i]))
			hit := simd.lanes_eq(v, v0) | simd.lanes_eq(v, v1)
			m := transmute(u16)simd.extract_msbs(hit)
			if m != 0 {
				return i + int(bits.count_trailing_zeros(m))
			}
			i += 16
		}
	}

	for ; i < n; i += 1 {
		c_val := ptr[i]
		if c_val == b0 || c_val == b1 {
			return i
		}
	}
	return -1
}

// Vectorized SIMD newline (`\n`) counter across arbitrary byte slices.
fast_count_newlines :: proc "contextless" (data: []u8) -> int #no_bounds_check {
	n := len(data)
	if n == 0 {
		return 0
	}
	ptr := raw_data(data)
	nl_vec: simd.u8x16 = '\n'
	total := 0
	i := 0
	for i + 64 <= n {
		v0 := intrinsics.unaligned_load(cast(^simd.u8x16)(&ptr[i]))
		v1 := intrinsics.unaligned_load(cast(^simd.u8x16)(&ptr[i + 16]))
		v2 := intrinsics.unaligned_load(cast(^simd.u8x16)(&ptr[i + 32]))
		v3 := intrinsics.unaligned_load(cast(^simd.u8x16)(&ptr[i + 48]))
		m0 := transmute(u16)simd.extract_msbs(simd.lanes_eq(v0, nl_vec))
		m1 := transmute(u16)simd.extract_msbs(simd.lanes_eq(v1, nl_vec))
		m2 := transmute(u16)simd.extract_msbs(simd.lanes_eq(v2, nl_vec))
		m3 := transmute(u16)simd.extract_msbs(simd.lanes_eq(v3, nl_vec))
		comb := u64(m0) | (u64(m1) << 16) | (u64(m2) << 32) | (u64(m3) << 48)
		total += int(bits.count_ones(comb))
		i += 64
	}
	for i + 16 <= n {
		v := intrinsics.unaligned_load(cast(^simd.u8x16)(&ptr[i]))
		m := transmute(u16)simd.extract_msbs(simd.lanes_eq(v, nl_vec))
		total += int(bits.count_ones(m))
		i += 16
	}
	for ; i < n; i += 1 {
		if ptr[i] == '\n' {
			total += 1
		}
	}
	return total
}
