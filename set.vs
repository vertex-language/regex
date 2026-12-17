// Multi-pattern single-pass matching (`RegexSet`, `RegexSetBuilder`, `SetMatches`).

package regex

import { Debug, Formatter, Result as FmtResult } from "fmt"
import { Iterator } from "iter"
import { Arc, Mutex } from "sync"

/// Shared compiled multi-pattern NFA backing `regex.RegexSet` and `regex/bytes.RegexSet`.
public struct RawSetEngine {
    patterns: Vec<string>
    nfa: Nfa
    pool: Mutex<PikeCache>
}

implement RawSetEngine {
    public func compile(
        patterns: &[&string],
        caseInsensitive: bool,
        multiLine: bool,
        dotMatchesNewLine: bool,
        ignoreWhitespace: bool,
        unicode: bool,
        allowRawBytes: bool,
        sizeLimit: uint,
    ) -> Result<Arc<RawSetEngine>> {
        let flags = Flags {
            caseInsensitive,
            multiLine,
            dotMatchesNewLine,
            ignoreWhitespace,
            unicode,
        }
        var ownedPats: Vec<string> = Vec.withCapacity(patterns.len())
        var hirs: Vec<Hir> = Vec.withCapacity(patterns.len())
        var i: uint = 0
        while i < patterns.len() {
            let p = patterns[i]
            ownedPats.push(String.from(p))
            let parsed = parsePattern(p, flags, allowRawBytes)?
            let hir = translateAst(&parsed.ast, allowRawBytes)?
            hirs.push(hir)
            i += 1
        }
        let nfa = compileSetNfa(hirs.asSlice(), !allowRawBytes, sizeLimit)?
        let cache = PikeCache.new(nfa.states.len())
        Ok(Arc.new(RawSetEngine {
            patterns: ownedPats,
            nfa,
            pool: Mutex.new(cache),
        }))
    }

    public func len(&self) -> uint { self.patterns.len() }
    public func patterns(&self) -> &[string] { self.patterns.asSlice() }

    public func matchesBytes(&self, haystack: &[uint8]) -> SetMatches {
        var hits: Vec<bool> = Vec.withCapacity(self.patterns.len())
        var i: uint = 0
        while i < self.patterns.len() {
            hits.push(false)
            i += 1
        }
        var cache = self.pool.lock()
        let any = pikeVmMatchSet(&self.nfa, &mut cache, haystack, hits.asMutSlice())
        SetMatches { matchedAny: any, matches: hits }
    }

    public func isMatchBytes(&self, haystack: &[uint8]) -> bool {
        self.matchesBytes(haystack).matchedAny()
    }
}

/// Set of pattern indices that matched inside a `RegexSet` search.
@derive(Clone, Debug)
public struct SetMatches {
    matchedAny: bool
    matches: Vec<bool>
}

implement SetMatches {
    public func matchedAny(&self) -> bool { self.matchedAny }

    public func matched(&self, index: uint) -> bool {
        if index < self.matches.len() { self.matches[index] } else { false }
    }

    public func len(&self) -> uint { self.matches.len() }

    public func iter<a>(&a self) -> SetMatchesIter<a> {
        SetMatchesIter { matches: self.matches.asSlice(), idx: 0 }
    }
}

public struct SetMatchesIter<a> {
    matches: &a [bool]
    idx: uint
}

implement<a> Iterator for SetMatchesIter<a> {
    type Item = uint
    func next(&mut self) -> Option<uint> {
        while self.idx < self.matches.len() {
            let cur = self.idx
            self.idx += 1
            if self.matches[cur] {
                return Some(cur)
            }
        }
        None
    }
}

/// Configurable builder for `RegexSet`.
@derive(Clone, Debug)
public struct RegexSetBuilder {
    patterns: Vec<string>
    caseInsensitive: bool
    multiLine: bool
    dotMatchesNewLine: bool
    ignoreWhitespace: bool
    unicode: bool
    sizeLimit: uint
}

implement RegexSetBuilder {
    public func new(patterns: &[&string]) -> RegexSetBuilder {
        var owned: Vec<string> = Vec.withCapacity(patterns.len())
        var i: uint = 0
        while i < patterns.len() {
            owned.push(String.from(patterns[i]))
            i += 1
        }
        RegexSetBuilder {
            patterns: owned,
            caseInsensitive: false,
            multiLine: false,
            dotMatchesNewLine: false,
            ignoreWhitespace: false,
            unicode: true,
            sizeLimit: DEFAULT_SIZE_LIMIT,
        }
    }

    public func withCaseInsensitive(var self, yes: bool) -> RegexSetBuilder { self.caseInsensitive = yes; self }
    public func withMultiLine(var self, yes: bool) -> RegexSetBuilder { self.multiLine = yes; self }
    public func withDotMatchesNewLine(var self, yes: bool) -> RegexSetBuilder { self.dotMatchesNewLine = yes; self }
    public func withIgnoreWhitespace(var self, yes: bool) -> RegexSetBuilder { self.ignoreWhitespace = yes; self }
    public func withUnicode(var self, yes: bool) -> RegexSetBuilder { self.unicode = yes; self }
    public func withSizeLimit(var self, bytes: uint) -> RegexSetBuilder { self.sizeLimit = bytes; self }

    public func build(&self) -> Result<RegexSet> {
        var refs: Vec<&string> = Vec.withCapacity(self.patterns.len())
        var i: uint = 0
        while i < self.patterns.len() {
            refs.push(self.patterns[i].asStr())
            i += 1
        }
        let engine = RawSetEngine.compile(
            refs.asSlice(),
            self.caseInsensitive,
            self.multiLine,
            self.dotMatchesNewLine,
            self.ignoreWhitespace,
            self.unicode,
            false,
            self.sizeLimit,
        )?
        Ok(RegexSet { engine })
    }
}

/// Matches multiple UTF-8 regular expressions simultaneously in a single pass.
@derive(Clone)
public struct RegexSet {
    engine: Arc<RawSetEngine>
}

implement RegexSet {
    public func new(patterns: &[&string]) -> Result<RegexSet> {
        RegexSetBuilder.new(patterns).build()
    }

    public func empty() -> RegexSet {
        let empty: [&string; 0] = []
        RegexSet.new(&empty).unwrap()
    }

    public func len(&self) -> uint { self.engine.len() }
    public func isEmpty(&self) -> bool { self.engine.len() == 0 }
    public func patterns(&self) -> &[string] { self.engine.patterns() }

    public func isMatch(&self, text: &string) -> bool {
        self.engine.isMatchBytes(text.asBytes())
    }

    public func matches(&self, text: &string) -> SetMatches {
        self.engine.matchesBytes(text.asBytes())
    }
}

implement Debug for RegexSet {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        write(f, "RegexSet({:?})", self.patterns())
    }
}
