use std::collections::HashMap;
use std::fmt;
use std::rc::Rc;

use crate::ast::*;
use crate::is_name;

#[derive(Debug, Clone)]
pub struct ParseError {
    pub message: String,
    /// Character offset where the problem was found.
    pub pos: usize,
    /// The input ended before the construct was finished. An interactive
    /// shell uses this to ask for another line instead of reporting an error.
    pub incomplete: bool,
}

impl fmt::Display for ParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for ParseError {}

type Result<T> = std::result::Result<T, ParseError>;

const RESERVED: &[&str] = &[
    "if", "then", "else", "elif", "fi", "do", "done", "case", "esac", "while", "until", "for", "{",
    "}", "!",
];

/// Recursive-descent parser working directly on characters. Shell tokens
/// depend on context (a `}` or `in` is only special in some places), so a
/// separate tokenizer would have to know as much as the parser does.
pub struct Parser {
    s: Vec<char>,
    pos: usize,
    // Here-document bodies start after the next newline, while the parser
    // is still in the middle of that line. When the newline is reached, the
    // parser jumps over the bodies it has already consumed: (newline, resume).
    heredoc_jump: Option<(usize, usize)>,
    aliases: Rc<HashMap<String, String>>,
    // Aliases being expanded and where their text ends: an alias may not
    // expand itself again inside its own text (`alias ls='ls -F'`).
    alias_guard: Vec<(String, usize)>,
    // An alias whose value ends in a blank makes the word after its text
    // an alias candidate too. Holds where that text ends.
    alias_next_from: Option<usize>,
    // Spans of what the parser recognised, for syntax highlighting.
    tokens: Option<Vec<(Span, TokenKind)>>,
    features: Features,
    // Last position whose line is known, so line numbers cost no rescan of
    // the whole script for every command.
    line_cache: (usize, usize),
    // True while parsing inside `"..."` (so `'` inside `"${x:-don't}"` is
    // literal and `\"` inside double-quoted backticks is unescaped).
    in_dquote: bool,
}

/// bash syntax the parser accepts, switched on with `set -o` options.
/// All off is strict POSIX: `[[`, `((` and `a=(` then mean what POSIX
/// says (or are errors), so scripts behave exactly as under dash.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Features {
    pub dbracket: bool,
    pub arrays: bool,
    pub herestring: bool,
    pub subst: bool,
    pub procsubst: bool,
    pub arithfor: bool,
    /// Words may contain `?(..)`, `*(..)`, `+(..)`, `@(..)` and `!(..)`.
    pub extglob: bool,
    /// `&>file` and `&>>file` (otherwise `cmd &>file` is `cmd &` then `>file`).
    pub ampredir: bool,
}

/// What a piece of source text is, as far as highlighting cares.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TokenKind {
    Keyword,
    Operator,
    Redirect,
    Command,
    Argument,
    Assignment,
    String,
    Variable,
    Substitution,
    Comment,
}

impl Parser {
    pub fn new(src: &str) -> Self {
        Parser {
            s: src.chars().collect(),
            pos: 0,
            heredoc_jump: None,
            aliases: Rc::new(HashMap::new()),
            alias_guard: Vec::new(),
            alias_next_from: None,
            tokens: None,
            features: Features::default(),
            line_cache: (0, 1),
            in_dquote: false,
        }
    }

    fn current_line(&mut self) -> usize {
        let (mut p, mut line) = self.line_cache;
        if self.pos < p {
            p = 0;
            line = 1;
        }
        let end = self.pos.min(self.s.len());
        line += self.s[p..end].iter().filter(|&&c| c == '\n').count();
        self.line_cache = (end, line);
        line
    }

    pub fn set_features(&mut self, f: Features) {
        self.features = f;
    }

    /// A parser that also records token spans for highlighting.
    pub fn with_tokens(src: &str) -> Self {
        let mut p = Parser::new(src);
        p.tokens = Some(Vec::new());
        p
    }

    pub fn take_tokens(&mut self) -> Vec<(Span, TokenKind)> {
        self.tokens.take().unwrap_or_default()
    }

    fn mark(&mut self, start: usize, end: usize, kind: TokenKind) {
        if let Some(t) = self.tokens.as_mut() {
            if end > start {
                t.push((Span { start, end }, kind));
            }
        }
    }

    fn consume(&mut self, n: usize, kind: TokenKind) {
        self.mark(self.pos, self.pos + n, kind);
        self.pos += n;
    }

    /// Aliases to apply from the next command on.
    pub fn set_aliases(&mut self, aliases: Rc<HashMap<String, String>>) {
        self.aliases = aliases;
    }

    fn sub_parser(&self, src: &str) -> Parser {
        let mut p = Parser::new(src);
        p.aliases = Rc::clone(&self.aliases);
        p.features = self.features;
        p
    }

    /// Scans from `self.pos` (just after opening `((`) to the closing `))`,
    /// respecting quotes, escapes and nested parentheses.
    /// Returns `Ok(Some(text))` if `))` was found, `Ok(None)` if a single `)`
    /// closed the first `(` (meaning it's a nested subshell, not arithmetic),
    /// or `Err` on EOF.
    fn try_read_arith_text(&mut self) -> Result<Option<String>> {
        let begin = self.pos;
        let mut depth = 0usize;
        loop {
            match self.peek() {
                None => return self.err("unterminated arithmetic expression"),
                Some('\\') => {
                    self.pos += 1;
                    if self.peek().is_some() {
                        self.pos += 1;
                    }
                    continue;
                }
                Some('\'') => {
                    self.pos += 1;
                    while self.peek().is_some_and(|c| c != '\'') {
                        self.pos += 1;
                    }
                    if self.peek() == Some('\'') {
                        self.pos += 1;
                    }
                    continue;
                }
                Some('"') => {
                    self.pos += 1;
                    while let Some(c) = self.peek() {
                        if c == '\\' {
                            self.pos += 2;
                        } else if c == '"' {
                            self.pos += 1;
                            break;
                        } else {
                            self.pos += 1;
                        }
                    }
                    continue;
                }
                Some('(') => depth += 1,
                Some(')') if depth == 0 => {
                    if self.peek_at(1) == Some(')') {
                        break;
                    }
                    return Ok(None);
                }
                Some(')') => depth -= 1,
                _ => {}
            }
            self.pos += 1;
        }
        let text: String = self.s[begin..self.pos].iter().collect();
        self.mark(begin.saturating_sub(2), self.pos + 2, TokenKind::Substitution);
        self.pos += 2;
        Ok(Some(text))
    }

    /// Reads raw text up to the `))` that closes an arithmetic expression,
    /// with the cursor just after the opening `((`.
    fn read_arith_text(&mut self) -> Result<String> {
        match self.try_read_arith_text()? {
            Some(t) => Ok(t),
            None => self.err("unterminated arithmetic expression"),
        }
    }

    fn arith_word(&self, text: &str) -> Result<Word> {
        let mut sub = self.sub_parser(text);
        Ok(Word { parts: sub.parse_dq_parts(true)?, span: Span::default() })
    }

    /// A subscript is an ordinary word (quotes are removed, so
    /// `m["a key"]` names the key `a key`); indexed arrays then evaluate
    /// it as arithmetic.
    fn subscript_word(&self, text: &str) -> Result<Word> {
        let mut sub = self.sub_parser(text);
        let w = sub.parse_word_until(|_| false, true)?;
        Ok(Word { parts: w.parts, span: Span::default() })
    }

    fn parse_arith_for(&mut self) -> Result<CompoundCommand> {
        self.pos += 2;
        let text = self.read_arith_text()?;
        let mut parts: Vec<String> = Vec::new();
        let mut depth = 0i32;
        let mut cur = String::new();
        for c in text.chars() {
            match c {
                '(' => depth += 1,
                ')' => depth -= 1,
                ';' if depth == 0 => {
                    parts.push(std::mem::take(&mut cur));
                    continue;
                }
                _ => {}
            }
            cur.push(c);
        }
        parts.push(cur);
        if parts.len() != 3 {
            return self.err("for ((: expected three expressions separated by ';'");
        }
        self.skip_blanks();
        if self.peek() == Some(';') {
            self.consume(1, TokenKind::Operator);
        }
        self.expect_reserved("do")?;
        let body = self.parse_list(&["done"], false)?;
        self.expect_reserved("done")?;
        Ok(CompoundCommand::ArithFor {
            init: self.arith_word(&parts[0])?,
            cond: self.arith_word(&parts[1])?,
            step: self.arith_word(&parts[2])?,
            body,
        })
    }

    fn skip_cond_blanks(&mut self) {
        loop {
            match self.peek() {
                Some(' ') | Some('\t') => self.pos += 1,
                Some('\\') if self.peek_at(1) == Some('\n') => self.pos += 2,
                _ => return,
            }
        }
    }

    fn skip_cond_space(&mut self) {
        loop {
            self.skip_cond_blanks();
            if self.peek() == Some('\n') {
                self.newline();
            } else {
                return;
            }
        }
    }

    fn parse_cond(&mut self) -> Result<CompoundCommand> {
        self.consume(2, TokenKind::Keyword);
        // bash reads extended patterns inside [[ ]] whether or not extglob
        // is on.
        let saved = self.features.extglob;
        self.features.extglob = true;
        let e = self.cond_or();
        self.features.extglob = saved;
        let e = e?;
        self.skip_cond_space();
        if !self.word_at("]]") {
            return self.err("expected ']]'");
        }
        self.consume(2, TokenKind::Keyword);
        Ok(CompoundCommand::Cond(e))
    }

    fn cond_or(&mut self) -> Result<CondExpr> {
        let mut l = self.cond_and()?;
        loop {
            self.skip_cond_space();
            if !self.starts_with("||") {
                return Ok(l);
            }
            self.consume(2, TokenKind::Operator);
            let r = self.cond_and()?;
            l = CondExpr::Or(Box::new(l), Box::new(r));
        }
    }

    fn cond_and(&mut self) -> Result<CondExpr> {
        let mut l = self.cond_not()?;
        loop {
            self.skip_cond_space();
            if !self.starts_with("&&") {
                return Ok(l);
            }
            self.consume(2, TokenKind::Operator);
            let r = self.cond_not()?;
            l = CondExpr::And(Box::new(l), Box::new(r));
        }
    }

    fn at_cond_binary_op(&self) -> bool {
        const BINARY: &[&str] =
            &["==", "!=", "=~", "=", "-eq", "-ne", "-lt", "-le", "-gt", "-ge", "-nt", "-ot", "-ef"];
        self.starts_with("<") || self.starts_with(">") || BINARY.iter().any(|op| self.word_at(op))
    }

    fn cond_not(&mut self) -> Result<CondExpr> {
        self.skip_cond_space();
        if self.word_at("!") {
            let save = self.pos;
            let tok_len = self.tokens.as_ref().map(|t| t.len());
            self.consume(1, TokenKind::Operator);
            self.skip_cond_space();
            if !self.at_cond_binary_op() && !self.word_at("]]") && !self.starts_with("&&") && !self.starts_with("||") && self.peek() != Some(')') {
                return Ok(CondExpr::Not(Box::new(self.cond_not()?)));
            }
            self.pos = save;
            if let (Some(t), Some(n)) = (self.tokens.as_mut(), tok_len) {
                t.truncate(n);
            }
        }
        self.cond_primary()
    }

    fn cond_word(&mut self) -> Result<Word> {
        self.skip_cond_space();
        if self.at_end() || self.word_at("]]") || self.starts_with("&&") || self.starts_with("||") {
            return self.unexpected();
        }
        let w = self.parse_word()?;
        self.mark(w.span.start, w.span.end, TokenKind::Argument);
        Ok(w)
    }

    /// The right side of `=~`: bash lets regex groups and `|` stand
    /// unquoted there, so it is read up to the next blank outside
    /// parentheses.
    fn cond_regex_word(&mut self) -> Result<Word> {
        self.skip_cond_space();
        let start = self.pos;
        let mut depth = 0usize;
        let mut brace_depth = 0usize;
        let mut in_bracket = false;
        let mut bracket_start = 0usize;
        while let Some(c) = self.peek() {
            if in_bracket {
                match c {
                    '\\' => {
                        self.pos += 2;
                        continue;
                    }
                    '[' if matches!(self.peek_at(1), Some(':' | '.' | '=')) => {
                        let delim = self.peek_at(1).unwrap();
                        self.pos += 2;
                        while let Some(x) = self.peek() {
                            if x == delim && self.peek_at(1) == Some(']') {
                                self.pos += 2;
                                break;
                            }
                            self.pos += 1;
                        }
                        continue;
                    }
                    ']' if self.pos > bracket_start
                        && !(self.pos == bracket_start + 1 && matches!(self.s.get(bracket_start), Some('^' | '!'))) =>
                    {
                        in_bracket = false;
                    }
                    _ => {}
                }
                self.pos += 1;
                continue;
            }
            match c {
                ' ' | '\t' | '\n' if depth == 0 && brace_depth == 0 => break,
                '(' => depth += 1,
                ')' if depth == 0 && brace_depth == 0 => break,
                ')' if depth > 0 => depth -= 1,
                '[' => {
                    in_bracket = true;
                    bracket_start = self.pos + 1;
                }
                '$' if self.peek_at(1) == Some('{') => {
                    brace_depth += 1;
                    self.pos += 2;
                    continue;
                }
                '}' if brace_depth > 0 => brace_depth -= 1,
                '\\' => self.pos += 1,
                '\'' | '"' => {
                    self.pos += 1;
                    while self.peek().is_some_and(|x| x != c) {
                        if c == '"' && self.peek() == Some('\\') {
                            self.pos += 1;
                        }
                        self.pos += 1;
                    }
                }
                _ => {}
            }
            self.pos += 1;
        }
        let end = self.pos.min(self.s.len());
        self.pos = end;
        let text: String = self.s[start..end].iter().collect();
        if text.is_empty() {
            return self.unexpected();
        }
        self.mark(start, end, TokenKind::String);
        let mut sub = self.sub_parser(&text);
        let w = sub.parse_word_until(|_| false, true)?;
        Ok(Word { parts: w.parts, span: Span { start, end } })
    }

    fn cond_primary(&mut self) -> Result<CondExpr> {
        self.skip_cond_space();
        if self.peek() == Some('(') {
            self.consume(1, TokenKind::Operator);
            let e = self.cond_or()?;
            self.skip_cond_space();
            if self.peek() != Some(')') {
                return self.err("expected ')'");
            }
            self.consume(1, TokenKind::Operator);
            return Ok(e);
        }
        const UNARY: &[&str] = &[
            "-a", "-b", "-c", "-d", "-e", "-f", "-g", "-h", "-k", "-p", "-r", "-s", "-t", "-u", "-w", "-x", "-G", "-L",
            "-N", "-O", "-S", "-z", "-n", "-v", "-o",
        ];
        if let Some(op) = UNARY.iter().find(|op| self.word_at(op)) {
            let save = self.pos;
            let tok_len = self.tokens.as_ref().map(|t| t.len());
            self.consume(2, TokenKind::Operator);
            self.skip_cond_space();
            if !(self.at_cond_binary_op()
                || self.word_at("]]")
                || self.starts_with("&&")
                || self.starts_with("||")
                || self.peek() == Some(')'))
            {
                let w = self.cond_word()?;
                return Ok(CondExpr::Unary(op.to_string(), w));
            }
            self.pos = save;
            if let (Some(t), Some(n)) = (self.tokens.as_mut(), tok_len) {
                t.truncate(n);
            }
        }
        let left = self.cond_word()?;
        self.skip_cond_blanks();
        const BINARY: &[&str] =
            &["==", "!=", "=~", "=", "-eq", "-ne", "-lt", "-le", "-gt", "-ge", "-nt", "-ot", "-ef"];
        if self.starts_with("<") || self.starts_with(">") {
            let op = self.peek().unwrap().to_string();
            self.consume(1, TokenKind::Operator);
            let right = self.cond_word()?;
            return Ok(CondExpr::Binary(left, op, right));
        }
        if let Some(op) = BINARY.iter().find(|op| self.word_at(op)) {
            self.consume(op.len(), TokenKind::Operator);
            let right = if *op == "=~" { self.cond_regex_word()? } else { self.cond_word()? };
            return Ok(CondExpr::Binary(left, op.to_string(), right));
        }
        Ok(CondExpr::Word(left))
    }

    /// Scans from `open` (pointing at `[`) to its matching `]`, respecting
    /// quotes, escapes and nested brackets.
    fn scan_bracket_end(&self, open: usize, stop_at_newline: bool) -> Option<usize> {
        let mut p = open;
        let mut depth = 0usize;
        while let Some(&c) = self.s.get(p) {
            if stop_at_newline && c == '\n' {
                return None;
            }
            match c {
                '\\' => {
                    p += 2;
                    continue;
                }
                '\'' => {
                    p += 1;
                    while self.s.get(p).is_some_and(|&x| x != '\'') {
                        p += 1;
                    }
                    if self.s.get(p) != Some(&'\'') {
                        return None;
                    }
                }
                '"' => {
                    p += 1;
                    while let Some(&x) = self.s.get(p) {
                        if x == '\\' {
                            p += 2;
                            continue;
                        }
                        if x == '"' {
                            break;
                        }
                        p += 1;
                    }
                    if self.s.get(p) != Some(&'"') {
                        return None;
                    }
                }
                '[' => depth += 1,
                ']' => {
                    depth -= 1;
                    if depth == 0 {
                        return Some(p);
                    }
                }
                _ => {}
            }
            p += 1;
        }
        None
    }

    /// Recognises `name=`, `name+=`, `name[sub]=` at the cursor (bash forms
    /// only with arrays on) and parses the whole assignment, including an
    /// `(a b c)` array value.
    fn try_parse_assignment(&mut self) -> Result<Option<(Assignment, Span)>> {
        if !self.features.arrays {
            return Ok(None);
        }
        let start = self.pos;
        let mut p = self.pos;
        while self.s.get(p).is_some_and(|c| *c == '_' || c.is_ascii_alphanumeric()) {
            p += 1;
        }
        let name: String = self.s[start..p].iter().collect();
        if !is_name(&name) {
            return Ok(None);
        }
        let mut index_text = None;
        if self.s.get(p) == Some(&'[') {
            let open = p;
            let Some(close) = self.scan_bracket_end(open, true) else {
                return Ok(None);
            };
            index_text = Some(self.s[open + 1..close].iter().collect::<String>());
            p = close + 1;
        }
        let append = self.s.get(p) == Some(&'+');
        if append {
            p += 1;
        }
        if self.s.get(p) != Some(&'=') {
            return Ok(None);
        }
        self.mark(start, p + 1, TokenKind::Assignment);
        self.pos = p + 1;
        let index = match index_text {
            Some(t) => Some(self.subscript_word(&t)?),
            None => None,
        };
        if self.peek() == Some('(') && index.is_none() {
            self.consume(1, TokenKind::Operator);
            let mut items = Vec::new();
            loop {
                self.skip_space_and_newlines();
                match self.peek() {
                    None => return self.err("unterminated array assignment"),
                    Some(')') => {
                        self.consume(1, TokenKind::Operator);
                        break;
                    }
                    _ => {
                        let w = self.parse_word()?;
                        self.mark(w.span.start, w.span.end, TokenKind::Argument);
                        items.push(w);
                    }
                }
            }
            let a = Assignment { name, value: Word::default(), index: None, array: Some(items), append };
            return Ok(Some((a, Span { start, end: self.pos })));
        }
        let value = self.parse_word_until(|c| matches!(c, ' ' | '\t' | '\n' | ';' | '&' | '|' | '<' | '>' | '(' | ')'), true)?;
        let a = Assignment { name, value, index, array: None, append };
        Ok(Some((a, Span { start, end: self.pos })))
    }

    /// Replaces an alias name at the cursor with its value, directly in the
    /// source, so the value is parsed like text the user typed. Returns
    /// true if something was replaced.
    fn expand_alias_here(&mut self) -> bool {
        if self.aliases.is_empty() {
            return false;
        }
        let pos = self.pos;
        self.alias_guard.retain(|(_, end)| *end > pos);
        let start = self.pos;
        let mut end = start;
        while end < self.s.len() && !Self::is_delim(Some(self.s[end])) {
            if matches!(self.s[end], '\'' | '"' | '\\' | '$' | '`') {
                return false;
            }
            end += 1;
        }
        if end == start {
            return false;
        }
        let name: String = self.s[start..end].iter().collect();
        if self.alias_guard.iter().any(|(n, _)| *n == name) {
            return false;
        }
        let Some(value) = self.aliases.get(&name).cloned() else { return false };
        let chars: Vec<char> = value.chars().collect();
        let delta = chars.len() as isize - (end - start) as isize;
        let shift = |p: usize| if p >= end { (p as isize + delta) as usize } else { p };
        if let Some((nl, resume)) = self.heredoc_jump {
            self.heredoc_jump = Some((shift(nl), shift(resume)));
        }
        for g in self.alias_guard.iter_mut() {
            g.1 = shift(g.1);
        }
        self.alias_next_from = self.alias_next_from.map(shift);
        let len = chars.len();
        self.s.splice(start..end, chars);
        self.alias_guard.push((name, start + len));
        if value.ends_with(' ') || value.ends_with('\t') {
            self.alias_next_from = Some(start + len);
        }
        true
    }

    pub fn pos(&self) -> usize {
        self.pos
    }

    /// 1-based line number of a character offset, for diagnostics.
    pub fn line_of(&self, pos: usize) -> usize {
        1 + self.s[..pos.min(self.s.len())].iter().filter(|&&c| c == '\n').count()
    }

    /// Parses everything up to the end of the input.
    pub fn parse_all(&mut self) -> Result<Program> {
        let mut prog = Program::default();
        while let Some(p) = self.next_command()? {
            prog.items.extend(p.items);
        }
        Ok(prog)
    }

    /// Parses one complete command line. Scripts are executed line by line,
    /// as POSIX requires: a syntax error further down must not prevent the
    /// lines before it from running, and earlier lines may change how later
    /// ones behave.
    pub fn next_command(&mut self) -> Result<Option<Program>> {
        self.skip_space_and_newlines();
        if self.at_end() {
            return Ok(None);
        }
        let mut prog = Program::default();
        loop {
            let and_or = self.parse_and_or()?;
            self.skip_blanks();
            let background = match self.peek() {
                Some('&') => {
                    self.consume(1, TokenKind::Operator);
                    true
                }
                Some(';') if !matches!(self.peek_at(1), Some(';') | Some('&')) => {
                    self.consume(1, TokenKind::Operator);
                    false
                }
                Some('\n') | None => false,
                Some(c) => return self.err(format!("unexpected '{}'", c)),
            };
            prog.items.push(ListItem { and_or, background });
            self.skip_blanks();
            match self.peek() {
                None => return Ok(Some(prog)),
                Some('\n') => {
                    self.newline();
                    return Ok(Some(prog));
                }
                _ => {}
            }
        }
    }

    // ---- helpers ----

    fn at_end(&self) -> bool {
        self.pos >= self.s.len()
    }

    fn peek(&self) -> Option<char> {
        self.s.get(self.pos).copied()
    }

    fn peek_at(&self, n: usize) -> Option<char> {
        self.s.get(self.pos + n).copied()
    }

    fn starts_with(&self, t: &str) -> bool {
        let mut i = self.pos;
        for c in t.chars() {
            if self.s.get(i) != Some(&c) {
                return false;
            }
            i += 1;
        }
        true
    }

    fn err<T>(&self, message: impl Into<String>) -> Result<T> {
        Err(ParseError { message: message.into(), pos: self.pos, incomplete: self.at_end() })
    }

    fn unexpected<T>(&self) -> Result<T> {
        match self.peek() {
            None => self.err("unexpected end of file"),
            Some('\n') => self.err("unexpected newline"),
            Some(c) => {
                if let Some(w) = self.reserved_here() {
                    self.err(format!("unexpected '{}'", w))
                } else {
                    self.err(format!("unexpected '{}'", c))
                }
            }
        }
    }

    fn skip_blanks(&mut self) {
        loop {
            match self.peek() {
                Some(' ') | Some('\t') => self.pos += 1,
                Some('\\') if self.peek_at(1) == Some('\n') => self.pos += 2,
                // A comment can only start where a token can start, which is
                // exactly where this function is called.
                Some('#') => {
                    let start = self.pos;
                    while let Some(c) = self.peek() {
                        if c == '\n' {
                            break;
                        }
                        self.pos += 1;
                    }
                    self.mark(start, self.pos, TokenKind::Comment);
                }
                _ => return,
            }
        }
    }

    fn skip_space_and_newlines(&mut self) {
        loop {
            self.skip_blanks();
            if self.peek() == Some('\n') {
                self.newline();
            } else {
                return;
            }
        }
    }

    fn newline(&mut self) {
        match self.heredoc_jump {
            Some((nl, resume)) if nl == self.pos => {
                self.pos = resume;
                self.heredoc_jump = None;
            }
            _ => self.pos += 1,
        }
    }

    fn is_delim(c: Option<char>) -> bool {
        match c {
            None => true,
            Some(c) => matches!(c, ' ' | '\t' | '\n' | ';' | '&' | '|' | '(' | ')' | '<' | '>'),
        }
    }

    fn word_at(&self, w: &str) -> bool {
        self.starts_with(w) && Self::is_delim(self.peek_at(w.chars().count()))
    }

    fn reserved_here(&self) -> Option<&'static str> {
        RESERVED.iter().copied().find(|w| self.word_at(w))
    }

    fn at_stop(&self, stops: &[&str]) -> bool {
        stops.iter().any(|&s| match s {
            ")" => self.peek() == Some(')'),
            ";;" => self.starts_with(";;") || self.starts_with(";&"),
            w => self.word_at(w),
        })
    }

    fn expect_reserved(&mut self, w: &str) -> Result<()> {
        self.skip_space_and_newlines();
        if self.word_at(w) {
            self.consume(w.chars().count(), TokenKind::Keyword);
            Ok(())
        } else if self.at_end() {
            self.err(format!("unexpected end of file (expecting '{}')", w))
        } else {
            let e: Result<()> = self.unexpected();
            let mut e = e.unwrap_err();
            e.message = format!("{} (expecting '{}')", e.message, w);
            Err(e)
        }
    }

    // ---- grammar ----

    fn parse_list(&mut self, stops: &[&str], allow_empty: bool) -> Result<Program> {
        let mut prog = Program::default();
        loop {
            self.skip_space_and_newlines();
            if self.at_end() {
                return self.err("unexpected end of file");
            }
            if self.at_stop(stops) {
                if prog.items.is_empty() && !allow_empty {
                    return self.unexpected();
                }
                return Ok(prog);
            }
            let and_or = self.parse_and_or()?;
            self.skip_blanks();
            let background = match self.peek() {
                Some('&') => {
                    self.consume(1, TokenKind::Operator);
                    true
                }
                Some(';') if !matches!(self.peek_at(1), Some(';') | Some('&')) => {
                    self.consume(1, TokenKind::Operator);
                    false
                }
                Some('\n') => {
                    self.newline();
                    false
                }
                _ => false,
            };
            prog.items.push(ListItem { and_or, background });
        }
    }

    fn parse_and_or(&mut self) -> Result<AndOr> {
        let first = self.parse_pipeline()?;
        let mut rest = Vec::new();
        loop {
            self.skip_blanks();
            let op = if self.starts_with("&&") {
                AndOrOp::And
            } else if self.starts_with("||") {
                AndOrOp::Or
            } else {
                break;
            };
            self.consume(2, TokenKind::Operator);
            self.skip_space_and_newlines();
            rest.push((op, self.parse_pipeline()?));
        }
        Ok(AndOr { first, rest })
    }

    fn parse_pipeline(&mut self) -> Result<Pipeline> {
        self.skip_blanks();
        let mut negated = false;
        while self.word_at("!") {
            self.consume(1, TokenKind::Keyword);
            negated = !negated;
            self.skip_blanks();
        }
        let mut commands = vec![self.parse_command()?];
        let mut pipe_stderr = Vec::new();
        loop {
            self.skip_blanks();
            if self.peek() == Some('|') && self.peek_at(1) != Some('|') {
                let both = self.features.ampredir && self.peek_at(1) == Some('&');
                self.consume(if both { 2 } else { 1 }, TokenKind::Operator);
                self.skip_space_and_newlines();
                pipe_stderr.push(both);
                commands.push(self.parse_command()?);
            } else {
                break;
            }
        }
        Ok(Pipeline { negated, commands, pipe_stderr })
    }

    fn parse_command(&mut self) -> Result<Command> {
        self.skip_blanks();
        self.alias_next_from = None;
        let mut guard = 0;
        while guard < 100 && self.expand_alias_here() {
            self.skip_blanks();
            guard += 1;
        }
        match self.peek() {
            None => return self.err("unexpected end of file"),
            Some('(') if self.features.arithfor && self.peek_at(1) == Some('(') => {
                let save = self.pos;
                let tok_len = self.tokens.as_ref().map(|t| t.len());
                self.pos += 2;
                if let Some(text) = self.try_read_arith_text()? {
                    let c = CompoundCommand::Arith(self.arith_word(&text)?);
                    let redirects = self.parse_redirects()?;
                    return Ok(Command::Compound(c, redirects));
                }
                self.pos = save;
                if let (Some(t), Some(n)) = (self.tokens.as_mut(), tok_len) {
                    t.truncate(n);
                }
                self.consume(1, TokenKind::Operator);
                let body = self.parse_list(&[")"], false)?;
                self.consume(1, TokenKind::Operator);
                let redirects = self.parse_redirects()?;
                return Ok(Command::Compound(CompoundCommand::Subshell(body), redirects));
            }
            Some('(') => {
                self.consume(1, TokenKind::Operator);
                let body = self.parse_list(&[")"], false)?;
                self.consume(1, TokenKind::Operator);
                let redirects = self.parse_redirects()?;
                return Ok(Command::Compound(CompoundCommand::Subshell(body), redirects));
            }
            Some(c) if matches!(c, ';' | '&' | '|' | ')' | '\n') => return self.unexpected(),
            _ => {}
        }
        if self.features.dbracket && self.word_at("[[") {
            let c = self.parse_cond()?;
            let redirects = self.parse_redirects()?;
            return Ok(Command::Compound(c, redirects));
        }
        if self.word_at("function") {
            if let Some(f) = self.try_parse_function_kw()? {
                return Ok(f);
            }
        }
        let compound = match self.reserved_here() {
            None => return self.parse_simple(),
            Some("{") => {
                self.consume(1, TokenKind::Keyword);
                let body = self.parse_list(&["}"], false)?;
                self.expect_reserved("}")?;
                CompoundCommand::Brace(body)
            }
            Some("if") => self.parse_if()?,
            Some("while") => self.parse_loop(LoopKind::While)?,
            Some("until") => self.parse_loop(LoopKind::Until)?,
            Some("for") => self.parse_for()?,
            Some("case") => self.parse_case()?,
            Some(_) => return self.unexpected(),
        };
        let redirects = self.parse_redirects()?;
        Ok(Command::Compound(compound, redirects))
    }

    fn try_parse_function_kw(&mut self) -> Result<Option<Command>> {
        let start = self.pos;
        let tok_len = self.tokens.as_ref().map(|t| t.len());
        let rollback = |p: &mut Self| {
            p.pos = start;
            if let (Some(t), Some(n)) = (p.tokens.as_mut(), tok_len) {
                t.truncate(n);
            }
        };
        self.consume(8, TokenKind::Keyword);
        self.skip_blanks();
        let name_start = self.pos;
        while let Some(c) = self.peek() {
            if c.is_ascii_alphanumeric() || c == '_' {
                self.pos += 1;
            } else {
                break;
            }
        }
        let name: String = self.s[name_start..self.pos].iter().collect();
        if !is_name(&name) || !self.peek().map_or(true, |c| matches!(c, ' ' | '\t' | '\n' | '(' | '{' | ';' | '&' | '|')) {
            rollback(self);
            return Ok(None);
        }
        self.mark(name_start, self.pos, TokenKind::Command);
        self.skip_blanks();
        let mut has_parens = false;
        if self.peek() == Some('(') {
            let p_save = self.pos;
            self.pos += 1;
            self.skip_blanks();
            if self.peek() == Some(')') {
                self.pos += 1;
                self.mark(p_save, p_save + 1, TokenKind::Operator);
                self.mark(self.pos - 1, self.pos, TokenKind::Operator);
                has_parens = true;
            } else {
                // Not empty `()` — may be a subshell body `( ... )`.
                self.pos = p_save;
            }
        }
        self.skip_space_and_newlines();
        let starts_compound = matches!(self.peek(), Some('('))
            || (self.features.dbracket && self.word_at("[["))
            || matches!(self.reserved_here(), Some("{" | "if" | "while" | "until" | "for" | "case"));
        if !has_parens && !starts_compound {
            rollback(self);
            return Ok(None);
        }
        let body = self.parse_command()?;
        if !matches!(body, Command::Compound(..)) {
            return self.err("function body must be a compound command");
        }
        let source: String = self.s[start..self.pos].iter().collect();
        Ok(Some(Command::FunctionDef(std::rc::Rc::new(FunctionDef { name, body, source }))))
    }

    fn parse_redirects(&mut self) -> Result<Vec<Redirect>> {
        let mut out = Vec::new();
        loop {
            self.skip_blanks();
            match self.try_parse_redirect()? {
                Some(r) => out.push(r),
                None => return Ok(out),
            }
        }
    }

    fn parse_if(&mut self) -> Result<CompoundCommand> {
        self.consume(2, TokenKind::Keyword);
        let mut branches = Vec::new();
        let mut otherwise = None;
        loop {
            let cond = self.parse_list(&["then"], false)?;
            self.expect_reserved("then")?;
            let body = self.parse_list(&["elif", "else", "fi"], false)?;
            branches.push((cond, body));
            if self.word_at("elif") {
                self.consume(4, TokenKind::Keyword);
                continue;
            }
            if self.word_at("else") {
                self.consume(4, TokenKind::Keyword);
                otherwise = Some(self.parse_list(&["fi"], false)?);
            }
            self.expect_reserved("fi")?;
            return Ok(CompoundCommand::If { branches, otherwise });
        }
    }

    fn parse_loop(&mut self, kind: LoopKind) -> Result<CompoundCommand> {
        self.consume(5, TokenKind::Keyword);
        let cond = self.parse_list(&["do"], false)?;
        self.expect_reserved("do")?;
        let body = self.parse_list(&["done"], false)?;
        self.expect_reserved("done")?;
        Ok(CompoundCommand::Loop { kind, cond, body })
    }

    fn parse_for(&mut self) -> Result<CompoundCommand> {
        self.consume(3, TokenKind::Keyword);
        self.skip_blanks();
        if self.features.arithfor && self.starts_with("((") {
            return self.parse_arith_for();
        }
        let start = self.pos;
        while let Some(c) = self.peek() {
            if c == '_' || c.is_ascii_alphanumeric() {
                self.pos += 1;
            } else {
                break;
            }
        }
        let var: String = self.s[start..self.pos].iter().collect();
        self.mark(start, self.pos, TokenKind::Assignment);
        if !is_name(&var) {
            return self.err(format!("bad for loop variable '{}'", var));
        }
        self.skip_space_and_newlines();
        let words = if self.word_at("in") {
            self.consume(2, TokenKind::Keyword);
            let mut words = Vec::new();
            loop {
                self.skip_blanks();
                match self.peek() {
                    Some(';') => {
                        self.consume(1, TokenKind::Operator);
                        break;
                    }
                    Some('\n') => {
                        self.newline();
                        break;
                    }
                    None => return self.err("unexpected end of file"),
                    _ => {
                        let w = self.parse_word()?;
                        self.mark(w.span.start, w.span.end, TokenKind::Argument);
                        words.push(w);
                    }
                }
            }
            Some(words)
        } else {
            if self.peek() == Some(';') {
                self.pos += 1;
            }
            None
        };
        self.expect_reserved("do")?;
        let body = self.parse_list(&["done"], false)?;
        self.expect_reserved("done")?;
        Ok(CompoundCommand::For { var, words, body })
    }

    fn parse_case(&mut self) -> Result<CompoundCommand> {
        self.consume(4, TokenKind::Keyword);
        self.skip_blanks();
        let word = self.parse_word()?;
        self.mark(word.span.start, word.span.end, TokenKind::Argument);
        self.expect_reserved("in")?;
        let mut arms = Vec::new();
        loop {
            self.skip_space_and_newlines();
            if self.word_at("esac") {
                self.consume(4, TokenKind::Keyword);
                break;
            }
            if self.at_end() {
                return self.err("unexpected end of file (expecting 'esac')");
            }
            if self.peek() == Some('(') {
                self.consume(1, TokenKind::Operator);
            }
            let mut patterns = Vec::new();
            loop {
                self.skip_blanks();
                let w = self.parse_word()?;
                self.mark(w.span.start, w.span.end, TokenKind::Argument);
                patterns.push(w);
                self.skip_blanks();
                match self.peek() {
                    Some('|') => self.consume(1, TokenKind::Operator),
                    Some(')') => {
                        self.consume(1, TokenKind::Operator);
                        break;
                    }
                    _ => return self.unexpected(),
                }
            }
            let body = self.parse_list(&[";;", "esac"], true)?;
            let end = if self.starts_with(";;&") {
                self.consume(3, TokenKind::Operator);
                CaseEnd::TestNext
            } else if self.starts_with(";;") {
                self.consume(2, TokenKind::Operator);
                CaseEnd::Break
            } else if self.starts_with(";&") {
                self.consume(2, TokenKind::Operator);
                CaseEnd::FallThrough
            } else {
                arms.push(CaseArm { patterns, body, end: CaseEnd::Break });
                self.expect_reserved("esac")?;
                break;
            };
            arms.push(CaseArm { patterns, body, end });
        }
        Ok(CompoundCommand::Case { word, arms })
    }

    fn parse_simple(&mut self) -> Result<Command> {
        let mut sc = SimpleCommand { line: self.current_line(), ..Default::default() };
        loop {
            self.skip_blanks();
            match self.peek() {
                Some('&') if self.features.ampredir && self.peek_at(1) == Some('>') => {}
                None | Some('\n' | ';' | '&' | '|' | ')') => break,
                Some('(') => {
                    let fname = match (sc.words.as_slice(), sc.assignments.is_empty(), sc.redirects.is_empty()) {
                        ([w], true, true) => w.as_literal().filter(|n| is_name(n)).map(str::to_string),
                        _ => None,
                    };
                    let Some(name) = fname else { return self.unexpected() };
                    self.consume(1, TokenKind::Operator);
                    self.skip_blanks();
                    if self.peek() != Some(')') {
                        return self.unexpected();
                    }
                    self.consume(1, TokenKind::Operator);
                    self.skip_space_and_newlines();
                    let body = self.parse_command()?;
                    if !matches!(body, Command::Compound(..)) {
                        return self.err("function body must be a compound command");
                    }
                    let start = sc.words[0].span.start;
                    let source: String = self.s[start..self.pos].iter().collect();
                    return Ok(Command::FunctionDef(std::rc::Rc::new(FunctionDef { name, body, source })));
                }
                _ => {}
            }
            if let Some(r) = self.try_parse_redirect()? {
                sc.redirects.push(r);
                continue;
            }
            if self.alias_next_from.is_some_and(|p| self.pos >= p) {
                self.alias_next_from = None;
                if self.expand_alias_here() {
                    continue;
                }
            }
            let declaration = sc.words.first().and_then(|w| w.as_literal()).is_some_and(|n| matches!(n, "local" | "declare" | "typeset" | "readonly" | "export"));
            if sc.words.is_empty() || declaration {
                if let Some((a, span)) = self.try_parse_assignment()? {
                    if sc.words.is_empty() {
                        sc.assignments.push(a);
                    } else if a.array.is_some() {
                        // The builtin sees just the name; the array value is
                        // assigned after it ran (so `local` scopes it first).
                        sc.words.push(Word { parts: vec![WordPart::Literal(a.name.clone())], span });
                        sc.decl_assignments.push(a);
                    } else {
                        let text: String = self.s[span.start..span.end].iter().collect();
                        let mut sub = self.sub_parser(&text);
                        let w = sub.parse_word_until(|_| false, true)?;
                        // As in bash, `local x=$v` and `local x=*` neither
                        // split nor glob the value: literals and expansions
                        // behave as if quoted.
                        let parts = w
                            .parts
                            .into_iter()
                            .map(|p| match p {
                                WordPart::Literal(s) => WordPart::Quoted(s),
                                WordPart::Param(_) | WordPart::CommandSubst(_) | WordPart::Arith(_) => WordPart::DoubleQuoted(vec![p]),
                                other => other,
                            })
                            .collect();
                        sc.words.push(Word { parts, span });
                    }
                    continue;
                }
            }
            let w = self.parse_word()?;
            if sc.words.is_empty() {
                if let Some(a) = split_assignment(&w) {
                    let name_end = w.span.start + a.name.chars().count() + 1;
                    self.mark(w.span.start, name_end, TokenKind::Assignment);
                    sc.assignments.push(a);
                    continue;
                }
            }
            let kind = if sc.words.is_empty() { TokenKind::Command } else { TokenKind::Argument };
            self.mark(w.span.start, w.span.end, kind);
            sc.words.push(w);
        }
        if sc.words.is_empty() && sc.assignments.is_empty() && sc.redirects.is_empty() {
            return self.unexpected();
        }
        Ok(Command::Simple(sc))
    }

    fn try_parse_redirect(&mut self) -> Result<Option<Redirect>> {
        let save = self.pos;
        let mut p = self.pos;
        while self.s.get(p).is_some_and(|c| c.is_ascii_digit()) {
            p += 1;
        }
        let mut fd = None;
        if p > self.pos && matches!(self.s.get(p), Some('<') | Some('>')) {
            let digits: String = self.s[self.pos..p].iter().collect();
            fd = Some(digits.parse::<i32>().map_err(|_| ParseError {
                message: "file descriptor number too large".into(),
                pos: self.pos,
                incomplete: false,
            })?);
            self.pos = p;
        }
        if self.features.procsubst && (self.starts_with("<(") || self.starts_with(">(")) {
            self.pos = save;
            return Ok(None);
        }
        if self.features.ampredir && fd.is_none() && self.starts_with("&>") {
            let (len, op) = if self.starts_with("&>>") { (3, RedirOp::AppendBoth) } else { (2, RedirOp::OutputBoth) };
            self.pos += len;
            self.mark(save, self.pos, TokenKind::Redirect);
            self.skip_blanks();
            let target = self.parse_word()?;
            self.mark(target.span.start, target.span.end, TokenKind::Argument);
            return Ok(Some(Redirect { fd: None, op, target }));
        }
        if self.features.herestring && self.starts_with("<<<") {
            self.pos += 3;
            self.mark(save, self.pos, TokenKind::Redirect);
            self.skip_blanks();
            let target = self.parse_word()?;
            self.mark(target.span.start, target.span.end, TokenKind::String);
            return Ok(Some(Redirect { fd, op: RedirOp::HereString, target }));
        }
        let ops: &[(&str, RedirOp)] = &[
            ("<<-", RedirOp::HereDoc),
            ("<<", RedirOp::HereDoc),
            ("<&", RedirOp::DupInput),
            ("<>", RedirOp::ReadWrite),
            ("<", RedirOp::Input),
            (">>", RedirOp::Append),
            (">&", RedirOp::DupOutput),
            (">|", RedirOp::Clobber),
            (">", RedirOp::Output),
        ];
        let Some(&(text, op)) = ops.iter().find(|(t, _)| self.starts_with(t)) else {
            self.pos = save;
            return Ok(None);
        };
        self.pos += text.len();
        self.mark(save, self.pos, TokenKind::Redirect);
        self.skip_blanks();
        let word = self.parse_word()?;
        let kind = if op == RedirOp::HereDoc { TokenKind::String } else { TokenKind::Argument };
        self.mark(word.span.start, word.span.end, kind);
        let target = if op == RedirOp::HereDoc {
            let (delim, quoted) = heredoc_delimiter_raw(&self.s[word.span.start..word.span.end]);
            self.read_heredoc(&delim, text == "<<-", quoted)?
        } else {
            word
        };
        Ok(Some(Redirect { fd, op, target }))
    }

    fn read_heredoc(&mut self, delim: &str, strip_tabs: bool, quoted: bool) -> Result<Word> {
        let incomplete = |pos| ParseError {
            message: format!("here-document not terminated by '{}'", delim),
            pos,
            incomplete: true,
        };
        let (nl, mut p) = match self.heredoc_jump {
            Some(j) => j,
            None => {
                let mut i = self.pos;
                let nl = loop {
                    if i >= self.s.len() {
                        return Err(incomplete(self.s.len()));
                    }
                    if self.s[i] == '\\' && self.s.get(i + 1) == Some(&'\n') {
                        i += 2;
                        continue;
                    }
                    if self.s[i] == '\n' {
                        break i;
                    }
                    i += 1;
                };
                (nl, nl + 1)
            }
        };
        let mut body = String::new();
        loop {
            if p >= self.s.len() {
                return Err(incomplete(self.s.len()));
            }
            let end = (p..self.s.len()).find(|&i| self.s[i] == '\n').unwrap_or(self.s.len());
            let mut line: &[char] = &self.s[p..end];
            if strip_tabs {
                while line.first() == Some(&'\t') {
                    line = &line[1..];
                }
            }
            let line: String = line.iter().collect();
            if line == delim {
                p = (end + 1).min(self.s.len());
                break;
            }
            if end >= self.s.len() {
                return Err(incomplete(self.s.len()));
            }
            body.push_str(&line);
            body.push('\n');
            p = end + 1;
        }
        self.heredoc_jump = Some((nl, p));
        let parts = if quoted {
            vec![WordPart::Quoted(body)]
        } else {
            let mut sub = self.sub_parser(&body);
            vec![WordPart::DoubleQuoted(sub.parse_dq_parts(true)?)]
        };
        Ok(Word { parts, span: Span::default() })
    }

    fn parse_word(&mut self) -> Result<Word> {
        self.parse_word_until(|c| matches!(c, ' ' | '\t' | '\n' | ';' | '&' | '|' | '<' | '>' | '(' | ')'), false)
    }

    fn parse_word_until(&mut self, stop: fn(char) -> bool, allow_empty: bool) -> Result<Word> {
        let start = self.pos;
        let mut parts = Vec::new();
        let mut lit = String::new();
        // Depth inside an extended glob group, where blanks, `|`, `(` and
        // `)` belong to the word.
        let mut xdepth = 0usize;
        let mut in_bracket = false;
        let mut bracket_start = 0usize;
        fn flush(lit: &mut String, parts: &mut Vec<WordPart>) {
            if !lit.is_empty() {
                parts.push(WordPart::Literal(std::mem::take(lit)));
            }
        }
        while let Some(c) = self.peek() {
            if self.features.procsubst && (c == '<' || c == '>') && self.peek_at(1) == Some('(') {
                flush(&mut lit, &mut parts);
                let open = self.pos;
                self.pos += 2;
                let prog = self.parse_list(&[")"], true)?;
                self.pos += 1;
                self.mark(open, open + 2, TokenKind::Substitution);
                self.mark(self.pos - 1, self.pos, TokenKind::Substitution);
                parts.push(WordPart::ProcSubst { output: c == '>', prog });
                continue;
            }
            if xdepth > 0 && in_bracket {
                match c {
                    '\n' => return self.err("unterminated extended pattern"),
                    '[' if matches!(self.peek_at(1), Some(':' | '.' | '=')) => {
                        let delim = self.peek_at(1).unwrap();
                        lit.push('[');
                        lit.push(delim);
                        self.pos += 2;
                        while let Some(x) = self.peek() {
                            lit.push(x);
                            self.pos += 1;
                            if x == delim && self.peek() == Some(']') {
                                lit.push(']');
                                self.pos += 1;
                                break;
                            }
                        }
                        continue;
                    }
                    ']' if self.pos > bracket_start
                        && !(self.pos == bracket_start + 1 && matches!(self.s.get(bracket_start), Some('!' | '^'))) =>
                    {
                        in_bracket = false;
                        lit.push(c);
                        self.pos += 1;
                        continue;
                    }
                    '(' | ')' | '|' | ' ' | '\t' | '<' | '>' | ';' | '&' => {
                        lit.push(c);
                        self.pos += 1;
                        continue;
                    }
                    _ => {}
                }
            }
            if self.features.extglob && matches!(c, '?' | '*' | '+' | '@' | '!') && self.peek_at(1) == Some('(') {
                lit.push(c);
                lit.push('(');
                self.pos += 2;
                xdepth += 1;
                continue;
            }
            if xdepth > 0 {
                match c {
                    '[' => {
                        in_bracket = true;
                        bracket_start = self.pos + 1;
                        lit.push(c);
                        self.pos += 1;
                        continue;
                    }
                    '(' | ')' | '|' | ' ' | '\t' | '<' | '>' | ';' | '&' => {
                        if c == '(' {
                            xdepth += 1;
                        } else if c == ')' {
                            xdepth -= 1;
                        }
                        lit.push(c);
                        self.pos += 1;
                        continue;
                    }
                    '\n' => return self.err("unterminated extended pattern"),
                    _ => {}
                }
            } else if stop(c) {
                break;
            }
            match c {
                '\\' => match self.peek_at(1) {
                    Some('\n') => self.pos += 2,
                    Some(n) => {
                        flush(&mut lit, &mut parts);
                        parts.push(WordPart::Quoted(n.to_string()));
                        self.consume(2, TokenKind::String);
                    }
                    None => {
                        lit.push('\\');
                        self.pos += 1;
                    }
                },
                '\'' if !self.in_dquote => {
                    flush(&mut lit, &mut parts);
                    let open = self.pos;
                    self.pos += 1;
                    let begin = self.pos;
                    while self.peek().is_some_and(|c| c != '\'') {
                        self.pos += 1;
                    }
                    if self.at_end() {
                        self.mark(open, self.pos, TokenKind::String);
                        return self.err("unterminated single quote");
                    }
                    parts.push(WordPart::Quoted(self.s[begin..self.pos].iter().collect()));
                    self.pos += 1;
                    self.mark(open, self.pos, TokenKind::String);
                }
                '"' => {
                    flush(&mut lit, &mut parts);
                    let open = self.pos;
                    self.pos += 1;
                    let inner = self.parse_dq_parts(false);
                    self.mark(open, self.pos, TokenKind::String);
                    parts.push(WordPart::DoubleQuoted(inner?));
                }
                '$' if self.peek_at(1) == Some('\'') => {
                    // $'...': backslash escapes as in C (bash, POSIX 2024).
                    flush(&mut lit, &mut parts);
                    let open = self.pos;
                    self.pos += 2;
                    let mut raw = String::new();
                    loop {
                        match self.peek() {
                            None => {
                                self.mark(open, self.pos, TokenKind::String);
                                return self.err("unterminated $' quote");
                            }
                            Some('\'') => break,
                            Some('\\') => {
                                raw.push('\\');
                                if let Some(n) = self.peek_at(1) {
                                    raw.push(n);
                                    self.pos += 2;
                                } else {
                                    self.pos += 1;
                                }
                            }
                            Some(ch) => {
                                raw.push(ch);
                                self.pos += 1;
                            }
                        }
                    }
                    self.pos += 1;
                    self.mark(open, self.pos, TokenKind::String);
                    parts.push(WordPart::Quoted(ansi_c_unescape(&raw)));
                }
                '$' => match self.parse_dollar()? {
                    Some(p) => {
                        flush(&mut lit, &mut parts);
                        parts.push(p);
                    }
                    None => {
                        lit.push('$');
                        self.pos += 1;
                    }
                },
                '`' => {
                    flush(&mut lit, &mut parts);
                    parts.push(self.parse_backtick()?);
                }
                _ => {
                    lit.push(c);
                    self.pos += 1;
                }
            }
        }
        if xdepth > 0 {
            return self.err("unterminated extended pattern");
        }
        flush(&mut lit, &mut parts);
        if self.pos == start && !allow_empty {
            return self.unexpected();
        }
        Ok(Word { parts, span: Span { start, end: self.pos } })
    }

    /// Contents of a double-quoted string, or of an unquoted here-document
    /// body, which follows the same rules except that `"` is ordinary text.
    fn parse_dq_parts(&mut self, heredoc: bool) -> Result<Vec<WordPart>> {
        let saved_dq = self.in_dquote;
        if !heredoc {
            self.in_dquote = true;
        }
        let res = self.parse_dq_parts_inner(heredoc);
        self.in_dquote = saved_dq;
        res
    }

    fn parse_dq_parts_inner(&mut self, heredoc: bool) -> Result<Vec<WordPart>> {
        let mut parts = Vec::new();
        let mut lit = String::new();
        loop {
            match self.peek() {
                None if heredoc => break,
                None => return self.err("unterminated double quote"),
                Some('"') if !heredoc => {
                    self.pos += 1;
                    break;
                }
                Some('\\') => match self.peek_at(1) {
                    Some('\n') => self.pos += 2,
                    Some(c @ ('$' | '`' | '\\')) => {
                        lit.push(c);
                        self.pos += 2;
                    }
                    Some('"') if !heredoc => {
                        lit.push('"');
                        self.pos += 2;
                    }
                    _ => {
                        lit.push('\\');
                        self.pos += 1;
                    }
                },
                Some('$') => match self.parse_dollar()? {
                    Some(p) => {
                        if !lit.is_empty() {
                            parts.push(WordPart::Literal(std::mem::take(&mut lit)));
                        }
                        parts.push(p);
                    }
                    None => {
                        lit.push('$');
                        self.pos += 1;
                    }
                },
                Some('`') => {
                    if !lit.is_empty() {
                        parts.push(WordPart::Literal(std::mem::take(&mut lit)));
                    }
                    parts.push(self.parse_backtick()?);
                }
                Some(c) => {
                    lit.push(c);
                    self.pos += 1;
                }
            }
        }
        if !lit.is_empty() {
            parts.push(WordPart::Literal(lit));
        }
        Ok(parts)
    }

    /// Called with the cursor on `$`. Returns None (without moving) when the
    /// dollar sign is just a literal character.
    fn parse_dollar(&mut self) -> Result<Option<WordPart>> {
        let start = self.pos;
        let r = self.parse_dollar_inner();
        let kind = match &r {
            Ok(Some(WordPart::Param(_))) => Some(TokenKind::Variable),
            Ok(Some(WordPart::Arith(_))) => Some(TokenKind::Substitution),
            Ok(Some(_)) | Err(_) if self.s.get(start + 1) == Some(&'(') => {
                // `$(` and the closing `)`; the commands inside mark themselves.
                self.mark(start, start + 2, TokenKind::Substitution);
                if r.is_ok() {
                    self.mark(self.pos - 1, self.pos, TokenKind::Substitution);
                }
                None
            }
            Err(_) => Some(TokenKind::Variable),
            _ => None,
        };
        if let Some(k) = kind {
            self.mark(start, self.pos, k);
        }
        r
    }

    fn parse_dollar_inner(&mut self) -> Result<Option<WordPart>> {
        match self.peek_at(1) {
            Some('(') if self.peek_at(2) == Some('(') => {
                let save = self.pos;
                let tok_len = self.tokens.as_ref().map(|t| t.len());
                self.pos += 3;
                let begin = self.pos;
                if let Some(text) = self.try_read_arith_text()? {
                    let mut sub = self.sub_parser(&text);
                    let parts = sub.parse_dq_parts(true)?;
                    return Ok(Some(WordPart::Arith(Word { parts, span: Span { start: begin, end: self.pos } })));
                }
                // Single `)` closed the first `(` — this is `$((subshell) ...)`.
                self.pos = save;
                if let (Some(t), Some(n)) = (self.tokens.as_mut(), tok_len) {
                    t.truncate(n);
                }
                self.pos += 2;
                let saved_dq = self.in_dquote;
                self.in_dquote = false;
                let prog = self.parse_list(&[")"], true);
                self.in_dquote = saved_dq;
                let prog = prog?;
                self.pos += 1;
                Ok(Some(WordPart::CommandSubst(prog)))
            }
            Some('(') => {
                self.pos += 2;
                let saved_dq = self.in_dquote;
                self.in_dquote = false;
                let prog = self.parse_list(&[")"], true);
                self.in_dquote = saved_dq;
                let prog = prog?;
                self.pos += 1;
                Ok(Some(WordPart::CommandSubst(prog)))
            }
            Some('{') => {
                self.pos += 2;
                self.parse_braced_param().map(Some)
            }
            Some(c) if c == '_' || c.is_ascii_alphabetic() => {
                self.pos += 1;
                let begin = self.pos;
                while self.peek().is_some_and(|c| c == '_' || c.is_ascii_alphanumeric()) {
                    self.pos += 1;
                }
                let name: String = self.s[begin..self.pos].iter().collect();
                Ok(Some(WordPart::Param(Param::plain(name))))
            }
            Some(c) if c.is_ascii_digit() || "@*#?-$!".contains(c) => {
                self.pos += 2;
                Ok(Some(WordPart::Param(Param::plain(c.to_string()))))
            }
            _ => Ok(None),
        }
    }

    fn read_param_name(&mut self) -> String {
        let begin = self.pos;
        match self.peek() {
            Some(c) if c == '_' || c.is_ascii_alphabetic() => {
                while self.peek().is_some_and(|c| c == '_' || c.is_ascii_alphanumeric()) {
                    self.pos += 1;
                }
            }
            Some(c) if c.is_ascii_digit() => {
                while self.peek().is_some_and(|c| c.is_ascii_digit()) {
                    self.pos += 1;
                }
            }
            Some(c) if "@*#?-$!".contains(c) => self.pos += 1,
            _ => {}
        }
        self.s[begin..self.pos].iter().collect()
    }

    /// `[...]` after a parameter name, with the cursor on `[`.
    fn parse_subscript(&mut self) -> Result<Word> {
        let open = self.pos;
        let Some(close) = self.scan_bracket_end(open, false) else {
            return self.err("unterminated subscript");
        };
        let text: String = self.s[open + 1..close].iter().collect();
        self.pos = close + 1;
        if text == "@" || text == "*" {
            return Ok(Word { parts: vec![WordPart::Literal(text)], span: Span::default() });
        }
        self.subscript_word(&text)
    }

    fn parse_braced_param(&mut self) -> Result<WordPart> {
        let bash = self.features.arrays || self.features.subst;
        // ${#name} is the length; ${#} alone is the number of parameters.
        if self.peek() == Some('#') && !matches!(self.peek_at(1), Some('}') | None) {
            let save = self.pos;
            self.pos += 1;
            let name = self.read_param_name();
            let index = if self.features.arrays && !name.is_empty() && self.peek() == Some('[') { Some(self.parse_subscript()?) } else { None };
            if !name.is_empty() && self.peek() == Some('}') {
                self.pos += 1;
                return Ok(WordPart::Param(Param { name, op: ParamOp::Length, index, indirect: false }));
            }
            self.pos = save;
        }
        // ${!name} (indirection) and ${!a[@]} (keys) in bash mode.
        let mut indirect = false;
        if bash && self.peek() == Some('!') && !matches!(self.peek_at(1), Some('}') | None) {
            self.pos += 1;
            indirect = true;
        }
        let name = self.read_param_name();
        if name.is_empty() {
            return self.err("bad substitution");
        }
        let index = if self.features.arrays && self.peek() == Some('[') { Some(self.parse_subscript()?) } else { None };
        let all_keys = indirect && index.as_ref().and_then(|w| w.as_literal()).is_some_and(|t| t == "@" || t == "*");
        let mk = |op: ParamOp, index: Option<Word>| {
            if all_keys {
                WordPart::Param(Param { name: name.clone(), op: ParamOp::Keys, index, indirect: false })
            } else {
                WordPart::Param(Param { name: name.clone(), op, index, indirect })
            }
        };
        if self.features.subst {
            match self.peek() {
                Some(':') if !matches!(self.peek_at(1), Some('-' | '=' | '?' | '+')) => {
                    self.pos += 1;
                    let offset = self.parse_word_until(|c| c == ':' || c == '}', true)?;
                    let length = if self.peek() == Some(':') {
                        self.pos += 1;
                        Some(self.parse_word_until(|c| c == '}', true)?)
                    } else {
                        None
                    };
                    if self.peek() != Some('}') {
                        return self.err("unterminated parameter expansion");
                    }
                    self.pos += 1;
                    return Ok(mk(ParamOp::Substring { offset, length }, index));
                }
                Some('/') => {
                    self.pos += 1;
                    let mode = match self.peek() {
                        Some('/') => ReplaceMode::All,
                        Some('#') => ReplaceMode::Prefix,
                        Some('%') => ReplaceMode::Suffix,
                        _ => ReplaceMode::First,
                    };
                    if mode != ReplaceMode::First {
                        self.pos += 1;
                    }
                    let pattern = self.parse_word_until(|c| c == '/' || c == '}', true)?;
                    let with = if self.peek() == Some('/') {
                        self.pos += 1;
                        self.parse_word_until(|c| c == '}', true)?
                    } else {
                        Word::default()
                    };
                    if self.peek() != Some('}') {
                        return self.err("unterminated parameter expansion");
                    }
                    self.pos += 1;
                    return Ok(mk(ParamOp::Replace { mode, pattern, with }, index));
                }
                Some(c @ ('^' | ',')) => {
                    self.pos += 1;
                    let all = self.peek() == Some(c);
                    if all {
                        self.pos += 1;
                    }
                    if self.peek() != Some('}') {
                        return self.err("bad substitution");
                    }
                    self.pos += 1;
                    return Ok(mk(ParamOp::Case { upper: c == '^', all }, index));
                }
                Some('@') => {
                    self.pos += 1;
                    let Some(op @ ('Q' | 'U' | 'u' | 'L')) = self.peek() else {
                        return self.err("bad substitution");
                    };
                    self.pos += 1;
                    if self.peek() != Some('}') {
                        return self.err("bad substitution");
                    }
                    self.pos += 1;
                    return Ok(mk(ParamOp::Transform(op), index));
                }
                _ => {}
            }
        }
        let null = self.peek() == Some(':');
        if null {
            self.pos += 1;
        }
        let op_char = self.peek();
        let op = match op_char {
            Some('}') if !null => {
                self.pos += 1;
                return Ok(mk(ParamOp::Plain, index));
            }
            Some(c @ ('-' | '=' | '?' | '+')) => {
                self.pos += 1;
                let word = self.parse_brace_word()?;
                match c {
                    '-' => ParamOp::Default { null, word },
                    '=' => ParamOp::Assign { null, word },
                    '?' => ParamOp::Error { null, word },
                    _ => ParamOp::Alternative { null, word },
                }
            }
            Some(c @ ('%' | '#')) if !null => {
                self.pos += 1;
                let longest = self.peek() == Some(c);
                if longest {
                    self.pos += 1;
                }
                let pattern = self.parse_brace_word()?;
                if c == '%' {
                    ParamOp::TrimSuffix { longest, pattern }
                } else {
                    ParamOp::TrimPrefix { longest, pattern }
                }
            }
            None => return self.err("unterminated parameter expansion"),
            _ => return self.err("bad substitution"),
        };
        Ok(mk(op, index))
    }

    fn parse_brace_word(&mut self) -> Result<Word> {
        let w = self.parse_word_until(|c| c == '}', true)?;
        if self.peek() != Some('}') {
            return self.err("unterminated parameter expansion");
        }
        self.pos += 1;
        Ok(w)
    }

    fn parse_backtick(&mut self) -> Result<WordPart> {
        let start = self.pos;
        let r = self.parse_backtick_inner();
        self.mark(start, self.pos, TokenKind::Substitution);
        r
    }

    fn parse_backtick_inner(&mut self) -> Result<WordPart> {
        self.pos += 1;
        let mut text = String::new();
        loop {
            match self.peek() {
                None => return self.err("unterminated backquote"),
                Some('`') => {
                    self.pos += 1;
                    break;
                }
                Some('\\') if matches!(self.peek_at(1), Some('$' | '`' | '\\')) || (self.in_dquote && self.peek_at(1) == Some('"')) => {
                    text.push(self.peek_at(1).unwrap());
                    self.pos += 2;
                }
                Some(c) => {
                    text.push(c);
                    self.pos += 1;
                }
            }
        }
        let mut sub = self.sub_parser(&text);
        Ok(WordPart::CommandSubst(sub.parse_all()?))
    }
}

fn split_assignment(w: &Word) -> Option<Assignment> {
    let WordPart::Literal(first) = w.parts.first()? else { return None };
    let eq = first.find('=')?;
    let name = &first[..eq];
    if !is_name(name) {
        return None;
    }
    let mut parts = Vec::new();
    let rest = &first[eq + 1..];
    if !rest.is_empty() {
        parts.push(WordPart::Literal(rest.to_string()));
    }
    parts.extend(w.parts[1..].iter().cloned());
    Some(Assignment::scalar(name.to_string(), Word { parts, span: w.span }))
}

/// The delimiter text after quote removal on the raw delimiter token, and
/// whether any part was quoted (which turns off expansion inside the body).
fn heredoc_delimiter_raw(chars: &[char]) -> (String, bool) {
    let mut out = String::new();
    let mut quoted = false;
    let mut i = 0;
    while i < chars.len() {
        match chars[i] {
            '\\' => {
                if i + 1 < chars.len() {
                    if chars[i + 1] == '\n' {
                        i += 2;
                        continue;
                    }
                    quoted = true;
                    out.push(chars[i + 1]);
                    i += 2;
                } else {
                    out.push('\\');
                    i += 1;
                }
            }
            '\'' => {
                quoted = true;
                i += 1;
                while i < chars.len() && chars[i] != '\'' {
                    out.push(chars[i]);
                    i += 1;
                }
                if i < chars.len() {
                    i += 1;
                }
            }
            '"' => {
                quoted = true;
                i += 1;
                while i < chars.len() && chars[i] != '"' {
                    if chars[i] == '\\' && i + 1 < chars.len() && matches!(chars[i + 1], '$' | '`' | '"' | '\\' | '\n') {
                        if chars[i + 1] != '\n' {
                            out.push(chars[i + 1]);
                        }
                        i += 2;
                    } else {
                        out.push(chars[i]);
                        i += 1;
                    }
                }
                if i < chars.len() {
                    i += 1;
                }
            }
            c => {
                out.push(c);
                i += 1;
            }
        }
    }
    (out, quoted)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(src: &str) -> Program {
        Parser::new(src).parse_all().unwrap_or_else(|e| panic!("{src:?}: {e}"))
    }

    fn fails(src: &str) -> ParseError {
        Parser::new(src).parse_all().expect_err(src)
    }

    #[test]
    fn accepts_common_constructs() {
        for src in [
            "echo hello world",
            "a=1 b=2 env",
            "ls | grep x | wc -l",
            "true && false || echo no",
            "sleep 1 & wait",
            "if a; then b; elif c; then d; else e; fi",
            "while read x; do echo $x; done < file",
            "until false; do break; done",
            "for i in 1 2 3; do echo $i; done",
            "for i do echo $i; done",
            "case $x in a|b) echo ab;; (c) echo c;; *) ;; esac",
            "f() { echo f; }",
            "( cd /tmp && ls ) > out 2>&1",
            "echo ${x:-default} ${#x} ${x%%.*} $((1 + 2 * 3)) $(echo hi) `echo hi`",
            "echo 'single' \"double $x\" \\$escaped",
            "cat <<EOF\nhello $x\nEOF\necho after",
            "cat <<-'EOF'\n\tliteral $x\n\tEOF",
            "echo a # comment\n# whole line",
            "! true",
            "echo }",
        ] {
            parse(src);
        }
    }

    #[test]
    fn detects_incomplete_input() {
        for src in ["echo 'abc", "if true; then", "echo \"x", "cat <<EOF\nbody", "echo a |", "f() {", "echo $(ls"] {
            assert!(fails(src).incomplete, "{src:?} should be incomplete");
        }
    }

    #[test]
    fn rejects_bad_syntax() {
        for src in ["fi", "echo a )", "if; then :; fi", "case x in a) ;; ;; esac", "; echo"] {
            assert!(!fails(src).incomplete, "{src:?} should be an error");
        }
    }

    #[test]
    fn heredocs_on_one_line_are_read_in_order() {
        let prog = parse("cat <<A <<B\na\nA\nb\nB\necho done\n");
        assert_eq!(prog.items.len(), 2);
    }

    #[test]
    fn aliases_expand_in_command_position() {
        let mut p = Parser::new("ll x\nls\n");
        let mut a = HashMap::new();
        a.insert("ll".to_string(), "ls -l ".to_string());
        a.insert("ls".to_string(), "ls -F".to_string());
        a.insert("x".to_string(), "/tmp".to_string());
        p.set_aliases(Rc::new(a));
        let prog = p.parse_all().unwrap();
        let Command::Simple(sc) = &prog.items[0].and_or.first.commands[0] else { panic!() };
        let words: Vec<_> = sc.words.iter().map(|w| w.as_literal().unwrap().to_string()).collect();
        // `ll` gives `ls`, which is itself an alias; the trailing blank of
        // `ll` still makes `x` an alias candidate.
        assert_eq!(words, ["ls", "-F", "-l", "/tmp"]);
        let Command::Simple(sc) = &prog.items[1].and_or.first.commands[0] else { panic!() };
        assert_eq!(sc.words.len(), 2);
    }

    #[test]
    fn records_highlight_tokens() {
        let src = "if true; then x=1 echo \"a $b\" | cat; fi # c";
        let mut p = Parser::with_tokens(src);
        p.parse_all().unwrap();
        let toks = p.take_tokens();
        let text = |k: TokenKind| -> Vec<String> {
            toks.iter().filter(|(_, t)| *t == k).map(|(s, _)| src.chars().skip(s.start).take(s.end - s.start).collect()).collect()
        };
        assert_eq!(text(TokenKind::Keyword), ["if", "then", "fi"]);
        assert_eq!(text(TokenKind::Command), ["true", "echo", "cat"]);
        assert_eq!(text(TokenKind::Assignment), ["x="]);
        assert_eq!(text(TokenKind::Variable), ["$b"]);
        assert_eq!(text(TokenKind::String), ["\"a $b\""]);
        assert_eq!(text(TokenKind::Comment), ["# c"]);
        assert_eq!(text(TokenKind::Operator), [";", "|", ";"]);
    }

    #[test]
    fn assignments_only_before_command_name() {
        let prog = parse("a=1 echo b=2");
        let Command::Simple(sc) = &prog.items[0].and_or.first.commands[0] else { panic!() };
        assert_eq!(sc.assignments.len(), 1);
        assert_eq!(sc.words.len(), 2);
    }
}


/// Decodes the body of `$'...'`: `\a \b \e \E \f \n \r \t \v \\ \' \" \?`,
/// octal `\nnn`, hex `\xHH`, Unicode `\uHHHH` and `\UHHHHHHHH`, control
/// characters `\cX`. Unknown escapes stay as written. A NUL ends the
/// string, as in bash.
pub fn ansi_c_unescape(s: &str) -> String {
    let c: Vec<char> = s.chars().collect();
    let mut raw: Vec<u8> = Vec::new();
    let mut i = 0;
    let digits = |c: &[char], start: usize, max: usize, radix: u32| -> (u32, usize) {
        let mut v = 0u32;
        let mut n = 0;
        while n < max && start + n < c.len() {
            match c[start + n].to_digit(radix) {
                Some(d) => {
                    v = v.wrapping_mul(radix).wrapping_add(d);
                    n += 1;
                }
                None => break,
            }
        }
        (v, n)
    };
    let push_char = |raw: &mut Vec<u8>, ch: char| {
        if let Some(b) = crate::bytes::raw_byte(ch) {
            raw.push(b);
        } else {
            let mut buf = [0u8; 4];
            raw.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
        }
    };
    while i < c.len() {
        if c[i] != '\\' || i + 1 >= c.len() {
            push_char(&mut raw, c[i]);
            i += 1;
            continue;
        }
        let e = c[i + 1];
        i += 2;
        match e {
            'a' => raw.push(0x07),
            'b' => raw.push(0x08),
            'e' | 'E' => raw.push(0x1b),
            'f' => raw.push(0x0c),
            'n' => raw.push(b'\n'),
            'r' => raw.push(b'\r'),
            't' => raw.push(b'\t'),
            'v' => raw.push(0x0b),
            '\\' | '\'' | '"' | '?' => raw.push(e as u8),
            '0'..='7' => {
                let (v, n) = digits(&c, i - 1, 3, 8);
                i = i - 1 + n;
                let b = (v & 0xff) as u8;
                if b == 0 {
                    break;
                }
                raw.push(b);
            }
            'x' => {
                let (v, n) = digits(&c, i, 2, 16);
                if n == 0 {
                    raw.push(b'\\');
                    raw.push(b'x');
                    continue;
                }
                i += n;
                let b = (v & 0xff) as u8;
                if b == 0 {
                    break;
                }
                raw.push(b);
            }
            'u' | 'U' => {
                let max = if e == 'u' { 4 } else { 8 };
                let (v, n) = digits(&c, i, max, 16);
                if n == 0 {
                    raw.push(b'\\');
                    raw.push(e as u8);
                    continue;
                }
                i += n;
                match char::from_u32(v) {
                    Some('\0') | None => break,
                    Some(ch) => push_char(&mut raw, ch),
                }
            }
            'c' if i < c.len() => {
                let x = c[i];
                i += 1;
                let b = ((x.to_ascii_uppercase() as u32) ^ 0x40) as u8;
                if b == 0 {
                    break;
                }
                raw.push(b);
            }
            _ => {
                raw.push(b'\\');
                push_char(&mut raw, e);
            }
        }
    }
    crate::bytes::decode(&raw)
}

#[cfg(test)]
mod ansi_c_tests {
    use super::ansi_c_unescape as u;

    #[test]
    fn escapes() {
        assert_eq!(u(r"a\tb\n"), "a\tb\n");
        assert_eq!(u(r"\x41\101\u00e9\U0001F600"), "AA\u{e9}\u{1F600}");
        assert_eq!(u(r"\'\\\cA\q"), "'\\\x01\\q");
        assert_eq!(u(r"ab\0cd"), "ab");
    }
}
