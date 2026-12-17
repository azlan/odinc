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
}
