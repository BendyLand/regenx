package regenx

import "core:fmt"

print_usage :: proc() {
	fmt.println(
		`Usage:
  regenx [flags] <pattern> <path|->      Search file, directory, or stdin for pattern
  regenx [-t | --tui] [<path>|-]         Launch interactive synthesizer TUI
  regenx -p <str> [-x <str>]             Synthesize regex from examples

Search Flags:
  -i, --ignore-case         Case-insensitive matching
  -v, --invert-match        Select non-matching lines
  -n, --line-number         Prefix output lines with line numbers
  -c, --count               Print only a count of matching lines
  -l, --files-with-matches  Print only the paths of files with matches
  -o, --only-matching       Print only the matched parts of a line
  -j, --threads <num>       Number of search worker threads (default: auto)
      --no-recursive        Do not descend into nested directories
      --no-color            Disable ANSI color highlighting

Synthesizer Flags:
  -t, --tui, --synth        Force interactive TUI mode
  -p, --pos <str>           Positive example to match (repeatable)
  -x, --neg <str>           Negative example to reject (repeatable)
  -u, --unanchored          Synthesize unanchored substring patterns

General:
  -                         Read target text from standard input (stdin)
  -h, --help                Show this help message and exit
  --                        End of command flags`,
	)
}
