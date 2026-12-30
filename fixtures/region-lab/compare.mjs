// Compare against the checked-in snapshot without silently promoting new scores.
import {readFileSync as read} from 'node:fs'
import {resolve} from 'node:path'
import assert from 'node:assert/strict'
const dir=resolve(process.argv[2]||'test-results/region-lab')
process.chdir(import.meta.dirname)
const json=f=>JSON.parse(read(f,'utf8'))
const golden=json('baseline/summary.json'),now=json(dir+'/summary.json')
const scenes=json('assets/truth.json').filter(s=>s.id!=='seed')
const rows=[]
const checks=[]
let changed=false
assert.deepEqual(now.report.map(r=>r.id),scenes.map(s=>s.id))
for(const s of scenes){
  const x=golden.report.find(r=>r.id===s.id),y=now.report.find(r=>r.id===s.id)
  const before=json('baseline/'+s.id+'-matches.json'),after=json(dir+'/'+s.id+'-matches.json')
  assert.deepEqual(after.map(a=>a.id),before.map(a=>a.id))
  assert.equal(x.protectedPx,y.protectedPx)
  const lost=before.filter((m,i)=>m.match&&!after[i].match).map(m=>m.id)
  const review=lost.length>0||x.changedPx<y.changedPx||x.substituted>y.substituted
  changed ||= review
  rows.push({id:s.id,deltaMatched:y.exact-x.exact,deltaSubstituted:y.substituted-x.substituted,
    deltaDamaged:y.changedPx-x.changedPx,lost:lost.join(','),review})
  if(s.id==='angles'){
    const axes=after.filter((_,i)=>s.labels[i].kind==='axis')
    checks.push(['12 independent axis labels within 2 degrees',axes.length===12&&axes.every(m=>m.match&&m.deltaDeg<=2)])
  }
  if(s.id==='clean'||s.id==='rules')checks.push([s.id+' separators intact',y.changedPx===0&&!y.clean])
  if(s.id==='map')checks.push(['map protected pixels intact',y.changedPx===0])
  if(s.id==='empty')checks.push(['no text on empty image',y.blocks===0])
}
console.table(rows)
for(const check of checks)console.log(check[1]?'PASS':'OPEN',check[0])
for(const k of ['cold','warm'])console.log(k,'first median ms',golden.timings[k].first,'->',now.timings[k].first)
if(process.argv.includes('--strict') && (changed||checks.some(([,pass])=>!pass)))process.exitCode=1
