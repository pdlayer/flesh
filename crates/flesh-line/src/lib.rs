//! Interactive line editing for flesh: the editor, syntax highlighting
//! and colour styles.

mod editor;
mod highlight;
mod style;

pub use editor::{Candidate, Completion, Editor, ReadResult, Request};
pub use highlight::{highlight, highlight_with, Role};
pub use style::{parse_style, Theme, ROLE_NAMES};
