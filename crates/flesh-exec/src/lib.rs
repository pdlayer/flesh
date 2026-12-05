//! Expansion and execution engine of the flesh shell.

mod arith;
mod exec;
mod expand;
pub mod pattern;
mod redirect;
mod shell;
pub mod sys;

pub use arith::parse_number;
pub use shell::*;
