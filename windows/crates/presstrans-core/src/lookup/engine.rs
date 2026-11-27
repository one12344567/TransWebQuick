use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::time::{Duration, Instant};

use thiserror::Error;
use tokio::sync::{mpsc, Mutex};
use tokio_util::sync::CancellationToken;

use super::{DictionaryResult, SSEParser, StreamedAnswer};
use crate::usage::{CompletionChunk, TokenUsage};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LookupUpdate {
    pub text: String,
    pub note: String,
    pub message: String,
    pub loading: bool,
    pub complete: bool,
    pub offline: bool,
    pub reference: Option<DictionaryResult>,
}

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;
pub type TextSink = Arc<dyn Fn(String) -> BoxFuture<'static, ()> + Send + Sync>;

/// Online answers own the primary surface. Local results are references or an explicit failure fallback.
pub struct LookupEngine;

impl LookupEngine {
    pub async fn run<FLocal, FOnline, FEmit>(
        cancel: &CancellationToken,
        local: FLocal,
        online: Option<FOnline>,
        mut emit: FEmit,
    ) where
        FLocal: Fn() -> BoxFuture<'static, Option<DictionaryResult>> + Send + Sync,
        FOnline: FnOnce(TextSink) -> BoxFuture<'static, Result<(), String>> + Send,
        FEmit: FnMut(LookupUpdate) -> BoxFuture<'static, ()> + Send + 'static,
    {
        if cancel.is_cancelled() {
            return;
        }
        let Some(online) = online else {
            let result = local().await;
            if cancel.is_cancelled() {
                return;
            }
            emit(Self::local_update(result, "")).await;
            return;
        };

        emit(LookupUpdate {
            text: String::new(),
            note: String::new(),
            message: String::new(),
            loading: true,
            complete: false,
            offline: false,
            reference: None,
        })
        .await;
        if cancel.is_cancelled() {
            return;
        }

        let buffer = Arc::new(Mutex::new(String::new()));
        let emit_shared = Arc::new(Mutex::new(emit));

        let sink_buf = Arc::clone(&buffer);
        let sink_emit = Arc::clone(&emit_shared);
        let sink_cancel = cancel.clone();
        let sink: TextSink = Arc::new(move |text: String| {
            let sink_buf = Arc::clone(&sink_buf);
            let sink_emit = Arc::clone(&sink_emit);
            let sink_cancel = sink_cancel.clone();
            Box::pin(async move {
                if sink_cancel.is_cancelled() {
                    return;
                }
                {
                    let mut guard = sink_buf.lock().await;
                    *guard = text.clone();
                }
                if sink_cancel.is_cancelled() {
                    return;
                }
                let mut emit_guard = sink_emit.lock().await;
                (emit_guard)(LookupUpdate {
                    text,
                    note: String::new(),
                    message: String::new(),
                    loading: true,
                    complete: false,
                    offline: false,
                    reference: None,
                })
                .await;
            })
        });

        let online_res = online(sink).await;
        if cancel.is_cancelled() {
            return;
        }

        match online_res {
            Ok(()) => {
                let text = buffer.lock().await.clone();
                if cancel.is_cancelled() {
                    return;
                }
                if text.trim().is_empty() {
                    let result = local().await;
                    if cancel.is_cancelled() {
                        return;
                    }
                    let mut emit_guard = emit_shared.lock().await;
                    (emit_guard)(Self::local_update(
                        result,
                        "在线增强暂不可用，已回退离线词典。",
                    ))
                    .await;
                    return;
                }

                {
                    let mut emit_guard = emit_shared.lock().await;
                    (emit_guard)(LookupUpdate {
                        text: text.clone(),
                        note: String::new(),
                        message: String::new(),
                        loading: false,
                        complete: true,
                        offline: false,
                        reference: None,
                    })
                    .await;
                }
                // Fetch reference text after delivering the complete online answer, never before the request.
                if cancel.is_cancelled() {
                    return;
                }
                let reference = local().await;
                if cancel.is_cancelled() {
                    return;
                }
                if let Some(reference) = reference {
                    if !reference.entries.is_empty() {
                        let mut emit_guard = emit_shared.lock().await;
                        (emit_guard)(LookupUpdate {
                            text,
                            note: String::new(),
                            message: String::new(),
                            loading: false,
                            complete: true,
                            offline: false,
                            reference: Some(reference),
                        })
                        .await;
                    }
                }
            }
            Err(_) => {
                let result = local().await;
                if cancel.is_cancelled() {
                    return;
                }
                let mut emit_guard = emit_shared.lock().await;
                (emit_guard)(Self::local_update(
                    result,
                    "在线增强暂不可用，已回退离线词典。",
                ))
                .await;
            }
        }
    }

    fn local_update(result: Option<DictionaryResult>, message: &str) -> LookupUpdate {
        let complete = result
            .as_ref()
            .map(|r| !r.entries.is_empty())
            .unwrap_or(false);
        LookupUpdate {
            text: result.as_ref().map(DictionaryResult::text).unwrap_or_default(),
            note: result
                .as_ref()
                .map(|r| r.note().to_string())
                .unwrap_or_else(|| "离线词库未安装，请重新构建完整应用。".to_string()),
            message: message.to_string(),
            loading: false,
            complete,
            offline: true,
            reference: None,
        }
    }
}

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum StreamError {
    #[error("incomplete completion stream")]
    Incomplete,
    #[error("cancelled")]
    Cancelled,
    #[error("transport error: {0}")]
    Transport(String),
    #[error("invalid chunk JSON: {0}")]
    Decode(String),
}

pub trait ByteSource: Send {
    fn next_chunk(&mut self) -> BoxFuture<'_, Option<Result<Vec<u8>, StreamError>>>;
}

impl ByteSource for mpsc::Receiver<Result<Vec<u8>, StreamError>> {
    fn next_chunk(&mut self) -> BoxFuture<'_, Option<Result<Vec<u8>, StreamError>>> {
        Box::pin(self.recv())
    }
}

/// Reads one chat completion. A stop frame completes the text, while a later frame may add usage.
pub struct CompletionStream;

impl CompletionStream {
    pub async fn read<S, F>(
        source: &mut S,
        cancel: &CancellationToken,
        mut on_text: F,
    ) -> Result<(String, Option<TokenUsage>), StreamError>
    where
        S: ByteSource,
        F: FnMut(String) -> BoxFuture<'static, ()> + Send,
    {
        let mut usage: Option<TokenUsage> = None;
        let mut parser = SSEParser::new();
        let mut answer = StreamedAnswer::default();
        let mut finish_reason: Option<String> = None;
        let mut line_bytes: Vec<u8> = Vec::new();
        let mut last_update: Option<Instant> = None;
        let throttle = Duration::from_millis(40);

        let stream_result: Result<(), StreamError> = async {
            while let Some(chunk_res) = tokio::select! {
                _ = cancel.cancelled() => return Err(StreamError::Cancelled),
                chunk = source.next_chunk() => chunk,
            } {
                let chunk = chunk_res?;
                for byte in chunk {
                    if cancel.is_cancelled() {
                        return Err(StreamError::Cancelled);
                    }
                    if byte != b'\n' {
                        line_bytes.push(byte);
                        if line_bytes.len() > 65_536 {
                            return Err(StreamError::Incomplete);
                        }
                        continue;
                    }
                    if line_bytes.last() == Some(&b'\r') {
                        line_bytes.pop();
                    }
                    let line = String::from_utf8_lossy(&line_bytes).into_owned();
                    line_bytes.clear();
                    let Some(data) = parser.line(&line) else {
                        continue;
                    };
                    if data == "[DONE]" {
                        return Ok(());
                    }
                    let event = CompletionChunk::parse(&data)
                        .map_err(|e| StreamError::Decode(e.to_string()))?;
                    if finish_reason.is_none() {
                        if let Some(delta) = event.content {
                            if !answer.append(&delta) {
                                return Err(StreamError::Incomplete);
                            }
                            let should_emit = match last_update {
                                None => true,
                                Some(prev) => prev.elapsed() > throttle,
                            };
                            if should_emit {
                                on_text(answer.text().to_string()).await;
                                last_update = Some(Instant::now());
                            }
                        }
                        finish_reason = event.finish_reason;
                    }
                    // Compatible providers may report provisional counters alongside content.
                    // Only the terminal choice frame or a later usage frame confirms the total.
                    if finish_reason.is_some() {
                        if let Some(final_usage) = event.usage {
                            usage = Some(final_usage);
                            return Ok(());
                        }
                    }
                }
            }
            Ok(())
        }
        .await;

        if let Err(err) = stream_result {
            if cancel.is_cancelled() || matches!(err, StreamError::Cancelled) {
                return Err(StreamError::Cancelled);
            }
            // A timeout or dropped connection while collecting optional counters does not
            // invalidate already completed text. An interrupted partial answer must still fail.
            if !(finish_reason.as_deref() == Some("stop") && matches!(err, StreamError::Transport(_)))
            {
                return Err(err);
            }
        }

        if cancel.is_cancelled() {
            return Err(StreamError::Cancelled);
        }
        if finish_reason.as_deref() != Some("stop") || answer.text().trim().is_empty() {
            return Err(StreamError::Incomplete);
        }
        Ok((answer.text().to_string(), usage))
    }
}
