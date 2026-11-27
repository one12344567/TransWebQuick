use std::path::{Path, PathBuf};

use presstrans_core::TranslationPolicy;
use serde::{Deserialize, Serialize};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum PreferencesError {
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("json error: {0}")]
    Json(#[from] serde_json::Error),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
pub enum ServiceProvider {
    #[default]
    DeepSeek,
    OpenAI,
    #[serde(rename = "Alibaba Cloud")]
    Bailian,
    #[serde(rename = "Moonshot / Kimi")]
    Moonshot,
    Custom,
}

impl ServiceProvider {
    pub fn display_name(self) -> &'static str {
        match self {
            Self::DeepSeek => "DeepSeek",
            Self::OpenAI => "OpenAI",
            Self::Bailian => "Alibaba Cloud",
            Self::Moonshot => "Moonshot / Kimi",
            Self::Custom => "Custom",
        }
    }

    pub fn base_url(self) -> &'static str {
        match self {
            Self::DeepSeek => "https://api.deepseek.com",
            Self::OpenAI => "https://api.openai.com/v1",
            Self::Bailian => "https://dashscope.aliyuncs.com/compatible-mode/v1",
            Self::Moonshot => "https://api.moonshot.cn/v1",
            Self::Custom => "",
        }
    }

    pub fn default_model(self) -> &'static str {
        match self {
            Self::DeepSeek => "deepseek-flash",
            Self::OpenAI => "gpt-4.1-mini",
            Self::Bailian => "qwen-plus",
            Self::Moonshot => "kimi-k3.1-pro",
            Self::Custom => "",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum RegionTranslationRoute {
    #[default]
    OcrText,
    Vision,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum TriggerMode {
    #[default]
    MiddleClick,
    AltClick,
    HoldLeft,
    Disabled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum PopupStyle {
    #[default]
    Glass,
    Paper,
    Graphite,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum PopupFont {
    #[default]
    System,
    Serif,
    Rounded,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum PopupInk {
    #[default]
    Automatic,
    Blue,
    Green,
    Plum,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum SettingsStyle {
    #[default]
    Glass,
    Paper,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct AppPreferences {
    pub interface_language: String,
    pub tray_icon_visible: bool,
    pub trigger_mode: TriggerMode,
    pub screen_ocr_fallback: bool,
    pub precise_highlight_enabled: bool,

    pub online_enabled: bool,
    pub target_language: String,
    pub explanation_language: String,
    pub same_language_translate: bool,
    pub alternate_language: String,

    pub provider: ServiceProvider,
    pub base_url: String,
    pub model: String,
    pub region_route: RegionTranslationRoute,
    pub region_vision_fallback: bool,
    pub region_vision_model: String,

    pub settings_style: SettingsStyle,
    pub popup_style: PopupStyle,
    pub popup_font: PopupFont,
    pub popup_font_size: f64,
    pub popup_ink: PopupInk,
    pub popup_opacity: f64,
}

impl Default for AppPreferences {
    fn default() -> Self {
        Self {
            interface_language: "system".to_string(),
            tray_icon_visible: true,
            trigger_mode: TriggerMode::MiddleClick,
            screen_ocr_fallback: false,
            precise_highlight_enabled: true,
            online_enabled: false,
            target_language: "Chinese (Simplified)".to_string(),
            explanation_language: "Chinese (Simplified)".to_string(),
            same_language_translate: false,
            alternate_language: "English".to_string(),
            provider: ServiceProvider::DeepSeek,
            base_url: ServiceProvider::DeepSeek.base_url().to_string(),
            model: ServiceProvider::DeepSeek.default_model().to_string(),
            region_route: RegionTranslationRoute::OcrText,
            region_vision_fallback: true,
            region_vision_model: String::new(),
            settings_style: SettingsStyle::Glass,
            popup_style: PopupStyle::Glass,
            popup_font: PopupFont::System,
            popup_font_size: 20.0,
            popup_ink: PopupInk::Automatic,
            popup_opacity: 0.92,
        }
    }
}

impl AppPreferences {
    pub fn app_data_dir() -> PathBuf {
        if let Some(local_app_data) = std::env::var_os("LOCALAPPDATA") {
            return PathBuf::from(local_app_data).join("PressTrans");
        }
        std::env::temp_dir().join("PressTrans")
    }

    pub fn default_path() -> PathBuf {
        Self::app_data_dir().join("settings.json")
    }

    pub fn load() -> Self {
        Self::load_from(&Self::default_path())
    }

    pub fn load_from(path: &Path) -> Self {
        let Ok(bytes) = std::fs::read(path) else {
            return Self::default();
        };
        let mut prefs: Self = serde_json::from_slice(&bytes).unwrap_or_default();
        prefs.popup_font_size = prefs.popup_font_size.clamp(16.0, 24.0);
        prefs.popup_opacity = prefs.popup_opacity.clamp(0.80, 1.0);
        prefs
    }

    pub fn save(&self) -> Result<(), PreferencesError> {
        self.save_to(&Self::default_path())
    }

    pub fn save_to(&self, path: &Path) -> Result<(), PreferencesError> {
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                std::fs::create_dir_all(parent)?;
            }
        }
        let json = serde_json::to_vec_pretty(self)?;
        let tmp = path.with_extension("json.tmp");
        std::fs::write(&tmp, &json)?;
        if path.exists() {
            std::fs::remove_file(path)?;
        }
        std::fs::rename(&tmp, path)?;
        Ok(())
    }

    pub fn effective_vision_model(&self) -> &str {
        let trimmed = self.region_vision_model.trim();
        if trimmed.is_empty() {
            self.model.trim()
        } else {
            trimmed
        }
    }

    pub fn translation_policy(&self) -> TranslationPolicy {
        TranslationPolicy::new(
            self.target_language.clone(),
            self.explanation_language.clone(),
            self.same_language_translate,
            self.alternate_language.clone(),
        )
    }

    pub fn supports_offline(&self) -> bool {
        self.target_language == "Chinese (Simplified)"
            && self.explanation_language == "Chinese (Simplified)"
    }
}
