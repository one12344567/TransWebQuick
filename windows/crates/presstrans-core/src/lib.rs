//! Pure cross-platform core library for PressTrans (1:1 port of `PressTransCore`).
//! Zero Win32, COM, or UI dependencies.

pub mod favorites;
pub mod geometry;
pub mod lookup;
pub mod region;
pub mod usage;

pub use geometry::{
    DisclosureMotion, GlyphHighlight, GlyphHighlightResult, HighlightGeometry, LookupPlacement,
    Point, PressGesture, Rect, RgbaImage, Size,
};
pub use lookup::{
    AnswerParts, ByteSource, CapturedContext, ChineseMode, CompletionStream, ContextBuilder,
    DictionaryEntry, DictionaryError, DictionaryKind, DictionaryResult, LookupEngine, LookupUpdate,
    OfflineDictionary, OutputLanguage, SSEParser, ServiceEndpoint, StreamError, StreamedAnswer,
    TextTarget, TranslationPolicy,
};
pub use region::{
    AccentKind, BlockRole, BlockUpdate, CacheKey, CanvasSize, FontWeight, LayoutTextBlock,
    LineContrast, MathNode, NormalizedBox, RawLine, RegionBlockMerger, RegionColorSampler,
    RegionInlineSegment, RegionLayoutSnapper, RegionLayoutSolver, RegionMathParser,
    RegionMockTemplates, RegionSoMRenderer, RegionTranslationCache, RegionTranslationCodec,
    RegionTranslationDocument, SolvedBlock, SourceMode, StyleKind, StyledRun, SurfaceTheme,
    TextAlign,
};
pub use usage::{CompletionChunk, LedgerError, TokenUsage, UsageLedger, UsagePage, UsageRecord};
