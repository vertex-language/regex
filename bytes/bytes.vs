/// Raw-byte regular expressions operating on `&[uint8]` (`regex/bytes`).
///
/// Unlike `regex.Regex`, input slices do not need to be valid UTF-8, and
/// `(?-u)` patterns can match arbitrary raw bytes such as `\xFF`.
package bytes

import { Cow } from "borrow"
import { Debug, Display, Formatter, Result as FmtResult } from "fmt"
import { Iterator } from "iter"
import { Index, Range, FnMut } from "ops"
import "str"
import { Arc } from "sync"
import {
    RawEngine, RawSetEngine, SetMatches, Result,
    DEFAULT_SIZE_LIMIT, DEFAULT_DFA_SIZE_LIMIT,
} from "regex"

/// A single match inside a byte slice `&[uint8]`.
@derive(Clone, Copy, PartialEq, Eq, Debug)
public struct Match<a> {
    bytes: &a [uint8]
    start: uint
    end: uint
}

implement<a> Match<a> {
    public func start(&self) -> uint { self.start }
    public func end(&self) -> uint { self.end }
    public func range(&self) -> Range<uint> { self.start..self.end }
    public func len(&self) -> uint { self.end - self.start }
    public func isEmpty(&self) -> bool { self.start == self.end }
    public func asBytes(&self) -> &a [uint8] { &self.bytes[self.start..self.end] }
}

/// Capture groups from a single match on `&[uint8]`.
@derive(Clone)
public struct Captures<a> {
    bytes: &a [uint8]
    slots: Vec<int>
    engine: Arc<RawEngine>
}

implement<a> Captures<a> {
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
        Some(Match { bytes: self.bytes, start: s as uint, end: e as uint })
    }

    public func name(&self, name: &string) -> Option<Match<a>> {
        let idx = self.engine.captureIndexByName(name)?
        self.get(idx)
    }

    public func len(&self) -> uint {
        self.slots.len() / 2
    }

    public func extract<const N: uint>(&self) -> (&a [uint8], [&a [uint8]; N]) {
        let full = match self.get(0) {
            Some(m) => m.asBytes()
            None => panic("Captures.extract: missing group 0")
        }
        var groups: [&a [uint8]; N] = [full; N]
        var i: uint = 0
        while i < N {
            match self.get(i + 1) {
                Some(m) => { groups[i] = m.asBytes() }
                None => panic("Captures.extract: capture group {} did not match", i + 1)
            }
            i += 1
        }
        (full, groups)
    }
}

implement<a> Index<uint> for Captures<a> {
    type Output = [uint8]
    func index(&self, idx: uint) -> &[uint8] {
        match self.get(idx) {
            Some(m) => m.asBytes()
            None => panic("no capture group at index {idx}")
        }
    }
}

implement<a, b> Index<&b string> for Captures<a> {
    type Output = [uint8]
    func index(&self, name: &b string) -> &[uint8] {
        match self.name(name) {
            Some(m) => m.asBytes()
            None => panic("no capture group named `{name}`")
        }
    }
}

/// Trait implemented by byte replacement values.
public trait Replacer {
    func replaceAppend<a>(&mut self, caps: &Captures<a>, dst: &mut Vec<uint8>)
}

/// Literal byte replacement without `$` expansion.
@derive(Clone, Copy, Debug)
public struct NoExpand<a>(public &a [uint8])

implement<a> Replacer for NoExpand<a> {
    func replaceAppend<b>(&mut self, _caps: &Captures<b>, dst: &mut Vec<uint8>) {
        dst.extendFromSlice(self.0)
    }
}

implement<a> Replacer for &a [uint8] {
    func replaceAppend<b>(&mut self, caps: &Captures<b>, dst: &mut Vec<uint8>) {
        expandBytesTemplate(caps, *self, dst)
    }
}

implement<a, const N: uint> Replacer for &a [uint8; N] {
    func replaceAppend<b>(&mut self, caps: &Captures<b>, dst: &mut Vec<uint8>) {
        expandBytesTemplate(caps, &self[..], dst)
    }
}

implement Replacer for Vec<uint8> {
    func replaceAppend<b>(&mut self, caps: &Captures<b>, dst: &mut Vec<uint8>) {
        expandBytesTemplate(caps, self.asSlice(), dst)
    }
}

func isNameByte(b: uint8) -> bool {
    (b >= b'a' && b <= b'z')
        || (b >= b'A' && b <= b'Z')
        || (b >= b'0' && b <= b'9')
        || b == b'_'
}

func expandBytesTemplate<a>(caps: &Captures<a>, rep: &[uint8], dst: &mut Vec<uint8>) {
    var i: uint = 0
    while i < rep.len() {
        if rep[i] != b'$' {
            dst.push(rep[i])
            i += 1
            continue
        }
        if i + 1 >= rep.len() {
            dst.push(b'$')
            break
        }
        if rep[i + 1] == b'$' {
            dst.push(b'$')
            i += 2
            continue
        }
        if rep[i + 1] == b'{' {
            var end = i + 2
            while end < rep.len() && rep[end] != b'}' {
                end += 1
            }
            if end < rep.len() && end > i + 2 {
                if let Ok(key) = str.fromUtf8(&rep[i + 2..end]) {
                    appendBytesCaptureKey(caps, key, dst)
                }
                i = end + 1
                continue
            }
            dst.push(b'$')
            i += 1
            continue
        }
        var end = i + 1
        while end < rep.len() && isNameByte(rep[end]) {
            end += 1
        }
        if end > i + 1 {
            if let Ok(key) = str.fromUtf8(&rep[i + 1..end]) {
                appendBytesCaptureKey(caps, key, dst)
            }
            i = end
        } else {
            dst.push(b'$')
            i += 1
        }
    }
}

func appendBytesCaptureKey<a>(caps: &Captures<a>, key: &string, dst: &mut Vec<uint8>) {
    if let Ok(idx) = key.parse<uint>() {
        if let Some(m) = caps.get(idx) {
            dst.extendFromSlice(m.asBytes())
        }
        return
    }
    if let Some(m) = caps.name(key) {
        dst.extendFromSlice(m.asBytes())
    }
}

/// Configurable builder for `regex/bytes.Regex`.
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

    public func withCaseInsensitive(var self, yes: bool) -> RegexBuilder { self.caseInsensitive = yes; self }
    public func withMultiLine(var self, yes: bool) -> RegexBuilder { self.multiLine = yes; self }
    public func withDotMatchesNewLine(var self, yes: bool) -> RegexBuilder { self.dotMatchesNewLine = yes; self }
    public func withIgnoreWhitespace(var self, yes: bool) -> RegexBuilder { self.ignoreWhitespace = yes; self }
    public func withUnicode(var self, yes: bool) -> RegexBuilder { self.unicode = yes; self }
    public func withSizeLimit(var self, bytes: uint) -> RegexBuilder { self.sizeLimit = bytes; self }
    public func withDfaSizeLimit(var self, bytes: uint) -> RegexBuilder { self.dfaSizeLimit = bytes; self }

    public func build(&self) -> Result<Regex> {
        let engine = RawEngine.compile(
            self.pattern.asStr(),
            self.caseInsensitive,
            self.multiLine,
            self.dotMatchesNewLine,
            self.ignoreWhitespace,
            self.unicode,
            true,
            self.sizeLimit,
            self.dfaSizeLimit,
        )?
        Ok(Regex { engine })
    }
}

/// A compiled raw-byte regular expression operating on `&[uint8]`.
@derive(Clone)
public struct Regex {
    engine: Arc<RawEngine>
}

implement Regex {
    public func new(pattern: &string) -> Result<Regex> {
        RegexBuilder.new(pattern).build()
    }

    public func asStr(&self) -> &string { self.engine.pattern() }
    public func capturesLen(&self) -> uint { self.engine.capturesLen() }
    public func captureNames(&self) -> &[Option<string>] { self.engine.captureNames() }

    public func isMatch(&self, haystack: &[uint8]) -> bool {
        self.engine.isMatchAt(haystack, 0)
    }

    public func isMatchAt(&self, haystack: &[uint8], start: uint) -> bool {
        self.engine.isMatchAt(haystack, start)
    }

    public func find<a>(&self, haystack: &a [uint8]) -> Option<Match<a>> {
        self.findAt(haystack, 0)
    }

    public func findAt<a>(&self, haystack: &a [uint8], start: uint) -> Option<Match<a>> {
        match self.engine.findAt(haystack, start) {
            Some((s, e)) => Some(Match { bytes: haystack, start: s, end: e })
            None => None
        }
    }

    public func findIter<r, t>(&r self, haystack: &t [uint8]) -> Matches<r, t> {
        Matches { re: self, haystack, lastEnd: 0, lastMatchEnd: None, done: false }
    }

    public func captures<a>(&self, haystack: &a [uint8]) -> Option<Captures<a>> {
        self.capturesAt(haystack, 0)
    }

    public func capturesAt<a>(&self, haystack: &a [uint8], start: uint) -> Option<Captures<a>> {
        let slots = self.engine.capturesAt(haystack, start)?
        Some(Captures { bytes: haystack, slots, engine: self.engine.clone() })
    }

    public func capturesIter<r, t>(&r self, haystack: &t [uint8]) -> CaptureMatches<r, t> {
        CaptureMatches { re: self, haystack, lastEnd: 0, lastMatchEnd: None, done: false }
    }

    public func replace<a, R: Replacer>(&self, haystack: &a [uint8], rep: R) -> Cow<a, [uint8]> {
        self.replaceN(haystack, 1, rep)
    }

    public func replaceAll<a, R: Replacer>(&self, haystack: &a [uint8], rep: R) -> Cow<a, [uint8]> {
        self.replaceN(haystack, 0, rep)
    }

    public func replaceN<a, R: Replacer>(&self, haystack: &a [uint8], limit: uint, var rep: R) -> Cow<a, [uint8]> {
        var out: Vec<uint8> = Vec.new()
        var lastCopy: uint = 0
        var count: uint = 0
        var any = false
        for caps in self.capturesIter(haystack) {
            let m = caps.get(0).unwrap()
            out.extendFromSlice(&haystack[lastCopy..m.start])
            rep.replaceAppend(&caps, &mut out)
            lastCopy = m.end
            any = true
            count += 1
            if limit > 0 && count >= limit {
                break
            }
        }
        if !any {
            return Cow.Borrowed(haystack)
        }
        out.extendFromSlice(&haystack[lastCopy..])
        Cow.Owned(out)
    }

    public func split<r, t>(&r self, haystack: &t [uint8]) -> Split<r, t> {
        Split { finder: self.findIter(haystack), haystack, last: 0, finished: false }
    }

    public func splitN<r, t>(&r self, haystack: &t [uint8], limit: uint) -> SplitN<r, t> {
        SplitN { inner: self.split(haystack), remaining: limit }
    }
}

implement Display for Regex {
    func fmt(&self, f: &mut Formatter) -> FmtResult { f.writeStr(self.asStr()) }
}

implement Debug for Regex {
    func fmt(&self, f: &mut Formatter) -> FmtResult { write(f, "bytes.Regex({:?})", self.asStr()) }
}

public struct Matches<r, t> {
    re: &r Regex
    haystack: &t [uint8]
    lastEnd: uint
    lastMatchEnd: Option<uint>
    done: bool
}

implement<r, t> Iterator for Matches<r, t> {
    type Item = Match<t>
    func next(&mut self) -> Option<Match<t>> {
        loop {
            if self.done || self.lastEnd > self.haystack.len() {
                return None
            }
            let m = match self.re.findAt(self.haystack, self.lastEnd) {
                Some(m) => m
                None => {
                    self.done = true
                    return None
                }
            }
            if m.start == m.end {
                if self.lastMatchEnd == Some(m.end) {
                    self.lastEnd = self.re.engine.stepEmpty(self.haystack, m.end)
                    continue
                }
                self.lastMatchEnd = Some(m.end)
                self.lastEnd = self.re.engine.stepEmpty(self.haystack, m.end)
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
    haystack: &t [uint8]
    lastEnd: uint
    lastMatchEnd: Option<uint>
    done: bool
}

implement<r, t> Iterator for CaptureMatches<r, t> {
    type Item = Captures<t>
    func next(&mut self) -> Option<Captures<t>> {
        loop {
            if self.done || self.lastEnd > self.haystack.len() {
                return None
            }
            let caps = match self.re.capturesAt(self.haystack, self.lastEnd) {
                Some(c) => c
                None => {
                    self.done = true
                    return None
                }
            }
            let m = caps.get(0).unwrap()
            if m.start == m.end {
                if self.lastMatchEnd == Some(m.end) {
                    self.lastEnd = self.re.engine.stepEmpty(self.haystack, m.end)
                    continue
                }
                self.lastMatchEnd = Some(m.end)
                self.lastEnd = self.re.engine.stepEmpty(self.haystack, m.end)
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
    haystack: &t [uint8]
    last: uint
    finished: bool
}

implement<r, t> Iterator for Split<r, t> {
    type Item = &t [uint8]
    func next(&mut self) -> Option<&t [uint8]> {
        if self.finished {
            return None
        }
        match self.finder.next() {
            Some(m) => {
                let piece = &self.haystack[self.last..m.start]
                self.last = m.end
                Some(piece)
            }
            None => {
                self.finished = true
                Some(&self.haystack[self.last..])
            }
        }
    }
}

public struct SplitN<r, t> {
    inner: Split<r, t>
    remaining: uint
}

implement<r, t> Iterator for SplitN<r, t> {
    type Item = &t [uint8]
    func next(&mut self) -> Option<&t [uint8]> {
        if self.remaining == 0 || self.inner.finished {
            return None
        }
        if self.remaining == 1 {
            self.remaining = 0
            self.inner.finished = true
            return Some(&self.inner.haystack[self.inner.last..])
        }
        self.remaining -= 1
        self.inner.next()
    }
}

/// Multi-pattern single-pass matcher on `&[uint8]`.
@derive(Clone)
public struct RegexSet {
    engine: Arc<RawSetEngine>
}

implement RegexSet {
    public func new(patterns: &[&string]) -> Result<RegexSet> {
        let engine = RawSetEngine.compile(
            patterns,
            false, false, false, false, true, true, DEFAULT_SIZE_LIMIT,
        )?
        Ok(RegexSet { engine })
    }

    public func len(&self) -> uint { self.engine.len() }
    public func isEmpty(&self) -> bool { self.engine.len() == 0 }
    public func patterns(&self) -> &[string] { self.engine.patterns() }
    public func isMatch(&self, haystack: &[uint8]) -> bool { self.engine.isMatchBytes(haystack) }
    public func matches(&self, haystack: &[uint8]) -> SetMatches { self.engine.matchesBytes(haystack) }
}
