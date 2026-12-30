import {chromium} from 'playwright'
import {readFileSync as read,writeFileSync as save} from 'node:fs'
import {resolve} from 'node:path'
import assert from 'node:assert/strict'
const out=resolve(process.argv[2]||'test-results/region-lab')
process.chdir(import.meta.dirname)
const json=f=>JSON.parse(read(f,'utf8'))
const scenes=json('assets/truth.json').filter(x=>x.id!=='seed')
const runs=read(out+'/time.jsonl','utf8').trim().split('\n').map(JSON.parse)
const median=a=>{
  const s=[...a].sort((a,b)=>a-b)
  assert(s.length && s.every(Number.isFinite))
  return +((s[Math.floor((s.length-1)/2)]+s[Math.floor(s.length/2)])/2).toFixed(2)
}
const timings={}
for(const mode of ['cold','warm']){
  const group=runs.filter(r=>r.mode===mode)
  timings[mode]={n:group.length,prep:median(group.map(r=>r.prep)),first:median(group.map(r=>r.ms[0])),
    repeat:median(group.flatMap(r=>r.ms.slice(1))),total:median(group.map(r=>r.ms[0]+r.prep)),
    max:Math.max(...group.map(r=>r.ms[0]))}
}
assert.equal(timings.cold.n,timings.warm.n)
console.table(timings)
const report=[]
const browser=await chromium.launch({channel:'chrome'})
try {
const page=await browser.newPage()
for(const scene of scenes){
  const {id,scale,width,height,labels}=scene
  const doc=json(out+'/'+id+'.json'), meta=json(out+'/'+id+'-meta.json')
  const {blocks}=doc
  assert.equal(new Set(blocks.map(b=>b.id)).size,blocks.length)
  const urls=['assets/'+id+'-mask.png',out+'/'+id+'-original.png',out+'/'+id+'-overlay.png'].map(f=>'data:image/png;base64,'+read(f).toString('base64'))
  const diff=await page.evaluate(async({urls,w,h})=>{
    const canvas=document.createElement('canvas')
    canvas.width=w;canvas.height=h
    const g=canvas.getContext('2d',{willReadFrequently:true})
    const [mask,src,dst]=await Promise.all(urls.map(async u=>{
      let im=new Image();im.src=u;await im.decode()
      if(im.width!==w||im.height!==h)throw Error('scale mismatch')
      g.clearRect(0,0,w,h);g.drawImage(im,0,0)
      return g.getImageData(0,0,w,h).data
    }))
    const map=g.createImageData(w,h)
    let protectedPx=0,changedPx=0
    for(let i=0;i<mask.length;i+=4){
      if(mask[i]<200)continue
      protectedPx++
      if(Math.max(...[0,1,2].map(k=>Math.abs(src[i+k]-dst[i+k])))>24){
        changedPx++
        map.data.set([255,0,56,255],i)
      }
    }
    g.putImageData(map,0,0)
    return {protectedPx,changedPx,heat:canvas.toDataURL()}
  },{urls,w:width*scale,h:height*scale})
  save(out+'/'+id+'-diff.png',Buffer.from(diff.heat.split(',')[1],'base64'));delete diff.heat
  assert(diff.protectedPx>0)
  // A strict diagnostic: one source label = one spatially nearby block.
  // Merges, splits and textual differences all count as unmatched.
  const used=new Set()
  const norm=v=>v.replaceAll('**','').trim().replace(/\s+/g,' ')
  let errors=[]
  const details=labels.map(label=>{
    const point=[0,1].map(k=>(label.quad[0][k]+label.quad[2][k])/2)
    let best=null,dist=Infinity
    for(const b of blocks){
      if(used.has(b.id)||norm(b.source)!==norm(label.src))continue
      const q=b.box
      const d=Math.hypot((q.x+q.w/2)*width/1000-point[0],(q.y+q.h/2)*height/1000-point[1])
      if(d<=Math.max(label.size,12)&&d<dist){dist=d;best=b}
    }
    if(!best)return {id:label.id,match:null}
    used.add(best.id)
    const px=+(dist*scale).toFixed(2)
    errors.push(px)
    return {id:label.id,match:best.id,centerPx:px,angle:best.angleDeg,deltaDeg:+Math.abs(best.angleDeg-label.angle).toFixed(2)}
  })
  const row={id,labels:labels.length,blocks:blocks.length,exact:used.size,centerMedianPx:errors.length?median(errors):null,...meta,...diff}
  report.push(row)
  save(out+'/'+id+'-matches.json',JSON.stringify(details,null,2))
  if(id==='angles')console.table(details.filter((_,i)=>labels[i].angle).map((m,i)=>({...m,src:labels.find(l=>l.id===m.id).src})))
  if(id==='empty')assert.equal(blocks.length,0,'empty negative case hallucinated text')
}
} finally {await browser.close()}
console.table(report)
save(out+'/summary.json',JSON.stringify({timings,report},null,2)+'\n')
