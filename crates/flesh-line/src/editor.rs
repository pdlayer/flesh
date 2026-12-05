//! The line editor: emacs-style keys, multi-line commands, history with
//! prefix browsing and Ctrl+R search, suggestions, bracketed paste and
//! live highlighting.

use flesh_term::{char_width, columns, str_width, write_all, Key, KeyReader, RawMode};

use crate::{Role, Theme};

/// One Tab completion choice.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Candidate {
    /// Text that replaces the word, already quoted for its place.
    pub insert: String,
    /// Added when this is the only choice: a space, `/` for directories,
    /// a closing quote.
    pub suffix: String,
    /// How it is shown in the list.
    pub display: String,
    pub desc: String,
}

#[derive(Debug, Clone, Default)]
pub struct Completion {
    /// Character index where the replaced text starts; it ends at the cursor.
    pub start: usize,
    pub items: Vec<Candidate>,
}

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
    /// Shown at the right edge of the first line when there is room.
    pub right_prompt: &'a str,
    /// What the prompt shrinks to once the line is accepted.
    pub transient: Option<&'a str>,
    /// Readable when background prompt parts have new results; then
    /// `refresh` gives the new (prompt, right prompt).
    pub wake_fd: i32,
    pub refresh: Option<&'a dyn Fn() -> Option<(String, String)>>,
    /// Candidates for the text and cursor position, for Tab.
    pub complete: Option<&'a dyn Fn(&str, usize) -> Option<Completion>>,
    /// vi editing: Esc switches to normal mode.
    pub vi: bool,
}

pub struct Editor {
    input: i32,
    output: i32,
    kill: String,
}

struct Search {
    query: String,
    /// Deduplicated matching commands, best/newest first.
    matches: Vec<String>,
    selected: usize,
    original: Vec<char>,
    orig_cursor: usize,
}

struct Menu {
    start: usize,
    orig_buf: Vec<char>,
    orig_cursor: usize,
    items: Vec<Candidate>,
    selected: usize,
    cols: usize,
    rows: usize,
}

struct State {
    buf: Vec<char>,
    cursor: usize,
    /// Screen row of the cursor relative to the prompt's last line, as of
    /// the last redraw; needed to get back to the start.
    cursor_row: usize,
    /// Rows the prompt takes above its last line, as of the last redraw.
    head_rows: usize,
    /// Last screen row the line occupies, relative to the prompt's last line.
    end_row: usize,
    /// Interactive Tab completion menu, when open.
    menu: Option<Menu>,
    prompt: String,
    right: String,
    history_pos: usize,
    /// The unfinished line, kept while browsing history.
    edited: Vec<char>,
    /// Up/Down only show commands starting with what was typed first.
    prefix: String,
    /// Rest of the suggested command, shown after the cursor.
    suggestion: String,
    search: Option<Search>,
    vi: Vi,
}

/// vi normal-mode state for one line being edited.
#[derive(Default)]
struct Vi {
    normal: bool,
    /// Operator waiting for its motion (`d`, `c`, `y`) or `r` for a char.
    pending: Option<char>,
    count: Option<usize>,
    /// Snapshots for `u`: each change in normal mode, and each whole
    /// insert session, undoes in one step.
    undo: Vec<(Vec<char>, usize)>,
}

enum ViAction {
    Handled,
    /// The key does the same as in insert mode (Enter, Ctrl+C...).
    Pass(Key),
}

impl Editor {
    pub fn new(input: i32, output: i32) -> Self {
        Editor { input, output, kill: String::new() }
    }

    pub fn read(&mut self, req: &Request) -> std::io::Result<ReadResult> {
        let raw = RawMode::enable(self.input)?;
        // Bracketed paste: pasted text arrives marked, so a pasted newline
        // inserts a line instead of running half a command.
        let _ = write_all(self.output, b"\x1b[?2004h");
        let mut st = State {
            buf: Vec::new(),
            cursor: 0,
            cursor_row: 0,
            head_rows: 0,
            end_row: 0,
            menu: None,
            prompt: req.prompt.to_string(),
            right: req.right_prompt.to_string(),
            history_pos: req.history.len(),
            edited: Vec::new(),
            prefix: String::new(),
            suggestion: String::new(),
            search: None,
            vi: Vi::default(),
        };
        if req.vi {
            // A bar cursor in insert mode, a block in normal mode.
            let _ = write_all(self.output, b"\x1b[6 q");
        }
        let mut keys = KeyReader::new(self.input);
        self.render(&mut st, req);
        let result = loop {
            match keys.wait_other(req.wake_fd) {
                Ok(true) => {
                    if let Some((p, r)) = req.refresh.and_then(|f| f()) {
                        st.prompt = p;
                        st.right = r;
                    }
                    self.render(&mut st, req);
                    continue;
                }
                Ok(false) => {}
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {
                    self.render(&mut st, req);
                    continue;
                }
                Err(_) => {}
            }
            let key = match keys.read_key() {
                Ok(k) => k,
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {
                    // Usually a window resize: redraw for the new width.
                    self.render(&mut st, req);
                    continue;
                }
                Err(_) => break ReadResult::Eof,
            };
            match self.handle(&mut st, key, req) {
                Some(r) => break r,
                None => self.render(&mut st, req),
            }
        };
        let _ = write_all(self.output, if req.vi { b"\x1b[?2004l\x1b[0 q" as &[u8] } else { b"\x1b[?2004l" });
        drop(raw);
        Ok(result)
    }

    fn handle(&mut self, st: &mut State, key: Key, req: &Request) -> Option<ReadResult> {
        let text = |st: &State| st.buf.iter().collect::<String>();
        let key = match self.handle_search(st, key, req) {
            Some(k) => k,
            None => return None,
        };
        let key = match self.handle_menu(st, key, req) {
            Some(k) => k,
            None => return None,
        };
        // A fast typist's Esc followed by a key arrives as one Alt
        // sequence; in vi insert mode that always means "leave insert mode,
        // then this key".
        let key = match key {
            Key::Alt(c) if req.vi && !st.vi.normal => {
                st.vi.normal = true;
                st.cursor = st.cursor.saturating_sub(1);
                let _ = write_all(self.output, b"\x1b[2 q");
                Key::Char(c)
            }
            k => k,
        };
        let key = if req.vi {
            if !st.vi.normal && key == Key::Esc {
                st.vi.normal = true;
                st.cursor = st.cursor.saturating_sub(1);
                let _ = write_all(self.output, b"\x1b[2 q");
                return None;
            }
            if st.vi.normal {
                match self.vi_normal(st, key, req) {
                    ViAction::Handled => return None,
                    ViAction::Pass(k) => k,
                }
            } else {
                key
            }
        } else {
            key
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
                    self.finish(st, req, "\n", true);
                    return Some(ReadResult::Line(line));
                }
                self.insert(st, "\n");
            }
            Key::AltEnter => self.insert(st, "\n"),
            Key::Ctrl('c') => {
                self.finish(st, req, "^C\n", false);
                return Some(ReadResult::Interrupted);
            }
            Key::Ctrl('d') => {
                if st.buf.is_empty() {
                    self.finish(st, req, "\n", true);
                    return Some(ReadResult::Eof);
                }
                if st.cursor < st.buf.len() {
                    st.buf.remove(st.cursor);
                }
            }
            Key::Char(c) => self.insert(st, &c.to_string()),
            Key::Paste(s) => self.insert(st, &s),
            Key::Tab => {
                self.tab(st, req);
                return None;
            }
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
                    history_step(st, req.history, -1, true);
                }
            }
            Key::Down | Key::Ctrl('n') => {
                if !move_line(st, 1) {
                    history_step(st, req.history, 1, true);
                }
            }
            Key::Ctrl('r') => {
                let matches = search_history(req.history, "");
                let orig = st.buf.clone();
                let orig_cursor = st.cursor;
                if let Some(first) = matches.first() {
                    st.buf = first.chars().collect();
                    st.cursor = st.buf.len();
                }
                st.search = Some(Search {
                    query: String::new(),
                    matches,
                    selected: 0,
                    original: orig,
                    orig_cursor,
                });
            }
            Key::Ctrl('l') => {
                let _ = write_all(self.output, b"\x1b[H\x1b[2J");
                st.cursor_row = 0;
                st.head_rows = 0;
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

    fn vi_insert_mode(&mut self, st: &mut State) {
        st.vi.normal = false;
        let _ = write_all(self.output, b"\x1b[6 q");
    }

    fn vi_snapshot(st: &mut State) {
        st.vi.undo.push((st.buf.clone(), st.cursor));
    }

    /// Where a motion key moves the cursor, or None if it is not a motion.
    fn vi_motion(buf: &[char], cur: usize, key: &Key, count: usize) -> Option<usize> {
        let n = buf.len();
        let mut p = cur;
        for _ in 0..count {
            p = match key {
                Key::Char('h') | Key::Left | Key::Backspace => p.saturating_sub(1),
                Key::Char('l') | Key::Right | Key::Char(' ') => (p + 1).min(n),
                Key::Char('0') | Key::Home => line_start(buf, p),
                Key::Char('^') => {
                    let s = line_start(buf, p);
                    let e = line_end(buf, p);
                    (s..e).find(|&i| !buf[i].is_whitespace()).unwrap_or(e)
                }
                Key::Char('$') | Key::End => line_end(buf, p),
                Key::Char('w') => vi_next_word(buf, p, false),
                Key::Char('W') => vi_next_word(buf, p, true),
                Key::Char('b') => vi_prev_word(buf, p, false),
                Key::Char('B') => vi_prev_word(buf, p, true),
                Key::Char('e') => vi_word_end(buf, p, false),
                Key::Char('E') => vi_word_end(buf, p, true),
                _ => return None,
            };
        }
        Some(p)
    }

    fn vi_normal(&mut self, st: &mut State, key: Key, req: &Request) -> ViAction {
        // Keys that do the same in both modes.
        if matches!(key, Key::Enter | Key::Ctrl(_) | Key::Tab | Key::Paste(_) | Key::Up | Key::Down) {
            st.vi.pending = None;
            st.vi.count = None;
            return ViAction::Pass(key);
        }
        if let Key::Char(d @ '0'..='9') = key {
            if d != '0' || st.vi.count.is_some() {
                let c = st.vi.count.unwrap_or(0) * 10 + d.to_digit(10).unwrap() as usize;
                st.vi.count = Some(c.min(10_000));
                return ViAction::Handled;
            }
        }
        let count = st.vi.count.take().unwrap_or(1);
        let n = st.buf.len();

        if let Some(op) = st.vi.pending.take() {
            if op == 'r' {
                if let Key::Char(c) = key {
                    if st.cursor + count <= n {
                        Self::vi_snapshot(st);
                        for i in st.cursor..st.cursor + count {
                            st.buf[i] = c;
                        }
                        st.cursor += count - 1;
                    }
                }
                return ViAction::Handled;
            }
            // dd / cc / yy act on the whole line.
            let (a, b) = if key == Key::Char(op) {
                let s = line_start(&st.buf, st.cursor);
                let e = line_end(&st.buf, st.cursor);
                (s, e)
            } else {
                // cw behaves like ce, as in vi.
                let key = match (op, &key) {
                    ('c', Key::Char('w')) => Key::Char('e'),
                    ('c', Key::Char('W')) => Key::Char('E'),
                    _ => key.clone(),
                };
                let Some(t) = Self::vi_motion(&st.buf, st.cursor, &key, count) else { return ViAction::Handled };
                let inclusive = matches!(key, Key::Char('e') | Key::Char('E'));
                if t >= st.cursor {
                    (st.cursor, if inclusive { (t + 1).min(n) } else { t })
                } else {
                    (t, st.cursor)
                }
            };
            self.kill = st.buf[a..b].iter().collect();
            if op != 'y' {
                Self::vi_snapshot(st);
                st.buf.drain(a..b);
            }
            st.cursor = a;
            if op == 'c' {
                self.vi_insert_mode(st);
                return ViAction::Handled;
            }
            self.vi_clamp(st);
            return ViAction::Handled;
        }

        if let Some(t) = Self::vi_motion(&st.buf, st.cursor, &key, count) {
            st.cursor = t;
            self.vi_clamp(st);
            return ViAction::Handled;
        }
        match key {
            Key::Char('i') | Key::Insert => {
                Self::vi_snapshot(st);
                self.vi_insert_mode(st);
            }
            Key::Char('a') => {
                Self::vi_snapshot(st);
                st.cursor = (st.cursor + 1).min(n);
                self.vi_insert_mode(st);
            }
            Key::Char('I') => {
                Self::vi_snapshot(st);
                st.cursor = Self::vi_motion(&st.buf, st.cursor, &Key::Char('^'), 1).unwrap_or(0);
                self.vi_insert_mode(st);
            }
            Key::Char('A') => {
                Self::vi_snapshot(st);
                st.cursor = line_end(&st.buf, st.cursor);
                self.vi_insert_mode(st);
            }
            Key::Char('x') | Key::Delete => {
                if st.cursor < n {
                    Self::vi_snapshot(st);
                    let end = (st.cursor + count).min(line_end(&st.buf, st.cursor));
                    self.kill = st.buf.drain(st.cursor..end).collect();
                    self.vi_clamp(st);
                }
            }
            Key::Char('X') => {
                let start = st.cursor.saturating_sub(count).max(line_start(&st.buf, st.cursor));
                if start < st.cursor {
                    Self::vi_snapshot(st);
                    self.kill = st.buf.drain(start..st.cursor).collect();
                    st.cursor = start;
                }
            }
            Key::Char('D') | Key::Char('C') => {
                Self::vi_snapshot(st);
                let end = line_end(&st.buf, st.cursor);
                self.kill = st.buf.drain(st.cursor..end).collect();
                if key == Key::Char('C') {
                    self.vi_insert_mode(st);
                } else {
                    self.vi_clamp(st);
                }
            }
            Key::Char('s') => {
                Self::vi_snapshot(st);
                let end = (st.cursor + count).min(line_end(&st.buf, st.cursor));
                self.kill = st.buf.drain(st.cursor..end).collect();
                self.vi_insert_mode(st);
            }
            Key::Char('S') => {
                Self::vi_snapshot(st);
                let s = line_start(&st.buf, st.cursor);
                let e = line_end(&st.buf, st.cursor);
                self.kill = st.buf.drain(s..e).collect();
                st.cursor = s;
                self.vi_insert_mode(st);
            }
            Key::Char(c @ ('d' | 'c' | 'y' | 'r')) => {
                st.vi.pending = Some(c);
                st.vi.count = if count > 1 { Some(count) } else { None };
            }
            Key::Char(c @ ('p' | 'P')) => {
                if !self.kill.is_empty() {
                    Self::vi_snapshot(st);
                    let at = if c == 'p' && n > 0 { (st.cursor + 1).min(n) } else { st.cursor };
                    let text: Vec<char> = self.kill.chars().collect::<Vec<_>>().repeat(count);
                    let len = text.len();
                    st.buf.splice(at..at, text);
                    st.cursor = at + len - 1;
                }
            }
            Key::Char('~') => {
                if st.cursor < n {
                    Self::vi_snapshot(st);
                    let end = (st.cursor + count).min(n);
                    for i in st.cursor..end {
                        let c = st.buf[i];
                        st.buf[i] = if c.is_uppercase() { c.to_lowercase().next().unwrap_or(c) } else { c.to_uppercase().next().unwrap_or(c) };
                    }
                    st.cursor = end;
                    self.vi_clamp(st);
                }
            }
            Key::Char('u') => {
                if let Some((buf, cur)) = st.vi.undo.pop() {
                    st.buf = buf;
                    st.cursor = cur;
                    self.vi_clamp(st);
                }
            }
            Key::Char('k') => {
                history_step(st, req.history, -1, false);
                st.cursor = 0;
            }
            Key::Char('j') => {
                history_step(st, req.history, 1, false);
                st.cursor = 0;
            }
            _ => {}
        }
        ViAction::Handled
    }

    /// In normal mode the cursor sits on a character, never past the end.
    fn vi_clamp(&self, st: &mut State) {
        if st.vi.normal && !st.buf.is_empty() && st.cursor >= st.buf.len() {
            st.cursor = st.buf.len() - 1;
        }
    }

    /// Handles a key while Ctrl+R search is active. Returns the key when
    /// it ends the search and should also act normally.
    fn handle_search(&mut self, st: &mut State, key: Key, req: &Request) -> Option<Key> {
        let Some(search) = st.search.as_mut() else { return Some(key) };
        let mut requery = false;
        match key {
            Key::Char(c) => {
                search.query.push(c);
                requery = true;
            }
            Key::Paste(s) => {
                let clean: String = s.chars().filter(|&c| c != '\n' && c != '\r').collect();
                search.query.push_str(&clean);
                requery = true;
            }
            Key::Backspace | Key::Ctrl('h') => {
                search.query.pop();
                requery = true;
            }
            Key::Ctrl('u') => {
                search.query.clear();
                requery = true;
            }
            Key::Ctrl('r') | Key::Down | Key::Ctrl('n') => {
                if !search.matches.is_empty() {
                    search.selected = (search.selected + 1) % search.matches.len();
                }
            }
            Key::Up | Key::Ctrl('p') => {
                if !search.matches.is_empty() {
                    search.selected = (search.selected + search.matches.len() - 1) % search.matches.len();
                }
            }
            Key::Ctrl('c') | Key::Ctrl('g') | Key::Esc => {
                st.buf = search.original.clone();
                st.cursor = search.orig_cursor;
                st.search = None;
                return None;
            }
            Key::Tab | Key::Right | Key::Left | Key::Home | Key::End => {
                if let Some(cmd) = search.matches.get(search.selected) {
                    st.buf = cmd.chars().collect();
                    st.cursor = st.buf.len();
                } else {
                    st.buf = search.original.clone();
                    st.cursor = search.orig_cursor;
                }
                st.search = None;
                return None;
            }
            Key::Enter => {
                if let Some(cmd) = search.matches.get(search.selected) {
                    st.buf = cmd.chars().collect();
                    st.cursor = st.buf.len();
                    st.search = None;
                    return Some(Key::Enter);
                }
                st.buf = search.original.clone();
                st.cursor = search.orig_cursor;
                st.search = None;
                return None;
            }
            other => {
                if let Some(cmd) = search.matches.get(search.selected) {
                    st.buf = cmd.chars().collect();
                    st.cursor = st.buf.len();
                }
                st.search = None;
                return Some(other);
            }
        }
        if requery {
            search.matches = search_history(req.history, &search.query);
            search.selected = 0;
        }
        if let Some(cmd) = search.matches.get(search.selected) {
            st.buf = cmd.chars().collect();
            st.cursor = st.buf.len();
        } else {
            st.buf = search.original.clone();
            st.cursor = search.orig_cursor;
        }
        None
    }

    fn handle_menu(&mut self, st: &mut State, key: Key, req: &Request) -> Option<Key> {
        let Some(menu) = st.menu.as_mut() else { return Some(key) };
        let len = menu.items.len();
        if len == 0 {
            st.menu = None;
            return Some(key);
        }
        let rows = menu.rows.max(1);
        match key {
            Key::Tab | Key::Down | Key::Ctrl('n') => {
                menu.selected = (menu.selected + 1) % len;
                apply_menu_selection(st);
                None
            }
            Key::BackTab | Key::Up | Key::Ctrl('p') => {
                menu.selected = (menu.selected + len - 1) % len;
                apply_menu_selection(st);
                None
            }
            Key::Right | Key::Ctrl('f') => {
                if menu.cols > 1 {
                    let next = menu.selected + rows;
                    menu.selected = if next < len { next } else { (menu.selected + 1) % rows.min(len) };
                } else {
                    menu.selected = (menu.selected + 1) % len;
                }
                apply_menu_selection(st);
                None
            }
            Key::Left | Key::Ctrl('b') => {
                if menu.cols > 1 {
                    if menu.selected >= rows {
                        menu.selected -= rows;
                    } else {
                        let row = menu.selected;
                        let last_col = (len - 1) / rows;
                        let target = last_col * rows + row;
                        menu.selected = if target < len { target } else { target.saturating_sub(rows) };
                    }
                } else {
                    menu.selected = (menu.selected + len - 1) % len;
                }
                apply_menu_selection(st);
                None
            }
            Key::Char('/') if menu.items.get(menu.selected).is_some_and(|i| i.suffix == "/" || i.insert.ends_with('/')) => {
                // Pressing `/` on a highlighted directory descends straight into
                // completing its contents instead of inserting a duplicate `//`.
                st.menu = None;
                self.tab(st, req);
                None
            }
            Key::Enter => {
                // Accept the highlighted choice and close the menu.
                st.menu = None;
                None
            }
            Key::Esc | Key::Ctrl('g') => {
                // Cancel the menu and restore what was typed before Tab.
                if let Some(m) = st.menu.take() {
                    st.buf = m.orig_buf;
                    st.cursor = m.orig_cursor;
                }
                None
            }
            other => {
                // Any other key accepts the current choice and runs normally.
                st.menu = None;
                Some(other)
            }
        }
    }

    fn tab(&mut self, st: &mut State, req: &Request) {
        let Some(f) = req.complete else { return };
        let text: String = st.buf.iter().collect();
        let Some(c) = f(&text, st.cursor) else { return };
        if c.items.is_empty() || c.start > st.cursor {
            let _ = write_all(self.output, b"\x07");
            return;
        }
        let typed: String = st.buf[c.start..st.cursor].iter().collect();
        let replace = |st: &mut State, with: &str| {
            st.buf.drain(c.start..st.cursor);
            st.cursor = c.start;
            for ch in with.chars() {
                st.buf.insert(st.cursor, ch);
                st.cursor += 1;
            }
        };
        if c.items.len() == 1 {
            let only = &c.items[0];
            replace(st, &format!("{}{}", only.insert, only.suffix));
            return;
        }
        let common = common_prefix(c.items.iter().map(|i| i.insert.as_str()));
        if common.chars().count() > typed.chars().count() && common.starts_with(typed.as_str()) {
            replace(st, &common);
            return;
        }
        // Multiple choices with no further common prefix: open interactive menu.
        st.menu = Some(Menu {
            start: c.start,
            orig_buf: st.buf.clone(),
            orig_cursor: st.cursor,
            items: c.items,
            selected: 0,
            cols: 1,
            rows: 1,
        });
        apply_menu_selection(st);
    }

    /// `accepted` lines get the transient prompt, so the scrollback keeps
    /// commands without the full prompt around them.
    fn finish(&mut self, st: &mut State, req: &Request, after: &str, accepted: bool) {
        st.cursor = st.buf.len();
        st.search = None;
        st.menu = None;
        if accepted {
            if let Some(t) = req.transient {
                st.prompt = t.to_string();
                st.right.clear();
            }
        }
        let quiet = Request { suggest: None, ..*req };
        self.render(st, &quiet);
        let _ = write_all(self.output, after.as_bytes());
    }

    fn render(&mut self, st: &mut State, req: &Request) {
        let full_prompt = st.prompt.clone();
        let (head, prompt) = match full_prompt.rfind('\n') {
            Some(i) => (&full_prompt[..=i], &full_prompt[i + 1..]),
            None => ("", full_prompt.as_str()),
        };
        let search_prompt;
        let prompt = match &st.search {
            Some(s) => {
                let state = if !s.matches.is_empty() || s.query.is_empty() { "search" } else { "no match" };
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
            Some(f) if st.search.is_none() && st.menu.is_none() && st.cursor == st.buf.len() && !text.trim().is_empty() && !text.contains('\n') => {
                f(&text).and_then(|full| full.strip_prefix(text.as_str()).map(str::to_string)).unwrap_or_default()
            }
            _ => String::new(),
        };
        let roles = match req.highlight {
            Some(h) if !st.buf.is_empty() => h(&text),
            _ => Vec::new(),
        };

        let mut out = String::new();
        let up = st.cursor_row + st.head_rows;
        if up > 0 {
            out.push_str(&format!("\x1b[{}A", up));
        }
        out.push_str("\r\x1b[J");
        out.push_str(&head.replace('\n', "\r\n"));
        st.head_rows = head
            .split('\n')
            .take(head.matches('\n').count())
            .map(|l| {
                let w = str_width(l);
                if w == 0 {
                    1
                } else {
                    1 + (w - 1) / width
                }
            })
            .sum();
        out.push_str(prompt);
        // The right prompt goes on the first line only if the line still
        // has room for it; it is never worth hiding typed text.
        let rw = str_width(&st.right);
        let first_line: usize = st.buf.iter().take_while(|&&c| c != '\n').map(|&c| char_width(c)).sum::<usize>()
            + st.suggestion.chars().map(char_width).sum::<usize>();
        if rw > 0 && st.search.is_none() && pw + first_line + rw + 2 <= width {
            out.push_str(&format!("\r\x1b[{}C{}\x1b[0m\r", width - rw, st.right));
            if pw > 0 {
                out.push_str(&format!("\x1b[{}C", pw));
            }
        }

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
        st.end_row = row;
        if let Some(menu) = st.menu.as_mut() {
            let menu_rows = render_menu(menu, width, req.theme.get(Role::Suggestion), &mut out);
            row += menu_rows;
        } else if let Some(search) = st.search.as_ref() {
            let search_rows = render_search(search, width, req.theme.get(Role::Suggestion), &mut out);
            row += search_rows;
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
fn history_step(st: &mut State, history: &[String], dir: isize, use_prefix: bool) {
    let n = history.len();
    if st.history_pos >= n {
        st.history_pos = n;
        st.edited = st.buf.clone();
        st.prefix = if use_prefix { st.buf.iter().collect() } else { String::new() };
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

/// Word classes for vi motions: blank, word characters, other symbols.
/// With `big`, any run of non-blanks is one word (W, B, E).
fn vi_class(c: char, big: bool) -> u8 {
    if c.is_whitespace() {
        0
    } else if big || is_word(c) {
        1
    } else {
        2
    }
}

fn vi_next_word(buf: &[char], mut i: usize, big: bool) -> usize {
    let n = buf.len();
    if i >= n {
        return n;
    }
    let c = vi_class(buf[i], big);
    while i < n && c != 0 && vi_class(buf[i], big) == c {
        i += 1;
    }
    while i < n && vi_class(buf[i], big) == 0 {
        i += 1;
    }
    i
}

fn vi_prev_word(buf: &[char], mut i: usize, big: bool) -> usize {
    if i == 0 {
        return 0;
    }
    i -= 1;
    while i > 0 && vi_class(buf[i], big) == 0 {
        i -= 1;
    }
    let c = vi_class(buf[i], big);
    while i > 0 && vi_class(buf[i - 1], big) == c {
        i -= 1;
    }
    i
}

fn vi_word_end(buf: &[char], mut i: usize, big: bool) -> usize {
    let n = buf.len();
    if i + 1 >= n {
        return i.min(n.saturating_sub(1));
    }
    i += 1;
    while i + 1 < n && vi_class(buf[i], big) == 0 {
        i += 1;
    }
    let c = vi_class(buf[i], big);
    while i + 1 < n && vi_class(buf[i + 1], big) == c {
        i += 1;
    }
    i
}

fn common_prefix<'a>(mut items: impl Iterator<Item = &'a str>) -> String {
    let Some(first) = items.next() else { return String::new() };
    let mut prefix: Vec<char> = first.chars().collect();
    for s in items {
        let n = prefix.iter().zip(s.chars()).take_while(|(a, b)| **a == *b).count();
        prefix.truncate(n);
    }
    prefix.into_iter().collect()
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

/// Replaces the word being completed with the currently highlighted menu item.
fn apply_menu_selection(st: &mut State) {
    let Some(menu) = &st.menu else { return };
    let Some(item) = menu.items.get(menu.selected) else { return };
    let start = menu.start.min(st.cursor);
    let replacement = format!("{}{}", item.insert, item.suffix);
    st.buf.drain(start..st.cursor);
    st.cursor = start;
    for ch in replacement.chars() {
        st.buf.insert(st.cursor, ch);
        st.cursor += 1;
    }
}

fn truncate_width(s: &str, max_w: usize) -> (String, usize) {
    let mut out = String::new();
    let mut w = 0;
    for c in s.chars() {
        let cw = char_width(c);
        if w + cw > max_w {
            break;
        }
        out.push(c);
        w += cw;
    }
    (out, w)
}

/// Renders the interactive completion menu below the command line, returning
/// the exact number of screen rows drawn.
fn render_menu(menu: &mut Menu, width: usize, dim: &str, out: &mut String) -> usize {
    const MAX_ROWS: usize = 12;
    if menu.items.is_empty() {
        return 0;
    }
    let width = width.max(20);
    let has_desc = menu.items.iter().any(|i| !i.desc.is_empty());
    let mut drawn = 0;

    if has_desc {
        menu.cols = 1;
        menu.rows = menu.items.len();
        let total = menu.items.len();
        let vis = total.min(MAX_ROWS);
        let top = if menu.selected >= vis {
            (menu.selected + 1 - vis).min(total - vis)
        } else {
            0
        };
        let colw = menu.items[top..top + vis]
            .iter()
            .map(|i| str_width(&i.display))
            .max()
            .unwrap_or(0)
            .min(width / 2);
        for idx in top..top + vis {
            let item = &menu.items[idx];
            out.push_str("\r\n");
            let (disp, dw) = truncate_width(&item.display, colw);
            let pad = colw.saturating_sub(dw);
            let room = width.saturating_sub(colw + 2);
            let (desc, _) = truncate_width(&item.desc, room);
            if idx == menu.selected {
                out.push_str("\x1b[7m");
                out.push_str(&disp);
                out.push_str(&" ".repeat(pad));
                if !desc.is_empty() {
                    out.push_str("  ");
                    out.push_str(&desc);
                }
                out.push_str("\x1b[0m");
            } else {
                out.push_str(&disp);
                out.push_str(&" ".repeat(pad));
                if !desc.is_empty() {
                    out.push_str("  ");
                    out.push_str(dim);
                    out.push_str(&desc);
                    out.push_str("\x1b[0m");
                }
            }
            drawn += 1;
        }
        if total > vis {
            out.push_str(&format!("\r\n{}({}/{})\x1b[0m", dim, menu.selected + 1, total));
            drawn += 1;
        }
    } else {
        let max_w = menu.items.iter().map(|i| str_width(&i.display)).max().unwrap_or(1);
        let colw = (max_w + 2).min(width);
        let cols = (width / colw).max(1);
        let rows = menu.items.len().div_ceil(cols);
        menu.cols = cols;
        menu.rows = rows;
        let sel_row = menu.selected % rows;
        let vis = rows.min(MAX_ROWS);
        let top = if sel_row >= vis {
            (sel_row + 1 - vis).min(rows - vis)
        } else {
            0
        };
        for r in top..top + vis {
            out.push_str("\r\n");
            for col in 0..cols {
                let idx = col * rows + r;
                let Some(item) = menu.items.get(idx) else { continue };
                let avail = if col + 1 < cols { colw.saturating_sub(2).max(1) } else { width.saturating_sub(col * colw).max(1) };
                let (disp, dw) = truncate_width(&item.display, avail);
                if idx == menu.selected {
                    out.push_str("\x1b[7m");
                    out.push_str(&disp);
                    out.push_str("\x1b[0m");
                } else {
                    out.push_str(&disp);
                }
                if col + 1 < cols {
                    let pad = colw.saturating_sub(dw);
                    out.push_str(&" ".repeat(pad));
                }
            }
            drawn += 1;
        }
        if rows > vis {
            out.push_str(&format!("\r\n{}({}/{})\x1b[0m", dim, menu.selected + 1, menu.items.len()));
            drawn += 1;
        }
    }
    drawn
}

/// Scores how well `cmd` matches `query` (case-insensitive): exact substring
/// matches rank above fuzzy subsequence matches; `None` means no match.
fn fuzzy_score(cmd: &str, query: &str) -> Option<i32> {
    if query.is_empty() {
        return Some(0);
    }
    let lc = cmd.to_lowercase();
    let lq = query.to_lowercase();
    if let Some(pos) = lc.find(&lq) {
        let prefix_bonus = if pos == 0 { 500 } else { 0 };
        let len_penalty = (lc.len().saturating_sub(lq.len())).min(200) as i32;
        return Some(10_000 + prefix_bonus - (pos.min(500) as i32) - len_penalty);
    }
    let qchars: Vec<char> = lq.chars().collect();
    let mut qi = 0;
    let mut score: i32 = 1_000;
    let mut prev_match: Option<usize> = None;
    let mut prev_char: Option<char> = None;
    for (ci, c) in lc.chars().enumerate() {
        if qi < qchars.len() && c == qchars[qi] {
            if prev_match == Some(ci.saturating_sub(1)) {
                score += 40;
            }
            if ci == 0 || prev_char.is_some_and(|p| matches!(p, ' ' | '/' | '-' | '_' | '.')) {
                score += 25;
            }
            prev_match = Some(ci);
            qi += 1;
        }
        prev_char = Some(c);
    }
    if qi == qchars.len() {
        Some(score - (lc.len().min(300) as i32))
    } else {
        None
    }
}

/// Deduplicated history entries matching `query`, sorted by best match then
/// recency (newest first).
fn search_history(history: &[String], query: &str) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    let mut scored: Vec<(i32, usize, String)> = Vec::new();
    for (idx, cmd) in history.iter().enumerate().rev() {
        if !seen.insert(cmd.as_str()) {
            continue;
        }
        if let Some(score) = fuzzy_score(cmd, query) {
            scored.push((score, idx, cmd.clone()));
        }
    }
    scored.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.cmp(&a.1)));
    scored.into_iter().map(|(_, _, c)| c).collect()
}

/// Renders the interactive Ctrl+R match list below the command line, returning
/// the exact number of screen rows drawn.
fn render_search(search: &Search, width: usize, dim: &str, out: &mut String) -> usize {
    const MAX_ROWS: usize = 10;
    if search.matches.is_empty() {
        return 0;
    }
    let width = width.max(20);
    let total = search.matches.len();
    let vis = total.min(MAX_ROWS);
    let top = if search.selected >= vis {
        (search.selected + 1 - vis).min(total - vis)
    } else {
        0
    };
    let mut drawn = 0;
    for idx in top..top + vis {
        let single_line = search.matches[idx].replace('\n', " ↵ ");
        let (disp, dw) = truncate_width(&single_line, width.saturating_sub(2));
        out.push_str("\r\n");
        if idx == search.selected {
            let pad = width.saturating_sub(2 + dw);
            out.push_str("\x1b[7m> ");
            out.push_str(&disp);
            out.push_str(&" ".repeat(pad));
            out.push_str("\x1b[0m");
        } else {
            out.push_str("  ");
            out.push_str(&disp);
        }
        drawn += 1;
    }
    if total > vis {
        out.push_str(&format!("\r\n{}({}/{})\x1b[0m", dim, search.selected + 1, total));
        drawn += 1;
    }
    drawn
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_state(text: &str) -> State {
        let buf: Vec<char> = text.chars().collect();
        let cursor = buf.len();
        State {
            buf,
            cursor,
            cursor_row: 0,
            head_rows: 0,
            end_row: 0,
            menu: None,
            prompt: "$ ".into(),
            right: String::new(),
            history_pos: 0,
            edited: Vec::new(),
            prefix: String::new(),
            suggestion: String::new(),
            search: None,
            vi: Vi::default(),
        }
    }

    #[test]
    fn menu_navigation_and_cancel() {
        let mut ed = Editor::new(-1, -1);
        let mut st = mk_state("git ");
        let items = vec![
            Candidate { insert: "add".into(), display: "add".into(), desc: String::new(), suffix: " ".into() },
            Candidate { insert: "branch".into(), display: "branch".into(), desc: String::new(), suffix: " ".into() },
            Candidate { insert: "commit".into(), display: "commit".into(), desc: String::new(), suffix: " ".into() },
        ];
        st.menu = Some(Menu {
            start: 4,
            orig_buf: st.buf.clone(),
            orig_cursor: st.cursor,
            items,
            selected: 0,
            cols: 1,
            rows: 3,
        });
        apply_menu_selection(&mut st);
        assert_eq!(st.buf.iter().collect::<String>(), "git add ");

        let theme = Theme::default();
        let req = Request {
            prompt: "$ ",
            continuation: "> ",
            is_complete: &|_| true,
            highlight: None,
            theme: &theme,
            history: &[],
            suggest: None,
            right_prompt: "",
            transient: None,
            wake_fd: -1,
            refresh: None,
            complete: None,
            vi: false,
        };
        assert!(ed.handle_menu(&mut st, Key::Tab, &req).is_none());
        assert_eq!(st.buf.iter().collect::<String>(), "git branch ");

        assert!(ed.handle_menu(&mut st, Key::BackTab, &req).is_none());
        assert_eq!(st.buf.iter().collect::<String>(), "git add ");

        // Esc cancels and restores original buffer.
        assert!(ed.handle_menu(&mut st, Key::Esc, &req).is_none());
        assert!(st.menu.is_none());
        assert_eq!(st.buf.iter().collect::<String>(), "git ");
    }

    #[test]
    fn menu_renders_highlight_and_scrolls() {
        let items: Vec<Candidate> = (0..20)
            .map(|i| Candidate {
                insert: format!("item{}", i),
                display: format!("item{}", i),
                desc: format!("desc {}", i),
                suffix: String::new(),
            })
            .collect();
        let mut menu = Menu {
            start: 0,
            orig_buf: Vec::new(),
            orig_cursor: 0,
            items,
            selected: 15,
            cols: 1,
            rows: 20,
        };
        let mut out = String::new();
        let rows = render_menu(&mut menu, 80, "\x1b[90m", &mut out);
        // 12 visible rows + 1 scroll footer row.
        assert_eq!(rows, 13);
        assert!(out.contains("\x1b[7mitem15"));
        assert!(out.contains("(16/20)"));
    }

    #[test]
    fn fuzzy_history_search_ranks_and_dedups() {
        let history = vec![
            "git status".into(),
            "cargo test --release".into(),
            "git commit -m 'init'".into(),
            "git status".into(),
            "echo hello".into(),
        ];
        // Empty query returns newest unique commands.
        let all = search_history(&history, "");
        assert_eq!(all, ["echo hello", "git status", "git commit -m 'init'", "cargo test --release"]);

        // Substring ranks above fuzzy; fuzzy still matches `gtr` -> `git ...`? No, `ctr` -> `cargo test --release`.
        let m = search_history(&history, "ctr");
        assert_eq!(m, ["cargo test --release"]);

        let m2 = search_history(&history, "git");
        assert_eq!(m2, ["git status", "git commit -m 'init'"]);
    }

    #[test]
    fn search_renders_list_and_scrolls() {
        let matches: Vec<String> = (0..15).map(|i| format!("cmd {}", i)).collect();
        let s = Search {
            query: "cmd".into(),
            matches,
            selected: 12,
            original: Vec::new(),
            orig_cursor: 0,
        };
        let mut out = String::new();
        let rows = render_search(&s, 60, "\x1b[90m", &mut out);
        // 10 visible rows + 1 scroll footer row.
        assert_eq!(rows, 11);
        assert!(out.contains("\x1b[7m> cmd 12"));
        assert!(out.contains("(13/15)"));
    }
}
