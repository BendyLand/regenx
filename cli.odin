package regenx

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"

@(private = "file")
MMAP_THRESHOLD :: 64 * 1024

@(private = "file")
PARALLEL_CHUNK_THRESHOLD :: 256 * 1024

@(private = "file")
MIN_CHUNK_BYTES :: 128 * 1024

resolve_thread_count :: proc(opts: Options) -> int {
	if opts.threads > 0 {
		return clamp(opts.threads, 1, 128)
	}
	n := int(posix.sysconf(posix.SC(posix._SC_NPROCESSORS_ONLN)))
	if n <= 0 {
		return 4
	}
	return clamp(n, 1, 32)
}

run_cli :: proc(opts: Options) -> int {
	ast, p_err := parse(opts.pattern, opts.ignore_case, context.temp_allocator)
	if p_err != .None {
		fmt.eprintf("regenx: parse error (%v) in pattern %q\n", p_err, opts.pattern)
		return 2
	}
	prog := compile(ast, context.allocator, ignore_case = opts.ignore_case)
	defer destroy_program(prog, context.allocator)
	use_color := !opts.no_color && os.is_tty(os.stdout)
	num_threads := resolve_thread_count(opts)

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
		if err := collect_dir_files_parallel(opts.filename, !opts.no_recursive, num_threads, &files, context.allocator); err != nil {
			fmt.eprintf("regenx: could not read directory %q\n", opts.filename)
			return 2
		}
		total_matches := search_directory_files(prog, files[:], opts, use_color, num_threads)
		return total_matches > 0 ? 0 : 1
	}

	if is_stdin {
		data, err := os.read_entire_file(os.stdin, context.allocator)
		if err != nil {
			delete(data)
			fmt.eprintln("regenx: could not read from stdin")
			return 2
		}
		defer delete(data)
		match_count := search_buffer_auto(prog, data, opts, opts.filename, false, use_color, num_threads)
		return match_count > 0 ? 0 : 1
	}

	scratch_buf := make([dynamic]u8, 0, 0, context.allocator)
	defer delete(scratch_buf)
	view, ok := open_file_view(opts.filename, &scratch_buf)
	if !ok {
		fmt.eprintf("regenx: could not read file %q\n", opts.filename)
		return 2
	}
	defer close_file_view(&view)

	match_count := search_buffer_auto(prog, view.data, opts, opts.filename, false, use_color, num_threads)
	return match_count > 0 ? 0 : 1
}

is_binary_data :: proc(data: []byte) -> bool {
	check_len := min(len(data), 8192)
	return fast_has_zero_byte(data[:check_len])
}

join_display_path :: proc(dir_path, name: string, allocator := context.allocator) -> string {
	trimmed := strings.trim_right(dir_path, "/")
	if trimmed == "" {
		buf := make([]u8, 1 + len(name), allocator)
		buf[0] = '/'
		copy(buf[1:], name)
		return string(buf)
	}
	buf := make([]u8, len(trimmed) + 1 + len(name), allocator)
	copy(buf[:len(trimmed)], trimmed)
	buf[len(trimmed)] = '/'
	copy(buf[len(trimmed) + 1:], name)
	return string(buf)
}

// --- Zero-Copy `mmap` & Reusable-Buffer File Reader ---

@(private = "file")
File_View :: struct {
	data:      []u8,
	is_mapped: bool,
}

@(private = "file")
with_stack_cstring :: proc(s: string, stack_buf: ^[4096]u8) -> (cstr: cstring, heap_allocated: bool) {
	if len(s) + 1 <= len(stack_buf^) {
		copy(stack_buf^[:len(s)], s)
		stack_buf^[len(s)] = 0
		return cstring(&stack_buf^[0]), false
	}
	return strings.clone_to_cstring(s, runtime.default_allocator()), true
}

@(private = "file")
read_fd_to_eof :: proc(fd: posix.FD, scratch_buf: ^[dynamic]u8) -> ([]u8, bool) {
	total := 0
	for {
		if cap(scratch_buf^) - total < 16384 {
			new_cap := max(32768, max(cap(scratch_buf^) * 2, total + 32768))
			_ = non_zero_resize(scratch_buf, new_cap)
		} else if len(scratch_buf^) < cap(scratch_buf^) {
			_ = non_zero_resize(scratch_buf, cap(scratch_buf^))
		}
		space := len(scratch_buf^) - total
		n := posix.read(fd, raw_data(scratch_buf^[total:]), c.size_t(space))
		if n == 0 {
			return scratch_buf^[:total], true
		}
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return nil, false
		}
		total += int(n)
	}
}

@(private = "file")
open_file_view :: proc(path: string, scratch_buf: ^[dynamic]u8) -> (view: File_View, ok: bool) {
	cpath_buf: [4096]u8
	cpath, heap_cpath := with_stack_cstring(path, &cpath_buf)
	defer if heap_cpath {
		delete(cpath, runtime.default_allocator())
	}

	fd := posix.open(cpath, {.CLOEXEC})
	if fd < 0 {
		return {}, false
	}
	defer posix.close(fd)

	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || posix.S_ISDIR(st.st_mode) {
		return {}, false
	}

	if posix.S_ISREG(st.st_mode) {
		fsize := int(st.st_size)
		if fsize == 0 {
			// Handle virtual 0-size regular files (e.g. /proc/*); normal empty files return 0 in 1 read.
			if len(scratch_buf^) < 4096 {
				_ = non_zero_resize(scratch_buf, 4096)
			}
			n := posix.read(fd, raw_data(scratch_buf^), 4096)
			if n == 0 {
				return File_View{data = nil}, true
			}
			if n < 0 && posix.errno() != .EINTR {
				return {}, false
			}
			got := max(0, int(n))
			rest, rok := read_fd_to_eof_from(fd, scratch_buf, got)
			return File_View{data = rest}, rok
		}

		if fsize >= MMAP_THRESHOLD {
			ptr := posix.mmap(nil, c.size_t(fsize), {.READ}, {.PRIVATE}, fd, 0)
			if ptr != posix.MAP_FAILED {
				return File_View{data = ([^]u8)(ptr)[:fsize], is_mapped = true}, true
			}
		}

		if len(scratch_buf^) < fsize {
			_ = non_zero_resize(scratch_buf, fsize)
		}
		total := 0
		for total < fsize {
			n := posix.read(fd, raw_data(scratch_buf^[total:fsize]), c.size_t(fsize - total))
			if n == 0 {
				break
			}
			if n < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				return {}, false
			}
			total += int(n)
		}
		return File_View{data = scratch_buf^[:total]}, true
	}

	data, rok := read_fd_to_eof(fd, scratch_buf)
	return File_View{data = data}, rok
}

@(private = "file")
read_fd_to_eof_from :: proc(fd: posix.FD, scratch_buf: ^[dynamic]u8, initial: int) -> ([]u8, bool) {
	total := initial
	for {
		if len(scratch_buf^) - total < 16384 {
			new_cap := max(32768, max(len(scratch_buf^) * 2, total + 32768))
			_ = non_zero_resize(scratch_buf, new_cap)
		}
		rem := len(scratch_buf^) - total
		n := posix.read(fd, raw_data(scratch_buf^[total:]), c.size_t(rem))
		if n == 0 {
			return scratch_buf^[:total], true
		}
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return nil, false
		}
		total += int(n)
	}
}

@(private = "file")
close_file_view :: proc(view: ^File_View) {
	if view.is_mapped && len(view.data) > 0 {
		posix.munmap(raw_data(view.data), c.size_t(len(view.data)))
	}
	view^ = {}
}

// --- Fast `readdir` + Parallel Subtree Directory Walker ---

@(private = "file")
Dir_Entry_Item :: struct {
	full_path: string,
	name_off:  int,
	is_dir:    bool,
}

@(private = "file")
read_sorted_dir_entries :: proc(
	dir_path: string,
	recursive: bool,
	items: ^[dynamic]Dir_Entry_Item,
	path_alloc: runtime.Allocator,
) -> os.Error {
	cpath_buf: [4096]u8
	cpath, heap_cpath := with_stack_cstring(dir_path, &cpath_buf)
	defer if heap_cpath {
		delete(cpath, runtime.default_allocator())
	}

	dirp := posix.opendir(cpath)
	if dirp == nil {
		return os.General_Error.Invalid_Dir
	}
	defer posix.closedir(dirp)

	trimmed := strings.trim_right(dir_path, "/")
	name_off := trimmed == "" ? 1 : (len(trimmed) + 1)

	for {
		entry := posix.readdir(dirp)
		if entry == nil {
			break
		}
		name := string(cstring(&entry.d_name[0]))
		if name == "." || name == ".." {
			continue
		}

		is_dir := false
		is_reg := false
		switch entry.d_type {
		case .REG:
			is_reg = true
		case .DIR:
			is_dir = true
		case .LNK:
			full_tmp := join_display_path(dir_path, name, path_alloc)
			fbuf: [4096]u8
			fc, fheap := with_stack_cstring(full_tmp, &fbuf)
			st: posix.stat_t
			if posix.stat(fc, &st) == .OK && posix.S_ISREG(st.st_mode) {
				if fheap do delete(fc, runtime.default_allocator())
				append(items, Dir_Entry_Item{full_path = full_tmp, name_off = name_off, is_dir = false})
				continue
			}
			if fheap do delete(fc, runtime.default_allocator())
			delete(full_tmp, path_alloc)
			continue
		case .UNKNOWN:
			full_tmp := join_display_path(dir_path, name, path_alloc)
			fbuf: [4096]u8
			fc, fheap := with_stack_cstring(full_tmp, &fbuf)
			st: posix.stat_t
			if posix.lstat(fc, &st) == .OK {
				if posix.S_ISDIR(st.st_mode) {
					is_dir = true
				} else if posix.S_ISREG(st.st_mode) {
					is_reg = true
				} else if posix.S_ISLNK(st.st_mode) {
					if posix.stat(fc, &st) == .OK && posix.S_ISREG(st.st_mode) {
						is_reg = true
					}
				}
			}
			if fheap do delete(fc, runtime.default_allocator())
			if is_dir {
				if !recursive || name == ".git" {
					delete(full_tmp, path_alloc)
					continue
				}
				append(items, Dir_Entry_Item{full_path = full_tmp, name_off = name_off, is_dir = true})
			} else if is_reg {
				append(items, Dir_Entry_Item{full_path = full_tmp, name_off = name_off, is_dir = false})
			} else {
				delete(full_tmp, path_alloc)
			}
			continue
		case .FIFO, .CHR, .BLK, .SOCK, .WHT:
			continue
		}

		if is_dir {
			if !recursive || name == ".git" {
				continue
			}
			append(
				items,
				Dir_Entry_Item {
					full_path = join_display_path(dir_path, name, path_alloc),
					name_off  = name_off,
					is_dir    = true,
				},
			)
		} else if is_reg {
			append(
				items,
				Dir_Entry_Item {
					full_path = join_display_path(dir_path, name, path_alloc),
					name_off  = name_off,
					is_dir    = false,
				},
			)
		}
	}

	slice.sort_by(items[:], proc(a, b: Dir_Entry_Item) -> bool {
		return a.full_path[a.name_off:] < b.full_path[b.name_off:]
	})
	return nil
}

collect_dir_files :: proc(
	dir_path: string,
	recursive: bool,
	out_files: ^[dynamic]string,
	allocator := context.allocator,
) -> os.Error {
	items := make([dynamic]Dir_Entry_Item, 0, 32, runtime.default_allocator())
	defer delete(items)

	if err := read_sorted_dir_entries(dir_path, recursive, &items, allocator); err != nil {
		return err
	}

	for item in items {
		if item.is_dir {
			if sub_err := collect_dir_files(item.full_path, recursive, out_files, allocator); sub_err != nil {
				fmt.eprintf("regenx: could not read directory %q\n", item.full_path)
			}
			delete(item.full_path, allocator)
		} else {
			append(out_files, item.full_path)
		}
	}
	return nil
}

@(private = "file")
Subdir_Walk_Job :: struct {
	dir_path: string,
	files:    [dynamic]string,
	failed:   bool,
}

@(private = "file")
Subdir_Walk_Shared :: struct {
	jobs:     []Subdir_Walk_Job,
	next_idx: int,
}

@(private = "file")
subdir_walk_worker :: proc(t: ^thread.Thread) {
	shared := (^Subdir_Walk_Shared)(t.data)
	def_alloc := runtime.default_allocator()
	for {
		idx := sync.atomic_add(&shared.next_idx, 1)
		if idx >= len(shared.jobs) {
			break
		}
		job := &shared.jobs[idx]
		job.files = make([dynamic]string, 0, 64, def_alloc)
		if err := collect_dir_files(job.dir_path, true, &job.files, def_alloc); err != nil {
			job.failed = true
		}
	}
}

collect_dir_files_parallel :: proc(
	dir_path: string,
	recursive: bool,
	num_threads: int,
	out_files: ^[dynamic]string,
	allocator := context.allocator,
) -> os.Error {
	if !recursive || num_threads <= 1 {
		return collect_dir_files(dir_path, recursive, out_files, allocator)
	}

	def_alloc := runtime.default_allocator()
	top_items := make([dynamic]Dir_Entry_Item, 0, 32, def_alloc)
	defer delete(top_items)

	if err := read_sorted_dir_entries(dir_path, true, &top_items, allocator); err != nil {
		return err
	}

	num_subdirs := 0
	for item in top_items {
		if item.is_dir do num_subdirs += 1
	}
	if num_subdirs < 2 {
		for item in top_items {
			if item.is_dir {
				if sub_err := collect_dir_files(item.full_path, true, out_files, allocator); sub_err != nil {
					fmt.eprintf("regenx: could not read directory %q\n", item.full_path)
				}
				delete(item.full_path, allocator)
			} else {
				append(out_files, item.full_path)
			}
		}
		return nil
	}

	jobs := make([]Subdir_Walk_Job, num_subdirs, def_alloc)
	defer delete(jobs, def_alloc)
	j_idx := 0
	for item in top_items {
		if item.is_dir {
			jobs[j_idx] = Subdir_Walk_Job{dir_path = item.full_path}
			j_idx += 1
		}
	}

	shared := Subdir_Walk_Shared{jobs = jobs}
	workers := min(num_threads, num_subdirs)
	threads := make([]^thread.Thread, workers - 1, def_alloc)
	defer delete(threads, def_alloc)

	for w in 0 ..< workers - 1 {
		th := thread.create(subdir_walk_worker)
		th.data = &shared
		threads[w] = th
		thread.start(th)
	}
	fake_main_thread := thread.Thread{data = &shared}
	subdir_walk_worker(&fake_main_thread)

	for th in threads {
		thread.destroy(th)
	}

	// Merge in deterministic sorted order into `out_files`
	total_files := len(top_items) - num_subdirs
	for &job in jobs {
		total_files += len(job.files)
	}
	reserve(out_files, total_files)

	j_idx = 0
	for item in top_items {
		if item.is_dir {
			job := &jobs[j_idx]
			j_idx += 1
			if job.failed {
				fmt.eprintf("regenx: could not read directory %q\n", item.full_path)
			}
			for f in job.files {
				// Re-home string to `allocator` if `allocator` differs from `default_allocator` (e.g. ODIN_DEBUG tracking allocator)
				if allocator.procedure == def_alloc.procedure && allocator.data == def_alloc.data {
					append(out_files, f)
				} else {
					append(out_files, strings.clone(f, allocator))
					delete(f, def_alloc)
				}
			}
			delete(job.files)
			delete(item.full_path, allocator)
		} else {
			append(out_files, item.full_path)
		}
	}
	return nil
}

// --- Parallel Directory File Search (Deterministic Ordered Output) ---

@(private = "file")
File_Slot_Result :: struct {
	output:      []u8,
	matches:     int,
	read_failed: bool,
	done:        bool,
}

@(private = "file")
Dir_Search_Shared :: struct {
	prog:           Program,
	files:          []string,
	opts:           Options,
	use_color:      bool,
	results:        []File_Slot_Result,
	next_file_idx:  int,
	flush_mutex:    sync.Mutex,
	next_flush_idx: int,
}

@(private = "file")
drain_completed_file_slots :: proc(shared: ^Dir_Search_Shared) {
	def_alloc := runtime.default_allocator()
	cur := shared.next_flush_idx
	n := len(shared.results)
	for cur < n {
		if !sync.atomic_load_explicit(&shared.results[cur].done, .Acquire) {
			break
		}
		slot := &shared.results[cur]
		if slot.read_failed {
			fmt.eprintf("regenx: could not read file %q\n", shared.files[cur])
		}
		if len(slot.output) > 0 {
			write_stdout_bytes(slot.output)
			delete(slot.output, def_alloc)
			slot.output = nil
		}
		cur += 1
	}
	sync.atomic_store_explicit(&shared.next_flush_idx, cur, .Relaxed)
}

@(private = "file")
dir_search_worker :: proc(t: ^thread.Thread) {
	shared := (^Dir_Search_Shared)(t.data)
	def_alloc := runtime.default_allocator()

	read_buf := make([dynamic]u8, 0, 65536, def_alloc)
	defer delete(read_buf)

	local_out_cap := (shared.opts.count_only || shared.opts.files_with_matches) ? 256 : 16384
	local_out := strings.builder_make_len_cap(0, local_out_cap, def_alloc)
	defer strings.builder_destroy(&local_out)

	batch := len(shared.files) >= 256 ? 8 : 1
	files_processed := 0
	for {
		base_idx := sync.atomic_add(&shared.next_file_idx, batch)
		if base_idx >= len(shared.files) {
			break
		}
		end_idx := min(base_idx + batch, len(shared.files))
		for idx := base_idx; idx < end_idx; idx += 1 {
			strings.builder_reset(&local_out)
			fpath := shared.files[idx]
			view, ok := open_file_view(fpath, &read_buf)
			if !ok {
				shared.results[idx].read_failed = true
				sync.atomic_store_explicit(&shared.results[idx].done, true, .Release)
				if sync.atomic_load_explicit(&shared.next_flush_idx, .Relaxed) == idx {
					if sync.mutex_try_lock(&shared.flush_mutex) {
						drain_completed_file_slots(shared)
						sync.mutex_unlock(&shared.flush_mutex)
					}
				}
				continue
			}

			matches := 0
			if len(view.data) > 0 && !is_binary_data(view.data) {
				matches = search_chunk(
					shared.prog,
					view.data,
					1,
					shared.opts,
					fpath,
					true,
					shared.use_color,
					&local_out,
					false,
				)
				if shared.opts.files_with_matches && matches > 0 {
					write_file_match_line(&local_out, fpath, shared.use_color)
				} else if shared.opts.count_only && matches > 0 {
					write_count_line(&local_out, fpath, true, shared.use_color, matches)
				}
			}
			close_file_view(&view)

			shared.results[idx].matches = matches

			// Fast direct flush without cloning if `idx` is at the head of the ordered output stream
			flushed_direct := false
			if sync.atomic_load_explicit(&shared.next_flush_idx, .Relaxed) == idx {
				if sync.mutex_try_lock(&shared.flush_mutex) {
					if shared.next_flush_idx == idx {
						if len(local_out.buf) > 0 {
							write_stdout_bytes(local_out.buf[:])
						}
						sync.atomic_store_explicit(&shared.results[idx].done, true, .Release)
						shared.next_flush_idx = idx + 1
						drain_completed_file_slots(shared)
						flushed_direct = true
					}
					sync.mutex_unlock(&shared.flush_mutex)
				}
			}

			if !flushed_direct {
				if len(local_out.buf) > 0 {
					buf_copy := make([]u8, len(local_out.buf), def_alloc)
					copy(buf_copy, local_out.buf[:])
					shared.results[idx].output = buf_copy
				}
				sync.atomic_store_explicit(&shared.results[idx].done, true, .Release)
				if sync.atomic_load_explicit(&shared.next_flush_idx, .Relaxed) == idx {
					if sync.mutex_try_lock(&shared.flush_mutex) {
						drain_completed_file_slots(shared)
						sync.mutex_unlock(&shared.flush_mutex)
					}
				}
			}

			files_processed += 1
			if (files_processed & 31) == 0 {
				free_all(context.temp_allocator)
			}
		}
	}
}

search_directory_files :: proc(
	prog: Program,
	files: []string,
	opts: Options,
	use_color: bool,
	num_threads: int,
) -> int {
	if len(files) == 0 {
		return 0
	}
	if len(files) == 1 {
		scratch_buf := make([dynamic]u8, 0, 0, context.allocator)
		defer delete(scratch_buf)
		view, ok := open_file_view(files[0], &scratch_buf)
		if !ok {
			fmt.eprintf("regenx: could not read file %q\n", files[0])
			return 0
		}
		defer close_file_view(&view)
		if is_binary_data(view.data) {
			return 0
		}
		return search_buffer_auto(prog, view.data, opts, files[0], true, use_color, num_threads)
	}

	if num_threads <= 1 {
		def_alloc := runtime.default_allocator()
		read_buf := make([dynamic]u8, 0, 65536, def_alloc)
		defer delete(read_buf)
		out_buf := strings.builder_make_len_cap(0, 65536, def_alloc)
		defer strings.builder_destroy(&out_buf)

		total_matches := 0
		for f, idx in files {
			view, ok := open_file_view(f, &read_buf)
			if !ok {
				flush_out_builder(&out_buf)
				fmt.eprintf("regenx: could not read file %q\n", f)
				continue
			}
			if len(view.data) > 0 && !is_binary_data(view.data) {
				m := search_chunk(prog, view.data, 1, opts, f, true, use_color, &out_buf, true)
				total_matches += m
				if opts.files_with_matches && m > 0 {
					write_file_match_line(&out_buf, f, use_color)
					if len(out_buf.buf) >= 65536 {
						flush_out_builder(&out_buf)
					}
				} else if opts.count_only && m > 0 {
					write_count_line(&out_buf, f, true, use_color, m)
					if len(out_buf.buf) >= 65536 {
						flush_out_builder(&out_buf)
					}
				}
			}
			close_file_view(&view)
			if (idx & 31) == 31 {
				free_all(context.temp_allocator)
			}
		}
		flush_out_builder(&out_buf)
		return total_matches
	}

	def_alloc := runtime.default_allocator()
	results := make([]File_Slot_Result, len(files), def_alloc)
	defer delete(results, def_alloc)

	shared := Dir_Search_Shared {
		prog      = prog,
		files     = files,
		opts      = opts,
		use_color = use_color,
		results   = results,
	}

	workers := min(num_threads, len(files))
	threads := make([]^thread.Thread, workers - 1, def_alloc)
	defer delete(threads, def_alloc)

	for w in 0 ..< workers - 1 {
		th := thread.create(dir_search_worker)
		th.data = &shared
		threads[w] = th
		thread.start(th)
	}

	fake_main_thread := thread.Thread{data = &shared}
	dir_search_worker(&fake_main_thread)

	for th in threads {
		thread.destroy(th)
	}

	drain_completed_file_slots(&shared)

	total_matches := 0
	for &r in results {
		total_matches += r.matches
	}
	return total_matches
}

// --- Parallel Newline-Aligned Single-Buffer Chunk Search ---

@(private = "file")
Chunk_Worker_Slot :: struct {
	chunk:      []u8,
	line_count: int,
	matches:    int,
	out_buf:    strings.Builder,
}

@(private = "file")
Chunk_Search_Shared :: struct {
	prog:           Program,
	opts:           Options,
	filename:       string,
	show_filename:  bool,
	use_color:      bool,
	need_line_pass: bool,
	found_match:    bool,
	slots:          []Chunk_Worker_Slot,
	barrier:        sync.Barrier,
}

@(private = "file")
chunk_search_worker :: proc(t: ^thread.Thread) {
	shared := (^Chunk_Search_Shared)(t.data)
	w := t.user_index
	slot := &shared.slots[w]

	if shared.need_line_pass {
		if w + 1 < len(shared.slots) {
			slot.line_count = fast_count_newlines(slot.chunk)
		}
		sync.barrier_wait(&shared.barrier)
	}

	if shared.opts.files_with_matches && sync.atomic_load_explicit(&shared.found_match, .Relaxed) {
		return
	}

	base_line := 1
	if shared.need_line_pass {
		for i in 0 ..< w {
			base_line += shared.slots[i].line_count
		}
	}

	if !shared.opts.count_only && !shared.opts.files_with_matches {
		init_cap := clamp(len(slot.chunk) / 32, 4096, 262144)
		slot.out_buf = strings.builder_make_len_cap(0, init_cap, runtime.default_allocator())
	}

	slot.matches = search_chunk(
		shared.prog,
		slot.chunk,
		base_line,
		shared.opts,
		shared.filename,
		shared.show_filename,
		shared.use_color,
		&slot.out_buf,
		false,
	)
	if shared.opts.files_with_matches && slot.matches > 0 {
		sync.atomic_store_explicit(&shared.found_match, true, .Relaxed)
	}
}

search_buffer_auto :: proc(
	prog: Program,
	data: []byte,
	opts: Options,
	filename: string,
	show_filename: bool,
	use_color: bool,
	num_threads: int,
) -> int {
	if num_threads <= 1 || len(data) < PARALLEL_CHUNK_THRESHOLD {
		return search_buffer(prog, data, opts, filename, show_filename, use_color)
	}

	max_workers := min(num_threads, max(1, len(data) / MIN_CHUNK_BYTES))
	if max_workers <= 1 {
		return search_buffer(prog, data, opts, filename, show_filename, use_color)
	}

	def_alloc := runtime.default_allocator()
	raw_chunks := make([][]u8, max_workers, def_alloc)
	defer delete(raw_chunks, def_alloc)

	actual_workers := 0
	start := 0
	for w in 0 ..< max_workers {
		if start >= len(data) {
			break
		}
		end := len(data)
		if w + 1 < max_workers {
			target := max(start, (len(data) * (w + 1)) / max_workers)
			if target < len(data) {
				if nl := fast_index_byte(string(data[target:]), '\n'); nl >= 0 {
					end = target + nl + 1
				}
			}
		}
		if end > start {
			raw_chunks[actual_workers] = data[start:end]
			actual_workers += 1
			start = end
		}
	}

	if actual_workers <= 1 {
		return search_buffer(prog, data, opts, filename, show_filename, use_color)
	}

	slots := make([]Chunk_Worker_Slot, actual_workers, def_alloc)
	defer {
		for &s in slots {
			if !opts.count_only && !opts.files_with_matches {
				strings.builder_destroy(&s.out_buf)
			}
		}
		delete(slots, def_alloc)
	}
	for w in 0 ..< actual_workers {
		slots[w].chunk = raw_chunks[w]
	}

	need_line_pass := opts.line_numbers && !opts.count_only && !opts.files_with_matches
	shared := Chunk_Search_Shared {
		prog           = prog,
		opts           = opts,
		filename       = filename,
		show_filename  = show_filename,
		use_color      = use_color,
		need_line_pass = need_line_pass,
		slots          = slots,
	}
	if need_line_pass {
		sync.barrier_init(&shared.barrier, actual_workers)
	}

	threads := make([]^thread.Thread, actual_workers - 1, def_alloc)
	defer delete(threads, def_alloc)
	for w in 1 ..< actual_workers {
		th := thread.create(chunk_search_worker)
		th.data = &shared
		th.user_index = w
		threads[w - 1] = th
		thread.start(th)
	}

	main_th := thread.Thread {
		data       = &shared,
		user_index = 0,
	}
	chunk_search_worker(&main_th)

	for th in threads {
		thread.destroy(th)
	}

	total_matches := 0
	for &s in slots {
		total_matches += s.matches
	}

	if opts.files_with_matches {
		if total_matches > 0 {
			out_buf := strings.builder_make_len_cap(0, 128, def_alloc)
			defer strings.builder_destroy(&out_buf)
			write_file_match_line(&out_buf, filename, use_color)
			flush_out_builder(&out_buf)
		}
	} else if opts.count_only {
		out_buf := strings.builder_make_len_cap(0, 128, def_alloc)
		defer strings.builder_destroy(&out_buf)
		write_count_line(&out_buf, filename, show_filename, use_color, total_matches)
		flush_out_builder(&out_buf)
	} else {
		for &s in slots {
			if len(s.out_buf.buf) > 0 {
				write_stdout_bytes(s.out_buf.buf[:])
			}
		}
	}
	return total_matches
}

// --- Core Output Formatting & Single-Buffer Search ---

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
write_file_match_line :: proc(
	out_buf: ^strings.Builder,
	filename: string,
	use_color: bool,
) {
	display := filename == "-" ? "<stdin>" : filename
	if use_color {
		strings.write_string(out_buf, "\x1b[35m")
		strings.write_string(out_buf, display)
		strings.write_string(out_buf, "\x1b[0m\n")
	} else {
		strings.write_string(out_buf, display)
		strings.write_byte(out_buf, '\n')
	}
}

@(private = "file")
write_count_line :: proc(
	out_buf: ^strings.Builder,
	filename: string,
	show_filename: bool,
	use_color: bool,
	match_count: int,
) {
	if show_filename {
		if match_count > 0 {
			if use_color {
				strings.write_string(out_buf, "\x1b[35m")
				strings.write_string(out_buf, filename)
				strings.write_string(out_buf, "\x1b[36m:\x1b[0m")
				strings.write_int(out_buf, match_count)
				strings.write_byte(out_buf, '\n')
			} else {
				strings.write_string(out_buf, filename)
				strings.write_byte(out_buf, ':')
				strings.write_int(out_buf, match_count)
				strings.write_byte(out_buf, '\n')
			}
		}
	} else {
		strings.write_int(out_buf, match_count)
		strings.write_byte(out_buf, '\n')
	}
}

@(private = "file")
write_stdout_bytes :: proc(buf: []u8) {
	written := 0
	for written < len(buf) {
		n, err := os.write(os.stdout, buf[written:])
		if err != nil || n <= 0 {
			break
		}
		written += n
	}
}

@(private = "file")
flush_out_builder :: proc(b: ^strings.Builder) {
	if len(b.buf) > 0 {
		write_stdout_bytes(b.buf[:])
		strings.builder_reset(b)
	}
}

search_buffer :: proc(
	prog: Program,
	data: []byte,
	opts: Options,
	filename: string,
	show_filename: bool,
	use_color: bool,
) -> int {
	out_buf := strings.builder_make_len_cap(
		0,
		(opts.count_only || opts.files_with_matches) ? 128 : 65536,
		runtime.default_allocator(),
	)
	defer strings.builder_destroy(&out_buf)

	match_count := search_chunk(prog, data, 1, opts, filename, show_filename, use_color, &out_buf, true)
	if opts.files_with_matches {
		if match_count > 0 {
			write_file_match_line(&out_buf, filename, use_color)
		}
	} else if opts.count_only {
		write_count_line(&out_buf, filename, show_filename, use_color, match_count)
	}
	flush_out_builder(&out_buf)
	return match_count
}

@(private = "file")
emit_matched_line :: #force_inline proc(
	out_buf: ^strings.Builder,
	prog: Program,
	line: string,
	line_num: int,
	caps: [2]int,
	opts: Options,
	filename: string,
	show_filename: bool,
	use_color: bool,
	auto_flush_stdout: bool,
) {
	if opts.count_only || opts.files_with_matches {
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
	if auto_flush_stdout && len(out_buf.buf) >= 65536 {
		flush_out_builder(out_buf)
	}
}

@(private = "file")
search_chunk :: proc(
	prog: Program,
	data: []byte,
	base_line_num: int,
	opts: Options,
	filename: string,
	show_filename: bool,
	use_color: bool,
	out_buf: ^strings.Builder,
	auto_flush_stdout: bool,
) -> int {
	if len(data) == 0 {
		return 0
	}
	match_count := 0
	text := string(data)
	need_caps := !opts.count_only && !opts.files_with_matches && !opts.invert_match && (use_color || opts.only_match)
	need_line_nums := opts.line_numbers && !opts.count_only && !opts.files_with_matches

	jump_is_prefix := prog.jump_is_prefix
	needle := jump_is_prefix ? prog.prefix_lit : prog.req_lit
	needle_ci := jump_is_prefix ? prog.prefix_ci : prog.req_ci
	rare_off := int(jump_is_prefix ? prog.prefix_rare_off : prog.req_rare_off)
	guard_off := int(jump_is_prefix ? prog.prefix_guard_off : prog.req_guard_off)

	can_jump_lines :=
		!opts.invert_match &&
		len(needle) >= 1 &&
		(len(needle) >= 2 || (!needle_ci && ascii_byte_rarity(needle[0], false) >= 160)) &&
		fast_index_byte(needle, '\n') < 0 &&
		fast_index_byte(needle, '\r') < 0

	if can_jump_lines {
		cursor := 0
		min_line_start := 0
		cur_line_num := base_line_num
		counted_up_to := 0
		p_copy := prog

		for cursor <= len(text) {
			rel: int
			if needle_ci {
				rel = fast_index_ci_anchored(text[cursor:], needle, rare_off, guard_off)
			} else if len(needle) == 1 {
				rel = fast_index_byte(text[cursor:], needle[0])
			} else {
				rel = fast_index_anchored(text[cursor:], needle, rare_off, guard_off)
			}
			if rel < 0 {
				break
			}
			hit := cursor + rel

			// Fast post-prefix bitmap guard check BEFORE scanning line boundaries or entering VM
			if jump_is_prefix && p_copy.num_prefix_guards > 0 && !check_prefix_guards(&p_copy, text, hit) {
				cursor = hit + 1
				continue
			}

			prev_nl := fast_last_index_byte(text[min_line_start:hit], '\n')
			line_start := prev_nl >= 0 ? (min_line_start + prev_nl + 1) : min_line_start
			min_line_start = line_start

			after_hit := hit + len(needle)
			raw_end := len(text)
			if nl := fast_index_byte(text[after_hit:], '\n'); nl >= 0 {
				raw_end = after_hit + nl
			}
			line_end := raw_end
			if line_end > line_start && text[line_end - 1] == '\r' {
				line_end -= 1
			}

			// Pure literal bypass: `hit` inside `[line_start:line_end]` already guarantees a match
			if p_copy.is_literal {
				if need_line_nums {
					cur_line_num += fast_count_newlines(data[counted_up_to:line_start])
					counted_up_to = line_start
				}
				match_count += 1
				if opts.files_with_matches {
					return 1
				}
				if !opts.count_only {
					caps := [2]int{hit - line_start, hit - line_start + len(needle)}
					emit_matched_line(
						out_buf,
						prog,
						text[line_start:line_end],
						cur_line_num,
						caps,
						opts,
						filename,
						show_filename,
						use_color,
						auto_flush_stdout,
					)
				}
				cursor = raw_end + 1
				min_line_start = cursor
				continue
			}

			if jump_is_prefix && p_copy.must_start_at_zero && hit != line_start {
				cursor = raw_end + 1
				min_line_start = cursor
				continue
			}

			line := text[line_start:line_end]
			vm_start := (jump_is_prefix && !p_copy.must_start_at_zero) ? (hit - line_start) : 0
			skip_req := !jump_is_prefix

			caps: [2]int
			matched :=
				need_caps ? vm_match(prog, line, captures = caps[:], search_from = vm_start, skip_req_check = skip_req) : vm_match(prog, line, captures = nil, search_from = vm_start, skip_req_check = skip_req)
			if matched {
				if need_line_nums {
					cur_line_num += fast_count_newlines(data[counted_up_to:line_start])
					counted_up_to = line_start
				}
				match_count += 1
				if opts.files_with_matches {
					return 1
				}
				emit_matched_line(
					out_buf,
					prog,
					line,
					cur_line_num,
					caps,
					opts,
					filename,
					show_filename,
					use_color,
					auto_flush_stdout,
				)
			}
			cursor = raw_end + 1
			min_line_start = cursor
		}
	} else {
		line_num := base_line_num - 1
		pos := 0
		for pos < len(text) {
			line_num += 1
			nl := fast_index_byte(text[pos:], '\n')
			raw_end := nl >= 0 ? (pos + nl) : len(text)
			line_end := raw_end
			if line_end > pos && text[line_end - 1] == '\r' {
				line_end -= 1
			}
			line := text[pos:line_end]
			pos = nl >= 0 ? (raw_end + 1) : len(text)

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
			if opts.files_with_matches {
				return 1
			}
			emit_matched_line(
				out_buf,
				prog,
				line,
				line_num,
				caps,
				opts,
				filename,
				show_filename,
				use_color,
				auto_flush_stdout,
			)
		}
	}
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
		   !vm_match(prog, line, captures = caps[:], search_from = next_pos, skip_req_check = true) {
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
		   !vm_match(prog, line, captures = caps[:], search_from = next_pos, skip_req_check = true) {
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
