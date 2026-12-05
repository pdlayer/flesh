//! The line editor: emacs-style keys, multi-line commands, history with
//! prefix browsing and Ctrl+R search, suggestions, bracketed paste and
//! live highlighting.

use flesh_term::{char_width, columns, str_width, write_all, Key, KeyReader, RawMode};

use crate::{Role, Theme};

pub enum ReadResult {
    Line(String),
    /// Ctrl+D on an empty line, or the terminal went away.
    Eof,
    /// Ctrl+C: the line was abandoned.
    Interrupted,
}

/// What the shell supplies for one read.
pub struct Request<'a> {
    pub prompt: &'a str,
    pub continuation: &'a str,
    /// Whether the text is a finished command. Enter on an unfinished one
    /// (open quote, `if` without `fi`) starts a new line instead.
    pub is_complete: &'a dyn Fn(&str) -> bool,
    pub highlight: Option<&'a dyn Fn(&str) -> Vec<Role>>,
    pub theme: &'a Theme,
    /// Distinct earlier commands, oldest first.
    pub history: &'a [String],
    /// A full command to offer for what has been typed so far.
    pub suggest: Option<&'a dyn Fn(&str) -> Option<String>>,
}

pub struct Editor {
    input: i32,
    output: i32,
    kill: String,
}

struct Search {
    query: String,
    /// History index of the current match.
    found: Option<usize>,
    original: Vec<char>,
}

struct State {
    buf: Vec<char>,
    cursor: usize,
    /// Screen row of the cursor relative to the prompt's last line, as of
    /// the last redraw; needed to get back to the start.
    cursor_row: usize,
    history_pos: usize,
    /// The unfinished line, kept while browsing history.
    edited: Vec<char>,
    /// Up/Down only show commands starting with what was typed first.
    prefix: String,
    /// Rest of the suggested command, shown after the cursor.
    suggestion: String,
    search: Option<Search>,
}

impl Editor {
    pub fn new(input: i32, output: i32) -> Self {
        Editor { input, output, kill: String::new() }
    }

    pub fn read(&mut self, req: &Request) -> std::io::Result<ReadResult> {
        let raw = RawMode::enable(self.input)?;
        let (head, tail) = match req.prompt.rfind('\n') {
            Some(i) => (&req.prompt[..=i], &req.prompt[i + 1..]),
            None => ("", req.prompt),
        };
        // Bracketed paste: pasted text arrives marked, so a pasted newline
        // inserts a line instead of running half a command.
        let _ = write_all(self.output, format!("\x1b[?2004h{}", head).as_bytes());
        let mut st = State {
            buf: Vec::new(),
            cursor: 0,
            cursor_row: 0,
            history_pos: req.history.len(),
            edited: Vec::new(),
            prefix: String::new(),
            suggestion: String::new(),
            search: None,
        };
        let mut keys = KeyReader::new(self.input);
        self.render(&mut st, tail, req);
        let result = loop {
            let key = match keys.read_key() {
                Ok(k) => k,
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {
                    // Usually a window resize: redraw for the new width.
                    self.render(&mut st, tail, req);
                    continue;
                }
                Err(_) => break ReadResult::Eof,
            };
            match self.handle(&mut st, key, req, head, tail) {
                Some(r) => break r,
                None => self.render(&mut st, tail, req),
            }
        };
        let _ = write_all(self.output, b"\x1b[?2004l");
        drop(raw);
        Ok(result)
    }

    fn handle(&mut self, st: &mut State, key: Key, req: &Request, head: &str, tail: &str) -> Option<ReadResult> {
        let text = |st: &State| st.buf.iter().collect::<String>();
        let key = match self.handle_search(st, key, req) {
            Some(k) => k,
            None => return None,
        };
        let at_end = st.cursor == st.buf.len();
        // Moving right at the end of the line takes the suggestion.
        if at_end && !st.suggestion.is_empty() {
            match key {
                Key::Right | Key::Ctrl('f') | Key::End | Key::Ctrl('e') => {
                    let s = std::mem::take(&mut st.suggestion);
                    self.insert(st, &s);
                    return None;
                }
                Key::Alt('f') | Key::CtrlRight => {
                    let sug: Vec<char> = st.suggestion.chars().collect();
                    let n = word_right(&sug, 0, is_word);
                    let part: String = sug[..n].iter().collect();
                    self.insert(st, &part);
                    return None;
                }
                _ => {}
            }
        }
        if !matches!(key, Key::Up | Key::Down | Key::Ctrl('p') | Key::Ctrl('n')) {
            st.history_pos = req.history.len();
        }
        match key {
            Key::Enter => {
                let line = text(st);
                if (req.is_complete)(&line) {
                    self.finish(st, tail, req, "\n");
                    return Some(ReadResult::Line(line));
                }
                self.insert(st, "\n");
            }
            Key::AltEnter => self.insert(st, "\n"),
            Key::Ctrl('c') => {
                self.finish(st, tail, req, "^C\n");
                return Some(ReadResult::Interrupted);
            }
            Key::Ctrl('d') => {
                if st.buf.is_empty() {
                    self.finish(st, tail, req, "\n");
                    return Some(ReadResult::Eof);
                }
                if st.cursor < st.buf.len() {
                    st.buf.remove(st.cursor);
                }
            }
            Key::Char(c) => self.insert(st, &c.to_string()),
            Key::Paste(s) => self.insert(st, &s),
            Key::Tab => {}
            Key::Backspace | Key::Ctrl('h') => {
                if st.cursor > 0 {
                    st.cursor -= 1;
                    st.buf.remove(st.cursor);
                }
            }
            Key::Delete => {
                if st.cursor < st.buf.len() {
                    st.buf.remove(st.cursor);
                }
            }
            Key::Left | Key::Ctrl('b') => st.cursor = st.cursor.saturating_sub(1),
            Key::Right | Key::Ctrl('f') => st.cursor = (st.cursor + 1).min(st.buf.len()),
            Key::Home | Key::Ctrl('a') => st.cursor = line_start(&st.buf, st.cursor),
            Key::End | Key::Ctrl('e') => st.cursor = line_end(&st.buf, st.cursor),
            Key::Alt('b') | Key::CtrlLeft => st.cursor = word_left(&st.buf, st.cursor, is_word),
            Key::Alt('f') | Key::CtrlRight => st.cursor = word_right(&st.buf, st.cursor, is_word),
            Key::Ctrl('k') => {
                let end = line_end(&st.buf, st.cursor);
                // At the end of a line, Ctrl+K joins it with the next.
                let end = if end == st.cursor && end < st.buf.len() { end + 1 } else { end };
                self.kill = st.buf.drain(st.cursor..end).collect();
            }
            Key::Ctrl('u') => {
                let start = line_start(&st.buf, st.cursor);
                self.kill = st.buf.drain(start..st.cursor).collect();
                st.cursor = start;
            }
            Key::Ctrl('w') => {
                let start = word_left(&st.buf, st.cursor, |c| !c.is_whitespace());
                self.kill = st.buf.drain(start..st.cursor).collect();
                st.cursor = start;
            }
            Key::AltBackspace => {
                let start = word_left(&st.buf, st.cursor, is_word);
                self.kill = st.buf.drain(start..st.cursor).collect();
                st.cursor = start;
            }
            Key::Alt('d') => {
                let end = word_right(&st.buf, st.cursor, is_word);
                self.kill = st.buf.drain(st.cursor..end).collect();
            }
            Key::Ctrl('y') => {
                let k = self.kill.clone();
                self.insert(st, &k);
            }
            Key::Ctrl('t') => {
                if st.cursor > 0 && st.buf.len() >= 2 {
                    let i = if st.cursor == st.buf.len() { st.cursor - 1 } else { st.cursor };
                    st.buf.swap(i - 1, i);
                    st.cursor = i + 1;
                }
            }
            Key::Up | Key::Ctrl('p') => {
                if !move_line(st, -1) {
                    history_step(st, req.history, -1);
                }
            }
            Key::Down | Key::Ctrl('n') => {
                if !move_line(st, 1) {
                    history_step(st, req.history, 1);
                }
            }
            Key::Ctrl('r') => {
                st.search = Some(Search { query: String::new(), found: None, original: st.buf.clone() });
            }
            Key::Ctrl('l') => {
                let _ = write_all(self.output, format!("\x1b[H\x1b[2J{}", head).as_bytes());
                st.cursor_row = 0;
            }
            _ => {}
        }
        None
    }

    fn insert(&mut self, st: &mut State, s: &str) {
        for c in s.chars() {
            st.buf.insert(st.cursor, c);
            st.cursor += 1;
        }
    }

    /// Handles a key while Ctrl+R search is active. Returns the key when
    /// it ends the search and should also act normally.
    fn handle_search(&mut self, st: &mut State, key: Key, req: &Request) -> Option<Key> {
        let Some(search) = st.search.as_mut() else { return Some(key) };
        let find = |query: &str, before: usize| -> Option<usize> {
            if query.is_empty() {
                return None;
            }
            req.history[..before.min(req.history.len())].iter().rposition(|c| c.contains(query))
        };
        match key {
            Key::Char(c) => {
                search.query.push(c);
                search.found = find(&search.query, req.history.len());
            }
            Key::Backspace => {
                search.query.pop();
                search.found = find(&search.query, req.history.len());
            }
            Key::Ctrl('r') => {
                let before = search.found.unwrap_or(req.history.len());
                if let Some(i) = find(&search.query, before) {
                    search.found = Some(i);
                }
            }
            Key::Ctrl('c') | Key::Ctrl('g') | Key::Esc => {
                st.buf = search.original.clone();
                st.cursor = st.buf.len();
                st.search = None;
                return None;
            }
            other => {
                st.search = None;
                st.cursor = st.buf.len();
                return Some(other);
            }
        }
        let (buf, cursor) = match search.found {
            Some(i) => {
                let cmd = &req.history[i];
                let at = cmd.find(search.query.as_str()).map_or(0, |b| cmd[..b].chars().count());
                (cmd.chars().collect(), at)
            }
            None => (search.original.clone(), search.original.len()),
        };
        st.buf = buf;
        st.cursor = cursor;
        None
    }

    /// Draws the final state with the cursor at the end and moves on.
    fn finish(&mut self, st: &mut State, tail: &str, req: &Request, after: &str) {
        st.cursor = st.buf.len();
        st.search = None;
        let quiet = Request { suggest: None, ..*req };
        self.render(st, tail, &quiet);
        let _ = write_all(self.output, after.as_bytes());
    }

    fn render(&mut self, st: &mut State, prompt: &str, req: &Request) {
        let search_prompt;
        let prompt = match &st.search {
            Some(s) => {
                let state = if s.found.is_some() || s.query.is_empty() { "search" } else { "no match" };
                search_prompt = format!("({}) `{}`: ", state, s.query);
                search_prompt.as_str()
            }
            None => prompt,
        };
        let width = columns(self.output).max(2);
        let pw = str_width(prompt);
        let cw = str_width(req.continuation);
        let text: String = st.buf.iter().collect();
        st.suggestion = match req.suggest {
            Some(f) if st.search.is_none() && st.cursor == st.buf.len() && !text.trim().is_empty() && !text.contains('\n') => {
                f(&text).and_then(|full| full.strip_prefix(text.as_str()).map(str::to_string)).unwrap_or_default()
            }
            _ => String::new(),
        };
        let roles = match req.highlight {
            Some(h) if !st.buf.is_empty() => h(&text),
            _ => Vec::new(),
        };

        let mut out = String::new();
        if st.cursor_row > 0 {
            out.push_str(&format!("\x1b[{}A", st.cursor_row));
        }
        out.push_str("\r\x1b[J");
        out.push_str(prompt);

        // Walk the text the way the terminal will lay it out, to know
        // where the cursor ends up.
        let (mut row, mut col) = (pw / width, pw % width);
        let mut wrapped = pw > 0 && col == 0;
        let mut cursor_pos = (row, col);
        let mut current = Role::Normal;
        for (i, &c) in st.buf.iter().enumerate() {
            if i == st.cursor {
                cursor_pos = (row, col);
            }
            let role = roles.get(i).copied().unwrap_or(Role::Normal);
            if role != current {
                out.push_str("\x1b[0m");
                out.push_str(req.theme.get(role));
                current = role;
            }
            if c == '\n' {
                out.push_str("\x1b[0m\n");
                out.push_str(req.continuation);
                out.push_str(req.theme.get(current));
                if !wrapped {
                    row += 1;
                }
                col = cw % width;
                row += cw / width;
                wrapped = false;
                continue;
            }
            let w = char_width(c);
            if col + w > width {
                row += 1;
                col = 0;
            }
            if (c as u32) < 0x20 || c == '\x7f' {
                out.push('^');
                out.push(if c == '\x7f' { '?' } else { (c as u8 + b'@') as char });
            } else {
                out.push(c);
            }
            col += w;
            wrapped = false;
            if col >= width {
                row += 1;
                col = 0;
                wrapped = true;
            }
        }
        if st.cursor >= st.buf.len() {
            cursor_pos = (row, col);
        }
        out.push_str("\x1b[0m");
        if !st.suggestion.is_empty() {
            out.push_str(req.theme.get(Role::Suggestion));
            for c in st.suggestion.chars() {
                let w = char_width(c);
                if col + w > width {
                    row += 1;
                    col = 0;
                }
                out.push(if (c as u32) < 0x20 { ' ' } else { c });
                col += w;
                wrapped = false;
                if col >= width {
                    row += 1;
                    col = 0;
                    wrapped = true;
                }
            }
            out.push_str("\x1b[0m");
        }
        // After filling the last column the terminal waits to wrap until
        // the next character; make it wrap now so positions agree.
        if wrapped {
            out.push('\n');
        }
        let (crow, ccol) = cursor_pos;
        if row > crow {
            out.push_str(&format!("\x1b[{}A", row - crow));
        }
        out.push('\r');
        if ccol > 0 {
            out.push_str(&format!("\x1b[{}C", ccol));
        }
        st.cursor_row = crow;
        let _ = write_all(self.output, out.as_bytes());
    }
}

/// Walks history; only commands starting with what was typed before the
/// first Up are shown, so `git` + Up goes straight to git commands.
fn history_step(st: &mut State, history: &[String], dir: isize) {
    let n = history.len();
    if st.history_pos >= n {
        st.history_pos = n;
        st.edited = st.buf.clone();
        st.prefix = st.buf.iter().collect();
    }
    let current: String = st.buf.iter().collect();
    let mut i = st.history_pos as isize;
    loop {
        i += dir;
        if i < 0 {
            return;
        }
        if i as usize >= n {
            st.history_pos = n;
            st.buf = st.edited.clone();
            st.cursor = st.buf.len();
            return;
        }
        let cmd = &history[i as usize];
        if cmd.starts_with(st.prefix.as_str()) && *cmd != current {
            st.history_pos = i as usize;
            st.buf = cmd.chars().collect();
            st.cursor = st.buf.len();
            return;
        }
    }
}

fn is_word(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

fn line_start(buf: &[char], cur: usize) -> usize {
    buf[..cur].iter().rposition(|&c| c == '\n').map_or(0, |i| i + 1)
}

fn line_end(buf: &[char], cur: usize) -> usize {
    buf[cur..].iter().position(|&c| c == '\n').map_or(buf.len(), |i| cur + i)
}

fn word_left(buf: &[char], mut cur: usize, word: impl Fn(char) -> bool) -> usize {
    while cur > 0 && !word(buf[cur - 1]) {
        cur -= 1;
    }
    while cur > 0 && word(buf[cur - 1]) {
        cur -= 1;
    }
    cur
}

fn word_right(buf: &[char], mut cur: usize, word: impl Fn(char) -> bool) -> usize {
    while cur < buf.len() && !word(buf[cur]) {
        cur += 1;
    }
    while cur < buf.len() && word(buf[cur]) {
        cur += 1;
    }
    cur
}

/// Moves the cursor to the previous/next line of a multi-line command,
/// keeping the column. False when there is no such line, so the caller
/// can go through history instead.
fn move_line(st: &mut State, dir: isize) -> bool {
    let start = line_start(&st.buf, st.cursor);
    let col = st.cursor - start;
    if dir < 0 {
        if start == 0 {
            return false;
        }
        let prev_start = line_start(&st.buf, start - 1);
        st.cursor = (prev_start + col).min(start - 1);
    } else {
        let end = line_end(&st.buf, st.cursor);
        if end >= st.buf.len() {
            return false;
        }
        let next_end = line_end(&st.buf, end + 1);
        st.cursor = (end + 1 + col).min(next_end);
    }
    true
}
