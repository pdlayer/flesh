//! Expansion and execution engine of the flesh shell.

mod arith;
mod bash;
mod exec;
mod expand;
mod jobs;
pub mod pattern;
mod redirect;
mod regex;
mod shell;
mod traps;
pub mod sys;

pub use arith::parse_number;
pub use jobs::{describe_state, Job, JobState, Proc};
pub use regex::Regex;
pub use shell::*;
