#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CapturedContext {
    pub selection: String,
    pub context: String,
    pub source_app: String,
    pub limited: bool,
}

pub struct ContextBuilder;

impl ContextBuilder {
    pub fn make(
        selection: &str,
        surrounding: Option<&str>,
        source_app: &str,
    ) -> Option<CapturedContext> {
        let selected = selection.trim();
        if selected.is_empty() || selected.chars().count() > 1000 {
            return None;
        }
        let Some(surrounding) = surrounding else {
            return Some(CapturedContext {
                selection: selected.to_string(),
                context: selected.to_string(),
                source_app: source_app.to_string(),
                limited: true,
            });
        };
        let Some(byte_start) = surrounding.find(selected) else {
            return Some(CapturedContext {
                selection: selected.to_string(),
                context: selected.to_string(),
                source_app: source_app.to_string(),
                limited: true,
            });
        };
        let byte_end = byte_start + selected.len();

        let before_full = &surrounding[..byte_start];
        let before: String = before_full
            .chars()
            .rev()
            .take(600)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect();

        let after_full = &surrounding[byte_end..];
        let after: String = after_full.chars().take(1200).collect();

        let limited = before.trim().is_empty() && after.trim().is_empty();
        let mut context = String::with_capacity(before.len() + selected.len() + after.len());
        context.push_str(&before);
        context.push_str(selected);
        context.push_str(&after);

        Some(CapturedContext {
            selection: selected.to_string(),
            context,
            source_app: source_app.to_string(),
            limited,
        })
    }
}

pub struct AnswerParts;

impl AnswerParts {
    pub fn split(text: &str) -> (String, String) {
        let normalized = text.replace("\r\n", "\n");
        let Some(idx) = normalized.find("\n\n") else {
            return (normalized, String::new());
        };
        let meaning = normalized[..idx].to_string();
        let explanation = normalized[idx + 2..].trim().to_string();
        (meaning, explanation)
    }
}

#[derive(Debug, Default)]
pub struct SSEParser {
    data: Vec<String>,
}

impl SSEParser {
    pub fn new() -> Self {
        Self { data: Vec::new() }
    }

    pub fn line(&mut self, line: &str) -> Option<String> {
        if line.is_empty() {
            if self.data.is_empty() {
                return None;
            }
            let joined = self.data.join("\n");
            self.data.clear();
            return Some(joined);
        }
        if let Some(rest) = line.strip_prefix("data:") {
            let value = rest.strip_prefix(' ').unwrap_or(rest);
            self.data.push(value.to_string());
        }
        None
    }
}
