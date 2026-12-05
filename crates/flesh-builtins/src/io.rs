use flesh_exec::{bytes, parse_number, sys, Shell};

use crate::usage;

/// Interprets backslash escapes. Returns false when `\c` asked to stop
/// all further output.
fn unescape_into(s: &str, out: &mut String, octal_needs_zero: bool) -> bool {
    let c: Vec<char> = s.chars().collect();
    let mut raw: Vec<u8> = Vec::new();
    let mut i = 0;
    let mut stop = false;
    let push_char = |raw: &mut Vec<u8>, ch: char| {
        if let Some(b) = bytes::raw_byte(ch) {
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
        i += 1;
        match c[i] {
            'a' => raw.push(0x07),
            'b' => raw.push(0x08),
            'c' => {
                stop = true;
                break;
            }
            'e' => raw.push(0x1b),
            'f' => raw.push(0x0c),
            'n' => raw.push(b'\n'),
            'r' => raw.push(b'\r'),
            't' => raw.push(b'\t'),
            'v' => raw.push(0x0b),
            '\\' => raw.push(b'\\'),
            d if d.is_digit(8) && (!octal_needs_zero || d == '0') => {
                // echo uses \0nnn, printf formats use \nnn.
                let start = if octal_needs_zero { i + 1 } else { i };
                let mut v = 0u32;
                let mut j = start;
                while j < c.len() && j < start + 3 && c[j].is_digit(8) {
                    v = v * 8 + c[j].to_digit(8).unwrap();
                    j += 1;
                }
                raw.push((v & 0xff) as u8);
                i = j;
                continue;
            }
            other => {
                raw.push(b'\\');
                push_char(&mut raw, other);
            }
        }
        i += 1;
    }
    out.push_str(&bytes::decode(&raw));
    !stop
}

/// XSI echo, like dash: escapes are always interpreted and only `-n` is an
/// option. Scripts written for /bin/sh on Debian-like systems rely on it.
pub fn echo(sh: &mut Shell, args: &[String]) -> i32 {
    let mut args = &args[1..];
    let mut newline = true;
    if args.first().map(String::as_str) == Some("-n") {
        newline = false;
        args = &args[1..];
    }
    let mut out = String::new();
    for (i, a) in args.iter().enumerate() {
        if i > 0 {
            out.push(' ');
        }
        if !unescape_into(a, &mut out, true) {
            sh.out(&out);
            return 0;
        }
    }
    if newline {
        out.push('\n');
    }
    if sh.out(&out) {
        0
    } else {
        1
    }
}

/// `printf [-v name] format [arguments]`; with -v (bash) the output is
/// assigned to the variable instead of printed.
pub fn printf(sh: &mut Shell, args: &[String]) -> i32 {
    if args.get(1).map(String::as_str) == Some("-v") {
        let Some(name) = args.get(2).cloned() else {
            return usage(sh, "printf", "-v: option requires an argument");
        };
        let mut rest = vec![args[0].clone()];
        rest.extend(args[3..].iter().cloned());
        let mut out = String::new();
        let st = printf_into(sh, &rest, &mut out);
        let r = if let Some((base, idx)) = name.strip_suffix(']').and_then(|n| n.split_once('[')) {
            sh.set_array(base, vec![(Some(idx.to_string()), out)], true)
        } else {
            sh.set_var(&name, &out)
        };
        if let Err(e) = r {
            sh.error(&format!("printf: {}", e.0));
            return 1;
        }
        return st;
    }
    let mut out = String::new();
    let st = printf_into(sh, args, &mut out);
    sh.out(&out);
    st
}

fn printf_into(sh: &mut Shell, args: &[String], result: &mut String) -> i32 {
    let start = if args.get(1).map(String::as_str) == Some("--") { 2 } else { 1 };
    let Some(fmt) = args.get(start) else {
        return usage(sh, "printf", "usage: printf format [arguments]");
    };
    let fmt: Vec<char> = fmt.chars().collect();
    let mut rest = &args[start + 1..];
    let mut out = std::mem::take(result);
    let mut st = 0;
    loop {
        let consumed_before = rest.len();
        let mut i = 0;
        while i < fmt.len() {
            let ch = fmt[i];
            if ch == '\\' {
                let mut j = i + 1;
                // Escape length: one char, or up to three octal digits.
                if j < fmt.len() && fmt[j].is_digit(8) {
                    while j < fmt.len() && j < i + 4 && fmt[j].is_digit(8) {
                        j += 1;
                    }
                } else {
                    j = (j + 1).min(fmt.len());
                }
                let esc: String = fmt[i..j].iter().collect();
                if !unescape_into(&esc, &mut out, false) {
                    *result = out;
                    return st;
                }
                i = j;
                continue;
            }
            if ch != '%' {
                out.push(ch);
                i += 1;
                continue;
            }
            i += 1;
            if fmt.get(i) == Some(&'%') {
                out.push('%');
                i += 1;
                continue;
            }
            let mut spec = String::from("%");
            while i < fmt.len() && "-+ #0".contains(fmt[i]) {
                spec.push(fmt[i]);
                i += 1;
            }
            let take_num = |i: &mut usize, spec: &mut String, rest: &mut &[String]| {
                if fmt.get(*i) == Some(&'*') {
                    let v = rest.first().and_then(|a| parse_number(a)).unwrap_or(0);
                    *rest = rest.get(1..).unwrap_or(&[]);
                    spec.push_str(&v.to_string());
                    *i += 1;
                } else {
                    while *i < fmt.len() && fmt[*i].is_ascii_digit() {
                        spec.push(fmt[*i]);
                        *i += 1;
                    }
                }
            };
            take_num(&mut i, &mut spec, &mut rest);
            if fmt.get(i) == Some(&'.') {
                spec.push('.');
                i += 1;
                take_num(&mut i, &mut spec, &mut rest);
            }
            let Some(&conv) = fmt.get(i) else {
                out.push_str(&spec);
                break;
            };
            i += 1;
            let arg = rest.first().cloned();
            if arg.is_some() {
                rest = &rest[1..];
            }
            let arg_s = arg.clone().unwrap_or_default();
            match conv {
                's' => out.push_str(&pad(&spec, &arg_s)),
                'b' => {
                    let mut tmp = String::new();
                    let go_on = unescape_into(&arg_s, &mut tmp, true);
                    out.push_str(&pad(&spec, &tmp));
                    if !go_on {
                        *result = out;
                        return st;
                    }
                }
                'c' => {
                    let ch = arg_s.chars().next().unwrap_or('\0');
                    out.push_str(&pad(&spec, &ch.to_string()));
                }
                'd' | 'i' | 'u' | 'o' | 'x' | 'X' => {
                    let v = if arg_s.is_empty() {
                        0
                    } else if let Some(q) = arg_s.strip_prefix('\'').or_else(|| arg_s.strip_prefix('"')) {
                        // POSIX: a leading quote means "the character's code".
                        q.chars().next().map(|c| c as i64).unwrap_or(0)
                    } else {
                        match parse_number(&arg_s) {
                            Some(v) => v,
                            None => {
                                sh.error(&format!("printf: {}: invalid number", arg_s));
                                st = 1;
                                0
                            }
                        }
                    };
                    out.push_str(&format_int(&spec, conv, v));
                }
                other => {
                    sh.error(&format!("printf: %{}: invalid directive", other));
                    return 1;
                }
            }
        }
        // The format is reused while arguments remain, but only if it
        // consumed any; otherwise this would loop forever.
        if rest.is_empty() || rest.len() == consumed_before {
            break;
        }
    }
    *result = out;
    st
}

struct Spec {
    left: bool,
    zero: bool,
    plus: bool,
    space: bool,
    alt: bool,
    width: usize,
    precision: Option<usize>,
}

fn parse_spec(spec: &str) -> Spec {
    let mut s = Spec { left: false, zero: false, plus: false, space: false, alt: false, width: 0, precision: None };
    let body = &spec[1..];
    let mut chars = body.chars().peekable();
    while let Some(&c) = chars.peek() {
        match c {
            '-' => s.left = true,
            '0' => s.zero = true,
            '+' => s.plus = true,
            ' ' => s.space = true,
            '#' => s.alt = true,
            _ => break,
        }
        chars.next();
    }
    let rest: String = chars.collect();
    let (w, p) = match rest.split_once('.') {
        Some((w, p)) => (w, Some(p)),
        None => (rest.as_str(), None),
    };
    s.width = w.trim_start_matches('-').parse().unwrap_or(0);
    if w.starts_with('-') {
        s.left = true;
    }
    s.precision = p.and_then(|p| {
        if p.starts_with('-') {
            None
        } else {
            Some(p.parse().unwrap_or(0))
        }
    });
    s
}

fn pad(spec: &str, text: &str) -> String {
    let s = parse_spec(spec);
    let text: String = match s.precision {
        Some(p) => text.chars().take(p).collect(),
        None => text.to_string(),
    };
    let len = text.chars().count();
    if len >= s.width {
        return text;
    }
    let fill = " ".repeat(s.width - len);
    if s.left {
        text + &fill
    } else {
        fill + &text
    }
}

fn format_int(spec: &str, conv: char, v: i64) -> String {
    let s = parse_spec(spec);
    let (neg, mag) = (v < 0 && matches!(conv, 'd' | 'i'), v.unsigned_abs());
    let mut digits = if v == 0 && s.precision == Some(0) {
        String::new()
    } else {
        match conv {
            'o' => format!("{:o}", if matches!(conv, 'd' | 'i') { mag } else { v as u64 }),
            'x' => format!("{:x}", v as u64),
            'X' => format!("{:X}", v as u64),
            'u' => format!("{}", v as u64),
            _ => format!("{}", mag),
        }
    };
    if let Some(p) = s.precision {
        while digits.len() < p {
            digits.insert(0, '0');
        }
    }
    let prefix = if neg {
        "-"
    } else if s.plus && matches!(conv, 'd' | 'i') {
        "+"
    } else if s.space && matches!(conv, 'd' | 'i') {
        " "
    } else if s.alt && conv == 'x' && v != 0 {
        "0x"
    } else if s.alt && conv == 'X' && v != 0 {
        "0X"
    } else if s.alt && conv == 'o' && !digits.starts_with('0') {
        "0"
    } else {
        ""
    };
    let len = prefix.len() + digits.len();
    if len >= s.width {
        return format!("{}{}", prefix, digits);
    }
    let fill = s.width - len;
    if s.left {
        format!("{}{}{}", prefix, digits, " ".repeat(fill))
    } else if s.zero && s.precision.is_none() {
        format!("{}{}{}", prefix, "0".repeat(fill), digits)
    } else {
        format!("{}{}{}", " ".repeat(fill), prefix, digits)
    }
}

fn utf8_incomplete_tail(mut rest: &[u8]) -> bool {
    while !rest.is_empty() {
        match std::str::from_utf8(rest) {
            Ok(_) => return false,
            Err(e) => match e.error_len() {
                None => return true,
                Some(len) => rest = &rest[e.valid_up_to() + len..],
            },
        }
    }
    false
}

struct TermiosGuard(i32, Option<libc::termios>);

impl Drop for TermiosGuard {
    fn drop(&mut self) {
        if let Some(ref t) = self.1 {
            sys::tcsetattr(self.0, t);
        }
    }
}

pub fn read(sh: &mut Shell, args: &[String]) -> i32 {
    let mut raw = false;
    let mut silent = false;
    let mut names: Vec<String> = Vec::new();
    // bash options: -d delimiter, -a array, -p prompt, -n/-N count, -u fd,
    // -s silent (no echo on tty), -t timeout in seconds.
    let mut delim = b'\n';
    let mut array: Option<String> = None;
    let mut max: Option<usize> = None;
    let mut ignore_delim = false;
    let mut fd: i32 = 0;
    let mut prompt_text: Option<String> = None;
    let mut timeout: Option<std::time::Duration> = None;
    let mut i = 1;
    while let Some(a) = args.get(i) {
        if !names.is_empty() || !a.starts_with('-') || a.len() == 1 {
            names.push(a.clone());
            i += 1;
            continue;
        }
        if a == "--" {
            names.extend(args[i + 1..].iter().cloned());
            break;
        }
        let flags: Vec<char> = a[1..].chars().collect();
        for (k, c) in flags.iter().enumerate() {
            match c {
                'r' => raw = true,
                's' => silent = true,
                'd' | 'a' | 'p' | 'n' | 'N' | 't' | 'u' => {
                    let rest: String = flags[k + 1..].iter().collect();
                    let val = if !rest.is_empty() || (*c == 'd' && k + 1 < flags.len()) {
                        rest
                    } else {
                        i += 1;
                        match args.get(i) {
                            Some(v) => v.clone(),
                            None => return usage(sh, "read", &format!("-{}: option requires an argument", c)),
                        }
                    };
                    match c {
                        'd' => delim = val.bytes().next().unwrap_or(0),
                        'a' => array = Some(val),
                        'p' => prompt_text = Some(val),
                        'n' => {
                            max = val.parse().ok();
                            ignore_delim = false;
                        }
                        'N' => {
                            max = val.parse().ok();
                            ignore_delim = true;
                        }
                        't' => match val.parse::<f64>() {
                            Ok(secs) if secs.is_finite() && secs >= 0.0 => {
                                timeout = Some(std::time::Duration::from_secs_f64(secs));
                            }
                            _ => return usage(sh, "read", &format!("{}: invalid timeout specification", val)),
                        },
                        'u' => match val.parse::<i32>() {
                            Ok(n) if n >= 0 => fd = n,
                            _ => return usage(sh, "read", &format!("{}: invalid file descriptor", val)),
                        },
                        _ => {}
                    }
                    break;
                }
                _ => return usage(sh, "read", &format!("-{}: invalid option", c)),
            }
        }
        i += 1;
    }
    if let Some(p) = prompt_text {
        if sys::isatty(fd) {
            let _ = sys::write_all(2, p.as_bytes());
        }
    }
    if names.is_empty() && array.is_none() {
        names.push("REPLY".into());
    }
    if timeout == Some(std::time::Duration::ZERO) {
        let mut pfd = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
        let r = unsafe { libc::poll(&mut pfd, 1, 0) };
        return if r > 0 && (pfd.revents & (libc::POLLIN | libc::POLLHUP)) != 0 { 0 } else { 1 };
    }
    if max == Some(0) {
        return 0;
    }
    let _termios_guard = if silent && sys::isatty(fd) {
        let saved = sys::tcgetattr(fd);
        if let Some(mut t) = saved {
            t.c_lflag &= !(libc::ECHO | libc::ECHONL);
            sys::tcsetattr(fd, &t);
        }
        TermiosGuard(fd, saved)
    } else {
        TermiosGuard(fd, None)
    };
    let deadline = timeout.map(|d| std::time::Instant::now() + d);
    // One byte at a time: whatever follows the line belongs to the next
    // command reading the same input, e.g. the rest of a script on stdin.
    let mut line: Vec<u8> = Vec::new();
    // Tracks which bytes came from a backslash escape: they must not split.
    let mut protected: Vec<bool> = Vec::new();
    let mut got_newline = false;
    let mut timed_out = false;
    let mut byte = [0u8; 1];
    let mut escape = false;
    loop {
        if let Some(dl) = deadline {
            let rem = dl.saturating_duration_since(std::time::Instant::now());
            if rem.is_zero() {
                timed_out = true;
                break;
            }
            let ms = rem.as_millis().min(i32::MAX as u128).max(1) as i32;
            let mut pfd = libc::pollfd { fd, events: libc::POLLIN, revents: 0 };
            let r = unsafe { libc::poll(&mut pfd, 1, ms) };
            if r == 0 {
                timed_out = true;
                break;
            }
            if r < 0 {
                if sys::errno() == libc::EINTR {
                    if sh.opts.interactive && !sh.has_trap(libc::SIGINT) && sys::take_sig(libc::SIGINT) {
                        return 130;
                    }
                    sh.run_pending_traps();
                    if sh.flow != flesh_exec::Flow::Normal {
                        return sh.status;
                    }
                    continue;
                }
                break;
            }
        }
        match sys::read(fd, &mut byte) {
            Ok(0) => break,
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {
                if sh.opts.interactive && !sh.has_trap(libc::SIGINT) && sys::take_sig(libc::SIGINT) {
                    return 130;
                }
                sh.run_pending_traps();
                if sh.flow != flesh_exec::Flow::Normal {
                    return sh.status;
                }
                continue;
            }
            Err(_) => break,
        }
        let b = byte[0];
        if escape {
            escape = false;
            if b != b'\n' {
                line.push(b);
                protected.push(true);
            }
            continue;
        }
        if b == b'\\' && !raw && !ignore_delim {
            escape = true;
            continue;
        }
        if !ignore_delim && b == delim {
            got_newline = true;
            break;
        }
        line.push(b);
        protected.push(false);
        if max.is_some_and(|m| {
            if sh.is_c_locale() {
                line.len() >= m
            } else {
                !utf8_incomplete_tail(&line) && bytes::decode(&line).chars().count() >= m
            }
        }) {
            got_newline = true;
            break;
        }
    }
    let text = bytes::decode(&line);
    // Map protection flags from bytes to chars.
    let mut prot_chars = Vec::new();
    let mut bi = 0;
    for ch in text.chars() {
        prot_chars.push(protected.get(bi).copied().unwrap_or(false));
        bi += if bytes::raw_byte(ch).is_some() { 1 } else { ch.len_utf8() };
    }
    let chars: Vec<char> = text.chars().collect();
    let ifs = sh.ifs();
    let is_ifs = |i: usize| !prot_chars[i] && ifs.contains(chars[i]);
    let is_ws = |i: usize| is_ifs(i) && matches!(chars[i], ' ' | '\t' | '\n');

    let mut values = Vec::new();
    let mut i = 0;
    while i < chars.len() && is_ws(i) {
        i += 1;
    }
    if let Some(name) = array {
        // -a: every field becomes an element.
        let mut fields = Vec::new();
        while i < chars.len() {
            let start = i;
            while i < chars.len() && !is_ifs(i) {
                i += 1;
            }
            fields.push((None, chars[start..i].iter().collect::<String>()));
            while i < chars.len() && is_ws(i) {
                i += 1;
            }
            if i < chars.len() && is_ifs(i) {
                i += 1;
                while i < chars.len() && is_ws(i) {
                    i += 1;
                }
            }
        }
        let _ = sh.unset_var(&name);
        if let Err(e) = sh.set_array(&name, fields, false) {
            sh.error(&format!("read: {}", e.0));
            return 2;
        }
        return if timed_out { 142 } else if got_newline { 0 } else { 1 };
    }
    for n in 0..names.len() {
        if n == names.len() - 1 {
            // The last variable gets the rest of the line, minus trailing
            // IFS whitespace (and a single trailing non-whitespace IFS
            // delimiter when no earlier non-whitespace delimiter appears).
            let mut end = chars.len();
            while end > i && is_ws(end - 1) {
                end -= 1;
            }
            if end > i && is_ifs(end - 1) && !is_ws(end - 1) {
                let has_earlier_non_ws = (i..end - 1).any(|k| is_ifs(k) && !is_ws(k));
                if !has_earlier_non_ws {
                    end -= 1;
                    while end > i && is_ws(end - 1) {
                        end -= 1;
                    }
                }
            }
            values.push(chars[i..end].iter().collect::<String>());
            break;
        }
        let start = i;
        while i < chars.len() && !is_ifs(i) {
            i += 1;
        }
        values.push(chars[start..i].iter().collect::<String>());
        while i < chars.len() && is_ws(i) {
            i += 1;
        }
        if i < chars.len() && is_ifs(i) {
            i += 1;
            while i < chars.len() && is_ws(i) {
                i += 1;
            }
        }
    }
    for (n, name) in names.iter().enumerate() {
        let v = values.get(n).cloned().unwrap_or_default();
        if let Err(e) = sh.set_var(name, &v) {
            sh.error(&format!("read: {}", e.0));
            return 2;
        }
    }
    if timed_out {
        142
    } else if got_newline {
        0
    } else {
        1
    }
}


/// `mapfile [-t] [-d delim] [-n count] [-s skip] [array]` (also
/// `readarray`): reads standard input into an indexed array, one element
/// per line, MAPFILE by default.
pub fn mapfile(sh: &mut Shell, args: &[String]) -> i32 {
    let (mut trim, mut delim, mut count, mut skip, mut fd) = (false, b'\n', 0usize, 0usize, 0i32);
    let mut origin: Option<usize> = None;
    let mut name = "MAPFILE".to_string();
    let mut i = 1;
    while let Some(a) = args.get(i) {
        if a == "--" {
            if let Some(n) = args.get(i + 1) {
                name = n.clone();
            }
            break;
        }
        if !a.starts_with('-') || a.len() == 1 {
            name = a.to_string();
            break;
        }
        let flags: Vec<char> = a[1..].chars().collect();
        for (k, c) in flags.iter().enumerate() {
            match c {
                't' => trim = true,
                'd' | 'n' | 's' | 'u' | 'C' | 'c' | 'O' => {
                    let rest: String = flags[k + 1..].iter().collect();
                    let v = if !rest.is_empty() || (*c == 'd' && k + 1 < flags.len()) {
                        rest
                    } else {
                        i += 1;
                        match args.get(i) {
                            Some(v) => v.clone(),
                            None => return usage(sh, &args[0], &format!("-{}: option requires an argument", c)),
                        }
                    };
                    match c {
                        'd' => delim = v.bytes().next().unwrap_or(0),
                        'n' => count = v.parse().unwrap_or(0),
                        's' => skip = v.parse().unwrap_or(0),
                        'u' => match v.parse::<i32>() {
                            Ok(n) if n >= 0 => fd = n,
                            _ => return usage(sh, &args[0], &format!("{}: invalid file descriptor", v)),
                        },
                        'O' => origin = Some(v.parse().unwrap_or(0)),
                        _ => {}
                    }
                    break;
                }
                _ => return usage(sh, &args[0], &format!("-{}: invalid option", c)),
            }
        }
        i += 1;
    }
    let mut items = Vec::new();
    let mut idx = origin.unwrap_or(0);
    let mut n = 0usize;
    let mut line = Vec::new();
    let mut byte = [0u8; 1];
    loop {
        if count > 0 && items.len() >= count {
            break;
        }
        match sys::read(fd, &mut byte) {
            Ok(0) => {
                if !line.is_empty() && n >= skip {
                    items.push((Some(idx.to_string()), bytes::decode(&line)));
                }
                break;
            }
            Ok(_) => {
                let b = byte[0];
                if b == delim {
                    if !trim {
                        line.push(b);
                    }
                    if n >= skip {
                        items.push((Some(idx.to_string()), bytes::decode(&line)));
                        idx += 1;
                    }
                    n += 1;
                    line.clear();
                } else {
                    line.push(b);
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    let append = origin.is_some();
    if !append {
        let _ = sh.unset_var(&name);
    }
    match sh.set_array(&name, items, append) {
        Ok(()) => 0,
        Err(e) => {
            sh.error(&format!("{}: {}", args[0], e.0));
            1
        }
    }
}
