import {strict as assert} from 'node:assert';
import {pathToFileURL} from 'node:url';
const dir=pathToFileURL(process.argv[2]+'/node_modules/@mariozechner/').href;
const {Agent}=await import(dir+'pi-agent-core/dist/index.js');
const {AssistantMessageEventStream}=await import(dir+'pi-ai/dist/utils/event-stream.js');
const start=performance.now();
const log=(...a)=>console.log(Math.round(performance.now()-start),...a);
function actor(delay) {
 return new Agent({initialState:{tools:[]},streamFn: (model,ctx,options)=>{
  const stream=new AssistantMessageEventStream();
  const msg={role:'assistant',content:[],api:'stub',provider:'local',model:'fixture',stopReason:'stop',timestamp:Date.now(),usage:{input:0,output:0,cacheRead:0,cacheWrite:0,totalTokens:0,cost:{input:0,output:0,cacheRead:0,cacheWrite:0,total:0}}};
  stream.push({type:'start',partial:msg});
  const timer=setTimeout(()=>{
    msg.content=[{type:'text',text:'fixture'}];
    stream.push({type:'text_delta',contentIndex:0,partial:msg,delta:'fixture'});
    stream.push({type:'done',reason:'stop',message:msg});stream.end();
  },delay);
  options.signal.addEventListener('abort',()=>{
    clearTimeout(timer);msg.stopReason='aborted';stream.push({type:'error',reason:'aborted',error:msg});stream.end()
  },{once:true});
  return stream
 }})
}
const job=actor(600),front=actor(15);
const work=job.prompt('background');
await assert.rejects(job.prompt('follow up while busy'),/already processing/);log('busy prompt rejected');
let n=0;front.subscribe(e=>{if(e.type==='message_update'&&e.assistantMessageEvent.type==='text_delta')n++});
await front.prompt('status');await front.prompt('explain');
assert.equal(n,2);assert.equal(front.state.messages.length,4);assert(job.state.isStreaming);log('two foreground answers before background completed');
const fg=front.prompt('interrupt');await new Promise(r=>setTimeout(r,3));front.abort();await fg;
assert.equal(front.state.messages.at(-1).stopReason,'aborted');assert(job.state.isStreaming);log('foreground abort isolated');
await work;assert.equal(job.state.messages.at(-1).stopReason,'stop');log('background completed');
