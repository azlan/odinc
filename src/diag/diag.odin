package diag

import "base:runtime"
import "core:fmt"
import "core:strings"

// append_fast is append() without the runtime call on the common path (see
// parser.append_fast).
@(private)
append_fast :: #force_inline proc(arr: ^[dynamic]$T, v: T) #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(arr)
	if raw.len < raw.cap {
		data := transmute([^]T)raw.data
		data[raw.len] = v
		raw.len += 1
	} else {
		append(arr, v)
	}
}

Severity :: enum {
	Error,
	Warning,
}

Item :: struct {
	pos: int,
	// Optional second source position, rendered by the driver as a follow-up
	// "\tat file(line:col)" line (note diagnostics like redeclarations).
	note_pos: int,
	// Optional explicit location. If file is empty, the driver falls back to
	// mapping pos against the main source file.
	file: string,
	line: int,
	col: int,
	message: string,
	// Zero value is Error: existing diagnostics are errors unless marked.
	severity: Severity,
}

List :: struct {
	items: [dynamic]Item,
}

add :: proc(list: ^List, pos: int, format: string, args: ..any) {
	// Fast paths for the common message shapes: formatting machinery costs
	// thousands of instructions per call and most diagnostics are a literal
	// or a single string argument.
	if len(args) == 0 {
		if strings.index_byte(format, '%') < 0 {
			append_fast(&list.items, Item{pos = pos, message = strings.clone(format, context.allocator)})
			return
		}
	} else if len(args) == 1 {
		if s, ok := args[0].(string); ok {
			verb := strings.index(format, "%s")
			if verb >= 0 && strings.index_byte(format[verb + 2:], '%') < 0 {
				prefix := format[:verb]
				suffix := format[verb + 2:]
				buf := make([]u8, len(prefix) + len(s) + len(suffix), context.allocator)
				copy(buf, prefix)
				copy(buf[len(prefix):], s)
				copy(buf[len(prefix) + len(s):], suffix)
				append_fast(&list.items, Item{pos = pos, message = string(buf)})
				return
			}
		}
	}
	append_fast(&list.items, Item{pos = pos, message = fmt.aprintf(format, ..args)})
}

add_message :: proc(list: ^List, pos: int, message: string) {
	append_fast(&list.items, Item{pos = pos, message = message})
}

// add_note is add() with a second source position, rendered by the driver as a
// follow-up "\tat file(line:col)" line.
add_note :: proc(list: ^List, pos, note_pos: int, format: string, args: ..any) {
	add(list, pos, format, ..args)
	if len(list.items) > 0 {
		list.items[len(list.items) - 1].note_pos = note_pos
	}
}

add_at :: proc(list: ^List, file: string, line, col: int, format: string, args: ..any) {
	file_copy := ""
	if file != "" {
		file_copy = strings.clone(file, context.allocator)
	}
	append_fast(&list.items, Item{
		file = file_copy,
		line = line,
		col = col,
		message = fmt.aprintf(format, ..args),
	})
}

// add_warning marks its diagnostic as a warning: the driver prints it but it
// does not fail the compilation.
add_warning :: proc(list: ^List, pos: int, format: string, args: ..any) {
	add(list, pos, format, ..args)
	if len(list.items) > 0 {
		list.items[len(list.items) - 1].severity = .Warning
	}
}

add_warning_at :: proc(list: ^List, file: string, line, col: int, format: string, args: ..any) {
	add_at(list, file, line, col, format, ..args)
	if len(list.items) > 0 {
		list.items[len(list.items) - 1].severity = .Warning
	}
}

destroy :: proc(list: ^List) {
	for item in list.items {
		delete(item.message)
		if item.file != "" {
			delete(item.file)
		}
	}
	delete(list.items)
	// Reset the header: the allocation is freed, and callers reuse the list
	// (the check retry destroys and re-fills the same List). Leaving the old
	// length behind would keep stale diagnostics visible and make the next
	// append write through a dangling pointer.
	list^ = {}
}
