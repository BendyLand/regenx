package regenx

import "core:fmt"
import "core:os"
import "core:testing"

@(test)
test_pretty_print :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := context.temp_allocator
	// Build: a(?:b|c)+
	alt := new_node(Alt_Node{branches = {new_node('b', alloc), new_node('c', alloc)}}, alloc)
	rep := new_node(Repeat_Node{child = alt, min = 1, max = -1, greedy = true}, alloc)
	root := new_node([]^Node{new_node('a', alloc), rep}, alloc)
	got := ast_to_string(root, alloc)
	testing.expect_value(t, got, "a(?:b|c)+")
}

@(test)
test_parser_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := context.temp_allocator
	cases := []string{`^foo_(?!admin$)[a-z]+$`, `(?<=foo|bar)\d{2,4}?`, `a(?:b|c)*`, `[^A-Z]\w+\b`}
	for pat in cases {
		ast, err := parse(pat, false, alloc)
		testing.expect_value(t, err, Parse_Error.None)
		testing.expect_value(t, ast_to_string(ast, alloc), pat)
	}
	_, bad_lb := parse(`(?<=a+)foo`, false, alloc)
	testing.expect_value(t, bad_lb, Parse_Error.Variable_Length_Lookbehind)
}

@(test)
test_vm_execution :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := context.temp_allocator
	// Negative lookahead from spec
	ast1, err1 := parse(`^foo_(?!admin$)[a-z]+$`, false, alloc)
	testing.expect_value(t, err1, Parse_Error.None)
	prog1 := compile(ast1, alloc)
	testing.expect(t, vm_match(prog1, "foo_user"))
	testing.expect(t, vm_match(prog1, "foo_guest"))
	testing.expect(t, !vm_match(prog1, "foo_admin"))
	testing.expect(t, vm_match(prog1, "foo_adminx"))
	// Fixed-width lookbehind + capture group
	ast2, err2 := parse(`(?<=\$)\d+\.\d{2}`, false, alloc)
	testing.expect_value(t, err2, Parse_Error.None)
	prog2 := compile(ast2, alloc)
	caps: [2]int
	testing.expect(t, vm_match(prog2, "Total: $42.95 USD", captures = caps[:]))
	testing.expect_value(t, caps[0], 8) // starts right after '$'
	testing.expect_value(t, caps[1], 13) // ends after '5'
}

@(test)
test_parse_args_stdin :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := context.temp_allocator

	// Explicit '-' target for CLI search
	opts1 := parse_args([]string{"-in", "error", "-"}, alloc)
	testing.expect_value(t, opts1.err, Arg_Error.None)
	testing.expect_value(t, opts1.mode, Run_Mode.Search)
	testing.expect_value(t, opts1.ignore_case, true)
	testing.expect_value(t, opts1.line_numbers, true)
	testing.expect_value(t, opts1.pattern, "error")
	testing.expect_value(t, opts1.filename, "-")

	// Searching for literal '-' pattern against stdin '-'
	opts2 := parse_args([]string{"-", "-"}, alloc)
	testing.expect_value(t, opts2.err, Arg_Error.None)
	testing.expect_value(t, opts2.mode, Run_Mode.Search)
	testing.expect_value(t, opts2.pattern, "-")
	testing.expect_value(t, opts2.filename, "-")

	// Searching for literal '-' pattern against a file
	opts3 := parse_args([]string{"-", "parser.odin"}, alloc)
	testing.expect_value(t, opts3.err, Arg_Error.None)
	testing.expect_value(t, opts3.mode, Run_Mode.Search)
	testing.expect_value(t, opts3.pattern, "-")
	testing.expect_value(t, opts3.filename, "parser.odin")

	// Explicit '-' target for interactive TUI
	opts4 := parse_args([]string{"-t", "-"}, alloc)
	testing.expect_value(t, opts4.err, Arg_Error.None)
	testing.expect_value(t, opts4.mode, Run_Mode.TUI)
	testing.expect_value(t, opts4.filename, "-")

	// --no-recursive flag with directory target
	opts5 := parse_args([]string{"--no-recursive", "proc", "src/"}, alloc)
	testing.expect_value(t, opts5.err, Arg_Error.None)
	testing.expect_value(t, opts5.mode, Run_Mode.Search)
	testing.expect_value(t, opts5.no_recursive, true)
	testing.expect_value(t, opts5.pattern, "proc")
	testing.expect_value(t, opts5.filename, "src/")

	// Missing target path (single positional arg) should fail instead of hanging on stdin
	opts6 := parse_args([]string{"only_pattern"}, alloc)
	testing.expect_value(t, opts6.err, Arg_Error.Missing_Value)

	// Bare '-' without pattern should fail
	opts7 := parse_args([]string{"-"}, alloc)
	testing.expect_value(t, opts7.err, Arg_Error.Missing_Value)

	// Search flag with no positional args should fail
	opts8 := parse_args([]string{"-n"}, alloc)
	testing.expect_value(t, opts8.err, Arg_Error.Missing_Value)
}

@(test)
test_directory_collection :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := context.temp_allocator

	tmp_dir, dir_err := os.make_directory_temp("", "regenx_dir_test_*", alloc)
	testing.expect_value(t, dir_err, nil)
	defer _ = os.remove_all(tmp_dir)

	sub_dir := fmt.tprintf("%s/nested", tmp_dir)
	deep_dir := fmt.tprintf("%s/nested/deep", tmp_dir)
	git_dir := fmt.tprintf("%s/.git", tmp_dir)
	testing.expect_value(t, os.make_directory_all(deep_dir), nil)
	testing.expect_value(t, os.make_directory_all(git_dir), nil)

	top_file := fmt.tprintf("%s/alpha.txt", tmp_dir)
	sub_file := fmt.tprintf("%s/beta.txt", sub_dir)
	deep_file := fmt.tprintf("%s/gamma.txt", deep_dir)
	git_file := fmt.tprintf("%s/HEAD", git_dir)

	testing.expect_value(t, os.write_entire_file(top_file, "hello top\n"), nil)
	testing.expect_value(t, os.write_entire_file(sub_file, "hello sub\n"), nil)
	testing.expect_value(t, os.write_entire_file(deep_file, "hello deep\n"), nil)
	testing.expect_value(t, os.write_entire_file(git_file, "ref: refs/heads/main\n"), nil)

	// Default recursive collection (skips .git, descends into nested & deep)
	rec_files := make([dynamic]string, alloc)
	testing.expect_value(t, collect_dir_files(tmp_dir, true, &rec_files, alloc), nil)
	testing.expect_value(t, len(rec_files), 3)
	if len(rec_files) == 3 {
		testing.expect_value(t, rec_files[0], top_file)
		testing.expect_value(t, rec_files[1], sub_file)
		testing.expect_value(t, rec_files[2], deep_file)
	}

	// Non-recursive collection (--no-recursive)
	flat_files := make([dynamic]string, alloc)
	testing.expect_value(t, collect_dir_files(tmp_dir, false, &flat_files, alloc), nil)
	testing.expect_value(t, len(flat_files), 1)
	if len(flat_files) == 1 {
		testing.expect_value(t, flat_files[0], top_file)
	}

	// Binary detection
	testing.expect(t, !is_binary_data(transmute([]byte)string("plain text\n")))
	testing.expect(t, is_binary_data([]byte{'E', 'L', 'F', 0, 1, 2}))
}

@(test)
test_pretty_print_classes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := context.temp_allocator

	// Digits + ':' (ASCII 58, adjacent to '9'=57) must never print as `[0-:]`
	digits_colon := BITMAP_DIGIT
	bitmap_set(&digits_colon, ':')
	got_dc := ast_to_string(new_node(digits_colon, alloc), alloc)
	testing.expect_value(t, got_dc, `[\d:]`)
	parsed_dc, err_dc := parse(got_dc, false, alloc)
	testing.expect_value(t, err_dc, Parse_Error.None)
	testing.expect_value(t, parsed_dc.(Bitmap), digits_colon)

	// Composite word classes round-trip cleanly as `[\w-]` and `[\w.-]`
	for pat in ([]string{`[\w-]`, `[\w.-]`, `[0-9a-f]`, `[0-9A-Fa-f]`}) {
		ast, err := parse(pat, false, alloc)
		testing.expect_value(t, err, Parse_Error.None)
		testing.expect_value(t, ast_to_string(ast, alloc), pat)
	}
}

@(test)
test_synthesis_quality :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := context.temp_allocator

	// 1. Variable-length digits must synthesize `+` (not `*` matching empty suffix)
	r_user := synthesize(
		[]string{"user_7", "user_42", "user_1089"},
		[]string{"user_admin", "guest_42", "user_"},
		anchored = true,
		allocator = alloc,
	)
	testing.expect(t, len(r_user) > 0 && r_user[0].valid)
	if len(r_user) > 0 {
		testing.expect_value(t, r_user[0].pattern, `^user_\d+$`)
	}

	// 2. ISO dates synthesize exact `{2}` month/day quantifiers (rejecting single-digit month OR day)
	r_date := synthesize(
		[]string{"2026-11-17", "2025-01-09", "2024-12-31"},
		[]string{"11/17/2026", "2026-1-9"},
		anchored = true,
		allocator = alloc,
	)
	testing.expect(t, len(r_date) > 0 && r_date[0].valid)
	if len(r_date) > 0 {
		ast_d, err_d := parse(r_date[0].pattern, false, alloc)
		testing.expect_value(t, err_d, Parse_Error.None)
		prog_d := compile(ast_d, alloc)
		testing.expect(t, !vm_match(prog_d, "2026-11-9"))
		testing.expect(t, !vm_match(prog_d, "2026-1-17"))
	}

	// 3. Negative lookahead exclusion
	r_la := synthesize(
		[]string{"foo_user", "foo_guest", "foo_root"},
		[]string{"foo_admin"},
		anchored = true,
		allocator = alloc,
	)
	testing.expect(t, len(r_la) > 0 && r_la[0].valid)
	if len(r_la) > 0 {
		testing.expect_value(t, r_la[0].pattern, `^foo_(?!admin$)[a-z]+$`)
	}

	// 4. Factored prefix alternation & multi-negative lookahead
	r_env := synthesize(
		[]string{"env_prod", "env_stage", "env_dev", "env_qa"},
		[]string{"env_test", "env_local"},
		anchored = true,
		allocator = alloc,
	)
	testing.expect(t, len(r_env) >= 2 && r_env[0].valid && r_env[1].valid)
	if len(r_env) >= 2 {
		testing.expect_value(t, r_env[0].pattern, `^env_(?:prod|stage|dev|qa)$`)
		testing.expect_value(t, r_env[1].pattern, `^env_(?!test$|local$)[a-z]+$`)
	}

	// 5. Unanchored log field extraction
	r_log := synthesize(
		[]string{
			"2026-11-17T14:01:02Z status=502 latency=120ms",
			"2026-11-17T14:01:05Z status=504 latency=3000ms",
		},
		[]string{
			"2026-11-17T14:01:08Z status=200 latency=12ms",
			"2026-11-17T14:01:09Z status=404 latency=4ms",
		},
		anchored = false,
		allocator = alloc,
	)
	testing.expect(t, len(r_log) > 0 && r_log[0].valid)
	if len(r_log) > 0 {
		testing.expect_value(t, r_log[0].pattern, `status=50\d`)
	}

	// 6. Structural optional groups, hex, SemVer, and quoted strings
	r_hex := synthesize([]string{"#ff00aa", "#123456", "#09af00"}, []string{"#gggggg", "#12345"}, allocator = alloc)
	testing.expect(t, len(r_hex) > 0 && r_hex[0].pattern == `^#[0-9a-f]{6}$`)

	r_min := synthesize([]string{"app.js", "app.min.js", "bundle.js", "bundle.min.js"}, []string{"app.css"}, allocator = alloc)
	testing.expect(t, len(r_min) > 0 && r_min[0].pattern == `^[a-z]+(?:\.min)?\.js$`)

	r_num := synthesize([]string{"100", "42", "3.14", "100.5"}, []string{"100.", ".5"}, allocator = alloc)
	testing.expect(t, len(r_num) > 0 && r_num[0].pattern == `^(?:\d+\.)?\d+$`)

	r_sem := synthesize([]string{"v1.2.0", "v2.14.3", "v1.0.0-alpha", "v3.1.0-beta"}, []string{"1.2.0"}, allocator = alloc)
	testing.expect(t, len(r_sem) > 0 && r_sem[0].pattern == `^v\d\.\d+\.\d(?:-[a-z]+)?$`)

	r_quo := synthesize(
		[]string{`msg="hello world!"`, `msg="404: file/path not found"`, `msg="ok (0ms)"`},
		[]string{`msg=none`},
		allocator = alloc,
	)
	testing.expect(t, len(r_quo) > 0 && r_quo[0].pattern == `^msg="[^"]+"$`)

	// 7. Case-insensitive synthesis emits clean pattern (not `[Uu][Ss][Ee][Rr]`) and preserves prefix without `-x`
	r_ci := synthesize(
		[]string{"user_7", "USER_42"},
		[]string{"user_admin", "guest_42"},
		ignore_case = true,
		anchored = true,
		allocator = alloc,
	)
	testing.expect(t, len(r_ci) > 0 && r_ci[0].valid && r_ci[0].pattern == `^user_\d+$`)

	r_pref := synthesize([]string{"customer_order_12", "customer_order_99", "customer_order_104"}, nil, allocator = alloc)
	testing.expect(t, len(r_pref) > 0 && r_pref[0].pattern == `^customer_order_\d+$`)
}

@(test)
test_prefilter_and_search :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := context.temp_allocator

	// Subgroup capture accuracy (exercises `vm_exec_saves` path)
	ast_grp, err_grp := parse(`^([a-z]+)_(\d+)$`, false, alloc)
	testing.expect_value(t, err_grp, Parse_Error.None)
	prog_grp := compile(ast_grp, alloc)
	caps6: [6]int
	testing.expect(t, vm_match(prog_grp, "order_404", captures = caps6[:]))
	testing.expect_value(t, caps6[0], 0)
	testing.expect_value(t, caps6[1], 9)
	testing.expect_value(t, caps6[2], 0)
	testing.expect_value(t, caps6[3], 5)
	testing.expect_value(t, caps6[4], 6)
	testing.expect_value(t, caps6[5], 9)

	// Empty-matching regexes must still match at end of string
	ast_emp, err_emp := parse(`a*`, false, alloc)
	testing.expect_value(t, err_emp, Parse_Error.None)
	prog_emp := compile(ast_emp, alloc)
	caps2: [2]int
	testing.expect(t, vm_match(prog_emp, "", captures = caps2[:]))
	testing.expect_value(t, caps2[0], 0)
	testing.expect_value(t, caps2[1], 0)

	// Partial false-start prefix followed by real match on same line
	ast_pre, err_pre := parse(`status=50\d`, false, alloc)
	testing.expect_value(t, err_pre, Parse_Error.None)
	prog_pre := compile(ast_pre, alloc)
	testing.expect(t, vm_match(prog_pre, "status=50abc then status=504", captures = caps2[:]))
	testing.expect_value(t, caps2[0], 18)
	testing.expect_value(t, caps2[1], 28)
}
