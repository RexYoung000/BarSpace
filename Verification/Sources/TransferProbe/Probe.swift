import AppKit
import UniformTypeIdentifiers
import BarSpaceTransfer

/// Development-only, signed three-process verification. Never touches the general pasteboard.
/// Publisher: App Sandbox + the same macOS group as the extension.
/// Consumer: App Sandbox, no shared group, no rights to the publisher's home directory.
/// Runner: owns only this invocation's isolated test directory and named pasteboard.
@main @MainActor struct Probe {
    struct Failure: Error {
        let message: String
        init(_ text: String) { message = text }
    }
    static func require(_ check: Bool, _ text: String) throws {
        if !check { throw Failure(text) }
    }

    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard args.count >= 2 else { throw Failure("缺少调用方式") }
            let mode = args[0], name = args[1]
            switch mode {
            case "run", "retention":
                guard args.count == 4 else { throw Failure("缺少进程路径") }
                try await run(group: name, publisher: args[2], consumer: args[3],
                              realExpiration: mode == "retention")
            case "publish":
                guard args.count == 5, let id = UUID(uuidString: args[3]) else { throw Failure("发布参数不完整") }
                try await publish(group: name, board: try board(args[2]), id: id, scenario: args[4])
            case "consume":
                guard args.count == 4 else { throw Failure("消费参数不完整") }
                try consume(try board(name), denialProbe: URL(fileURLWithPath: args[2]), scenario: args[3])
            default: throw Failure("未知测试")
            }
        } catch {
            let reason = (error as? Failure)?.message ?? (error as? TransferError)?.localizedDescription ??
                "系统调用失败，错误代码 \((error as NSError).code)"
            FileHandle.standardError.write(Data("验证失败 · \(reason)\n".utf8))
            exit(1)
        }
    }

    static func board(_ name: String) throws -> NSPasteboard {
        let boardName = NSPasteboard.Name(name)
        guard boardName != .general, name.hasPrefix("app.barspace.checks."),
              UUID(uuidString: String(name.dropFirst("app.barspace.checks.".count))) != nil else {
            throw Failure("拒绝使用个人剪贴板")
        }
        return NSPasteboard(name: boardName)
    }

    static func directory(_ group: String, _ id: UUID) throws -> URL {
        guard group.hasSuffix(".app.barspace.shared"),
              let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else {
            throw TransferError.unavailable
        }
        return base.appendingPathComponent("BarSpace/Verification", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func child(_ binary: String, _ arguments: [String]) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        let code = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Int32, Error>) in
            process.terminationHandler = { completed in c.resume(returning: completed.terminationStatus) }
            do { try process.run() } catch { c.resume(throwing: error) }
        }
        try require(code == 0, "子进程 \(arguments.first ?? "") 退出码 \(code)")
    }

    // Synthetic fixtures. These contain no screenshot, user document or clipboard data.
    static func makePNG() throws -> Data {
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 6,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0), let pixels = bitmap.bitmapData else {
            throw Failure("无法构造测试 PNG")
        }
        for y in 0..<6 {
            for x in 0..<8 {
                let index = y * bitmap.bytesPerRow + x * 4
                pixels[index] = UInt8(x * 27)
                pixels[index + 1] = UInt8(y * 34)
                pixels[index + 2] = 111
                pixels[index + 3] = 255
            }
        }
        guard let bytes = bitmap.representation(using: .png, properties: [:]) else {
            throw Failure("测试图片编码失败")
        }
        return bytes
    }
    static func makePDF() throws -> Data {
        let bytes = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 200, height: 150)
        guard let consumer = CGDataConsumer(data: bytes),
              let context = CGContext(consumer: consumer, mediaBox: &page, nil) else {
            throw Failure("无法构造测试 PDF")
        }
        context.beginPDFPage(nil)
        context.setFillColor(red: 0.05, green: 0.31, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 10, y: 15, width: 42, height: 50))
        context.endPDFPage()
        context.closePDF()
        return bytes as Data
    }
    static func extract(_ url: URL, matching selector: String? = nil) throws -> Data {
        let decoder = Process()
        let pipe = Pipe()
        decoder.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        decoder.arguments = ["-p", url.path] + (selector.map { [$0] } ?? [])
        decoder.standardOutput = pipe
        decoder.standardError = FileHandle.nullDevice
        try decoder.run()
        let response = try pipe.fileHandleForReading.readToEnd() ?? Data()
        decoder.waitUntilExit()
        try require(decoder.terminationStatus == 0, "独立解压失败")
        return response
    }

    static func run(group: String, publisher: String, consumer: String, realExpiration: Bool) async throws {
        let id = UUID()
        let name = "app.barspace.checks." + id.uuidString
        let scratch = try directory(group, id)
        let fm = FileManager.default
        try require(!fm.fileExists(atPath: scratch.path), "测试目录冲突")
        let board = try board(name)
        defer { board.releaseGlobally() }
        let store = try TransferStore(root: scratch)
        defer {
            try? fm.removeItem(at: scratch)
            _ = rmdir(scratch.deletingLastPathComponent().path)
        }
        let sample = try store.begin(clipboardChange: -2)
        let parts = try [
            sample.stage(data: Data("压缩包与文件对象".utf8), name: "示例.txt"),
            sample.stage(data: Data([0x42,0x53,0x09,0x27]), name: "附件.bin")
        ]
        let original = try store.prepare(sample, files: parts)
        let source = scratch.appendingPathComponent("合并记录.zip")
        let sourceBytes = try Data(contentsOf: original.archive)
        try sourceBytes.write(to: source, options: .withoutOverwriting)
        store.discard(sample)
        let probe = scratch.appendingPathComponent("unshared.txt")
        try Data("inaccessible".utf8).write(to: probe)
        try store.configure(.init(enabled: false, retentionHours: 1))
        board.clearContents()
        try require(board.setString("before", forType: .string), "初始化独立剪贴板失败")
        try await child(publisher, ["publish", group, name, id.uuidString, "disabled"])
        try require(board.string(forType: .string) == "before", "停用后不应改动独立剪贴板")
        try store.configure(.init(enabled: true, retentionHours: 1))
        let image = try makePNG()
        let pdf = try makePDF()
        try image.write(to: scratch.appendingPathComponent("图片.png"), options: .withoutOverwriting)
        try pdf.write(to: scratch.appendingPathComponent("资料.pdf"), options: .withoutOverwriting)
        let scenarios = realExpiration ? ["multimedia"] : ["url", "bytes", "generic", "text", "mixed", "multimedia", "corrupt"]
        var delivered = [URL]()
        for scenario in scenarios {
            let before = board.changeCount
            let lastReceipt = store.lastEvent()?.id
            try await child(publisher, ["publish", group, name, id.uuidString, scenario])
            if scenario == "corrupt" {
                try require(board.changeCount == before, "损坏包改变了独立剪贴板")
                guard let event = store.lastEvent() else { throw Failure("缺损坏回执") }
                try require(!event.succeeded && event.id != lastReceipt, "失败回执丢失或串批")
                print("PASS 独立发布进程拒绝损坏包，保留前一代并返回对应失败回执")
                continue
            }
            guard let files = board.readObjects(forClasses: [NSURL.self],
                    options: [.urlReadingFileURLsOnly: true]) as? [URL], files.count == 1,
                  let file = files.first, file.isFileURL, file.pathExtension == "zip",
                  file.standardizedFileURL.path.hasPrefix(scratch.standardizedFileURL.path + "/Items/") else {
                throw Failure("接收方未读取到唯一的本批文件")
            }
            let data = try Data(contentsOf: file)
            if ["url", "bytes", "generic"].contains(scenario) {
                try require(data == sourceBytes, "原始 ZIP 字节不一致")
            }
            if scenario == "multimedia" {
                let extractAll = try extract(file)
                let expected = Data("只选本次正文".utf8) + image + pdf
                try require(extractAll == expected, "正文、PNG、PDF 与原字节不符")
            }
            guard let event = store.lastEvent(), let fileID = UUID(uuidString: file.deletingLastPathComponent().lastPathComponent)
                else { throw Failure("缺少本批编号") }
            try require(event.succeeded && event.id == fileID && event.id != lastReceipt, "宿主回执没有指向本批文件")
            delivered.append(file)
            if realExpiration {
                // A genuine wall-clock retention run. The publishing process exited
                // before this point. The receiving sandbox has not launched yet.
                let version = board.changeCount
                let begin = ContinuousClock.now
                let options = try store.options()
                try require(options.retentionHours == 1, "实际保留期必须是一小时")
                let summary = try store.maintain(currentChange: version)
                try require(summary.protectedCount == 1 && summary.nextExpiry != nil, "缺少实际到期记录")
                try store.configure(.init(enabled: false, retentionHours: 1))
                let logged = "START 真实保留 · \(Int(event.date.timeIntervalSince1970)) · 发布进程已退出，插件已停用，专用剪贴板等待 3612 秒\n"
                FileHandle.standardOutput.write(Data(logged.utf8))
                try await Task.sleep(for: .seconds(3612))
                let actual = Date()
                let elapsed = actual.timeIntervalSince(event.date)
                try require(elapsed >= 3600 && ContinuousClock.now - begin >= .seconds(3600), "实际时间不足一小时")
                try require(board.changeCount == version, "等待期间测试剪贴板发生变化")
                let retained = try store.maintain(currentChange: version, now: actual)
                try require(retained.protectedCount == 1 && retained.nextExpiry == nil, "过期但在剪贴板的包未受保护")
                let after = try Data(contentsOf: file)
                try require(after == data, "等待后原包字节改变")
                print("PASS 实际保留 \(Int(elapsed)) 秒，到期后仍可访问唯一的本批 ZIP")
            }
            try await child(consumer, ["consume", name, probe.path, scenario])
            if realExpiration {
                // Re-copying the same file changes the generation. The source is
                // deliberately treated as unknown by the maintenance operation.
                board.clearContents()
                try require(board.writeObjects([file as NSURL]), "重新复制测试文件失败")
                let recopied = try store.maintain(currentChange: board.changeCount,
                    mayContainFile: board.types?.contains(.fileURL) != false)
                try require(recopied.protectedCount == 1 && fm.fileExists(atPath: file.path), "重复制保护失败")
                try await child(consumer, ["consume", name, probe.path, scenario])
                print("PASS 重复制过期文件后另一独立沙盒仍可打开")
            }
            let moment = realExpiration ? Date() : Date().addingTimeInterval(7200)
            let stats = try store.maintain(currentChange: board.changeCount, now: moment)
            try require(stats.count == 1 && stats.protectedCount == 1 && stats.bytes == data.count,
                        "本批 ZIP 没被正确保护")
            print("PASS \(scenario) · 发布进程退出后可打开单个 ZIP · \(data.count) 字节")
        }
        board.clearContents()
        try require(board.setString("after", forType: .string), "替换测试剪贴板失败")
        let finalTime = realExpiration ? Date() : Date().addingTimeInterval(7200)
        let stats = try store.maintain(currentChange: board.changeCount,
                                       mayContainFile: board.types?.contains(.fileURL) != false, now: finalTime)
        let originals = try [Data(contentsOf: source),
                             Data(contentsOf: scratch.appendingPathComponent("图片.png")),
                             Data(contentsOf: scratch.appendingPathComponent("资料.pdf"))]
        try require(stats.count == 0 && delivered.allSatisfy({ !fm.fileExists(atPath: $0.path) }), "到期副本仍存在")
        try require(originals == [sourceBytes, image, pdf] && board.string(forType: .string) == "after",
                    "清理改变了来源文件或替换后的剪贴板")
        print("PASS 共享选项同步、过期清理、保留输入原件")
    }

    static func publish(group: String, board: NSPasteboard, id: UUID, scenario: String) async throws {
        let store = try TransferStore(root: directory(group, id))
        let options = try store.options()
        try require(options.retentionHours == 1, "发布方未读取到宿主配置")
        let source = store.root.appendingPathComponent("合并记录.zip")
        let item = NSExtensionItem()
        switch scenario {
        case "url", "disabled":
            item.attachments = [NSItemProvider(item: source as NSURL, typeIdentifier: UTType.fileURL.identifier)]
        case "bytes", "corrupt":
            let data = try scenario == "bytes" ? Data(contentsOf: source) : Data([80,75,3,4])
            let provider = NSItemProvider()
            provider.suggestedName = "聊天.zip"
            provider.registerDataRepresentation(forTypeIdentifier: UTType.zip.identifier, visibility: .all) { reply in
                reply(data, nil); return nil
            }
            item.attachments = [provider]
        case "generic":
            let data = try Data(contentsOf: source)
            let preview = try Data(contentsOf: store.root.appendingPathComponent("图片.png"))
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: UTType.data.identifier, visibility: .all) { reply in
                reply(data, nil); return nil
            }
            provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { reply in
                reply(preview, nil); return nil
            }
            item.attachments = [provider]
        case "text":
            item.attributedContentText = NSAttributedString(string: "文字第一行\n文字第二行。")
        case "multimedia":
            item.attributedContentText = NSAttributedString(string: "只选本次正文")
            item.attributedTitle = NSAttributedString(string: "不额外生成标题")
            let path = store.root.appendingPathComponent("图片.png")
            let bytes = try Data(contentsOf: store.root.appendingPathComponent("资料.pdf"))
            let image = NSItemProvider(item: path as NSURL, typeIdentifier: UTType.fileURL.identifier)
            let pdf = NSItemProvider()
            pdf.suggestedName = "资料.pdf"
            pdf.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { reply in
                reply(bytes, nil); return nil
            }
            item.attachments = [image, pdf]
        case "mixed":
            item.attributedContentText = NSAttributedString(string: "独立正文测试")
            let file = NSItemProvider()
            file.suggestedName = "附件.pdf"
            file.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { reply in
                reply(Data("%PDF-1.5".utf8), nil); return nil
            }
            item.attachments = [file]
        default: throw Failure("未声明的验证情形")
        }
        do {
            _ = try await ShareImport.copy([item], store: store, pasteboard: board)
            try require(!["disabled", "corrupt"].contains(scenario), "失败样例错误发布")
        } catch TransferError.disabled where scenario == "disabled" {
            print("PASS 发布进程遵守宿主停用设置")
        } catch TransferError.invalidArchive where scenario == "corrupt" {
            return
        }
    }

    static func consume(_ board: NSPasteboard, denialProbe: URL, scenario: String) throws {
        // A non-shared sibling must be inaccessible before and after the actual paste.
        try require((try? Data(contentsOf: denialProbe)) == nil, "接收进程未得到有效沙盒隔离")
        guard let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              urls.count == 1, let url = urls.first, url.isFileURL else { throw Failure("无法接收文件对象") }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { throw Failure("接收方取得 URL 但无权打开文件") }
        try require(data.starts(with: [80,75,3,4]), "跨沙盒接收不是 ZIP 数据")
        try require((try? Data(contentsOf: denialProbe)) == nil, "粘贴不应使相邻文件可读")
        // Independently decode the synthetic test archive in the receiving sandbox.
        // No arbitrary archive paths are extracted. Compare the complete entry payloads in order.
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".zip")
        try data.write(to: local, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: local) }
        let content = try extract(local)
        let expected: Data
        switch scenario {
        case "multimedia":
            let text = try extract(local, matching: "*.txt")
            let image = try extract(local, matching: "*.png")
            let pdf = try extract(local, matching: "*.pdf")
            guard let decoded = NSBitmapImageRep(data: image), decoded.pixelsWide == 8, decoded.pixelsHigh == 6,
                  let provider = CGDataProvider(data: pdf as CFData), let document = CGPDFDocument(provider),
                  document.numberOfPages == 1, let page = document.page(at: 1),
                  page.getBoxRect(.mediaBox).size == CGSize(width: 200, height: 150) else {
                throw Failure("接收方不能解码 PNG 或 PDF")
            }
            try require(text == Data("只选本次正文".utf8), "正文出现无关标题或缺失")
            expected = text + image + pdf
            print("PASS 接收进程打开 8×6 PNG 及 200×150 的单页 PDF，正文匹配")
        case "text": expected = Data("文字第一行\n文字第二行。".utf8)
        case "mixed": expected = Data("独立正文测试%PDF-1.5".utf8)
        default: expected = Data("压缩包与文件对象".utf8) + Data([0x42,0x53,0x09,0x27])
        }
        try require(content == expected, "接收进程未能解出全部原内容")
        print("PASS 非共享沙盒仅能读取粘贴的 ZIP，独立解包核对正文和附件一致")
    }
}
