// Freeze a reviewed run for file:// viewing. run.sh never overwrites the snapshot.
import {readFileSync as read,writeFileSync as write,copyFileSync as copy,mkdirSync} from 'node:fs'
import {resolve} from 'node:path'
const base=resolve(process.argv[2]||'test-results/region-lab')+'/'
process.chdir(import.meta.dirname)
const target='baseline/'
mkdirSync(target,{recursive:true})
const json=f=>JSON.parse(read(f,'utf8'))
const summary=json(base+'summary.json')
const scenes=json('assets/truth.json').filter(s=>s.id!=='seed')
for(const s of scenes){
  s.stats=summary.report.find(x=>x.id===s.id)
  s.ocr=json(base+s.id+'.json').blocks.map(({id,box,lines,source,angleDeg,needsMathVLM})=>({id,box,lines,source,angleDeg,needsMathVLM}))
  s.matches=json(base+s.id+'-matches.json')
  for(const suffix of ['-overlay.png','-diff.png','.json','-matches.json'])copy(base+s.id+suffix,target+s.id+suffix)
}
for(const f of ['summary.json','time.jsonl'])copy(base+f,target+f)
write(target+'data.js','const scenes = '+JSON.stringify(scenes)+';\n')
write(target+'data.js','const sampleLines = '+JSON.stringify(read('selection.txt','utf8').trim().split('\n').filter(Boolean))+';\n',{flag:'a'})
