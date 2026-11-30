import Cocoa

enum AnnotationEditingTests {
    static func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a-b) < 0.01 }
    static func key(_ code: UInt16, _ chars: String = "", _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,
            windowNumber:0,context:nil,characters:chars,charactersIgnoringModifiers:chars,isARepeat:false,keyCode:code)!
    }
    static func mouse(_ type: NSEvent.EventType, _ point: CGPoint, _ clicks: Int = 1,
                      _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.mouseEvent(with:type,location:point,modifierFlags:flags,timestamp:0,
            windowNumber:0,context:nil,eventNumber:0,clickCount:clicks,pressure:1)!
    }
    static func run() {
        let image = NSImage(size:NSSize(width:800,height:600))
        image.lockFocus(); NSColor.white.setFill(); NSRect(x:0,y:0,width:800,height:600).fill(); image.unlockFocus()
        let view = ShotView(frame:NSRect(x:0,y:0,width:800,height:600),image:image)
        view.editor = true; view.hasSel = true; view.sel = view.bounds
        let gestures = ShotView(frame:view.frame,image:image)
        gestures.hasSel = true; gestures.sel = CGRect(x:10,y:10,width:700,height:500); gestures.tool = .rect
        func event(_ type: NSEvent.EventType, _ point: CGPoint, _ clicks: Int = 1,
                   _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            mouse(type,gestures.convert(point,to:nil),clicks,flags)
        }
        gestures.mouseDown(with:event(.leftMouseDown,CGPoint(x:30,y:30)))
        gestures.mouseDragged(with:event(.leftMouseDragged,CGPoint(x:130,y:90),1,.shift))
        gestures.mouseUp(with:event(.leftMouseUp,CGPoint(x:130,y:90)))
        precondition(gestures.anns.count == 1 && gestures.anns[0].rect == CGRect(x:30,y:30,width:100,height:100))
        gestures.mouseDown(with:event(.leftMouseDown,CGPoint(x:60,y:30)))
        gestures.mouseDragged(with:event(.leftMouseDragged,CGPoint(x:90,y:50)))
        gestures.mouseUp(with:event(.leftMouseUp,CGPoint(x:90,y:50)))
        precondition(gestures.anns.count == 1 && gestures.anns[0].rect.origin == CGPoint(x:60,y:50))
        gestures.mouseDown(with:event(.leftMouseDown,CGPoint(x:790,y:590)))
        precondition(gestures.cur == nil && gestures.anns.count == 1)
        gestures.tool = .arrow
        gestures.mouseDown(with:event(.leftMouseDown,CGPoint(x:300,y:100)))
        gestures.mouseDragged(with:event(.leftMouseDragged,CGPoint(x:450,y:110),1,.shift))
        gestures.mouseUp(with:event(.leftMouseUp,CGPoint(x:450,y:110)))
        precondition(gestures.anns.count == 2 && near(gestures.anns[1].p1.y,100))
        gestures.tool = .text
        gestures.mouseDown(with:event(.leftMouseDown,CGPoint(x:100,y:300)))
        gestures.textEditor!.string = "Mouse path"; gestures.finishText()
        gestures.mouseDown(with:event(.leftMouseDown,CGPoint(x:105,y:305),2))
        precondition(gestures.editingTextIndex == 2 && gestures.textEditor != nil)
        gestures.finishText(commit:false)
        print("PASS: mouse down/drag/up drawing, existing-shape dragging, crop boundary protection and double-click text routing")
        let origin = CGPoint(x:200,y:200)
        for delta in [CGPoint(x:60,y:20),CGPoint(x:-60,y:20),CGPoint(x:20,y:-60),CGPoint(x:-20,y:-60)] {
            let end = CGPoint(x:origin.x+delta.x,y:origin.y+delta.y)
            let square = view.constrainedEndpoint(from:origin,to:end,tool:.rect,constrained:true)
            precondition(near(abs(square.x-origin.x),abs(square.y-origin.y)))
            let arrow = view.constrainedEndpoint(from:origin,to:end,tool:.arrow,constrained:true)
            let angle = atan2(arrow.y-origin.y,arrow.x-origin.x)/(.pi/4)
            precondition(near(angle,angle.rounded()) && near(hypot(delta.x,delta.y),hypot(arrow.x-origin.x,arrow.y-origin.y)))
            precondition(view.constrainedEndpoint(from:origin,to:end,tool:.rect,constrained:false) == end)
        }
        var box = Annotation(tool:.rect,color:.red,width:4)
        box.rect = CGRect(x:40,y:50,width:160,height:100)
        precondition(view.hit(box,CGPoint(x:40,y:80)))
        precondition(!view.hit(box,CGPoint(x:40,y:500)), "A distant aligned edge must not select a rectangle")
        precondition(!view.hit(box,CGPoint(x:110,y:100)), "The empty rectangle interior must remain drawable")
        view.anns = [box]
        precondition(view.beginAnnotationEdit(at:CGPoint(x:100,y:50),clicks:1))
        view.updateAnnotationEdit(to:CGPoint(x:120,y:80),constrained:false)
        view.updateAnnotationEdit(to:CGPoint(x:130,y:90),constrained:false)
        precondition(view.anns[0].rect == box.rect.offsetBy(dx:30,dy:40) && view.undoStack.count == 1)
        view.mouseUp(with:mouse(.leftMouseUp,.zero))
        view.undo(); precondition(view.anns[0].rect == box.rect)
        view.redo(); precondition(view.anns[0].rect == box.rect.offsetBy(dx:30,dy:40))
        view.undo()
        precondition(view.beginAnnotationEdit(at:CGPoint(x:40,y:80),clicks:1))
        view.updateAnnotationEdit(to:CGPoint(x:50,y:90),constrained:false)
        precondition(view.cancelAnnotationEdit() && view.anns[0].rect == box.rect && view.redoStack.count == 1)
        view.selectAnnotation(0)
        precondition(view.beginAnnotationEdit(at:CGPoint(x:200,y:150),clicks:1))
        view.updateAnnotationEdit(to:CGPoint(x:240,y:170),constrained:true)
        precondition(view.anns[0].rect == CGRect(x:40,y:50,width:200,height:200))
        view.mouseUp(with:mouse(.leftMouseUp,.zero)); view.undo()

        var arrow = Annotation(tool:.arrow,color:.systemBlue,width:4)
        arrow.p0 = CGPoint(x:300,y:100); arrow.p1 = CGPoint(x:450,y:200)
        view.anns = [arrow]; view.undoStack = []; view.redoStack = []
        view.selectAnnotation(0)
        precondition(view.beginAnnotationEdit(at:arrow.p1,clicks:1))
        view.updateAnnotationEdit(to:CGPoint(x:460,y:120),constrained:true)
        precondition(near(view.anns[0].p1.y,arrow.p0.y))
        view.mouseUp(with:mouse(.leftMouseUp,.zero)); view.undo()
        precondition(view.anns[0].p0 == arrow.p0 && view.anns[0].p1 == arrow.p1)
        view.selectAnnotation(0)
        precondition(view.handleAnnotationKey(key(124,"",.shift)))
        precondition(view.anns[0].p0.x == arrow.p0.x+10)
        precondition(view.handleAnnotationKey(key(51)))
        precondition(view.anns.isEmpty)
        precondition(view.performKeyEquivalent(with:key(6,"z",.command)))
        precondition(view.anns.count == 1)
        view.changeWidth(8); view.changeColor(.systemGreen)
        precondition(view.anns[0].width == 4)
        view.selectAnnotation(0); view.changeWidth(8); view.changeColor(.systemGreen)
        precondition(view.anns[0].width == 8 && view.anns[0].color.isEqual(NSColor.systemGreen))
        view.undo(); view.undo(); precondition(view.anns[0].width == 4)
        print("PASS: square/45-degree constraints, bounded hit testing, move/resize/endpoints, grouped undo, cancel, nudge, delete and styles")

        view.anns = []; view.undoStack = []; view.redoStack = []; view.selectedAnnotation = nil
        view.tool = .text; view.textFontSize = 24; view.color = .black
        view.startText(at:CGPoint(x:50,y:280))
        let text = "嗷嗷小盒 标注\nArrow and rectangle annotations stay editable. 多行文字自动换行，保存时不丢失。"
        view.textEditor!.string = text; view.resizeTextEditor()
        precondition(view.textEditor!.frame.height > 60)
        let editorHeight = view.textEditor!.layoutManager!.usedRect(for:view.textEditor!.textContainer!).height
        precondition(view.result() != nil && view.textEditor == nil && view.anns.count == 1)
        precondition(view.anns[0].text == text && view.anns[0].textWidth == 320)
        precondition(abs(view.textBounds(view.anns[0]).height-editorHeight) <= 2, "Editing and export must use identical wrapping")
        let previous = view.anns[0]
        precondition(view.beginAnnotationEdit(at:CGPoint(x:55,y:285),clicks:2))
        precondition(view.textEditor != nil && view.editingTextIndex == 0)
        view.textEditor!.string = "临时文字"
        view.changeFont(size:48,bold:true); view.changeColor(.systemOrange)
        view.textEditor!.keyDown(with:key(53))
        precondition(view.anns.count == 1 && view.anns[0].text == previous.text)
        precondition(view.textFontSize == previous.fontSize && view.textBold == previous.bold && view.color.isEqual(previous.color))
        view.startText(at:previous.p0,index:0)
        view.textEditor!.string = "修改后的文字\nSecond line"
        view.changeFont(size:32,bold:true); view.changeColor(.systemRed)
        view.textEditor!.keyDown(with:key(36,"\r",.command))
        precondition(view.anns.count == 1 && view.anns[0].fontSize == 32 && view.anns[0].bold)
        view.undo(); precondition(view.anns[0].text == previous.text && view.anns[0].fontSize == previous.fontSize)
        view.redo(); precondition(view.anns[0].text == "修改后的文字\nSecond line")
        view.startText(at:previous.p0,index:0); view.textEditor!.string = " "; view.finishText()
        precondition(view.anns.isEmpty); view.undo(); precondition(view.anns.count == 1)
        view.startText(at:CGPoint(x:400,y:400)); view.finishText(); precondition(view.anns.count == 1)
        view.selectedAnnotation = nil; view.tool = .rect
        view.cur = box; view.mode = .drawing; view.cursor = CGPoint(x:180,y:160); view.cur!.p0 = CGPoint(x:40,y:50)
        let shift = NSEvent.keyEvent(with:.flagsChanged,location:.zero,modifierFlags:.shift,timestamp:0,
            windowNumber:0,context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:56)!
        let hex = view.colorHex; view.flagsChanged(with:shift)
        precondition(view.cur!.rect.width == view.cur!.rect.height && view.colorHex == hex)
        view.pushUndo(); view.rightMouseDown(with:mouse(.rightMouseDown,.zero))
        precondition(view.cur == nil && view.tool == .none && view.mode == .idle)
        print("PASS: multiline Chinese/English layout, double-click edit, font/bold/color, cancel, text undo/redo, export commit and right-click exit")

        // Render a fixture without capturing or changing the user's desktop.
        view.anns = [box,arrow,previous]
        view.selectedAnnotation = 0
        let marked = ShotCoreTests.bitmap(view.result()!)
        view.selectedAnnotation = nil
        let unselected = ShotCoreTests.bitmap(view.result()!)
        precondition(marked.representation(using:.png,properties:[:]) == unselected.representation(using:.png,properties:[:]),
                     "Selection handles must never be exported")
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("aishot-annotation-preview.png")
        try! marked.representation(using:.png,properties:[:])!.write(to:output)
        print("PASS: exported annotations exclude editing handles; visual fixture: \(output.path)")
    }
}
