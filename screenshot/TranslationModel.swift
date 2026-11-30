import Cocoa
import Vision
import NaturalLanguage

struct ShotTextLine {
    let text: String
    let rect: CGRect // Normalized coordinates, measured from the top left of the crop.
}

struct ShotTranslationSegment {
    let id: Int
    let source: String
    let rects: [CGRect]
}

enum ShotTranslationError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

enum ShotTranslationModel {
    static func recognize(_ image: CGImage) throws -> [ShotTextLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = true
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string, !text.isEmpty else { return nil }
            let b = observation.boundingBox
            return ShotTextLine(text: text, rect: CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height))
        }.sorted { a, b in
            if a.rect.minY != b.rect.minY { return a.rect.minY < b.rect.minY }
            return a.rect.minX < b.rect.minX
        }
    }

    static func segments(_ lines: [ShotTextLine]) -> [ShotTranslationSegment] {
        var blocks: [[ShotTextLine]] = []
        for line in lines where !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let previous = blocks.last?.last {
                let height = max(0.003, (previous.rect.height + line.rect.height) / 2)
                let gap = line.rect.minY - previous.rect.maxY
                let overlap = min(previous.rect.maxX, line.rect.maxX) - max(previous.rect.minX, line.rect.minX)
                let ends = previous.text.last.map { ".!?。！？;；:".contains($0) } ?? false
                let indent = abs(line.rect.minX - blocks.last![0].rect.minX) > 0.07
                if gap > height * 0.9 || gap < -height * 0.6 || overlap <= 0 || (ends && indent) {
                    blocks.append([line])
                } else { blocks[blocks.count - 1].append(line) }
            } else { blocks.append([line]) }
        }
        var result: [ShotTranslationSegment] = []
        for block in blocks {
            var text = ""
            var spans: [(NSRange, CGRect)] = []
            for line in block {
                if text.hasSuffix("-") { text.removeLast() }
                else if !text.isEmpty { text += " " }
                let start = (text as NSString).length
                text += line.text
                spans.append((NSRange(location: start, length: (line.text as NSString).length), line.rect))
            }
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = text
            var ranges: [Range<String.Index>] = []
            tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in ranges.append(range); return true }
            if ranges.isEmpty { ranges = [text.startIndex..<text.endIndex] }
            for range in ranges {
                let source = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if source.isEmpty { continue }
                let nsRange = NSRange(range, in: text)
                let rects = spans.filter { NSIntersectionRange($0.0, nsRange).length > 0 }.map { $0.1 }
                result.append(ShotTranslationSegment(id: result.count + 1, source: source, rects: rects))
            }
        }
        return result
    }

    static func decode(_ text: String, ids: Set<Int>) throws -> [Int: String] {
        struct Response: Decodable {
            struct Item: Decodable { let id: Int; let text: String }
            let translations: [Item]
        }
        let response = try JSONDecoder().decode(Response.self, from: Data(text.utf8))
        var result: [Int: String] = [:]
        var seen = Set<Int>()
        for item in response.translations {
            guard ids.contains(item.id), seen.insert(item.id).inserted else {
                throw ShotTranslationError.message("译文编号不匹配，请重试")
            }
            let value = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { result[item.id] = value }
        }
        guard Set(result.keys) == ids else { throw ShotTranslationError.message("部分段落缺少译文，请重试") }
        return result
    }
}

final class ShotTranslationJob {
    private let lock = NSLock()
    private var stopped = false
    private var process: Process?
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        if let process = process, process.isRunning { process.terminate() }
    }

    func translate(_ segments: [ShotTranslationSegment], target: String, project: String,
                   progress: @escaping ([Int: String], Set<Int>) -> Void) {
        var output: [Int: String] = [:], failures = Set<Int>()
        var batches: [[ShotTranslationSegment]] = []
        for segment in segments {
            if let last = batches.last, last.count < 8, last.reduce(0, { $0 + $1.source.count }) + segment.source.count <= 3500 {
                batches[batches.count - 1].append(segment)
            } else { batches.append([segment]) }
        }
        for batch in batches {
            if cancelled { return }
            do { output.merge(try run(batch, target: target, project: project)) { _, new in new } }
            catch { failures.formUnion(batch.map { $0.id }) }
            if cancelled { return }
            progress(output, failures)
        }
    }

    private func run(_ segments: [ShotTranslationSegment], target: String, project: String) throws -> [Int: String] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aishot-translate-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("input.json"), schema = directory.appendingPathComponent("schema.json")
        let ids = segments.map { $0.id }
        let payload: [String: Any] = ["segments": segments.map { ["id": $0.id, "text": $0.source] as [String: Any] }]
        let format: [String: Any] = ["type": "object", "required": ["translations"], "additionalProperties": false,
            "properties": ["translations": ["type": "array", "minItems": ids.count, "maxItems": ids.count,
                "items": ["type": "object", "required": ["id", "text"], "additionalProperties": false,
                    "properties": ["id": ["type": "integer", "enum": ids], "text": ["type": "string"]]]]]]
        try JSONSerialization.data(withJSONObject: payload).write(to: input)
        try JSONSerialization.data(withJSONObject: format).write(to: schema)
        let stdout = directory.appendingPathComponent("stdout"), stderr = directory.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: stdout.path, contents: nil)
        FileManager.default.createFile(atPath: stderr.path, contents: nil)
        let out = try FileHandle(forWritingTo: stdout), err = try FileHandle(forWritingTo: stderr)
        defer { try? out.close(); try? err.close() }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: project + "/.venv/bin/python")
        task.arguments = [project + "/core/llm.py", "--infile", input.path, "--format-schema", schema.path,
            "--timeout", "60", "--temperature", "0.1", "--system",
            "把每个 segment 完整自然地翻译为\(target)，结合上下文修正明显的 OCR 错误。每个 id 对应一项译文，保留 id，不要合并、遗漏或拆分。保留必要的专有名词、数字和代码。只输出符合 schema 的 JSON，text 只含译文。"]
        task.standardOutput = out; task.standardError = err
        lock.lock()
        if stopped { lock.unlock(); throw ShotTranslationError.message("已取消") }
        do { try task.run(); process = task; lock.unlock() }
        catch { lock.unlock(); throw error }
        task.waitUntilExit()
        lock.lock(); process = nil; lock.unlock()
        guard task.terminationStatus == 0 else { throw ShotTranslationError.message("翻译失败，请检查本地模型后重试") }
        return try ShotTranslationModel.decode(String(contentsOf: stdout, encoding: .utf8), ids: Set(ids))
    }
}
