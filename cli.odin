package regenx

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

run_cli :: proc(opts: Options) -> int {
	ast, p_err := parse(opts.pattern, opts.ignore_case, context.temp_allocator)
	if p_err != .None {
		fmt.eprintf("regenx: parse error (%v) in pattern %q\n", p_err, opts.pattern)
		return 2
	}
	prog := compile(ast, context.temp_allocator)
	use_color := !opts.no_color && os.is_tty(os.stdout)

	is_stdin := opts.filename == "-"
	if is_stdin && os.is_tty(os.stdin) {
		fmt.eprintln("regenx: '-' requires piped or redirected standard input")
		return 2
	}
	if !is_stdin && os.is_directory(opts.filename) {
		files := make([dynamic]string, context.allocator)
		defer {
			for f in files do delete(f)
			delete(files)
		}
		if err := collect_dir_files(opts.filename, !opts.no_recursive, &files, context.allocator); err != nil {
			fmt.eprintf("regenx: could not read directory %q\n", opts.filename)
			return 2
		}
		total_matches := 0
		for f in files {
			data, f_err := os.read_entire_file(f, context.allocator)
			if f_err != nil {
				delete(data)
				fmt.eprintf("regenx: could not read file %q\n", f)
				continue
			}
			if !is_binary_data(data) {
				total_matches += search_buffer(prog, data, opts, f, true, use_color)
			}
			delete(data)
		}
		return total_matches > 0 ? 0 : 1
	}

	data: []byte
	err: os.Error
	if is_stdin {
		data, err = os.read_entire_file(os.stdin, context.allocator)
	} else {
		data, err = os.read_entire_file(opts.filename, context.allocator)
	}
	if err != nil {
		delete(data)
		if is_stdin {
			fmt.eprintln("regenx: could not read from stdin")
		} else {
			fmt.eprintf("regenx: could not read file %q\n", opts.filename)
		}
		return 2
	}
	defer delete(data)

	match_count := search_buffer(prog, data, opts, opts.filename, false, use_color)
	return match_count > 0 ? 0 : 1
}

is_binary_data :: proc(data: []byte) -> bool {
	check_len := min(len(data), 8192)
	for b in data[:check_len] {
		if b == 0 {
			return true
		}
	}
	return false
}

join_display_path :: proc(dir_path, name: string, allocator := context.allocator) -> string {
	trimmed := strings.trim_right(dir_path, "/")
	if trimmed == "" {
		return fmt.aprintf("/%s", name, allocator = allocator)
	}
	return fmt.aprintf("%s/%s", trimmed, name, allocator = allocator)
}

collect_dir_files :: proc(
	dir_path: string,
	recursive: bool,
	out_files: ^[dynamic]string,
	allocator := context.allocator,
) -> os.Error {
	entries, err := os.read_all_directory_by_path(dir_path, allocator)
	defer os.file_info_slice_delete(entries, allocator)
	if err != nil {
		return err
	}

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	for entry in entries {
		if entry.name == "." || entry.name == ".." {
			continue
		}
		ftype := entry.type
		if ftype == .Undetermined {
			if fi, st_err := os.stat_do_not_follow_links(entry.fullpath, allocator); st_err == nil {
				ftype = fi.type
				os.file_info_delete(fi, allocator)
			}
		}
		if ftype == .Directory {
			if !recursive || entry.name == ".git" {
				continue
			}
			sub_path := join_display_path(dir_path, entry.name, allocator)
			if sub_err := collect_dir_files(sub_path, recursive, out_files, allocator); sub_err != nil {
				fmt.eprintf("regenx: could not read directory %q\n", sub_path)
			}
			delete(sub_path, allocator)
		} else if ftype == .Regular || (ftype == .Symlink && os.is_file(entry.fullpath)) {
			append(out_files, join_display_path(dir_path, entry.name, allocator))
		}
	}
	return nil
}

@(private = "file")
Line_Prefix :: struct {
	filename:      string,
	show_filename: bool,
	line_num:      int,
	show_line_num: bool,
	use_color:     bool,
}

@(private = "file")
write_line_prefix :: proc(b: ^strings.Builder, p: Line_Prefix) {
	ANSI_MAGENTA :: "\x1b[35m"
	ANSI_GREEN :: "\x1b[32m"
	ANSI_CYAN :: "\x1b[36m"
	ANSI_RESET :: "\x1b[0m"

	if p.show_filename {
		if p.use_color {
			strings.write_string(b, ANSI_MAGENTA)
			strings.write_string(b, p.filename)
			strings.write_string(b, ANSI_CYAN)
			strings.write_byte(b, ':')
			strings.write_string(b, ANSI_RESET)
		} else {
			strings.write_string(b, p.filename)
			strings.write_byte(b, ':')
		}
	}
	if p.show_line_num {
		if p.use_color {
			strings.write_string(b, ANSI_GREEN)
			strings.write_int(b, p.line_num)
			strings.write_string(b, ANSI_CYAN)
			strings.write_byte(b, ':')
			strings.write_string(b, ANSI_RESET)
		} else {
			strings.write_int(b, p.line_num)
			strings.write_byte(b, ':')
		}
	}
}

@(private = "file")
flush_out_builder :: proc(b: ^strings.Builder) {
	if len(b.buf) > 0 {
		os.write_string(os.stdout, strings.to_string(b^))
		strings.builder_reset(b)
	}
}

@(private = "file")
search_buffer :: proc(
	prog: Program,
	data: []byte,
	opts: Options,
	filename: string,
	show_filename: bool,
	use_color: bool,
) -> int {
	out_buf := strings.builder_make_len_cap(0, 65536, context.allocator)
	defer strings.builder_destroy(&out_buf)

	match_count := 0
	text := string(data)
	need_caps := !opts.count_only && !opts.invert_match && (use_color || opts.only_match)

	emit_matched_line :: proc(
		out_buf: ^strings.Builder,
		prog: Program,
		line: string,
		line_num: int,
		caps: [2]int,
		opts: Options,
		filename: string,
		show_filename: bool,
		use_color: bool,
	) {
		if opts.count_only {
			return
		}
		prefix := Line_Prefix {
			filename      = filename,
			show_filename = show_filename,
			line_num      = line_num,
			show_line_num = opts.line_numbers,
			use_color     = use_color,
		}
		if opts.invert_match || !use_color {
			if opts.only_match && !opts.invert_match {
				write_only_matches(out_buf, prog, line, caps, prefix)
			} else {
				write_line_prefix(out_buf, prefix)
				strings.write_string(out_buf, line)
				strings.write_byte(out_buf, '\n')
			}
		} else {
			write_highlighted_line(out_buf, prog, line, caps, opts.only_match, prefix)
		}
		if len(out_buf.buf) >= 65536 {
			flush_out_builder(out_buf)
		}
	}

	needle := len(prog.req_lit) >= len(prog.prefix_lit) ? prog.req_lit : prog.prefix_lit
	can_jump_lines :=
		!opts.invert_match &&
		len(needle) >= 2 &&
		strings.index_byte(needle, '\n') < 0 &&
		strings.index_byte(needle, '\r') < 0

	if can_jump_lines {
		cursor := 0
		cur_line_num := 1
		counted_up_to := 0
		for cursor <= len(text) {
			rel := strings.index(text[cursor:], needle)
			if rel < 0 {
				break
			}
			hit := cursor + rel
			line_start := hit
			for line_start > 0 && text[line_start - 1] != '\n' {
				line_start -= 1
			}
			raw_end := hit + len(needle)
			if nl := strings.index_byte(text[raw_end:], '\n'); nl >= 0 {
				raw_end += nl
			} else {
				raw_end = len(text)
			}
			line_end := raw_end
			if line_end > line_start && text[line_end - 1] == '\r' {
				line_end -= 1
			}
			line := text[line_start:line_end]

			if opts.line_numbers {
				for i := counted_up_to; i < line_start; i += 1 {
					if text[i] == '\n' {
						cur_line_num += 1
					}
				}
				counted_up_to = line_start
			}

			caps: [2]int
			matched :=
				need_caps ? vm_match(prog, line, captures = caps[:], search_from = 0) : vm_match(prog, line, captures = nil, search_from = 0)
			if matched {
				match_count += 1
				emit_matched_line(
					&out_buf,
					prog,
					line,
					cur_line_num,
					caps,
					opts,
					filename,
					show_filename,
					use_color,
				)
			}
			cursor = raw_end + 1
		}
	} else {
		line_num := 0
		it := text
		for line in strings.split_lines_iterator(&it) {
			line_num += 1
			caps: [2]int
			matched :=
				need_caps ? vm_match(prog, line, captures = caps[:], search_from = 0) : vm_match(prog, line, captures = nil, search_from = 0)
			if opts.invert_match {
				matched = !matched
			}
			if !matched {
				continue
			}
			match_count += 1
			emit_matched_line(
				&out_buf,
				prog,
				line,
				line_num,
				caps,
				opts,
				filename,
				show_filename,
				use_color,
			)
		}
	}
	if opts.count_only {
		if show_filename {
			if match_count > 0 {
				if use_color {
					strings.write_string(&out_buf, "\x1b[35m")
					strings.write_string(&out_buf, filename)
					strings.write_string(&out_buf, "\x1b[36m:\x1b[0m")
					strings.write_int(&out_buf, match_count)
					strings.write_byte(&out_buf, '\n')
				} else {
					strings.write_string(&out_buf, filename)
					strings.write_byte(&out_buf, ':')
					strings.write_int(&out_buf, match_count)
					strings.write_byte(&out_buf, '\n')
				}
			}
		} else {
			strings.write_int(&out_buf, match_count)
			strings.write_byte(&out_buf, '\n')
		}
	}
	flush_out_builder(&out_buf)
	return match_count
}

@(private = "file")
write_only_matches :: proc(
	b: ^strings.Builder,
	prog: Program,
	line: string,
	first_caps: [2]int,
	prefix: Line_Prefix,
) {
	caps := first_caps
	for {
		write_line_prefix(b, prefix)
		strings.write_string(b, line[caps[0]:caps[1]])
		strings.write_byte(b, '\n')
		next_pos := max(caps[1], caps[0] + 1)
		if next_pos > len(line) ||
		   !vm_match(prog, line, captures = caps[:], search_from = next_pos) {
			break
		}
	}
}

@(private = "file")
write_highlighted_line :: proc(
	b: ^strings.Builder,
	prog: Program,
	line: string,
	first_caps: [2]int,
	only_match: bool,
	prefix: Line_Prefix,
) {
	ANSI_RED :: "\x1b[1;31m"
	ANSI_RESET :: "\x1b[0m"

	caps := first_caps
	printed_up_to := 0

	if !only_match {
		write_line_prefix(b, prefix)
	}

	for {
		start, end := caps[0], caps[1]
		if only_match {
			write_line_prefix(b, prefix)
			strings.write_string(b, ANSI_RED)
			strings.write_string(b, line[start:end])
			strings.write_string(b, ANSI_RESET)
			strings.write_byte(b, '\n')
		} else {
			strings.write_string(b, line[printed_up_to:start])
			strings.write_string(b, ANSI_RED)
			strings.write_string(b, line[start:end])
			strings.write_string(b, ANSI_RESET)
			printed_up_to = end
		}

		next_pos := max(end, start + 1)
		if next_pos > len(line) ||
		   !vm_match(prog, line, captures = caps[:], search_from = next_pos) {
			break
		}
	}
	if !only_match {
		strings.write_string(b, line[printed_up_to:])
		strings.write_byte(b, '\n')
	}
}

run :: proc() -> int {
	defer free_all(context.temp_allocator)
	args := parse_args(os.args[1:], context.temp_allocator)
	if args.err != .None {
		fmt.eprintfln("regenx: %s", args.err_msg)
		print_usage()
		return 2
	}
	switch args.mode {
	case .Help:
		print_usage()
		return 0
	case .Search:
		return run_cli(args)
	case .Synth:
		return run_headless_synth(args)
	case .TUI:
		return run_tui(args)
	}
	return 0
}

run_headless_synth :: proc(opts: Options) -> int {
	if len(opts.pos_examples) == 0 {
		fmt.eprintln("regenx: --synth requires at least one -p / --pos example")
		return 2
	}
	results := synthesize(
		opts.pos_examples[:],
		opts.neg_examples[:],
		opts.ignore_case,
		anchored = !opts.unanchored,
		top_k = 5,
		allocator = context.temp_allocator,
	)
	for r, idx in results {
		status := r.valid ? "VALID" : "PARTIAL"
		fmt.printf(
			"%d. [%s] +%d/%d -%d (mdl=%d)  %s\n",
			idx + 1,
			status,
			r.pos_hits,
			len(opts.pos_examples),
			r.neg_hits,
			r.mdl_score,
			r.pattern,
		)
	}
	return len(results) > 0 && results[0].valid ? 0 : 1
}
