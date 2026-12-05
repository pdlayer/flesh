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
    /// For each pipe between `commands[i]` and `commands[i + 1]`, true for
    /// `|&` (pipe both stdout and stderr, bash) and false for `|`.
    pub pipe_stderr: Vec<bool>,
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
    /// The definition as written, for `declare -f` and `type`.
    pub source: String,
}

#[derive(Debug, Clone, Default)]
pub struct SimpleCommand {
    pub assignments: Vec<Assignment>,
    pub words: Vec<Word>,
    pub redirects: Vec<Redirect>,
    /// `local a=(1 2)` and friends: array assignments given as arguments to
    /// a declaration command, applied after it ran (bash).
    pub decl_assignments: Vec<Assignment>,
    /// 1-based source line, for error messages and LINENO.
    pub line: usize,
}

#[derive(Debug, Clone)]
pub struct Assignment {
    pub name: String,
    pub value: Word,
    /// `a[i]=v`
    pub index: Option<Word>,
    /// `a=(x y z)`
    pub array: Option<Vec<Word>>,
    /// `a+=v` / `a+=(v)`
    pub append: bool,
}

impl Assignment {
    pub fn scalar(name: String, value: Word) -> Self {
        Assignment { name, value, index: None, array: None, append: false }
    }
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
    /// `[[ ... ]]`
    Cond(CondExpr),
    /// `(( ... ))`: true when the expression is non-zero.
    Arith(Word),
    /// `for (( init; cond; step ))`
    ArithFor {
        init: Word,
        cond: Word,
        step: Word,
        body: Program,
    },
}

#[derive(Debug, Clone)]
pub enum CondExpr {
    And(Box<CondExpr>, Box<CondExpr>),
    Or(Box<CondExpr>, Box<CondExpr>),
    Not(Box<CondExpr>),
    /// A lone word: true when not empty.
    Word(Word),
    Unary(String, Word),
    /// For `==`/`!=` the right side is a pattern, for `=~` a regex.
    Binary(Word, String, Word),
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
    pub end: CaseEnd,
}

/// How a `case` arm ends.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum CaseEnd {
    /// `;;` (or the last arm before `esac`): stop.
    #[default]
    Break,
    /// `;&` (bash): run the next arm's body too, without testing it.
    FallThrough,
    /// `;;&` (bash): go on testing the following patterns.
    TestNext,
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
    HereString, // <<< (bash)
    OutputBoth, // &> (bash): stdout and stderr to a file
    AppendBoth, // &>> (bash)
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
    /// `<(cmd)` or `>(cmd)` (bash): expands to a /dev/fd path.
    ProcSubst { output: bool, prog: Program },
}

#[derive(Debug, Clone)]
pub struct Param {
    pub name: String,
    pub op: ParamOp,
    /// `${a[i]}`; `@` and `*` select all elements.
    pub index: Option<Word>,
    /// `${!name}`: the value names the variable to use.
    pub indirect: bool,
}

impl Param {
    pub fn plain(name: impl Into<String>) -> Self {
        Param { name: name.into(), op: ParamOp::Plain, index: None, indirect: false }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReplaceMode {
    First,
    All,
    Prefix,
    Suffix,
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
    /// `${v:offset:length}` (bash)
    Substring { offset: Word, length: Option<Word> },
    /// `${v/pat/rep}` and variants (bash)
    Replace { mode: ReplaceMode, pattern: Word, with: Word },
    /// `${v^}` `${v^^}` `${v,}` `${v,,}` (bash)
    Case { upper: bool, all: bool },
    /// `${v@Q}` `${v@U}` `${v@u}` `${v@L}` (bash)
    Transform(char),
    /// `${!a[@]}`: the keys of an array (bash)
    Keys,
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
