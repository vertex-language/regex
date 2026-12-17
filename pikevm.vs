// Linear-time Thompson NFA simulator (`pikevm.vs`) with leftmost-first
// capture group tracking, Unicode word boundaries, and O(1) single-class
// lookahead assertions.

package regex

/// Sentinel for an unset capture slot.
internal const UNSET_SLOT: int = -1

/// A single active NFA thread carrying its capture slot positions.
struct Thread {
    state: uint32
    slots: Vec<int>
}

/// Reusable scratch memory for PikeVM execution (avoids per-call allocations).
internal struct PikeCache {
    seen: Vec<uint32>
    epoch: uint32
    curr: Vec<Thread>
    next: Vec<Thread>
    stack: Vec<Thread>
}

implement PikeCache {
    internal func new(stateCount: uint) -> PikeCache {
        var seen: Vec<uint32> = Vec.withCapacity(stateCount)
        var i: uint = 0
        while i < stateCount {
            seen.push(0)
            i += 1
        }
        PikeCache {
            seen,
            epoch: 0,
            curr: Vec.new(),
            next: Vec.new(),
            stack: Vec.new(),
        }
    }

    func nextGen(&mut self) -> uint32 {
        self.epoch = self.epoch.wrappingAdd(1)
        if self.epoch == 0 {
            var i: uint = 0
            while i < self.seen.len() {
                self.seen[i] = 0
                i += 1
            }
            self.epoch = 1
        }
        self.epoch
    }
}

/// Decodes one UTF-8 scalar starting at `bytes[pos]`. Returns `None` at EOF or invalid UTF-8.
internal func decodeUtf8At(bytes: &[uint8], pos: uint) -> Option<uint32> {
    if pos >= bytes.len() {
        return None
    }
    let b0 = bytes[pos] as uint32
    if b0 < 0x80 {
        return Some(b0)
    }
    if b0 < 0xC2 {
        return None
    }
    if b0 < 0xE0 {
        if pos + 1 >= bytes.len() { return None }
        let b1 = bytes[pos + 1] as uint32
        return Some(((b0 & 0x1F) << 6) | (b1 & 0x3F))
    }
    if b0 < 0xF0 {
        if pos + 2 >= bytes.len() { return None }
        let b1 = bytes[pos + 1] as uint32
        let b2 = bytes[pos + 2] as uint32
        return Some(((b0 & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F))
    }
    if pos + 3 >= bytes.len() { return None }
    let b1 = bytes[pos + 1] as uint32
    let b2 = bytes[pos + 2] as uint32
    let b3 = bytes[pos + 3] as uint32
    Some(((b0 & 0x07) << 18) | ((b1 & 0x3F) << 12) | ((b2 & 0x3F) << 6) | (b3 & 0x3F))
}

/// Decodes the UTF-8 scalar immediately preceding `pos`.
internal func decodeUtf8Before(bytes: &[uint8], pos: uint) -> Option<uint32> {
    if pos == 0 {
        return None
    }
    var start = pos - 1
    var back: uint = 0
    while start > 0 && back < 3 && (bytes[start] & 0xC0) == 0x80 {
        start -= 1
        back += 1
    }
    decodeUtf8At(bytes, start)
}

internal func inScalarRanges(ranges: &[(uint32, uint32)], cp: uint32) -> bool {
    var lo: uint = 0
    var hi = ranges.len()
    while lo < hi {
        let mid = (lo + hi) / 2
        let (s, e) = ranges[mid]
        if cp < s {
            hi = mid
        } else if cp > e {
            lo = mid + 1
        } else {
            return true
        }
    }
    false
}

internal func inByteRanges(ranges: &[(uint8, uint8)], b: uint8) -> bool {
    var lo: uint = 0
    var hi = ranges.len()
    while lo < hi {
        let mid = (lo + hi) / 2
        let (s, e) = ranges[mid]
        if b < s {
            hi = mid
        } else if b > e {
            lo = mid + 1
        } else {
            return true
        }
    }
    false
}

internal func evalLook(kind: LookKind, haystack: &[uint8], at: uint) -> bool {
    match kind {
        LookKind.StartText => at == 0
        LookKind.EndText => at == haystack.len()
        LookKind.StartLine => at == 0 || haystack[at - 1] == b'\n'
        LookKind.EndLine => at == haystack.len() || haystack[at] == b'\n'
        LookKind.WordAscii => {
            let prev = at > 0 && isAsciiWordByte(haystack[at - 1] as uint32)
            let next = at < haystack.len() && isAsciiWordByte(haystack[at] as uint32)
            prev != next
        }
        LookKind.NotWordAscii => {
            let prev = at > 0 && isAsciiWordByte(haystack[at - 1] as uint32)
            let next = at < haystack.len() && isAsciiWordByte(haystack[at] as uint32)
            prev == next
        }
        LookKind.WordUnicode => {
            let prev = match decodeUtf8Before(haystack, at) {
                Some(cp) => isUnicodeWordChar(cp)
                None => false
            }
            let next = match decodeUtf8At(haystack, at) {
                Some(cp) => isUnicodeWordChar(cp)
                None => false
            }
            prev != next
        }
        LookKind.NotWordUnicode => {
            let prev = match decodeUtf8Before(haystack, at) {
                Some(cp) => isUnicodeWordChar(cp)
                None => false
            }
            let next = match decodeUtf8At(haystack, at) {
                Some(cp) => isUnicodeWordChar(cp)
                None => false
            }
            prev == next
        }
    }
}

internal func evalLookahead(positive: bool, target: &LookaheadTarget, haystack: &[uint8], at: uint) -> bool {
    let matched = match target {
        LookaheadTarget.ByteClass(ranges) => {
            at < haystack.len() && inByteRanges(ranges.asSlice(), haystack[at])
        }
        LookaheadTarget.UnicodeClass(ranges) => {
            match decodeUtf8At(haystack, at) {
                Some(cp) => inScalarRanges(ranges.asSlice(), cp)
                None => false
            }
        }
    }
    if positive { matched } else { !matched }
}

func makeEmptySlots(n: uint) -> Vec<int> {
    var v: Vec<int> = Vec.withCapacity(n)
    var i: uint = 0
    while i < n {
        v.push(UNSET_SLOT)
        i += 1
    }
    v
}

/// Computes iterative epsilon closure of `(startState, slots)` at byte position `at`,
/// appending reachable consuming or `Match` states into `dst`.
func epsilonClosure(
    nfa: &Nfa,
    cache: &mut PikeCache,
    epoch: uint32,
    startState: uint32,
    slots: Vec<int>,
    haystack: &[uint8],
    at: uint,
    toNext: bool,
    recordCaptures: bool,
) {
    cache.stack.clear()
    cache.stack.push(Thread { state: startState, slots })
    while let Some(th) = cache.stack.pop() {
        let sid = th.state as uint
        if cache.seen[sid] == epoch {
            continue
        }
        cache.seen[sid] = epoch

        match &nfa.states[sid] {
            State.Split { a, b } => {
                // Push `b` first so `a` is popped first (leftmost-first priority).
                cache.stack.push(Thread { state: *b, slots: th.slots.clone() })
                cache.stack.push(Thread { state: *a, slots: th.slots })
            }
            State.Capture { slot, next } => {
                var newSlots = th.slots
                if recordCaptures && (*slot as uint) < newSlots.len() {
                    newSlots[*slot as uint] = at as int
                }
                cache.stack.push(Thread { state: *next, slots: newSlots })
            }
            State.Look { kind, next } => {
                if evalLook(*kind, haystack, at) {
                    cache.stack.push(Thread { state: *next, slots: th.slots })
                }
            }
            State.Lookahead { positive, target, next } => {
                if evalLookahead(*positive, target, haystack, at) {
                    cache.stack.push(Thread { state: *next, slots: th.slots })
                }
            }
            State.ByteRange { lo: _, hi: _, next: _ }
            | State.Sparse { transitions: _ }
            | State.Match { patternId: _ } => {
                if toNext {
                    cache.next.push(th)
                } else {
                    cache.curr.push(th)
                }
            }
        }
    }
}

/// Executes PikeVM on `haystack[start..end]` with full leftmost-first semantics.
///
/// - When `recordCaptures` is `true`, returns all capture slots (`slotCount`).
/// - When `recordCaptures` is `false`, returns only `[start, end]` (2 slots).
/// - When `anchored` is `true`, matches must begin at `start`.
internal func pikeVmSearch(
    nfa: &Nfa,
    prefilter: &Prefilter,
    cache: &mut PikeCache,
    haystack: &[uint8],
    start: uint,
    end: uint,
    anchored: bool,
    recordCaptures: bool,
) -> Option<Vec<int>> {
    if start > end || end > haystack.len() {
        return None
    }
    let slice = &haystack[..end]
    let slotLen = if recordCaptures { nfa.slotCount } else { 2 }
    var at = start

    if !anchored && !nfa.isAnchored && !prefilter.isNone() {
        match prefilter.find(slice, at) {
            Some(pos) => { at = pos }
            None => return None
        }
    }

    let entry = if anchored || nfa.isAnchored {
        nfa.startAnchored
    } else {
        nfa.startUnanchored
    }

    cache.curr.clear()
    cache.next.clear()
    var bestSlots: Option<Vec<int>> = None

    let g0 = cache.nextGen()
    epsilonClosure(nfa, cache, g0, entry, makeEmptySlots(slotLen), slice, at, false, true)

    loop {
        if cache.curr.isEmpty() {
            if bestSlots.isSome() || anchored || nfa.isAnchored || at >= end {
                break
            }
            // Fast-forward using literal prefilter whenever no active threads remain.
            if !prefilter.isNone() {
                match prefilter.find(slice, at) {
                    Some(pos) => {
                        at = pos
                        let g = cache.nextGen()
                        epsilonClosure(nfa, cache, g, entry, makeEmptySlots(slotLen), slice, at, false, true)
                        continue
                    }
                    None => break
                }
            }
            break
        }

        let gNext = cache.nextGen()
        cache.next.clear()
        let hasByte = at < end
        let byteVal: uint8 = if hasByte { slice[at] } else { 0 }

        var i: uint = 0
        while i < cache.curr.len() {
            let sid = cache.curr[i].state as uint
            match &nfa.states[sid] {
                State.Match { patternId: _ } => {
                    bestSlots = Some(cache.curr[i].slots.clone())
                    // Leftmost-first: drop all lower-priority threads in `curr`.
                    break
                }
                State.ByteRange { lo, hi, next } => {
                    if hasByte && byteVal >= *lo && byteVal <= *hi {
                        let s = cache.curr[i].slots.clone()
                        epsilonClosure(nfa, cache, gNext, *next, s, slice, at + 1, true, true)
                    }
                }
                State.Sparse { transitions } => {
                    if hasByte {
                        var t: uint = 0
                        while t < transitions.len() {
                            let (lo, hi, nxt) = transitions[t]
                            if byteVal >= lo && byteVal <= hi {
                                let s = cache.curr[i].slots.clone()
                                epsilonClosure(nfa, cache, gNext, nxt, s, slice, at + 1, true, true)
                            }
                            t += 1
                        }
                    }
                }
                _ => {}
            }
            i += 1
        }

        // Swap `curr` and `next` without reallocating.
        cache.curr.clear()
        var j: uint = 0
        while j < cache.next.len() {
            let th = Thread { state: cache.next[j].state, slots: cache.next[j].slots.clone() }
            cache.curr.push(th)
            j += 1
        }
        cache.next.clear()

        if !hasByte {
            break
        }
        at += 1

        // If we already found a match and no higher-priority threads survived, we're done!
        if bestSlots.isSome() && cache.curr.isEmpty() {
            break
        }
    }

    bestSlots
}

/// Single-pass multi-pattern search for `RegexSet`, populating `matched[i]` for
/// every pattern that matches anywhere in `haystack`.
internal func pikeVmMatchSet(
    nfa: &Nfa,
    cache: &mut PikeCache,
    haystack: &[uint8],
    matched: &mut [bool],
) -> bool {
    if nfa.patternCount == 0 {
        return false
    }
    var any = false
    var remaining = nfa.patternCount
    let entry = if nfa.isAnchored { nfa.startAnchored } else { nfa.startUnanchored }

    cache.curr.clear()
    cache.next.clear()
    let g0 = cache.nextGen()
    epsilonClosure(nfa, cache, g0, entry, Vec.new(), haystack, 0, false, false)

    var at: uint = 0
    loop {
        if cache.curr.isEmpty() || remaining == 0 {
            break
        }
        let gNext = cache.nextGen()
        cache.next.clear()
        let hasByte = at < haystack.len()
        let byteVal: uint8 = if hasByte { haystack[at] } else { 0 }

        var i: uint = 0
        while i < cache.curr.len() {
            let sid = cache.curr[i].state as uint
            match &nfa.states[sid] {
                State.Match { patternId } => {
                    let pid = *patternId as uint
                    if pid < matched.len() && !matched[pid] {
                        matched[pid] = true
                        any = true
                        remaining -= 1
                    }
                }
                State.ByteRange { lo, hi, next } => {
                    if hasByte && byteVal >= *lo && byteVal <= *hi {
                        epsilonClosure(nfa, cache, gNext, *next, Vec.new(), haystack, at + 1, true, false)
                    }
                }
                State.Sparse { transitions } => {
                    if hasByte {
                        var t: uint = 0
                        while t < transitions.len() {
                            let (lo, hi, nxt) = transitions[t]
                            if byteVal >= lo && byteVal <= hi {
                                epsilonClosure(nfa, cache, gNext, nxt, Vec.new(), haystack, at + 1, true, false)
                            }
                            t += 1
                        }
                    }
                }
                _ => {}
            }
            i += 1
        }

        cache.curr.clear()
        var j: uint = 0
        while j < cache.next.len() {
            cache.curr.push(Thread { state: cache.next[j].state, slots: Vec.new() })
            j += 1
        }
        cache.next.clear()

        if !hasByte {
            break
        }
        at += 1
    }
    any
}
