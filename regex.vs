/// Linear-time, Unicode-aware regular expressions for Vertex (`regex`).
package regex

import { Cow } from "borrow"
import { Debug, Display, Formatter, Result as FmtResult } from "fmt"
import { Iterator } from "iter"
import { Index, Range, FnMut } from "ops"
import { Str, fromUtf8Unchecked } from "str"
import { Arc, Mutex } from "sync"

/// Default maximum compiled automaton size (10 MiB).
public const DEFAULT_SIZE_LIMIT: uint = 10 * 1024 * 1024

/// Default maximum lazy DFA cache size (2 MiB).
public const DEFAULT_DFA_SIZE_LIMIT: uint = 2 * 1024 * 1024

/// Escapes all regular expression metacharacters in `text` so the returned
/// string matches `text` literally.
public func escape(text: &string) -> string {
    var out = String.withCapacity(text.len())
    let b = text.asBytes()
    var i: uint = 0
    while i < b.len() {
        let c = b[i]
        let isMeta = c == b'\\' || c == b'.' || c == b'+' || c == b'*'
            || c == b'?' || c == b'(' || c == b')' || c == b'|'
            || c == b'[' || c == b']' || c == b'{' || c == b'}'
            || c == b'^' || c == b'$' || c == b'#' || c == b'&'
            || c == b'-' || c == b'~'
        if isMeta {
            out.push('\\')
        }
        out.push(c as char)
        i += 1
    }
    out
}

/// Pooled mutable execution state (PikeVM scratch + Lazy DFA cache).
struct ExecPool {
    pike: PikeCache
    dfa: LazyDfa
}

/// Shared compiled engine backing both `regex.Regex` and `regex/bytes.Regex`.
public struct RawEngine {
    pattern: string
    nfa: Nfa
    prefilter: Prefilter
    pool: Mutex<ExecPool>
}

implement RawEngine {
    public func compile(
        pattern: &string,
        caseInsensitive: bool,
        multiLine: bool,
        dotMatchesNewLine: bool,
        ignoreWhitespace: bool,
        unicode: bool,
        allowRawBytes: bool,
        sizeLimit: uint,
        dfaSizeLimit: uint,
    ) -> Result<Arc<RawEngine>> {
        let flags = Flags {
            caseInsensitive,
            multiLine,
            dotMatchesNewLine,
            ignoreWhitespace,
            unicode,
        }
        let parsed = parsePattern(pattern, flags, allowRawBytes)?
        let hir = translateAst(&parsed.ast, allowRawBytes)?
        let prefix = extractLiteralPrefix(&hir)
        let prefilter = Prefilter.fromPrefix(prefix)
        let nfa = compileSingleNfa(&hir, parsed.captureCount, parsed.captureNames, !allowRawBytes, sizeLimit)?
        let pike = PikeCache.new(nfa.states.len())
        let dfa = LazyDfa.new(&nfa, dfaSizeLimit)
        Ok(Arc.new(RawEngine {
            pattern: String.from(pattern),
            nfa,
            prefilter,
            pool: Mutex.new(ExecPool { pike, dfa }),
        }))
    }

    public func pattern(&self) -> &string { self.pattern.asStr() }
    public func capturesLen(&self) -> uint { self.nfa.captureNames.len() }
    public func captureNames(&self) -> &[Option<string>] { self.nfa.captureNames.asSlice() }

    public func captureIndexByName(&self, name: &string) -> Option<uint> {
        var i: uint = 1
        while i < self.nfa.captureNames.len() {
            if let Some(n) = &self.nfa.captureNames[i] {
                if n.asStr() == name {
                    return Some(i)
                }
            }
            i += 1
        }
        None
    }

    public func isMatchAt(&self, haystack: &[uint8], start: uint) -> bool {
        if start > haystack.len() {
            return false
        }
        if self.nfa.isAnchored && start > 0 {
            return false
        }
        var pool = self.pool.lock()
        if let Some(ans) = pool.dfa.isMatch(&self.nfa, &self.prefilter, haystack, start, false) {
            return ans
        }
        let dfa = &mut pool.pike
        pikeVmSearch(&self.nfa, &self.prefilter, dfa, haystack, start, haystack.len(), false, false).isSome()
    }

    public func findAt(&self, haystack: &[uint8], start: uint) -> Option<(uint, uint)> {
        if start > haystack.len() {
            return None
        }
        if self.nfa.isAnchored && start > 0 {
            return None
        }
        var pool = self.pool.lock()
        match pool.dfa.findBounds(&self.nfa, &self.prefilter, haystack, start, false) {
            DfaOutcome.NoMatch => return None
            DfaOutcome.Matched(candStart, matchEnd) => {
                if self.nfa.isAnchored {
                    return Some((0, matchEnd))
                }
                // Refine exact `(start, end)` within the tight `[candStart..=matchEnd]` window!
                if let Some(slots) = pikeVmSearch(
                    &self.nfa,
                    &Prefilter.None,
                    &mut pool.pike,
                    haystack,
                    candStart,
                    matchEnd,
                    false,
                    false,
                ) {
                    if slots.len() >= 2 && slots[0] >= 0 && slots[1] >= 0 {
                        return Some((slots[0] as uint, slots[1] as uint))
                    }
                }
            }
            DfaOutcome.GiveUp => {}
        }
        match pikeVmSearch(&self.nfa, &self.prefilter, &mut pool.pike, haystack, start, haystack.len(), false, false) {
            Some(slots) if slots.len() >= 2 && slots[0] >= 0 && slots[1] >= 0 => {
                Some((slots[0] as uint, slots[1] as uint))
            }
            _ => None
        }
    }

    public func capturesAt(&self, haystack: &[uint8], start: uint) -> Option<Vec<int>> {
        if start > haystack.len() {
            return None
        }
        if self.nfa.isAnchored && start > 0 {
            return None
        }
        var pool = self.pool.lock()
        match pool.dfa.findBounds(&self.nfa, &self.prefilter, haystack, start, false) {
            DfaOutcome.NoMatch => return None
            DfaOutcome.Matched(candStart, matchEnd) => {
                let winStart = if self.nfa.isAnchored { 0 } else { candStart }
                return pikeVmSearch(
                    &self.nfa,
                    &Prefilter.None,
                    &mut pool.pike,
                    haystack,
                    winStart,
                    matchEnd,
                    self.nfa.isAnchored,
                    true,
                )
            }
            DfaOutcome.GiveUp => {}
        }
        pikeVmSearch(&self.nfa, &self.prefilter, &mut pool.pike, haystack, start, haystack.len(), false, true)
    }

    /// Advances past an empty match at `pos` by one UTF-8 character (in UTF-8 mode)
    /// or one byte (in raw byte mode).
    public func stepEmpty(&self, haystack: &[uint8], pos: uint) -> uint {
        if pos >= haystack.len() {
            return haystack.len() + 1
        }
        if !self.nfa.utf8Mode {
            return pos + 1
        }
        let b = haystack[pos]
        if b < 0x80 { pos + 1 }
        else if b < 0xE0 { pos + 2 }
        else if b < 0xF0 { pos + 3 }
        else { pos + 4 }
    }
}

// --- Public UTF-8 types: Match, Captures, Replacer, NoExpand, RegexBuilder, Regex ---

/// A single match of a `Regex` inside a UTF-8 string.
@derive(Clone, Copy, PartialEq, Eq, Debug)
public struct Match<a> {
    text: &a string
    start: uint
    end: uint
}

implement<a> Match<a> {
    public func start(&self) -> uint { self.start }
    public func end(&self) -> uint { self.end }
    public func range(&self) -> Range<uint> { self.start..self.end }
    public func len(&self) -> uint { self.end - self.start }
    public func isEmpty(&self) -> bool { self.start == self.end }
    public func asStr(&self) -> &a string { &self.text[self.start..self.end] }
}

implement<a> Display for Match<a> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr(self.asStr())
    }
}

/// Capture groups from a single match of a `Regex`.
@derive(Clone)
public struct Captures<a> {
    text: &a string
    slots: Vec<int>
    engine: Arc<RawEngine>
}

implement<a> Captures<a> {
    /// Returns the match for capture group `index` (`0` is the whole match).
    public func get(&self, index: uint) -> Option<Match<a>> {
        let sIdx = index * 2
        if sIdx + 1 >= self.slots.len() {
            return None
        }
        let s = self.slots[sIdx]
        let e = self.slots[sIdx + 1]
        if s < 0 || e < 0 {
            return None
        }
        Some(Match { text: self.text, start: s as uint, end: e as uint })
    }

    /// Returns the match for the named capture group `name`.
    public func name(&self, name: &string) -> Option<Match<a>> {
        let idx = self.engine.captureIndexByName(name)?
        self.get(idx)
    }

    /// Total number of capture groups (including group `0`).
    public func len(&self) -> uint {
        self.slots.len() / 2
    }

    /// Extracts the full match and the first `N` participating capture groups
    /// as `(&a string, [&a string; N])`. Panics if fewer than `N` groups matched.
    public func extract<const N: uint>(&self) -> (&a string, [&a string; N]) {
        let full = match self.get(0) {
            Some(m) => m.asStr()
            None => panic("Captures.extract: missing group 0")
        }
        var groups: [&a string; N] = [full; N]
        var i: uint = 0
        while i < N {
            match self.get(i + 1) {
                Some(m) => { groups[i] = m.asStr() }
                None => panic("Captures.extract: capture group {} did not match", i + 1)
            }
            i += 1
        }
        (full, groups)
    }

    /// Expands replacement template `rep` (`$0`, `$1`, `$name`, `${name}`, `$$`) into `dst`.
    public func expand(&self, rep: &string, dst: &mut string) {
        expandTemplate(self, rep, dst)
    }
}

implement<a> Index<uint> for Captures<a> {
    type Output = Str
    func index(&self, idx: uint) -> &Str {
        match self.get(idx) {
            Some(m) => m.asStr()
            None => panic("no capture group at index {idx}")
        }
    }
}

implement<a, b> Index<&b string> for Captures<a> {
    type Output = Str
    func index(&self, name: &b string) -> &Str {
        match self.name(name) {
            Some(m) => m.asStr()
            None => panic("no capture group named `{name}`")
        }
    }
}

implement<a> Debug for Captures<a> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        var list = f.debugList()
        var i: uint = 0
        while i < self.len() {
            list.entry(&self.get(i))
            i += 1
        }
        list.finish()
    }
}

/// Trait implemented by replacement values passed to `Regex.replace` / `replaceAll`.
public trait Replacer {
    func replaceAppend<a>(&mut self, caps: &Captures<a>, dst: &mut string)
}

/// Wrapper that treats a replacement string literally without expanding `$1` or `$name`.
@derive(Clone, Copy, Debug)
public struct NoExpand<a>(public &a string)

implement<a> Replacer for NoExpand<a> {
    func replaceAppend<b>(&mut self, _caps: &Captures<b>, dst: &mut string) {
        dst.pushStr(self.0)
    }
}

implement<a> Replacer for &a string {
    func replaceAppend<b>(&mut self, caps: &Captures<b>, dst: &mut string) {
        expandTemplate(caps, *self, dst)
    }
}

implement Replacer for string {
    func replaceAppend<b>(&mut self, caps: &Captures<b>, dst: &mut string) {
        expandTemplate(caps, self.asStr(), dst)
    }
}

func isCaptureNameByte(b: uint8) -> bool {
    (b >= b'a' && b <= b'z')
        || (b >= b'A' && b <= b'Z')
        || (b >= b'0' && b <= b'9')
        || b == b'_'
}

func expandTemplate<a>(caps: &Captures<a>, rep: &string, dst: &mut string) {
    let b = rep.asBytes()
    var i: uint = 0
    while i < b.len() {
        if b[i] != b'$' {
            let start = i
            while i < b.len() && b[i] != b'$' {
                i += 1
            }
            dst.pushStr(&rep[start..i])
            continue
        }
        if i + 1 >= b.len() {
            dst.push('$')
            break
        }
        if b[i + 1] == b'$' {
            dst.push('$')
            i += 2
            continue
        }
        if b[i + 1] == b'{' {
            var end = i + 2
            while end < b.len() && b[end] != b'}' {
                end += 1
            }
            if end < b.len() && end > i + 2 {
                let key = &rep[i + 2..end]
                appendCaptureKey(caps, key, dst)
                i = end + 1
                continue
            }
            dst.push('$')
            i += 1
            continue
        }
        var end = i + 1
        while end < b.len() && isCaptureNameByte(b[end]) {
            end += 1
        }
        if end > i + 1 {
            let key = &rep[i + 1..end]
            appendCaptureKey(caps, key, dst)
            i = end
        } else {
            dst.push('$')
            i += 1
        }
    }
}

func appendCaptureKey<a>(caps: &Captures<a>, key: &string, dst: &mut string) {
    if let Ok(idx) = key.parse<uint>() {
        if let Some(m) = caps.get(idx) {
            dst.pushStr(m.asStr())
        }
        return
    }
    if let Some(m) = caps.name(key) {
        dst.pushStr(m.asStr())
    }
}

/// Configurable builder for `Regex`.
@derive(Clone, Debug)
public struct RegexBuilder {
    pattern: string
    caseInsensitive: bool
    multiLine: bool
    dotMatchesNewLine: bool
    ignoreWhitespace: bool
    unicode: bool
    sizeLimit: uint
    dfaSizeLimit: uint
}

implement RegexBuilder {
    public func new(pattern: &string) -> RegexBuilder {
        RegexBuilder {
            pattern: String.from(pattern),
            caseInsensitive: false,
            multiLine: false,
            dotMatchesNewLine: false,
            ignoreWhitespace: false,
            unicode: true,
            sizeLimit: DEFAULT_SIZE_LIMIT,
            dfaSizeLimit: DEFAULT_DFA_SIZE_LIMIT,
        }
    }

    public func withCaseInsensitive(var self, yes: bool) -> RegexBuilder {
        self.caseInsensitive = yes
        self
    }

    public func withMultiLine(var self, yes: bool) -> RegexBuilder {
        self.multiLine = yes
        self
    }

    public func withDotMatchesNewLine(var self, yes: bool) -> RegexBuilder {
        self.dotMatchesNewLine = yes
        self
    }

    public func withIgnoreWhitespace(var self, yes: bool) -> RegexBuilder {
        self.ignoreWhitespace = yes
        self
    }

    public func withUnicode(var self, yes: bool) -> RegexBuilder {
        self.unicode = yes
        self
    }

    public func withSizeLimit(var self, bytes: uint) -> RegexBuilder {
        self.sizeLimit = bytes
        self
    }

    public func withDfaSizeLimit(var self, bytes: uint) -> RegexBuilder {
        self.dfaSizeLimit = bytes
        self
    }

    public func build(&self) -> Result<Regex> {
        let engine = RawEngine.compile(
            self.pattern.asStr(),
            self.caseInsensitive,
            self.multiLine,
            self.dotMatchesNewLine,
            self.ignoreWhitespace,
            self.unicode,
            false,
            self.sizeLimit,
            self.dfaSizeLimit,
        )?
        Ok(Regex { engine })
    }
}

/// A compiled UTF-8 regular expression. Immutable and cheap to clone.
@derive(Clone)
public struct Regex {
    engine: Arc<RawEngine>
}

implement Regex {
    /// Compiles `pattern` with default options (Unicode enabled, case-sensitive).
    public func new(pattern: &string) -> Result<Regex> {
        RegexBuilder.new(pattern).build()
    }

    /// Returns the original pattern string.
    public func asStr(&self) -> &string { self.engine.pattern() }

    /// Total number of capture groups (including group `0`).
    public func capturesLen(&self) -> uint { self.engine.capturesLen() }

    /// Names of capture groups (index `0` is always `None`).
    public func captureNames(&self) -> &[Option<string>] { self.engine.captureNames() }

    /// Returns `true` if `text` matches anywhere.
    public func isMatch(&self, text: &string) -> bool {
        self.engine.isMatchAt(text.asBytes(), 0)
    }

    /// Returns `true` if `text` matches at or after byte index `start`.
    public func isMatchAt(&self, text: &string, start: uint) -> bool {
        self.engine.isMatchAt(text.asBytes(), start)
    }

    /// Finds the leftmost-first match in `text`.
    public func find<a>(&self, text: &a string) -> Option<Match<a>> {
        self.findAt(text, 0)
    }

    /// Finds the leftmost-first match in `text` at or after byte index `start`.
    public func findAt<a>(&self, text: &a string, start: uint) -> Option<Match<a>> {
        match self.engine.findAt(text.asBytes(), start) {
            Some((s, e)) => Some(Match { text, start: s, end: e })
            None => None
        }
    }

    /// Returns an iterator over all non-overlapping matches in `text`.
    public func findIter<r, t>(&r self, text: &t string) -> Matches<r, t> {
        Matches { re: self, text, lastEnd: 0, lastMatchEnd: None, done: false }
    }

    /// Finds the leftmost-first match and all capture groups in `text`.
    public func captures<a>(&self, text: &a string) -> Option<Captures<a>> {
        self.capturesAt(text, 0)
    }

    /// Finds the leftmost-first match and all capture groups at or after `start`.
    public func capturesAt<a>(&self, text: &a string, start: uint) -> Option<Captures<a>> {
        let slots = self.engine.capturesAt(text.asBytes(), start)?
        Some(Captures { text, slots, engine: self.engine.clone() })
    }

    /// Returns an iterator over all non-overlapping `Captures` in `text`.
    public func capturesIter<r, t>(&r self, text: &t string) -> CaptureMatches<r, t> {
        CaptureMatches { re: self, text, lastEnd: 0, lastMatchEnd: None, done: false }
    }

    /// Replaces the first match in `text` using `rep`. Borrows `text` if nothing matches.
    public func replace<a, R: Replacer>(&self, text: &a string, rep: R) -> Cow<a, Str> {
        self.replaceN(text, 1, rep)
    }

    /// Replaces all non-overlapping matches in `text` using `rep`.
    public func replaceAll<a, R: Replacer>(&self, text: &a string, rep: R) -> Cow<a, Str> {
        self.replaceN(text, 0, rep)
    }

    /// Replaces at most `limit` matches (`0` means unlimited) in `text` using `rep`.
    public func replaceN<a, R: Replacer>(&self, text: &a string, limit: uint, var rep: R) -> Cow<a, Str> {
        var out = String.new()
        var lastCopy: uint = 0
        var count: uint = 0
        var any = false
        for caps in self.capturesIter(text) {
            let m = caps.get(0).unwrap()
            out.pushStr(&text[lastCopy..m.start])
            rep.replaceAppend(&caps, &mut out)
            lastCopy = m.end
            any = true
            count += 1
            if limit > 0 && count >= limit {
                break
            }
        }
        if !any {
            return Cow.Borrowed(text)
        }
        out.pushStr(&text[lastCopy..])
        Cow.Owned(out)
    }

    /// Replaces the first match in `text` using a closure.
    public func replaceWith<a, F: FnMut(&Captures<a>) -> string>(&self, text: &a string, var f: F) -> Cow<a, Str> {
        let Some(caps) = self.captures(text) else {
            return Cow.Borrowed(text)
        }
        let m = caps.get(0).unwrap()
        var out = String.withCapacity(text.len())
        out.pushStr(&text[..m.start])
        out.pushStr(f(&caps).asStr())
        out.pushStr(&text[m.end..])
        Cow.Owned(out)
    }

    /// Replaces all non-overlapping matches in `text` using a closure.
    public func replaceAllWith<a, F: FnMut(&Captures<a>) -> string>(&self, text: &a string, var f: F) -> Cow<a, Str> {
        var out = String.new()
        var lastCopy: uint = 0
        var any = false
        for caps in self.capturesIter(text) {
            let m = caps.get(0).unwrap()
            out.pushStr(&text[lastCopy..m.start])
            out.pushStr(f(&caps).asStr())
            lastCopy = m.end
            any = true
        }
        if !any {
            return Cow.Borrowed(text)
        }
        out.pushStr(&text[lastCopy..])
        Cow.Owned(out)
    }

    /// Splits `text` by matches of this regex.
    public func split<r, t>(&r self, text: &t string) -> Split<r, t> {
        Split { finder: self.findIter(text), text, last: 0, finished: false }
    }

    /// Splits `text` into at most `limit` substrings.
    public func splitN<r, t>(&r self, text: &t string, limit: uint) -> SplitN<r, t> {
        SplitN { inner: self.split(text), remaining: limit }
    }
}

implement Display for Regex {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr(self.asStr())
    }
}

implement Debug for Regex {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        write(f, "Regex({:?})", self.asStr())
    }
}

// --- Iterators ---

public struct Matches<r, t> {
    re: &r Regex
    text: &t string
    lastEnd: uint
    lastMatchEnd: Option<uint>
    done: bool
}

implement<r, t> Iterator for Matches<r, t> {
    type Item = Match<t>
    func next(&mut self) -> Option<Match<t>> {
        loop {
            if self.done || self.lastEnd > self.text.len() {
                return None
            }
            let m = match self.re.findAt(self.text, self.lastEnd) {
                Some(m) => m
                None => {
                    self.done = true
                    return None
                }
            }
            if m.start == m.end {
                if self.lastMatchEnd == Some(m.end) {
                    self.lastEnd = self.re.engine.stepEmpty(self.text.asBytes(), m.end)
                    continue
                }
                self.lastMatchEnd = Some(m.end)
                self.lastEnd = self.re.engine.stepEmpty(self.text.asBytes(), m.end)
                return Some(m)
            }
            self.lastMatchEnd = Some(m.end)
            self.lastEnd = m.end
            return Some(m)
        }
    }
}

public struct CaptureMatches<r, t> {
    re: &r Regex
    text: &t string
    lastEnd: uint
    lastMatchEnd: Option<uint>
    done: bool
}

implement<r, t> Iterator for CaptureMatches<r, t> {
    type Item = Captures<t>
    func next(&mut self) -> Option<Captures<t>> {
        loop {
            if self.done || self.lastEnd > self.text.len() {
                return None
            }
            let caps = match self.re.capturesAt(self.text, self.lastEnd) {
                Some(c) => c
                None => {
                    self.done = true
                    return None
                }
            }
            let m = caps.get(0).unwrap()
            if m.start == m.end {
                if self.lastMatchEnd == Some(m.end) {
                    self.lastEnd = self.re.engine.stepEmpty(self.text.asBytes(), m.end)
                    continue
                }
                self.lastMatchEnd = Some(m.end)
                self.lastEnd = self.re.engine.stepEmpty(self.text.asBytes(), m.end)
                return Some(caps)
            }
            self.lastMatchEnd = Some(m.end)
            self.lastEnd = m.end
            return Some(caps)
        }
    }
}

public struct Split<r, t> {
    finder: Matches<r, t>
    text: &t string
    last: uint
    finished: bool
}

implement<r, t> Iterator for Split<r, t> {
    type Item = &t string
    func next(&mut self) -> Option<&t string> {
        if self.finished {
            return None
        }
        match self.finder.next() {
            Some(m) => {
                let piece = &self.text[self.last..m.start]
                self.last = m.end
                Some(piece)
            }
            None => {
                self.finished = true
                Some(&self.text[self.last..])
            }
        }
    }
}

public struct SplitN<r, t> {
    inner: Split<r, t>
    remaining: uint
}

implement<r, t> Iterator for SplitN<r, t> {
    type Item = &t string
    func next(&mut self) -> Option<&t string> {
        if self.remaining == 0 || self.inner.finished {
            return None
        }
        if self.remaining == 1 {
            self.remaining = 0
            self.inner.finished = true
            return Some(&self.inner.text[self.inner.last..])
        }
        self.remaining -= 1
        self.inner.next()
    }
}
