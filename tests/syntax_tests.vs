// Parser, syntax, flags, escapes, Unicode properties, and error diagnostics tests.

package regex_tests

import "regex"
import { Regex, RegexBuilder, ErrorKind } from "regex"

@test
func syntaxErrorsAndUnsupportedFeatures() {
    assertEq(Regex.new(r"(abc").unwrapErr().kind(), ErrorKind.Syntax)
    assertEq(Regex.new(r"[abc").unwrapErr().kind(), ErrorKind.Syntax)
    assertEq(Regex.new(r"*abc").unwrapErr().kind(), ErrorKind.Syntax)
    assertEq(Regex.new(r"a{5,2}").unwrapErr().kind(), ErrorKind.Syntax)
    assertEq(Regex.new(r"(?<x>a)(?<x>b)").unwrapErr().kind(), ErrorKind.Syntax)
    assertEq(Regex.new(r"\p{NotARealProp}").unwrapErr().kind(), ErrorKind.Syntax)

    // Backreferences and multi-token lookaround are rejected cleanly.
    assertEq(Regex.new(r"(a)\1").unwrapErr().kind(), ErrorKind.UnsupportedFeature)
    assertEq(Regex.new(r"(?<=foo)bar").unwrapErr().kind(), ErrorKind.UnsupportedFeature)
    assertEq(Regex.new(r"(?!foo+bar)x").unwrapErr().kind(), ErrorKind.UnsupportedFeature)

    // Size limit enforcement.
    let tooBig = RegexBuilder.new(r"a{1000}").withSizeLimit(1024).build()
    assertEq(tooBig.unwrapErr().kind(), ErrorKind.CompiledTooBig)
}

@test
func flagsUnicodePropertiesAndClasses() {
    // Inline flags & scoped flags.
    let ci = Regex.new(r"(?i)hello").unwrap()
    assert(ci.isMatch("HELLO"))
    assert(ci.isMatch("HeLLo"))

    let scoped = Regex.new(r"(?i:ab)c").unwrap()
    assert(scoped.isMatch("ABc"))
    assert(!scoped.isMatch("ABC"))

    // Extended whitespace & comments `(?x)`.
    let ext = Regex.new(r"(?x)
        \d{4}  # year
        -
        \d{2}  # month
    ").unwrap()
    assert(ext.isMatch("2026-12"))
    assert(!ext.isMatch("2026 - 12"))

    // Multiline `(?m)` and dot-all `(?s)`.
    let ml = Regex.new(r"(?m)^line\d$").unwrap()
    let hits: Vec<&string> = ml.findIter("line1\nother\nline2").map(func(m) { m.asStr() }).collect()
    assertEq(hits.len(), 2)
    assertEq(hits[0], "line1")
    assertEq(hits[1], "line2")

    let dotAll = Regex.new(r"(?s)a.b").unwrap()
    assert(dotAll.isMatch("a\nb"))
    assert(!Regex.new(r"a.b").unwrap().isMatch("a\nb"))

    // Character class intersection & POSIX classes.
    let cons = Regex.new(r"^[a-z&&[^aeiou]]+$").unwrap()
    assert(cons.isMatch("bcdfg"))
    assert(!cons.isMatch("abc"))

    let hex = Regex.new(r"^[[:xdigit:]]+$").unwrap()
    assert(hex.isMatch("deadBEEF09"))
    assert(!hex.isMatch("xyz"))

    // Escapes: \x, \u, regex.escape
    let emoji = Regex.new(r"\u{1F600}").unwrap()
    assert(emoji.isMatch("hi 😀!"))

    let lit = Regex.new(regex.escape("a+b*(c)?[0]").asStr()).unwrap()
    assert(lit.isMatch("x a+b*(c)?[0] y"))
    assert(!lit.isMatch("aaab"))
}

@cfg(feature = "unicode")
@test
func unicodePropertiesScriptsAndCaseFolding() {
    // Unicode General Categories, scripts, and Unicode case folding.
    let letters = Regex.new(r"\p{L}+").unwrap()
    let words: Vec<&string> = letters.findIter("Hello, café, Ελληνικά, 日本語 123!").map(func(m) { m.asStr() }).collect()
    assertEq(words.len(), 4)
    assertEq(words[0], "Hello")
    assertEq(words[1], "café")
    assertEq(words[2], "Ελληνικά")
    assertEq(words[3], "日本語")

    let greek = Regex.new(r"\p{Greek}+").unwrap()
    assertEq(greek.find("abc αβγ 123").unwrap().asStr(), "αβγ")

    let uniCi = Regex.new(r"(?i)café").unwrap()
    assert(uniCi.isMatch("CAFÉ"))
}
