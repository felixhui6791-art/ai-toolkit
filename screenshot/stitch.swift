import Cocoa

// ===== 长截图拼接引擎（纹理特征匹配，像素级渲染）=====
//   stitch <帧目录> <输出png>
//   stitch --selftest

let N_COLS = 256   // 每行取这么多列做指纹；够密才能抓到文字笔画、区分相似的文字行，避免“按行错锁”
let MIN_OVERLAP = 200      // 相邻帧至少重叠这么多像素行
var gExpectedScroll = 0    // 命令滚动量(像素)；把匹配范围限制在期望值附近，避免在重复图案上锁错

// 只保留指纹和路径；整帧图片在最后拼图时才临时读入，避免几十上百帧同时占着内存。
struct Frame { let path: String; let sig: [[Float]]; let w: Int; let h: Int }
func frameImage(_ path: String) -> CGImage? {
    NSImage(contentsOfFile: path)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
}

// 把 RGBA 像素缓冲压成每行 N 个采样点的【亮度+梯度】混合指纹
// 亮度：抓行的明暗(随机纹理类有效)；梯度：抓字的边缘形状(文字行更易区分)
// 两者拼起来作为 2*N_COLS 长的向量，文字和图都能稳定匹配
func buildSig(_ buf: [UInt8], _ w: Int, _ h: Int) -> [[Float]] {
    let bpr = w * 4
    // 先把整张图按"亮度灰度"压成单通道(用临时数组)
    var L = [Double](repeating: 0, count: w * h)
    for y in 0..<h {
        let row = y * bpr
        for x in 0..<w {
            let o = row + x * 4
            L[y * w + x] = 0.299 * Double(buf[o]) + 0.587 * Double(buf[o + 1]) + 0.114 * Double(buf[o + 2])
        }
    }
    let cols = (0..<N_COLS).map { min(w - 2, max(2, Int((Double($0) + 0.5) / Double(N_COLS) * Double(w)))) }
    let lumaOnly = ProcessInfo.processInfo.environment["STITCH_LUMA"] != nil   // 可对比：纯亮度 vs 混合
    let dim = lumaOnly ? N_COLS : N_COLS * 2
    // 指纹用单精度保存（占内存减半，超长截图不再吃光内存）；计算距离时仍按双精度累加。
    var sig = [[Float]](repeating: [Float](repeating: 0, count: dim), count: h)
    for y in 0..<h {
        for (ci, x) in cols.enumerated() {
            sig[y][ci] = Float(L[y * w + x])                                   // 亮度部分
            if !lumaOnly && y > 0 && y < h - 1 {
                let dx = abs(L[y * w + x + 1] - L[y * w + x - 1])
                let dy = abs(L[(y + 1) * w + x] - L[(y - 1) * w + x])
                sig[y][N_COLS + ci] = Float((dx + dy) * 2.5)                   // 梯度部分(放大权重)
            }
        }
    }
    return sig
}

// 解码成 RGBA 像素缓冲(探针用，不需要保留 CGImage)
func decodeRGBA(_ path: String) -> (px: [UInt8], w: Int, h: Int)? {
    guard let img = NSImage(contentsOfFile: path),
          let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let w = cg.width, h = cg.height, bpr = w * 4
    var buf = [UInt8](repeating: 0, count: bpr * h)
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    return (buf, w, h)
}

func loadFrame(_ path: String) -> Frame? {
  return autoreleasepool { () -> Frame? in
    guard let img = NSImage(contentsOfFile: path),
          let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let w = cg.width, h = cg.height, bpr = w * 4
    var buf = [UInt8](repeating: 0, count: bpr * h)
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    return Frame(path: path, sig: buildSig(buf, w, h), w: w, h: h)
  }
}

func rowDist(_ a: [Float], _ b: [Float]) -> Double {
    var d = 0.0; let n = a.count; for k in 0..<n { d += Double(abs(a[k] - b[k])) }; return d
}

func rowDistLuma(_ a: [Float], _ b: [Float]) -> Double {
    let n = min(N_COLS, min(a.count, b.count))
    var d = 0.0
    for k in 0..<n { d += Double(abs(a[k] - b[k])) }
    return d / Double(max(1, n))
}

// 固定不动的行(头/尾/侧栏)标记，不参与匹配
// 阈值按指纹长度比例：原 N_COLS=256 阈值 20 → 现 2*N_COLS=512+梯度2.5x权重 → 阈值 60
func staticRows(_ prev: [[Float]], _ cur: [[Float]], _ h: Int) -> [Bool] {
    var stat = [Bool](repeating: false, count: h)
    let thr = (prev.first?.count ?? N_COLS) >= N_COLS * 2 ? 60.0 : 20.0   // 自适应:混合指纹用60,纯亮度用20
    for r in 0..<h { stat[r] = rowDist(cur[r], prev[r]) < thr }
    return stat
}

// 在偏移 s 处的匹配代价(越小越吻合)。只比较固定的 K 行(cur 顶部 K 行 ↔ prev 第 s..s+K 行)，
// 这样不同偏移用“同等行数”比较，消除“偏移越大重叠越少→平均代价碰巧偏低”的系统性偏向。
func scrollCost(_ prev: [[Float]], _ cur: [[Float]], _ stat: [Bool], _ h: Int, _ s: Int, _ K: Int) -> Double {
    if s < 1 || s + K > h { return Double.greatestFiniteMagnitude }
    var cost = 0.0, cnt = 0, r = 0
    while r < K {
        if !stat[r] && !stat[r + s] { cost += rowDist(cur[r], prev[r + s]); cnt += 1 }
        r += 3
    }
    return cnt > max(20, K / 15) ? cost / Double(cnt) : Double.greatestFiniteMagnitude
}

func fullScrollCost(_ prev: [[Float]], _ cur: [[Float]], _ stat: [Bool], _ h: Int, _ s: Int, rowStep: Int = 4) -> Double {
    if s < 0 || s >= h - 8 { return Double.greatestFiniteMagnitude }
    let K = h - s
    var cost = 0.0, weightSum = 0.0, cnt = 0
    // Exclude stationary edge bands, not individual unchanged rows: dropping those
    // rows can hide a sparse paragraph's unmatched edges and accept a wrong shift.
    let top = stat.firstIndex(of: false) ?? h
    let bottom = stat.lastIndex(of: false) ?? -1
    var r = max(8, top)
    while r < min(K - 8, bottom - s + 1) {
        let energy = (gradientEnergy(cur[r]) + gradientEnergy(prev[r + s])) * 0.5
        if energy > 0.8 {
            let weight = min(8.0, 1.0 + energy / 10.0)
            cost += rowDistLuma(cur[r], prev[r + s]) * weight
            weightSum += weight
            cnt += 1
        }
        r += rowStep
    }
    return cnt >= (s == 0 ? 1 : 3) && weightSum > 0 ? cost / weightSum : Double.greatestFiniteMagnitude
}

func findScrollFull(_ prev: [[Float]], _ cur: [[Float]], _ stat: [Bool], _ h: Int, _ minS: Int, _ maxS: Int) -> (Int, Double) {
    let lim = min(maxS, h - MIN_OVERLAP)
    let features = (0..<h).reduce(0) { count, row in
        count + (!stat[row] && max(gradientEnergy(prev[row]), gradientEnergy(cur[row])) > 0.8 ? 1 : 0)
    }
    let sampleStep = features < 96 ? 1 : 4
    var bestS = -1, bestCost = Double.greatestFiniteMagnitude
    var s = max(4, minS)
    while s <= lim {
        let c = fullScrollCost(prev, cur, stat, h, s, rowStep: sampleStep)
        if c < bestCost { bestCost = c; bestS = s }
        s += 1
    }
    if bestS > 0 {
        let lo = max(max(4, minS), bestS - 3), hi = min(lim, bestS + 3)
        bestCost = Double.greatestFiniteMagnitude
        for candidate in lo...hi {
            let cost = fullScrollCost(prev, cur, stat, h, candidate, rowStep: 1)
            if cost < bestCost { bestS = candidate; bestCost = cost }
        }
    }
    return (bestS > 0 ? bestS : 0, bestCost)
}

// 在 [minS,maxS] 内找最吻合的滚动量，返回(滚动量, 代价)。K=最大偏移处的重叠行数(全程统一)
func findScroll(_ prev: [[Float]], _ cur: [[Float]], _ stat: [Bool], _ h: Int, _ minS: Int, _ maxS: Int) -> (Int, Double) {
    let lim = min(maxS, h - MIN_OVERLAP)
    let K = max(MIN_OVERLAP, h - lim)
    var bestS = -1, bestCost = Double.greatestFiniteMagnitude
    var s = max(4, minS)
    while s <= lim {
        let c = scrollCost(prev, cur, stat, h, s, K)
        if c < bestCost { bestCost = c; bestS = s }
        s += 1
    }
    return (bestS > 0 ? bestS : 0, bestCost)
}

func gradientEnergy(_ row: [Float]) -> Double {
    if row.count >= N_COLS * 2 {
        var s = 0.0
        for v in row[N_COLS..<row.count] { s += Double(v) }
        return s / Double(row.count - N_COLS)
    }
    var s = 0.0
    for i in 1..<row.count { s += Double(abs(row[i] - row[i - 1])) }
    return s / Double(max(1, row.count - 1))
}

func chooseSeam(prev: Frame, cur: Frame, delta: Int, previousSeam: Int?) -> Int {
    let h = prev.h
    let overlap = h - delta
    if delta <= 0 || overlap <= 12 { return 0 }
    let guardRows = min(48, max(12, overlap / 12))
    var lo = guardRows
    let hi = max(lo, overlap - guardRows - 1)
    let minSegment = max(12, min(90, delta / 2))
    if let p = previousSeam { lo = max(lo, p - delta + minSegment) }
    if lo > hi { return max(0, min(overlap - 1, previousSeam ?? overlap / 2)) }

    let preferred = max(lo, min(hi, previousSeam ?? Int(Double(overlap) * 0.78)))
    var best = preferred
    var bestScore = Double.greatestFiniteMagnitude
    for c in lo...hi {
        var direct = 0.0, quiet = 0.0
        var cnt = 0
        for r in -4...4 {
            let pr = delta + c + r
            let cr = c + r
            if pr >= 0 && pr < h && cr >= 0 && cr < h {
                direct += rowDist(prev.sig[pr], cur.sig[cr])
                quiet += gradientEnergy(prev.sig[pr]) + gradientEnergy(cur.sig[cr])
                cnt += 1
            }
        }
        if cnt == 0 { continue }
        direct /= Double(cnt)
        quiet /= Double(cnt * 2)
        let movePenalty = Double(abs(c - preferred)) * 1.15
        let score = direct + quiet * 12.0 + movePenalty
        if score < bestScore {
            bestScore = score
            best = c
        }
    }
    return best
}

func loadDeltaPriors(framePath: String, count: Int) -> [Int]? {
    let dir = URL(fileURLWithPath: framePath).deletingLastPathComponent()
    let path = dir.appendingPathComponent("deltas.txt").path
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
    let values = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == " " || $0 == "\t" }).compactMap { Int($0) }
    return values.count >= count ? Array(values.prefix(count)) : nil
}

func estimateShiftSigs(_ aSig: [[Float]], _ bSig: [[Float]], _ h: Int, _ expected: Int) -> Int {
    let stat = staticRows(aSig, bSig, h)
    let maxS = h - MIN_OVERLAP
    if maxS <= 8 { return 0 }
    // 全范围永远搜：预期值只用来在"周期性内容"歧义时优先取靠近预期的解，
    // 绝不能把真值挡在窗外(之前窗口上限=预期+25%，实际滚动是预期的2.3倍 → 测量全错 → 长图折叠丢内容)
    let (fs, fc) = findScrollFull(aSig, bSig, stat, h, 4, maxS)
    if expected > 0 {
        let hi = min(maxS, max(Int(Double(expected) * 2.2), expected + 200))
        let (ws, wc) = findScrollFull(aSig, bSig, stat, h, 4, hi)
        if fs > 0 && fc < wc * 0.5 { return fs }   // 窗外有明显更好的匹配 → 预期值不可信
        return ws
    }
    return fs
}

func estimateShift(_ aPath: String, _ bPath: String, _ expected: Int) -> Int {
    guard let a = loadFrame(aPath), let b = loadFrame(bPath), a.w == b.w, a.h == b.h else { return 0 }
    return estimateShiftSigs(a.sig, b.sig, a.h, expected)
}

// 区分可靠位移、静止和不确定匹配；不能以整屏变化比例判断稀疏正文是否滚动。
func probe(_ aPath: String, _ bPath: String, _ expected: Int) {
    guard let A = decodeRGBA(aPath), let B = decodeRGBA(bPath), A.w == B.w, A.h == B.h else {
        fputs("Cannot read matching capture frames\n", stderr); exit(1)
    }
    let n = A.w * A.h
    var changed = 0, cnt = 0
    var idx = 0
    while idx < n {
        let o = idx * 4
        let d = abs(Int(A.px[o]) - Int(B.px[o])) + abs(Int(A.px[o + 1]) - Int(B.px[o + 1]))
              + abs(Int(A.px[o + 2]) - Int(B.px[o + 2]))
        if d > 36 { changed += 1 }
        idx += 2; cnt += 1
    }
    let diff = Int(Double(changed) * 1000.0 / Double(max(cnt, 1)))
    if changed == 0 { print("DIFF \(diff) SHIFT 0 STATE still"); return }
    let aSig = buildSig(A.px, A.w, A.h)
    let bSig = buildSig(B.px, B.w, B.h)
    let stat = staticRows(aSig, bSig, A.h)
    let shift = estimateShiftSigs(aSig, bSig, A.h, expected)
    let baseline = fullScrollCost(aSig, bSig, stat, A.h, 0, rowStep: 1)
    let aligned = fullScrollCost(aSig, bSig, stat, A.h, shift, rowStep: 1)
    // Sparse text needs little pixel coverage, but must match at both displaced positions.
    // A blinking caret at the bottom must not look like another repeated table row.
    var evidence = 0
    if shift >= 4 && baseline < Double.greatestFiniteMagnitude && baseline > 0.15
        && aligned <= max(2, baseline * 0.55) {
        for r in 8..<(A.h - shift - 8) {
            if !stat[r] && !stat[r + shift] && gradientEnergy(bSig[r]) > 0.8
                && gradientEnergy(aSig[r + shift]) > 0.8 {
                let match = rowDistLuma(bSig[r], aSig[r + shift])
                let stationary = rowDistLuma(bSig[r], aSig[r])
                if match < max(2, min(8, baseline * 0.5)) && stationary > max(0.25, match * 2) {
                    evidence += 1
                }
            }
        }
    }
    let moved = evidence >= 3
    if ProcessInfo.processInfo.environment["STITCH_DEBUG"] != nil {
        fputs("motion shift=\(shift) baseline=\(baseline) aligned=\(aligned) evidence=\(evidence)\n", stderr)
    }
    print("DIFF \(diff) SHIFT \(moved ? shift : 0) STATE \(moved ? "moved" : "uncertain")")
}

// 找“真正在滚动的正文栏”的左右边界：对比相邻两帧，固定不动的贴边浮窗/侧栏(整列几乎不变)被排除
func scrollingBand(_ a: CGImage, _ b: CGImage) -> (Int, Int) {
    let w = a.width, h = a.height, bpr = w * 4
    func px(_ c: CGImage) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: bpr * h)
        let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(c, in: CGRect(x: 0, y: 0, width: w, height: h)); return buf
    }
    let pa = px(a), pb = px(b)
    var act = [Double](repeating: 0, count: w)
    for x in 0..<w {
        var diff = 0, n = 0, y = 80
        while y < h - 80 {
            let o = y * bpr + x * 4
            let d = abs(Int(pa[o]) - Int(pb[o])) + abs(Int(pa[o + 1]) - Int(pb[o + 1])) + abs(Int(pa[o + 2]) - Int(pb[o + 2]))
            if d > 40 { diff += 1 }
            n += 1; y += 4
        }
        act[x] = Double(diff) / Double(max(n, 1))
    }
    let thr = 0.08
    var L = 0, R = w - 1
    while L < w && act[L] < thr { L += 1 }
    while R > L && act[R] < thr { R -= 1 }
    if R - L < w / 4 { return (0, w - 1) }      // 检测异常/整页都在滚 → 不裁
    return (max(0, L - 16), min(w - 1, R + 16))
}

func stitchToPNG(_ paths: [String], _ outPath: String) -> Int {
    var frames: [Frame] = []
    for p in paths {
        guard let f = loadFrame(p) else { return 0 }
        if let first = frames.first, first.w != f.w || first.h != f.h { return 0 }
        frames.append(f)
    }
    guard let first = frames.first else { return 0 }
    let w = first.w, h = first.h
    let expected = gExpectedScroll > 0 ? max(8, min(h - MIN_OVERLAP, gExpectedScroll)) : 0
    var stats: [[Bool]] = []
    for i in 1..<frames.count { stats.append(staticRows(frames[i - 1].sig, frames[i].sig, h)) }
    let deltaPriors = paths.first.flatMap { loadDeltaPriors(framePath: $0, count: max(0, frames.count - 1)) }
    var offsets = [0]
    if let priors = deltaPriors {
        FileHandle.standardError.write("[debug] 使用实测滚动量: \(priors)\n".data(using: .utf8)!)
        for i in 1..<frames.count {
            let prior = max(1, min(h - MIN_OVERLAP, priors[i - 1]))
            let margin = max(35, Int(Double(prior) * 0.16))
            let loS = max(4, prior - margin)
            let hiS = min(h - MIN_OVERLAP, prior + margin)
            let (bs, bc) = findScrollFull(frames[i - 1].sig, frames[i].sig, stats[i - 1], h, loS, hiS)
            // 全范围兜底：抓拍时的实测值也可能测错(搜索窗曾把真值挡在外面)；
            // 若窗外有代价明显更低(<一半)的匹配，说明实测值不可信，改用全范围结果
            let (fs, fc) = findScrollFull(frames[i - 1].sig, frames[i].sig, stats[i - 1], h, 4, h - MIN_OVERLAP)
            var s: Int
            if fs > 0 && (fs < loS || fs > hiS) && fc < bc * 0.5 {
                FileHandle.standardError.write("[debug] 帧\(i) 实测\(prior)不可信(窗内代价\(Int(bc)) vs 全范围\(Int(fc))@\(fs)) → 用\(fs)\n".data(using: .utf8)!)
                s = fs
            } else {
                s = bs > 0 ? bs : prior
                if abs(s - prior) <= max(6, Int(Double(prior) * 0.025)) { s = prior }
            }
            offsets.append(offsets[i - 1] + s)
        }
    } else {
        // 逐帧用全重叠区估算真实滚动量。真实网页会因为惯性、滚轮限速、懒加载而每步不同；
        // 用一个全局滚动量会把图文页压缩/拉伸，产生横向碎层。
        let searchLo: Int
        let searchHi: Int
        if expected > 0 {
            let band = max(90, Int(Double(expected) * 0.45))
            searchLo = max(4, expected - band)
            searchHi = min(h - MIN_OVERLAP, expected + band)
        } else {
            searchLo = 4
            searchHi = h - MIN_OVERLAP
        }
        FileHandle.standardError.write("[debug] 逐帧全重叠搜索窗=[\(searchLo),\(searchHi)]\n".data(using: .utf8)!)
        for i in 1..<frames.count {
            let (bs, _) = findScrollFull(frames[i - 1].sig, frames[i].sig, stats[i - 1], h, searchLo, searchHi)
            var s = bs > 0 ? bs : (expected > 0 ? expected : max(1, h / 3))
            if expected > 0 && s > 0 && abs(s - expected) <= max(6, Int(Double(expected) * 0.025)) {
                s = expected
            }
            offsets.append(offsets[i - 1] + s)
        }
    }
    // ===== 中位平滑：5帧中位拉回孤立错锁(仅在无实测滚动量时；有实测值时真实滚动本来就可能忽大忽小，
    //        平滑会把正确的小步"纠正"成邻域值，制造丢失/重复) =====
    if deltaPriors == nil {
        var dl = [Int](); for i in 1..<offsets.count { dl.append(offsets[i] - offsets[i - 1]) }
        var dl2 = dl
        let medWin = Int(ProcessInfo.processInfo.environment["MED_WIN"] ?? "") ?? 2
        let medThr = Int(ProcessInfo.processInfo.environment["MED_THR"] ?? "") ?? 25
        for i in 0..<dl.count where dl[i] != 0 && i >= medWin && i + medWin < dl.count {
            var win = [Int]()
            for k in max(0, i - medWin)...min(dl.count - 1, i + medWin) where dl[k] != 0 { win.append(dl[k]) }
            win.sort(); let med = win[win.count / 2]
            if abs(dl[i] - med) > medThr { dl2[i] = med }   // 离群→拉回邻域中位数
        }
        offsets = [0]; for d in dl2 { offsets.append(offsets.last! + d) }
    } else {
        // 有实测值：核对总高度，偏差过大说明拼接可能丢/重内容，打日志便于诊断
        let expectTotal = deltaPriors!.reduce(0, +)
        let gotTotal = offsets.last ?? 0
        if abs(expectTotal - gotTotal) > max(400, expectTotal / 8) {
            FileHandle.standardError.write("[warn] 拼接总滚动 \(gotTotal)px 与实测合计 \(expectTotal)px 偏差较大\n".data(using: .utf8)!)
        }
    }
    var deltas = [Int](); for i in 1..<offsets.count { deltas.append(offsets[i] - offsets[i - 1]) }
    var seams: [Int] = []
    var previousSeam: Int? = nil
    for i in 0..<deltas.count {
        let seam = chooseSeam(prev: frames[i], cur: frames[i + 1], delta: deltas[i], previousSeam: previousSeam)
        seams.append(seam)
        previousSeam = seam
    }

    var segments: [(frame: Int, start: Int, end: Int)] = []
    for i in 0..<frames.count {
        let start = i == 0 ? 0 : seams[i - 1]
        let rawEnd = i == frames.count - 1 ? h : deltas[i] + seams[i]
        let end = max(start, min(h, rawEnd))
        if end > start { segments.append((i, start, end)) }
    }
    let totalH = segments.reduce(0) { $0 + ($1.end - $1.start) }
    FileHandle.standardError.write("[debug] 每帧滚动px: \(deltas)\n[debug] 接缝行: \(seams)\n[debug] totalH=\(totalH) h=\(h)\n".data(using: .utf8)!)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: totalH, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return 0 }
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return 0 }
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
    let cg = ctx.cgContext   // 底部为原点, 1 单位=1 像素
    var dstTop = 0
    var loaded: (index: Int, image: CGImage)?
    for seg in segments {
        let segH = seg.end - seg.start
        autoreleasepool {
            if loaded?.index != seg.frame {
                loaded = nil                                   // 先释放上一帧，再读下一帧
                if let image = frameImage(frames[seg.frame].path) { loaded = (seg.frame, image) }
            }
            if let image = loaded?.image, let crop = image.cropping(to: CGRect(x: 0, y: seg.start, width: w, height: segH)) {
                cg.draw(crop, in: CGRect(x: 0, y: totalH - dstTop - segH, width: w, height: segH))
            }
        }
        dstTop += segH
    }
    loaded = nil
    NSGraphicsContext.restoreGraphicsState()
    // 检测重复段,写到 .dupes 给用户在编辑器里一键裁(自动裁会移位制造新错位,实测反而更糟,故不自动裁)
    let dupes = detectDuplicates(rep, h: h, w: w)
    let payload = dupes.map { "y=\($0.y) off=\($0.off) sim=\($0.sim)" }.joined(separator: "\n")
    try? payload.write(toFile: outPath + ".dupes", atomically: true, encoding: .utf8)
    guard let png = rep.representation(using: .png, properties: [:]) else { return 0 }
    do { try png.write(to: URL(fileURLWithPath: outPath), options: .atomic) }
    catch { fputs("Cannot save stitched image: \(error)\n", stderr); return 0 }
    return rep.pixelsHigh
}

// 扫描图，返回所有"几乎完全重复"的段 (y起始行, off到重复处的偏移, sim相似度)
func detectDuplicates(_ rep: NSBitmapImageRep, h: Int, w: Int) -> [(y: Int, off: Int, sim: Int)] {
    let totalH = rep.pixelsHigh
    let bpr = rep.bytesPerRow
    guard let data = rep.bitmapData else { return [] }
    let N = 32
    let cols = (0..<N).map { min(w - 1, Int((Double($0) + 0.5) / Double(N) * Double(w))) }
    var sig = [[Double]](repeating: [Double](repeating: 0, count: N), count: totalH)
    let bps = rep.samplesPerPixel
    for y in 0..<totalH {
        for (ci, x) in cols.enumerated() {
            let o = y * bpr + x * bps
            sig[y][ci] = 0.299 * Double(data[o]) + 0.587 * Double(data[o + 1]) + 0.114 * Double(data[o + 2])
        }
    }
    func rd(_ a: [Double], _ b: [Double]) -> Double { var d = 0.0; for k in 0..<N { d += abs(a[k] - b[k]) }; return d }
    let segH = 80
    var out: [(Int, Int, Int)] = []
    var y = 0
    while y < totalH - segH - 200 {
        var variance = 0.0
        for r in 0..<segH where r % 4 == 0 { variance += rd(sig[y + r], sig[y]) }
        if variance < 500 { y += segH; continue }
        var bestSim = Double.greatestFiniteMagnitude, bestOff = 0
        var off = 40
        while off <= 200 {
            var cost = 0.0
            for r in 0..<segH where y + segH + off + r < totalH { cost += rd(sig[y + r], sig[y + off + r]) }
            if cost < bestSim { bestSim = cost; bestOff = off }
            off += 2
        }
        if bestSim < 4000 && bestOff > 0 {
            out.append((y, bestOff, Int(bestSim)))
            y += segH + bestOff
        } else { y += segH }
    }
    return out
}

// 从图里裁掉指定的若干 [start,end) 像素行段，返回新图
func cutSegments(_ rep: NSBitmapImageRep, ranges: [(Int, Int)], w: Int) -> NSBitmapImageRep {
    let totalH = rep.pixelsHigh, bpr = rep.bytesPerRow
    guard let src = rep.bitmapData, !ranges.isEmpty else { return rep }
    let sorted = ranges.sorted { $0.0 < $1.0 }
    let cut = sorted.reduce(0) { $0 + ($1.1 - $1.0) }
    let newH = totalH - cut
    guard newH > 0, let newRep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: newH, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let dst = newRep.bitmapData else { return rep }
    let newBpr = newRep.bytesPerRow
    var srcY = 0, dstY = 0, ri = 0
    while srcY < totalH {
        if ri < sorted.count && srcY >= sorted[ri].0 && srcY < sorted[ri].1 { srcY = sorted[ri].1; ri += 1; continue }
        memcpy(dst.advanced(by: dstY * newBpr), src.advanced(by: srcY * bpr), min(bpr, newBpr))
        srcY += 1; dstY += 1
    }
    return newRep
}

// (旧版自动裁掉重复段，保留代码不调用，将来想自动模式时再启用)
func removeDuplicates(_ rep: NSBitmapImageRep, around offsets: [Int], h: Int, w: Int) -> NSBitmapImageRep {
    let totalH = rep.pixelsHigh
    let bpr = rep.bytesPerRow
    guard let data = rep.bitmapData else { return rep }
    // 构造每行 32 列亮度指纹(用于快速比较)
    let N = 32
    let cols = (0..<N).map { min(w - 1, Int((Double($0) + 0.5) / Double(N) * Double(w))) }
    var sig = [[Double]](repeating: [Double](repeating: 0, count: N), count: totalH)
    let bps = rep.samplesPerPixel
    for y in 0..<totalH {
        for (ci, x) in cols.enumerated() {
            let o = y * bpr + x * bps
            sig[y][ci] = 0.299 * Double(data[o]) + 0.587 * Double(data[o + 1]) + 0.114 * Double(data[o + 2])
        }
    }
    func rd(_ a: [Double], _ b: [Double]) -> Double { var d = 0.0; for k in 0..<N { d += abs(a[k] - b[k]) }; return d }
    // 围绕每个接缝(offsets[i+1]+h ≈ canvas 位置 totalH - offsets[i+1] - h ...实际还是排成 canvas top-origin)，
    // 简化：扫描整张图，对每个候选 y 检测下方 20..180 行是否有 80 行段跟它"几乎相同"
    let segH = 80
    var skipRanges: [(Int, Int)] = []     // 要裁掉的 [y_start, y_end)
    var y = 0
    while y < totalH - segH - 200 {
        // 跳过已经划入裁剪范围的 y
        if skipRanges.last.map({ y < $0.1 }) ?? false { y += 1; continue }
        var variance = 0.0
        for r in 0..<segH where r % 4 == 0 { variance += rd(sig[y + r], sig[y]) }
        if variance < 500 { y += segH; continue }
        var bestSim = Double.greatestFiniteMagnitude, bestOff = 0
        var off = 50              // 真叠的偏移>=一行(~50px),太小的偏移会误判"相邻文字行相似"
        while off <= 180 {
            var cost = 0.0
            for r in 0..<segH where y + segH + off + r < totalH { cost += rd(sig[y + r], sig[y + off + r]) }
            if cost < bestSim { bestSim = cost; bestOff = off }
            off += 2
        }
        if bestSim < 3000 && bestOff > 0 {
            // [y, y+segH] 跟 [y+bestOff, y+bestOff+segH] 内容几乎一样 = 这段被画了两次
            // 裁掉 [y, y+bestOff](=从第一次出现到第二次出现之前的内容) → 直接进入第二次出现的版本，干净
            let dropStart = y, dropEnd = y + bestOff
            skipRanges.append((dropStart, dropEnd))
            FileHandle.standardError.write("[debug] 招F裁重: y=\(y) 裁掉 \(bestOff)px (相似度=\(Int(bestSim)))\n".data(using: .utf8)!)
            y = dropEnd
        } else { y += segH }
    }
    if skipRanges.isEmpty { return rep }
    // 把要裁的范围排除，生成新图
    let totalCut = skipRanges.reduce(0) { $0 + ($1.1 - $1.0) }
    let newH = totalH - totalCut
    guard let newRep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: newH, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let newData = newRep.bitmapData else { return rep }
    let newBpr = newRep.bytesPerRow
    var srcY = 0, dstY = 0
    var skipIdx = 0
    while srcY < totalH {
        if skipIdx < skipRanges.count && srcY >= skipRanges[skipIdx].0 && srcY < skipRanges[skipIdx].1 {
            srcY = skipRanges[skipIdx].1; skipIdx += 1; continue
        }
        // 拷贝这一行
        memcpy(newData.advanced(by: dstY * newBpr), data.advanced(by: srcY * bpr), min(bpr, newBpr))
        srcY += 1; dstY += 1
    }
    FileHandle.standardError.write("[debug] 招F裁掉 \(totalCut)px (\(skipRanges.count)处), 新高=\(newH)\n".data(using: .utf8)!)
    return newRep
}

func selftest() {
    let W = 300, TH = 1800, H = 600
    let offs = [0, 300, 600, 900, 1200]
    gExpectedScroll = 300
    let dir = NSTemporaryDirectory() + "lstest"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: W, pixelsHigh: TH, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx
    for y in 0..<TH {   // 每行唯一颜色 + 列上有变化(纹理)
        for x in 0..<W {
            NSColor(deviceRed: CGFloat((y + x) & 255) / 255.0, green: CGFloat((y * 3) & 255) / 255.0, blue: CGFloat((x * 5) & 255) / 255.0, alpha: 1).setFill()
            NSRect(x: x, y: y, width: 1, height: 1).fill()
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    let tallCG = rep.cgImage!
    var paths: [String] = []
    for (i, off) in offs.enumerated() {
        let c = tallCG.cropping(to: CGRect(x: 0, y: off, width: W, height: H))!
        let p = "\(dir)/frame_\(String(format: "%03d", i)).tiff"
        if let t = NSImage(cgImage: c, size: NSSize(width: W, height: H)).tiffRepresentation { try? t.write(to: URL(fileURLWithPath: p)) }
        paths.append(p)
    }
    let gotH = stitchToPNG(paths, "\(dir)/stitched.png")
    print("自测: 原高 \(TH)，拼出 \(gotH) → \(abs(gotH - TH) <= 6 ? "✅ 通过" : "❌ 不对")")
}

let args = CommandLine.arguments
if args.contains("--selftest") {
    selftest()
} else if args.count >= 4 && args[1] == "--shift" {
    let expected = args.count >= 5 ? (Int(args[4]) ?? 0) : 0
    print("SHIFT \(estimateShift(args[2], args[3], expected))")
} else if args.count >= 4 && args[1] == "--probe" {
    probe(args[2], args[3], args.count >= 5 ? (Int(args[4]) ?? 0) : 0)
} else if args.count >= 3 {
    if args.count >= 4, let ev = Int(args[3]) { gExpectedScroll = ev }   // 期望滚动量(像素)
    let files = ((try? FileManager.default.contentsOfDirectory(atPath: args[1])) ?? [])
        .filter { $0.hasPrefix("frame_") && ($0.hasSuffix(".tiff") || $0.hasSuffix(".png")) }.sorted().map { args[1] + "/" + $0 }
    let h = stitchToPNG(files, args[2])
    print(h > 0 ? "拼接完成: \(args[2])  高度 \(h)px  (帧数 \(files.count))" : "拼接失败")
    if h <= 0 { exit(1) }
} else {
    print("用法: stitch <帧目录> <输出png>  或  stitch --selftest")
}
