const assert = require('node:assert/strict');
const { test } = require('node:test');
const { handle } = require('../integrations/vscode-eject/extension');
const roots = ['/Volumes/USB', '/Volumes/Sibling'];
const uri = fsPath => ({ scheme: 'file', fsPath });
const tab = path => ({ input: { uri: uri(path) } });
function fixture() {
  const group = { tabs: [tab('/Volumes/USB/a'), tab('/Volumes/USB-old/a'), tab('/Volumes/Sibling/b')] };
  const api = { workspace: { textDocuments: [], notebookDocuments: [] },
    tasks: { taskExecutions: [] }, debug: {}, window: { terminals: [], tabGroups: {
      all: [group], close: async (targets, preserve) => {
        assert.equal(preserve, true);
        group.tabs = group.tabs.filter(t => !targets.includes(t));
        return true;
      } } } };
  return { group, api, run: (phase, token) => handle(api, { roots, phase, token }) };
}
test('only targeted file-backed editors across the reviewed volumes close', async () => {
  const { group, run } = fixture();
  group.tabs.push({ input: { uri: { scheme: 'vscode-remote', fsPath: '/Volumes/USB/a' } } });
  await run('check');
  assert.equal(group.tabs.length, 4);
  await run('close');
  await run('verify');
  assert.equal(group.tabs.length, 2);
  assert.equal(group.tabs[0].input.uri.fsPath, '/Volumes/USB-old/a');
});
test('dirty tabs and mixed diffs survive while clean target tabs close', async () => {
  const { group, api, run } = fixture();
  api.workspace.textDocuments.push({ isDirty: true, uri: group.tabs[0].input.uri });
  await assert.rejects(run('close'), /未保存/);
  assert.equal(group.tabs.length, 2);
  api.workspace.textDocuments = [];
  group.tabs.push({ input: { original: uri('/Volumes/USB/a'), modified: uri('/tmp/a') } });
  await assert.rejects(run('close'), /对比/);
  group.tabs.pop();
  group.tabs.push(tab('/Volumes/USB/retry'));
  api.window.tabGroups.close = async () => false;
  await assert.rejects(run('close'), /未关闭/);
  assert.equal(group.tabs.length, 2);
});
test('clean isolated folder releases only after acknowledgement and fresh approval', async () => {
  const { group, api, run } = fixture();
  group.tabs.splice(1);
  api.workspace.workspaceFolders = [{ uri: uri('/Volumes/USB/project') }];
  let calls = 0;
  api.commands = { executeCommand: async id => { assert.equal(id, 'workbench.action.closeFolder'); calls++; } };
  await run('check');
  assert.equal(calls, 0);
  assert.deepEqual(await run('close'), {workspacePending:true});
  await assert.rejects(run('release'), /重新确认/);
  const {token} = await run('approve');
  const result = await run('release', token);
  assert.equal(result.closingWorkspace, true);
  assert.equal(calls, 0);
  await result.afterReply();
  await assert.rejects(run('verify'), /还未关闭/);
  assert.equal(calls, 1);
});
test('mixed window: keep unrelated tabs and terminals unless the user explicitly approves', async () => {
  const {group, api, run} = fixture();
  api.workspace.workspaceFolders = [{uri: uri('/Volumes/USB/project')}];
  api.window.terminals = [{}];
  let yes = false;
  api.window.showWarningMessage = async (_, options, choice) => {
    assert.equal(options.modal, true);
    assert.match(options.detail, /1 个其他标签.*1 个终端/);
    return yes ? choice : undefined;
  };
  assert.equal((await run('check')).targetTabs, 2);
  await run('close');
  assert.deepEqual(group.tabs.map(t => t.input.uri.fsPath), ['/Volumes/USB-old/a']);
  await assert.rejects(run('approve'), /保留/);
  yes = true;
  const {token} = await run('approve');
  api.window.terminals.push({});
  await assert.rejects(run('release', token), /变化/);
});
test('a new unsaved document, task or debug session vetoes a previously approved release', async () => {
  const {group, api, run} = fixture();
  group.tabs.splice(1);
  api.workspace.workspaceFolders = [{uri: uri('/Volumes/USB/project')}];
  await run('close');
  const {token} = await run('approve');
  api.workspace.textDocuments.push({isDirty:true, uri:uri('/tmp/other')});
  await assert.rejects(run('release', token), /未保存/);
  api.workspace.textDocuments = [];
  api.tasks.taskExecutions.push({});
  await assert.rejects(run('release', token), /任务/);
  api.tasks.taskExecutions = [];
  api.debug.activeDebugSession = {};
  await assert.rejects(run('release', token), /调试/);
});
