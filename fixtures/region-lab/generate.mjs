// Render deterministic source pixels and a separate "do not paint" mask.
import {chromium} from 'playwright'
import {writeFileSync, mkdirSync} from 'node:fs'
process.chdir(import.meta.dirname)
mkdirSync('assets',{recursive:true})
const browser=await chromium.launch({channel:'chrome'})
try {
const page=await browser.newPage()
const cases=await page.evaluate(()=>{
  const all=[]
  let c,m,s
  const ink='#18263b', teal='#006c64', blue='#204f9b', serif='Georgia', mono='Menlo'
  function begin(id,title,task,scale=2,width=1040,height=640,bg='#fff'){
    s={id,title,task,scale,width,height,labels:[]}
    ;[c,m]=[bg,'#000'].map(color=>{
      const a=document.createElement('canvas')
      a.width=width*scale;a.height=height*scale
      const g=a.getContext('2d')
      g.scale(scale,scale);g.fillStyle=color;g.fillRect(0,0,width,height)
      return g
    })
  }
  function end(){
    all.push({...s,png:c.canvas.toDataURL(),mask:m.canvas.toDataURL()})
  }
  function rect(x,y,w,h,color,keep=false){
    c.fillStyle=color;c.fillRect(x,y,w,h)
    if(keep){m.fillStyle='white';m.fillRect(x,y,w,h)}
  }
  function path(points,color,lineWidth=1){
    for (const g of [c,m]){
      g.strokeStyle=g===c?color:'white';g.lineWidth=lineWidth;g.beginPath()
      for(const p of points)g.lineTo(...p)
      g.stroke()
    }
  }
  // x,y is the baseline origin. quad is the oriented ink bounding box in points.
  function t(x,y,src,dst,size=17,color=ink,angle=0,font='Arial',bold=false,kind=dst===src?'keep':'text'){
    const a=angle*Math.PI/180
    c.font=(bold?'bold ':'')+size+'px '+font
    const met=c.measureText(src)
    const left=-met.actualBoundingBoxLeft,right=met.actualBoundingBoxRight
    const top=-met.actualBoundingBoxAscent,bottom=met.actualBoundingBoxDescent
    const quad=[[left,top],[right,top],[right,bottom],[left,bottom]].map(([u,v])=>
      [x+u*Math.cos(a)-v*Math.sin(a),y+u*Math.sin(a)+v*Math.cos(a)].map(n=>+n.toFixed(2)))
    if(quad.some(([u,v])=>u<0||v<0||u>s.width||v>s.height))throw Error(s.id+' bounds: '+src)
    s.labels.push({id:s.id+'-'+(s.labels.length+1),src,dst,kind,x,y,size,angle,quad})
    for (const g of [c,m]){
      g.save();g.translate(x,y);g.rotate(a);g.font=c.font
      g.fillStyle=g===c?color:dst===src?'white':'black';g.fillText(src,0,0);g.restore()
    }
  }
  function h(x,y,src,dst){t(x,y,src,dst,23,ink,0,'Arial',true)}
  function para(x,y,lines,size=17,step=25){
    lines.forEach(([src,dst],i)=>t(x,y+i*step,src,dst,size,ink,0,serif))
  }
  begin('seed','预热','只用于计时',1,400,100)
  t(18,43,'Small sample · 预热文字','小样本',22)
  t(18,76,'Local document 123','本地文档 123',18)
  end()
  begin('paper','双栏论文','按左栏再右栏复制。检查断词、行内公式、上下分式、表格及页脚。')
  h(42,48,'Adaptive sampling under irregular observations','非均匀观测下的自适应采样')
  rect(42,66,956,1,ink,true)
  para(42,104,[
    ['1.  Observations','1.  观测'],
    ['We evaluate the estimator under non-uniform','我们评估估计量在非均匀'],
    ['sampling. The signal is reconstructed from inter-','采样下的表现。根据信号的间歇'],
    ['mittent measurements, with no future samples.','观测重建信号，不使用未来样本。'],
    ['In the high-noise regime the estimate is biased.','噪声很强时，估计存在偏差。']])
  t(42,241,'For every index','对于每个下标',17,ink,0,serif)
  t(170,241,'i ∈ {1, …, n}','i ∈ {1, …, n}',19,ink,0,serif,false,'math')
  t(287,241,'we define a weight.','定义权重。',17,ink,0,serif)
  t(104,308,'wᵢ =','wᵢ =',26,ink,0,serif,false,'math')
  t(210,285,'exp(−βdᵢ²)','exp(−βdᵢ²)',23,ink,0,serif,false,'math')
  rect(163,295,204,1.5,ink,true)
  t(174,326,'∑ⱼ exp(−βdⱼ²)','∑ⱼ exp(−βdⱼ²)',23,ink,0,serif,false,'math')
  t(453,306,'(7)','(7)')
  para(42,370,[
    ['The denominator contains all valid observations.','分母包含所有有效观测。'],
    ['We exclude missing intervals before estimating','在估计尺度之前排除缺失区间，'],
    ['the scale and keep the endpoint fixed.','并保持端点固定。'],
    ['The stopping rule is shared across both folds.','两折实验采用同一停止规则。'],
    ['See Appendix B for the full proof and bounds.','完整证明与界见附录 B。']])
  para(539,104,[
    ['2.  Sensitivity analysis','2.  敏感性分析'],
    ['All rows use identical seeds and held-out data.','各行使用相同的种子与留出数据。'],
    ['The lower bound is tight only in the limit.','下界仅在极限情况下达到。'],
    ['We report paired differences in absolute error.','下表报告绝对误差的配对差值。']])
  ;[211,251,390].forEach(y=>rect(539,y,455,y===251?1:2,ink,true))
  ;[['Estimator','Bias','Error','Rank'],['Uniform','−0.07','0.312','3'],['Adaptive','+0.02','0.214','1'],['Trimmed','−0.03','0.216','2']]
    .forEach((row,i)=>row.forEach((v,j)=>t([548,720,816,928][j],239+43*i,v,i===0?['估计量','偏差','误差','排名'][j]:j?v:['','均匀','自适应','截尾'][i],17,ink,0,serif,i===0)))
  para(539,430,[['Table 2.  Estimates after bias correction.','表 2.  校正偏差后的估计值。'],['A smaller error indicates a better fit.','误差越小，拟合越好。'],['Differences below 0.005 are inconclusive.','差值小于 0.005 时无法下结论。']])
  rect(42,552,956,1,ink,true)
  t(42,584,'* The last sample is never used for calibration.','* 最后一个样本从不用于校准。',13,ink,0,serif)
  t(972,585,'42','42',14)
  end()

  begin('angles','倾斜图表','找出十二个斜标签和两条纵轴，核对角度符号、短词、网格与双系列。')
  h(46,48,'Recovery time by station','各站恢复时间')
  const angles=[-45,-30,-24,-12,-8,-4,4,8,12,24,30,45]
  for(let j=0;j<6;j++){
    const y=440-66*j
    path([[92,y],[955,y]],j?'#b5c5d6':ink)
    t(55,y+5,String(j*20),String(j*20),15)
  }
  t(32,346,'Response time (ms)','响应时间（毫秒）',19,ink,-90)
  t(992,176,'Station load (%)','站点负载（%）',19,ink,90)
  let points=[]
  angles.forEach((a,i)=>{
    const x=127+i*71,v=[35,24,62,48,72,51,82,66,53,69,84,41][i]
    rect(x-16,440-v*3.3,32,v*3.3,'#80c8bd',true)
    const label=['Alpine','Bay','Coast','Delta','East','Ford','Grove','Hill','Isle','Jetty','Knoll','Lake'][i]
    t(x-24,505,label,['高山','海湾','海岸','河口','东部','浅滩','树林','山丘','小岛','栈桥','小山','湖畔'][i],18,ink,a,'Arial',false,'axis')
    points.push([x,338-90*Math.sin(i*1.7)])
  })
  path(points,blue,2.5)
  points.forEach(([x,y])=>rect(x-4,y-4,8,8,blue,true))
  rect(659,35,17,13,'#80c8bd',true);t(687,46,'Duration','时长')
  rect(803,40,22,3,blue,true);t(836,46,'Load','负载')
  t(92,588,'Weekly medians across twelve stations. Missing readings are excluded.','十二个站点的周中位数，已排除缺失读数。',16)
  end()

  for(const marked of [true,false]){
  begin(marked?'rules':'clean',marked?'左侧批注对照':'纯净文档陷阱','白底长段落中夹有分割线，比较有无左侧批注。检查完成瞬间有没有整页重排。')
  h(58,59,'How to interpret a delayed observation','如何理解延迟观测')
  rect(58,78,907,2,teal,true)
  for(let i=0;i<3;i++){
    let y=126+164*i
    if(marked) rect(38,y-18,5,102,['#148275','#b97225',blue][i],true)
    para(58,y,[
      [['Record the start time before opening the observation window. Keep the original time zone.','先记录开始时间，再打开观测窗口。保留原时区。'],
       ['Compare the two clocks before estimating the delay. Do not round to the nearest minute.','估算延迟前先比对时钟。不要按整分钟取整。'],
       ['Identify the last valid reading and retain its confidence interval in the final summary.','找出最后一条有效读数，在摘要中保留它的置信区间。']][i],
      ['A timestamp attached to a result can refer to the end of a batch, even when the sampling','即使采样间隔很短，结果附带的时间戳也可能'],
      ['interval is short. The distinction matters whenever several records arrive simultaneously.','指向批次结束时刻。多条记录同时到达时，这一区别尤为重要。'],
      ['Keep the raw trace for review.','保留原始轨迹以供复查。']
    ],19,29)
    rect(58,y+116,907,1,'#98a6b4',true)
  }
  end()
  }
  begin('math','公式与语义','检查求和上下限、矩阵、向量、负号、希腊字母、单位和行内符号。逐式核对可见和复制结果。')
  h(40,48,'Lab notes   /   Stability of the update rule','实验记录   /   更新规则的稳定性')
  const eqs=[
    ['Learning rate','ηₜ = η₀ / √(1 + λt)','学习率'],
    ['Regularizer','ℒ(θ) = ∑ᵢ ‖yᵢ − fθ(xᵢ)‖² + λ‖θ‖₁','正则项'],
    ['Confidence interval','μ̂ ± 1.96 σ / √n','置信区间'],
    ['Time derivative','∂u/∂t = α∇²u − βu³','时间导数'],
    ['Sample covariance','Σ = E[(X − μ)(X − μ)ᵀ]','样本协方差'],
    ['Constraint','∀ ε > 0, ∃ δ > 0 : |x − a| < δ','约束条件'],
    ['Calibration','ΔT = −0.012 ± 0.003 °C','校准']
  ]
  eqs.forEach(([name,expr,dst],i)=>{
    let y=109+i*58
    rect(41,y-35,955,1,'#c8d3df',true)
    t(48,y,name,dst,17,teal)
    t(270,y,expr,expr,24,ink,0,serif,false,'math')
    t(936,y,'('+(i+1)+')','('+(i+1)+')')
  })
  t(48,529,'Transition matrix','转移矩阵',17,teal)
  for(const [i,row] of ['⎡ 0.8   0.2 ⎤','⎣ 0.1   0.9 ⎦'].entries()) t(270,516+25*i,row,row,23,ink,0,mono,false,'math')
  t(48,596,'Stop when','停止条件为',20)
  t(161,596,'‖Δθ‖₂ ≤ 10⁻⁶','‖Δθ‖₂ ≤ 10⁻⁶',22,ink,0,serif,false,'math')
  t(332,596,'for three consecutive steps.','连续三步满足。',20)
  end()
  begin('table','密集数据表','跨组表头、负号、百分比、对齐小数点、异色行、相同短词。按行核对数值归属。',1.5)
  h(39,48,'Table 4    Independent evaluation by route','表 4    各路线独立评估结果')
  rect(40,77,950,2,ink,true)
  const cols=[48,243,376,484,588,712,813,910]
  ;['Baseline','Candidate'].forEach((v,i)=>{
    t(457+329*i,109,v,['基线','候选'][i],18,blue)
    rect(360+i*325,117,301,1,blue,true)
  })
  ;['Traffic class','Region','Mean','Tail','Loss','Mean','Tail','Loss'].forEach((v,i)=>t(cols[i],144,v,['流量类型','区域','均值','尾部','损失','均值','尾部','损失'][i],16))
  rect(40,155,950,1,ink,true)
  const types=['Control plane','Bulk transfer','Video stream','Interactive','Live caption','Cache refresh']
  for(let i=0;i<12;i++){
    let y=182+33*i
    if(i%2)rect(40,y-22,950,32,i===5?'#ffefc8':'#eef4f9')
    t(cols[0],y,types[i>>1],['控制面','批量传输','视频流','交互','实时字幕','缓存刷新'][i>>1],15)
    t(cols[1],y,i%2?'West':'East',i%2?'西部':'东部',15)
    for(let j=2;j<8;j++){
      let val=(i===4&&j===3)?'—':((i*91+j*3)%157/10).toFixed(2)+(j%3===1?'%':'')
      if(j===5)val='−'+val
      t(cols[j],y,val,val,14,j===5?teal:ink,0,mono)
    }
  }
  rect(40,563,950,2,ink,true)
  t(48,599,'Missing values are marked with a dash. Tail denotes the 95th percentile.','缺失值以横线标出。尾部指第 95 百分位。',14)
  end()

  begin('editor','深色开发工具','保护路径、缩进、代码、选中行和图标。区分自然语言注释和命令。检查长译文与省略号。',1,1040,640,'#131c2c')
  const light='#ebf1f8',muted='#9bb3cb'
  rect(0,0,278,640,'#1b283b');rect(277,0,1,640,'#40536d',true)
  t(26,44,'WORKSPACE','工作区',14,muted)
  const menu=['build_index','load-data','clear_cache','run','Preview changes…','History','Export','Open recent project…','Source control','Output','Problems']
  menu.forEach((v,i)=>{
    let y=92+i*45
    if(i===4)rect(10,y-28,256,40,'#284e7c')
    rect(27,y-12,12,12,i%2?'#56cdbf':'#f6c779',true)
    t(54,y,v,i<4?v:['预览更改…','历史记录','导出','打开最近使用的项目…','源代码管理','输出','问题'][i-4],16,light,0,i<4?mono:'Arial')
  })
  t(310,44,'src/index_reader.py','src/index_reader.py',16,light,0,mono)
  t(864,44,'Read only','只读',14,'#ffc863')
  rect(278,61,762,1,'#40536d',true)
  const code=['def read_index(path, limit=32):','    rows = load_data(path)','    if not rows:','        return []','    # Keep only the latest records','    return rows[-limit:]']
  code.forEach((v,i)=>{
    let y=108+i*38
    t(307,y,String(i+1),String(i+1),15,muted,0,mono)
    t(354,y,v,i===4?'    # 仅保留最新记录':v,17,i===4?'#8cd8b8':light,0,mono)
  })
  rect(278,350,762,1,'#40536d',true)
  t(312,389,'Build output','构建输出',18,light)
  t(312,437,'Warning','警告',15,'#ffc863')
  t(403,437,'The source file has changed since the last run.','自上次运行以来，源文件已发生变化。',16,light)
  t(312,476,'cache_miss: 12 | retry_after: 30ms','cache_miss: 12 | retry_after: 30ms',16,muted,0,mono)
  t(312,531,'Retry','再次尝试执行此操作',15,light)
  t(402,531,'Dismiss','关闭',15,muted)
  t(312,600,'已保存 · 同步中','已保存 · 同步中',15,muted)
  end()
  begin('map','渐变线路图','文字贴近或横跨线路。检查斜向小字、明暗渐变、细线和站点是否被抹掉。')
  let g=c.createLinearGradient(0,0,1040,640)
  g.addColorStop(0,'#faf4dc');g.addColorStop(.48,'#bfdeda');g.addColorStop(1,'#9abbd9')
  rect(0,0,1040,640,g)
  for(let i=0;i<26;i++)path([[0,i*28],[1040,i*28-100]],'#f2fafb',1)
  for(let i=0;i<25;i++)path([[i*49,0],[i*49-187,640]],'#f2fafb',1)
  path([[0,480],[300,370],[630,390],[1040,140]],'#69a5d7',42)
  path([[48,196],[415,196],[722,497],[1010,497]],'#bd533b',6)
  path([[125,586],[486,120],[939,120]],teal,6)
  path([[22,328],[1018,328]],blue,4)
  const stops=[[104,196,'Museum','博物馆',-8],[330,196,'Town Hall','市政厅',-24],[558,336,'Central Park','中央公园',35],[818,497,'Airport','机场',-12],[225,457,'Old Harbor','旧港',-45],[629,120,'North Gate','北门',0],[854,120,'Library','图书馆',0],[728,328,'University','大学',12],[139,328,'Garden','花园',0],[479,328,'East','东',0]]
  for(const [x,y,v,dst,a] of stops){
    rect(x-9,y-9,18,18,ink,true);rect(x-6,y-6,12,12,'#fff',true)
    t(x+13,y-11,v,dst,18,ink,a,'Arial',true)
  }
  h(41,55,'Harbor transit   /   Weekend service','港区交通   /   周末班次')
  t(604,588,'Transfer at the central interchange.','请在中央枢纽换乘。',19)
  end()
  for(let k=0;k<3;k++){
    begin('feed'+k,'实时列表 '+['A','B','C'][k],['初始状态。记下首行、状态和时间。','只改一行状态及时间，其他行不应闪烁。','插入新首行，旧行下移。迟到的上一帧不得覆盖新行。'][k],2,1040,640,'#f5f7fa')
    h(42,52,'Operations   /   Live queue','运行监控   /   实时队列')
    const rows=['Import station readings','Rebuild search index','Review missing samples','Update cache','Validate references','Export annotations','Refresh labels','Publish summary']
    const zh=['导入站点读数','重建搜索索引','复核缺失样本','更新缓存','验证引用','导出标注','刷新标签','发布摘要']
    for(let i=0;i<8;i++){
      const n=i-(k===2?1:0), y=120+i*65
      const state=n===2&&k?'Failed':n<2?'Complete':n===2?'Running':'Pending'
      const color=state==='Failed'?'#b33231':state==='Pending'?'#54657b':teal
      rect(40,y-36,958,58,'white')
      rect(57,y-12,12,12,color,true)
      t(91,y,rows[n]??'Inspect failed job',zh[n]??'检查失败任务',18)
      t(569,y,state,({Complete:'已完成',Failed:'失败',Running:'运行中',Pending:'待处理'})[state],16,color)
      const ts=n===2&&k?'10:42:19':'10:4'+(n+1)+':03'
      t(861,y,ts,ts,17,ink,0,mono)
    }
    end()
  }
  begin('empty','无字负例','只有几何形状。离线不得上传或编造译文。检查无字时的自动回退策略。',1)
  for(let i=0;i<6;i++)rect(80+i*150,130+i%3*50,98,350-i%3*50,'#7fbcb5',true)
  end()
  return all
})
for(const item of cases){
  for(const key of ['png','mask']){
    writeFileSync('assets/'+item.id+(key==='mask'?'-mask':'')+'.png',Buffer.from(item[key].split(',')[1],'base64'))
    delete item[key]
  }
  console.log(item.id,item.labels.length)
}
writeFileSync('assets/truth.json',JSON.stringify(cases,null,1)+'\n')
} finally {await browser.close()}
