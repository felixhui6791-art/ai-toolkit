import Cocoa
import Vision

let PROJ = (NSHomeDirectory() as NSString).appendingPathComponent("Hui/ai-toolkit")

// ===== OCR / 翻译 =====
func ocrText(_ image: NSImage) -> String {
    guard let t = image.tiffRepresentation, let b = NSBitmapImageRep(data: t), let cg = b.cgImage else { return "" }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "en-US"]
    req.usesLanguageCorrection = true
    do {
        try VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
    } catch {
        return ""
    }
    let obs = req.results ?? []
    return obs.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
}

func ocrJSON(_ image: NSImage) -> String {
    guard let t = image.tiffRepresentation, let b = NSBitmapImageRep(data: t), let cg = b.cgImage else { return "[]" }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "en-US"]
    req.usesLanguageCorrection = true
    do {
        try VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
    } catch {
        return "[]"
    }
    let items: [[String: Any]] = (req.results ?? []).compactMap { obs in
        guard let text = obs.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let b = obs.boundingBox
        return [
            "text": text,
            "x": b.minX,
            "y": 1.0 - b.maxY,
            "w": b.width,
            "h": b.height,
        ]
    }.sorted {
        let ay = $0["y"] as? CGFloat ?? 0
        let by = $1["y"] as? CGFloat ?? 0
        if abs(ay - by) > 0.018 { return ay < by }
        return ($0["x"] as? CGFloat ?? 0) < ($1["x"] as? CGFloat ?? 0)
    }
    guard let data = try? JSONSerialization.data(withJSONObject: items, options: []),
          let s = String(data: data, encoding: .utf8) else { return "[]" }
    return s
}

func runOCR(_ image: NSImage, _ completion: @escaping (String) -> Void) {
    DispatchQueue.global().async {
        let s = ocrText(image)
        DispatchQueue.main.async { completion(s) }
    }
}
func pngData(_ image: NSImage) -> Data? {
    guard let t = image.tiffRepresentation, let b = NSBitmapImageRep(data: t) else { return nil }
    return b.representation(using: .png, properties: [:])
}
/// 存一份到「截图收集」。失败时返回原因（磁盘满、没有权限等），由调用方提示用户。
@discardableResult
func saveToLibrary(_ image: NSImage) -> String? {
    let lib = (NSHomeDirectory() as NSString).appendingPathComponent("Pictures/截图收集")
    do {
        try FileManager.default.createDirectory(atPath: lib, withIntermediateDirectories: true)
        let fmt = DateFormatter(); fmt.dateFormat = "yyyyMMdd_HHmmss_SSS"
        let path = lib + "/截图_" + fmt.string(from: Date()) + ".png"
        guard let png = pngData(image) else { return "无法生成图片" }
        try png.write(to: URL(fileURLWithPath: path), options: .atomic)
        return nil
    } catch {
        return error.localizedDescription
    }
}
func showSaveProblem(_ title: String, _ detail: String) {
    let alert = NSAlert(); alert.messageText = title; alert.informativeText = detail
    alert.addButton(withTitle: "确定"); NSApp.activate(ignoringOtherApps: true); alert.runModal()
}

func showResult(_ title: String, _ text: String) {
    let a = NSAlert(); a.messageText = title; a.informativeText = text.isEmpty ? "（没识别到文字）" : text
    a.addButton(withTitle: "复制并关闭"); a.addButton(withTitle: "关闭"); NSApp.activate(ignoringOtherApps: true)
    if a.runModal() == .alertFirstButtonReturn { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }
}

enum Tool { case none, rect, arrow, pen, highlighter, mosaic, text, eraser }
struct Annotation { var tool: Tool; var color: NSColor; var width: CGFloat
    var rect: CGRect = .zero; var points: [CGPoint] = []; var p0: CGPoint = .zero; var p1: CGPoint = .zero
    var text: String = ""; var fontSize: CGFloat = 20; var textWidth: CGFloat = 320; var bold = false
    var cache: NSImage?; var cacheRect: CGRect = .zero }

// ===================================================================
//  ShotView：定格全屏图 + 选区(可调整) + 标注，全部一层完成
// ===================================================================
class ShotView: NSView, NSTextViewDelegate {
    let image: NSImage
    lazy var imageCG: CGImage? = { guard let t = image.tiffRepresentation, let b = NSBitmapImageRep(data: t) else { return nil }; return b.cgImage }()
    var sel: CGRect = .zero; var hasSel = false
    enum Handle { case none, move, tl, tr, bl, br, t, b, l, r }
    var anns: [Annotation] = []; var undoStack: [[Annotation]] = []; var redoStack: [[Annotation]] = []
    var cur: Annotation?
    var tool: Tool = .none; var color: NSColor = .systemRed; var width: CGFloat = 4; var mosaicWidth: CGFloat = 32
    enum EraserMode { case whole, partial }
    var eraserMode: EraserMode = .whole; var eraserWidth: CGFloat = 24; var didEraseWhole = false
    enum Mode { case idle, creatingSel, movingSel, resizing, drawing, erasing, editingAnnotation }
    var mode: Mode = .idle; var dragHandle: Handle = .none
    var dragMouse: CGPoint = .zero; var dragRect: CGRect = .zero; var createOrigin: CGPoint = .zero
    var selectedAnnotation: Int?
    var originalAnnotation: Annotation?
    var annotationUndoPushed = false
    var annotationPreviousRedo: [[Annotation]] = []
    var textEditor: AnnotationTextView?
    var editingTextIndex: Int?
    var textOrigin: CGPoint = .zero
    var textFontSize: CGFloat = 20
    var textBold = false
    var onStyleChanged: (() -> Void)?
    var onSelChanged: (() -> Void)?
    var onEditStarted: (() -> Void)?
    var translationRects: [CGRect] = [] { didSet { needsDisplay = true } }
    var readingTranslation = false { didSet { needsDisplay = true } }
    var rScale: CGFloat = 1; var rOff: CGPoint = .zero
    let hh: CGFloat = 9
    var cursor: CGPoint = .zero; var hasCursor = false
    var colorHex = false; var copiedFlash = false
    var selectOnly = false   // 长截图“只选区”模式：回车把选区写出后退出
    var editor = false       // 长图编辑器模式：整张图为画布，无变暗/无框选，只标注
    var dupes: [(y: Int, off: Int)] = []   // 可疑接缝位置(编辑器画橙色提示横线)
    lazy var bitmap: NSBitmapImageRep? = { guard let t = image.tiffRepresentation else { return nil }; return NSBitmapImageRep(data: t) }()
    var mosaicSmallImage: NSImage?

    init(frame: NSRect, image: NSImage) { self.image = image; super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func viewDidMoveToWindow() {
        NSCursor.crosshair.set()
        window?.acceptsMouseMovedEvents = true
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .inVisibleRect], owner: self, userInfo: nil))
    }
    override func mouseMoved(with e: NSEvent) {
        let pad: CGFloat = 270
        setNeedsDisplay(NSRect(x: cursor.x-pad, y: cursor.y-pad, width: pad*2, height: pad*2))
        cursor = convert(e.locationInWindow, from: nil); hasCursor = true
        setNeedsDisplay(NSRect(x: cursor.x-pad, y: cursor.y-pad, width: pad*2, height: pad*2))
    }
    override func flagsChanged(with e: NSEvent) {
        if mode == .drawing { updateShape(to: cursor, constrained: e.modifierFlags.contains(.shift)); needsDisplay = true }
        else if mode == .editingAnnotation { updateAnnotationEdit(to: cursor, constrained: e.modifierFlags.contains(.shift)) }
        else if tool == .none && selectedAnnotation == nil && e.modifierFlags.contains(.shift) { colorHex.toggle(); needsDisplay = true }
    }

    // —— 撤销 ——
    func pushUndo() { undoStack.append(anns); redoStack.removeAll() }
    func undo() { finishText(); guard let s = undoStack.popLast() else { return }; redoStack.append(anns); anns = s; selectedAnnotation = nil; needsDisplay = true; onStyleChanged?() }
    func redo() { finishText(); guard let s = redoStack.popLast() else { return }; undoStack.append(anns); anns = s; selectedAnnotation = nil; needsDisplay = true; onStyleChanged?() }

    // —— 坐标映射（屏显=原样；导出=减选区原点再放大）——
    func sclP(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - rOff.x) * rScale, y: (p.y - rOff.y) * rScale) }
    func scl(_ r: CGRect) -> CGRect { CGRect(x: (r.minX - rOff.x) * rScale, y: (r.minY - rOff.y) * rScale, width: r.width * rScale, height: r.height * rScale) }

    // —— 选区控制点 ——
    func handleRects() -> [(Handle, CGRect)] {
        let r = sel, mx = r.midX, my = r.midY
        let pts: [(Handle, CGPoint)] = [(.tl, .init(x: r.minX, y: r.minY)), (.tr, .init(x: r.maxX, y: r.minY)),
            (.bl, .init(x: r.minX, y: r.maxY)), (.br, .init(x: r.maxX, y: r.maxY)), (.t, .init(x: mx, y: r.minY)),
            (.b, .init(x: mx, y: r.maxY)), (.l, .init(x: r.minX, y: my)), (.r, .init(x: r.maxX, y: my))]
        return pts.map { ($0.0, CGRect(x: $0.1.x - hh, y: $0.1.y - hh, width: hh*2, height: hh*2)) }
    }
    func handleAt(_ p: CGPoint) -> Handle { if !hasSel { return .none }; for (h, r) in handleRects() where r.contains(p) { return h }; return sel.contains(p) ? .move : .none }
    func norm(_ r: CGRect) -> CGRect { CGRect(x: min(r.minX, r.maxX), y: min(r.minY, r.maxY), width: abs(r.width), height: abs(r.height)) }
    func resize(_ r: CGRect, _ h: Handle, _ p: CGPoint) -> CGRect {
        var a = r.minX, b = r.minY, c = r.maxX, d = r.maxY
        switch h { case .tl: a = p.x; b = p.y; case .tr: c = p.x; b = p.y; case .bl: a = p.x; d = p.y; case .br: c = p.x; d = p.y
        case .t: b = p.y; case .b: d = p.y; case .l: a = p.x; case .r: c = p.x; default: break }
        return norm(CGRect(x: a, y: b, width: c-a, height: d-b))
    }

    // —— 画一条标注 ——
    func drawOne(_ a: Annotation) {
        let lw = a.width * rScale
        switch a.tool {
        case .rect: a.color.setStroke(); let p = NSBezierPath(rect: scl(a.rect)); p.lineWidth = lw; p.stroke()
        case .arrow: a.color.setStroke(); a.color.setFill(); drawArrow(sclP(a.p0), sclP(a.p1), lw)
        case .pen:
            guard a.points.count > 1 else { break }; a.color.setStroke()
            let p = NSBezierPath(); p.lineWidth = lw; p.lineCapStyle = .round; p.lineJoinStyle = .round
            p.move(to: sclP(a.points[0])); for q in a.points.dropFirst() { p.line(to: sclP(q)) }; p.stroke()
        case .highlighter:
            guard a.points.count > 1 else { break }; a.color.withAlphaComponent(0.35).setStroke()
            let p = NSBezierPath(); p.lineWidth = a.width*5*rScale; p.lineCapStyle = .round; p.lineJoinStyle = .round
            p.move(to: sclP(a.points[0])); for q in a.points.dropFirst() { p.line(to: sclP(q)) }; p.stroke()
        case .mosaic: drawMosaicStroke(a)
        case .text: drawTextAnnotation(a)
        case .none, .eraser: break
        }
    }
    func drawArrow(_ from: CGPoint, _ to: CGPoint, _ lw: CGFloat) {
        let length = hypot(to.x-from.x, to.y-from.y)
        guard length > 0.5 else { return }
        let ux = (to.x-from.x)/length, uy = (to.y-from.y)/length
        let head = min(max(10*rScale, lw*3.2), length*0.45)
        let half = head*0.48
        let base = CGPoint(x: to.x-ux*head, y: to.y-uy*head)
        let p = NSBezierPath(); p.lineWidth = min(lw, length*0.2); p.lineCapStyle = .round
        p.move(to: from); p.line(to: CGPoint(x: base.x+ux*1.5*rScale, y: base.y+uy*1.5*rScale)); p.stroke()
        let tip = NSBezierPath(); tip.move(to: to)
        tip.line(to: CGPoint(x: base.x-uy*half, y: base.y+ux*half))
        tip.line(to: CGPoint(x: base.x+uy*half, y: base.y-ux*half)); tip.close(); tip.fill()
    }
    func mosaicBrushSize(_ w: CGFloat) -> CGFloat { w }
    func ensureMosaicSmallImage() -> NSImage? {
        if let im = mosaicSmallImage { return im }
        guard let cg = imageCG else { return nil }
        let block: CGFloat = 14
        let sw = max(1, Int(CGFloat(cg.width) / block)), sh = max(1, Int(CGFloat(cg.height) / block))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: sw, pixelsHigh: sh, bitsPerSample: 8, samplesPerPixel: 4,
              hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx; ctx.imageInterpolation = .medium
            NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)).draw(in: NSRect(x: 0, y: 0, width: sw, height: sh))
            NSGraphicsContext.restoreGraphicsState()
        }
        let im = NSImage(size: NSSize(width: sw, height: sh)); im.addRepresentation(rep); mosaicSmallImage = im; return im
    }
    func drawMosaicSourceAligned() {
        guard let im = ensureMosaicSmallImage() else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.imageInterpolation = .none
        im.draw(in: NSRect(x: -rOff.x * rScale, y: -rOff.y * rScale, width: bounds.width * rScale, height: bounds.height * rScale))
        NSGraphicsContext.restoreGraphicsState()
    }
    func drawMosaicStroke(_ a: Annotation) {
        if a.points.isEmpty { return }
        let d = mosaicBrushSize(a.width) * rScale
        NSGraphicsContext.saveGraphicsState()
        if a.points.count == 1 {
            NSBezierPath(ovalIn: NSRect(x: sclP(a.points[0]).x - d/2, y: sclP(a.points[0]).y - d/2, width: d, height: d)).addClip()
        } else {
            // 用 CGPath 计算笔刷轮廓（macOS 13 可用；NSBezierPath.cgPath 需要 macOS 14）。
            let p = CGMutablePath()
            p.move(to: sclP(a.points[0])); for q in a.points.dropFirst() { p.addLine(to: sclP(q)) }
            if let context = NSGraphicsContext.current?.cgContext {
                context.addPath(p.copy(strokingWithWidth: d, lineCap: .round, lineJoin: .round, miterLimit: 10))
                context.clip()
            }
        }
        drawMosaicSourceAligned()
        NSGraphicsContext.restoreGraphicsState()
    }
    func mosaicBounds(_ a: Annotation) -> CGRect {
        let d = mosaicBrushSize(a.width)
        if a.points.isEmpty { return a.rect }
        var r = CGRect.null
        for p in a.points { r = r.union(CGRect(origin: p, size: .zero)) }
        return r.insetBy(dx: -d/2 - 2, dy: -d/2 - 2)
    }
    func cacheMosaic(_ a: Annotation) -> Annotation {
        guard a.tool == .mosaic, !a.points.isEmpty else { return a }
        var b = a; let oldScale = rScale, oldOff = rOff
        let r = mosaicBounds(a)
        let out = NSImage(size: r.size)
        out.lockFocusFlipped(true)
        rScale = 1; rOff = r.origin
        drawMosaicStroke(a)
        rScale = oldScale; rOff = oldOff
        out.unlockFocus()
        b.cache = out; b.cacheRect = r
        return b
    }
    func drawMosaicPreview(_ a: Annotation) {
        guard !a.points.isEmpty else { return }
        let d = mosaicBrushSize(a.width)
        NSColor.black.withAlphaComponent(0.18).setStroke()
        let p = NSBezierPath(); p.lineWidth = max(2, d * 0.18) * rScale; p.lineCapStyle = .round; p.lineJoinStyle = .round
        p.move(to: sclP(a.points[0])); for q in a.points.dropFirst() { p.line(to: sclP(q)) }; p.stroke()
    }
    func drawMosaic(_ vr: CGRect) {
        guard let cg = imageCG, vr.width > 2, vr.height > 2 else { return }
        let px = CGFloat(cg.width) / bounds.width
        let pr = CGRect(x: vr.minX*px, y: vr.minY*px, width: vr.width*px, height: vr.height*px)
        guard let sub = cg.cropping(to: pr) else { return }
        let sw = 14, sh = max(1, Int(14.0 * pr.height / pr.width))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: sw, pixelsHigh: sh, bitsPerSample: 8, samplesPerPixel: 4,
              hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ctx; ctx.imageInterpolation = .medium
            NSImage(cgImage: sub, size: NSSize(width: sub.width, height: sub.height)).draw(in: NSRect(x: 0, y: 0, width: sw, height: sh))
            NSGraphicsContext.restoreGraphicsState()
        }
        let small = NSImage(size: NSSize(width: sw, height: sh)); small.addRepresentation(rep)
        NSGraphicsContext.current?.imageInterpolation = .none; small.draw(in: scl(vr)); NSGraphicsContext.current?.imageInterpolation = .default
    }

    func drawEraseStroke(_ a: Annotation) {
        guard !a.points.isEmpty else { return }
        let old = NSGraphicsContext.current?.compositingOperation
        NSGraphicsContext.current?.compositingOperation = .clear
        let d = a.width * rScale
        if a.points.count == 1 {
            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(x: sclP(a.points[0]).x - d/2, y: sclP(a.points[0]).y - d/2, width: d, height: d)).fill()
        } else {
            NSColor.black.setStroke()
            let p = NSBezierPath(); p.lineWidth = d; p.lineCapStyle = .round; p.lineJoinStyle = .round
            p.move(to: sclP(a.points[0])); for q in a.points.dropFirst() { p.line(to: sclP(q)) }; p.stroke()
        }
        NSGraphicsContext.current?.compositingOperation = old ?? .sourceOver
    }
    func drawAnnotationStack(_ items: [Annotation]) {
        guard let ctx = NSGraphicsContext.current else { for a in items where a.tool != .eraser { drawOne(a) }; return }
        let layered = items.contains { $0.tool == .eraser }
        if layered { ctx.cgContext.beginTransparencyLayer(auxiliaryInfo: nil) }
        for a in items { a.tool == .eraser ? drawEraseStroke(a) : drawOne(a) }
        if layered { ctx.cgContext.endTransparencyLayer() }
    }
    func drawCurrentAnnotations() {
        var items = anns.enumerated().filter { textEditor == nil || $0.offset != editingTextIndex }.map(\.element)
        if let c = cur { items.append(c) }
        drawAnnotationStack(items)
    }
    func drawEraserCursor() {
        guard tool == .eraser, eraserMode == .partial, hasCursor else { return }
        let d = eraserWidth
        NSColor.white.withAlphaComponent(0.9).setStroke()
        let p = NSBezierPath(ovalIn: NSRect(x: cursor.x - d/2, y: cursor.y - d/2, width: d, height: d)); p.lineWidth = 1.5; p.stroke()
    }

    func drawEraserHint() {
        guard tool == .eraser else { return }
        let mode = eraserMode == .whole ? "整条删除" : "局部擦除"
        let text = "橡皮：\(mode)  ·  Tab 切换模式"
        let attr: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 14), .foregroundColor: NSColor.white]
        let sz = text.size(withAttributes: attr)
        let r = NSRect(x: 18, y: bounds.height - 48, width: sz.width + 24, height: 32)
        NSColor(white: 0.05, alpha: 0.78).setFill(); NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10).fill()
        text.draw(at: NSPoint(x: r.minX + 12, y: r.minY + 8), withAttributes: attr)
    }

    override func draw(_ dirty: NSRect) {
        image.draw(in: bounds)
        if editor {                                   // 编辑器模式：整图为画布，直接画标注，无变暗/控制点/放大镜
            rScale = 1; rOff = .zero
            drawCurrentAnnotations()
            drawAnnotationSelection()
            // 在可疑接缝位置画橙色提示横线 + 右侧 chip 标记
            for d in dupes {
                let yy = CGFloat(d.y), oh = CGFloat(d.off)
                NSColor.systemOrange.withAlphaComponent(0.35).setFill()
                NSRect(x: 0, y: yy, width: bounds.width, height: oh).fill()
                NSColor.systemOrange.setStroke()
                let p = NSBezierPath(rect: NSRect(x: 0.5, y: yy + 0.5, width: bounds.width - 1, height: oh - 1)); p.lineWidth = 2; p.stroke()
                // 标签
                let tag = "可能叠 \(d.off)px → 点'一键裁'消除"
                let attr: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 13),
                    .foregroundColor: NSColor.white, .backgroundColor: NSColor.systemOrange]
                tag.draw(at: NSPoint(x: 10, y: yy + 4), withAttributes: attr)
            }
            return
        }
        let dim = NSColor(white: 0, alpha: 0.45)
        if !hasSel {
            dim.setFill(); bounds.fill()
            "拖动选择截图区域".draw(at: NSPoint(x: bounds.midX-70, y: bounds.midY), withAttributes: [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.white, .backgroundColor: NSColor(white: 0, alpha: 0.5)])
        } else {
            dim.setFill()
            NSRect(x: 0, y: 0, width: bounds.width, height: sel.minY).fill()
            NSRect(x: 0, y: sel.maxY, width: bounds.width, height: bounds.height - sel.maxY).fill()
            NSRect(x: 0, y: sel.minY, width: sel.minX, height: sel.height).fill()
            NSRect(x: sel.maxX, y: sel.minY, width: bounds.width - sel.maxX, height: sel.height).fill()
            rScale = 1; rOff = .zero
            NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect: sel).addClip()
            drawCurrentAnnotations()
            drawAnnotationSelection()
            NSGraphicsContext.restoreGraphicsState()
            NSColor.systemOrange.setStroke()
            for rect in translationRects {
                let outline = NSBezierPath(rect: rect.insetBy(dx: -2, dy: -2)); outline.lineWidth = 2; outline.stroke()
            }
            NSColor.systemBlue.setStroke(); let bp = NSBezierPath(rect: sel); bp.lineWidth = 2; bp.stroke()
            NSColor.white.setFill()
            for (_, hr) in handleRects() { let d = NSBezierPath(ovalIn: hr.insetBy(dx: 2, dy: 2)); d.fill(); NSColor.systemBlue.setStroke(); d.lineWidth = 1.5; d.stroke() }
            var ly = sel.minY - 20; if ly < 2 { ly = sel.minY + 4 }
            "\(Int(sel.width)) × \(Int(sel.height))".draw(at: NSPoint(x: sel.minX+2, y: ly), withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white, .backgroundColor: NSColor(white: 0, alpha: 0.6)])
        }
        if selectOnly {
            let banner = "📜 长截图：拖框选择「滚动区域」 → 双击 或 回车↩︎ 确认 → Esc 取消"
            let at: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 15),
                .foregroundColor: NSColor.white, .backgroundColor: NSColor(white: 0, alpha: 0.7)]
            let sz = banner.size(withAttributes: at)
            banner.draw(at: NSPoint(x: bounds.midX - sz.width / 2, y: 22), withAttributes: at)
        }
        if tool == .none && selectedAnnotation == nil && hasCursor && !readingTranslation { drawLoupe() }
        drawEraserCursor()
        drawEraserHint()
    }

    func colorAt(_ p: CGPoint) -> NSColor? {
        guard let bm = bitmap else { return nil }
        let sx = CGFloat(bm.pixelsWide) / bounds.width
        let x = Int(p.x * sx), y = Int(p.y * sx)
        if x < 0 || y < 0 || x >= bm.pixelsWide || y >= bm.pixelsHigh { return nil }
        return bm.colorAt(x: x, y: y)
    }
    func colorString(_ c: NSColor) -> String {
        guard let rc = c.usingColorSpace(.deviceRGB) else { return "-" }
        let r = Int(round(rc.redComponent*255)), g = Int(round(rc.greenComponent*255)), b = Int(round(rc.blueComponent*255))
        return colorHex ? String(format: "#%02X%02X%02X", r, g, b) : "\(r), \(g), \(b)"
    }
    func drawLoupe() {
        guard let cg = imageCG else { return }
        let L: CGFloat = 130, panelH: CGFloat = 96, gap: CGFloat = 16, N = 13
        let scale = CGFloat(cg.width) / bounds.width
        let half = CGFloat(N)/2
        let crop = CGRect(x: cursor.x*scale - half, y: cursor.y*scale - half, width: CGFloat(N), height: CGFloat(N))
        var lx = cursor.x + gap, ly = cursor.y + gap
        if lx + L > bounds.width - 4 { lx = cursor.x - gap - L }
        if ly + L + panelH > bounds.height - 4 { ly = cursor.y - gap - L - panelH }
        lx = max(4, lx); ly = max(4, ly)
        let loupe = NSRect(x: lx, y: ly, width: L, height: L)
        NSGraphicsContext.saveGraphicsState(); NSBezierPath(rect: loupe).addClip()
        if let sub = cg.cropping(to: crop) {
            NSGraphicsContext.current?.imageInterpolation = .none
            NSImage(cgImage: sub, size: crop.size).draw(in: loupe)
            NSGraphicsContext.current?.imageInterpolation = .default
        } else { NSColor.darkGray.setFill(); loupe.fill() }
        let cell = L/CGFloat(N)
        NSColor(white: 1, alpha: 0.4).setStroke()
        let v = NSBezierPath(); v.lineWidth = cell; v.move(to: NSPoint(x: loupe.midX, y: loupe.minY)); v.line(to: NSPoint(x: loupe.midX, y: loupe.maxY)); v.stroke()
        let hb = NSBezierPath(); hb.lineWidth = cell; hb.move(to: NSPoint(x: loupe.minX, y: loupe.midY)); hb.line(to: NSPoint(x: loupe.maxX, y: loupe.midY)); hb.stroke()
        NSColor.black.setStroke(); let cbx = NSBezierPath(rect: NSRect(x: loupe.midX-cell/2, y: loupe.midY-cell/2, width: cell, height: cell)); cbx.lineWidth = 1.5; cbx.stroke()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.setStroke(); let bd = NSBezierPath(rect: loupe); bd.lineWidth = 1; bd.stroke()
        // 信息面板
        let panel = NSRect(x: lx, y: loupe.maxY, width: L, height: panelH)
        NSColor(white: 0.1, alpha: 0.92).setFill(); panel.fill()
        let col = colorAt(cursor)
        let wAttr: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white]
        let sAttr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(white: 0.82, alpha: 1)]
        "(\(Int(cursor.x)), \(Int(cursor.y)))".draw(at: NSPoint(x: lx+10, y: panel.minY+8), withAttributes: wAttr)
        if let c = col { c.setFill(); let sw = NSRect(x: lx+10, y: panel.minY+32, width: 13, height: 13); sw.fill(); NSColor.white.setStroke(); NSBezierPath(rect: sw).stroke()
            colorString(c).draw(at: NSPoint(x: lx+30, y: panel.minY+30), withAttributes: wAttr) }
        (copiedFlash ? "已复制 ✓" : "按 C 复制颜色值").draw(at: NSPoint(x: lx+10, y: panel.minY+54), withAttributes: sAttr)
        "按 Shift 切换 RGB/HEX".draw(at: NSPoint(x: lx+10, y: panel.minY+74), withAttributes: sAttr)
    }

    // —— 橡皮命中 ——
    func distSeg(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x-a.x, dy = b.y-a.y; if dx == 0 && dy == 0 { return hypot(p.x-a.x, p.y-a.y) }
        let t = max(0, min(1, ((p.x-a.x)*dx+(p.y-a.y)*dy)/(dx*dx+dy*dy))); return hypot(p.x-(a.x+t*dx), p.y-(a.y+t*dy))
    }
    func hit(_ a: Annotation, _ p: CGPoint) -> Bool {
        switch a.tool {
        case .rect:
            let tolerance = max(5, a.width/2+3)
            return a.rect.insetBy(dx: -tolerance, dy: -tolerance).contains(p)
                && !a.rect.insetBy(dx: tolerance, dy: tolerance).contains(p)
        case .mosaic:
            if a.points.isEmpty { return a.rect.contains(p) }
            let r = mosaicBrushSize(a.width) / 2 + 8
            if a.points.contains(where: { hypot($0.x-p.x, $0.y-p.y) <= r }) { return true }
            if a.points.count > 1 {
                for i in 1..<a.points.count where distSeg(p, a.points[i - 1], a.points[i]) <= r { return true }
            }
            return false
        case .pen, .highlighter: return a.points.contains { hypot($0.x-p.x, $0.y-p.y) < a.width*2 + 8 }
        case .arrow: return distSeg(p, a.p0, a.p1) < a.width + 8
        case .text: return textBounds(a).insetBy(dx: -3, dy: -3).contains(p)
        default: return false
        }
    }
    @discardableResult
    func eraseAt(_ p: CGPoint) -> Bool { let n = anns.count; anns.removeAll { hit($0, p) }; let changed = anns.count != n; if changed { selectedAnnotation = nil; needsDisplay = true }; return changed }

    // —— 鼠标 ——
    override func mouseDown(with e: NSEvent) {
        onEditStarted?()
        let p = convert(e.locationInWindow, from: nil)
        cursor = p; hasCursor = true
        finishText()
        window?.makeFirstResponder(self)
        if selectOnly && e.clickCount >= 2 && hasSel && sel.contains(p) { confirmSelectOnly(); return }  // 双击确认
        if !selectOnly && (editor || sel.contains(p)) && [.none, .rect, .arrow, .text].contains(tool)
            && !e.modifierFlags.contains(.option), beginAnnotationEdit(at: p, clicks: e.clickCount) { return }
        selectedAnnotation = nil
        if tool != .none && !editor && !sel.contains(p) { needsDisplay = true; return }
        if !editor && (tool == .none || selectOnly) {
            let h = handleAt(p)
            if hasSel && h != .none && h != .move { mode = .resizing; dragHandle = h; dragRect = sel; dragMouse = p; return }
        }
        switch tool {
        case .none:
            if editor { break }                       // 编辑器模式无框选操作（滚动条/触控板翻页）
            if hasSel && sel.contains(p) { mode = .movingSel; dragMouse = p; dragRect = sel }
            else { mode = .creatingSel; createOrigin = p; sel = CGRect(origin: p, size: .zero); hasSel = true }
        case .eraser:
            pushUndo(); mode = .erasing
            if eraserMode == .whole { didEraseWhole = eraseAt(p) }
            else { cur = Annotation(tool: .eraser, color: .clear, width: eraserWidth); cur?.points = [p] }
        case .text: if editor || sel.contains(p) { startText(at: p) }
        default:
            pushUndo(); mode = .drawing; cur = Annotation(tool: tool, color: color, width: tool == .mosaic ? mosaicWidth : width)
            if tool == .pen || tool == .highlighter || tool == .mosaic { cur?.points = [p] } else { cur?.p0 = p; cur?.p1 = p; cur?.rect = CGRect(origin: p, size: .zero) }
        }
        needsDisplay = true
    }
    override func mouseDragged(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        cursor = p; hasCursor = true
        switch mode {
        case .editingAnnotation: updateAnnotationEdit(to: p, constrained: e.modifierFlags.contains(.shift))
        case .creatingSel: sel = norm(CGRect(x: createOrigin.x, y: createOrigin.y, width: p.x-createOrigin.x, height: p.y-createOrigin.y))
        case .movingSel: sel = dragRect.offsetBy(dx: p.x-dragMouse.x, dy: p.y-dragMouse.y)
        case .resizing: sel = resize(dragRect, dragHandle, p)
        case .drawing:
            if var c = cur {
                if tool == .pen || tool == .highlighter { c.points.append(p) }
                else if tool == .mosaic {
                    let minStep = max(2, mosaicBrushSize(c.width) * 0.18)
                    if let last = c.points.last, hypot(p.x-last.x, p.y-last.y) >= minStep { c.points.append(p) }
                }
                else { c.p1 = constrainedEndpoint(from: c.p0, to: p, tool: c.tool, constrained: e.modifierFlags.contains(.shift)); c.rect = rectBetween(c.p0, c.p1) }
                cur = c
            }
        case .erasing:
            if eraserMode == .whole { if eraseAt(p) { didEraseWhole = true } }
            else if var c = cur {
                let minStep = max(2, c.width * 0.18)
                if let last = c.points.last, hypot(p.x-last.x, p.y-last.y) >= minStep { c.points.append(p); cur = c }
            }
        default: break
        }
        needsDisplay = true
    }
    override func mouseUp(with e: NSEvent) {
        switch mode {
        case .editingAnnotation: originalAnnotation = nil; annotationUndoPushed = false
        case .creatingSel, .movingSel, .resizing: sel = norm(sel); onSelChanged?()
        case .drawing:
            if let c = cur { var keep = true
                if c.tool == .rect { keep = c.rect.width > 3 && c.rect.height > 3 }
                else if c.tool == .mosaic { keep = !c.points.isEmpty }
                else if c.tool == .arrow { keep = hypot(c.p1.x-c.p0.x, c.p1.y-c.p0.y) > 5 }
                else if c.tool == .pen || c.tool == .highlighter { keep = c.points.count > 1 }
                if keep { anns.append(c); if [.rect,.arrow,.text].contains(c.tool) { selectedAnnotation = anns.count-1 } }
                else if !undoStack.isEmpty { undoStack.removeLast() } }
            cur = nil
        case .erasing:
            if eraserMode == .partial {
                if let c = cur, !c.points.isEmpty { anns.append(c) } else if !undoStack.isEmpty { undoStack.removeLast() }
                cur = nil
            } else if !didEraseWhole, !undoStack.isEmpty { undoStack.removeLast() }
        default: break
        }
        mode = .idle; needsDisplay = true
    }
    override func keyDown(with e: NSEvent) {
        if handleAnnotationKey(e) { return }
        if e.keyCode == 53 {                                                    // ESC
            if editor, let editorWindow = window as? EditorWindow { editorWindow.performClose(nil); return }
            onEditStarted?(); NSApp.terminate(nil); return
        }
        if selectOnly && (e.keyCode == 36 || e.keyCode == 76) { confirmSelectOnly(); return }   // 回车确认
        if e.keyCode == 48, tool == .eraser { eraserMode = eraserMode == .whole ? .partial : .whole; needsDisplay = true; onStyleChanged?(); return }   // Tab：橡皮整条/局部切换
        if (e.charactersIgnoringModifiers ?? "").lowercased() == "c", tool == .none, let c = colorAt(cursor) {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(colorString(c), forType: .string)
            copiedFlash = true; needsDisplay = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { self.copiedFlash = false; self.needsDisplay = true }
        }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if textEditor == nil && event.modifierFlags.contains(.command)
            && event.charactersIgnoringModifiers?.lowercased() == "z" { return handleAnnotationKey(event) }
        return super.performKeyEquivalent(with:event)
    }
    override func rightMouseDown(with event: NSEvent) {
        if cur != nil || mode == .editingAnnotation { _ = cancelAnnotationEdit() }
        finishText(); selectedAnnotation = nil; tool = .none; mode = .idle
        needsDisplay = true; onStyleChanged?()
    }

    func confirmSelectOnly() {
        if hasSel {
            let s = sel
            try? "\(Int(s.minX)),\(Int(s.minY)),\(Int(s.width)),\(Int(s.height))".write(toFile: "/tmp/airegion.txt", atomically: true, encoding: .utf8)
        }
        NSApp.terminate(nil)
    }
    // —— 导出：裁剪选区 + 合成标注 ——
    func result() -> NSImage? {
        finishText()
        guard hasSel, let cg = imageCG else { return nil }
        let sc = CGFloat(cg.width) / bounds.width   // 用真实像素宽，兼容 Retina
        let pr = CGRect(x: sel.minX*sc, y: sel.minY*sc, width: sel.width*sc, height: sel.height*sc)
            .integral.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard !pr.isEmpty, let cropped = cg.cropping(to: pr),
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: cropped.width,
                pixelsHigh: cropped.height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let graphics = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let context = graphics.cgContext
        context.draw(cropped, in: CGRect(origin: .zero, size: pr.size))
        context.translateBy(x: 0, y: pr.height)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        rScale = sc; rOff = CGPoint(x: pr.minX/sc, y: pr.minY/sc)
        drawAnnotationStack(anns)
        rScale = 1; rOff = .zero
        let out = NSImage(size: pr.size)
        out.addRepresentation(bitmap)
        return out
    }
}

// ===== 钉图窗口 =====
class PinView: NSImageView {
    var anchor: NSPoint = .zero
    var baseSize: NSSize = .zero                                // 钉住时的原始尺寸(双指轻点两下恢复)
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func mouseDown(with e: NSEvent) {
        if e.clickCount >= 2 { NSApp.terminate(nil); return }   // 双击关闭
        anchor = NSEvent.mouseLocation
    }
    override func mouseDragged(with e: NSEvent) {               // 手动拖动窗口
        let now = NSEvent.mouseLocation
        if let w = window { w.setFrameOrigin(NSPoint(x: w.frame.origin.x + (now.x - anchor.x), y: w.frame.origin.y + (now.y - anchor.y))) }
        anchor = now
    }
    override func rightMouseDown(with e: NSEvent) { NSApp.terminate(nil) }  // 右键关闭
    // 以 p(全局坐标)为锚点把窗口缩放 scale 倍；缩放上下限防止丢失或占满屏
    func zoomPin(by scale: CGFloat, around p: NSPoint) {
        guard let w = window, w.frame.width > 0, w.frame.height > 0 else { return }
        let f = w.frame
        let scrW = (w.screen ?? NSScreen.main)?.frame.width ?? 2000
        var s = scale
        s = max(s, 48 / f.width, 32 / f.height)                 // 最小别小于 48×32 点(不然找不到/点不中)
        s = min(s, scrW * 3 / f.width)                          // 最大 3 倍屏宽
        let newW = f.width * s, newH = f.height * s
        let rx = (p.x - f.origin.x) / f.width                   // 锚点在窗口内的相对位置，缩放后保持不动
        let ry = (p.y - f.origin.y) / f.height
        w.setFrame(NSRect(x: p.x - rx * newW, y: p.y - ry * newH, width: newW, height: newH), display: true)
    }
    override func magnify(with e: NSEvent) {                    // 触控板双指捏合 = 缩放(以光标为锚)
        zoomPin(by: 1 + e.magnification, around: NSEvent.mouseLocation)
    }
    override func smartMagnify(with e: NSEvent) {               // 双指轻点两下 = 恢复原始大小
        guard let w = window, baseSize.width > 0 else { return }
        let c = NSPoint(x: w.frame.midX, y: w.frame.midY)
        w.setFrame(NSRect(x: c.x - baseSize.width / 2, y: c.y - baseSize.height / 2,
                          width: baseSize.width, height: baseSize.height), display: true, animate: true)
    }
}
class PinWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override func constrainFrameRect(_ f: NSRect, to s: NSScreen?) -> NSRect { f }
    override func cancelOperation(_ s: Any?) { NSApp.terminate(nil) }       // ESC 关闭
    init(image: NSImage, at: NSRect) {
        super.init(contentRect: at, styleMask: [.borderless], backing: .buffered, defer: false)
        level = .statusBar; hasShadow = true; backgroundColor = .clear; isOpaque = false
        // 跟随所有空间(含全屏 App 上方)：钉图本来就该悬浮在任何界面之上；
        // 没有 fullScreenAuxiliary 的窗口出现时，macOS 会把用户踢出全屏空间跳回桌面
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let iv = PinView(frame: NSRect(origin: .zero, size: at.size)); iv.image = image; iv.imageScaling = .scaleAxesIndependently
        iv.baseSize = at.size
        contentView = iv
        setFrame(at, display: true)
    }
}

// ===== 截图主窗口（全屏定格层 + 工具栏） =====
func captureToolName(_ symbol: String, fallback: String) -> String {
    let names = ["rectangle": "矩形", "arrow.up.right": "箭头", "pencil.tip": "画笔",
                 "highlighter": "荧光笔", "square.grid.3x3.fill": "马赛克", "textformat": "文字",
                 "eraser": "橡皮擦", "arrow.uturn.backward": "撤销", "arrow.uturn.forward": "重做",
                 "xmark": "取消", "pin": "钉住截图", "square.and.arrow.down": "保存",
                 "doc.on.doc": "复制", "text.viewfinder": "识别文字", "globe": "翻译"]
    return names[symbol] ?? fallback
}

class ShotWindow: NSWindow {
    let shot: ShotView
    let screenFrame: NSRect
    var mainPill: NSView!, subPill: NSView!
    var toolBtns: [Int: NSButton] = [:]
    let tagTool: [Int: Tool] = [1: .rect, 2: .arrow, 3: .pen, 4: .highlighter, 5: .mosaic, 6: .text, 7: .eraser]
    var colorList: [NSColor] = []
    var colorButtons: [AnnotationColorSwatch] = []
    var styleControls: AnnotationStyleControls?
    var pinWin: PinWindow?
    var resultPanel: NSView?
    var resultTextView: NSTextView?
    var resultText = ""
    var translationPanel: ScreenshotTranslationPanel?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ s: Any?) { if !shot.cancelAnnotationEdit() { translationPanel?.stop(); NSApp.terminate(nil) } }

    init(screen: NSScreen, image: NSImage, selectOnly: Bool = false) {
        screenFrame = screen.frame
        shot = ShotView(frame: NSRect(origin: .zero, size: screen.frame.size), image: image)
        super.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        level = .screenSaver; isOpaque = true; backgroundColor = .black; hasShadow = false
        // 允许出现在全屏 App 的空间里：否则在全屏软件里截图，标注界面一打开就把用户踢回桌面空间
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = shot
        shot.selectOnly = selectOnly
        if !selectOnly {
            buildBars()
            shot.onSelChanged = { [weak self] in self?.layoutBars() }
            shot.onStyleChanged = { [weak self] in self?.refreshStyle() }
            shot.onEditStarted = { [weak self] in
                if self?.translationPanel != nil { self?.closeResult() }
            }
        }
        makeFirstResponder(shot)
    }

    func icon(_ sym: String, _ fb: String, _ act: Selector, _ tag: Int = 0, isTool: Bool = false) -> NSButton {
        let b = NSButton(); b.target = self; b.action = act; b.tag = tag
        b.toolTip = captureToolName(sym, fallback: fb)
        if let im = NSImage(systemSymbolName: sym, accessibilityDescription: nil) { b.image = im; b.imagePosition = .imageOnly; b.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular) } else { b.title = fb }
        b.isBordered = false; b.bezelStyle = .regularSquare; b.contentTintColor = .darkGray
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 30).isActive = true; b.heightAnchor.constraint(equalToConstant: 30).isActive = true
        if isTool { toolBtns[tag] = b }
        return b
    }
    func sep() -> NSView { let v = NSBox(); v.boxType = .separator; v.translatesAutoresizingMaskIntoConstraints = false
        v.widthAnchor.constraint(equalToConstant: 1).isActive = true; v.heightAnchor.constraint(equalToConstant: 20).isActive = true; return v }
    func pill(_ items: [NSView]) -> NSView {
        let st = NSStackView(views: items); st.orientation = .horizontal; st.spacing = 7; st.alignment = .centerY
        st.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12); st.layoutSubtreeIfNeeded()
        let sz = st.fittingSize
        let bg = NSView(frame: NSRect(x: 0, y: 0, width: sz.width, height: sz.height))
        bg.wantsLayer = true; bg.layer?.backgroundColor = NSColor.white.cgColor; bg.layer?.cornerRadius = 11
        bg.layer?.shadowColor = NSColor.black.cgColor; bg.layer?.shadowOpacity = 0.25; bg.layer?.shadowRadius = 6; bg.layer?.shadowOffset = .zero
        st.frame = bg.bounds; st.autoresizingMask = [.width, .height]; bg.addSubview(st); return bg
    }
    func buildBars() {
        mainPill = pill([
            icon("rectangle", "▭", #selector(pickTool(_:)), 1, isTool: true),
            icon("arrow.up.right", "↗", #selector(pickTool(_:)), 2, isTool: true),
            icon("pencil.tip", "✏︎", #selector(pickTool(_:)), 3, isTool: true),
            icon("highlighter", "▰", #selector(pickTool(_:)), 4, isTool: true),
            icon("square.grid.3x3.fill", "▦", #selector(pickTool(_:)), 5, isTool: true),
            icon("textformat", "T", #selector(pickTool(_:)), 6, isTool: true),
            icon("eraser", "⌫", #selector(pickTool(_:)), 7, isTool: true),
            sep(), icon("arrow.uturn.backward", "↶", #selector(doUndo)), icon("arrow.uturn.forward", "↷", #selector(doRedo)),
            sep(), icon("xmark", "✕", #selector(doCancel)), icon("pin", "📌", #selector(doPin)),
            icon("square.and.arrow.down", "💾", #selector(doSave)), icon("doc.on.doc", "❐", #selector(doCopy)),
            sep(), icon("text.viewfinder", "字", #selector(doOCR)), icon("globe", "译", #selector(doTranslate)),
        ])
        colorList = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemBlue, .systemPurple, .black, .white]
        let colorNames = ["红色","橙色","黄色","绿色","蓝色","紫色","黑色","白色"]
        var items: [NSView] = colorList.enumerated().map { (i, c) in
            let b = AnnotationColorSwatch(color:c,name:colorNames[i],size:22)
            b.target = self; b.action = #selector(pickColor(_:)); b.tag = i
            b.selected = c.isEqual(shot.color); colorButtons.append(b); return b
        }
        items.append(sep())
        let styles = AnnotationStyleControls(shot:shot); styleControls = styles; items.append(styles)
        subPill = pill(items)
        mainPill.isHidden = true; subPill.isHidden = true
        shot.addSubview(mainPill); shot.addSubview(subPill)
    }
    func layoutBars() {
        if mainPill == nil { return }   // 只选区模式没有工具栏
        guard shot.hasSel else { mainPill.isHidden = true; subPill.isHidden = true; return }
        mainPill.isHidden = false
        let s = shot.sel
        let bw = shot.bounds.width, bh = shot.bounds.height
        var mx = s.midX - mainPill.frame.width/2
        mx = max(8, min(mx, bw - mainPill.frame.width - 8))
        var my = s.maxY + 10                                   // 选区下方（翻转坐标：y 向下）
        if my + mainPill.frame.height + (subPill.isHidden ? 0 : subPill.frame.height) > bh - 6 { my = s.minY - mainPill.frame.height - 10 }
        if my < 6 { my = 6 }
        mainPill.setFrameOrigin(NSPoint(x: mx, y: my))
        let sx = s.midX - subPill.frame.width/2
        subPill.setFrameOrigin(NSPoint(x: max(8, min(sx, bw - subPill.frame.width - 8)), y: my + mainPill.frame.height + 6))
    }
    @objc func pickTool(_ b: NSButton) {
        if translationPanel != nil { closeResult() }
        shot.finishText(); shot.selectedAnnotation = nil
        let t = tagTool[b.tag] ?? .none; shot.tool = t
        makeFirstResponder(shot)
        refreshStyle()
        shot.needsDisplay = true
    }
    func refreshStyle() {
        let t = shot.tool
        for (tag, btn) in toolBtns { btn.contentTintColor = tagTool[tag] == t ? .systemBlue : .darkGray }
        for button in colorButtons { button.selected = button.swatchColor.isEqual(shot.color) }
        subPill.isHidden = !(t == .rect || t == .arrow || t == .pen || t == .highlighter || t == .mosaic || t == .text || (t == .eraser && shot.eraserMode == .partial))
        styleControls?.refresh(); layoutBars()
    }
    @objc func pickColor(_ b: NSButton) { if b.tag < colorList.count { shot.changeColor(colorList[b.tag]) } }
    @objc func doUndo() { if translationPanel != nil { closeResult() }; shot.undo() }
    @objc func doRedo() { if translationPanel != nil { closeResult() }; shot.redo() }
    @objc func doCancel() { translationPanel?.stop(); NSApp.terminate(nil) }
    @objc func doCopy() {
        if let im = shot.result() {
            NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([im])
            if let problem = saveToLibrary(im) {
                orderOut(nil)
                showSaveProblem("已复制，但没能存到「截图收集」", problem)
            }
        }
        NSApp.terminate(nil)
    }
    @objc func doSave() {
        guard let im = shot.result() else { NSApp.terminate(nil); return }
        // 截图画面是全屏的屏保层级，会挡住保存窗口；先把它收起来。
        orderOut(nil)
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel(); panel.nameFieldStringValue = "截图.png"; panel.allowedContentTypes = [.png]
        panel.level = .modalPanel
        if panel.runModal() == .OK, let url = panel.url {
            do {
                guard let png = pngData(im) else { throw NSError(domain: "AIShot", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法生成图片"]) }
                try png.write(to: url, options: .atomic)
            } catch {
                showSaveProblem("保存失败", error.localizedDescription + "\n请换个位置再保存。")
                makeKeyAndOrderFront(nil)            // 回到截图画面，内容不丢，可以重试
                return
            }
        } else {
            makeKeyAndOrderFront(nil)                // 取消保存：回到截图画面继续编辑
            return
        }
        if let problem = saveToLibrary(im) { showSaveProblem("已保存，但没能存到「截图收集」", problem) }
        NSApp.terminate(nil)
    }
    @objc func doPin() {
        guard let im = shot.result() else { return }
        saveToLibrary(im)
        let rectScreen = self.convertToScreen(shot.convert(shot.sel, to: nil))
        self.orderOut(nil)
        let win = PinWindow(image: im, at: rectScreen)
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        self.pinWin = win
    }
    @objc func doOCR() {
        guard let im = shot.result() else { return }
        showResultPanel("⏳ 识别中…")
        runOCR(im) { [weak self] text in self?.updateResult(text.isEmpty ? "（没识别到文字）" : text) }
    }
    @objc func doTranslate() {
        if translationPanel != nil { return }
        guard let im = shot.result() else { return }
        resultPanel?.removeFromSuperview(); resultPanel = nil
        let selection = shot.sel
        let panel = ScreenshotTranslationPanel(image: im, frame: translationFrame(), project: PROJ)
        panel.onClose = { [weak self] in self?.closeResult() }
        panel.onLocate = { [weak self] rects in
            self?.shot.translationRects = rects.map { CGRect(x: selection.minX + $0.minX * selection.width,
                y: selection.minY + $0.minY * selection.height, width: $0.width * selection.width, height: $0.height * selection.height) }
        }
        translationPanel = panel; resultPanel = panel
        shot.readingTranslation = true
        mainPill.isHidden = true; subPill.isHidden = true
        shot.addSubview(panel)
        panel.start()
    }
    func translationFrame() -> CGRect {
        let s = shot.sel, bounds = shot.bounds
        let right = bounds.maxX - s.maxX - 20, left = s.minX - 20
        if max(right, left) >= 340 {
            let width = min(440, max(right, left)), height = min(440, bounds.height - 16)
            let x = right >= left ? s.maxX + 12 : s.minX - width - 12
            return CGRect(x: x, y: max(8, min(s.minY, bounds.height - height - 8)), width: width, height: height)
        }
        let below = bounds.maxY - s.maxY - 20, above = s.minY - 20
        let width = min(560, max(320, s.width), bounds.width - 16)
        let height = min(320, max(180, max(below, above)), bounds.height - 16)
        let x = max(8, min(s.midX - width / 2, bounds.width - width - 8))
        let y = below >= above ? s.maxY + 12 : s.minY - height - 12
        return CGRect(x: x, y: max(8, min(y, bounds.height - height - 8)), width: width, height: height)
    }
    func showResultPanel(_ text: String) {
        translationPanel?.stop(); translationPanel = nil
        shot.readingTranslation = false
        resultPanel?.removeFromSuperview()
        mainPill.isHidden = true; subPill.isHidden = true       // 读结果时先收起工具栏
        let s = shot.sel
        let W: CGFloat = max(320, min(s.width, 560)), H: CGFloat = 180
        let p = NSView()
        p.wantsLayer = true; p.layer?.backgroundColor = NSColor.white.cgColor; p.layer?.cornerRadius = 12
        p.layer?.shadowColor = NSColor.black.cgColor; p.layer?.shadowOpacity = 0.28; p.layer?.shadowRadius = 8; p.layer?.shadowOffset = .zero
        let scroll = NSScrollView(frame: NSRect(x: 12, y: 46, width: W-24, height: H-58))
        scroll.hasVerticalScroller = true; scroll.borderType = .noBorder; scroll.drawsBackground = false
        let tv = NSTextView(frame: scroll.bounds)
        tv.isEditable = false; tv.isSelectable = true; tv.drawsBackground = false
        tv.font = NSFont.systemFont(ofSize: 14); tv.string = text; tv.textContainerInset = NSSize(width: 2, height: 4)
        tv.minSize = NSSize(width: 0, height: 0); tv.maxSize = NSSize(width: 1e7, height: 1e7); tv.isVerticallyResizable = true
        tv.textContainer?.widthTracksTextView = true
        tv.autoresizingMask = [.width]
        scroll.documentView = tv
        p.addSubview(scroll); resultTextView = tv; resultText = text
        let copyB = NSButton(title: "复制", target: self, action: #selector(copyResult)); copyB.bezelStyle = .rounded; copyB.frame = NSRect(x: W-156, y: 9, width: 66, height: 30)
        let closeB = NSButton(title: "关闭", target: self, action: #selector(closeResult)); closeB.bezelStyle = .rounded; closeB.frame = NSRect(x: W-82, y: 9, width: 66, height: 30)
        p.addSubview(copyB); p.addSubview(closeB)
        var px = s.midX - W/2; px = max(8, min(px, shot.bounds.width - W - 8))
        var py = s.maxY + 12
        if py + H > shot.bounds.height - 8 { py = s.minY - H - 12 }       // 下方放不下就放上方
        if py < 8 { py = 8 }
        p.frame = NSRect(x: px, y: py, width: W, height: H)
        shot.addSubview(p); resultPanel = p
    }
    func updateResult(_ text: String) { resultText = text; resultTextView?.string = text }
    @objc func copyResult() {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(resultText, forType: .string)
    }
    @objc func closeResult() {
        translationPanel?.stop(); translationPanel = nil
        resultPanel?.removeFromSuperview(); resultPanel = nil; resultTextView = nil
        shot.translationRects = []
        shot.readingTranslation = false
        makeFirstResponder(shot); layoutBars()
    }
}

// ===== 长图标注编辑器（可滚动窗口 + 固定工具栏） =====
class EditorWindow: NSWindow, NSWindowDelegate {
    var shot: ShotView
    var scrollView: NSScrollView!
    var toolBtns: [Int: NSButton] = [:]
    let tagTool: [Int: Tool] = [1: .rect, 2: .arrow, 3: .pen, 4: .highlighter, 5: .mosaic, 6: .text, 7: .eraser]
    let colorList: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemBlue, .systemPurple, .black, .white]
    var colorButtons: [AnnotationColorSwatch] = []
    let savePath: String
    let origImage: NSImage                                 // 保留原始拼接图(裁剪是非破坏性的)
    var dupes: [(y: Int, off: Int)] = []                   // 可疑接缝列表(从 .dupes 读)
    var dupeChipLabel: NSTextField?                        // "⚠️ N 处可疑" 提示
    var dupeButtons: [NSButton] = []                       // "一键裁/清除标记/逐个review" 按钮
    var styleControls: AnnotationStyleControls?
    var saveButton: NSButton?
    override var canBecomeKey: Bool { true }

    func tbtn(_ sym: String, _ fb: String, _ act: Selector, _ tag: Int = 0, isTool: Bool = false) -> NSButton {
        let b = NSButton(); b.target = self; b.action = act; b.tag = tag
        b.toolTip = captureToolName(sym, fallback: fb)
        if let im = NSImage(systemSymbolName: sym, accessibilityDescription: nil) { b.image = im; b.imagePosition = .imageOnly
            b.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular) } else { b.title = fb }
        b.isBordered = false; b.bezelStyle = .regularSquare; b.contentTintColor = .darkGray
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 30).isActive = true; b.heightAnchor.constraint(equalToConstant: 30).isActive = true
        if isTool { toolBtns[tag] = b }
        return b
    }

    init(image: NSImage, savePath: String) {
        self.savePath = savePath
        self.origImage = image
        let isz = image.size
        shot = ShotView(frame: NSRect(origin: .zero, size: isz), image: image)
        shot.editor = true; shot.hasSel = true; shot.sel = NSRect(origin: .zero, size: isz)
        shot.color = .systemRed; shot.width = 4
        let vis = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let barH: CGFloat = 82
        let minWidth = min(640, vis.width)
        let winW = min(max(isz.width + 4, minWidth), max(minWidth, vis.width * 0.72))
        let winH = min(isz.height + barH, vis.height * 0.92)
        let rect = NSRect(x: vis.midX - winW / 2, y: vis.midY - winH / 2, width: winW, height: winH)
        super.init(contentRect: rect, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        contentMinSize = NSSize(width: minWidth, height: min(240, vis.height))
        title = "长图标注 — 画框 / 打码 / 文字，完成后保存或复制"
        // 长图编辑器也允许叠在全屏 App 的空间上打开，不把用户踢回桌面
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        delegate = self
        let content = NSView(frame: NSRect(origin: .zero, size: rect.size))

        scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: winW, height: winH - barH))
        scrollView.hasVerticalScroller = true; scrollView.hasHorizontalScroller = true
        scrollView.borderType = .noBorder; scrollView.autoresizingMask = [.width, .height]
        scrollView.documentView = shot
        content.addSubview(scrollView)

        // 读 <savePath>.dupes（拼接器写的"可疑接缝位置"列表）
        if let txt = try? String(contentsOfFile: savePath + ".dupes", encoding: .utf8) {
            for line in txt.split(separator: "\n") {
                var y = 0, off = 0
                for tok in line.split(separator: " ") {
                    let parts = tok.split(separator: "=")
                    if parts.count == 2, let v = Int(parts[1]) {
                        if parts[0] == "y" { y = v } else if parts[0] == "off" { off = v }
                    }
                }
                if off > 0 { dupes.append((y, off)) }
            }
            shot.dupes = dupes.map { ($0.y, $0.off) }       // ShotView 画橙色横线在这些 y 位置
            shot.needsDisplay = true
        }

        var items: [NSView] = [
            tbtn("rectangle", "▭", #selector(pickTool(_:)), 1, isTool: true),
            tbtn("arrow.up.right", "↗", #selector(pickTool(_:)), 2, isTool: true),
            tbtn("pencil.tip", "✏︎", #selector(pickTool(_:)), 3, isTool: true),
            tbtn("highlighter", "▰", #selector(pickTool(_:)), 4, isTool: true),
            tbtn("square.grid.3x3.fill", "▦", #selector(pickTool(_:)), 5, isTool: true),
            tbtn("textformat", "T", #selector(pickTool(_:)), 6, isTool: true),
            tbtn("eraser", "⌫", #selector(pickTool(_:)), 7, isTool: true),
        ]
        let colorNames = ["红色","橙色","黄色","绿色","蓝色","紫色","黑色","白色"]
        for (i, c) in colorList.enumerated() {
            let b = AnnotationColorSwatch(color:c,name:colorNames[i],size:20)
            b.target = self; b.action = #selector(pickColor(_:)); b.tag = i
            b.selected = c.isEqual(shot.color); colorButtons.append(b); items.append(b)
        }
        var secondary: [NSView] = []
        let styles = AnnotationStyleControls(shot:shot); styleControls = styles; secondary.append(styles)
        items.append(tbtn("arrow.uturn.backward", "↶", #selector(doUndo)))
        items.append(tbtn("arrow.uturn.forward", "↷", #selector(doRedo)))
        // ===== 可疑接缝相关按钮（仅在 .dupes 非空时显示） =====
        if !dupes.isEmpty {
            let sep = NSBox(); sep.boxType = .separator; sep.translatesAutoresizingMaskIntoConstraints = false
            sep.widthAnchor.constraint(equalToConstant: 1).isActive = true
            sep.heightAnchor.constraint(equalToConstant: 20).isActive = true
            secondary.append(sep)
            let chip = NSTextField(labelWithString: "⚠️ \(dupes.count) 处可能叠")
            chip.font = .boldSystemFont(ofSize: 12); chip.textColor = .systemOrange
            secondary.append(chip); dupeChipLabel = chip
            let trimAll = NSButton(title: "一键裁全部", target: self, action: #selector(doTrimAll))
            trimAll.bezelStyle = .rounded; trimAll.contentTintColor = .systemOrange
            let clearMark = NSButton(title: "清除标记", target: self, action: #selector(doClearMarks))
            clearMark.bezelStyle = .rounded
            secondary.append(trimAll); secondary.append(clearMark)
            dupeButtons = [trimAll, clearMark]
        }
        let saveB = NSButton(title: "✓ 保存", target: self, action: #selector(doSave)); saveB.bezelStyle = .rounded; saveB.keyEquivalent = "\r"
        saveButton = saveB
        let copyB = NSButton(title: "复制", target: self, action: #selector(doCopy)); copyB.bezelStyle = .rounded
        secondary.append(saveB); secondary.append(copyB)
        let primaryRow = NSStackView(views: items)
        let secondaryRow = NSStackView(views: secondary)
        for row in [primaryRow, secondaryRow] {
            row.orientation = .horizontal; row.spacing = 6; row.alignment = .centerY
        }
        let st = NSStackView(views: [primaryRow, secondaryRow])
        st.orientation = .vertical; st.spacing = 4; st.alignment = .leading
        st.translatesAutoresizingMaskIntoConstraints = false
        let bar = NSView(frame: NSRect(x: 0, y: winH - barH, width: winW, height: barH))
        bar.wantsLayer = true; bar.layer?.backgroundColor = NSColor(white: 0.96, alpha: 1).cgColor
        bar.autoresizingMask = [.width, .minYMargin]
        bar.addSubview(st)
        NSLayoutConstraint.activate([st.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
                                     st.centerYAnchor.constraint(equalTo: bar.centerYAnchor)])
        content.addSubview(bar)
        contentView = content
        shot.onStyleChanged = { [weak self] in self?.refreshStyle() }
        makeFirstResponder(shot)
        DispatchQueue.main.async { [weak self] in self?.shot.scroll(NSPoint(x: 0, y: 0)) }   // 滚到顶部
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc func pickTool(_ b: NSButton) {
        shot.finishText(); shot.selectedAnnotation = nil
        shot.tool = tagTool[b.tag] ?? .none
        makeFirstResponder(shot)
        refreshStyle(); shot.needsDisplay = true
    }
    func refreshStyle() {
        for (tag, btn) in toolBtns { btn.contentTintColor = tagTool[tag] == shot.tool ? .systemBlue : .darkGray }
        for button in colorButtons { button.selected = button.swatchColor.isEqual(shot.color) }
        styleControls?.refresh(); saveButton?.keyEquivalent = shot.textEditor == nil ? "\r" : ""
    }
    @objc func pickColor(_ b: NSButton) { if b.tag < colorList.count { shot.changeColor(colorList[b.tag]) } }
    @objc func doUndo() { shot.undo() }
    @objc func doRedo() { shot.redo() }
    func writeResult() throws {
        guard let im = shot.result(), let t = im.tiffRepresentation, let bmp = NSBitmapImageRep(data: t),
              let png = bmp.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "AIShot", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法生成图片，请检查选区后重试。"])
        }
        try png.write(to: URL(fileURLWithPath: savePath), options: .atomic)
    }
    // 关窗口（左上角红点或 Esc）：有标注先确认；关掉后结束程序，不在后台留着占内存。
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        shot.finishText()
        if shot.anns.isEmpty { return true }
        let alert = NSAlert()
        alert.messageText = "放弃未保存的标注？"
        alert.informativeText = "关闭后，这次画的标注不会保存；拼好的长图仍在「截图收集」里。"
        alert.addButton(withTitle: "继续编辑")
        alert.addButton(withTitle: "放弃并关闭")
        return alert.runModal() == .alertSecondButtonReturn
    }
    func windowWillClose(_ notification: Notification) {
        #if !SHOT_CORE_TEST
        NSApp.terminate(nil)
        #endif
    }
    @objc func doSave() {
        do { try writeResult() }
        catch {
            let alert = NSAlert()
            alert.messageText = "保存失败，编辑内容已保留"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "确定")
            alert.beginSheetModal(for: self)
            return
        }
        // 顺手把 .dupes 临时文件清理掉
        try? FileManager.default.removeItem(atPath: savePath + ".dupes")
        NSApp.terminate(nil)
    }
    @objc func doCopy() {
        if let im = shot.result() { NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([im]) }
        try? FileManager.default.removeItem(atPath: savePath + ".dupes")
        NSApp.terminate(nil)
    }

    // 把所有标记位置的重复段从图里裁掉，重建 ShotView
    @objc func doTrimAll() {
        if dupes.isEmpty { return }
        shot.finishText()
        guard let cg = origImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        let isz = origImage.size
        let imgW = cg.width, imgH = cg.height
        let scaleY = Double(imgH) / Double(isz.height)         // points → pixels
        // 计算要裁的像素行范围(按 origImage 当前 image-points 坐标转 cg-pixel 坐标)
        var dropRanges: [(Int, Int)] = []
        for d in dupes {
            let yPx = Int(Double(d.y) * scaleY)
            let offPx = Int(Double(d.off) * scaleY)
            dropRanges.append((yPx, min(imgH, yPx + offPx)))
        }
        // 用 NSBitmapImageRep 重新拼图，跳过这些 ranges
        let totalCut = dropRanges.reduce(0) { $0 + ($1.1 - $1.0) }
        let newH = imgH - totalCut
        let bpr = imgW * 4
        guard let newRep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: imgW, pixelsHigh: newH, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let dst = newRep.bitmapData else { return }
        // 把原图按行拷贝到新 rep，跳过 dropRanges
        var srcBuf = [UInt8](repeating: 0, count: bpr * imgH)
        srcBuf.withUnsafeMutableBufferPointer { sbp in
            let srcPtr = sbp.baseAddress!
            let ctx = CGContext(data: srcPtr, width: imgW, height: imgH, bitsPerComponent: 8, bytesPerRow: bpr,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: imgW, height: imgH))   // CG 缓冲：row0=底
            let newBpr = newRep.bytesPerRow
            var dstTopY = 0
            for srcTopY in 0..<imgH {
                var skip = false
                for r in dropRanges where srcTopY >= r.0 && srcTopY < r.1 { skip = true; break }
                if skip { continue }
                let srcBufRow = imgH - 1 - srcTopY               // top-y 转 CG buf 行(row0=底)
                let dstBufRow = newH - 1 - dstTopY
                memcpy(dst.advanced(by: dstBufRow * newBpr), srcPtr.advanced(by: srcBufRow * bpr), min(bpr, newBpr))
                dstTopY += 1
            }
        }
        guard let newCG = newRep.cgImage else { return }
        let newImg = NSImage(cgImage: newCG, size: NSSize(width: Double(imgW) / scaleY, height: Double(newH) / scaleY))
        // 用新图重建 ShotView（用户的现有标注会丢失——但截图刚出来一般没标注；如果有，已记于 anns 也会丢，对此提示）
        let newShot = ShotView(frame: NSRect(origin: .zero, size: newImg.size), image: newImg)
        newShot.editor = true; newShot.hasSel = true; newShot.sel = NSRect(origin: .zero, size: newImg.size)
        newShot.color = shot.color; newShot.width = shot.width; newShot.tool = shot.tool
        newShot.textFontSize = shot.textFontSize; newShot.textBold = shot.textBold
        newShot.anns = shot.anns                              // 保留已有标注(虽然 y 坐标可能错位，但保险起见)
        scrollView.documentView = newShot
        shot = newShot
        styleControls?.shot = shot
        shot.onStyleChanged = { [weak self] in self?.refreshStyle() }
        makeFirstResponder(shot); refreshStyle()
        // 清掉 dupes 标记
        dupes = []
        for b in dupeButtons { b.isHidden = true }
        dupeChipLabel?.stringValue = "✓ 已裁掉所有标记"
        dupeChipLabel?.textColor = .systemGreen
    }

    @objc func doClearMarks() {
        dupes = []
        shot.dupes = []; shot.needsDisplay = true
        for b in dupeButtons { b.isHidden = true }
        dupeChipLabel?.stringValue = "标记已清除"
        dupeChipLabel?.textColor = .secondaryLabelColor
    }
}

// ===== 启动 =====
class AppDelegate: NSObject, NSApplicationDelegate {
    var win: ShotWindow?
    var editWin: EditorWindow?
    var pinWin: PinWindow?
    func applicationDidFinishLaunching(_ n: Notification) {
        let args = CommandLine.arguments
        // 自动化验证用：--pintest <png> 钉出图片→程序化缩放两次→恢复原始大小，逐步打印窗口 frame 后退出
        if let i = args.firstIndex(of: "--pintest"), i+1 < args.count, let img = NSImage(contentsOfFile: args[i+1]) {
            let at = NSRect(x: 600, y: 400, width: 400, height: 300)
            let w = PinWindow(image: img, at: at)
            w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); self.pinWin = w
            let pv = w.contentView as! PinView
            func fr(_ tag: String) { let f = w.frame; print("\(tag): x=\(Int(f.origin.x)) y=\(Int(f.origin.y)) w=\(Int(f.width)) h=\(Int(f.height))") }
            fr("初始")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                pv.zoomPin(by: 1.5, around: NSPoint(x: at.midX, y: at.midY)); fr("放大1.5x(中心锚)")
                pv.zoomPin(by: 0.4, around: NSPoint(x: at.midX, y: at.midY)); fr("缩小0.4x(中心锚)")
                pv.zoomPin(by: 0.01, around: NSPoint(x: at.midX, y: at.midY)); fr("极限缩小(应被钳住)")
                pv.zoomPin(by: 999, around: NSPoint(x: at.midX, y: at.midY)); fr("极限放大(应被钳住)")
                pv.smartMagnify(with: NSEvent())
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { fr("双指双击恢复"); NSApp.terminate(nil) }
            }
            return
        }
        if let i = args.firstIndex(of: "--edit"), i+1 < args.count, FileManager.default.fileExists(atPath: args[i+1]),
           let img = NSImage(contentsOfFile: args[i+1]) {
            let w = EditorWindow(image: img, savePath: args[i+1])
            w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); self.editWin = w
            return
        }
        var path: String?
        if let i = args.firstIndex(of: "--shot"), i+1 < args.count { path = args[i+1] }
        guard let pth = path, FileManager.default.fileExists(atPath: pth), let img = NSImage(contentsOfFile: pth) else { NSApp.terminate(nil); return }
        let m = NSEvent.mouseLocation
        var scr = NSScreen.screens.first(where: { NSMouseInRect(m, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens[0]
        // Hammerspoon 传来被截的那块屏幕（左上角为原点的坐标）；按它选屏，避免鼠标已移到别的屏幕时画面错位。
        if let i = args.firstIndex(of: "--screen"), i+1 < args.count, let primary = NSScreen.screens.first {
            let v = args[i+1].split(separator: ",").compactMap { Double($0) }
            if v.count == 4 {
                let target = NSRect(x: v[0], y: primary.frame.maxY - v[1] - v[3], width: v[2], height: v[3])
                if let match = NSScreen.screens.first(where: { abs($0.frame.minX - target.minX) < 2 && abs($0.frame.minY - target.minY) < 2
                    && abs($0.frame.width - target.width) < 2 && abs($0.frame.height - target.height) < 2 }) { scr = match }
            }
        }
        let w = ShotWindow(screen: scr, image: img, selectOnly: args.contains("--selectonly"))
        // ⌥A 检测取景：Hammerspoon 已用精准检测选好区域，这里直接预选中那块，跳过框选、直达标注/提字/翻译/钉图
        if let i = args.firstIndex(of: "--presel"), i+1 < args.count {
            let p = args[i+1].split(separator: ",").compactMap { Double($0) }
            if p.count == 4 { w.shot.sel = CGRect(x: p[0], y: p[1], width: p[2], height: p[3]); w.shot.hasSel = true; w.shot.onSelChanged?() }
        }
        w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); self.win = w
        #if SHOT_ENTRY_TEST
        ShotEntrySmoke.run(w)
        #endif
    }
}

// 复制图片到剪贴板模式（供收集架"复制"用）
if CommandLine.arguments.contains("--copy") {
    if let i = CommandLine.arguments.firstIndex(of: "--copy"), i + 1 < CommandLine.arguments.count,
       let img = NSImage(contentsOfFile: CommandLine.arguments[i + 1]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([img])
    }
    exit(0)
}

// 移到废纸篓模式（不弹界面，供截图收集架删除用）
if CommandLine.arguments.contains("--trash") {
    let fm = FileManager.default
    // 只允许删除「截图收集」「录屏收集」里的文件，避免被别的程序借用来删任意文件。
    let allowed = ["Pictures/截图收集", "Movies/录屏收集"].map {
        URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent($0)).resolvingSymlinksInPath().path }
    for p in CommandLine.arguments.dropFirst() where p != "--trash" {
        let url = URL(fileURLWithPath: p)
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        guard allowed.contains(parent), fm.fileExists(atPath: p) else { continue }
        try? fm.trashItem(at: url, resultingItemURL: nil)
    }
    exit(0)
}

// OCR 命令行模式：供 Hammerspoon 的实时选区翻译循环复用 Vision 识别能力。
if CommandLine.arguments.contains("--ocr-json") {
    if let i = CommandLine.arguments.firstIndex(of: "--ocr-json"), i + 1 < CommandLine.arguments.count,
       let img = NSImage(contentsOfFile: CommandLine.arguments[i + 1]) {
        print(ocrJSON(img))
    } else {
        print("[]")
    }
    exit(0)
}

if CommandLine.arguments.contains("--ocr") {
    if let i = CommandLine.arguments.firstIndex(of: "--ocr"), i + 1 < CommandLine.arguments.count,
       let img = NSImage(contentsOfFile: CommandLine.arguments[i + 1]) {
        print(ocrText(img))
    }
    exit(0)
}

let app = NSApplication.shared
#if SHOT_CORE_TEST
ShotCoreTests.run()
#else
let delegate = AppDelegate()
app.delegate = delegate
// .accessory(辅助应用)：仍可激活、窗口仍可接键盘，但不进 Dock/⌘Tab，
// 更关键的是激活时 macOS 不会把用户切出全屏 App 的空间(.regular 会——"全屏里截图跳回桌面"的根因)
app.setActivationPolicy(.accessory)
app.run()
#endif
