// Error types (`regex.Error`, `regex.ErrorKind`, `regex.Result`).

package regex

import { Debug, Display, Formatter, Result as FmtResult } from "fmt"
import { Error as CoreError } from "error"
import { Result as CoreResult } from "result"

/// Categories of regular expression compilation errors.
@derive(Clone, Copy, PartialEq, Eq, Debug)
public enum ErrorKind {
    /// Invalid regular expression syntax.
    Syntax
    /// Compiled automaton exceeded the configured `sizeLimit`.
    CompiledTooBig
    /// Feature intentionally unsupported by the linear-time engine
    /// (such as backreferences or multi-token lookaround).
    UnsupportedFeature
}

/// An error returned when parsing or compiling a regular expression fails.
@derive(Clone, PartialEq, Eq)
public struct Error {
    kind: ErrorKind
    message: string
    spanStart: uint
    spanEnd: uint
}

/// Result alias for `regex` operations.
public type Result<T> = CoreResult<T, Error>

implement Error {
    internal func syntax(message: string, start: uint, end: uint) -> Error {
        Error { kind: ErrorKind.Syntax, message, spanStart: start, spanEnd: end }
    }

    internal func unsupported(message: string, start: uint, end: uint) -> Error {
        Error { kind: ErrorKind.UnsupportedFeature, message, spanStart: start, spanEnd: end }
    }

    internal func tooBig(limit: uint) -> Error {
        Error {
            kind: ErrorKind.CompiledTooBig,
            message: format("compiled regex exceeds size limit of {limit} bytes"),
            spanStart: 0,
            spanEnd: 0,
        }
    }

    /// The category of error.
    public func kind(&self) -> ErrorKind { self.kind }

    /// Human-readable description of the error.
    public func message(&self) -> &string { self.message.asStr() }

    /// Byte range `(start, end)` in the pattern where the error occurred.
    public func span(&self) -> (uint, uint) { (self.spanStart, self.spanEnd) }
}

implement Display for Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        if self.spanStart > 0 || self.spanEnd > 0 {
            write(f, "regex error at {}..{}: {}", self.spanStart, self.spanEnd, self.message)
        } else {
            f.writeStr(self.message.asStr())
        }
    }
}

implement Debug for Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.debugStruct("Error")
            .field("kind", &self.kind)
            .field("message", &self.message)
            .field("span", &(self.spanStart, self.spanEnd))
            .finish()
    }
}

implement CoreError for Error {}
