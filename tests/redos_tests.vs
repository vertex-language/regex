// Linear-time (ReDoS immunity) regression tests.
// Backtracking engines hang for millennia on these; a linear-time NFA/DFA
// finishes in milliseconds.

package regex_tests

import { Regex } from "regex"

@test
func pathologicalPatternsRunInLinearTime() {
    // Classic exponential backtracking trap: `(a+)+b` on 40 `a`s with no `b`.
    let re1 = Regex.new(r"(a+)+b").unwrap()
    var input = String.new()
    var i: uint = 0
    while i < 50 {
        input.push('a')
        i += 1
    }
    assert(!re1.isMatch(input.asStr()))

    // Classic `a?^n a^n` on `a^n` (n = 30 -> 2^30 steps in a backtracker!).
    var pat = String.new()
    var text = String.new()
    i = 0
    while i < 30 {
        pat.pushStr("a?")
        text.push('a')
        i += 1
    }
    i = 0
    while i < 30 {
        pat.push('a')
        i += 1
    }
    let re2 = Regex.new(pat.asStr()).unwrap()
    assert(re2.isMatch(text.asStr()))
    let m = re2.find(text.asStr()).unwrap()
    assertEq(m.len(), 30)

    // Large haystack scan accelerated by literal prefilter & lazy DFA.
    var big = String.withCapacity(200000)
    i = 0
    while i < 199990 {
        big.push('x')
        i += 1
    }
    big.pushStr("needle=42!")
    let re3 = Regex.new(r"needle=(\d+)").unwrap()
    let caps = re3.captures(big.asStr()).unwrap()
    assertEq(&caps[1], "42")
}
