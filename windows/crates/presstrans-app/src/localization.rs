use windows::Win32::Globalization::GetUserDefaultUILanguage;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UiLocale {
    En,
    ZhHans,
    ZhHant,
}

pub fn resolve_locale(pref: &str) -> UiLocale {
    match pref {
        "en" => UiLocale::En,
        "zh-Hans" => UiLocale::ZhHans,
        "zh-Hant" => UiLocale::ZhHant,
        _ => system_locale(),
    }
}

fn system_locale() -> UiLocale {
    let langid = unsafe { GetUserDefaultUILanguage() };
    let primary = langid & 0x03FF;
    let sub = (langid >> 10) & 0x003F;
    // LANG_CHINESE = 0x04; Traditional sublangs: 0x01 (TW), 0x03 (HK), 0x05 (MO)
    if primary == 0x04 {
        if matches!(sub, 0x01 | 0x03 | 0x05) {
            UiLocale::ZhHant
        } else {
            UiLocale::ZhHans
        }
    } else {
        UiLocale::En
    }
}

pub fn tr(key: &'static str, pref: &str) -> &'static str {
    match resolve_locale(pref) {
        UiLocale::ZhHans => key,
        UiLocale::En => match key {
            "框选区域翻译" => "Translate Region",
            "试一试框选翻译" => "Try Region Translation",
            "查询选中文字" => "Look Up Selection",
            "手动查询…" => "Manual Lookup…",
            "预览浮窗" => "Preview Popover",
            "设置…" => "Settings…",
            "隐藏菜单栏图标" => "Hide Tray Icon",
            "退出 PressTrans" => "Quit PressTrans",
            "设计预览" => "Design preview",
            "没有读到选中文字。请先选中一个词或句子，再按 Alt+Shift+T。" => "No selected text found. Select a word or sentence first, then press Alt+Shift+T.",
            "此处是受保护的输入区域，无法查询。" => "This is a protected input field and cannot be read.",
            "未能直接读取指针下的文字。可在设置中开启屏幕识字，或选中文字后按 Alt+Shift+T。" => "Could not read text under the pointer directly. Enable Screen OCR in Settings, or select text and press Alt+Shift+T.",
            "目标窗口运行于更高权限（管理员模式），当前无法直接读取文字。" => "The target app is running elevated (Administrator), so text cannot be read directly.",
            "请先选中或指定需要查询的文字。" => "Please select or enter text to look up.",
            "尚未配置在线服务" => "Online service is not configured yet",
            "离线词典尚未准备就绪，请在设置中开启在线服务。" => "Offline dictionary is not ready; enable Online Service in Settings.",
            "无法验证服务地址" => "Unable to validate service endpoint URL",
            "密钥未通过校验，请重新保存 API 密钥" => "Authentication failed; please re-save your API key",
            "请求过于频繁，请稍后再试" => "Rate limited; please try again shortly",
            "当前模型不支持图片输入，请在设置中选择支持视觉的模型" => "The configured model does not support vision input; choose a vision model in Settings",
            "未能连接在线服务，请检查网络与地址配置" => "Could not connect to the online service; check your network and Base URL",
            "在线服务返回了不完整的结果" => "The online service returned an incomplete response",
            "拖动框选翻译区域 · Esc 取消" => "Drag to select translation region · Esc to cancel",
            "截图中…" => "Capturing…",
            "识别中…" => "Recognizing…",
            "识图中…" => "Vision OCR…",
            "识图" => "Vision",
            "翻译中" => "Translating",
            "需要录屏权限" => "Capture Unavailable",
            "未能完成" => "Failed",
            "1:1 译文" => "1:1 Translation",
            "本地词典" => "Offline Dict",
            "1:1 模拟排版" => "1:1 Demo",
            "当前使用离线词典；开启在线服务可获得完整语境排版译文。" => "Using offline dictionary; enable Online Service for full contextual layout translation.",
            "尚未配置在线 API Key，当前为离线词典回退。请在「设置 → 服务」填入 API Key 获得完整译文。" => "No API key configured — using offline dictionary fallback. Add your API key in Settings → Service.",
            "当前已关闭在线翻译（离线词典模式）；开启在线服务可获得完整语境排版译文。" => "Online translation is off (offline dictionary mode); enable it for full contextual translation.",
            "DeepSeek 默认模型不支持识图，已自动切换为「本地 OCR + 文本模型」翻译。" => "DeepSeek default model does not support Vision — automatically switched to Local OCR + Text LLM.",
            "当前模型不支持图片输入，已自动回退「本地 OCR + 文本模型」完成翻译。" => "Model does not support Vision — automatically fell back to Local OCR + Text LLM.",
            "欢迎使用 PressTrans" => "Welcome to PressTrans",
            "请在设置中配置 API Key 以开启高质量在线翻译（框选快捷键 Ctrl+Shift+S）" => "Configure an API Key in Settings for full-quality translation (Region: Ctrl+Shift+S).",
            "PressTrans 已在后台就绪" => "PressTrans is ready in the background",
            "Ctrl+Shift+S 框选翻译 · Alt+Shift+T 划词查词 · 点击此通知或托盘图标打开设置" => "Ctrl+Shift+S Region · Alt+Shift+T Selection · Click here or tray icon for Settings.",
            "未在选区内识别到清晰文字。可点击「识图」调用多模态模型，或扩大选区。" => "No clear text detected in the selection. Click Vision or expand the region.",
            "未能截取选区画面，请重试。" => "Could not capture the selected screen region; please try again.",
            "已复制" => "Copied",
            "自定义排版协议 JSON" => "Region Layout Protocol JSON",
            "复制 JSON" => "Copy JSON",
            _ => key,
        },
        UiLocale::ZhHant => match key {
            "框选区域翻译" => "框選區域翻譯",
            "试一试框选翻译" => "試試框選翻譯",
            "查询选中文字" => "查詢選中文字",
            "手动查询…" => "手動查詢…",
            "预览浮窗" => "預覽浮窗",
            "设置…" => "設定…",
            "隐藏菜单栏图标" => "隱藏系統匣圖示",
            "退出 PressTrans" => "結束 PressTrans",
            "设计预览" => "設計預覽",
            "没有读到选中文字。请先选中一个词或句子，再按 Alt+Shift+T。" => "未能讀取選中文字。請先選取詞語或句子，再按 Alt+Shift+T。",
            "此处是受保护的输入区域，无法查询。" => "此處為受保護的輸入區域，無法查詢。",
            "未能直接读取指针下的文字。可在设置中开启屏幕识字，或选中文字后按 Alt+Shift+T。" => "未能直接讀取指標下的文字。可在設定中開啟螢幕辨識，或選取文字後按 Alt+Shift+T。",
            "目标窗口运行于更高权限（管理员模式），当前无法直接读取文字。" => "目標視窗以較高權限（系統管理員）執行，目前無法直接讀取文字。",
            "请先选中或指定需要查询的文字。" => "請先選取或輸入要查詢的文字。",
            "尚未配置在线服务" => "尚未設定線上服務",
            "离线词典尚未准备就绪，请在设置中开启在线服务。" => "離線詞典尚未就緒，請在設定中開啟線上服務。",
            "无法验证服务地址" => "無法驗證服務位址",
            "密钥未通过校验，请重新保存 API 密钥" => "金鑰驗證失敗，請重新儲存 API 金鑰",
            "请求过于频繁，请稍后再试" => "請求過於頻繁，請稍後再試",
            "当前模型不支持图片输入，请在设置中选择支持视觉的模型" => "目前模型不支援圖片輸入，請在設定中選擇支援視覺的模型",
            "未能连接在线服务，请检查网络与地址配置" => "無法連線至線上服務，請檢查網路與位址設定",
            "在线服务返回了不完整的结果" => "線上服務傳回的結果不完整",
            "拖动框选翻译区域 · Esc 取消" => "拖曳框選翻譯區域 · Esc 取消",
            "截图中…" => "截圖中…",
            "识别中…" => "辨識中…",
            "识图中…" => "視覺辨識中…",
            "识图" => "視覺辨識",
            "翻译中" => "翻譯中",
            "需要录屏权限" => "擷取不可用",
            "未能完成" => "未能完成",
            "1:1 译文" => "1:1 譯文",
            "本地词典" => "本機詞典",
            "1:1 模拟排版" => "1:1 模擬排版",
            "当前使用离线词典；开启在线服务可获得完整语境排版译文。" => "目前使用離線詞典；開啟線上服務可取得完整語境排版譯文。",
            "尚未配置在线 API Key，当前为离线词典回退。请在「设置 → 服务」填入 API Key 获得完整译文。" => "尚未設定線上 API Key，目前為離線詞典回退。請在「設定 → 服務」填入 API Key 取得完整譯文。",
            "当前已关闭在线翻译（离线词典模式）；开启在线服务可获得完整语境排版译文。" => "目前已關閉線上翻譯（離線詞典模式）；開啟線上服務可取得完整語境排版譯文。",
            "DeepSeek 默认模型不支持识图，已自动切换为「本地 OCR + 文本模型」翻译。" => "DeepSeek 預設模型不支援視覺辨識，已自動切換為「本機 OCR + 文字模型」翻譯。",
            "当前模型不支持图片输入，已自动回退「本地 OCR + 文本模型」完成翻译。" => "目前模型不支援圖片輸入，已自動回退「本機 OCR + 文字模型」完成翻譯。",
            "欢迎使用 PressTrans" => "歡迎使用 PressTrans",
            "请在设置中配置 API Key 以开启高质量在线翻译（框选快捷键 Ctrl+Shift+S）" => "請在設定中填入 API Key 以開啟高品質線上翻譯（框選快速鍵 Ctrl+Shift+S）。",
            "PressTrans 已在后台就绪" => "PressTrans 已在背景就緒",
            "Ctrl+Shift+S 框选翻译 · Alt+Shift+T 划词查词 · 点击此通知或托盘图标打开设置" => "Ctrl+Shift+S 框選翻譯 · Alt+Shift+T 選詞查詢 · 點擊此通知或系統匣開啟設定。",
            "未在选区内识别到清晰文字。可点击「识图」调用多模态模型，或扩大选区。" => "未在選區內辨識到清晰文字。可點擊「視覺辨識」或擴大選區。",
            "未能截取选区画面，请重试。" => "未能擷取選區畫面，請重試。",
            "已复制" => "已複製",
            "自定义排版协议 JSON" => "自訂排版協議 JSON",
            "复制 JSON" => "複製 JSON",
            _ => key,
        },
    }
}
