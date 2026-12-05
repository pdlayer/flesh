//! `prompt`: builds the prompt from segments instead of a PS1 string.

use flesh_exec::{CustomSegment, Segment, Shell};
use flesh_line::parse_style;

use crate::usage;
use crate::vars::shell_quote;

/// Segments flesh computes itself.
pub const BUILTIN_SEGMENTS: &[&str] =
    &["cwd", "user", "host", "char", "status", "duration", "jobs", "time", "git", "venv"];

const HELP: &str = "usage: prompt left|right SEGMENT... | prompt transient on|off|TEXT | \
prompt segment NAME FUNCTION [--async] [--color STYLE] | prompt reset";

/// `duration:min=2s,color=yellow` -> name and options. A bare option such
/// as `git:dirty` means `dirty=on`.
fn parse_segment(spec: &str) -> Result<Segment, String> {
    let (name, opts) = match spec.split_once(':') {
        Some((n, o)) => (n, o),
        None => (spec, ""),
    };
    if name.is_empty() {
        return Err(format!("{}: segment name expected", spec));
    }
    let mut options = Vec::new();
    for o in opts.split(',').filter(|o| !o.is_empty()) {
        let (k, v) = o.split_once('=').unwrap_or((o, "on"));
        if k == "color" {
            parse_style(v)?;
        }
        options.push((k.to_string(), v.to_string()));
    }
    Ok(Segment { name: name.to_string(), options })
}

fn format_segment(s: &Segment) -> String {
    if s.options.is_empty() {
        return s.name.clone();
    }
    let opts: Vec<String> = s.options.iter().map(|(k, v)| if v == "on" { k.clone() } else { format!("{}={}", k, v) }).collect();
    format!("{}:{}", s.name, opts.join(","))
}

pub fn prompt(sh: &mut Shell, args: &[String]) -> i32 {
    let Some(sub) = args.get(1) else {
        let p = &sh.prompt;
        let mut out = String::new();
        for (name, c) in {
            let mut v: Vec<_> = p.custom.iter().collect();
            v.sort_by(|a, b| a.0.cmp(b.0));
            v
        } {
            out.push_str(&format!("prompt segment {} {}", name, c.function));
            if c.is_async {
                out.push_str(" --async");
            }
            if !c.style.is_empty() {
                out.push_str(&format!(" --color {}", shell_quote(&c.style)));
            }
            out.push('\n');
        }
        let side = |v: &Vec<Segment>| v.iter().map(format_segment).collect::<Vec<_>>().join(" ");
        out.push_str(&format!("prompt left {}\n", side(&p.left)));
        out.push_str(&format!("prompt right {}\n", side(&p.right)));
        out.push_str(&format!(
            "prompt transient {}\n",
            match &p.transient {
                Some(t) => shell_quote(t),
                None => "off".into(),
            }
        ));
        sh.out(&out);
        return 0;
    };
    match sub.as_str() {
        "left" | "right" => {
            let mut segs = Vec::new();
            for spec in &args[2..] {
                match parse_segment(spec) {
                    Ok(s) => {
                        if !BUILTIN_SEGMENTS.contains(&s.name.as_str()) && !sh.prompt.custom.contains_key(&s.name) {
                            return usage(sh, "prompt", &format!("{}: unknown segment (define it first with `prompt segment`)", s.name));
                        }
                        segs.push(s);
                    }
                    Err(e) => return usage(sh, "prompt", &e),
                }
            }
            if sub == "left" {
                sh.prompt.left = segs;
            } else {
                sh.prompt.right = segs;
            }
            0
        }
        "transient" => {
            sh.prompt.transient = match args.get(2).map(String::as_str) {
                None | Some("on") => Some("\\$ ".into()),
                Some("off") => None,
                Some(text) => Some(text.to_string()),
            };
            0
        }
        "segment" => {
            let (Some(name), Some(function)) = (args.get(2), args.get(3)) else {
                return usage(sh, "prompt", HELP);
            };
            if BUILTIN_SEGMENTS.contains(&name.as_str()) {
                return usage(sh, "prompt", &format!("{}: is a built-in segment", name));
            }
            let mut seg = CustomSegment { function: function.clone(), is_async: false, style: String::new() };
            let mut i = 4;
            while i < args.len() {
                match args[i].as_str() {
                    "--async" => seg.is_async = true,
                    "--color" => {
                        i += 1;
                        let Some(style) = args.get(i) else { return usage(sh, "prompt", "--color: style expected") };
                        if let Err(e) = parse_style(style) {
                            return usage(sh, "prompt", &e);
                        }
                        seg.style = style.clone();
                    }
                    other => return usage(sh, "prompt", &format!("{}: unknown option", other)),
                }
                i += 1;
            }
            sh.prompt.custom.insert(name.clone(), seg);
            0
        }
        "reset" => {
            sh.prompt = Default::default();
            0
        }
        _ => usage(sh, "prompt", HELP),
    }
}
