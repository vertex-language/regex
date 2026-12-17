// High-level Intermediate Representation (HIR) + character/byte range algebra
// + literal prefix extraction (`hir.vs`).

package regex

@derive(Clone, Copy, PartialEq, Eq, Debug)
internal enum LookKind {
    StartText
    EndText
    StartLine
    EndLine
    WordAscii
    NotWordAscii
    WordUnicode
    NotWordUnicode
}

/// Target of a single-codepoint / single-byte lookahead assertion `(?=C)` / `(?!C)`.
@derive(Clone, Debug)
internal enum LookaheadTarget {
    UnicodeClass(Vec<(uint32, uint32)>)
    ByteClass(Vec<(uint8, uint8)>)
}

@derive(Clone, Debug)
internal enum Hir {
    Empty
    Byte(uint8)
    ByteClass(Vec<(uint8, uint8)>)
    UnicodeClass(Vec<(uint32, uint32)>)
    Look(LookKind)
    Lookahead(bool, LookaheadTarget)
    Capture(uint, Option<string>, Box<Hir>)
    Concat(Vec<Hir>)
    Alt(Vec<Hir>)
    Repetition {
        min: uint
        max: Option<uint>
        greedy: bool
        sub: Box<Hir>
    }
}

// --- Sorted range algebra for Unicode scalars (`(uint32, uint32)`) ---

internal func normalizeScalarRanges(var ranges: Vec<(uint32, uint32)>) -> Vec<(uint32, uint32)> {
    // Drop surrogates [0xD800..=0xDFFF] and clamp to 0x10FFFF.
    var clean: Vec<(uint32, uint32)> = Vec.withCapacity(ranges.len())
    var i: uint = 0
    while i < ranges.len() {
        var (lo, hi) = ranges[i]
        if hi > 0x10FFFF { hi = 0x10FFFF }
        if lo > hi {
            i += 1
            continue
        }
        if hi < 0xD800 || lo > 0xDFFF {
            clean.push((lo, hi))
        } else {
            if lo < 0xD800 {
                clean.push((lo, 0xD7FF))
            }
            if hi > 0xDFFF {
                clean.push((0xE000, hi))
            }
        }
        i += 1
    }
    if clean.len() <= 1 {
        return clean
    }
    sortScalarRanges(&mut clean)
    var out: Vec<(uint32, uint32)> = Vec.withCapacity(clean.len())
    var cur = clean[0]
    i = 1
    while i < clean.len() {
        let (lo, hi) = clean[i]
        if lo <= cur.1 + 1 {
            if hi > cur.1 {
                cur.1 = hi
            }
        } else {
            out.push(cur)
            cur = (lo, hi)
        }
        i += 1
    }
    out.push(cur)
    out
}

func sortScalarRanges(v: &mut Vec<(uint32, uint32)>) {
    // Iterative quicksort / insertion sort (no recursion depth issues on large Unicode tables).
    let n = v.len()
    if n <= 1 {
        return
    }
    var stack: Vec<(uint, uint)> = Vec.new()
    stack.push((0, n - 1))
    while let Some((lo, hi)) = stack.pop() {
        if hi <= lo {
            continue
        }
        if hi - lo <= 16 {
            var i = lo + 1
            while i <= hi {
                let key = v[i]
                var j = i
                while j > lo && (v[j - 1].0 > key.0 || (v[j - 1].0 == key.0 && v[j - 1].1 > key.1)) {
                    v[j] = v[j - 1]
                    j -= 1
                }
                v[j] = key
                i += 1
            }
            continue
        }
        let mid = lo + (hi - lo) / 2
        let pivot = v[mid]
        var i = lo
        var j = hi
        while i <= j {
            while v[i].0 < pivot.0 || (v[i].0 == pivot.0 && v[i].1 < pivot.1) { i += 1 }
            while v[j].0 > pivot.0 || (v[j].0 == pivot.0 && v[j].1 > pivot.1) { j -= 1 }
            if i <= j {
                let tmp = v[i]
                v[i] = v[j]
                v[j] = tmp
                i += 1
                if j == 0 { break }
                j -= 1
            }
        }
        if lo < j { stack.push((lo, j)) }
        if i < hi { stack.push((i, hi)) }
    }
}

internal func negateScalarRanges(ranges: &[(uint32, uint32)]) -> Vec<(uint32, uint32)> {
    var out: Vec<(uint32, uint32)> = Vec.new()
    var cur: uint32 = 0
    var i: uint = 0
    while i < ranges.len() {
        let (lo, hi) = ranges[i]
        if cur < lo {
            out.push((cur, lo - 1))
        }
        if hi >= 0x10FFFF {
            return normalizeScalarRanges(out)
        }
        cur = hi + 1
        i += 1
    }
    if cur <= 0x10FFFF {
        out.push((cur, 0x10FFFF))
    }
    normalizeScalarRanges(out)
}

internal func intersectScalarRanges(a: &[(uint32, uint32)], b: &[(uint32, uint32)]) -> Vec<(uint32, uint32)> {
    var out: Vec<(uint32, uint32)> = Vec.new()
    var i: uint = 0
    var j: uint = 0
    while i < a.len() && j < b.len() {
        let lo = if a[i].0 > b[j].0 { a[i].0 } else { b[j].0 }
        let hi = if a[i].1 < b[j].1 { a[i].1 } else { b[j].1 }
        if lo <= hi {
            out.push((lo, hi))
        }
        if a[i].1 < b[j].1 {
            i += 1
        } else {
            j += 1
        }
    }
    out
}

internal func caseFoldScalarRanges(ranges: &[(uint32, uint32)], unicode: bool) -> Vec<(uint32, uint32)> {
    var expanded: Vec<(uint32, uint32)> = Vec.withCapacity(ranges.len() * 2)
    var i: uint = 0
    while i < ranges.len() {
        let (lo, hi) = ranges[i]
        if unicode {
            caseFoldRangeInto(lo, hi, &mut expanded)
        } else {
            expanded.push((lo, hi))
            let uLo = if lo > 0x41 { lo } else { 0x41 }
            let uHi = if hi < 0x5A { hi } else { 0x5A }
            if uLo <= uHi { expanded.push((uLo + 32, uHi + 32)) }
            let lLo = if lo > 0x61 { lo } else { 0x61 }
            let lHi = if hi < 0x7A { hi } else { 0x7A }
            if lLo <= lHi { expanded.push((lLo - 32, lHi - 32)) }
        }
        i += 1
    }
    normalizeScalarRanges(expanded)
}

internal func scalarRangesFromFlat(table: &[uint32]) -> Vec<(uint32, uint32)> {
    let pairs = table.len() / 2
    var out: Vec<(uint32, uint32)> = Vec.withCapacity(pairs)
    var i: uint = 0
    while i < pairs {
        out.push((table[2 * i], table[2 * i + 1]))
        i += 1
    }
    out
}

// --- Sorted range algebra for raw bytes (`(uint8, uint8)`) ---

internal func normalizeByteRanges(var ranges: Vec<(uint8, uint8)>) -> Vec<(uint8, uint8)> {
    var bits: [bool; 256] = [false; 256]
    var i: uint = 0
    while i < ranges.len() {
        let (lo, hi) = ranges[i]
        var b = lo as uint
        let end = hi as uint
        while b <= end {
            bits[b] = true
            b += 1
        }
        i += 1
    }
    var out: Vec<(uint8, uint8)> = Vec.new()
    var b: uint = 0
    while b < 256 {
        if bits[b] {
            let start = b as uint8
            while b + 1 < 256 && bits[b + 1] {
                b += 1
            }
            out.push((start, b as uint8))
        }
        b += 1
    }
    out
}

internal func negateByteRanges(ranges: &[(uint8, uint8)]) -> Vec<(uint8, uint8)> {
    var bits: [bool; 256] = [true; 256]
    var i: uint = 0
    while i < ranges.len() {
        var b = ranges[i].0 as uint
        let end = ranges[i].1 as uint
        while b <= end {
            bits[b] = false
            b += 1
        }
        i += 1
    }
    var out: Vec<(uint8, uint8)> = Vec.new()
    var b: uint = 0
    while b < 256 {
        if bits[b] {
            let start = b as uint8
            while b + 1 < 256 && bits[b + 1] {
                b += 1
            }
            out.push((start, b as uint8))
        }
        b += 1
    }
    out
}

internal func intersectByteRanges(a: &[(uint8, uint8)], b: &[(uint8, uint8)]) -> Vec<(uint8, uint8)> {
    var out: Vec<(uint8, uint8)> = Vec.new()
    var i: uint = 0
    var j: uint = 0
    while i < a.len() && j < b.len() {
        let lo = if a[i].0 > b[j].0 { a[i].0 } else { b[j].0 }
        let hi = if a[i].1 < b[j].1 { a[i].1 } else { b[j].1 }
        if lo <= hi {
            out.push((lo, hi))
        }
        if a[i].1 < b[j].1 { i += 1 } else { j += 1 }
    }
    out
}

internal func caseFoldByteRanges(ranges: &[(uint8, uint8)]) -> Vec<(uint8, uint8)> {
    var out: Vec<(uint8, uint8)> = Vec.withCapacity(ranges.len() * 2)
    var i: uint = 0
    while i < ranges.len() {
        let (lo, hi) = ranges[i]
        out.push((lo, hi))
        let uLo = if lo > 0x41 { lo } else { 0x41 }
        let uHi = if hi < 0x5A { hi } else { 0x5A }
        if uLo <= uHi { out.push((uLo + 32, uHi + 32)) }
        let lLo = if lo > 0x61 { lo } else { 0x61 }
        let lHi = if hi < 0x7A { hi } else { 0x7A }
        if lLo <= lHi { out.push((lLo - 32, lHi - 32)) }
        i += 1
    }
    normalizeByteRanges(out)
}

// --- Built-in shorthand & POSIX range builders ---

func asciiShorthandRanges(kind: ShorthandKind) -> Vec<(uint32, uint32)> {
    var v: Vec<(uint32, uint32)> = Vec.new()
    match kind {
        ShorthandKind.Digit => {
            v.push((0x30, 0x39))
        }
        ShorthandKind.Word => {
            v.push((0x30, 0x39))
            v.push((0x41, 0x5A))
            v.push((0x5F, 0x5F))
            v.push((0x61, 0x7A))
        }
        ShorthandKind.Space => {
            v.push((0x09, 0x0D))
            v.push((0x20, 0x20))
        }
    }
    v
}

@cfg(feature = "unicode")
func shorthandScalarRanges(kind: ShorthandKind, unicode: bool) -> Vec<(uint32, uint32)> {
    if !unicode {
        return asciiShorthandRanges(kind)
    }
    match kind {
        ShorthandKind.Digit => scalarRangesFromFlat(unicodeDigitTable())
        ShorthandKind.Word => scalarRangesFromFlat(unicodeWordTable())
        ShorthandKind.Space => scalarRangesFromFlat(unicodeWhitespaceTable())
    }
}

@cfg(not(feature = "unicode"))
func shorthandScalarRanges(kind: ShorthandKind, _unicode: bool) -> Vec<(uint32, uint32)> {
    asciiShorthandRanges(kind)
}

func posixRanges(name: &string, spanStart: uint, spanEnd: uint) -> Result<Vec<(uint32, uint32)>> {
    var v: Vec<(uint32, uint32)> = Vec.new()
    match name {
        "alnum" => { v.push((0x30, 0x39)); v.push((0x41, 0x5A)); v.push((0x61, 0x7A)) }
        "alpha" => { v.push((0x41, 0x5A)); v.push((0x61, 0x7A)) }
        "ascii" => { v.push((0x00, 0x7F)) }
        "blank" => { v.push((0x09, 0x09)); v.push((0x20, 0x20)) }
        "cntrl" => { v.push((0x00, 0x1F)); v.push((0x7F, 0x7F)) }
        "digit" => { v.push((0x30, 0x39)) }
        "graph" => { v.push((0x21, 0x7E)) }
        "lower" => { v.push((0x61, 0x7A)) }
        "print" => { v.push((0x20, 0x7E)) }
        "punct" => { v.push((0x21, 0x2F)); v.push((0x3A, 0x40)); v.push((0x5B, 0x60)); v.push((0x7B, 0x7E)) }
        "space" => { v.push((0x09, 0x0D)); v.push((0x20, 0x20)) }
        "upper" => { v.push((0x41, 0x5A)) }
        "word"  => { v.push((0x30, 0x39)); v.push((0x41, 0x5A)); v.push((0x5F, 0x5F)); v.push((0x61, 0x7A)) }
        "xdigit" => { v.push((0x30, 0x39)); v.push((0x41, 0x46)); v.push((0x61, 0x66)) }
        _ => return Err(Error.syntax(format("unknown POSIX character class `[:{name}:]`"), spanStart, spanEnd))
    }
    Ok(normalizeScalarRanges(v))
}

// --- AST -> HIR Translation ---

internal func translateAst(ast: &Ast, allowRawBytes: bool) -> Result<Hir> {
    match ast {
        Ast.Empty => Ok(Hir.Empty)
        Ast.RawByte(b) => Ok(Hir.Byte(*b))
        Ast.Literal(ch, flags) => {
            let cp = *ch as uint32
            if !flags.caseInsensitive {
                if cp <= 0x7F {
                    return Ok(Hir.Byte(cp as uint8))
                }
                var r: Vec<(uint32, uint32)> = Vec.new()
                r.push((cp, cp))
                return Ok(Hir.UnicodeClass(r))
            }
            var base: Vec<(uint32, uint32)> = Vec.new()
            base.push((cp, cp))
            let folded = caseFoldScalarRanges(base.asSlice(), flags.unicode)
            if folded.len() == 1 && folded[0].0 == folded[0].1 && folded[0].0 <= 0x7F {
                Ok(Hir.Byte(folded[0].0 as uint8))
            } else {
                Ok(Hir.UnicodeClass(folded))
            }
        }
        Ast.Dot(flags) => {
            if allowRawBytes && !flags.unicode {
                if flags.dotMatchesNewLine {
                    var r: Vec<(uint8, uint8)> = Vec.new()
                    r.push((0, 255))
                    return Ok(Hir.ByteClass(r))
                }
                var r: Vec<(uint8, uint8)> = Vec.new()
                r.push((0, 9))
                r.push((11, 255))
                return Ok(Hir.ByteClass(r))
            }
            if flags.dotMatchesNewLine {
                var r: Vec<(uint32, uint32)> = Vec.new()
                r.push((0, 0xD7FF))
                r.push((0xE000, 0x10FFFF))
                return Ok(Hir.UnicodeClass(r))
            }
            var r: Vec<(uint32, uint32)> = Vec.new()
            r.push((0, 9))
            r.push((11, 0xD7FF))
            r.push((0xE000, 0x10FFFF))
            Ok(Hir.UnicodeClass(r))
        }
        Ast.Anchor(kind, flags) => {
            let lk = match *kind {
                AnchorKind.StartLine => if flags.multiLine { LookKind.StartLine } else { LookKind.StartText }
                AnchorKind.EndLine => if flags.multiLine { LookKind.EndLine } else { LookKind.EndText }
                AnchorKind.StartText => LookKind.StartText
                AnchorKind.EndText => LookKind.EndText
                AnchorKind.WordBoundary => if flags.unicode { LookKind.WordUnicode } else { LookKind.WordAscii }
                AnchorKind.NotWordBoundary => if flags.unicode { LookKind.NotWordUnicode } else { LookKind.NotWordAscii }
            }
            Ok(Hir.Look(lk))
        }
        Ast.Shorthand(kind, negated, flags) => {
            if allowRawBytes && !flags.unicode {
                let sRanges = asciiShorthandRanges(*kind)
                var bRanges = scalarToByteRanges(sRanges.asSlice())
                if *negated { bRanges = negateByteRanges(bRanges.asSlice()) }
                return Ok(Hir.ByteClass(bRanges))
            }
            var ranges = shorthandScalarRanges(*kind, flags.unicode)
            if *negated {
                ranges = negateScalarRanges(ranges.asSlice())
            }
            Ok(Hir.UnicodeClass(ranges))
        }
        Ast.UnicodeProp(name, negated, flags, spanStart, spanEnd) => {
            let Some(table) = lookupUnicodeProperty(name.asStr()) else {
                return Err(Error.syntax(format("unknown Unicode property `\\p{{{name}}}`"), *spanStart, *spanEnd))
            }
            var ranges = scalarRangesFromFlat(table)
            if flags.caseInsensitive {
                ranges = caseFoldScalarRanges(ranges.asSlice(), true)
            }
            if *negated {
                ranges = negateScalarRanges(ranges.asSlice())
            }
            Ok(Hir.UnicodeClass(ranges))
        }
        Ast.Class(cls) => translateClass(cls, allowRawBytes)
        Ast.Group(inner) => translateAst(&**inner, allowRawBytes)
        Ast.Capture(idx, name, inner) => {
            let sub = translateAst(&**inner, allowRawBytes)?
            Ok(Hir.Capture(*idx, name.clone(), Box.new(sub)))
        }
        Ast.Lookahead(positive, inner, spanStart, spanEnd) => {
            let sub = translateAst(&**inner, allowRawBytes)?
            match sub {
                Hir.Byte(b) => {
                    var r: Vec<(uint8, uint8)> = Vec.new()
                    r.push((b, b))
                    if allowRawBytes {
                        Ok(Hir.Lookahead(*positive, LookaheadTarget.ByteClass(r)))
                    } else {
                        var sr: Vec<(uint32, uint32)> = Vec.new()
                        sr.push((b as uint32, b as uint32))
                        Ok(Hir.Lookahead(*positive, LookaheadTarget.UnicodeClass(sr)))
                    }
                }
                Hir.ByteClass(r) => Ok(Hir.Lookahead(*positive, LookaheadTarget.ByteClass(r)))
                Hir.UnicodeClass(r) => Ok(Hir.Lookahead(*positive, LookaheadTarget.UnicodeClass(r)))
                _ => Err(Error.unsupported(
                    String.from("lookahead only supports a single character or character class in linear-time regex"),
                    *spanStart,
                    *spanEnd,
                ))
            }
        }
        Ast.Concat(parts) => {
            var out: Vec<Hir> = Vec.withCapacity(parts.len())
            var i: uint = 0
            while i < parts.len() {
                let h = translateAst(&parts[i], allowRawBytes)?
                match h {
                    Hir.Empty => {}
                    Hir.Concat(inner) => {
                        for x in inner { out.push(x) }
                    }
                    other => out.push(other)
                }
                i += 1
            }
            if out.isEmpty() { Ok(Hir.Empty) }
            else if out.len() == 1 { Ok(out.pop().unwrap()) }
            else { Ok(Hir.Concat(out)) }
        }
        Ast.Alt(branches) => {
            var out: Vec<Hir> = Vec.withCapacity(branches.len())
            var i: uint = 0
            while i < branches.len() {
                out.push(translateAst(&branches[i], allowRawBytes)?)
                i += 1
            }
            if out.len() == 1 { Ok(out.pop().unwrap()) }
            else { Ok(Hir.Alt(out)) }
        }
        Ast.Repetition { min, max, greedy, sub, spanStart: _, spanEnd: _ } => {
            let inner = translateAst(&**sub, allowRawBytes)?
            if *min == 1 && *max == Some(1) {
                return Ok(inner)
            }
            if *min == 0 && *max == Some(0) {
                return Ok(Hir.Empty)
            }
            Ok(Hir.Repetition {
                min: *min,
                max: *max,
                greedy: *greedy,
                sub: Box.new(inner),
            })
        }
    }
}

func scalarToByteRanges(ranges: &[(uint32, uint32)]) -> Vec<(uint8, uint8)> {
    var out: Vec<(uint8, uint8)> = Vec.new()
    var i: uint = 0
    while i < ranges.len() {
        let (lo, hi) = ranges[i]
        if lo <= 255 {
            let clampedHi = if hi > 255 { 255 } else { hi }
            out.push((lo as uint8, clampedHi as uint8))
        }
        i += 1
    }
    normalizeByteRanges(out)
}

func translateClass(cls: &ClassBracketed, allowRawBytes: bool) -> Result<Hir> {
    if allowRawBytes && !cls.flags.unicode {
        var acc = evalByteClassItems(cls.items.asSlice(), cls.flags, cls.spanStart, cls.spanEnd)?
        var k: uint = 0
        while k < cls.intersections.len() {
            let rhs = evalByteClassItems(cls.intersections[k].asSlice(), cls.flags, cls.spanStart, cls.spanEnd)?
            acc = intersectByteRanges(acc.asSlice(), rhs.asSlice())
            k += 1
        }
        if cls.flags.caseInsensitive {
            acc = caseFoldByteRanges(acc.asSlice())
        }
        if cls.negated {
            acc = negateByteRanges(acc.asSlice())
        }
        return Ok(Hir.ByteClass(acc))
    }

    var acc = evalScalarClassItems(cls.items.asSlice(), cls.flags, cls.spanStart, cls.spanEnd)?
    var k: uint = 0
    while k < cls.intersections.len() {
        let rhs = evalScalarClassItems(cls.intersections[k].asSlice(), cls.flags, cls.spanStart, cls.spanEnd)?
        acc = intersectScalarRanges(acc.asSlice(), rhs.asSlice())
        k += 1
    }
    if cls.flags.caseInsensitive {
        acc = caseFoldScalarRanges(acc.asSlice(), cls.flags.unicode)
    }
    if cls.negated {
        acc = negateScalarRanges(acc.asSlice())
    }
    Ok(Hir.UnicodeClass(acc))
}

func evalScalarClassItems(items: &[ClassItem], flags: Flags, spanStart: uint, spanEnd: uint) -> Result<Vec<(uint32, uint32)>> {
    var acc: Vec<(uint32, uint32)> = Vec.new()
    var i: uint = 0
    while i < items.len() {
        match &items[i] {
            ClassItem.Literal(c) => {
                let cp = *c as uint32
                acc.push((cp, cp))
            }
            ClassItem.RawByte(b) => {
                let cp = *b as uint32
                acc.push((cp, cp))
            }
            ClassItem.Range(lo, hi) => {
                acc.push((*lo as uint32, *hi as uint32))
            }
            ClassItem.ByteRange(lo, hi) => {
                acc.push((*lo as uint32, *hi as uint32))
            }
            ClassItem.Shorthand(kind, neg) => {
                var r = shorthandScalarRanges(*kind, flags.unicode)
                if *neg { r = negateScalarRanges(r.asSlice()) }
                for pair in r { acc.push(pair) }
            }
            ClassItem.UnicodeProp(name, neg) => {
                let Some(table) = lookupUnicodeProperty(name.asStr()) else {
                    return Err(Error.syntax(format("unknown Unicode property `\\p{{{name}}}`"), spanStart, spanEnd))
                }
                var r = scalarRangesFromFlat(table)
                if *neg { r = negateScalarRanges(r.asSlice()) }
                for pair in r { acc.push(pair) }
            }
            ClassItem.Posix(name, neg) => {
                var r = posixRanges(name.asStr(), spanStart, spanEnd)?
                if *neg { r = negateScalarRanges(r.asSlice()) }
                for pair in r { acc.push(pair) }
            }
            ClassItem.Nested(nested) => {
                match translateClass(nested, false)? {
                    Hir.UnicodeClass(r) => { for pair in r { acc.push(pair) } }
                    _ => {}
                }
            }
        }
        i += 1
    }
    Ok(normalizeScalarRanges(acc))
}

func evalByteClassItems(items: &[ClassItem], flags: Flags, spanStart: uint, spanEnd: uint) -> Result<Vec<(uint8, uint8)>> {
    var acc: Vec<(uint8, uint8)> = Vec.new()
    var i: uint = 0
    while i < items.len() {
        match &items[i] {
            ClassItem.Literal(c) => {
                let cp = *c as uint32
                if cp > 255 {
                    return Err(Error.syntax(String.from("non-ASCII character inside byte class `(?-u)`"), spanStart, spanEnd))
                }
                acc.push((cp as uint8, cp as uint8))
            }
            ClassItem.RawByte(b) => acc.push((*b, *b))
            ClassItem.Range(lo, hi) => {
                let loU = *lo as uint32
                let hiU = *hi as uint32
                if hiU > 255 {
                    return Err(Error.syntax(String.from("non-ASCII range inside byte class `(?-u)`"), spanStart, spanEnd))
                }
                acc.push((loU as uint8, hiU as uint8))
            }
            ClassItem.ByteRange(lo, hi) => acc.push((*lo, *hi))
            ClassItem.Shorthand(kind, neg) => {
                var r = scalarToByteRanges(asciiShorthandRanges(*kind).asSlice())
                if *neg { r = negateByteRanges(r.asSlice()) }
                for pair in r { acc.push(pair) }
            }
            ClassItem.UnicodeProp(_, _) => {
                return Err(Error.syntax(String.from("Unicode property not allowed inside ASCII byte class `(?-u)`"), spanStart, spanEnd))
            }
            ClassItem.Posix(name, neg) => {
                var r = scalarToByteRanges(posixRanges(name.asStr(), spanStart, spanEnd)?.asSlice())
                if *neg { r = negateByteRanges(r.asSlice()) }
                for pair in r { acc.push(pair) }
            }
            ClassItem.Nested(nested) => {
                match translateClass(nested, true)? {
                    Hir.ByteClass(r) => { for pair in r { acc.push(pair) } }
                    _ => {}
                }
            }
        }
        i += 1
    }
    Ok(normalizeByteRanges(acc))
}

/// Checks whether a pattern is unconditionally anchored to start of text (`\A` / `^` without `(?m)`).
internal func isStartAnchored(hir: &Hir) -> bool {
    match hir {
        Hir.Look(LookKind.StartText) => true
        Hir.Capture(_, _, sub) => isStartAnchored(&**sub)
        Hir.Concat(parts) => !parts.isEmpty() && isStartAnchored(&parts[0])
        Hir.Alt(branches) => {
            if branches.isEmpty() { return false }
            var i: uint = 0
            while i < branches.len() {
                if !isStartAnchored(&branches[i]) {
                    return false
                }
                i += 1
            }
            true
        }
        Hir.Repetition { min, sub, max: _, greedy: _ } => *min > 0 && isStartAnchored(&**sub)
        _ => false
    }
}

/// Extracts a required literal byte prefix (if any) from `hir` for fast `memchr`/`memmem` prefiltering.
internal func extractLiteralPrefix(hir: &Hir) -> Vec<uint8> {
    var out: Vec<uint8> = Vec.new()
    collectLiteralPrefix(hir, &mut out)
    out
}

func collectLiteralPrefix(hir: &Hir, out: &mut Vec<uint8>) -> bool {
    match hir {
        Hir.Empty => true
        Hir.Byte(b) => {
            out.push(*b)
            true
        }
        Hir.ByteClass(r) => {
            if r.len() == 1 && r[0].0 == r[0].1 {
                out.push(r[0].0)
                true
            } else {
                false
            }
        }
        Hir.UnicodeClass(r) => {
            if r.len() == 1 && r[0].0 == r[0].1 {
                if let Some(ch) = char.fromU32(r[0].0) {
                    var buf: [uint8; 4] = [0; 4]
                    let s = ch.encodeUtf8(&mut buf)
                    out.extendFromSlice(s.asBytes())
                    return true
                }
            }
            false
        }
        Hir.Capture(_, _, sub) => collectLiteralPrefix(&**sub, out)
        Hir.Concat(parts) => {
            var i: uint = 0
            while i < parts.len() {
                if !collectLiteralPrefix(&parts[i], out) {
                    return false
                }
                i += 1
            }
            true
        }
        Hir.Repetition { min, max, sub, greedy: _ } => {
            if *min >= 1 {
                let cap = if *min > 16 { 16 } else { *min }
                var k: uint = 0
                while k < cap {
                    if !collectLiteralPrefix(&**sub, out) {
                        return false
                    }
                    k += 1
                }
                return *max == Some(*min) && *min <= 16
            }
            false
        }
        Hir.Alt(branches) => {
            if branches.isEmpty() { return false }
            var common = extractLiteralPrefix(&branches[0])
            var i: uint = 1
            while i < branches.len() && !common.isEmpty() {
                let next = extractLiteralPrefix(&branches[i])
                var k: uint = 0
                let lim = if common.len() < next.len() { common.len() } else { next.len() }
                while k < lim && common[k] == next[k] {
                    k += 1
                }
                common.truncate(k)
                i += 1
            }
            out.extendFromSlice(common.asSlice())
            false
        }
        Hir.Look(_) | Hir.Lookahead(_, _) => false
    }
}
