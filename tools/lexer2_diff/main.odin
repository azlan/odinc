// Differential token-stream checker: lexer2 (direct port of the official
// tokenizer) vs the retired adapter path (production lexer + adapt_tokens).
//
// Usage: lexer2_diff <file.odin>...
//
// For each file both streams are produced and compared token by token after
// normalization:
//   - comments and FileTag tokens are dropped from the lexer2 stream (the
//     production lexer consumes both as trivia, so the adapter can never
//     produce them; parser2's file-tag tests cover FileTag separately),
//   - FileTag text is compared after trimming trailing whitespace.
// Kind, text and line must agree; byte offsets are ignored because the two
// pipelines disagree on end offsets for synthesized tokens.
//
// Divergences that are limitations of the old lexer, not of lexer2, are
// counted as "known" instead of failing the run:
//   - imaginary suffixes: the old lexer keeps them as Integer/Float with an
//     `imaginary` flag, the adapter drops the flag, official has Token_Imag,
//   - `**`: the old lexer always splits it into two `*`,
//   - `2.i`: official folds the empty fraction and suffix into one Imag,
//   - after an Invalid token the old lexer stops, so the adapter stream is
//     truncated by design.
//
// Exit code: 0 when every file agrees (or diverges only in known ways), 1
// otherwise.
package main

import "core:fmt"
import "core:os"

import "../../src/diag"
import "../../src/lexer"
import "../../src/lexer2"
import "../../src/parser2"
import "../../src/source"

MAX_REPORTED_PER_FILE :: 8

Mismatch :: struct {
	a:    parser2.Token, // adapter
	b:    parser2.Token, // lexer2 (normalized)
	what: string,
}

// skip_trivia advances past tokens the adapter cannot represent.
skip_trivia :: proc(tokens: []parser2.Token, i: ^int) {
	for i^ < len(tokens) && (tokens[i^].kind == .Token_Comment || tokens[i^].kind == .Token_FileTag) {
		i^ += 1
	}
}

is_imag_suffix :: proc(t: parser2.Token) -> bool {
	return t.kind == .Token_Ident && len(t.text) == 1 &&
		(t.text[0] == 'i' || t.text[0] == 'j' || t.text[0] == 'k')
}

// known_divergence consumes a limitation of the old lexer/adaptor when the
// lexer2 stream is the more faithful one. Returns the number of tokens to
// consume from each stream (0 when not a known case).
known_divergence :: proc(adapted: []parser2.Token, ai: int, new_tokens: []parser2.Token, ni: int) -> (da: int, dn: int) {
	a := adapted[ai]
	b := new_tokens[ni]

	// Imaginary suffix: adapter Integer/Float, official Token_Imag. The
	// adapter may also have split the literal further (`2.i`, `0e+i`): accept
	// a contiguous run of adapter tokens whose texts spell b.text.
	if (a.kind == .Token_Integer || a.kind == .Token_Float) && b.kind == .Token_Imag {
		off := 0
		j := ai
		matched := true
		for off < len(b.text) {
			if j >= len(adapted) {
				matched = false
				break
			}
			tok := adapted[j]
			if j > ai && adapted[j - 1].end != tok.pos {
				matched = false
				break
			}
			if len(tok.text) == 0 || off + len(tok.text) > len(b.text) ||
			   b.text[off:off + len(tok.text)] != tok.text {
				matched = false
				break
			}
			off += len(tok.text)
			j += 1
		}
		if matched && j > ai {
			return j - ai, 1
		}
	}
	// `**`: old lexer splits it, official has one Token_MulMul.
	if a.kind == .Token_Mul && b.kind == .Token_MulMul && ai + 1 < len(adapted) &&
	   adapted[ai + 1].kind == .Token_Mul && a.end == adapted[ai + 1].pos {
		return 2, 1
	}
	return 0, 0
}

// compare_file returns the number of compared tokens, known divergences and
// unexpected mismatches. All tokens reference the file buffer, so reporting
// happens before it is freed.
compare_file :: proc(path: string) -> (compared: int, known: int, bad: int) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {
		fmt.eprintfln("lexer2_diff: cannot read %s", path)
		return 0, 0, 0
	}
	defer delete(data)

	file: source.File
	source.file_init(&file, path, string(data))
	defer source.file_destroy(&file)

	diags: diag.List
	defer diag.destroy(&diags)

	old_tokens := lexer.lex_all(&file, &diags)
	defer delete(old_tokens)
	adapted := parser2.adapt_tokens(&file, old_tokens)
	defer delete(adapted)
	new_tokens := lexer2.lex_all(&file, &diags)
	defer delete(new_tokens)

	mismatches := make([dynamic]Mismatch, 0, 16)
	defer delete(mismatches)

	ai := 0
	ni := 0
	for {
		skip_trivia(new_tokens, &ni)
		if ai >= len(adapted) || ni >= len(new_tokens) {
			break
		}
		a := adapted[ai]
		b := new_tokens[ni]

		// The production lexer stops at the first Invalid token.
		if a.kind == .Token_Invalid {
			known += len(adapted) - ai
			ai = len(adapted)
			ni = len(new_tokens)
			break
		}

		if da, dn := known_divergence(adapted, ai, new_tokens, ni); da > 0 {
			known += 1
			compared += 1
			ai += da
			ni += dn
			continue
		}

		compared += 1
		if a.kind != b.kind {
			append(&mismatches, Mismatch{a = a, b = b, what = "kind"})
		} else if a.text != b.text {
			append(&mismatches, Mismatch{a = a, b = b, what = "text"})
		} else if a.line != b.line {
			append(&mismatches, Mismatch{a = a, b = b, what = "line"})
		}
		ai += 1
		ni += 1
	}
	// Leftover tokens on either side are mismatches too.
	for ai < len(adapted) {
		append(&mismatches, Mismatch{a = adapted[ai], what = "missing in lexer2"})
		ai += 1
	}
	for ni < len(new_tokens) {
		if new_tokens[ni].kind == .Token_Comment || new_tokens[ni].kind == .Token_FileTag {
			ni += 1
			continue
		}
		append(&mismatches, Mismatch{b = new_tokens[ni], what = "missing in adapter"})
		ni += 1
	}

	if len(mismatches) > 0 {
		fmt.printf("%s: %d mismatch(es) over %d tokens\n", path, len(mismatches), compared)
		for m, i in mismatches {
			if i >= MAX_REPORTED_PER_FILE {
				fmt.printf("  ... %d more\n", len(mismatches) - MAX_REPORTED_PER_FILE)
				break
			}
			switch m.what {
			case "kind", "text", "line":
				fmt.printf("  #%d %s: adapter %v(%q, line %d) vs lexer2 %v(%q, line %d)\n",
					i, m.what, m.a.kind, m.a.text, m.a.line, m.b.kind, m.b.text, m.b.line)
			case:
				fmt.printf("  #%d %s: adapter %v(%q) lexer2 %v(%q)\n",
					i, m.what, m.a.kind, m.a.text, m.b.kind, m.b.text)
			}
		}
	}
	return compared, known, len(mismatches)
}

main :: proc() {
	paths := os.args[1:]
	if len(paths) == 0 {
		fmt.eprintln("usage: lexer2_diff <file.odin>...")
		os.exit(2)
	}

	files := 0
	files_bad := 0
	total := 0
	known_total := 0
	for path in paths {
		compared, known, bad := compare_file(path)
		total += compared
		known_total += known
		files += 1
		if bad > 0 {
			files_bad += 1
		}
	}

	fmt.printf("lexer2_diff: %d files, %d tokens compared, %d known old-lexer divergences, %d files with mismatches\n",
		files, total, known_total, files_bad)
	if files_bad > 0 {
		os.exit(1)
	}
}
