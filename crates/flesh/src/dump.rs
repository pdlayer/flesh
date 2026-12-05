//! `flesh --dump-history [file]`: prints the binary history log record by
//! record, with offsets and damage reports, for debugging and for anyone
//! who wants to see exactly what was stored about them.

use flesh_history::{scan, History, Item};

pub fn dump_history(path: Option<&str>) -> i32 {
    let path = match path.map(std::path::PathBuf::from).or_else(History::default_path) {
        Some(p) => p,
        None => {
            eprintln!("flesh: --dump-history: no file given and HOME is not set");
            return 2;
        }
    };
    let data = match std::fs::read(&path) {
        Ok(d) => d,
        Err(e) => {
            eprintln!("flesh: {}: {}", path.display(), e);
            return 1;
        }
    };
    let (items, _) = scan(&data, 0);
    let mut out = String::new();
    out.push_str(&format!("# {} ({} bytes)\n", path.display(), data.len()));
    out.push_str("# offset\ttime\tduration\tstatus\tsession\tcwd\tcommand\n");
    let (mut good, mut bad) = (0, 0);
    for item in &items {
        match item {
            Item::Record { offset, entry: e } => {
                good += 1;
                out.push_str(&format!(
                    "{}\t{}\t{}.{:03}s\t{}\t{}\t{}\t{}\n",
                    offset,
                    format_time(e.time),
                    e.duration_ms / 1000,
                    e.duration_ms % 1000,
                    e.status,
                    e.session,
                    escape(&e.cwd),
                    escape(&e.command)
                ));
            }
            Item::BadChecksum { offset, len } => {
                bad += 1;
                out.push_str(&format!("{}\t! checksum mismatch, {} bytes skipped\n", offset, len));
            }
            Item::BadPayload { offset, len } => {
                bad += 1;
                out.push_str(&format!("{}\t! unreadable fields, {} bytes skipped\n", offset, len));
            }
            Item::Corrupt { offset, remaining } => {
                bad += 1;
                out.push_str(&format!("{}\t! impossible record length, last {} bytes unreadable\n", offset, remaining));
            }
            Item::Partial { offset, have, need } => {
                out.push_str(&format!("{}\t! incomplete record ({} of {} bytes), probably still being written\n", offset, have, need));
            }
            Item::NotHistory => {
                println!("{}: not a flesh history log (wrong header)", path.display());
                return 1;
            }
        }
    }
    out.push_str(&format!("# {} records, {} damaged\n", good, bad));
    print!("{}", out);
    if bad > 0 {
        1
    } else {
        0
    }
}

/// Tabs and newlines would break the columns.
fn escape(s: &str) -> String {
    s.replace('\\', "\\\\").replace('\t', "\\t").replace('\n', "\\n")
}

fn format_time(t: i64) -> String {
    unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        // The type is named through inference: libc deprecates naming time_t
        // on musl while its width changes.
        let tt = t as _;
        libc::localtime_r(&tt, &mut tm);
        format!(
            "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
            tm.tm_year + 1900,
            tm.tm_mon + 1,
            tm.tm_mday,
            tm.tm_hour,
            tm.tm_min,
            tm.tm_sec
        )
    }
}
