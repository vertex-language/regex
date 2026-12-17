// Minimal line-matching CLI example (`vertex run ./examples/grep -- <pattern> <file>`).

package main

import "regex"
import { Regex } from "regex"
import "env"
import "fs"

func main() {
    let args = env.args()
    if args.len() < 3 {
        eprintln("usage: grep <pattern> <file>")
        return
    }
    let re = match Regex.new(args[1].asStr()) {
        Ok(r) => r
        Err(e) => {
            eprintln("invalid regex: {e}")
            return
        }
    }
    let text = match fs.readTextBlocking(args[2].asStr()) {
        Ok(t) => t
        Err(e) => {
            eprintln("failed to read file: {e}")
            return
        }
    }
    var lineNo: uint = 1
    for line in text.lines() {
        if re.isMatch(line) {
            println("{lineNo}: {line}")
        }
        lineNo += 1
    }
}
