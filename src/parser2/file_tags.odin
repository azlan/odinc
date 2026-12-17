// EXPERIMENTAL: port of the official parser's `#+` file tag handling
// (parser.cpp parse_file_tag and friends).
//
// The official compiler evaluates file tags against the global build context
// (target OS/arch, flags, feature set). This port keeps a *small* model of that
// context so the tag grammar and its diagnostics can be reproduced without the
// rest of the compiler. The model lives on the Parser (see `build_ctx`).
package parser2

// Target OS/arch names match the reference compiler's target tables
// (build_settings.cpp target_os_names/target_arch_names).
Target_OS :: enum u8 {
	Invalid,
	Windows,
	Darwin,
	Linux,
	FreeBSD,
	OpenBSD,
	NetBSD,
	Wasi,
	JS,
	Orca,
	UEFI,
	Freestanding,
}

Target_Arch :: enum u8 {
	Invalid,
	AMD64,
	I386,
	ARM32,
	ARM64,
	Wasm32,
	Wasm64P32,
	RISCV64,
}

// Subtarget names match the reference compiler (build_settings.cpp
// subtarget_strings). Invalid is not a real subtarget; it only marks an
// unrecognized name.
Subtarget :: enum u8 {
	Default,
	iPhone,
	iPhoneSimulator,
	Android,
	Playdate,
	Invalid,
}

subtarget_from_string :: proc(s: string) -> Subtarget {
	ST :: Subtarget
	if tag_eq_ignore_case(s, "generic") || tag_eq_ignore_case(s, "default") { return ST.Default }
	if tag_eq_ignore_case(s, "iphone") { return ST.iPhone }
	if tag_eq_ignore_case(s, "iphonesimulator") { return ST.iPhoneSimulator }
	if tag_eq_ignore_case(s, "android") { return ST.Android }
	if tag_eq_ignore_case(s, "playdate") { return ST.Playdate }
	return .Invalid
}

tag_eq_ignore_case :: proc(a: string, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 'a' - 'A'
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 'a' - 'A'
		}
		if ca != cb {
			return false
		}
	}
	return true
}

target_os_from_string :: proc(s: string, subtarget: ^Subtarget = nil, subtarget_str: ^string = nil) -> Target_OS {
	os_name := s
	sub := ""
	if idx := index_of(s, ':'); idx >= 0 {
		os_name = s[:idx]
		sub = s[idx + 1:]
	}

	os: Target_OS = .Invalid
	OS :: Target_OS
	if tag_eq_ignore_case(os_name, "windows") { os = .Windows }
	else if tag_eq_ignore_case(os_name, "darwin") { os = .Darwin }
	else if tag_eq_ignore_case(os_name, "linux") { os = .Linux }
	else if tag_eq_ignore_case(os_name, "freebsd") { os = .FreeBSD }
	else if tag_eq_ignore_case(os_name, "openbsd") { os = .OpenBSD }
	else if tag_eq_ignore_case(os_name, "netbsd") { os = .NetBSD }
	else if tag_eq_ignore_case(os_name, "wasi") { os = .Wasi }
	else if tag_eq_ignore_case(os_name, "js") { os = .JS }
	else if tag_eq_ignore_case(os_name, "orca") { os = .Orca }
	else if tag_eq_ignore_case(os_name, "uefi") { os = .UEFI }
	else if tag_eq_ignore_case(os_name, "freestanding") { os = .Freestanding }

	if subtarget_str != nil {
		subtarget_str^ = sub
	}
	if subtarget != nil {
		if len(sub) != 0 {
			subtarget^ = subtarget_from_string(sub)
		} else {
			subtarget^ = .Default
		}
	}
	return os
}

target_arch_from_string :: proc(s: string) -> Target_Arch {
	ARCH :: Target_Arch
	if tag_eq_ignore_case(s, "amd64") { return ARCH.AMD64 }
	if tag_eq_ignore_case(s, "i386") { return ARCH.I386 }
	if tag_eq_ignore_case(s, "arm32") { return ARCH.ARM32 }
	if tag_eq_ignore_case(s, "arm64") { return ARCH.ARM64 }
	if tag_eq_ignore_case(s, "wasm32") { return ARCH.Wasm32 }
	if tag_eq_ignore_case(s, "wasm64p32") { return ARCH.Wasm64P32 }
	if tag_eq_ignore_case(s, "riscv64") { return ARCH.RISCV64 }
	return .Invalid
}

// Build_Context is the small subset of the official build context that the
// file tag grammar inspects.
Build_Context :: struct {
	os:            Target_OS,
	arch:          Target_Arch,
	subtarget:     Subtarget,
	bedrock:       bool,
	project_name:  string,
	running_tests: bool,
}

// default_build_context models odinc's only target: Linux x86-64.
default_build_context :: proc() -> Build_Context {
	return Build_Context{
		os = .Linux,
		arch = .AMD64,
		project_name = "odin",
	}
}

File_Flag :: enum u8 {
	Private_Package,
	Private_File,
	Lazy,
	No_Instrumentation,
}
File_Flags :: bit_set[File_Flag]

Vet_Flag :: enum u32 {
	Unused,
	Unused_Variables,
	Unused_Imports,
	Shadowing,
	Using_Stmt,
	Using_Param,
	Style,
	Semicolon,
	Deprecated,
	Cast,
	Tabs,
	Unused_Procedures,
	Explicit_Allocators,
	When_Shadowing,
	Nil_Deref,
	Uninitialized,
	Atomic_Access,
}
Vet_Flags :: bit_set[Vet_Flag]

Analysis_Flag :: enum u8 {
	Escape,
	Atomic,
}
Analysis_Flags :: bit_set[Analysis_Flag]

Feature_Flag :: enum u32 {
	Dynamic_Literals,
	Global_Context,
	Using_Stmt,
	Force_Type_Assert,
	Integer_Division_By_Zero_Trap,
	Integer_Division_By_Zero_Zero,
	Integer_Division_By_Zero_Self,
	Integer_Division_By_Zero_AllBits,
}
Feature_Flags :: bit_set[Feature_Flag]

INTEGER_DIVISION_BY_ZERO: Feature_Flags = {
	.Integer_Division_By_Zero_Trap,
	.Integer_Division_By_Zero_Zero,
	.Integer_Division_By_Zero_Self,
	.Integer_Division_By_Zero_AllBits,
}

// ---------------------------------------------------------------------------
// Small string helpers (the official parser uses its own String utilities)

tag_trim :: proc(s: string) -> string {
	i := 0
	j := len(s)
	for i < j {
		c := s[i]
		if c != ' ' && c != '\t' && c != '\r' && c != '\n' {
			break
		}
		i += 1
	}
	for j > i {
		c := s[j - 1]
		if c != ' ' && c != '\t' && c != '\r' && c != '\n' {
			break
		}
		j -= 1
	}
	return s[i:j]
}

tag_has_prefix :: proc(s: string, prefix: string) -> bool {
	if len(s) < len(prefix) {
		return false
	}
	return s[:len(prefix)] == prefix
}

tag_is_letter :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

tag_is_digit :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

// build_tag_get_token mirrors the official helper: a token is a run of
// letters/digits/':' (with a leading '!' allowed).
build_tag_get_token :: proc(s_in: string, out: ^string) -> string {
	s := tag_trim(s_in)
	n := 0
	for n < len(s) {
		c := s[n]
		if n == 0 && c == '!' {
			// allowed
		} else if !tag_is_letter(c) && !tag_is_digit(c) && c != ':' {
			k := max(n, 1)
			out^ = s[k:]
			return s[:k]
		}
		n += 1
	}
	out^ = ""
	return s
}

// vet_tag_get_token is build_tag_get_token plus '-' (and optionally ':') so
// flag names like `unused-variables` stay one token.
vet_tag_get_token :: proc(s_in: string, out: ^string, allow_colon: bool) -> string {
	s := tag_trim(s_in)
	n := 0
	for n < len(s) {
		c := s[n]
		if n == 0 && c == '!' {
			// allowed
		} else if !tag_is_letter(c) && !tag_is_digit(c) && c != '-' && !(allow_colon && c == ':') {
			k := max(n, 1)
			out^ = s[k:]
			return s[:k]
		}
		n += 1
	}
	out^ = ""
	return s
}

// build_require_space_after returns true on failure (official semantics).
build_require_space_after :: proc(s: string, prefix: string) -> bool {
	if len(s) == len(prefix) {
		return false
	}
	stripped := tag_trim(s[len(prefix):])
	if s[len(prefix)] != ' ' && len(stripped) != 0 {
		return true
	}
	return false
}

// ---------------------------------------------------------------------------
// Tag parsers

// parse_build_tag returns whether the file should be kept for this target.
parse_build_tag :: proc(p: ^Parser, tok: Token, s_in: string) -> bool {
	prefix := "build"
	s := s_in
	if build_require_space_after(s, prefix) {
		syntax_error(p, tok, "Expected a space after #+%s", prefix)
		return true
	}
	s = tag_trim(s[len(prefix):])
	if len(s) == 0 {
		return true
	}

	any_correct := false
	ctx := p.build_ctx

	for len(s) > 0 {
		this_kind_correct := true
		this_kind_os_seen := false
		this_kind_arch_seen := false
		num_tokens := 0

		for {
			tok_str := tag_trim(build_tag_get_token(s, &s))
			if len(tok_str) == 0 {
				break
			}
			if tok_str == "," {
				break
			}

			is_notted := false
			part := tok_str
			if part[0] == '!' {
				is_notted = true
				part = part[1:]
				if len(part) == 0 {
					syntax_error(p, tok, "Expected a build platform after '!'")
					break
				}
			}
			if len(part) == 0 {
				continue
			}
			if part == "ignore" {
				this_kind_correct = false
				continue
			}
			if part == "bedrock" {
				this_kind_correct = this_kind_correct && (ctx.bedrock == !is_notted)
				continue
			}

			subtarget := Subtarget.Invalid
			subtarget_str := ""
			os := target_os_from_string(part, &subtarget, &subtarget_str)
			arch := target_arch_from_string(part)
			num_tokens += 1

			// Catches 'windows linux', which is an impossible combination.
			// Also catches more than two things within a comma separated group.
			if num_tokens > 2 || (this_kind_os_seen && os != .Invalid) || (this_kind_arch_seen && arch != .Invalid) {
				syntax_error(p, tok, "Invalid build tag: Missing ',' before '%s'. Format: '#+build linux, windows amd64, darwin'", part)
				break
			}

			is_ios_subtarget := false
			if subtarget == .Invalid {
				// Special case for pseudo subtarget
				if !tag_eq_ignore_case(subtarget_str, "ios") {
					syntax_error(p, tok, "Invalid subtarget '%s'.", subtarget_str)
					break
				}
				is_ios_subtarget = true
			}

			if os != .Invalid {
				this_kind_os_seen = true
				is_explicit_default_subtarget := tag_eq_ignore_case(subtarget_str, "default")
				same_subtarget := (subtarget == .Default && !is_explicit_default_subtarget) || subtarget == ctx.subtarget
				if is_ios_subtarget && (ctx.subtarget == .iPhone || ctx.subtarget == .iPhoneSimulator) {
					same_subtarget = true
				}
				if is_notted {
					this_kind_correct = this_kind_correct && (os != ctx.os || !same_subtarget)
				} else {
					this_kind_correct = this_kind_correct && (os == ctx.os && same_subtarget)
				}
			} else if arch != .Invalid {
				this_kind_arch_seen = true
				if is_notted {
					this_kind_correct = this_kind_correct && (arch != ctx.arch)
				} else {
					this_kind_correct = this_kind_correct && (arch == ctx.arch)
				}
			}
			if os == .Invalid && arch == .Invalid {
				syntax_error(p, tok, "Invalid build tag platform: %s", part)
				break
			}
		}

		any_correct = any_correct || this_kind_correct
	}

	return any_correct
}

parse_build_project_name_tag :: proc(p: ^Parser, tok: Token, s_in: string) -> bool {
	prefix := "build-project-name"
	s := s_in
	s = tag_trim(s[len(prefix):])
	if len(s) == 0 {
		return true
	}

	any_correct := false
	for len(s) > 0 {
		this_kind_correct := true
		for {
			part := tag_trim(build_tag_get_token(s, &s))
			if len(part) == 0 {
				break
			}
			if part == "," {
				break
			}
			is_notted := false
			if part[0] == '!' {
				is_notted = true
				part = part[1:]
				if len(part) == 0 {
					syntax_error(p, tok, "Expected a build-project-name after '!'")
					break
				}
			}
			if len(part) == 0 {
				continue
			}
			if is_notted {
				this_kind_correct = this_kind_correct && (part != p.build_ctx.project_name)
			} else {
				this_kind_correct = this_kind_correct && (part == p.build_ctx.project_name)
			}
		}
		any_correct = any_correct || this_kind_correct
	}
	return any_correct
}

vet_flag_from_name :: proc(name: string) -> Vet_Flags {
	switch name {
	case "unused":              return {.Unused}
	case "unused-variables":    return {.Unused_Variables}
	case "unused-imports":      return {.Unused_Imports}
	case "shadowing":          return {.Shadowing}
	case "using-stmt":         return {.Using_Stmt}
	case "using-param":        return {.Using_Param}
	case "style":              return {.Style}
	case "semicolon":          return {.Semicolon}
	case "deprecated":         return {.Deprecated}
	case "cast":               return {.Cast}
	case "tabs":               return {.Tabs}
	case "unused-procedures":  return {.Unused_Procedures}
	case "explicit-allocators": return {.Explicit_Allocators}
	case "when-shadowing":     return {.When_Shadowing}
	case "nil-deref":          return {.Nil_Deref}
	case "uninitialized":      return {.Uninitialized}
	case "atomic-access":      return {.Atomic_Access}
	}
	return {}
}

parse_vet_tag :: proc(p: ^Parser, tok: Token, s_in: string, base: Vet_Flags) -> Vet_Flags {
	prefix := "vet"
	s := s_in
	if build_require_space_after(s, prefix) {
		syntax_error(p, tok, "Expected a space after #+%s", prefix)
		return base
	}
	s = tag_trim(s[len(prefix):])

	vet_flags := base
	if len(s) == 0 {
		// Official sets VetFlag_All here; this model has no "all" bit.
	}
	for len(s) > 0 {
		part := tag_trim(vet_tag_get_token(s, &s, false))
		if len(part) == 0 {
			break
		}
		is_notted := false
		if part[0] == '!' {
			is_notted = true
			part = part[1:]
			if len(part) == 0 {
				syntax_error(p, tok, "Expected a vet flag name after '!'")
				return vet_flags
			}
		}
		flag := vet_flag_from_name(part)
		if card(flag) != 0 {
			if is_notted {
				vet_flags -= flag
			} else {
				vet_flags += flag
			}
		} else {
			syntax_error(p, tok, "Invalid vet flag name: %s", part)
			return vet_flags
		}
	}
	return vet_flags
}

analysis_flag_from_name :: proc(name: string) -> Analysis_Flags {
	switch name {
	case "escape": return {.Escape}
	case "atomic": return {.Atomic}
	}
	return {}
}

parse_analysis_tag :: proc(p: ^Parser, tok: Token, s_in: string, base: Analysis_Flags) -> Analysis_Flags {
	prefix := "analysis"
	s := s_in
	if build_require_space_after(s, prefix) {
		syntax_error(p, tok, "Expected a space after #+%s", prefix)
		return base
	}
	s = tag_trim(s[len(prefix):])

	flags := base
	for len(s) > 0 {
		part := tag_trim(vet_tag_get_token(s, &s, false))
		if len(part) == 0 {
			break
		}
		is_notted := false
		if part[0] == '!' {
			is_notted = true
			part = part[1:]
			if len(part) == 0 {
				syntax_error(p, tok, "Expected an analysis name after '!'")
				return flags
			}
		}
		flag := analysis_flag_from_name(part)
		if card(flag) == 0 {
			syntax_error(p, tok, "Invalid analysis name: %s", part)
			return flags
		}
		if is_notted {
			flags -= flag
		} else {
			flags += flag
		}
	}
	return flags
}

feature_flag_from_name :: proc(name: string) -> Feature_Flags {
	switch name {
	case "dynamic-literals":             return {.Dynamic_Literals}
	case "global-context":               return {.Global_Context}
	case "using-stmt":                   return {.Using_Stmt}
	case "force-type-assert":            return {.Force_Type_Assert}
	case "integer-division-by-zero:trap": return {.Integer_Division_By_Zero_Trap}
	case "integer-division-by-zero:zero": return {.Integer_Division_By_Zero_Zero}
	case "integer-division-by-zero:self": return {.Integer_Division_By_Zero_Self}
	case "integer-division-by-zero:all-bits": return {.Integer_Division_By_Zero_AllBits}
	}
	return {}
}

parse_feature_tag :: proc(p: ^Parser, tok: Token, s_in: string) -> Feature_Flags {
	prefix := "feature"
	s := s_in
	if build_require_space_after(s, prefix) {
		syntax_error(p, tok, "Expected a space after #+%s", prefix)
		return {}
	}
	s = tag_trim(s[len(prefix):])
	if len(s) == 0 {
		return {}
	}

	feature_flags: Feature_Flags
	feature_not_flags: Feature_Flags

	for len(s) > 0 {
		part := tag_trim(vet_tag_get_token(s, &s, true))
		if len(part) == 0 {
			break
		}
		is_notted := false
		if part[0] == '!' {
			is_notted = true
			part = part[1:]
			if len(part) == 0 {
				syntax_error(p, tok, "Expected a feature flag name after '!'")
				return {}
			}
		}
		flag := feature_flag_from_name(part)
		if card(flag) != 0 {
			if is_notted {
				feature_not_flags += flag
				if card(flag & INTEGER_DIVISION_BY_ZERO) != 0 {
					syntax_error(p, tok, "Feature flag does not support notting with '!' - '%s'", part)
				}
			} else {
				feature_flags += flag
			}
		} else {
			syntax_error(p, tok, "Invalid feature flag name: %s", part)
			return {}
		}
	}

	res := feature_flags - feature_not_flags

	idbz_count := card(res & INTEGER_DIVISION_BY_ZERO)
	if idbz_count > 1 {
		syntax_error(p, tok, "Only one integer-division-by-zero feature flag can be enabled")
	}
	return res
}

// parse_file_tag dispatches one `#+...` tag. Returns false when the file
// should be skipped (official parse_file early-returns in that case).
parse_file_tag :: proc(p: ^Parser, lc: string, tok: Token) -> bool {
	if tag_has_prefix(lc, "build-project-name") {
		return parse_build_project_name_tag(p, tok, lc)
	} else if tag_has_prefix(lc, "build") {
		return parse_build_tag(p, tok, lc)
	} else if tag_has_prefix(lc, "vet") {
		p.out.vet_flags = parse_vet_tag(p, tok, lc, p.out.vet_flags)
	} else if tag_has_prefix(lc, "analysis") {
		p.out.analysis_flags = parse_analysis_tag(p, tok, lc, p.out.analysis_flags)
	} else if tag_has_prefix(lc, "test") {
		if !p.build_ctx.running_tests {
			return false
		}
	} else if tag_has_prefix(lc, "ignore") {
		return false
	} else if tag_has_prefix(lc, "private") {
		p.out.flags += {.Private_Package}
		command := tag_trim(lc[len("private"):])
		if lc == "private" {
			p.out.flags += {.Private_Package}
		} else if command == "package" {
			p.out.flags += {.Private_Package}
		} else if command == "file" {
			p.out.flags += {.Private_File}
		}
	} else if tag_has_prefix(lc, "feature") {
		p.out.feature_flags += parse_feature_tag(p, tok, lc)
	} else if lc == "lazy" {
		p.out.flags += {.Lazy}
	} else if lc == "no-instrumentation" {
		p.out.flags += {.No_Instrumentation}
	} else {
		syntax_error(p, tok, "Unknown tag '%s'", lc)
	}
	return true
}

index_of :: proc(s: string, c: u8) -> int {
	for i in 0 ..< len(s) {
		if s[i] == c {
			return i
		}
	}
	return -1
}
