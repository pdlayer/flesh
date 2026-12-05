//! Arithmetic expansion: `$(( ... ))`, C-like integer expressions; with
//! bash's additions (`++`, `--`, `**`, `,`, array elements) available to
//! everyone, as they cannot change the meaning of a valid POSIX expression.

use crate::Shell;

#[derive(Debug, Clone, PartialEq)]
enum Tok {
    Num(i64),
    Name(String),
    Op(&'static str),
}

// Longest operators first so that `<<=` is not read as `<` `<=`.
const OPS: &[&str] = &[
    "<<=", ">>=", "**", "++", "--", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "+=", "-=", "*=", "/=", "%=",
    "&=", "^=", "|=", "+", "-", "*", "/", "%", "<", ">", "&", "^", "|", "!", "~", "?", ":", "=", "(", ")", "[", "]",
    ",",
];

fn tokenize(s: &str) -> Result<Vec<Tok>, String> {
    let c: Vec<char> = s.chars().collect();
    let mut i = 0;
    let mut out = Vec::new();
    while i < c.len() {
        let ch = c[i];
        if ch.is_whitespace() {
            i += 1;
        } else if ch.is_ascii_digit() {
            let start = i;
            while i < c.len() && (c[i].is_ascii_alphanumeric() || c[i] == '#') {
                i += 1;
            }
            let text: String = c[start..i].iter().collect();
            out.push(Tok::Num(parse_number(&text).ok_or_else(|| format!("{}: bad number", text))?));
        } else if ch == '_' || ch.is_ascii_alphabetic() {
            let start = i;
            while i < c.len() && (c[i] == '_' || c[i].is_ascii_alphanumeric()) {
                i += 1;
            }
            out.push(Tok::Name(c[start..i].iter().collect()));
        } else {
            let rest: String = c[i..c.len().min(i + 3)].iter().collect();
            let op = OPS.iter().find(|o| rest.starts_with(*o)).ok_or_else(|| format!("unexpected '{}'", ch))?;
            i += op.len();
            out.push(Tok::Op(op));
        }
    }
    Ok(out)
}

pub fn parse_number(t: &str) -> Option<i64> {
    let t = t.trim();
    let (neg, t) = match t.strip_prefix('-') {
        Some(r) => (true, r),
        None => (false, t.strip_prefix('+').unwrap_or(t)),
    };
    let v = if let Some(h) = t.strip_prefix("0x").or_else(|| t.strip_prefix("0X")) {
        i64::from_str_radix(h, 16).ok()?
    } else if let Some((base, digits)) = t.split_once('#') {
        // bash's base#number, e.g. 2#1010
        i64::from_str_radix(digits, base.parse().ok().filter(|b| (2..=36).contains(b))?).ok()?
    } else if t.len() > 1 && t.starts_with('0') {
        i64::from_str_radix(&t[1..], 8).ok()?
    } else {
        t.parse::<i64>().ok()?
    };
    Some(if neg { v.wrapping_neg() } else { v })
}

/// Something that can be assigned to.
enum Place {
    Var(String),
    Elem(String, String),
}

struct Eval<'a> {
    sh: &'a mut Shell,
    toks: Vec<Tok>,
    pos: usize,
    depth: usize,
}

const MAX_ARITH_DEPTH: usize = 32;

pub fn eval(sh: &mut Shell, expr: &str) -> Result<i64, String> {
    let toks = tokenize(expr)?;
    if toks.is_empty() {
        return Ok(0);
    }
    let mut e = Eval { sh, toks, pos: 0, depth: 0 };
    let v = e.comma(true)?;
    if e.pos != e.toks.len() {
        return Err("arithmetic syntax error".into());
    }
    Ok(v)
}

impl Eval<'_> {
    fn peek(&self) -> Option<&Tok> {
        self.toks.get(self.pos)
    }

    fn peek_op(&self) -> Option<&'static str> {
        match self.peek() {
            Some(Tok::Op(o)) => Some(o),
            _ => None,
        }
    }

    fn read(&mut self, p: &Place) -> Result<i64, String> {
        let raw = match p {
            Place::Var(n) => self.sh.get_var(n),
            Place::Elem(n, k) => self.sh.array_get(n, k),
        };
        let v = match raw {
            Some(v) => v,
            None => {
                if self.sh.opts.nounset {
                    let name = match p {
                        Place::Var(n) => n.as_str(),
                        Place::Elem(n, _) => n.as_str(),
                    };
                    return Err(format!("{}: unbound variable", name));
                }
                return Ok(0);
            }
        };
        if v.trim().is_empty() {
            return Ok(0);
        }
        match parse_number(&v) {
            Some(n) => Ok(n),
            // bash evaluates a variable holding an expression; cap recursion
            // so `a=b; b=a; $((a))` errors instead of overflowing the stack.
            None => {
                if self.depth >= MAX_ARITH_DEPTH {
                    return Err(format!("{}: expression recursion level exceeded", v));
                }
                match tokenize(&v) {
                    Ok(t) if !t.is_empty() => {
                        let mut sub = Eval { sh: self.sh, toks: t, pos: 0, depth: self.depth + 1 };
                        let n = sub.comma(true)?;
                        // The whole value must be one expression, as in bash:
                        // `x="a b"; $((x+1))` is an error, not 0.
                        if sub.pos < sub.toks.len() {
                            return Err(format!("{}: syntax error in expression", v));
                        }
                        Ok(n)
                    }
                    _ => Err(format!("{}: bad number", v)),
                }
            }
        }
    }

    fn write(&mut self, p: &Place, v: i64) -> Result<(), String> {
        match p {
            Place::Var(n) => self.sh.set_var(n, &v.to_string()).map_err(|e| e.0),
            Place::Elem(n, k) => self.sh.set_element(n, k, &v.to_string(), false).map_err(|e| e.0),
        }
    }

    /// A name, possibly with `[subscript]`, at the cursor.
    fn place(&mut self, live: bool) -> Result<Option<Place>, String> {
        let Some(Tok::Name(n)) = self.peek().cloned() else { return Ok(None) };
        if self.toks.get(self.pos + 1) == Some(&Tok::Op("[")) {
            self.pos += 2;
            let key = if self.sh.is_assoc(&n) {
                // Associative keys are text; take the raw token text.
                let mut k = String::new();
                while let Some(t) = self.peek().cloned() {
                    if t == Tok::Op("]") {
                        break;
                    }
                    k.push_str(&match t {
                        Tok::Num(x) => x.to_string(),
                        Tok::Name(s) => s,
                        Tok::Op(o) => o.to_string(),
                    });
                    self.pos += 1;
                }
                k
            } else {
                self.comma(live)?.to_string()
            };
            if self.peek_op() != Some("]") {
                return Err("expected ']'".into());
            }
            self.pos += 1;
            return Ok(Some(Place::Elem(n, key)));
        }
        self.pos += 1;
        Ok(Some(Place::Var(n)))
    }

    fn comma(&mut self, live: bool) -> Result<i64, String> {
        let mut v = self.assign(live)?;
        while self.peek_op() == Some(",") {
            self.pos += 1;
            v = self.assign(live)?;
        }
        Ok(v)
    }

    // `live` is false in the branch that short-circuiting skips: it is
    // still parsed, but must neither assign nor fail on division by zero.
    fn assign(&mut self, live: bool) -> Result<i64, String> {
        let save = self.pos;
        if let Some(place) = self.place(live)? {
            if let Some(op) = self.peek_op().filter(|o| o.ends_with('=') && !matches!(*o, "==" | "!=" | "<=" | ">=")) {
                self.pos += 1;
                let rhs = self.assign(live)?;
                if !live {
                    return Ok(0);
                }
                let v = if op == "=" { rhs } else { binop(&op[..op.len() - 1], self.read(&place)?, rhs)? };
                self.write(&place, v)?;
                return Ok(v);
            }
        }
        self.pos = save;
        self.ternary(live)
    }

    fn ternary(&mut self, live: bool) -> Result<i64, String> {
        let c = self.binary(0, live)?;
        if self.peek_op() == Some("?") {
            self.pos += 1;
            let a = self.comma(live && c != 0)?;
            if self.peek_op() != Some(":") {
                return Err("expected ':'".into());
            }
            self.pos += 1;
            let b = self.assign(live && c == 0)?;
            return Ok(if c != 0 { a } else { b });
        }
        Ok(c)
    }

    fn binary(&mut self, level: usize, live: bool) -> Result<i64, String> {
        const LEVELS: &[&[&str]] = &[
            &["||"],
            &["&&"],
            &["|"],
            &["^"],
            &["&"],
            &["==", "!="],
            &["<", "<=", ">", ">="],
            &["<<", ">>"],
            &["+", "-"],
            &["*", "/", "%"],
        ];
        if level == LEVELS.len() {
            return self.power(live);
        }
        let mut lhs = self.binary(level + 1, live)?;
        while let Some(op) = self.peek_op().filter(|o| LEVELS[level].contains(o)) {
            self.pos += 1;
            let rhs_live = match op {
                "&&" => live && lhs != 0,
                "||" => live && lhs == 0,
                _ => live,
            };
            let rhs = self.binary(level + 1, rhs_live)?;
            lhs = match op {
                "&&" => (lhs != 0 && rhs != 0) as i64,
                "||" => (lhs != 0 || rhs != 0) as i64,
                _ if !live => 0,
                _ => binop(op, lhs, rhs)?,
            };
        }
        Ok(lhs)
    }

    fn power(&mut self, live: bool) -> Result<i64, String> {
        let base = self.unary(live)?;
        if self.peek_op() == Some("**") {
            self.pos += 1;
            let exp = self.power(live)?;
            if !live {
                return Ok(0);
            }
            if exp < 0 {
                return Err("exponent less than 0".into());
            }
            return Ok(base.wrapping_pow(exp as u32));
        }
        Ok(base)
    }

    fn unary(&mut self, live: bool) -> Result<i64, String> {
        match self.peek_op() {
            Some(op @ ("++" | "--")) => {
                self.pos += 1;
                let place = self.place(live)?.ok_or("++/-- needs a variable")?;
                if !live {
                    return Ok(0);
                }
                let v = self.read(&place)?.wrapping_add(if op == "++" { 1 } else { -1 });
                self.write(&place, v)?;
                Ok(v)
            }
            Some(op @ ("-" | "+" | "!" | "~")) => {
                self.pos += 1;
                let v = self.unary(live)?;
                Ok(match op {
                    "-" => v.wrapping_neg(),
                    "+" => v,
                    "!" => (v == 0) as i64,
                    _ => !v,
                })
            }
            _ => self.postfix(live),
        }
    }

    fn postfix(&mut self, live: bool) -> Result<i64, String> {
        let save = self.pos;
        if let Some(place) = self.place(live)? {
            let op = match self.peek_op() {
                Some(op @ ("++" | "--")) => {
                    self.pos += 1;
                    Some(op)
                }
                _ => None,
            };
            if !live {
                return Ok(0);
            }
            let v = self.read(&place)?;
            if let Some(op) = op {
                self.write(&place, v.wrapping_add(if op == "++" { 1 } else { -1 }))?;
            }
            return Ok(v);
        }
        self.pos = save;
        self.primary(live)
    }

    fn primary(&mut self, live: bool) -> Result<i64, String> {
        match self.peek().cloned() {
            Some(Tok::Num(n)) => {
                self.pos += 1;
                Ok(n)
            }
            Some(Tok::Op("(")) => {
                self.pos += 1;
                let v = self.comma(live)?;
                if self.peek_op() != Some(")") {
                    return Err("expected ')'".into());
                }
                self.pos += 1;
                Ok(v)
            }
            _ => Err("arithmetic syntax error".into()),
        }
    }
}

fn binop(op: &str, a: i64, b: i64) -> Result<i64, String> {
    Ok(match op {
        "+" => a.wrapping_add(b),
        "-" => a.wrapping_sub(b),
        "*" => a.wrapping_mul(b),
        "/" | "%" if b == 0 => return Err("division by zero".into()),
        "/" => a.wrapping_div(b),
        "%" => a.wrapping_rem(b),
        "<<" => a.wrapping_shl(b as u32),
        ">>" => a.wrapping_shr(b as u32),
        "<" => (a < b) as i64,
        "<=" => (a <= b) as i64,
        ">" => (a > b) as i64,
        ">=" => (a >= b) as i64,
        "==" => (a == b) as i64,
        "!=" => (a != b) as i64,
        "&" => a & b,
        "^" => a ^ b,
        "|" => a | b,
        "**" => a.wrapping_pow(b.max(0) as u32),
        _ => return Err(format!("unknown operator '{}'", op)),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn short_circuit_power_and_inc() {
        let mut sh = Shell::new();
        assert_eq!(eval(&mut sh, "0 && 2 ** -1").unwrap(), 0);
        assert!(eval(&mut sh, "2 ** -1").is_err());
        let _ = sh.set_var("bad", "a b");
        assert_eq!(eval(&mut sh, "0 && ++bad").unwrap(), 0);
    }
}
