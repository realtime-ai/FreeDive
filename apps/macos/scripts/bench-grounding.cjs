// Dry by default. Requires Playwright, Chrome and (only for --live) DEEPSEEK_API_KEY.
// Static local test sites. No external navigation, no real transactions.
const {chromium}=require('playwright'), fs=require('node:fs'), assert=require('node:assert/strict');
const live=process.argv.includes('--live'), dir='output/playwright/abc';
fs.mkdirSync(dir,{recursive:true});
const log=dir+'/results.jsonl';
if(live){assert(process.env.DEEPSEEK_API_KEY);fs.writeFileSync(log,'',{flag:'wx'})}
const css=`<meta charset=utf-8><style>
*{box-sizing:border-box}body{margin:0;background:#f4f6fa;color:#1c3246;font:28px Arial,"PingFang SC",sans-serif}
header,nav,section,article{display:flex;align-items:center;gap:56px}header{background:#17344b;padding:32px 80px;color:white;height:120px}
header b{font-size:38px;margin-right:92px}header button{color:white}button,a{cursor:pointer;border:0;background:none;color:#075bc1;font:inherit;padding:5px 8px;border-radius:6px}
main{margin:58px auto;width:2160px}h1{font-size:44px;margin:0 0 32px}
article{background:white;border-bottom:2px solid #e2e7ee;height:112px;padding:0 45px}
article span{width:270px}article b{width:510px}article em{flex:1;font-style:normal;color:#408472}
nav{background:#e6ecf3;padding:16px 38px;margin-bottom:18px}nav button:first-of-type{color:#fff;background:#1263b8}
aside{float:right;background:#fff;padding:36px;width:680px;line-height:2.4}
section{display:block;background:white;margin-bottom:14px;width:1400px;padding:24px 44px;line-height:1.55}
small{color:#697c89;font-size:23px}a{font-size:34px;display:inline-block}
footer{display:flex;justify-content:flex-end;gap:54px;margin-top:30px}
</style><header><b>澄海工作台</b><button>首页</button><button>知识库</button><button>采购</button><button>项目</button><div style="flex:1"></div><button>设置</button><button>帮助</button></header><main>`;
const btn=t=>'<button>'+t+'</button>';
const nav=items=>'<nav>'+items.map(btn).join('')+'</nav>';
const sites=[
 css+'<h1>搜索结果　“显示器”</h1>'+nav(['全部','文档','产品','问答'])+'<aside><b>大家还在搜</b><br>'+['外接屏闪烁','色彩校准','雷雳扩展坞','显示器支架'].map(btn).join('<br>')+'</aside>'+
 ['显示器选购指南','外接显示器的连接方法','显示器色彩校准手册','双显示器排列与缩放','显示器维修服务'].map((t,i)=>`<section><small>知识库　/　技术支持　/　文档 0${i+1}</small><br><a href="#doc">${t}</a><br>了解${t}，查看图文步骤以及常见问题。</section>`).join(''),
 css+'<h1>采购订单</h1>'+nav(['全部订单','待审核','运输中','已签收'])+
 ['机械键盘','无线鼠标','防窥膜','扩展坞','绘图板','移动硬盘','显示器','网线'].map((t,i)=>`<article><span>PO-804${i}</span><b>${t}</b><span>12月${12+i}日</span><em>${i%2?'运输中':'已签收'}</em>${btn('详情')+btn('物流')+btn('发票')}</article>`).join('')+
 '<footer>'+['上一页','1','2','3','下一页'].map(btn).join('')+'</footer>',
 css+'<h1>项目管理</h1>'+nav(['我的项目','团队项目','已归档','新建项目'])+
 ['北斗','天枢','海风','云帆','极光','星河','远山','青禾','灯塔'].map((t,i)=>`<article><b>${t}计划</b><span>研发小组 ${i+1}</span><em>进行中</em>${btn('成员')+btn('进度')+btn('⋯')}</article>`).join('')
];
const tasks=[
 [0,'点击搜索结果“双显示器排列与缩放”','双显示器排列与缩放',''],
 [0,'点击右侧大家还在搜中的“雷雳扩展坞”','雷雳扩展坞',''],
 [1,'点击 PO-8045 这一行的“物流”','物流','PO-8045'],
 [1,'点击底部分页的“下一页”','下一页',''],
 [2,'点击“海风计划”所在行最右侧的三个点按钮','⋯','海风计划'],
 [2,'点击“青禾计划”这一行的“成员”','成员','青禾计划']
];
const orders=['ABC','BCA','CAB','CBA','BAC','ACB'];
async function prepare(page,mode){
 const start=performance.now();
 const png=await page.screenshot({type:'png',animations:'disabled'});
 const capture=performance.now();
 const result=await page.evaluate(async ({url,mode})=>{
   const im=new Image(); im.src=url; await im.decode();
   const canvas=document.createElement('canvas');canvas.width=960;canvas.height=540;
   const ctx=canvas.getContext('2d');ctx.imageSmoothingQuality='high';ctx.drawImage(im,0,0,960,540);
   const t=performance.now(),choices=[];
   if(mode==='C'){
     for(const el of document.querySelectorAll('button,a')){
       const {x,y,width:w,height:h}=el.getBoundingClientRect();
       if(document.elementFromPoint(x+w/2,y+h/2)?.closest('button,a')!==el)continue;
       const n=choices.push([x+w/2,y+h/2]);
       const left=Math.max(0,Math.round(x*.375)-19),top=Math.round((y+h/2)*.375)-8;
       ctx.fillStyle='#bc1645';ctx.fillRect(left,top,18,16);ctx.fillStyle='white';ctx.textAlign='center';ctx.font='bold 12px Arial';ctx.fillText(n,left+9,top+12);
     }
   }
   const mark=performance.now()-t;
   return {choices,mark,image:canvas.toDataURL('image/jpeg',.60)};
 },{url:'data:image/png;base64,'+png.toString('base64'),mode});
 return {...result,capture:capture-start,prep:performance.now()-capture};
}
async function infer(goal,mode,image){
 const numbered=mode==='C',limits=mode==='A'?[1000,1000]:[959,539];
 const fields=numbered?{element_id:{type:'integer',minimum:1}}:Object.fromEntries(['x','y'].map((k,i)=>[k,{type:'integer',minimum:0,maximum:limits[i]}]));
 const hint={A:'用整张图归一化坐标，左上(0,0)，右下(1000,1000)，x 向右 y 向下。',B:'用原图像素坐标，左上(0,0)，右下(959,539)，x 向右 y 向下。',C:'用目标控件紧邻左侧的红底白字编号 element_id。'}[mode];
 const payload={model:'deepseek-flash',stream:false,thinking:{type:'disabled'},temperature:0,max_tokens:120,
 messages:[{role:'system',content:'你是桌面定位助手。截图大小 960×540。只调用一次 click 工具选择目标中心。'+hint},
 {role:'user',content:[{type:'text',text:goal},{type:'image_url',image_url:{url:image,detail:'low'}}]}],
 tools:[{type:'function',function:{name:'click',parameters:{type:'object',properties:fields,required:Object.keys(fields),additionalProperties:false}}}],tool_choice:{type:'function',function:{name:'click'}}};
 const start=performance.now();
 const response=await fetch('https://api.deepseek.com/chat/completions',{method:'POST',headers:{Authorization:'Bearer '+process.env.DEEPSEEK_API_KEY,'Content-Type':'application/json'},body:JSON.stringify(payload),signal:AbortSignal.timeout(30000)});
 if(!response.ok)throw Error('HTTP '+response.status);
 const r=await response.json();
 const api=performance.now()-start;
 let args={};try{args=JSON.parse(r.choices[0].message.tool_calls[0].function.arguments)}catch{}
 return {args,api,model:r.model,input:r.usage?.prompt_tokens,output:r.usage?.completion_tokens};
}
(async()=>{
 const browser=await chromium.launch({channel:'chrome',headless:true});
 try{
 const page=await browser.newPage({viewport:{width:2560,height:1440},deviceScaleFactor:1,offline:true});
 for(const [i,[site,goal,text,row]] of tasks.entries()){
   await page.setContent(sites[site]+'</main>');
   const boxes=await page.evaluate(()=>{
     window.clicked=null;
     document.onclick=e=>{e.preventDefault();window.clicked=e.target.closest('button,a')?.id||'blank'};
     return Array.from(document.querySelectorAll('button,a'),(el,i)=>{
       el.id='c'+i;const {x,y,width:w,height:h}=el.getBoundingClientRect();
       return {id:el.id,text:el.innerText,row:el.closest('article')?.innerText||'',x:x+w/2,y:y+h/2,w,h};
     });
   });
   const expected=boxes.filter(b=>b.text===text&&b.row.includes(row));assert.equal(expected.length,1);
   const target=expected[0];assert(target.y<1440);
   for(const mode of orders[i]){
     await page.mouse.move(1,1);await page.evaluate(()=>window.clicked=null);
     const t=performance.now(),{image,choices,capture,prep,mark}=await prepare(page,mode);
     if(!live){fs.writeFileSync(dir+'/'+site+(mode==='C'?'marked':'plain')+'.jpg',Buffer.from(image.split(',')[1],'base64'));console.log(i,mode,target.id,choices.length);continue}
     const r=await infer(goal,mode,image);
     const {element_id,x,y}=r.args;
     const pt=mode==='C'?(Number.isInteger(element_id)&&choices[element_id-1]):[x,y].every(Number.isInteger)&&x>=0&&y>=0&&x<=(mode==='A'?1000:959)&&y<=(mode==='A'?1000:539)?[x*2560/(mode==='A'?1000:960),y*1440/(mode==='A'?1000:540)]:null;
     if(pt)await page.mouse.click(...pt);
     const actual=await page.evaluate(()=>window.clicked);
     const total=performance.now()-t;
     const result={case:i+1,goal,mode,...r,total,capture,prep,mark,bytes:Buffer.byteLength(image.split(',')[1],'base64'),pt,target,actual,hit:actual===target.id,error:pt?Math.hypot(pt[0]-target.x,pt[1]-target.y):null};
     fs.appendFileSync(log,JSON.stringify(result)+'\n');console.log(i+1,mode,r.args,result.hit,Math.round(r.api),r.input,r.output);
   }
 }
 }finally{await browser.close()}
})().catch(e=>{console.error(e.message);process.exitCode=1});
