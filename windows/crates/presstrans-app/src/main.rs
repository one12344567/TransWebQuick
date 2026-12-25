#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod localization;
mod region;
mod translator;

use std::cell::RefCell;
use std::collections::VecDeque;
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use presstrans_core::favorites::Favorites;
use presstrans_core::{
    CapturedContext, ContextBuilder, GlyphHighlight, HighlightGeometry, LookupEngine, LookupUpdate,
    OfflineDictionary, Point, Rect, RgbaImage, UsageLedger, UsageRecord,
};
use presstrans_platform::{
    clipboard, capture_rect, cursor_position, enable_per_monitor_v2_dpi, foreground_app,
    monitor_for_point, monitor_for_rect, recognize_word_at_point, reduce_motion_enabled,
    register_default_hotkeys, set_trigger_mode, start_dismissal_hooks, stop_dismissal_hooks,
    stop_trigger_hook, system_dark_mode, unregister_all, AppPreferences, CaptureFailure,
    Credentials, ServiceProvider, TrayIcon, TrayMenuItem, UiaCaptureService, CMD_HIDE_TRAY,
    CMD_LOOKUP_SELECTION, CMD_MANUAL_LOOKUP, CMD_PREVIEW_POPUP, CMD_QUIT, CMD_REGION_DEMO,
    CMD_REGION_TRANSLATE, CMD_SETTINGS, HOTKEY_POINTER, HOTKEY_REGION, HOTKEY_SELECTION,
    TRAY_BALLOON_CLICK, WM_APP_DISMISS_POPUP, WM_APP_TRAY, WM_APP_TRIGGER_LOOKUP,
};
use presstrans_render::{
    D2DResources, LookupAction, LookupAppearanceConfig, LookupPanelWindow, RegionOverlayAction,
    WordHighlightWindow,
};
use presstrans_settings_ui::{SettingsCommand, SettingsSnapshot, SettingsWindow, UsagePagePayload};
use tokio_util::sync::CancellationToken;
use windows::core::w;
use windows::Win32::Foundation::{
    GetLastError, ERROR_ALREADY_EXISTS, HWND, LPARAM, LRESULT, WPARAM,
};
use windows::Win32::System::Com::{CoInitializeEx, COINIT_APARTMENTTHREADED};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Threading::CreateMutexW;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DispatchMessageW, FindWindowExW, GetMessageW,
    GetWindowLongPtrW, PostMessageW, PostQuitMessage, RegisterClassExW, SetWindowLongPtrW,
    TranslateMessage, GWLP_USERDATA, HWND_MESSAGE, MSG, WM_APP, WM_DESTROY, WM_HOTKEY,
    WM_LBUTTONUP, WM_RBUTTONUP, WNDCLASSEXW,
};

use localization::{resolve_locale, tr, UiLocale};
use region::{PostRegionEvent, RegionCoordinator, RegionEvent, RegionRunCtx};
use translator::translate_lookup;

const WM_APP_DISPATCH: u32 = WM_APP + 30;
const WM_APP_SHOW_SETTINGS: u32 = WM_APP + 31;

enum UiEvent {
    PanelAction(LookupAction),
    LookupUpdate {
        session_id: u64,
        update: LookupUpdate,
    },
    UsageSummary {
        session_id: u64,
        usage: UsageRecord,
    },
    ErrorNote {
        session_id: u64,
        note: String,
    },
    RegionSelectDone(Option<Rect>),
    RegionAction(RegionOverlayAction),
    Region(RegionEvent),
    SettingsCmd(SettingsCommand),
    ConnectionTestResult {
        ok: bool,
        message: String,
    },
    RunCaptureTest,
}

#[derive(Clone, Copy)]
enum TriggerOrigin {
    Pointer(Point),
    Selection,
}

struct AppCoordinator {
    coord_hwnd: HWND,
    runtime: tokio::runtime::Runtime,
    events: Arc<Mutex<VecDeque<UiEvent>>>,
    d2d: Rc<D2DResources>,
    panel: LookupPanelWindow,
    highlight: WordHighlightWindow,
    region: RegionCoordinator,
    settings: SettingsWindow,
    uia: UiaCaptureService,
    tray: TrayIcon,
    prefs: AppPreferences,
    capture_status: String,
    is_first_run: bool,
    pending_open_manual: bool,
    pending_initial_tab: Option<String>,
    dictionary: Option<Arc<OfflineDictionary>>,
    ledger: Option<Arc<UsageLedger>>,
    favorites: Option<Favorites>,

    session_id: u64,
    active_cancel: Option<CancellationToken>,
    last_context: Option<CapturedContext>,
    last_shown_at: Option<Instant>,
    last_trigger_at: Option<Instant>,
}

impl AppCoordinator {
    fn online_available(&self) -> bool {
        if !self.prefs.online_enabled || self.prefs.model.trim().is_empty() {
            return false;
        }
        Credentials::load(&self.prefs.base_url)
            .map(|k| !k.trim().is_empty())
            .unwrap_or(false)
    }

    fn appearance_config(&self) -> LookupAppearanceConfig {
        LookupAppearanceConfig {
            style: self.prefs.popup_style,
            font: self.prefs.popup_font,
            font_size: self.prefs.popup_font_size,
            ink: self.prefs.popup_ink,
            opacity: self.prefs.popup_opacity,
            dark_mode: system_dark_mode(),
            reduce_motion: reduce_motion_enabled(),
        }
    }

    fn post_event(hwnd_raw: isize, queue: &Arc<Mutex<VecDeque<UiEvent>>>, ev: UiEvent) {
        if let Ok(mut q) = queue.lock() {
            q.push_back(ev);
        }
        unsafe {
            let hwnd = HWND(hwnd_raw as *mut core::ffi::c_void);
            let _ = PostMessageW(hwnd, WM_APP_DISPATCH, WPARAM(0), LPARAM(0));
        }
    }

    fn tray_status_label(&self) -> String {
        if self.online_available() {
            format!("PressTrans · 在线已就绪 ({})", self.prefs.provider.display_name())
        } else if self.prefs.online_enabled {
            "PressTrans · 未配置 API（点击打开设置）".to_string()
        } else {
            "PressTrans · 离线词典模式".to_string()
        }
    }

    fn sync_tray_tooltip(&self) {
        self.tray.update_tooltip(&self.tray_status_label());
    }

    fn show_tray_menu(&mut self) {
        let lang = &self.prefs.interface_language;
        let header = self.tray_status_label();
        let items = [
            TrayMenuItem {
                id: CMD_REGION_TRANSLATE,
                label: tr("框选区域翻译", lang),
                enabled: true,
                separator_after: false,
            },
            TrayMenuItem {
                id: CMD_REGION_DEMO,
                label: tr("试一试框选翻译", lang),
                enabled: true,
                separator_after: true,
            },
            TrayMenuItem {
                id: CMD_LOOKUP_SELECTION,
                label: tr("查询选中文字", lang),
                enabled: true,
                separator_after: false,
            },
            TrayMenuItem {
                id: CMD_MANUAL_LOOKUP,
                label: tr("手动查询…", lang),
                enabled: true,
                separator_after: false,
            },
            TrayMenuItem {
                id: CMD_PREVIEW_POPUP,
                label: tr("预览浮窗", lang),
                enabled: true,
                separator_after: true,
            },
            TrayMenuItem {
                id: CMD_SETTINGS,
                label: tr("设置…", lang),
                enabled: true,
                separator_after: false,
            },
            TrayMenuItem {
                id: CMD_HIDE_TRAY,
                label: tr("隐藏菜单栏图标", lang),
                enabled: true,
                separator_after: true,
            },
            TrayMenuItem {
                id: CMD_QUIT,
                label: tr("退出 PressTrans", lang),
                enabled: true,
                separator_after: false,
            },
        ];

        if let Some(cmd) = self.tray.show_menu(&header, &items) {
            self.handle_menu_command(cmd);
        }
    }

    fn region_poster(&self) -> PostRegionEvent {
        let hwnd_raw = self.coord_hwnd.0 as isize;
        let queue = Arc::clone(&self.events);
        Arc::new(move |ev| {
            Self::post_event(hwnd_raw, &queue, UiEvent::Region(ev));
        })
    }

    fn start_region_selection(&mut self) {
        self.dismiss(true);
        self.region.hide();
        let hwnd_raw = self.coord_hwnd.0 as isize;
        let queue = Arc::clone(&self.events);
        let hint = tr("拖动框选翻译区域 · Esc 取消", &self.prefs.interface_language);
        self.region.selection.start(hint, move |rect_opt| {
            Self::post_event(hwnd_raw, &queue, UiEvent::RegionSelectDone(rect_opt));
        });
    }

    fn show_region_demo(&mut self) {
        self.dismiss(true);
        self.region.present_mock_demo(&self.prefs);
        self.region.sync_favorite(self.favorites.as_ref(), false);
        self.last_shown_at = Some(Instant::now());
        start_dismissal_hooks(self.coord_hwnd, self.region.overlay.hwnd());
    }

    fn settings_snapshot(
        &self,
        open_manual: bool,
        initial_tab: Option<&str>,
    ) -> SettingsSnapshot {
        let effective_locale = match resolve_locale(&self.prefs.interface_language) {
            UiLocale::En => "en",
            UiLocale::ZhHant => "zh-Hant",
            UiLocale::ZhHans => "zh-Hans",
        }
        .to_string();
        let configured = Credentials::load(&self.prefs.base_url)
            .map(|k| !k.trim().is_empty())
            .unwrap_or(false);
        SettingsSnapshot {
            prefs: self.prefs.clone(),
            configured,
            effective_locale,
            open_manual,
            initial_tab: initial_tab.map(str::to_string),
            is_first_run: self.is_first_run,
            capture_status: self.capture_status.clone(),
        }
    }

    fn open_settings(&mut self, open_manual: bool, initial_tab: Option<&str>) {
        self.pending_open_manual = open_manual;
        self.pending_initial_tab = initial_tab.map(str::to_string);
        let snap = self.settings_snapshot(open_manual, initial_tab);
        let _ = self.settings.open(&snap);
    }

    fn handle_menu_command(&mut self, cmd: u32) {
        match cmd {
            CMD_REGION_TRANSLATE => self.start_region_selection(),
            CMD_REGION_DEMO => self.show_region_demo(),
            CMD_LOOKUP_SELECTION => self.trigger_selection_lookup(),
            CMD_PREVIEW_POPUP => self.show_demo_popup(),
            CMD_HIDE_TRAY => {
                self.prefs.tray_icon_visible = false;
                let _ = self.prefs.save();
                self.tray.set_visible(false, "PressTrans");
            }
            CMD_QUIT => unsafe {
                PostQuitMessage(0);
            },
            CMD_MANUAL_LOOKUP => self.open_settings(true, None),
            CMD_SETTINGS => {
                let tab = if self.online_available() {
                    None
                } else {
                    Some("service")
                };
                self.open_settings(false, tab);
            }
            _ => {}
        }
    }

    fn dismiss(&mut self, force: bool) {
        if !force {
            if let Some(t) = self.last_shown_at {
                if t.elapsed() < Duration::from_millis(280) {
                    return;
                }
            }
        }
        self.session_id = self.session_id.wrapping_add(1);
        if let Some(cancel) = self.active_cancel.take() {
            cancel.cancel();
        }
        self.panel.hide();
        self.highlight.hide();
        if self.region.overlay.is_visible() && (force || !self.region.overlay.is_pinned()) {
            self.region.hide();
        } else if !self.region.overlay.is_visible() {
            stop_dismissal_hooks();
        }
    }

    fn show_demo_popup(&mut self) {
        self.dismiss(true);
        let english = resolve_locale(&self.prefs.interface_language) == UiLocale::En;
        self.panel.set_appearance(self.appearance_config());
        self.panel.model_mut(|m| m.load_demo(english));
        let cursor = cursor_position();
        let mon = monitor_for_point(cursor);
        let anchor = Rect::new(mon.work_area.mid_x() - 60.0, mon.work_area.mid_y() - 12.0, 120.0, 24.0);
        self.panel.show(Some(anchor), mon.work_area, cursor, mon.scale);
        self.last_shown_at = Some(Instant::now());
        start_dismissal_hooks(self.coord_hwnd, self.panel.hwnd());
    }

    fn trigger_pointer_lookup(&mut self, pt: Point) {
        if let Some(t) = self.last_trigger_at {
            if t.elapsed() < Duration::from_millis(250) {
                return;
            }
        }
        self.last_trigger_at = Some(Instant::now());
        self.run_capture_and_lookup(TriggerOrigin::Pointer(pt));
    }

    fn trigger_selection_lookup(&mut self) {
        if let Some(t) = self.last_trigger_at {
            if t.elapsed() < Duration::from_millis(250) {
                return;
            }
        }
        self.last_trigger_at = Some(Instant::now());
        self.run_capture_and_lookup(TriggerOrigin::Selection);
    }

    fn run_capture_and_lookup(&mut self, origin: TriggerOrigin) {
        let Some(fg) = foreground_app() else {
            return;
        };
        if fg.pid == presstrans_platform::current_process_id() {
            return;
        }

        // Capture BEFORE showing any popup or highlight so GDI never grabs PressTrans itself.
        let (pt_opt, cursor) = match origin {
            TriggerOrigin::Pointer(p) => (Some(p), p),
            TriggerOrigin::Selection => (None, cursor_position()),
        };

        let uia_res = self
            .uia
            .capture(fg.pid, &fg.name, pt_opt, Duration::from_millis(350));

        let mut highlight_rects: Vec<Rect> = Vec::new();
        let mut precise_mask: Option<RgbaImage> = None;
        let mut anchor: Option<Rect> = None;
        let mut captured_ctx: Option<CapturedContext> = None;
        let mut failure_msg: Option<String> = None;

        match uia_res {
            Ok(cap) => {
                anchor = cap.anchor;
                highlight_rects = cap.highlight_rects;
                captured_ctx = Some(cap.context);
            }
            Err(CaptureFailure::Unsupported | CaptureFailure::NoSelection)
                if self.prefs.screen_ocr_fallback && pt_opt.is_some() => {
                if let Some(p) = pt_opt {
                    let mon = monitor_for_point(p);
                    let crop_w = 420.0 * mon.scale;
                    let crop_h = 120.0 * mon.scale;
                    let crop_rect = Rect::new(
                        (p.x - crop_w * 0.5).floor(),
                        (p.y - crop_h * 0.5).floor(),
                        crop_w.round(),
                        crop_h.round(),
                    );
                    if foreground_app().map(|app| app.pid) != Some(fg.pid) { return; }
                    let Some(crop_rect) = crop_rect.intersection(mon.bounds) else { return };
                    if let Some(img) = capture_rect(crop_rect) {
                        if let Some((word, line, word_rect)) =
                            recognize_word_at_point(&img, crop_rect, p)
                        {
                            if let Some(ctx) = ContextBuilder::make(&word, Some(&line), &fg.name) {
                                anchor = Some(word_rect);
                                highlight_rects = vec![word_rect];
                                captured_ctx = Some(ctx);
                            }
                        }
                    }
                }
                if captured_ctx.is_none() {
                    failure_msg = Some(
                        tr(
                            "未能直接读取指针下的文字。可在设置中开启屏幕识字，或选中文字后按 Alt+Shift+T。",
                            &self.prefs.interface_language,
                        )
                        .to_string(),
                    );
                }
            }
            Err(err) => {
                let key = match err {
                    CaptureFailure::NoSelection => {
                        "没有读到选中文字。请先选中一个词或句子，再按 Alt+Shift+T。"
                    }
                    CaptureFailure::Secure => "此处是受保护的输入区域，无法查询。",
                    CaptureFailure::Unsupported => {
                        "未能直接读取指针下的文字。可在设置中开启屏幕识字，或选中文字后按 Alt+Shift+T。"
                    }
                    CaptureFailure::ElevatedProcess => {
                        "目标窗口运行于更高权限（管理员模式），当前无法直接读取文字。"
                    }
                };
                failure_msg = Some(tr(key, &self.prefs.interface_language).to_string());
            }
        }

        if foreground_app().map(|app| app.pid) != Some(fg.pid) { return; }
        let mon = anchor
            .map(monitor_for_rect)
            .unwrap_or_else(|| monitor_for_point(cursor));

        if !highlight_rects.is_empty() && self.prefs.precise_highlight_enabled {
            let aligned: Vec<Rect> = highlight_rects
                .iter()
                .take(24)
                .filter_map(|&r| {
                    if r.width > 1.0 && r.height > 4.0 && r.width < 1600.0 && r.height < 120.0 {
                        HighlightGeometry::aligned(r, mon.scale)
                    } else {
                        None
                    }
                })
                .collect();
            if let Some(first) = aligned.first().copied() {
                let frame = aligned.iter().skip(1).copied().fold(first, Rect::union);
                let rx = frame.min_x().floor();
                let ry = frame.min_y().floor();
                let rw = (frame.max_x().ceil() - rx).max(1.0);
                let rh = (frame.max_y().ceil() - ry).max(1.0);
                let region = Rect::new(rx, ry, rw, rh);
                if let Some(img) = capture_rect(region) {
                    if let Some(mask_res) = GlyphHighlight::render(&img, region, &aligned) {
                        precise_mask = Some(mask_res.image);
                    }
                }
            }
        }

        if let Some(ctx) = captured_ctx {
            self.begin_lookup(ctx, anchor, mon.work_area, cursor, highlight_rects, mon.scale, precise_mask);
        } else if let Some(msg) = failure_msg {
            self.show_error_bubble(&msg, anchor, mon.work_area, cursor);
        }
    }

    fn show_error_bubble(
        &mut self,
        message: &str,
        anchor: Option<Rect>,
        work_area: Rect,
        cursor: Point,
    ) {
        self.dismiss(true);
        self.last_context = None;
        self.panel.set_appearance(self.appearance_config());
        self.panel.model_mut(|m| {
            m.clear();
            m.message = message.to_string();
            m.online_available = self.online_available();
        });
        let scale = monitor_for_point(cursor).scale;
        self.panel.show(anchor, work_area, cursor, scale);
        self.last_shown_at = Some(Instant::now());
        start_dismissal_hooks(self.coord_hwnd, self.panel.hwnd());
    }

    #[allow(clippy::too_many_arguments)]
    fn begin_lookup(
        &mut self,
        ctx: CapturedContext,
        anchor: Option<Rect>,
        work_area: Rect,
        cursor: Point,
        highlight_rects: Vec<Rect>,
        scale: f64,
        precise_mask: Option<RgbaImage>,
    ) {
        self.dismiss(true);
        self.session_id = self.session_id.wrapping_add(1);
        let session_id = self.session_id;
        let cancel = CancellationToken::new();
        self.active_cancel = Some(cancel.clone());
        self.last_context = Some(ctx.clone());
        let saved = self.favorites.as_ref().is_some_and(|db| db.contains(&ctx).unwrap_or(false));

        let online = self.online_available();
        self.panel.set_appearance(self.appearance_config());
        self.panel.model_mut(|m| {
            m.clear();
            m.selection = ctx.selection.clone();
            m.saved = saved;
            m.source = ctx.source_app.clone();
            m.context = ctx.context.clone();
            m.limited = ctx.limited;
            m.loading = online;
            m.online_available = online;
        });

        if !highlight_rects.is_empty() {
            self.highlight
                .show(&self.d2d, &highlight_rects, scale, precise_mask.as_ref());
        }
        self.panel.show(anchor, work_area, cursor, scale);
        self.last_shown_at = Some(Instant::now());
        start_dismissal_hooks(self.coord_hwnd, self.panel.hwnd());

        self.spawn_lookup_task(session_id, ctx, false, cancel);
    }

    fn spawn_lookup_task(
        &self,
        session_id: u64,
        ctx: CapturedContext,
        detail: bool,
        cancel: CancellationToken,
    ) {
        let prefs_local = self.prefs.clone();
        let prefs_on = self.prefs.clone();
        let dict = self.dictionary.clone();
        let ledger = self.ledger.clone();
        let queue = Arc::clone(&self.events);
        let hwnd_raw = self.coord_hwnd.0 as isize;
        let policy = prefs_on.translation_policy();
        let online_ready = prefs_on.online_enabled
            && !prefs_on.model.trim().is_empty()
            && Credentials::load(&prefs_on.base_url)
                .map(|k| !k.trim().is_empty())
                .unwrap_or(false);
        let local_selection = ctx.selection.clone();
        let ctx_on = ctx;

        self.runtime.spawn(async move {
            let cancel_local = cancel.clone();
            let local_fn = move || {
                let dict = dict.clone();
                let selection = local_selection.clone();
                let supports_offline = prefs_local.supports_offline();
                let cancel_l = cancel_local.clone();
                Box::pin(async move {
                    if selection.trim().is_empty() || !supports_offline {
                        return None;
                    }
                    dict.map(|d| d.lookup_cancellable(&selection, &cancel_l))
                }) as translator::BoxFuture<'static, Option<presstrans_core::DictionaryResult>>
            };

            let online_opt = if online_ready {
                let ledger_on = ledger.clone();
                let queue_on = Arc::clone(&queue);
                let cancel_on = cancel.clone();
                let lang_on = prefs_on.interface_language.clone();
                Some(move |sink: presstrans_core::lookup::engine::TextSink| {
                    Box::pin(async move {
                        let res = translate_lookup(
                            &ctx_on,
                            detail,
                            &policy,
                            &prefs_on,
                            ledger_on.as_ref(),
                            &cancel_on,
                            move |partial| {
                                let sink = Arc::clone(&sink);
                                Box::pin(async move {
                                    sink(partial).await;
                                })
                            },
                        )
                        .await;
                        match res {
                            Ok((_text, usage)) => {
                                Self::post_event(
                                    hwnd_raw,
                                    &queue_on,
                                    UiEvent::UsageSummary { session_id, usage },
                                );
                                Ok(())
                            }
                            Err(err) => {
                                if !matches!(err, translator::TranslateError::Cancelled) {
                                    Self::post_event(
                                        hwnd_raw,
                                        &queue_on,
                                        UiEvent::ErrorNote {
                                            session_id,
                                            note: err.localized(&lang_on).to_string(),
                                        },
                                    );
                                }
                                Err(err.to_string())
                            }
                        }
                    }) as translator::BoxFuture<'static, Result<(), String>>
                })
            } else {
                None
            };

            let queue_emit = Arc::clone(&queue);
            LookupEngine::run(&cancel, local_fn, online_opt, move |update| {
                Self::post_event(
                    hwnd_raw,
                    &queue_emit,
                    UiEvent::LookupUpdate { session_id, update },
                );
                Box::pin(async {})
            })
            .await;
        });
    }

    fn process_events(&mut self) {
        let mut drained = Vec::new();
        if let Ok(mut q) = self.events.lock() {
            drained.extend(q.drain(..));
        }
        let mut changed = false;
        let mut animate = false;

        for ev in drained {
            match ev {
                UiEvent::PanelAction(action) => {
                    if self.panel.is_visible() { self.handle_panel_action(action); }
                }
                UiEvent::LookupUpdate { session_id, update } => {
                    if session_id != self.session_id {
                        continue;
                    }
                    if update.complete && !update.text.is_empty() {
                        if let (Some(db), Some(ctx)) = (&self.favorites, &self.last_context) {
                            if db.fill(ctx, &update.text).unwrap_or(0) > 0 { self.refresh_favorites(); }
                        }
                    }
                    changed = true;
                    self.panel.model_mut(|m| {
                        m.loading = update.loading;
                        m.complete = update.complete;
                        m.offline = update.offline;
                        if !update.text.is_empty() {
                            m.answer = update.text.clone();
                        }
                        if !update.note.is_empty() {
                            m.match_note = update.note.clone();
                        }
                        if !update.message.is_empty() && m.message.is_empty() {
                            m.message = update.message.clone();
                        }
                        if let Some(ref reference) = update.reference {
                            m.dictionary_text = reference.text();
                            m.dictionary_note = reference.note().to_string();
                        }
                    });
                }
                UiEvent::UsageSummary { session_id, usage } => {
                    if session_id != self.session_id {
                        continue;
                    }
                    if let Some(u) = usage.usage {
                        changed = true;
                        let summary = match u.cached {
                            Some(c) if c > 0 => format!(
                                "输入 {}（缓存 {}） · 输出 {} · 共 {} tokens",
                                u.input, c, u.output, u.total
                            ),
                            _ => format!(
                                "输入 {} · 输出 {} · 共 {} tokens",
                                u.input, u.output, u.total
                            ),
                        };
                        self.panel.model_mut(|m| {
                            m.usage_summary = Some(summary);
                        });
                    }
                    if self.settings.is_open() {
                        self.push_usage_page(0);
                    }
                }
                UiEvent::ErrorNote { session_id, note } => {
                    if session_id != self.session_id {
                        continue;
                    }
                    changed = true;
                    animate = true;
                    self.panel.model_mut(|m| {
                        if !note.is_empty() {
                            m.message = note;
                        }
                    });
                }
                UiEvent::RegionSelectDone(rect_opt) => {
                    if let Some(rect) = rect_opt {
                        let post = self.region_poster();
                        let handle = self.runtime.handle().clone();
                        self.region.begin_capture_and_translate(
                            rect,
                            RegionRunCtx {
                                prefs: &self.prefs,
                                runtime: &handle,
                                coord_hwnd: self.coord_hwnd,
                                dict: self.dictionary.clone(),
                                ledger: self.ledger.clone(),
                                post,
                            },
                        );
                        self.last_shown_at = Some(Instant::now());
                    }
                }
                UiEvent::RegionAction(action) => {
                    match action {
                        RegionOverlayAction::ToggleInteractionMode => {
                            self.prefs.region_interaction_mode =
                                match self.prefs.region_interaction_mode {
                                    presstrans_platform::RegionInteractionMode::ClickCopy => {
                                        presstrans_platform::RegionInteractionMode::SelectText
                                    }
                                    presstrans_platform::RegionInteractionMode::SelectText => {
                                        presstrans_platform::RegionInteractionMode::ClickCopy
                                    }
                                };
                            let _ = self.prefs.save();
                            let mode = self.prefs.region_interaction_mode;
                            self.region
                                .overlay
                                .update_state(|st| st.interaction_mode = mode);
                            if self.settings.is_open() {
                                self.settings
                                    .push_state(&self.settings_snapshot(false, None));
                            }
                        }
                        RegionOverlayAction::Reselect => {
                            self.start_region_selection();
                        }
                        RegionOverlayAction::OpenSettings => {
                            self.dismiss(true);
                            self.open_settings(false, Some("service"));
                        }
                        other => {
                            let post = self.region_poster();
                            let handle = self.runtime.handle().clone();
                            let toggle = matches!(other, RegionOverlayAction::ToggleFavorite);
                            let demo = matches!(other, RegionOverlayAction::LoadMockDemo);
                            self.region.handle_action(
                                other,
                                RegionRunCtx {
                                    prefs: &self.prefs,
                                    runtime: &handle,
                                    coord_hwnd: self.coord_hwnd,
                                    dict: self.dictionary.clone(),
                                    ledger: self.ledger.clone(),
                                    post,
                                },
                                self.favorites.as_ref(),
                            );
                            if toggle {
                                self.refresh_favorites();
                            }
                            if demo {
                                self.region.sync_favorite(self.favorites.as_ref(), false);
                            }
                        }
                    }
                }
                UiEvent::Region(region_ev) => {
                    let ready = matches!(
                        region_ev,
                        RegionEvent::Finish { .. } | RegionEvent::ApplyReadyDoc { .. }
                    );
                    self.region.apply_event(region_ev);
                    if ready {
                        self.region.sync_favorite(self.favorites.as_ref(), false);
                        if self.settings.is_open() {
                            self.push_usage_page(0);
                        }
                    }
                }
                UiEvent::SettingsCmd(cmd) => {
                    self.handle_settings_command(cmd);
                }
                UiEvent::ConnectionTestResult { ok, message } => {
                    self.settings.push_connection_test(ok, &message);
                }
                UiEvent::RunCaptureTest => {
                    self.run_capture_test_now();
                }
            }
        }

        if changed {
            self.panel.sync_layout(animate);
        }
    }

    fn sync_region_overlay_prefs(&self) {
        if self.region.overlay.is_visible() {
            let mode = self.prefs.region_interaction_mode;
            let online = self.online_available();
            let style = self.prefs.popup_style;
            let font = self.prefs.popup_font;
            let ink = self.prefs.popup_ink;
            let en = resolve_locale(&self.prefs.interface_language) == UiLocale::En;
            self.region.overlay.update_state(|st| {
                st.interaction_mode = mode;
                st.online_configured = online;
                st.popup_style = style;
                st.popup_font = font;
                st.popup_ink = ink;
                st.english_ui = en;
            });
        }
    }

    fn refresh_favorites(&self) {
        let items = self.favorites.as_ref().and_then(|db| db.list().ok());
        self.settings.push_favorites(items.as_deref());
    }

    fn handle_settings_command(&mut self, cmd: SettingsCommand) {
        match cmd {
            SettingsCommand::Ready => {
                let open_manual = std::mem::take(&mut self.pending_open_manual);
                let init_tab = self.pending_initial_tab.take();
                let snap = self.settings_snapshot(open_manual, init_tab.as_deref());
                self.settings.push_state(&snap);
            }
            SettingsCommand::UpdatePrefs { patch } => {
                let prev_tray = self.prefs.tray_icon_visible;
                let prev_trigger = self.prefs.trigger_mode;
                patch.apply_to(&mut self.prefs);
                let tray_changed = self.prefs.tray_icon_visible != prev_tray;
                let trigger_changed = self.prefs.trigger_mode != prev_trigger;
                let _ = self.prefs.save();
                self.sync_region_overlay_prefs();
                if tray_changed {
                    self.tray
                        .set_visible(self.prefs.tray_icon_visible, "PressTrans");
                }
                if trigger_changed {
                    set_trigger_mode(self.coord_hwnd, self.prefs.trigger_mode);
                }
                self.sync_tray_tooltip();
                self.panel.set_appearance(self.appearance_config());
                if self.settings.is_open() {
                    self.settings.push_state(&self.settings_snapshot(false, None));
                }
            }
            SettingsCommand::SaveService {
                provider,
                base_url,
                model,
                region_vision_model,
                api_key,
            } => {
                self.prefs.provider = match provider.as_str() {
                    "OpenAI" => ServiceProvider::OpenAI,
                    "Alibaba Cloud" => ServiceProvider::Bailian,
                    "Moonshot / Kimi" => ServiceProvider::Moonshot,
                    "Custom" => ServiceProvider::Custom,
                    _ => ServiceProvider::DeepSeek,
                };
                self.prefs.base_url = base_url.trim().to_string();
                self.prefs.model = model.trim().to_string();
                self.prefs.region_vision_model = region_vision_model.trim().to_string();
                let trimmed_key = api_key.trim();
                if !trimmed_key.is_empty() {
                    if let Err(err) = Credentials::save(trimmed_key, &self.prefs.base_url) {
                        let msg = format!("保存密钥失败：{err}");
                        self.settings.push_toast("err", &msg);
                        return;
                    }
                }
                let has_key = Credentials::load(&self.prefs.base_url)
                    .map(|k| !k.trim().is_empty())
                    .unwrap_or(false);
                if has_key {
                    self.prefs.online_enabled = true;
                }
                let _ = self.prefs.save();
                self.sync_tray_tooltip();
                self.sync_region_overlay_prefs();
                if self.settings.is_open() {
                    self.settings.push_state(&self.settings_snapshot(false, None));
                    if has_key {
                        self.settings.push_toast("ok", "在线服务配置已保存并启用");
                    } else {
                        self.settings.push_toast("warn", "服务地址已保存，请输入对应 API Key");
                    }
                }
            }
            SettingsCommand::TestConnection {
                provider: _,
                base_url,
                model,
                api_key,
            } => {
                let effective_key = if !api_key.trim().is_empty() {
                    api_key.trim().to_string()
                } else {
                    Credentials::load(base_url.trim()).unwrap_or_default()
                };
                let url = base_url.trim().to_string();
                let mdl = model.trim().to_string();
                let hwnd_raw = self.coord_hwnd.0 as isize;
                let queue = Arc::clone(&self.events);
                self.runtime.spawn(async move {
                    let res = translator::test_connection(&url, &mdl, &effective_key).await;
                    let (ok, message) = match res {
                        Ok(ms) => (true, format!("连接成功（{ms} ms）· 模型 {mdl}")),
                        Err(e) => (false, e),
                    };
                    Self::post_event(hwnd_raw, &queue, UiEvent::ConnectionTestResult { ok, message });
                });
            }
            SettingsCommand::ClearApiKey => {
                Credentials::clear();
                self.sync_tray_tooltip();
                self.sync_region_overlay_prefs();
                if self.settings.is_open() {
                    self.settings.push_state(&self.settings_snapshot(false, None));
                    self.settings.push_toast("ok", "已清除本机 API 密钥");
                }
            }
            SettingsCommand::StartRegionTranslate => {
                self.start_region_selection();
            }
            SettingsCommand::ManualLookup { text } => {
                if let Some(ctx) = ContextBuilder::make(&text, None, "PressTrans") {
                    let cursor = cursor_position();
                    let mon = monitor_for_point(cursor);
                    self.begin_lookup(
                        ctx,
                        None,
                        mon.work_area,
                        cursor,
                        Vec::new(),
                        mon.scale,
                        None,
                    );
                }
            }
            SettingsCommand::LoadFavorites => self.refresh_favorites(),
            SettingsCommand::RemoveFavorite { id } => {
                if let Some(db) = &self.favorites {
                    if db.remove(id).is_err() { self.settings.push_favorites(None); return; }
                    if let Some(ctx) = &self.last_context {
                        let saved = db.contains(ctx).unwrap_or(false);
                        self.panel.model_mut(|m| m.saved = saved);
                        if self.panel.is_visible() { self.panel.sync_layout(false); }
                    }
                }
                self.region.sync_favorite(self.favorites.as_ref(), false);
                self.refresh_favorites();
            }
            SettingsCommand::LoadUsage { offset } => {
                self.push_usage_page(offset);
            }
            SettingsCommand::PreviewPopup => self.show_demo_popup(),
            SettingsCommand::RegionDemo => self.show_region_demo(),
            SettingsCommand::CaptureTest => {
                self.capture_status = "5 秒后检测光标下取词，请将鼠标悬停在其他应用文字上…".to_string();
                self.settings.push_capture_status(&self.capture_status);
                let hwnd_raw = self.coord_hwnd.0 as isize;
                let queue = Arc::clone(&self.events);
                self.runtime.spawn(async move {
                    tokio::time::sleep(Duration::from_secs(5)).await;
                    Self::post_event(hwnd_raw, &queue, UiEvent::RunCaptureTest);
                });
            }
        }
    }

    fn push_usage_page(&self, offset: usize) {
        let day_start = presstrans_platform::local_day_start_unix_secs();
        if let Some(ref db) = self.ledger {
            if let Ok(page) = db.page(offset, 50, day_start) {
                self.settings.push_usage(&UsagePagePayload::from(&page));
            }
        }
    }

    fn run_capture_test_now(&mut self) {
        let pt = cursor_position();
        let status = match foreground_app() {
            Some(fg) => {
                match self
                    .uia
                    .capture(fg.pid, &fg.name, Some(pt), Duration::from_millis(350))
                {
                    Ok(cap) => format!(
                        "UIA 成功 ({})：\"{}\"",
                        fg.name,
                        cap.context.selection.chars().take(40).collect::<String>()
                    ),
                    Err(CaptureFailure::Unsupported | CaptureFailure::NoSelection)
                        if self.prefs.screen_ocr_fallback => {
                        let mon = monitor_for_point(pt);
                        let crop_rect = Rect::new(
                            (pt.x - 210.0 * mon.scale).floor(),
                            (pt.y - 60.0 * mon.scale).floor(),
                            (420.0 * mon.scale).round(),
                            (120.0 * mon.scale).round(),
                        );
                        if let Some(img) = capture_rect(crop_rect) {
                            if let Some((word, _, _)) = recognize_word_at_point(&img, crop_rect, pt)
                            {
                                format!("WinRT OCR 成功 ({})：\"{}\"", fg.name, word)
                            } else {
                                format!("UIA 不支持 ({})，WinRT OCR 未检测到词", fg.name)
                            }
                        } else {
                            format!("UIA 不支持 ({})，屏幕截图失败", fg.name)
                        }
                    }
                    Err(err) => format!("检测结束 ({})：{err}", fg.name),
                }
            }
            None => "未检测到前台窗口".to_string(),
        };
        self.capture_status = status.clone();
        self.settings.push_capture_status(&status);
    }

    fn handle_panel_action(&mut self, action: LookupAction) {
        match action {
            LookupAction::Close => self.dismiss(true),
            LookupAction::ToggleDetails => {
                self.panel.model_mut(|m| m.expanded = !m.expanded);
                self.panel.sync_layout(true);
            }
            LookupAction::ToggleDictionary => {
                self.panel
                    .model_mut(|m| m.dictionary_expanded = !m.dictionary_expanded);
                self.panel.sync_layout(true);
            }
            LookupAction::ToggleContext => {
                self.panel
                    .model_mut(|m| m.context_expanded = !m.context_expanded);
                self.panel.sync_layout(true);
            }
            LookupAction::ToggleFavorite => {
                let model = self.panel.model_snapshot();
                let Some(ctx) = &self.last_context else { return };
                if model.preview || ctx.selection != model.selection { return; }
                let answer = if model.complete { model.answer.as_str() } else { "" };
                match self.favorites.as_ref().and_then(|db| db.toggle(ctx, answer).ok()) {
                    Some(saved) => {
                        self.panel.model_mut(|m| m.saved = saved);
                        self.refresh_favorites();
                    }
                    None => self.panel.model_mut(|m| { m.message = "收藏失败 / Could not save".into(); m.expanded = true; }),
                }
                self.panel.sync_layout(false);
            }
            LookupAction::CopyMeaning => {
                let (meaning, _) = self.panel.model_snapshot().answer_parts();
                let _ = clipboard::copy_text(&meaning);
            }
            LookupAction::CopyOriginal => {
                let sel = self.panel.model_snapshot().selection;
                let _ = clipboard::copy_text(&sel);
            }
            LookupAction::CopyFullAnswer => {
                let ans = self.panel.model_snapshot().answer;
                let _ = clipboard::copy_text(&ans);
            }
            LookupAction::CopyContext => {
                let ctx = self.panel.model_snapshot().context;
                let _ = clipboard::copy_text(&ctx);
            }
            LookupAction::ExplainFurther | LookupAction::RetryOnline => {
                let detail = matches!(action, LookupAction::ExplainFurther);
                if let Some(ctx) = self.last_context.clone() {
                    if let Some(cancel) = self.active_cancel.take() {
                        cancel.cancel();
                    }
                    self.session_id = self.session_id.wrapping_add(1);
                    let session_id = self.session_id;
                    let cancel = CancellationToken::new();
                    self.active_cancel = Some(cancel.clone());
                    let online = self.online_available();
                    self.panel.model_mut(|m| {
                        m.loading = online;
                        m.complete = false;
                        m.message.clear();
                        m.answer.clear();
                        m.match_note.clear();
                        m.dictionary_text.clear();
                        m.dictionary_note.clear();
                        m.usage_summary = None;
                        m.offline = false;
                        if detail {
                            m.expanded = true;
                        }
                    });
                    self.panel.sync_layout(true);
                    self.spawn_lookup_task(session_id, ctx, detail, cancel);
                }
            }
        }
    }
}

fn find_dictionary_path() -> Option<PathBuf> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            candidates.push(dir.join("dictionary.sqlite"));
            candidates.push(dir.join("resources").join("dictionary.sqlite"));
        }
    }
    candidates.push(AppPreferences::app_data_dir().join("dictionary.sqlite"));
    if let Ok(cwd) = std::env::current_dir() {
        candidates.push(cwd.join("resources").join("dictionary.sqlite"));
        candidates.push(cwd.join("..").join("resources").join("dictionary.sqlite"));
    }
    candidates.into_iter().find(|p| p.is_file())
}

unsafe extern "system" fn coord_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    let ptr = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const RefCell<AppCoordinator>;
    if ptr.is_null() {
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }
    let coord_rc = Rc::from_raw(ptr);
    let _keep = Rc::clone(&coord_rc);
    std::mem::forget(coord_rc);

    let coord_ref = &*_keep;

    match msg {
        WM_APP_DISPATCH => {
            if let Ok(mut coord) = coord_ref.try_borrow_mut() {
                coord.process_events();
            }
            LRESULT(0)
        }
        WM_APP_SHOW_SETTINGS => {
            if let Ok(mut coord) = coord_ref.try_borrow_mut() {
                let tab = if coord.online_available() {
                    None
                } else {
                    Some("service")
                };
                coord.open_settings(false, tab);
            }
            LRESULT(0)
        }
        WM_APP_TRIGGER_LOOKUP => {
            let pt = if wparam.0 != 0 || lparam.0 != 0 {
                Point::new(wparam.0 as isize as i32 as f64, lparam.0 as i32 as f64)
            } else {
                cursor_position()
            };
            if let Ok(mut coord) = coord_ref.try_borrow_mut() {
                coord.trigger_pointer_lookup(pt);
            }
            LRESULT(0)
        }
        WM_APP_DISMISS_POPUP => {
            if let Ok(mut coord) = coord_ref.try_borrow_mut() {
                coord.dismiss(false);
            }
            LRESULT(0)
        }
        WM_HOTKEY => {
            if let Ok(mut coord) = coord_ref.try_borrow_mut() {
                match wparam.0 as i32 {
                    HOTKEY_SELECTION => coord.trigger_selection_lookup(),
                    HOTKEY_POINTER => {
                        let pt = cursor_position();
                        coord.trigger_pointer_lookup(pt);
                    }
                    HOTKEY_REGION => coord.start_region_selection(),
                    _ => {}
                }
            }
            LRESULT(0)
        }
        WM_APP_TRAY => {
            let mouse_msg = (lparam.0 as u32) & 0xFFFF;
            if mouse_msg == WM_RBUTTONUP || mouse_msg == WM_LBUTTONUP {
                if let Ok(mut coord) = coord_ref.try_borrow_mut() {
                    coord.show_tray_menu();
                }
            } else if mouse_msg == TRAY_BALLOON_CLICK {
                if let Ok(mut coord) = coord_ref.try_borrow_mut() {
                    let tab = if coord.online_available() {
                        None
                    } else {
                        Some("service")
                    };
                    coord.open_settings(false, tab);
                }
            }
            LRESULT(0)
        }
        WM_DESTROY => {
            stop_dismissal_hooks();
            stop_trigger_hook();
            unregister_all(hwnd);
            PostQuitMessage(0);
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

fn main() {
    enable_per_monitor_v2_dpi();
    unsafe {
        let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
    }

    let _mutex = unsafe { CreateMutexW(None, false, w!("Local\\PressTransWindowsSingleInstance")) };
    if unsafe { GetLastError() } == ERROR_ALREADY_EXISTS {
        unsafe {
            if let Ok(existing) =
                FindWindowExW(HWND_MESSAGE, None, w!("PressTransCoordinator"), None)
            {
                if !existing.0.is_null() {
                    let _ = PostMessageW(existing, WM_APP_SHOW_SETTINGS, WPARAM(0), LPARAM(0));
                }
            }
        }
        return;
    }

    let _ = std::thread::Builder::new()
        .name("ocr-warmup".to_string())
        .spawn(|| {
            let _ = presstrans_platform::warmup_ocr_engine();
        });

    let d2d = Rc::new(D2DResources::new().expect("initialize Direct2D/DirectWrite"));
    let panel = LookupPanelWindow::new(Rc::clone(&d2d)).expect("create lookup panel");
    let highlight = WordHighlightWindow::new().expect("create highlight overlay");
    let region = RegionCoordinator::new(Rc::clone(&d2d)).expect("create region coordinator");
    let settings = SettingsWindow::new();

    let coord_hwnd = unsafe {
        let hinstance = GetModuleHandleW(None).expect("module handle");
        let class_name = w!("PressTransCoordinator");
        let wc = WNDCLASSEXW {
            cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
            lpfnWndProc: Some(coord_wnd_proc),
            hInstance: hinstance.into(),
            lpszClassName: class_name,
            ..Default::default()
        };
        let _ = RegisterClassExW(&wc);
        CreateWindowExW(
            Default::default(),
            class_name,
            w!("PressTransCoordinator"),
            Default::default(),
            0,
            0,
            0,
            0,
            HWND_MESSAGE,
            None,
            hinstance,
            None,
        )
        .expect("create coordinator window")
    };

    let is_first_run = !AppPreferences::default_path().exists();
    let prefs = AppPreferences::load();
    presstrans_platform::repair_app_data_permissions();
    let dictionary = find_dictionary_path().and_then(|p| OfflineDictionary::open(p).ok().map(Arc::new));
    let ledger = UsageLedger::open(AppPreferences::app_data_dir().join("usage.sqlite"))
        .ok()
        .map(Arc::new);

    let tray = TrayIcon::new(coord_hwnd, "PressTrans", prefs.tray_icon_visible);
    let _hotkeys = register_default_hotkeys(coord_hwnd);
    set_trigger_mode(coord_hwnd, prefs.trigger_mode);

    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .worker_threads(2)
        .build()
        .expect("tokio runtime");

    let coord = Rc::new(RefCell::new(AppCoordinator {
        coord_hwnd,
        runtime,
        events: Arc::new(Mutex::new(VecDeque::new())),
        d2d,
        panel,
        highlight,
        region,
        settings,
        uia: UiaCaptureService::new(),
        tray,
        prefs,
        capture_status: String::new(),
        is_first_run,
        pending_open_manual: false,
        pending_initial_tab: None,
        dictionary,
        ledger,
        favorites: Favorites::open(AppPreferences::app_data_dir().join("favorites.sqlite")).ok(),
        session_id: 0,
        active_cancel: None,
        last_context: None,
        last_shown_at: None,
        last_trigger_at: None,
    }));

    coord.borrow().sync_tray_tooltip();

    // Dispatch after the renderer releases its RefCell borrow (including menu clicks).
    let panel_hwnd = coord_hwnd.0 as isize;
    let panel_queue = Arc::clone(&coord.borrow().events);
    coord.borrow().panel.set_action_handler(move |action| {
        AppCoordinator::post_event(panel_hwnd, &panel_queue, UiEvent::PanelAction(action));
    });

    let hwnd_for_region = coord_hwnd.0 as isize;
    let queue_for_region = Arc::clone(&coord.borrow().events);
    coord.borrow().region.overlay.set_action_handler(move |action| {
        AppCoordinator::post_event(hwnd_for_region, &queue_for_region, UiEvent::RegionAction(action));
    });

    let hwnd_for_settings = coord_hwnd.0 as isize;
    let queue_for_settings = Arc::clone(&coord.borrow().events);
    coord.borrow().settings.set_command_handler(move |cmd| {
        AppCoordinator::post_event(hwnd_for_settings, &queue_for_settings, UiEvent::SettingsCmd(cmd));
    });

    unsafe {
        let raw = Rc::into_raw(Rc::clone(&coord)) as isize;
        SetWindowLongPtrW(coord_hwnd, GWLP_USERDATA, raw);
    }

    let args: Vec<String> = std::env::args().collect();
    let is_silent = args.iter().any(|a| a == "--silent");
    if args.iter().any(|a| a == "--region-demo") {
        coord.borrow_mut().show_region_demo();
    } else if args.iter().any(|a| a == "--demo") {
        coord.borrow_mut().show_demo_popup();
    } else if args.iter().any(|a| a == "--settings") {
        coord.borrow_mut().open_settings(false, None);
    } else if !is_silent {
        let mut c = coord.borrow_mut();
        let needs_api = c.is_first_run || (c.prefs.online_enabled && !c.online_available());
        let lang = c.prefs.interface_language.clone();
        if needs_api {
            c.open_settings(false, Some("service"));
            c.tray.show_balloon(
                tr("欢迎使用 PressTrans", &lang),
                tr(
                    "请在设置中配置 API Key 以开启高质量在线翻译（框选快捷键 Ctrl+Shift+S）",
                    &lang,
                ),
            );
        } else {
            c.tray.show_balloon(
                tr("PressTrans 已在后台就绪", &lang),
                tr(
                    "Ctrl+Shift+S 框选翻译 · Alt+Shift+T 划词查词 · 点击此通知或托盘图标打开设置",
                    &lang,
                ),
            );
        }
    }

    unsafe {
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, HWND::default(), 0, 0).as_bool() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
}
