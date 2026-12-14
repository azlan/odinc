package diag

import "core:fmt"

Item :: struct {
	pos: int,
	message: string,
}

List :: struct {
	items: [dynamic]Item,
}

add :: proc(list: ^List, pos: int, format: string, args: ..any) {
	append(&list.items, Item{pos = pos, message = fmt.aprintf(format, ..args)})
}

destroy :: proc(list: ^List) {
	for item in list.items {
		delete(item.message)
	}
	delete(list.items)
}
