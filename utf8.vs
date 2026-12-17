// Unicode scalar range -> UTF-8 byte-sequence automaton compiler (`utf8.vs`).
//
// Splits any inclusive Unicode scalar range `[lo..=hi]` into a minimal sequence
// of 1- to 4-byte UTF-8 byte ranges so the NFA/DFA can match UTF-8 bytes
// directly without decoding code points on every transition.

package regex

@derive(Clone, Copy, PartialEq, Eq, Debug)
internal struct Utf8Range {
    lo: uint8
    hi: uint8
}

@derive(Clone, Copy, PartialEq, Eq, Debug)
internal struct Utf8Seq {
    len: uint8
    bytes: [Utf8Range; 4]
}

implement Utf8Seq {
    func one(r0: Utf8Range) -> Utf8Seq {
        let z = Utf8Range { lo: 0, hi: 0 }
        Utf8Seq { len: 1, bytes: [r0, z, z, z] }
    }

    func two(r0: Utf8Range, r1: Utf8Range) -> Utf8Seq {
        let z = Utf8Range { lo: 0, hi: 0 }
        Utf8Seq { len: 2, bytes: [r0, r1, z, z] }
    }

    func three(r0: Utf8Range, r1: Utf8Range, r2: Utf8Range) -> Utf8Seq {
        let z = Utf8Range { lo: 0, hi: 0 }
        Utf8Seq { len: 3, bytes: [r0, r1, r2, z] }
    }

    func four(r0: Utf8Range, r1: Utf8Range, r2: Utf8Range, r3: Utf8Range) -> Utf8Seq {
        Utf8Seq { len: 4, bytes: [r0, r1, r2, r3] }
    }
}

func encodeScalarUtf8(cp: uint32, out: &mut [uint8; 4]) -> uint {
    if cp <= 0x7F {
        out[0] = cp as uint8
        1
    } else if cp <= 0x7FF {
        out[0] = (0xC0 | (cp >> 6)) as uint8
        out[1] = (0x80 | (cp & 0x3F)) as uint8
        2
    } else if cp <= 0xFFFF {
        out[0] = (0xE0 | (cp >> 12)) as uint8
        out[1] = (0x80 | ((cp >> 6) & 0x3F)) as uint8
        out[2] = (0x80 | (cp & 0x3F)) as uint8
        3
    } else {
        out[0] = (0xF0 | (cp >> 18)) as uint8
        out[1] = (0x80 | ((cp >> 12) & 0x3F)) as uint8
        out[2] = (0x80 | ((cp >> 6) & 0x3F)) as uint8
        out[3] = (0x80 | (cp & 0x3F)) as uint8
        4
    }
}

func maxScalarOfUtf8Len(len: uint) -> uint32 {
    if len == 1 { 0x7F }
    else if len == 2 { 0x7FF }
    else if len == 3 { 0xFFFF }
    else { 0x10FFFF }
}

func utf8ByteLen(cp: uint32) -> uint {
    if cp <= 0x7F { 1 }
    else if cp <= 0x7FF { 2 }
    else if cp <= 0xFFFF { 3 }
    else { 4 }
}

/// Converts a sorted list of non-surrogate Unicode scalar ranges `[lo..=hi]`
/// into UTF-8 byte-range sequences.
internal func compileUtf8Ranges(ranges: &[(uint32, uint32)]) -> Vec<Utf8Seq> {
    var out: Vec<Utf8Seq> = Vec.new()
    var stack: Vec<(uint32, uint32)> = Vec.new()

    // Push in reverse so output stays in ascending order.
    var idx = ranges.len()
    while idx > 0 {
        idx -= 1
        stack.push(ranges[idx])
    }

    while let Some((start, end)) = stack.pop() {
        if start > end {
            continue
        }
        // Split across surrogate gap [0xD800..=0xDFFF] just in case.
        if start < 0xD800 && end >= 0xD800 {
            if end > 0xDFFF {
                stack.push((0xE000, end))
            }
            stack.push((start, 0xD7FF))
            continue
        }
        if start >= 0xD800 && start <= 0xDFFF {
            if end > 0xDFFF {
                stack.push((0xE000, end))
            }
            continue
        }

        // Split across UTF-8 byte length boundaries.
        let sLen = utf8ByteLen(start)
        let eLen = utf8ByteLen(end)
        if sLen != eLen {
            let split = maxScalarOfUtf8Len(sLen)
            stack.push((split + 1, end))
            stack.push((start, split))
            continue
        }

        // Equal UTF-8 byte length: check if directly representable as one Utf8Seq.
        var sBytes: [uint8; 4] = [0; 4]
        var eBytes: [uint8; 4] = [0; 4]
        let n = encodeScalarUtf8(start, &mut sBytes)
        let _ = encodeScalarUtf8(end, &mut eBytes)

        if n == 1 {
            out.push(Utf8Seq.one(Utf8Range { lo: sBytes[0], hi: eBytes[0] }))
            continue
        }

        // Split at continuation byte boundaries from least-significant byte upward.
        var didSplit = false
        var i: uint = 1
        while i < n {
            let mask: uint32 = (1 << (6 * i)) - 1
            if (start & mask) != 0 {
                let split = start | mask
                if split < end {
                    stack.push((split + 1, end))
                    stack.push((start, split))
                    didSplit = true
                    break
                }
            }
            if (end & mask) != mask {
                let aligned = end & !mask
                if aligned > start {
                    let split = aligned - 1
                    stack.push((aligned, end))
                    stack.push((start, split))
                    didSplit = true
                    break
                }
            }
            i += 1
        }
        if didSplit {
            continue
        }

        // Now `start..=end` is aligned and representable as a single byte-range tuple!
        if n == 2 {
            out.push(Utf8Seq.two(
                Utf8Range { lo: sBytes[0], hi: eBytes[0] },
                Utf8Range { lo: sBytes[1], hi: eBytes[1] },
            ))
        } else if n == 3 {
            out.push(Utf8Seq.three(
                Utf8Range { lo: sBytes[0], hi: eBytes[0] },
                Utf8Range { lo: sBytes[1], hi: eBytes[1] },
                Utf8Range { lo: sBytes[2], hi: eBytes[2] },
            ))
        } else {
            out.push(Utf8Seq.four(
                Utf8Range { lo: sBytes[0], hi: eBytes[0] },
                Utf8Range { lo: sBytes[1], hi: eBytes[1] },
                Utf8Range { lo: sBytes[2], hi: eBytes[2] },
                Utf8Range { lo: sBytes[3], hi: eBytes[3] },
            ))
        }
    }
    out
}
