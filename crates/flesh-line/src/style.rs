use std::collections::HashMap;

use crate::Role;

/// Names users give roles in `color <role> <style>`, with defaults.
pub const ROLE_NAMES: &[(&str, Role, &str)] = &[
    ("command", Role::Command, "green"),
    ("error", Role::Error, "red"),
    ("keyword", Role::Keyword, "magenta"),
    ("operator", Role::Operator, "magenta"),
    ("redirect", Role::Redirect, "magenta"),
    ("string", Role::String, "yellow"),
    ("variable", Role::Variable, "cyan"),
    ("substitution", Role::Substitution, "magenta"),
    ("comment", Role::Comment, "brightblack"),
    ("path", Role::Path, "underline"),
    ("argument", Role::Argument, "none"),
    ("assignment", Role::Assignment, "blue"),
    ("suggest", Role::Suggestion, "brightblack"),
];

const COLORS: &[&str] = &["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"];

/// Turns a style like `red,bold` or `#ff8800,underline` into an SGR
/// escape sequence. An empty result means "no styling".
pub fn parse_style(spec: &str) -> Result<String, String> {
    let mut codes: Vec<String> = Vec::new();
    for part in spec.split(',').map(str::trim).filter(|p| !p.is_empty()) {
        let (bg, name) = match part.strip_prefix("bg=") {
            Some(n) => (true, n),
            None => (false, part),
        };
        let base = if bg { 40 } else { 30 };
        if let Some(i) = COLORS.iter().position(|c| *c == name) {
            codes.push((base + i).to_string());
        } else if let Some(i) = name.strip_prefix("bright").and_then(|n| COLORS.iter().position(|c| *c == n)) {
            codes.push((base + 60 + i).to_string());
        } else if let Some(hex) = name.strip_prefix('#') {
            let v = u32::from_str_radix(hex, 16).ok().filter(|_| hex.len() == 6).ok_or_else(|| format!("{}: bad colour", part))?;
            codes.push(format!("{};2;{};{};{}", base + 8, v >> 16, (v >> 8) & 0xff, v & 0xff));
        } else if let Ok(n) = name.parse::<u8>() {
            codes.push(format!("{};5;{}", base + 8, n));
        } else {
            match name {
                "none" | "normal" => {}
                "bold" => codes.push("1".into()),
                "dim" => codes.push("2".into()),
                "italic" => codes.push("3".into()),
                "underline" => codes.push("4".into()),
                "reverse" => codes.push("7".into()),
                _ => return Err(format!("{}: unknown style", part)),
            }
        }
    }
    Ok(if codes.is_empty() { String::new() } else { format!("\x1b[{}m", codes.join(";")) })
}

/// Escape sequences per role.
#[derive(Clone, Default)]
pub struct Theme {
    sgr: HashMap<Role, String>,
}

impl Theme {
    /// The defaults with the user's `color` settings on top. Invalid
    /// settings were rejected when set, so they are simply skipped here.
    pub fn new(overrides: &HashMap<String, String>) -> Self {
        let mut sgr = HashMap::new();
        for (name, role, default) in ROLE_NAMES {
            let spec = overrides.get(*name).map(String::as_str).unwrap_or(default);
            sgr.insert(*role, parse_style(spec).unwrap_or_default());
        }
        Theme { sgr }
    }

    pub fn get(&self, role: Role) -> &str {
        self.sgr.get(&role).map(String::as_str).unwrap_or("")
    }
}

#[cfg(test)]
mod tests {
    use super::parse_style;

    #[test]
    fn styles() {
        assert_eq!(parse_style("red").unwrap(), "\x1b[31m");
        assert_eq!(parse_style("brightblack,bold").unwrap(), "\x1b[90;1m");
        assert_eq!(parse_style("#ff8000").unwrap(), "\x1b[38;2;255;128;0m");
        assert_eq!(parse_style("bg=blue,208").unwrap(), "\x1b[44;38;5;208m");
        assert_eq!(parse_style("none").unwrap(), "");
        assert!(parse_style("purple").is_err());
    }
}
