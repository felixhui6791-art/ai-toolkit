// Isolated UI fixtures; no native actions or user files are accessed by the page.
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const root = path.join(__dirname, '..');
function bootstrap() {
  const params = new URLSearchParams(location.search);
  const MiB = 1024 ** 2;
  const processes = [
    {pid:41,ppid:1,name:'Editor',path:'/Applications/Editor.app/Contents/MacOS/Editor',app:'/Applications/Editor.app',main:true,bytes:400*MiB,cpu:1.2,memoryClass:'apps'},
    {pid:42,ppid:41,name:'Renderer Helper',path:'/Applications/Editor.app/Contents/Helpers/Renderer',app:'/Applications/Editor.app',bytes:250*MiB,cpu:2.1,memoryClass:'apps',ownerSource:'bundle'},
    {pid:43,ppid:41,name:'node',path:'/opt/homebrew/bin/node',app:'/Applications/Editor.app',bytes:150*MiB,cpu:0.3,memoryClass:'apps',ownerSource:'parent'},
    {pid:44,ppid:41,name:'IndexAgent',path:'/Applications/Editor.app/Contents/XPCServices/Index.xpc/Contents/MacOS/Index',app:'/Applications/Editor.app',bytes:50*MiB,cpu:0,memoryClass:'apps'},
    {pid:51,ppid:1,name:'Finder',path:'/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder',app:'/System/Library/CoreServices/Finder.app',main:true,bytes:200*MiB,cpu:0,memoryClass:'apps'},
    {pid:61,ppid:1,name:'model-service',path:'/opt/homebrew/bin/model-service',bytes:2500*MiB,cpu:2,memoryClass:'background'},
    {pid:71,ppid:1,name:'WindowServer',path:'/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer',bytes:900*MiB,cpu:1,memoryClass:'system'},
    {pid:72,ppid:1,name:'protected-service',path:'/usr/libexec/protected-service',bytes:null,cpu:0,memoryClass:'system'},
  ].map(row=>({...row,id:'process:'+row.pid,readOnly:true,movable:false}));
  const rows = [
    {id:'app1',name:'示例编辑器',path:'/Applications/Editor.app',movable:true,memoryClass:'apps',bytes:400*MiB,groupBytes:850*MiB,cpu:1.2,groupCPU:3.6,mainCount:1,processCount:4,processes:processes.slice(0,4),quitReason:'可请求正常退出，应用仍可提示保存'},
    {id:'app2',name:'Finder',path:'/System/Library/CoreServices/Finder.app',movable:false,memoryClass:'apps',bytes:200*MiB,groupBytes:200*MiB,cpu:0,groupCPU:0,mainCount:1,processCount:1,processes:[processes[4]],quitReason:'受保护应用'},
  ];
  const memory={total:48*1024**3,used:30*1024**3,available:18*1024**3,cached:8*1024**3,app:20*1024**3,wired:5*1024**3,compressed:5*1024**3,swap:0};
  const locationInfo={root:'/',rootLabel:'Macintosh HD',mount:'/',volumes:[{path:'/',label:'Macintosh HD'}]};
  let mode=params.get('mode')||'memory';
  const startupRows=[
    {name:'登录时打开',appName:'Clash Verge',app:'/Applications/Clash Verge.app',kind:'login',category:'用户级',location:'登录项',enabled:true,editable:true},
    {name:'io.github.clash-verge-rev.service',appName:'Clash Verge',app:'/Applications/Clash Verge.app',kind:'daemon',category:'系统级',location:'/Library/LaunchDaemons',enabled:true,editable:true},
    {name:'登录时打开',appName:'Hammerspoon',app:'/Applications/Hammerspoon.app',kind:'login',category:'用户级',location:'登录项',enabled:true,editable:false,reason:'嗷嗷小盒依赖 Hammerspoon 开机运行'},
    {name:'闪电说',appName:'闪电说',kind:'agent',category:'用户级',location:'~/Library/LaunchAgents',enabled:false,editable:true,path:'/Users/example/Library/LaunchAgents/闪电说.plist'},
    {name:'com.youqu.todesk.client.startup',appName:'ToDesk',app:'/Applications/ToDesk.app',kind:'agent',category:'用户级',location:'/Library/LaunchAgents',enabled:true,editable:true},
    {name:'com.youqu.todesk.desktop',appName:'ToDesk',app:'/Applications/ToDesk.app',kind:'agent',category:'用户级',location:'/Library/LaunchAgents',enabled:false,editable:true},
    {name:'com.youqu.todesk.service',appName:'ToDesk',app:'/Applications/ToDesk.app',kind:'daemon',category:'系统级',location:'/Library/LaunchDaemons',enabled:true,editable:true},
    {name:'ChatGPTHelper',appName:'ChatGPT',app:'/Applications/ChatGPT.app',kind:'btm',category:'用户级',location:'应用内置',enabled:true,editable:false,reason:'由应用自身注册，请在系统设置中更改',path:'/Applications/ChatGPT.app/Contents/Library/LaunchAgents/com.openai.chat-helper.plist'},
  ].map((row,index)=>({id:String(index+1),path:row.path||(row.app||'')+'/'+row.name+'.plist',...row}));
  window.fixtureMessages=[];
  function context() {
    receive({event:'context',data:{mode,trash:true,scope:['large','duplicates'].includes(mode)?'/Users/example/Documents':null,diskLocation:locationInfo}});
    if(mode==='memory'||params.get('stage')==='ready')receive({event:'results',data:{revision:1,loginError:params.get('loginError')?{message:params.get('loginError'),settings:true}:null,rows:mode==='memory'?rows:mode==='startup'?startupRows:[],processes:mode==='memory'?processes:[],memory,count:0,bytes:0}});
  }
  window.webkit={messageHandlers:{aiToolkitMac:{postMessage(message){
    window.fixtureMessages.push(message);
    if(message.action==='tab'){mode=message.mode;context();}
    if(message.action==='scan'){
      receive({event:'scanning',data:{}});
      receive({event:mode==='disk'?'diskProgress':'scanProgress',data:{seen:2350,directory:'/Users/example/Documents',denied:0}});
    }
    if(message.action==='cancelScan')receive({event:'cancelled',data:{}});
    if(message.action==='appearance')receive({event:'appearance',data:{theme:message.theme}});
  }}}};
  context();
  if(params.get('expand'))document.querySelectorAll('.startup-app').forEach(row=>row.click());
  if(params.get('theme'))receive({event:'appearance',data:{theme:params.get('theme')}});
}
const server = http.createServer((request,response)=>{
  if(new URL(request.url,'http://localhost').pathname!=='/'){response.writeHead(404);response.end();return;}
  let html=fs.readFileSync(path.join(root,'ui/mac_manager.html'),'utf8');
  const icon=fs.readFileSync(path.join(root,'assets/menu-icon.png')).toString('base64');
  html=html.replaceAll('<!-- product-icon -->',`<img class="product-icon" alt="" src="data:image/png;base64,${icon}">`);
  html=html.replace('</body>',`<script>(${bootstrap.toString()})()</script></body>`);
  response.writeHead(200,{'Content-Type':'text/html; charset=utf-8','Cache-Control':'no-store'});response.end(html);
});
server.listen(0,'127.0.0.1',()=>console.log(`Mac Manager fixture: http://127.0.0.1:${server.address().port}`));
