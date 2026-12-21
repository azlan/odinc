// Comment-insensitive source identity.
//
// A file's *code identity* is the hash of its token stream (every non-comment
// token's kind and text, no positions). The official tokenizer drops comments
// and represents significant line breaks as semicolon tokens, so two texts
// with the same identity parse to the same AST: they differ at most in
// comments and in whitespace the parser never sees. Any real edit changes it.
//
// Used by the persistent caches to keep an entry reachable across a comment
// edit (docs/emit_replay.md, docs/session_persist.md).

package driver

import "core:os"
import "../diag"
import "../lexer2"
import "../packages"
import src "../source"

// code_identity_tokens mixes a token stream into fp: kind and text of every
// token except comments and the EOF marker.
code_identity_tokens :: proc(fp: ^packages.Fingerprint, tokens: []lexer2.Token) {
	for t in tokens {
		if t.kind == .Token_Comment || t.kind == .Token_EOF {
			continue
		}
		kind: [1]u8
		kind[0] = u8(t.kind)
		packages.fingerprint_add_bytes(fp, kind[:])
		packages.fingerprint_add_string(fp, t.text)
	}
}

// code_identity_text tokenizes one source text. ok=false on a lexer error
// (the caller must then treat the identity as unknown, never as a match).
code_identity_text :: proc(text: string) -> (fp: packages.Fingerprint, ok: bool) {
	file_src: src.File
	src.file_init(&file_src, "", text)
	defer src.file_destroy(&file_src)
	diags: diag.List
	defer diag.destroy(&diags)
	tokens := lexer2.lex_all(&file_src, &diags)
	defer delete(tokens)
	if len(diags.items) != 0 {
		return {}, false
	}
	fp = packages.fingerprint_new()
	code_identity_tokens(&fp, tokens)
	return fp, true
}

// code_identity_file reads and tokenizes one file from disk.
code_identity_file :: proc(path: string) -> (fp: packages.Fingerprint, ok: bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return {}, false
	}
	defer delete(data)
	return code_identity_text(string(data))
}
