//! The line editor: emacs-style keys, multi-line commands, history,
//! bracketed paste and live highlighting.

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
}

pub struct Editor {
    input: i32,
    output: i32,
    history: Vec<String>,
    kill: String,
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
}

impl Editor {
    pub fn new(input: i32, output: i32) -> Self {
        Editor { input, output, history: Vec::new(), kill: String::new() }
    }

    pub fn add_history(&mut self, line: &str) {
        let line = line.trim_end_matches('\n');
        if line.trim().is_empty() || self.history.last().map(String::as_str) == Some(line) {
            return;
        }
        self.history.push(line.to_string());
    }

    pub fn history(&self) -> &[String] {
        &self.history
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
        let mut st = State { buf: Vec::new(), cursor: 0, cursor_row: 0, history_pos: self.history.len(), edited: Vec::new() };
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
                    self.history_step(st, -1);
                }
            }
            Key::Down | Key::Ctrl('n') => {
                if !move_line(st, 1) {
                    self.history_step(st, 1);
                }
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

    fn history_step(&mut self, st: &mut State, dir: isize) {
        let n = self.history.len();
        let next = st.history_pos as isize + dir;
        if next < 0 || next as usize > n {
            return;
        }
        if st.history_pos == n {
            st.edited = st.buf.clone();
        }
        st.history_pos = next as usize;
        st.buf = if st.history_pos == n { st.edited.clone() } else { self.history[st.history_pos].chars().collect() };
        st.cursor = st.buf.len();
    }

    /// Draws the final state with the cursor at the end and moves on.
    fn finish(&mut self, st: &mut State, tail: &str, req: &Request, after: &str) {
        st.cursor = st.buf.len();
        self.render(st, tail, req);
        let _ = write_all(self.output, after.as_bytes());
    }

    fn render(&mut self, st: &mut State, prompt: &str, req: &Request) {
        let width = columns(self.output).max(2);
        let pw = str_width(prompt);
        let cw = str_width(req.continuation);
        let text: String = st.buf.iter().collect();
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
