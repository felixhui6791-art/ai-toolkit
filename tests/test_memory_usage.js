const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const page = fs.readFileSync(path.join(__dirname, '../ui/mac_manager.html'), 'utf8');
const start = page.indexOf('function memoryUsage(');
const end = page.indexOf('function memoryFilters()', start);
assert(start > 0 && end > start);
const memoryUsage = vm.runInNewContext(page.slice(start, end) + '\nmemoryUsage');
const GiB = 1024 ** 3;

assert.equal(memoryUsage({bytes: GiB}, null).memory, true);
assert.equal(memoryUsage({bytes: GiB - 1}, null).memory, false);
assert.equal(memoryUsage({bytes: 2 * GiB}, {total: 48 * GiB}).memory, false);
assert.equal(memoryUsage({bytes: Math.ceil(48 * GiB / 20)}, {total: 48 * GiB}).memory, true);
assert.equal(memoryUsage({bytes: Math.ceil(48 * GiB / 20) - 1}, {total: 48 * GiB}).memory, false);
assert.equal(memoryUsage({bytes: 512 * 1024 ** 2}, {total: 8 * GiB}).memory, false);
assert.equal(memoryUsage({cpu: 50}, null).cpu, true);
assert.equal(memoryUsage({cpu: 49.9}, null).cpu, false);
for (const value of [undefined, null, NaN, Infinity, -1]) {
  const usage = memoryUsage({bytes: value, cpu: value}, null);
  assert.equal(usage.memory, false);
  assert.equal(usage.cpu, false);
}
assert.equal(memoryUsage({}, null).threshold, GiB);
console.log('PASS: high usage uses explicit RAM and CPU thresholds, not a quit recommendation');
const context = {state:{memoryScope:'main'}};
vm.createContext(context);
vm.runInContext(page.slice(page.indexOf('function memoryRow('),start)+'\nthis.memoryRow=memoryRow',context);
const row = {bytes:256,cpu:1,groupBytes:4096,groupCPU:55,groupPartial:true};
assert.equal(context.memoryRow(row).bytes,256);
assert.equal(context.memoryRow(row).cpu,1);
context.state.memoryScope='group';
assert.equal(context.memoryRow(row).bytes,4096);
assert.equal(context.memoryRow(row).cpu,55);
assert.equal(context.memoryRow(row).approximate,true);
assert.equal(context.memoryRow({}).bytes,undefined);
console.log('PASS: main and helper process totals are distinct and never silently substituted');
const totalStart=page.indexOf('function memoryTotal(');
const totalEnd=page.indexOf('function renderMemoryListMeta(',totalStart);
const memoryTotal=vm.runInNewContext(page.slice(totalStart,totalEnd)+'\nmemoryTotal');
assert.equal(memoryTotal([{bytes:100},{bytes:200}]).bytes,300);
assert.equal(memoryTotal([{bytes:100},{bytes:200}]).incomplete,false);
assert.equal(memoryTotal([{bytes:100},{}]).bytes,100);
assert.equal(memoryTotal([{bytes:100},{}]).incomplete,true);
assert.equal(memoryTotal([{bytes:100,approximate:true}]).incomplete,true);
assert.equal(memoryTotal([{}]).bytes,null);
assert.equal(memoryTotal([{bytes:0}]).bytes,0);
assert.equal(memoryTotal([]).bytes,0);
assert.equal(memoryTotal([{bytes:-1},{bytes:Infinity}]).bytes,null);
console.log('PASS: list totals sum measured rows, label lower bounds, and do not infer missing system memory');
context.array=value=>Array.isArray(value)?value:[];
context.state.memoryScope='tree';
context.state.rows=[{id:'app1',name:'Editor',path:'/Applications/Editor.app',movable:true,groupBytes:300,
  processes:[{pid:10,name:'Main',main:true},{pid:11,name:'Worker',ownerSource:'parent',ppid:10}]},
  {id:'app2',name:'Finder',path:'/System/Library/Finder.app',memoryClass:'apps',movable:false,groupBytes:50,processes:[{pid:12}]}];
context.state.memoryProcesses=[{pid:10,readOnly:true},{pid:11,readOnly:true},{pid:12,readOnly:true},
  {pid:13,name:'model service',readOnly:true,memoryClass:'background',bytes:60},
  {pid:14,name:'system service',readOnly:true,memoryClass:'system',bytes:null}];
vm.runInContext('this.display=memoryDisplayRows;this.group=memoryGroup;this.matches=memoryMatches;this.role=memoryRole;',context);
const tree=context.display();
assert.equal(tree.length,4);
assert.deepEqual(Array.from(tree,context.group),['quitApps','readonlyApps','background','system']);
assert.equal(tree[0].bytes,300);
assert.equal(memoryTotal(tree).bytes,410);
assert.equal(memoryTotal(tree).incomplete,true);
assert.equal(context.matches(tree[0],'worker'),true);
assert.equal(context.matches(tree[0],'11'),true);
assert.equal(context.matches(tree[0],'unrelated'),false);
assert.equal(context.role({main:true}),'主进程');
assert.equal(context.role({path:'/Applications/A.app/Contents/XPCServices/B.xpc/Contents/MacOS/B'}),'XPC 服务');
assert.equal(context.role({ownerSource:'parent'}),'子进程');
context.state.memoryScope='processes';assert.equal(context.display().length,5);
console.log('PASS: classified overview retains all process groups once, separates quit capability, and searches child names/PIDs');
