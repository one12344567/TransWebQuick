use presstrans_core::{
    BlockRole, CanvasSize, FontWeight, LayoutTextBlock, NormalizedBox, RawLine, Rect,
    RegionBlockMerger, RegionColorSampler, RegionLayoutSnapper, RegionLayoutSolver,
    RegionMathParser, RegionMockTemplates, RegionSoMRenderer, RegionTranslationCache,
    RegionTranslationCodec, RegionTranslationDocument, RgbaImage, Size, SourceMode, SurfaceTheme,
    TextAlign, TranslationPolicy, CacheKey,
};

fn fill_rgba_rect(img: &mut RgbaImage, x: usize, y: usize, w: usize, h: usize, rgba: [u8; 4]) {
    let x1 = (x + w).min(img.width as usize);
    let y1 = (y + h).min(img.height as usize);
    for py in y..y1 {
        for px in x..x1 {
            let i = (py * img.width as usize + px) * 4;
            img.data[i..i + 4].copy_from_slice(&rgba);
        }
    }
}

#[test]
fn region_layout_protocol_and_solver_and_codecs() {
    // 1. Vision bottom-left normalized rect -> top-left 0...1000 NormalizedBox.
    let top_left_box = NormalizedBox::from_vision(Rect::new(0.1, 0.8, 0.3, 0.1));
    assert_eq!(top_left_box, NormalizedBox::new(100, 100, 300, 100));

    // 2. Protocol JSON round-trip.
    let doc = RegionMockTemplates::build(Size::new(520.0, 300.0), SurfaceTheme::Light);
    let json = doc.pretty_json();
    assert!(json.contains("\"version\": 1") && json.contains("\"blocks\""));
    let decoded: RegionTranslationDocument = serde_json::from_str(&json).unwrap();
    assert_eq!(decoded, doc);

    // 3. Spatial preservation in RegionBlockMerger.
    let mut l1 = RawLine::new(NormalizedBox::new(40, 40, 360, 70), "Release Notes");
    l1.bg_hex = Some("#FFFFFF".into());
    l1.fg_hex = Some("#111111".into());
    let mut l2 = RawLine::new(NormalizedBox::new(780, 45, 170, 42), "v2.0");
    l2.bg_hex = Some("#E0ECFF".into());
    l2.fg_hex = Some("#1D4ED8".into());
    let mut l3 = RawLine::new(
        NormalizedBox::new(150, 380, 680, 46),
        "First line of the centered paragraph",
    );
    l3.bg_hex = Some("#FFFFFF".into());
    l3.fg_hex = Some("#111111".into());
    let mut l4 = RawLine::new(
        NormalizedBox::new(150, 440, 640, 46),
        "Second line continuing the paragraph",
    );
    l4.bg_hex = Some("#FFFFFF".into());
    l4.fg_hex = Some("#111111".into());
    let mut l5 = RawLine::new(NormalizedBox::new(720, 840, 220, 64), "Continue");
    l5.bg_hex = Some("#2563EB".into());
    l5.fg_hex = Some("#FFFFFF".into());

    let merged = RegionBlockMerger::merge(&[l1, l2, l3, l4, l5], None, None, None);
    assert_eq!(merged.len(), 4);
    assert_eq!(merged[0].source, "Release Notes");
    assert_eq!(merged[0].role, BlockRole::Heading);
    assert_eq!(merged[1].source, "v2.0");
    assert!(merged[1].box_rect.x > 700);
    assert_eq!(merged[2].lines, 2);
    assert!(merged[2].source.contains("First line") && merged[2].source.contains("Second line"));
    assert_eq!(merged[3].source, "Continue");
    assert!(merged[3].box_rect.y > 800);

    // 4. Layout solver clamps within canvas bounds and keeps readable font sizes.
    let canvas_size = Size::new(520.0, 300.0);
    let solved = RegionLayoutSolver::solve(&doc, canvas_size);
    assert_eq!(solved.len(), doc.blocks.len());
    for item in &solved {
        assert!(item.frame.min_x() >= 0.0 && item.frame.min_y() >= 0.0);
        assert!(
            item.frame.max_x() <= canvas_size.width + 0.01
                && item.frame.max_y() <= canvas_size.height + 0.01
        );
        assert!(item.font_size >= 9.5);
    }

    // 6. Streaming NDJSON and JSON codec tests for Text-LLM & Multimodal VLM.
    let partial_ndjson = "{\"id\":\"b1\",\"t\":\"快速开始\"}\n{\"id\":\"b2\",\"t\":\"测试版\"}\n{\"id\":\"b3\",\"t\":\"正在流式输出";
    let partial_map = RegionTranslationCodec::parse_text_updates(partial_ndjson);
    assert_eq!(partial_map.get("b1").map(String::as_str), Some("快速开始"));
    assert_eq!(partial_map.get("b2").map(String::as_str), Some("测试版"));
    assert_eq!(partial_map.len(), 2);

    let fenced_json = "```json\n{\"blocks\":[{\"id\":\"b1\",\"translation\":\"标题\"},{\"id\":\"b2\",\"text\":\"正文\"}]}\n```";
    let fenced_map = RegionTranslationCodec::parse_text_updates(fenced_json);
    assert_eq!(fenced_map.get("b1").map(String::as_str), Some("标题"));
    assert_eq!(fenced_map.get("b2").map(String::as_str), Some("正文"));

    let array_json = r#"[{"id":"b1","t":"确认"},{"id":"b2","t":"取消"}]"#;
    let array_map = RegionTranslationCodec::parse_text_updates(array_json);
    assert_eq!(array_map.get("b1").map(String::as_str), Some("确认"));
    assert_eq!(array_map.get("b2").map(String::as_str), Some("取消"));

    let vision_ndjson = "{\"id\":\"b1\",\"box\":[40,50,300,90],\"src\":\"Quick Start\",\"t\":\"快速开始\",\"align\":\"leading\",\"role\":\"heading\",\"lines\":1}\n{\"id\":\"b2\",\"box\":[700,820,240,110],\"src\":\"Next\",\"t\":\"下一步\",\"align\":\"center\",\"role\":\"button\",\"lines\":1}";
    let vision_blocks = RegionTranslationCodec::parse_vision_blocks(vision_ndjson);
    assert_eq!(vision_blocks.len(), 2);
    assert_eq!(vision_blocks[0].box_rect, NormalizedBox::new(40, 50, 300, 90));
    assert_eq!(vision_blocks[0].role, BlockRole::Heading);
    assert_eq!(vision_blocks[1].align, TextAlign::Center);
    assert_eq!(vision_blocks[1].role, BlockRole::Button);
    assert_eq!(vision_blocks[1].translation, "下一步");

    let vision_wrapper = "```json\n{\"blocks\":[{\"id\":\"v1\",\"box\":{\"x\":100,\"y\":200,\"w\":400,\"h\":120},\"source\":\"Body\",\"translation\":\"正文内容\",\"lines\":2}]}\n```";
    let wrapped_blocks = RegionTranslationCodec::parse_vision_blocks(vision_wrapper);
    assert_eq!(wrapped_blocks.len(), 1);
    assert_eq!(wrapped_blocks[0].box_rect, NormalizedBox::new(100, 200, 400, 120));
    assert_eq!(wrapped_blocks[0].lines, 2);

    let bbox_ndjson = "{\"id\":\"b1\",\"bbox\":[68,255,735,305],\"src\":\"ClaudeCode Project\",\"t\":\"ClaudeCode 项目\",\"align\":\"leading\",\"role\":\"body\",\"lines\":1}\n{\"id\":\"b2\",\"bbox\":[915,465,960,515],\"src\":\"3d\",\"t\":\"3天\",\"align\":\"trailing\",\"role\":\"caption\",\"lines\":1}";
    let bbox_blocks = RegionTranslationCodec::parse_vision_blocks(bbox_ndjson);
    assert_eq!(bbox_blocks.len(), 2);
    assert_eq!(bbox_blocks[0].box_rect, NormalizedBox::new(68, 255, 667, 50));
    assert_eq!(bbox_blocks[1].box_rect, NormalizedBox::new(915, 465, 45, 50));
    assert_eq!(bbox_blocks[1].align, TextAlign::Trailing);

    let ocr_anchor = vec![
        LayoutTextBlock::new(
            "o1",
            NormalizedBox::new(67, 280, 671, 147),
            "ClaudeCode Project",
            "ClaudeCode Project",
        ),
        LayoutTextBlock::new(
            "o2",
            NormalizedBox::new(923, 528, 40, 85),
            "3d",
            "3d",
        ),
    ];
    let snapped = RegionLayoutSnapper::snap(&bbox_blocks, &ocr_anchor);
    assert_eq!(snapped[0].box_rect, ocr_anchor[0].box_rect);
    assert_eq!(snapped[0].translation, "ClaudeCode 项目");
    assert_eq!(snapped[1].box_rect, ocr_anchor[1].box_rect);
    assert_eq!(snapped[1].translation, "3天");
    assert_eq!(snapped[1].align, TextAlign::Trailing);

    // 7. Sidebar list regression.
    let raw_sidebar = |x, y, w, h, text, bg: &str, fg: &str| {
        let mut r = RawLine::new(NormalizedBox::new(x, y, w, h), text);
        r.bg_hex = Some(bg.into());
        r.fg_hex = Some(fg.into());
        r
    };
    let sidebar_lines = vec![
        raw_sidebar(70, 40, 120, 75, "atk-agent", "#F7F8FA", "#6B7280"),
        raw_sidebar(70, 250, 660, 80, "ClaudeCode Project Optimization And Iteration", "#FFFFFF", "#1F2937"),
        raw_sidebar(70, 460, 520, 75, "Agent Project Redesign And Planning", "#FFFFFF", "#1F2937"),
        raw_sidebar(925, 465, 26, 68, "3d", "#FFFFFF", "#6B7280"),
        raw_sidebar(70, 670, 500, 84, "Development Journey PPT Creation", "#FFFFFF", "#1F2937"),
        raw_sidebar(925, 675, 26, 68, "3d", "#FFFFFF", "#6B7280"),
    ];
    let mut sidebar_blocks = RegionBlockMerger::merge(&sidebar_lines, Some("#FFFFFF"), None, None);
    assert_eq!(sidebar_blocks.len(), 6);
    assert!(sidebar_blocks
        .iter()
        .all(|b| b.role != BlockRole::Badge && b.role != BlockRole::Button));
    let trailing_3d: Vec<_> = sidebar_blocks.iter().filter(|b| b.source == "3d").collect();
    assert_eq!(trailing_3d.len(), 2);
    assert!(trailing_3d.iter().all(|b| b.align == TextAlign::Trailing));

    sidebar_blocks[1].translation = "ClaudeCode 项目优化与迭代".into();
    sidebar_blocks[2].translation = "Agent 项目重新设计与规划".into();
    sidebar_blocks[3].translation = "3天".into();
    sidebar_blocks[4].translation = "开发历程 PPT 制作".into();
    sidebar_blocks[5].translation = "3天".into();
    let sidebar_doc = RegionTranslationDocument::new(
        SourceMode::TextLLM,
        CanvasSize::new(680.0, 220.0),
        SurfaceTheme::Light,
        sidebar_blocks,
    );
    let solved_sidebar = RegionLayoutSolver::solve(&sidebar_doc, Size::new(680.0, 220.0));
    assert!((solved_sidebar[1].font_size - solved_sidebar[2].font_size).abs() < 0.01);
    assert!((solved_sidebar[2].font_size - solved_sidebar[4].font_size).abs() < 0.01);
    assert!(solved_sidebar[3].frame.width >= 24.0);
    assert!(solved_sidebar[3].erase_frame.width > solved_sidebar[3].frame.width);

    // 8. Distinct-background button.
    let mut button_line = RawLine::new(NormalizedBox::new(750, 850, 160, 50), "Save");
    button_line.bg_hex = Some("#2663EB".into());
    button_line.fg_hex = Some("#FFFFFF".into());
    let mut button_blocks = RegionBlockMerger::merge(&[button_line], Some("#1C1F26"), None, None);
    assert_eq!(button_blocks.len(), 1);
    assert_eq!(button_blocks[0].role, BlockRole::Button);
    assert_eq!(button_blocks[0].align, TextAlign::Center);
    button_blocks[0].translation = "保存更改".into();
    let solved_button = RegionLayoutSolver::solve(
        &RegionTranslationDocument::new(
            SourceMode::TextLLM,
            CanvasSize::new(480.0, 280.0),
            SurfaceTheme::Dark,
            button_blocks,
        ),
        Size::new(480.0, 280.0),
    );
    assert!(solved_button[0].frame.max_x() <= 450.0);

    // 10. Unified output language & parenthetical terminology rules.
    let mixed_policy = TranslationPolicy::new("Chinese (Simplified)", "Chinese (Simplified)", true, "English");
    let t_prompt = RegionTranslationCodec::text_system_prompt(&mixed_policy);
    let v_prompt = RegionTranslationCodec::vision_system_prompt(&mixed_policy);
    assert!(t_prompt.contains("NEVER mix output languages") && t_prompt.contains("in parentheses"));
    assert!(v_prompt.contains("NEVER mix output languages") && v_prompt.contains("in parentheses"));

    // 11. Role-scoped disjoint clustering.
    let mk_block = |id, box_rect, src, trans, align, role, font_pt| {
        let mut b = LayoutTextBlock::new(id, box_rect, src, trans);
        b.align = align;
        b.role = role;
        b.font_pt = Some(font_pt);
        b
    };
    let mixed_font_blocks = vec![
        mk_block("r1", NormalizedBox::new(60, 200, 600, 110), "Row One", "第一行文本", TextAlign::Leading, BlockRole::Body, 15.6),
        mk_block("r2", NormalizedBox::new(60, 440, 500, 100), "Row Two", "第二行文本", TextAlign::Leading, BlockRole::Body, 14.1),
        mk_block("r3", NormalizedBox::new(60, 680, 550, 120), "Row Three", "第三行文本", TextAlign::Leading, BlockRole::Body, 17.4),
        mk_block("c1", NormalizedBox::new(920, 200, 50, 80), "1h", "1小时", TextAlign::Trailing, BlockRole::Caption, 12.5),
        mk_block("c2", NormalizedBox::new(920, 440, 50, 80), "7d", "7天", TextAlign::Trailing, BlockRole::Caption, 12.8),
        mk_block("c3", NormalizedBox::new(920, 680, 50, 80), "7d", "7天", TextAlign::Trailing, BlockRole::Caption, 12.8),
    ];
    let solved_mixed = RegionLayoutSolver::solve(
        &RegionTranslationDocument::new(
            SourceMode::TextLLM,
            CanvasSize::new(500.0, 150.0),
            SurfaceTheme::Light,
            mixed_font_blocks,
        ),
        Size::new(500.0, 150.0),
    );
    assert!((solved_mixed[0].font_size - solved_mixed[1].font_size).abs() < 0.01);
    assert!((solved_mixed[1].font_size - solved_mixed[2].font_size).abs() < 0.01);
    assert_eq!(solved_mixed[3].font_size, solved_mixed[4].font_size);
    assert_eq!(solved_mixed[4].font_size, solved_mixed[5].font_size);
    assert!(solved_mixed[0].font_size > solved_mixed[3].font_size + 1.5);

    // 13. Multi-line prose paragraphs.
    let mk_pt = |x, y, w, h, text, pt| {
        let mut r = RawLine::new(NormalizedBox::new(x, y, w, h), text);
        r.font_pt = Some(pt);
        r
    };
    let prose_lines = vec![
        mk_pt(31, 77, 906, 72, "Such methods allow the model to focus on essential information by retrieving", 11.5),
        mk_pt(31, 196, 891, 65, "a small number of relevant memories, thereby reducing the number of input", 11.5),
        mk_pt(29, 306, 93, 55, "tokens.", 11.5),
        mk_pt(33, 452, 879, 65, "Moreover, existing models [20, 41] typically retrieve a fixed number of clips", 11.5),
        mk_pt(31, 561, 848, 65, "with predetermined durations, such as retrieving three 30-second clips.", 11.5),
        mk_pt(31, 704, 836, 61, "Visual details are essential for many real-world tasks requiring attribute", 11.5),
        mk_pt(29, 806, 867, 65, "recognition, spatial reasoning, or precise scene understanding, while this", 11.5),
        mk_pt(29, 907, 550, 66, "knowledge cannot be fully represented in text.", 11.5),
    ];
    let mut prose_blocks = RegionBlockMerger::merge(&prose_lines, Some("#FAF9F5"), None, None);
    assert_eq!(prose_blocks.len(), 3);
    assert_eq!(prose_blocks[0].lines, 3);
    assert!(prose_blocks[0].source.ends_with("input tokens."));
    assert_eq!(prose_blocks[1].lines, 2);
    assert_eq!(prose_blocks[2].lines, 3);
    prose_blocks[0].translation = "此类方法通过检索少量相关记忆，使模型能够聚焦于关键信息，从而减少输入令牌 (tokens) 的数量。".into();
    prose_blocks[1].translation = "此外，现有模型 [20, 41] 通常检索固定数量且时长预先设定的片段，例如检索三个 30 秒的片段。".into();
    prose_blocks[2].translation = "视觉细节对于许多需要属性识别、空间推理或精确场景理解的真实世界任务至关重要，而这些知识无法完全用文本表示。".into();
    let solved_prose = RegionLayoutSolver::solve(
        &RegionTranslationDocument::new(
            SourceMode::TextLLM,
            CanvasSize::new(512.0, 230.0),
            SurfaceTheme::Light,
            prose_blocks,
        ),
        Size::new(512.0, 230.0),
    );
    assert!(solved_prose[0].line_spacing >= 4.0 && solved_prose[0].tracking > 0.0);

    // 14. Academic multi-column table + horizontal rules + caption + paragraph.
    let mk_comp = |x, y, w, h, text, pt| {
        let mut r = mk_pt(x, y, w, h, text, pt);
        r.has_visual_companion = true;
        r
    };
    let table_lines = vec![
        mk_pt(340, 55, 72, 20, "Embodied", 9.0),
        mk_pt(335, 78, 82, 20, "Reasoning", 9.0),
        mk_pt(435, 55, 80, 20, "Long-Term", 9.0),
        mk_pt(446, 78, 58, 20, "Memory", 9.0),
        mk_pt(540, 55, 86, 20, "Information", 9.0),
        mk_pt(536, 78, 94, 20, "Aggregation", 9.0),
        mk_pt(646, 55, 80, 20, "Preference", 9.0),
        mk_pt(646, 78, 80, 20, "Reasoning", 9.0),
        mk_pt(745, 55, 120, 20, "Task Horizon /", 9.0),
        mk_pt(735, 78, 140, 20, "Max Allowed Steps", 9.0),
        mk_comp(45, 122, 260, 20, "BabyAI [Chevalier-Boisvert et al., 2018]", 9.2),
        mk_pt(790, 122, 25, 18, "—", 9.2),
        mk_comp(45, 147, 205, 20, "ALFRED [Shridhar et al., 2020]", 9.2),
        mk_pt(782, 147, 42, 18, "~ 50", 9.2),
        mk_comp(45, 172, 210, 20, "ALFWorld [Shridhar et al., 2021]", 9.2),
        mk_pt(792, 172, 24, 18, "50", 9.2),
        mk_comp(45, 197, 190, 20, "WebArena [Zhou et al., 2023]", 9.2),
        mk_pt(792, 197, 24, 18, "30", 9.2),
        mk_comp(45, 222, 185, 20, "UserBench [Qian et al., 2025]", 9.2),
        mk_pt(792, 222, 24, 18, "20", 9.2),
        mk_pt(90, 390, 810, 26, "Table 1: Measured agent capability and task horizon comparison across benchmarks.", 10.5),
        mk_pt(30, 455, 910, 32, "consists of a preference set of size N, organized into seven semantic categories, and a candidate pool", 11.2),
        mk_pt(30, 505, 905, 32, "of size 1 + 3M. Among these candidates, one is the golden environment, which fully aligns with", 11.2),
        mk_pt(30, 555, 908, 32, "all preferences, while the remaining 3M candidates are distractors that only partially align with", 11.2),
        mk_pt(30, 605, 620, 32, "them under this setup for evaluation.", 11.2),
    ];
    assert!(RegionBlockMerger::is_numeric_or_symbolic("~ 50"));
    assert!(RegionBlockMerger::is_numeric_or_symbolic("15 - 30"));
    assert!(!RegionBlockMerger::is_numeric_or_symbolic("3d"));

    let divider = |top: &RawLine, bot: &RawLine| top.box_rect.bottom() <= 105 && bot.box_rect.y >= 115;
    let merged_table =
        RegionBlockMerger::merge(&table_lines, Some("#FFFFFF"), Some(346.0), Some(&divider));
    assert_eq!(merged_table.len(), 17);
    let baby_block = merged_table.iter().find(|b| b.source.contains("BabyAI")).unwrap();
    assert_eq!(baby_block.lines, 1);
    assert!(!baby_block.source.contains("ALFRED"));
    let para_block = merged_table
        .iter()
        .find(|b| b.source.contains("preference set"))
        .unwrap();
    assert_eq!(para_block.lines, 4);
    assert_eq!(para_block.role, BlockRole::Body);
    assert_eq!(para_block.weight, FontWeight::Regular);
    let embodied_header = merged_table.iter().find(|b| b.source.contains("Embodied")).unwrap();
    assert_eq!(embodied_header.lines, 2);
    assert_eq!(embodied_header.align, TextAlign::Center);

    let solved_table = RegionLayoutSolver::solve(
        &RegionTranslationDocument::new(
            SourceMode::TextLLM,
            CanvasSize::new(757.0, 346.0),
            SurfaceTheme::Light,
            merged_table.clone(),
        ),
        Size::new(757.0, 346.0),
    );
    for i in 0..solved_table.len() {
        for j in (i + 1)..solved_table.len() {
            let ri = merged_table[i].box_rect.rect(Size::new(757.0, 346.0));
            let rj = merged_table[j].box_rect.rect(Size::new(757.0, 346.0));
            if !ri.intersects(rj) {
                assert!(!solved_table[i].frame.intersects(solved_table[j].frame));
            }
        }
    }

    // 16. Pixel-level horizontal rule and visual companion obstacle detection.
    let mut obs_img = RgbaImage::new(600, 240, [255, 255, 255, 255]);
    // Note: RegionColorSampler uses Vision bottom-left coords; top_v y=0.60..0.72 -> top y=67..96;
    // bot_v y=0.16..0.28 -> top y=173..202. Rule at top-left y=120 sits strictly between them.
    fill_rgba_rect(&mut obs_img, 20, 118, 560, 3, [0, 0, 0, 255]);
    fill_rgba_rect(&mut obs_img, 420, 182, 12, 18, [0, 0, 0, 255]);
    let obs_sampler = RegionColorSampler::from_image(&obs_img).unwrap();
    let top_v = Rect::new(0.08, 0.60, 0.30, 0.12);
    let bot_v = Rect::new(0.08, 0.16, 0.30, 0.12);
    assert!(obs_sampler.has_horizontal_rule(top_v, bot_v));
    assert!(obs_sampler.has_visual_row_companion(bot_v, Size::new(300.0, 120.0)));
    let clearance = obs_sampler.obstacle_free_clearance(bot_v, Size::new(300.0, 120.0));
    assert!(clearance.right() <= 700);

    // 18. Structured document segmentation, formula-line immunity, and Clean Document Reflow.
    let mut p1 = mk_pt(8, 17, 960, 40, "Backbone Models. We evaluate four models.", 11.2);
    p1.has_bold_lead_in = true;
    p1.styled_text = Some("**Backbone Models.** We evaluate four models.".into());
    let mut p2 = mk_pt(8, 122, 960, 39, "Tools. We provide tools:", 11.2);
    p2.has_bold_lead_in = true;
    p2.styled_text = Some("**Tools.** We provide tools:".into());
    let paper_lines = vec![
        p1,
        p2,
        mk_pt(6, 185, 800, 40, "• Sketchpad. A persistent workspace.", 11.2),
        mk_pt(6, 235, 800, 40, "• Retriever. A search tool.", 11.2),
        mk_pt(6, 310, 940, 40, "• Accuracy (Acc): We measure the fraction of instances where the agent make the correct final", 11.2),
        mk_pt(28, 356, 120, 34, "decision.", 11.0),
        mk_pt(6, 410, 940, 40, "• Normalized Satisfaction Ratio (nSAT): We measure partial correctness by", 11.2),
        mk_pt(28, 455, 620, 61, "gold requirements: nSAT = |R_chosen ∩ R_gold| / |R_gold|", 19.3),
    ];
    let paper_blocks = RegionBlockMerger::merge(&paper_lines, Some("#FFFFFF"), Some(325.0), None);
    assert_eq!(paper_blocks.len(), 6);
    assert!(paper_blocks[2].source.contains("Sketchpad") && !paper_blocks[2].source.contains("Retriever"));
    assert_eq!(paper_blocks[4].lines, 2);
    assert!(paper_blocks[4].source.ends_with("decision."));
    assert_ne!(paper_blocks[5].role, BlockRole::Heading);
    assert!(paper_blocks[5].font_pt.unwrap_or(0.0) < 13.0);

    let mut paper_doc = RegionTranslationDocument::new(
        SourceMode::TextLLM,
        CanvasSize::new(504.0, 325.0),
        SurfaceTheme::Light,
        paper_blocks,
    );
    paper_doc.canvas_bg_hex = Some("#FFFFFF".into());
    paper_doc.bg_uniformity = Some(0.92);
    assert!(RegionLayoutSolver::is_clean_document_page(&paper_doc, Size::new(504.0, 325.0)));
    let solved_paper = RegionLayoutSolver::solve(&paper_doc, Size::new(504.0, 325.0));
    let first_fs = solved_paper[0].font_size;
    assert!(solved_paper.iter().all(|s| (s.font_size - first_fs).abs() < 0.001));
    for i in 0..solved_paper.len() {
        for j in (i + 1)..solved_paper.len() {
            assert!(!solved_paper[i].frame.intersects(solved_paper[j].frame));
        }
    }

    // 19. Diagram + Math + Prose mixed page.
    let mut d1 = mk_pt(93, 47, 190, 18, "Inputs of Memory Compressor", 8.5);
    d1.is_bold_line = true;
    d1.relative_stroke = Some(1.32);
    let mut d2 = mk_pt(752, 47, 194, 18, "Memory Tokens Prefix Injection", 8.5);
    d2.is_bold_line = true;
    d2.relative_stroke = Some(1.32);
    let mut d3 = mk_pt(355, 318, 12, 168, "Multimodal Encoder", 9.0);
    d3.is_vertical = true;
    let diagram_lines = vec![
        d1,
        d2,
        d3,
        mk_pt(12, 770, 968, 39, "We then encode each explored step in multimodal memory into a multimodal step representa-", 11.4),
        mk_pt(12, 803, 861, 42, "tion. Each step contains the ego-view image, map view, observation text, and action text:", 11.4),
        mk_pt(12, 923, 396, 49, "environment id: ẽt = et + ptime + penv", 11.4),
        mk_pt(403, 933, 109, 36, ", where pt", 11.2),
        mk_pt(498, 929, 478, 43, "time encodes the step index and penv encodes the", 11.4),
    ];
    let diagram_blocks = RegionBlockMerger::merge(&diagram_lines, Some("#FFFFFF"), Some(759.0), None);
    let mut diagram_doc = RegionTranslationDocument::new(
        SourceMode::TextLLM,
        CanvasSize::new(992.0, 759.0),
        SurfaceTheme::Light,
        diagram_blocks.clone(),
    );
    diagram_doc.canvas_bg_hex = Some("#FFFFFF".into());
    diagram_doc.bg_uniformity = Some(0.78);
    assert!(!RegionLayoutSolver::is_clean_document_page(&diagram_doc, Size::new(992.0, 759.0)));
    let vertical_block = diagram_blocks.iter().find(|b| b.is_vertical).unwrap();
    assert_eq!(vertical_block.source, "Multimodal Encoder");
    let prose_diag = diagram_blocks.iter().find(|b| b.source.contains("explored step")).unwrap();
    assert_eq!(prose_diag.role, BlockRole::Body);
    assert_eq!(prose_diag.weight, FontWeight::Regular);
    let stitched = diagram_blocks.iter().find(|b| b.source.contains("environment id:")).unwrap();
    assert!(stitched.source.contains("where pt") && stitched.source.contains("step index"));

    // 20. Set-of-Mark Renderer & Codec.
    let som_img = RegionSoMRenderer::annotate(&obs_img, &paper_doc.blocks).unwrap();
    assert!(som_img.width > 0 && som_img.height > 0);
    let som_ndjson = "{\"id\":\"b1\",\"t\":\"**5 偏好条件多模态记忆压缩**\",\"weight\":\"bold\"}\n{\"id\":\"b2\",\"t\":\"我们实例化为**偏好条件模块**。\",\"weight\":\"regular\"}";
    let som_updates = RegionTranslationCodec::parse_som_updates(som_ndjson);
    assert_eq!(som_updates.get("b1").unwrap().weight, Some(FontWeight::Bold));
    assert_eq!(
        som_updates.get("b2").unwrap().translation,
        "我们实例化为**偏好条件模块**。"
    );
    assert_eq!(
        LayoutTextBlock::strip_bold_markers("**骨干模型。**我们评估"),
        "骨干模型。我们评估"
    );

    // 21. v3 Compact streaming line protocol.
    let compact_sys = RegionTranslationCodec::compact_text_system_prompt(&mixed_policy, "Chinese (Simplified)");
    assert!(compact_sys.contains("[C]") && compact_sys.contains("WITHOUT parenthetical"));
    let mut cb1 = LayoutTextBlock::new("b1", NormalizedBox::new(10, 10, 100, 30), "Baselines", "Baselines");
    cb1.concise = true;
    let cb2 = LayoutTextBlock::new(
        "b2",
        NormalizedBox::new(10, 80, 700, 60),
        "We evaluate **Memory Compression**.",
        "We evaluate **Memory Compression**.",
    );
    let compact_payload = RegionTranslationCodec::compact_text_user_payload(&[cb1, cb2]);
    assert_eq!(
        compact_payload,
        "b1|[C] Baselines\nb2|We evaluate **Memory Compression**."
    );
    let partial_compact = "b1|[C] 基线\nb2|我们评估**记忆压缩";
    let parsed_partial = RegionTranslationCodec::parse_compact_updates(partial_compact, false);
    assert_eq!(parsed_partial.len(), 1);
    assert_eq!(parsed_partial.get("b1").map(String::as_str), Some("基线"));
    let parsed_final = RegionTranslationCodec::parse_compact_updates(partial_compact, true);
    assert_eq!(parsed_final.len(), 2);
    assert_eq!(parsed_final.get("b2").map(String::as_str), Some("我们评估**记忆压缩"));

    // 22. RegionMathParser AST & literal currency guard.
    let frac_sample = r#"归一化满意度比率：$nSAT = \frac{|R_{\text{chosen}} \cap R_{\text{gold}}|}{|R_{\text{gold}}|}$"#;
    assert!(RegionMathParser::contains_math(frac_sample));
    assert!(RegionMathParser::contains_fraction(frac_sample));
    let plain_frac = RegionMathParser::plain_text(frac_sample);
    assert!(plain_frac.contains('∩') && plain_frac.contains('/') && !plain_frac.contains("\\frac"));

    let tilde_sample = r#"步骤表示 $\tilde{\mathbf{e}}_t = \mathbf{e}_t + \mathbf{p}_t^{\text{time}}$ 和 F1 ($\Delta$ 到 Oracle)"#;
    assert!(RegionMathParser::contains_math(tilde_sample));
    assert!(!RegionMathParser::contains_fraction(tilde_sample));
    let plain_tilde = RegionMathParser::plain_text(tilde_sample);
    assert!(plain_tilde.contains('Δ') && plain_tilde.contains("_t") && plain_tilde.contains("^time"));
    assert!(!RegionMathParser::contains_math("Price is $100 and tax is $20."));

    // 23. Oriented 4-corner geometry.
    let mut o1 = mk_pt(40, 200, 22, 180, "Accuracy (%)", 10.0);
    o1.is_vertical = true;
    o1.angle_deg = -90.0;
    o1.oriented_width_pt = Some(90.0);
    o1.oriented_height_pt = Some(12.0);
    let mut o2 = mk_pt(110, 760, 90, 65, "Memoryless", 9.5);
    o2.angle_deg = -24.0;
    o2.oriented_width_pt = Some(58.0);
    o2.oriented_height_pt = Some(13.0);
    let mut o3 = mk_pt(200, 760, 120, 80, "Text Summarization", 9.5);
    o3.angle_deg = -24.0;
    o3.oriented_width_pt = Some(88.0);
    o3.oriented_height_pt = Some(13.0);
    let oriented_blocks = RegionBlockMerger::merge(&[o1, o2, o3], Some("#FFFFFF"), Some(400.0), None);
    assert_eq!(oriented_blocks.len(), 3);
    assert!(oriented_blocks[1].concise && (oriented_blocks[1].angle_deg + 24.0).abs() < 0.1);
    let mut oriented_doc = RegionTranslationDocument::new(
        SourceMode::TextLLM,
        CanvasSize::new(500.0, 400.0),
        SurfaceTheme::Light,
        oriented_blocks,
    );
    oriented_doc.canvas_bg_hex = Some("#FFFFFF".into());
    oriented_doc.bg_uniformity = Some(0.90);
    assert!(!RegionLayoutSolver::is_clean_document_page(&oriented_doc, Size::new(500.0, 400.0)));
    let solved_oriented = RegionLayoutSolver::solve(&oriented_doc, Size::new(500.0, 400.0));
    assert!((solved_oriented[0].angle_deg + 90.0).abs() < 0.1);
    assert!((solved_oriented[1].angle_deg + 24.0).abs() < 0.1);
    assert!(solved_oriented[1].font_size <= 11.0 && solved_oriented[2].font_size <= 11.0);

    // 24. UI list barriers.
    let mut u1 = RawLine::new(NormalizedBox::new(60, 100, 150, 36), "automation");
    u1.bg_hex = Some("#FFFFFF".into());
    u1.fg_hex = Some("#111111".into());
    u1.has_left_icon = true;
    u1.is_code_identifier = true;
    let mut u2 = RawLine::new(NormalizedBox::new(230, 100, 680, 36), "Interactive guide to design...");
    u2.bg_hex = Some("#FFFFFF".into());
    u2.fg_hex = Some("#777777".into());
    u2.has_visual_companion = true;
    let mut u3 = RawLine::new(NormalizedBox::new(60, 200, 180, 36), "generative_ui");
    u3.bg_hex = Some("#F3F4F6".into());
    u3.fg_hex = Some("#111111".into());
    u3.has_left_icon = true;
    u3.is_code_identifier = true;
    let mut u4 = RawLine::new(NormalizedBox::new(260, 200, 660, 36), "How to render rich widgets...");
    u4.bg_hex = Some("#F3F4F6".into());
    u4.fg_hex = Some("#777777".into());
    u4.has_visual_companion = true;
    let ui_blocks = RegionBlockMerger::merge(&[u1, u2, u3, u4], Some("#FFFFFF"), Some(200.0), None);
    assert_eq!(ui_blocks.len(), 4);
    let mut ui_doc = RegionTranslationDocument::new(
        SourceMode::TextLLM,
        CanvasSize::new(500.0, 200.0),
        SurfaceTheme::Light,
        ui_blocks,
    );
    ui_doc.canvas_bg_hex = Some("#FFFFFF".into());
    ui_doc.bg_uniformity = Some(0.92);
    assert!(!RegionLayoutSolver::is_clean_document_page(&ui_doc, Size::new(500.0, 200.0)));

    // 25. Pure math/numeric skip & garbled math VLM trigger.
    assert!(RegionBlockMerger::is_pure_math_or_numeric("0.310 (Δ=0.506)"));
    assert!(RegionBlockMerger::is_pure_math_or_numeric("0.310 (4=0.506)"));
    assert!(RegionBlockMerger::is_pure_math_or_numeric("MeMento_P"));
    assert!(RegionBlockMerger::is_pure_math_or_numeric("26%"));
    assert!(RegionBlockMerger::is_pure_math_or_numeric("mcp-app-development"));
    assert!(RegionBlockMerger::detect_needs_math_vlm("F1 (A to Oracle)"));
    assert!(RegionBlockMerger::detect_needs_math_vlm(
        "Normalized Satisfaction Ratio: nSAT = |Rchosen n Rgold|"
    ));
    assert!(!RegionBlockMerger::detect_needs_math_vlm("0.310 (4=0.506)"));

    // 26. RegionTranslationCache LRU & effective target language resolution.
    let cache = RegionTranslationCache::new(2);
    let k1 = CacheKey::new("Hello  world", "Chinese (Simplified)", true);
    let k2 = CacheKey::new("Second", "Chinese (Simplified)", true);
    let k3 = CacheKey::new("Third", "Chinese (Simplified)", true);
    cache.set("你好世界", k1.clone());
    cache.set("第二", k2.clone());
    let _ = cache.get(&k1);
    cache.set("第三", k3.clone());
    assert_eq!(cache.get(&k1).as_deref(), Some("你好世界"));
    assert!(cache.get(&k2).is_none());
    assert_eq!(cache.get(&k3).as_deref(), Some("第三"));

    let cn_only = vec![LayoutTextBlock::new(
        "c1",
        NormalizedBox::new(0, 0, 100, 30),
        "这是一段中文测试",
        "这是一段中文测试",
    )];
    assert_eq!(
        RegionTranslationCache::resolve_effective_target_language(&cn_only, &mixed_policy),
        "English"
    );
    let mut mixed_blocks = cn_only;
    mixed_blocks.push(LayoutTextBlock::new(
        "c2",
        NormalizedBox::new(0, 40, 100, 30),
        "This is an English sentence",
        "This is an English sentence",
    ));
    assert_eq!(
        RegionTranslationCache::resolve_effective_target_language(&mixed_blocks, &mixed_policy),
        "Chinese (Simplified)"
    );

    // 27. Strengthened code/math/symbol filtering & sanitize_translation guard.
    assert!(RegionBlockMerger::is_code_identifier("MAX_TOKENS"));
    assert!(RegionBlockMerger::is_code_identifier("computeAttention"));
    assert!(RegionBlockMerger::is_code_identifier("RegionOverlay"));
    assert!(RegionBlockMerger::is_code_identifier("v3.0.1"));
    assert!(RegionBlockMerger::is_code_identifier("--max-tokens=512"));
    assert!(RegionBlockMerger::is_code_identifier("std::vec::Vec"));
    assert!(RegionBlockMerger::is_code_identifier("src/main.rs"));
    assert!(RegionBlockMerger::is_code_identifier("https://api.deepseek.com"));
    assert!(!RegionBlockMerger::is_code_identifier("Settings"));
    assert!(!RegionBlockMerger::is_code_identifier("Continue"));
    assert!(!RegionBlockMerger::is_code_identifier("ClaudeCode Project"));

    assert!(RegionBlockMerger::is_pure_math_or_numeric("f(x) = softmax(W x + b)"));
    assert!(RegionBlockMerger::is_pure_math_or_numeric("∀x ∈ ℝ, P(y|x) ≥ 0"));
    assert!(RegionBlockMerger::is_pure_math_or_numeric("O(n log n)"));
    assert!(RegionBlockMerger::is_pure_math_or_numeric("$E = mc^2$"));
    assert!(RegionBlockMerger::is_pure_math_or_numeric("100ms"));
    assert!(RegionBlockMerger::is_pure_math_or_numeric("7B"));
    assert!(RegionBlockMerger::is_pure_math_or_numeric("[1, 2]"));
    assert!(RegionBlockMerger::is_pure_math_or_numeric("(a)"));
    assert!(!RegionBlockMerger::is_pure_math_or_numeric("3d"));
    assert!(!RegionBlockMerger::is_pure_math_or_numeric("56m"));
    assert!(!RegionBlockMerger::is_pure_math_or_numeric("1h"));
    assert!(!RegionBlockMerger::is_pure_math_or_numeric("Let x = 5 be the input."));
    assert!(!RegionBlockMerger::is_pure_math_or_numeric("We evaluate f(x) = W x on the benchmark."));

    assert_eq!(
        RegionTranslationCodec::sanitize_translation(
            "computeAttention",
            None,
            "计算注意力"
        ),
        "computeAttention"
    );
    assert_eq!(
        RegionTranslationCodec::sanitize_translation(
            "• Evaluates multi-step reasoning.",
            None,
            "评估多步推理。"
        ),
        "• 评估多步推理。"
    );
    assert_eq!(
        RegionTranslationCodec::sanitize_translation(
            "Regular paragraph text.",
            None,
            "**普通段落文本。**"
        ),
        "普通段落文本。"
    );

    let sanitized_prompt =
        RegionTranslationCodec::compact_text_system_prompt(&mixed_policy, "Chinese (Simplified)");
    assert!(!sanitized_prompt.contains("MeMento") && !sanitized_prompt.contains("embedding 2."));
    assert!(sanitized_prompt.contains("NEVER translate mathematical formulas"));

    let mut clean_math_doc = paper_doc.clone();
    clean_math_doc.blocks.push(LayoutTextBlock::new(
        "eq1",
        NormalizedBox::new(40, 720, 420, 48),
        "f(x) = softmax(W x + b)",
        "f(x) = softmax(W x + b)",
    ));
    assert!(!RegionLayoutSolver::is_clean_document_page(
        &clean_math_doc,
        Size::new(504.0, 325.0),
    ));
}

#[test]
fn balanced_chunks_and_compact_update_edge_cases() {
    let mk_blocks = |n: usize| -> Vec<LayoutTextBlock> {
        (0..n)
            .map(|i| {
                LayoutTextBlock::new(
                    format!("b{}", i + 1),
                    NormalizedBox::new(10, (i as i32 * 20) % 900, 300, 20),
                    format!("Line {}", i + 1),
                    format!("Line {}", i + 1),
                )
            })
            .collect()
    };

    assert!(RegionTranslationCodec::partition_balanced_chunks(&[]).is_empty());
    let c1: Vec<usize> = RegionTranslationCodec::partition_balanced_chunks(&mk_blocks(8))
        .iter()
        .map(Vec::len)
        .collect();
    assert_eq!(c1, vec![8]);

    let c2: Vec<usize> = RegionTranslationCodec::partition_balanced_chunks(&mk_blocks(9))
        .iter()
        .map(Vec::len)
        .collect();
    assert_eq!(c2, vec![5, 4]);

    let c3: Vec<usize> = RegionTranslationCodec::partition_balanced_chunks(&mk_blocks(21))
        .iter()
        .map(Vec::len)
        .collect();
    assert_eq!(c3, vec![7, 7, 7]);

    let c4: Vec<usize> = RegionTranslationCodec::partition_balanced_chunks(&mk_blocks(35))
        .iter()
        .map(Vec::len)
        .collect();
    assert_eq!(c4, vec![9, 9, 9, 8]);

    let raw_stream = "- `b1`|你好世界\n* [b2]|[C] 图表标签\n• **b3**|保留 **加粗**\nb4: 尚未结束";
    let partial = RegionTranslationCodec::parse_compact_updates(raw_stream, false);
    assert_eq!(partial.get("b1").map(String::as_str), Some("你好世界"));
    assert_eq!(partial.get("b2").map(String::as_str), Some("图表标签"));
    assert_eq!(partial.get("b3").map(String::as_str), Some("保留 **加粗**"));
    assert!(!partial.contains_key("b4"));

    let raw_final = "b1: 冒号译文\nb2：中文冒号译文\n- `b3`|竖线译文";
    let final_map = RegionTranslationCodec::parse_compact_updates(raw_final, true);
    assert_eq!(final_map.get("b1").map(String::as_str), Some("冒号译文"));
    assert_eq!(final_map.get("b2").map(String::as_str), Some("中文冒号译文"));
    assert_eq!(final_map.get("b3").map(String::as_str), Some("竖线译文"));
}

#[test]
fn oriented_solver_handles_tilted_vertical_and_upside_down_blocks() {
    let mk_oriented = |id: &str, angle: f64, is_vert: bool, tw: f64, th: f64, text: &str| {
        let mut b = LayoutTextBlock::new(
            id,
            NormalizedBox::new(350, 350, 260, 120),
            text,
            text,
        );
        b.angle_deg = angle;
        b.is_vertical = is_vert;
        b.oriented_width_pt = Some(tw);
        b.oriented_height_pt = Some(th);
        b.font_pt = Some(13.0);
        b
    };

    let doc = RegionTranslationDocument::new(
        SourceMode::TextLLM,
        CanvasSize::new(600.0, 400.0),
        SurfaceTheme::Light,
        vec![
            mk_oriented("tilt_pos", 30.0, false, 140.0, 20.0, "倾斜标签"),
            mk_oriented("tilt_neg", -30.0, false, 140.0, 20.0, "反向倾斜"),
            mk_oriented("vert_neg", -90.0, true, 160.0, 22.0, "纵轴标签"),
            mk_oriented("vert_pos", 90.0, true, 160.0, 22.0, "右侧纵轴"),
            mk_oriented("flip_180", 180.0, false, 150.0, 20.0, "倒置文字"),
            mk_oriented("wrap_200", 200.0, false, 150.0, 20.0, "归一化角度"),
        ],
    );
    let solved = RegionLayoutSolver::solve(&doc, Size::new(600.0, 400.0));
    assert_eq!(solved.len(), 6);

    assert!((solved[0].angle_deg - 30.0).abs() < 0.01);
    assert!((solved[1].angle_deg + 30.0).abs() < 0.01);
    assert!((solved[2].angle_deg + 90.0).abs() < 0.01);
    assert!((solved[3].angle_deg - 90.0).abs() < 0.01);
    assert!((solved[4].angle_deg - 180.0).abs() < 0.01);
    // 200 deg normalizes into (-180, 180] as -160 deg.
    assert!((solved[5].angle_deg + 160.0).abs() < 0.01);

    // 180-deg block must NOT use vertical cross-axis height inflation.
    assert!(solved[4].frame.width >= 150.0);
    assert!((solved[4].erase_frame.width - 153.0).abs() < 0.01);
    assert!((solved[4].erase_frame.height - 22.5).abs() < 0.01);
    // Vertical blocks also get tightened (true_w + 3.0, true_h + 2.5) erase patch.
    assert!((solved[2].erase_frame.width - 163.0).abs() < 0.01);
    assert!((solved[2].erase_frame.height - 24.5).abs() < 0.01);
}

#[test]
fn labeled_wide_prose_and_dbnet_overlap_merge_without_breaking_tables() {
    // (a) Bold metadata label beside line 1 of a 12-line wide abstract with -13..-16 DBNet overlaps.
    let mut lines: Vec<RawLine> = Vec::new();
    let mut label = RawLine::new(NormalizedBox::new(72, 453, 40, 44), "摘要：");
    label.is_bold_line = true;
    label.has_visual_companion = true;
    label.font_pt = Some(11.6);
    label.bg_hex = Some("#FFFFFF".into());
    label.fg_hex = Some("#111111".into());
    lines.push(label);

    let abs_specs: &[(i32, i32, i32, &str)] = &[
        (132, 449, 56, "As the use of head-mounted displays becomes common, concerns about visual"),
        (135, 489, 40, "HMDs are known to induce greater fatigue than traditional 2D displays. To"),
        (137, 526, 33, "fatigue in real time from continuously monitored objective measures. We"),
        (135, 555, 40, "manipulated motion and brightness to induce varying levels of visual"),
        (135, 587, 40, "tracking data. Fifty-two participants took part in the study, providing"),
        (135, 620, 40, "they watched video content in VR. Based on the recorded data, we built a"),
        (135, 655, 38, "using a 30-second window of eye-related metrics. The proposed model"),
        (137, 689, 35, "achieved competitive predictive performance under cross-validation,"),
        (135, 720, 40, "indicating that the predictive signal resides primarily in eye-tracking."),
        (131, 747, 54, "Moreover, explainable importance analysis converged on blink counts as"),
        (135, 787, 38, "the most informative signal with fixation duration as a supporting"),
        (135, 818, 40, "contributor through temporal multivariate interactions across viewing."),
    ];
    for &(x, y, h, text) in abs_specs {
        let mut l = RawLine::new(NormalizedBox::new(x, y, 800, h), text);
        l.font_pt = Some(12.0);
        l.bg_hex = Some("#FFFFFF".into());
        l.fg_hex = Some("#222222".into());
        lines.push(l);
    }

    let merged = RegionBlockMerger::merge(&lines, Some("#FFFFFF"), Some(1000.0), None);
    assert_eq!(merged.len(), 2, "expected label + 1 merged abstract block, got {}", merged.len());
    assert_eq!(merged[0].source, "摘要：");
    assert_eq!(merged[0].lines, 1);
    assert_eq!(merged[1].lines, 12);

    // (b) 2-line bold title with -17 DBNet overlap (min_h = 48 -> -35% overlap).
    let mut t1 = RawLine::new(
        NormalizedBox::new(71, 63, 842, 71),
        "Predicting dynamic visual fatigue during passive video viewing in virtual reality",
    );
    t1.is_bold_line = true;
    t1.font_pt = Some(18.0);
    t1.bg_hex = Some("#FFFFFF".into());
    t1.fg_hex = Some("#111111".into());
    let mut t2 = RawLine::new(
        NormalizedBox::new(74, 117, 415, 48),
        "temporal attention-based deep learning model",
    );
    t2.is_bold_line = true;
    t2.font_pt = Some(19.0);
    t2.bg_hex = Some("#FFFFFF".into());
    t2.fg_hex = Some("#111111".into());
    let title_merged = RegionBlockMerger::merge(&[t1, t2], Some("#FFFFFF"), Some(1000.0), None);
    assert_eq!(title_merged.len(), 1);
    assert_eq!(title_merged[0].lines, 2);

    // (c) Same-row fragments with close mid_y MUST NOT merge vertically even with gap >= min_gap.
    let mut r1 = RawLine::new(NormalizedBox::new(100, 200, 200, 40), "Left column text");
    r1.font_pt = Some(12.0);
    let mut r2 = RawLine::new(NormalizedBox::new(120, 218, 220, 40), "Overlapping row text");
    r2.font_pt = Some(12.0);
    // vertical_overlap = 240 - 218 = 22 -> 0.55 >= 0.45, and mid_y diff = 18 <= 20
    let same_row = RegionBlockMerger::merge(&[r1, r2], Some("#FFFFFF"), Some(600.0), None);
    assert_eq!(same_row.len(), 2, "same-row fragments must stay separate");

    // (d) Boundary check around overlap/min_h (0.40 merges, 0.45 stays separate even if gap >= min_gap).
    let mut m1 = RawLine::new(NormalizedBox::new(100, 300, 500, 60), "Upper taller box");
    m1.font_pt = Some(12.0);
    let mut m2 = RawLine::new(NormalizedBox::new(110, 344, 500, 40), "Lower slight overlap");
    m2.font_pt = Some(12.0);
    // min_h = 40, gap = 344 - 360 = -16 >= -18, overlap/min_h = 16/40 = 0.40 < 0.45 -> merges.
    let mut m3 = RawLine::new(NormalizedBox::new(100, 400, 500, 20), "Tight box A");
    m3.font_pt = Some(12.0);
    let mut m4 = RawLine::new(NormalizedBox::new(110, 411, 500, 20), "Tight box B");
    m4.font_pt = Some(12.0);
    // min_h = 20, gap = 411 - 420 = -9 >= -9, overlap/min_h = 9/20 = 0.45 >= 0.45 -> stays separate.
    let tight_mid = RegionBlockMerger::merge(&[m1, m2], Some("#FFFFFF"), Some(600.0), None);
    assert_eq!(tight_mid.len(), 1);
    let same_mid = RegionBlockMerger::merge(&[m3, m4], Some("#FFFFFF"), Some(600.0), None);
    assert_eq!(same_mid.len(), 2);

    // (e) Narrow labeled rows (w < 460) keep the 2-line cap intact.
    let mut n_lbl = RawLine::new(NormalizedBox::new(40, 100, 80, 32), "Field:");
    n_lbl.is_bold_line = true;
    n_lbl.has_visual_companion = true;
    let mut n1 = RawLine::new(NormalizedBox::new(140, 100, 220, 32), "First narrow line");
    n1.has_visual_companion = true;
    let n2 = RawLine::new(NormalizedBox::new(140, 134, 220, 32), "Second narrow line");
    let n3 = RawLine::new(NormalizedBox::new(140, 168, 220, 32), "Third narrow row");
    let narrow = RegionBlockMerger::merge(&[n_lbl, n1, n2, n3], Some("#FFFFFF"), Some(600.0), None);
    assert_eq!(narrow.len(), 3, "narrow companion block must stay capped at 2 lines");
    assert_eq!(narrow[1].lines, 2);
    assert_eq!(narrow[2].lines, 1);
}

#[test]
fn staggered_columns_keep_their_order_when_ocr_results_arrive_reversed() {
    let mut lines = vec![
        RawLine::new(NormalizedBox::new(730, 40, 180, 40), "Right"),
        RawLine::new(NormalizedBox::new(370, 55, 180, 40), "Middle"),
        RawLine::new(NormalizedBox::new(20, 70, 180, 40), "Left"),
    ];
    for _ in 0..3 {
        let blocks = RegionBlockMerger::merge(&lines, None, None, None);
        assert_eq!(blocks.iter().map(|b| b.source.as_str()).collect::<Vec<_>>(), ["Middle", "Right", "Left"]);
        lines.rotate_left(1);
    }
}
