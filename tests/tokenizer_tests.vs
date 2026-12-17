// Real-world LLM BPE pre-tokenizer regex vectors (Llama 3 / Qwen / cl100k_base & GPT-2).

package regex_tests

import { Regex } from "regex"

@cfg(feature = "unicode")
@test
func llama3AndQwenPreTokenizerPattern() {
    let pattern = r"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}{1,3}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"
    let re = Regex.new(pattern).unwrap()

    // Contractions, numbers split into <= 3 digits, punctuation, and leading-space words.
    let sample = "Hello, world! I'm testing 1234567."
    let pieces: Vec<&string> = re.findIter(sample).map(func(m) { m.asStr() }).collect()
    let expected = [
        "Hello", ",", " world", "!", " I", "'m", " testing", " ", "123", "456", "7", ".",
    ]
    assertEq(pieces.len(), expected.len())
    var i: uint = 0
    while i < expected.len() {
        assertEq(pieces[i], expected[i])
        i += 1
    }

    // Crucial `\s+(?!\S)` behavior:
    // "   hello" -> ["  ", " hello"] (keeps one space attached to `hello`!)
    let indent = "   hello"
    let p2: Vec<&string> = re.findIter(indent).map(func(m) { m.asStr() }).collect()
    assertEq(p2.len(), 2)
    assertEq(p2[0], "  ")
    assertEq(p2[1], " hello")

    // Trailing whitespace at EOF matches whole run via `\s+(?!\S)`.
    let trailing = "end   "
    let p3: Vec<&string> = re.findIter(trailing).map(func(m) { m.asStr() }).collect()
    assertEq(p3.len(), 2)
    assertEq(p3[0], "end")
    assertEq(p3[1], "   ")

    // Unicode letters & CJK.
    let uni = "café 日本語 42"
    let p4: Vec<&string> = re.findIter(uni).map(func(m) { m.asStr() }).collect()
    assertEq(p4.len(), 4)
    assertEq(p4[0], "café")
    assertEq(p4[1], " 日本語")
    assertEq(p4[2], " ")
    assertEq(p4[3], "42")
}

@cfg(feature = "unicode")
@test
func gpt2PreTokenizerPattern() {
    let pattern = r"'s|'t|'re|'ve|'m|'ll|'d| ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+(?!\S)|\s+"
    let re = Regex.new(pattern).unwrap()
    let pieces: Vec<&string> = re.findIter("don't stop   now").map(func(m) { m.asStr() }).collect()
    let expected = ["don", "'t", " stop", "  ", " now"]
    assertEq(pieces.len(), expected.len())
    var i: uint = 0
    while i < expected.len() {
        assertEq(pieces[i], expected[i])
        i += 1
    }
}
