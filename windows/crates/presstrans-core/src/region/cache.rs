use std::collections::HashMap;
use std::sync::{LazyLock, Mutex};

use super::LayoutTextBlock;
use crate::lookup::TranslationPolicy;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CacheKey {
    pub normalized_source: String,
    pub effective_target_language: String,
    pub concise: bool,
}

impl CacheKey {
    pub fn new(
        source: &str,
        effective_target_language: impl Into<String>,
        concise: bool,
    ) -> Self {
        Self {
            normalized_source: RegionTranslationCache::normalize_source(source),
            effective_target_language: effective_target_language.into(),
            concise,
        }
    }
}

#[derive(Debug, Clone)]
struct Entry {
    value: String,
    stamp: u64,
}

#[derive(Debug)]
struct Inner {
    capacity: usize,
    entries: HashMap<CacheKey, Entry>,
    counter: u64,
}

/// Bounded in-memory LRU translation cache keyed by `(normalized_source, effective_target_language, concise)`.
pub struct RegionTranslationCache {
    inner: Mutex<Inner>,
}

static SHARED_CACHE: LazyLock<RegionTranslationCache> =
    LazyLock::new(|| RegionTranslationCache::new(512));

impl RegionTranslationCache {
    pub fn shared() -> &'static Self {
        &SHARED_CACHE
    }

    pub fn new(capacity: usize) -> Self {
        Self {
            inner: Mutex::new(Inner {
                capacity: capacity.max(1),
                entries: HashMap::new(),
                counter: 0,
            }),
        }
    }

    pub fn count(&self) -> usize {
        self.inner.lock().expect("cache mutex poisoned").entries.len()
    }

    pub fn get(&self, key: &CacheKey) -> Option<String> {
        let mut inner = self.inner.lock().expect("cache mutex poisoned");
        inner.counter = inner.counter.wrapping_add(1);
        let stamp = inner.counter;
        let entry = inner.entries.get_mut(key)?;
        entry.stamp = stamp;
        Some(entry.value.clone())
    }

    pub fn set(&self, value: impl Into<String>, key: CacheKey) {
        let value = value.into();
        if key.normalized_source.is_empty() || value.is_empty() {
            return;
        }
        let mut inner = self.inner.lock().expect("cache mutex poisoned");
        inner.counter = inner.counter.wrapping_add(1);
        let stamp = inner.counter;
        if !inner.entries.contains_key(&key) && inner.entries.len() >= inner.capacity {
            if let Some(oldest_key) = inner
                .entries
                .iter()
                .min_by_key(|(_, e)| e.stamp)
                .map(|(k, _)| k.clone())
            {
                inner.entries.remove(&oldest_key);
            }
        }
        inner.entries.insert(key, Entry { value, stamp });
    }

    pub fn clear(&self) {
        let mut inner = self.inner.lock().expect("cache mutex poisoned");
        inner.entries.clear();
        inner.counter = 0;
    }

    pub fn normalize_source(text: &str) -> String {
        text.split_whitespace().collect::<Vec<_>>().join(" ")
    }

    /// Resolves the single unified output language for an entire region before translating or caching.
    pub fn resolve_effective_target_language(
        blocks: &[LayoutTextBlock],
        policy: &TranslationPolicy,
    ) -> String {
        if !policy.same_language_translate || blocks.is_empty() {
            return policy.target_language.clone();
        }
        let target_is_chinese = policy.target_language.to_lowercase().contains("chinese")
            || policy.target_language.contains("中文");
        let all_pure_target = blocks.iter().all(|block| {
            let stripped = LayoutTextBlock::strip_bold_markers(&block.source);
            let text = stripped.trim();
            if text.is_empty() {
                return true;
            }
            let has_cjk = text.chars().any(|c| {
                let cp = c as u32;
                (0x4E00..=0x9FFF).contains(&cp) || (0x3400..=0x4DBF).contains(&cp)
            });
            if target_is_chinese {
                let ascii_word_count = text
                    .split(|c: char| !c.is_alphabetic())
                    .filter(|w| w.chars().count() >= 3 && w.is_ascii())
                    .count();
                has_cjk && ascii_word_count <= 2
            } else {
                !has_cjk
            }
        });
        if all_pure_target {
            policy.alternate_language.clone()
        } else {
            policy.target_language.clone()
        }
    }
}
