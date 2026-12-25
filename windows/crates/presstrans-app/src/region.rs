use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;

use presstrans_core::{
    BlockUpdate, CacheKey, CanvasSize, LayoutTextBlock, OfflineDictionary, Rect,
    RegionBlockMerger, RegionLayoutSnapper, RegionMockTemplates, RegionSoMRenderer,
    RegionTranslationCache, RegionTranslationCodec, RegionTranslationDocument, RgbaImage, Size,
    SourceMode, SurfaceTheme, UsageLedger,
};
use presstrans_platform::{
    apply_sampled_colors, capture_rect, clipboard, crop_rgba, encode_jpeg_data_url,
    monitor_for_point, monitor_for_rect, quick_infer_theme, recognize_region,
    start_dismissal_hooks, stop_dismissal_hooks, system_dark_mode, AppPreferences, Credentials,
    RegionTranslationRoute, ServiceProvider,
};
use presstrans_render::{
    ActiveRegionRoute, D2DResources, RegionOverlayAction, RegionOverlayState, RegionOverlayWindow,
    RegionPhase, RegionSelectionController, RegionSurfaceMode,
};
use serde_json::json;
use tokio::sync::Semaphore;
use tokio_util::sync::CancellationToken;

use crate::localization::{resolve_locale, tr, UiLocale};
use crate::translator::{stream_raw_completion, CompletionRequest};

pub enum RegionEvent {
    ApplyOcrDoc {
        gen: u64,
        doc: RegionTranslationDocument,
    },
    ApplyReadyDoc {
        gen: u64,
        doc: RegionTranslationDocument,
        route: ActiveRegionRoute,
        notice: Option<String>,
    },
    ApplyTextUpdates {
        gen: u64,
        updates: HashMap<String, String>,
        route: ActiveRegionRoute,
    },
    ApplySoMUpdates {
        gen: u64,
        updates: HashMap<String, BlockUpdate>,
    },
    ApplyVisionPartial {
        gen: u64,
        blocks: Vec<LayoutTextBlock>,
        image: RgbaImage,
        canvas_size: Size,
    },
    Finish {
        gen: u64,
        route: ActiveRegionRoute,
    },
    Error {
        gen: u64,
        message: String,
    },
    SetNotice {
        gen: u64,
        notice: Option<String>,
    },
    ClearCopyBadge {
        gen: u64,
    },
}

pub type PostRegionEvent = Arc<dyn Fn(RegionEvent) + Send + Sync>;

pub struct RegionRunCtx<'a> {
    pub prefs: &'a AppPreferences,
    pub runtime: &'a tokio::runtime::Handle,
    pub coord_hwnd: windows::Win32::Foundation::HWND,
    pub dict: Option<Arc<OfflineDictionary>>,
    pub ledger: Option<Arc<UsageLedger>>,
    pub post: PostRegionEvent,
}

pub struct RegionCoordinator {
    pub selection: RegionSelectionController,
    pub overlay: RegionOverlayWindow,
    pub generation: u64,
    pub active_cancel: Option<CancellationToken>,
    pub screen_rect: Rect,
    pub work_area: Rect,
    pub screen_scale: f64,
    pub last_ocr_blocks: Vec<LayoutTextBlock>,
    pub last_ocr_doc: Option<RegionTranslationDocument>,
}

impl RegionCoordinator {
    pub fn new(d2d: Rc<D2DResources>) -> Result<Self, windows::core::Error> {
        Ok(Self {
            selection: RegionSelectionController::new(Rc::clone(&d2d)),
            overlay: RegionOverlayWindow::new(d2d)?,
            generation: 0,
            active_cancel: None,
            screen_rect: Rect::ZERO,
            work_area: Rect::ZERO,
            screen_scale: 1.0,
            last_ocr_blocks: Vec::new(),
            last_ocr_doc: None,
        })
    }

    pub fn cancel(&mut self) {
        self.generation = self.generation.wrapping_add(1);
        if let Some(c) = self.active_cancel.take() {
            c.cancel();
        }
    }

    pub fn hide(&mut self) {
        self.cancel();
        stop_dismissal_hooks();
        self.selection.cancel();
        self.overlay.hide();
    }

    pub fn present_mock_demo(&mut self, prefs: &AppPreferences) {
        self.cancel();
        let cursor = presstrans_platform::cursor_position();
        let mon = monitor_for_point(cursor);
        let width = (mon.work_area.width * 0.42).clamp(360.0, 540.0).round();
        let height = (mon.work_area.height * 0.38).clamp(220.0, 320.0).round();
        let rect = Rect::new(
            (mon.work_area.mid_x() - width * 0.5).round(),
            (mon.work_area.mid_y() - height * 0.5).round(),
            width,
            height,
        );
        let scale = mon.scale.max(1.0);
        self.screen_rect = rect;
        self.work_area = mon.work_area;
        self.screen_scale = scale;
        let doc = RegionMockTemplates::build(
            Size::new(rect.width / scale, rect.height / scale),
            SurfaceTheme::Light,
        );
        let translated_ids = doc.blocks.iter().map(|b| b.id.clone()).collect();
        let mut st = build_base_state(prefs, rect);
        st.phase = RegionPhase::Ready;
        st.document = doc;
        st.surface_mode = RegionSurfaceMode::Canvas;
        st.active_route = ActiveRegionRoute::MockTemplate;
        st.translated_block_ids = translated_ids;
        self.overlay.present(rect, mon.work_area, scale, st);
    }

    pub fn begin_capture_and_translate(&mut self, rect: Rect, ctx: RegionRunCtx<'_>) {
        self.cancel();
        let gen = self.generation;
        let mon = monitor_for_rect(rect);
        let scale = mon.scale.max(1.0);
        self.screen_rect = rect;
        self.work_area = mon.work_area;
        self.screen_scale = scale;
        self.last_ocr_blocks.clear();
        self.last_ocr_doc = None;

        // Capture BEFORE presenting any overlay window so we never capture our own scrim or UI.
        let image = capture_rect(rect);
        let mut st = build_base_state(ctx.prefs, rect);

        let Some(img) = image else {
            st.surface_mode = RegionSurfaceMode::Canvas;
            st.phase = RegionPhase::Error(
                tr("未能截取选区画面，请重试。", &ctx.prefs.interface_language).to_string(),
            );
            self.overlay.present(rect, mon.work_area, scale, st);
            start_dismissal_hooks(ctx.coord_hwnd, self.overlay.hwnd());
            return;
        };

        st.document.theme = quick_infer_theme(&img);
        st.captured_image = Some(img.clone());
        st.surface_mode = RegionSurfaceMode::InPlace;
        st.phase = RegionPhase::Recognizing;
        self.overlay.present(rect, mon.work_area, scale, st);
        start_dismissal_hooks(ctx.coord_hwnd, self.overlay.hwnd());

        let online_ready = is_online_ready(ctx.prefs);
        let cancel = CancellationToken::new();
        self.active_cancel = Some(cancel.clone());
        let prefs_c = ctx.prefs.clone();
        let canvas_size = Size::new(rect.width / scale, rect.height / scale);
        let dict = ctx.dict;
        let ledger = ctx.ledger;
        let post = ctx.post;

        ctx.runtime.spawn(async move {
            if online_ready && prefs_c.region_route == RegionTranslationRoute::Vision {
                run_vision_pipeline(gen, img, canvas_size, prefs_c, dict, ledger, cancel, post).await;
            } else {
                run_ocr_first_pipeline(
                    gen,
                    img,
                    canvas_size,
                    online_ready,
                    prefs_c,
                    dict,
                    ledger,
                    cancel,
                    post,
                )
                .await;
            }
        });
    }

    pub fn retry_text(
        &mut self,
        prefs: &AppPreferences,
        runtime: &tokio::runtime::Handle,
        dict: Option<Arc<OfflineDictionary>>,
        ledger: Option<Arc<UsageLedger>>,
        post: PostRegionEvent,
    ) {
        let snap = self.overlay.state_snapshot();
        let Some(img) = snap.captured_image.clone() else {
            return;
        };
        self.cancel();
        let gen = self.generation;
        let cancel = CancellationToken::new();
        self.active_cancel = Some(cancel.clone());
        let scale = self.screen_scale.max(1.0);
        let canvas_size = Size::new(self.screen_rect.width / scale, self.screen_rect.height / scale);
        let online_ready = is_online_ready(prefs);
        let prefs_c = prefs.clone();
        let blocks = self.last_ocr_blocks.clone();

        self.overlay.update_state(|st| {
            st.status_notice = None;
            st.phase = RegionPhase::Recognizing;
        });

        runtime.spawn(async move {
            if blocks.is_empty() {
                run_ocr_first_pipeline(
                    gen,
                    img,
                    canvas_size,
                    online_ready,
                    prefs_c,
                    dict,
                    ledger,
                    cancel,
                    post,
                )
                .await;
            } else if online_ready {
                translate_blocks_online(gen, img, blocks, canvas_size, prefs_c, dict, ledger, cancel, post)
                    .await;
            } else {
                offline_fallback_blocks(gen, blocks, canvas_size, &prefs_c, dict, &cancel, &post, None);
            }
        });
    }

    pub fn retry_vision(
        &mut self,
        prefs: &AppPreferences,
        runtime: &tokio::runtime::Handle,
        dict: Option<Arc<OfflineDictionary>>,
        ledger: Option<Arc<UsageLedger>>,
        post: PostRegionEvent,
    ) {
        let snap = self.overlay.state_snapshot();
        let Some(img) = snap.captured_image.clone() else {
            return;
        };
        if !is_online_ready(prefs) {
            self.overlay.update_state(|st| {
                st.phase = RegionPhase::Error(
                    tr("尚未配置在线服务", &prefs.interface_language).to_string(),
                );
            });
            return;
        }
        self.cancel();
        let gen = self.generation;
        let cancel = CancellationToken::new();
        self.active_cancel = Some(cancel.clone());
        let scale = self.screen_scale.max(1.0);
        let canvas_size = Size::new(self.screen_rect.width / scale, self.screen_rect.height / scale);
        let prefs_c = prefs.clone();

        self.overlay.update_state(|st| {
            st.status_notice = None;
            st.active_route = ActiveRegionRoute::VisionLlm;
            st.translated_block_ids.clear();
            st.phase = RegionPhase::Translating {
                completed: 0,
                total: st.document.blocks.len(),
                via_vision: true,
            };
        });

        runtime.spawn(async move {
            run_vision_pipeline(gen, img, canvas_size, prefs_c, dict, ledger, cancel, post).await;
        });
    }

    pub fn sync_favorite(&self, db: Option<&presstrans_core::favorites::Favorites>, toggle: bool) {
        if !self.overlay.is_visible() { return; }
        self.overlay.update_state(|st| {
            if st.phase != RegionPhase::Ready { return; }
            st.favorite = db.and_then(|db| {
                let (entry, answer) = presstrans_core::favorites::region_entry(&st.document.blocks)?;
                if toggle { db.toggle(&entry, &answer).ok() } else { db.contains(&entry).ok() }
            });
        });
    }

    pub fn handle_action(
        &mut self,
        action: RegionOverlayAction,
        ctx: RegionRunCtx<'_>,
        favorites: Option<&presstrans_core::favorites::Favorites>,
    ) {
        let RegionRunCtx { prefs, runtime, dict, ledger, post, .. } = ctx;
        match action {
            RegionOverlayAction::ToggleFavorite => self.sync_favorite(favorites, true),
            RegionOverlayAction::Close => self.hide(),
            RegionOverlayAction::ToggleOriginal => {
                self.overlay.update_state(|st| st.show_original = !st.show_original);
            }
            RegionOverlayAction::ToggleSurfaceMode => {
                self.overlay.update_state(|st| {
                    st.surface_mode = if st.surface_mode == RegionSurfaceMode::InPlace {
                        RegionSurfaceMode::Canvas
                    } else {
                        RegionSurfaceMode::InPlace
                    };
                });
            }
            RegionOverlayAction::ToggleInteractionMode
            | RegionOverlayAction::Reselect
            | RegionOverlayAction::OpenSettings => {
                // Persisted and handled by AppCoordinator in main.rs.
            }
            RegionOverlayAction::CopyText(text) => {
                if !text.is_empty() {
                    let _ = clipboard::copy_text(&text);
                    let gen = self.generation;
                    self.overlay.update_state(|st| {
                        st.copied_all = true;
                        st.copied_block_id = None;
                    });
                    let post_c = Arc::clone(&post);
                    runtime.spawn(async move {
                        tokio::time::sleep(Duration::from_millis(1200)).await;
                        post_c(RegionEvent::ClearCopyBadge { gen });
                    });
                }
            }
            RegionOverlayAction::TogglePin => {
                self.overlay.update_state(|st| st.is_pinned = !st.is_pinned);
            }
            RegionOverlayAction::SnapBack => self.overlay.snap_back(),
            RegionOverlayAction::CopyBlock(block) => {
                let _ = clipboard::copy_text(&LayoutTextBlock::plain_copy_text(&block.translation));
                let gen = self.generation;
                self.overlay.update_state(|st| {
                    st.copied_block_id = Some(block.id.clone());
                    st.copied_all = false;
                });
                let post_c = Arc::clone(&post);
                runtime.spawn(async move {
                    tokio::time::sleep(Duration::from_millis(1200)).await;
                    post_c(RegionEvent::ClearCopyBadge { gen });
                });
            }
            RegionOverlayAction::CopyAll => {
                let snap = self.overlay.state_snapshot();
                let joined = snap
                    .document
                    .blocks
                    .iter()
                    .map(|b| LayoutTextBlock::plain_copy_text(&b.translation))
                    .collect::<Vec<_>>()
                    .join("\n\n");
                if !joined.is_empty() {
                    let _ = clipboard::copy_text(&joined);
                    let gen = self.generation;
                    self.overlay.update_state(|st| {
                        st.copied_all = true;
                        st.copied_block_id = None;
                    });
                    let post_c = Arc::clone(&post);
                    runtime.spawn(async move {
                        tokio::time::sleep(Duration::from_millis(1200)).await;
                        post_c(RegionEvent::ClearCopyBadge { gen });
                    });
                }
            }
            RegionOverlayAction::CopyProtocolJson => {
                let json = self.overlay.state_snapshot().document.pretty_json();
                let _ = clipboard::copy_text(&json);
                let gen = self.generation;
                self.overlay.update_state(|st| st.copied_all = true);
                let post_c = Arc::clone(&post);
                runtime.spawn(async move {
                    tokio::time::sleep(Duration::from_millis(1200)).await;
                    post_c(RegionEvent::ClearCopyBadge { gen });
                });
            }
            RegionOverlayAction::RetryTextLlm => {
                self.retry_text(prefs, runtime, dict, ledger, post);
            }
            RegionOverlayAction::RetryVisionLlm => {
                self.retry_vision(prefs, runtime, dict, ledger, post);
            }
            RegionOverlayAction::LoadMockDemo => self.present_mock_demo(prefs),
        }
    }

    pub fn apply_event(&mut self, ev: RegionEvent) {
        match ev {
            RegionEvent::ClearCopyBadge { gen } if gen == self.generation => {
                self.overlay.update_state(|st| {
                    st.copied_block_id = None;
                    st.copied_all = false;
                });
            }
            RegionEvent::ApplyOcrDoc { gen, doc } if gen == self.generation => {
                self.last_ocr_blocks = doc.blocks.clone();
                self.last_ocr_doc = Some(doc.clone());
                let untranslatable: HashSet<String> = doc
                    .blocks
                    .iter()
                    .filter(|b| {
                        b.is_code_identifier
                            || RegionBlockMerger::is_pure_math_or_numeric(&b.source)
                    })
                    .map(|b| b.id.clone())
                    .collect();
                self.overlay.update_state(|st| {
                    st.document = doc;
                    st.translated_block_ids.extend(untranslatable);
                });
            }
            RegionEvent::ApplyReadyDoc {
                gen,
                doc,
                route,
                notice,
            } if gen == self.generation => {
                let ids: HashSet<String> = doc.blocks.iter().map(|b| b.id.clone()).collect();
                self.overlay.update_state(|st| {
                    st.document = doc;
                    st.translated_block_ids = ids;
                    st.active_route = route;
                    st.status_notice = notice;
                    st.phase = RegionPhase::Ready;
                });
            }
            RegionEvent::ApplyTextUpdates { gen, updates, route } if gen == self.generation => {
                self.overlay.update_state(|st| {
                    let total = st.document.blocks.len();
                    for b in &mut st.document.blocks {
                        if let Some(t) = updates.get(&b.id) {
                            let sanitized = RegionTranslationCodec::sanitize_translation(
                                &b.source,
                                b.styled_source.as_deref(),
                                t,
                            );
                            if !sanitized.is_empty() {
                                b.translation = sanitized;
                                st.translated_block_ids.insert(b.id.clone());
                            }
                        }
                    }
                    st.active_route = route;
                    st.phase = RegionPhase::Translating {
                        completed: st.translated_block_ids.len(),
                        total,
                        via_vision: false,
                    };
                });
            }
            RegionEvent::ApplySoMUpdates { gen, updates } if gen == self.generation => {
                self.overlay.update_state(|st| {
                    let total = st.document.blocks.len();
                    for b in &mut st.document.blocks {
                        if let Some(u) = updates.get(&b.id) {
                            let sanitized = RegionTranslationCodec::sanitize_translation(
                                &b.source,
                                b.styled_source.as_deref(),
                                &u.translation,
                            );
                            if !sanitized.is_empty() {
                                b.translation = sanitized;
                                if let Some(w) = u.weight {
                                    b.weight = w;
                                }
                                st.translated_block_ids.insert(b.id.clone());
                            }
                        }
                    }
                    st.document.mode = SourceMode::VisionLLM;
                    st.active_route = ActiveRegionRoute::VisionLlm;
                    st.phase = RegionPhase::Translating {
                        completed: st.translated_block_ids.len(),
                        total,
                        via_vision: true,
                    };
                });
            }
            RegionEvent::ApplyVisionPartial {
                gen,
                blocks,
                image,
                canvas_size,
            } if gen == self.generation => {
                let snapped = RegionLayoutSnapper::snap(&blocks, &self.last_ocr_blocks);
                let (theme, styled) = apply_sampled_colors(&snapped, &image, canvas_size);
                let ids: HashSet<String> = styled.iter().map(|b| b.id.clone()).collect();
                let count = styled.len();
                let doc = RegionTranslationDocument::new(
                    SourceMode::VisionLLM,
                    CanvasSize::from_size(canvas_size),
                    theme,
                    styled,
                );
                self.overlay.update_state(|st| {
                    st.document = doc;
                    st.translated_block_ids = ids;
                    st.active_route = ActiveRegionRoute::VisionLlm;
                    st.phase = RegionPhase::Translating {
                        completed: count,
                        total: count,
                        via_vision: true,
                    };
                });
            }
            RegionEvent::Finish { gen, route } if gen == self.generation => {
                self.overlay.update_state(|st| {
                    st.active_route = route;
                    st.document.mode = match route {
                        ActiveRegionRoute::VisionLlm => SourceMode::VisionLLM,
                        ActiveRegionRoute::OcrTextLlm => SourceMode::TextLLM,
                        _ => st.document.mode,
                    };
                    st.phase = RegionPhase::Ready;
                });
            }
            RegionEvent::Error { gen, message } if gen == self.generation => {
                self.overlay.update_state(|st| {
                    st.phase = RegionPhase::Error(message);
                });
            }
            RegionEvent::SetNotice { gen, notice } if gen == self.generation => {
                self.overlay.update_state(|st| {
                    st.status_notice = notice;
                });
            }
            _ => {}
        }
    }
}

fn is_online_ready(prefs: &AppPreferences) -> bool {
    prefs.online_enabled
        && !prefs.model.trim().is_empty()
        && Credentials::load(&prefs.base_url)
            .map(|k| !k.trim().is_empty())
            .unwrap_or(false)
}

fn build_base_state(prefs: &AppPreferences, rect: Rect) -> RegionOverlayState {
    RegionOverlayState {
        document: RegionTranslationDocument::new(
            SourceMode::LocalOCRPreview,
            CanvasSize::new(rect.width, rect.height),
            SurfaceTheme::Light,
            Vec::new(),
        ),
        online_configured: is_online_ready(prefs),
        interaction_mode: prefs.region_interaction_mode,
        dark_mode: system_dark_mode(),
        popup_style: prefs.popup_style,
        popup_font: prefs.popup_font,
        popup_ink: prefs.popup_ink,
        english_ui: resolve_locale(&prefs.interface_language) == UiLocale::En,
        ..Default::default()
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_ocr_first_pipeline(
    gen: u64,
    img: RgbaImage,
    canvas_size: Size,
    online_ready: bool,
    prefs: AppPreferences,
    dict: Option<Arc<OfflineDictionary>>,
    ledger: Option<Arc<UsageLedger>>,
    cancel: CancellationToken,
    post: PostRegionEvent,
) {
    let recognized = tokio::task::spawn_blocking({
        let img_c = img.clone();
        move || recognize_region(&img_c, canvas_size)
    })
    .await
    .unwrap_or_else(|_| {
        RegionTranslationDocument::new(
            SourceMode::LocalOCRPreview,
            CanvasSize::from_size(canvas_size),
            SurfaceTheme::Light,
            Vec::new(),
        )
    });
    if cancel.is_cancelled() {
        return;
    }

    if recognized.blocks.is_empty() {
        if online_ready && prefs.region_vision_fallback {
            run_vision_pipeline(gen, img, canvas_size, prefs, dict, ledger, cancel, post).await;
        } else {
            post(RegionEvent::Error {
                gen,
                message: tr(
                    "未在选区内识别到清晰文字。可点击「识图」调用多模态模型，或扩大选区。",
                    &prefs.interface_language,
                )
                .to_string(),
            });
        }
        return;
    }

    let blocks = recognized.blocks.clone();
    post(RegionEvent::ApplyOcrDoc {
        gen,
        doc: recognized,
    });

    if online_ready {
        translate_blocks_online(gen, img, blocks, canvas_size, prefs, dict, ledger, cancel, post)
            .await;
    } else {
        offline_fallback_blocks(gen, blocks, canvas_size, &prefs, dict, &cancel, &post, None);
    }
}

#[allow(clippy::too_many_arguments)]
async fn translate_blocks_online(
    gen: u64,
    img: RgbaImage,
    blocks: Vec<LayoutTextBlock>,
    canvas_size: Size,
    prefs: AppPreferences,
    dict: Option<Arc<OfflineDictionary>>,
    ledger: Option<Arc<UsageLedger>>,
    cancel: CancellationToken,
    post: PostRegionEvent,
) {
    let translatable: Vec<LayoutTextBlock> = blocks
        .iter()
        .filter(|b| !b.is_code_identifier && !RegionBlockMerger::is_pure_math_or_numeric(&b.source))
        .cloned()
        .collect();
    if translatable.is_empty() {
        post(RegionEvent::Finish {
            gen,
            route: ActiveRegionRoute::OcrTextLlm,
        });
        return;
    }

    let policy = prefs.translation_policy();
    let effective_target =
        RegionTranslationCache::resolve_effective_target_language(&translatable, &policy);
    let cache = RegionTranslationCache::shared();

    let mut cached_map = HashMap::new();
    let mut missing = Vec::new();
    for block in &translatable {
        let cache_src = block.styled_source.as_deref().unwrap_or(&block.source);
        let key = CacheKey::new(cache_src, &effective_target, block.concise);
        if let Some(hit) = cache.get(&key) {
            cached_map.insert(block.id.clone(), hit);
        } else {
            missing.push(block.clone());
        }
    }
    if !cached_map.is_empty() {
        post(RegionEvent::ApplyTextUpdates {
            gen,
            updates: cached_map.clone(),
            route: ActiveRegionRoute::OcrTextLlm,
        });
    }

    if !missing.is_empty() {
        let system_prompt =
            RegionTranslationCodec::compact_text_system_prompt(&policy, &effective_target);
        let model = prefs.model.trim().to_string();
        let sem = Arc::new(Semaphore::new(4));
        let mut handles = Vec::new();

        for chunk_vec in RegionTranslationCodec::partition_balanced_chunks(&missing) {
            let sem_c = Arc::clone(&sem);
            let prefs_c = prefs.clone();
            let ledger_c = ledger.clone();
            let cancel_c = cancel.clone();
            let post_c = Arc::clone(&post);
            let sys_c = system_prompt.clone();
            let model_c = model.clone();
            let eff_c = effective_target.clone();

            handles.push(tokio::spawn(async move {
                let Ok(_permit) = sem_c.acquire().await else {
                    return Ok(HashMap::new());
                };
                if cancel_c.is_cancelled() {
                    return Ok(HashMap::new());
                }
                let payload = RegionTranslationCodec::compact_text_user_payload(&chunk_vec);
                let messages = json!([
                    { "role": "system", "content": sys_c },
                    { "role": "user", "content": payload }
                ]);
                let max_tokens = (chunk_vec.len() as u32 * 70 + 300).clamp(1024, 4096);
                let last_sent = Arc::new(std::sync::Mutex::new(HashMap::new()));
                let last_emit = Arc::new(std::sync::Mutex::new(None::<std::time::Instant>));
                let (raw, _) = stream_raw_completion(
                    CompletionRequest {
                        prefs: &prefs_c,
                        ledger: ledger_c.as_ref(),
                        model: &model_c,
                        messages,
                        max_tokens,
                        temperature: 0.0,
                        detail_flag: false,
                        is_vision: false,
                    },
                    &cancel_c,
                    {
                        let last_sent = Arc::clone(&last_sent);
                        let last_emit = Arc::clone(&last_emit);
                        let post_c = Arc::clone(&post_c);
                        move |accumulated| {
                            let last_sent = Arc::clone(&last_sent);
                            let last_emit = Arc::clone(&last_emit);
                            let post_c = Arc::clone(&post_c);
                            Box::pin(async move {
                                let should_emit = {
                                    let guard = last_emit.lock().unwrap();
                                    guard
                                        .map(|t| t.elapsed() >= Duration::from_millis(50))
                                        .unwrap_or(true)
                                };
                                if !should_emit {
                                    return;
                                }
                                let parsed = RegionTranslationCodec::parse_compact_updates(
                                    &accumulated,
                                    false,
                                );
                                if !parsed.is_empty() {
                                    let changed = {
                                        let mut guard = last_sent.lock().unwrap();
                                        if *guard != parsed {
                                            *guard = parsed.clone();
                                            true
                                        } else {
                                            false
                                        }
                                    };
                                    if changed {
                                        *last_emit.lock().unwrap() = Some(std::time::Instant::now());
                                        post_c(RegionEvent::ApplyTextUpdates {
                                            gen,
                                            updates: parsed,
                                            route: ActiveRegionRoute::OcrTextLlm,
                                        });
                                    }
                                }
                            })
                        }
                    },
                )
                .await?;

                let final_map = RegionTranslationCodec::parse_compact_updates(&raw, true);
                for b in &chunk_vec {
                    if let Some(t) = final_map.get(&b.id) {
                        let sanitized = RegionTranslationCodec::sanitize_translation(
                            &b.source,
                            b.styled_source.as_deref(),
                            t,
                        );
                        if !sanitized.is_empty() {
                            let cache_src = b.styled_source.as_deref().unwrap_or(&b.source);
                            RegionTranslationCache::shared().set(
                                sanitized,
                                CacheKey::new(cache_src, &eff_c, b.concise),
                            );
                        }
                    }
                }
                Ok::<_, crate::translator::TranslateError>(final_map)
            }));
        }

        let mut merged = HashMap::new();
        let mut any_error = None;
        for h in handles {
            match h.await {
                Ok(Ok(map)) => merged.extend(map),
                Ok(Err(err)) => {
                    if any_error.is_none() {
                        any_error = Some(err.localized(&prefs.interface_language).to_string());
                    }
                }
                Err(_) => {}
            }
        }
        if cancel.is_cancelled() {
            return;
        }
        if merged.is_empty() && cached_map.is_empty() {
            offline_fallback_blocks(gen, blocks, canvas_size, &prefs, dict, &cancel, &post, any_error);
            return;
        }
        if merged.is_empty() && !cached_map.is_empty() {
            if let Some(err_msg) = any_error {
                post(RegionEvent::SetNotice {
                    gen,
                    notice: Some(err_msg),
                });
            }
            post(RegionEvent::Finish {
                gen,
                route: ActiveRegionRoute::OcrTextLlm,
            });
            return;
        }
        post(RegionEvent::ApplyTextUpdates {
            gen,
            updates: merged.clone(),
            route: ActiveRegionRoute::OcrTextLlm,
        });

        // Targeted single retry pass if 1..=8 requested block IDs were dropped by the model.
        let dropped: Vec<LayoutTextBlock> = missing
            .iter()
            .filter(|b| !merged.contains_key(&b.id) && !cached_map.contains_key(&b.id))
            .cloned()
            .collect();
        if (1..=8).contains(&dropped.len()) && !cancel.is_cancelled() {
            let payload = RegionTranslationCodec::compact_text_user_payload(&dropped);
            let messages = json!([
                { "role": "system", "content": system_prompt },
                { "role": "user", "content": payload }
            ]);
            let max_tokens = (dropped.len() as u32 * 80 + 256).clamp(512, 2048);
            if let Ok((raw, _)) = stream_raw_completion(
                CompletionRequest {
                    prefs: &prefs,
                    ledger: ledger.as_ref(),
                    model: &model,
                    messages,
                    max_tokens,
                    temperature: 0.0,
                    detail_flag: false,
                    is_vision: false,
                },
                &cancel,
                |_| Box::pin(async {}),
            )
            .await
            {
                let retry_map = RegionTranslationCodec::parse_compact_updates(&raw, true);
                if !retry_map.is_empty() {
                    for b in &dropped {
                        if let Some(t) = retry_map.get(&b.id) {
                            let sanitized = RegionTranslationCodec::sanitize_translation(
                                &b.source,
                                b.styled_source.as_deref(),
                                t,
                            );
                            if !sanitized.is_empty() {
                                let cache_src = b.styled_source.as_deref().unwrap_or(&b.source);
                                RegionTranslationCache::shared().set(
                                    sanitized,
                                    CacheKey::new(cache_src, &effective_target, b.concise),
                                );
                            }
                        }
                    }
                    post(RegionEvent::ApplyTextUpdates {
                        gen,
                        updates: retry_map,
                        route: ActiveRegionRoute::OcrTextLlm,
                    });
                }
            }
        }
    }

    // Refine math-heavy blocks with micro-crops when a vision-capable endpoint is configured.
    let math_targets: Vec<LayoutTextBlock> = translatable
        .into_iter()
        .filter(|b| b.needs_math_vlm)
        .take(4)
        .collect();
    if !math_targets.is_empty()
        && (!prefs.region_vision_model.trim().is_empty() || prefs.provider != ServiceProvider::DeepSeek)
    {
        refine_math_blocks(gen, &img, &math_targets, &effective_target, &prefs, ledger, &cancel, &post)
            .await;
    }

    if !cancel.is_cancelled() {
        post(RegionEvent::Finish {
            gen,
            route: ActiveRegionRoute::OcrTextLlm,
        });
    }
}

#[allow(clippy::too_many_arguments)]
async fn refine_math_blocks(
    gen: u64,
    img: &RgbaImage,
    targets: &[LayoutTextBlock],
    effective_target: &str,
    prefs: &AppPreferences,
    ledger: Option<Arc<UsageLedger>>,
    cancel: &CancellationToken,
    post: &PostRegionEvent,
) {
    let vision_model = prefs.effective_vision_model().to_string();
    if vision_model.is_empty() {
        return;
    }
    let sys_prompt = RegionTranslationCodec::math_micro_crop_system_prompt(effective_target);
    let img_w = img.width as f64;
    let img_h = img.height as f64;
    let mut handles = Vec::new();

    for block in targets {
        let pad = 10.0;
        let x0 = ((block.box_rect.x as f64 / 1000.0 * img_w - pad).max(0.0).floor()) as u32;
        let y0 = ((block.box_rect.y as f64 / 1000.0 * img_h - pad).max(0.0).floor()) as u32;
        let x1 = ((block.box_rect.right() as f64 / 1000.0 * img_w + pad).min(img_w).ceil()) as u32;
        let y1 = ((block.box_rect.bottom() as f64 / 1000.0 * img_h + pad).min(img_h).ceil()) as u32;
        let Some(crop) = crop_rgba(img, x0, y0, x1.saturating_sub(x0).max(8), y1.saturating_sub(y0).max(8)) else {
            continue;
        };
        let Some(data_url) = encode_jpeg_data_url(&crop, 512, 88) else {
            continue;
        };
        let prefs_c = prefs.clone();
        let ledger_c = ledger.clone();
        let cancel_c = cancel.clone();
        let post_c = Arc::clone(post);
        let sys_c = sys_prompt.clone();
        let vm_c = vision_model.clone();
        let block_id = block.id.clone();
        let src_hint = block.source.clone();

        handles.push(tokio::spawn(async move {
            let messages = json!([
                { "role": "system", "content": sys_c },
                {
                    "role": "user",
                    "content": [
                        { "type": "text", "text": format!("ID: {block_id}\nOCR hint: {src_hint}") },
                        { "type": "image_url", "image_url": { "url": data_url } }
                    ]
                }
            ]);
            if let Ok((raw, _)) = stream_raw_completion(
                CompletionRequest {
                    prefs: &prefs_c,
                    ledger: ledger_c.as_ref(),
                    model: &vm_c,
                    messages,
                    max_tokens: 320,
                    temperature: 0.0,
                    detail_flag: true,
                    is_vision: true,
                },
                &cancel_c,
                |_| Box::pin(async {}),
            )
            .await
            {
                let parsed = RegionTranslationCodec::parse_compact_updates(&raw, true);
                if !parsed.is_empty() {
                    post_c(RegionEvent::ApplyTextUpdates {
                        gen,
                        updates: parsed,
                        route: ActiveRegionRoute::OcrTextLlm,
                    });
                }
            }
        }));
    }
    for h in handles {
        let _ = h.await;
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_vision_pipeline(
    gen: u64,
    img: RgbaImage,
    canvas_size: Size,
    prefs: AppPreferences,
    dict: Option<Arc<OfflineDictionary>>,
    ledger: Option<Arc<UsageLedger>>,
    cancel: CancellationToken,
    post: PostRegionEvent,
) {
    let recognized = tokio::task::spawn_blocking({
        let img_c = img.clone();
        move || recognize_region(&img_c, canvas_size)
    })
    .await
    .ok();
    if cancel.is_cancelled() {
        return;
    }

    let policy = prefs.translation_policy();
    let model = prefs.effective_vision_model().to_string();
    if model.is_empty() {
        post(RegionEvent::Error {
            gen,
            message: tr("尚未配置在线服务", &prefs.interface_language).to_string(),
        });
        return;
    }

    if let Some(doc) = recognized.filter(|d| !d.blocks.is_empty()) {
        let anchor_blocks = doc.blocks.clone();
        let translatable: Vec<LayoutTextBlock> = anchor_blocks
            .iter()
            .filter(|b| !RegionBlockMerger::is_pure_math_or_numeric(&b.source))
            .cloned()
            .collect();
        post(RegionEvent::ApplyOcrDoc { gen, doc });
        if translatable.is_empty() {
            post(RegionEvent::Finish {
                gen,
                route: ActiveRegionRoute::VisionLlm,
            });
            return;
        }

        if prefs.provider == ServiceProvider::DeepSeek && prefs.region_vision_model.trim().is_empty()
        {
            post(RegionEvent::SetNotice {
                gen,
                notice: Some(
                    tr(
                        "DeepSeek 默认模型不支持识图，已自动切换为「本地 OCR + 文本模型」翻译。",
                        &prefs.interface_language,
                    )
                    .to_string(),
                ),
            });
            translate_blocks_online(
                gen,
                img,
                anchor_blocks,
                canvas_size,
                prefs,
                dict,
                ledger,
                cancel,
                post,
            )
            .await;
            return;
        }

        let annotated = RegionSoMRenderer::annotate(&img, &translatable).unwrap_or_else(|| img.clone());
        let Some(data_url) = encode_jpeg_data_url(&annotated, 1536, 85) else {
            post(RegionEvent::Error {
                gen,
                message: tr("未能完成", &prefs.interface_language).to_string(),
            });
            return;
        };
        let payload = RegionTranslationCodec::som_vision_user_payload(&translatable);
        let messages = json!([
            { "role": "system", "content": RegionTranslationCodec::som_vision_system_prompt(&policy) },
            {
                "role": "user",
                "content": [
                    { "type": "text", "text": format!("Annotated SoM blocks JSON:\n{payload}\nOutput NDJSON only.") },
                    { "type": "image_url", "image_url": { "url": data_url } }
                ]
            }
        ]);
        let max_tokens = (translatable.len() as u32 * 130 + 700).clamp(2048, 4096);
        let last_sent = Arc::new(std::sync::Mutex::new(HashMap::new()));
        let res = stream_raw_completion(
            CompletionRequest {
                prefs: &prefs,
                ledger: ledger.as_ref(),
                model: &model,
                messages,
                max_tokens,
                temperature: 0.0,
                detail_flag: true,
                is_vision: true,
            },
            &cancel,
            {
                let last_sent = Arc::clone(&last_sent);
                let post_c = Arc::clone(&post);
                move |acc| {
                    let last_sent = Arc::clone(&last_sent);
                    let post_c = Arc::clone(&post_c);
                    Box::pin(async move {
                        let parsed = RegionTranslationCodec::parse_som_updates(&acc);
                        if !parsed.is_empty() {
                            let changed = {
                                let mut guard = last_sent.lock().unwrap();
                                if *guard != parsed {
                                    *guard = parsed.clone();
                                    true
                                } else {
                                    false
                                }
                            };
                            if changed {
                                post_c(RegionEvent::ApplySoMUpdates {
                                    gen,
                                    updates: parsed,
                                });
                            }
                        }
                    })
                }
            },
        )
        .await;

        match res {
            Ok((raw, _)) => {
                let final_map = RegionTranslationCodec::parse_som_updates(&raw);
                if final_map.is_empty() {
                    post(RegionEvent::Error {
                        gen,
                        message: tr("在线服务返回了不完整的结果", &prefs.interface_language).to_string(),
                    });
                } else {
                    post(RegionEvent::ApplySoMUpdates {
                        gen,
                        updates: final_map,
                    });
                    post(RegionEvent::Finish {
                        gen,
                        route: ActiveRegionRoute::VisionLlm,
                    });
                }
            }
            Err(crate::translator::TranslateError::VisionUnsupported)
                if !cancel.is_cancelled() && !anchor_blocks.is_empty() =>
            {
                post(RegionEvent::SetNotice {
                    gen,
                    notice: Some(
                        tr(
                            "当前模型不支持图片输入，已自动回退「本地 OCR + 文本模型」完成翻译。",
                            &prefs.interface_language,
                        )
                        .to_string(),
                    ),
                });
                translate_blocks_online(
                    gen,
                    img,
                    anchor_blocks,
                    canvas_size,
                    prefs,
                    dict,
                    ledger,
                    cancel,
                    post,
                )
                .await;
            }
            Err(err) if !cancel.is_cancelled() => {
                post(RegionEvent::Error {
                    gen,
                    message: err.localized(&prefs.interface_language).to_string(),
                });
            }
            Err(_) => {}
        }
        return;
    }

    let Some(data_url) = encode_jpeg_data_url(&img, 1536, 85) else {
        post(RegionEvent::Error {
            gen,
            message: tr("未能完成", &prefs.interface_language).to_string(),
        });
        return;
    };
    let messages = json!([
        { "role": "system", "content": RegionTranslationCodec::vision_system_prompt(&policy) },
        {
            "role": "user",
            "content": [
                { "type": "text", "text": format!("Image size: {}x{}. Normalize all bbox [x1, y1, x2, y2] coordinates to 0..1000 across the full width and full height of this image. Output NDJSON only.", img.width, img.height) },
                { "type": "image_url", "image_url": { "url": data_url } }
            ]
        }
    ]);
    let res = stream_raw_completion(
        CompletionRequest {
            prefs: &prefs,
            ledger: ledger.as_ref(),
            model: &model,
            messages,
            max_tokens: 3072,
            temperature: 0.0,
            detail_flag: true,
            is_vision: true,
        },
        &cancel,
        {
            let img_c = img.clone();
            let post_c = Arc::clone(&post);
            move |acc| {
                let img_c = img_c.clone();
                let post_c = Arc::clone(&post_c);
                Box::pin(async move {
                    let parsed = RegionTranslationCodec::parse_vision_blocks(&acc);
                    if !parsed.is_empty() {
                        post_c(RegionEvent::ApplyVisionPartial {
                            gen,
                            blocks: parsed,
                            image: img_c,
                            canvas_size,
                        });
                    }
                })
            }
        },
    )
    .await;

    match res {
        Ok((raw, _)) => {
            let final_blocks = RegionTranslationCodec::parse_vision_blocks(&raw);
            if final_blocks.is_empty() {
                post(RegionEvent::Error {
                    gen,
                    message: tr("在线服务返回了不完整的结果", &prefs.interface_language).to_string(),
                });
            } else {
                post(RegionEvent::ApplyVisionPartial {
                    gen,
                    blocks: final_blocks,
                    image: img,
                    canvas_size,
                });
                post(RegionEvent::Finish {
                    gen,
                    route: ActiveRegionRoute::VisionLlm,
                });
            }
        }
        Err(err) if !cancel.is_cancelled() => {
            post(RegionEvent::Error {
                gen,
                message: err.localized(&prefs.interface_language).to_string(),
            });
        }
        Err(_) => {}
    }
}

#[allow(clippy::too_many_arguments)]
fn offline_fallback_blocks(
    gen: u64,
    blocks: Vec<LayoutTextBlock>,
    canvas_size: Size,
    prefs: &AppPreferences,
    dict: Option<Arc<OfflineDictionary>>,
    cancel: &CancellationToken,
    post: &PostRegionEvent,
    custom_notice: Option<String>,
) {
    let translated: Vec<LayoutTextBlock> = blocks
        .into_iter()
        .map(|mut b| {
            if let Some(ref d) = dict {
                let res = d.lookup_cancellable(&b.source, cancel);
                if let Some(entry) = res.entries.first() {
                    let first_line = entry
                        .translation
                        .lines()
                        .find(|l| !l.trim().is_empty())
                        .unwrap_or(&entry.translation);
                    b.translation = first_line.trim().to_string();
                }
            }
            b
        })
        .collect();
    let theme = SurfaceTheme::Light;
    let doc = RegionTranslationDocument::new(
        SourceMode::LocalOCRPreview,
        CanvasSize::from_size(canvas_size),
        theme,
        translated,
    );
    let notice = custom_notice.unwrap_or_else(|| {
        let key = if prefs.online_enabled {
            "尚未配置在线 API Key，当前为离线词典回退。请在「设置 → 服务」填入 API Key 获得完整译文。"
        } else {
            "当前已关闭在线翻译（离线词典模式）；开启在线服务可获得完整语境排版译文。"
        };
        tr(key, &prefs.interface_language).to_string()
    });
    post(RegionEvent::ApplyReadyDoc {
        gen,
        doc,
        route: ActiveRegionRoute::OfflineDictionary,
        notice: Some(notice),
    });
}
