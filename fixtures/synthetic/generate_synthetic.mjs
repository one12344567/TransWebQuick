import { chromium } from 'playwright'
import { mkdirSync, writeFileSync } from 'node:fs'
import { join, resolve } from 'node:path'

const outDir = resolve(process.cwd(), 'fixtures/synthetic')
mkdirSync(outDir, { recursive: true })

const cases = [
  {
    id: 'syn01-singlecol-rich-prose',
    width: 760,
    height: 460,
    html: `
      <style>
        body { margin: 0; padding: 36px 48px; background: #FFFFFF; font-family: -apple-system, "SF Pro Text", "Helvetica Neue", sans-serif; color: #18181B; }
        .h1 { font-size: 22px; font-weight: 700; margin-bottom: 16px; color: #0F172A; }
        .p { font-size: 14px; font-weight: 400; line-height: 1.65; margin-bottom: 14px; color: #1E293B; }
        .bold { font-weight: 700; }
        .hl { background: #FEF08A; padding: 1px 4px; border-radius: 4px; color: #713F12; }
        .link { color: #2563EB; font-weight: 500; }
        .code { font-family: "SF Mono", Menlo, monospace; font-size: 13px; background: #F1F5F9; color: #0F172A; padding: 1px 5px; border-radius: 4px; }
        .note { font-size: 12px; font-weight: 400; color: #475569; line-height: 1.5; }
      </style>
      <div class="h1" data-block="b1" data-mode="flow" data-sg="sg_h1" data-tr="基于统一排版引擎的富文本还原">Unified Layout Engine Overview</div>
      <div class="p" data-block="b2" data-mode="flow" data-sg="sg_body" data-tr="运行 npm install 安装依赖，并在发布流水线中启用核心校验器。">Run <span class="code" data-code="1">npm install</span> to set up the <span class="hl">token-based</span> detector and enable the <span class="bold">core validator</span> in your release pipeline.</div>
      <div class="p" data-block="b3" data-mode="flow" data-sg="sg_body" data-tr="请使用 --max-time 30 参数限制单次请求超时，详情参见文档链接。">Use <span class="code" data-code="1">--max-time</span> to enforce the timeout budget, or inspect the <span class="link">API Reference</span> for details.</div>
      <div class="note" data-block="b4" data-mode="flow" data-sg="sg_note" data-tr="注：所有行内强调与胶囊底色均随正文重排。">Note: Inline highlights and monospace spans flow naturally with surrounding Chinese prose.</div>
    `
  },
  {
    id: 'syn02-twocol-paper-prose',
    width: 880,
    height: 460,
    html: `
      <style>
        body { margin: 0; padding: 32px 36px; background: #FFFFFF; font-family: Georgia, "Times New Roman", serif; color: #111827; }
        .cols { display: grid; grid-template-columns: 1fr 1fr; gap: 28px; }
        .h2 { font-family: -apple-system, sans-serif; font-size: 16px; font-weight: 700; margin-bottom: 10px; color: #111827; }
        .p { font-size: 13px; font-weight: 400; line-height: 1.58; margin-bottom: 12px; text-align: left; }
        .lead { font-weight: 700; }
        .cap { font-family: -apple-system, sans-serif; font-size: 11.5px; color: #4B5563; line-height: 1.45; margin-top: 8px; }
      </style>
      <div class="cols">
        <div>
          <div class="h2" data-block="b1" data-mode="flow" data-sg="sg_sec" data-tr="1. 方法概述">1. Method Overview</div>
          <div class="p" data-block="b2" data-mode="flow" data-sg="sg_paper" data-tr="几何对齐。 我们在统一的像素坐标系中测量每组文字的字形高度，保证双栏正文在翻译后保持完全一致的字号与墨色。"><span class="lead">Geometric alignment.</span> We measure glyph ink height in a unified pixel coordinate system so both columns preserve identical font size and ink color after translation.</div>
          <div class="p" data-block="b3" data-mode="flow" data-sg="sg_paper" data-tr="区域划分。 图标、边框与坐标轴均进入障碍掩膜，译文只允许在可覆盖区域内重排。"><span class="lead">Region partitioning.</span> Icons, borders, and chart axes enter the obstacle mask while translations reflow strictly inside coverable regions.</div>
        </div>
        <div>
          <div class="h2" data-block="b4" data-mode="flow" data-sg="sg_sec" data-tr="2. 实验设置">2. Experimental Setup</div>
          <div class="p" data-block="b5" data-mode="flow" data-sg="sg_paper" data-tr="基准数据集。 我们在八组带真值的合成页面与十三组真实截屏上对比基线引擎的样式一致性。"><span class="lead">Benchmark suite.</span> We evaluate style consistency against baseline engines across eight synthetic truth pages and thirteen real screenshots.</div>
          <div class="cap" data-block="b6" data-mode="flow" data-sg="sg_cap" data-tr="表注：双栏正文采用衬线字体，图注采用无衬线小号字体。">Caption: Two-column body text uses serif typography while captions use smaller sans-serif text.</div>
        </div>
      </div>
    `
  },
  {
    id: 'syn03-chart-bar-tilted-axes',
    width: 780,
    height: 460,
    html: `
      <style>
        body { margin: 0; padding: 24px 32px; background: #FFFFFF; font-family: -apple-system, sans-serif; color: #1E293B; }
        .title { font-size: 18px; font-weight: 700; text-align: center; margin-bottom: 18px; }
        .chart { position: relative; width: 680px; height: 340px; margin: 0 auto; }
        .y-label { position: absolute; left: 10px; font-size: 12px; font-weight: 500; color: #475569; text-align: right; width: 70px; }
        .x-label { position: absolute; bottom: 26px; font-size: 12px; font-weight: 500; color: #334155; transform: rotate(-32deg); transform-origin: right center; }
        .legend { position: absolute; right: 20px; top: 14px; font-size: 12px; font-weight: 600; color: #0F172A; }
        svg { position: absolute; left: 90px; top: 10px; }
      </style>
      <div class="title" data-block="b1" data-mode="anchor" data-sg="sg_title" data-tr="各阶段响应延迟对比">Latency Comparison Across Stages</div>
      <div class="chart">
        <svg width="540" height="260" data-obstacle="1">
          <line x1="0" y1="250" x2="540" y2="250" stroke="#94A3B8" stroke-width="2"/>
          <line x1="0" y1="10" x2="0" y2="250" stroke="#94A3B8" stroke-width="2"/>
          <rect x="45" y="130" width="52" height="120" fill="#3B82F6"/>
          <rect x="165" y="70" width="52" height="180" fill="#3B82F6"/>
          <rect x="285" y="160" width="52" height="90" fill="#10B981"/>
          <rect x="405" y="95" width="52" height="155" fill="#10B981"/>
        </svg>
        <div class="y-label" style="top: 20px" data-block="y1" data-mode="anchor" data-sg="sg_yaxis" data-tr="高负载">High Load</div>
        <div class="y-label" style="top: 130px" data-block="y2" data-mode="anchor" data-sg="sg_yaxis" data-tr="中负载">Med Load</div>
        <div class="y-label" style="top: 240px" data-block="y3" data-mode="anchor" data-sg="sg_yaxis" data-tr="低负载">Low Load</div>
        <div class="x-label" style="left: 110px" data-block="x1" data-mode="anchor" data-sg="sg_xaxis" data-tr="文本观测">Observation</div>
        <div class="x-label" style="left: 230px" data-block="x2" data-mode="anchor" data-sg="sg_xaxis" data-tr="区域划分">Partitioning</div>
        <div class="x-label" style="left: 350px" data-block="x3" data-mode="anchor" data-sg="sg_xaxis" data-tr="样式聚类">Clustering</div>
        <div class="x-label" style="left: 470px" data-block="x4" data-mode="anchor" data-sg="sg_xaxis" data-tr="矢量渲染">Rendering</div>
        <div class="legend" data-block="l1" data-mode="anchor" data-sg="sg_legend" data-tr="本地阶段耗时">Local Stage Latency</div>
      </div>
    `
  },
  {
    id: 'syn04-flowchart-architecture',
    width: 820,
    height: 360,
    html: `
      <style>
        body { margin: 0; padding: 32px; background: #F8FAFC; font-family: -apple-system, sans-serif; color: #0F172A; }
        .row { display: flex; align-items: center; justify-content: space-between; margin-top: 40px; }
        .node { width: 170px; height: 78px; background: #FFFFFF; border: 2px solid #3B82F6; border-radius: 10px; display: flex; align-items: center; justify-content: center; text-align: center; padding: 8px; }
        .node-text { font-size: 14px; font-weight: 600; color: #1E3A8A; }
        .edge-label { font-size: 12px; font-weight: 500; color: #475569; margin-bottom: 6px; text-align: center; }
        .arrow { font-size: 20px; color: #64748B; }
      </style>
      <div class="row">
        <div class="node" data-obstacle="border"><div class="node-text" data-block="n1" data-mode="anchor" data-sg="sg_node" data-tr="像素观测">Pixel Observer</div></div>
        <div><div class="edge-label" data-block="e1" data-mode="anchor" data-sg="sg_edge" data-tr="字形掩膜">Glyph Mask</div><div class="arrow" data-obstacle="1">→</div></div>
        <div class="node" data-obstacle="border"><div class="node-text" data-block="n2" data-mode="anchor" data-sg="sg_node" data-tr="区域划分">Region Partition</div></div>
        <div><div class="edge-label" data-block="e2" data-mode="anchor" data-sg="sg_edge" data-tr="可覆盖区">Coverable</div><div class="arrow" data-obstacle="1">→</div></div>
        <div class="node" data-obstacle="border"><div class="node-text" data-block="n3" data-mode="anchor" data-sg="sg_node" data-tr="核心排版">CoreText Solver</div></div>
      </div>
    `
  },
  {
    id: 'syn05-ui-settings-icons',
    width: 720,
    height: 400,
    html: `
      <style>
        body { margin: 0; padding: 28px 36px; background: #F4F5F7; font-family: -apple-system, sans-serif; color: #18181B; }
        .card { background: #FFFFFF; border: 1px solid #E2E8F0; border-radius: 12px; padding: 22px 26px; }
        .h { font-size: 17px; font-weight: 700; margin-bottom: 16px; }
        .item { display: flex; align-items: center; justify-content: space-between; padding: 10px 0; border-bottom: 1px solid #F1F5F9; }
        .left { display: flex; align-items: center; gap: 12px; }
        .ico { width: 20px; height: 20px; border-radius: 5px; background: #3B82F6; flex-shrink: 0; }
        .lbl { font-size: 14px; font-weight: 500; color: #1E293B; }
        .btn { background: #2563EB; color: #FFFFFF; font-size: 13px; font-weight: 600; padding: 6px 14px; border-radius: 7px; }
        .desc { font-size: 13px; font-weight: 400; color: #475569; margin-top: 14px; line-height: 1.6; }
        .inline-ico { display: inline-block; width: 13px; height: 13px; border-radius: 3px; background: #EF4444; vertical-align: middle; margin: 0 3px; }
      </style>
      <div class="card">
        <div class="h" data-block="b1" data-mode="anchor" data-sg="sg_title" data-tr="隐私与外观设置">Privacy and Appearance</div>
        <div class="item">
          <div class="left"><div class="ico" data-obstacle="1"></div><div class="lbl" data-block="b2" data-mode="anchor" data-sg="sg_row" data-tr="启用本机离线识别">Enable Local Recognition</div></div>
          <div class="btn" data-block="b3" data-mode="anchor" data-sg="sg_btn" data-tr="立即开启">Enable</div>
        </div>
        <div class="item">
          <div class="left"><div class="ico" style="background:#10B981" data-obstacle="1"></div><div class="lbl" data-block="b4" data-mode="anchor" data-sg="sg_row" data-tr="保留高对比度边框">Preserve High-Contrast Borders</div></div>
          <div class="btn" style="background:#475569" data-block="b5" data-mode="anchor" data-sg="sg_btn" data-tr="恢复默认">Reset</div>
        </div>
        <div class="desc" data-block="b6" data-mode="flow" data-sg="sg_desc" data-tr="红色警告标记在排版过程中必须保持原位不动，周围译文自动绕开。">Inline warning icons <span class="inline-ico" data-obstacle="1"></span> stay strictly anchored in place while translated prose wraps cleanly around them.</div>
      </div>
    `
  },
  {
    id: 'syn06-kanban-cards-badges',
    width: 820,
    height: 360,
    html: `
      <style>
        body { margin: 0; padding: 28px; background: #F1F5F9; font-family: -apple-system, sans-serif; }
        .grid { display: grid; grid-template-columns: 1fr 1fr; gap: 20px; }
        .card { background: #FFFFFF; border: 1px solid #CBD5E1; border-radius: 10px; padding: 18px; }
        .top { display: flex; justify-content: space-between; align-items: center; margin-bottom: 10px; }
        .ctitle { font-size: 15px; font-weight: 700; color: #0F172A; }
        .badge-ok { background: #DCFCE7; color: #166534; font-size: 12px; font-weight: 600; padding: 3px 9px; border-radius: 999px; }
        .badge-warn { background: #FEF3C7; color: #92400E; font-size: 12px; font-weight: 600; padding: 3px 9px; border-radius: 999px; }
        .cbody { font-size: 13px; font-weight: 400; color: #334155; line-height: 1.55; }
      </style>
      <div class="grid">
        <div class="card">
          <div class="top">
            <div class="ctitle" data-block="c1t" data-mode="anchor" data-sg="sg_ctitle" data-tr="核心排版引擎">Core Typesetter</div>
            <div class="badge-ok" data-block="c1b" data-mode="anchor" data-sg="sg_badge_ok" data-tr="已就绪">Ready</div>
          </div>
          <div class="cbody" data-block="c1p" data-mode="flow" data-sg="sg_cbody" data-tr="同一张看板内的两张卡片共享完全一致的标题字号与正文字号。">Both cards inside this board share identical heading and body typography metrics across columns.</div>
        </div>
        <div class="card">
          <div class="top">
            <div class="ctitle" data-block="c2t" data-mode="anchor" data-sg="sg_ctitle" data-tr="像素合成管线">Pixel Compositor</div>
            <div class="badge-warn" data-block="c2b" data-mode="anchor" data-sg="sg_badge_warn" data-tr="进行中">Active</div>
          </div>
          <div class="cbody" data-block="c2p" data-mode="flow" data-sg="sg_cbody" data-tr="背景分类模块逐块判定纯色、渐变与纹理，避免错误擦除图像细节。">Background classification inspects each block independently to protect gradients and textures.</div>
        </div>
      </div>
    `
  },
  {
    id: 'syn07-table-merged-header',
    width: 780,
    height: 360,
    html: `
      <style>
        body { margin: 0; padding: 28px 36px; background: #FFFFFF; font-family: -apple-system, sans-serif; color: #1E293B; }
        table { width: 100%; border-collapse: collapse; }
        th, td { border: 1px solid #CBD5E1; padding: 10px 14px; font-size: 13px; }
        th { background: #F8FAFC; font-weight: 700; text-align: center; color: #0F172A; }
        td { font-weight: 400; text-align: left; }
        .num { text-align: right; font-variant-numeric: tabular-nums; }
      </style>
      <table>
        <tr>
          <th rowspan="2" data-block="h1" data-mode="anchor" data-sg="sg_th" data-tr="评测指标">Metric</th>
          <th colspan="2" data-block="h2" data-mode="anchor" data-sg="sg_th" data-tr="版本对比">Engine Comparison</th>
        </tr>
        <tr>
          <th data-block="h3" data-mode="anchor" data-sg="sg_th" data-tr="基线 v1">Baseline v1</th>
          <th data-block="h4" data-mode="anchor" data-sg="sg_th" data-tr="新版 v3">Engine v3</th>
        </tr>
        <tr>
          <td data-block="r1c1" data-mode="anchor" data-sg="sg_td" data-tr="字号误差">Font Error</td>
          <td class="num" data-block="r1c2" data-mode="anchor" data-sg="sg_td" data-tr="1.8 pt">1.8 pt</td>
          <td class="num" data-block="r1c3" data-mode="anchor" data-sg="sg_td" data-tr="0.3 pt">0.3 pt</td>
        </tr>
        <tr>
          <td data-block="r2c1" data-mode="anchor" data-sg="sg_td" data-tr="障碍保护">Obstacle Guard</td>
          <td class="num" data-block="r2c2" data-mode="anchor" data-sg="sg_td" data-tr="失败">Fail</td>
          <td class="num" data-block="r2c3" data-mode="anchor" data-sg="sg_td" data-tr="通过">Pass</td>
        </tr>
      </table>
    `
  },
  {
    id: 'syn08-mixed-dark-light-gradient',
    width: 860,
    height: 400,
    html: `
      <style>
        body { margin: 0; font-family: -apple-system, sans-serif; display: flex; flex-direction: column; height: 400px; }
        .banner { height: 78px; background: linear-gradient(135deg, #312E81, #6D28D9); color: #FFFFFF; display: flex; align-items: center; padding: 0 28px; font-size: 18px; font-weight: 700; }
        .split { flex: 1; display: grid; grid-template-columns: 1fr 1fr; }
        .light { background: #FFFFFF; color: #18181B; padding: 24px 28px; font-size: 14px; line-height: 1.6; }
        .dark { background: #16181D; color: #E2E8F0; padding: 24px 28px; font-size: 14px; line-height: 1.6; }
      </style>
      <div class="banner" data-block="b1" data-mode="anchor" data-sg="sg_ban" data-tr="多背景混合排版基准">Mixed Surface Layout Benchmark</div>
      <div class="split">
        <div class="light" data-block="b2" data-mode="flow" data-sg="sg_split_light" data-tr="左侧白色文档面板使用深色墨迹，背景检测应准确识别为纯白色。">Left light documentation panel uses dark ink and should be classified as a flat white surface.</div>
        <div class="dark" data-block="b3" data-mode="flow" data-sg="sg_split_dark" data-tr="右侧深色终端面板使用浅色墨迹，背景检测应准确识别为深灰黑色。">Right dark terminal panel uses light ink and should be classified as a flat charcoal surface.</div>
      </div>
    `
  }
]

const browser = await chromium.launch({ channel: 'chrome' })
try {
  for (const c of cases) {
    const page = await browser.newPage({ viewport: { width: c.width, height: c.height }, deviceScaleFactor: 2 })
    await page.setContent(`<!doctype html><html><head><meta charset="utf-8"></head><body>${c.html}</body></html>`)
    await page.evaluate(() => document.fonts.ready)
    await page.screenshot({ path: join(outDir, `${c.id}.png`) })

    const truth = await page.evaluate(() => {
      const parseRGB = (str) => {
        const m = str.match(/rgba?\((\d+),\s*(\d+),\s*(\d+)/)
        return m ? [Number(m[1]), Number(m[2]), Number(m[3])] : [24, 24, 27]
      }
      const mapWeight = (w) => {
        const n = Number(w)
        if (n >= 700) return 'bold'
        if (n >= 600) return 'semibold'
        if (n >= 500) return 'medium'
        return 'regular'
      }
      const mapFamily = (ff) => {
        const l = ff.toLowerCase()
        if (l.includes('mono') || l.includes('menlo') || l.includes('courier')) return 'mono'
        if (l.includes('georgia') || l.includes('times') || l.includes('serif')) return 'serif'
        return 'sans'
      }

      const blocks = []
      for (const el of document.querySelectorAll('[data-block]')) {
        const rect = el.getBoundingClientRect()
        const cs = getComputedStyle(el)
        const words = []
        const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT)
        let node
        while ((node = walker.nextNode())) {
          const text = node.textContent || ''
          const parent = node.parentElement
          const pcs = getComputedStyle(parent)
          const bgMatch = pcs.backgroundColor.match(/rgba?\((\d+),\s*(\d+),\s*(\d+)(?:,\s*([\d.]+))?\)/)
          const bgAlpha = bgMatch && bgMatch[4] !== undefined ? Number(bgMatch[4]) : 1
          const hlRGB = (bgMatch && bgAlpha > 0.1 && parent !== el && !parent.hasAttribute('data-block'))
            ? [Number(bgMatch[1]), Number(bgMatch[2]), Number(bgMatch[3])]
            : null

          const re = /\S+/g
          let m
          while ((m = re.exec(text))) {
            const range = document.createRange()
            range.setStart(node, m.index)
            range.setEnd(node, m.index + m[0].length)
            const wr = range.getBoundingClientRect()
            if (wr.width > 0 && wr.height > 0) {
              words.push({
                text: m[0],
                rectPt: { x: wr.x, y: wr.y, width: wr.width, height: wr.height },
                fontPt: parseFloat(pcs.fontSize),
                fontWeight: mapWeight(pcs.fontWeight),
                colorRGB: parseRGB(pcs.color),
                family: mapFamily(pcs.fontFamily),
                highlightRGB: hlRGB,
                isCode: parent.dataset.code === '1' || mapFamily(pcs.fontFamily) === 'mono'
              })
            }
          }
        }
        blocks.push({
          id: el.dataset.block,
          text: el.innerText.trim(),
          mode: el.dataset.mode,
          styleGroupID: el.dataset.sg,
          fontPt: parseFloat(cs.fontSize),
          fontWeight: mapWeight(cs.fontWeight),
          colorRGB: parseRGB(cs.color),
          family: mapFamily(cs.fontFamily),
          translation: el.dataset.tr || '',
          rectPt: { x: rect.x, y: rect.y, width: rect.width, height: rect.height },
          words
        })
      }

      const obstacles = []
      for (const el of document.querySelectorAll('[data-obstacle]')) {
        const r = el.getBoundingClientRect()
        obstacles.push({ rectPt: { x: r.x, y: r.y, width: r.width, height: r.height } })
      }
      return { blocks, obstacles }
    })

    const payload = {
      caseID: c.id,
      widthPt: c.width,
      heightPt: c.height,
      scale: 2,
      ...truth
    }
    writeFileSync(join(outDir, `${c.id}-truth.json`), JSON.stringify(payload, null, 2))
    console.log(`Generated ${c.id} (${truth.blocks.length} blocks, ${truth.obstacles.length} obstacles)`)
    await page.close()
  }
} finally {
  await browser.close()
}
