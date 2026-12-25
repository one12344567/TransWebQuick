use serde_json::Value;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TokenUsage {
    pub input: u64,
    pub output: u64,
    pub total: u64,
    pub cached: Option<u64>,
    pub reasoning: Option<u64>,
}

impl TokenUsage {
    pub fn new(
        input: u64,
        output: u64,
        total: u64,
        cached: Option<u64>,
        reasoning: Option<u64>,
    ) -> Self {
        Self {
            input,
            output,
            total,
            cached,
            reasoning,
        }
    }

    /// Provider counters are snapshots, never deltas. Missing usage is unknown, not zero.
    pub fn parse(value: &Value) -> Option<Self> {
        let obj = value.as_object()?;
        fn count(v: Option<&Value>) -> Option<u64> {
            let Value::Number(n) = v? else {
                return None;
            };
            if let Some(u) = n.as_u64() {
                return (u <= 1_000_000_000).then_some(u);
            }
            if let Some(i) = n.as_i64() {
                return (0..=1_000_000_000).contains(&i).then_some(i as u64);
            }
            let f = n.as_f64()?;
            if f.is_finite() && (0.0..=1_000_000_000.0).contains(&f) && f.fract() == 0.0 {
                Some(f as u64)
            } else {
                None
            }
        }

        let input = count(obj.get("prompt_tokens")).or_else(|| count(obj.get("input_tokens")))?;
        let output =
            count(obj.get("completion_tokens")).or_else(|| count(obj.get("output_tokens")))?;
        let total = count(obj.get("total_tokens")).unwrap_or(input + output);
        if total < input || total < output {
            return None;
        }
        let prompt = obj.get("prompt_tokens_details").and_then(Value::as_object);
        let input_details = obj.get("input_tokens_details").and_then(Value::as_object);
        let completion = obj.get("completion_tokens_details").and_then(Value::as_object);
        let cached = count(obj.get("prompt_cache_hit_tokens"))
            .or_else(|| prompt.and_then(|p| count(p.get("cached_tokens"))))
            .or_else(|| input_details.and_then(|p| count(p.get("cached_tokens"))))
            .filter(|&c| c <= input);
        let reasoning = completion
            .and_then(|c| count(c.get("reasoning_tokens")))
            .filter(|&r| r <= output);
        Some(Self {
            input,
            output,
            total,
            cached,
            reasoning,
        })
    }
}

/// Decodes usage before choices so OpenAI's empty-choices usage chunk is retained.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompletionChunk {
    pub content: Option<String>,
    pub finish_reason: Option<String>,
    pub usage: Option<TokenUsage>,
}

impl CompletionChunk {
    pub fn parse(data: &str) -> Result<Self, serde_json::Error> {
        let root: Value = serde_json::from_str(data)?;
        let Some(obj) = root.as_object() else {
            return Err(serde::de::Error::custom("expected JSON object"));
        };
        let usage = obj.get("usage").and_then(TokenUsage::parse);
        let choice = obj
            .get("choices")
            .and_then(Value::as_array)
            .and_then(|arr| arr.first())
            .and_then(Value::as_object);
        let content = choice
            .and_then(|c| c.get("delta"))
            .and_then(Value::as_object)
            .and_then(|d| d.get("content"))
            .and_then(Value::as_str)
            .map(ToString::to_string);
        let finish_reason = choice
            .and_then(|c| c.get("finish_reason"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string);
        Ok(Self {
            content,
            finish_reason,
            usage,
        })
    }
}
