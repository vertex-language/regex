// Hybrid Lazy DFA (`dfa.vs`) with byte equivalence classes and a bounded state
// cache. Accelerates `isMatch` and `find` for look-free patterns while falling
// back cleanly to PikeVM if the cache budget is exceeded.

package regex

import { HashMap } from "collections"

const DFA_UNKNOWN: uint32 = 0
const DFA_DEAD: uint32 = 1
const DFA_FIRST_STATE: uint32 = 2

/// Result of a lazy DFA forward search.
internal enum DfaOutcome {
    /// Definitely no match in the haystack.
    NoMatch
    /// Found a match ending at `end`, with earliest possible start `candidateStart`.
    Matched(uint, uint)
    /// DFA cache overflowed or pattern not eligible; fall back to PikeVM.
    GiveUp
}

/// Bounded on-demand DFA transition cache.
internal struct LazyDfa {
    alphabetLen: uint
    maxStates: uint
    /// Flat transition table: `trans[stateId * alphabetLen + cls] = nextStateId`.
    trans: Vec<uint32>
    /// Whether `stateId` is an accepting match state.
    isMatch: Vec<bool>
    /// Ordered NFA state lists per DFA state (indexed by `stateId`).
    stateSets: Vec<Vec<uint32>>
    /// Reverse lookup from canonical state-set hash/key -> `stateId`.
    stateMap: HashMap<Vec<uint32>, uint32>
    startUnanchored: uint32
    startAnchored: uint32
    /// Scratch arrays for NFA epsilon closure.
    seen: Vec<uint32>
    epoch: uint32
}

implement LazyDfa {
    internal func new(nfa: &Nfa, dfaSizeLimit: uint) -> LazyDfa {
        let alphabetLen = nfa.byteClasses.alphabetLen()
        let bytesPerState = alphabetLen * 4 + 64
        var maxStates = dfaSizeLimit / bytesPerState
        if maxStates < 64 { maxStates = 64 }
        if maxStates > 65536 { maxStates = 65536 }

        var seen: Vec<uint32> = Vec.withCapacity(nfa.states.len())
        var i: uint = 0
        while i < nfa.states.len() {
            seen.push(0)
            i += 1
        }

        var dfa = LazyDfa {
            alphabetLen,
            maxStates,
            trans: Vec.new(),
            isMatch: Vec.new(),
            stateSets: Vec.new(),
            stateMap: HashMap.new(),
            startUnanchored: DFA_UNKNOWN,
            startAnchored: DFA_UNKNOWN,
            seen,
            epoch: 0,
        }
        dfa.reset()
        dfa
    }

    func reset(&mut self) {
        self.trans.clear()
        self.isMatch.clear()
        self.stateSets.clear()
        self.stateMap.clear()
        self.startUnanchored = DFA_UNKNOWN
        self.startAnchored = DFA_UNKNOWN

        // Reserve state 0 (UNKNOWN) and state 1 (DEAD).
        var s: uint = 0
        while s < 2 {
            self.isMatch.push(false)
            self.stateSets.push(Vec.new())
            var c: uint = 0
            while c < self.alphabetLen {
                self.trans.push(if s == 1 { DFA_DEAD } else { DFA_UNKNOWN })
                c += 1
            }
            s += 1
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

    /// Computes ordered leftmost-first epsilon closure of `roots` (stopping
    /// expansion once a `Match` state is seen, which encodes leftmost-first
    /// priority right into the DFA state!).
    func epsilonClosure(&mut self, nfa: &Nfa, roots: &[uint32]) -> (Vec<uint32>, bool) {
        let epoch = self.nextGen()
        var out: Vec<uint32> = Vec.new()
        var matched = false
        var stack: Vec<uint32> = Vec.new()

        var r: uint = 0
        while r < roots.len() {
            stack.push(roots[r])
            while let Some(sid) = stack.pop() {
                if self.seen[sid as uint] == epoch {
                    continue
                }
                self.seen[sid as uint] = epoch
                match &nfa.states[sid as uint] {
                    State.Split { a, b } => {
                        stack.push(*b)
                        stack.push(*a)
                    }
                    State.Capture { slot: _, next } => {
                        stack.push(*next)
                    }
                    State.Match { patternId: _ } => {
                        matched = true
                        // Leftmost-first: stop adding lower-priority NFA states.
                        return (out, true)
                    }
                    State.ByteRange { lo: _, hi: _, next: _ }
                    | State.Sparse { transitions: _ } => {
                        out.push(sid)
                    }
                    _ => {}
                }
            }
            r += 1
        }
        (out, matched)
    }

    func internState(&mut self, set: Vec<uint32>, matched: bool) -> Option<uint32> {
        if set.isEmpty() && !matched {
            return Some(DFA_DEAD)
        }
        // Encode match flag into key by appending sentinel `uint32.MAX` if matched.
        var key = set.clone()
        if matched {
            key.push(uint32.MAX)
        }
        if let Some(existing) = self.stateMap.get(&key) {
            return Some(*existing)
        }
        let nextId = self.isMatch.len() as uint32
        if (nextId as uint) >= self.maxStates {
            return None
        }
        self.isMatch.push(matched)
        self.stateSets.push(set)
        var c: uint = 0
        while c < self.alphabetLen {
            self.trans.push(DFA_UNKNOWN)
            c += 1
        }
        self.stateMap.insert(key, nextId)
        Some(nextId)
    }

    func ensureStart(&mut self, nfa: &Nfa, anchored: bool) -> Option<uint32> {
        if anchored {
            if self.startAnchored != DFA_UNKNOWN {
                return Some(self.startAnchored)
            }
            let roots = [nfa.startAnchored]
            let (set, matched) = self.epsilonClosure(nfa, &roots)
            let id = self.internState(set, matched)?
            self.startAnchored = id
            Some(id)
        } else {
            if self.startUnanchored != DFA_UNKNOWN {
                return Some(self.startUnanchored)
            }
            let roots = [nfa.startUnanchored]
            let (set, matched) = self.epsilonClosure(nfa, &roots)
            let id = self.internState(set, matched)?
            self.startUnanchored = id
            Some(id)
        }
    }

    func stepCompute(&mut self, nfa: &Nfa, stateId: uint32, byteVal: uint8, cls: uint) -> Option<uint32> {
        let existing = self.trans[(stateId as uint) * self.alphabetLen + cls]
        if existing != DFA_UNKNOWN {
            return Some(existing)
        }
        let nfaSet = self.stateSets[stateId as uint].clone()
        var targets: Vec<uint32> = Vec.new()
        var i: uint = 0
        while i < nfaSet.len() {
            let sid = nfaSet[i] as uint
            match &nfa.states[sid] {
                State.ByteRange { lo, hi, next } => {
                    if byteVal >= *lo && byteVal <= *hi {
                        targets.push(*next)
                    }
                }
                State.Sparse { transitions } => {
                    var t: uint = 0
                    while t < transitions.len() {
                        let (lo, hi, nxt) = transitions[t]
                        if byteVal >= lo && byteVal <= hi {
                            targets.push(nxt)
                        }
                        t += 1
                    }
                }
                _ => {}
            }
            i += 1
        }
        let (nextSet, matched) = self.epsilonClosure(nfa, targets.asSlice())
        let nextId = self.internState(nextSet, matched)?
        self.trans[(stateId as uint) * self.alphabetLen + cls] = nextId
        Some(nextId)
    }

    /// Fast forward `isMatch` scan over `haystack[start..]`.
    internal func isMatch(
        &mut self,
        nfa: &Nfa,
        prefilter: &Prefilter,
        haystack: &[uint8],
        start: uint,
        anchored: bool,
    ) -> Option<bool> {
        if nfa.hasLook || nfa.hasLookahead {
            return None
        }
        let isAnch = anchored || nfa.isAnchored
        let Some(startState) = self.ensureStart(nfa, isAnch) else {
            return None
        }
        var at = start
        if !isAnch && !prefilter.isNone() {
            match prefilter.find(haystack, at) {
                Some(pos) => { at = pos }
                None => return Some(false)
            }
        }
        var state = startState
        if self.isMatch[state as uint] {
            return Some(true)
        }
        let len = haystack.len()
        while at < len {
            if !isAnch && state == startState && !prefilter.isNone() {
                match prefilter.find(haystack, at) {
                    Some(pos) => { at = pos }
                    None => return Some(false)
                }
            }
            let b = haystack[at]
            let cls = nfa.byteClasses.get(b)
            var next = self.trans[(state as uint) * self.alphabetLen + cls]
            if next == DFA_UNKNOWN {
                match self.stepCompute(nfa, state, b, cls) {
                    Some(n) => { next = n }
                    None => return None
                }
            }
            if next == DFA_DEAD {
                return Some(false)
            }
            state = next
            at += 1
            if self.isMatch[state as uint] {
                return Some(true)
            }
        }
        Some(false)
    }

    /// Fast forward `find` scan: returns `DfaOutcome.NoMatch` quickly if absent,
    /// or `DfaOutcome.Matched(candidateStart, matchEnd)` with the exact match end
    /// and a tight `candidateStart <= realStart` bound for PikeVM refinement.
    internal func findBounds(
        &mut self,
        nfa: &Nfa,
        prefilter: &Prefilter,
        haystack: &[uint8],
        start: uint,
        anchored: bool,
    ) -> DfaOutcome {
        if nfa.hasLook || nfa.hasLookahead {
            return DfaOutcome.GiveUp
        }
        let isAnch = anchored || nfa.isAnchored
        let Some(startState) = self.ensureStart(nfa, isAnch) else {
            return DfaOutcome.GiveUp
        }
        var at = start
        if !isAnch && !prefilter.isNone() {
            match prefilter.find(haystack, at) {
                Some(pos) => { at = pos }
                None => return DfaOutcome.NoMatch
            }
        }
        var state = startState
        var candidateStart = at
        var bestEnd: Option<uint> = None
        if self.isMatch[state as uint] {
            bestEnd = Some(at)
        }

        let len = haystack.len()
        while at < len {
            if !isAnch && bestEnd.isNone() && state == startState {
                if !prefilter.isNone() {
                    match prefilter.find(haystack, at) {
                        Some(pos) => { at = pos }
                        None => return DfaOutcome.NoMatch
                    }
                }
                candidateStart = at
            }
            let b = haystack[at]
            let cls = nfa.byteClasses.get(b)
            var next = self.trans[(state as uint) * self.alphabetLen + cls]
            if next == DFA_UNKNOWN {
                match self.stepCompute(nfa, state, b, cls) {
                    Some(n) => { next = n }
                    None => return DfaOutcome.GiveUp
                }
            }
            if next == DFA_DEAD {
                break
            }
            state = next
            at += 1
            if self.isMatch[state as uint] {
                bestEnd = Some(at)
            }
        }

        match bestEnd {
            Some(e) => DfaOutcome.Matched(candidateStart, e)
            None => DfaOutcome.NoMatch
        }
    }
}
