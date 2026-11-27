use std::collections::HashSet;
use std::path::Path;
use std::sync::Mutex;

use rusqlite::{params, Connection, OpenFlags};
use thiserror::Error;
use tokio_util::sync::CancellationToken;

#[derive(Debug, Error)]
pub enum DictionaryError {
    #[error("sqlite error: {0}")]
    Sqlite(#[from] rusqlite::Error),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DictionaryEntry {
    pub term: String,
    pub phonetic: String,
    pub translation: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DictionaryKind {
    Exact,
    Inflected,
    Phrase,
    Components,
    Suggestion,
    Missing,
}

impl DictionaryKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Exact => "exact",
            Self::Inflected => "inflected",
            Self::Phrase => "phrase",
            Self::Components => "components",
            Self::Suggestion => "suggestion",
            Self::Missing => "missing",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DictionaryResult {
    pub entries: Vec<DictionaryEntry>,
    pub kind: DictionaryKind,
}

impl DictionaryResult {
    pub fn note(&self) -> &'static str {
        match self.kind {
            DictionaryKind::Exact => "离线词典 · 常规释义，未结合上下文消歧",
            DictionaryKind::Inflected => "离线词典 · 已还原词形，释义对应下方词条",
            DictionaryKind::Phrase => "离线词典 · 匹配到短语，可能只覆盖部分选文",
            DictionaryKind::Components => "离线词典 · 以下是词组与单词释义，不是整句翻译",
            DictionaryKind::Suggestion => "离线词典 · 可能存在拼写错误，请核对建议词条",
            DictionaryKind::Missing => "离线词典未收录这段文字，可尝试缩短选区。",
        }
    }

    pub fn text(&self) -> String {
        let Some(first) = self.entries.first() else {
            return String::new();
        };
        if self.entries.len() == 1 {
            let lines: Vec<&str> = first
                .translation
                .split('\n')
                .filter(|l| !l.is_empty())
                .collect();
            let head = lines.first().copied().unwrap_or(&first.translation);
            let phonetic = if first.phonetic.is_empty() {
                String::new()
            } else {
                format!(" /{}/", first.phonetic)
            };
            let rest = if lines.len() > 1 {
                format!("\n{}", lines[1..].join("\n"))
            } else {
                String::new()
            };
            format!("{head}\n\n{}{phonetic}{rest}", first.term)
        } else {
            self.entries
                .iter()
                .map(|e| format!("{}\n{}", e.term, e.translation))
                .collect::<Vec<_>>()
                .join("\n\n")
        }
    }
}

/// Read-only connection with a 2 MB page cache and no full-table preload.
pub struct OfflineDictionary {
    conn: Mutex<Connection>,
}

impl OfflineDictionary {
    pub fn open(path: impl AsRef<Path>) -> Result<Self, DictionaryError> {
        let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let conn = Connection::open_with_flags(path, flags)?;
        conn.execute_batch("PRAGMA query_only=ON; PRAGMA cache_size=-2048; PRAGMA mmap_size=0;")?;
        Ok(Self {
            conn: Mutex::new(conn),
        })
    }

    pub fn normalize(text: &str) -> String {
        let lower = text
            .to_lowercase()
            .replace('’', "'")
            .replace('‘', "'")
            .replace('–', "-")
            .replace('—', "-");
        let joined: String = lower.split_whitespace().collect::<Vec<_>>().join(" ");
        joined
            .trim_matches(|c: char| " .,!?:;\"()[]{}".contains(c))
            .to_string()
    }

    fn rows(&self, conn: &Connection, sql: &str, args: &[&str], limit: usize) -> Vec<DictionaryEntry> {
        let Ok(mut stmt) = conn.prepare_cached(sql) else {
            return Vec::new();
        };
        let Ok(mapped) = stmt.query_map(rusqlite::params_from_iter(args.iter()), |row| {
            let term: String = row.get(0)?;
            let phonetic: String = row.get(1)?;
            let translation: String = row.get(2)?;
            let capped: String = translation.chars().take(1800).collect();
            Ok(DictionaryEntry {
                term,
                phonetic,
                translation: capped,
            })
        }) else {
            return Vec::new();
        };
        mapped.take(limit).filter_map(Result::ok).collect()
    }

    fn exact(&self, conn: &Connection, text: &str) -> Vec<DictionaryEntry> {
        self.rows(
            conn,
            "SELECT term,phonetic,translation FROM entries WHERE normalized=?1 ORDER BY rank LIMIT 3",
            &[text],
            3,
        )
    }

    fn forms(&self, conn: &Connection, text: &str) -> Vec<DictionaryEntry> {
        self.rows(
            conn,
            "SELECT e.term,e.phonetic,e.translation FROM forms f JOIN entries e ON e.id=f.entry_id WHERE f.form=?1 ORDER BY e.rank LIMIT 3",
            &[text],
            3,
        )
    }

    fn variants(&self, conn: &Connection, word: &str) -> Vec<String> {
        let mut result = vec![word.to_string()];
        let mut add = |val: String| {
            if !val.is_empty() && !result.contains(&val) {
                result.push(val);
            }
        };
        for entry in self.forms(conn, word) {
            add(Self::normalize(&entry.term));
        }
        if let Some(stem) = word.strip_suffix("'s") {
            add(stem.to_string());
        }
        if let Some(stem) = word.strip_suffix("s'") {
            add(stem.to_string());
        }
        // Rules are only accepted if the resulting headword exists; suggestions are labelled.
        let mut guesses: Vec<String> = Vec::new();
        let char_count = word.chars().count();
        if char_count > 4 {
            if let Some(stem) = word.strip_suffix("ies") {
                guesses.push(format!("{stem}y"));
            }
            if let Some(stem) = word.strip_suffix("ing") {
                guesses.push(stem.to_string());
                guesses.push(format!("{stem}e"));
                let chars: Vec<char> = stem.chars().collect();
                if chars.len() > 2 && chars[chars.len() - 1] == chars[chars.len() - 2] {
                    let shortened: String = chars[..chars.len() - 1].iter().collect();
                    guesses.push(shortened);
                }
            }
        }
        if char_count > 3 {
            if let Some(stem) = word.strip_suffix("ed") {
                guesses.push(stem.to_string());
                guesses.push(format!("{stem}e"));
                if let Some(s1) = word.strip_suffix('d') {
                    guesses.push(s1.to_string());
                }
            }
            if let Some(stem) = word.strip_suffix("es") {
                guesses.push(stem.to_string());
            }
        }
        if char_count > 2 {
            if let Some(stem) = word.strip_suffix('s') {
                guesses.push(stem.to_string());
            }
        }
        for guess in guesses {
            if !self.exact(conn, &guess).is_empty() {
                add(guess);
            }
        }
        result.truncate(5);
        result
    }

    fn match_phrase(&self, conn: &Connection, words: &[&str]) -> Option<(DictionaryEntry, bool)> {
        let original = words.join(" ");
        if let Some(entry) = self.exact(conn, &original).into_iter().next() {
            return Some((entry, false));
        }
        let mut candidates = vec![String::new()];
        for word in words {
            let vars = self.variants(conn, word);
            let mut next = Vec::new();
            for prefix in &candidates {
                for v in &vars {
                    if prefix.is_empty() {
                        next.push(v.clone());
                    } else {
                        next.push(format!("{prefix} {v}"));
                    }
                    if next.len() >= 96 {
                        break;
                    }
                }
                if next.len() >= 96 {
                    break;
                }
            }
            candidates = next;
        }
        for candidate in candidates {
            if candidate != original {
                if let Some(entry) = self.exact(conn, &candidate).into_iter().next() {
                    return Some((entry, true));
                }
            }
        }
        None
    }

    pub fn lookup(&self, input: &str) -> DictionaryResult {
        self.lookup_cancellable(input, &CancellationToken::new())
    }

    pub fn lookup_cancellable(&self, input: &str, cancel: &CancellationToken) -> DictionaryResult {
        let clipped: String = input.chars().take(1000).collect();
        let text = Self::normalize(&clipped);
        if cancel.is_cancelled() || text.is_empty() {
            return DictionaryResult {
                entries: Vec::new(),
                kind: DictionaryKind::Missing,
            };
        }

        let conn = self.conn.lock().expect("dictionary mutex poisoned");

        let direct = self.exact(&conn, &text);
        if !direct.is_empty() {
            return DictionaryResult {
                entries: direct,
                kind: DictionaryKind::Exact,
            };
        }

        let inflected = self.forms(&conn, &text);
        if !inflected.is_empty() {
            return DictionaryResult {
                entries: inflected.into_iter().take(2).collect(),
                kind: DictionaryKind::Inflected,
            };
        }

        let words: Vec<&str> = text
            .split(|c: char| !c.is_alphabetic() && c != '\'' && c != '-')
            .filter(|s| !s.is_empty())
            .take(24)
            .collect();
        if words.is_empty() {
            return DictionaryResult {
                entries: Vec::new(),
                kind: DictionaryKind::Missing,
            };
        }

        if words.len() <= 6 {
            if let Some((entry, changed)) = self.match_phrase(&conn, &words) {
                return DictionaryResult {
                    entries: vec![entry],
                    kind: if changed {
                        DictionaryKind::Inflected
                    } else {
                        DictionaryKind::Exact
                    },
                };
            }
        }

        // Separable phrasal verbs: "turned it down" → "turn down". Never discard arbitrary words.
        if words.len() == 3
            && matches!(words[1], "it" | "them" | "me" | "him" | "her" | "us" | "you")
        {
            if let Some((entry, _)) = self.match_phrase(&conn, &[words[0], words[2]]) {
                return DictionaryResult {
                    entries: vec![entry],
                    kind: DictionaryKind::Phrase,
                };
            }
        }

        let stop: HashSet<&'static str> = [
            "a", "an", "the", "i", "you", "he", "she", "it", "we", "they", "is", "are", "was",
            "were", "be", "to", "of", "and", "in", "on", "this", "that", "for",
        ]
        .into_iter()
        .collect();

        let mut entries: Vec<DictionaryEntry> = Vec::new();
        let mut index = 0usize;
        let mut phrase = false;

        while index < words.len() && entries.len() < 5 && !cancel.is_cancelled() {
            let mut matched = false;
            let maximum = 6.min(words.len() - index);
            if maximum >= 2 {
                for length in (2..=maximum).rev() {
                    if let Some((entry, _)) =
                        self.match_phrase(&conn, &words[index..index + length])
                    {
                        if !entries.contains(&entry) {
                            entries.push(entry);
                        }
                        index += length;
                        matched = true;
                        phrase = true;
                        break;
                    }
                }
            }
            if matched {
                continue;
            }
            let word = words[index];
            if words.len() == 1 || !stop.contains(word) {
                for variant in self.variants(&conn, word) {
                    if let Some(entry) = self.exact(&conn, &variant).into_iter().next() {
                        if !entries.contains(&entry) {
                            entries.push(entry);
                        }
                        break;
                    }
                }
            }
            index += 1;
        }

        if !entries.is_empty() {
            let kind = if words.len() == 1 {
                DictionaryKind::Inflected
            } else if phrase && entries.len() == 1 {
                DictionaryKind::Phrase
            } else {
                DictionaryKind::Components
            };
            return DictionaryResult { entries, kind };
        }

        // Bounded spelling candidates, indexed prefix range, never silently treated as an exact answer.
        let text_len = text.chars().count();
        if words.len() == 1 && (4..=24).contains(&text_len) {
            let mut candidates: Vec<DictionaryEntry> = Vec::new();
            let mut letters: Vec<char> = text.chars().collect();
            for i in 0..letters.len().saturating_sub(1) {
                letters.swap(i, i + 1);
                let swapped: String = letters.iter().collect();
                candidates.extend(self.exact(&conn, &swapped));
                letters.swap(i, i + 1);
            }
            let prefix: String = text.chars().take(2).collect();
            let upper = format!("{prefix}{{");
            let min_len = (text_len - 1) as i64;
            let max_len = (text_len + 1) as i64;
            if let Ok(mut stmt) = conn.prepare_cached(
                "SELECT term,phonetic,translation FROM entries WHERE normalized>=?1 AND normalized<?2 AND length(normalized) BETWEEN ?3 AND ?4 ORDER BY rank LIMIT 160",
            ) {
                if let Ok(mapped) = stmt.query_map(params![prefix, upper, min_len, max_len], |row| {
                    let translation: String = row.get(2)?;
                    Ok(DictionaryEntry {
                        term: row.get(0)?,
                        phonetic: row.get(1)?,
                        translation: translation.chars().take(1800).collect(),
                    })
                }) {
                    candidates.extend(mapped.take(160).filter_map(Result::ok));
                }
            }

            let mut suggestions: Vec<DictionaryEntry> = Vec::new();
            for entry in candidates {
                if Self::one_edit(&text, &Self::normalize(&entry.term))
                    && !suggestions.contains(&entry)
                {
                    suggestions.push(entry);
                    if suggestions.len() == 3 {
                        break;
                    }
                }
            }
            if !suggestions.is_empty() {
                return DictionaryResult {
                    entries: suggestions,
                    kind: DictionaryKind::Suggestion,
                };
            }
        }

        DictionaryResult {
            entries: Vec::new(),
            kind: DictionaryKind::Missing,
        }
    }

    fn one_edit(lhs: &str, rhs: &str) -> bool {
        let a: Vec<char> = lhs.chars().collect();
        let b: Vec<char> = rhs.chars().collect();
        if a.len().abs_diff(b.len()) > 1 {
            return false;
        }
        if a.len() == b.len() {
            let diff: Vec<usize> = (0..a.len()).filter(|&i| a[i] != b[i]).collect();
            if diff.len() <= 1 {
                return true;
            }
            return diff.len() == 2
                && diff[1] == diff[0] + 1
                && a[diff[0]] == b[diff[1]]
                && a[diff[1]] == b[diff[0]];
        }
        let (short, long) = if a.len() < b.len() { (&a, &b) } else { (&b, &a) };
        let mut i = 0usize;
        let mut j = 0usize;
        while i < short.len() && j < long.len() {
            if short[i] == long[j] {
                i += 1;
            }
            j += 1;
            if j - i > 1 {
                return false;
            }
        }
        true
    }
}
