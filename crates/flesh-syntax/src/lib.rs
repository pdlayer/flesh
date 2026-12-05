//! The flesh shell language: syntax tree and parser.
//!
//! One parser serves both execution and (later) interactive highlighting,
//! so that what the user sees highlighted is exactly what will run.

pub mod ast;
pub mod bytes;
mod parser;

pub use parser::{Features, ParseError, Parser, TokenKind};

/// Returns true for names that may be used as shell variables.
pub fn is_name(s: &str) -> bool {
    let mut chars = s.chars();
    match chars.next() {
        Some(c) if c == '_' || c.is_ascii_alphabetic() => {}
        _ => return false,
    }
    chars.all(|c| c == '_' || c.is_ascii_alphanumeric())
}
