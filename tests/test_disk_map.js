const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');

const page = fs.readFileSync(path.join(__dirname, '../ui/mac_manager.html'), 'utf8');
const start = page.indexOf('function diskTiles(');
const end = page.indexOf('function renderMap()', start);
const { diskTiles, tileLayout } = vm.runInNewContext(page.slice(start, end) + '\n({diskTiles, tileLayout})');

for (const [width, height] of [[600, 500], [340, 140], [90, 410]]) {
  const rows = Array.from({length: 50}, (_, i) => ({name: String(i), bytes: i === 0 ? 880 : i % 9}));
  const total = rows.reduce((sum, row) => sum + row.bytes, 0) + 20;
  const tiles = diskTiles(rows, total);
  assert(tiles.some(row => row.other));
  assert.equal(tiles.reduce((sum, row) => sum + row.bytes, 0), total);
  assert(tiles.length <= 29);
  const rects = tileLayout(tiles, width, height);
  for (const a of rects) {
    assert(a.x >= 0 && a.y >= 0 && a.w > 0 && a.h > 0);
    assert(a.x + a.w <= width + 1e-7 && a.y + a.h <= height + 1e-7);
    assert(Math.abs(a.w * a.h / (width * height) - a.row.bytes / total) < 1e-9);
    for (const b of rects) {
      if (a === b) continue;
      const overlapX = Math.min(a.x + a.w, b.x + b.w) - Math.max(a.x, b.x);
      const overlapY = Math.min(a.y + a.h, b.y + b.h) - Math.max(a.y, b.y);
      assert(overlapX < 1e-7 || overlapY < 1e-7);
    }
  }
}
assert.equal(diskTiles([{name: 'empty', bytes: 0}], 0).length, 0);
assert.equal(tileLayout([{name: 'one', bytes: 1}], 0, 10).length, 0);
console.log('PASS: proportional, bounded, non-overlapping disk rectangles at desktop and narrow sizes');
