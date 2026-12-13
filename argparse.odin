package regenx

import "core:fmt"
import "core:strings"

Arg_Error :: enum {
	None,
	Unknown_Flag,
	Missing_Value,
	Too_Many_Args,
}

Run_Mode :: enum {
	Search,
	TUI,
	Synth,
	Help,
}

Options :: struct {
	mode:         Run_Mode,
	err:          Arg_Error,
	err_msg:      string,
	pattern:      string,
	filename:     string,
	ignore_case:  bool,
	invert_match: bool,
	line_numbers:       bool,
	count_only:         bool,
	files_with_matches: bool,
	only_match:         bool,
	no_color:     bool,
	no_recursive: bool,
	unanchored:   bool,
	threads:      int,
	pos_examples: [dynamic]string,
	neg_examples: [dynamic]string,
	positional:   [dynamic]string,
}

parse_args :: proc(args: []string, allocator := context.allocator) -> (opts: Options) {
	opts.pos_examples = make([dynamic]string, allocator)
	opts.neg_examples = make([dynamic]string, allocator)
	opts.positional = make([dynamic]string, allocator)
	fail :: proc(opts: ^Options, err: Arg_Error, msg: string) -> Options {
		opts.err = err
		opts.err_msg = msg
		return opts^
	}
	explicit_tui := false
	end_of_flags := false
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if end_of_flags || len(arg) < 2 || arg[0] != '-' {
			append(&opts.positional, arg)
			continue
		}
		if arg == "--" {
			end_of_flags = true
			continue
		}
		// Long flags (--flag or --flag=value)
		if strings.has_prefix(arg, "--") {
			name := arg[2:]
			val := ""
			has_eq := false
			if eq := strings.index_byte(name, '='); eq != -1 {
				val = name[eq + 1:]
				name = name[:eq]
				has_eq = true
			}
			switch name {
			case "help":
				opts.mode = .Help
			case "tui", "synth", "interactive":
				explicit_tui = true
			case "ignore-case":
				opts.ignore_case = true
			case "invert-match":
				opts.invert_match = true
			case "line-number":
				opts.line_numbers = true
			case "count":
				opts.count_only = true
				opts.files_with_matches = false
			case "files-with-matches":
				opts.files_with_matches = true
				opts.count_only = false
			case "only-matching":
				opts.only_match = true
			case "no-color":
				opts.no_color = true
			case "no-recursive", "no-recurse":
				opts.no_recursive = true
			case "threads":
				if !has_eq {
					i += 1
					if i >= len(args) do return fail(&opts, .Missing_Value, "--threads requires a positive integer")
					val = args[i]
				}
				n, ok := parse_positive_int(val)
				if !ok do return fail(&opts, .Missing_Value, "--threads requires a positive integer")
				opts.threads = n
			case "unanchored":
				opts.unanchored = true
			case "pos":
				if !has_eq {
					i += 1
					if i >= len(args) do return fail(&opts, .Missing_Value, "--pos requires an argument")
					val = args[i]
				}
				append(&opts.pos_examples, val)
			case "neg":
				if !has_eq {
					i += 1
					if i >= len(args) do return fail(&opts, .Missing_Value, "--neg requires an argument")
					val = args[i]
				}
				append(&opts.neg_examples, val)
			case:
				return fail(&opts, .Unknown_Flag, fmt.tprintf("unknown flag: --%s", name))
			}
			continue
		}
		// Clustered short flags (-ivn or -p value)
		for j := 1; j < len(arg); j += 1 {
			switch arg[j] {
			case 'h':
				opts.mode = .Help
			case 't':
				explicit_tui = true
			case 'i':
				opts.ignore_case = true
			case 'v':
				opts.invert_match = true
			case 'n':
				opts.line_numbers = true
			case 'c':
				opts.count_only = true
				opts.files_with_matches = false
			case 'l':
				opts.files_with_matches = true
				opts.count_only = false
			case 'o':
				opts.only_match = true
			case 'u':
				opts.unanchored = true
			case 'j':
				raw_val := ""
				if j + 1 < len(arg) {
					raw_val = arg[j + 1:]
				} else {
					i += 1
					if i >= len(args) do return fail(&opts, .Missing_Value, "-j requires a positive integer")
					raw_val = args[i]
				}
				n, ok := parse_positive_int(raw_val)
				if !ok do return fail(&opts, .Missing_Value, "-j requires a positive integer")
				opts.threads = n
				j = len(arg)
			case 'p':
				if j + 1 < len(arg) {
					append(&opts.pos_examples, arg[j + 1:])
				}
				else {
					i += 1
					if i >= len(args) do return fail(&opts, .Missing_Value, "-p requires an argument")
					append(&opts.pos_examples, args[i])
				}
				j = len(arg)
			case 'x':
				if j + 1 < len(arg) {
					append(&opts.neg_examples, arg[j + 1:])
				}
				else {
					i += 1
					if i >= len(args) do return fail(&opts, .Missing_Value, "-x requires an argument")
					append(&opts.neg_examples, args[i])
				}
				j = len(arg)
			case:
				return fail(&opts, .Unknown_Flag, fmt.tprintf("unknown flag: -%c", arg[j]))
			}
		}
	}
	if opts.mode == .Help {
		return opts
	}
	has_search_flags :=
		opts.ignore_case ||
		opts.invert_match ||
		opts.line_numbers ||
		opts.count_only ||
		opts.files_with_matches ||
		opts.only_match ||
		opts.no_color ||
		opts.no_recursive ||
		opts.threads > 0 ||
		opts.unanchored ||
		end_of_flags

	// Resolve final Run_Mode, pattern, and filename
	if explicit_tui || len(opts.pos_examples) > 0 || len(opts.neg_examples) > 0 {
		if len(opts.positional) > 1 {
			return fail(&opts, .Too_Many_Args, "expected at most 1 probe path argument")
		}
		if len(opts.positional) == 1 {
			opts.filename = opts.positional[0]
		}
		opts.mode = explicit_tui ? .TUI : .Synth
	} else if len(opts.positional) == 0 {
		if has_search_flags {
			return fail(
				&opts,
				.Missing_Value,
				"missing search pattern and target path (pass a file, directory, or '-' for stdin)",
			)
		}
		opts.mode = .Help
	} else if len(opts.positional) == 1 {
		if opts.positional[0] == "-" {
			return fail(
				&opts,
				.Missing_Value,
				"missing search pattern before '-' (usage: regenx [flags] <pattern> -)",
			)
		}
		return fail(
			&opts,
			.Missing_Value,
			"missing target path (pass a file, directory, or '-' for stdin)",
		)
	} else {
		if len(opts.positional) > 2 {
			return fail(&opts, .Too_Many_Args, "expected at most 1 target path argument")
		}
		opts.mode = .Search
		opts.pattern = opts.positional[0]
		opts.filename = opts.positional[1]
	}
	return opts
}

@(private = "file")
parse_positive_int :: proc(s: string) -> (int, bool) {
	if len(s) == 0 {
		return 0, false
	}
	val := 0
	for i in 0 ..< len(s) {
		b := s[i]
		if b < '0' || b > '9' {
			return 0, false
		}
		val = val * 10 + int(b - '0')
		if val > 1024 {
			val = 1024
		}
	}
	return val, val > 0
}
