package regenx

import "core:fmt"
import "core:os"
import "core:strings"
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

	// Post-prefix fixed-offset guard with multiple false starts on the same line
	ast_lat, err_lat := parse(`latency=\d{4}ms`, false, alloc)
	testing.expect_value(t, err_lat, Parse_Error.None)
	prog_lat := compile(ast_lat, alloc)
	testing.expect(t, prog_lat.num_prefix_guards > 0)
	testing.expect(t, !vm_match(prog_lat, "latency=5ms latency=42ms latency=999ms"))
	testing.expect(t, vm_match(prog_lat, "latency=5ms latency=1240ms latency=9ms", captures = caps2[:]))
	testing.expect_value(t, caps2[0], 12)
	testing.expect_value(t, caps2[1], 26)

	// Case-insensitive literal prefilter & non-alpha safety (e.g. '5' must not match 0x15)
	ast_ci, err_ci := parse(`error_502`, true, alloc)
	testing.expect_value(t, err_ci, Parse_Error.None)
	prog_ci := compile(ast_ci, alloc, ignore_case = true)
	testing.expect(t, prog_ci.is_literal && prog_ci.prefix_ci)
	testing.expect(t, vm_match(prog_ci, "prefix ErRoR_502 suffix", captures = caps2[:]))
	testing.expect_value(t, caps2[0], 7)
	testing.expect_value(t, caps2[1], 16)
	testing.expect(t, !vm_match(prog_ci, "prefix ErRoR_\x1502 suffix"))

	// Dual mandatory literal selectivity (`ERROR` prefix + `latency=` lookahead)
	ast_dual, err_dual := parse(`ERROR.*(?=latency=)`, false, alloc)
	testing.expect_value(t, err_dual, Parse_Error.None)
	prog_dual := compile(ast_dual, alloc)
	testing.expect_value(t, prog_dual.prefix_lit, "ERROR")
	testing.expect_value(t, prog_dual.req_lit, "latency=")
	testing.expect(t, prog_dual.jump_is_prefix)
	testing.expect(t, !vm_match(prog_dual, "INFO status=200 latency=12ms"))
	testing.expect(t, !vm_match(prog_dual, "ERROR without metric"))
	testing.expect(t, vm_match(prog_dual, "ERROR status=502 latency=900ms"))
}

@(test)
test_simd_scanners_and_concurrency :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := context.temp_allocator

	// 1. Thread flag parsing (-j / --threads)
	opts_j1 := parse_args([]string{"-j", "4", "pat", "file.txt"}, alloc)
	testing.expect_value(t, opts_j1.err, Arg_Error.None)
	testing.expect_value(t, opts_j1.threads, 4)

	opts_j2 := parse_args([]string{"-j8", "pat", "file.txt"}, alloc)
	testing.expect_value(t, opts_j2.err, Arg_Error.None)
	testing.expect_value(t, opts_j2.threads, 8)

	opts_j3 := parse_args([]string{"--threads=12", "pat", "file.txt"}, alloc)
	testing.expect_value(t, opts_j3.err, Arg_Error.None)
	testing.expect_value(t, opts_j3.threads, 12)

	opts_bad_j := parse_args([]string{"-j", "0", "pat", "file.txt"}, alloc)
	testing.expect_value(t, opts_bad_j.err, Arg_Error.Missing_Value)

	// 2. SIMD scanners across 16B / 64B chunk boundaries
	pad := strings.repeat("abcdefghij012345", 9, alloc) // 144 bytes
	hay := fmt.tprintf("%sNeEdLeMaN_42%s", pad, pad)
	testing.expect_value(t, fast_index(hay, "NeEdLeMaN_42"), len(pad))
	testing.expect_value(t, fast_index_ci(hay, "needleman_42"), len(pad))
	testing.expect_value(t, fast_index_ci(hay, "needleman"), len(pad))
	testing.expect_value(t, fast_index_byte2(hay, 'N', 'Z'), len(pad))

	nl_blob := strings.repeat("lineA\nlineB\n\nlineC\n", 37, alloc) // 37 * 4 = 148 newlines
	testing.expect_value(t, fast_count_newlines(transmute([]u8)nl_blob), 148)

	// 3. Parallel directory collection & multi-threaded chunk/file search parity
	tmp_dir, dir_err := os.make_directory_temp("", "regenx_par_test_*", alloc)
	testing.expect_value(t, dir_err, nil)
	defer _ = os.remove_all(tmp_dir)

	for d in 0 ..< 4 {
		sub := fmt.tprintf("%s/dir_%d", tmp_dir, d)
		testing.expect_value(t, os.make_directory_all(sub), nil)
		for f in 0 ..< 5 {
			fp := fmt.tprintf("%s/file_%d.log", sub, f)
			content := fmt.tprintf("ok=1\nWARN id=%d_%d status=503\nok=2\n", d, f)
			testing.expect_value(t, os.write_entire_file(fp, content), nil)
		}
	}

	seq_files := make([dynamic]string, alloc)
	par_files := make([dynamic]string, alloc)
	testing.expect_value(t, collect_dir_files(tmp_dir, true, &seq_files, alloc), nil)
	testing.expect_value(t, collect_dir_files_parallel(tmp_dir, true, 4, &par_files, alloc), nil)
	testing.expect_value(t, len(seq_files), 20)
	testing.expect_value(t, len(par_files), 20)
	for i in 0 ..< min(len(seq_files), len(par_files)) {
		testing.expect_value(t, par_files[i], seq_files[i])
	}

	// Build a >350KB multi-chunk buffer and verify parallel chunk search matches single-thread count
	sb := strings.builder_make_len_cap(0, 400 * 1024, alloc)
	expected_hits := 0
	for i in 0 ..< 6000 {
		if i % 97 == 0 {
			fmt.sbprintf(&sb, "2026-12-12 ERROR job=%d status=502 latency=1500ms\n", i)
			expected_hits += 1
		} else {
			fmt.sbprintf(&sb, "2026-12-12 INFO  job=%d status=200 latency=12ms\n", i)
		}
	}
	big_data := sb.buf[:]
	ast_big, err_big := parse(`status=5\d\d`, false, alloc)
	testing.expect_value(t, err_big, Parse_Error.None)
	prog_big := compile(ast_big, alloc)

	count_opts := Options{mode = .Search, count_only = true, line_numbers = true}
	// Redirect stdout counts are printed by search_buffer_auto when count_only, so test via non-printing show_filename=true with 0-match or check return value directly!
	// Even better: test `search_directory_files` / `search_buffer_auto` with redirected temp file or verify match count!
	dev_null, dn_err := os.open("/dev/null", {.Write})
	if dn_err == nil {
		orig_stdout := os.stdout
		os.stdout = dev_null
		got_1t := search_buffer_auto(prog_big, big_data, count_opts, "big.log", false, false, 1)
		got_8t := search_buffer_auto(prog_big, big_data, count_opts, "big.log", false, false, 8)
		line_opts := Options{mode = .Search, line_numbers = true}
		got_lines_8t := search_buffer_auto(prog_big, big_data, line_opts, "big.log", false, false, 8)
		dir_1t := search_directory_files(prog_big, par_files[:], line_opts, false, 1)
		dir_8t := search_directory_files(prog_big, par_files[:], line_opts, false, 8)
		os.stdout = orig_stdout
		os.close(dev_null)

		testing.expect_value(t, got_1t, expected_hits)
		testing.expect_value(t, got_8t, expected_hits)
		testing.expect_value(t, got_lines_8t, expected_hits)
		testing.expect_value(t, dir_1t, 20)
		testing.expect_value(t, dir_8t, 20)
	}
}

@(test)
test_files_with_matches :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alloc := context.temp_allocator

	// 1. Flag parsing (-l, --files-with-matches, clustered, -c/-l last-wins precedence)
	opts_l := parse_args([]string{"-l", "pat", "file.txt"}, alloc)
	testing.expect_value(t, opts_l.err, Arg_Error.None)
	testing.expect_value(t, opts_l.mode, Run_Mode.Search)
	testing.expect_value(t, opts_l.files_with_matches, true)
	testing.expect_value(t, opts_l.count_only, false)

	opts_long := parse_args([]string{"--files-with-matches", "pat", "dir/"}, alloc)
	testing.expect_value(t, opts_long.err, Arg_Error.None)
	testing.expect_value(t, opts_long.files_with_matches, true)

	opts_cl := parse_args([]string{"-cl", "pat", "file.txt"}, alloc)
	testing.expect_value(t, opts_cl.files_with_matches, true)
	testing.expect_value(t, opts_cl.count_only, false)

	opts_lc := parse_args([]string{"-lc", "pat", "file.txt"}, alloc)
	testing.expect_value(t, opts_lc.files_with_matches, false)
	testing.expect_value(t, opts_lc.count_only, true)

	opts_missing := parse_args([]string{"-l"}, alloc)
	testing.expect_value(t, opts_missing.err, Arg_Error.Missing_Value)

	// 2. Output verification across single buffer, stdin, color, invert, parallel chunks, and directories
	tmp_dir, dir_err := os.make_directory_temp("", "regenx_l_test_*", alloc)
	testing.expect_value(t, dir_err, nil)
	defer _ = os.remove_all(tmp_dir)

	cap_path := fmt.tprintf("%s/_stdout_capture.txt", tmp_dir)
	capture_stdout :: proc(cap_path: string, alloc: type_of(context.temp_allocator), fn: proc(data: rawptr) -> int, data: rawptr) -> (int, string) {
		f, ferr := os.open(cap_path, {.Write, .Create, .Trunc})
		if ferr != nil {
			return -1, ""
		}
		orig := os.stdout
		os.stdout = f
		rc := fn(data)
		os.stdout = orig
		os.close(f)
		bytes, rerr := os.read_entire_file(cap_path, alloc)
		if rerr != nil {
			return rc, ""
		}
		return rc, string(bytes)
	}

	ast, perr := parse(`WARN_\d+`, false, alloc)
	testing.expect_value(t, perr, Parse_Error.None)
	prog := compile(ast, alloc)

	ast_lit, lerr := parse(`WARN_1`, false, alloc)
	testing.expect_value(t, lerr, Parse_Error.None)
	prog_lit := compile(ast_lit, alloc)

	sample := transmute([]byte)string("info\nWARN_1 first\nWARN_2 second\nWARN_1 repeat\n")
	l_opts := Options{mode = .Search, files_with_matches = true, line_numbers = true, only_match = true}

	Cap_Ctx :: struct {
		prog:      Program,
		data:      []byte,
		files:     []string,
		opts:      Options,
		filename:  string,
		use_color: bool,
		threads:   int,
		is_dir:    bool,
	}

	run_cap :: proc(raw: rawptr) -> int {
		c := (^Cap_Ctx)(raw)
		if c.is_dir {
			return search_directory_files(c.prog, c.files, c.opts, c.use_color, c.threads)
		}
		return search_buffer_auto(c.prog, c.data, c.opts, c.filename, false, c.use_color, c.threads)
	}

	// Single file (regex VM path) - prints path once, no line numbers or matched text
	ctx1 := Cap_Ctx{prog = prog, data = sample, opts = l_opts, filename = "app.log", threads = 1}
	m1, out1 := capture_stdout(cap_path, alloc, run_cap, &ctx1)
	testing.expect(t, m1 > 0)
	testing.expect_value(t, out1, "app.log\n")

	// Single file (pure literal fast path) + ANSI color
	ctx_col := Cap_Ctx{prog = prog_lit, data = sample, opts = l_opts, filename = "app.log", use_color = true, threads = 1}
	m_col, out_col := capture_stdout(cap_path, alloc, run_cap, &ctx_col)
	testing.expect(t, m_col > 0)
	testing.expect_value(t, out_col, "\x1b[35mapp.log\x1b[0m\n")

	// Stdin ('-') prints <stdin>
	ctx_in := Cap_Ctx{prog = prog, data = sample, opts = l_opts, filename = "-", threads = 1}
	m_in, out_in := capture_stdout(cap_path, alloc, run_cap, &ctx_in)
	testing.expect(t, m_in > 0)
	testing.expect_value(t, out_in, "<stdin>\n")

	// No match prints nothing and returns 0
	no_sample := transmute([]byte)string("all good\nnothing here\n")
	ctx_none := Cap_Ctx{prog = prog, data = no_sample, opts = l_opts, filename = "clean.log", threads = 1}
	m_none, out_none := capture_stdout(cap_path, alloc, run_cap, &ctx_none)
	testing.expect_value(t, m_none, 0)
	testing.expect_value(t, out_none, "")

	// Invert match (-lv) prints file path once when any non-matching line exists
	inv_opts := Options{mode = .Search, files_with_matches = true, invert_match = true}
	ctx_inv := Cap_Ctx{prog = prog, data = no_sample, opts = inv_opts, filename = "clean.log", threads = 1}
	m_inv, out_inv := capture_stdout(cap_path, alloc, run_cap, &ctx_inv)
	testing.expect(t, m_inv > 0)
	testing.expect_value(t, out_inv, "clean.log\n")

	// Multi-chunk (>350KB) parallel single-file search still prints path only once
	sb := strings.builder_make_len_cap(0, 400 * 1024, alloc)
	for i in 0 ..< 6000 {
		if i % 113 == 0 {
			fmt.sbprintf(&sb, "line %d WARN_999 alert\n", i)
		} else {
			fmt.sbprintf(&sb, "line %d INFO normal operation padding text\n", i)
		}
	}
	ctx_big := Cap_Ctx{prog = prog, data = sb.buf[:], opts = l_opts, filename = "huge.log", threads = 8}
	m_big, out_big := capture_stdout(cap_path, alloc, run_cap, &ctx_big)
	testing.expect(t, m_big > 0)
	testing.expect_value(t, out_big, "huge.log\n")

	// Directory search (1-file, 1-thread, and 8-thread deterministic sorted output)
	f_a := fmt.tprintf("%s/a_match.txt", tmp_dir)
	f_b := fmt.tprintf("%s/b_miss.txt", tmp_dir)
	f_c := fmt.tprintf("%s/c_match.txt", tmp_dir)
	f_bin := fmt.tprintf("%s/d_bin.dat", tmp_dir)
	testing.expect_value(t, os.write_entire_file(f_a, "first WARN_10\nsecond WARN_20\n"), nil)
	testing.expect_value(t, os.write_entire_file(f_b, "clean line 1\nclean line 2\n"), nil)
	testing.expect_value(t, os.write_entire_file(f_c, "tail WARN_30\n"), nil)
	testing.expect_value(t, os.write_entire_file(f_bin, []byte{'W', 'A', 'R', 'N', '_', '1', 0, 1}), nil)

	dir_files := []string{f_a, f_b, f_c, f_bin}
	expected_dir_out := fmt.tprintf("%s\n%s\n", f_a, f_c)

	ctx_d1 := Cap_Ctx{prog = prog, files = dir_files, opts = l_opts, threads = 1, is_dir = true}
	md1, out_d1 := capture_stdout(cap_path, alloc, run_cap, &ctx_d1)
	testing.expect_value(t, md1, 2)
	testing.expect_value(t, out_d1, expected_dir_out)

	ctx_d8 := Cap_Ctx{prog = prog, files = dir_files, opts = l_opts, threads = 8, is_dir = true}
	md8, out_d8 := capture_stdout(cap_path, alloc, run_cap, &ctx_d8)
	testing.expect_value(t, md8, 2)
	testing.expect_value(t, out_d8, expected_dir_out)

	ctx_single_dir := Cap_Ctx{prog = prog, files = dir_files[:1], opts = l_opts, threads = 4, is_dir = true}
	mds, out_ds := capture_stdout(cap_path, alloc, run_cap, &ctx_single_dir)
	testing.expect(t, mds > 0)
	testing.expect_value(t, out_ds, fmt.tprintf("%s\n", f_a))
}
