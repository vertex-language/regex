// Core matching, leftmost-first semantics, captures, extract, replace, split, and RegexSet tests.

package regex_tests

import { Regex, RegexBuilder, RegexSet, Captures, NoExpand } from "regex"
import { OnceLock } from "sync"

@test
func leftmostFirstGreedyLazyAndAnchors() {
    // Leftmost-first alternation (`a|ab` matches `a`, NOT `ab`).
    let alt = Regex.new(r"a|ab").unwrap()
    assertEq(alt.find("ab").unwrap().asStr(), "a")

    let alt2 = Regex.new(r"ab|a").unwrap()
    assertEq(alt2.find("ab").unwrap().asStr(), "ab")

    // Greedy vs lazy quantifiers.
    let greedy = Regex.new(r"<.*>").unwrap()
    assertEq(greedy.find("<b>hi</b>").unwrap().asStr(), "<b>hi</b>")

    let lazy = Regex.new(r"<.*?>").unwrap()
    let tags: Vec<&string> = lazy.findIter("<b>hi</b>").map(func(m) { m.asStr() }).collect()
    assertEq(tags.len(), 2)
    assertEq(tags[0], "<b>")
    assertEq(tags[1], "</b>")

    // Empty-match iteration advances cleanly without infinite loops.
    let emptyOk = Regex.new(r"a*").unwrap()
    let pieces: Vec<&string> = emptyOk.findIter("bab").map(func(m) { m.asStr() }).collect()
    assertEq(pieces.len(), 3)
    assertEq(pieces[0], "")
    assertEq(pieces[1], "a")
    assertEq(pieces[2], "")
    assertEq(&*emptyOk.replaceAll("a", "X"), "X")
    assertEq(emptyOk.findIter("").count(), 1)

    // Leftmost-first priority with earlier start beating earlier finish.
    let prio = Regex.new(r"a.*c|b").unwrap()
    assertEq(prio.find("abc").unwrap().asStr(), "abc")
    assertEq(prio.find("abx").unwrap().asStr(), "b")

    // Positive & negative single-class lookahead.
    let posLa = Regex.new(r"[a-z]+(?=\d)").unwrap()
    assertEq(posLa.find("foo bar9 baz").unwrap().asStr(), "bar")

    // Word boundaries (ASCII).
    let wb = Regex.new(r"\bcat\b").unwrap()
    assert(wb.isMatch("a cat sat"))
    assert(!wb.isMatch("scatter"))
    assert(!wb.isMatch("caterpillar"))
}

@cfg(feature = "unicode")
@test
func unicodeWordBoundaries() {
    let uwb = Regex.new(r"\bcafé\b").unwrap()
    assert(uwb.isMatch("at the café!"))
    assert(!uwb.isMatch("cafés"))
}

@test
func capturesIndexingNamedAndExtract() {
    let re = Regex.new(r"(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})").unwrap()
    assertEq(re.capturesLen(), 4)

    let caps = re.captures("released on 2026-12-16!").unwrap()
    assertEq(&caps[0], "2026-12-16")
    assertEq(&caps[1], "2026")
    assertEq(&caps["year"], "2026")
    assertEq(&caps["month"], "12")
    assertEq(&caps["day"], "16")
    assertEq(caps.get(0).unwrap().range(), 12..22)

    var collected: Vec<string> = Vec.new()
    for c in re.capturesIter("2025-01-02 and 2026-12-16") {
        let (_, [y, m, d]) = c.extract<3>()
        collected.push(format("{y}/{m}/{d}"))
    }
    assertEq(collected.len(), 2)
    assertEq(collected[0].asStr(), "2025/01/02")
    assertEq(collected[1].asStr(), "2026/12/16")

    // Optional non-participating capture group.
    let opt = Regex.new(r"(a)(b)?(c)").unwrap()
    let c2 = opt.captures("ac").unwrap()
    assertEq(c2.get(1).unwrap().asStr(), "a")
    assert(c2.get(2).isNone())
    assertEq(c2.get(3).unwrap().asStr(), "c")
}

@test
func replaceSplitAndRegexSet() {
    let re = Regex.new(r"(?<last>[^,\s]+),\s+(?<first>[^;\s]+)").unwrap()
    let flipped = re.replaceAll("Lovelace, Ada; Turing, Alan", "$first $last")
    assertEq(&*flipped, "Ada Lovelace; Alan Turing")

    // Borrowed Cow when nothing matches.
    let noHit = re.replaceAll("no comma here", "$first")
    assertEq(&*noHit, "no comma here")

    // NoExpand keeps literal `$100`.
    let price = Regex.new(r"PRICE").unwrap()
    assertEq(&*price.replace("cost: PRICE", NoExpand("$100")), "cost: $100")

    // Closure replacement.
    let nums = Regex.new(r"\d+").unwrap()
    let doubled = nums.replaceAllWith("a=3 b=12", func(caps: &Captures) -> string {
        let n = (&caps[0]).parse<int64>().unwrap()
        format("{}", n * 2)
    })
    assertEq(&*doubled, "a=6 b=24")

    // Split & splitN.
    let sep = Regex.new(r"[,;]\s*").unwrap()
    let parts: Vec<&string> = sep.split("a, b;  c,d").collect()
    assertEq(parts.len(), 4)
    assertEq(parts[0], "a")
    assertEq(parts[1], "b")
    assertEq(parts[2], "c")
    assertEq(parts[3], "d")

    let parts2: Vec<&string> = sep.splitN("a, b;  c,d", 2).collect()
    assertEq(parts2.len(), 2)
    assertEq(parts2[0], "a")
    assertEq(parts2[1], "b;  c,d")

    // RegexSet single-pass multi-pattern matching.
    let set = RegexSet.new(&[r"\.safetensors$", r"\.gguf$", r"config\.json$", r"^model-"]).unwrap()
    let hits = set.matches("model-00001.safetensors")
    assert(hits.matchedAny())
    assert(hits.matched(0))
    assert(!hits.matched(1))
    assert(!hits.matched(2))
    assert(hits.matched(3))
    let idxs: Vec<uint> = hits.iter().collect()
    assertEq(idxs.len(), 2)
    assertEq(idxs[0], 0)
    assertEq(idxs[1], 3)

    // OnceLock compile-once reuse.
    static DATE_RE: OnceLock<Regex> = OnceLock.new()
    let cached = DATE_RE.getOrInit(func() -> Regex { Regex.new(r"\d{4}-\d{2}-\d{2}").unwrap() })
    assert(cached.isMatch("2026-12-16"))
}
