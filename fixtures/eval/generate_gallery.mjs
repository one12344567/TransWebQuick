import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { join, relative, resolve } from 'node:path'

const args = process.argv.slice(2)
let datasetDir = 'fixtures/visual-suite'
let evalRoot = 'test-results/eval'
let enginesArg = 'v1,v2,v3'

for (let i = 0; i < args.length; i++) {
  if (args[i] === '--dataset' && args[i + 1]) datasetDir = args[++i]
  else if (args[i] === '--out' && args[i + 1]) evalRoot = args[++i]
  else if (args[i] === '--engines' && args[i + 1]) enginesArg = args[++i]
}

const root = process.cwd()
const absDataset = resolve(root, datasetDir)
const absEvalRoot = resolve(root, evalRoot)
mkdirSync(absEvalRoot, { recursive: true })

const engines = enginesArg.split(',').map(s => s.trim()).filter(Boolean)
const summaries = []
for (const eng of engines) {
  const mPath = join(absEvalRoot, eng, 'metrics.json')
  if (existsSync(mPath)) {
    summaries.push(JSON.parse(readFileSync(mPath, 'utf8')))
  }
}

const allCases = new Set()
for (const s of summaries) {
  for (const c of s.cases) allCases.add(c.caseID)
}
const caseIDs = [...allCases].sort()

const esc = (s) => String(s)
  .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;')

const relPath = (absTarget) => relative(absEvalRoot, absTarget).replace(/\\/g, '/')

const summaryCards = summaries.map(s => `
  <div class="summary-card">
    <h3>Engine: <code>${esc(s.engine)}</code> (${s.cases.length} cases)</h3>
    <div class="kv">
      <span>M1 Residual: <b>${s.totalM1ResidualWords}</b></span>
      <span>M2 Obstacle PASS: <b>${s.m2PassCount}/${s.cases.length}</b></span>
      <span>M3 Coverage: <b>${(s.overallM3Coverage * 100).toFixed(1)}%</b></span>
      <span>M4 Style PASS: <b>${s.m4PassCount}/${s.cases.length}</b></span>
      <span>M5 Anchor Viol: <b>${s.totalM5Violations}</b></span>
      <span>M6 Trunc Viol: <b>${s.totalM6Violations}</b></span>
      <span>M7 Bounds Viol: <b>${s.totalM7Violations}</b></span>
      <span>M8 Median Prep: <b>${s.medianM8LocalPrepMs} ms</b></span>
      <span>M9 Stability: <b>${s.m9PassCount}/${s.cases.length}</b></span>
    </div>
  </div>
`).join('\n')

const rowsHtml = caseIDs.map(caseID => {
  const origAbs = join(absDataset, `${caseID}.png`)
  const idealAbs = join(absDataset, 'ideals', `${caseID}-ideal.png`)
  const hasIdeal = existsSync(idealAbs)

  const engineBlocks = summaries.map(s => {
    const m = s.cases.find(c => c.caseID === caseID)
    if (!m) return ''
    const outAbs = join(absEvalRoot, s.engine, `${caseID}-output.png`)
    const dbgAbs = join(absEvalRoot, s.engine, `${caseID}-debug.png`)
    const badge = (label, ok, text) => `<span class="badge ${ok ? 'ok' : 'fail'}">${esc(label)}: ${esc(text)}</span>`
    return `
      <div class="engine-row">
        <div class="engine-header">
          <strong>${esc(s.engine)}</strong>
          ${badge('M1', m.m1ResidualWords === 0, `${m.m1ResidualWords}`)}
          ${badge('M2', m.m2Pass, `${(m.m2MutationRatio * 100).toFixed(3)}% (run ${m.m2MaxContiguousRun})`)}
          ${badge('M3', m.m3Coverage >= 0.85, `${(m.m3Coverage * 100).toFixed(1)}% (hov ${m.hoverDegradedCount}, cal ${m.calloutCount})`)}
          ${badge('M4', m.m4Pass, `cv ${(m.m4InkHeightCVMax * 100).toFixed(1)}%, dE ${m.m4ColorDeltaEMax.toFixed(1)}`)}
          ${badge('M5', m.m5AnchorViolations === 0, `${m.m5AnchorViolations} (${m.m5MaxAnchorShiftPt.toFixed(1)}pt)`)}
          ${badge('M6', m.m6TruncationViolations === 0, `${m.m6TruncationViolations}`)}
          ${badge('M7', (m.m7OutOfTerritoryViolations + m.m7TerritoryOverlapViolations) === 0, `${m.m7OutOfTerritoryViolations}/${m.m7TerritoryOverlapViolations}`)}
          ${badge('M8', m.m8LocalPrepMs <= 200, `${m.m8LocalPrepMs}ms`)}
          ${badge('M9', m.m9PixelDiffCount === 0, `${m.m9PixelDiffCount}`)}
        </div>
        <div class="grid4">
          <figure><figcaption>原图</figcaption><img src="${esc(relPath(origAbs))}" loading="lazy"></figure>
          <figure><figcaption>输出图 (${esc(s.engine)})</figcaption>${existsSync(outAbs) ? `<img src="${esc(relPath(outAbs))}" loading="lazy">` : '<div class="missing">无</div>'}</figure>
          <figure><figcaption>理想图</figcaption>${hasIdeal ? `<img src="${esc(relPath(idealAbs))}" loading="lazy">` : '<div class="missing">无理想图</div>'}</figure>
          <figure><figcaption>调试叠加图 (${esc(s.engine)})</figcaption>${existsSync(dbgAbs) ? `<img src="${esc(relPath(dbgAbs))}" loading="lazy">` : '<div class="missing">无</div>'}</figure>
        </div>
      </div>
    `
  }).join('\n')

  return `
    <section class="case-card" id="${esc(caseID)}">
      <h2>${esc(caseID)}</h2>
      ${engineBlocks}
    </section>
  `
}).join('\n')

const html = `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<title>SpotTrans Eval Gallery</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif; margin: 20px; background: #0f1115; color: #e5e7eb; }
  h1 { margin: 0 0 12px; font-size: 22px; }
  .summaries { display: grid; grid-template-columns: repeat(auto-fit, minmax(320px, 1fr)); gap: 12px; margin-bottom: 24px; }
  .summary-card { background: #181b22; border: 1px solid #2a2f3a; border-radius: 10px; padding: 14px; }
  .summary-card h3 { margin: 0 0 8px; font-size: 15px; }
  .kv { display: flex; flex-wrap: wrap; gap: 8px 14px; font-size: 12.5px; color: #cbd5e1; }
  .case-card { background: #161920; border: 1px solid #262b36; border-radius: 12px; padding: 16px; margin-bottom: 20px; }
  .case-card h2 { margin: 0 0 12px; font-size: 16px; color: #93c5fd; }
  .engine-row { border-top: 1px solid #252a35; padding-top: 12px; margin-top: 12px; }
  .engine-header { display: flex; flex-wrap: wrap; gap: 6px; align-items: center; margin-bottom: 10px; font-size: 12px; }
  .badge { padding: 2px 7px; border-radius: 6px; font-family: "SF Mono", Menlo, monospace; font-size: 11px; }
  .badge.ok { background: #123524; color: #6ee7b7; border: 1px solid #1f5c3e; }
  .badge.fail { background: #3b1518; color: #fca5a5; border: 1px solid #6b2228; }
  .grid4 { display: grid; grid-template-columns: repeat(4, 1fr); gap: 10px; }
  figure { margin: 0; background: #0b0d11; border: 1px solid #232833; border-radius: 8px; padding: 6px; }
  figcaption { font-size: 11px; color: #9ca3af; margin-bottom: 4px; }
  img { width: 100%; height: auto; display: block; border-radius: 4px; }
  .missing { padding: 30px 10px; text-align: center; color: #6b7280; font-size: 12px; }
</style>
</head>
<body>
  <h1>SpotTrans 版面还原引擎独立评测画廊</h1>
  <div class="summaries">${summaryCards}</div>
  ${rowsHtml}
</body>
</html>`

const outFile = join(absEvalRoot, 'gallery.html')
writeFileSync(outFile, html, 'utf8')
console.log(`Generated ${outFile}`)
