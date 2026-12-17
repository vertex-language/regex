// Thompson NFA compiler + byte equivalence classes (`nfa.vs`).

package regex

import { HashMap } from "collections"

/// A single instruction/state in the compiled Thompson NFA.
@derive(Clone, Debug)
internal enum State {
    ByteRange { lo: uint8; hi: uint8; next: uint32 }
    Sparse { transitions: Vec<(uint8, uint8, uint32)> }
    Split { a: uint32; b: uint32 }
    Capture { slot: uint32; next: uint32 }
    Look { kind: LookKind; next: uint32 }
    Lookahead { positive: bool; target: LookaheadTarget; next: uint32 }
    Match { patternId: uint32 }
}

/// Maps each byte `0..=255` to a dense equivalence class `0..classCount`
/// so the lazy DFA uses far fewer columns than 256.
@derive(Clone, Debug)
internal struct ByteClasses {
    map: [uint8; 256]
    classCount: uint
}

implement ByteClasses {
    internal func fromNfa(states: &[State]) -> ByteClasses {
        // Mark boundaries where transitions start/end: `boundary[b]` means byte `b`
        // begins a new equivalence class.
        var boundary: [bool; 256] = [false; 256]
        boundary[0] = true
        // Keep ASCII word & newline bytes separated if any Look state is present.
        var hasLook = false
        var i: uint = 0
        while i < states.len() {
            match &states[i] {
                State.ByteRange { lo, hi, next: _ } => {
                    boundary[*lo as uint] = true
                    if (*hi as uint) + 1 < 256 {
                        boundary[(*hi as uint) + 1] = true
                    }
                }
                State.Sparse { transitions } => {
                    var j: uint = 0
                    while j < transitions.len() {
                        let (lo, hi, _) = transitions[j]
                        boundary[lo as uint] = true
                        if (hi as uint) + 1 < 256 {
                            boundary[(hi as uint) + 1] = true
                        }
                        j += 1
                    }
                }
                State.Look { kind: _, next: _ } | State.Lookahead { positive: _, target: _, next: _ } => {
                    hasLook = true
                }
                _ => {}
            }
            i += 1
        }
        if hasLook {
            // Separate `\n` (10) and ASCII word boundaries.
            boundary[10] = true
            boundary[11] = true
            boundary[0x30] = true; boundary[0x3A] = true
            boundary[0x41] = true; boundary[0x5B] = true
            boundary[0x5F] = true; boundary[0x60] = true
            boundary[0x61] = true; boundary[0x7B] = true
            boundary[0x80] = true
        }
        var map: [uint8; 256] = [0; 256]
        var cls: uint = 0
        var b: uint = 0
        while b < 256 {
            if b > 0 && boundary[b] {
                cls += 1
            }
            map[b] = cls as uint8
            b += 1
        }
        ByteClasses { map, classCount: cls + 1 }
    }

    internal func get(&self, b: uint8) -> uint {
        self.map[b as uint] as uint
    }

    internal func alphabetLen(&self) -> uint {
        self.classCount
    }
}

/// Compiled Thompson NFA ready for PikeVM or Lazy DFA execution.
@derive(Clone, Debug)
internal struct Nfa {
    states: Vec<State>
    startAnchored: uint32
    startUnanchored: uint32
    patternCount: uint
    slotCount: uint // 2 * (captureCount + 1)
    captureNames: Vec<Option<string>>
    hasLook: bool
    hasLookahead: bool
    hasUnicodeWord: bool
    isAnchored: bool
    utf8Mode: bool
    byteClasses: ByteClasses
}

/// Maximum NFA states allowed per `sizeLimit` bytes (approx ~64 bytes/state).
func maxStatesForBudget(sizeLimit: uint) -> uint {
    let m = sizeLimit / 64
    if m < 256 { 256 } else { m }
}

struct NfaCompiler {
    states: Vec<State>
    maxStates: uint
    hasLook: bool
    hasLookahead: bool
    hasUnicodeWord: bool
}

implement NfaCompiler {
    func new(sizeLimit: uint) -> NfaCompiler {
        NfaCompiler {
            states: Vec.new(),
            maxStates: maxStatesForBudget(sizeLimit),
            hasLook: false,
            hasLookahead: false,
            hasUnicodeWord: false,
        }
    }

    func add(&mut self, s: State) -> Result<uint32> {
        if self.states.len() >= self.maxStates {
            return Err(Error.tooBig(self.maxStates * 64))
        }
        let id = self.states.len() as uint32
        self.states.push(s)
        Ok(id)
    }

    /// Compiles `hir` so that successful paths jump to `target`, returning the entry state.
    func compileHir(&mut self, hir: &Hir, target: uint32) -> Result<uint32> {
        match hir {
            Hir.Empty => Ok(target)
            Hir.Byte(b) => self.add(State.ByteRange { lo: *b, hi: *b, next: target })
            Hir.ByteClass(ranges) => {
                if ranges.isEmpty() {
                    return self.add(State.Sparse { transitions: Vec.new() })
                }
                if ranges.len() == 1 {
                    return self.add(State.ByteRange { lo: ranges[0].0, hi: ranges[0].1, next: target })
                }
                var tr: Vec<(uint8, uint8, uint32)> = Vec.withCapacity(ranges.len())
                var i: uint = 0
                while i < ranges.len() {
                    tr.push((ranges[i].0, ranges[i].1, target))
                    i += 1
                }
                self.add(State.Sparse { transitions: tr })
            }
            Hir.UnicodeClass(ranges) => self.compileUnicodeClass(ranges.asSlice(), target)
            Hir.Look(kind) => {
                self.hasLook = true
                if *kind == LookKind.WordUnicode || *kind == LookKind.NotWordUnicode {
                    self.hasUnicodeWord = true
                }
                self.add(State.Look { kind: *kind, next: target })
            }
            Hir.Lookahead(positive, targetCls) => {
                self.hasLookahead = true
                self.add(State.Lookahead { positive: *positive, target: targetCls.clone(), next: target })
            }
            Hir.Capture(idx, _, sub) => {
                let endSlot = (*idx * 2 + 1) as uint32
                let startSlot = (*idx * 2) as uint32
                let closeState = self.add(State.Capture { slot: endSlot, next: target })?
                let bodyEntry = self.compileHir(&**sub, closeState)?
                self.add(State.Capture { slot: startSlot, next: bodyEntry })
            }
            Hir.Concat(parts) => {
                var next = target
                var i = parts.len()
                while i > 0 {
                    i -= 1
                    next = self.compileHir(&parts[i], next)?
                }
                Ok(next)
            }
            Hir.Alt(branches) => {
                if branches.isEmpty() {
                    return self.add(State.Sparse { transitions: Vec.new() })
                }
                // Build right-to-left so earlier branches have higher priority (`Split.a`).
                var cur = self.compileHir(&branches[branches.len() - 1], target)?
                var i = branches.len() - 1
                while i > 0 {
                    i -= 1
                    let lhs = self.compileHir(&branches[i], target)?
                    cur = self.add(State.Split { a: lhs, b: cur })?
                }
                Ok(cur)
            }
            Hir.Repetition { min, max, greedy, sub } => {
                self.compileRepetition(*min, *max, *greedy, &**sub, target)
            }
        }
    }

    func compileRepetition(
        &mut self,
        min: uint,
        max: Option<uint>,
        greedy: bool,
        sub: &Hir,
        target: uint32,
    ) -> Result<uint32> {
        var next = target
        match max {
            None => {
                // Tail is `sub*` (or `sub*?`).
                let splitId = self.add(State.Split { a: 0, b: 0 })?
                let bodyEntry = self.compileHir(sub, splitId)?
                if greedy {
                    self.states[splitId as uint] = State.Split { a: bodyEntry, b: next }
                } else {
                    self.states[splitId as uint] = State.Split { a: next, b: bodyEntry }
                }
                next = splitId
            }
            Some(mx) => {
                // Optional copies: `mx - min` times.
                var opt = mx - min
                while opt > 0 {
                    let bodyEntry = self.compileHir(sub, next)?
                    next = if greedy {
                        self.add(State.Split { a: bodyEntry, b: next })?
                    } else {
                        self.add(State.Split { a: next, b: bodyEntry })?
                    }
                    opt -= 1
                }
            }
        }
        // Required copies: `min` times.
        var req = min
        while req > 0 {
            next = self.compileHir(sub, next)?
            req -= 1
        }
        Ok(next)
    }

    /// Compiles a Unicode scalar class into a suffix-shared UTF-8 byte DAG,
    /// keeping large classes like `\p{L}` down to a compact set of `Sparse` states.
    func compileUnicodeClass(&mut self, ranges: &[(uint32, uint32)], target: uint32) -> Result<uint32> {
        if ranges.isEmpty() {
            return self.add(State.Sparse { transitions: Vec.new() })
        }
        let seqs = compileUtf8Ranges(ranges)
        if seqs.len() == 1 && seqs[0].len == 1 {
            return self.add(State.ByteRange {
                lo: seqs[0].bytes[0].lo,
                hi: seqs[0].bytes[0].hi,
                next: target,
            })
        }

        // Memoize single-byte tail states keyed by `(lo, hi, next)` -> stateId
        // so common continuation ranges like `[0x80..=0xBF] -> target` are shared!
        var cache: HashMap<uint64, uint32> = HashMap.new()
        var rootTransitions: Vec<(uint8, uint8, uint32)> = Vec.withCapacity(seqs.len())

        var i: uint = 0
        while i < seqs.len() {
            let seq = seqs[i]
            let n = seq.len as uint
            var next = target
            var k = n
            while k > 1 {
                k -= 1
                let r = seq.bytes[k]
                let key = ((r.lo as uint64) << 40) | ((r.hi as uint64) << 32) | (next as uint64)
                next = match cache.get(&key) {
                    Some(existing) => *existing
                    None => {
                        let st = self.add(State.ByteRange { lo: r.lo, hi: r.hi, next })?
                        cache.insert(key, st)
                        st
                    }
                }
            }
            let first = seq.bytes[0]
            rootTransitions.push((first.lo, first.hi, next))
            i += 1
        }

        // Merge adjacent root transitions that lead to the exact same `next` state.
        var merged: Vec<(uint8, uint8, uint32)> = Vec.withCapacity(rootTransitions.len())
        i = 0
        while i < rootTransitions.len() {
            let (lo, hi, nxt) = rootTransitions[i]
            if !merged.isEmpty() {
                let lastIdx = merged.len() - 1
                if merged[lastIdx].2 == nxt && (merged[lastIdx].1 as uint) + 1 >= (lo as uint) {
                    if hi > merged[lastIdx].1 {
                        merged[lastIdx].1 = hi
                    }
                    i += 1
                    continue
                }
            }
            merged.push((lo, hi, nxt))
            i += 1
        }

        if merged.len() == 1 {
            self.add(State.ByteRange { lo: merged[0].0, hi: merged[0].1, next: merged[0].2 })
        } else {
            self.add(State.Sparse { transitions: merged })
        }
    }

    /// Wraps `anchoredStart` with an unanchored lazy skip loop (`(?s:.)*?`)
    /// so `find` / `captures` only start matches at valid UTF-8 boundaries
    /// (in UTF-8 mode) or any byte (in raw bytes mode).
    func addUnanchoredPrefix(&mut self, anchoredStart: uint32, utf8Mode: bool) -> Result<uint32> {
        let splitId = self.add(State.Split { a: 0, b: 0 })?
        let skipOne = if utf8Mode {
            // Any valid UTF-8 code point: [0x00..=0xD7FF, 0xE000..=0x10FFFF]
            var anyChar: Vec<(uint32, uint32)> = Vec.new()
            anyChar.push((0, 0xD7FF))
            anyChar.push((0xE000, 0x10FFFF))
            self.compileUnicodeClass(anyChar.asSlice(), splitId)?
        } else {
            self.add(State.ByteRange { lo: 0, hi: 255, next: splitId })?
        }
        // Non-greedy: try `anchoredStart` first (`a`), else skip one char/byte (`b`).
        self.states[splitId as uint] = State.Split { a: anchoredStart, b: skipOne }
        Ok(splitId)
    }
}

internal func compileSingleNfa(
    hir: &Hir,
    captureCount: uint,
    captureNames: Vec<Option<string>>,
    utf8Mode: bool,
    sizeLimit: uint,
) -> Result<Nfa> {
    var c = NfaCompiler.new(sizeLimit)
    let matchState = c.add(State.Match { patternId: 0 })?
    let close0 = c.add(State.Capture { slot: 1, next: matchState })?
    let body = c.compileHir(hir, close0)?
    let startAnchored = c.add(State.Capture { slot: 0, next: body })?
    let anchored = isStartAnchored(hir)
    let startUnanchored = if anchored {
        startAnchored
    } else {
        c.addUnanchoredPrefix(startAnchored, utf8Mode)?
    }
    let byteClasses = ByteClasses.fromNfa(c.states.asSlice())
    Ok(Nfa {
        states: c.states,
        startAnchored,
        startUnanchored,
        patternCount: 1,
        slotCount: (captureCount + 1) * 2,
        captureNames,
        hasLook: c.hasLook,
        hasLookahead: c.hasLookahead,
        hasUnicodeWord: c.hasUnicodeWord,
        isAnchored: anchored,
        utf8Mode,
        byteClasses,
    })
}

internal func compileSetNfa(
    hirs: &[Hir],
    utf8Mode: bool,
    sizeLimit: uint,
) -> Result<Nfa> {
    var c = NfaCompiler.new(sizeLimit)
    if hirs.isEmpty() {
        let dead = c.add(State.Sparse { transitions: Vec.new() })?
        let byteClasses = ByteClasses.fromNfa(c.states.asSlice())
        return Ok(Nfa {
            states: c.states,
            startAnchored: dead,
            startUnanchored: dead,
            patternCount: 0,
            slotCount: 0,
            captureNames: Vec.new(),
            hasLook: false,
            hasLookahead: false,
            hasUnicodeWord: false,
            isAnchored: false,
            utf8Mode,
            byteClasses,
        })
    }

    var allAnchored = true
    var entries: Vec<uint32> = Vec.withCapacity(hirs.len())
    var i: uint = 0
    while i < hirs.len() {
        if !isStartAnchored(&hirs[i]) {
            allAnchored = false
        }
        let mState = c.add(State.Match { patternId: i as uint32 })?
        let entry = c.compileHir(&hirs[i], mState)?
        entries.push(entry)
        i += 1
    }

    // Build alternation chain over all pattern entries.
    var cur = entries[entries.len() - 1]
    var k = entries.len() - 1
    while k > 0 {
        k -= 1
        cur = c.add(State.Split { a: entries[k], b: cur })?
    }
    let startAnchored = cur
    let startUnanchored = if allAnchored {
        startAnchored
    } else {
        c.addUnanchoredPrefix(startAnchored, utf8Mode)?
    }
    let byteClasses = ByteClasses.fromNfa(c.states.asSlice())
    Ok(Nfa {
        states: c.states,
        startAnchored,
        startUnanchored,
        patternCount: hirs.len(),
        slotCount: 0,
        captureNames: Vec.new(),
        hasLook: c.hasLook,
        hasLookahead: c.hasLookahead,
        hasUnicodeWord: c.hasUnicodeWord,
        isAnchored: allAnchored,
        utf8Mode,
        byteClasses,
    })
}
