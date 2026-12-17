# regex

Linear-time, Unicode-aware regular expressions for Vertex, with zero external dependencies.

Compiled patterns run in guaranteed O(mn) time via a UTF-8 byte automaton, literal prefix prefiltering, a bounded hybrid lazy DFA, and a PikeVM capture engine. Supports UTF-8 string matching (`regex.Regex`), multi-pattern single-pass matching (`regex.RegexSet`), and raw byte matching (`regex/bytes.Regex`).

## Installation

Add `regex` to your `vs.mod`:

```text
require regex git https://github.com/vertex-language/regex
```

Or with the CLI:

```bash
vertex add regex --git https://github.com/vertex-language/regex
```

### Features

- `unicode` *(default)* — Unicode General Categories (`\p{L}`, `\p{N}`, `\p{P}`, `\p{S}`, `\p{M}`, `\p{Z}`, `\p{C}`), common scripts, Unicode `\d`/`\w`/`\s`/`\b`, and Unicode case folding (`(?i)`). Disable with `--no-default-features` for minimal ASCII-only builds.

## Examples

### Matching, Finding, and Captures

Use raw string literals (`r"..."`) so backslashes never need double-escaping, index captures directly with `&caps["name"]` or `&caps[0]`, or unpack fixed-arity groups with `caps.extract<N>()`:

```vertex
import "regex"
import { Regex } from "regex"

func main() -> regex.Result<()> {
    let re = Regex.new(r"(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})")?

    if let Some(caps) = re.captures("released on 2026-12-16") {
        println("{}/{}/{}", &caps["year"], &caps["month"], &caps["day"])
    }

    for caps in re.capturesIter("2025-01-02 and 2026-12-16") {
        let (_, [year, month, day]) = caps.extract<3>()
        println("{year}/{month}/{day}")
    }
    Ok(())
}
```

### Replacing and Splitting

`replace` and `replaceAll` return `Cow<a, Str>` (zero allocation when nothing matches) and support `$1`/`$name` templates, `NoExpand` literals, and closure replacers (`replaceAllWith`):

```vertex
import "regex"
import { Regex, Captures, NoExpand } from "regex"

func main() -> regex.Result<()> {
    let re = Regex.new(r"(?<last>[^,\s]+),\s+(?<first>\S+)")?
    let flipped = re.replaceAll("Lovelace, Ada", "$first $last")
    assertEq(&*flipped, "Ada Lovelace")

    let nums = Regex.new(r"\d+")?
    let doubled = nums.replaceAllWith("a=3 b=12", func(caps: &Captures) -> string {
        let n = (&caps[0]).parse<int64>().unwrap()
        format("{}", n * 2)
    })
    assertEq(&*doubled, "a=6 b=24")

    let price = Regex.new(r"PRICE")?
    assertEq(&*price.replace("cost: PRICE", NoExpand("$100")), "cost: $100")
    Ok(())
}
```

### Multi-Pattern Sets and Raw Bytes

Compile recurring patterns once into a `OnceLock<Regex>`, match many patterns in one pass with `RegexSet`, or match arbitrary `&[uint8]` slices with `regex/bytes`:

```vertex
import "regex"
import { RegexSet } from "regex"
import { Regex as BytesRegex } from "regex/bytes"

func main() -> regex.Result<()> {
    let set = RegexSet.new(&[r"\.safetensors$", r"\.gguf$", r"config\.json$"])?
    let hits = set.matches("model-00001.safetensors")
    assert(hits.matched(0))

    let bre = BytesRegex.new(r"(?-u)GGUF\x03\x00\x00\x00")?
    assert(bre.isMatch(b"GGUF\x03\x00\x00\x00\xff\xfe"))
    Ok(())
}
```

## Runnable Example

```bash
vertex run ./examples/grep -- "fn|func" README.md
```

## License

MIT — see [LICENSE](LICENSE).
