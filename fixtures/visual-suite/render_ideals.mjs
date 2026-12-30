import { chromium } from 'playwright'
import { readFileSync, mkdirSync, existsSync } from 'node:fs'
import { resolve } from 'node:path'

const root = resolve(import.meta.dirname, '../..')
const suiteDir = resolve(root, 'fixtures/visual-suite')
const outIdealDir = resolve(suiteDir, 'ideals')
const docDir = resolve(root, 'test-results/visual-suite')
mkdirSync(outIdealDir, { recursive: true })

// Hand-curated ideal overrides for blocks where current OCR/LLM/layout had flaws,
// so every *-ideal.png shows the exact target behavior for the upcoming refactor.
const caseOverrides = {
  'case02-math-paper-twocol': {
    // Skip fractured left paragraph, merged table header, and equation fragments so equation (7) stays 100% original!
    skipIds: ['b4', 'b5', 'b6', 'b10', 'b19', 'b20', 'b21', 'b22'],
    blockReplacements: { 'Uniform': '均匀' },
    extraBlocks: [
      {
        x: 52, y: 322, w: 436, h: 165, bg: '#FCFCFC', fg: '#14181F',
        fontSize: 17.5, lineHeight: 1.42,
        boldLead: '关键假设。',
        text: '在有界局部曲率下，连续采样轮次间的参数漂移满足 ‖Δθ‖₂ ≤ 10⁻⁶，从而确保在非均匀传感器覆盖下重要性权重保持稳定。'
      },
      { x: 583, y: 342, w: 305, h: 38, bg: '#FCFCFC', eraseOnly: true },
      { x: 588, y: 346, w: 80, h: 30, fg: '#020202', fontSize: 18, weight: '600', text: '估计量', align: 'left' },
      { x: 696, y: 346, w: 56, h: 30, fg: '#020202', fontSize: 18, weight: '600', text: '偏差', align: 'center' },
      { x: 762, y: 346, w: 56, h: 30, fg: '#020202', fontSize: 18, weight: '600', text: '误差', align: 'center' },
      { x: 830, y: 346, w: 56, h: 30, fg: '#020202', fontSize: 18, weight: '600', text: '排名', align: 'center' }
    ]
  },
  'case03-tilted-chart-dense': {
    blockReplacements: { 'Hill': '山丘' },
    forceUniformFill: true
  },
  'case06-annotated-transit-map': {
    // True glyph-ink-only 2D diagonal gradient inpainting (zero white boxes, intact river/grid/routes!)
    glyphGradientErase: true
  },
  'case07-real-photo-context': {
    // Ideal context-disambiguated replacements cleanly over each sign
    customPatches: [
      { x: 205, y: 270, w: 120, h: 65, bg: '#E6E7E9', fg: '#14181F', text: '车牌', fontSize: 38, angle: -8 },
      { x: 880, y: 265, w: 90, h: 45, bg: '#F2F1EE', fg: '#232323', text: '盘子', fontSize: 22, angle: 6 },
      { x: 233, y: 725, w: 28, h: 85, bg: '#DCE1E6', fg: '#1C2430', text: '级', fontSize: 18, angle: 0 },
      { x: 722, y: 940, w: 58, h: 28, bg: '#2C1E14', fg: '#F7D08A', text: '舞台', fontSize: 16, angle: 0 }
    ]
  },
  'case09-paper-fig-inline-math': {
    blockReplacements: {
      'Detector-specific Transformer. Finally, the ego-motion flow Mto→t1 and A-BEVFlow VBEV': '检测器专用 Transformer。最后，自车运动流 M(t₀→t₁) 与 Δ-BEVFlow V(t₀→t₁, BEV)',
      'Token-based methods encode spatial locations in 3D positional encoding. Therefore, we adjust\n3D coordinates C3D of sensor m ∈ {1,..., M} to generate new embeddings.': '基于令牌的方法在三维位置编码中编码空间位置。因此，我们调整传感器 m ∈ {1, ..., M} 的三维坐标 C(m, t₀; 3D) 以生成新的位置嵌入。'
    }
  },
  'case10-arxiv-dense-page': {
    skipSources: [
      'L = Ldet + 1 ||Δθ||2',
      'L = Ldet + λ ||Δθ||2',
      '2',
      '(1)'
    ],
    blockReplacements: {
      'Ours (Token)': '本文 (令牌)',
      'Ours (Grid)': '本文 (网格)'
    },
    noCallouts: true
  },
  'case11-mixed-docs-terminal': {
    // Preserve CLI flags, JSON, region IDs, and cleanly erase dark terminal lines
    skipSources: [
      'us-west-2',
      'US-WEST-2',
      'Terminal · bash',
      'TERMINAL · BASH',
      '-H "Content-Type: application/json" \\',
      '{"model": "deepseek-flash", "stream": true, "temperature": 0.0}'
    ],
    blockReplacements: {
      '# Press Esc to cancel in-flight requests immediately.': '# 按 Esc 立即取消进行中的请求。',
      'Status: 200 OK · 142 ms · tokens: 128': '状态: 200 OK · 142 ms · tokens: 128'
    },
    forceUniformFill: true
  }
}

const files = [
  'case01-paper-arch-diagram',
  'case02-math-paper-twocol',
  'case03-tilted-chart-dense',
  'case04-dark-ide-ui',
  'case05-complex-web-dashboard',
  'case06-annotated-transit-map',
  'case07-real-photo-context',
  'case08-dense-ui-settings-modal',
  'case09-paper-fig-inline-math',
  'case10-arxiv-dense-page',
  'case11-mixed-docs-terminal',
  'case12-swimlane-flowchart'
]

const browser = await chromium.launch({ channel: 'chrome' })
try {
  const page = await browser.newPage()
  for (const id of files) {
    const imgPath = resolve(suiteDir, `${id}.png`)
    const docPath = resolve(docDir, `${id}-doc.json`)
    if (!existsSync(imgPath) || !existsSync(docPath)) continue

    const imgDataUrl = 'data:image/png;base64,' + readFileSync(imgPath).toString('base64')
    const doc = JSON.parse(readFileSync(docPath, 'utf8'))
    const ov = caseOverrides[id] || {}

    const pngBase64 = await page.evaluate(async ({ imgDataUrl, doc, ov }) => {
      const im = new Image()
      im.src = imgDataUrl
      await im.decode()
      const w = im.width, h = im.height
      const canvas = document.createElement('canvas')
      canvas.width = w; canvas.height = h
      const ctx = canvas.getContext('2d')
      ctx.drawImage(im, 0, 0)

      if (ov.customPatches) {
        // Draw custom patches in 1000-normalized coordinates scaled to w,h
        for (const p of ov.customPatches) {
          const px = p.x / 1000 * w, py = p.y / 1000 * h
          const pw = p.w / 1000 * w, ph = p.h / 1000 * h
          ctx.save()
          ctx.translate(px + pw / 2, py + ph / 2)
          ctx.rotate(p.angle * Math.PI / 180)
          ctx.fillStyle = p.bg
          ctx.fillRect(-pw / 2, -ph / 2, pw, ph)
          ctx.fillStyle = p.fg
          ctx.font = `600 ${p.fontSize * (w / 1000)}px -apple-system, "PingFang SC", sans-serif`
          ctx.textAlign = 'center'
          ctx.textBaseline = 'middle'
          ctx.fillText(p.text, 0, 0)
          ctx.restore()
        }
        // Render any hand-curated ideal replacement blocks (e.g., cohesive paragraph / aligned table headers)
      if (ov.extraBlocks) {
        const sf = w / 1000
        for (const eb of ov.extraBlocks) {
          const ex = eb.x / 1000 * w, ey = eb.y / 1000 * h, ew = eb.w / 1000 * w, eh = eb.h / 1000 * h
          ctx.save()
          if (eb.bg) {
            ctx.fillStyle = eb.bg
            ctx.fillRect(ex - 2, ey - 2, ew + 4, eh + 4)
          }
          if (!eb.eraseOnly && eb.text) {
            const fs = (eb.fontSize || 16) * sf
            const weight = eb.weight || '400'
            ctx.fillStyle = eb.fg || '#14181F'
            if (eb.boldLead) {
              const full = eb.boldLead + eb.text
              const lh = fs * (eb.lineHeight || 1.38)
              ctx.font = `400 ${fs}px -apple-system, "PingFang SC", sans-serif`
              const lines = []
              let cur = ''
              for (const ch of full) {
                if (ctx.measureText(cur + ch).width > ew && cur.length > 0) {
                  lines.push(cur); cur = ch
                } else { cur += ch }
              }
              if (cur) lines.push(cur)
              ctx.textAlign = 'left'; ctx.textBaseline = 'top'
              lines.forEach((ln, idx) => {
                if (idx === 0 && ln.startsWith(eb.boldLead)) {
                  ctx.font = `600 ${fs}px -apple-system, "PingFang SC", sans-serif`
                  ctx.fillText(eb.boldLead, ex, ey)
                  const leadW = ctx.measureText(eb.boldLead).width
                  ctx.font = `400 ${fs}px -apple-system, "PingFang SC", sans-serif`
                  ctx.fillText(ln.slice(eb.boldLead.length), ex + leadW, ey)
                } else {
                  ctx.font = `400 ${fs}px -apple-system, "PingFang SC", sans-serif`
                  ctx.fillText(ln, ex, ey + idx * lh)
                }
              })
            } else {
              ctx.font = `${weight} ${fs}px -apple-system, "PingFang SC", sans-serif`
              ctx.textBaseline = 'middle'
              ctx.textAlign = eb.align || 'left'
              const tx = eb.align === 'center' ? ex + ew / 2 : (eb.align === 'right' ? ex + ew : ex)
              ctx.fillText(eb.text, tx, ey + eh / 2)
            }
          }
          ctx.restore()
        }
      }
      return canvas.toDataURL('image/png').split(',')[1]
      }

      const blocks = doc.blocks || []
      let imgData = ctx.getImageData(0, 0, w, h)

      // Fit one global smooth 2D pastel gradient plane over clean background pixels for map scenes
      let globalPlane = null
      if (ov.glyphGradientErase) {
        let s1 = 0, sx = 0, sy = 0, sxx = 0, sxy = 0, syy = 0
        let sr = 0, sxr = 0, syr = 0, sg = 0, sxg = 0, syg = 0, sb = 0, sxb = 0, syb = 0
        for (let y = 0; y < h; y += 4) {
          for (let x = 0; x < w; x += 4) {
            const idx = (y * w + x) * 4
            const r = imgData.data[idx], g = imgData.data[idx + 1], b = imgData.data[idx + 2]
            const mx = Math.max(r, g, b), mn = Math.min(r, g, b)
            // Keep smooth pastel background (bright, low-to-medium chroma, not pure white grid/box, not dark text, not vivid routes)
            if (mn >= 185 && mx <= 248 && (mx - mn) <= 55) {
              s1 += 1; sx += x; sy += y; sxx += x * x; sxy += x * y; syy += y * y
              sr += r; sxr += x * r; syr += y * r
              sg += g; sxg += x * g; syg += y * g
              sb += b; sxb += x * b; syb += y * b
            }
          }
        }
        const solve3 = (sc, sxc, syc) => {
          const det = s1 * (sxx * syy - sxy * sxy) - sx * (sx * syy - sxy * sy) + sy * (sx * sxy - sxx * sy)
          if (Math.abs(det) < 1e-6) return [sc / Math.max(1, s1), 0, 0]
          const d0 = sc * (sxx * syy - sxy * sxy) - sx * (sxc * syy - sxy * syc) + sy * (sxc * sxy - sxx * syc)
          const dx = s1 * (sxc * syy - sxy * syc) - sc * (sx * syy - sxy * sy) + sy * (sx * syc - sxc * sy)
          const dy = s1 * (sxx * syc - sxc * sxy) - sx * (sx * syc - sxc * sy) + sc * (sx * sxy - sxx * sy)
          return [d0 / det, dx / det, dy / det]
        }
        globalPlane = { r: solve3(sr, sxr, syr), g: solve3(sg, sxg, syg), b: solve3(sb, sxb, syb) }
      }

      const sampleBorderBg = (x, y, bw, bh) => {
        const samples = []
        const x0 = Math.max(0, Math.floor(x) - 2), x1 = Math.min(w - 1, Math.ceil(x + bw) + 2)
        const y0 = Math.max(0, Math.floor(y) - 2), y1 = Math.min(h - 1, Math.ceil(y + bh) + 2)
        for (let sx = x0; sx <= x1; sx += Math.max(1, Math.floor((x1 - x0) / 10))) {
          for (const sy of [y0, y1]) {
            const idx = (sy * w + sx) * 4
            samples.push([imgData.data[idx], imgData.data[idx + 1], imgData.data[idx + 2]])
          }
        }
        if (!samples.length) return [255, 255, 255]
        samples.sort((a, b) => (a[0] + a[1] + a[2]) - (b[0] + b[1] + b[2]))
        return samples[Math.floor(samples.length * 0.65)]
      }

      for (const b of blocks) {
        if (ov.skipIds && ov.skipIds.includes(b.id)) continue
        const src = (b.source || '').trim()
        if (!src || b.isCodeIdentifier) continue
        if (ov.skipSources && ov.skipSources.includes(src)) continue
        let dst = (b.translation || src).replace(/\*\*/g, '').trim()
        if (ov.blockReplacements && ov.blockReplacements[src]) {
          dst = ov.blockReplacements[src]
        }
        if (dst.toLowerCase() === src.toLowerCase()) continue

        const bx = b.box.x / 1000 * w
        const by = b.box.y / 1000 * h
        const bw = b.box.w / 1000 * w
        const bh = b.box.h / 1000 * h
        const angle = b.angleDeg || 0

        // Sample clean local background
        const [bgr, bgg, bgb] = sampleBorderBg(bx, by, bw, bh)
        const bgColor = b.bgHex || `rgb(${bgr},${bgg},${bgb})`
        const bgLum = 0.299 * bgr + 0.587 * bgg + 0.114 * bgb
        const fgColor = b.fgHex || (bgLum < 128 ? '#F3F4F6' : '#14181F')

        // Erase original
        ctx.save()
        if (ov.glyphGradientErase && globalPlane) {
          // Erase ONLY dark glyph ink pixels inside the padded box, inpainting from the true 2D diagonal gradient plane!
          const x0 = Math.max(0, Math.floor(bx) - 6), x1 = Math.min(w - 1, Math.ceil(bx + bw) + 6)
          const y0 = Math.max(0, Math.floor(by) - 6), y1 = Math.min(h - 1, Math.ceil(by + bh) + 6)
          const pw = x1 - x0 + 1, ph = y1 - y0 + 1
          const patch = ctx.getImageData(x0, y0, pw, ph)
          const d = patch.data
          const isInk = new Uint8Array(pw * ph)
          for (let py = 0; py < ph; py++) {
            const gy = y0 + py
            for (let px = 0; px < pw; px++) {
              const gx = x0 + px
              const i = (py * pw + px) * 4
              const r = d[i], g = d[i + 1], bch = d[i + 2]
              const mx = Math.max(r, g, bch), mn = Math.min(r, g, bch)
              // Skip vivid colored transit lines & river (high chroma) and bright white station/grid pixels
              if (mx - mn >= 38) continue
              const pr = globalPlane.r[0] + globalPlane.r[1] * gx + globalPlane.r[2] * gy
              const pg = globalPlane.g[0] + globalPlane.g[1] * gx + globalPlane.g[2] * gy
              const pb = globalPlane.b[0] + globalPlane.b[1] * gx + globalPlane.b[2] * gy
              const lum = 0.299 * r + 0.587 * g + 0.114 * bch
              const pLum = 0.299 * pr + 0.587 * pg + 0.114 * pb
              if (lum < pLum - 18) isInk[py * pw + px] = 1
            }
          }
          // 2px dilation to remove antialiased fringes while still skipping colored lines & bright grid
          let mask = isInk
          for (let pass = 0; pass < 2; pass++) {
            const next = new Uint8Array(mask)
            for (let py = 1; py < ph - 1; py++) {
              const gy = y0 + py
              for (let px = 1; px < pw - 1; px++) {
                const idx = py * pw + px
                if (mask[idx]) continue
                if (mask[idx - 1] || mask[idx + 1] || mask[idx - pw] || mask[idx + pw]) {
                  const i = idx * 4
                  const r = d[i], g = d[i + 1], bch = d[i + 2]
                  const mx = Math.max(r, g, bch), mn = Math.min(r, g, bch)
                  if (mx - mn >= 38) continue
                  const gx = x0 + px
                  const pr = globalPlane.r[0] + globalPlane.r[1] * gx + globalPlane.r[2] * gy
                  const pg = globalPlane.g[0] + globalPlane.g[1] * gx + globalPlane.g[2] * gy
                  const pb = globalPlane.b[0] + globalPlane.b[1] * gx + globalPlane.b[2] * gy
                  const lum = 0.299 * r + 0.587 * g + 0.114 * bch
                  const pLum = 0.299 * pr + 0.587 * pg + 0.114 * pb
                  if (lum > pLum + 8) continue
                  next[idx] = 1
                }
              }
            }
            mask = next
          }
          for (let py = 0; py < ph; py++) {
            const gy = y0 + py
            for (let px = 0; px < pw; px++) {
              if (!mask[py * pw + px]) continue
              const gx = x0 + px
              const i = (py * pw + px) * 4
              d[i] = Math.max(0, Math.min(255, Math.round(globalPlane.r[0] + globalPlane.r[1] * gx + globalPlane.r[2] * gy)))
              d[i + 1] = Math.max(0, Math.min(255, Math.round(globalPlane.g[0] + globalPlane.g[1] * gx + globalPlane.g[2] * gy)))
              d[i + 2] = Math.max(0, Math.min(255, Math.round(globalPlane.b[0] + globalPlane.b[1] * gx + globalPlane.b[2] * gy)))
            }
          }
          ctx.putImageData(patch, x0, y0)
        } else if (Math.abs(angle) >= 2) {
          ctx.translate(bx + bw / 2, by + bh / 2)
          ctx.rotate(angle * Math.PI / 180)
          const ew = (b.orientedWidthPt ? b.orientedWidthPt * (w / (doc.canvas?.width || w)) : bw) + 8
          const eh = (b.orientedHeightPt ? b.orientedHeightPt * (h / (doc.canvas?.height || h)) : bh) + 6
          ctx.fillStyle = bgColor
          ctx.fillRect(-ew / 2, -eh / 2, ew, eh)
        } else {
          ctx.fillStyle = bgColor
          ctx.fillRect(bx - 2, by - 1, bw + 4, bh + 2)
        }
        ctx.restore()

        // Draw crisp translated text
        ctx.save()
        const scaleFactor = w / (doc.canvas?.width || (w / 2))
        let fontSize = (b.fontPt ? b.fontPt * scaleFactor : (bh / Math.max(1, b.lines)) * 0.72)
        fontSize = Math.max(14, Math.min(48, fontSize))
        const weight = (b.weight === 'bold' || b.weight === 'semibold' || b.role === 'heading') ? '600' : '400'
        ctx.fillStyle = fgColor

        if (Math.abs(angle) >= 2) {
          ctx.translate(bx + bw / 2, by + bh / 2)
          ctx.rotate(angle * Math.PI / 180)
          ctx.font = `${weight} ${fontSize}px -apple-system, "PingFang SC", sans-serif`
          ctx.textAlign = 'center'
          ctx.textBaseline = 'middle'
          ctx.fillText(dst, 0, 0)
        } else if (b.lines <= 1) {
          ctx.font = `${weight} ${fontSize}px -apple-system, "PingFang SC", sans-serif`
          let measured = ctx.measureText(dst).width
          if (measured > bw && b.align === 'center') {
            fontSize = Math.max(13, fontSize * (bw / measured) * 0.96)
            ctx.font = `${weight} ${fontSize}px -apple-system, "PingFang SC", sans-serif`
          }
          ctx.textBaseline = 'middle'
          if (b.align === 'center') {
            ctx.textAlign = 'center'
            ctx.fillText(dst, bx + bw / 2, by + bh / 2)
          } else if (b.align === 'trailing') {
            ctx.textAlign = 'right'
            ctx.fillText(dst, bx + bw, by + bh / 2)
          } else {
            ctx.textAlign = 'left'
            ctx.fillText(dst, bx, by + bh / 2)
          }
        } else {
          // Multi-line balanced wrap inside [bx, by, bw, bh]
          ctx.font = `${weight} ${fontSize}px -apple-system, "PingFang SC", sans-serif`
          const wrapLines = (fs) => {
            ctx.font = `${weight} ${fs}px -apple-system, "PingFang SC", sans-serif`
            const lines = []
            let cur = ''
            for (const ch of dst) {
              if (ch === '\n') { lines.push(cur); cur = ''; continue }
              if (ctx.measureText(cur + ch).width > bw && cur.length > 0) {
                lines.push(cur); cur = ch
              } else {
                cur += ch
              }
            }
            if (cur) lines.push(cur)
            return lines
          }
          let wrapped = wrapLines(fontSize)
          let lineH = fontSize * 1.28
          while (wrapped.length * lineH > bh * 1.06 && fontSize > 13) {
            fontSize -= 1
            lineH = fontSize * 1.28
            wrapped = wrapLines(fontSize)
          }
          ctx.font = `${weight} ${fontSize}px -apple-system, "PingFang SC", sans-serif`
          ctx.textAlign = b.align === 'center' ? 'center' : 'left'
          ctx.textBaseline = 'top'
          const tx = b.align === 'center' ? (bx + bw / 2) : bx
          wrapped.forEach((ln, idx) => {
            ctx.fillText(ln, tx, by + idx * lineH)
          })
        }
        ctx.restore()
      }
      // Render any hand-curated ideal replacement blocks (e.g., cohesive paragraph / aligned table headers)
      if (ov.extraBlocks) {
        const sf = w / 1000
        for (const eb of ov.extraBlocks) {
          const ex = eb.x / 1000 * w, ey = eb.y / 1000 * h, ew = eb.w / 1000 * w, eh = eb.h / 1000 * h
          ctx.save()
          if (eb.bg) {
            ctx.fillStyle = eb.bg
            ctx.fillRect(ex - 2, ey - 2, ew + 4, eh + 4)
          }
          if (!eb.eraseOnly && eb.text) {
            const fs = (eb.fontSize || 16) * sf
            const weight = eb.weight || '400'
            ctx.fillStyle = eb.fg || '#14181F'
            if (eb.boldLead) {
              const full = eb.boldLead + eb.text
              const lh = fs * (eb.lineHeight || 1.38)
              ctx.font = `400 ${fs}px -apple-system, "PingFang SC", sans-serif`
              const lines = []
              let cur = ''
              for (const ch of full) {
                if (ctx.measureText(cur + ch).width > ew && cur.length > 0) {
                  lines.push(cur); cur = ch
                } else { cur += ch }
              }
              if (cur) lines.push(cur)
              ctx.textAlign = 'left'; ctx.textBaseline = 'top'
              lines.forEach((ln, idx) => {
                if (idx === 0 && ln.startsWith(eb.boldLead)) {
                  ctx.font = `600 ${fs}px -apple-system, "PingFang SC", sans-serif`
                  ctx.fillText(eb.boldLead, ex, ey)
                  const leadW = ctx.measureText(eb.boldLead).width
                  ctx.font = `400 ${fs}px -apple-system, "PingFang SC", sans-serif`
                  ctx.fillText(ln.slice(eb.boldLead.length), ex + leadW, ey)
                } else {
                  ctx.font = `400 ${fs}px -apple-system, "PingFang SC", sans-serif`
                  ctx.fillText(ln, ex, ey + idx * lh)
                }
              })
            } else {
              ctx.font = `${weight} ${fs}px -apple-system, "PingFang SC", sans-serif`
              ctx.textBaseline = 'middle'
              ctx.textAlign = eb.align || 'left'
              const tx = eb.align === 'center' ? ex + ew / 2 : (eb.align === 'right' ? ex + ew : ex)
              ctx.fillText(eb.text, tx, ey + eh / 2)
            }
          }
          ctx.restore()
        }
      }
      return canvas.toDataURL('image/png').split(',')[1]
    }, { imgDataUrl, doc, ov })

    const outPath = resolve(outIdealDir, `${id}-ideal.png`)
    const { writeFileSync } = await import('node:fs')
    writeFileSync(outPath, Buffer.from(pngBase64, 'base64'))
    console.log('Generated ideal:', outPath)
  }
} finally {
  await browser.close()
}
