package regenx

import "core:strings"

MAX_GROUPS :: 16

@(private = "file")
MAX_VM_DEPTH :: 6

@(private = "file")
INLINE_PCS :: 512

@(private = "file")
INLINE_STACK :: 4096

@(private = "file")
Fast_Thread :: struct {
	pc: u32,
	sp: int,
}

@(private = "file")
Fast_Frame :: struct {
	gen:       u32,
	split_gen: [INLINE_PCS]u32,
	split_sp:  [INLINE_PCS]int,
	stack:     [INLINE_STACK]Fast_Thread,
}

@(private = "file")
@(thread_local)
tls_frames: [MAX_VM_DEPTH]Fast_Frame

Thread :: struct {
	pc:    u32,
	sp:    int,
	saves: [MAX_GROUPS * 2]int,
}

check_prefix_guards :: #force_inline proc "contextless" (prog: ^Program, text: string, hit: int) -> bool #no_bounds_check {
	ng := int(prog.num_prefix_guards)
	if ng == 0 {
		return true
	}
	if hit + int(prog.max_guard_end) > len(text) {
		return false
	}
	ptr := raw_data(text)
	for i in 0 ..< ng {
		g := prog.prefix_guards[i]
		b := ptr[hit + int(g.offset)]
		if (g.bm[b >> 6] & (u64(1) << (b & 63))) == 0 {
			return false
		}
	}
	return true
}

// Matches `prog` against `input`.
// If `captures` is provided (len >= (prog.num_groups + 1) * 2), fills [start, end] byte offsets.
vm_match :: proc(
	prog: Program,
	input: string,
	anchored := false,
	captures: []int = nil,
	search_from := 0,
	skip_req_check := false,
) -> bool {
	if len(prog.code) == 0 || search_from > len(input) {
		return false
	}
	must_start_at_zero := anchored || prog.must_start_at_zero
	if must_start_at_zero && search_from > 0 {
		return false
	}

	// Fast pure-literal bypass (zero bytecode VM dispatch)
	if prog.is_literal {
		lit := prog.prefix_lit
		lit_len := len(lit)
		if must_start_at_zero {
			ok := prog.prefix_ci ? fast_has_prefix_ci(input[search_from:], lit) : strings.has_prefix(input[search_from:], lit)
			if !ok {
				return false
			}
			if captures != nil {
				if len(captures) >= 1 do captures[0] = search_from
				if len(captures) >= 2 do captures[1] = search_from + lit_len
				for i := 2; i < len(captures); i += 1 {
					captures[i] = -1
				}
			}
			return true
		}
		rel :=
			prog.prefix_ci ? fast_index_ci_anchored(input[search_from:], lit, int(prog.prefix_rare_off), int(prog.prefix_guard_off)) : fast_index_anchored(input[search_from:], lit, int(prog.prefix_rare_off), int(prog.prefix_guard_off))
		if rel < 0 {
			return false
		}
		pos := search_from + rel
		if captures != nil {
			if len(captures) >= 1 do captures[0] = pos
			if len(captures) >= 2 do captures[1] = pos + lit_len
			for i := 2; i < len(captures); i += 1 {
				captures[i] = -1
			}
		}
		return true
	}

	// Fast mandatory literal substring rejection (e.g. " :: proc" in `\w+(?= :: proc)`)
	if !skip_req_check && len(prog.req_lit) >= 1 {
		found_req: int
		if prog.req_ci {
			found_req = fast_index_ci_anchored(input, prog.req_lit, int(prog.req_rare_off), int(prog.req_guard_off))
		} else if len(prog.req_lit) == 1 {
			found_req = fast_index_byte(input, prog.req_lit[0])
		} else {
			found_req = fast_index_anchored(input, prog.req_lit, int(prog.req_rare_off), int(prog.req_guard_off))
		}
		if found_req < 0 {
			return false
		}
	}

	need_subgroups := captures != nil && len(captures) > 2 && prog.num_groups > 0
	max_start := must_start_at_zero ? search_from : len(input)
	has_prefix_lit := len(prog.prefix_lit) >= 2
	first_b := prog.first_byte
	first_b2 := prog.first_byte2
	has_fbm := prog.has_first_bitmap
	fbm := prog.first_bitmap
	p_copy := prog

	start_sp := search_from
	for start_sp <= max_start {
		// Advance `start_sp` directly to next viable start byte/prefix
		if has_prefix_lit {
			if must_start_at_zero {
				ok :=
					prog.prefix_ci ? fast_has_prefix_ci(input[start_sp:], prog.prefix_lit) : strings.has_prefix(input[start_sp:], prog.prefix_lit)
				if !ok || !check_prefix_guards(&p_copy, input, start_sp) {
					return false
				}
			} else {
				rel :=
					prog.prefix_ci ? fast_index_ci_anchored(input[start_sp:], prog.prefix_lit, int(prog.prefix_rare_off), int(prog.prefix_guard_off)) : fast_index_anchored(input[start_sp:], prog.prefix_lit, int(prog.prefix_rare_off), int(prog.prefix_guard_off))
				if rel < 0 {
					return false
				}
				start_sp += rel
				if !check_prefix_guards(&p_copy, input, start_sp) {
					start_sp += 1
					continue
				}
			}
		} else if first_b >= 0 && first_b2 >= 0 {
			if must_start_at_zero {
				if start_sp >= len(input) || (input[start_sp] != u8(first_b) && input[start_sp] != u8(first_b2)) {
					return false
				}
			} else {
				rel := fast_index_byte2(input[start_sp:], u8(first_b), u8(first_b2))
				if rel < 0 {
					return false
				}
				start_sp += rel
			}
		} else if first_b >= 0 {
			if must_start_at_zero {
				if start_sp >= len(input) || input[start_sp] != u8(first_b) {
					return false
				}
			} else {
				rel := fast_index_byte(input[start_sp:], u8(first_b))
				if rel < 0 {
					return false
				}
				start_sp += rel
			}
		} else if has_fbm {
			if must_start_at_zero {
				if start_sp >= len(input) || !bitmap_has(fbm, input[start_sp]) {
					return false
				}
			} else {
				for start_sp < len(input) && !bitmap_has(fbm, input[start_sp]) {
					start_sp += 1
				}
				if start_sp >= len(input) {
					return false
				}
			}
		}

		if !need_subgroups {
			if matched, end_sp := vm_exec_fast(prog, input, 0, start_sp, 0); matched {
				if captures != nil {
					if len(captures) >= 1 do captures[0] = start_sp
					if len(captures) >= 2 do captures[1] = end_sp
					for i := 2; i < len(captures); i += 1 {
						captures[i] = -1
					}
				}
				return true
			}
		} else {
			init_saves: [MAX_GROUPS * 2]int
			for &s in init_saves {
				s = -1
			}
			if matched, final_saves := vm_exec_saves(prog, input, 0, start_sp, init_saves); matched {
				n := min(len(captures), len(final_saves))
				copy(captures[:n], final_saves[:n])
				return true
			}
		}

		start_sp += 1
	}
	return false
}

// Zero-allocation fast path when subgroup captures (groups 1..N) are not requested.
@(private = "file")
vm_exec_fast :: proc(
	prog: Program,
	input: string,
	start_pc: u32,
	start_sp: int,
	depth: int,
) -> (
	bool,
	int,
) #no_bounds_check {
	code := prog.code
	bitmaps := prog.bitmaps
	in_len := len(input)

	if depth < MAX_VM_DEPTH && len(code) <= INLINE_PCS {
		frame := &tls_frames[depth]
		frame.gen += 1
		if frame.gen == 0 {
			frame.split_gen = {}
			frame.gen = 1
		}
		gen := frame.gen

		stack_len := 0
		var_overflow: [dynamic]Fast_Thread
		has_overflow := false

		pc := start_pc
		sp := start_sp

		for {
			inst := code[pc]
			switch inst.op {
			case .Char:
				if sp < in_len && input[sp] == u8(inst.arg1) {
					sp += 1
					pc += 1
					continue
				}
			case .Bitmap:
				if sp < in_len && bitmap_has(bitmaps[inst.arg1], input[sp]) {
					sp += 1
					pc += 1
					continue
				}
			case .Split:
				if frame.split_gen[pc] == gen && frame.split_sp[pc] == sp {
					// Zero-width loop guard -> fall through to backtrack
				} else {
					frame.split_gen[pc] = gen
					frame.split_sp[pc] = sp
					if stack_len < INLINE_STACK {
						frame.stack[stack_len] = Fast_Thread{pc = inst.arg2, sp = sp}
						stack_len += 1
					} else {
						if !has_overflow {
							var_overflow = make([dynamic]Fast_Thread, 0, 256, context.temp_allocator)
							has_overflow = true
						}
						append(&var_overflow, Fast_Thread{pc = inst.arg2, sp = sp})
					}
					pc = inst.arg1
					continue
				}
			case .Jmp:
				pc = inst.arg1
				continue
			case .Save:
				pc += 1
				continue
			case .Anchor:
				if check_anchor(Anchor_Kind(inst.arg1), input, sp) {
					pc += 1
					continue
				}
			case .Lookaround:
				sub_ok := false
				if inst.behind {
					if sp >= int(inst.width) {
						sub_ok, _ = vm_exec_fast(prog, input, inst.arg1, sp - int(inst.width), depth + 1)
					}
				} else {
					sub_ok, _ = vm_exec_fast(prog, input, inst.arg1, sp, depth + 1)
				}
				if sub_ok == inst.positive {
					pc = inst.arg2
					continue
				}
			case .Match:
				return true, sp
			}

			if has_overflow && len(var_overflow) > 0 {
				top := pop(&var_overflow)
				pc = top.pc
				sp = top.sp
				continue
			}
			if stack_len == 0 {
				return false, sp
			}
			stack_len -= 1
			top := frame.stack[stack_len]
			pc = top.pc
			sp = top.sp
		}
	}

	// Fallback for unusually large programs (>512 instructions) or deep nested lookarounds (>6)
	stack := make([dynamic]Fast_Thread, context.temp_allocator)
	last_split_sp := make([]int, len(code), context.temp_allocator)
	for &v in last_split_sp {
		v = -1
	}
	pc := start_pc
	sp := start_sp
	for {
		inst := code[pc]
		switch inst.op {
		case .Char:
			if sp < in_len && input[sp] == u8(inst.arg1) {
				sp += 1
				pc += 1
				continue
			}
		case .Bitmap:
			if sp < in_len && bitmap_has(bitmaps[inst.arg1], input[sp]) {
				sp += 1
				pc += 1
				continue
			}
		case .Split:
			if last_split_sp[pc] != sp {
				last_split_sp[pc] = sp
				append(&stack, Fast_Thread{pc = inst.arg2, sp = sp})
				pc = inst.arg1
				continue
			}
		case .Jmp:
			pc = inst.arg1
			continue
		case .Save:
			pc += 1
			continue
		case .Anchor:
			if check_anchor(Anchor_Kind(inst.arg1), input, sp) {
				pc += 1
				continue
			}
		case .Lookaround:
			sub_ok := false
			if inst.behind {
				if sp >= int(inst.width) {
					sub_ok, _ = vm_exec_fast(prog, input, inst.arg1, sp - int(inst.width), depth + 1)
				}
			} else {
				sub_ok, _ = vm_exec_fast(prog, input, inst.arg1, sp, depth + 1)
			}
			if sub_ok == inst.positive {
				pc = inst.arg2
				continue
			}
		case .Match:
			return true, sp
		}
		if len(stack) == 0 {
			return false, sp
		}
		top := pop(&stack)
		pc = top.pc
		sp = top.sp
	}
}

@(private = "file")
vm_exec_saves :: proc(
	prog: Program,
	input: string,
	start_pc: u32,
	start_sp: int,
	init_saves: [MAX_GROUPS * 2]int,
) -> (
	bool,
	[MAX_GROUPS * 2]int,
) {
	stack := make([dynamic]Thread, context.temp_allocator)
	last_split_sp := make([]int, len(prog.code), context.temp_allocator)
	for &v in last_split_sp {
		v = -1
	}
	pc := start_pc
	sp := start_sp
	saves := init_saves
	for {
		inst := prog.code[pc]
		switch inst.op {
		case .Char:
			if sp < len(input) && input[sp] == u8(inst.arg1) {
				sp += 1
				pc += 1
				continue
			}
		case .Bitmap:
			if sp < len(input) && bitmap_has(prog.bitmaps[inst.arg1], input[sp]) {
				sp += 1
				pc += 1
				continue
			}
		case .Split:
			if last_split_sp[pc] == sp {
				// Fall through to backtrack
			} else {
				last_split_sp[pc] = sp
				append(&stack, Thread{pc = inst.arg2, sp = sp, saves = saves})
				pc = inst.arg1
				continue
			}
		case .Jmp:
			pc = inst.arg1
			continue
		case .Save:
			if int(inst.arg1) < len(saves) {
				saves[inst.arg1] = sp
			}
			pc += 1
			continue
		case .Anchor:
			if check_anchor(Anchor_Kind(inst.arg1), input, sp) {
				pc += 1
				continue
			}
		case .Lookaround:
			sub_ok := false
			if inst.behind {
				if sp >= int(inst.width) {
					sub_ok, _ = vm_exec_fast(prog, input, inst.arg1, sp - int(inst.width), 1)
				}
			} else {
				sub_ok, _ = vm_exec_fast(prog, input, inst.arg1, sp, 1)
			}
			if sub_ok == inst.positive {
				pc = inst.arg2
				continue
			}
		case .Match:
			return true, saves
		}
		if len(stack) == 0 {
			return false, saves
		}
		top := pop(&stack)
		pc = top.pc
		sp = top.sp
		saves = top.saves
	}
}

@(private = "file")
check_anchor :: proc(kind: Anchor_Kind, input: string, sp: int) -> bool {
	switch kind {
	case .Start:
		return sp == 0
	case .End:
		return sp == len(input)
	case .Word_Boundary:
		prev_word := sp > 0 && bitmap_has(BITMAP_WORD, input[sp - 1])
		curr_word := sp < len(input) && bitmap_has(BITMAP_WORD, input[sp])
		return prev_word != curr_word
	}
	return false
}
