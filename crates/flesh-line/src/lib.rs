//! Interactive line editing for flesh: the editor, syntax highlighting
//! and colour styles.

mod editor;
mod highlight;
mod style;

pub use editor::{Editor, ReadResult, Request};
pub use highlight::{highlight, Role};
pub use style::{parse_style, Theme, ROLE_NAMES};
