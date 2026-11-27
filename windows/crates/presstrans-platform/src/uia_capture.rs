use std::sync::mpsc;
use std::time::Duration;

use presstrans_core::{
    CapturedContext, ContextBuilder, HighlightGeometry, Point, Rect, TextTarget,
};
use thiserror::Error;
use windows::Win32::Foundation::{BOOL, POINT};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED,
    SAFEARRAY,
};
use windows::Win32::System::Ole::{
    SafeArrayAccessData, SafeArrayDestroy, SafeArrayGetLBound, SafeArrayGetUBound,
    SafeArrayUnaccessData,
};
use windows::Win32::UI::Accessibility::{
    CUIAutomation, IUIAutomation, IUIAutomationElement, IUIAutomationTextPattern,
    IUIAutomationTextRange, IUIAutomationValuePattern, TextUnit_Line, TextUnit_Paragraph,
    TextUnit_Word, UIA_TextPatternId, UIA_ValuePatternId,
};

#[derive(Debug, Clone)]
pub struct CaptureResult {
    pub context: CapturedContext,
    pub anchor: Option<Rect>,
    pub process_id: u32,
    pub highlight_rects: Vec<Rect>,
}

#[derive(Debug, Error, Clone, Copy, PartialEq, Eq)]
pub enum CaptureFailure {
    #[error("没有读到选中文字。请先选中一个词或句子，再按 Alt+Shift+T。")]
    NoSelection,
    #[error("此处是受保护的输入区域，无法查询。")]
    Secure,
    #[error("未能直接读取指针下的文字。可在设置中开启屏幕识字，或选中文字后按 Alt+Shift+T。")]
    Unsupported,
    #[error("目标窗口运行于更高权限（管理员模式），当前无法直接读取文字。")]
    ElevatedProcess,
}

enum CaptureRequest {
    Query {
        pid: u32,
        app_name: String,
        point: Option<Point>,
        reply: mpsc::Sender<Result<CaptureResult, CaptureFailure>>,
    },
}

/// Owns one dedicated COM MTA background thread for non-blocking `IUIAutomation` queries.
pub struct UiaCaptureService {
    tx: mpsc::Sender<CaptureRequest>,
}

impl Default for UiaCaptureService {
    fn default() -> Self {
        Self::new()
    }
}

impl UiaCaptureService {
    pub fn new() -> Self {
        let (tx, rx) = mpsc::channel::<CaptureRequest>();
        std::thread::Builder::new()
            .name("presstrans-uia-mta".into())
            .spawn(move || unsafe {
                let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
                let automation: Option<IUIAutomation> =
                    CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER).ok();
                while let Ok(req) = rx.recv() {
                    match req {
                        CaptureRequest::Query {
                            pid,
                            app_name,
                            point,
                            reply,
                        } => {
                            let res = match automation.as_ref() {
                                Some(auto) => capture_with_uia(auto, pid, &app_name, point),
                                None => Err(CaptureFailure::Unsupported),
                            };
                            let _ = reply.send(res);
                        }
                    }
                }
                drop(automation);
                CoUninitialize();
            })
            .expect("spawn UIA MTA thread");
        Self { tx }
    }

    pub fn capture(
        &self,
        pid: u32,
        app_name: &str,
        point: Option<Point>,
        timeout: Duration,
    ) -> Result<CaptureResult, CaptureFailure> {
        let (reply_tx, reply_rx) = mpsc::channel();
        self.tx
            .send(CaptureRequest::Query {
                pid,
                app_name: app_name.to_string(),
                point,
                reply: reply_tx,
            })
            .map_err(|_| CaptureFailure::Unsupported)?;

        match reply_rx.recv_timeout(timeout) {
            Ok(res) => res,
            Err(_) => Err(if point.is_none() {
                CaptureFailure::NoSelection
            } else {
                CaptureFailure::Unsupported
            }),
        }
    }
}

unsafe fn capture_with_uia(
    auto: &IUIAutomation,
    expected_pid: u32,
    app_name: &str,
    point: Option<Point>,
) -> Result<CaptureResult, CaptureFailure> {
    if let Some(pt) = point {
        let win_pt = POINT {
            x: pt.x.round() as i32,
            y: pt.y.round() as i32,
        };
        if let Ok(hit) = auto.ElementFromPoint(win_pt) {
            if let Ok(res) = walk_hierarchy(auto, &hit, expected_pid, app_name, Some(pt)) {
                return Ok(res);
            }
        }
    }

    let focused = auto
        .GetFocusedElement()
        .map_err(|_| if point.is_none() { CaptureFailure::NoSelection } else { CaptureFailure::Unsupported })?;
    walk_hierarchy(auto, &focused, expected_pid, app_name, point)
}

unsafe fn walk_hierarchy(
    auto: &IUIAutomation,
    start: &IUIAutomationElement,
    expected_pid: u32,
    app_name: &str,
    point: Option<Point>,
) -> Result<CaptureResult, CaptureFailure> {
    let walker = auto
        .ControlViewWalker()
        .map_err(|_| CaptureFailure::Unsupported)?;
    let mut current = Some(start.clone());

    for _ in 0..16 {
        let Some(el) = current else { break };
        if is_password(&el) {
            return Err(CaptureFailure::Secure);
        }
        let pid = el
            .CurrentProcessId()
            .ok()
            .filter(|&p| p > 0)
            .map(|p| p as u32)
            .unwrap_or(expected_pid);

        if let Some(res) = try_text_pattern(&el, pid, app_name, point)? {
            return Ok(res);
        }
        if point.is_none() {
            if let Some(res) = try_value_fallback(&el, pid, app_name) {
                return Ok(res);
            }
        }
        current = walker.GetParentElement(&el).ok();
    }

    Err(if point.is_none() {
        CaptureFailure::NoSelection
    } else {
        CaptureFailure::Unsupported
    })
}

unsafe fn is_password(el: &IUIAutomationElement) -> bool {
    el.CurrentIsPassword()
        .map(BOOL::as_bool)
        .unwrap_or(false)
}

unsafe fn try_text_pattern(
    el: &IUIAutomationElement,
    pid: u32,
    app_name: &str,
    point: Option<Point>,
) -> Result<Option<CaptureResult>, CaptureFailure> {
    let Ok(tp) = el.GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId) else {
        return Ok(None);
    };

    // 1. Check active selection first.
    if let Ok(sel_arr) = tp.GetSelection() {
        if sel_arr.Length().unwrap_or(0) > 0 {
            if let Ok(range) = sel_arr.GetElement(0) {
                if let Ok(bstr) = range.GetText(2000) {
                    let selected = bstr.to_string();
                    if !selected.trim().is_empty() {
                        let rects = range_bounding_rects(&range);
                        let lines = HighlightGeometry::lines(&rects);
                        let anchor = union_rects(&lines);
                        let point_hits = match (point, anchor) {
                            (Some(pt), Some(box_rect)) => {
                                box_rect.inset_by(-2.0, -2.0).contains_point(pt)
                            }
                            (Some(_), None) => false,
                            (None, _) => true,
                        };
                        if point_hits {
                            let surrounding = extract_surrounding(&range);
                            if let Some(context) =
                                ContextBuilder::make(&selected, surrounding.as_deref(), app_name)
                            {
                                return Ok(Some(CaptureResult {
                                    context,
                                    anchor,
                                    process_id: pid,
                                    highlight_rects: lines,
                                }));
                            }
                        }
                    }
                }
            }
        }
    }

    // 2. Pointer lookup without selection: RangeFromPoint -> ExpandToEnclosingUnit(Word).
    if let Some(pt) = point {
        let win_pt = POINT {
            x: pt.x.round() as i32,
            y: pt.y.round() as i32,
        };
        if let Ok(range) = tp.RangeFromPoint(win_pt) {
            let _ = range.ExpandToEnclosingUnit(TextUnit_Word);
            if let Ok(bstr) = range.GetText(2000) {
                let raw_word = bstr.to_string();
                let word = raw_word.trim();
                if !word.is_empty() {
                    let rects = range_bounding_rects(&range);
                    let lines = HighlightGeometry::lines(&rects);
                    let anchor = union_rects(&lines);
                    let contains = lines.iter().any(|r| r.inset_by(-2.0, -2.0).contains_point(pt));
                    if contains {
                        let surrounding = extract_surrounding(&range);
                        if let Some(context) =
                            ContextBuilder::make(word, surrounding.as_deref(), app_name)
                        {
                            return Ok(Some(CaptureResult {
                                context,
                                anchor,
                                process_id: pid,
                                highlight_rects: lines,
                            }));
                        }
                    }
                }
            }
        }
    }

    Ok(None)
}

unsafe fn try_value_fallback(
    el: &IUIAutomationElement,
    pid: u32,
    app_name: &str,
) -> Option<CaptureResult> {
    let vp = el
        .GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
        .ok()?;
    let val = vp.CurrentValue().ok()?.to_string();
    let trimmed = val.trim();
    if trimmed.is_empty() || trimmed.chars().count() > 1000 {
        return None;
    }
    let _ = TextTarget::range_at_utf16(trimmed, 0)?;
    let context = ContextBuilder::make(trimmed, None, app_name)?;
    let rc = el.CurrentBoundingRectangle().ok()?;
    let anchor = if rc.right > rc.left && rc.bottom > rc.top {
        Some(Rect::new(
            rc.left as f64,
            rc.top as f64,
            (rc.right - rc.left) as f64,
            (rc.bottom - rc.top) as f64,
        ))
    } else {
        None
    };
    Some(CaptureResult {
        context,
        anchor,
        process_id: pid,
        highlight_rects: anchor.into_iter().collect(),
    })
}

unsafe fn extract_surrounding(range: &IUIAutomationTextRange) -> Option<String> {
    if let Ok(cloned) = range.Clone() {
        if cloned.ExpandToEnclosingUnit(TextUnit_Paragraph).is_ok() {
            if let Ok(bstr) = cloned.GetText(3000) {
                let s = bstr.to_string();
                if !s.trim().is_empty() {
                    return Some(s);
                }
            }
        }
    }
    if let Ok(cloned) = range.Clone() {
        if cloned.ExpandToEnclosingUnit(TextUnit_Line).is_ok() {
            if let Ok(bstr) = cloned.GetText(3000) {
                let s = bstr.to_string();
                if !s.trim().is_empty() {
                    return Some(s);
                }
            }
        }
    }
    None
}

unsafe fn range_bounding_rects(range: &IUIAutomationTextRange) -> Vec<Rect> {
    let Ok(sa_ptr) = range.GetBoundingRectangles() else {
        return Vec::new();
    };
    if sa_ptr.is_null() {
        return Vec::new();
    }
    let rects = read_rect_safearray(sa_ptr);
    let _ = SafeArrayDestroy(sa_ptr);
    rects
}

unsafe fn read_rect_safearray(sa: *mut SAFEARRAY) -> Vec<Rect> {
    let Ok(lb) = SafeArrayGetLBound(sa, 1) else {
        return Vec::new();
    };
    let Ok(ub) = SafeArrayGetUBound(sa, 1) else {
        return Vec::new();
    };
    let count = (ub - lb + 1).max(0) as usize;
    if count < 4 {
        return Vec::new();
    }
    let mut raw: *mut core::ffi::c_void = std::ptr::null_mut();
    if SafeArrayAccessData(sa, &mut raw).is_err() || raw.is_null() {
        return Vec::new();
    }
    let slice = std::slice::from_raw_parts(raw as *const f64, count);
    let (chunks, _) = slice.as_chunks::<4>();
    let mut out = Vec::with_capacity(chunks.len());
    for &chunk in chunks {
        let r = Rect::new(chunk[0], chunk[1], chunk[2], chunk[3]);
        if r.is_finite() && r.width > 0.0 && r.height > 0.0 {
            out.push(r);
        }
    }
    let _ = SafeArrayUnaccessData(sa);
    out
}

fn union_rects(rects: &[Rect]) -> Option<Rect> {
    let mut iter = rects.iter().copied();
    let first = iter.next()?;
    Some(iter.fold(first, Rect::union))
}
