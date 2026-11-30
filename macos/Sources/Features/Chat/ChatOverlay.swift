#if canImport(AppKit)
import AppKit
import SwiftUI
import WebKit

// Chat view over a terminal surface (local fork addition).
//
// The overlay never reads the terminal screen. It finds the Claude Code session
// running on this surface's TTY, renders that session's record
// (~/.claude/projects/<dir>/<session>.jsonl) as a conversation, and sends what
// you type into the terminal as a paste followed by Enter.

extension Ghostty {
    final class ChatState: ObservableObject {
        struct Message: Identifiable {
            enum Role { case user, assistant, tool }
            let id: Int
            let role: Role
            let text: String
            var image: Data?
        }

        @Published private(set) var messages: [Message] = []
        @Published private(set) var busy = false
        @Published private(set) var sessionName: String?
        @Published private(set) var found = false

        private let tty: String?
        private var sessionFile: URL?
        private var sessionId: String?
        private var transcript: URL?
        private var offset: UInt64 = 0
        private var partial = Data()
        private var timer: Timer?

        init(tty: String?) {
            self.tty = tty
        }

        func start() {
            poll()
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.poll() }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        func stop() {
            timer?.invalidate()
            timer = nil
        }

        deinit { timer?.invalidate() }

        private static let claudeDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude")

        private func poll() {
            if sessionFile == nil { sessionFile = Self.findSessionFile(tty: tty) }
            guard let sessionFile,
                  let data = try? Data(contentsOf: sessionFile),
                  let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = info["sessionId"] as? String
            else {
                // The session ended (or never existed): look again next tick.
                sessionFile = nil
                if found { found = false }
                return
            }

            busy = (info["status"] as? String) == "busy"
            sessionName = info["name"] as? String

            // /clear and /resume keep the process but switch the session id.
            if id != sessionId {
                sessionId = id
                transcript = Self.findTranscript(sessionId: id)
                offset = 0
                partial = Data()
                messages = []
            }
            if transcript == nil { transcript = Self.findTranscript(sessionId: id) }
            if !found { found = true }
            readNewLines()
        }

        private func readNewLines() {
            guard let transcript, let handle = try? FileHandle(forReadingFrom: transcript) else { return }
            defer { try? handle.close() }
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let data = try? handle.readToEnd(), !data.isEmpty else { return }
            offset += UInt64(data.count)
            partial.append(data)

            var added: [Message] = []
            while let newline = partial.firstIndex(of: 0x0A) {
                let line = partial.subdata(in: partial.startIndex..<newline)
                partial.removeSubrange(partial.startIndex...newline)
                added.append(contentsOf: Self.parse(line: line, nextId: messages.count + added.count))
            }
            if !added.isEmpty { messages.append(contentsOf: added) }
        }

        /// One line of the session record becomes zero or more chat messages.
        static func parse(line: Data, nextId: Int) -> [Message] {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = obj["type"] as? String, type == "user" || type == "assistant",
                  obj["isSidechain"] as? Bool != true,
                  obj["isMeta"] as? Bool != true,
                  let message = obj["message"] as? [String: Any]
            else { return [] }

            var out: [Message] = []
            func add(_ role: Message.Role, _ text: String) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                // Harness plumbing (command echoes, reminders) arrives as tagged user text.
                if role == .user && trimmed.hasPrefix("<") { return }
                out.append(Message(id: nextId + out.count, role: role, text: trimmed))
            }

            let role: Message.Role = type == "user" ? .user : .assistant
            if let text = message["content"] as? String {
                add(role, text)
            } else if let blocks = message["content"] as? [[String: Any]] {
                for block in blocks {
                    switch block["type"] as? String {
                    case "text":
                        add(role, block["text"] as? String ?? "")
                    case "image" where role == .user:
                        let source = block["source"] as? [String: Any]
                        if let base64 = source?["data"] as? String, let data = Data(base64Encoded: base64) {
                            out.append(Message(id: nextId + out.count, role: .user, text: "", image: data))
                        }
                    case "tool_use":
                        let input = block["input"] as? [String: Any] ?? [:]
                        let detail = (input["description"] ?? input["skill"] ?? input["file_path"]
                            ?? input["command"] ?? input["pattern"] ?? "") as? String ?? ""
                        let name = block["name"] as? String ?? "tool"
                        add(.tool, detail.isEmpty ? name : "\(name): \(detail.prefix(140))")
                    default:
                        break
                    }
                }
            }
            return out
        }

        /// Claude Code keeps one `~/.claude/sessions/<pid>.json` per live session.
        /// Pick the one whose process sits on this surface's TTY.
        private static func findSessionFile(tty: String?) -> URL? {
            guard let tty = tty?.replacingOccurrences(of: "/dev/", with: ""), !tty.isEmpty else { return nil }
            let dir = claudeDir.appendingPathComponent("sessions")
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            let byPid = Dictionary(uniqueKeysWithValues: files.compactMap { url -> (String, URL)? in
                guard url.pathExtension == "json", Int(url.deletingPathExtension().lastPathComponent) != nil else { return nil }
                return (url.deletingPathExtension().lastPathComponent, url)
            })
            guard !byPid.isEmpty else { return nil }

            let ps = Process()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-o", "pid=,tty=", "-p", byPid.keys.joined(separator: ",")]
            let pipe = Pipe()
            ps.standardOutput = pipe
            ps.standardError = Pipe()
            guard (try? ps.run()) != nil else { return nil }
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            ps.waitUntilExit()

            for row in output.split(separator: "\n") {
                let cols = row.split(separator: " ")
                if cols.count == 2, cols[1] == Substring(tty) { return byPid[String(cols[0])] }
            }
            return nil
        }

        private static func findTranscript(sessionId: String) -> URL? {
            let projects = claudeDir.appendingPathComponent("projects")
            let dirs = (try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil)) ?? []
            return dirs.lazy
                .map { $0.appendingPathComponent("\(sessionId).jsonl") }
                .first { FileManager.default.fileExists(atPath: $0.path) }
        }
    }

    struct ChatOverlay: View {
        @ObservedObject var state: ChatState
        let surfaceView: SurfaceView

        @State private var draft = ""
        @State private var viewer: ChatViewerItem?
        @State private var attachments: [URL] = []
        @State private var pasteMonitor: Any?
        @State private var dropTargeted = false
        @AppStorage(Ghostty.chatLightKey) private var light = false
        @FocusState private var inputFocused: Bool
        @Environment(\.colorScheme) private var systemScheme

        var body: some View {
            VStack(spacing: 0) {
                header
                Divider()
                if state.found {
                    conversation
                } else {
                    empty
                }
                Divider()
                inputBar
            }
            .background(ChatTheme.background)
            .foregroundStyle(ChatTheme.text)
            .tint(ChatTheme.muted)
            .environment(\.chatOpenImage) { viewer = $0 }
            .overlay {
                if let viewer {
                    ChatImageViewer(item: viewer) { self.viewer = nil }
                }
            }
            .environment(\.colorScheme, light ? .light : systemScheme)
            .overlay {
                if dropTargeted {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(ChatTheme.muted, style: StrokeStyle(lineWidth: 2, dash: [6]))
                        .padding(6)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                for provider in providers {
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        guard let url else { return }
                        DispatchQueue.main.async { attachments.append(url) }
                    }
                }
                return true
            }
            .onAppear {
                inputFocused = true
                // Cmd+V is caught here, before the terminal's own key handling can take it.
                pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { handlePaste($0) }
            }
            .onDisappear {
                if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
                pasteMonitor = nil
            }
        }

        private func handlePaste(_ event: NSEvent) -> NSEvent? {
            // The chat owns the keyboard when its box has focus, or when focus fell back to
            // the terminal hidden underneath it (after a click on the conversation, say).
            let underneath = event.window?.firstResponder === surfaceView
            guard event.window == surfaceView.window, inputFocused || underneath, viewer == nil
            else { return event }
            let isPaste = event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
                && event.charactersIgnoringModifiers == "v"
            guard isPaste else {
                // ponytail: this key still reaches the terminal, the next one lands in the box.
                if underneath { inputFocused = true }
                return event
            }
            if attach(from: .general) { return nil }
            if !underneath, let editor = event.window?.firstResponder as? NSTextView {
                editor.pasteAsPlainText(nil)
            } else if let text = NSPasteboard.general.string(forType: .string) {
                draft += text
                inputFocused = true
                // Focusing the box selects its text. Put the cursor at the end instead.
                DispatchQueue.main.async {
                    (surfaceView.window?.firstResponder as? NSTextView)?.moveToEndOfDocument(nil)
                }
            }
            return nil
        }

        /// Copied files are attached by path. A copied picture (a screenshot, an image
        /// from a browser) is saved as a PNG and attached the same way.
        private func attach(from pasteboard: NSPasteboard) -> Bool {
            if let urls = pasteboard.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                attachments += urls
                return true
            }
            // Text that also carries a picture (a spreadsheet cell) pastes as text.
            guard pasteboard.string(forType: .string) == nil,
                  let image = NSImage(pasteboard: pasteboard),
                  let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
            else { return false }
            // ponytail: left in the temp folder for macOS to clean up.
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("chatty-paste-\(UUID().uuidString.prefix(8)).png")
            guard (try? png.write(to: url)) != nil else { return false }
            attachments.append(url)
            return true
        }

        private var attachmentRow: some View {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(attachments, id: \.self) { url in
                        HStack(spacing: 6) {
                            if let image = NSImage(contentsOf: url) {
                                Image(nsImage: image).resizable().scaledToFill()
                                    .frame(width: 36, height: 36)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .onTapGesture { viewer = .image(image) }
                            }
                            Text(url.lastPathComponent).font(.callout).lineLimit(1)
                            Button {
                                attachments.removeAll { $0 == url }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(ChatTheme.muted)
                            .help("Remove")
                            .accessibilityLabel("Remove \(url.lastPathComponent)")
                        }
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(ChatTheme.surface))
                    }
                }
            }
        }

        private var header: some View {
            HStack(spacing: 8) {
                Text(state.sessionName ?? "Chat")
                    .font(.headline)
                if state.busy {
                    ProgressView().controlSize(.small)
                    Text("Working").foregroundStyle(ChatTheme.muted).font(.callout)
                }
                Spacer()
                Button("Show Terminal") { surfaceView.toggleChat() }
                    .help("Permission prompts and menus are answered in the terminal")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }

        private var empty: some View {
            VStack(spacing: 8) {
                Text("No Claude Code session in this terminal")
                    .font(.headline)
                Text("Run claude here and this view fills in by itself.")
                    .foregroundStyle(ChatTheme.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }

        private var conversation: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(ChatItem.group(state.messages)) { item in
                            switch item {
                            case .message(let message, let footer): ChatMessageView(message: message, footer: footer)
                            case .steps(let steps): ChatStepsView(steps: steps)
                            }
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: 820, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    Color.clear.frame(height: 1).id("chat-bottom")
                }
                .onChange(of: state.messages.count) { _ in
                    proxy.scrollTo("chat-bottom", anchor: .bottom)
                }
                .onAppear { proxy.scrollTo("chat-bottom", anchor: .bottom) }
            }
        }

        private var inputBar: some View {
            VStack(alignment: .leading, spacing: 8) {
            if !attachments.isEmpty { attachmentRow }
            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    let panel = NSOpenPanel()
                    panel.allowsMultipleSelection = true
                    if panel.runModal() == .OK { attachments += panel.urls }
                } label: {
                    Image(systemName: "paperclip")
                }
                .buttonStyle(.plain)
                .foregroundStyle(ChatTheme.muted)
                .padding(.bottom, 8)
                .help("Attach images or files. You can also paste with ⌘V or drop them on the chat.")
                .accessibilityLabel("Attach files")
                TextField("Message Claude. ⌘V pastes text and images, or drop files here", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .focused($inputFocused)
                    .onSubmit(send)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(ChatTheme.surface))
                Button("Send", action: send)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled((draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty)
                        || !state.found)
            }
            }
            .padding(12)
        }

        private func send() {
            // Attachments go first as escaped paths, the way a file dragged onto a terminal does.
            let parts = attachments.map { Ghostty.Shell.escape($0.path) }
                + [draft.trimmingCharacters(in: .whitespacesAndNewlines)]
            let text = parts.filter { !$0.isEmpty }.joined(separator: " ")
            guard !text.isEmpty, state.found, let surface = surfaceView.surfaceModel else { return }
            draft = ""
            attachments = []
            surface.sendText(text)
            // Give the paste a moment to land before submitting it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                surface.sendKeyEvent(.init(key: .enter, action: .press))
                surface.sendKeyEvent(.init(key: .enter, action: .release))
            }
        }
    }

    /// Neutral grays, light and dark, following the window's appearance.
    enum ChatTheme {
        private static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
            Color(nsColor: NSColor(name: nil) { appearance in
                let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
                return NSColor(
                    srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                    green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255,
                    alpha: 1)
            })
        }

        static let background = dynamic(0xFFFFFF, 0x0E0F11)
        static let surface = dynamic(0xF4F4F5, 0x1A1B1E)
        static let border = dynamic(0xE4E4E7, 0x2A2C31)
        static let text = dynamic(0x18181B, 0xEDEDEF)
        static let muted = dynamic(0x71717A, 0x8A8F98)
    }

    enum ChatViewerItem {
        case image(NSImage)
        case url(URL)
    }

    /// Full-size image over the chat. Click anywhere or press Escape to close.
    private struct ChatImageViewer: View {
        let item: ChatViewerItem
        let close: () -> Void

        var body: some View {
            ZStack(alignment: .topTrailing) {
                Color.black.opacity(0.88)
                Group {
                    switch item {
                    case .image(let image):
                        Image(nsImage: image).resizable().scaledToFit()
                    case .url(let url):
                        AsyncImage(url: url) { image in
                            image.resizable().scaledToFit()
                        } placeholder: {
                            ProgressView()
                        }
                    }
                }
                .padding(28)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Button("Close", action: close)
                    .keyboardShortcut(.cancelAction)
                    .padding(12)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: close)
        }
    }

    /// Reads replies aloud with macOS `say`, which uses the system voice from
    /// System Settings > Accessibility > Spoken Content.
    final class ChatSpeaker: ObservableObject {
        static let shared = ChatSpeaker()
        @Published private(set) var speaking: Int?
        private var process: Process?

        func toggle(id: Int, text: String) {
            let wasSpeaking = speaking == id
            stop()
            guard !wasSpeaking else { return }

            let say = Process()
            say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            let input = Pipe()
            say.standardInput = input
            say.terminationHandler = { [weak self] finished in
                DispatchQueue.main.async {
                    guard let self, self.process === finished else { return }
                    self.process = nil
                    self.speaking = nil
                }
            }
            guard (try? say.run()) != nil else { return }
            input.fileHandleForWriting.write(Data(Self.speakable(text).utf8))
            try? input.fileHandleForWriting.close()
            process = say
            speaking = id
        }

        func stop() {
            process?.terminate()
            process = nil
            speaking = nil
        }

        /// Markdown with the markup removed and code blocks skipped, so it reads naturally.
        static func speakable(_ markdown: String) -> String {
            var out = markdown.components(separatedBy: "```").enumerated()
                .map { $0.offset % 2 == 1 ? " Code block. " : $0.element }
                .joined()
            out = out.replacingOccurrences(of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            out = out.replacingOccurrences(of: #"(?m)^\s*\|?[\s:|-]+\|[\s:|-]*$"#, with: "", options: .regularExpression)
            out = out.replacingOccurrences(of: #"[*_#>`]"#, with: "", options: .regularExpression)
            return out.replacingOccurrences(of: "|", with: ", ")
        }
    }

    /// Copy and read-aloud buttons under a finished reply.
    private struct ChatActionsView: View {
        let id: Int
        let text: String
        @ObservedObject private var speaker = ChatSpeaker.shared
        @State private var copied = false

        var body: some View {
            HStack(spacing: 14) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .help("Copy response")
                .accessibilityLabel("Copy response")

                Button {
                    speaker.toggle(id: id, text: text)
                } label: {
                    Image(systemName: speaker.speaking == id ? "stop.fill" : "play.fill")
                }
                .help(speaker.speaking == id ? "Stop reading" : "Read aloud")
                .accessibilityLabel(speaker.speaking == id ? "Stop reading" : "Read aloud")
            }
            .buttonStyle(.plain)
            .font(.callout)
            .foregroundStyle(ChatTheme.muted)
            .padding(.top, 2)
        }
    }

    /// A message, or a run of tool steps folded into one row.
    enum ChatItem: Identifiable {
        case message(ChatState.Message, footer: String?)
        case steps([ChatState.Message])

        var id: Int {
            switch self {
            case .message(let message, _): return message.id
            case .steps(let steps): return steps[0].id
            }
        }

        static func group(_ messages: [ChatState.Message]) -> [ChatItem] {
            var out: [ChatItem] = []
            var run: [ChatState.Message] = []
            var turn: [String] = []
            var lastReply: Int?
            // The copy and play buttons sit under the last reply of a turn and cover all of it.
            func endTurn() {
                if let index = lastReply, case .message(let message, _) = out[index] {
                    out[index] = .message(message, footer: turn.joined(separator: "\n\n"))
                }
                turn = []
                lastReply = nil
            }
            for message in messages {
                if message.role == .tool { run.append(message); continue }
                if !run.isEmpty { out.append(.steps(run)); run = [] }
                if message.role == .user { endTurn() }
                out.append(.message(message, footer: nil))
                if message.role == .assistant { turn.append(message.text); lastReply = out.count - 1 }
            }
            if !run.isEmpty { out.append(.steps(run)) }
            endTurn()
            return out
        }
    }

    /// Tool steps, collapsed to one line until opened.
    private struct ChatStepsView: View {
        let steps: [ChatState.Message]
        @State private var open = false

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    open.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption2)
                        Text(steps.count == 1 ? "1 step" : "\(steps.count) steps").font(.callout.weight(.medium))
                        if !open, let last = steps.last {
                            Text(last.text).font(.system(.caption, design: .monospaced)).lineLimit(1).truncationMode(.tail)
                        }
                    }
                    .foregroundStyle(ChatTheme.muted)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if open {
                    ForEach(steps) { step in
                        Text(step.text)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(ChatTheme.muted)
                            .lineLimit(2)
                            .padding(.leading, 16)
                    }
                }
            }
        }
    }

    /// A code block that shows its first lines and expands on demand.
    private struct ChatCodeView: View {
        let language: String
        let code: String
        @State private var expanded = false
        private static let limit = 12

        var body: some View {
            let lines = code.components(separatedBy: "\n")
            let long = lines.count > Self.limit
            let shown = long && !expanded ? lines.prefix(Self.limit).joined(separator: "\n") : code
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(language.isEmpty ? "code" : language).font(.caption).foregroundStyle(ChatTheme.muted)
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code, forType: .string)
                    }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(ChatTheme.muted)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                Divider()
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(shown)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(10)
                }
                if long {
                    Divider()
                    Button(expanded ? "Show less" : "Show \(lines.count - Self.limit) more lines") { expanded.toggle() }
                        .buttonStyle(.plain).font(.caption).foregroundStyle(ChatTheme.muted)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                }
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(ChatTheme.surface))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(ChatTheme.border))
        }
    }

    /// The block-level pieces of a markdown reply.
    enum ChatBlock {
        case heading(Int, String)
        case paragraph(String)
        case item(indent: Int, marker: String, text: String)
        case code(language: String, text: String)
        case table([[String]])
        case quote(String)
        case image(String)
        case rule

        static func parse(_ text: String) -> [ChatBlock] {
            var out: [ChatBlock] = []
            var paragraph: [String] = []
            var table: [[String]] = []
            var code: [String]?
            var language = ""

            func flush() {
                if !paragraph.isEmpty { out.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
                if !table.isEmpty { out.append(.table(table)); table = [] }
            }

            for line in text.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("```") {
                    if let body = code {
                        out.append(.code(language: language, text: body.joined(separator: "\n")))
                        code = nil
                    } else {
                        flush()
                        language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                        code = []
                    }
                    continue
                }
                if code != nil { code?.append(line); continue }

                if trimmed.hasPrefix("|") {
                    if !paragraph.isEmpty { flush() }
                    let cells = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                        .components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                    // The |---|---| row only separates the header.
                    if !cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "-: ".contains($0) } }) { table.append(cells) }
                    continue
                }
                if trimmed.isEmpty { flush(); continue }
                if let path = ChatImagePath.imagePath(trimmed) { flush(); out.append(.image(path)); continue }

                let hashes = trimmed.prefix { $0 == "#" }.count
                if (1...6).contains(hashes), trimmed.dropFirst(hashes).hasPrefix(" ") {
                    flush()
                    out.append(.heading(hashes, String(trimmed.dropFirst(hashes + 1))))
                    continue
                }
                if trimmed.count >= 3, trimmed.allSatisfy({ $0 == "-" }) { flush(); out.append(.rule); continue }
                if trimmed.hasPrefix(">") {
                    flush()
                    out.append(.quote(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)))
                    continue
                }
                if let match = trimmed.range(of: #"^([-*+]|\d+[.)])\s+"#, options: .regularExpression) {
                    flush()
                    let marker = trimmed[match].trimmingCharacters(in: .whitespaces)
                    let indent = line.prefix { $0 == " " || $0 == "\t" }.count / 2
                    out.append(.item(indent: indent, marker: marker.first?.isNumber == true ? marker : "•",
                                     text: String(trimmed[match.upperBound...])))
                    continue
                }
                if !table.isEmpty { flush() }
                paragraph.append(trimmed)
            }
            if let body = code { out.append(.code(language: language, text: body.joined(separator: "\n"))) }
            flush()
            return out
        }
    }

    enum ChatImagePath {
        /// A line that is only a markdown image, or only a path to an image file.
        static func imagePath(_ line: String) -> String? {
            var candidate = line.trimmingCharacters(in: CharacterSet(charactersIn: "` "))
            if candidate.hasPrefix("!["), candidate.hasSuffix(")"), let open = candidate.range(of: "](") {
                candidate = String(candidate[open.upperBound...].dropLast())
                candidate = candidate.components(separatedBy: " ").first ?? candidate
                return candidate.isEmpty ? nil : candidate
            }
            let isPath = candidate.hasPrefix("/") || candidate.hasPrefix("~/")
            let ext = (candidate as NSString).pathExtension.lowercased()
            return isPath && !candidate.contains(" ") && ["png", "jpg", "jpeg", "gif", "webp", "heic"].contains(ext)
                ? candidate : nil
        }
    }

    /// An image from a local path or a web link. Click opens it full size.
    private struct ChatImageView: View {
        let source: String
        @Environment(\.chatOpenImage) private var openImage

        var body: some View {
            if source.hasPrefix("http://") || source.hasPrefix("https://"), let url = URL(string: source) {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    ProgressView()
                }
                .frame(maxHeight: 360)
                .onTapGesture { openImage(.url(url)) }
            } else {
                let url = URL(fileURLWithPath: (source as NSString).expandingTildeInPath)
                if let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(maxHeight: 360)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .onTapGesture { openImage(.image(image)) }
                        .help(source)
                } else {
                    Text(source).font(.system(.callout, design: .monospaced)).foregroundStyle(ChatTheme.muted)
                }
            }
        }
    }

    /// A web view that sizes itself to its content. Used for diagrams and drawings.
    private struct ChatWebView: NSViewRepresentable {
        let html: String
        let allowScript: Bool
        let transparent: Bool
        @Binding var height: CGFloat

        func makeCoordinator() -> Coordinator { Coordinator(height: $height) }

        func makeNSView(context: Context) -> WKWebView {
            let config = WKWebViewConfiguration()
            config.defaultWebpagePreferences.allowsContentJavaScript = allowScript
            config.userContentController.add(context.coordinator, name: "size")
            let view = WKWebView(frame: .zero, configuration: config)
            view.navigationDelegate = context.coordinator
            if transparent { view.setValue(false, forKey: "drawsBackground") }
            view.loadHTMLString(html, baseURL: nil)
            return view
        }

        func updateNSView(_ view: WKWebView, context: Context) {}

        final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
            private let height: Binding<CGFloat>
            init(height: Binding<CGFloat>) { self.height = height }

            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                webView.evaluateJavaScript("document.documentElement.scrollHeight") { value, _ in
                    if let value = value as? Double { self.set(value) }
                }
            }

            func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
                if let value = message.body as? Double { set(value) }
            }

            // The block is a picture, not a browser: links inside it go nowhere.
            func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                         decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
                decisionHandler(action.navigationType == .other ? .allow : .cancel)
            }

            private func set(_ value: Double) {
                DispatchQueue.main.async { self.height.wrappedValue = min(max(CGFloat(value), 40), 900) }
            }
        }
    }

    /// A mermaid, svg or html code block shown as the picture it describes.
    private struct ChatRenderedView: View {
        enum Kind: String { case mermaid, svg, html }
        let kind: Kind
        let source: String
        @State private var height: CGFloat = 120
        @State private var showCode = false
        @Environment(\.colorScheme) private var scheme

        /// The Mermaid renderer, bundled with the app (a copy in ~/.config/ghostty-chat is the fallback).
        private static let mermaidJS: String? = {
            let bundled = Bundle.main.url(forResource: "mermaid.min", withExtension: "js")
            let fallback = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config/ghostty-chat/mermaid.min.js")
            return [bundled, fallback].compactMap { $0 }.lazy.compactMap { try? String(contentsOf: $0) }.first
        }()

        private var page: String? {
            // Nothing in a drawing may load from the network or run its own scripts.
            let locked = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; "
                + "style-src 'unsafe-inline'; img-src data:; font-src data:\">"
            switch kind {
            case .html:
                return locked + source
            case .svg:
                return locked + "<style>body{margin:0}svg{max-width:100%;height:auto}</style>" + source
            case .mermaid:
                guard let script = Self.mermaidJS,
                      let json = try? JSONSerialization.data(withJSONObject: [source]),
                      let encoded = String(data: json, encoding: .utf8) else { return nil }
                return """
                <meta charset="utf-8"><style>body{margin:0;padding:8px;font-family:-apple-system}</style>
                <pre class="mermaid" id="d"></pre><script>\(script)</script>
                <script>
                document.getElementById('d').textContent = \(encoded)[0];
                const dark = \(scheme == .dark);
                const colors = dark
                  ? {primaryColor: '#1A1B1E', primaryTextColor: '#EDEDEF', primaryBorderColor: '#3A3D42', lineColor: '#8A8F98', secondaryColor: '#232529', tertiaryColor: '#151618'}
                  : {primaryColor: '#F4F4F5', primaryTextColor: '#18181B', primaryBorderColor: '#D4D4D8', lineColor: '#71717A', secondaryColor: '#E4E4E7', tertiaryColor: '#FAFAFA'};
                mermaid.initialize({startOnLoad: false, securityLevel: 'strict', theme: 'base', themeVariables: colors});
                const done = () => webkit.messageHandlers.size.postMessage(document.documentElement.scrollHeight);
                mermaid.run().then(done).catch(e => { document.body.textContent = 'Diagram error: ' + e.message; done(); });
                </script>
                """
            }
        }

        var body: some View {
            if let page {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text(kind.rawValue).font(.caption).foregroundStyle(ChatTheme.muted)
                        Spacer()
                        Button(showCode ? "Preview" : "Code") { showCode.toggle() }
                            .buttonStyle(.plain).font(.caption).foregroundStyle(ChatTheme.muted)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    Divider()
                    if showCode {
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(source).font(.system(.callout, design: .monospaced)).textSelection(.enabled).padding(10)
                        }
                    } else {
                        ChatWebView(html: page, allowScript: kind == .mermaid, transparent: kind != .html, height: $height)
                            .frame(height: height)
                            .id(scheme)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 6).fill(ChatTheme.surface))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(ChatTheme.border))
            } else {
                ChatCodeView(language: kind.rawValue, code: source)
            }
        }
    }

    private struct ChatMessageView: View {
        let message: ChatState.Message
        var footer: String?
        @Environment(\.chatOpenImage) private var openImage

        var body: some View {
            switch message.role {
            case .tool:
                EmptyView()
            case .user:
                HStack {
                    Spacer(minLength: 60)
                    if let data = message.image, let image = NSImage(data: data) {
                        Image(nsImage: image).resizable().scaledToFit()
                            .frame(maxWidth: 320, maxHeight: 240)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .onTapGesture { openImage(.image(image)) }
                    } else {
                    // Image paths sent from the chat box show as pictures, not as paths.
                    // ponytail: paths with spaces stay as text.
                    let words = message.text.components(separatedBy: " ")
                    let images = words.compactMap(ChatImagePath.imagePath)
                    let rest = words.filter { ChatImagePath.imagePath($0) == nil }.joined(separator: " ")
                    VStack(alignment: .trailing, spacing: 6) {
                        ForEach(images, id: \.self) { ChatImageView(source: $0).frame(maxWidth: 320) }
                        if !rest.isEmpty {
                            Text(rest)
                                .textSelection(.enabled)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(RoundedRectangle(cornerRadius: 12).fill(ChatTheme.surface))
                        }
                    }
                    }
                }
            case .assistant:
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(ChatBlock.parse(message.text).enumerated()), id: \.offset) { _, block in
                        blockView(block)
                    }
                    if let footer { ChatActionsView(id: message.id, text: footer) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        @ViewBuilder
        private func blockView(_ block: ChatBlock) -> some View {
            switch block {
            case .heading(let level, let text):
                Text(Self.inline(text)).font(level <= 2 ? .title3.weight(.semibold) : .headline).padding(.top, 4)
            case .paragraph(let text):
                Text(Self.inline(text)).textSelection(.enabled)
            case .item(let indent, let marker, let text):
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(marker).foregroundStyle(ChatTheme.muted)
                    Text(Self.inline(text)).textSelection(.enabled)
                }
                .padding(.leading, CGFloat(indent) * 14 + 4)
            case .code(let language, let text):
                if let kind = ChatRenderedView.Kind(rawValue: language.lowercased()) {
                    ChatRenderedView(kind: kind, source: text)
                } else {
                    ChatCodeView(language: language, code: text)
                }
            case .image(let source):
                ChatImageView(source: source)
            case .table(let rows):
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                Text(Self.inline(cell)).fontWeight(index == 0 ? .semibold : .regular).textSelection(.enabled)
                            }
                        }
                        if index < rows.count - 1 { Divider() }
                    }
                }
                .padding(10)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(ChatTheme.border))
            case .quote(let text):
                HStack(spacing: 8) {
                    Rectangle().fill(ChatTheme.border).frame(width: 3)
                    Text(Self.inline(text)).foregroundStyle(ChatTheme.muted).textSelection(.enabled)
                }
            case .rule:
                Divider()
            }
        }

        /// Inline markdown (bold, italics, code, links) with line breaks kept.
        private static func inline(_ text: String) -> AttributedString {
            let options = AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace,
                failurePolicy: .returnPartiallyParsedIfPossible
            )
            return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        }
    }
}

private struct ChatOpenImageKey: EnvironmentKey {
    static let defaultValue: (Ghostty.ChatViewerItem) -> Void = { _ in }
}

extension EnvironmentValues {
    var chatOpenImage: (Ghostty.ChatViewerItem) -> Void {
        get { self[ChatOpenImageKey.self] }
        set { self[ChatOpenImageKey.self] = newValue }
    }
}

extension Ghostty {
    /// UserDefaults key: show the chat view in light mode whatever the terminal theme is.
    static let chatLightKey = "ghosttyChatLight"
}

extension Ghostty.SurfaceView {
    /// Swap between the terminal and the chat view for this surface.
    func toggleChat() {
        if let chatState {
            chatState.stop()
            self.chatState = nil
            window?.makeFirstResponder(self)
        } else {
            let state = Ghostty.ChatState(tty: surfaceModel?.ttyName)
            chatState = state
            state.start()
        }
    }
}
#endif
