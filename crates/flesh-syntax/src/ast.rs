use std::rc::Rc;

/// Character offsets into the parsed source. Kept on words so that
/// diagnostics and highlighting can point at the exact text.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Span {
    pub start: usize,
    pub end: usize,
}

#[derive(Debug, Clone, Default)]
pub struct Program {
    pub items: Vec<ListItem>,
}

#[derive(Debug, Clone)]
pub struct ListItem {
    pub and_or: AndOr,
    pub background: bool,
}

#[derive(Debug, Clone)]
pub struct AndOr {
    pub first: Pipeline,
    pub rest: Vec<(AndOrOp, Pipeline)>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AndOrOp {
    And,
    Or,
}

#[derive(Debug, Clone)]
pub struct Pipeline {
    pub negated: bool,
    pub commands: Vec<Command>,
}

#[derive(Debug, Clone)]
pub enum Command {
    Simple(SimpleCommand),
    Compound(CompoundCommand, Vec<Redirect>),
    // Shared because the function table keeps the body alive after the
    // program that defined it has been dropped.
    FunctionDef(Rc<FunctionDef>),
}

#[derive(Debug, Clone)]
pub struct FunctionDef {
    pub name: String,
    pub body: Command,
}

#[derive(Debug, Clone, Default)]
pub struct SimpleCommand {
    pub assignments: Vec<Assignment>,
    pub words: Vec<Word>,
    pub redirects: Vec<Redirect>,
}

#[derive(Debug, Clone)]
pub struct Assignment {
    pub name: String,
    pub value: Word,
}

#[derive(Debug, Clone)]
pub enum CompoundCommand {
    Brace(Program),
    Subshell(Program),
    If {
        branches: Vec<(Program, Program)>,
        otherwise: Option<Program>,
    },
    Loop {
        kind: LoopKind,
        cond: Program,
        body: Program,
    },
    For {
        var: String,
        // None means "for name do": iterate over the positional parameters.
        words: Option<Vec<Word>>,
        body: Program,
    },
    Case {
        word: Word,
        arms: Vec<CaseArm>,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LoopKind {
    While,
    Until,
}

#[derive(Debug, Clone)]
pub struct CaseArm {
    pub patterns: Vec<Word>,
    pub body: Program,
}

#[derive(Debug, Clone)]
pub struct Redirect {
    pub fd: Option<i32>,
    pub op: RedirOp,
    // For here-documents this is the body, not the delimiter.
    pub target: Word,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RedirOp {
    Input,     // <
    Output,    // >
    Clobber,   // >|
    Append,    // >>
    ReadWrite, // <>
    DupInput,  // <&
    DupOutput, // >&
    HereDoc,   // << and <<-
}

#[derive(Debug, Clone, Default)]
pub struct Word {
    pub parts: Vec<WordPart>,
    pub span: Span,
}

#[derive(Debug, Clone)]
pub enum WordPart {
    /// Unquoted text: subject to globbing and tilde expansion.
    Literal(String),
    /// Text protected by single quotes or a backslash.
    Quoted(String),
    DoubleQuoted(Vec<WordPart>),
    Param(Param),
    CommandSubst(Program),
    Arith(Word),
}

#[derive(Debug, Clone)]
pub struct Param {
    pub name: String,
    pub op: ParamOp,
}

#[derive(Debug, Clone)]
pub enum ParamOp {
    Plain,
    Length,
    // `null` is the colon form: an empty value counts as unset.
    Default { null: bool, word: Word },
    Assign { null: bool, word: Word },
    Error { null: bool, word: Word },
    Alternative { null: bool, word: Word },
    TrimSuffix { longest: bool, pattern: Word },
    TrimPrefix { longest: bool, pattern: Word },
}

impl Word {
    /// The word's text when it is a single unquoted literal.
    pub fn as_literal(&self) -> Option<&str> {
        match self.parts.as_slice() {
            [WordPart::Literal(s)] => Some(s),
            _ => None,
        }
    }
}
