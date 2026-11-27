use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use rusqlite::{params, Connection, OpenFlags};
use thiserror::Error;
use uuid::Uuid;

use super::TokenUsage;

#[derive(Debug, Error)]
pub enum LedgerError {
    #[error("sqlite error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
}

#[derive(Debug, Clone, PartialEq)]
pub struct UsageRecord {
    pub id: String,
    /// Unix timestamp in seconds.
    pub timestamp: f64,
    pub provider: String,
    pub model: String,
    pub detail: bool,
    pub status: String,
    pub usage: Option<TokenUsage>,
}

impl UsageRecord {
    pub fn new(
        provider: &str,
        model: &str,
        detail: bool,
        status: impl Into<String>,
        usage: Option<TokenUsage>,
    ) -> Self {
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs_f64())
            .unwrap_or(0.0);
        Self::with_timestamp(now, provider, model, detail, status, usage)
    }

    pub fn with_timestamp(
        timestamp: f64,
        provider: &str,
        model: &str,
        detail: bool,
        status: impl Into<String>,
        usage: Option<TokenUsage>,
    ) -> Self {
        Self {
            id: Uuid::new_v4().to_string(),
            timestamp,
            provider: provider.chars().take(64).collect(),
            model: model.chars().take(120).collect(),
            detail,
            status: status.into(),
            usage,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct UsagePage {
    pub records: Vec<UsageRecord>,
    pub count: u64,
    pub total: u64,
    pub today: u64,
    pub unknown: u64,
    pub bytes: u64,
}

/// A small local ledger: no queries, answers, credentials or endpoint URLs are stored.
pub struct UsageLedger {
    conn: Mutex<Connection>,
    path: PathBuf,
}

impl UsageLedger {
    pub fn open(path: impl AsRef<Path>) -> Result<Self, LedgerError> {
        let path_buf = path.as_ref().to_path_buf();
        if let Some(parent) = path_buf.parent() {
            if !parent.as_os_str().is_empty() {
                std::fs::create_dir_all(parent)?;
            }
        }
        let flags = OpenFlags::SQLITE_OPEN_READ_WRITE
            | OpenFlags::SQLITE_OPEN_CREATE
            | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let conn = Connection::open_with_flags(&path_buf, flags)?;

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&path_buf, std::fs::Permissions::from_mode(0o600));
        }

        conn.execute_batch(
            "PRAGMA journal_mode=DELETE;
             PRAGMA synchronous=NORMAL;
             PRAGMA cache_size=-256;
             PRAGMA mmap_size=0;
             PRAGMA busy_timeout=1000;
             CREATE TABLE IF NOT EXISTS requests (
               id TEXT PRIMARY KEY, started REAL NOT NULL, provider TEXT NOT NULL, model TEXT NOT NULL,
               detail INTEGER NOT NULL, status TEXT NOT NULL, input INTEGER, output INTEGER,
               total INTEGER, cached INTEGER, reasoning INTEGER);
             CREATE INDEX IF NOT EXISTS request_date ON requests(started DESC);
             UPDATE requests SET status='interrupted' WHERE status='running';",
        )?;

        Ok(Self {
            conn: Mutex::new(conn),
            path: path_buf,
        })
    }

    pub fn save(&self, record: &UsageRecord) -> Result<(), LedgerError> {
        let conn = self.conn.lock().expect("ledger mutex poisoned");
        let mut stmt = conn.prepare_cached(
            "INSERT INTO requests VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11) \
             ON CONFLICT(id) DO UPDATE SET \
             status=excluded.status,input=excluded.input,output=excluded.output,total=excluded.total,\
             cached=excluded.cached,reasoning=excluded.reasoning;",
        )?;
        stmt.execute(params![
            record.id,
            record.timestamp,
            record.provider,
            record.model,
            if record.detail { 1i32 } else { 0i32 },
            record.status,
            record.usage.map(|u| u.input as i64),
            record.usage.map(|u| u.output as i64),
            record.usage.map(|u| u.total as i64),
            record.usage.and_then(|u| u.cached.map(|c| c as i64)),
            record.usage.and_then(|u| u.reasoning.map(|r| r as i64)),
        ])?;
        Ok(())
    }

    pub fn page(&self, offset: usize, limit: usize, day_start_ts: f64) -> Result<UsagePage, LedgerError> {
        let conn = self.conn.lock().expect("ledger mutex poisoned");
        let clamped_limit = limit.clamp(1, 100) as i64;
        let clamped_offset = offset as i64;

        let mut stmt = conn.prepare_cached(
            "SELECT id, started, provider, model, detail, status, input, output, total, cached, reasoning \
             FROM requests ORDER BY started DESC, rowid DESC LIMIT ?1 OFFSET ?2",
        )?;
        let rows = stmt.query_map(params![clamped_limit, clamped_offset], |row| {
            let input: Option<i64> = row.get(6)?;
            let output: Option<i64> = row.get(7)?;
            let total: Option<i64> = row.get(8)?;
            let cached: Option<i64> = row.get(9)?;
            let reasoning: Option<i64> = row.get(10)?;
            let usage = match (input, output, total) {
                (Some(i), Some(o), Some(t)) if i >= 0 && o >= 0 && t >= 0 => Some(TokenUsage::new(
                    i as u64,
                    o as u64,
                    t as u64,
                    cached.and_then(|v| (v >= 0).then_some(v as u64)),
                    reasoning.and_then(|v| (v >= 0).then_some(v as u64)),
                )),
                _ => None,
            };
            Ok(UsageRecord {
                id: row.get(0)?,
                timestamp: row.get(1)?,
                provider: row.get(2)?,
                model: row.get(3)?,
                detail: row.get::<_, i32>(4)? == 1,
                status: row.get(5)?,
                usage,
            })
        })?;
        let mut records = Vec::new();
        for item in rows {
            records.push(item?);
        }

        let (count, total, today, unknown): (i64, i64, i64, i64) = conn.query_row(
            "SELECT COUNT(*),\
             COALESCE(SUM(total),0),\
             COALESCE(SUM(CASE WHEN started>=?1 THEN total ELSE 0 END),0),\
             COALESCE(SUM(CASE WHEN total IS NULL AND status!='running' THEN 1 ELSE 0 END),0) \
             FROM requests",
            params![day_start_ts],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )?;

        let bytes = std::fs::metadata(&self.path).map(|m| m.len()).unwrap_or(0);
        Ok(UsagePage {
            records,
            count: count.max(0) as u64,
            total: total.max(0) as u64,
            today: today.max(0) as u64,
            unknown: unknown.max(0) as u64,
            bytes,
        })
    }
}
