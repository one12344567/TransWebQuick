use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use futures_util::StreamExt;
use presstrans_core::{
    CapturedContext, CompletionStream, ServiceEndpoint, StreamError, TranslationPolicy,
    UsageLedger, UsageRecord,
};
use presstrans_platform::{AppPreferences, Credentials};
use serde_json::{json, Value};
use thiserror::Error;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

use crate::localization::tr;

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

#[derive(Debug, Error)]
pub enum TranslateError {
    #[error("尚未配置在线服务")]
    MissingKey,
    #[error("无法验证服务地址")]
    InvalidEndpoint,
    #[error("密钥未通过校验，请重新保存 API 密钥")]
    AuthFailed,
    #[error("请求过于频繁，请稍后再试")]
    RateLimited,
    #[error("当前模型不支持图片输入，请在设置中选择支持视觉的模型")]
    VisionUnsupported,
    #[error("未能连接在线服务，请检查网络与地址配置")]
    Network,
    #[error("在线服务返回了不完整的结果")]
    Incomplete,
    #[error("已取消")]
    Cancelled,
}

impl TranslateError {
    pub fn localized<'a>(&self, lang_pref: &str) -> &'a str {
        let key = match self {
            Self::MissingKey => "尚未配置在线服务",
            Self::InvalidEndpoint => "无法验证服务地址",
            Self::AuthFailed => "密钥未通过校验，请重新保存 API 密钥",
            Self::RateLimited => "请求过于频繁，请稍后再试",
            Self::VisionUnsupported => "当前模型不支持图片输入，请在设置中选择支持视觉的模型",
            Self::Network => "未能连接在线服务，请检查网络与地址配置",
            Self::Incomplete => "在线服务返回了不完整的结果",
            Self::Cancelled => "已取消",
        };
        tr(key, lang_pref)
    }
}

fn shared_http_client() -> &'static reqwest::Client {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    CLIENT.get_or_init(|| {
        reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(15))
            .timeout(Duration::from_secs(60))
            .build()
            .expect("build reqwest client")
    })
}

pub struct CompletionRequest<'a> {
    pub prefs: &'a AppPreferences,
    pub ledger: Option<&'a Arc<UsageLedger>>,
    pub model: &'a str,
    pub messages: Value,
    pub max_tokens: u32,
    pub temperature: f64,
    pub detail_flag: bool,
    pub is_vision: bool,
}

/// Streams a single OpenAI-compatible Chat Completions request via `CompletionStream` + `UsageLedger`.
pub async fn stream_raw_completion<F>(
    params: CompletionRequest<'_>,
    cancel: &CancellationToken,
    mut on_text: F,
) -> Result<(String, UsageRecord), TranslateError>
where
    F: FnMut(String) -> BoxFuture<'static, ()> + Send,
{
    let prefs = params.prefs;
    let ledger = params.ledger;
    let model = params.model;

    let Some(api_key) = Credentials::load(&prefs.base_url) else {
        return Err(TranslateError::MissingKey);
    };
    if api_key.trim().is_empty() {
        return Err(TranslateError::MissingKey);
    }

    let Some(endpoint) = ServiceEndpoint::completion_url(&prefs.base_url) else {
        return Err(TranslateError::InvalidEndpoint);
    };

    let mut body = json!({
        "model": model,
        "stream": true,
        "stream_options": { "include_usage": true },
        "max_tokens": params.max_tokens,
        "temperature": params.temperature,
        "messages": params.messages,
    });
    if endpoint.host_str() == Some("api.deepseek.com") {
        body["thinking"] = json!({ "type": "disabled" });
    }

    if cancel.is_cancelled() {
        return Err(TranslateError::Cancelled);
    }

    let mut record = UsageRecord::new(
        prefs.provider.display_name(),
        model,
        params.detail_flag,
        "running",
        None,
    );
    if let Some(db) = ledger {
        let _ = db.save(&record);
    }

    let req = shared_http_client()
        .post(endpoint)
        .header("Authorization", format!("Bearer {}", api_key))
        .header("Content-Type", "application/json")
        .json(&body);

    let response = tokio::select! {
        _ = cancel.cancelled() => {
            record.status = "cancelled".to_string();
            if let Some(db) = ledger { let _ = db.save(&record); }
            return Err(TranslateError::Cancelled);
        }
        res = req.send() => match res {
            Ok(resp) => resp,
            Err(_) => {
                record.status = "failed".to_string();
                if let Some(db) = ledger { let _ = db.save(&record); }
                return Err(TranslateError::Network);
            }
        }
    };

    let status = response.status().as_u16();
    if status != 200 {
        record.status = "failed".to_string();
        if let Some(db) = ledger {
            let _ = db.save(&record);
        }
        return Err(match status {
            401 | 403 => TranslateError::AuthFailed,
            429 => TranslateError::RateLimited,
            400 | 422 if params.is_vision => TranslateError::VisionUnsupported,
            _ => TranslateError::Network,
        });
    }

    let (tx, mut rx) = mpsc::channel::<Result<Vec<u8>, StreamError>>(32);
    let stream_cancel = cancel.clone();
    let pump = tokio::spawn(async move {
        let mut byte_stream = response.bytes_stream();
        loop {
            let next = tokio::select! {
                _ = stream_cancel.cancelled() => break,
                chunk = byte_stream.next() => chunk,
            };
            match next {
                Some(Ok(bytes)) => {
                    if tx.send(Ok(bytes.to_vec())).await.is_err() {
                        break;
                    }
                }
                Some(Err(err)) => {
                    let _ = tx.send(Err(StreamError::Transport(err.to_string()))).await;
                    break;
                }
                None => break,
            }
        }
    });

    let res = CompletionStream::read(&mut rx, cancel, |partial| on_text(partial)).await;
    pump.abort();

    match res {
        Ok((text, usage)) => {
            record.status = "completed".to_string();
            record.usage = usage;
            if let Some(db) = ledger {
                let _ = db.save(&record);
            }
            Ok((text, record))
        }
        Err(err) => {
            let cancelled =
                cancel.is_cancelled() || matches!(err, StreamError::Cancelled);
            record.status = if cancelled { "cancelled" } else { "failed" }.to_string();
            if let Some(db) = ledger {
                let _ = db.save(&record);
            }
            Err(if cancelled {
                TranslateError::Cancelled
            } else if matches!(err, StreamError::Incomplete) {
                TranslateError::Incomplete
            } else {
                TranslateError::Network
            })
        }
    }
}

/// Performs an M2 contextual lookup request (brief <=1600 tokens, detail <=3200 tokens).
pub async fn translate_lookup<F>(
    ctx: &CapturedContext,
    detail: bool,
    policy: &TranslationPolicy,
    prefs: &AppPreferences,
    ledger: Option<&Arc<UsageLedger>>,
    cancel: &CancellationToken,
    mut on_text: F,
) -> Result<(String, UsageRecord), TranslateError>
where
    F: FnMut(String) -> BoxFuture<'static, ()> + Send,
{
    let user_payload = json!({
        "mode": if detail { "detail" } else { "brief" },
        "selection": ctx.selection,
        "context": ctx.context,
    });
    let messages = json!([
        { "role": "system", "content": policy.prompt() },
        { "role": "user", "content": user_payload.to_string() },
    ]);
    let model = prefs.model.trim();
    if model.is_empty() {
        return Err(TranslateError::MissingKey);
    }
    let max_tokens = if detail { 3200 } else { 1600 };
    stream_raw_completion(
        CompletionRequest {
            prefs,
            ledger,
            model,
            messages,
            max_tokens,
            temperature: 0.2,
            detail_flag: detail,
            is_vision: false,
        },
        cancel,
        |s| on_text(s),
    )
    .await
}

/// Sends a lightweight non-streaming probe request to verify Base URL, model, and API key.
/// Never includes the API key in returned error messages.
pub async fn test_connection(base_url: &str, model: &str, api_key: &str) -> Result<u128, String> {
    let key = api_key.trim();
    if key.is_empty() {
        return Err("请先输入 API Key（或先保存当前地址的密钥）".to_string());
    }
    let model = model.trim();
    if model.is_empty() {
        return Err("请先填写模型名称".to_string());
    }
    let Some(endpoint) = ServiceEndpoint::completion_url(base_url) else {
        return Err("Base URL 格式无效，请填写以 https:// 开头的兼容地址".to_string());
    };

    let mut body = json!({
        "model": model,
        "stream": false,
        "max_tokens": 4,
        "temperature": 0.0,
        "messages": [
            { "role": "user", "content": "Hi" }
        ]
    });
    if endpoint.host_str() == Some("api.deepseek.com") {
        body["thinking"] = json!({ "type": "disabled" });
    }

    let start = std::time::Instant::now();
    let resp = shared_http_client()
        .post(endpoint)
        .timeout(Duration::from_secs(12))
        .header("Authorization", format!("Bearer {key}"))
        .header("Content-Type", "application/json")
        .json(&body)
        .send()
        .await
        .map_err(|e| {
            if e.is_timeout() {
                "连接超时（12s），请检查网络或代理设置".to_string()
            } else {
                "未能连接到服务地址，请检查网络与 Base URL".to_string()
            }
        })?;

    let status = resp.status().as_u16();
    if status == 200 {
        return Ok(start.elapsed().as_millis());
    }
    Err(match status {
        401 | 403 => format!("HTTP {status}：API Key 无效或无权访问该模型"),
        400 | 404 => format!("HTTP {status}：模型名称不存在或接口地址无效"),
        429 => "HTTP 429：请求过于频繁或账户额度受限".to_string(),
        _ => format!("HTTP {status}：服务暂时异常，请稍后重试"),
    })
}
