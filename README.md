# regex

Linear-time, Unicode-aware regular expressions for [Vertex](https://github.com/vertex-language/vertex), with zero external dependencies and guaranteed O(mn) matching.

## Installation

Install [Vertex](https://github.com/vertex-language/vertex) if you haven't yet:

```bash
# Linux and macOS
curl -fsSL https://vertex-language.github.io/install.sh | sh
```

```powershell
# Windows (PowerShell)
irm https://vertex-language.github.io/install.ps1 | iex
```

Then add `regex` to your module:

```bash
vertex add regex
```

## Usage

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

Or add `regex` manually in `vs.mod`:

```pkl
deps {
    regex = "*"
}
```

### Features

- `unicode` *(default)* — Unicode General Categories (`\p{L}`, `\p{N}`, `\p{P}`, `\p{S}`, `\p{M}`, `\p{Z}`, `\p{C}`), common scripts, Unicode `\d`/`\w`/`\s`/`\b`, and Unicode case folding (`(?i)`). Disable with `--no-default-features` for minimal ASCII-only builds.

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

Match many patterns in a single pass with `RegexSet`, or match arbitrary `&[uint8]` slices with `regex/bytes`:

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

## Packages

- `regex` — UTF-8 regular expressions (`Regex`, `RegexSet`, `RegexBuilder`, `Captures`, `Match`, `NoExpand`).
- `regex/bytes` — raw `&[uint8]` regular expressions (`Regex`, `RegexSet`, `RegexBuilder`, `Captures`, `Match`).

## Examples

```bash
vertex run ./examples/grep -- "fn|func" README.md
```

## Testing

```bash
vertex test
```

## License

MIT — see [LICENSE](LICENSE).
