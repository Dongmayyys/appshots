import AppKit

/// 自选目标一次粘贴文件；Claude Desktop 保留图片和本机引用的两次粘贴。
///
/// Posting the keystrokes rides the Accessibility grant that capture already
/// requires. Best-effort by design: a target that cannot be activated logs and
/// gives up — a capture never fails on the send step.
@MainActor
public enum PostCaptureSender {
    /// Claude Desktop's bundle identifier, the primary target this exists for.
    nonisolated public static let claudeDesktopBundleID = "com.anthropic.claudefordesktop"

    /// Serialises overlapping sends: a rapid second capture waits for the
    /// first paste sequence to finish instead of interleaving pasteboard
    /// writes and keystrokes with it.
    private static var lastSend: Task<Void, Never>?

    /// - Parameter image: an already-decoded screenshot to reuse; falls back to
    ///   reading `record.screenshotURL` from disk when nil.
    public static func send(record: AppshotRecord, image: NSImage? = nil, toBundleID bundleID: String) async {
        await enqueue {
            await performSend(record: record, image: image, toBundleID: bundleID)
        }
    }

    static func enqueue(_ operation: @escaping @MainActor () async -> Void) async {
        let previous = lastSend
        let task = Task {
            await previous?.value
            await operation()
        }
        lastSend = task
        await task.value
    }

    private static func performSend(record: AppshotRecord, image: NSImage?, toBundleID bundleID: String) async {
        if usesAttachments(for: bundleID) {
            await sendFiles(record, to: bundleID)
            return
        }
        guard await activate(bundleID: bundleID) else {
            AppLog.capture.error("post-capture send: could not activate \(bundleID, privacy: .public)")
            return
        }
        // Give the freshly activated app a beat to focus its composer.
        try? await Task.sleep(for: .milliseconds(350))

        let screenshot = image ?? record.screenshotURL.flatMap { NSImage(contentsOf: $0) }
        await pasteReference(record: record, screenshot: screenshot, pasteboard: .general, paste: {
            postCommandV()
        }, restore: {
            PasteboardWriter.copyAppshotMarkup(for: record, image: screenshot)
        })
        AppLog.capture.notice("post-capture send: pasted appshot \(record.id, privacy: .public) into \(bundleID, privacy: .public)")
    }

    static func pasteReference(record: AppshotRecord, screenshot: NSImage?, pasteboard: NSPasteboard,
                               paste: () -> Void, restore: () -> Void) async {
        if let screenshot {
            pasteboard.clearContents()
            pasteboard.writeObjects([screenshot])
            paste()
            // Let the composer ingest the image before the second paste.
            try? await Task.sleep(for: .milliseconds(300))
        }

        pasteboard.clearContents()
        pasteboard.setString(referenceLine(for: record), forType: .string)
        paste()
        try? await Task.sleep(for: .milliseconds(150))

        restore()
    }

    nonisolated public static func usesAttachments(for bundleID: String) -> Bool {
        bundleID != claudeDesktopBundleID
    }

    private static func sendFiles(_ record: AppshotRecord, to bundleID: String) async {
        var events = [("send start", Date())]
        let preparation = Task.detached(priority: .userInitiated) {
            let files = attachmentURLs(for: record)
            return (files, Date())
        }
        defer {
            do { try AppshotStore().appendSendMetrics(for: record, events: events) }
            catch { AppLog.capture.error("post-capture send: metrics unavailable") }
        }
        guard await activate(bundleID: bundleID),
              let target = NSWorkspace.shared.frontmostApplication, target.bundleIdentifier == bundleID else {
            events.append(("activation failed", Date()))
            let (files, ready) = await preparation.value
            events.append((files.isEmpty ? "attachments unavailable" : "attachments ready", ready))
            return
        }
        events.append(("target frontmost", Date()))
        let pid = target.processIdentifier
        let probe = EditableFocusProbe(pid: pid)
        func stillFront() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
        let result = await waitForFocus(frontmost: stillFront, sample: { await probe.sample() })
        events.append((result.rawValue, Date()))
        let (files, ready) = await preparation.value
        events.append((files.isEmpty ? "attachments unavailable" : "attachments ready", ready))
        guard result != .left, stillFront(), !files.isEmpty else {
            events.append(("paste skipped", Date()))
            return
        }
        let posted = pasteAttachments(files, to: .general, frontmost: stillFront, paste: postCommandV)
        events.append((posted ? "paste key posted" : "paste skipped", Date()))
    }

    enum FocusResult: String {
        case ready = "editable focus stable"
        case timeout = "focus fallback 350ms"
        case left = "target lost focus"
    }

    static func waitForFocus(limit: Duration = .milliseconds(350), frontmost: () -> Bool,
                             sample: () async -> Bool) async -> FocusResult {
        let start = ContinuousClock.now
        let deadline = start + limit
        // 刚激活时 Chromium 可能还报告旧焦点。先等 60 ms，再跨三次采样确认同一元素。
        var next = start + .milliseconds(60)
        while next < deadline {
            try? await Task.sleep(until: next, clock: .continuous)
            guard frontmost() else { return .left }
            let now = ContinuousClock.now
            guard now + .milliseconds(20) < deadline else { break }
            let stable = await sample()
            guard frontmost() else { return .left }
            if stable && ContinuousClock.now < deadline { return .ready }
            next = now + .milliseconds(20)
        }
        try? await Task.sleep(until: deadline, clock: .continuous)
        return frontmost() ? .timeout : .left
    }

    static func pasteAttachments(_ files: [URL], to pasteboard: NSPasteboard,
                                 frontmost: () -> Bool, paste: () -> Bool) -> Bool {
        guard !files.isEmpty, frontmost() else { return false }
        pasteboard.clearContents()
        guard pasteboard.writeObjects(files.map { $0 as NSURL }), frontmost() else { return false }
        // 目标可能异步读文件。保留文件列表，也便于用户手动重试。
        return paste()
    }

    // 文件跟随本次采集一起清理，不修改原始截图及 MCP 使用的 appshot.md。
    nonisolated static func attachmentURLs(for record: AppshotRecord) -> [URL] {
        let manager = FileManager.default
        let folder = record.directoryURL.appendingPathComponent("attachments", isDirectory: true)
        let name = record.fileBaseName.replacingOccurrences(of: "/", with: "-")
        let base = folder.appendingPathComponent("\(name)-\(record.captureNumber)")
        let png = base.appendingPathExtension("png")
        let md = base.appendingPathExtension("md")
        var files: [URL] = []
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            // 同一次采集再次发送时复用目录。
        } catch {
            AppLog.capture.error("post-capture send: cannot prepare attachment directory")
            return []
        }
        if let source = record.screenshotURL, manager.isReadableFile(atPath: source.path) {
            do {
                if !manager.fileExists(atPath: png.path) {
                    try manager.copyItem(at: source, to: png)
                }
                files.append(png)
            } catch {
                AppLog.capture.error("post-capture send: cannot copy screenshot")
            }
        }
        if var text = try? String(contentsOf: record.appshotTextURL, encoding: .utf8),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 仅改首个标签的图片名，窗口正文中同名字符串照原样保留。
            if let end = text.firstIndex(of: ">"),
               let range = text[..<end].range(of: #" image="screenshot.png""#) {
                let attribute = files.isEmpty ? "" : #" image="\#(AppshotPromptCodec.xmlEscaped(png.lastPathComponent))""#
                text.replaceSubrange(range, with: attribute)
            }
            // 窗口正文可能本身就显示路径，不改写用户看到的内容。
            text += "\n\nLocal paths shown in the window refer to the capture device, not the receiving device.\n"
            do {
                try text.write(to: md, atomically: true, encoding: .utf8)
                files.append(md)
            } catch {
                AppLog.capture.error("post-capture send: cannot write window text")
            }
        }
        return files
    }

    /// The one-line composer reference: the capture id (resolvable through the
    /// appshots MCP tools) plus the on-disk prompt path for direct reads.
    static func referenceLine(for record: AppshotRecord) -> String {
        "Attached appshot \(record.id). Full context: \(record.appshotTextPath)"
    }

    /// Activates (or launches) the target and waits until it is frontmost.
    private static func activate(bundleID: String) async -> Bool {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            running.activate()
            return await waitUntilFrontmost(bundleID: bundleID, timeout: .seconds(3))
        }

        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return false
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        guard (try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)) != nil else {
            return false
        }
        // Cold launch: allow longer for the first window to appear.
        return await waitUntilFrontmost(bundleID: bundleID, timeout: .seconds(10))
    }

    private static func waitUntilFrontmost(bundleID: String, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID {
                return true
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
    }

    @discardableResult
    private static func postCommandV() -> Bool {
        let source = CGEventSource(stateID: .combinedSessionState)
        // 9 = kVK_ANSI_V.
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false)
        else {
            return false
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }
}
