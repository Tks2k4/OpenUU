import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Remote Tools Store (Per-Session File Manager + Terminal State)

struct FsTransferItem: Identifiable, Sendable {
    let id: String
    let direction: UInt32 // 0 = upload, 1 = download
    var filename: String
    var remotePath: String
    var totalBytes: UInt64
    var transferredBytes: UInt64
    var state: UInt32 // 0=completed, 1=started, 2=progress, 3=failed, 4=cancelled
    var error: String
    var linkMode: String
}

struct FsPreviewContent: Identifiable {
    let id = UUID()
    let title: String
    let mimeType: String
    let data: Data
    let truncated: Bool
    let totalSize: UInt64
}

struct RemoteTerminalTab: Identifiable {
    let id: UInt32
    var shellName: String
    var cwd: String
    var output: String
    var closed: Bool
    var errorMessage: String?
}

@MainActor
final class RemoteToolsStore: ObservableObject {
    let deviceName: String
    private weak var bridge: OpenUUBridge?
    private let getLinkLabel: () -> String

    @Published var roots: [FsRootEntryModel] = []
    @Published var entries: [FsEntryModel] = []
    @Published var currentPath: String = ""
    @Published var parentPath: String = ""
    @Published var pathSeparator: String = "/"
    @Published var showHidden: Bool = false
    @Published var searchQuery: String = ""
    @Published var fsError: String? = nil
    @Published var isLoadingDir: Bool = false
    @Published var transfers: [FsTransferItem] = []
    @Published var previewItem: FsPreviewContent? = nil

    @Published var terminalTabs: [RemoteTerminalTab] = []
    @Published var activeTermID: UInt32? = nil
    @Published var termFontSize: CGFloat = 13

    private var nextReqID: UInt64 = 1
    private var nextTermID: UInt32 = 1
    private var history: [String] = []
    private var historyIdx: Int = -1
    private var pendingOps: [UInt64: String] = [:]

    private var fileWindow: NSWindow?
    private var termWindow: NSWindow?

    init(deviceName: String, bridge: OpenUUBridge, getLinkLabel: @escaping () -> String) {
        self.deviceName = deviceName
        self.bridge = bridge
        self.getLinkLabel = getLinkLabel
    }

    var linkBadgeText: String {
        getLinkLabel()
    }

    var filteredEntries: [FsEntryModel] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return entries }
        return entries.filter { $0.name.lowercased().contains(q) }
    }

    // MARK: - Window Presenters

    func presentFileManager(initialPath: String = "") {
        if let win = fileWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if !initialPath.isEmpty && initialPath != currentPath {
                navigate(to: initialPath)
            } else if currentPath.isEmpty {
                requestRoots()
            }
            return
        }
        let view = RemoteFileManagerView(store: self)
        let host = NSHostingController(rootView: view)
        let win = NSWindow(contentViewController: host)
        win.title = "文件管理 · \(deviceName)"
        win.setContentSize(NSSize(width: 920, height: 620))
        win.minSize = NSSize(width: 640, height: 420)
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.fileWindow = win
        if roots.isEmpty {
            requestRoots()
        }
        if !initialPath.isEmpty {
            navigate(to: initialPath)
        }
    }

    func presentTerminal(cwd: String = "") {
        if let win = termWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if terminalTabs.isEmpty || !cwd.isEmpty {
                openNewTerminalTab(cwd: cwd)
            }
            return
        }
        let view = RemoteTerminalView(store: self)
        let host = NSHostingController(rootView: view)
        let win = NSWindow(contentViewController: host)
        win.title = "远程终端 · \(deviceName)"
        win.setContentSize(NSSize(width: 820, height: 540))
        win.minSize = NSSize(width: 520, height: 340)
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.termWindow = win
        if terminalTabs.isEmpty || !cwd.isEmpty {
            openNewTerminalTab(cwd: cwd)
        }
    }

    func closeWindows() {
        fileWindow?.close()
        termWindow?.close()
        fileWindow = nil
        termWindow = nil
    }

    // MARK: - File Manager Actions

    func requestRoots() {
        sendFsDict(["op": "get_roots"], tag: "get_roots")
    }

    func navigate(to path: String) {
        listDir(path)
    }

    func goBack() {
        guard historyIdx > 0 else { return }
        historyIdx -= 1
        listDir(history[historyIdx], recordHistory: false)
    }

    func goUp() {
        guard !parentPath.isEmpty else { return }
        navigate(to: parentPath)
    }

    func listDir(_ path: String, recordHistory: Bool = true) {
        isLoadingDir = true
        fsError = nil
        sendFsDict(
            ["op": "list_dir", "path": path, "show_hidden": showHidden],
            tag: recordHistory ? "list_dir_record" : "list_dir"
        )
    }

    func createFolder(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let target = joinPath(currentPath, trimmed)
        sendFsDict(["op": "mkdir", "path": target], tag: "mutate")
    }

    func renameEntry(_ entry: FsEntryModel, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != entry.name else { return }
        let parent = (entry.path as NSString).deletingLastPathComponent
        let toPath = joinPath(parent, trimmed)
        sendFsDict(["op": "rename", "from_path": entry.path, "to_path": toPath], tag: "mutate")
    }

    func deleteEntry(_ entry: FsEntryModel) {
        sendFsDict(["op": "delete", "path": entry.path, "recursive": entry.is_dir], tag: "mutate")
    }

    func previewEntry(_ entry: FsEntryModel) {
        sendFsDict(["op": "preview", "path": entry.path, "max_bytes": 262_144], tag: "preview")
    }

    func uploadLocalURLs(_ urls: [URL], destDir: String? = nil) {
        guard let bridge else { return }
        let targetDir = destDir ?? currentPath
        for url in urls where !url.hasDirectoryPath {
            let tid = "mac-up-\(UUID().uuidString.prefix(8))"
            let remotePath = joinPath(targetDir, url.lastPathComponent)
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
            upsertTransfer(FsTransferItem(
                id: tid,
                direction: 0,
                filename: url.lastPathComponent,
                remotePath: remotePath,
                totalBytes: size,
                transferredBytes: 0,
                state: 1,
                error: "",
                linkMode: linkBadgeText
            ))
            _ = bridge.uploadFile(transferID: tid, localPath: url.path, remotePath: remotePath, offset: 0)
        }
    }

    func downloadEntry(_ entry: FsEntryModel) {
        guard let bridge else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let tid = "mac-dl-\(UUID().uuidString.prefix(8))"
        let reqID = nextReqID
        nextReqID += 1
        upsertTransfer(FsTransferItem(
            id: tid,
            direction: 1,
            filename: entry.name,
            remotePath: entry.path,
            totalBytes: entry.size,
            transferredBytes: 0,
            state: 1,
            error: "",
            linkMode: linkBadgeText
        ))
        _ = bridge.downloadFile(reqID: reqID, transferID: tid, remotePath: entry.path, localDestPath: dest.path, offset: 0)
    }

    func cancelTransfer(_ tid: String) {
        bridge?.cancelFileTransfer(tid)
    }

    // MARK: - Terminal Actions

    func openNewTerminalTab(cwd: String = "") {
        guard let bridge else { return }
        let tid = nextTermID
        nextTermID += 1
        let tab = RemoteTerminalTab(id: tid, shellName: "shell", cwd: cwd, output: "", closed: false, errorMessage: nil)
        terminalTabs.append(tab)
        activeTermID = tid
        bridge.openTerminal(termID: tid, cols: 100, rows: 30, shell: "", cwd: cwd)
    }

    func closeTerminalTab(_ tid: UInt32) {
        bridge?.closeTerminal(termID: tid)
        terminalTabs.removeAll { $0.id == tid }
        if activeTermID == tid {
            activeTermID = terminalTabs.first?.id
        }
    }

    func sendTerminalInput(_ text: String) {
        guard let bridge, let tid = activeTermID, let data = text.data(using: .utf8) else { return }
        bridge.writeTerminal(termID: tid, data: data)
    }

    func clearActiveTerminal() {
        guard let tid = activeTermID, let idx = terminalTabs.firstIndex(where: { $0.id == tid }) else { return }
        terminalTabs[idx].output = ""
    }

    // MARK: - Event Dispatch from OpenUUBridge

    func handleControlEvent(_ evt: ControlEventMessage) {
        switch evt.type {
        case "fs_response":
            isLoadingDir = false
            let reqID = evt.req_id ?? 0
            let tag = pendingOps.removeValue(forKey: reqID)
            if evt.ok != true {
                fsError = evt.error ?? "操作失败"
                return
            }
            switch evt.result_kind {
            case "roots":
                if let r = evt.result_json {
                    pathSeparator = r.path_separator ?? "/"
                    roots = r.roots ?? []
                    if currentPath.isEmpty, let home = r.home_path {
                        navigate(to: home)
                    }
                }
            case "list_dir":
                if let l = evt.result_json {
                    let newPath = l.path ?? currentPath
                    currentPath = newPath
                    parentPath = l.parent_path ?? ""
                    entries = l.entries ?? []
                    if tag == "list_dir_record" {
                        if historyIdx < 0 || history[historyIdx] != newPath {
                            if historyIdx + 1 < history.count {
                                history.removeSubrange((historyIdx + 1)...)
                            }
                            history.append(newPath)
                            historyIdx = history.count - 1
                        }
                    }
                }
            case "preview":
                if let p = evt.result_json, let b64 = p.data_b64, let data = Data(base64Encoded: b64) {
                    let name = ((p.path ?? "") as NSString).lastPathComponent
                    previewItem = FsPreviewContent(
                        title: name,
                        mimeType: p.mime_type ?? "application/octet-stream",
                        data: data,
                        truncated: p.truncated ?? false,
                        totalSize: p.total_size ?? UInt64(data.count)
                    )
                }
            default:
                if tag == "mutate" {
                    listDir(currentPath, recordHistory: false)
                }
            }

        case "fs_transfer_progress":
            guard let tid = evt.transfer_id else { return }
            upsertTransfer(FsTransferItem(
                id: tid,
                direction: evt.direction ?? 0,
                filename: evt.filename ?? "file",
                remotePath: evt.remote_path ?? "",
                totalBytes: evt.total_bytes ?? 0,
                transferredBytes: evt.transferred_bytes ?? 0,
                state: evt.state ?? 2,
                error: evt.error ?? "",
                linkMode: evt.link_mode ?? linkBadgeText
            ))
            if evt.state == 0 && evt.direction == 0 && fileWindow?.isVisible == true {
                listDir(currentPath, recordHistory: false)
            }

        case "term_open_resp":
            guard let tid = evt.term_id, let idx = terminalTabs.firstIndex(where: { $0.id == tid }) else { return }
            if evt.ok == true {
                terminalTabs[idx].shellName = (evt.shell_name?.isEmpty == false) ? evt.shell_name! : "shell"
                terminalTabs[idx].cwd = evt.cwd ?? terminalTabs[idx].cwd
                terminalTabs[idx].errorMessage = nil
            } else {
                terminalTabs[idx].closed = true
                terminalTabs[idx].errorMessage = evt.error ?? "远程终端未开启或启动失败"
            }

        case "term_data":
            guard let tid = evt.term_id,
                  let b64 = evt.data_b64,
                  let data = Data(base64Encoded: b64),
                  let idx = terminalTabs.firstIndex(where: { $0.id == tid }) else { return }
            let clean = stripAnsiForDisplay(String(decoding: data, as: UTF8.self))
            terminalTabs[idx].output.append(clean)
            if terminalTabs[idx].output.count > 120_000 {
                terminalTabs[idx].output = String(terminalTabs[idx].output.suffix(90_000))
            }
            bridge?.sendTerminalCredit(termID: tid, bytes: UInt32(data.count))

        case "term_close":
            guard let tid = evt.term_id, let idx = terminalTabs.firstIndex(where: { $0.id == tid }) else { return }
            terminalTabs[idx].closed = true
            terminalTabs[idx].output.append("\n[进程已退出, exit=\(evt.exit_code ?? 0)]\n")

        default:
            break
        }
    }

    private func sendFsDict(_ dict: [String: Any], tag: String) {
        guard let bridge else { return }
        let reqID = nextReqID
        nextReqID += 1
        var payload = dict
        payload["req_id"] = reqID
        pendingOps[reqID] = tag
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let json = String(data: data, encoding: .utf8) {
            _ = bridge.sendFsRequestJSON(json)
        }
    }

    private func upsertTransfer(_ item: FsTransferItem) {
        if let idx = transfers.firstIndex(where: { $0.id == item.id }) {
            transfers[idx] = item
        } else {
            transfers.insert(item, at: 0)
            if transfers.count > 30 {
                transfers.removeLast(transfers.count - 30)
            }
        }
    }

    private func joinPath(_ dir: String, _ name: String) -> String {
        if dir.isEmpty { return name }
        if dir.hasSuffix(pathSeparator) { return dir + name }
        return dir + pathSeparator + name
    }
}

private func stripAnsiForDisplay(_ raw: String) -> String {
    // Strip CSI / OSC escape sequences cleanly for native text rendering while preserving CR/LF/tabs.
    raw.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", with: "", options: .regularExpression)
        .replacingOccurrences(of: "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)", with: "", options: .regularExpression)
        .replacingOccurrences(of: "\r\n", with: "\n")
}

// MARK: - Native SwiftUI Remote File Manager Window

struct RemoteFileManagerView: View {
    @ObservedObject var store: RemoteToolsStore
    @State private var pathInput: String = ""
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var renameTarget: FsEntryModel? = nil
    @State private var renameText = ""
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            // Top toolbar
            HStack(spacing: 8) {
                Button { store.goBack() } label: { Image(systemName: "chevron.left") }
                Button { store.goUp() } label: { Image(systemName: "arrow.up") }
                    .disabled(store.parentPath.isEmpty)
                Button { store.listDir(store.currentPath, recordHistory: false) } label: { Image(systemName: "arrow.clockwise") }

                TextField("远端路径", text: $pathInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit { store.navigate(to: pathInput) }

                TextField("筛选...", text: $store.searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)

                Toggle("隐藏", isOn: $store.showHidden)
                    .toggleStyle(.checkbox)
                    .onChange(of: store.showHidden) { _, _ in
                        store.listDir(store.currentPath, recordHistory: false)
                    }

                Button("上传") { pickAndUploadFiles() }
                Button("新建目录") {
                    newFolderName = ""
                    showNewFolderAlert = true
                }
                Button("在此开终端") {
                    store.presentTerminal(cwd: store.currentPath)
                }
            }
            .padding(10)

            Divider()

            // Main split view
            HSplitView {
                // Sidebar roots
                List(store.roots) { root in
                    Button {
                        store.navigate(to: root.path)
                    } label: {
                        Label(root.label, systemImage: iconForRootKind(root.kind))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.sidebar)
                .frame(minWidth: 140, idealWidth: 165, maxWidth: 220)

                // File list
                VStack(spacing: 0) {
                    if let err = store.fsError {
                        Text(err)
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.08))
                    }
                    List(store.filteredEntries) { entry in
                        HStack(spacing: 10) {
                            Image(systemName: entry.is_dir ? "folder.fill" : "doc.fill")
                                .foregroundStyle(entry.is_dir ? .blue : .secondary)
                            Text(entry.name)
                                .lineLimit(1)
                            Spacer()
                            if !entry.is_dir {
                                Text(ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            if entry.is_dir {
                                Button("终端") { store.presentTerminal(cwd: entry.path) }
                                    .controlSize(.mini)
                            } else {
                                Button("预览") { store.previewEntry(entry) }
                                    .controlSize(.mini)
                                Button("下载") { store.downloadEntry(entry) }
                                    .controlSize(.mini)
                            }
                            Button("重命名") {
                                renameTarget = entry
                                renameText = entry.name
                            }
                            .controlSize(.mini)
                            Button("删除", role: .destructive) {
                                store.deleteEntry(entry)
                            }
                            .controlSize(.mini)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            if entry.is_dir { store.navigate(to: entry.path) }
                            else { store.previewEntry(entry) }
                        }
                    }
                    .overlay {
                        if isDropTargeted {
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                                .padding(4)
                        }
                    }
                    .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                        for provider in providers {
                            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                                    Task { @MainActor in
                                        store.uploadLocalURLs([url])
                                    }
                                }
                            }
                        }
                        return true
                    }
                }
            }

            Divider()

            // Bottom transfer queue status bar
            HStack(spacing: 10) {
                Text(store.linkBadgeText)
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.14))
                    .clipShape(Capsule())

                if let active = store.transfers.first {
                    let pct = active.totalBytes > 0 ? Int((Double(active.transferredBytes) / Double(active.totalBytes)) * 100) : (active.state == 0 ? 100 : 0)
                    Text("\(active.direction == 0 ? "⬆" : "⬇") \(active.filename) · \(active.state == 0 ? "完成" : active.state == 3 ? "失败: \(active.error)" : "\(pct)%")")
                        .font(.system(size: 11.5))
                        .lineLimit(1)
                    if active.state == 1 || active.state == 2 {
                        Button("取消") { store.cancelTransfer(active.id) }
                            .controlSize(.mini)
                    }
                } else {
                    Text("拖拽本地文件到上方列表即可上传")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .onChange(of: store.currentPath) { _, next in
            pathInput = next
        }
        .alert("新建文件夹", isPresented: $showNewFolderAlert) {
            TextField("文件夹名称", text: $newFolderName)
            Button("取消", role: .cancel) {}
            Button("创建") { store.createFolder(named: newFolderName) }
        }
        .alert("重命名", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("新名称", text: $renameText)
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("确定") {
                if let target = renameTarget { store.renameEntry(target, to: renameText) }
                renameTarget = nil
            }
        }
        .sheet(item: $store.previewItem) { item in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("\(item.title) (\(ByteCountFormatter.string(fromByteCount: Int64(item.totalSize), countStyle: .file))\(item.truncated ? " · 已截断" : ""))")
                        .font(.headline)
                    Spacer()
                    Button("关闭") { store.previewItem = nil }
                }
                Divider()
                if item.mimeType.hasPrefix("image/"), let img = NSImage(data: item.data) {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        Text(String(decoding: item.data, as: UTF8.self))
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(16)
            .frame(minWidth: 520, minHeight: 380)
        }
    }

    private func pickAndUploadFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK {
            store.uploadLocalURLs(panel.urls)
        }
    }

    private func iconForRootKind(_ kind: String) -> String {
        switch kind {
        case "home": return "house"
        case "desktop": return "menubar.dock.rectangle"
        case "downloads": return "arrow.down.circle"
        case "documents": return "doc"
        case "drive": return "externaldrive"
        default: return "folder"
        }
    }
}

// MARK: - Native SwiftUI Remote Terminal Window

struct RemoteTerminalView: View {
    @ObservedObject var store: RemoteToolsStore
    @State private var commandLine: String = ""

    private var activeTab: RemoteTerminalTab? {
        store.terminalTabs.first { $0.id == store.activeTermID }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Tabs & toolbar
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(store.terminalTabs) { tab in
                            HStack(spacing: 4) {
                                Text("\(tab.shellName)\(tab.closed ? " (已退出)" : "")")
                                    .font(.system(size: 12, weight: tab.id == store.activeTermID ? .semibold : .regular))
                                Button {
                                    store.closeTerminalTab(tab.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(tab.id == store.activeTermID ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.1))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .onTapGesture { store.activeTermID = tab.id }
                        }
                        Button {
                            store.openNewTerminalTab()
                        } label: {
                            Image(systemName: "plus")
                        }
                        .controlSize(.small)
                    }
                }
                Spacer()
                Text(store.linkBadgeText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Button("📂 文件") {
                    store.presentFileManager(initialPath: activeTab?.cwd ?? "")
                }
                .controlSize(.small)
                Button("A-") { store.termFontSize = max(10, store.termFontSize - 1) }
                    .controlSize(.small)
                Button("A+") { store.termFontSize = min(22, store.termFontSize + 1) }
                    .controlSize(.small)
                Button("清屏") { store.clearActiveTerminal() }
                    .controlSize(.small)
            }
            .padding(8)

            Divider()

            // Terminal output viewport
            ScrollViewReader { proxy in
                ScrollView {
                    Text(activeTab?.output ?? "")
                        .font(.system(size: store.termFontSize, design: .monospaced))
                        .foregroundStyle(Color(white: 0.92))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .id("term-bottom")
                }
                .background(Color(red: 0.06, green: 0.06, blue: 0.08))
                .onChange(of: activeTab?.output.count ?? 0) { _, _ in
                    proxy.scrollTo("term-bottom", anchor: .bottom)
                }
            }

            if let err = activeTab?.errorMessage {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.12))
            }

            Divider()

            // Command input + quick control keys
            HStack(spacing: 6) {
                Button("Ctrl+C") { store.sendTerminalInput("\u{03}") }.controlSize(.small)
                Button("Tab") { store.sendTerminalInput("\t") }.controlSize(.small)
                Button("Esc") { store.sendTerminalInput("\u{1B}") }.controlSize(.small)
                TextField("输入命令后按回车发送至远端 Shell...", text: $commandLine)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5, design: .monospaced))
                    .onSubmit {
                        store.sendTerminalInput(commandLine + "\n")
                        commandLine = ""
                    }
                Button("发送") {
                    store.sendTerminalInput(commandLine + "\n")
                    commandLine = ""
                }
                .controlSize(.small)
            }
            .padding(8)
        }
    }
}
