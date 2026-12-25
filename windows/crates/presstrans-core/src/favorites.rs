use crate::CapturedContext;
use rusqlite::{params, Connection, Result};
use serde::Serialize;
use std::path::Path;

#[derive(Serialize)]
pub struct Favorite {
    pub id: i64,
    pub original: String,
    pub example: String,
    pub answer: String,
    pub saved: i64,
}

pub struct Favorites(Connection);

fn example(ctx: &CapturedContext) -> String {
    let Some((before, after)) = ctx.context.split_once(&ctx.selection) else {
        return String::new();
    };
    let stops = ['.', '!', '?', '。', '！', '？', '\r', '\n'];
    let prefix = before.rsplit(stops).next().unwrap_or_default();
    let suffix = after.split_inclusive(stops).next().unwrap_or_default();
    let start = prefix.char_indices().rev().nth(179).map_or(0, |p| p.0);
    let end = suffix.char_indices().nth(180).map_or(suffix.len(), |p| p.0);
    let line = format!("{}{}{}", &prefix[start..], ctx.selection, &suffix[..end]);
    if line.trim() == ctx.selection {
        String::new()
    } else {
        line.trim().to_string()
    }
}

pub fn region_entry(blocks: &[crate::LayoutTextBlock]) -> Option<(CapturedContext, String)> {
    let (sources, translations): (Vec<_>, Vec<_>) = blocks
        .iter()
        .filter(|b| !b.source.trim().is_empty())
        .map(|b| {
            (
                crate::LayoutTextBlock::plain_copy_text(&b.source),
                crate::LayoutTextBlock::plain_copy_text(&b.translation),
            )
        })
        .unzip();
    let selection = sources.join("\n").trim().to_owned();
    if selection.is_empty() {
        return None;
    }
    Some((
        CapturedContext {
            context: selection.clone(),
            selection,
            source_app: String::new(),
            limited: true,
        },
        translations.join("\n"),
    ))
}

impl Favorites {
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let db = Connection::open(path)?;
        db.execute_batch(
            "CREATE TABLE IF NOT EXISTS favorites(
          id INTEGER PRIMARY KEY AUTOINCREMENT, original TEXT NOT NULL, example TEXT NOT NULL,
          answer TEXT NOT NULL, saved INTEGER NOT NULL, UNIQUE(original,example));",
        )?;
        Ok(Self(db))
    }

    pub fn contains(&self, ctx: &CapturedContext) -> Result<bool> {
        self.0.query_row(
            "SELECT EXISTS(SELECT 1 FROM favorites WHERE original=? AND example=?)",
            params![ctx.selection, example(ctx)],
            |row| row.get(0),
        )
    }

    pub fn toggle(&self, ctx: &CapturedContext, answer: &str) -> Result<bool> {
        let line = example(ctx);
        let tx = self.0.unchecked_transaction()?;
        let removed = tx.execute(
            "DELETE FROM favorites WHERE original=? AND example=?",
            params![ctx.selection, line],
        )?;
        if removed == 0 {
            tx.execute(
                "INSERT INTO favorites(original,example,answer,saved) VALUES(?,?,?,unixepoch())",
                params![ctx.selection, line, answer],
            )?;
        }
        tx.commit()?;
        Ok(removed == 0)
    }

    pub fn fill(&self, ctx: &CapturedContext, answer: &str) -> Result<usize> {
        self.0.execute(
            "UPDATE favorites SET answer=? WHERE original=? AND example=? AND answer=''",
            params![answer, ctx.selection, example(ctx)],
        )
    }

    pub fn remove(&self, id: i64) -> Result<usize> {
        self.0.execute("DELETE FROM favorites WHERE id=?", [id])
    }

    pub fn list(&self) -> Result<Vec<Favorite>> {
        let mut query = self.0.prepare(
            "SELECT id,original,example,answer,saved FROM favorites ORDER BY saved DESC,id DESC",
        )?;
        let rows = query.query_map([], |row| {
            Ok(Favorite {
                id: row.get(0)?,
                original: row.get(1)?,
                example: row.get(2)?,
                answer: row.get(3)?,
                saved: row.get(4)?,
            })
        })?;
        rows.collect()
    }
}

#[test]
fn favorites_preserve_senses_and_do_not_resurrect_removed_entries() {
    let db = Favorites::open(":memory:").unwrap();
    let a =
        crate::ContextBuilder::make("bank", Some("First. The river bank. Last."), "test").unwrap();
    let b = crate::ContextBuilder::make("bank", Some("The bank closed."), "test").unwrap();
    assert!(db.toggle(&a, "").unwrap());
    assert_eq!(db.fill(&a, "河岸").unwrap(), 1);
    assert!(db.toggle(&b, "银行").unwrap());
    let items = db.list().unwrap();
    assert_eq!(items.len(), 2);
    assert_eq!(items[1].example, "The river bank.");
    assert_eq!(items[1].answer, "河岸");
    db.remove(items[0].id).unwrap();
    assert!(!db.toggle(&a, "").unwrap());
    assert_eq!(db.fill(&a, "late").unwrap(), 0);
    assert!(db.list().unwrap().is_empty());
}

#[test]
fn region_favorite_roundtrip() {
    assert!(region_entry(&[]).is_none());
    let doc =
        crate::RegionMockTemplates::build(crate::Size::new(540., 320.), crate::SurfaceTheme::Light);
    let (ctx, answer) = region_entry(&doc.blocks).unwrap();
    let db = Favorites::open(":memory:").unwrap();
    assert!(db.toggle(&ctx, &answer).unwrap());
    let saved = db.list().unwrap().pop().unwrap();
    assert_eq!(saved.original, ctx.selection);
    assert_eq!(saved.answer, answer);
    assert!(saved.example.is_empty());
    assert!(!db.toggle(&ctx, &answer).unwrap());
}
