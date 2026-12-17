// Raw-byte matching tests (`regex/bytes`), including arbitrary non-UTF-8 inputs.

package regex_tests

import { Regex as BytesRegex, RegexSet as BytesRegexSet, NoExpand as BytesNoExpand } from "regex/bytes"

@test
func bytesRegexMatchesBinaryAndNonUtf8() {
    let re = BytesRegex.new(r"(?-u)GGUF\x03\x00\x00\x00").unwrap()
    let payload: [uint8; 12] = [0xFF, 0xFE, b'G', b'G', b'U', b'F', 3, 0, 0, 0, 0x80, 0x99]
    let m = re.find(&payload).unwrap()
    assertEq(m.start(), 2)
    assertEq(m.end(), 10)
    assertEq(m.asBytes(), &b"GGUF\x03\x00\x00\x00"[..])

    // Captures & replace on raw non-UTF-8 bytes.
    let kv = BytesRegex.new(r"(?-u)(?<k>[a-z]+)=(?<v>[\x80-\xff]+)").unwrap()
    let raw: [uint8; 11] = [0xFF, b'x', b'y', b'=', 0xC0, 0xFF, 0xFE, b' ', b'o', b'k', 0x81]
    let caps = kv.captures(&raw).unwrap()
    assertEq(&caps["k"], &b"xy"[..])
    assertEq(&caps["v"], &[0xC0 as uint8, 0xFF, 0xFE][..])

    let replaced = kv.replace(&raw, b"$v:$k")
    assertEq(&*replaced, &[0xFF as uint8, 0xC0, 0xFF, 0xFE, b':', b'x', b'y', b' ', b'o', b'k', 0x81][..])

    let litRep = kv.replace(&raw, BytesNoExpand(b"$0"))
    assertEq(&*litRep, &[0xFF as uint8, b'$', b'0', b' ', b'o', b'k', 0x81][..])

    // Multi-pattern BytesRegexSet.
    let set = BytesRegexSet.new(&[r"(?-u)\x89PNG", r"(?-u)GGUF"]).unwrap()
    assert(set.matches(&payload).matched(1))
    assert(!set.matches(&payload).matched(0))
}
