// Literal prefix prefilter using libc `memchr` (`prefilter.vs`).

package regex

unsafe extern "C" {
    func memchr(s: *const uint8, c: c_int, n: uint) -> *const uint8
}

@derive(Clone, Debug)
internal enum Prefilter {
    None
    SingleByte(uint8)
    Literal(Vec<uint8>)
}

implement Prefilter {
    internal func fromPrefix(prefix: Vec<uint8>) -> Prefilter {
        if prefix.isEmpty() {
            Prefilter.None
        } else if prefix.len() == 1 {
            Prefilter.SingleByte(prefix[0])
        } else {
            Prefilter.Literal(prefix)
        }
    }

    internal func isNone(&self) -> bool {
        match self {
            Prefilter.None => true
            _ => false
        }
    }

    /// Finds the next byte index `>= at` in `haystack` where the literal prefix occurs.
    internal func find(&self, haystack: &[uint8], at: uint) -> Option<uint> {
        if at >= haystack.len() {
            return None
        }
        match self {
            Prefilter.None => Some(at)
            Prefilter.SingleByte(needle) => findByte(haystack, *needle, at)
            Prefilter.Literal(needle) => findSlice(haystack, needle.asSlice(), at)
        }
    }
}

internal func findByte(haystack: &[uint8], needle: uint8, at: uint) -> Option<uint> {
    if at >= haystack.len() {
        return None
    }
    let rem = haystack.len() - at
    let base = haystack.asPtr()
    let found = unsafe { memchr(base.add(at), needle as c_int, rem) }
    if found.isNull() {
        None
    } else {
        Some((found as uint) - (base as uint))
    }
}

internal func findSlice(haystack: &[uint8], needle: &[uint8], var at: uint) -> Option<uint> {
    let nLen = needle.len()
    if nLen == 0 {
        return Some(at)
    }
    if at + nLen > haystack.len() {
        return None
    }
    let first = needle[0]
    let last = needle[nLen - 1]
    let maxStart = haystack.len() - nLen
    while at <= maxStart {
        let Some(pos) = findByte(haystack, first, at) else {
            return None
        }
        if pos > maxStart {
            return None
        }
        if haystack[pos + nLen - 1] == last {
            var matched = true
            var k: uint = 1
            while k + 1 < nLen {
                if haystack[pos + k] != needle[k] {
                    matched = false
                    break
                }
                k += 1
            }
            if matched {
                return Some(pos)
            }
        }
        at = pos + 1
    }
    None
}
