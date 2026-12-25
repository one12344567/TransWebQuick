use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;

use thiserror::Error;
use windows::Win32::Foundation::{GlobalFree, HANDLE, HGLOBAL, HWND};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData,
};
use windows::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
use windows::Win32::System::Ole::CF_UNICODETEXT;

#[derive(Debug, Error)]
pub enum ClipboardError {
    #[error("failed to open Windows clipboard")]
    OpenFailed,
    #[error("failed to allocate clipboard memory")]
    AllocFailed,
    #[error("failed to set clipboard data")]
    SetFailed,
}

/// Copies text to the Windows clipboard strictly on explicit user Copy actions.
pub fn copy_text(text: &str) -> Result<(), ClipboardError> {
    let mut utf16: Vec<u16> = OsStr::new(text).encode_wide().collect();
    utf16.push(0);
    let bytes = utf16.len() * std::mem::size_of::<u16>();

    unsafe {
        if OpenClipboard(HWND::default()).is_err() {
            return Err(ClipboardError::OpenFailed);
        }
        let result = (|| {
            let _ = EmptyClipboard();
            let hmem: HGLOBAL = GlobalAlloc(GMEM_MOVEABLE, bytes).map_err(|_| ClipboardError::AllocFailed)?;
            let ptr = GlobalLock(hmem) as *mut u16;
            if ptr.is_null() {
                let _ = GlobalFree(hmem);
                return Err(ClipboardError::AllocFailed);
            }
            std::ptr::copy_nonoverlapping(utf16.as_ptr(), ptr, utf16.len());
            let _ = GlobalUnlock(hmem);

            if SetClipboardData(CF_UNICODETEXT.0 as u32, HANDLE(hmem.0)).is_err() {
                let _ = GlobalFree(hmem);
                return Err(ClipboardError::SetFailed);
            }
            Ok(())
        })();
        let _ = CloseClipboard();
        result
    }
}
