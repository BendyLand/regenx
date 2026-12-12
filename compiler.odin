package regenx

import "base:runtime"
import "core:fmt"
import "core:strings"

Op :: enum u8 {
	Char,        // match literal byte `arg1`
	Bitmap,      // match against `program.bitmaps[arg1]`
	Split,       // push `arg2` onto backtrack stack, jump to `arg1`
	Jmp,         // unconditional jump to `arg1`
	Save,        // record current string pos into `saves[arg1]`
	Anchor,      // check Anchor_Kind(arg1)
	Lookaround,  // evaluate sub-program at `arg1`; jump to `arg2` on success
	Match,       // accept match
}

Inst :: struct {
	op:       Op,
	arg1:     u32,
	arg2:     u32,
	// Extra metadata for Lookaround instructions
	positive: bool,
	behind:   bool,
	width:    u32,
}

MAX_PREFIX_GUARDS :: 6

Prefix_Guard :: struct {
	offset: u16,
	bm:     Bitmap,
}

Program :: struct {
	code:               []Inst,
	bitmaps:            []Bitmap,
	num_groups:         int,
	must_start_at_zero: bool,
	is_literal:         bool,
	first_byte:         i16,
	first_byte2:        i16,
	has_first_bitmap:   bool,
	first_bitmap:       Bitmap,
	prefix_lit:         string,
	prefix_ci:          bool,
	prefix_rare_off:    u16,
	prefix_guard_off:   u16,
	req_lit:            string,
	req_ci:             bool,
	req_rare_off:       u16,
	req_guard_off:      u16,
	jump_is_prefix:     bool,
	num_prefix_guards:  u8,
	max_guard_end:      u16,
	prefix_guards:      [MAX_PREFIX_GUARDS]Prefix_Guard,
}

@(private = "file")
Compiler :: struct {
	code:        [dynamic]Inst,
	bitmaps:     [dynamic]Bitmap,
	max_group:   int,
	ignore_case: bool,
}

compile :: proc(root: ^Node, allocator := context.allocator, ignore_case := false) -> Program {
	c := Compiler {
		code        = make([dynamic]Inst, allocator),
		bitmaps     = make([dynamic]Bitmap, allocator),
		ignore_case = ignore_case,
	}
	// Group 0 always records the overall match start/end span
	emit(&c, .Save, 0)
	compile_node(&c, root)
	emit(&c, .Save, 1)
	emit(&c, .Match)

	prog := Program {
		code        = c.code[:],
		bitmaps     = c.bitmaps[:],
		num_groups  = c.max_group,
		first_byte  = -1,
		first_byte2 = -1,
	}
	analyze_prefilter(&prog, root, ignore_case, allocator)
	return prog
}

destroy_program :: proc(prog: Program, allocator := context.allocator) {
	delete(prog.code, allocator)
	delete(prog.bitmaps, allocator)
	if len(prog.prefix_lit) > 0 {
		delete(prog.prefix_lit, allocator)
	}
	if len(prog.req_lit) > 0 {
		delete(prog.req_lit, allocator)
	}
}

@(private = "file")
compile_node :: proc(c: ^Compiler, node: ^Node) {
	if node == nil {
		return
	}

	switch v in node {
	case u8:
		if c.ignore_case && ((v >= 'a' && v <= 'z') || (v >= 'A' && v <= 'Z')) {
			bm: Bitmap
			bitmap_set(&bm, v)
			bitmap_set(&bm, v ~ 0x20)
			idx := add_bitmap(c, bm)
			emit(c, .Bitmap, idx)
		} else {
			emit(c, .Char, u32(v))
		}

	case Bitmap:
		bm := v
		if c.ignore_case {
			lower_bits := (bm[1] & BITMAP_LOWER[1]) >> 32
			upper_bits := (bm[1] & BITMAP_UPPER[1]) << 32
			bm[1] |= lower_bits | upper_bits
		}
		idx := add_bitmap(c, bm)
		emit(c, .Bitmap, idx)

	case []^Node:
		for child in v {
			compile_node(c, child)
		}

	case Alt_Node:
		compile_alt(c, v.branches)

	case Repeat_Node:
		compile_repeat(c, v)

	case Group_Node:
		if v.index > 0 {
			if v.index > c.max_group {
				c.max_group = v.index
			}
			emit(c, .Save, u32(v.index * 2))
			compile_node(c, v.child)
			emit(c, .Save, u32(v.index * 2 + 1))
		} else {
			compile_node(c, v.child)
		}

	case Anchor_Kind:
		emit(c, .Anchor, u32(v))

	case Lookaround_Node:
		la_pc := emit(
			c,
			.Lookaround,
			0,
			0,
			positive = v.positive,
			behind = v.behind,
			width = u32(v.fixed_width),
		)
		jmp_pc := emit(c, .Jmp, 0)

		// Inline sub-program terminated by its own .Match
		c.code[la_pc].arg1 = current_pc(c)
		compile_node(c, v.child)
		emit(c, .Match)

		after := current_pc(c)
		c.code[la_pc].arg2 = after
		c.code[jmp_pc].arg1 = after
	}
}

@(private = "file")
compile_alt :: proc(c: ^Compiler, branches: []^Node) {
	if len(branches) == 0 {
		return
	}
	if len(branches) == 1 {
		compile_node(c, branches[0])
		return
	}

	// Chain Splits for N branches: Split(branch_i, next_split), branch_i, Jmp(end)
	end_jmps := make([dynamic]u32, context.temp_allocator)
	for branch, i in branches {
		is_last := i == len(branches) - 1
		if !is_last {
			split_pc := emit(c, .Split, 0, 0)
			c.code[split_pc].arg1 = current_pc(c)
			compile_node(c, branch)
			jmp_pc := emit(c, .Jmp, 0)
			append(&end_jmps, jmp_pc)
			c.code[split_pc].arg2 = current_pc(c)
		} else {
			compile_node(c, branch)
		}
	}

	end_pc := current_pc(c)
	for jmp_pc in end_jmps {
		c.code[jmp_pc].arg1 = end_pc
	}
}

@(private = "file")
compile_repeat :: proc(c: ^Compiler, r: Repeat_Node) {
	// Emit `min` mandatory copies
	for _ in 0 ..< r.min {
		compile_node(c, r.child)
	}

	// Unbounded tail: {m,} -> emit zero-or-more (*) loop
	if r.max == -1 {
		loop_pc := current_pc(c)
		split_pc := emit(c, .Split, 0, 0)
		body_pc := current_pc(c)

		compile_node(c, r.child)
		emit(c, .Jmp, loop_pc)
		after_pc := current_pc(c)

		if r.greedy {
			c.code[split_pc].arg1 = body_pc
			c.code[split_pc].arg2 = after_pc
		} else {
			c.code[split_pc].arg1 = after_pc
			c.code[split_pc].arg2 = body_pc
		}
		return
	}

	// Bounded tail: {m,n} -> emit (n - m) optional (?) blocks
	optional_count := r.max - r.min
	for _ in 0 ..< optional_count {
		split_pc := emit(c, .Split, 0, 0)
		body_pc := current_pc(c)
		compile_node(c, r.child)
		after_pc := current_pc(c)

		if r.greedy {
			c.code[split_pc].arg1 = body_pc
			c.code[split_pc].arg2 = after_pc
		} else {
			c.code[split_pc].arg1 = after_pc
			c.code[split_pc].arg2 = body_pc
		}
	}
}

@(private = "file")
current_pc :: proc(c: ^Compiler) -> u32 {
	return u32(len(c.code))
}

@(private = "file")
emit :: proc(
	c: ^Compiler,
	op: Op,
	arg1: u32 = 0,
	arg2: u32 = 0,
	positive := false,
	behind := false,
	width: u32 = 0,
) -> u32 {
	pc := current_pc(c)
	append(
		&c.code,
		Inst {
			op = op,
			arg1 = arg1,
			arg2 = arg2,
			positive = positive,
			behind = behind,
			width = width,
		},
	)
	return pc
}

@(private = "file")
add_bitmap :: proc(c: ^Compiler, bm: Bitmap) -> u32 {
	for existing, i in c.bitmaps {
		if existing == bm {
			return u32(i)
		}
	}
	idx := u32(len(c.bitmaps))
	append(&c.bitmaps, bm)
	return idx
}

disassemble :: proc(prog: Program) {
	for inst, pc in prog.code {
		switch inst.op {
		case .Char:
			fmt.printf("%03d: CHAR   '%c' (0x%02x)\n", pc, inst.arg1, inst.arg1)
		case .Bitmap:
			fmt.printf("%03d: BITMAP #%d\n", pc, inst.arg1)
		case .Split:
			fmt.printf("%03d: SPLIT  %03d, %03d\n", pc, inst.arg1, inst.arg2)
		case .Jmp:
			fmt.printf("%03d: JMP    %03d\n", pc, inst.arg1)
		case .Save:
			fmt.printf("%03d: SAVE   %d\n", pc, inst.arg1)
		case .Anchor:
			fmt.printf("%03d: ANCHOR %v\n", pc, Anchor_Kind(inst.arg1))
		case .Lookaround:
			fmt.printf(
				"%03d: LOOK   target=%03d skip=%03d pos=%v behind=%v width=%d\n",
				pc,
				inst.arg1,
				inst.arg2,
				inst.positive,
				inst.behind,
				inst.width,
			)
		case .Match:
			fmt.printf("%03d: MATCH\n", pc)
		}
	}
}

// --- Static Prefilter Analysis for Fast Search Skipping ---

// Extracts a literal byte from `node` if it matches either a single byte (`is_ci = false`)
// or an ASCII upper/lower case-pair (`is_ci = true`, returning the lowercased byte `'a'..'z'`).
@(private = "file")
extract_literal_atom :: proc(node: ^Node, ignore_case: bool) -> (b: u8, is_ci: bool, ok: bool) {
	if node == nil {
		return 0, false, false
	}
	switch v in node {
	case u8:
		if ignore_case && ((v >= 'a' && v <= 'z') || (v >= 'A' && v <= 'Z')) {
			return v | 0x20, true, true
		}
		return v, false, true
	case Bitmap:
		eff := v
		if ignore_case {
			lo := (eff[1] & BITMAP_LOWER[1]) >> 32
			hi := (eff[1] & BITMAP_UPPER[1]) << 32
			eff[1] |= lo | hi
		}
		pop := bitmap_count(eff)
		if pop == 1 {
			for c_val in 0 ..= 255 {
				if bitmap_has(eff, u8(c_val)) {
					return u8(c_val), false, true
				}
			}
		} else if pop == 2 && eff[0] == 0 && eff[2] == 0 && eff[3] == 0 {
			lo := eff[1] & BITMAP_LOWER[1]
			hi := eff[1] & BITMAP_UPPER[1]
			if lo != 0 && (lo >> 32) == hi {
				for c_val in u8('a') ..= u8('z') {
					if bitmap_has(eff, c_val) {
						return c_val, true, true
					}
				}
			}
		}
	case []^Node, Alt_Node, Repeat_Node, Group_Node, Anchor_Kind, Lookaround_Node:
	}
	return 0, false, false
}

@(private = "file")
analyze_prefilter :: proc(
	prog: ^Program,
	root: ^Node,
	ignore_case: bool,
	allocator: runtime.Allocator,
) {
	if root == nil {
		return
	}
	if len(prog.code) >= 2 &&
	   prog.code[1].op == .Anchor &&
	   Anchor_Kind(prog.code[1].arg1) == .Start {
		prog.must_start_at_zero = true
	}

	// 0. Check if the entire regex is a pure literal (exact or full case-insensitive) with no captures
	if prog.num_groups == 0 {
		lit_buf: [64]u8
		if lit_len, lit_ci, pure_ok := extract_pure_literal(root, ignore_case, lit_buf[:]); pure_ok && lit_len >= 1 {
			has_crlf := false
			for b in lit_buf[:lit_len] {
				if b == '\n' || b == '\r' {
					has_crlf = true
					break
				}
			}
			if !has_crlf {
				prog.is_literal = true
				prog.prefix_lit = strings.clone(string(lit_buf[:lit_len]), allocator)
				prog.prefix_ci = lit_ci
				ro, go := select_needle_anchors(prog.prefix_lit, lit_ci)
				prog.prefix_rare_off = u16(ro)
				prog.prefix_guard_off = u16(go)
				if lit_len == 1 {
					if lit_ci {
						prog.first_byte = i16(lit_buf[0])
						prog.first_byte2 = i16(lit_buf[0] - 0x20)
					} else {
						prog.first_byte = i16(lit_buf[0])
					}
				}
				prog.jump_is_prefix = true
				return
			}
		}
	}

	// 1. Extract leading literal prefix at match start (exact or case-folded)
	var_prefix: [64]u8
	pref_ci := false
	pref_len := collect_leading_literals(root, ignore_case, var_prefix[:], 0, &pref_ci)
	if pref_len < 0 {
		pref_len = -pref_len - 1
	}
	if pref_len >= 2 {
		if pref_ci {
			for i in 0 ..< pref_len {
				if var_prefix[i] >= 'A' && var_prefix[i] <= 'Z' {
					var_prefix[i] |= 0x20
				}
			}
		}
		prog.prefix_lit = strings.clone(string(var_prefix[:pref_len]), allocator)
		prog.prefix_ci = pref_ci
		ro, go := select_needle_anchors(prog.prefix_lit, pref_ci)
		prog.prefix_rare_off = u16(ro)
		prog.prefix_guard_off = u16(go)
		collect_prefix_guards(root, ignore_case, pref_len, prog)
	} else if pref_len == 1 {
		if pref_ci {
			lo := var_prefix[0] | 0x20
			prog.first_byte = i16(lo)
			prog.first_byte2 = i16(lo - 0x20)
		} else {
			prog.first_byte = i16(var_prefix[0])
		}
	}

	// 2. If no multi-byte literal prefix, compute first-consumed-byte set (e.g. `\d`, `(?:seed|beam)`)
	if len(prog.prefix_lit) == 0 && prog.first_byte < 0 {
		if fbm, can_empty, ok := compute_first_bytes(root, ignore_case); ok && !can_empty {
			pop := bitmap_count(fbm)
			if pop == 1 {
				for c_val in 0 ..= 255 {
					if bitmap_has(fbm, u8(c_val)) {
						prog.first_byte = i16(c_val)
						break
					}
				}
			} else if pop == 2 {
				found := 0
				pair: [2]i16
				for c_val in 0 ..= 255 {
					if bitmap_has(fbm, u8(c_val)) {
						pair[found] = i16(c_val)
						found += 1
						if found == 2 do break
					}
				}
				prog.first_byte = pair[0]
				prog.first_byte2 = pair[1]
				prog.has_first_bitmap = true
				prog.first_bitmap = fbm
			} else if pop > 2 && pop < 250 {
				prog.has_first_bitmap = true
				prog.first_bitmap = fbm
			}
		}
	}

	// 3. Extract highest-selectivity mandatory literal anywhere (distinct from `prefix_lit`)
	best_cand: Lit_Candidate
	find_best_mandatory_literal(root, ignore_case, prog.prefix_lit, prog.prefix_ci, &best_cand)
	if best_cand.length >= 2 || (best_cand.length == 1 && !best_cand.ci && len(prog.prefix_lit) == 0 && ascii_byte_rarity(best_cand.buf[0], false) >= 115) {
		prog.req_lit = strings.clone(string(best_cand.buf[:best_cand.length]), allocator)
		prog.req_ci = best_cand.ci
		ro, go := select_needle_anchors(prog.req_lit, best_cand.ci)
		prog.req_rare_off = u16(ro)
		prog.req_guard_off = u16(go)
	}

	// 4. Choose which needle (`prefix_lit` vs `req_lit`) is more selective for line-jumping
	pref_can_jump := can_needle_jump_lines(prog.prefix_lit, prog.prefix_ci)
	req_can_jump := can_needle_jump_lines(prog.req_lit, prog.req_ci)
	if pref_can_jump && req_can_jump {
		p_score := score_literal_selectivity(transmute([]u8)prog.prefix_lit, prog.prefix_ci) + 24 + int(prog.num_prefix_guards) * 16
		r_score := score_literal_selectivity(transmute([]u8)prog.req_lit, prog.req_ci)
		prog.jump_is_prefix = p_score >= r_score
	} else if pref_can_jump {
		prog.jump_is_prefix = true
	} else {
		prog.jump_is_prefix = false
	}
}

@(private = "file")
can_needle_jump_lines :: proc(s: string, ci: bool) -> bool {
	if len(s) == 0 {
		return false
	}
	if len(s) == 1 && (ci || ascii_byte_rarity(s[0], false) < 160) {
		return false
	}
	return fast_index_byte(s, '\n') < 0 && fast_index_byte(s, '\r') < 0
}

// Verifies whether `root` matches a pure fixed literal string (either 100% case-exact or
// 100% ASCII case-insensitive where every ASCII letter accepts both cases and non-letters are exact).
@(private = "file")
extract_pure_literal :: proc(
	root: ^Node,
	ignore_case: bool,
	buf: []u8,
) -> (
	length: int,
	is_ci: bool,
	ok: bool,
) {
	has_exact_alpha := false
	has_ci_alpha := false

	walk :: proc(
		node: ^Node,
		ignore_case: bool,
		buf: []u8,
		pos: ^int,
		has_exact_alpha: ^bool,
		has_ci_alpha: ^bool,
	) -> bool {
		if node == nil {
			return false
		}
		if b, atom_ci, atom_ok := extract_literal_atom(node, ignore_case); atom_ok {
			if pos^ >= len(buf) {
				return false
			}
			is_alpha := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
			if is_alpha {
				if atom_ci {
					has_ci_alpha^ = true
				} else {
					has_exact_alpha^ = true
				}
			}
			buf[pos^] = b
			pos^ += 1
			return true
		}
		switch v in node {
		case []^Node:
			if len(v) == 0 {
				return false
			}
			for child in v {
				if !walk(child, ignore_case, buf, pos, has_exact_alpha, has_ci_alpha) {
					return false
				}
			}
			return true
		case Group_Node:
			if v.index == 0 {
				return walk(v.child, ignore_case, buf, pos, has_exact_alpha, has_ci_alpha)
			}
			return false
		case Repeat_Node:
			if v.min == v.max && v.min >= 1 && v.min <= 32 {
				for _ in 0 ..< v.min {
					if !walk(v.child, ignore_case, buf, pos, has_exact_alpha, has_ci_alpha) {
						return false
					}
				}
				return true
			}
			return false
		case u8, Bitmap, Alt_Node, Anchor_Kind, Lookaround_Node:
			return false
		}
		return false
	}

	pos := 0
	if !walk(root, ignore_case, buf, &pos, &has_exact_alpha, &has_ci_alpha) || pos == 0 {
		return 0, false, false
	}
	// Mixed case-sensitivity across letters (e.g. `foo[aA]bar` without `-i`) is not a uniform CI literal
	if has_ci_alpha && has_exact_alpha {
		return 0, false, false
	}
	if has_ci_alpha {
		for i in 0 ..< pos {
			if buf[i] >= 'A' && buf[i] <= 'Z' {
				buf[i] |= 0x20
			}
		}
	}
	return pos, has_ci_alpha, true
}

@(private = "file")
collect_leading_literals :: proc(
	node: ^Node,
	ignore_case: bool,
	buf: []u8,
	pos: int,
	any_ci: ^bool,
) -> int {
	if node == nil || pos >= len(buf) {
		return -(pos + 1)
	}
	if b, is_ci, ok := extract_literal_atom(node, ignore_case); ok {
		if is_ci {
			any_ci^ = true
		}
		buf[pos] = b
		return pos + 1
	}
	switch v in node {
	case Anchor_Kind, Lookaround_Node:
		// Zero-width assertions at the start do not advance `sp`
		return pos
	case Group_Node:
		return collect_leading_literals(v.child, ignore_case, buf, pos, any_ci)
	case []^Node:
		cur := pos
		for child in v {
			next := collect_leading_literals(child, ignore_case, buf, cur, any_ci)
			if next < 0 {
				return next
			}
			cur = next
			if cur >= len(buf) {
				return -(cur + 1)
			}
		}
		return cur
	case Repeat_Node:
		if v.min >= 1 {
			if b, is_ci, ok := extract_literal_atom(v.child, ignore_case); ok {
				if is_ci {
					any_ci^ = true
				}
				cur := pos
				copies := min(v.min, len(buf) - cur)
				for _ in 0 ..< copies {
					buf[cur] = b
					cur += 1
				}
				if v.min == v.max && cur < len(buf) {
					return cur
				}
				return -(cur + 1)
			}
		}
		return -(pos + 1)
	case u8, Bitmap, Alt_Node:
		return -(pos + 1)
	}
	return -(pos + 1)
}

// Records up to `MAX_PREFIX_GUARDS` mandatory single-byte bitmap constraints at fixed offsets
// immediately after `prefix_lit` (e.g. `\d{4}ms` after `latency=` or `\d\d` after `status=5`).
@(private = "file")
collect_prefix_guards :: proc(root: ^Node, ignore_case: bool, pref_len: int, prog: ^Program) {
	raw_guards: [16]Prefix_Guard
	raw_count := 0
	cur_offset := 0
	stopped := false

	atom_to_guard_bm :: proc(node: ^Node, ignore_case: bool) -> (bm: Bitmap, ok: bool) {
		if node == nil {
			return {}, false
		}
		switch v in node {
		case u8:
			if v == '\n' {
				return {}, false
			}
			bitmap_set(&bm, v)
			if ignore_case && ((v >= 'a' && v <= 'z') || (v >= 'A' && v <= 'Z')) {
				bitmap_set(&bm, v ~ 0x20)
			}
			return bm, true
		case Bitmap:
			bm = v
			if ignore_case {
				lo := (bm[1] & BITMAP_LOWER[1]) >> 32
				hi := (bm[1] & BITMAP_UPPER[1]) << 32
				bm[1] |= lo | hi
			}
			// Single-line matches never consume `\n`
			bm[0] &~= (u64(1) << '\n')
			return bm, bitmap_count(bm) > 0
		case []^Node, Alt_Node, Repeat_Node, Group_Node, Anchor_Kind, Lookaround_Node:
		}
		return {}, false
	}

	walk_fixed :: proc(
		node: ^Node,
		ignore_case: bool,
		pref_len: int,
		cur_offset: ^int,
		raw_guards: ^[16]Prefix_Guard,
		raw_count: ^int,
		stopped: ^bool,
	) {
		if node == nil || stopped^ || cur_offset^ >= 256 {
			stopped^ = true
			return
		}
		if gbm, ok := atom_to_guard_bm(node, ignore_case); ok {
			off := cur_offset^
			cur_offset^ += 1
			if off >= pref_len && bitmap_count(gbm) < 250 && raw_count^ < len(raw_guards^) {
				raw_guards^[raw_count^] = Prefix_Guard{offset = u16(off), bm = gbm}
				raw_count^ += 1
			}
			return
		}
		switch v in node {
		case Anchor_Kind, Lookaround_Node:
			if cur_offset^ < pref_len {
				return
			}
			stopped^ = true
		case Group_Node:
			walk_fixed(v.child, ignore_case, pref_len, cur_offset, raw_guards, raw_count, stopped)
		case []^Node:
			for child in v {
				walk_fixed(child, ignore_case, pref_len, cur_offset, raw_guards, raw_count, stopped)
				if stopped^ {
					return
				}
			}
		case Repeat_Node:
			if v.min >= 1 {
				if gbm, ok := atom_to_guard_bm(v.child, ignore_case); ok {
					copies := min(v.min, 32)
					for _ in 0 ..< copies {
						off := cur_offset^
						cur_offset^ += 1
						if off >= pref_len && bitmap_count(gbm) < 250 && raw_count^ < len(raw_guards^) {
							raw_guards^[raw_count^] = Prefix_Guard{offset = u16(off), bm = gbm}
							raw_count^ += 1
						}
					}
					if v.min != v.max || v.min > 32 {
						stopped^ = true
					}
					return
				}
			}
			stopped^ = true
		case u8, Bitmap, Alt_Node:
			stopped^ = true
		}
	}

	walk_fixed(root, ignore_case, pref_len, &cur_offset, &raw_guards, &raw_count, &stopped)
	if raw_count == 0 {
		return
	}

	// Put the narrowest / furthest guards first so non-matching prefixes (e.g. `latency=25ms` vs `\d{4}ms`) fail on check #1!
	used: [16]bool
	out_n := min(raw_count, MAX_PREFIX_GUARDS)
	max_end: u16 = u16(pref_len)
	for slot in 0 ..< out_n {
		best_i := -1
		best_pri := -1
		for i in 0 ..< raw_count {
			if used[i] do continue
			pop := bitmap_count(raw_guards[i].bm)
			// Smaller popcount (narrower class/literal) + larger offset = higher rejection power
			pri := (256 - pop) * 4 + int(raw_guards[i].offset) * 3
			if pri > best_pri {
				best_pri = pri
				best_i = i
			}
		}
		if best_i < 0 do break
		used[best_i] = true
		g := raw_guards[best_i]
		prog.prefix_guards[slot] = g
		if g.offset + 1 > max_end {
			max_end = g.offset + 1
		}
	}
	prog.num_prefix_guards = u8(out_n)
	prog.max_guard_end = max_end
}

@(private = "file")
compute_first_bytes :: proc(node: ^Node, ignore_case: bool) -> (bm: Bitmap, can_empty: bool, ok: bool) {
	if node == nil {
		return {}, true, true
	}
	switch v in node {
	case Anchor_Kind, Lookaround_Node:
		return {}, true, true
	case u8:
		bitmap_set(&bm, v)
		if ignore_case && ((v >= 'a' && v <= 'z') || (v >= 'A' && v <= 'Z')) {
			bitmap_set(&bm, v ~ 0x20)
		}
		return bm, false, true
	case Bitmap:
		res := v
		if ignore_case {
			lo := (res[1] & BITMAP_LOWER[1]) >> 32
			hi := (res[1] & BITMAP_UPPER[1]) << 32
			res[1] |= lo | hi
		}
		return res, false, bitmap_count(res) > 0
	case Group_Node:
		return compute_first_bytes(v.child, ignore_case)
	case Repeat_Node:
		if v.max == 0 {
			return {}, true, true
		}
		cbm, c_empty, cok := compute_first_bytes(v.child, ignore_case)
		return cbm, (v.min == 0 || c_empty), cok
	case []^Node:
		all_empty := true
		for child in v {
			cbm, c_empty, cok := compute_first_bytes(child, ignore_case)
			if !cok {
				return {}, true, false
			}
			bm = bitmap_union(bm, cbm)
			if !c_empty {
				all_empty = false
				break
			}
		}
		return bm, all_empty, true
	case Alt_Node:
		if len(v.branches) == 0 {
			return {}, true, true
		}
		any_empty := false
		for br in v.branches {
			cbm, c_empty, cok := compute_first_bytes(br, ignore_case)
			if !cok {
				return {}, true, false
			}
			bm = bitmap_union(bm, cbm)
			if c_empty {
				any_empty = true
			}
		}
		return bm, any_empty, true
	}
	return {}, true, false
}

@(private = "file")
Lit_Candidate :: struct {
	buf:    [64]u8,
	length: int,
	ci:     bool,
	score:  int,
}

@(private = "file")
consider_lit_candidate :: proc(
	run: []u8,
	run_ci: bool,
	prefix_lit: string,
	prefix_ci: bool,
	best: ^Lit_Candidate,
) {
	if len(run) == 0 {
		return
	}
	norm: [64]u8
	n := min(len(run), len(norm))
	copy(norm[:n], run[:n])
	if run_ci {
		for i in 0 ..< n {
			if norm[i] >= 'A' && norm[i] <= 'Z' {
				norm[i] |= 0x20
			}
		}
	}
	cand_str := string(norm[:n])
	// Skip candidates already subsumed by `prefix_lit`
	if len(prefix_lit) > 0 {
		if !prefix_ci && !run_ci && fast_index(prefix_lit, cand_str) >= 0 {
			return
		}
		if (prefix_ci || run_ci) && fast_index_ci(prefix_lit, cand_str) >= 0 {
			return
		}
	}
	sc := score_literal_selectivity(norm[:n], run_ci)
	if n == 1 {
		// Single-byte fallback only if no >=2-byte mandatory literal exists
		if best.length >= 2 || run_ci {
			return
		}
	} else if best.length == 1 {
		// Any >=2-byte mandatory literal beats a 1-byte fallback
		best.score = -1
	}
	if sc > best.score {
		copy(best.buf[:n], norm[:n])
		best.length = n
		best.ci = run_ci
		best.score = sc
	}
}

@(private = "file")
find_best_mandatory_literal :: proc(
	node: ^Node,
	ignore_case: bool,
	prefix_lit: string,
	prefix_ci: bool,
	best: ^Lit_Candidate,
) {
	if node == nil {
		return
	}
	if b, is_ci, ok := extract_literal_atom(node, ignore_case); ok {
		one := [1]u8{b}
		consider_lit_candidate(one[:], is_ci, prefix_lit, prefix_ci, best)
		return
	}
	switch v in node {
	case []^Node:
		run_buf: [64]u8
		run_len := 0
		run_ci := false
		// Also track exact-only sub-runs inside mixed exact+CI runs
		exact_buf: [64]u8
		exact_len := 0
		for child in v {
			if b, is_ci, ok := extract_literal_atom(child, ignore_case); ok {
				if run_len < len(run_buf) {
					run_buf[run_len] = b
					run_len += 1
					if is_ci do run_ci = true
				}
				if !is_ci {
					if exact_len < len(exact_buf) {
						exact_buf[exact_len] = b
						exact_len += 1
					}
				} else {
					if exact_len >= 1 {
						consider_lit_candidate(exact_buf[:exact_len], false, prefix_lit, prefix_ci, best)
					}
					exact_len = 0
				}
			} else {
				if run_len >= 1 {
					consider_lit_candidate(run_buf[:run_len], run_ci, prefix_lit, prefix_ci, best)
				}
				if exact_len >= 1 && run_ci {
					consider_lit_candidate(exact_buf[:exact_len], false, prefix_lit, prefix_ci, best)
				}
				run_len = 0
				run_ci = false
				exact_len = 0
				find_best_mandatory_literal(child, ignore_case, prefix_lit, prefix_ci, best)
			}
		}
		if run_len >= 1 {
			consider_lit_candidate(run_buf[:run_len], run_ci, prefix_lit, prefix_ci, best)
		}
		if exact_len >= 1 && run_ci {
			consider_lit_candidate(exact_buf[:exact_len], false, prefix_lit, prefix_ci, best)
		}
	case Group_Node:
		find_best_mandatory_literal(v.child, ignore_case, prefix_lit, prefix_ci, best)
	case Repeat_Node:
		if v.min >= 1 {
			if b, is_ci, ok := extract_literal_atom(v.child, ignore_case); ok && v.min >= 2 {
				rep_buf: [64]u8
				copies := min(v.min, len(rep_buf))
				for i in 0 ..< copies {
					rep_buf[i] = b
				}
				consider_lit_candidate(rep_buf[:copies], is_ci, prefix_lit, prefix_ci, best)
			} else {
				find_best_mandatory_literal(v.child, ignore_case, prefix_lit, prefix_ci, best)
			}
		}
	case Lookaround_Node:
		if v.positive {
			find_best_mandatory_literal(v.child, ignore_case, prefix_lit, prefix_ci, best)
		}
	case u8, Bitmap, Alt_Node, Anchor_Kind:
	}
}
