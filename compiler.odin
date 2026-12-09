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

Program :: struct {
	code:               []Inst,
	bitmaps:            []Bitmap,
	num_groups:         int,
	must_start_at_zero: bool,
	first_byte:         i16,
	has_first_bitmap:   bool,
	first_bitmap:       Bitmap,
	prefix_lit:         string,
	req_lit:            string,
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
		code       = c.code[:],
		bitmaps    = c.bitmaps[:],
		num_groups = c.max_group,
		first_byte = -1,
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

	// 1. Extract leading case-invariant literal prefix at match start (e.g. "status=50" in `status=50\d`)
	var_prefix: [64]u8
	pref_len := collect_leading_literals(root, ignore_case, var_prefix[:], 0)
	if pref_len < 0 {
		pref_len = -pref_len - 1
	}
	if pref_len >= 2 {
		prog.prefix_lit = strings.clone(string(var_prefix[:pref_len]), allocator)
	} else if pref_len == 1 {
		prog.first_byte = i16(var_prefix[0])
	}

	// 2. If no multi-byte literal prefix, compute first-consumed-byte set (e.g. `\d`, `(?:seed|beam)`)
	if len(prog.prefix_lit) == 0 && prog.first_byte < 0 {
		if fbm, can_empty, ok := compute_first_bytes(root, ignore_case); ok && !can_empty {
			pop := bitmap_count(fbm)
			if pop == 1 {
				for c in 0 ..= 255 {
					if bitmap_has(fbm, u8(c)) {
						prog.first_byte = i16(c)
						break
					}
				}
			} else if pop > 1 && pop < 250 {
				prog.has_first_bitmap = true
				prog.first_bitmap = fbm
			}
		}
	}

	// 3. Extract longest mandatory literal substring anywhere (including positive lookarounds like `(?= :: proc)`)
	best_buf: [64]u8
	best_len := find_longest_mandatory_literal(root, ignore_case, best_buf[:])
	if best_len >= 2 && best_len > len(prog.prefix_lit) {
		prog.req_lit = strings.clone(string(best_buf[:best_len]), allocator)
	}
}

// Appends leading case-invariant bytes to `buf[pos:]`.
// Returns non-negative `new_pos` if match continues directly into next concat sibling,
// or negative `-(new_pos + 1)` if a non-literal boundary stopped prefix collection.
@(private = "file")
collect_leading_literals :: proc(
	node: ^Node,
	ignore_case: bool,
	buf: []u8,
	pos: int,
) -> int {
	if node == nil || pos >= len(buf) {
		return -(pos + 1)
	}
	switch v in node {
	case Anchor_Kind, Lookaround_Node:
		// Zero-width assertions at the start do not advance `sp`
		return pos
	case u8:
		if ignore_case && ((v >= 'a' && v <= 'z') || (v >= 'A' && v <= 'Z')) {
			return -(pos + 1)
		}
		buf[pos] = v
		return pos + 1
	case Group_Node:
		return collect_leading_literals(v.child, ignore_case, buf, pos)
	case []^Node:
		cur := pos
		for child in v {
			next := collect_leading_literals(child, ignore_case, buf, cur)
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
			if lit, is_lit := v.child.(u8); is_lit {
				if !(ignore_case && ((lit >= 'a' && lit <= 'z') || (lit >= 'A' && lit <= 'Z'))) {
					cur := pos
					copies := min(v.min, len(buf) - cur)
					for _ in 0 ..< copies {
						buf[cur] = lit
						cur += 1
					}
					if v.min == v.max && cur < len(buf) {
						return cur
					}
					return -(cur + 1)
				}
			}
		}
		return -(pos + 1)
	case Bitmap, Alt_Node:
		return -(pos + 1)
	}
	return -(pos + 1)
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
find_longest_mandatory_literal :: proc(node: ^Node, ignore_case: bool, out_buf: []u8) -> int {
	if node == nil {
		return 0
	}
	best_len := 0

	update_best :: proc(cand: []u8, out_buf: []u8, best_len: ^int) {
		n := min(len(cand), len(out_buf))
		if n > best_len^ {
			copy(out_buf[:n], cand[:n])
			best_len^ = n
		}
	}

	switch v in node {
	case []^Node:
		run_buf: [64]u8
		run_len := 0
		for child in v {
			if lit, is_lit := child.(u8); is_lit &&
			   !(ignore_case && ((lit >= 'a' && lit <= 'z') || (lit >= 'A' && lit <= 'Z'))) {
				if run_len < len(run_buf) {
					run_buf[run_len] = lit
					run_len += 1
				}
			} else {
				if run_len >= 2 {
					update_best(run_buf[:run_len], out_buf, &best_len)
				}
				run_len = 0
				sub_buf: [64]u8
				sub_len := find_longest_mandatory_literal(child, ignore_case, sub_buf[:])
				if sub_len >= 2 {
					update_best(sub_buf[:sub_len], out_buf, &best_len)
				}
			}
		}
		if run_len >= 2 {
			update_best(run_buf[:run_len], out_buf, &best_len)
		}
	case Group_Node:
		return find_longest_mandatory_literal(v.child, ignore_case, out_buf)
	case Repeat_Node:
		if v.min >= 1 {
			return find_longest_mandatory_literal(v.child, ignore_case, out_buf)
		}
	case Lookaround_Node:
		if v.positive {
			return find_longest_mandatory_literal(v.child, ignore_case, out_buf)
		}
	case u8, Bitmap, Alt_Node, Anchor_Kind:
	}
	return best_len
}
