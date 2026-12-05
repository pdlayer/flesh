//! Command history shared live between all running shells.
//!
//! Default storage is flesh's own append-only binary log, because the
//! metadata that makes suggestions good (directory, exit status, time)
//! does not fit a plain one-line-per-command file, and a database engine
//! would weigh down a binary that may also serve as /bin/sh. With
//! `HISTFILE` set, a plain text file is used instead, readable by other
//! tools.
//!
//! Log layout (little-endian):
//!
//! ```text
//! header:  "FLESHHI" 0x01
//! record:  u32 payload length, u32 CRC-32 of payload, payload
//! payload: i64 unix time, u32 duration ms, i32 exit status, u32 session,
//!          u32 length + directory bytes, u32 length + command bytes
//! ```
//!
//! Every shell appends whole records under an exclusive `flock` and reads
//! what others appended since its last look, so commands typed in one
//! terminal show up in all others at their next prompt.
//!
//! The lock lives on a separate `history.lock` file, never on the log:
//! compaction replaces the log with `rename`, and a lock held on the old
//! file would not stop a writer that opened it a moment earlier from
//! appending to the replaced, unlinked copy, losing its command. With the
//! lock elsewhere, a writer opens the log by name only after it holds the
//! lock, so it always appends to the current file.

mod crc;

use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::os::unix::io::AsRawFd;
use std::path::{Path, PathBuf};

const MAGIC: &[u8; 8] = b"FLESHHI\x01";
/// A record longer than this can only be corruption.
const MAX_RECORD: usize = 1 << 20;
/// Logs above this size are rewritten without duplicates on startup.
const COMPACT_AT: u64 = 4 << 20;
/// Distinct commands kept by compaction.
const KEEP: usize = 20_000;
/// Records held in memory for ranking suggestions.
const MEMORY_LIMIT: usize = 100_000;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    pub command: String,
    pub time: i64,
    pub duration_ms: u32,
    pub status: i32,
    pub session: u32,
    pub cwd: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Format {
    Binary,
    /// One command per line, as in other shells' history files.
    Text,
}

#[derive(Clone)]
pub struct History {
    path: PathBuf,
    format: Format,
    /// Every record read, oldest first, for ranking.
    entries: Vec<Entry>,
    /// Distinct commands, oldest first, latest use deciding the order;
    /// what Up/Down and Ctrl+R walk through.
    commands: Vec<String>,
    offset: u64,
    inode: u64,
}

impl History {
    /// The default log location: $XDG_DATA_HOME/flesh/history.
    pub fn default_path() -> Option<PathBuf> {
        let base = match std::env::var("XDG_DATA_HOME") {
            Ok(d) if d.starts_with('/') => PathBuf::from(d),
            _ => PathBuf::from(std::env::var("HOME").ok()?).join(".local/share"),
        };
        Some(base.join("flesh").join("history"))
    }

    pub fn open(path: &Path, format: Format) -> std::io::Result<History> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let mut h = History { path: path.to_path_buf(), format, entries: Vec::new(), commands: Vec::new(), offset: 0, inode: 0 };
        // Create it private: history often contains things like hostnames
        // and paths that are nobody else's business.
        OpenOptions::new().create(true).append(true).mode(0o600).open(path)?;
        if format == Format::Binary && std::fs::metadata(path)?.len() > COMPACT_AT {
            let _ = h.compact(false);
        }
        h.sync();
        Ok(h)
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn commands(&self) -> &[String] {
        &self.commands
    }

    pub fn entries(&self) -> &[Entry] {
        &self.entries
    }

    /// Picks up commands other shells added since the last call.
    pub fn sync(&mut self) {
        let Ok(mut f) = File::open(&self.path) else { return };
        let Ok(meta) = f.metadata() else { return };
        // A different inode or a shorter file means another shell
        // compacted the log: start over from the beginning.
        if meta.ino() != self.inode || meta.len() < self.offset {
            self.inode = meta.ino();
            self.offset = 0;
            self.entries.clear();
            self.commands.clear();
        }
        if meta.len() == self.offset {
            return;
        }
        if f.seek(SeekFrom::Start(self.offset)).is_err() {
            return;
        }
        let mut data = Vec::new();
        if f.read_to_end(&mut data).is_err() {
            return;
        }
        let (entries, used) = match self.format {
            Format::Binary => decode(&data, self.offset == 0),
            Format::Text => decode_text(&data),
        };
        self.offset += used as u64;
        for e in entries {
            self.remember(e);
        }
    }

    fn remember(&mut self, e: Entry) {
        if let Some(i) = self.commands.iter().rposition(|c| *c == e.command) {
            self.commands.remove(i);
        }
        self.commands.push(e.command.clone());
        self.entries.push(e);
        if self.entries.len() > MEMORY_LIMIT {
            self.entries.drain(..MEMORY_LIMIT / 10);
        }
    }

    /// Appends a command to the shared file and to this session.
    pub fn add(&mut self, entry: Entry) -> std::io::Result<()> {
        if entry.command.trim().is_empty() {
            return Ok(());
        }
        let _lock = self.lock()?;
        let mut f = OpenOptions::new().append(true).open(&self.path)?;
        // Read what others wrote first, so our offset can simply move past
        // our own record afterwards.
        self.sync();
        let meta = f.metadata()?;
        let len = meta.len();
        let bytes = match self.format {
            Format::Binary => {
                let mut b = Vec::new();
                if len == 0 {
                    b.extend_from_slice(MAGIC);
                }
                b.extend_from_slice(&encode(&entry));
                b
            }
            Format::Text => format!("{}\n", entry.command).into_bytes(),
        };
        f.write_all(&bytes)?;
        if self.inode == meta.ino() && self.offset == len {
            self.offset += bytes.len() as u64;
            if self.format == Format::Text {
                for line in entry.command.lines() {
                    self.remember(Entry { command: line.to_string(), ..entry.clone() });
                }
            } else {
                self.remember(entry);
            }
        }
        Ok(())
    }

    /// Forgets this session's view (`history -c`); the file stays.
    pub fn clear_view(&mut self) {
        self.entries.clear();
        self.commands.clear();
    }

    /// The lock that serialises writers and compaction (see the module
    /// documentation for why it is not the log itself). A plain text
    /// HISTFILE is never replaced, so it can lock itself and no extra file
    /// appears next to it.
    fn lock(&self) -> std::io::Result<Lock> {
        let path = match self.format {
            Format::Binary => {
                let mut p = self.path.clone().into_os_string();
                p.push(".lock");
                PathBuf::from(p)
            }
            Format::Text => self.path.clone(),
        };
        let f = OpenOptions::new().create(true).append(true).mode(0o600).open(path)?;
        Ok(Lock::new(f))
    }

    /// Rewrites the log keeping only the latest use of each command.
    /// Unless forced, it is skipped when another shell compacted the log
    /// while this one waited for the lock.
    fn compact(&mut self, force: bool) -> std::io::Result<()> {
        let _lock = self.lock()?;
        let data = std::fs::read(&self.path)?;
        if !force && (data.len() as u64) <= COMPACT_AT {
            return Ok(());
        }
        let (entries, _) = decode(&data, true);
        let mut last: HashMap<&str, usize> = HashMap::new();
        for (i, e) in entries.iter().enumerate() {
            last.insert(&e.command, i);
        }
        let mut keep: Vec<usize> = last.into_values().collect();
        keep.sort_unstable();
        let start = keep.len().saturating_sub(KEEP);
        let mut out = MAGIC.to_vec();
        for &i in &keep[start..] {
            out.extend_from_slice(&encode(&entries[i]));
        }
        let mut tmp = self.path.clone().into_os_string();
        tmp.push(format!(".tmp.{}", std::process::id()));
        let tmp = PathBuf::from(tmp);
        {
            let mut t = OpenOptions::new().create(true).write(true).truncate(true).mode(0o600).open(&tmp)?;
            t.write_all(&out)?;
            t.sync_all()?;
        }
        // rename is atomic: other shells see either the old or the new log.
        std::fs::rename(&tmp, &self.path)?;
        // Make the rename itself survive a crash, or the old log could
        // come back after a reboot.
        if let Some(dir) = self.path.parent() {
            if let Ok(d) = File::open(dir) {
                let _ = d.sync_all();
            }
        }
        Ok(())
    }

    /// The best completion for what the user is typing, from commands that
    /// start with it. Prefers commands used in the same directory, that
    /// succeeded, that were used often and recently.
    pub fn suggest(&self, prefix: &str, cwd: &str) -> Option<String> {
        if prefix.is_empty() || prefix.contains('\n') {
            return None;
        }
        let mut scores: HashMap<&str, (i64, usize)> = HashMap::new();
        let mut seen = 0usize;
        for e in self.entries.iter().rev() {
            if !e.command.starts_with(prefix) || e.command.len() == prefix.len() || e.command.contains('\n') {
                continue;
            }
            seen += 1;
            if seen > 500 {
                break;
            }
            let mut s = 0i64;
            if !e.cwd.is_empty() && e.cwd == cwd {
                s += 4;
            }
            if e.status == 0 {
                s += 2;
            } else if e.status != 130 {
                s -= 4;
            }
            let slot = scores.entry(e.command.as_str()).or_insert((0, seen));
            slot.0 += s + 1;
        }
        // Recency breaks ties: `seen` is lower for more recent commands.
        // Pick the highest-ranked candidate whose relative `cd` / `./` paths
        // actually exist in `cwd`.
        let mut ranked: Vec<(&str, i64, usize)> = scores
            .into_iter()
            .map(|(c, (score, first_seen))| (c, score - (first_seen as i64) / 25, first_seen))
            .collect();
        ranked.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.2.cmp(&b.2)));
        ranked
            .into_iter()
            .find(|(c, _, _)| fits_cwd(c, cwd))
            .map(|(c, _, _)| c.to_string())
    }
}

/// Returns `false` when `cmd` starts with a literal relative `./<exe>`,
/// `../<exe>` or `cd <dir>` that does not exist in `cwd`. Arguments are not
/// checked (they may be output paths like `-o ./app` or `cp a ./b`), and
/// chained `cd dir && ./run` checks `./run` inside `dir`.
fn fits_cwd(cmd: &str, cwd: &str) -> bool {
    if cwd.is_empty() {
        return true;
    }
    let mut cur_dir = PathBuf::from(cwd);
    if !cur_dir.is_dir() {
        return true;
    }
    let mut rest = cmd;
    loop {
        let (words, next) = next_command_words(rest);
        let mut i = 0;
        while i < words.len() && is_assignment_word(&words[i]) {
            i += 1;
        }
        let Some(first) = words.get(i) else { return true };
        if (first.starts_with("./") || first.starts_with("../")) && is_literal_path(first) {
            return cur_dir.join(first).exists();
        }
        if first == "cd" || first == "pushd" {
            let mut j = i + 1;
            while let Some(w) = words.get(j) {
                if w == "--" {
                    j += 1;
                    break;
                }
                if w == "-L" || w == "-P" {
                    j += 1;
                    continue;
                }
                break;
            }
            if let Some(target) = words.get(j) {
                if !target.is_empty()
                    && target != "-"
                    && !target.starts_with('/')
                    && !target.starts_with('~')
                    && is_literal_path(target)
                {
                    let next_dir = cur_dir.join(target);
                    if !next_dir.is_dir() {
                        return false;
                    }
                    // Follow `cd dir && ./run` into `dir`.
                    if let Some(tail) = next {
                        cur_dir = next_dir;
                        rest = tail;
                        continue;
                    }
                }
            }
            return true;
        }
        // Any other first command (e.g. `mkdir x && cd x`) may create what
        // follows, so stop checking here.
        return true;
    }
}

fn is_literal_path(s: &str) -> bool {
    !s.chars().any(|c| matches!(c, '$' | '`' | '*' | '?' | '[' | '{'))
}

fn is_assignment_word(w: &str) -> bool {
    let Some((name, _)) = w.split_once('=') else { return false };
    !name.is_empty()
        && name.chars().next().is_some_and(|c| c == '_' || c.is_ascii_alphabetic())
        && name.chars().all(|c| c == '_' || c.is_ascii_alphanumeric())
}

/// Splits the next simple command in `cmd` into unquoted words, stopping at
/// shell control operators. When stopped at `&&` or `;`, returns the slice
/// after the operator so `cd dir && ./run` can be followed.
fn next_command_words(cmd: &str) -> (Vec<String>, Option<&str>) {
    let mut words = Vec::new();
    let mut cur = String::new();
    let mut in_word = false;
    let mut chars = cmd.char_indices().peekable();
    let mut next = None;
    while let Some((idx, c)) = chars.next() {
        match c {
            ' ' | '\t' => {
                if in_word {
                    words.push(std::mem::take(&mut cur));
                    in_word = false;
                }
            }
            ';' => {
                next = Some(&cmd[idx + 1..]);
                break;
            }
            '&' => {
                if chars.peek().is_some_and(|&(_, n)| n == '&') {
                    next = Some(&cmd[idx + 2..]);
                }
                break;
            }
            '|' | '<' | '>' => break,
            '\\' => {
                in_word = true;
                if let Some((_, n)) = chars.next() {
                    cur.push(n);
                }
            }
            '\'' => {
                in_word = true;
                for (_, n) in chars.by_ref() {
                    if n == '\'' {
                        break;
                    }
                    cur.push(n);
                }
            }
            '"' => {
                in_word = true;
                while let Some((_, n)) = chars.next() {
                    if n == '"' {
                        break;
                    }
                    if n == '\\' {
                        if let Some((_, esc)) = chars.next() {
                            cur.push(esc);
                        }
                    } else {
                        cur.push(n);
                    }
                }
            }
            _ => {
                in_word = true;
                cur.push(c);
            }
        }
    }
    if in_word {
        words.push(cur);
    }
    (words, next)
}

/// An exclusive flock, released (with the file) on drop.
struct Lock(File);

impl Lock {
    fn new(f: File) -> Lock {
        loop {
            let r = unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX) };
            if r == 0 || std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
                break;
            }
        }
        Lock(f)
    }
}

impl Drop for Lock {
    fn drop(&mut self) {
        unsafe { libc::flock(self.0.as_raw_fd(), libc::LOCK_UN) };
    }
}

fn put_bytes(out: &mut Vec<u8>, b: &[u8]) {
    out.extend_from_slice(&(b.len() as u32).to_le_bytes());
    out.extend_from_slice(b);
}

fn encode(e: &Entry) -> Vec<u8> {
    let mut p = Vec::with_capacity(32 + e.cwd.len() + e.command.len());
    p.extend_from_slice(&e.time.to_le_bytes());
    p.extend_from_slice(&e.duration_ms.to_le_bytes());
    p.extend_from_slice(&e.status.to_le_bytes());
    p.extend_from_slice(&e.session.to_le_bytes());
    put_bytes(&mut p, e.cwd.as_bytes());
    put_bytes(&mut p, e.command.as_bytes());
    let mut out = Vec::with_capacity(8 + p.len());
    out.extend_from_slice(&(p.len() as u32).to_le_bytes());
    out.extend_from_slice(&crc::crc32(&p).to_le_bytes());
    out.extend_from_slice(&p);
    out
}

struct Cursor<'a> {
    d: &'a [u8],
    pos: usize,
}

impl Cursor<'_> {
    fn take(&mut self, n: usize) -> Option<&[u8]> {
        let s = self.d.get(self.pos..self.pos + n)?;
        self.pos += n;
        Some(s)
    }
    fn u32(&mut self) -> Option<u32> {
        Some(u32::from_le_bytes(self.take(4)?.try_into().ok()?))
    }
    fn i32(&mut self) -> Option<i32> {
        Some(i32::from_le_bytes(self.take(4)?.try_into().ok()?))
    }
    fn i64(&mut self) -> Option<i64> {
        Some(i64::from_le_bytes(self.take(8)?.try_into().ok()?))
    }
    fn string(&mut self) -> Option<String> {
        let n = self.u32()? as usize;
        Some(String::from_utf8_lossy(self.take(n)?).into_owned())
    }
}

fn decode_payload(p: &[u8]) -> Option<Entry> {
    let mut c = Cursor { d: p, pos: 0 };
    Some(Entry {
        time: c.i64()?,
        duration_ms: c.u32()?,
        status: c.i32()?,
        session: c.u32()?,
        cwd: c.string()?,
        command: c.string()?,
    })
}

/// What a scan of the log found at each position, for reading and for
/// `flesh --dump-history`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Item {
    Record { offset: u64, entry: Entry },
    /// Checksum mismatch: the record was damaged and is skipped.
    BadChecksum { offset: u64, len: usize },
    /// Checksum fine but the fields inside do not parse.
    BadPayload { offset: u64, len: usize },
    /// A length no record can have; the rest of the file is unreadable.
    Corrupt { offset: u64, remaining: usize },
    /// The last record is incomplete, usually because a shell is writing it
    /// right now.
    Partial { offset: u64, have: usize, need: usize },
    /// The file does not start with the flesh header.
    NotHistory,
}

/// Walks the records in `data`, which starts at file offset `base`.
/// Returns what it found and how many bytes are complete records.
pub fn scan(data: &[u8], base: u64) -> (Vec<Item>, usize) {
    let mut pos = 0;
    let mut out = Vec::new();
    if base == 0 {
        if data.len() < MAGIC.len() {
            return (out, 0);
        }
        if &data[..MAGIC.len()] != MAGIC {
            // Not our format: report it rather than misread it.
            out.push(Item::NotHistory);
            return (out, data.len());
        }
        pos = MAGIC.len();
    }
    while pos + 8 <= data.len() {
        let offset = base + pos as u64;
        let len = u32::from_le_bytes(data[pos..pos + 4].try_into().unwrap()) as usize;
        let crc = u32::from_le_bytes(data[pos + 4..pos + 8].try_into().unwrap());
        if len > MAX_RECORD {
            out.push(Item::Corrupt { offset, remaining: data.len() - pos });
            return (out, data.len());
        }
        if pos + 8 + len > data.len() {
            out.push(Item::Partial { offset, have: data.len() - pos, need: 8 + len });
            return (out, pos);
        }
        let payload = &data[pos + 8..pos + 8 + len];
        out.push(if crc::crc32(payload) != crc {
            Item::BadChecksum { offset, len }
        } else {
            match decode_payload(payload) {
                Some(entry) => Item::Record { offset, entry },
                None => Item::BadPayload { offset, len },
            }
        });
        pos += 8 + len;
    }
    if pos < data.len() {
        out.push(Item::Partial { offset: base + pos as u64, have: data.len() - pos, need: 8 });
    }
    (out, pos)
}

/// Decodes complete records; returns them and how many bytes they used.
/// A record still being written by another shell is left for next time.
fn decode(data: &[u8], at_start: bool) -> (Vec<Entry>, usize) {
    let (items, used) = scan(data, if at_start { 0 } else { 1 });
    let entries = items
        .into_iter()
        .filter_map(|i| match i {
            Item::Record { entry, .. } => Some(entry),
            _ => None,
        })
        .collect();
    (entries, used)
}

fn decode_text(data: &[u8]) -> (Vec<Entry>, usize) {
    let Some(end) = data.iter().rposition(|&b| b == b'\n') else { return (Vec::new(), 0) };
    let text = String::from_utf8_lossy(&data[..end]);
    let entries = text
        .split('\n')
        .filter(|l| !l.trim().is_empty())
        .map(|l| Entry { command: l.to_string(), time: 0, duration_ms: 0, status: 0, session: 0, cwd: String::new() })
        .collect();
    (entries, end + 1)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(cmd: &str, cwd: &str, status: i32) -> Entry {
        Entry { command: cmd.into(), time: 1, duration_ms: 2, status, session: 3, cwd: cwd.into() }
    }

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("flesh-hist-{}-{}", name, std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        d.join("history")
    }

    #[test]
    fn round_trip_and_live_sharing() {
        let p = tmp("share");
        let mut a = History::open(&p, Format::Binary).unwrap();
        let mut b = History::open(&p, Format::Binary).unwrap();
        a.add(entry("ls -l", "/tmp", 0)).unwrap();
        b.add(entry("make", "/src", 2)).unwrap();
        a.add(entry("ls -l", "/", 0)).unwrap();
        b.sync();
        a.sync();
        assert_eq!(a.commands(), ["make", "ls -l"]);
        assert_eq!(b.commands(), ["make", "ls -l"]);
        assert_eq!(b.entries()[1], entry("make", "/src", 2));
        let c = History::open(&p, Format::Binary).unwrap();
        assert_eq!(c.entries().len(), 3);
    }

    #[test]
    fn torn_and_corrupt_records() {
        let mut data = MAGIC.to_vec();
        data.extend(encode(&entry("good", "/", 0)));
        let mut bad = encode(&entry("bad", "/", 0));
        let last = bad.len() - 1;
        bad[last] ^= 0xff;
        data.extend(bad);
        let tail = encode(&entry("later", "/", 0));
        let full = data.len() + tail.len();
        data.extend(&tail[..tail.len() - 3]);
        let (entries, used) = decode(&data, true);
        assert_eq!(entries.iter().map(|e| e.command.as_str()).collect::<Vec<_>>(), ["good"]);
        assert_eq!(used, full - tail.len());
        let (items, _) = scan(&data, 0);
        assert!(matches!(items[1], Item::BadChecksum { .. }));
        assert!(matches!(items[2], Item::Partial { .. }));
        let (items, _) = scan(b"not a history file", 0);
        assert_eq!(items, [Item::NotHistory]);
    }

    #[test]
    fn suggestions_prefer_context() {
        let p = tmp("suggest");
        let mut h = History::open(&p, Format::Binary).unwrap();
        h.add(entry("git push --force", "/a", 1)).unwrap();
        h.add(entry("git pull", "/b", 0)).unwrap();
        h.add(entry("git push", "/a", 0)).unwrap();
        assert_eq!(h.suggest("git pu", "/a").as_deref(), Some("git push"));
        assert_eq!(h.suggest("git pul", "/a").as_deref(), Some("git pull"));
        assert_eq!(h.suggest("git push", "/a").as_deref(), Some("git push --force"));
        assert_eq!(h.suggest("zzz", "/a"), None);
    }

    #[test]
    fn suggestions_filter_missing_relative_paths() {
        let p = tmp("suggest_cwd");
        let dir = std::env::temp_dir().join(format!("flesh-suggest-dir-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("real_sub")).unwrap();
        std::fs::write(dir.join("run.sh"), "#!/bin/sh\n").unwrap();
        let cwd = dir.to_string_lossy().into_owned();

        let mut h = History::open(&p, Format::Binary).unwrap();
        h.add(entry("cd real_sub", &cwd, 0)).unwrap();
        h.add(entry("cd missing_sub", "/somewhere/else", 0)).unwrap();
        h.add(entry("cd missing_sub", "/somewhere/else", 0)).unwrap();
        h.add(entry("./run.sh", &cwd, 0)).unwrap();
        h.add(entry("./cbuild pkg foo", "/somewhere/else", 0)).unwrap();
        h.add(entry("./cbuild pkg foo", "/somewhere/else", 0)).unwrap();

        // Missing relative `cd` and `./` are filtered out in favor of ones that exist in `cwd`.
        assert_eq!(h.suggest("cd ", &cwd).as_deref(), Some("cd real_sub"));
        assert_eq!(h.suggest("cd miss", &cwd), None);
        assert_eq!(h.suggest("./", &cwd).as_deref(), Some("./run.sh"));
        assert_eq!(h.suggest("./cb", &cwd), None);

        // Output `./` arguments and `mkdir x && cd x` must NOT be dropped.
        h.add(entry("cc main.c -o ./app", &cwd, 0)).unwrap();
        h.add(entry("cp config ./config.bak", &cwd, 0)).unwrap();
        h.add(entry("git clone https://example.com ./dir", &cwd, 0)).unwrap();
        h.add(entry("mkdir newdir && cd newdir", &cwd, 0)).unwrap();
        assert_eq!(h.suggest("cc ", &cwd).as_deref(), Some("cc main.c -o ./app"));
        assert_eq!(h.suggest("cp ", &cwd).as_deref(), Some("cp config ./config.bak"));
        assert_eq!(h.suggest("git cl", &cwd).as_deref(), Some("git clone https://example.com ./dir"));
        assert_eq!(h.suggest("mkdir ", &cwd).as_deref(), Some("mkdir newdir && cd newdir"));

        // `cd real_sub && ./inner` checks `./inner` inside `real_sub`, not `cwd`.
        std::fs::write(dir.join("real_sub/inner"), "#!/bin/sh\n").unwrap();
        h.add(entry("cd real_sub && ./inner", &cwd, 0)).unwrap();
        h.add(entry("cd real_sub && ./missing", &cwd, 0)).unwrap();
        assert_eq!(h.suggest("cd real_sub && ./in", &cwd).as_deref(), Some("cd real_sub && ./inner"));
        assert_eq!(h.suggest("cd real_sub && ./mi", &cwd), None);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn compaction_keeps_latest() {
        let p = tmp("compact");
        let mut h = History::open(&p, Format::Binary).unwrap();
        for i in 0..5 {
            h.add(entry("same", "/", i)).unwrap();
        }
        h.add(entry("other", "/", 0)).unwrap();
        h.compact(true).unwrap();
        h.sync();
        assert_eq!(h.entries().len(), 2);
        assert_eq!(h.commands(), ["same", "other"]);
    }

    #[test]
    fn text_format() {
        let p = tmp("text");
        let mut a = History::open(&p, Format::Text).unwrap();
        a.add(entry("echo one", "", 0)).unwrap();
        let mut b = History::open(&p, Format::Text).unwrap();
        b.add(entry("echo two", "", 0)).unwrap();
        a.sync();
        assert_eq!(a.commands(), ["echo one", "echo two"]);
        assert_eq!(std::fs::read_to_string(&p).unwrap(), "echo one\necho two\n");
    }
    #[test]
    fn compaction_never_loses_concurrent_appends() {
        let p = tmp("race");
        History::open(&p, Format::Binary).unwrap();
        let writers: Vec<_> = (0..3)
            .map(|w| {
                let p = p.clone();
                std::thread::spawn(move || {
                    let mut h = History::open(&p, Format::Binary).unwrap();
                    for i in 0..200 {
                        h.add(entry(&format!("w{}-{}", w, i), "/", 0)).unwrap();
                    }
                })
            })
            .collect();
        let compactor = {
            let p = p.clone();
            std::thread::spawn(move || {
                let mut h = History::open(&p, Format::Binary).unwrap();
                for _ in 0..100 {
                    h.compact(true).unwrap();
                }
            })
        };
        for w in writers {
            w.join().unwrap();
        }
        compactor.join().unwrap();
        let h = History::open(&p, Format::Binary).unwrap();
        assert_eq!(h.commands().len(), 600, "commands were lost");
    }
}
