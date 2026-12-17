// Regular expression pattern parser -> AST (`syntax.vs`).

package regex

import { HashSet } from "collections"

@derive(Clone, Copy, PartialEq, Eq, Debug)
internal struct Flags {
    caseInsensitive: bool
    multiLine: bool
    dotMatchesNewLine: bool
    ignoreWhitespace: bool
    unicode: bool
}

implement Flags {
    internal func defaultUtf8() -> Flags {
        Flags {
            caseInsensitive: false,
            multiLine: false,
            dotMatchesNewLine: false,
            ignoreWhitespace: false,
            unicode: true,
        }
    }
}

@derive(Clone, Copy, PartialEq, Eq, Debug)
internal enum ShorthandKind {
    Digit
    Word
    Space
}

@derive(Clone, Copy, PartialEq, Eq, Debug)
internal enum AnchorKind {
    StartLine // ^
    EndLine   // $
    StartText // \A
    EndText   // \z
    WordBoundary    // \b
    NotWordBoundary // \B
}

@derive(Clone, Debug)
internal enum ClassItem {
    Literal(char)
    RawByte(uint8)
    Range(char, char)
    ByteRange(uint8, uint8)
    Shorthand(ShorthandKind, bool) // (kind, negated)
    UnicodeProp(string, bool)      // (name, negated)
    Posix(string, bool)            // (name, negated)
    Nested(ClassBracketed)
}

@derive(Clone, Debug)
internal struct ClassBracketed {
    negated: bool
    items: Vec<ClassItem>
    /// Optional intersections (`a && b && c`): each element is an extra class intersected with `items`.
    intersections: Vec<Vec<ClassItem>>
    flags: Flags
    spanStart: uint
    spanEnd: uint
}

@derive(Clone, Debug)
internal enum Ast {
    Empty
    Literal(char, Flags)
    RawByte(uint8)
    Dot(Flags)
    Anchor(AnchorKind, Flags)
    Shorthand(ShorthandKind, bool, Flags)
    UnicodeProp(string, bool, Flags, uint, uint)
    Class(ClassBracketed)
    Capture(uint, Option<string>, Box<Ast>)
    Group(Box<Ast>)
    Lookahead(bool, Box<Ast>, uint, uint)
    Concat(Vec<Ast>)
    Alt(Vec<Ast>)
    Repetition {
        min: uint
        max: Option<uint>
        greedy: bool
        sub: Box<Ast>
        spanStart: uint
        spanEnd: uint
    }
}

internal struct ParsedPattern {
    ast: Ast
    captureCount: uint
    captureNames: Vec<Option<string>>
}

internal func parsePattern(pattern: &string, initialFlags: Flags, allowRawBytes: bool) -> Result<ParsedPattern> {
    var p = Parser {
        src: pattern,
        bytes: pattern.asBytes(),
        pos: 0,
        flags: initialFlags,
        allowRawBytes,
        captureCount: 0,
        captureNames: Vec.new(),
        seenNames: HashSet.new(),
    }
    p.captureNames.push(None) // slot 0 = whole match
    let ast = p.parseAlternation()?
    if p.pos < p.bytes.len() {
        return Err(Error.syntax(format("unexpected `{}`", p.peekChar().unwrap()), p.pos, p.pos + 1))
    }
    Ok(ParsedPattern {
        ast,
        captureCount: p.captureCount,
        captureNames: p.captureNames,
    })
}

struct Parser<a> {
    src: &a string
    bytes: &a [uint8]
    pos: uint
    flags: Flags
    allowRawBytes: bool
    captureCount: uint
    captureNames: Vec<Option<string>>
    seenNames: HashSet<string>
}

implement<a> Parser<a> {
    func isEof(&self) -> bool {
        self.pos >= self.bytes.len()
    }

    func peekByte(&self) -> Option<uint8> {
        if self.pos < self.bytes.len() {
            Some(self.bytes[self.pos])
        } else {
            None
        }
    }

    func peekChar(&self) -> Option<char> {
        if self.pos >= self.bytes.len() {
            return None
        }
        (&self.src[self.pos..]).chars().next()
    }

    func bumpChar(&mut self) -> Option<char> {
        let Some(c) = self.peekChar() else {
            return None
        }
        self.pos += c.lenUtf8()
        Some(c)
    }

    func skipIgnored(&mut self) {
        if !self.flags.ignoreWhitespace {
            return
        }
        while !self.isEof() {
            let b = self.bytes[self.pos]
            if b == b' ' || b == b'\t' || b == b'\n' || b == b'\r' {
                self.pos += 1
            } else if b == b'#' {
                while !self.isEof() && self.bytes[self.pos] != b'\n' {
                    self.pos += 1
                }
            } else {
                break
            }
        }
    }

    func parseAlternation(&mut self) -> Result<Ast> {
        var branches: Vec<Ast> = Vec.new()
        let savedFlags = self.flags
        loop {
            let branch = self.parseConcat()?
            branches.push(branch)
            self.skipIgnored()
            if self.peekByte() == Some(b'|') {
                self.pos += 1
                continue
            }
            break
        }
        self.flags = savedFlags
        if branches.len() == 1 {
            Ok(branches.pop().unwrap())
        } else {
            Ok(Ast.Alt(branches))
        }
    }

    func parseConcat(&mut self) -> Result<Ast> {
        var items: Vec<Ast> = Vec.new()
        loop {
            self.skipIgnored()
            let Some(b) = self.peekByte() else {
                break
            }
            if b == b')' || b == b'|' {
                break
            }
            let atomStart = self.pos
            let atom = self.parseAtom()?
            // Check for inline flag-only group which returns Empty and already updated `self.flags`.
            let rep = self.parseQuantifiers(atom, atomStart)?
            items.push(rep)
        }
        if items.isEmpty() {
            Ok(Ast.Empty)
        } else if items.len() == 1 {
            Ok(items.pop().unwrap())
        } else {
            Ok(Ast.Concat(items))
        }
    }

    func parseAtom(&mut self) -> Result<Ast> {
        let start = self.pos
        let Some(b) = self.peekByte() else {
            return Err(Error.syntax(String.from("unexpected end of pattern"), start, start))
        }
        if b == b'(' {
            return self.parseGroup()
        }
        if b == b'[' {
            let cls = self.parseClass()?
            return Ok(Ast.Class(cls))
        }
        if b == b'.' {
            self.pos += 1
            return Ok(Ast.Dot(self.flags))
        }
        if b == b'^' {
            self.pos += 1
            return Ok(Ast.Anchor(AnchorKind.StartLine, self.flags))
        }
        if b == b'$' {
            self.pos += 1
            return Ok(Ast.Anchor(AnchorKind.EndLine, self.flags))
        }
        if b == b'\\' {
            return self.parseEscape()
        }
        if b == b'*' || b == b'+' || b == b'?' {
            return Err(Error.syntax(format("dangling quantifier `{}`", b as char), start, start + 1))
        }
        if b == b'{' {
            // If it looks like `{n}` quantifier with nothing before it, report error.
            return Err(Error.syntax(String.from("dangling `{` quantifier; escape as `\\{` for a literal brace"), start, start + 1))
        }
        let ch = self.bumpChar().unwrap()
        Ok(Ast.Literal(ch, self.flags))
    }

    func parseQuantifiers(&mut self, var node: Ast, atomStart: uint) -> Result<Ast> {
        loop {
            self.skipIgnored()
            let Some(b) = self.peekByte() else {
                break
            }
            let qStart = self.pos
            var min: uint = 0
            var max: Option<uint> = None
            if b == b'*' {
                self.pos += 1
                min = 0
                max = None
            } else if b == b'+' {
                self.pos += 1
                min = 1
                max = None
            } else if b == b'?' {
                self.pos += 1
                min = 0
                max = Some(1)
            } else if b == b'{' {
                let (rMin, rMax) = self.parseBraceQuantifier()?
                min = rMin
                max = rMax
            } else {
                break
            }
            var greedy = true
            if self.peekByte() == Some(b'?') {
                self.pos += 1
                greedy = false
            }
            if let Ast.Empty = node {
                return Err(Error.syntax(String.from("quantifier cannot apply to empty expression"), qStart, self.pos))
            }
            node = Ast.Repetition {
                min,
                max,
                greedy,
                sub: Box.new(node),
                spanStart: atomStart,
                spanEnd: self.pos,
            }
        }
        Ok(node)
    }

    func parseBraceQuantifier(&mut self) -> Result<(uint, Option<uint>)> {
        let start = self.pos
        self.pos += 1 // consume '{'
        let min = self.parseDecimalUint(start)?
        let Some(b) = self.peekByte() else {
            return Err(Error.syntax(String.from("unclosed `{` quantifier"), start, self.pos))
        }
        if b == b'}' {
            self.pos += 1
            return Ok((min, Some(min)))
        }
        if b != b',' {
            return Err(Error.syntax(String.from("expected `,` or `}` in quantifier"), start, self.pos))
        }
        self.pos += 1 // consume ','
        if self.peekByte() == Some(b'}') {
            self.pos += 1
            return Ok((min, None))
        }
        let max = self.parseDecimalUint(start)?
        if self.peekByte() != Some(b'}') {
            return Err(Error.syntax(String.from("expected `}` in quantifier"), start, self.pos))
        }
        self.pos += 1
        if max < min {
            return Err(Error.syntax(format("invalid quantifier range {{{min},{max}}}"), start, self.pos))
        }
        Ok((min, Some(max)))
    }

    func parseDecimalUint(&mut self, errStart: uint) -> Result<uint> {
        let digStart = self.pos
        var val: uint = 0
        while !self.isEof() {
            let b = self.bytes[self.pos]
            if b < b'0' || b > b'9' {
                break
            }
            let d = (b - b'0') as uint
            if val > 1_000_000 {
                return Err(Error.syntax(String.from("quantifier bound too large"), errStart, self.pos + 1))
            }
            val = val * 10 + d
            self.pos += 1
        }
        if self.pos == digStart {
            return Err(Error.syntax(String.from("expected number in quantifier"), errStart, self.pos))
        }
        Ok(val)
    }

    func parseGroup(&mut self) -> Result<Ast> {
        let start = self.pos
        self.pos += 1 // consume '('
        if self.peekByte() == Some(b'?') {
            self.pos += 1 // consume '?'
            let Some(next) = self.peekByte() else {
                return Err(Error.syntax(String.from("unclosed group"), start, self.pos))
            }
            // Non-capturing group `(?:...)`
            if next == b':' {
                self.pos += 1
                let saved = self.flags
                let inner = self.parseAlternation()?
                self.flags = saved
                self.expectClosingParen(start)?
                return Ok(Ast.Group(Box.new(inner)))
            }
            // Named capture `(?<name>...)` or lookbehind `(?<=...)` / `(?<!...)`
            if next == b'<' {
                if self.pos + 1 < self.bytes.len() && (self.bytes[self.pos + 1] == b'=' || self.bytes[self.pos + 1] == b'!') {
                    return Err(Error.unsupported(
                        String.from("lookbehind assertions `(?<=...)` / `(?<!...)` are not supported in linear-time regex"),
                        start,
                        self.pos + 2,
                    ))
                }
                self.pos += 1 // consume '<'
                let name = self.parseCaptureName(start)?
                return self.finishCapturingGroup(Some(name), start)
            }
            // Python-style named capture `(?P<name>...)`
            if next == b'P' {
                self.pos += 1
                if self.peekByte() != Some(b'<') {
                    return Err(Error.syntax(String.from("expected `<` after `(?P`"), start, self.pos))
                }
                self.pos += 1
                let name = self.parseCaptureName(start)?
                return self.finishCapturingGroup(Some(name), start)
            }
            // Positive or negative lookahead `(?=...)` / `(?!...)`
            if next == b'=' || next == b'!' {
                let positive = next == b'='
                self.pos += 1
                let saved = self.flags
                let inner = self.parseAlternation()?
                self.flags = saved
                self.expectClosingParen(start)?
                return Ok(Ast.Lookahead(positive, Box.new(inner), start, self.pos))
            }
            // Inline flags `(?imsxu-imsxu)` or scoped `(?imsxu-imsxu:...)`
            var newFlags = self.flags
            var setting = true
            var sawAny = false
            loop {
                let Some(fb) = self.peekByte() else {
                    return Err(Error.syntax(String.from("unclosed flag group"), start, self.pos))
                }
                if fb == b')' {
                    if !sawAny {
                        return Err(Error.syntax(String.from("empty flag group"), start, self.pos + 1))
                    }
                    self.pos += 1
                    self.flags = newFlags
                    return Ok(Ast.Empty)
                }
                if fb == b':' {
                    self.pos += 1
                    let saved = self.flags
                    self.flags = newFlags
                    let inner = self.parseAlternation()?
                    self.flags = saved
                    self.expectClosingParen(start)?
                    return Ok(Ast.Group(Box.new(inner)))
                }
                if fb == b'-' {
                    if !setting {
                        return Err(Error.syntax(String.from("duplicate `-` in flag group"), start, self.pos + 1))
                    }
                    setting = false
                    self.pos += 1
                    continue
                }
                sawAny = true
                if fb == b'i' { newFlags.caseInsensitive = setting }
                else if fb == b'm' { newFlags.multiLine = setting }
                else if fb == b's' { newFlags.dotMatchesNewLine = setting }
                else if fb == b'x' { newFlags.ignoreWhitespace = setting }
                else if fb == b'u' { newFlags.unicode = setting }
                else {
                    return Err(Error.syntax(format("unknown flag `{}`", fb as char), self.pos, self.pos + 1))
                }
                self.pos += 1
            }
        }
        // Plain capturing group `(...)`
        self.finishCapturingGroup(None, start)
    }

    func finishCapturingGroup(&mut self, name: Option<string>, start: uint) -> Result<Ast> {
        self.captureCount += 1
        let idx = self.captureCount
        if let Some(n) = &name {
            if self.seenNames.contains(n.asStr()) {
                return Err(Error.syntax(format("duplicate capture group name `{n}`"), start, self.pos))
            }
            self.seenNames.insert(n.clone())
        }
        self.captureNames.push(name.clone())
        let saved = self.flags
        let inner = self.parseAlternation()?
        self.flags = saved
        self.expectClosingParen(start)?
        Ok(Ast.Capture(idx, name, Box.new(inner)))
    }

    func parseCaptureName(&mut self, start: uint) -> Result<string> {
        let nameStart = self.pos
        while !self.isEof() && self.bytes[self.pos] != b'>' {
            let b = self.bytes[self.pos]
            let ok = (b >= b'a' && b <= b'z')
                || (b >= b'A' && b <= b'Z')
                || (b >= b'0' && b <= b'9')
                || b == b'_'
            if !ok {
                return Err(Error.syntax(String.from("invalid character in capture group name"), start, self.pos + 1))
            }
            self.pos += 1
        }
        if self.pos == nameStart || self.peekByte() != Some(b'>') {
            return Err(Error.syntax(String.from("invalid or unclosed capture group name"), start, self.pos))
        }
        let name = String.from(&self.src[nameStart..self.pos])
        self.pos += 1 // consume '>'
        Ok(name)
    }

    func expectClosingParen(&mut self, openPos: uint) -> Result<()> {
        if self.peekByte() != Some(b')') {
            return Err(Error.syntax(String.from("unclosed `(` group"), openPos, self.pos))
        }
        self.pos += 1
        Ok(())
    }

    func parseEscape(&mut self) -> Result<Ast> {
        let start = self.pos
        self.pos += 1 // consume '\'
        let Some(c) = self.bumpChar() else {
            return Err(Error.syntax(String.from("trailing `\\` at end of pattern"), start, self.pos))
        }
        match c {
            'd' => Ok(Ast.Shorthand(ShorthandKind.Digit, false, self.flags))
            'D' => Ok(Ast.Shorthand(ShorthandKind.Digit, true, self.flags))
            'w' => Ok(Ast.Shorthand(ShorthandKind.Word, false, self.flags))
            'W' => Ok(Ast.Shorthand(ShorthandKind.Word, true, self.flags))
            's' => Ok(Ast.Shorthand(ShorthandKind.Space, false, self.flags))
            'S' => Ok(Ast.Shorthand(ShorthandKind.Space, true, self.flags))
            'A' => Ok(Ast.Anchor(AnchorKind.StartText, self.flags))
            'z' => Ok(Ast.Anchor(AnchorKind.EndText, self.flags))
            'b' => Ok(Ast.Anchor(AnchorKind.WordBoundary, self.flags))
            'B' => Ok(Ast.Anchor(AnchorKind.NotWordBoundary, self.flags))
            'p' | 'P' => {
                let negated = c == 'P'
                let prop = self.parseUnicodePropName(start)?
                Ok(Ast.UnicodeProp(prop, negated, self.flags, start, self.pos))
            }
            '1' | '2' | '3' | '4' | '5' | '6' | '7' | '8' | '9' => {
                Err(Error.unsupported(
                    format("backreference `{}{}` is not supported in linear-time regex", "\\", c),
                    start,
                    self.pos,
                ))
            }
            'k' => Err(Error.unsupported(
                String.from("named backreference `\\k<...>` is not supported in linear-time regex"),
                start,
                self.pos,
            ))
            'n' => Ok(Ast.Literal('\n', self.flags))
            'r' => Ok(Ast.Literal('\r', self.flags))
            't' => Ok(Ast.Literal('\t', self.flags))
            'f' => Ok(Ast.Literal('\x0C', self.flags))
            'v' => Ok(Ast.Literal('\x0B', self.flags))
            'a' => Ok(Ast.Literal('\x07', self.flags))
            '0' => Ok(Ast.Literal('\0', self.flags))
            'x' => {
                let val = self.parseHexEscape(start, 2)?
                if self.allowRawBytes && !self.flags.unicode && val <= 0xFF {
                    return Ok(Ast.RawByte(val as uint8))
                }
                match char.fromU32(val) {
                    Some(ch) => Ok(Ast.Literal(ch, self.flags))
                    None => Err(Error.syntax(String.from("invalid Unicode scalar in `\\x` escape"), start, self.pos))
                }
            }
            'u' => {
                let val = if self.peekByte() == Some(b'{') {
                    self.parseBracedHexEscape(start)?
                } else {
                    self.parseHexEscape(start, 4)?
                }
                match char.fromU32(val) {
                    Some(ch) => Ok(Ast.Literal(ch, self.flags))
                    None => Err(Error.syntax(String.from("invalid Unicode scalar in `\\u` escape"), start, self.pos))
                }
            }
            other => Ok(Ast.Literal(other, self.flags))
        }
    }

    func parseUnicodePropName(&mut self, start: uint) -> Result<string> {
        if self.peekByte() == Some(b'{') {
            self.pos += 1
            let nameStart = self.pos
            while !self.isEof() && self.bytes[self.pos] != b'}' {
                self.pos += 1
            }
            if self.peekByte() != Some(b'}') || self.pos == nameStart {
                return Err(Error.syntax(String.from("invalid or unclosed `\\p{...}` property"), start, self.pos))
            }
            let name = String.from(&self.src[nameStart..self.pos])
            self.pos += 1
            Ok(name)
        } else {
            let Some(ch) = self.bumpChar() else {
                return Err(Error.syntax(String.from("expected property name after `\\p`"), start, self.pos))
            }
            var s = String.new()
            s.push(ch)
            Ok(s)
        }
    }

    func parseHexEscape(&mut self, start: uint, digits: uint) -> Result<uint32> {
        var val: uint32 = 0
        var i: uint = 0
        while i < digits {
            let Some(b) = self.peekByte() else {
                return Err(Error.syntax(String.from("incomplete hex escape"), start, self.pos))
            }
            let Some(d) = hexDigit(b) else {
                return Err(Error.syntax(String.from("invalid hex digit in escape"), start, self.pos + 1))
            }
            val = (val << 4) | (d as uint32)
            self.pos += 1
            i += 1
        }
        Ok(val)
    }

    func parseBracedHexEscape(&mut self, start: uint) -> Result<uint32> {
        self.pos += 1 // consume '{'
        var val: uint32 = 0
        var count: uint = 0
        while !self.isEof() && self.bytes[self.pos] != b'}' {
            let b = self.bytes[self.pos]
            let Some(d) = hexDigit(b) else {
                return Err(Error.syntax(String.from("invalid hex digit in `\\u{...}`"), start, self.pos + 1))
            }
            if count >= 6 {
                return Err(Error.syntax(String.from("`\\u{...}` escape too long"), start, self.pos + 1))
            }
            val = (val << 4) | (d as uint32)
            self.pos += 1
            count += 1
        }
        if count == 0 || self.peekByte() != Some(b'}') {
            return Err(Error.syntax(String.from("unclosed `\\u{...}` escape"), start, self.pos))
        }
        self.pos += 1
        Ok(val)
    }

    func parseClass(&mut self) -> Result<ClassBracketed> {
        let start = self.pos
        self.pos += 1 // consume '['
        var negated = false
        if self.peekByte() == Some(b'^') {
            negated = true
            self.pos += 1
        }
        var items: Vec<ClassItem> = Vec.new()
        var intersections: Vec<Vec<ClassItem>> = Vec.new()
        var current = &mut items
        var first = true

        loop {
            let Some(b) = self.peekByte() else {
                return Err(Error.syntax(String.from("unclosed `[` character class"), start, self.pos))
            }
            if b == b']' && !first {
                self.pos += 1
                break
            }
            first = false

            // Class intersection `&&`
            if b == b'&' && self.pos + 1 < self.bytes.len() && self.bytes[self.pos + 1] == b'&' {
                self.pos += 2
                intersections.push(Vec.new())
                let idx = intersections.len() - 1
                current = &mut intersections[idx]
                continue
            }

            // POSIX character class `[:alpha:]` or `[:^alpha:]`
            if b == b'[' && self.pos + 1 < self.bytes.len() && self.bytes[self.pos + 1] == b':' {
                if let Some(posixItem) = self.tryParsePosixClass()? {
                    current.push(posixItem)
                    continue
                }
            }

            // Nested bracketed character class (e.g. inside `[a-z&&[^aeiou]]`)
            if b == b'[' && (!intersections.isEmpty() || self.pos + 1 < self.bytes.len() && self.bytes[self.pos + 1] == b'^') {
                let nested = self.parseClass()?
                current.push(ClassItem.Nested(nested))
                continue
            }

            let item = self.parseClassItem()?
            // Check for range `lo-hi` when next is `-` and not followed by `]` or `&&`.
            if self.peekByte() == Some(b'-')
                && self.pos + 1 < self.bytes.len()
                && self.bytes[self.pos + 1] != b']'
                && !(self.bytes[self.pos + 1] == b'&' && self.pos + 2 < self.bytes.len() && self.bytes[self.pos + 2] == b'&')
            {
                let dashPos = self.pos
                self.pos += 1 // consume '-'
                let rhs = self.parseClassItem()?
                match (item, rhs) {
                    (ClassItem.Literal(lo), ClassItem.Literal(hi)) => {
                        if (lo as uint32) > (hi as uint32) {
                            return Err(Error.syntax(format("invalid character class range `{lo}-{hi}`"), dashPos - 1, self.pos))
                        }
                        current.push(ClassItem.Range(lo, hi))
                    }
                    (ClassItem.RawByte(lo), ClassItem.RawByte(hi)) => {
                        if lo > hi {
                            return Err(Error.syntax(String.from("invalid byte class range"), dashPos - 1, self.pos))
                        }
                        current.push(ClassItem.ByteRange(lo, hi))
                    }
                    (ClassItem.Literal(lo), ClassItem.RawByte(hi)) if (lo as uint32) <= 0xFF => {
                        let loB = lo as uint8
                        if loB > hi {
                            return Err(Error.syntax(String.from("invalid byte class range"), dashPos - 1, self.pos))
                        }
                        current.push(ClassItem.ByteRange(loB, hi))
                    }
                    (ClassItem.RawByte(lo), ClassItem.Literal(hi)) if (hi as uint32) <= 0xFF => {
                        let hiB = hi as uint8
                        if lo > hiB {
                            return Err(Error.syntax(String.from("invalid byte class range"), dashPos - 1, self.pos))
                        }
                        current.push(ClassItem.ByteRange(lo, hiB))
                    }
                    _ => {
                        return Err(Error.syntax(String.from("invalid endpoints in character class range"), dashPos - 1, self.pos))
                    }
                }
            } else {
                current.push(item)
            }
        }

        Ok(ClassBracketed {
            negated,
            items,
            intersections,
            flags: self.flags,
            spanStart: start,
            spanEnd: self.pos,
        })
    }

    func tryParsePosixClass(&mut self) -> Result<Option<ClassItem>> {
        let saved = self.pos
        self.pos += 2 // consume '[:'
        var neg = false
        if self.peekByte() == Some(b'^') {
            neg = true
            self.pos += 1
        }
        let nameStart = self.pos
        while !self.isEof() && self.bytes[self.pos] >= b'a' && self.bytes[self.pos] <= b'z' {
            self.pos += 1
        }
        let nameEnd = self.pos
        if nameEnd > nameStart
            && self.pos + 1 < self.bytes.len()
            && self.bytes[self.pos] == b':'
            && self.bytes[self.pos + 1] == b']'
        {
            let name = String.from(&self.src[nameStart..nameEnd])
            self.pos += 2
            return Ok(Some(ClassItem.Posix(name, neg)))
        }
        self.pos = saved
        Ok(None)
    }

    func parseClassItem(&mut self) -> Result<ClassItem> {
        let start = self.pos
        if self.peekByte() == Some(b'\\') {
            self.pos += 1
            let Some(c) = self.bumpChar() else {
                return Err(Error.syntax(String.from("trailing `\\` in character class"), start, self.pos))
            }
            return match c {
                'd' => Ok(ClassItem.Shorthand(ShorthandKind.Digit, false))
                'D' => Ok(ClassItem.Shorthand(ShorthandKind.Digit, true))
                'w' => Ok(ClassItem.Shorthand(ShorthandKind.Word, false))
                'W' => Ok(ClassItem.Shorthand(ShorthandKind.Word, true))
                's' => Ok(ClassItem.Shorthand(ShorthandKind.Space, false))
                'S' => Ok(ClassItem.Shorthand(ShorthandKind.Space, true))
                'p' | 'P' => {
                    let prop = self.parseUnicodePropName(start)?
                    Ok(ClassItem.UnicodeProp(prop, c == 'P'))
                }
                'n' => Ok(ClassItem.Literal('\n'))
                'r' => Ok(ClassItem.Literal('\r'))
                't' => Ok(ClassItem.Literal('\t'))
                'f' => Ok(ClassItem.Literal('\x0C'))
                'v' => Ok(ClassItem.Literal('\x0B'))
                'a' => Ok(ClassItem.Literal('\x07'))
                '0' => Ok(ClassItem.Literal('\0'))
                'x' => {
                    let val = self.parseHexEscape(start, 2)?
                    if self.allowRawBytes && !self.flags.unicode && val <= 0xFF {
                        return Ok(ClassItem.RawByte(val as uint8))
                    }
                    match char.fromU32(val) {
                        Some(ch) => Ok(ClassItem.Literal(ch))
                        None => Err(Error.syntax(String.from("invalid `\\x` escape in class"), start, self.pos))
                    }
                }
                'u' => {
                    let val = if self.peekByte() == Some(b'{') {
                        self.parseBracedHexEscape(start)?
                    } else {
                        self.parseHexEscape(start, 4)?
                    }
                    match char.fromU32(val) {
                        Some(ch) => Ok(ClassItem.Literal(ch))
                        None => Err(Error.syntax(String.from("invalid `\\u` escape in class"), start, self.pos))
                    }
                }
                other => Ok(ClassItem.Literal(other))
            }
        }
        let ch = self.bumpChar().unwrap()
        Ok(ClassItem.Literal(ch))
    }
}

func hexDigit(b: uint8) -> Option<uint8> {
    if b >= b'0' && b <= b'9' { return Some(b - b'0') }
    if b >= b'a' && b <= b'f' { return Some(b - b'a' + 10) }
    if b >= b'A' && b <= b'F' { return Some(b - b'A' + 10) }
    None
}
