import { chromium } from 'playwright'
import { mkdirSync } from 'node:fs'
import { join, resolve } from 'node:path'

const outDir = resolve(process.cwd(), 'fixtures/holdout')
mkdirSync(outDir, { recursive: true })

const cases = [
  {
    id: 'hold13-github-readme',
    width: 820, height: 480,
    html: `<style>body{margin:0;padding:28px 36px;background:#fff;font-family:-apple-system,sans-serif;color:#1F2328}h1{font-size:22px;border-bottom:1px solid #d0d7de;padding-bottom:8px;margin:0 0 12px}.badges{display:flex;gap:8px;margin-bottom:16px}.b{font-size:11px;font-weight:600;padding:3px 8px;border-radius:4px;color:#fff;background:#0969da}.b2{background:#1a7f37}p{font-size:14px;line-height:1.6;margin:0 0 12px}code{font-family:Menlo,monospace;font-size:12.5px;background:#f6f8fa;padding:2px 5px;border-radius:4px}</style>
    <h1>PressTrans Native Engine</h1>
    <div class="badges"><span class="b">macOS 14+</span><span class="b b2">Build Passing</span></div>
    <p>Run <code>swift build -c release</code> to compile the native CoreText layout restoration binary without external runtime dependencies.</p>
    <p>Configure <code>PRESSTRANS_ENGINE=v3</code> to enable role-free style grouping, obstacle protection, and single-source typesetting.</p>`
  },
  {
    id: 'hold14-arxiv-theorem',
    width: 840, height: 460,
    html: `<style>body{margin:0;padding:32px 40px;background:#fff;font-family:Georgia,serif;color:#111}.t{font-size:16px;font-weight:700;margin-bottom:10px}.p{font-size:13.5px;line-height:1.6;margin-bottom:14px}.eq{text-align:center;font-size:15px;margin:16px 0;font-style:italic}</style>
    <div class="t">Theorem 1 (Disjoint Territory Invariant)</div>
    <div class="p">Let each text unit u be assigned a coverable territory T(u) disjoint from the dilated obstacle mask O. Then every rendered line frame remains strictly inside T(u) with zero pixel mutations in O.</div>
    <div class="eq">L(u) = arg min || T(u) - B(u) ||_2 + lambda * R(s) &nbsp;&nbsp; (1)</div>
    <div class="p">Proof. By construction, horizontal spans are queried per line baseline from the binary territory mask before CoreText line breaking.</div>`
  },
  {
    id: 'hold15-pricing-cards',
    width: 860, height: 420,
    html: `<style>body{margin:0;padding:28px;background:#F8FAFC;font-family:-apple-system,sans-serif;display:grid;grid-template-columns:repeat(3,1fr);gap:18px}.c{background:#fff;border:1px solid #E2E8F0;border-radius:12px;padding:20px}.h{font-size:16px;font-weight:700;color:#0F172A}.pr{font-size:24px;font-weight:800;margin:10px 0;color:#2563EB}.d{font-size:13px;color:#475569;line-height:1.5;margin-bottom:16px}.btn{display:inline-block;background:#0F172A;color:#fff;font-size:12.5px;font-weight:600;padding:7px 14px;border-radius:6px}</style>
    <div class="c"><div class="h">Starter</div><div class="pr">$0 / mo</div><div class="d">Includes offline dictionary lookup and local OCR capture.</div><div class="btn">Get Started</div></div>
    <div class="c"><div class="h">Pro</div><div class="pr">$12 / mo</div><div class="d">Adds streaming translation and high-DPI vector overlay export.</div><div class="btn">Upgrade Now</div></div>
    <div class="c"><div class="h">Team</div><div class="pr">$29 / mo</div><div class="d">Shared glossaries, audit logs, and priority model routing.</div><div class="btn">Contact Sales</div></div>`
  },
  {
    id: 'hold16-macos-settings',
    width: 740, height: 420,
    html: `<style>body{margin:0;padding:28px;background:#F2F2F7;font-family:-apple-system,sans-serif}.box{background:#fff;border-radius:12px;border:1px solid #D1D1D6;padding:18px 22px}.row{display:flex;justify-content:space-between;align-items:center;padding:12px 0;border-bottom:1px solid #E5E5EA}.row:last-child{border-bottom:none}.l{display:flex;align-items:center;gap:12px}.ico{width:24px;height:24px;border-radius:6px;background:#007AFF}.t{font-size:14px;font-weight:600;color:#1C1C1E}.s{font-size:12px;color:#6E6E73}.pill{background:#34C759;color:#fff;font-size:11.5px;font-weight:600;padding:4px 10px;border-radius:999px}</style>
    <div class="box">
      <div class="row"><div class="l"><div class="ico"></div><div><div class="t">Vector Overlay Rendering</div><div class="s">Draw crisp CoreText lines directly onto Retina backing store.</div></div></div><div class="pill">Enabled</div></div>
      <div class="row"><div class="l"><div class="ico" style="background:#FF9500"></div><div><div class="t">Preserve Inline Code</div><div class="s">Keep CLI flags and identifiers untranslated inside pills.</div></div></div><div class="pill">Enabled</div></div>
      <div class="row"><div class="l"><div class="ico" style="background:#5856D6"></div><div><div class="t">Offline Fallback Mode</div><div class="s">Route requests to on-device translation when offline.</div></div></div><div class="pill" style="background:#8E8E93">Standby</div></div>
    </div>`
  },
  {
    id: 'hold17-dark-metrics',
    width: 820, height: 420,
    html: `<style>body{margin:0;padding:24px;background:#0B1120;font-family:-apple-system,sans-serif;color:#F8FAFC}.g{display:grid;grid-template-columns:repeat(3,1fr);gap:16px}.card{background:#1E293B;border:1px solid #334155;border-radius:10px;padding:16px}.k{font-size:12px;color:#94A3B8;font-weight:600}.v{font-size:24px;font-weight:700;margin:8px 0;color:#38BDF8}.n{font-size:12px;color:#CBD5E1}</style>
    <div class="g">
      <div class="card"><div class="k">Median Prep Latency</div><div class="v">142 ms</div><div class="n">Parallel Vision OCR + structure voting</div></div>
      <div class="card"><div class="k">Style Consistency</div><div class="v">99.2%</div><div class="n">Zero role stratification drift across columns</div></div>
      <div class="card"><div class="k">Obstacle Protection</div><div class="v">0.00%</div><div class="n">Surgical mask preserves borders and icons</div></div>
    </div>`
  },
  {
    id: 'hold18-api-table',
    width: 800, height: 380,
    html: `<style>body{margin:0;padding:28px;background:#fff;font-family:-apple-system,sans-serif}table{width:100%;border-collapse:collapse}th,td{border:1px solid #E2E8F0;padding:10px 12px;font-size:13px;text-align:left}th{background:#F8FAFC;font-weight:700;color:#0F172A}.get{background:#DBEAFE;color:#1D4ED8;font-weight:700;padding:2px 8px;border-radius:4px;font-size:11.5px}.post{background:#DCFCE7;color:#15803D;font-weight:700;padding:2px 8px;border-radius:4px;font-size:11.5px}</style>
    <table>
      <tr><th>Method</th><th>Endpoint</th><th>Description</th></tr>
      <tr><td><span class="get">GET</span></td><td>/v1/scenes/latest</td><td>Fetch the most recent layout analysis result.</td></tr>
      <tr><td><span class="post">POST</span></td><td>/v1/translate/batch</td><td>Submit grouped units for streaming translation.</td></tr>
      <tr><td><span class="get">GET</span></td><td>/v1/health</td><td>Return service readiness and model status.</td></tr>
    </table>`
  },
  {
    id: 'hold19-cli-terminal',
    width: 780, height: 360,
    html: `<style>body{margin:0;padding:24px;background:#18181B;font-family:Menlo,monospace;color:#E4E4E7;font-size:13px;line-height:1.65}.cmd{color:#34D399}.warn{color:#FBBF24}.dim{color:#A1A1AA}</style>
    <div class="cmd">$ swift run PressTransChecks --verbose</div>
    <div class="dim">[info] Running Phase P1-P6 unit and integration verification</div>
    <div>All layout invariants passed in 1.42 seconds with zero warnings.</div>
    <div class="warn">Warning: FoundationModels unavailable on current OS volume; using cached fallback.</div>`
  },
  {
    id: 'hold20-slack-thread',
    width: 760, height: 420,
    html: `<style>body{margin:0;padding:24px;background:#fff;font-family:-apple-system,sans-serif}.msg{background:#F8FAFC;border:1px solid #E2E8F0;border-radius:10px;padding:14px 16px;margin-bottom:14px}.u{font-size:13px;font-weight:700;color:#0F172A;margin-bottom:4px}.b{font-size:13.5px;color:#334155;line-height:1.55}code{font-family:Menlo,monospace;background:#E2E8F0;padding:1px 5px;border-radius:4px;font-size:12px}</style>
    <div class="msg"><div class="u">Alice Chen</div><div class="b">Can we switch the default layout engine to <code>EngineMode.v3</code> before cutting the release binary?</div></div>
    <div class="msg"><div class="u">Bob Lin</div><div class="b">Yes, all 13 visual-suite cases and 32 holdout screenshots passed verification. Run <code>bash scripts/build-native.sh</code> next.</div></div>`
  },
  {
    id: 'hold21-dag-diagram',
    width: 820, height: 340,
    html: `<style>body{margin:0;padding:32px;background:#F8FAFC;font-family:-apple-system,sans-serif;display:flex;align-items:center;justify-content:space-between}.box{width:155px;height:70px;background:#fff;border:2px solid #0284C7;border-radius:8px;display:flex;align-items:center;justify-content:center;font-size:13.5px;font-weight:600;color:#0369A1;text-align:center}.arr{font-size:22px;color:#64748B}</style>
    <div class="box">Capture Frame</div><div class="arr">→</div>
    <div class="box">Style Cluster</div><div class="arr">→</div>
    <div class="box">CoreText Reflow</div><div class="arr">→</div>
    <div class="box">Vector Overlay</div>`
  },
  {
    id: 'hold22-changelog',
    width: 760, height: 400,
    html: `<style>body{margin:0;padding:28px 36px;background:#fff;font-family:-apple-system,sans-serif;color:#18181B}h2{font-size:19px;margin:0 0 14px}.row{display:flex;align-items:baseline;gap:10px;margin-bottom:10px;font-size:13.5px;line-height:1.5}.tag{font-size:11px;font-weight:700;padding:2px 7px;border-radius:4px;background:#DCFCE7;color:#166534}.fix{background:#FEF3C7;color:#92400E}</style>
    <h2>Release Notes v0.6.0</h2>
    <div class="row"><span class="tag">NEW</span><span>Added role-free style grouping with CJK optical scaling constant 0.94.</span></div>
    <div class="row"><span class="row tag fix">FIX</span><span>Prevented rounded-corner pill borders from triggering textured fallback.</span></div>
    <div class="row"><span class="tag">NEW</span><span>Added surgical pixel-exact obstacle mask around inline icons and table rules.</span></div>`
  },
  {
    id: 'hold23-order-table',
    width: 760, height: 360,
    html: `<style>body{margin:0;padding:28px;background:#fff;font-family:-apple-system,sans-serif}table{width:100%;border-collapse:collapse}th,td{border-bottom:1px solid #E5E7EB;padding:10px;font-size:13px;text-align:left}th{font-weight:700;color:#111827;background:#F9FAFB}.r{text-align:right}</style>
    <table>
      <tr><th>Item</th><th>Quantity</th><th class="r">Total</th></tr>
      <tr><td>Mechanical Keyboard</td><td>1</td><td class="r">$149.00</td></tr>
      <tr><td>USB-C Braided Cable</td><td>2</td><td class="r">$38.00</td></tr>
      <tr><td>Aluminum Stand</td><td>1</td><td class="r">$65.00</td></tr>
    </table>`
  },
  {
    id: 'hold24-ide-split',
    width: 860, height: 400,
    html: `<style>body{margin:0;display:grid;grid-template-columns:1fr 1fr;height:400px;font-family:-apple-system,sans-serif}.left{background:#fff;color:#1E293B;padding:24px;font-size:13.5px;line-height:1.6;border-right:1px solid #CBD5E1}.right{background:#0F172A;color:#E2E8F0;padding:24px;font-family:Menlo,monospace;font-size:12.5px;line-height:1.65}h3{margin:0 0 10px;font-size:16px}</style>
    <div class="left"><h3>Inspector Guide</h3><div>Select any region on screen to inspect its detected container hierarchy, background tier, and CoreText baseline positions.</div></div>
    <div class="right"><div>// Debug Console</div><div>[V3] containers=4 units=12</div><div>[V3] localPrepMs=118</div></div>`
  },
  {
    id: 'hold25-modal-dialog',
    width: 620, height: 320,
    html: `<style>body{margin:0;padding:36px;background:#E2E8F0;font-family:-apple-system,sans-serif}.m{background:#fff;border-radius:12px;padding:24px;border:1px solid #CBD5E1}.h{font-size:17px;font-weight:700;color:#0F172A;margin-bottom:8px}.p{font-size:13.5px;color:#475569;line-height:1.55;margin-bottom:20px}.btns{display:flex;justify-content:flex-end;gap:10px}.b1{padding:7px 14px;border-radius:6px;background:#F1F5F9;color:#334155;font-size:13px;font-weight:600}.b2{padding:7px 14px;border-radius:6px;background:#DC2626;color:#fff;font-size:13px;font-weight:600}</style>
    <div class="m"><div class="h">Clear Translation Cache?</div><div class="p">This removes all locally cached phrase translations and forces fresh model evaluation on the next run.</div><div class="btns"><div class="b1">Cancel</div><div class="b2">Clear Cache</div></div></div>`
  },
  {
    id: 'hold26-analytics-chart',
    width: 780, height: 420,
    html: `<style>body{margin:0;padding:24px;background:#fff;font-family:-apple-system,sans-serif}.t{font-size:17px;font-weight:700;text-align:center;margin-bottom:12px;color:#0F172A}.wrap{position:relative;width:700px;height:320px;margin:0 auto}.yl{position:absolute;left:4px;font-size:12px;color:#475569}.xl{position:absolute;bottom:14px;font-size:12px;color:#334155;transform:rotate(-28deg)}</style>
    <div class="t">Quarterly Throughput</div>
    <div class="wrap">
      <svg width="580" height="240" style="position:absolute;left:80px;top:10px"><line x1="0" y1="230" x2="580" y2="230" stroke="#94A3B8" stroke-width="2"/><line x1="0" y1="10" x2="0" y2="230" stroke="#94A3B8" stroke-width="2"/><rect x="50" y="120" width="60" height="110" fill="#2563EB"/><rect x="190" y="80" width="60" height="150" fill="#2563EB"/><rect x="330" y="50" width="60" height="180" fill="#10B981"/><rect x="470" y="30" width="60" height="200" fill="#10B981"/></svg>
      <div class="yl" style="top:20px">High</div><div class="yl" style="top:125px">Medium</div><div class="yl" style="top:225px">Low</div>
      <div class="xl" style="left:130px">Quarter 1</div><div class="xl" style="left:270px">Quarter 2</div><div class="xl" style="left:410px">Quarter 3</div><div class="xl" style="left:550px">Quarter 4</div>
    </div>`
  },
  {
    id: 'hold27-docs-callout',
    width: 800, height: 400,
    html: `<style>body{margin:0;padding:28px 36px;background:#fff;font-family:-apple-system,sans-serif;color:#1E293B}h2{font-size:18px;margin:0 0 12px}p{font-size:13.5px;line-height:1.6;margin:0 0 14px}.note{background:#EFF6FF;border-left:4px solid #2563EB;padding:12px 16px;border-radius:6px;font-size:13px;color:#1E3A8A;line-height:1.55}</style>
    <h2>Layout Partitioning Overview</h2>
    <p>Each text unit is partitioned into obstacle, coverable, and style-run layers before CoreText typesetting begins.</p>
    <div class="note">Important: Do not enable render-time scaling in SwiftUI views. All line heights and font sizes must come strictly from the solver.</div>`
  },
  {
    id: 'hold28-kanban-sprint',
    width: 840, height: 380,
    html: `<style>body{margin:0;padding:24px;background:#F1F5F9;font-family:-apple-system,sans-serif;display:grid;grid-template-columns:1fr 1fr;gap:18px}.col{background:#E2E8F0;border-radius:10px;padding:14px}.ch{font-size:14px;font-weight:700;color:#0F172A;margin-bottom:10px}.card{background:#fff;border-radius:8px;padding:12px;margin-bottom:10px}.ct{font-size:13.5px;font-weight:600;color:#1E293B;margin-bottom:4px}.cb{font-size:12px;color:#64748B}</style>
    <div class="col"><div class="ch">In Progress</div><div class="card"><div class="ct">Anchor Solver Verification</div><div class="cb">Verify tilted and vertical labels stay within 2 pt anchor tolerance.</div></div></div>
    <div class="col"><div class="ch">Completed</div><div class="card"><div class="ct">Vector Overlay Export</div><div class="cb">Unified offscreen CGContext and Retina NSView drawing path.</div></div></div>`
  },
  {
    id: 'hold29-billing-invoice',
    width: 760, height: 380,
    html: `<style>body{margin:0;padding:28px 36px;background:#fff;font-family:-apple-system,sans-serif;color:#111827}.top{display:flex;justify-content:space-between;margin-bottom:20px}.h{font-size:20px;font-weight:700}.m{font-size:12.5px;color:#6B7280}table{width:100%;border-collapse:collapse}th,td{border:1px solid #E5E7EB;padding:9px 12px;font-size:13px;text-align:left}th{background:#F9FAFB;font-weight:600}</style>
    <div class="top"><div class="h">Monthly Invoice</div><div class="m">Billing Period: Dec 2026</div></div>
    <table><tr><th>Service</th><th>Usage</th><th>Amount</th></tr><tr><td>Compute Cluster</td><td>420 hours</td><td>$84.00</td></tr><tr><td>Object Storage</td><td>1.2 TB</td><td>$24.00</td></tr></table>`
  },
  {
    id: 'hold30-glossary-card',
    width: 760, height: 360,
    html: `<style>body{margin:0;padding:28px;background:#F8FAFC;font-family:-apple-system,sans-serif}.card{background:#fff;border:1px solid #CBD5E1;border-radius:10px;padding:20px 24px}.term{font-size:15px;font-weight:700;color:#0F172A;margin-bottom:4px}.def{font-size:13.5px;color:#334155;line-height:1.55;margin-bottom:14px}</style>
    <div class="card">
      <div class="term">Obstacle Mask</div><div class="def">Binary mask marking icons, chart bars, gridlines, and borders that must remain pixel-identical.</div>
      <div class="term">Style Group</div><div class="def">Role-free cluster of text units sharing font size, weight, color, and family class.</div>
    </div>`
  },
  {
    id: 'hold31-dark-ai-chat',
    width: 780, height: 400,
    html: `<style>body{margin:0;padding:24px;background:#111827;font-family:-apple-system,sans-serif;color:#F3F4F6}.b1{background:#1F2937;border-radius:10px;padding:14px 18px;margin-bottom:14px;font-size:13.5px;line-height:1.6}.b2{background:#1E3A8A;border-radius:10px;padding:14px 18px;font-size:13.5px;line-height:1.6}code{font-family:Menlo,monospace;background:#374151;padding:1px 5px;border-radius:4px;font-size:12px}</style>
    <div class="b1">How does <code>V3Compositor</code> prevent ghosting on gradient banners?</div>
    <div class="b2">It runs a post-erasure residual edge check after Mode B 2D plane subtraction, falling back to solid fill or hover card if residual contrast remains high.</div>`
  },
  {
    id: 'hold32-gradient-hero-cards',
    width: 820, height: 420,
    html: `<style>body{margin:0;font-family:-apple-system,sans-serif;background:#F8FAFC}.hero{height:110px;background:linear-gradient(120deg,#1E3A8A,#7C3AED);color:#fff;padding:24px 32px;display:flex;flex-direction:column;justify-content:center}.ht{font-size:20px;font-weight:700;margin-bottom:4px}.hs{font-size:13px;opacity:0.9}.cards{padding:24px 32px;display:grid;grid-template-columns:1fr 1fr;gap:18px}.c{background:#fff;border:1px solid #E2E8F0;border-radius:10px;padding:18px}.ct{font-size:15px;font-weight:700;color:#0F172A;margin-bottom:6px}.cd{font-size:13px;color:#475569;line-height:1.5}</style>
    <div class="hero"><div class="ht">Edge Layout Restoration</div><div class="hs">Real-time bilingual rendering for macOS desktop workflows.</div></div>
    <div class="cards">
      <div class="c"><div class="ct">Zero Truncation</div><div class="cd">Overflowing units gracefully degrade to hover cards instead of showing ellipsis.</div></div>
      <div class="c"><div class="ct">Deterministic Runs</div><div class="cd">Cached translations produce bit-identical overlay images on repeated runs.</div></div>
    </div>`
  }
]

const browser = await chromium.launch({ channel: 'chrome' })
try {
  for (const c of cases) {
    const page = await browser.newPage({ viewport: { width: c.width, height: c.height }, deviceScaleFactor: 2 })
    await page.setContent(`<!doctype html><html><head><meta charset="utf-8"></head><body>${c.html}</body></html>`)
    await page.evaluate(() => document.fonts.ready)
    await page.screenshot({ path: join(outDir, `${c.id}.png`) })
    console.log(`Generated ${c.id}`)
    await page.close()
  }
} finally {
  await browser.close()
}
