//! Conservative TOML configuration guard. A file we cannot validate remains untouched.

use super::Error;
use std::collections::BTreeSet;

pub(super) fn validate(input: &str) -> Result<(), Error> {
    Reader { input, offset: 0 }.document()
}

struct Reader<'a> {
    input: &'a str,
    offset: usize,
}

impl Reader<'_> {
    fn current(&self) -> Option<char> {
        self.input[self.offset..].chars().next()
    }

    fn take(&mut self) -> Option<char> {
        let ch = self.current()?;
        self.offset += ch.len_utf8();
        Some(ch)
    }

    fn one(&mut self, expected: char) -> bool {
        if self.current() != Some(expected) {
            return false;
        }
        self.take();
        true
    }

    fn need(&mut self, expected: char) -> Result<(), Error> {
        if self.one(expected) {
            Ok(())
        } else {
            Err(Error::Invalid)
        }
    }

    fn comment(&mut self) {
        if self.one('#') {
            while self.current().is_some_and(|c| c != '\r' && c != '\n') {
                self.take();
            }
        }
    }

    fn space(&mut self, lines: bool) {
        loop {
            match self.current() {
                Some(' ' | '\t') => {
                    self.take();
                }
                Some('\r' | '\n') if lines => {
                    self.take();
                }
                Some('#') if lines => self.comment(),
                _ => break,
            }
        }
    }

    fn path(&mut self) -> Result<Vec<String>, Error> {
        let mut segments = Vec::new();
        loop {
            self.space(false);
            let key = if matches!(self.current(), Some('"' | '\'')) {
                self.string(false)?
            } else {
                let start = self.offset;
                while self
                    .current()
                    .is_some_and(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
                {
                    self.take();
                }
                if start == self.offset {
                    return Err(Error::Invalid);
                }
                self.input[start..self.offset].into()
            };
            if key == "otel" {
                return Err(Error::Conflict);
            }
            segments.push(key);
            self.space(false);
            if !self.one('.') {
                return Ok(segments);
            }
            if segments.len() >= 64 {
                return Err(Error::Invalid);
            }
        }
    }

    fn document(&mut self) -> Result<(), Error> {
        if self
            .input
            .chars()
            .any(|ch| ch.is_control() && !matches!(ch, '\t' | '\r' | '\n'))
        {
            return Err(Error::Invalid);
        }
        let mut table = Vec::new();
        let mut tables = BTreeSet::new();
        let mut keys = BTreeSet::new();
        loop {
            self.space(true);
            if self.current().is_none() {
                return Ok(());
            }
            if self.one('[') {
                let array = self.one('[');
                table = self.path()?;
                self.need(']')?;
                if array {
                    self.need(']')?;
                    keys.retain(|key: &Vec<String>| !key.starts_with(&table));
                    tables.retain(|key: &Vec<String>| !key.starts_with(&table));
                } else if !tables.insert(table.clone()) {
                    return Err(Error::Invalid);
                }
            } else {
                let mut path = table.clone();
                path.extend(self.path()?);
                if !keys.insert(path) {
                    return Err(Error::Invalid);
                }
                self.need('=')?;
                self.space(false);
                self.value(0)?;
            }
            self.space(false);
            self.comment();
            if self.current().is_some_and(|c| c != '\r' && c != '\n') {
                return Err(Error::Invalid);
            }
        }
    }

    fn value(&mut self, depth: usize) -> Result<(), Error> {
        if depth > 64 {
            return Err(Error::Invalid);
        }
        match self.current() {
            Some('"' | '\'') => {
                self.string(true)?;
                Ok(())
            }
            Some('[') => self.array(depth),
            Some('{') => self.inline_table(depth),
            _ => self.scalar(),
        }
    }

    fn array(&mut self, depth: usize) -> Result<(), Error> {
        self.need('[')?;
        loop {
            self.space(true);
            if self.one(']') {
                return Ok(());
            }
            self.value(depth + 1)?;
            self.space(true);
            if !self.one(',') {
                return self.need(']');
            }
        }
    }

    fn inline_table(&mut self, depth: usize) -> Result<(), Error> {
        self.need('{')?;
        self.space(false);
        if self.one('}') {
            return Ok(());
        }
        let mut keys = BTreeSet::new();
        loop {
            if !keys.insert(self.path()?) {
                return Err(Error::Invalid);
            }
            self.need('=')?;
            self.space(false);
            self.value(depth + 1)?;
            self.space(false);
            if !self.one(',') {
                return self.need('}');
            }
            self.space(false);
        }
    }

    fn scalar(&mut self) -> Result<(), Error> {
        let start = self.offset;
        while self
            .current()
            .is_some_and(|c| !c.is_whitespace() && !matches!(c, ',' | ']' | '}' | '#'))
        {
            self.take();
        }
        let scalar = &self.input[start..self.offset];
        if matches!(
            scalar,
            "true" | "false" | "inf" | "+inf" | "-inf" | "nan" | "+nan" | "-nan"
        ) || number(scalar)
            || chrono::DateTime::parse_from_rfc3339(scalar).is_ok()
            || chrono::NaiveDateTime::parse_from_str(scalar, "%Y-%m-%dT%H:%M:%S%.f").is_ok()
            || chrono::NaiveDate::parse_from_str(scalar, "%Y-%m-%d").is_ok()
            || chrono::NaiveTime::parse_from_str(scalar, "%H:%M:%S%.f").is_ok()
        {
            Ok(())
        } else {
            Err(Error::Invalid)
        }
    }

    fn string(&mut self, multiline_allowed: bool) -> Result<String, Error> {
        let quote = self.take().ok_or(Error::Invalid)?;
        let triple = if quote == '"' { "\"\"\"" } else { "'''" };
        let multi = self.input[self.offset - 1..].starts_with(triple);
        if multi {
            if !multiline_allowed {
                return Err(Error::Invalid);
            }
            self.offset += 2;
        }
        let mut result = String::new();
        while let Some(ch) = self.take() {
            if ch == quote {
                if !multi {
                    return Ok(result);
                }
                if self.input[self.offset..].starts_with(&triple[..2]) {
                    self.offset += 2;
                    for _ in 0..2 {
                        if self.one(quote) {
                            result.push(quote);
                        }
                    }
                    return Ok(result);
                }
            }
            if !multi && matches!(ch, '\r' | '\n') {
                return Err(Error::Invalid);
            }
            if ch == '\\' && quote == '"' {
                let escaped = self.take().ok_or(Error::Invalid)?;
                match escaped {
                    '"' | '\\' => result.push(escaped),
                    'n' => result.push('\n'),
                    'r' => result.push('\r'),
                    't' => result.push('\t'),
                    'b' => result.push('\u{8}'),
                    'f' => result.push('\u{c}'),
                    'u' | 'U' => result.push(self.unicode(escaped)?),
                    '\n' | '\r' if multi => self.space(true),
                    ' ' | '\t' if multi => {
                        self.space(false);
                        if !matches!(self.take(), Some('\r' | '\n')) {
                            return Err(Error::Invalid);
                        }
                        self.space(true);
                    }
                    _ => return Err(Error::Invalid),
                }
            } else {
                result.push(ch);
            }
        }
        Err(Error::Invalid)
    }

    fn unicode(&mut self, escape: char) -> Result<char, Error> {
        let mut n = 0;
        for _ in 0..if escape == 'u' { 4 } else { 8 } {
            n = n * 16
                + self
                    .take()
                    .and_then(|c| c.to_digit(16))
                    .ok_or(Error::Invalid)?;
        }
        char::from_u32(n).ok_or(Error::Invalid)
    }
}

fn number(value: &str) -> bool {
    for (prefix, radix) in [("0x", 16), ("0o", 8), ("0b", 2)] {
        if let Some(digits) = value.strip_prefix(prefix) {
            return !digits.is_empty()
                && digits
                    .split('_')
                    .all(|part| !part.is_empty() && part.chars().all(|c| c.is_digit(radix)));
        }
    }
    let unsigned = value.strip_prefix(['+', '-']).unwrap_or(value);
    let (mantissa, exponent) = match unsigned.split_once(['e', 'E']) {
        Some((first, exp)) => (first, Some(exp.strip_prefix(['+', '-']).unwrap_or(exp))),
        None => (unsigned, None),
    };
    let (integer, fraction) = mantissa
        .split_once('.')
        .map_or((mantissa, None), |(a, b)| (a, Some(b)));
    let digits = |text: &str| {
        text.split('_')
            .all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()))
    };
    digits(integer)
        && (integer == "0" || !integer.starts_with('0'))
        && fraction.map_or(true, digits)
        && exponent.map_or(true, digits)
}
