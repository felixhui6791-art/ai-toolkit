'use strict';
const fs = require('fs');
const path = require('path');
const net = require('net');
const crypto = require('crypto');

function inspect(api, roots) {
  const matches = uri => {
    if (!uri || uri.scheme !== 'file' || uri.authority) return false;
    let file = path.resolve(uri.fsPath);
    try { file = fs.realpathSync(file); } catch { /* A renamed file can still have an editor. */ }
    return roots.some(root => file === root || file.startsWith(root + '/'));
  };
  const ws = api.workspace;
  const dirty = [...ws.textDocuments, ...ws.notebookDocuments].filter(d => d.isDirty);
  const folders = ws.workspaceFolders || [];
  const workspaceOnDisk = matches(ws.workspaceFile) || folders.some(f => matches(f.uri));
  const targets = [], others = [];
  let dirtyTarget = dirty.some(d => matches(d.uri)), mixedDiff = false, dirtyTab = false;
  for (const group of api.window.tabGroups.all) for (const tab of group.tabs) {
    const input = tab.input || {};
    const uris = [input.uri, input.original, input.modified].filter(Boolean);
    if (tab.isDirty) dirtyTab = true;
    if (!uris.some(matches)) others.push(tab);
    else if (!uris.every(matches)) mixedDiff = true;
    else if (tab.isDirty || dirty.some(d => uris.some(u => u.fsPath === d.uri.fsPath))) dirtyTarget = true;
    else targets.push(tab);
  }
  const mixedWorkspace = folders.some(f => !matches(f.uri)) || !!(ws.workspaceFile && !matches(ws.workspaceFile));
  const terminals = [...api.window.terminals];
  let blocker;
  if (dirtyTarget) blocker = 'VS Code 有未保存的盘内文件，请保存后重试。';
  else if (mixedDiff) blocker = 'VS Code 的对比标签跨越两个磁盘，请先手动关闭该标签。';
  else if (workspaceOnDisk && (dirty.length || dirtyTab)) blocker = '此工作区有未保存的内容，请保存后重试。';
  else if (workspaceOnDisk && (api.tasks.taskExecutions.length || api.debug.activeDebugSession))
    blocker = '此工作区正在执行任务或调试，请先停止后重试。';
  return {workspaceOnDisk, mixedWorkspace, blocker, targets, others, terminals,
    location: JSON.stringify([ws.workspaceFile?.toString(), ...folders.map(f => f.uri.toString())])};
}

const grants = new WeakMap();
async function handle(api, { roots, phase, token }) {
  if (!Array.isArray(roots) || !roots.length ||
      !roots.every(p => typeof p === 'string' && /^\/Volumes\/[^/]+$/.test(p) && path.normalize(p) === p) ||
      !['check', 'close', 'approve', 'release', 'verify'].includes(phase)) throw Error('无效的推出请求');
  let s = inspect(api, roots);
  if (phase === 'check') return {protocol: 2, workspaceOnDisk: s.workspaceOnDisk, targetTabs: s.targets.length,
    otherTabs: s.others.length, terminals: s.terminals.length, blocker: s.blocker};
  if (phase === 'close' && s.targets.length) {
    if (!await api.window.tabGroups.close(s.targets, true)) throw Error('VS Code 未关闭所有目标标签，未弹出。');
    s = inspect(api, roots);
  }
  if (s.blocker) throw Error(s.blocker);
  if (phase === 'verify') {
    if (s.workspaceOnDisk) throw Error('VS Code 工作区还未关闭，请检查窗口提示。');
    if (s.targets.length) throw Error('VS Code 仍有盘内标签打开。');
    return;
  }
  if (!s.workspaceOnDisk) return;
  if (phase === 'close') return {workspacePending: true};
  if (phase === 'approve') {
    const details = [];
    if (s.others.length) details.push(`${s.others.length} 个其他标签会一起关闭`);
    if (s.terminals.length) details.push(`${s.terminals.length} 个终端可能关闭，正在运行的命令可能中断`);
    if (s.mixedWorkspace) details.push('工作区也包含其他位置');
    if (details.length) {
      const choice = '关闭此工作区';
      if (await api.window.showWarningMessage('推出磁盘前，关闭这个 VS Code 工作区？',
        {modal: true, detail: details.join('；') + '。取消会保留工作区，不推出磁盘。'}, choice) !== choice)
        throw Error('已保留 VS Code 工作区，未弹出。');
    }
    const grant = {token: crypto.randomUUID(), roots: JSON.stringify(roots), state: s, until: Date.now() + 15000};
    grants.set(api, grant);
    return {token: grant.token};
  }
  const grant = grants.get(api);
  grants.delete(api);
  if (!grant || grant.token !== token || grant.roots !== JSON.stringify(roots) || Date.now() > grant.until ||
      grant.state.location !== s.location || s.targets.length ||
      s.others.some(t => !grant.state.others.includes(t)) || s.terminals.some(t => !grant.state.terminals.includes(t)))
    throw Error('VS Code 工作区内容已变化，请重新确认。');
  // A close-folder command can unload this host. Flush its acknowledgment first.
  return {closingWorkspace: true, afterReply: () => api.commands.executeCommand('workbench.action.closeFolder')};
}

function activate(context) {
  if (process.platform !== 'darwin') return;
  const api = require('vscode');
  const folder = '/tmp/aoao-eject-' + process.getuid();
  fs.mkdirSync(folder, { recursive: true, mode: 0o700 });
  const info = fs.lstatSync(folder);
  if (!info.isDirectory() || info.uid !== process.getuid() || (info.mode & 0o077)) return;
  const endpoint = path.join(folder, crypto.randomUUID() + '.sock');
  const server = net.createServer(socket => {
    let buffer = '';
    socket.setTimeout(15000, () => socket.destroy());
    socket.on('error', () => socket.destroy());
    socket.setEncoding('utf8');
    socket.on('data', async chunk => {
      buffer += chunk;
      if (buffer.length > 32768) return socket.destroy();
      if (!buffer.includes('\n')) return;
      socket.pause();
      try {
        const request = JSON.parse(buffer);
        if (request.phase === 'approve') socket.setTimeout(90000);
        const result = await handle(api, request);
        socket.end(JSON.stringify({ ok: true, ...result }) + '\n', err => {
          if (!err && result?.afterReply) result.afterReply().then(undefined, err => console.error(err));
        });
      } catch (err) {
        socket.end(JSON.stringify({ error: err.message }) + '\n');
      }
    });
  });
  server.on('error', err => console.error('volume-eject:', err.message));
  server.listen(endpoint);
  context.subscriptions.push({ dispose: () => server.close() });
}

module.exports = { activate, handle };
