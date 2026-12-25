use presstrans_core::{CompletionChunk, TokenUsage, UsageLedger, UsageRecord};
use serde_json::json;

#[test]
fn usage_parsing_and_ledger_checks() {
    let deepseek = CompletionChunk::parse(
        r#"{"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":100,"completion_tokens":25,"total_tokens":125,"prompt_cache_hit_tokens":64}}"#,
    )
    .unwrap();
    assert_eq!(deepseek.finish_reason.as_deref(), Some("stop"));
    assert_eq!(deepseek.usage.unwrap().total, 125);
    assert_eq!(deepseek.usage.unwrap().cached, Some(64));

    let openai = CompletionChunk::parse(
        r#"{"choices":[],"usage":{"prompt_tokens":80,"completion_tokens":20,"total_tokens":100,"prompt_tokens_details":{"cached_tokens":32},"completion_tokens_details":{"reasoning_tokens":5}}}"#,
    )
    .unwrap();
    assert!(openai.content.is_none());
    assert_eq!(openai.usage.unwrap().cached, Some(32));
    assert_eq!(openai.usage.unwrap().reasoning, Some(5));

    let partial =
        CompletionChunk::parse(r#"{"choices":[{"delta":{"content":"hello"}}],"usage":null}"#)
            .unwrap();
    assert_eq!(partial.content.as_deref(), Some("hello"));
    assert!(partial.usage.is_none());

    // Empty finish_reason string from relays/proxies must be treated as None.
    let empty_finish = CompletionChunk::parse(
        r#"{"choices":[{"delta":{"content":"hi"},"finish_reason":""}],"usage":null}"#,
    )
    .unwrap();
    assert_eq!(empty_finish.content.as_deref(), Some("hi"));
    assert!(empty_finish.finish_reason.is_none());

    // Responses-style input_tokens/output_tokens fallback and cached details.
    let alt_usage = TokenUsage::parse(&json!({
        "input_tokens": 120,
        "output_tokens": 30,
        "input_tokens_details": { "cached_tokens": 48 }
    }))
    .unwrap();
    assert_eq!(alt_usage.input, 120);
    assert_eq!(alt_usage.output, 30);
    assert_eq!(alt_usage.total, 150);
    assert_eq!(alt_usage.cached, Some(48));

    assert!(TokenUsage::parse(&json!({"prompt_tokens": false, "completion_tokens": 1})).is_none());
    assert!(TokenUsage::parse(&json!({"prompt_tokens": -1, "completion_tokens": 1})).is_none());
    assert!(TokenUsage::parse(&json!({"prompt_tokens": "100", "completion_tokens": 1})).is_none());
    assert!(TokenUsage::parse(&json!({"prompt_tokens": 1.5, "completion_tokens": 1})).is_none());
    assert_eq!(
        TokenUsage::parse(&json!({"prompt_tokens": 0, "completion_tokens": 0}))
            .unwrap()
            .total,
        0
    );

    let dir = std::env::temp_dir().join(format!("presstrans-usage-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    let db_path = dir.join("usage.sqlite");

    let today_start = 1_700_000_000.0_f64;
    let ledger = UsageLedger::open(&db_path).unwrap();
    let first = UsageRecord::with_timestamp(today_start + 10.0, "DeepSeek", "test-model", false, "running", None);
    ledger.save(&first).unwrap();

    let mut finished = first.clone();
    finished.status = "completed".to_string();
    finished.usage = deepseek.usage;
    ledger.save(&finished).unwrap();
    ledger.save(&finished).unwrap(); // Idempotent upsert on completion replay

    ledger
        .save(&UsageRecord::with_timestamp(
            today_start + 20.0,
            "Custom",
            "test",
            true,
            "cancelled",
            None,
        ))
        .unwrap();
    ledger
        .save(&UsageRecord::with_timestamp(
            today_start + 30.0,
            "OpenAI",
            "test",
            false,
            "failed",
            openai.usage,
        ))
        .unwrap();

    let mut page = ledger.page(0, 50, today_start).unwrap();
    assert_eq!(page.count, 3);
    assert_eq!(page.total, 225);
    assert_eq!(page.today, 225);
    assert_eq!(page.unknown, 1);
    assert_eq!(page.records.first().unwrap().status, "failed");

    ledger
        .save(&UsageRecord::with_timestamp(
            today_start - 10.0,
            "DeepSeek",
            "yesterday",
            false,
            "completed",
            deepseek.usage,
        ))
        .unwrap();
    let pending = UsageRecord::with_timestamp(today_start + 40.0, "Custom", "pending", false, "running", None);
    ledger.save(&pending).unwrap();

    drop(ledger);
    let ledger = UsageLedger::open(&db_path).unwrap();
    page = ledger.page(0, 50, today_start).unwrap();
    assert_eq!(page.count, 5);
    assert_eq!(page.total, 350);
    assert_eq!(page.today, 225);
    assert_eq!(page.unknown, 2);
    assert!(page
        .records
        .iter()
        .any(|r| r.id == pending.id && r.status == "interrupted"));

    let second = ledger.page(2, 2, today_start).unwrap();
    assert_eq!(second.records.len(), 2);
    assert_eq!(second.records[0].id, page.records[2].id);

    for _ in 0..995 {
        ledger
            .save(&UsageRecord::with_timestamp(
                today_start + 50.0,
                "DeepSeek",
                "deepseek-flash",
                false,
                "completed",
                deepseek.usage,
            ))
            .unwrap();
    }
    page = ledger.page(0, 50, today_start).unwrap();
    assert_eq!(page.count, 1000);
    assert_eq!(page.records.len(), 50);

    drop(ledger);
    let _ = std::fs::remove_dir_all(&dir);
}
