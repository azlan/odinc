package main

import "core:fmt"
import "core:mem"

Node :: struct {
	value: int,
	left:  ^Node,
	right: ^Node,
}

BST :: struct {
	root: ^Node,
}

new_node :: proc(v: int) -> ^Node {
	n := new(Node)
	n.value = v
	n.left = nil
	n.right = nil
	return n
}

insert_node :: proc(n: ^Node, v: int) -> ^Node {
	if n == nil {
		return new_node(v)
	}

	if v < n.value {
		n.left = insert_node(n.left, v)
	} else if v > n.value {
		n.right = insert_node(n.right, v)
	}

	return n
}

insert :: proc(tree: ^BST, v: int) {
	tree.root = insert_node(tree.root, v)
}

search_node :: proc(n: ^Node, v: int) -> bool {
	if n == nil {
		return false
	}
	if v == n.value {
		return true
	}
	if v < n.value {
		return search_node(n.left, v)
	}
	return search_node(n.right, v)
}

search :: proc(tree: BST, v: int) -> bool {
	return search_node(tree.root, v)
}

min_node :: proc(n: ^Node) -> ^Node {
	cur := n
	for cur.left != nil {
		cur = cur.left
	}
	return cur
}

delete_node :: proc(n: ^Node, v: int) -> ^Node {
	if n == nil {
		return nil
	}

	if v < n.value {
		n.left = delete_node(n.left, v)
	} else if v > n.value {
		n.right = delete_node(n.right, v)
	} else {
		// found node

		// no child
		if n.left == nil && n.right == nil {
			free(n)
			return nil
		}

		// one child
		if n.left == nil {
			temp := n.right
			free(n)
			return temp
		}
		if n.right == nil {
			temp := n.left
			free(n)
			return temp
		}

		// two children
		successor := min_node(n.right)
		n.value = successor.value
		n.right = delete_node(n.right, successor.value)
	}

	return n
}

delete :: proc(tree: ^BST, v: int) {
	tree.root = delete_node(tree.root, v)
}

inorder :: proc(n: ^Node) {
	if n == nil {
		return
	}
	inorder(n.left)
	fmt.print("{} ", n.value)
	inorder(n.right)
}

print :: proc(tree: BST) {
	inorder(tree.root)
	fmt.println()
}

main :: proc() {
	// 1. Setup the tracking allocator
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	tree := BST{}

	insert(&tree, 5)
	insert(&tree, 2)
	insert(&tree, 8)
	insert(&tree, 1)
	insert(&tree, 3)

	fmt.print("Inorder: ")
	print(tree)

	fmt.println("Search 3:", search(tree, 3))
	fmt.println("Search 9:", search(tree, 9))

	delete(&tree, 2)

	fmt.print("After delete 2: ")
	print(tree)

	// 3. Check for leaks at the end
	if len(track.allocation_map) > 0 {
		fmt.printf("=== %v allocations not freed: ===\n", len(track.allocation_map))
		for _, entry in track.allocation_map {
			fmt.printf("- %v bytes @ %v\n", entry.size, entry.location)
		}
	}
	if len(track.bad_free_array) > 0 {
		fmt.printf("=== %v bad frees: ===\n", len(track.bad_free_array))
		for entry in track.bad_free_array {
			fmt.printf("- %v @ %v\n", entry.memory, entry.location)
		}
	}

	mem.tracking_allocator_destroy(&track)
}
