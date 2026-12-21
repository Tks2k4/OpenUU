import AppKit
import SwiftTerm
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Models

struct FsTransferItem: Identifiable, Sendable {
    let id: String
    let direction: UInt32 // 0 = upload, 1 = download
    var filename: String
    var remotePath: String
    var localDestPath: String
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

@MainActor
final class RemoteTerminalTab: Identifiable, ObservableObject {
    let id: UInt32
    @Published var shellName: String
    @Published var cwd: String
    @Published var cols: Int = 100
    @Published var rows: Int = 30
    @Published var closed: Bool = false
    @Published var errorMessage: String? = nil

    let terminalView: TerminalView
    private var resizeWorkItem: DispatchWorkItem?
    private weak var store: RemoteToolsStore?

    init(id: UInt32, shellName: String, cwd: String, fontSize: CGFloat, store: RemoteToolsStore) {
        self.id = id
        self.shellName = shellName
        self.cwd = cwd
        self.store = store

        let tv = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        tv.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        tv.nativeForegroundColor = NSColor(white: 0.93, alpha: 1.0)
        tv.nativeBackgroundColor = NSColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0)
        tv.caretColor = NSColor(red: 0.35, green: 0.68, blue: 1.0, alpha: 1.0)
        tv.optionAsMetaKey = false
        self.terminalView = tv
        tv.terminalDelegate = self
    }

    func feedRawBytes(_ data: Data) {
        let bytes = [UInt8](data)
        terminalView.feed(byteArray: bytes[...])
    }

    func updateFontSize(_ size: CGFloat) {
        terminalView.font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    func clearBuffer() {
        let seq = Array("\u{1B}[2J\u{1B}[3J\u{1B}[H".utf8)
        terminalView.feed(byteArray: seq[...])
        terminalView.needsDisplay = true
    }
}

extension RemoteTerminalTab: TerminalViewDelegate {
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        let clampedCols = max(20, min(500, newCols))
        let clampedRows = max(5, min(200, newRows))
        if clampedCols == cols && clampedRows == rows { return }
        cols = clampedCols
        rows = clampedRows
        resizeWorkItem?.cancel()
        let tid = id
        let work = DispatchWorkItem { [weak self] in
            self?.store?.sendTerminalResize(termID: tid, cols: UInt32(clampedCols), rows: UInt32(clampedRows))
        }
        resizeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        // Ignore empty or noise titles; keep clean tab label
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let dir = directory, !dir.isEmpty else { return }
        if let url = URL(string: dir), url.isFileURL {
            cwd = url.path
        } else {
            cwd = dir
        }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        store?.sendTerminalRawBytes(termID: id, data: Data(data))
    }

    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link) {
            NSWorkspace.shared.open(url)
        }
    }
    func bell(source: TerminalView) {
        NSSound.beep()
    }
    func clipboardCopy(source: TerminalView, content: Data) {
        if let str = String(data: content, encoding: .utf8) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(str, forType: .string)
        }
    }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

// MARK: - SwiftTerm NSViewRepresentable Wrapper

private struct SwiftTermHostView: NSViewRepresentable {
    let tab: RemoteTerminalTab

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        attach(tab.terminalView, to: container)
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if nsView.subviews.first !== tab.terminalView {
            nsView.subviews.forEach { $0.removeFromSuperview() }
            attach(tab.terminalView, to: nsView)
        }
        DispatchQueue.main.async {
            nsView.window?.makeFirstResponder(tab.terminalView)
        }
    }

    private func attach(_ tv: TerminalView, to container: NSView) {
        tv.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(tv)
        NSLayoutConstraint.activate([
            tv.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            tv.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            tv.topAnchor.constraint(equalTo: container.topAnchor),
            tv.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}

// MARK: - Remote Tools Store

@MainActor
final class RemoteToolsStore: ObservableObject {
    let deviceName: String
    private weak var bridge: OpenUUBridge?
    private let getLinkLabel: () -> String

    @Published var isSessionConnected: Bool = false
    @Published var connectionStatusText: String = ""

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

    private var pendingOpenFilesPath: String? = nil
    private var pendingOpenTermCwd: String? = nil

    private var nextReqID: UInt64 = 1
    private var nextTermID: UInt32 = 1
    private var history: [String] = []
    private var historyIdx: Int = -1
    private var pendingOps: [UInt64: String] = [:]
    private var downloadDestByID: [String: String] = [:]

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

    var canGoBack: Bool { historyIdx > 0 }
    var canGoForward: Bool { historyIdx >= 0 && historyIdx + 1 < history.count }

    var activeTransferCount: Int {
        transfers.filter { $0.state == 1 || $0.state == 2 }.count
    }

    var overallTransferProgress: Double {
        let active = transfers.filter { $0.state == 1 || $0.state == 2 }
        let total = active.reduce(UInt64(0)) { $0 + $1.totalBytes }
        guard total > 0 else { return 0 }
        let done = active.reduce(UInt64(0)) { $0 + $1.transferredBytes }
        return min(1.0, Double(done) / Double(total))
    }

    var filteredEntries: [FsEntryModel] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return entries }
        return entries.filter { $0.name.lowercased().contains(q) }
    }

    var breadcrumbSegments: [(label: String, path: String)] {
        guard !currentPath.isEmpty else { return [] }
        let sep = pathSeparator
        if sep == "\\" {
            let parts = currentPath.split(separator: "\\", omittingEmptySubsequences: true).map(String.init)
            var out: [(String, String)] = []
            var acc = ""
            for (i, part) in parts.enumerated() {
                acc = i == 0 ? "\(part)\\" : (acc.hasSuffix("\\") ? "\(acc)\(part)" : "\(acc)\\\(part)")
                out.append((part, acc))
            }
            return out
        } else {
            var out: [(String, String)] = [("/", "/")]
            let parts = currentPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            var acc = ""
            for part in parts {
                acc += "/\(part)"
                out.append((part, acc))
            }
            return out
        }
    }

    func updateConnectionState(connected: Bool, statusMessage: String) {
        let becameConnected = connected && !isSessionConnected
        isSessionConnected = connected
        connectionStatusText = statusMessage
        if becameConnected {
            if let path = pendingOpenFilesPath {
                pendingOpenFilesPath = nil
                if roots.isEmpty { requestRoots() }
                if !path.isEmpty { navigate(to: path) }
            }
            if let cwd = pendingOpenTermCwd {
                pendingOpenTermCwd = nil
                if terminalTabs.isEmpty || !cwd.isEmpty {
                    openNewTerminalTab(cwd: cwd)
                }
            }
        }
    }

    // MARK: - Window Presenters

    func presentFileManager(initialPath: String = "") {
        if let win = fileWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if isSessionConnected {
                if roots.isEmpty { requestRoots() }
                if !initialPath.isEmpty && initialPath != currentPath {
                    navigate(to: initialPath)
                }
            } else {
                pendingOpenFilesPath = initialPath
            }
            return
        }
        let view = RemoteFileManagerView(store: self)
        let host = NSHostingController(rootView: view)
        let win = NSWindow(contentViewController: host)
        win.title = "文件管理 · \(deviceName)"
        win.setContentSize(NSSize(width: 960, height: 640))
        win.minSize = NSSize(width: 680, height: 440)
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.fileWindow = win
        if isSessionConnected {
            if roots.isEmpty { requestRoots() }
            if !initialPath.isEmpty { navigate(to: initialPath) }
        } else {
            pendingOpenFilesPath = initialPath
        }
    }

    func presentTerminal(cwd: String = "") {
        if let win = termWindow {
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if isSessionConnected {
                if terminalTabs.isEmpty || !cwd.isEmpty {
                    openNewTerminalTab(cwd: cwd)
                }
            } else {
                pendingOpenTermCwd = cwd
            }
            return
        }
        let view = RemoteTerminalView(store: self)
        let host = NSHostingController(rootView: view)
        let win = NSWindow(contentViewController: host)
        win.title = "远程终端 · \(deviceName)"
        win.setContentSize(NSSize(width: 860, height: 560))
        win.minSize = NSSize(width: 540, height: 360)
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.termWindow = win
        if isSessionConnected {
            if terminalTabs.isEmpty || !cwd.isEmpty {
                openNewTerminalTab(cwd: cwd)
            }
        } else {
            pendingOpenTermCwd = cwd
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
        guard isSessionConnected else { return }
        sendFsDict(["op": "get_roots"], tag: "get_roots")
    }

    func navigate(to path: String) {
        listDir(path, recordHistory: true)
    }

    func goBack() {
        guard canGoBack else { return }
        historyIdx -= 1
        listDir(history[historyIdx], recordHistory: false)
    }

    func goForward() {
        guard canGoForward else { return }
        historyIdx += 1
        listDir(history[historyIdx], recordHistory: false)
    }

    func goUp() {
        guard !parentPath.isEmpty else { return }
        navigate(to: parentPath)
    }

    func listDir(_ path: String, recordHistory: Bool = true) {
        guard isSessionConnected else { return }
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
        sendFsDict(["op": "mkdir", "path": joinPath(currentPath, trimmed)], tag: "mutate")
    }

    func renameEntry(_ entry: FsEntryModel, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != entry.name else { return }
        let parent = (entry.path as NSString).deletingLastPathComponent
        sendFsDict(["op": "rename", "from_path": entry.path, "to_path": joinPath(parent, trimmed)], tag: "mutate")
    }

    func deleteEntries(_ targets: [FsEntryModel]) {
        for entry in targets {
            sendFsDict(["op": "delete", "path": entry.path, "recursive": entry.is_dir], tag: "mutate")
        }
    }

    func previewEntry(_ entry: FsEntryModel) {
        guard !entry.is_dir else { return }
        sendFsDict(["op": "preview", "path": entry.path, "max_bytes": 262_144], tag: "preview")
    }

    func uploadLocalURLs(_ urls: [URL], destDir: String? = nil) {
        guard let bridge, isSessionConnected else { return }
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
                localDestPath: url.path,
                totalBytes: size,
                transferredBytes: 0,
                state: 1,
                error: "",
                linkMode: linkBadgeText
            ))
            _ = bridge.uploadFile(transferID: tid, localPath: url.path, remotePath: remotePath, offset: 0)
        }
    }

    func downloadEntryWithSavePanel(_ entry: FsEntryModel) {
        guard !entry.is_dir else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        startDownload(entry, to: dest.path)
    }

    func downloadEntriesToDownloadsFolder(_ targets: [FsEntryModel]) {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        for entry in targets where !entry.is_dir {
            let dest = downloads.appendingPathComponent(entry.name).path
            startDownload(entry, to: dest)
        }
    }

    private func startDownload(_ entry: FsEntryModel, to localDestPath: String) {
        guard let bridge, isSessionConnected else { return }
        let tid = "mac-dl-\(UUID().uuidString.prefix(8))"
        let reqID = nextReqID
        nextReqID += 1
        downloadDestByID[tid] = localDestPath
        upsertTransfer(FsTransferItem(
            id: tid,
            direction: 1,
            filename: entry.name,
            remotePath: entry.path,
            localDestPath: localDestPath,
            totalBytes: entry.size,
            transferredBytes: 0,
            state: 1,
            error: "",
            linkMode: linkBadgeText
        ))
        _ = bridge.downloadFile(reqID: reqID, transferID: tid, remotePath: entry.path, localDestPath: localDestPath, offset: 0)
    }

    func cancelTransfer(_ tid: String) {
        bridge?.cancelFileTransfer(tid)
    }

    // MARK: - Terminal Actions

    func openNewTerminalTab(cwd: String = "") {
        guard let bridge, isSessionConnected else { return }
        let tid = nextTermID
        nextTermID += 1
        let tab = RemoteTerminalTab(id: tid, shellName: "shell", cwd: cwd, fontSize: termFontSize, store: self)
        terminalTabs.append(tab)
        activeTermID = tid
        bridge.openTerminal(termID: tid, cols: UInt32(tab.cols), rows: UInt32(tab.rows), shell: "", cwd: cwd)
    }

    func closeTerminalTab(_ tid: UInt32) {
        bridge?.closeTerminal(termID: tid)
        terminalTabs.removeAll { $0.id == tid }
        if activeTermID == tid {
            activeTermID = terminalTabs.first?.id
        }
    }

    func sendTerminalRawBytes(termID: UInt32, data: Data) {
        guard let bridge, isSessionConnected else { return }
        bridge.writeTerminal(termID: termID, data: data)
    }

    func sendTerminalResize(termID: UInt32, cols: UInt32, rows: UInt32) {
        guard let bridge, isSessionConnected else { return }
        bridge.resizeTerminal(termID: termID, cols: cols, rows: rows)
    }

    func adjustTerminalFont(delta: CGFloat) {
        termFontSize = max(10, min(24, termFontSize + delta))
        for tab in terminalTabs {
            tab.updateFontSize(termFontSize)
        }
    }

    func resetTerminalFont() {
        termFontSize = 13
        for tab in terminalTabs {
            tab.updateFontSize(termFontSize)
        }
    }

    func clearActiveTerminal() {
        guard let tid = activeTermID, let tab = terminalTabs.first(where: { $0.id == tid }) else { return }
        tab.clearBuffer()
    }

    // MARK: - Event Dispatch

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
            let existingDest = downloadDestByID[tid] ?? transfers.first(where: { $0.id == tid })?.localDestPath ?? ""
            let finalDest = (evt.direction == 1 && evt.state == 0 && !(evt.remote_path ?? "").isEmpty)
                ? (evt.remote_path ?? existingDest)
                : existingDest
            upsertTransfer(FsTransferItem(
                id: tid,
                direction: evt.direction ?? 0,
                filename: evt.filename ?? "file",
                remotePath: evt.remote_path ?? "",
                localDestPath: finalDest,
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
            guard let tid = evt.term_id, let tab = terminalTabs.first(where: { $0.id == tid }) else { return }
            if evt.ok == true {
                tab.shellName = (evt.shell_name?.isEmpty == false) ? evt.shell_name! : "shell"
                tab.cwd = evt.cwd ?? tab.cwd
                tab.errorMessage = nil
            } else {
                tab.closed = true
                tab.errorMessage = evt.error ?? "远程终端启动失败"
            }

        case "term_data":
            guard let tid = evt.term_id,
                  let b64 = evt.data_b64,
                  let data = Data(base64Encoded: b64),
                  let tab = terminalTabs.first(where: { $0.id == tid }) else { return }
            tab.feedRawBytes(data)
            bridge?.sendTerminalCredit(termID: tid, bytes: UInt32(data.count))

        case "term_close":
            guard let tid = evt.term_id, let tab = terminalTabs.first(where: { $0.id == tid }) else { return }
            tab.closed = true
            if let notice = "\r\n\u{1B}[90m[进程已退出, exit=\(evt.exit_code ?? 0)]\u{1B}[0m\r\n".data(using: .utf8) {
                tab.feedRawBytes(notice)
            }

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
            if transfers.count > 40 {
                transfers.removeLast(transfers.count - 40)
            }
        }
    }

    private func joinPath(_ dir: String, _ name: String) -> String {
        if dir.isEmpty { return name }
        if dir.hasSuffix(pathSeparator) { return dir + name }
        return dir + pathSeparator + name
    }
}

// MARK: - Finder-Grade Remote File Manager Window

struct RemoteFileManagerView: View {
    @ObservedObject var store: RemoteToolsStore
    @State private var selection = Set<FsEntryModel.ID>()
    @State private var sortOrder: [KeyPathComparator<FsEntryModel>] = [
        .init(\.name, order: .forward)
    ]
    @State private var isEditingPath = false
    @State private var pathDraft = ""
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var renameTarget: FsEntryModel? = nil
    @State private var renameText = ""
    @State private var deleteTargets: [FsEntryModel] = []
    @State private var showTransfersPopover = false
    @State private var isDropTargeted = false

    private var sortedEntries: [FsEntryModel] {
        let base = store.filteredEntries
        let dirs = base.filter { $0.is_dir }.sorted(using: sortOrder)
        let files = base.filter { !$0.is_dir }.sorted(using: sortOrder)
        return dirs + files
    }

    private var selectedEntries: [FsEntryModel] {
        sortedEntries.filter { selection.contains($0.id) }
    }

    var body: some View {
        Group {
            if !store.isSessionConnected {
                VStack(spacing: 14) {
                    ProgressView().controlSize(.large)
                    Text("正在连接 \(store.deviceName)…")
                        .font(.headline)
                    if !store.connectionStatusText.isEmpty {
                        Text(store.connectionStatusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                NavigationSplitView {
                    List(store.roots) { root in
                        Button {
                            store.navigate(to: root.path)
                        } label: {
                            Label(root.label, systemImage: iconForRootKind(root.kind))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, 2)
                    }
                    .listStyle(.sidebar)
                    .navigationSplitViewColumnWidth(min: 150, ideal: 175, max: 230)
                } detail: {
                    fileDetailColumn
                }
                .searchable(text: $store.searchQuery, prompt: "筛选当前目录")
            }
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
        .alert("确认永久删除？", isPresented: Binding(get: { !deleteTargets.isEmpty }, set: { if !$0 { deleteTargets = [] } })) {
            Button("取消", role: .cancel) { deleteTargets = [] }
            Button("永久删除", role: .destructive) {
                store.deleteEntries(deleteTargets)
                deleteTargets = []
            }
        } message: {
            Text("将永久删除所选 \(deleteTargets.count) 项（远端没有废纸篓，此操作不可恢复）。")
        }
        .sheet(item: $store.previewItem) { item in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("\(item.title) (\(ByteCountFormatter.string(fromByteCount: Int64(item.totalSize), countStyle: .file))\(item.truncated ? " · 仅预览前 256 KB" : ""))")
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
            .frame(minWidth: 540, minHeight: 400)
        }
    }

    private var fileDetailColumn: some View {
        VStack(spacing: 0) {
            fileToolbarView
            Divider()
            if let err = store.fsError {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.system(size: 12))
                    Spacer()
                    if !store.parentPath.isEmpty {
                        Button("返回上级") { store.goUp() }
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.1))
            }
            ZStack {
                if sortedEntries.isEmpty && !store.isLoadingDir {
                    ContentUnavailableView {
                        Label("此文件夹为空", systemImage: "folder")
                    } description: {
                        Text("拖拽本地文件到此处即可上传，或点击下方按钮选择文件。")
                    } actions: {
                        Button("上传文件") { pickAndUploadFiles() }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    fileTableView
                }
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                        .padding(6)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDroppedProviders(providers, destDir: store.currentPath)
                return true
            }
            Divider()
            HStack(spacing: 10) {
                Text("● \(store.linkBadgeText)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("共 \(sortedEntries.count) 项\(selection.isEmpty ? "" : " · 已选 \(selection.count) 项")")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("拖拽本地文件可上传 · 右键更多操作")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }

    private var fileToolbarView: some View {
        HStack(spacing: 6) {
            Button { store.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!store.canGoBack)
            Button { store.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!store.canGoForward)
            Button { store.goUp() } label: { Image(systemName: "arrow.up") }
                .disabled(store.parentPath.isEmpty)
            Button { store.listDir(store.currentPath, recordHistory: false) } label: { Image(systemName: "arrow.clockwise") }

            if isEditingPath {
                TextField("输入远端路径按回车跳转", text: $pathDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit {
                        isEditingPath = false
                        store.navigate(to: pathDraft)
                    }
                Button("取消") { isEditingPath = false }
                    .controlSize(.small)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(Array(store.breadcrumbSegments.enumerated()), id: \.offset) { idx, seg in
                            if idx > 0 {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                            }
                            Button(seg.label) {
                                store.navigate(to: seg.path)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 12, weight: idx == store.breadcrumbSegments.count - 1 ? .semibold : .regular))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    pathDraft = store.currentPath
                    isEditingPath = true
                }
                Button {
                    pathDraft = store.currentPath
                    isEditingPath = true
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                .help("编辑路径 (⌘L)")
                .keyboardShortcut("l", modifiers: .command)
            }

            Toggle("隐藏", isOn: $store.showHidden)
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .onChange(of: store.showHidden) { _, _ in
                    store.listDir(store.currentPath, recordHistory: false)
                }

            Button { pickAndUploadFiles() } label: { Label("上传", systemImage: "square.and.arrow.up") }
                .controlSize(.small)
            Button {
                newFolderName = ""
                showNewFolderAlert = true
            } label: {
                Image(systemName: "folder.badge.plus")
            }
            .controlSize(.small)
            .help("新建文件夹")
            Button {
                store.presentTerminal(cwd: store.currentPath)
            } label: {
                Label("终端", systemImage: "terminal")
            }
            .controlSize(.small)
            .help("在当前目录打开终端 (⌥⌘T)")
            .keyboardShortcut("t", modifiers: [.command, .option])

            Button {
                showTransfersPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    if store.activeTransferCount > 0 {
                        ProgressView(value: store.overallTransferProgress)
                            .progressViewStyle(.circular)
                            .controlSize(.mini)
                        Text("\(store.activeTransferCount)")
                            .font(.system(size: 11, design: .monospaced))
                    } else {
                        Image(systemName: "arrow.up.arrow.down.circle")
                    }
                }
            }
            .controlSize(.small)
            .popover(isPresented: $showTransfersPopover, arrowEdge: .bottom) {
                TransferQueuePopover(store: store)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var fileTableView: some View {
        Table(sortedEntries, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("名称", value: \.name) { entry in
                fileNameCell(entry)
            }
            .width(min: 220, ideal: 360)

            TableColumn("大小", value: \.size) { entry in
                Text(entry.is_dir ? "--" : ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 95, max: 130)

            TableColumn("修改时间", value: \.modified_ms) { entry in
                Text(formatModifiedDate(entry.modified_ms))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .width(min: 120, ideal: 155, max: 190)
        }
        .opacity(store.isLoadingDir ? 0.55 : 1.0)
        .contextMenu(forSelectionType: FsEntryModel.ID.self) { ids in
            fileContextMenu(for: ids)
        } primaryAction: { ids in
            guard let firstID = ids.first,
                  let entry = sortedEntries.first(where: { $0.id == firstID }) else { return }
            if entry.is_dir {
                store.navigate(to: entry.path)
            } else {
                store.previewEntry(entry)
            }
        }
    }

    private func fileNameCell(_ entry: FsEntryModel) -> some View {
        HStack(spacing: 8) {
            Image(systemName: entry.is_dir ? "folder.fill" : "doc.fill")
                .foregroundStyle(entry.is_dir ? Color.blue : Color.secondary)
            Text(entry.name)
                .lineLimit(1)
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            let target = entry.is_dir ? entry.path : store.currentPath
            handleDroppedProviders(providers, destDir: target)
            return true
        }
    }

    @ViewBuilder
    private func fileContextMenu(for ids: Set<FsEntryModel.ID>) -> some View {
        let items = sortedEntries.filter { ids.contains($0.id) }
        if items.count == 1, let single = items.first {
            if single.is_dir {
                Button("打开文件夹") { store.navigate(to: single.path) }
                Button("在此打开终端") { store.presentTerminal(cwd: single.path) }
            } else {
                Button("快速预览") { store.previewEntry(single) }
                Button("下载到…") { store.downloadEntryWithSavePanel(single) }
                Button("下载到「下载」文件夹") { store.downloadEntriesToDownloadsFolder([single]) }
            }
            Divider()
            Button("重命名") {
                renameTarget = single
                renameText = single.name
            }
            Button("复制远端路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(single.path, forType: .string)
            }
            Divider()
            Button("永久删除", role: .destructive) { deleteTargets = [single] }
        } else if !items.isEmpty {
            let filesOnly = items.filter { !$0.is_dir }
            if !filesOnly.isEmpty {
                Button("批量下载 \(filesOnly.count) 个文件到「下载」文件夹") {
                    store.downloadEntriesToDownloadsFolder(filesOnly)
                }
            }
            Divider()
            Button("永久删除所选 \(items.count) 项", role: .destructive) {
                deleteTargets = items
            }
        } else {
            Button("上传文件到此目录") { pickAndUploadFiles() }
            Button("新建文件夹") {
                newFolderName = ""
                showNewFolderAlert = true
            }
            Button("在此打开终端") { store.presentTerminal(cwd: store.currentPath) }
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

    private func handleDroppedProviders(_ providers: [NSItemProvider], destDir: String) {
        for provider in providers {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    Task { @MainActor in
                        store.uploadLocalURLs([url], destDir: destDir)
                    }
                }
            }
        }
    }

    private func formatModifiedDate(_ ms: UInt64) -> String {
        guard ms > 0 else { return "--" }
        let d = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        return d.formatted(date: .abbreviated, time: .shortened)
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

private struct TransferQueuePopover: View {
    @ObservedObject var store: RemoteToolsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("传输列表")
                    .font(.headline)
                Spacer()
                Text(store.linkBadgeText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            if store.transfers.isEmpty {
                Text("暂无传输记录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(store.transfers) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("\(item.direction == 0 ? "⬆" : "⬇") \(item.filename)")
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                    Spacer()
                                    if item.state == 1 || item.state == 2 {
                                        Button("取消") { store.cancelTransfer(item.id) }
                                            .controlSize(.mini)
                                    } else if item.state == 0 && item.direction == 1 && !item.localDestPath.isEmpty {
                                        Button("在访达中显示") {
                                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.localDestPath)])
                                        }
                                        .controlSize(.mini)
                                    }
                                }
                                if item.state == 1 || item.state == 2 {
                                    let frac = item.totalBytes > 0 ? min(1.0, Double(item.transferredBytes) / Double(item.totalBytes)) : 0
                                    ProgressView(value: frac)
                                } else {
                                    Text(item.state == 0 ? "已完成" : item.state == 4 ? "已取消" : "失败: \(item.error)")
                                        .font(.caption2)
                                        .foregroundStyle(item.state == 3 ? .red : .secondary)
                                }
                            }
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(12)
        .frame(width: 320)
    }
}

// MARK: - Real SwiftTerm Interactive Remote Terminal Window

struct RemoteTerminalView: View {
    @ObservedObject var store: RemoteToolsStore
    @State private var isDropTargeted = false

    private var activeTab: RemoteTerminalTab? {
        store.terminalTabs.first { $0.id == store.activeTermID }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Tabs & Toolbar
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(store.terminalTabs) { tab in
                            HStack(spacing: 5) {
                                Image(systemName: "terminal")
                                    .font(.system(size: 10))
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
                            .padding(.horizontal, 9)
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
                        .disabled(!store.isSessionConnected)
                        .keyboardShortcut("t", modifiers: .command)
                    }
                }
                Spacer()
                Button {
                    store.presentFileManager(initialPath: activeTab?.cwd ?? "")
                } label: {
                    Label("文件管理", systemImage: "folder")
                }
                .controlSize(.small)
                .help("在文件管理中打开当前目录")
                Button { store.adjustTerminalFont(delta: -1) } label: { Text("A-") }
                    .controlSize(.small)
                    .keyboardShortcut("-", modifiers: .command)
                Button { store.adjustTerminalFont(delta: 1) } label: { Text("A+") }
                    .controlSize(.small)
                    .keyboardShortcut("+", modifiers: .command)
                Button { store.clearActiveTerminal() } label: { Text("清屏") }
                    .controlSize(.small)
                    .keyboardShortcut("k", modifiers: .command)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            Divider()

            // True Interactive SwiftTerm Viewport
            ZStack {
                if !store.isSessionConnected {
                    VStack(spacing: 14) {
                        ProgressView().controlSize(.large)
                        Text("正在连接 \(store.deviceName)…")
                            .font(.headline)
                        if !store.connectionStatusText.isEmpty {
                            Text(store.connectionStatusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(red: 0.08, green: 0.08, blue: 0.10))
                } else if let tab = activeTab {
                    SwiftTermHostView(tab: tab)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView {
                        Label("暂无活跃终端", systemImage: "terminal")
                    } actions: {
                        Button("新建终端 (⌘T)") { store.openNewTerminalTab() }
                            .buttonStyle(.borderedProminent)
                    }
                }

                if let err = activeTab?.errorMessage {
                    VStack {
                        Spacer()
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(err)
                                .font(.system(size: 12.5))
                            Spacer()
                        }
                        .padding(10)
                        .background(.ultraThinMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .padding(12)
                    }
                }
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                        .padding(4)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                let dest = activeTab?.cwd ?? store.currentPath
                for provider in providers {
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                            Task { @MainActor in
                                store.uploadLocalURLs([url], destDir: dest)
                            }
                        }
                    }
                }
                return true
            }

            Divider()

            // Status bar: Link mode, RTT, cols x rows, encoding
            HStack(spacing: 10) {
                Text("● \(store.linkBadgeText)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                if let tab = activeTab {
                    Text("\(tab.cols)×\(tab.rows)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if !tab.cwd.isEmpty {
                        Text(tab.cwd)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer()
                Text("UTF-8 · 拖拽文件到此上传至当前目录")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
        }
    }
}
