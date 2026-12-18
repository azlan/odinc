package diag

import "core:fmt"
import "core:strings"

Item :: struct {
	pos: int,
	// Optional explicit location. If file is empty, the driver falls back to
	// mapping pos against the main source file.
	file: string,
	line: int,
	col: int,
	message: string,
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
			append(&list.items, Item{pos = pos, message = strings.clone(format, context.allocator)})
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
				append(&list.items, Item{pos = pos, message = string(buf)})
				return
			}
		}
	}
	append(&list.items, Item{pos = pos, message = fmt.aprintf(format, ..args)})
}

add_message :: proc(list: ^List, pos: int, message: string) {
	append(&list.items, Item{pos = pos, message = message})
}

add_at :: proc(list: ^List, file: string, line, col: int, format: string, args: ..any) {
	file_copy := ""
	if file != "" {
		file_copy = strings.clone(file, context.allocator)
	}
	append(&list.items, Item{
		file = file_copy,
		line = line,
		col = col,
		message = fmt.aprintf(format, ..args),
	})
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
