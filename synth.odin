package regenx

import "core:slice"
import "core:strings"

Synth_Result :: struct {
	pattern:   string,
	pos_hits:  int,
	neg_hits:  int,
	mdl_score: int,
	valid:     bool,
}

Candidate :: struct {
	ast:       ^Node,
	pattern:   string,
	pos_hits:  int,
	neg_hits:  int,
	mdl_score: int,
	valid:     bool,
}

// Synthesizes up to `top_k` candidate regexes matching `pos` and rejecting `neg`.
// Returned pattern strings are allocated with `allocator`; all scratch work uses `temp_allocator`.
synthesize :: proc(
	pos: []string,
	neg: []string,
	ignore_case := false,
	anchored := true,
	top_k := 5,
	allocator := context.allocator,
) -> []Synth_Result {
	if len(pos) == 0 {
		return nil
	}

	scratch := context.temp_allocator
	unique_pos := dedup_examples(pos, ignore_case, scratch)
	candidates := make([dynamic]Candidate, scratch)
	seen := make(map[string]bool, 128, scratch)

	add_seed :: proc(
		ast: ^Node,
		candidates: ^[dynamic]Candidate,
		seen: ^map[string]bool,
		pos, neg: []string,
		ignore_case, anchored: bool,
		alloc := context.temp_allocator,
	) {
		if ast == nil {
			return
		}
		simp := simplify_ast(ast, alloc)
		pat := ast_to_string(simp, alloc)
		if len(pat) == 0 || pat in seen^ {
			return
		}
		seen^[pat] = true
		append(candidates, evaluate_candidate_with_pattern(simp, pat, pos, neg, ignore_case, anchored, alloc))
	}

	// Seed A: Structure-aware Needleman-Wunsch consensus alignment
	add_seed(
		seed_needleman_wunsch(unique_pos, ignore_case, anchored, scratch),
		&candidates,
		&seen,
		pos,
		neg,
		ignore_case,
		anchored,
		scratch,
	)

	// Seed B: Prefix/suffix-factored literal alternation
	if len(unique_pos) <= 16 {
		add_seed(
			seed_factored_alt(unique_pos, ignore_case, anchored, scratch),
			&candidates,
			&seen,
			pos,
			neg,
			ignore_case,
			anchored,
			scratch,
		)
	}

	// Seed C: Token/delimiter structural skeleton alignment (synthesizes `^\d+(?:\.\d+)?$`, `^[a-z]+(?:\.min)?\.js$`, SemVer, UUIDs)
	if len(unique_pos) >= 2 && len(unique_pos) <= 32 {
		for skel_seed in seed_structural_segments(unique_pos, ignore_case, anchored, scratch) {
			add_seed(skel_seed, &candidates, &seen, pos, neg, ignore_case, anchored, scratch)
		}
	}

	// Seed D: Length-clustered alignment under shared prefix/suffix
	if anchored && len(unique_pos) >= 3 {
		add_seed(
			seed_length_clusters(unique_pos, ignore_case, anchored, scratch),
			&candidates,
			&seen,
			pos,
			neg,
			ignore_case,
			anchored,
			scratch,
		)
	}

	// Seed E: Unanchored token & field extraction seeds
	if !anchored {
		for tok_seed in seed_unanchored_tokens(unique_pos, neg, ignore_case, scratch) {
			add_seed(tok_seed, &candidates, &seen, pos, neg, ignore_case, anchored, scratch)
		}
	}

	beam_search(
		&candidates,
		&seen,
		pos,
		neg,
		ignore_case,
		anchored,
		beam_width = 16,
		max_steps = 20,
		alloc = scratch,
	)

	rank_candidates(candidates[:])

	n := min(top_k, len(candidates))
	results := make([]Synth_Result, n, allocator)
	for i in 0 ..< n {
		c := candidates[i]
		results[i] = Synth_Result {
			pattern   = strings.clone(c.pattern, allocator),
			pos_hits  = c.pos_hits,
			neg_hits  = c.neg_hits,
			mdl_score = c.mdl_score,
			valid     = c.valid,
		}
	}
	return results
}

evaluate_candidate :: proc(
	ast: ^Node,
	pos: []string,
	neg: []string,
	anchored: bool,
	alloc := context.temp_allocator,
	ignore_case := false,
) -> Candidate {
	simp := simplify_ast(ast, alloc)
	pat := ast_to_string(simp, alloc)
	return evaluate_candidate_with_pattern(simp, pat, pos, neg, ignore_case, anchored, alloc)
}

@(private = "file")
evaluate_candidate_with_pattern :: proc(
	ast: ^Node,
	pat: string,
	pos: []string,
	neg: []string,
	ignore_case: bool,
	anchored: bool,
	alloc := context.temp_allocator,
) -> Candidate {
	prog := compile(ast, alloc, ignore_case = ignore_case)

	pos_hits := 0
	matched_bytes_total := 0
	caps: [2]int
	for s in pos {
		if vm_match(prog, s, anchored = anchored, captures = caps[:]) {
			pos_hits += 1
			matched_bytes_total += max(0, caps[1] - caps[0])
		}
	}

	neg_hits := 0
	for s in neg {
		if vm_match(prog, s, anchored = anchored) {
			neg_hits += 1
		}
	}

	avg_len := 0
	if pos_hits > 0 {
		avg_len = (matched_bytes_total + pos_hits / 2) / pos_hits
	} else if len(pos) > 0 {
		total := 0
		for s in pos do total += len(s)
		avg_len = total / len(pos)
	}

	return Candidate {
		ast       = ast,
		pattern   = pat,
		pos_hits  = pos_hits,
		neg_hits  = neg_hits,
		mdl_score = mdl_cost_for_span(ast, avg_len),
		valid     = (pos_hits == len(pos)) && (neg_hits == 0),
	}
}

// --- Oracle & Two-Part MDL Scorer (L(H) + L(D | H)) ---

mdl_cost :: proc(node: ^Node) -> int {
	min_w, _ := estimate_node_fixed_bytes(node)
	return mdl_cost_for_span(node, min_w)
}

@(private = "file")
mdl_cost_for_span :: proc(node: ^Node, span_len: int) -> int {
	raw := node_mdl_raw(node, span_len, false)
	return max(1, (raw + 1) / 2)
}

// Internal 2x-scaled MDL units:
//   shared literal byte = 4, \d data = 3/ch, hex = 4/ch, [a-z] = 5/ch, \w = 6/ch, [^x] = 7/ch, . = 8/ch,
//   2-branch literal Alt = 2 * 4 = 8/ch (+ branch overhead).
@(private = "file")
node_mdl_raw :: proc(node: ^Node, span_len: int, in_lookaround: bool) -> int {
	if node == nil {
		return 0
	}
	switch n in node {
	case u8:
		return 4
	case Anchor_Kind:
		return 2
	case Bitmap:
		syn := bitmap_syntax_raw(n)
		if in_lookaround {
			return syn
		}
		return syn + max(1, span_len) * bitmap_data_raw(n)
	case []^Node:
		total := 0
		fixed_bytes := 0
		var_weights := 0
		for child in n {
			fw, vw := estimate_node_fixed_bytes(child)
			fixed_bytes += fw
			var_weights += vw
		}
		rem_bytes := max(0, span_len - fixed_bytes)
		for child, i in n {
			fw, vw := estimate_node_fixed_bytes(child)
			child_span := fw
			if vw > 0 && var_weights > 0 {
				child_span += (rem_bytes * vw + var_weights / 2) / var_weights
			}
			total += node_mdl_raw(child, child_span, in_lookaround)

			// Penalize alignment-leftover boundary hacks like `[a-z]*[adev]`, `[a-z]{2,}[r-t]`, `\d{2}[34]`
			if i + 1 < len(n) && !in_lookaround {
				total += boundary_overfit_penalty_raw(n[i], n[i + 1])
			}
		}
		if !in_lookaround {
			total += segment_incoherent_optional_penalty_raw(n)
		}
		return total
	case Alt_Node:
		branch_overhead := in_lookaround ? 4 : 8
		total := branch_overhead * len(n.branches)
		for branch in n.branches {
			total += node_mdl_raw(branch, span_len, in_lookaround)
		}
		return total
	case Repeat_Node:
		if n.min == n.max {
			// Exact count {k}: 0 length uncertainty
			q_cost := (n.min == 1) ? 0 : 4
			if bm, is_bm := n.child.(Bitmap); is_bm {
				if in_lookaround {
					return q_cost + bitmap_syntax_raw(bm)
				}
				return q_cost + bitmap_syntax_raw(bm) + n.min * bitmap_data_raw(bm)
			}
			if _, is_lit := n.child.(u8); is_lit {
				return q_cost + 4
			}
			per_iter := max(1, span_len / max(1, n.min))
			return q_cost + node_mdl_raw(n.child, per_iter, in_lookaround)
		}

		// Variable repetition: ?, +, *, {m,}, {m,n}
		q_cost := 8 // '+'
		if n.min == 0 && n.max == 1 {
			q_cost = 4 // '?'
		} else if n.max == -1 && n.min == 0 {
			q_cost = 12 // '*' (prefer '+' over '*')
		} else if n.max == -1 && n.min >= 2 {
			q_cost = 11 // '{m,}' (prefer '+' unless min length >= m is required by negatives)
		} else if n.max != -1 {
			q_cost = 12 // '{m,n}' (prefer '+' unless upper bound is required by negatives)
		}

		if bm, is_bm := n.child.(Bitmap); is_bm {
			if in_lookaround {
				return q_cost + bitmap_syntax_raw(bm)
			}
			eff_len := max(n.min, span_len)
			return q_cost + bitmap_syntax_raw(bm) + eff_len * bitmap_data_raw(bm)
		}
		if _, is_lit := n.child.(u8); is_lit {
			return q_cost + 4
		}
		return q_cost + node_mdl_raw(n.child, span_len, in_lookaround)
	case Group_Node:
		return 2 + node_mdl_raw(n.child, span_len, in_lookaround)
	case Lookaround_Node:
		return 8 + node_mdl_raw(n.child, 0, true)
	}
	return 4
}

@(private = "file")
estimate_node_fixed_bytes :: proc(node: ^Node) -> (fixed: int, var_weight: int) {
	if node == nil {
		return 0, 0
	}
	switch n in node {
	case u8, Bitmap:
		return 1, 0
	case Anchor_Kind, Lookaround_Node:
		return 0, 0
	case []^Node:
		for child in n {
			f, v := estimate_node_fixed_bytes(child)
			fixed += f
			var_weight += v
		}
		return fixed, var_weight
	case Alt_Node:
		if len(n.branches) == 0 {
			return 0, 0
		}
		min_f := 1_000_000
		max_f := 0
		any_v := 0
		for b in n.branches {
			f, v := estimate_node_fixed_bytes(b)
			min_f = min(min_f, f)
			max_f = max(max_f, f)
			any_v = max(any_v, v)
		}
		if min_f == max_f && any_v == 0 {
			return min_f, 0
		}
		return min_f, max(1, any_v)
	case Repeat_Node:
		cf, cv := estimate_node_fixed_bytes(n.child)
		if n.min == n.max && cv == 0 {
			return n.min * cf, 0
		}
		if n.min == 0 && n.max == 1 && cv == 0 {
			return 0, max(1, cf)
		}
		return n.min * cf, max(2, cv * 2)
	case Group_Node:
		return estimate_node_fixed_bytes(n.child)
	}
	return 0, 0
}

@(private = "file")
boundary_overfit_penalty_raw :: proc(left, right: ^Node) -> int {
	lb, l_min, _, l_ok := single_char_repeat_info(left)
	rb, r_min, _, r_ok := single_char_repeat_info(right)
	if !l_ok || !r_ok {
		return 0
	}

	penalty := 0

	// Form A: Ad-hoc character subset adjacent to a wider class/repeat (`[a-z]{2,}[r-t]`, `[a-z]*[adev]`, `\d{2}[34]`).
	// Exception: a 1-run leading digit subrange before `\d` (e.g. `[45]\d{2}` or `[1-9]\d+`) is idiomatic.
	check_adhoc_subset :: proc(
		adhoc_bm: Bitmap,
		adhoc_min: int,
		is_leading: bool,
		peer_bm: Bitmap,
		peer_node: ^Node,
	) -> int {
		if adhoc_min == 0 || is_named_class(adhoc_bm) || is_case_pair_bitmap(adhoc_bm) {
			return 0
		}
		pop := bitmap_count(adhoc_bm)
		if pop < 2 || pop > 128 || adhoc_bm == peer_bm || !bitmap_is_subset(adhoc_bm, peer_bm) {
			return 0
		}
		if !is_varying_or_class_node(peer_node) {
			return 0
		}
		if is_leading && bitmap_runs(adhoc_bm) == 1 && bitmap_is_subset(peer_bm, BITMAP_DIGIT) {
			return 0
		}
		return 40
	}
	penalty = max(penalty, check_adhoc_subset(lb, l_min, true, rb, right))
	penalty = max(penalty, check_adhoc_subset(rb, r_min, false, lb, left))

	// Form B: Optional single-char patch (e.g. `g?[a-z]{4}`, `s?[a-z]{1,3}`, `\w?\d+`) adjacent to a related class/repeat
	check_optional_patch :: proc(opt_bm: Bitmap, opt_min: int, peer_bm: Bitmap, peer_node: ^Node) -> int {
		if opt_min != 0 || !is_varying_or_class_node(peer_node) {
			return 0
		}
		if bitmap_is_subset(opt_bm, peer_bm) || bitmap_is_subset(peer_bm, opt_bm) {
			return 36
		}
		return 0
	}
	penalty = max(penalty, check_optional_patch(lb, l_min, rb, right))
	penalty = max(penalty, check_optional_patch(rb, r_min, lb, left))

	// Form C: Asymmetric `\w` directly adjacent to `\d` (`\d\w` / `\w\d` / `50\w`) without collapsing
	if (lb == BITMAP_WORD && bitmap_is_subset(rb, BITMAP_DIGIT)) ||
	   (rb == BITMAP_WORD && bitmap_is_subset(lb, BITMAP_DIGIT)) {
		penalty = max(penalty, 6)
	}

	return penalty
}

// Penalizes mixing a single-char optional alignment leftover (like `g?` or `[a-z]?` in `^foo_g?u\w{3}$`)
// inside the same unbroken word token (between delimiters like `_`, `-`, `.`, `/`) as a character class.
@(private = "file")
segment_incoherent_optional_penalty_raw :: proc(seq: []^Node) -> int {
	is_word_token_elem :: proc(node: ^Node) -> (bm: Bitmap, min_r, max_r: int, ok: bool) {
		if lit, is_lit := node.(u8); is_lit && lit == '_' {
			return {}, 0, 0, false
		}
		bm, min_r, max_r, ok = single_char_repeat_info(node)
		if !ok || !bitmap_is_subset(bm, BITMAP_WORD) {
			return {}, 0, 0, false
		}
		return bm, min_r, max_r, true
	}

	penalty := 0
	i := 0
	for i < len(seq) {
		_, _, _, ok0 := is_word_token_elem(seq[i])
		if !ok0 {
			i += 1
			continue
		}
		has_opt := false
		has_class := false
		starts_digit_wildcard := false
		ends_adhoc_digit := false
		j := i
		for j < len(seq) {
			bj, minj, _, okj := is_word_token_elem(seq[j])
			if !okj {
				break
			}
			if minj == 0 {
				has_opt = true
			}
			if bitmap_count(bj) >= 2 {
				has_class = true
			}
			j += 1
		}
		if j - i >= 2 {
			b_first, _, _, _ := is_word_token_elem(seq[i])
			b_last, _, _, _ := is_word_token_elem(seq[j - 1])
			starts_digit_wildcard = (b_first == BITMAP_DIGIT)
			ends_adhoc_digit =
				bitmap_count(b_last) >= 2 &&
				!is_named_class(b_last) &&
				bitmap_is_subset(b_last, BITMAP_DIGIT)
		}
		if has_opt && has_class {
			penalty += 36
		}
		if starts_digit_wildcard && ends_adhoc_digit {
			penalty += 2
		}
		i = j
	}
	return penalty
}

@(private = "file")
bitmap_syntax_raw :: proc(bm: Bitmap) -> int {
	pop := bitmap_count(bm)
	if bm == BITMAP_ANY || pop >= 255 {
		if pop == 255 && bm != BITMAP_ANY {
			return 16 // Negated single delimiter like [^"] or [^/] (looser than [\w.-])
		}
		return 24 // Heavy penalty for '.'
	}
	if bm == BITMAP_DIGIT || bm == BITMAP_SPACE || bm == BITMAP_LOWER || bm == BITMAP_UPPER || is_case_pair_bitmap(bm) {
		return 6
	}
	if bm == BITMAP_ALPHA ||
	   bm == BITMAP_WORD ||
	   bm == BITMAP_HEX_LOWER ||
	   bm == BITMAP_HEX_UPPER ||
	   bm == BITMAP_ALNUM_LOWER ||
	   bm == BITMAP_ALNUM_UPPER {
		return 8
	}
	if bm == BITMAP_HEX || bm == BITMAP_ALNUM {
		return 10
	}
	if bm == BITMAP_WORD_HYPHEN ||
	   bm == BITMAP_WORD_DOT ||
	   bm == BITMAP_WORD_DOT_HYPHEN {
		return 13
	}
	if bm == BITMAP_NON_SPACE {
		return 15
	}
	if pop > 128 {
		inv := bitmap_invert(bm)
		return 10 + 4 * bitmap_runs(inv)
	}
	return 8 + 4 * bitmap_runs(bm)
}

@(private = "file")
bitmap_data_raw :: proc(bm: Bitmap) -> int {
	pop := bitmap_count(bm)
	switch {
	case pop <= 1:
		return 0
	case pop <= 4:
		return 2
	case pop <= 10:
		return 3 // \d
	case pop <= 16:
		return 4 // hex
	case pop <= 26:
		return 5 // [a-z], [A-Z]
	case pop <= 63:
		return 6 // [A-Za-z], \w
	case pop <= 70:
		return 7 // [\w-], [\w.], [\w.-]
	case bm != BITMAP_ANY && pop <= 255:
		return 7 // [^"], \S
	case:
		return 8 // .
	}
}

@(private = "file")
is_named_class :: proc(bm: Bitmap) -> bool {
	return(
		bm == BITMAP_DIGIT ||
		bm == BITMAP_LOWER ||
		bm == BITMAP_UPPER ||
		bm == BITMAP_ALPHA ||
		bm == BITMAP_HEX_LOWER ||
		bm == BITMAP_HEX_UPPER ||
		bm == BITMAP_HEX ||
		bm == BITMAP_ALNUM_LOWER ||
		bm == BITMAP_ALNUM_UPPER ||
		bm == BITMAP_ALNUM ||
		bm == BITMAP_WORD ||
		bm == BITMAP_WORD_HYPHEN ||
		bm == BITMAP_WORD_DOT ||
		bm == BITMAP_WORD_DOT_HYPHEN ||
		bm == BITMAP_SPACE ||
		bm == BITMAP_NON_SPACE ||
		bm == BITMAP_ANY \
	)
}

@(private = "file")
is_case_pair_bitmap :: proc(bm: Bitmap) -> bool {
	if bm[0] != 0 || bm[2] != 0 || bm[3] != 0 || bitmap_count(bm) != 2 {
		return false
	}
	lo := bm[1] & BITMAP_LOWER[1]
	hi := bm[1] & BITMAP_UPPER[1]
	return lo != 0 && (lo >> 32) == hi
}

rank_candidates :: proc(cands: []Candidate) {
	slice.sort_by(cands, proc(a, b: Candidate) -> bool {
		if a.valid != b.valid {
			return a.valid
		}
		score_a := a.pos_hits * 10 - a.neg_hits * 25
		score_b := b.pos_hits * 10 - b.neg_hits * 25
		if score_a != score_b {
			return score_a > score_b
		}
		if a.mdl_score != b.mdl_score {
			return a.mdl_score < b.mdl_score
		}
		if len(a.pattern) != len(b.pattern) {
			return len(a.pattern) < len(b.pattern)
		}
		return a.pattern < b.pattern
	})
}

// --- Canonical AST Simplifier ---

@(private = "file")
simplify_ast :: proc(node: ^Node, alloc := context.temp_allocator) -> ^Node {
	if node == nil {
		return nil
	}
	switch v in node {
	case u8, Anchor_Kind:
		return node
	case Bitmap:
		if bitmap_count(v) == 1 {
			for c in 0 ..= 255 {
				if bitmap_has(v, u8(c)) {
					return new_node(u8(c), alloc)
				}
			}
		}
		return node
	case Group_Node:
		inner := simplify_ast(v.child, alloc)
		if v.index == 0 {
			return inner
		}
		return new_node(Group_Node{child = inner, index = v.index}, alloc)
	case Lookaround_Node:
		inner := simplify_ast(v.child, alloc)
		return new_node(
			Lookaround_Node {
				child       = inner,
				positive    = v.positive,
				behind      = v.behind,
				fixed_width = v.fixed_width,
			},
			alloc,
		)
	case Repeat_Node:
		inner := simplify_ast(v.child, alloc)
		if v.min == 1 && v.max == 1 && v.greedy {
			return inner
		}
		if ir, is_rep := inner.(Repeat_Node); is_rep && v.greedy && ir.greedy {
			// (a+)? or (a*)? -> a*
			if v.min == 0 && v.max == 1 && ir.max == -1 {
				return new_node(Repeat_Node{child = ir.child, min = 0, max = -1, greedy = true}, alloc)
			}
			// (a?)? -> a?
			if v.min == 0 && v.max == 1 && ir.min == 0 && ir.max == 1 {
				return inner
			}
		}
		return new_node(Repeat_Node{child = inner, min = v.min, max = v.max, greedy = v.greedy}, alloc)
	case Alt_Node:
		flat := make([dynamic]^Node, 0, len(v.branches), alloc)
		branch_seen := make(map[string]bool, len(v.branches), alloc)
		all_single_char := len(v.branches) > 0
		merged_bm: Bitmap
		for br in v.branches {
			sb := simplify_ast(br, alloc)
			if sub_alt, is_alt := sb.(Alt_Node); is_alt {
				for sub_br in sub_alt.branches {
					key := ast_to_string(sub_br, alloc)
					if !(key in branch_seen) {
						branch_seen[key] = true
						append(&flat, sub_br)
					}
				}
			} else {
				key := ast_to_string(sb, alloc)
				if !(key in branch_seen) {
					branch_seen[key] = true
					append(&flat, sb)
				}
			}
		}
		for br in flat {
			switch b in br {
			case u8:
				bitmap_set(&merged_bm, b)
			case Bitmap:
				merged_bm = bitmap_union(merged_bm, b)
			case []^Node, Alt_Node, Repeat_Node, Group_Node, Anchor_Kind, Lookaround_Node:
				all_single_char = false
			}
		}
		if len(flat) == 1 {
			return flat[0]
		}
		if all_single_char && bitmap_count(merged_bm) > 0 {
			return simplify_ast(new_node(merged_bm, alloc), alloc)
		}
		return new_node(Alt_Node{branches = flat[:]}, alloc)
	case []^Node:
		items := make([dynamic]^Node, 0, len(v), alloc)
		for child in v {
			sc := simplify_ast(child, alloc)
			if sc == nil {
				continue
			}
			if sub_seq, is_seq := sc.([]^Node); is_seq {
				append(&items, ..sub_seq)
			} else {
				append(&items, sc)
			}
		}
		// Absorb semantically redundant neighbors (e.g. `3?\d+` -> `\d+`, `g?[a-z]+` -> `[a-z]+`, `\d*\d` -> `\d+`)
		changed := true
		for changed && len(items) > 1 {
			changed = false
			for i := 0; i + 1 < len(items); i += 1 {
				left := items[i]
				right := items[i + 1]
				if merged, ok := try_absorb_adjacent(left, right, alloc); ok {
					items[i] = merged
					ordered_remove(&items, i + 1)
					changed = true
					break
				}
			}
		}
		if len(items) == 1 {
			return items[0]
		}
		return new_node(items[:], alloc)
	}
	return node
}

@(private = "file")
try_absorb_adjacent :: proc(left, right: ^Node, alloc := context.temp_allocator) -> (^Node, bool) {
	// Also absorb multi-char optional `(?:10)?` into adjacent `\d+` / `\d*` when all elements are subsets of `Y`
	if lr, is_lr := left.(Repeat_Node); is_lr && lr.min == 0 && lr.greedy {
		if _, _, r_max, r_ok := single_char_repeat_info(right); r_ok && r_max == -1 {
			rb := node_to_bitmap(right)
			if seq_all_subset_of(lr.child, rb) {
				return right, true
			}
		}
	}
	if rr, is_rr := right.(Repeat_Node); is_rr && rr.min == 0 && rr.greedy {
		if _, _, l_max, l_ok := single_char_repeat_info(left); l_ok && l_max == -1 {
			lb := node_to_bitmap(left)
			if seq_all_subset_of(rr.child, lb) {
				return left, true
			}
		}
	}

	lb, l_min, l_max, l_ok := single_char_repeat_info(left)
	rb, r_min, r_max, r_ok := single_char_repeat_info(right)
	if !l_ok || !r_ok {
		return nil, false
	}

	// X? or X* adjacent to Y+ or Y* where B(X) <= B(Y) -> Y+ or Y*
	if l_min == 0 && (l_max == 1 || l_max == -1) && r_max == -1 && bitmap_is_subset(lb, rb) {
		return right, true
	}
	if r_min == 0 && (r_max == 1 || r_max == -1) && l_max == -1 && bitmap_is_subset(rb, lb) {
		return left, true
	}

	// Identical character set where at least one is already a repeat OR a non-literal class bitmap:
	// e.g. `\d` + `\d` -> `\d{2}`, `[a-z]` + `[a-z]{3}` -> `[a-z]{4}`, `\d{0,3}` + `\d` -> `\d{1,4}`, `\d*` + `\d` -> `\d+`
	_, l_is_rep := left.(Repeat_Node)
	_, r_is_rep := right.(Repeat_Node)
	_, l_is_bm := left.(Bitmap)
	_, r_is_bm := right.(Bitmap)
	if lb == rb && (l_is_rep || r_is_rep || (l_is_bm && r_is_bm && bitmap_count(lb) >= 2)) {
		comb_min := l_min + r_min
		comb_max := combine_max(l_max, r_max)
		if comb_max == -1 && (l_min == 0 || r_min == 0) && comb_min > 1 {
			comb_min = 1
		}
		base := strip_repeat(l_is_rep ? left : right)
		return new_node(Repeat_Node{child = base, min = comb_min, max = comb_max, greedy = true}, alloc), true
	}

	return nil, false
}

@(private = "file")
seq_all_subset_of :: proc(node: ^Node, sup: Bitmap) -> bool {
	if node == nil || bitmap_count(sup) == 0 {
		return false
	}
	if bm, _, _, ok := single_char_repeat_info(node); ok {
		return bitmap_is_subset(bm, sup)
	}
	if seq, is_seq := node.([]^Node); is_seq && len(seq) > 0 {
		for item in seq {
			if !seq_all_subset_of(item, sup) {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file")
single_char_repeat_info :: proc(node: ^Node) -> (bm: Bitmap, min_rep, max_rep: int, ok: bool) {
	switch n in node {
	case u8:
		bitmap_set(&bm, n)
		return bm, 1, 1, true
	case Bitmap:
		return n, 1, 1, bitmap_count(n) > 0
	case Repeat_Node:
		if !n.greedy {
			return {}, 0, 0, false
		}
		switch c in n.child {
		case u8:
			bitmap_set(&bm, c)
			return bm, n.min, n.max, true
		case Bitmap:
			return c, n.min, n.max, bitmap_count(c) > 0
		case []^Node, Alt_Node, Repeat_Node, Group_Node, Anchor_Kind, Lookaround_Node:
			return {}, 0, 0, false
		}
	case []^Node, Alt_Node, Group_Node, Anchor_Kind, Lookaround_Node:
		return {}, 0, 0, false
	}
	return {}, 0, 0, false
}

// --- Seeds: Needleman-Wunsch, Prefix/Suffix Factored Alt, Length Clusters, Token Extraction ---

@(private = "file")
dedup_examples :: proc(list: []string, ignore_case: bool, alloc := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, len(list), alloc)
	seen := make(map[string]bool, len(list), alloc)
	for s in list {
		key := ignore_case ? strings.to_lower(s, alloc) : s
		if !(key in seen) {
			seen[key] = true
			append(&out, s)
		}
	}
	return out[:]
}

@(private = "file")
wrap_anchors :: proc(inner: ^Node, anchored: bool, alloc := context.temp_allocator) -> ^Node {
	if !anchored || inner == nil {
		return inner
	}
	full := make([dynamic]^Node, 0, 4, alloc)
	append(&full, new_node(Anchor_Kind.Start, alloc))
	if seq, is_seq := inner.([]^Node); is_seq {
		append(&full, ..seq)
	} else {
		append(&full, inner)
	}
	append(&full, new_node(Anchor_Kind.End, alloc))
	return new_node(full[:], alloc)
}

@(private = "file")
seed_needleman_wunsch :: proc(
	pos: []string,
	ignore_case: bool,
	anchored: bool,
	alloc := context.temp_allocator,
) -> ^Node {
	if len(pos) == 0 {
		return nil
	}
	ordered := slice.clone(pos, alloc)
	slice.sort_by(ordered, proc(a, b: string) -> bool {
		return len(a) < len(b)
	})

	seq := string_to_atoms(ordered[0], alloc)
	for i := 1; i < len(ordered); i += 1 {
		next_seq := string_to_atoms(ordered[i], alloc)
		seq = nw_align_and_merge(seq, next_seq, ignore_case, alloc)
	}
	return wrap_anchors(new_node(seq, alloc), anchored, alloc)
}

@(private = "file")
seed_factored_alt :: proc(
	pos: []string,
	ignore_case: bool,
	anchored: bool,
	alloc := context.temp_allocator,
) -> ^Node {
	if len(pos) == 0 {
		return nil
	}
	inner := build_factored_alt_node(pos, ignore_case, alloc)
	return wrap_anchors(inner, anchored, alloc)
}

@(private = "file")
build_factored_alt_node :: proc(
	items: []string,
	ignore_case: bool,
	alloc := context.temp_allocator,
) -> ^Node {
	if len(items) == 0 {
		return new_node([]^Node{}, alloc)
	}
	if len(items) == 1 {
		return new_node(string_to_atoms(items[0], alloc), alloc)
	}

	lcp_len, lcs_len := common_affixes(items, ignore_case)
	prefix_atoms := consensus_literal_atoms(items, 0, lcp_len, ignore_case, alloc)
	suffix_atoms := consensus_suffix_atoms(items, lcs_len, ignore_case, alloc)

	middles := make([dynamic]string, 0, len(items), alloc)
	has_empty := false
	for s in items {
		mid := s[lcp_len : len(s) - lcs_len]
		if len(mid) == 0 {
			has_empty = true
		} else {
			append(&middles, mid)
		}
	}

	var_node: ^Node
	if len(middles) == 0 {
		var_node = nil
	} else if has_empty {
		sub := build_factored_alt_node(middles[:], ignore_case, alloc)
		var_node = new_node(Repeat_Node{child = sub, min = 0, max = 1, greedy = true}, alloc)
	} else if len(middles) == 1 {
		var_node = new_node(string_to_atoms(middles[0], alloc), alloc)
	} else {
		branches := make([]^Node, len(middles), alloc)
		for m, idx in middles {
			branches[idx] = new_node(string_to_atoms(m, alloc), alloc)
		}
		var_node = new_node(Alt_Node{branches = branches}, alloc)
	}

	parts := make([dynamic]^Node, 0, len(prefix_atoms) + 1 + len(suffix_atoms), alloc)
	append(&parts, ..prefix_atoms)
	if var_node != nil {
		append(&parts, var_node)
	}
	append(&parts, ..suffix_atoms)
	if len(parts) == 1 {
		return parts[0]
	}
	return new_node(parts[:], alloc)
}

// --- Structural Segment / Skeleton Alignment Seed ---

@(private = "file")
Skeleton_Mode :: enum {
	Fine,   // Alnum tokens; every punctuation byte (_, -, ., @, /, :, ", ...) is a delimiter
	Medium, // [\w-] tokens; '.', '@', '/', ':', '=', '"' are delimiters (great for emails/URLs)
	Coarse, // [\w.-] tokens & quoted bodies; '@', '/', ':', '=', '"', brackets are delimiters
}

@(private = "file")
Seg_Column :: struct {
	is_delim:      bool,
	delim:         u8,
	tokens:        [dynamic]string,
	presence_mask: u64,
}

@(private = "file")
seed_structural_segments :: proc(
	pos: []string,
	ignore_case: bool,
	anchored: bool,
	alloc := context.temp_allocator,
) -> []^Node {
	if len(pos) < 2 || len(pos) > 60 {
		return nil
	}
	out := make([dynamic]^Node, alloc)
	for mode in ([3]Skeleton_Mode{.Fine, .Medium, .Coarse}) {
		for pin_affixes in ([2]bool{true, false}) {
			if ast := build_skeleton_seed(pos, mode, pin_affixes, ignore_case, anchored, alloc); ast != nil {
				append(&out, ast)
			}
		}
	}
	return out[:]
}

@(private = "file")
tokenize_skeleton :: proc(s: string, mode: Skeleton_Mode, alloc := context.temp_allocator) -> []Seg_Column {
	cols := make([dynamic]Seg_Column, alloc)
	i := 0
	for i < len(s) {
		c := s[i]
		// In Coarse mode, keep quoted bodies `"..."` or `'...'` together as one content column between quote delimiters
		if mode == .Coarse && (c == '"' || c == '\'') {
			quote := c
			append(&cols, Seg_Column{is_delim = true, delim = quote, presence_mask = 1})
			i += 1
			start := i
			for i < len(s) && s[i] != quote {
				i += 1
			}
			if i > start {
				toks := make([dynamic]string, 0, 2, alloc)
				append(&toks, s[start:i])
				append(&cols, Seg_Column{is_delim = false, tokens = toks, presence_mask = 1})
			}
			if i < len(s) && s[i] == quote {
				append(&cols, Seg_Column{is_delim = true, delim = quote, presence_mask = 1})
				i += 1
			}
			continue
		}

		if is_skeleton_token_byte(c, mode) {
			start := i
			for i < len(s) && is_skeleton_token_byte(s[i], mode) {
				i += 1
			}
			toks := make([dynamic]string, 0, 2, alloc)
			append(&toks, s[start:i])
			append(&cols, Seg_Column{is_delim = false, tokens = toks, presence_mask = 1})
		} else {
			append(&cols, Seg_Column{is_delim = true, delim = c, presence_mask = 1})
			i += 1
		}
	}
	return cols[:]
}

@(private = "file")
is_skeleton_token_byte :: proc(c: u8, mode: Skeleton_Mode) -> bool {
	switch mode {
	case .Fine:
		return bitmap_has(BITMAP_ALNUM, c)
	case .Medium:
		return bitmap_has(BITMAP_WORD_HYPHEN, c)
	case .Coarse:
		return bitmap_has(BITMAP_WORD_DOT_HYPHEN, c)
	}
	return false
}

@(private = "file")
build_skeleton_seed :: proc(
	pos: []string,
	mode: Skeleton_Mode,
	pin_affixes: bool,
	ignore_case: bool,
	anchored: bool,
	alloc := context.temp_allocator,
) -> ^Node {
	ordered := slice.clone(pos, alloc)
	slice.sort_by(ordered, proc(a, b: string) -> bool {
		return len(a) < len(b)
	})

	cols := tokenize_skeleton(ordered[0], mode, alloc)
	if len(cols) == 0 {
		return nil
	}
	for &c in cols {
		c.presence_mask = 1
	}

	for idx := 1; idx < len(ordered); idx += 1 {
		next_cols := tokenize_skeleton(ordered[idx], mode, alloc)
		bit := u64(1) << u64(idx)
		for &nc in next_cols {
			nc.presence_mask = bit
		}
		cols = align_skeleton_columns(cols, next_cols, ignore_case, alloc)
		if len(cols) > 48 {
			return nil
		}
	}

	full_mask := (u64(1) << u64(len(ordered))) - 1
	nodes := make([dynamic]^Node, alloc)
	i := 0
	for i < len(cols) {
		if cols[i].presence_mask == full_mask {
			next_d: u8 = 0
			if i + 1 < len(cols) && cols[i + 1].is_delim {
				next_d = cols[i + 1].delim
			}
			append(&nodes, render_skeleton_column(cols[i], next_d, pin_affixes, ignore_case, alloc))
			i += 1
			continue
		}
		mask := cols[i].presence_mask
		j := i + 1
		for j < len(cols) && cols[j].presence_mask == mask {
			j += 1
		}
		sub_nodes := make([dynamic]^Node, 0, j - i, alloc)
		for k in i ..< j {
			next_d: u8 = 0
			if k + 1 < len(cols) && cols[k + 1].is_delim {
				next_d = cols[k + 1].delim
			}
			append(&sub_nodes, render_skeleton_column(cols[k], next_d, pin_affixes, ignore_case, alloc))
		}
		inner := len(sub_nodes) == 1 ? sub_nodes[0] : new_node(sub_nodes[:], alloc)
		append(&nodes, new_node(Repeat_Node{child = inner, min = 0, max = 1, greedy = true}, alloc))
		i = j
	}

	return wrap_anchors(new_node(nodes[:], alloc), anchored, alloc)
}

@(private = "file")
align_skeleton_columns :: proc(
	a, b: []Seg_Column,
	ignore_case: bool,
	alloc := context.temp_allocator,
) -> []Seg_Column {
	rows := len(a) + 1
	cols := len(b) + 1
	dp := make([]int, rows * cols, alloc)
	GAP :: -3
	for i in 0 ..< rows do dp[i * cols] = i * GAP
	for j in 0 ..< cols do dp[j] = j * GAP

	for i := 1; i < rows; i += 1 {
		for j := 1; j < cols; j += 1 {
			sim := skeleton_col_similarity(a[i - 1], b[j - 1], ignore_case)
			sub := sim <= -100 ? -1_000_000 : dp[(i - 1) * cols + (j - 1)] + sim
			del := dp[(i - 1) * cols + j] + GAP
			ins := dp[i * cols + (j - 1)] + GAP
			dp[i * cols + j] = max(sub, max(del, ins))
		}
	}

	rev := make([dynamic]Seg_Column, alloc)
	i, j := len(a), len(b)
	for i > 0 || j > 0 {
		if i > 0 && j > 0 {
			sim := skeleton_col_similarity(a[i - 1], b[j - 1], ignore_case)
			if sim > -100 && dp[i * cols + j] == dp[(i - 1) * cols + (j - 1)] + sim {
				merged_toks := make([dynamic]string, 0, len(a[i - 1].tokens) + len(b[j - 1].tokens), alloc)
				append(&merged_toks, ..a[i - 1].tokens[:])
				append(&merged_toks, ..b[j - 1].tokens[:])
				append(
					&rev,
					Seg_Column {
						is_delim      = a[i - 1].is_delim,
						delim         = a[i - 1].delim,
						tokens        = merged_toks,
						presence_mask = a[i - 1].presence_mask | b[j - 1].presence_mask,
					},
				)
				i -= 1
				j -= 1
				continue
			}
		}
		if i > 0 && dp[i * cols + j] == dp[(i - 1) * cols + j] + GAP {
			append(&rev, a[i - 1])
			i -= 1
		} else {
			append(&rev, b[j - 1])
			j -= 1
		}
	}
	slice.reverse(rev[:])
	return rev[:]
}

@(private = "file")
skeleton_col_similarity :: proc(x, y: Seg_Column, ignore_case: bool) -> int {
	if x.is_delim != y.is_delim {
		return -1000 // Never align a delimiter with a content token
	}
	if x.is_delim {
		return x.delim == y.delim ? 12 : -1000
	}
	if len(x.tokens) == 0 || len(y.tokens) == 0 {
		return 0
	}
	tx := x.tokens[0]
	ty := y.tokens[0]
	if (ignore_case && strings.equal_fold(tx, ty)) || tx == ty {
		return 9
	}
	bx := token_list_bitmap(x.tokens[:], ignore_case)
	by := token_list_bitmap(y.tokens[:], ignore_case)
	if (bitmap_is_subset(bx, BITMAP_DIGIT) && bitmap_is_subset(by, BITMAP_DIGIT)) ||
	   (bitmap_is_subset(bx, BITMAP_LOWER) && bitmap_is_subset(by, BITMAP_LOWER)) ||
	   (bitmap_is_subset(bx, BITMAP_UPPER) && bitmap_is_subset(by, BITMAP_UPPER)) {
		return 5
	}
	if bitmap_is_subset(bx, BITMAP_HEX) && bitmap_is_subset(by, BITMAP_HEX) {
		return 4
	}
	if bitmap_is_subset(bx, BITMAP_ALPHA) && bitmap_is_subset(by, BITMAP_ALPHA) {
		return 4
	}
	return 2
}

@(private = "file")
token_list_bitmap :: proc(tokens: []string, ignore_case: bool) -> Bitmap {
	bm: Bitmap
	for t in tokens {
		for i := 0; i < len(t); i += 1 {
			c := ignore_case ? ascii_lower(t[i]) : t[i]
			bitmap_set(&bm, c)
		}
	}
	return bm
}

@(private = "file")
render_skeleton_column :: proc(
	col: Seg_Column,
	next_delim: u8,
	pin_affixes: bool,
	ignore_case: bool,
	alloc := context.temp_allocator,
) -> ^Node {
	if col.is_delim {
		return new_node(col.delim, alloc)
	}
	uniq := dedup_examples(col.tokens[:], ignore_case, alloc)
	if len(uniq) == 1 {
		// Single invariant word like `js` or `min` or `log` -> preserve literal when observed in >=2 examples;
		// if observed in only 1 optional example (e.g. `sub` in `sub.domain.org`) or pure digits, generalize when !pin_affixes.
		s := uniq[0]
		bm := token_list_bitmap(uniq, ignore_case)
		single_sample := col.presence_mask != 0 && (col.presence_mask & (col.presence_mask - 1)) == 0
		if !pin_affixes && (single_sample || bitmap_is_subset(bm, BITMAP_DIGIT)) {
			cls_bm := pick_tightest_class(bm, next_delim, ignore_case)
			base := new_node(cls_bm, alloc)
			if len(s) == 1 {
				return base
			}
			if single_sample {
				return new_node(Repeat_Node{child = base, min = 1, max = -1, greedy = true}, alloc)
			}
			return new_node(Repeat_Node{child = base, min = len(s), max = len(s), greedy = true}, alloc)
		}
		return new_node(consensus_literal_atoms(col.tokens[:], 0, len(s), ignore_case, alloc), alloc)
	}

	lcp_len, lcs_len := 0, 0
	if pin_affixes {
		lcp_len, lcs_len = common_affixes(uniq, ignore_case)
	}

	min_mid := 1_000_000
	max_mid := 0
	mid_bm: Bitmap
	for s in uniq {
		mid := s[lcp_len : len(s) - lcs_len]
		min_mid = min(min_mid, len(mid))
		max_mid = max(max_mid, len(mid))
		for i := 0; i < len(mid); i += 1 {
			c := ignore_case ? ascii_lower(mid[i]) : mid[i]
			bitmap_set(&mid_bm, c)
		}
	}

	parts := make([dynamic]^Node, alloc)
	if lcp_len > 0 {
		append(&parts, ..consensus_literal_atoms(uniq, 0, lcp_len, ignore_case, alloc))
	}
	if max_mid > 0 {
		cls_bm := pick_tightest_class(mid_bm, next_delim, ignore_case)
		base := new_node(cls_bm, alloc)
		if min_mid == 1 && max_mid == 1 {
			append(&parts, base)
		} else if min_mid == max_mid {
			append(&parts, new_node(Repeat_Node{child = base, min = min_mid, max = max_mid, greedy = true}, alloc))
		} else {
			append(&parts, new_node(Repeat_Node{child = base, min = min_mid > 0 ? 1 : 0, max = -1, greedy = true}, alloc))
		}
	}
	if lcs_len > 0 {
		append(&parts, ..consensus_suffix_atoms(uniq, lcs_len, ignore_case, alloc))
	}
	if len(parts) == 1 {
		return parts[0]
	}
	return new_node(parts[:], alloc)
}

@(private = "file")
pick_tightest_class :: proc(bm: Bitmap, next_delim: u8, ignore_case: bool) -> Bitmap {
	has_digit := bitmap_intersects(bm, BITMAP_DIGIT)
	has_alpha := bitmap_intersects(bm, BITMAP_ALPHA)

	if bitmap_is_subset(bm, BITMAP_DIGIT) do return BITMAP_DIGIT
	if bitmap_is_subset(bm, BITMAP_LOWER) do return BITMAP_LOWER
	if !ignore_case {
		if bitmap_is_subset(bm, BITMAP_UPPER) do return BITMAP_UPPER
		if bitmap_is_subset(bm, BITMAP_ALPHA) do return BITMAP_ALPHA
	}
	if has_digit && has_alpha {
		if bitmap_is_subset(bm, BITMAP_HEX_LOWER) do return BITMAP_HEX_LOWER
		if !ignore_case {
			if bitmap_is_subset(bm, BITMAP_HEX_UPPER) do return BITMAP_HEX_UPPER
			if bitmap_is_subset(bm, BITMAP_HEX) do return BITMAP_HEX
		}
		if bitmap_is_subset(bm, BITMAP_ALNUM_LOWER) do return BITMAP_ALNUM_LOWER
		if !ignore_case {
			if bitmap_is_subset(bm, BITMAP_ALNUM_UPPER) do return BITMAP_ALNUM_UPPER
			if bitmap_is_subset(bm, BITMAP_ALNUM) do return BITMAP_ALNUM
		}
	}
	if bitmap_is_subset(bm, BITMAP_WORD) do return BITMAP_WORD
	if bitmap_is_subset(bm, BITMAP_WORD_HYPHEN) do return BITMAP_WORD_HYPHEN
	if bitmap_is_subset(bm, BITMAP_WORD_DOT) do return BITMAP_WORD_DOT
	if bitmap_is_subset(bm, BITMAP_WORD_DOT_HYPHEN) do return BITMAP_WORD_DOT_HYPHEN
	if next_delim != 0 && !bitmap_has(bm, next_delim) {
		excl: Bitmap
		bitmap_set(&excl, next_delim)
		return bitmap_invert(excl)
	}
	if !bitmap_intersects(bm, BITMAP_SPACE) do return BITMAP_NON_SPACE
	return BITMAP_ANY
}

@(private = "file")
seed_length_clusters :: proc(
	pos: []string,
	ignore_case: bool,
	anchored: bool,
	alloc := context.temp_allocator,
) -> ^Node {
	lcp_len, lcs_len := common_affixes(pos, ignore_case)
	// Group middles by exact length; only useful if 2..3 distinct lengths and < len(pos)
	Cluster :: struct {
		length: int,
		items:  [dynamic]string,
	}
	clusters := make([dynamic]Cluster, 0, 4, alloc)
	for s in pos {
		mid := s[lcp_len : len(s) - lcs_len]
		found := false
		for &c in clusters {
			if c.length == len(mid) {
				append(&c.items, mid)
				found = true
				break
			}
		}
		if !found {
			if len(clusters) >= 3 {
				return nil
			}
			items := make([dynamic]string, 0, len(pos), alloc)
			append(&items, mid)
			append(&clusters, Cluster{length = len(mid), items = items})
		}
	}
	if len(clusters) < 2 || len(clusters) >= len(pos) {
		return nil
	}

	prefix_atoms := consensus_literal_atoms(pos, 0, lcp_len, ignore_case, alloc)
	suffix_atoms := consensus_suffix_atoms(pos, lcs_len, ignore_case, alloc)

	has_empty := false
	branches := make([dynamic]^Node, 0, len(clusters), alloc)
	for c in clusters {
		if c.length == 0 {
			has_empty = true
			continue
		}
		seq := string_to_atoms(c.items[0], alloc)
		for i := 1; i < len(c.items); i += 1 {
			seq = nw_align_and_merge(seq, string_to_atoms(c.items[i], alloc), ignore_case, alloc)
		}
		append(&branches, new_node(seq, alloc))
	}

	if len(branches) == 0 {
		return nil
	}
	mid_node: ^Node
	if len(branches) == 1 {
		mid_node = branches[0]
	} else {
		mid_node = new_node(Alt_Node{branches = branches[:]}, alloc)
	}
	if has_empty {
		mid_node = new_node(Repeat_Node{child = mid_node, min = 0, max = 1, greedy = true}, alloc)
	}

	parts := make([dynamic]^Node, 0, len(prefix_atoms) + 1 + len(suffix_atoms), alloc)
	append(&parts, ..prefix_atoms)
	append(&parts, mid_node)
	append(&parts, ..suffix_atoms)
	return wrap_anchors(new_node(parts[:], alloc), anchored, alloc)
}

@(private = "file")
Token_Span :: struct {
	text:      string,
	byte_from: int,
	byte_to:   int,
}

@(private = "file")
split_ws_tokens :: proc(s: string, alloc := context.temp_allocator) -> []Token_Span {
	spans := make([dynamic]Token_Span, alloc)
	i := 0
	for i < len(s) {
		for i < len(s) && bitmap_has(BITMAP_SPACE, s[i]) {
			i += 1
		}
		if i >= len(s) {
			break
		}
		start := i
		for i < len(s) && !bitmap_has(BITMAP_SPACE, s[i]) {
			i += 1
		}
		append(&spans, Token_Span{text = s[start:i], byte_from = start, byte_to = i})
	}
	return spans[:]
}

@(private = "file")
token_similarity :: proc(a, b: string, ignore_case: bool) -> int {
	if len(a) == 0 || len(b) == 0 {
		return -100
	}
	// Prefix affinity (e.g. `status=502` vs `status=504`) + length closeness + char family match
	lcp := 0
	min_l := min(len(a), len(b))
	for lcp < min_l && chars_equal(a[lcp], b[lcp], ignore_case) {
		lcp += 1
	}
	score := lcp * 6 - abs(len(a) - len(b)) * 2
	// Structural punctuation signature (`=`, `:`, `/`, `-`)
	for p in ([]u8{'=', ':', '/', '-', '@', '.'}) {
		has_a := strings.index_byte(a, p) >= 0
		has_b := strings.index_byte(b, p) >= 0
		if has_a && has_b {
			score += 4
		} else if has_a != has_b {
			score -= 3
		}
	}
	return score
}

@(private = "file")
seed_unanchored_tokens :: proc(
	pos: []string,
	neg: []string,
	ignore_case: bool,
	alloc := context.temp_allocator,
) -> []^Node {
	if len(pos) == 0 {
		return nil
	}
	tokenized := make([][]Token_Span, len(pos), alloc)
	same_count := true
	for s, i in pos {
		tokenized[i] = split_ws_tokens(s, alloc)
		if len(tokenized[i]) == 0 {
			return nil
		}
		if len(tokenized[i]) != len(tokenized[0]) {
			same_count = false
		}
	}
	base_toks := tokenized[0]
	if len(base_toks) <= 1 && same_count {
		return nil
	}
	if len(neg) == 0 && same_count {
		return nil
	}

	seeds := make([dynamic]^Node, alloc)

	// 1-token field seeds
	max_cols := min(len(base_toks), 12)
	for col in 0 ..< max_cols {
		ref := base_toks[col].text
		matched := make([]string, len(pos), alloc)
		matched[0] = ref
		for row := 1; row < len(pos); row += 1 {
			best_idx := 0
			best_score := -1_000_000
			for cand, c_idx in tokenized[row] {
				sc := token_similarity(ref, cand.text, ignore_case) * 4 - (c_idx == col ? 0 : 1)
				if sc > best_score {
					best_score = sc
					best_idx = c_idx
				}
			}
			matched[row] = tokenized[row][best_idx].text
		}
		if nw := seed_needleman_wunsch(dedup_examples(matched, ignore_case, alloc), ignore_case, false, alloc);
		   nw != nil {
			append(&seeds, nw)
		}
	}

	// 2-token adjacent phrase seeds (e.g. `ERROR status=50\d`)
	if len(base_toks) >= 2 && len(neg) > 0 {
		max_pairs := min(len(base_toks) - 1, 6)
		for col in 0 ..< max_pairs {
			ref := pos[0][base_toks[col].byte_from:base_toks[col + 1].byte_to]
			matched := make([]string, len(pos), alloc)
			matched[0] = ref
			ok_all := true
			for row := 1; row < len(pos); row += 1 {
				row_toks := tokenized[row]
				if len(row_toks) < 2 {
					ok_all = false
					break
				}
				best_str := ""
				best_score := -1_000_000
				for c_idx in 0 ..< len(row_toks) - 1 {
					span_str := pos[row][row_toks[c_idx].byte_from:row_toks[c_idx + 1].byte_to]
					sc := token_similarity(ref, span_str, ignore_case) * 4 - (c_idx == col ? 0 : 1)
					if sc > best_score {
						best_score = sc
						best_str = span_str
					}
				}
				matched[row] = best_str
			}
			if ok_all {
				if nw := seed_needleman_wunsch(dedup_examples(matched, ignore_case, alloc), ignore_case, false, alloc);
				   nw != nil {
					append(&seeds, nw)
				}
			}
		}
	}

	return seeds[:]
}

@(private = "file")
common_affixes :: proc(items: []string, ignore_case: bool) -> (lcp_len, lcs_len: int) {
	if len(items) == 0 {
		return 0, 0
	}
	min_len := len(items[0])
	for s in items[1:] {
		min_len = min(min_len, len(s))
	}
	for lcp_len < min_len {
		c := items[0][lcp_len]
		all_eq := true
		for s in items[1:] {
			if !chars_equal(c, s[lcp_len], ignore_case) {
				all_eq = false
				break
			}
		}
		if !all_eq {
			break
		}
		lcp_len += 1
	}
	rem_min := min_len - lcp_len
	for lcs_len < rem_min {
		c := items[0][len(items[0]) - 1 - lcs_len]
		all_eq := true
		for s in items[1:] {
			if !chars_equal(c, s[len(s) - 1 - lcs_len], ignore_case) {
				all_eq = false
				break
			}
		}
		if !all_eq {
			break
		}
		lcs_len += 1
	}
	return lcp_len, lcs_len
}

@(private = "file")
consensus_literal_atoms :: proc(
	items: []string,
	start, count: int,
	ignore_case: bool,
	alloc := context.temp_allocator,
) -> []^Node {
	atoms := make([]^Node, count, alloc)
	for offset in 0 ..< count {
		c := items[0][start + offset]
		mixed_case := false
		for s in items[1:] {
			if s[start + offset] != c {
				mixed_case = true
				break
			}
		}
		if mixed_case && ignore_case {
			atoms[offset] = new_node(ascii_lower(c), alloc)
		} else {
			atoms[offset] = new_node(c, alloc)
		}
	}
	return atoms
}

@(private = "file")
consensus_suffix_atoms :: proc(
	items: []string,
	lcs_len: int,
	ignore_case: bool,
	alloc := context.temp_allocator,
) -> []^Node {
	atoms := make([]^Node, lcs_len, alloc)
	for offset in 0 ..< lcs_len {
		c := items[0][len(items[0]) - lcs_len + offset]
		mixed_case := false
		for s in items[1:] {
			if s[len(s) - lcs_len + offset] != c {
				mixed_case = true
				break
			}
		}
		if mixed_case && ignore_case {
			atoms[offset] = new_node(ascii_lower(c), alloc)
		} else {
			atoms[offset] = new_node(c, alloc)
		}
	}
	return atoms
}

@(private = "file")
chars_equal :: proc(a, b: u8, ignore_case: bool) -> bool {
	if a == b {
		return true
	}
	return ignore_case && is_ascii_alpha(a) && is_ascii_alpha(b) && (a | 0x20) == (b | 0x20)
}

@(private = "file")
is_ascii_alpha :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

@(private = "file")
ascii_lower :: proc(c: u8) -> u8 {
	if c >= 'A' && c <= 'Z' {
		return c | 0x20
	}
	return c
}

// --- Structure-Aware Needleman-Wunsch Alignment ---

@(private = "file")
nw_align_and_merge :: proc(
	a, b: []^Node,
	ignore_case: bool,
	alloc := context.temp_allocator,
) -> []^Node {
	rows := len(a) + 1
	cols := len(b) + 1
	dp := make([]int, rows * cols, alloc)

	GAP :: -2
	for i in 0 ..< rows do dp[i * cols] = i * GAP
	for j in 0 ..< cols do dp[j] = j * GAP

	for i := 1; i < rows; i += 1 {
		for j := 1; j < cols; j += 1 {
			sub := dp[(i - 1) * cols + (j - 1)] + atom_similarity(a[i - 1], b[j - 1], ignore_case)
			del := dp[(i - 1) * cols + j] + GAP
			ins := dp[i * cols + (j - 1)] + GAP
			dp[i * cols + j] = max(sub, max(del, ins))
		}
	}

	rev := make([dynamic]^Node, alloc)
	i, j := len(a), len(b)
	for i > 0 || j > 0 {
		if i > 0 &&
		   j > 0 &&
		   dp[i * cols + j] ==
			   dp[(i - 1) * cols + (j - 1)] + atom_similarity(a[i - 1], b[j - 1], ignore_case) {
			append(&rev, merge_atoms(a[i - 1], b[j - 1], ignore_case, alloc))
			i -= 1
			j -= 1
		} else if i > 0 && dp[i * cols + j] == dp[(i - 1) * cols + j] + GAP {
			append(&rev, make_optional(a[i - 1], alloc))
			i -= 1
		} else {
			append(&rev, make_optional(b[j - 1], alloc))
			j -= 1
		}
	}

	slice.reverse(rev[:])
	return rev[:]
}

@(private = "file")
atom_similarity :: proc(x, y: ^Node, ignore_case: bool) -> int {
	bx := node_to_bitmap(x)
	by := node_to_bitmap(y)
	if ignore_case {
		bx = fold_bitmap_lower(bx)
		by = fold_bitmap_lower(by)
	}
	if bx == by {
		// Strongly anchor structural delimiters (_, -, ., /, :, =, @, spaces, brackets, quotes)
		if !bitmap_intersects(bx, BITMAP_ALNUM) {
			return 6
		}
		return 4
	}
	if (bitmap_is_subset(bx, BITMAP_DIGIT) && bitmap_is_subset(by, BITMAP_DIGIT)) ||
	   (bitmap_is_subset(bx, BITMAP_LOWER) && bitmap_is_subset(by, BITMAP_LOWER)) ||
	   (bitmap_is_subset(bx, BITMAP_UPPER) && bitmap_is_subset(by, BITMAP_UPPER)) ||
	   (bitmap_is_subset(bx, BITMAP_SPACE) && bitmap_is_subset(by, BITMAP_SPACE)) {
		return 2
	}
	if bitmap_is_subset(bx, BITMAP_ALPHA) && bitmap_is_subset(by, BITMAP_ALPHA) {
		return 1
	}
	if bitmap_is_subset(bx, BITMAP_ALNUM) && bitmap_is_subset(by, BITMAP_ALNUM) {
		return -1
	}
	// Never prefer aligning delimiters (including '_') with letters/digits over gapping
	return -3
}

@(private = "file")
fold_bitmap_lower :: proc(bm: Bitmap) -> Bitmap {
	res := bm
	upper_bits := res[1] & BITMAP_UPPER[1]
	res[1] &~= BITMAP_UPPER[1]
	res[1] |= (upper_bits << 32)
	return res
}

@(private = "file")
merge_atoms :: proc(x, y: ^Node, ignore_case: bool, alloc := context.temp_allocator) -> ^Node {
	opt := is_optional_node(x) || is_optional_node(y)
	bx := node_to_bitmap(x)
	by := node_to_bitmap(y)

	base: ^Node
	if bx == by {
		base = strip_repeat(x)
	} else if ignore_case && fold_bitmap_lower(bx) == fold_bitmap_lower(by) {
		folded := fold_bitmap_lower(bx)
		base = simplify_ast(new_node(folded, alloc), alloc)
	} else {
		merged := bitmap_union(bx, by)
		if ignore_case {
			merged = fold_bitmap_lower(merged)
		}
		base = new_node(merged, alloc)
	}

	if opt {
		return make_optional(base, alloc)
	}
	return base
}

@(private = "file")
is_optional_node :: proc(node: ^Node) -> bool {
	if r, ok := node.(Repeat_Node); ok {
		return r.min == 0
	}
	return false
}

@(private = "file")
make_optional :: proc(node: ^Node, alloc := context.temp_allocator) -> ^Node {
	if r, ok := node.(Repeat_Node); ok {
		r.min = 0
		return new_node(r, alloc)
	}
	return new_node(Repeat_Node{child = node, min = 0, max = 1, greedy = true}, alloc)
}

@(private = "file")
string_to_atoms :: proc(s: string, alloc := context.temp_allocator) -> []^Node {
	atoms := make([]^Node, len(s), alloc)
	for i := 0; i < len(s); i += 1 {
		atoms[i] = new_node(s[i], alloc)
	}
	return atoms
}

@(private = "file")
node_to_bitmap :: proc(node: ^Node) -> Bitmap {
	switch n in node {
	case u8:
		bm: Bitmap
		bitmap_set(&bm, n)
		return bm
	case Bitmap:
		return n
	case Repeat_Node:
		return node_to_bitmap(n.child)
	case Anchor_Kind, []^Node, Alt_Node, Group_Node, Lookaround_Node:
		return {}
	}
	return {}
}

// --- Two-Track Beam Search & Neighbor Operators ---

@(private = "file")
beam_search :: proc(
	candidates: ^[dynamic]Candidate,
	seen: ^map[string]bool,
	pos: []string,
	neg: []string,
	ignore_case: bool,
	anchored: bool,
	beam_width: int,
	max_steps: int,
	alloc := context.temp_allocator,
) {
	frontier := make([dynamic]Candidate, alloc)
	append(&frontier, ..candidates[:])

	valid_mdls := make([dynamic]int, 0, 64, alloc)
	for c in candidates {
		if c.valid {
			insert_sorted_top5(&valid_mdls, c.mdl_score)
		}
	}
	prev_top5_sig := top5_signature(valid_mdls[:])
	stagnant_steps := 0

	for step := 0; step < max_steps && len(frontier) > 0; step += 1 {
		next_gen := make([dynamic]Candidate, alloc)
		kth_valid_mdl := len(valid_mdls) >= 5 ? valid_mdls[4] : 1_000_000

		for cand in frontier {
			// Branch-and-bound pruning for unanchored full-line seeds once concise field patterns already fill top 5
			if !anchored && len(valid_mdls) >= 5 && cand.mdl_score > kth_valid_mdl * 2 + 16 {
				continue
			}

			children := generate_neighbors(cand, pos, neg, ignore_case, anchored, alloc)
			for raw_ast in children {
				simp := simplify_ast(raw_ast, alloc)
				pat := ast_to_string(simp, alloc)
				if len(pat) == 0 || pat in seen^ {
					continue
				}
				seen^[pat] = true
				eval := evaluate_candidate_with_pattern(simp, pat, pos, neg, ignore_case, anchored, alloc)
				if eval.valid {
					insert_sorted_top5(&valid_mdls, eval.mdl_score)
				}
				append(candidates, eval)
				append(&next_gen, eval)
			}
		}

		if len(next_gen) == 0 {
			break
		}

		// Early convergence stop if top-5 valid MDL scores haven't improved for 2 consecutive steps
		cur_sig := top5_signature(valid_mdls[:])
		if len(valid_mdls) >= 5 && cur_sig == prev_top5_sig {
			stagnant_steps += 1
			if stagnant_steps >= 2 {
				break
			}
		} else {
			stagnant_steps = 0
			prev_top5_sig = cur_sig
		}

		rank_candidates(next_gen[:])
		clear(&frontier)
		keep := min(beam_width, len(next_gen))
		append(&frontier, ..next_gen[:keep])

		// Reserve up to 4 slots for lowest-MDL full-positive generalizations (`pos_hits == len(pos)`)
		// even if `neg_hits > 0`, so negative-lookahead specialization is never starved out.
		if len(neg) > 0 && len(next_gen) > keep {
			pos_only := make([dynamic]Candidate, 0, len(next_gen) - keep, alloc)
			for c in next_gen[keep:] {
				if c.pos_hits == len(pos) {
					append(&pos_only, c)
				}
			}
			slice.sort_by(pos_only[:], proc(a, b: Candidate) -> bool {
				return a.mdl_score < b.mdl_score
			})
			extra := min(4, len(pos_only))
			append(&frontier, ..pos_only[:extra])
		}
	}
}

@(private = "file")
insert_sorted_top5 :: proc(top: ^[dynamic]int, val: int) {
	if len(top^) >= 5 && val >= top^[4] {
		return
	}
	pos := len(top^)
	for i := 0; i < len(top^); i += 1 {
		if val < top^[i] {
			pos = i
			break
		}
	}
	inject_at(top, pos, val)
	if len(top^) > 5 {
		pop(top)
	}
}

@(private = "file")
top5_signature :: proc(top: []int) -> [5]int {
	sig := [5]int{-1, -1, -1, -1, -1}
	for v, i in top {
		if i < 5 {
			sig[i] = v
		}
	}
	return sig
}

@(private = "file")
generate_neighbors :: proc(
	cand: Candidate,
	pos: []string,
	neg: []string,
	ignore_case: bool,
	anchored: bool,
	alloc := context.temp_allocator,
) -> [dynamic]^Node {
	out := make([dynamic]^Node, alloc)
	generate_ast_neighbors(cand.ast, cand.pos_hits < len(pos), ignore_case, &out, alloc)

	// Negative lookahead specialization when positive coverage is complete but negatives still match
	if cand.pos_hits == len(pos) && cand.neg_hits > 0 {
		seq: []^Node
		if s, is_seq := cand.ast.([]^Node); is_seq {
			seq = s
		} else {
			tmp := make([]^Node, 1, alloc)
			tmp[0] = cand.ast
			seq = tmp
		}
		for la_ast in inject_negative_lookaheads(cand.ast, seq, neg, ignore_case, anchored, alloc) {
			append(&out, la_ast)
		}
	}

	return out
}

@(private = "file")
generate_ast_neighbors :: proc(
	node: ^Node,
	need_pos_coverage: bool,
	ignore_case: bool,
	out: ^[dynamic]^Node,
	alloc := context.temp_allocator,
) {
	if node == nil {
		return
	}
	switch v in node {
	case []^Node:
		generate_seq_neighbors(v, need_pos_coverage, ignore_case, out, alloc)
	case Repeat_Node:
		// Relax bounded quantifier `{n}` or `{m,n}` -> `+` (or `*` if min == 0)
		if v.max >= 2 {
			append(
				out,
				new_node(
					Repeat_Node {
						child  = v.child,
						min    = v.min > 0 ? 1 : 0,
						max    = -1,
						greedy = v.greedy,
					},
					alloc,
				),
			)
		}
		// Widen single-atom repeat directly (e.g. `[29]+` -> `\d+`)
		bm := node_to_bitmap(v.child)
		if bitmap_count(bm) >= 2 {
			for target in candidate_classes(bm, 0, ignore_case, alloc) {
				if target != bm {
					r := v
					r.child = new_node(target, alloc)
					append(out, new_node(r, alloc))
				}
			}
		}
		// Generalize inside compound repeat children (e.g. `(?:\.50)?` -> `(?:\.\d{2})?`)
		sub_out := make([dynamic]^Node, alloc)
		generate_ast_neighbors(v.child, false, ignore_case, &sub_out, alloc)
		for sc in sub_out {
			r := v
			r.child = sc
			append(out, new_node(r, alloc))
		}
	case Alt_Node:
		for br, idx in v.branches {
			sub_out := make([dynamic]^Node, alloc)
			generate_ast_neighbors(br, false, ignore_case, &sub_out, alloc)
			for sb in sub_out {
				cloned := slice.clone(v.branches, alloc)
				cloned[idx] = sb
				append(out, new_node(Alt_Node{branches = cloned}, alloc))
			}
		}
	case Group_Node:
		sub_out := make([dynamic]^Node, alloc)
		generate_ast_neighbors(v.child, need_pos_coverage, ignore_case, &sub_out, alloc)
		for sc in sub_out {
			append(out, new_node(Group_Node{child = sc, index = v.index}, alloc))
		}
	case u8, Bitmap:
		// Single unanchored node
		tmp := make([]^Node, 1, alloc)
		tmp[0] = node
		generate_seq_neighbors(tmp, need_pos_coverage, ignore_case, out, alloc)
	case Anchor_Kind, Lookaround_Node:
	}
}

@(private = "file")
generate_seq_neighbors :: proc(
	seq: []^Node,
	need_pos_coverage: bool,
	ignore_case: bool,
	out: ^[dynamic]^Node,
	alloc := context.temp_allocator,
) {
	// 1. Widen varying character bitmaps / repeats (and literals adjacent to varying nodes of same family)
	macro_cloned := slice.clone(seq, alloc)
	macro_changed := false

	for node, idx in seq {
		bm := node_to_bitmap(node)
		pop := bitmap_count(bm)
		if pop == 0 {
			continue
		}
		_, is_lit := node.(u8)
		if is_lit && !has_adjacent_varying_peer(seq, idx) {
			// Do not mutate isolated letters inside invariant concrete words (`item_` -> `[a-z]tem_`)
			continue
		}
		next_delim := following_delimiter_byte(seq, idx)
		classes := candidate_classes(bm, next_delim, ignore_case, alloc)
		picked_macro := false
		for target in classes {
			if target == bm {
				continue
			}
			cloned := slice.clone(seq, alloc)
			cloned[idx] = replace_inner_bitmap(node, target, alloc)
			append(out, new_node(cloned, alloc))

			// Record tightest standard class for 1-step macro widening of long patterns (UUIDs, logs)
			if !picked_macro && pop >= 2 && is_named_class(target) {
				macro_cloned[idx] = replace_inner_bitmap(node, target, alloc)
				macro_changed = true
				picked_macro = true
			}
		}
	}
	if macro_changed {
		append(out, new_node(macro_cloned, alloc))
	}

	// 2. Whole-token widening for homogeneous digit/hex segments between delimiters (e.g. `202\d` -> `\d{4}`)
	emit_homogeneous_segment_widenings(seq, ignore_case, out, alloc)

	// 3. Pairwise & Whole-Run Quantifier Collapsing (`+`, `*`, `{n}`, `{m,n}`)
	for i := 0; i + 1 < len(seq); i += 1 {
		b1, min1, max1, ok1 := single_char_repeat_info(seq[i])
		if !ok1 {
			continue
		}
		// Pairwise collapse of identical bitmaps
		if b2, min2, max2, ok2 := single_char_repeat_info(seq[i + 1]); ok2 {
			if b1 == b2 && should_collapse_run(seq[i : i + 2]) {
				emit_collapsed_replacements(seq, i, i + 2, strip_repeat(seq[i]), min1 + min2, combine_max(max1, max2), out, alloc)
			} else if is_varying_or_class_node(seq[i]) != is_varying_or_class_node(seq[i + 1]) {
				// Absorb adjacent compatible literal/optional into a same-family class (`202` + `\d` -> `\d+`, NOT `_` + `\w`!)
				if can_absorb_into_class(b2, b1) {
					emit_collapsed_replacements(seq, i, i + 2, new_node(b1, alloc), min1 + min2, combine_max(max1, max2), out, alloc)
				} else if can_absorb_into_class(b1, b2) {
					emit_collapsed_replacements(seq, i, i + 2, new_node(b2, alloc), min1 + min2, combine_max(max1, max2), out, alloc)
				}
			}
		}

		// Maximal contiguous run collapse in 1 step (`\d\d\d\d` -> `\d{4}` and `\d+`)
		if i == 0 || node_to_bitmap(seq[i - 1]) != b1 {
			j := i + 1
			min_sum := min1
			max_sum := max1
			for j < len(seq) {
				bj, minj, maxj, okj := single_char_repeat_info(seq[j])
				if !okj || bj != b1 {
					break
				}
				min_sum += minj
				max_sum = combine_max(max_sum, maxj)
				j += 1
			}
			if j - i >= 3 && should_collapse_run(seq[i:j]) {
				emit_collapsed_replacements(seq, i, j, strip_repeat(seq[i]), min_sum, max_sum, out, alloc)
			} else if j - i >= 4 {
				// 4+ identical concrete literals (`aaaa` -> `a{4}`)
				emit_collapsed_replacements(seq, i, j, strip_repeat(seq[i]), min_sum, max_sum, out, alloc)
			}
		}
	}

	// 4. Coalesce contiguous runs of optional `?` nodes into a single optional group `(?:\.min)?`
	i := 0
	for i < len(seq) {
		r, is_rep := seq[i].(Repeat_Node)
		if !is_rep || r.min != 0 || r.max != 1 || !r.greedy {
			i += 1
			continue
		}
		j := i + 1
		for j < len(seq) {
			rj, okj := seq[j].(Repeat_Node)
			if !okj || rj.min != 0 || rj.max != 1 || !rj.greedy {
				break
			}
			j += 1
		}
		if j - i >= 2 {
			inner := make([]^Node, j - i, alloc)
			for k in i ..< j {
				inner[k - i] = seq[k].(Repeat_Node).child
			}
			grp_opt := new_node(
				Repeat_Node{child = new_node(inner, alloc), min = 0, max = 1, greedy = true},
				alloc,
			)
			merged := make([dynamic]^Node, 0, len(seq) - (j - i) + 1, alloc)
			append(&merged, ..seq[:i])
			append(&merged, grp_opt)
			append(&merged, ..seq[j:])
			append(out, new_node(merged[:], alloc))
		}
		i = j
	}

	// 5. Promote varying/repeated atom to `+` when positive examples vary in length and aren't all covered
	if need_pos_coverage {
		for node, idx in seq {
			if _, is_anchor := node.(Anchor_Kind); is_anchor do continue
			if _, is_la := node.(Lookaround_Node); is_la do continue
			if r, is_rep := node.(Repeat_Node); is_rep && r.max == -1 do continue

			cloned := slice.clone(seq, alloc)
			cloned[idx] = new_node(
				Repeat_Node{child = strip_repeat(node), min = 1, max = -1, greedy = true},
				alloc,
			)
			append(out, new_node(cloned, alloc))
		}
	}

	// 6. Recurse into compound elements inside `seq` (optional groups `(?:\.50)?`, alternations)
	for node, idx in seq {
		switch _ in node {
		case Repeat_Node, Alt_Node, Group_Node:
			sub_out := make([dynamic]^Node, alloc)
			generate_ast_neighbors(node, false, ignore_case, &sub_out, alloc)
			for sn in sub_out {
				cloned := slice.clone(seq, alloc)
				cloned[idx] = sn
				append(out, new_node(cloned, alloc))
			}
		case u8, Bitmap, []^Node, Anchor_Kind, Lookaround_Node:
		}
	}
}

@(private = "file")
can_absorb_into_class :: proc(sub, sup_class: Bitmap) -> bool {
	if !is_named_class(sup_class) || !bitmap_is_subset(sub, sup_class) {
		return false
	}
	// Never swallow concrete '_' delimiters into \w
	if bitmap_has(sub, '_') && bitmap_count(sub) == 1 {
		return false
	}
	if sup_class == BITMAP_DIGIT ||
	   sup_class == BITMAP_LOWER ||
	   sup_class == BITMAP_UPPER ||
	   sup_class == BITMAP_ALPHA ||
	   sup_class == BITMAP_HEX_LOWER ||
	   sup_class == BITMAP_HEX_UPPER ||
	   sup_class == BITMAP_HEX {
		return true
	}
	return bitmap_count(sub) >= 2
}

@(private = "file")
has_adjacent_varying_peer :: proc(seq: []^Node, idx: int) -> bool {
	if lit, is_lit := seq[idx].(u8); is_lit && !bitmap_has(BITMAP_ALNUM, lit) {
		return false
	}
	bm := node_to_bitmap(seq[idx])
	check_peer :: proc(lit_bm: Bitmap, peer: ^Node) -> bool {
		if !is_varying_or_class_node(peer) {
			return false
		}
		pbm := node_to_bitmap(peer)
		if bitmap_count(pbm) == 0 {
			return false
		}
		return(
			(bitmap_is_subset(lit_bm, BITMAP_DIGIT) && bitmap_is_subset(pbm, BITMAP_DIGIT)) ||
			(bitmap_is_subset(lit_bm, BITMAP_HEX) && bitmap_is_subset(pbm, BITMAP_HEX)) ||
			(bitmap_is_subset(lit_bm, BITMAP_ALPHA) && bitmap_is_subset(pbm, BITMAP_ALPHA)) \
		)
	}
	if idx > 0 && check_peer(bm, seq[idx - 1]) {
		return true
	}
	if idx + 1 < len(seq) && check_peer(bm, seq[idx + 1]) {
		return true
	}
	return false
}

@(private = "file")
is_varying_or_class_node :: proc(node: ^Node) -> bool {
	switch n in node {
	case Bitmap:
		return bitmap_count(n) >= 2
	case Repeat_Node:
		return true
	case Alt_Node:
		return true
	case u8, []^Node, Group_Node, Anchor_Kind, Lookaround_Node:
		return false
	}
	return false
}

@(private = "file")
should_collapse_run :: proc(run: []^Node) -> bool {
	// Never turn invariant 2..3-char concrete literal runs like "foo" or "11" into `fo+` or `1+`
	for n in run {
		if is_varying_or_class_node(n) {
			return true
		}
	}
	return len(run) >= 4
}

@(private = "file")
combine_max :: proc(a, b: int) -> int {
	if a == -1 || b == -1 {
		return -1
	}
	return a + b
}

@(private = "file")
emit_collapsed_replacements :: proc(
	seq: []^Node,
	start, end: int,
	base: ^Node,
	min_sum, max_sum: int,
	out: ^[dynamic]^Node,
	alloc := context.temp_allocator,
) {
	// Unbounded generalization (`+` when min_sum >= 1; when min_sum == 0 try BOTH `+` and `*` so
	// complementary optionals like `\d?\d?` where every example has >=1 digit upgrade to `\d+`)
	if min_sum == 0 {
		rep_star := new_node(Repeat_Node{child = base, min = 0, max = -1, greedy = true}, alloc)
		append(out, splice_node(seq, start, end, rep_star, alloc))
	}
	rep_plus := new_node(Repeat_Node{child = base, min = 1, max = -1, greedy = true}, alloc)
	append(out, splice_node(seq, start, end, rep_plus, alloc))

	// Exact `{n}` or bounded `{m,n}` quantifier when length is finite
	if max_sum != -1 && max_sum >= 2 {
		rep_bounded := new_node(
			Repeat_Node{child = base, min = min_sum, max = max_sum, greedy = true},
			alloc,
		)
		append(out, splice_node(seq, start, end, rep_bounded, alloc))
	}
}

@(private = "file")
splice_node :: proc(
	seq: []^Node,
	start, end: int,
	replacement: ^Node,
	alloc := context.temp_allocator,
) -> ^Node {
	merged := make([dynamic]^Node, 0, len(seq) - (end - start) + 1, alloc)
	append(&merged, ..seq[:start])
	append(&merged, replacement)
	append(&merged, ..seq[end:])
	return new_node(merged[:], alloc)
}

@(private = "file")
emit_homogeneous_segment_widenings :: proc(
	seq: []^Node,
	ignore_case: bool,
	out: ^[dynamic]^Node,
	alloc := context.temp_allocator,
) {
	// Identify maximal runs of alnum single-char items bounded by delimiters/anchors (e.g. `202\d` or `4[0-9a-f]{3}`)
	i := 0
	for i < len(seq) {
		b0, min0, max0, ok0 := single_char_repeat_info(seq[i])
		if !ok0 || !bitmap_is_subset(b0, BITMAP_ALNUM) {
			i += 1
			continue
		}
		j := i + 1
		union_bm := b0
		min_sum := min0
		max_sum := max0
		any_varying := is_varying_or_class_node(seq[i])
		all_digits := bitmap_is_subset(b0, BITMAP_DIGIT)
		for j < len(seq) {
			bj, minj, maxj, okj := single_char_repeat_info(seq[j])
			if !okj || !bitmap_is_subset(bj, BITMAP_ALNUM) {
				break
			}
			union_bm = bitmap_union(union_bm, bj)
			min_sum += minj
			max_sum = combine_max(max_sum, maxj)
			if is_varying_or_class_node(seq[j]) {
				any_varying = true
			}
			if !bitmap_is_subset(bj, BITMAP_DIGIT) {
				all_digits = false
			}
			j += 1
		}
		// Generalize whole numeric tokens (even invariant `2026`) or partially-varying hex/word tokens (`202\d`, `4[0-9a-f]{3}`)
		if j - i >= 2 && (any_varying || all_digits) {
			for target in candidate_classes(union_bm, 0, ignore_case, alloc) {
				if !is_named_class(target) {
					continue
				}
				emit_collapsed_replacements(seq, i, j, new_node(target, alloc), min_sum, max_sum, out, alloc)
			}
		}
		i = j
	}
}

@(private = "file")
following_delimiter_byte :: proc(seq: []^Node, idx: int) -> u8 {
	for k := idx + 1; k < len(seq); k += 1 {
		if lit, is_lit := seq[k].(u8); is_lit {
			if !bitmap_has(BITMAP_ALNUM, lit) && lit != '_' {
				return lit
			}
			return 0
		}
		if _, is_anchor := seq[k].(Anchor_Kind); is_anchor {
			return 0
		}
	}
	return 0
}

// --- Negative Lookahead Specialization (Multi-Negative & Unanchored Aware) ---

@(private = "file")
inject_negative_lookaheads :: proc(
	full_ast: ^Node,
	seq: []^Node,
	neg: []string,
	ignore_case: bool,
	anchored: bool,
	alloc := context.temp_allocator,
) -> []^Node {
	prog := compile(full_ast, alloc, ignore_case = ignore_case)

	seq_idx := 0
	if len(seq) > 0 {
		if a, ok := seq[0].(Anchor_Kind); ok && a == .Start {
			seq_idx = 1
		}
	}

	// Count concrete literal prefix length in `seq`
	prefix_start := seq_idx
	for seq_idx < len(seq) {
		if _, is_lit := seq[seq_idx].(u8); is_lit {
			seq_idx += 1
		} else {
			break
		}
	}
	prefix_len := seq_idx - prefix_start

	// Count concrete literal suffix length in `seq` (before `$` if anchored) so `^log_[A-Z]+\.txt$`
	// can emit concise `^log_(?!DEBUG\b)[A-Z]+\.txt$` instead of repeating `\.txt$` inside lookahead
	suffix_end := len(seq)
	if anchored && suffix_end > seq_idx {
		if a, ok := seq[suffix_end - 1].(Anchor_Kind); ok && a == .End {
			suffix_end -= 1
		}
	}
	suffix_start := suffix_end
	for suffix_start > seq_idx {
		if _, is_lit := seq[suffix_start - 1].(u8); is_lit {
			suffix_start -= 1
		} else {
			break
		}
	}
	suffix_len := suffix_end - suffix_start
	suffix_starts_non_word := false
	if suffix_len > 0 {
		first_suf := seq[suffix_start].(u8)
		suffix_starts_non_word = !bitmap_has(BITMAP_WORD, first_suf)
	}

	results := make([dynamic]^Node, alloc)
	combined_branches := make([dynamic]^Node, alloc)
	seen_rem := make(map[string]bool, len(neg), alloc)
	caps: [2]int

	for bad in neg {
		if !vm_match(prog, bad, anchored = anchored, captures = caps[:]) {
			continue
		}
		matched_sub := anchored ? bad : bad[caps[0]:caps[1]]
		if prefix_len >= len(matched_sub) {
			continue
		}
		// Verify literal prefix matches
		prefix_ok := true
		for k in 0 ..< prefix_len {
			lit := seq[prefix_start + k].(u8)
			if !chars_equal(lit, matched_sub[k], ignore_case) {
				prefix_ok = false
				break
			}
		}
		if !prefix_ok {
			continue
		}

		// Check if shared non-word literal suffix (like `.txt`) also matches `matched_sub`
		use_word_boundary_trim := false
		rem := matched_sub[prefix_len:]
		if suffix_len > 0 && suffix_starts_non_word && len(matched_sub) > prefix_len + suffix_len {
			suffix_ok := true
			for k in 0 ..< suffix_len {
				lit := seq[suffix_start + k].(u8)
				if !chars_equal(lit, matched_sub[len(matched_sub) - suffix_len + k], ignore_case) {
					suffix_ok = false
					break
				}
			}
			trimmed := matched_sub[prefix_len : len(matched_sub) - suffix_len]
			if suffix_ok && len(trimmed) > 0 && bitmap_has(BITMAP_WORD, trimmed[len(trimmed) - 1]) {
				rem = trimmed
				use_word_boundary_trim = true
			}
		}

		key := ignore_case ? strings.to_lower(rem, alloc) : rem
		if key in seen_rem {
			continue
		}
		seen_rem[key] = true

		rem_atoms := string_to_atoms(rem, alloc)
		br_seq := make([dynamic]^Node, 0, len(rem_atoms) + 1, alloc)
		append(&br_seq, ..rem_atoms)
		if use_word_boundary_trim {
			append(&br_seq, new_node(Anchor_Kind.Word_Boundary, alloc))
		} else if anchored {
			append(&br_seq, new_node(Anchor_Kind.End, alloc))
		} else if len(rem) > 0 && bitmap_has(BITMAP_WORD, rem[len(rem) - 1]) {
			append(&br_seq, new_node(Anchor_Kind.Word_Boundary, alloc))
		}
		br_node := new_node(br_seq[:], alloc)
		append(&combined_branches, br_node)

		// Single-negative lookahead neighbor
		la_single := new_node(Lookaround_Node{child = br_node, positive = false, behind = false}, alloc)
		append(&results, insert_at_seq(seq, seq_idx, la_single, alloc))
	}

	// Combined multi-negative lookahead: `(?!test$|local$)`
	if len(combined_branches) >= 2 && len(combined_branches) <= 5 {
		alt := new_node(Alt_Node{branches = combined_branches[:]}, alloc)
		la_multi := new_node(Lookaround_Node{child = alt, positive = false, behind = false}, alloc)
		append(&results, insert_at_seq(seq, seq_idx, la_multi, alloc))
	}

	return results[:]
}

@(private = "file")
insert_at_seq :: proc(seq: []^Node, idx: int, item: ^Node, alloc := context.temp_allocator) -> ^Node {
	out := make([dynamic]^Node, 0, len(seq) + 1, alloc)
	append(&out, ..seq[:idx])
	append(&out, item)
	append(&out, ..seq[idx:])
	return new_node(out[:], alloc)
}

// --- Domain & Standard Character Classes ---

@(private = "file")
candidate_classes :: proc(
	bm: Bitmap,
	next_delim: u8,
	ignore_case: bool,
	alloc := context.temp_allocator,
) -> []Bitmap {
	list := make([dynamic]Bitmap, 0, 10, alloc)
	has_digit := bitmap_intersects(bm, BITMAP_DIGIT)
	has_alpha := bitmap_intersects(bm, BITMAP_ALPHA)

	if bitmap_is_subset(bm, BITMAP_DIGIT) {
		append(&list, BITMAP_DIGIT)
		if sub, ok := bounding_subrange(bm, '0', '9'); ok {
			append(&list, sub)
		}
	}
	if bitmap_is_subset(bm, BITMAP_LOWER) {
		append(&list, BITMAP_LOWER)
		if sub, ok := bounding_subrange(bm, 'a', 'z'); ok {
			append(&list, sub)
		}
	}
	if !ignore_case {
		if bitmap_is_subset(bm, BITMAP_UPPER) {
			append(&list, BITMAP_UPPER)
			if sub, ok := bounding_subrange(bm, 'A', 'Z'); ok {
				append(&list, sub)
			}
		}
		if bitmap_is_subset(bm, BITMAP_ALPHA) {
			append(&list, BITMAP_ALPHA)
		}
	}

	// Hex & Alphanumeric classes: only propose when sample contains BOTH digits and letters
	if has_digit && has_alpha {
		if bitmap_is_subset(bm, BITMAP_HEX_LOWER) {
			append(&list, BITMAP_HEX_LOWER)
		}
		if !ignore_case {
			if bitmap_is_subset(bm, BITMAP_HEX_UPPER) do append(&list, BITMAP_HEX_UPPER)
			if bitmap_is_subset(bm, BITMAP_HEX) do append(&list, BITMAP_HEX)
		}
		if bitmap_is_subset(bm, BITMAP_ALNUM_LOWER) {
			append(&list, BITMAP_ALNUM_LOWER)
		}
		if !ignore_case {
			if bitmap_is_subset(bm, BITMAP_ALNUM_UPPER) do append(&list, BITMAP_ALNUM_UPPER)
			if bitmap_is_subset(bm, BITMAP_ALNUM) do append(&list, BITMAP_ALNUM)
		}
	}

	if bitmap_is_subset(bm, BITMAP_WORD) {
		append(&list, BITMAP_WORD)
	}
	if bitmap_is_subset(bm, BITMAP_SPACE) {
		append(&list, BITMAP_SPACE)
	}

	// Composite identifier classes (`[\w-]`, `[\w.]`, `[\w.-]`) when punctuation mixes with word chars
	if bitmap_intersects(bm, BITMAP_WORD) {
		if bitmap_has(bm, '-') && bitmap_is_subset(bm, BITMAP_WORD_HYPHEN) {
			append(&list, BITMAP_WORD_HYPHEN)
			append(&list, BITMAP_WORD_DOT_HYPHEN)
		}
		if bitmap_has(bm, '.') && bitmap_is_subset(bm, BITMAP_WORD_DOT) {
			append(&list, BITMAP_WORD_DOT)
			append(&list, BITMAP_WORD_DOT_HYPHEN)
		}
		if bitmap_has(bm, '.') && bitmap_has(bm, '-') && bitmap_is_subset(bm, BITMAP_WORD_DOT_HYPHEN) {
			append(&list, BITMAP_WORD_DOT_HYPHEN)
		}
	}

	// Negated delimiter class (e.g. `[^"]+`, `[^/]+`, `[^\]]+`) only when content exceeds `[\w.-]`
	if next_delim != 0 && !bitmap_has(bm, next_delim) && !bitmap_is_subset(bm, BITMAP_WORD_DOT_HYPHEN) {
		excl: Bitmap
		bitmap_set(&excl, next_delim)
		append(&list, bitmap_invert(excl))
	}
	if !bitmap_intersects(bm, BITMAP_SPACE) && !bitmap_is_subset(bm, BITMAP_WORD_DOT_HYPHEN) {
		append(&list, BITMAP_NON_SPACE)
	}

	return list[:]
}

@(private = "file")
bounding_subrange :: proc(bm: Bitmap, lo_bound, hi_bound: u8) -> (Bitmap, bool) {
	pop := bitmap_count(bm)
	if pop < 2 {
		return {}, false
	}
	lo: u8 = 255
	hi: u8 = 0
	for c in lo_bound ..= hi_bound {
		if bitmap_has(bm, c) {
			if c < lo do lo = c
			if c > hi do hi = c
		}
	}
	span := int(hi - lo) + 1
	full_span := int(hi_bound - lo_bound) + 1
	if span <= pop || span >= full_span || span > 6 {
		return {}, false
	}
	res: Bitmap
	bitmap_set_range(&res, lo, hi)
	return res, true
}

@(private = "file")
replace_inner_bitmap :: proc(node: ^Node, bm: Bitmap, alloc := context.temp_allocator) -> ^Node {
	if r, ok := node.(Repeat_Node); ok {
		r.child = new_node(bm, alloc)
		return new_node(r, alloc)
	}
	return new_node(bm, alloc)
}

@(private = "file")
strip_repeat :: proc(node: ^Node) -> ^Node {
	if r, ok := node.(Repeat_Node); ok {
		return r.child
	}
	return node
}
