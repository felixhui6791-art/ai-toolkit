import Cocoa

let binary = CommandLine.arguments[1]
let root = FileManager.default.temporaryDirectory.appendingPathComponent("stitch-regression-" + UUID().uuidString)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }

func make(_ name: String, offset: Int, sparse: Bool = false, blink: Bool = false, fixed: Bool = false) -> URL {
    let w = 800, h = 1000
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: w*4, bitsPerPixel: 32)!
    for y in 0..<h {
        for x in 0..<w {
            let gy = y + offset
            let marked = sparse ? (gy >= 500 && gy < 518 && x >= 100 && x < 160) : (gy % 44 < 16 && x % 120 < 85)
            var value = marked ? UInt8(30 + ((gy / 44 * 23 + x / 120 * 17) % 140)) : UInt8(250)
            if fixed && (y < 60 || y >= 950) { value = 90 }
            if blink && x >= 30 && x < 32 && y >= 500 && y < 514 { value = 0 }
            let i = y * rep.bytesPerRow + x * 4
            rep.bitmapData![i] = value; rep.bitmapData![i+1] = value
            rep.bitmapData![i+2] = value; rep.bitmapData![i+3] = 255
        }
    }
    let path = root.appendingPathComponent(name)
    try! rep.representation(using: .tiff, properties: [:])!.write(to: path)
    return path
}

func run(_ arguments: [String], success: Bool = true) -> String {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: binary)
    process.arguments = arguments; process.standardOutput = pipe; process.standardError = pipe
    try! process.run()
    let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)!
    process.waitUntilExit()
    precondition((process.terminationStatus == 0) == success, output)
    return output
}

let a = make("normal-a.tiff", offset: 0), b = make("normal-b.tiff", offset: 240)
for (first, second, expected) in [
    (a,b,"SHIFT 240 STATE moved"),
    (make("sparse-a.tiff",offset:0,sparse:true),make("sparse-b.tiff",offset:240,sparse:true),"SHIFT 240 STATE moved"),
    (make("fixed-a.tiff",offset:0,fixed:true),make("fixed-b.tiff",offset:240,fixed:true),"SHIFT 240 STATE moved"),
    (a,a,"SHIFT 0 STATE still"),
    (a,make("blink.tiff",offset:0,blink:true),"SHIFT 0 STATE uncertain"),
] {
    let output = run(["--probe",first.path,second.path,"0"])
    precondition(output.contains(expected), "Expected \(expected); got \(output)")
}
print("PASS: normal/sparse/fixed-header motion, identical bottom and blinking cursor")

let frames = root.appendingPathComponent("frames")
try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
for (i,offset) in [0,240,480,720].enumerated() {
    let path = make("source-\(i).tiff",offset:offset)
    try FileManager.default.moveItem(at: path, to: frames.appendingPathComponent(String(format:"frame_%04d.tiff",i)))
}
try "240\n240\n240\n".write(to: frames.appendingPathComponent("deltas.txt"), atomically:true, encoding:.utf8)
let output = root.appendingPathComponent("result.png")
_ = run([frames.path,output.path,"240"])
let image = NSBitmapImageRep(data: try Data(contentsOf: output))!
precondition(image.pixelsWide == 800 && image.pixelsHigh == 1720)
var pixel = [Int](repeating:0,count:4)
for y in 0..<1720 {
    for x in stride(from:0,to:800,by:7) {
        image.getPixel(&pixel,atX:x,y:y)
        let expected = y % 44 < 16 && x % 120 < 85 ? 30 + ((y / 44 * 23 + x / 120 * 17) % 140) : 250
        precondition(abs(pixel[0]-expected) <= 2, "Incorrect stitch at \(x),\(y)")
    }
}
_ = run([frames.path,root.appendingPathComponent("missing/result.png").path],success:false)
_ = run(["--probe",a.path,root.appendingPathComponent("missing.tiff").path,"0"],success:false)
print("PASS: four-frame height and pixels; unreadable input and failed output return errors")
