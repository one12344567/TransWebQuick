use std::sync::Arc;

use presstrans_core::lookup::engine::{BoxFuture, TextSink};
use presstrans_core::{CompletionStream, DictionaryResult, LookupEngine, StreamError};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

fn stream_from_frames(
    frames: &[&str],
    trailing_err: Option<StreamError>,
) -> mpsc::Receiver<Result<Vec<u8>, StreamError>> {
    let (tx, rx) = mpsc::channel(frames.len() + 2);
    for frame in frames {
        let bytes = format!("data: {frame}\r\n\r\n").into_bytes();
        tx.try_send(Ok(bytes)).unwrap();
    }
    if let Some(err) = trailing_err {
        tx.try_send(Err(err)).unwrap();
    }
    rx
}

#[tokio::test]
async fn stream_interruption_and_cancellation_checks() {
    let content = r#"{"choices":[{"delta":{"content":"译文"}}]}"#;
    let content_with_usage = r#"{"choices":[{"delta":{"content":"译文"}}],"usage":{"prompt_tokens":2,"completion_tokens":1,"total_tokens":3}}"#;
    let stop = r#"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#;
    let length = r#"{"choices":[{"delta":{},"finish_reason":"length"}]}"#;
    let stats = r#"{"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":2,"total_tokens":7}}"#;

    let cancel = CancellationToken::new();
    let noop = |_: String| -> BoxFuture<'static, ()> { Box::pin(async {}) };

    for err_msg in ["timedOut", "networkConnectionLost"] {
        let mut rx = stream_from_frames(&[content, stop], Some(StreamError::Transport(err_msg.into())));
        let (final_text, usage) = CompletionStream::read(&mut rx, &cancel, noop)
            .await
            .expect("completed stop before transport error should succeed");
        assert_eq!(final_text, "译文");
        assert!(usage.is_none());

        let mut rx_incomplete =
            stream_from_frames(&[content], Some(StreamError::Transport(err_msg.into())));
        let err = CompletionStream::read(&mut rx_incomplete, &cancel, noop)
            .await
            .unwrap_err();
        assert_eq!(err, StreamError::Transport(err_msg.into()));
    }

    let mut rx = stream_from_frames(&[content, stop, stats, "invalid after usage"], None);
    let (final_text, usage) = CompletionStream::read(&mut rx, &cancel, noop)
        .await
        .unwrap();
    assert_eq!(final_text, "译文");
    assert_eq!(usage.unwrap().total, 7);

    let mut rx_preview = stream_from_frames(&[content_with_usage, stop, stats], None);
    let (preview_final, usage) = CompletionStream::read(&mut rx_preview, &cancel, noop)
        .await
        .unwrap();
    assert_eq!(preview_final, "译文");
    assert_eq!(usage.unwrap().total, 7);

    let mut rx_missing_final = stream_from_frames(
        &[content_with_usage, stop],
        Some(StreamError::Transport("timedOut".into())),
    );
    let (missing_text, usage) = CompletionStream::read(&mut rx_missing_final, &cancel, noop)
        .await
        .unwrap();
    assert_eq!(missing_text, "译文");
    assert!(usage.is_none());

    let mut rx_length = stream_from_frames(&[content, length, stats], None);
    let err = CompletionStream::read(&mut rx_length, &cancel, noop)
        .await
        .unwrap_err();
    assert_eq!(err, StreamError::Incomplete);

    // Cancel from precisely the UI handoff, before the next stage has a chance to start.
    let cancel1 = CancellationToken::new();
    let cancel1_emit = cancel1.clone();
    LookupEngine::run(
        &cancel1,
        || -> BoxFuture<'static, Option<DictionaryResult>> {
            panic!("Unexpected dictionary lookup");
        },
        Some(|_sink: TextSink| -> BoxFuture<'static, Result<(), String>> {
            Box::pin(async move {
                panic!("A cancelled loading callback must not start the provider");
            })
        }),
        move |_| -> BoxFuture<'static, ()> {
            let c = cancel1_emit.clone();
            Box::pin(async move {
                c.cancel();
            })
        },
    )
    .await;

    let cancel2 = CancellationToken::new();
    let cancel2_emit = Arc::new(cancel2.clone());
    LookupEngine::run(
        &cancel2,
        || -> BoxFuture<'static, Option<DictionaryResult>> {
            panic!("Cancellation must skip dictionary reference");
        },
        Some(|sink: TextSink| -> BoxFuture<'static, Result<(), String>> {
            Box::pin(async move {
                sink("译文".to_string()).await;
                Ok(())
            })
        }),
        move |update| -> BoxFuture<'static, ()> {
            let c = Arc::clone(&cancel2_emit);
            Box::pin(async move {
                if update.complete {
                    c.cancel();
                }
            })
        },
    )
    .await;
}
