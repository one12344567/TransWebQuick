use std::sync::Arc;

use presstrans_core::lookup::engine::{BoxFuture, TextSink};
use presstrans_core::{
    AnswerParts, ContextBuilder, DictionaryKind, LookupEngine, LookupUpdate, OfflineDictionary,
    HighlightGeometry, Point, PressGesture, Rect, SSEParser, ServiceEndpoint, TextTarget,
    TranslationPolicy,
};
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;

#[test]
fn highlight_geometry_and_policy_and_gesture_and_context() {
    let converted = HighlightGeometry::app_kit_rect(Rect::new(-300.0, 200.0, 35.0, 18.0), 900.0);
    assert_eq!(converted, Rect::new(-300.0, 682.0, 35.0, 18.0));

    let aligned = HighlightGeometry::aligned(Rect::new(12.2, 30.3, 18.1, 15.2), 2.0).unwrap();
    assert_eq!(aligned, Rect::new(12.0, 30.0, 18.5, 15.5));
    assert!(HighlightGeometry::aligned(Rect::new(0.0, 0.0, 0.0, 18.0), 2.0).is_none());

    let fragments = HighlightGeometry::lines(&[
        Rect::new(20.0, 10.0, 8.0, 18.0),
        Rect::new(28.0, 10.0, 9.0, 18.0),
        Rect::new(20.0, 32.0, 8.0, 18.0),
    ]);
    assert_eq!(fragments.len(), 2);
    assert_eq!(fragments[0].width, 17.0);
    assert_eq!(fragments[1].height, 18.0);

    let policy = TranslationPolicy::new("Japanese", "French", true, "Korean").prompt();
    assert!(policy.contains("Japanese") && policy.contains("French") && policy.contains("Korean"));
    assert!(policy.contains("first translate it into alternateLanguage"));
    assert!(TranslationPolicy::default()
        .prompt()
        .contains("do not force a translation"));

    assert_eq!(
        ServiceEndpoint::completion_url("https://api.deepseek.com/")
            .unwrap()
            .as_str(),
        "https://api.deepseek.com/chat/completions"
    );
    assert_eq!(
        ServiceEndpoint::completion_url("https://host.example/v1/chat/completions/")
            .unwrap()
            .path(),
        "/v1/chat/completions"
    );
    assert_eq!(
        ServiceEndpoint::completion_url("https://host.example/compatible-mode/v1")
            .unwrap()
            .path(),
        "/compatible-mode/v1/chat/completions"
    );
    assert!(ServiceEndpoint::completion_url("http://127.0.0.1:1234/v1").is_some());
    for invalid in [
        "http://example.com/v1",
        "https://key@example.com",
        "https://example.com?key=secret",
        "file:///tmp/key",
        "",
    ] {
        assert!(
            ServiceEndpoint::completion_url(invalid).is_none(),
            "expected invalid URL to fail: {invalid}"
        );
    }

    for sample in ["résumé", "中文术语", "日本語", "안녕하세요", "مرحبا", "🙂"] {
        let matched = TextTarget::range_at_utf16(sample, 0);
        assert!(matched.is_some() && matched.unwrap().1 > 0, "sample: {sample}");
    }
    assert!(TextTarget::range_at_utf16("hello world", 5).is_none());
    assert!(TextTarget::range_at_utf16("hello", 100).is_none());

    let mut gesture = PressGesture::new();
    gesture.down(Point::ZERO, 1, 1.0);
    assert!(gesture.pressure(200.0, 1.1).is_none());
    assert_eq!(gesture.pressure(500.0, 1.2), Some(Point::ZERO));
    assert!(gesture.pressure(600.0, 1.3).is_none());
    gesture.down(Point::ZERO, 2, 2.0);
    assert!(gesture.pressure(700.0, 2.1).is_none());
    gesture.down(Point::ZERO, 1, 3.0);
    gesture.move_to(Point::new(30.0, 0.0));
    assert!(gesture.pressure(700.0, 3.1).is_none());
    gesture.down(Point::ZERO, 1, 4.0);
    assert!(gesture.pressure(700.0, 5.0).is_none());
    gesture.down(Point::ZERO, 1, 6.0);
    gesture.up();
    assert!(gesture.pressure(700.0, 6.1).is_none());

    let text = format!(
        "{}DM limits{}",
        "a".repeat(10_000),
        "b".repeat(10_000)
    );
    let result = ContextBuilder::make("DM limits", Some(&text), "Test").unwrap();
    assert!(result.context.contains("DM limits"));
    assert_eq!(result.context.chars().count(), 1809);
    assert!(!result.limited);
    assert!(ContextBuilder::make("DM", Some("Other text"), "Test")
        .unwrap()
        .limited);
    assert!(ContextBuilder::make(" ", None, "Test").is_none());
    assert!(ContextBuilder::make(&"a".repeat(1001), None, "Test").is_none());

    let parts = AnswerParts::split("私信额度\r\n\r\n没有说明具体额度。");
    assert_eq!(parts.0, "私信额度");
    assert_eq!(parts.1, "没有说明具体额度。");

    let mut parser = SSEParser::new();
    assert!(parser.line("data: 中文").is_none());
    assert!(parser.line("data: 第二行").is_none());
    assert_eq!(parser.line("").as_deref(), Some("中文\n第二行"));
    assert!(parser.line(": heartbeat").is_none());
    assert!(parser.line("").is_none());
    assert!(parser.line("data: [DONE]").is_none());
    assert_eq!(parser.line("").as_deref(), Some("[DONE]"));
}

#[tokio::test]
async fn optional_live_dictionary_and_lookup_pipeline() {
    let Ok(path) = std::env::var("PRESSTRANS_DICTIONARY") else {
        return;
    };
    let dictionary = Arc::new(OfflineDictionary::open(&path).expect("open dictionary"));
    let long_unrecognized = "unrecognized ".repeat(80);
    let cases = [
        "BOOK",
        "  book!  ",
        "taking off",
        "took off",
        "turned it down",
        "looked after",
        "children",
        "books",
        "recieve",
        "DM limits",
        "That’s a hill to die on.",
        "zzzzxxyy",
        "",
        long_unrecognized.as_str(),
    ];

    for input in cases {
        let result = dictionary.lookup(input);
        if input == "BOOK" || input == "  book!  " {
            assert_eq!(result.kind, DictionaryKind::Exact);
            assert_eq!(
                result.entries.first().map(|e| e.term.to_lowercase()),
                Some("book".to_string())
            );
        }
        if input == "took off" {
            assert!(result.entries.iter().any(|e| e.term == "take off"));
        }
        if input == "turned it down" {
            assert_eq!(result.kind, DictionaryKind::Phrase);
            assert_eq!(result.entries.first().map(|e| e.term.as_str()), Some("turn down"));
        }
        if input == "looked after" {
            assert_eq!(result.entries.first().map(|e| e.term.as_str()), Some("look after"));
        }
        if input == "recieve" {
            assert_eq!(result.kind, DictionaryKind::Suggestion);
            assert!(result.entries.iter().any(|e| e.term == "receive"));
        }
        if input == "zzzzxxyy" || input.is_empty() {
            assert_eq!(result.kind, DictionaryKind::Missing);
            assert!(result.entries.is_empty());
        }
        assert!(result.entries.len() <= 5);
    }

    let events: Arc<Mutex<Vec<LookupUpdate>>> = Arc::new(Mutex::new(Vec::new()));
    let cancel = CancellationToken::new();

    {
        let dict = Arc::clone(&dictionary);
        let ev = Arc::clone(&events);
        LookupEngine::run(
            &cancel,
            move || -> BoxFuture<'static, _> {
                let dict = Arc::clone(&dict);
                Box::pin(async move { Some(dict.lookup("book")) })
            },
            None::<fn(TextSink) -> BoxFuture<'static, Result<(), String>>>,
            move |u| -> BoxFuture<'static, ()> {
                let ev = Arc::clone(&ev);
                Box::pin(async move {
                    ev.lock().await.push(u);
                })
            },
        )
        .await;
    }
    {
        let updates = events.lock().await;
        assert_eq!(updates.len(), 1);
        assert!(updates[0].offline && updates[0].complete && !updates[0].loading);
    }

    events.lock().await.clear();
    {
        let dict = Arc::clone(&dictionary);
        let ev = Arc::clone(&events);
        LookupEngine::run(
            &cancel,
            move || -> BoxFuture<'static, _> {
                let dict = Arc::clone(&dict);
                Box::pin(async move { Some(dict.lookup("book")) })
            },
            Some(|sink: TextSink| -> BoxFuture<'static, Result<(), String>> {
                Box::pin(async move {
                    sink("不完整的在线输出".to_string()).await;
                    Err("failed".to_string())
                })
            }),
            move |u| -> BoxFuture<'static, ()> {
                let ev = Arc::clone(&ev);
                Box::pin(async move {
                    ev.lock().await.push(u);
                })
            },
        )
        .await;
    }
    {
        let updates = events.lock().await;
        assert_eq!(updates.len(), 3);
        assert!(!updates[0].offline && updates[0].text.is_empty() && updates[0].loading);
        assert!(!updates[1].offline);
        let fallback = dictionary.lookup("book");
        let last = updates.last().unwrap();
        assert!(last.offline && last.complete && !last.loading && last.text == fallback.text());
    }

    events.lock().await.clear();
    {
        let dict = Arc::clone(&dictionary);
        let ev = Arc::clone(&events);
        LookupEngine::run(
            &cancel,
            move || -> BoxFuture<'static, _> {
                let dict = Arc::clone(&dict);
                Box::pin(async move { Some(dict.lookup("book")) })
            },
            Some(|sink: TextSink| -> BoxFuture<'static, Result<(), String>> {
                Box::pin(async move {
                    sink("书\n\n这里用作名词。".to_string()).await;
                    Ok(())
                })
            }),
            move |u| -> BoxFuture<'static, ()> {
                let ev = Arc::clone(&ev);
                Box::pin(async move {
                    ev.lock().await.push(u);
                })
            },
        )
        .await;
    }
    {
        let updates = events.lock().await;
        let last = updates.last().unwrap();
        assert_eq!(last.text, "书\n\n这里用作名词。");
        assert!(last.complete && !last.offline);
        assert!(updates.iter().all(|u| !u.offline));
        assert!(updates.first().unwrap().text.is_empty());
        assert_eq!(
            last.reference
                .as_ref()
                .and_then(|r| r.entries.first())
                .map(|e| e.term.as_str()),
            Some("book")
        );
    }
}
