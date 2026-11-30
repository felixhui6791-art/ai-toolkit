const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const page = fs.readFileSync(path.join(__dirname, '../ui/mac_manager.html'), 'utf8');
function source(start, end) {
  const first = page.indexOf(start), last = page.indexOf(end, first);
  assert(first > 0 && last > first);
  return page.slice(first, last);
}
const notices = [];
const context = {state:{selected:new Set(),trash:true},notice:message=>notices.push(message),
  renderJunk:()=>{},updateSelection:()=>{}};
vm.createContext(context);
vm.runInContext(source('function memoryTotal(', 'function renderMemoryListMeta(') +
  source('const junkGroups=', 'function setJunkFilter(') +
  source('function junkSelect(', 'function junkAmountLabel(') +
  '\nthis.junkAmount=junkAmount;this.junkGroup=junkGroup;this.junkSelect=junkSelect;', context);
assert.equal(context.junkGroup({junkGroup:'web'}), 'web');
assert.equal(context.junkGroup({}), 'apps');
assert.equal(context.junkAmount([{bytes:100},{bytes:200}]).bytes, 300);
assert.equal(context.junkAmount([{bytes:100,incomplete:true}]).incomplete, true);
assert.equal(context.junkAmount([{}]).bytes, null);
const rows = Array.from({length:5000}, (_, index)=>({id:String(index),movable:true,bytes:index}));
context.junkSelect([{id:'busy',movable:true,busy:true},{id:'protected',movable:false}],true);
assert.equal(context.state.selected.size,0);
context.state.trash=false;
context.junkSelect(rows,true);
assert.equal(context.state.selected.size,0);
context.state.trash=true;
context.junkSelect(rows,true);
assert.equal(context.state.selected.size,rows.length);
assert.equal(notices.length,0);
context.junkSelect(rows,false);
assert.equal(context.state.selected.size,0);
console.log('PASS: junk selection accepts all 5000 items, retains busy/protected locks, and preserves lower-bound totals');
