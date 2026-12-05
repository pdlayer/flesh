use flesh_syntax::{Features, Parser, TokenKind};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Role {
    Normal,
    Command,
    Error,
    Keyword,
    Operator,
    Redirect,
    String,
    Variable,
    Substitution,
    Comment,
    Path,
    Argument,
    Assignment,
    /// The grey completion offered from history.
    Suggestion,
}

/// One role per character of `src`. Uses the same parser that runs the
/// commands, so the colours never disagree with what will execute.
/// `known_command` says whether a command name can be run.
pub fn highlight(src: &str, known_command: &dyn Fn(&str) -> bool) -> Vec<Role> {
    highlight_with(src, known_command, Features::default())
}

/// Like `highlight`, parsing with the bash syntax currently switched on.
pub fn highlight_with(src: &str, known_command: &dyn Fn(&str) -> bool, features: Features) -> Vec<Role> {
    let chars: Vec<char> = src.chars().collect();
    let mut roles = vec![Role::Normal; chars.len()];
    let mut parser = Parser::with_tokens(src);
    parser.set_features(features);
    let result = parser.parse_all();
    let mut tokens = parser.take_tokens();
    // Whole words first, then what is inside them (strings, variables),
    // so the inner colours win.
    let inner = |k: TokenKind| matches!(k, TokenKind::String | TokenKind::Variable | TokenKind::Substitution | TokenKind::Comment);
    tokens.sort_by_key(|(span, kind)| (inner(*kind), std::cmp::Reverse(span.end - span.start)));
    for (span, kind) in tokens {
        let end = span.end.min(chars.len());
        if span.start >= end {
            continue;
        }
        let text: String = chars[span.start..end].iter().collect();
        let role = match kind {
            TokenKind::Keyword => Role::Keyword,
            TokenKind::Operator => Role::Operator,
            TokenKind::Redirect => Role::Redirect,
            TokenKind::Assignment => Role::Assignment,
            TokenKind::String => Role::String,
            TokenKind::Variable => Role::Variable,
            TokenKind::Substitution => Role::Substitution,
            TokenKind::Comment => Role::Comment,
            TokenKind::Command => match plain(&text) {
                Some(name) if !known_command(&name) => Role::Error,
                _ => Role::Command,
            },
            TokenKind::Argument => match plain(&text) {
                Some(p) if path_exists(&p) => Role::Path,
                _ => Role::Argument,
            },
        };
        for r in &mut roles[span.start..end] {
            *r = role;
        }
    }
    if let Err(e) = result {
        if !e.incomplete && e.pos < roles.len() {
            roles[e.pos] = Role::Error;
        }
    }
    roles
}

/// The word with quotes removed, or None if it depends on expansions and
/// so cannot be checked while typing.
fn plain(word: &str) -> Option<String> {
    if word.contains(['$', '`', '*', '?', '[']) {
        return None;
    }
    let mut out = String::new();
    let mut it = word.chars();
    while let Some(c) = it.next() {
        match c {
            '\'' | '"' => {}
            '\\' => out.extend(it.next()),
            c => out.push(c),
        }
    }
    Some(out)
}

fn path_exists(p: &str) -> bool {
    if p.is_empty() || p.starts_with('-') {
        return false;
    }
    let expanded = match p.strip_prefix('~') {
        Some(rest) if rest.is_empty() || rest.starts_with('/') => match std::env::var("HOME") {
            Ok(h) => format!("{}{}", h, rest),
            Err(_) => return false,
        },
        _ => p.to_string(),
    };
    std::fs::symlink_metadata(expanded).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn colours_commands_and_errors() {
        let known = |n: &str| n == "echo";
        let roles = highlight("echo 'x' | nosuch", &known);
        assert_eq!(roles[0], Role::Command);
        assert_eq!(roles[5], Role::String);
        assert_eq!(roles[9], Role::Operator);
        assert_eq!(roles[11], Role::Error);
        let roles = highlight("if true; then ls /; fi", &|_| true);
        assert_eq!(roles[0], Role::Keyword);
        assert_eq!(roles[17], Role::Path);
    }
}
