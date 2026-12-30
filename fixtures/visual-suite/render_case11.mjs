import { chromium } from 'playwright'
import { writeFileSync } from 'node:fs'

const html = `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body {
    width: 1280px; height: 720px; overflow: hidden;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
    background: #F7F8FA; color: #181B20;
    display: flex; flex-direction: column;
  }
  .topbar {
    height: 54px; background: #FFFFFF; border-bottom: 1px solid #E3E6EC;
    display: flex; align-items: center; justify-content: space-between; padding: 0 24px;
  }
  .brand { display: flex; align-items: center; gap: 10px; font-weight: 700; font-size: 16px; }
  .badge { background: #EEF2FF; color: #3730A3; font-size: 11px; font-weight: 600; padding: 3px 8px; border-radius: 999px; }
  .search {
    width: 280px; height: 32px; background: #F3F4F6; border: 1px solid #D8DCE3;
    border-radius: 8px; display: flex; align-items: center; padding: 0 12px;
    font-size: 13px; color: #6B7280;
  }
  .main { flex: 1; display: grid; grid-template-columns: 1.25fr 1fr; }
  .docs { padding: 28px 30px; background: #FFFFFF; border-right: 1px solid #E3E6EC; display: flex; flex-direction: column; gap: 16px; }
  .h1 { font-size: 24px; font-weight: 700; letter-spacing: -0.02em; }
  .lead { font-size: 14px; line-height: 1.55; color: #4B5563; }
  .warn {
    background: #FFFBEB; border: 1px solid #FDE68A; border-left: 4px solid #D97706;
    border-radius: 8px; padding: 12px 14px; font-size: 13.5px; line-height: 1.45; color: #92400E;
  }
  .codebox {
    background: #F4F5F7; border: 1px solid #E5E7EB; border-radius: 8px;
    padding: 14px 16px; font-family: "SF Mono", Menlo, monospace; font-size: 13px; line-height: 1.6; color: #1F2937;
  }
  .note { font-size: 13.5px; line-height: 1.55; color: #374151; }
  .term {
    background: #16181D; color: #E5E7EB; padding: 24px 26px;
    display: flex; flex-direction: column; gap: 16px;
    font-family: "SF Mono", Menlo, monospace;
  }
  .term-head { font-size: 12px; text-transform: uppercase; letter-spacing: 0.08em; color: #9CA3AF; display: flex; justify-content: space-between; }
  .cmd { font-size: 13px; line-height: 1.6; color: #93C5FD; background: #1F2430; padding: 14px; border-radius: 8px; border: 1px solid #2E3440; }
  .resp { font-size: 13px; line-height: 1.6; color: #A7F3D0; background: #121418; padding: 14px; border-radius: 8px; border: 1px solid #262A33; }
  .muted { color: #9CA3AF; font-size: 12.5px; }
</style>
</head>
<body>
  <div class="topbar">
    <div class="brand">PressTrans API Docs <span class="badge">v2.4</span></div>
    <div class="search">Search endpoints...</div>
  </div>
  <div class="main">
    <div class="docs">
      <div class="h1">Streaming Translation Endpoint</div>
      <div class="lead">Streams paragraph-level translations with deterministic block IDs. Text-only mode guarantees zero image payloads on the wire.</div>
      <div class="warn"><strong>Warning:</strong> Do not send raw images when policy is set to <code>allowTextOnly</code>.</div>
      <div class="codebox">{"model": "deepseek-flash", "stream": true, "temperature": 0.0}</div>
      <div class="note">Use <code>--max-time 30</code> in curl to enforce the UI responsiveness budget.</div>
    </div>
    <div class="term">
      <div class="term-head"><span>Terminal · bash</span><span>us-west-2</span></div>
      <div class="cmd">$ curl -X POST https://api.example.com/v1/translate \\<br>  -H "Content-Type: application/json" \\<br>  --max-time 30</div>
      <div class="resp">Status: 200 OK · 142 ms · tokens: 128<br>id: b1 | Streaming Translation Endpoint</div>
      <div class="muted"># Press Esc to cancel in-flight requests immediately.</div>
    </div>
  </div>
</body>
</html>`

const browser = await chromium.launch({ channel: 'chrome' })
try {
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 }, deviceScaleFactor: 2 })
  await page.setContent(html)
  await page.screenshot({ path: 'fixtures/visual-suite/case11-mixed-docs-terminal.png' })
} finally {
  await browser.close()
}
