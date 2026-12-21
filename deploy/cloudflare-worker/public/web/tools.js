// OpenUU Web — Remote File Manager & Remote Terminal Module
// Works identically over WebRTC P2P and iroh Relay via the unified OpenUUWebTransport.

function base64ToUint8Array(b64) {
  if (!b64) return new Uint8Array(0);
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function uint8ArrayToBase64(bytes) {
  let bin = "";
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    bin += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
  }
  return btoa(bin);
}

function formatBytes(n) {
  if (!Number.isFinite(n) || n < 0) return "--";
  if (n < 1024) return `${n} B`;
  const units = ["KB", "MB", "GB", "TB"];
  let v = n / 1024;
  let u = 0;
  while (v >= 1024 && u < units.length - 1) {
    v /= 1024;
    u++;
  }
  return `${v.toFixed(v >= 100 ? 0 : 1)} ${units[u]}`;
}

function formatTime(ms) {
  if (!ms) return "--";
  try {
    return new Date(ms).toLocaleString();
  } catch {
    return "--";
  }
}

function escapeHtml(s) {
  return String(s)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

function joinRemotePath(dir, name, sep = "/") {
  if (!dir) return name;
  const cleanDir = dir.endsWith(sep) ? dir.slice(0, -sep.length) : dir;
  return `${cleanDir}${sep}${name}`;
}

// Lightweight ANSI/VT100 SGR color + control parser for crisp, zero-CDN terminal output.
const ANSI_COLORS = [
  "#18181b", "#ef4444", "#22c55e", "#eab308", "#3b82f6", "#a855f7", "#06b6d4", "#e4e4e7",
  "#71717a", "#f87171", "#4ade80", "#facc15", "#60a5fa", "#c084fc", "#22d3ee", "#fafafa",
];

class SimpleAnsiTerminal {
  constructor() {
    this.lines = [""];
    this.cursorRow = 0;
    this.cursorCol = 0;
    this.fg = null;
    this.bold = false;
    this.escBuf = "";
    this.inEsc = false;
    this.maxLines = 2000;
  }

  clear() {
    this.lines = [""];
    this.cursorRow = 0;
    this.cursorCol = 0;
  }

  write(text) {
    for (let i = 0; i < text.length; i++) {
      const ch = text[i];
      if (this.inEsc) {
        this.escBuf += ch;
        if (this.escBuf.startsWith("[")) {
          if (/[A-Za-z~]/.test(ch)) {
            this.handleCsi(this.escBuf.slice(1, -1), ch);
            this.inEsc = false;
            this.escBuf = "";
          } else if (this.escBuf.length > 32) {
            this.inEsc = false;
            this.escBuf = "";
          }
        } else if (this.escBuf.startsWith("]")) {
          if (ch === "\x07" || this.escBuf.endsWith("\x1b\\") || this.escBuf.length > 256) {
            this.inEsc = false;
            this.escBuf = "";
          }
        } else {
          this.inEsc = false;
          this.escBuf = "";
        }
        continue;
      }
      if (ch === "\x1b") {
        this.inEsc = true;
        this.escBuf = "";
      } else if (ch === "\r") {
        this.cursorCol = 0;
      } else if (ch === "\n") {
        this.cursorRow++;
        this.cursorCol = 0;
        while (this.lines.length <= this.cursorRow) this.lines.push("");
        if (this.lines.length > this.maxLines) {
          const drop = this.lines.length - this.maxLines;
          this.lines.splice(0, drop);
          this.cursorRow = Math.max(0, this.cursorRow - drop);
        }
      } else if (ch === "\x08") {
        this.cursorCol = Math.max(0, this.cursorCol - 1);
      } else if (ch === "\x07") {
        // bell
      } else if (ch >= " " || ch === "\t") {
        const str = ch === "\t" ? "    " : ch;
        const line = this.lines[this.cursorRow] || "";
        const padded =
          this.cursorCol > line.length
            ? line + " ".repeat(this.cursorCol - line.length)
            : line;
        this.lines[this.cursorRow] =
          padded.slice(0, this.cursorCol) + str + padded.slice(this.cursorCol + str.length);
        this.cursorCol += str.length;
      }
    }
  }

  handleCsi(params, cmd) {
    if (cmd === "J" && (params === "2" || params === "3" || params === "")) {
      this.clear();
    } else if (cmd === "K") {
      const line = this.lines[this.cursorRow] || "";
      if (params === "" || params === "0") {
        this.lines[this.cursorRow] = line.slice(0, this.cursorCol);
      } else if (params === "2") {
        this.lines[this.cursorRow] = "";
      }
    } else if (cmd === "H" || cmd === "f") {
      const parts = params.split(";").map((x) => parseInt(x, 10) || 1);
      this.cursorRow = Math.max(0, Math.min(this.lines.length - 1, (parts[0] || 1) - 1));
      this.cursorCol = Math.max(0, (parts[1] || 1) - 1);
    } else if (cmd === "D") {
      const n = parseInt(params, 10) || 1;
      this.cursorCol = Math.max(0, this.cursorCol - n);
    } else if (cmd === "C") {
      const n = parseInt(params, 10) || 1;
      this.cursorCol += n;
    } else if (cmd === "m") {
      const codes = (params || "0").split(";").map((x) => parseInt(x, 10) || 0);
      for (const c of codes) {
        if (c === 0) {
          this.fg = null;
          this.bold = false;
        } else if (c === 1) {
          this.bold = true;
        } else if (c >= 30 && c <= 37) {
          this.fg = ANSI_COLORS[c - 30];
        } else if (c >= 90 && c <= 97) {
          this.fg = ANSI_COLORS[8 + (c - 90)];
        }
      }
    }
  }

  renderText() {
    return this.lines.join("\n");
  }
}

export class RemoteToolsController {
  constructor({ getTransport, showToast, getLang }) {
    this.getTransport = getTransport;
    this.showToast = showToast;
    this.getLang = getLang;

    this.reqSeq = 1;
    this.pendingFs = new Map();
    this.downloads = new Map();
    this.transfers = new Map();

    // File manager state
    this.pathSep = "/";
    this.currentPath = "";
    this.parentPath = "";
    this.roots = [];
    this.entries = [];
    this.showHidden = false;
    this.searchQuery = "";
    this.history = [];
    this.historyIdx = -1;
    this.queueExpanded = false;

    // Terminal state
    this.nextTermId = 1;
    this.terminals = new Map(); // term_id -> { id, title, cwd, shellName, emu, closed, fontSize }
    this.activeTermId = null;
    this.ctrlSticky = false;
    this.altSticky = false;
    this.decoder = new TextDecoder("utf-8", { fatal: false });
    this.encoder = new TextEncoder();

    this.mounted = false;
    this.activeModal = null; // "files" | "terminal" | null
  }

  ensureMounted() {
    if (this.mounted) return;
    this.mounted = true;

    const root = document.createElement("div");
    root.id = "openuu-tools-overlay";
    root.className = "tools-overlay";
    root.hidden = true;
    root.innerHTML = `
      <div class="tools-window" id="tools-files-panel" hidden>
        <div class="tools-header">
          <div class="tools-title-group">
            <span class="tools-title" id="fm-title">远程文件管理</span>
            <span class="tools-link-badge" id="fm-link-badge">--</span>
          </div>
          <div class="tools-header-actions">
            <button type="button" class="btn btn-ghost btn-xs" id="fm-open-term-btn">在此打开终端</button>
            <button type="button" class="btn btn-ghost btn-xs" id="fm-upload-btn">上传文件</button>
            <button type="button" class="btn btn-ghost btn-xs" id="fm-mkdir-btn">新建文件夹</button>
            <button type="button" class="btn btn-ghost btn-xs" id="fm-close-btn">✕</button>
          </div>
          <input type="file" id="fm-file-input" multiple hidden />
        </div>
        <div class="fm-toolbar">
          <div class="fm-nav-btns">
            <button type="button" class="icon-btn" id="fm-back" title="后退">←</button>
            <button type="button" class="icon-btn" id="fm-up" title="上级目录">↑</button>
            <button type="button" class="icon-btn" id="fm-refresh" title="刷新">↻</button>
          </div>
          <form id="fm-path-form" class="fm-path-form">
            <input id="fm-path-input" class="fm-path-input" type="text" autocomplete="off" spellcheck="false" />
          </form>
          <input id="fm-search-input" class="fm-search-input" type="search" placeholder="筛选当前目录..." />
          <label class="fm-hidden-toggle">
            <input type="checkbox" id="fm-show-hidden" />
            <span>隐藏文件</span>
          </label>
        </div>
        <div class="fm-body">
          <aside class="fm-sidebar" id="fm-roots-list"></aside>
          <div class="fm-main" id="fm-drop-zone">
            <div class="fm-table-wrap">
              <table class="fm-table">
                <thead>
                  <tr>
                    <th>名称</th>
                    <th class="col-size">大小</th>
                    <th class="col-mtime">修改时间</th>
                    <th class="col-actions">操作</th>
                  </tr>
                </thead>
                <tbody id="fm-entries-body"></tbody>
              </table>
            </div>
            <div class="fm-preview-drawer" id="fm-preview-drawer" hidden>
              <div class="fm-preview-head">
                <span id="fm-preview-title">预览</span>
                <button type="button" class="btn btn-ghost btn-xs" id="fm-preview-close">关闭</button>
              </div>
              <div class="fm-preview-content" id="fm-preview-content"></div>
            </div>
          </div>
        </div>
        <div class="fm-queue-bar" id="fm-queue-bar">
          <div class="fm-queue-summary" id="fm-queue-summary">
            <span id="fm-queue-text">传输队列空闲 · 支持直接拖拽本地文件到此窗口上传</span>
            <button type="button" class="btn btn-ghost btn-xs" id="fm-queue-toggle">展开</button>
          </div>
          <div class="fm-queue-list" id="fm-queue-list" hidden></div>
        </div>
      </div>

      <div class="tools-window" id="tools-term-panel" hidden>
        <div class="tools-header">
          <div class="term-tabs-strip" id="term-tabs-strip"></div>
          <div class="tools-header-actions">
            <span class="tools-link-badge" id="term-link-badge">--</span>
            <button type="button" class="btn btn-ghost btn-xs" id="term-open-fm-btn">📂 文件管理</button>
            <button type="button" class="btn btn-ghost btn-xs" id="term-font-dec">A-</button>
            <button type="button" class="btn btn-ghost btn-xs" id="term-font-inc">A+</button>
            <button type="button" class="btn btn-ghost btn-xs" id="term-clear-btn">清屏</button>
            <button type="button" class="btn btn-ghost btn-xs" id="term-close-btn">✕</button>
          </div>
        </div>
        <div class="term-viewport-wrap" id="term-drop-zone">
          <pre id="term-screen" class="term-screen" tabindex="0"></pre>
          <div id="term-error-banner" class="term-error-banner" hidden></div>
        </div>
        <div class="term-accessory-bar" id="term-accessory-bar">
          <button type="button" class="keycap" data-seq="\x1b">ESC</button>
          <button type="button" class="keycap" data-seq="\t">TAB</button>
          <button type="button" class="keycap" id="term-key-ctrl">CTRL</button>
          <button type="button" class="keycap" id="term-key-alt">ALT</button>
          <button type="button" class="keycap" data-seq="\x03">Ctrl+C</button>
          <button type="button" class="keycap" data-seq="\x1b[A">↑</button>
          <button type="button" class="keycap" data-seq="\x1b[B">↓</button>
          <button type="button" class="keycap" data-seq="\x1b[D">←</button>
          <button type="button" class="keycap" data-seq="\x1b[C">→</button>
          <button type="button" class="keycap" data-seq="/">/</button>
          <button type="button" class="keycap" data-seq="~">~</button>
          <button type="button" class="keycap" data-seq="|">|</button>
          <button type="button" class="keycap" data-seq="-">-</button>
          <button type="button" class="keycap" data-seq="ls -la\n">ls -la</button>
          <button type="button" class="keycap" data-seq="pwd\n">pwd</button>
        </div>
      </div>
    `;
    document.body.appendChild(root);
    this.dom = {
      overlay: root,
      filesPanel: root.querySelector("#tools-files-panel"),
      termPanel: root.querySelector("#tools-term-panel"),
      fmLinkBadge: root.querySelector("#fm-link-badge"),
      fmRootsList: root.querySelector("#fm-roots-list"),
      fmEntriesBody: root.querySelector("#fm-entries-body"),
      fmPathInput: root.querySelector("#fm-path-input"),
      fmPathForm: root.querySelector("#fm-path-form"),
      fmSearchInput: root.querySelector("#fm-search-input"),
      fmShowHidden: root.querySelector("#fm-show-hidden"),
      fmFileInput: root.querySelector("#fm-file-input"),
      fmDropZone: root.querySelector("#fm-drop-zone"),
      fmPreviewDrawer: root.querySelector("#fm-preview-drawer"),
      fmPreviewTitle: root.querySelector("#fm-preview-title"),
      fmPreviewContent: root.querySelector("#fm-preview-content"),
      fmQueueText: root.querySelector("#fm-queue-text"),
      fmQueueList: root.querySelector("#fm-queue-list"),
      fmQueueToggle: root.querySelector("#fm-queue-toggle"),
      termTabsStrip: root.querySelector("#term-tabs-strip"),
      termLinkBadge: root.querySelector("#term-link-badge"),
      termScreen: root.querySelector("#term-screen"),
      termDropZone: root.querySelector("#term-drop-zone"),
      termErrorBanner: root.querySelector("#term-error-banner"),
      termKeyCtrl: root.querySelector("#term-key-ctrl"),
      termKeyAlt: root.querySelector("#term-key-alt"),
    };
    this.bindEvents();
  }

  bindEvents() {
    const d = this.dom;
    d.overlay.querySelector("#fm-close-btn").addEventListener("click", () => this.close());
    d.overlay.querySelector("#term-close-btn").addEventListener("click", () => this.close());
    d.overlay.querySelector("#fm-back").addEventListener("click", () => this.goBack());
    d.overlay.querySelector("#fm-up").addEventListener("click", () => {
      if (this.parentPath) this.navigate(this.parentPath);
    });
    d.overlay.querySelector("#fm-refresh").addEventListener("click", () => this.listDir(this.currentPath));
    d.overlay.querySelector("#fm-upload-btn").addEventListener("click", () => d.fmFileInput.click());
    d.overlay.querySelector("#fm-mkdir-btn").addEventListener("click", () => this.promptMkdir());
    d.overlay.querySelector("#fm-open-term-btn").addEventListener("click", () => {
      this.openTerminal(this.currentPath);
    });
    d.overlay.querySelector("#term-open-fm-btn").addEventListener("click", () => {
      const tab = this.terminals.get(this.activeTermId);
      this.openFiles(tab?.cwd || this.currentPath);
    });
    d.overlay.querySelector("#fm-preview-close").addEventListener("click", () => {
      d.fmPreviewDrawer.hidden = true;
    });
    d.fmQueueToggle.addEventListener("click", () => {
      this.queueExpanded = !this.queueExpanded;
      d.fmQueueList.hidden = !this.queueExpanded;
      d.fmQueueToggle.textContent = this.queueExpanded ? "收起" : "展开";
    });
    d.fmPathForm.addEventListener("submit", (e) => {
      e.preventDefault();
      this.navigate(d.fmPathInput.value.trim());
    });
    d.fmSearchInput.addEventListener("input", () => {
      this.searchQuery = d.fmSearchInput.value.trim().toLowerCase();
      this.renderEntries();
    });
    d.fmShowHidden.addEventListener("change", () => {
      this.showHidden = d.fmShowHidden.checked;
      this.listDir(this.currentPath);
    });
    d.fmFileInput.addEventListener("change", () => {
      if (d.fmFileInput.files?.length) {
        this.uploadFiles(Array.from(d.fmFileInput.files), this.currentPath);
        d.fmFileInput.value = "";
      }
    });

    // Drag & drop upload into File Manager
    d.fmDropZone.addEventListener("dragover", (e) => {
      e.preventDefault();
      d.fmDropZone.classList.add("drag-over");
    });
    d.fmDropZone.addEventListener("dragleave", () => d.fmDropZone.classList.remove("drag-over"));
    d.fmDropZone.addEventListener("drop", (e) => {
      e.preventDefault();
      d.fmDropZone.classList.remove("drag-over");
      const files = Array.from(e.dataTransfer?.files || []);
      if (files.length) this.uploadFiles(files, this.currentPath);
    });

    // Drag & drop upload into Terminal (uploads directly into terminal cwd)
    d.termDropZone.addEventListener("dragover", (e) => {
      e.preventDefault();
      d.termDropZone.classList.add("drag-over");
    });
    d.termDropZone.addEventListener("dragleave", () => d.termDropZone.classList.remove("drag-over"));
    d.termDropZone.addEventListener("drop", (e) => {
      e.preventDefault();
      d.termDropZone.classList.remove("drag-over");
      const files = Array.from(e.dataTransfer?.files || []);
      const tab = this.terminals.get(this.activeTermId);
      if (files.length && tab?.cwd) {
        this.uploadFiles(files, tab.cwd);
        this.showToast(`正在上传 ${files.length} 个文件到终端目录 ${tab.cwd}`);
      }
    });

    // Terminal controls
    d.overlay.querySelector("#term-font-dec").addEventListener("click", () => this.adjustTermFont(-1));
    d.overlay.querySelector("#term-font-inc").addEventListener("click", () => this.adjustTermFont(1));
    d.overlay.querySelector("#term-clear-btn").addEventListener("click", () => {
      const tab = this.terminals.get(this.activeTermId);
      if (tab) {
        tab.emu.clear();
        this.renderActiveTerminal();
      }
    });

    // Terminal keyboard input
    d.termScreen.addEventListener("keydown", (e) => {
      if (this.activeModal !== "terminal" || this.activeTermId == null) return;
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "v") return; // allow native paste event
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "c" && window.getSelection()?.toString()) {
        return; // allow copy when text selected
      }
      e.preventDefault();
      const seq = this.keyEventToAnsi(e);
      if (seq) this.sendTermInput(this.activeTermId, seq);
    });
    d.termScreen.addEventListener("paste", (e) => {
      if (this.activeModal !== "terminal" || this.activeTermId == null) return;
      const text = e.clipboardData?.getData("text");
      if (text) {
        e.preventDefault();
        this.sendTermInput(this.activeTermId, text);
      }
    });

    // Mobile/Touch Snug Terminal Accessory Bar
    d.overlay.querySelector("#term-accessory-bar").addEventListener("click", (e) => {
      const btn = e.target.closest("button");
      if (!btn || this.activeTermId == null) return;
      if (btn === d.termKeyCtrl) {
        this.ctrlSticky = !this.ctrlSticky;
        btn.classList.toggle("active", this.ctrlSticky);
        d.termScreen.focus();
        return;
      }
      if (btn === d.termKeyAlt) {
        this.altSticky = !this.altSticky;
        btn.classList.toggle("active", this.altSticky);
        d.termScreen.focus();
        return;
      }
      const seq = btn.dataset.seq;
      if (seq) {
        this.sendTermInput(this.activeTermId, seq);
        d.termScreen.focus();
      }
    });
  }

  keyEventToAnsi(e) {
    const ctrl = e.ctrlKey || this.ctrlSticky;
    const alt = e.altKey || this.altSticky;
    if (this.ctrlSticky) {
      this.ctrlSticky = false;
      this.dom.termKeyCtrl.classList.remove("active");
    }
    if (this.altSticky) {
      this.altSticky = false;
      this.dom.termKeyAlt.classList.remove("active");
    }
    switch (e.key) {
      case "Enter": return "\r";
      case "Backspace": return "\x7f";
      case "Tab": return "\t";
      case "Escape": return "\x1b";
      case "ArrowUp": return "\x1b[A";
      case "ArrowDown": return "\x1b[B";
      case "ArrowRight": return "\x1b[C";
      case "ArrowLeft": return "\x1b[D";
      case "Home": return "\x1b[H";
      case "End": return "\x1b[F";
      case "Delete": return "\x1b[3~";
      case "PageUp": return "\x1b[5~";
      case "PageDown": return "\x1b[6~";
      default: break;
    }
    if (e.key.length === 1) {
      if (ctrl) {
        const code = e.key.toUpperCase().charCodeAt(0);
        if (code >= 64 && code <= 95) return String.fromCharCode(code - 64);
      }
      return alt ? `\x1b${e.key}` : e.key;
    }
    return "";
  }

  updateLinkBadges() {
    if (!this.mounted) return;
    const tr = this.getTransport();
    const mode = tr?.getLinkModeLabel?.() || "relay";
    const text = mode === "p2p" ? "🟢 P2P 直连" : "🟡 中继传输";
    this.dom.fmLinkBadge.textContent = text;
    this.dom.termLinkBadge.textContent = text;
  }

  async openFiles(initialPath = "") {
    this.ensureMounted();
    this.activeModal = "files";
    this.dom.overlay.hidden = false;
    this.dom.filesPanel.hidden = false;
    this.dom.termPanel.hidden = true;
    this.updateLinkBadges();

    if (this.roots.length === 0) {
      try {
        const resp = await this.sendFsRpc({ op: "get_roots" });
        if (resp.ok && resp.result_json) {
          this.pathSep = resp.result_json.path_separator || "/";
          this.roots = resp.result_json.roots || [];
          this.renderRoots();
          await this.navigate(initialPath || resp.result_json.home_path || "");
        } else {
          this.showToast(resp.error || "无法读取远端目录");
        }
      } catch (e) {
        this.showToast(String(e));
      }
    } else if (initialPath && initialPath !== this.currentPath) {
      await this.navigate(initialPath);
    } else if (!this.currentPath) {
      await this.navigate("");
    }
  }

  openTerminal(cwd = "") {
    this.ensureMounted();
    this.activeModal = "terminal";
    this.dom.overlay.hidden = false;
    this.dom.filesPanel.hidden = true;
    this.dom.termPanel.hidden = false;
    this.updateLinkBadges();

    if (this.terminals.size === 0 || cwd) {
      this.createTerminalTab(cwd);
    } else {
      this.renderTermTabs();
      this.renderActiveTerminal();
    }
    this.dom.termScreen.focus();
  }

  close() {
    if (!this.mounted) return;
    this.activeModal = null;
    this.dom.overlay.hidden = true;
    this.dom.filesPanel.hidden = true;
    this.dom.termPanel.hidden = true;
  }

  resetOnDisconnect() {
    this.roots = [];
    this.entries = [];
    this.currentPath = "";
    this.terminals.clear();
    this.activeTermId = null;
    this.pendingFs.clear();
    this.downloads.clear();
    this.close();
  }

  // ---- File Manager RPCs ----

  sendFsRpc(payload) {
    const tr = this.getTransport();
    if (!tr) return Promise.reject(new Error("未连接远端设备"));
    const reqId = this.reqSeq++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pendingFs.delete(reqId);
        reject(new Error("文件操作超时"));
      }, 15000);
      this.pendingFs.set(reqId, { resolve, reject, timer });
      tr.sendControl({ type: "fs_req", req_id: reqId, ...payload });
    });
  }

  async navigate(path) {
    const ok = await this.listDir(path);
    if (ok) {
      if (this.history[this.historyIdx] !== this.currentPath) {
        this.history = this.history.slice(0, this.historyIdx + 1);
        this.history.push(this.currentPath);
        this.historyIdx = this.history.length - 1;
      }
    }
  }

  async goBack() {
    if (this.historyIdx > 0) {
      this.historyIdx--;
      await this.listDir(this.history[this.historyIdx]);
    }
  }

  async listDir(path) {
    try {
      const resp = await this.sendFsRpc({
        op: "list_dir",
        path: path || "",
        show_hidden: this.showHidden,
      });
      if (!resp.ok) {
        this.showToast(resp.error || "目录读取失败");
        return false;
      }
      const data = resp.result_json || {};
      this.currentPath = data.path || path;
      this.parentPath = data.parent_path || "";
      this.entries = data.entries || [];
      this.dom.fmPathInput.value = this.currentPath;
      this.renderEntries();
      return true;
    } catch (e) {
      this.showToast(String(e));
      return false;
    }
  }

  renderRoots() {
    const icons = {
      home: "🏠",
      desktop: "🖥",
      downloads: "📥",
      documents: "📄",
      drive: "💾",
      root: "🗂",
      custom: "📁",
    };
    this.dom.fmRootsList.innerHTML = this.roots
      .map(
        (r) => `<button type="button" class="fm-root-item" data-path="${escapeHtml(r.path)}">
          <span>${icons[r.kind] || "📁"}</span>
          <span>${escapeHtml(r.label)}</span>
        </button>`
      )
      .join("");
    this.dom.fmRootsList.querySelectorAll(".fm-root-item").forEach((btn) => {
      btn.addEventListener("click", () => this.navigate(btn.dataset.path));
    });
  }

  renderEntries() {
    const q = this.searchQuery;
    const filtered = q
      ? this.entries.filter((e) => e.name.toLowerCase().includes(q))
      : this.entries;
    if (filtered.length === 0) {
      this.dom.fmEntriesBody.innerHTML = `<tr><td colspan="4" class="fm-empty">此目录为空</td></tr>`;
      return;
    }
    this.dom.fmEntriesBody.innerHTML = filtered
      .map(
        (e) => `<tr class="fm-row" data-path="${escapeHtml(e.path)}" data-dir="${e.is_dir ? "1" : "0"}">
          <td class="fm-name-cell">
            <span class="fm-icon">${e.is_dir ? "📁" : "📄"}</span>
            <span class="fm-name">${escapeHtml(e.name)}</span>
          </td>
          <td class="col-size">${e.is_dir ? "--" : formatBytes(e.size)}</td>
          <td class="col-mtime">${formatTime(e.modified_ms)}</td>
          <td class="col-actions">
            ${
              e.is_dir
                ? `<button type="button" class="btn btn-ghost btn-xs" data-act="term">终端</button>`
                : `<button type="button" class="btn btn-ghost btn-xs" data-act="preview">预览</button>
                   <button type="button" class="btn btn-ghost btn-xs" data-act="download">下载</button>`
            }
            <button type="button" class="btn btn-ghost btn-xs" data-act="rename">重命名</button>
            <button type="button" class="btn btn-ghost btn-xs btn-danger" data-act="delete">删除</button>
          </td>
        </tr>`
      )
      .join("");

    this.dom.fmEntriesBody.querySelectorAll("tr.fm-row").forEach((row) => {
      const path = row.dataset.path;
      const isDir = row.dataset.dir === "1";
      row.querySelector(".fm-name-cell").addEventListener("dblclick", () => {
        if (isDir) this.navigate(path);
        else this.previewFile(path);
      });
      row.querySelectorAll("button[data-act]").forEach((btn) => {
        btn.addEventListener("click", (ev) => {
          ev.stopPropagation();
          const act = btn.dataset.act;
          if (act === "term") this.openTerminal(path);
          else if (act === "preview") this.previewFile(path);
          else if (act === "download") this.downloadFile(path);
          else if (act === "rename") this.promptRename(path);
          else if (act === "delete") this.promptDelete(path, isDir);
        });
      });
    });
  }

  async previewFile(path) {
    try {
      const resp = await this.sendFsRpc({ op: "preview", path, max_bytes: 256 * 1024 });
      if (!resp.ok || !resp.result_json) {
        this.showToast(resp.error || "无法预览文件");
        return;
      }
      const p = resp.result_json;
      this.dom.fmPreviewTitle.textContent = `${path.split(/[\\/]/).pop()} (${formatBytes(p.total_size)}${p.truncated ? " · 已截断预览" : ""})`;
      if (p.mime_type.startsWith("image/")) {
        this.dom.fmPreviewContent.innerHTML = `<img class="fm-preview-img" src="data:${escapeHtml(p.mime_type)};base64,${p.data_b64}" alt="preview" />`;
      } else if (p.mime_type.startsWith("text/") || p.mime_type === "application/json") {
        const bytes = base64ToUint8Array(p.data_b64);
        const text = this.decoder.decode(bytes);
        this.dom.fmPreviewContent.innerHTML = `<pre class="fm-preview-text">${escapeHtml(text)}</pre>`;
      } else {
        this.dom.fmPreviewContent.innerHTML = `<p class="fm-preview-bin">二进制文件 (${escapeHtml(p.mime_type)})，请点击「下载」查看。</p>`;
      }
      this.dom.fmPreviewDrawer.hidden = false;
    } catch (e) {
      this.showToast(String(e));
    }
  }

  async promptMkdir() {
    const name = window.prompt("新建文件夹名称：");
    if (!name || !name.trim()) return;
    const target = joinRemotePath(this.currentPath, name.trim(), this.pathSep);
    const resp = await this.sendFsRpc({ op: "mkdir", path: target });
    if (resp.ok) {
      this.listDir(this.currentPath);
    } else {
      this.showToast(resp.error || "创建失败");
    }
  }

  async promptRename(fromPath) {
    const oldName = fromPath.split(/[\\/]/).pop() || "";
    const newName = window.prompt("重命名为：", oldName);
    if (!newName || !newName.trim() || newName.trim() === oldName) return;
    const parent = fromPath.slice(0, fromPath.length - oldName.length);
    const toPath = `${parent}${newName.trim()}`;
    const resp = await this.sendFsRpc({ op: "rename", from_path: fromPath, to_path: toPath });
    if (resp.ok) {
      this.listDir(this.currentPath);
    } else {
      this.showToast(resp.error || "重命名失败");
    }
  }

  async promptDelete(path, isDir) {
    const name = path.split(/[\\/]/).pop() || path;
    if (!window.confirm(`确认删除${isDir ? "文件夹" : "文件"}「${name}」？此操作不可撤销。`)) {
      return;
    }
    const resp = await this.sendFsRpc({ op: "delete", path, recursive: isDir });
    if (resp.ok) {
      this.listDir(this.currentPath);
    } else {
      this.showToast(resp.error || "删除失败");
    }
  }

  async uploadFiles(files, destDir) {
    const tr = this.getTransport();
    if (!tr) return;
    for (const file of files) {
      const tid = `up-${Date.now()}-${Math.random().toString(16).slice(2, 7)}`;
      const remotePath = joinRemotePath(destDir, file.name, this.pathSep);
      this.transfers.set(tid, {
        transfer_id: tid,
        direction: 0,
        filename: file.name,
        total_bytes: file.size,
        transferred_bytes: 0,
        state: 1,
        link_mode: tr.getLinkModeLabel(),
      });
      this.renderQueue();
      try {
        await tr.sendFileTransfer(tid, remotePath, file, 0);
      } catch (e) {
        const item = this.transfers.get(tid);
        if (item) {
          item.state = 3;
          item.error = String(e);
        }
        this.renderQueue();
      }
    }
  }

  async downloadFile(remotePath) {
    const tid = `dl-${Date.now()}-${Math.random().toString(16).slice(2, 7)}`;
    const filename = remotePath.split(/[\\/]/).pop() || "download.bin";
    this.downloads.set(tid, { filename, chunks: [], received: 0, total: 0 });
    this.transfers.set(tid, {
      transfer_id: tid,
      direction: 1,
      filename,
      total_bytes: 0,
      transferred_bytes: 0,
      state: 1,
      link_mode: this.getTransport()?.getLinkModeLabel?.() || "relay",
    });
    this.renderQueue();
    const resp = await this.sendFsRpc({
      op: "download",
      transfer_id: tid,
      path: remotePath,
      offset: 0,
    });
    if (!resp.ok) {
      this.downloads.delete(tid);
      const item = this.transfers.get(tid);
      if (item) {
        item.state = 3;
        item.error = resp.error;
      }
      this.renderQueue();
      this.showToast(resp.error || "下载请求失败");
    }
  }

  renderQueue() {
    if (!this.mounted) return;
    const list = Array.from(this.transfers.values()).reverse();
    const active = list.filter((x) => x.state === 1 || x.state === 2);
    if (active.length > 0) {
      const a = active[0];
      const pct = a.total_bytes > 0 ? Math.round((a.transferred_bytes / a.total_bytes) * 100) : 0;
      this.dom.fmQueueText.textContent = `${a.direction === 0 ? "上传" : "下载"}中 (${active.length}) · ${a.filename} ${pct}% · ${a.link_mode === "p2p" ? "🟢 P2P" : "🟡 中继"}`;
    } else if (list.length > 0) {
      this.dom.fmQueueText.textContent = `已完成 ${list.filter((x) => x.state === 0).length} 个传输任务`;
    } else {
      this.dom.fmQueueText.textContent = "传输队列空闲 · 支持直接拖拽本地文件到此窗口上传";
    }
    this.dom.fmQueueList.innerHTML = list
      .slice(0, 20)
      .map((item) => {
        const pct = item.total_bytes > 0 ? Math.min(100, Math.round((item.transferred_bytes / item.total_bytes) * 100)) : item.state === 0 ? 100 : 0;
        const status =
          item.state === 0 ? "完成" : item.state === 3 ? `失败: ${item.error || ""}` : item.state === 4 ? "已取消" : `${pct}%`;
        return `<div class="fm-queue-item">
          <span>${item.direction === 0 ? "⬆" : "⬇"} ${escapeHtml(item.filename)}</span>
          <span class="fm-queue-status">${escapeHtml(status)}</span>
        </div>`;
      })
      .join("");
  }

  // ---- Remote Terminal ----

  createTerminalTab(cwd = "") {
    const tr = this.getTransport();
    if (!tr) return;
    const id = this.nextTermId++;
    const tab = {
      id,
      title: `Terminal ${id}`,
      shellName: "shell",
      cwd: cwd || "",
      emu: new SimpleAnsiTerminal(),
      closed: false,
      fontSize: 13,
    };
    this.terminals.set(id, tab);
    this.activeTermId = id;
    this.dom.termErrorBanner.hidden = true;
    this.renderTermTabs();
    this.renderActiveTerminal();
    tr.sendControl({
      type: "term_open",
      term_id: id,
      cols: 100,
      rows: 30,
      shell: "",
      cwd: cwd || "",
    });
  }

  sendTermInput(termId, text) {
    const tr = this.getTransport();
    if (!tr) return;
    const bytes = this.encoder.encode(text);
    tr.sendControl({
      type: "term_data",
      term_id: termId,
      data_b64: uint8ArrayToBase64(bytes),
    });
  }

  adjustTermFont(delta) {
    const tab = this.terminals.get(this.activeTermId);
    if (!tab) return;
    tab.fontSize = Math.max(10, Math.min(24, tab.fontSize + delta));
    this.renderActiveTerminal();
  }

  renderTermTabs() {
    const tabs = Array.from(this.terminals.values());
    this.dom.termTabsStrip.innerHTML =
      tabs
        .map(
          (t) => `<button type="button" class="term-tab ${t.id === this.activeTermId ? "active" : ""}" data-tid="${t.id}">
            <span>${escapeHtml(t.shellName)}${t.closed ? " (已退出)" : ""}</span>
            <span class="term-tab-x" data-close="${t.id}">×</span>
          </button>`
        )
        .join("") + `<button type="button" class="term-tab term-tab-add" id="term-add-tab">+</button>`;

    this.dom.termTabsStrip.querySelectorAll(".term-tab[data-tid]").forEach((btn) => {
      const tid = Number(btn.dataset.tid);
      btn.addEventListener("click", () => {
        this.activeTermId = tid;
        this.renderTermTabs();
        this.renderActiveTerminal();
        this.dom.termScreen.focus();
      });
    });
    this.dom.termTabsStrip.querySelectorAll(".term-tab-x").forEach((x) => {
      x.addEventListener("click", (ev) => {
        ev.stopPropagation();
        const tid = Number(x.dataset.close);
        this.getTransport()?.sendControl({ type: "term_close", term_id: tid });
        this.terminals.delete(tid);
        if (this.activeTermId === tid) {
          this.activeTermId = this.terminals.keys().next().value ?? null;
        }
        this.renderTermTabs();
        this.renderActiveTerminal();
      });
    });
    this.dom.termTabsStrip.querySelector("#term-add-tab")?.addEventListener("click", () => {
      this.createTerminalTab("");
    });
  }

  renderActiveTerminal() {
    const tab = this.terminals.get(this.activeTermId);
    if (!tab) {
      this.dom.termScreen.textContent = "点击上方 + 新建远程终端会话";
      return;
    }
    this.dom.termScreen.style.fontSize = `${tab.fontSize}px`;
    this.dom.termScreen.textContent = tab.emu.renderText();
    this.dom.termScreen.scrollTop = this.dom.termScreen.scrollHeight;
  }

  // ---- Incoming Event Dispatcher ----

  handleEvent(evt) {
    if (!evt || !evt.type) return false;
    switch (evt.type) {
      case "fs_response": {
        const waiter = this.pendingFs.get(evt.req_id);
        if (waiter) {
          clearTimeout(waiter.timer);
          this.pendingFs.delete(evt.req_id);
          waiter.resolve(evt);
        }
        return true;
      }
      case "fs_transfer_progress": {
        this.transfers.set(evt.transfer_id, evt);
        this.renderQueue();
        if (evt.state === 0 && evt.direction === 0 && this.activeModal === "files") {
          this.listDir(this.currentPath);
        }
        return true;
      }
      case "fs_download_chunk": {
        const dl = this.downloads.get(evt.transfer_id);
        if (dl) {
          const bytes = base64ToUint8Array(evt.data_b64);
          if (bytes.length > 0) {
            dl.chunks.push(bytes);
            dl.received += bytes.length;
          }
          dl.total = evt.total_bytes;
          const item = this.transfers.get(evt.transfer_id);
          if (item) {
            item.total_bytes = evt.total_bytes;
            item.transferred_bytes = dl.received;
            item.state = evt.done ? 0 : 2;
          }
          this.renderQueue();
          if (evt.done) {
            const blob = new Blob(dl.chunks);
            const url = URL.createObjectURL(blob);
            const a = document.createElement("a");
            a.href = url;
            a.download = dl.filename || evt.filename || "download.bin";
            document.body.appendChild(a);
            a.click();
            a.remove();
            setTimeout(() => URL.revokeObjectURL(url), 5000);
            this.downloads.delete(evt.transfer_id);
            this.showToast(`下载完成：${dl.filename}`);
          }
        }
        return true;
      }
      case "term_open_resp": {
        const tab = this.terminals.get(evt.term_id);
        if (tab) {
          if (evt.ok) {
            tab.shellName = evt.shell_name || "shell";
            tab.cwd = evt.cwd || tab.cwd;
            this.dom.termErrorBanner.hidden = true;
          } else {
            tab.closed = true;
            this.dom.termErrorBanner.textContent = evt.error || "远程终端启动失败";
            this.dom.termErrorBanner.hidden = false;
          }
          this.renderTermTabs();
        }
        return true;
      }
      case "term_data": {
        const tab = this.terminals.get(evt.term_id);
        if (tab) {
          const bytes = base64ToUint8Array(evt.data_b64);
          tab.emu.write(this.decoder.decode(bytes, { stream: true }));
          if (this.activeTermId === evt.term_id) {
            this.renderActiveTerminal();
          }
          // Return credit to Host PTY so flow control stays open!
          this.getTransport()?.sendControl({
            type: "term_credit",
            term_id: evt.term_id,
            credit_bytes: bytes.length,
          });
        }
        return true;
      }
      case "term_close": {
        const tab = this.terminals.get(evt.term_id);
        if (tab) {
          tab.closed = true;
          tab.emu.write(`\r\n[进程已退出, exit=${evt.exit_code}]\r\n`);
          this.renderTermTabs();
          if (this.activeTermId === evt.term_id) {
            this.renderActiveTerminal();
          }
        }
        return true;
      }
      default:
        return false;
    }
  }
}
