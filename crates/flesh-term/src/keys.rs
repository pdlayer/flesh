use std::io;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Key {
    Char(char),
    /// Ctrl plus a letter, given in lower case: Ctrl+A is Ctrl('a').
    Ctrl(char),
    Alt(char),
    Enter,
    AltEnter,
    Tab,
    BackTab,
    Backspace,
    AltBackspace,
    Delete,
    Left,
    Right,
    Up,
    Down,
    CtrlLeft,
    CtrlRight,
    Home,
    End,
    PageUp,
    PageDown,
    Insert,
    Esc,
    /// Text pasted with bracketed paste: inserted as is, never executed.
    Paste(String),
    /// A sequence this terminal sent that flesh does not know.
    Unknown,
}

/// Decodes keys from a terminal file descriptor.
pub struct KeyReader {
    fd: i32,
    buf: Vec<u8>,
}

/// How long to wait after ESC for the rest of a sequence. Long enough for
/// slow ssh links, short enough that a lone Esc does not feel stuck.
const ESC_TIMEOUT_MS: i32 = 50;

impl KeyReader {
    pub fn new(fd: i32) -> Self {
        KeyReader { fd, buf: Vec::new() }
    }

    fn fill(&mut self, timeout_ms: i32) -> io::Result<bool> {
        if timeout_ms >= 0 {
            let mut pfd = libc::pollfd { fd: self.fd, events: libc::POLLIN, revents: 0 };
            let r = unsafe { libc::poll(&mut pfd, 1, timeout_ms) };
            if r < 0 {
                return Err(io::Error::last_os_error());
            }
            if r == 0 {
                return Ok(false);
            }
        }
        let mut tmp = [0u8; 256];
        let n = unsafe { libc::read(self.fd, tmp.as_mut_ptr().cast(), tmp.len()) };
        if n < 0 {
            return Err(io::Error::last_os_error());
        }
        if n == 0 {
            return Err(io::Error::from(io::ErrorKind::UnexpectedEof));
        }
        self.buf.extend_from_slice(&tmp[..n as usize]);
        Ok(true)
    }

    fn byte(&mut self, timeout_ms: i32) -> io::Result<Option<u8>> {
        if self.buf.is_empty() && !self.fill(timeout_ms)? {
            return Ok(None);
        }
        Ok(Some(self.buf.remove(0)))
    }

    /// Waits until a key or `other` is readable, without consuming
    /// anything. True means `other` is ready and no key is pending.
    pub fn wait_other(&mut self, other: i32) -> io::Result<bool> {
        if !self.buf.is_empty() || other < 0 {
            return Ok(false);
        }
        let mut fds = [
            libc::pollfd { fd: self.fd, events: libc::POLLIN, revents: 0 },
            libc::pollfd { fd: other, events: libc::POLLIN, revents: 0 },
        ];
        let r = unsafe { libc::poll(fds.as_mut_ptr(), 2, -1) };
        if r < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(fds[0].revents == 0 && fds[1].revents != 0)
    }

    /// Blocks until a key arrives. An `Interrupted` error means a signal
    /// (such as a window resize) arrived first.
    pub fn read_key(&mut self) -> io::Result<Key> {
        let b = self.byte(-1)?.unwrap_or(0);
        Ok(match b {
            0x1b => self.escape()?,
            b'\r' | b'\n' => Key::Enter,
            b'\t' => Key::Tab,
            0x7f | 0x08 => Key::Backspace,
            0x01..=0x1a => Key::Ctrl((b'a' + b - 1) as char),
            0x1c..=0x1f => Key::Ctrl((b'\\' + b - 0x1c) as char),
            0x00 => Key::Ctrl(' '),
            _ => Key::Char(self.utf8(b)?),
        })
    }

    fn utf8(&mut self, first: u8) -> io::Result<char> {
        let len = match first {
            0x00..=0x7f => return Ok(first as char),
            0xc0..=0xdf => 2,
            0xe0..=0xef => 3,
            0xf0..=0xf7 => 4,
            _ => return Ok(char::REPLACEMENT_CHARACTER),
        };
        let mut bytes = vec![first];
        for _ in 1..len {
            match self.byte(ESC_TIMEOUT_MS)? {
                Some(b) => bytes.push(b),
                None => break,
            }
        }
        Ok(std::str::from_utf8(&bytes).ok().and_then(|s| s.chars().next()).unwrap_or(char::REPLACEMENT_CHARACTER))
    }

    fn escape(&mut self) -> io::Result<Key> {
        let Some(b) = self.byte(ESC_TIMEOUT_MS)? else { return Ok(Key::Esc) };
        match b {
            b'[' => self.csi(),
            b'O' => Ok(match self.byte(ESC_TIMEOUT_MS)? {
                Some(b'A') => Key::Up,
                Some(b'B') => Key::Down,
                Some(b'C') => Key::Right,
                Some(b'D') => Key::Left,
                Some(b'H') => Key::Home,
                Some(b'F') => Key::End,
                _ => Key::Unknown,
            }),
            b'\r' | b'\n' => Ok(Key::AltEnter),
            0x7f | 0x08 => Ok(Key::AltBackspace),
            0x1b => Ok(Key::Esc),
            b => Ok(Key::Alt(self.utf8(b)?)),
        }
    }

    fn csi(&mut self) -> io::Result<Key> {
        let mut params = String::new();
        let fin = loop {
            match self.byte(ESC_TIMEOUT_MS)? {
                None => return Ok(Key::Unknown),
                Some(b) if (0x40..=0x7e).contains(&b) => break b,
                Some(b) => params.push(b as char),
            }
        };
        let mods: u32 = params.split(';').nth(1).and_then(|m| m.parse().ok()).unwrap_or(1);
        // xterm modifier codes: 3 = Alt, 5 = Ctrl.
        let ctrl_or_alt = mods == 5 || mods == 3;
        Ok(match (fin, params.split(';').next().unwrap_or("")) {
            (b'A', _) => Key::Up,
            (b'B', _) => Key::Down,
            (b'C', _) if ctrl_or_alt => Key::CtrlRight,
            (b'D', _) if ctrl_or_alt => Key::CtrlLeft,
            (b'C', _) => Key::Right,
            (b'D', _) => Key::Left,
            (b'H', _) => Key::Home,
            (b'F', _) => Key::End,
            (b'Z', _) => Key::BackTab,
            (b'~', "1") | (b'~', "7") => Key::Home,
            (b'~', "4") | (b'~', "8") => Key::End,
            (b'~', "2") => Key::Insert,
            (b'~', "3") => Key::Delete,
            (b'~', "5") => Key::PageUp,
            (b'~', "6") => Key::PageDown,
            (b'~', "200") => Key::Paste(self.paste()?),
            _ => Key::Unknown,
        })
    }

    fn paste(&mut self) -> io::Result<String> {
        const END: &[u8] = b"\x1b[201~";
        let mut data = Vec::new();
        loop {
            match self.byte(1000)? {
                None => break,
                Some(b) => {
                    data.push(b);
                    if data.ends_with(END) {
                        data.truncate(data.len() - END.len());
                        break;
                    }
                }
            }
        }
        // Terminals send newlines in pastes as carriage returns.
        let text = String::from_utf8_lossy(&data).replace("\r\n", "\n").replace('\r', "\n");
        Ok(text)
    }
}
