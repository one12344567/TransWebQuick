use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};

use presstrans_core::ServiceEndpoint;
use serde::{Deserialize, Serialize};
use thiserror::Error;
use windows::core::{w, PWSTR};
use windows::Win32::Foundation::{LocalFree, BOOL, ERROR_SUCCESS, HLOCAL};
use windows::Win32::Security::Authorization::{
    ConvertStringSecurityDescriptorToSecurityDescriptorW, SetNamedSecurityInfoW, SDDL_REVISION_1,
    SE_FILE_OBJECT,
};
use windows::Win32::Security::{
    GetSecurityDescriptorDacl, ACL, DACL_SECURITY_INFORMATION, PROTECTED_DACL_SECURITY_INFORMATION,
    PSECURITY_DESCRIPTOR, UNPROTECTED_DACL_SECURITY_INFORMATION,
};

use super::preferences::AppPreferences;

#[derive(Debug, Error)]
pub enum CredentialError {
    #[error("invalid API key")]
    InvalidKey,
    #[error("invalid endpoint URL")]
    InvalidEndpoint,
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("json error: {0}")]
    Json(#[from] serde_json::Error),
}

#[derive(Debug, Serialize, Deserialize)]
struct Configuration {
    #[serde(rename = "apiKey")]
    api_key: String,
    endpoint: Option<String>,
}

pub struct Credentials;

impl Credentials {
    pub fn default_file() -> PathBuf {
        AppPreferences::app_data_dir().join("provider.json")
    }

    pub fn load(base_url: &str) -> Option<String> {
        Self::load_from(&Self::default_file(), base_url)
    }

    pub fn load_from(path: &Path, base_url: &str) -> Option<String> {
        let meta = std::fs::metadata(path).ok()?;
        if meta.len() >= 8192 {
            return None;
        }
        let data = std::fs::read(path).ok()?;
        let config: Configuration = serde_json::from_slice(&data).ok()?;
        if config.api_key.is_empty() {
            return None;
        }
        let expected = ServiceEndpoint::completion_url(base_url)?;
        let saved = config
            .endpoint
            .as_deref()
            .unwrap_or("https://api.deepseek.com/chat/completions");
        if saved != expected.as_str() {
            return None;
        }
        Some(config.api_key)
    }

    pub fn save(key: &str, base_url: &str) -> Result<(), CredentialError> {
        Self::save_to(&Self::default_file(), key, base_url)
    }

    pub fn save_to(path: &Path, key: &str, base_url: &str) -> Result<(), CredentialError> {
        let cleaned = key.trim();
        if cleaned.is_empty()
            || cleaned.len() > 4096
            || cleaned.contains('\n')
            || cleaned.contains('\r')
        {
            return Err(CredentialError::InvalidKey);
        }
        let endpoint = ServiceEndpoint::completion_url(base_url)
            .ok_or(CredentialError::InvalidEndpoint)?;

        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                std::fs::create_dir_all(parent)?;
            }
        }

        let tmp = path.with_file_name(format!("{}.tmp", uuid_like_name()));
        let payload = serde_json::to_vec(&Configuration {
            api_key: cleaned.to_string(),
            endpoint: Some(endpoint.to_string()),
        })?;
        std::fs::write(&tmp, &payload)?;
        restrict_owner_only(&tmp);
        if path.exists() {
            let _ = std::fs::remove_file(path);
        }
        if let Err(err) = std::fs::rename(&tmp, path) {
            let _ = std::fs::remove_file(&tmp);
            return Err(err.into());
        }
        restrict_owner_only(path);
        Ok(())
    }

    pub fn clear() {
        let _ = std::fs::remove_file(Self::default_file());
    }
}

fn uuid_like_name() -> String {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!("cred_{}_{}", std::process::id(), nanos)
}

/// Restricts a file or directory DACL to the current owner (`D:P(A;;FA;;;OW)`).
pub fn restrict_owner_only(path: &Path) {
    let mut wide: Vec<u16> = OsStr::new(path).encode_wide().collect();
    wide.push(0);

    unsafe {
        let mut sd = PSECURITY_DESCRIPTOR::default();
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(
            w!("D:P(A;;FA;;;OW)"),
            SDDL_REVISION_1,
            &mut sd,
            None,
        )
        .is_err()
        {
            return;
        }
        let mut dacl_present = BOOL(0);
        let mut dacl_defaulted = BOOL(0);
        let mut pacl: *mut ACL = std::ptr::null_mut();
        if GetSecurityDescriptorDacl(sd, &mut dacl_present, &mut pacl, &mut dacl_defaulted).is_ok()
            && dacl_present.as_bool()
        {
            let res = SetNamedSecurityInfoW(
                PWSTR(wide.as_mut_ptr()),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                None,
                None,
                Some(pacl),
                None,
            );
            let _ = res == ERROR_SUCCESS;
        }
        if !sd.0.is_null() {
            let _ = LocalFree(HLOCAL(sd.0));
        }
    }
}

/// Resets a file or directory DACL to inherit ACEs from its parent (equivalent to `icacls /reset`).
/// Uses a valid empty ACL with `UNPROTECTED_DACL_SECURITY_INFORMATION` (never a NULL DACL).
pub fn restore_inherited_dacl(path: &Path) {
    let mut wide: Vec<u16> = OsStr::new(path).encode_wide().collect();
    wide.push(0);

    unsafe {
        let mut sd = PSECURITY_DESCRIPTOR::default();
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(
            w!("D:"),
            SDDL_REVISION_1,
            &mut sd,
            None,
        )
        .is_err()
        {
            return;
        }
        let mut dacl_present = BOOL(0);
        let mut dacl_defaulted = BOOL(0);
        let mut pacl: *mut ACL = std::ptr::null_mut();
        if GetSecurityDescriptorDacl(sd, &mut dacl_present, &mut pacl, &mut dacl_defaulted).is_ok()
            && dacl_present.as_bool()
        {
            let res = SetNamedSecurityInfoW(
                PWSTR(wide.as_mut_ptr()),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | UNPROTECTED_DACL_SECURITY_INFORMATION,
                None,
                None,
                Some(pacl),
                None,
            );
            let _ = res == ERROR_SUCCESS;
        }
        if !sd.0.is_null() {
            let _ = LocalFree(HLOCAL(sd.0));
        }
    }
}

/// Self-heals `%LOCALAPPDATA%\PressTrans` and `usage.sqlite` permissions damaged by older builds
/// that applied a non-inheriting protected DACL to the shared app data directory, while keeping
/// `provider.json` strictly owner-only.
pub fn repair_app_data_permissions() {
    let dir = AppPreferences::app_data_dir();
    if !dir.exists() {
        return;
    }
    restore_inherited_dacl(&dir);
    for name in [
        "usage.sqlite",
        "usage.sqlite-journal",
        "usage.sqlite-wal",
        "usage.sqlite-shm",
        "favorites.sqlite",
        "favorites.sqlite-journal",
        "favorites.sqlite-wal",
        "favorites.sqlite-shm",
    ] {
        let p = dir.join(name);
        if p.exists() {
            restore_inherited_dacl(&p);
        }
    }
    let cred = dir.join("provider.json");
    if cred.exists() {
        restrict_owner_only(&cred);
    }
}
