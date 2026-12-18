// lex2_dump: print the lexer2 token stream for files, one token per line.
//
// Usage: lex2_dump <file.odin>...
//
// Used to diff the token stream before/after a lexer change: kind, byte span,
// line and exact text must be identical, not just the token count.
package main

import "core:fmt"
import "core:os"

import "../../src/diag"
import "../../src/lexer2"
import "../../src/source"

main :: proc() {
	for path in os.args[1:] {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil {
			fmt.eprintfln("lex2_dump: cannot read %s", path)
			os.exit(1)
		}
		file: source.File
		source.file_init(&file, path, string(data))
		diags: diag.List
		tokens := lexer2.lex_all(&file, &diags)
		fmt.printf("# %s: %d tokens, %d diags\n", path, len(tokens), len(diags.items))
		for i in 0 ..< len(diags.items) {
			fmt.printf("# diag: %s\n", diags.items[i].message)
		}
		for tok in tokens {
			fmt.printf("%d %d %d %d %s\n", u8(tok.kind), tok.pos, tok.end, tok.line, tok.text)
		}
		delete(tokens)
		diag.destroy(&diags)
		source.file_destroy(&file)
		delete(data)
	}
}
