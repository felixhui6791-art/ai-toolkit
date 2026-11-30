import Cocoa

struct AnnotationTextLayout {
    let storage: NSTextStorage
    let manager: NSLayoutManager
    let container: NSTextContainer
    init(text: String, width: CGFloat, attributes: [NSAttributedString.Key: Any]) {
        storage = NSTextStorage(string:text,attributes:attributes)
        manager = NSLayoutManager()
        container = NSTextContainer(containerSize:NSSize(width:width,height:.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(manager); manager.addTextContainer(container)
        manager.ensureLayout(for:container)
    }
}

final class AnnotationTextView: NSTextView {
    var finish: ((Bool) -> Void)?
    override func keyDown(with event: NSEvent) {
        if !hasMarkedText() {
            if event.keyCode == 53 { finish?(false); return }
            if (event.keyCode == 36 || event.keyCode == 76) && event.modifierFlags.contains(.command) {
                finish?(true); return
            }
        }
        super.keyDown(with: event)
    }
    override func rightMouseDown(with event: NSEvent) { finish?(true) }
}

extension ShotView {
    func rectBetween(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x,b.x), y: min(a.y,b.y), width: abs(a.x-b.x), height: abs(a.y-b.y))
    }
    func constrainedEndpoint(from a: CGPoint, to b: CGPoint, tool: Tool, constrained: Bool) -> CGPoint {
        guard constrained else { return b }
        let dx = b.x-a.x, dy = b.y-a.y
        if tool == .rect {
            let side = max(abs(dx),abs(dy))
            return CGPoint(x: a.x+(dx < 0 ? -side : side), y: a.y+(dy < 0 ? -side : side))
        }
        if tool == .arrow {
            let angle = (atan2(dy,dx)/(.pi/4)).rounded()*(.pi/4), length = hypot(dx,dy)
            return CGPoint(x: a.x+cos(angle)*length, y: a.y+sin(angle)*length)
        }
        return b
    }
    func updateShape(to point: CGPoint, constrained: Bool) {
        guard var a = cur, a.tool == .rect || a.tool == .arrow else { return }
        a.p1 = constrainedEndpoint(from: a.p0, to: point, tool: a.tool, constrained: constrained)
        a.rect = rectBetween(a.p0,a.p1); cur = a
    }
    func textAttributes(_ a: Annotation, scale: CGFloat = 1) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byWordWrapping
        return [.font: NSFont.systemFont(ofSize: a.fontSize*scale, weight: a.bold ? .bold : .regular),
                .foregroundColor: a.color, .paragraphStyle: paragraph]
    }
    func textBounds(_ a: Annotation) -> CGRect {
        let layout = AnnotationTextLayout(text:a.text,width:a.textWidth,attributes:textAttributes(a))
        let size = layout.manager.usedRect(for:layout.container).size
        return CGRect(origin: a.p0, size: NSSize(width: max(1,ceil(size.width)), height: max(a.fontSize+4,ceil(size.height))))
    }
    func drawTextAnnotation(_ a: Annotation) {
        let layout = AnnotationTextLayout(text:a.text,width:a.textWidth*rScale,attributes:textAttributes(a,scale:rScale))
        let range = layout.manager.glyphRange(for:layout.container)
        layout.manager.drawBackground(forGlyphRange:range,at:sclP(a.p0))
        layout.manager.drawGlyphs(forGlyphRange:range,at:sclP(a.p0))
    }
    func annotationBounds(_ a: Annotation) -> CGRect {
        if a.tool == .text { return textBounds(a) }
        if a.tool == .arrow { return rectBetween(a.p0,a.p1) }
        return a.rect
    }
    func annotationHandles(_ a: Annotation) -> [(Handle,CGPoint)] {
        if a.tool == .arrow { return [(.tl,a.p0),(.br,a.p1)] }
        guard a.tool == .rect else { return [] }
        let r = a.rect
        return [(.tl,CGPoint(x:r.minX,y:r.minY)),(.tr,CGPoint(x:r.maxX,y:r.minY)),
                (.bl,CGPoint(x:r.minX,y:r.maxY)),(.br,CGPoint(x:r.maxX,y:r.maxY)),
                (.t,CGPoint(x:r.midX,y:r.minY)),(.b,CGPoint(x:r.midX,y:r.maxY)),
                (.l,CGPoint(x:r.minX,y:r.midY)),(.r,CGPoint(x:r.maxX,y:r.midY))]
    }
    func drawAnnotationSelection() {
        guard textEditor == nil, let i = selectedAnnotation, anns.indices.contains(i) else { return }
        let a = anns[i]
        if a.tool == .text {
            NSColor.systemBlue.setStroke()
            let path = NSBezierPath(rect: textBounds(a).insetBy(dx:-3,dy:-3)); path.lineWidth = 1
            path.setLineDash([3,3], count:2, phase:0); path.stroke()
        }
        for (_,point) in annotationHandles(a) {
            let path = NSBezierPath(ovalIn: CGRect(x:point.x-4,y:point.y-4,width:8,height:8))
            NSColor.white.setFill(); path.fill(); NSColor.systemBlue.setStroke(); path.lineWidth = 1; path.stroke()
        }
    }
    func selectAnnotation(_ index: Int) {
        guard anns.indices.contains(index) else { return }
        selectedAnnotation = index
        let a = anns[index]; tool = a.tool; color = a.color; width = a.width
        if a.tool == .text { textFontSize = a.fontSize; textBold = a.bold }
        onStyleChanged?(); needsDisplay = true
    }
    func beginAnnotationEdit(at point: CGPoint, clicks: Int) -> Bool {
        var index: Int?, handle: Handle = .move
        if let i = selectedAnnotation, anns.indices.contains(i),
           let found = annotationHandles(anns[i]).first(where: { hypot($0.1.x-point.x,$0.1.y-point.y) <= 7 }) {
            index = i; handle = found.0
        }
        if index == nil {
            index = anns.indices.reversed().first { [.rect,.arrow,.text].contains(anns[$0].tool) && hit(anns[$0],point) }
        }
        guard let i = index else { return false }
        selectAnnotation(i)
        if anns[i].tool == .text && clicks >= 2 { startText(at: anns[i].p0, index: i); return true }
        originalAnnotation = anns[i]; annotationUndoPushed = false; annotationPreviousRedo = redoStack
        dragMouse = point; dragHandle = handle; mode = .editingAnnotation
        return true
    }
    func updateAnnotationEdit(to point: CGPoint, constrained: Bool) {
        guard let i = selectedAnnotation, anns.indices.contains(i), let original = originalAnnotation else { return }
        var a = original
        if dragHandle == .move {
            let limit = editor ? bounds : sel, r = annotationBounds(original)
            let dx = min(max(point.x-dragMouse.x,limit.minX-r.minX),max(limit.minX-r.minX,limit.maxX-r.maxX))
            let dy = min(max(point.y-dragMouse.y,limit.minY-r.minY),max(limit.minY-r.minY,limit.maxY-r.maxY))
            a.rect = original.rect.offsetBy(dx:dx,dy:dy)
            a.p0 = CGPoint(x:original.p0.x+dx,y:original.p0.y+dy); a.p1 = CGPoint(x:original.p1.x+dx,y:original.p1.y+dy)
        } else if a.tool == .rect {
            a.rect = resize(original.rect,dragHandle,point)
            if constrained && [.tl,.tr,.bl,.br].contains(dragHandle) {
                let opposite = CGPoint(x: [.tl,.bl].contains(dragHandle) ? original.rect.maxX : original.rect.minX,
                                       y: [.tl,.tr].contains(dragHandle) ? original.rect.maxY : original.rect.minY)
                a.rect = rectBetween(opposite,constrainedEndpoint(from:opposite,to:point,tool:.rect,constrained:true))
            }
        } else if a.tool == .arrow {
            if dragHandle == .tl { a.p0 = constrainedEndpoint(from:original.p1,to:point,tool:.arrow,constrained:constrained) }
            else { a.p1 = constrainedEndpoint(from:original.p0,to:point,tool:.arrow,constrained:constrained) }
        }
        guard a.rect != anns[i].rect || a.p0 != anns[i].p0 || a.p1 != anns[i].p1 else { return }
        if !annotationUndoPushed { pushUndo(); annotationUndoPushed = true }
        anns[i] = a; needsDisplay = true
    }
    func changeColor(_ value: NSColor) {
        color = value
        if let text = textEditor { text.textColor = value; text.insertionPointColor = value }
        else if let i = selectedAnnotation, anns.indices.contains(i), !anns[i].color.isEqual(value) {
            pushUndo(); anns[i].color = value
        }
        needsDisplay = true; onStyleChanged?(); focusAnnotationCanvas()
    }
    func changeWidth(_ value: CGFloat) {
        if tool == .eraser && eraserMode == .partial { eraserWidth = value*6 }
        else if tool == .mosaic { mosaicWidth = value <= 2 ? 18 : (value <= 4 ? 32 : 56) }
        else {
            width = value
            if let i = selectedAnnotation, anns.indices.contains(i), anns[i].tool != .text, anns[i].width != value {
                pushUndo(); anns[i].width = value
            }
        }
        needsDisplay = true; onStyleChanged?(); focusAnnotationCanvas()
    }
    func changeFont(size: CGFloat? = nil, bold: Bool? = nil) {
        textFontSize = min(144,max(8,size ?? textFontSize)); textBold = bold ?? textBold
        if let text = textEditor {
            text.font = NSFont.systemFont(ofSize:textFontSize,weight:textBold ? .bold : .regular)
            resizeTextEditor()
        } else if let i = selectedAnnotation, anns.indices.contains(i), anns[i].tool == .text,
                  anns[i].fontSize != textFontSize || anns[i].bold != textBold {
            pushUndo(); anns[i].fontSize = textFontSize; anns[i].bold = textBold
        }
        needsDisplay = true; onStyleChanged?(); focusAnnotationCanvas()
    }
    func focusAnnotationCanvas() {
        if let text = textEditor { window?.makeFirstResponder(text) }
        else { window?.makeFirstResponder(self) }
    }
    func startText(at point: CGPoint, index: Int? = nil) {
        finishText()
        editingTextIndex = index
        let limit = editor ? bounds : sel
        let old = index.flatMap { anns.indices.contains($0) ? anns[$0] : nil }
        if let old = old { textFontSize = old.fontSize; textBold = old.bold; color = old.color }
        textOrigin = old?.p0 ?? CGPoint(x:min(max(point.x,limit.minX),max(limit.minX,limit.maxX-60)),
                                      y:min(max(point.y,limit.minY),max(limit.minY,limit.maxY-textFontSize-8)))
        let available = max(20,limit.maxX-textOrigin.x)
        let text = AnnotationTextView(frame: CGRect(origin:textOrigin,size:NSSize(width:min(old?.textWidth ?? 320,available),height:textFontSize+8)))
        text.isRichText = false; text.importsGraphics = false; text.allowsUndo = true
        text.drawsBackground = false; text.isHorizontallyResizable = false; text.isVerticallyResizable = false
        text.textContainerInset = .zero; text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.widthTracksTextView = true; text.textContainer?.heightTracksTextView = false
        text.textContainer?.containerSize.height = .greatestFiniteMagnitude
        text.font = NSFont.systemFont(ofSize:textFontSize,weight:textBold ? .bold : .regular)
        text.textColor = color; text.insertionPointColor = color; text.string = old?.text ?? ""
        var style = Annotation(tool:.text,color:color,width:width); style.fontSize = textFontSize; style.bold = textBold
        text.typingAttributes = textAttributes(style)
        text.textStorage?.setAttributedString(NSAttributedString(string:text.string,attributes:textAttributes(style)))
        text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false
        text.delegate = self; text.setAccessibilityLabel("标注文字")
        text.wantsLayer = true; text.layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.65).cgColor
        text.layer?.borderWidth = 1
        text.finish = { [weak self] commit in self?.finishText(commit:commit) }
        textEditor = text; selectedAnnotation = index; tool = .text; mode = .idle
        addSubview(text); resizeTextEditor(); window?.makeFirstResponder(text)
        text.setSelectedRange(NSRange(location:(text.string as NSString).length,length:0))
        needsDisplay = true; onStyleChanged?()
    }
    func resizeTextEditor() {
        guard let text = textEditor, let container = text.textContainer, let layout = text.layoutManager else { return }
        layout.ensureLayout(for:container)
        let limit = editor ? bounds : sel
        text.setFrameSize(NSSize(width:text.frame.width,height:min(max(textFontSize+8,ceil(layout.usedRect(for:container).height)+4),max(textFontSize+8,limit.maxY-textOrigin.y))))
    }
    func textDidChange(_ notification: Notification) { resizeTextEditor() }
    func finishText(commit: Bool = true) {
        guard let text = textEditor else { return }
        let index = editingTextIndex
        textEditor = nil; editingTextIndex = nil; text.delegate = nil; text.finish = nil
        let value = text.string
        if commit {
            if value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                if let i = index, anns.indices.contains(i) { pushUndo(); anns.remove(at:i); selectedAnnotation = nil }
            } else {
                var a = Annotation(tool:.text,color:color,width:width)
                a.text = value; a.p0 = textOrigin; a.fontSize = textFontSize; a.bold = textBold; a.textWidth = text.frame.width
                if let i = index, anns.indices.contains(i) {
                    let old = anns[i]
                    if old.text != a.text || old.fontSize != a.fontSize || old.bold != a.bold || !old.color.isEqual(a.color) || old.textWidth != a.textWidth {
                        pushUndo(); anns[i] = a
                    }
                    selectedAnnotation = i
                } else { pushUndo(); anns.append(a); selectedAnnotation = anns.count-1 }
            }
        }
        text.removeFromSuperview()
        if !commit, let i = index, anns.indices.contains(i) { selectAnnotation(i) }
        window?.makeFirstResponder(self); needsDisplay = true; onStyleChanged?()
    }
    @discardableResult func cancelAnnotationEdit() -> Bool {
        if textEditor != nil { finishText(commit:false); return true }
        if mode == .editingAnnotation, let i = selectedAnnotation, let original = originalAnnotation, anns.indices.contains(i) {
            anns[i] = original
            if annotationUndoPushed { _ = undoStack.popLast(); redoStack = annotationPreviousRedo }
            mode = .idle; originalAnnotation = nil; annotationUndoPushed = false; needsDisplay = true; return true
        }
        if cur != nil { cur = nil; mode = .idle; _ = undoStack.popLast(); needsDisplay = true; return true }
        if selectedAnnotation != nil { selectedAnnotation = nil; needsDisplay = true; onStyleChanged?(); return true }
        return false
    }
    func handleAnnotationKey(_ event: NSEvent) -> Bool {
        if event.keyCode == 53 { return cancelAnnotationEdit() }
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers?.lowercased() == "z" {
            event.modifierFlags.contains(.shift) ? redo() : undo(); return true
        }
        guard let i = selectedAnnotation, anns.indices.contains(i) else { return false }
        if event.keyCode == 51 || event.keyCode == 117 {
            pushUndo(); anns.remove(at:i); selectedAnnotation = nil; needsDisplay = true; onStyleChanged?(); return true
        }
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        let offsets: [UInt16:CGPoint] = [123:CGPoint(x:-step,y:0),124:CGPoint(x:step,y:0),125:CGPoint(x:0,y:step),126:CGPoint(x:0,y:-step)]
        if let delta = offsets[event.keyCode] {
            originalAnnotation = anns[i]; dragMouse = .zero; dragHandle = .move; annotationUndoPushed = false
            updateAnnotationEdit(to:delta,constrained:false); originalAnnotation = nil; annotationUndoPushed = false; return true
        }
        return false
    }
}

final class AnnotationColorSwatch: NSButton {
    let swatchColor: NSColor
    var selected = false { didSet { needsDisplay = true } }
    init(color: NSColor, name: String, size: CGFloat) {
        swatchColor = color
        super.init(frame:NSRect(x:0,y:0,width:size,height:size))
        title = ""; isBordered = false; refusesFirstResponder = true
        toolTip = name; setAccessibilityLabel(name)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant:size).isActive = true
        heightAnchor.constraint(equalToConstant:size).isActive = true
    }
    required init?(coder:NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn:bounds.insetBy(dx:3,dy:3))
        swatchColor.setFill(); circle.fill()
        NSColor.gray.withAlphaComponent(0.55).setStroke(); circle.lineWidth = 0.7; circle.stroke()
        if selected || isHighlighted {
            NSColor.systemBlue.setStroke()
            let ring = NSBezierPath(ovalIn:bounds.insetBy(dx:0.8,dy:0.8)); ring.lineWidth = 1.5; ring.stroke()
        }
    }
}

final class AnnotationStyleControls: NSView {
    weak var shot: ShotView?
    private let widths = NSSegmentedControl(labels:["2","4","8"], trackingMode:.selectOne, target:nil, action:nil)
    private let sizes = NSPopUpButton(frame:.zero,pullsDown:false)
    private let bold = NSButton()
    init(shot: ShotView) {
        self.shot = shot
        super.init(frame:NSRect(x:0,y:0,width:130,height:30))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant:130).isActive = true; heightAnchor.constraint(equalToConstant:30).isActive = true
        widths.frame = NSRect(x:0,y:2,width:130,height:26); widths.toolTip = "线条粗细"
        widths.target = self; widths.action = #selector(pickWidth)
        sizes.frame = NSRect(x:0,y:1,width:94,height:28); sizes.toolTip = "文字大小"
        sizes.addItems(withTitles:["12","16","20","24","28","32","40","48","64","96","144"])
        sizes.target = self; sizes.action = #selector(pickSize)
        bold.frame = NSRect(x:100,y:1,width:30,height:28); bold.setButtonType(.toggle); bold.bezelStyle = .rounded
        bold.image = NSImage(systemSymbolName:"bold",accessibilityDescription:"加粗"); bold.toolTip = "加粗"
        bold.target = self; bold.action = #selector(pickBold)
        [widths,sizes,bold].forEach(addSubview); refresh()
    }
    required init?(coder:NSCoder) { fatalError() }
    func refresh() {
        guard let shot = shot else { return }
        let text = shot.tool == .text
        widths.isHidden = text; sizes.isHidden = !text; bold.isHidden = !text
        let value = String(Int(shot.textFontSize))
        if sizes.item(withTitle:value) == nil { sizes.addItem(withTitle:value) }
        sizes.selectItem(withTitle:value); bold.state = shot.textBold ? .on : .off
        let valueWidth = shot.tool == .mosaic ? (shot.mosaicWidth <= 18 ? 2 : (shot.mosaicWidth <= 32 ? 4 : 8))
            : (shot.tool == .eraser ? shot.eraserWidth/6 : shot.width)
        widths.selectedSegment = valueWidth <= 2 ? 0 : (valueWidth <= 4 ? 1 : 2)
    }
    @objc private func pickWidth() { if (0..<3).contains(widths.selectedSegment) { shot?.changeWidth([2,4,8][widths.selectedSegment]) } }
    @objc private func pickSize() { if let size = Double(sizes.titleOfSelectedItem ?? "") { shot?.changeFont(size:CGFloat(size)) } }
    @objc private func pickBold() { shot?.changeFont(bold:bold.state == .on) }
}
