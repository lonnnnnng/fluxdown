import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type { CSSProperties, ReactNode } from "react";
import { invoke } from "@tauri-apps/api/core";
import { open as openNativeDialog } from "@tauri-apps/plugin-dialog";
import {
  AlertTriangle,
  ArrowLeft,
  Check,
  ClipboardPaste,
  Clock3,
  Copy,
  Download,
  ExternalLink,
  FolderOpen,
  Gauge,
  HardDrive,
  Info,
  Link2,
  MoreVertical,
  Pause,
  Play,
  Plus,
  RefreshCw,
  Search,
  Settings,
  Share2,
  Timer,
  Trash2,
  X,
  Zap,
  type LucideIcon,
} from "lucide-react";
import appMark from "../src-tauri/icons/source.svg";
import packageInfo from "../package.json";
import { VirtualTaskList } from "./VirtualTaskList";
import { BatchImportDialog } from "./BatchImportDialog";
import { BatchActions } from "./BatchActions";
import { orderWaitingTasks } from "./queueOrder";
import { clickRestartsTask, queueRefreshInterval } from "./queuePolicy";
import { MaintenanceDialog } from "./MaintenanceDialog";
import { StorageDialog } from "./StorageDialog";
import { EditTaskDialog } from "./EditTaskDialog";
import { IncomingDialog } from "./IncomingDialog";
import type { TaskEdit } from "./EditTaskDialog";
import { applyQueueDelta } from "./queueSnapshot";
import { persistSettings, stripSftpJumpPassword } from "./settingsStorage";
import type { QueueDelta, QueueSnapshot } from "./queueSnapshot";
import "./App.css";

type Protocol =
  | "http"
  | "https"
  | "webdav"
  | "webdavs"
  | "ftp"
  | "ftps"
  | "torrent"
  | "magnet"
  | "ed2k"
  | "m3u8"
  | "sftp"
  | "smb"
  | "unknown";

type Backend =
  | "built-in"
  | "system-handoff"
  | "aria2"
  | "amule"
  | "smb-client"
  | "planned";

type SupportStatus = {
  protocol: Protocol;
  backend: Backend;
  configured?: boolean;
  executable: boolean;
  missing_command?: string | null;
  note?: string;
};

type BackendAvailability = {
  backend: Backend;
  command?: string | null;
  available: boolean;
  note: string;
};

type DoctorReport = {
  backends: BackendAvailability[];
  protocols: SupportStatus[];
};

type DownloadState =
  | "queued"
  | "running"
  | "finished"
  | "failed"
  | "paused"
  | "handed-off";
type QueueFilter =
  | "all"
  | "unfinished"
  | "ended"
  | "failed";
type Page = "queue" | "settings";
type TaskAction = "idle" | "start" | "pause" | "remove" | "copy" | "open";
type SettingsSection =
  | "general"
  | "download"
  | "protocol"
  | "storage"
  | "security"
  | "diagnostics";
type IconName =
  | "alert"
  | "arrow-left"
  | "check"
  | "clipboard"
  | "clock"
  | "copy"
  | "download"
  | "external-link"
  | "folder"
  | "gauge"
  | "hard-drive"
  | "info"
  | "link"
  | "more"
  | "pause"
  | "play"
  | "plus"
  | "refresh"
  | "search"
  | "settings"
  | "share"
  | "timer"
  | "trash"
  | "x"
  | "zap";

type DownloadTask = {
  id: string;
  revision?: number;
  scheduled_at_ms?: number | null;
  output_owner?: string | null;
  queue_priority?: number;
  queue_order?: number;
  queued_at_ms?: number | null;
  source: string;
  protocol: Protocol;
  support: SupportStatus;
  state: DownloadState;
  output_dir: string;
  file_name?: string | null;
  credential_ref?: string | null;
  expected_sha256?: string | null;
  torrent_file_indices?: number[];
  torrent_name?: string | null;
  torrent_files?: TorrentFileMetadata[];
  total_bytes?: number | null;
  downloaded_bytes: number;
  current_speed_bytes_per_second?: number;
  speed_limit_mbps?: number | null;
  hls_variant_index?: number | null;
  hls_audio_language?: string | null;
  hls_keep_transport_stream?: boolean;
  error?: string | null;
  created_at_ms?: number;
  updated_at_ms?: number;
  started_at_ms?: number | null;
  finished_at_ms?: number | null;
  handoff_backend?: Backend | null;
  handed_off_at_ms?: number | null;
};

type TorrentFileMetadata = {
  index: number;
  path: string;
  name: string;
  size: number;
  is_streamable?: boolean;
};

type HlsVariantInfo = {
  audio_languages?: string[];
  index: number;
  uri: string;
  bandwidth: number;
  average_bandwidth?: number | null;
  codecs?: string | null;
  resolution?: string | null;
  frame_rate?: number | null;
};

type TorrentDetailsFile = {
  index: number;
  path: string;
  name?: string;
  size: number;
  is_streamable?: boolean;
  progress_bytes?: number | null;
  sampled_speed_bps?: number | null;
};

type TorrentPeerSummary = {
  live: number;
  connecting: number;
  queued: number;
  seen: number;
  dead: number;
};

type TorrentDetails = {
  runtime: boolean;
  name?: string | null;
  info_hash?: string | null;
  files: TorrentDetailsFile[];
  trackers: string[];
  total_bytes?: number | null;
  progress_bytes?: number | null;
  uploaded_bytes?: number | null;
  download_speed_bps?: number | null;
  upload_speed_bps?: number | null;
  eta_seconds?: number | null;
  peers?: TorrentPeerSummary | null;
  error?: string | null;
};

function torrentMetadataFromDetails(details: TorrentDetails): TorrentFileMetadata[] {
  return details.files.map((file) => ({
    index: file.index,
    path: file.path,
    name: file.name?.trim() || file.path.split(/[\\/]/).pop() || file.path,
    size: file.size,
    is_streamable: file.is_streamable ?? false,
  }));
}

type DownloadSummary = {
  protocol: Protocol;
  backend: Backend;
  output_path: string;
  display_name?: string | null;
  bytes_written: number;
  resumed_from: number;
  total_bytes?: number | null;
  segments_written?: number | null;
  sha256?: string | null;
};

type QueueRunReport = {
  total_queued: number;
  started: number;
  finished: number;
  handed_off: number;
  failed: number;
  tasks: DownloadTask[];
};

type TaskRunReport = {
  task: DownloadTask;
  summary?: DownloadSummary | null;
};

type Settings = {
  outputDir: string;
  sftpKnownHosts: string;
  sftpJump: string;
  sftpJumpKnownHosts: string;
  concurrency: number;
  threadCount: number;
  retryAttempts: number;
  speedLimitMbps: number;
  autoStart: boolean;
  refreshIntervalMs: number;
  notifyOnFinish: boolean;
  clipboardMonitor: boolean;
};

type UpdateCheckReport = {
  current_version: string;
  latest_version: string;
  has_update: boolean;
  release_url: string;
  release_notes?: string | null;
  published_at?: string | null;
  download_url?: string | null;
  download_file_name?: string | null;
  download_size_bytes?: number | null;
};

type UpdateDialogState =
  | "closed"
  | "checking"
  | "upToDate"
  | "available"
  | "downloading"
  | "installReady"
  | "error";

const updateIgnoredVersionKey = "fluxdown.desktop.ignoredUpdate";

function loadIgnoredUpdateVersion(): string {
  try {
    return window.localStorage.getItem(updateIgnoredVersionKey) ?? "";
  } catch {
    return "";
  }
}

function saveIgnoredUpdateVersion(version: string) {
  try {
    if (version) {
      window.localStorage.setItem(updateIgnoredVersionKey, version);
    } else {
      window.localStorage.removeItem(updateIgnoredVersionKey);
    }
  } catch {
    // Local storage can be unavailable in restricted web previews.
  }
}

const settingsKey = "fluxdown.desktop.settings.v2";
const defaultSettings: Settings = {
  outputDir: "",
  sftpKnownHosts: "",
  sftpJump: "",
  sftpJumpKnownHosts: "",
  concurrency: 5,
  threadCount: 16,
  retryAttempts: 3,
  speedLimitMbps: 0,
  autoStart: true,
  refreshIntervalMs: 600,
  notifyOnFinish: true,
  clipboardMonitor: true,
};

const queueFilters: QueueFilter[] = [
  "all",
  "unfinished",
  "ended",
  "failed",
];

const filterIcons: Record<QueueFilter, IconName> = {
  all: "download",
  unfinished: "play",
  ended: "check",
  failed: "alert",
};

const stateIcons: Record<DownloadState, IconName> = {
  queued: "clock",
  running: "download",
    finished: "check",
    failed: "alert",
    paused: "pause",
    "handed-off": "external-link",
};

const settingsSections: Array<{
  id: SettingsSection;
  icon: IconName;
  subtitle: string;
  title: string;
}> = [
  { id: "general", icon: "settings", title: "基础设置", subtitle: "保存位置和界面行为" },
  { id: "download", icon: "download", title: "下载策略", subtitle: "并发、线程和限速" },
  { id: "protocol", icon: "link", title: "协议能力", subtitle: "HTTP、M3U8、BT、SFTP" },
  { id: "storage", icon: "folder", title: "存储与完成", subtitle: "命名、校验和完成动作" },
  { id: "security", icon: "alert", title: "安全与隐私", subtitle: "脱敏、校验和外部命令" },
  { id: "diagnostics", icon: "check", title: "高级诊断", subtitle: "自检、报告和后端状态" },
];

const iconComponents: Record<IconName, LucideIcon> = {
  alert: AlertTriangle,
  "arrow-left": ArrowLeft,
  check: Check,
  clipboard: ClipboardPaste,
  clock: Clock3,
  copy: Copy,
  download: Download,
  "external-link": ExternalLink,
  folder: FolderOpen,
  gauge: Gauge,
  "hard-drive": HardDrive,
  info: Info,
  link: Link2,
  more: MoreVertical,
  pause: Pause,
  play: Play,
  plus: Plus,
  refresh: RefreshCw,
  search: Search,
  settings: Settings,
  share: Share2,
  timer: Timer,
  trash: Trash2,
  x: X,
  zap: Zap,
};

const supportedNow = new Set<Protocol>([
  "http",
  "https",
  "webdav",
  "webdavs",
  "ftp",
  "ftps",
  "torrent",
  "magnet",
  "ed2k",
  "m3u8",
  "sftp",
  "smb",
]);

function fallbackDetect(source: string): Protocol {
  const value = source.trim().toLowerCase();
  if (value.startsWith("magnet:?")) return "magnet";
  if (value.startsWith("ed2k://")) return "ed2k";
  if (hasPathExtension(value, ".torrent")) return "torrent";
  if (hasPathExtension(value, ".m3u8")) return "m3u8";
  if (value.startsWith("https://")) return "https";
  if (value.startsWith("http://")) return "http";
  if (value.startsWith("webdavs://")) return "webdavs";
  if (value.startsWith("webdav://")) return "webdav";
  if (value.startsWith("ftps://")) return "ftps";
  if (value.startsWith("ftp://")) return "ftp";
  if (value.startsWith("sftp://")) return "sftp";
  if (value.startsWith("smb://")) return "smb";
  return "unknown";
}

function hasPathExtension(source: string, extension: string) {
  if (source.endsWith(extension)) return true;
  try {
    return new URL(source).pathname.toLowerCase().endsWith(extension);
  } catch {
    return false;
  }
}

function fallbackSupport(source: string): SupportStatus {
  const protocol = fallbackDetect(source);
  if (protocol === "ed2k") {
    return { protocol, backend: "system-handoff", executable: true };
  }
  if (supportedNow.has(protocol)) {
    return { protocol, backend: "built-in", executable: true };
  }
  return { protocol, backend: "planned", executable: false };
}

function loadSettings(): Settings {
  try {
    const raw = window.localStorage.getItem(settingsKey);
    if (!raw) return defaultSettings;
    const saved = JSON.parse(raw) as Partial<Settings>;
    return {
      outputDir:
        typeof saved.outputDir === "string" && saved.outputDir.trim()
          ? saved.outputDir
          : defaultSettings.outputDir,
      sftpKnownHosts:
        typeof saved.sftpKnownHosts === "string" && saved.sftpKnownHosts.trim()
          ? saved.sftpKnownHosts.trim()
          : defaultSettings.sftpKnownHosts,
      sftpJump:
        typeof saved.sftpJump === "string" && saved.sftpJump.trim()
          ? stripSftpJumpPassword(saved.sftpJump)
          : defaultSettings.sftpJump,
      sftpJumpKnownHosts:
        typeof saved.sftpJumpKnownHosts === "string" && saved.sftpJumpKnownHosts.trim()
          ? saved.sftpJumpKnownHosts.trim()
          : defaultSettings.sftpJumpKnownHosts,
      concurrency: clampNumber(saved.concurrency, 1, 30, defaultSettings.concurrency),
      threadCount: clampNumber(saved.threadCount, 1, 32, defaultSettings.threadCount),
      retryAttempts: clampNumber(saved.retryAttempts, 0, 10, defaultSettings.retryAttempts),
      // 作者: long
      // 限速允许小数，读取旧配置时不能复用整数设置的四舍五入，否则 1.5 MiB/s 会被恢复成 2 MiB/s。
      speedLimitMbps: clampDecimal(
        saved.speedLimitMbps,
        0,
        10000,
        defaultSettings.speedLimitMbps,
      ),
      autoStart:
        typeof saved.autoStart === "boolean"
          ? saved.autoStart
          : defaultSettings.autoStart,
      refreshIntervalMs: clampNumber(
        saved.refreshIntervalMs,
        300,
        5000,
        defaultSettings.refreshIntervalMs,
      ),
      notifyOnFinish:
        typeof saved.notifyOnFinish === "boolean"
          ? saved.notifyOnFinish
          : defaultSettings.notifyOnFinish,
      clipboardMonitor:
        typeof saved.clipboardMonitor === "boolean"
          ? saved.clipboardMonitor
          : defaultSettings.clipboardMonitor,
    };
  } catch {
    return defaultSettings;
  }
}

function saveSettings(settings: Settings): string | null {
  try {
    return persistSettings(settings, window.localStorage, settingsKey);
  } catch {
    return "无法访问本机设置存储，请检查权限后重试保存。";
  }
}

function shouldUseDefaultOutputDir(value: string) {
  const normalized = value.trim();
  return (
    normalized === "" ||
    normalized === "." ||
    normalized === "./" ||
    normalized === "downloads" ||
    normalized === "./downloads"
  );
}

function clampNumber(
  value: unknown,
  min: number,
  max: number,
  fallback: number,
) {
  const parsed = typeof value === "string" && value.trim() === "" ? NaN : Number(value);
  if (!Number.isFinite(parsed)) return fallback;
  return Math.min(max, Math.max(min, Math.round(parsed)));
}

function clampDecimal(
  value: unknown,
  min: number,
  max: number,
  fallback: number,
) {
  const parsed =
    typeof value === "string" && value.trim() === ""
      ? NaN
      : Number(typeof value === "string" ? value.trim().replace(/,/g, ".") : value);
  if (!Number.isFinite(parsed)) return fallback;
  return Math.min(max, Math.max(min, parsed));
}

function parseDecimalSetting(value: string, min: number, max: number) {
  const normalized = value.trim().replace(/,/g, ".");
  if (!normalized) return 0;
  const parsed = Number(normalized);
  if (!Number.isFinite(parsed)) return null;
  return Math.min(max, Math.max(min, parsed));
}

function compareVersions(left: string, right: string): number {
  const toParts = (version: string) =>
    version
      .trim()
      .replace(/^v/i, "")
      .split(".")
      .map((part) => {
        const parsed = Number.parseInt(part.trim(), 10);
        return Number.isFinite(parsed) ? parsed : 0;
      });
  const leftParts = toParts(left);
  const rightParts = toParts(right);
  const length = Math.max(leftParts.length, rightParts.length);
  for (let index = 0; index < length; index += 1) {
    const l = leftParts[index] ?? 0;
    const r = rightParts[index] ?? 0;
    if (l !== r) return l - r;
  }
  return 0;
}

function taskTitle(task: DownloadTask) {
  if ((task.protocol === "torrent" || task.protocol === "magnet") && task.torrent_name?.trim()) {
    return task.torrent_name.trim();
  }
  if (task.file_name?.trim()) return task.file_name.trim();
  const sourceName = suggestedFileName(task.source);
  return sourceName || protocolLabel(task.protocol);
}

function suggestedFileName(source: string) {
  if (source.startsWith("magnet:?")) {
    const params = new URLSearchParams(source.slice("magnet:?".length));
    return params.get("dn") || "magnet-download";
  }
  const protocol = fallbackDetect(source);
  try {
    const url = new URL(source);
    const segment = decodeURIComponent(url.pathname.split("/").pop() ?? "");
    if (protocol === "m3u8") {
      const baseName = segment
        ? segment.replace(/\.[^/.]+$/, "")
        : url.hostname || "playlist";
      return `${baseName}.mp4`;
    }
    return segment || url.hostname || source;
  } catch {
    const segment = source.split(/[\\/]/).pop() || source;
    if (protocol === "m3u8") {
      return `${segment.replace(/\.[^/.]+$/, "") || "playlist"}.mp4`;
    }
    return segment;
  }
}

function displayTaskSource(task: DownloadTask) {
  return redactCredentials(task.source);
}

function displayTaskError(task: DownloadTask) {
  return task.error ? redactCredentialsInText(task.error) : null;
}

function safeErrorText(error: unknown) {
  if (isMissingTauriBackendError(error)) {
    // 作者: long
    // Web 预览只能验证界面状态，不能调用桌面下载后端；用户可见提示要说明运行边界，避免暴露底层 invoke 异常。
    return "Web 预览模式缺少桌面后端，请在桌面客户端中执行该操作";
  }
  return redactCredentialsInText(String(error));
}

function isMissingTauriBackendError(error: unknown) {
  const text = String(error);
  return (
    text.includes("Cannot read properties of undefined") &&
    text.includes("invoke")
  );
}

function normalizeExpectedSha256(value: string) {
  const trimmed = value.trim();
  if (!trimmed) return null;
  const normalized = trimmed.replace(/^sha256:/i, "").trim().toLowerCase();
  return /^[0-9a-f]{64}$/.test(normalized) ? normalized : undefined;
}

function parseTorrentFileIndices(value: string) {
  const trimmed = value.trim();
  if (!trimmed) return [];
  const parts = trimmed.split(/[,\s]+/).filter(Boolean);
  const indices = new Set<number>();
  for (const part of parts) {
    const parsed = Number(part);
    if (!Number.isInteger(parsed) || parsed < 0) return undefined;
    indices.add(parsed);
  }
  return Array.from(indices).sort((left, right) => left - right);
}

function redactCredentialsInText(text: string) {
  return text.replace(
    /(?:[a-z][a-z0-9+.-]*:\/\/|magnet:\?)[^\s"'`<>]+/gi,
    (candidate) => {
      const match = candidate.match(/^(.+?)([.,;:]+)?$/);
      if (!match) return redactCredentials(candidate);
      return `${redactCredentials(match[1])}${match[2] ?? ""}`;
    },
  );
}

function redactCredentials(source: string) {
  try {
    const url = new URL(source);
    let changed = false;
    if (url.username || url.password) {
      // 作者: long
      // 属性页和错误提示只用于识别来源，账号密码保留在任务原始数据里用于复制和下载，展示时统一隐藏。
      url.username = "***";
      if (url.password) url.password = "***";
      changed = true;
    }

    for (const [key, value] of Array.from(url.searchParams.entries())) {
      const redactedValue = redactCredentials(value);
      if (redactedValue !== value) {
        url.searchParams.set(key, redactedValue);
        changed = true;
      }
    }

    return changed ? url.toString() : source;
  } catch {
    return source;
  }
}

function protocolLabel(protocol: Protocol) {
  return protocol === "unknown" ? "UNKNOWN" : protocol.toUpperCase();
}

function backendLabel(backend: Backend) {
  const labels: Record<Backend, string> = {
    "built-in": "内建",
    "system-handoff": "系统移交",
    aria2: "aria2",
    amule: "aMule",
    "smb-client": "SMB 客户端",
    planned: "规划中",
  };
  return labels[backend];
}

function stateLabel(state: DownloadState) {
  const labels: Record<DownloadState, string> = {
    queued: "排队中",
    running: "下载中",
    finished: "已完成",
    failed: "失败",
    paused: "已暂停",
    "handed-off": "已移交",
  };
  return labels[state];
}

function filterLabel(filter: QueueFilter) {
  const labels: Record<QueueFilter, string> = {
    all: "全部",
    unfinished: "未完成",
    ended: "已结束",
    failed: "失败",
  };
  return labels[filter];
}

function filterMatches(task: DownloadTask, filter: QueueFilter) {
  if (filter === "all") return true;
  if (filter === "unfinished") {
    return (
      task.state === "running" ||
      task.state === "queued" ||
      task.state === "paused"
    );
  }
  if (filter === "ended") return task.state === "finished" || task.state === "handed-off";
  return task.state === "failed";
}

function taskCounts(tasks: DownloadTask[]) {
  return {
    all: tasks.length,
    unfinished: tasks.filter((task) => filterMatches(task, "unfinished")).length,
    ended: tasks.filter((task) => task.state === "finished" || task.state === "handed-off").length,
    failed: tasks.filter((task) => task.state === "failed").length,
  } satisfies Record<QueueFilter, number>;
}

function progressRatio(task: DownloadTask) {
  const total = task.total_bytes;
  if (!total || total <= 0) return task.state === "finished" ? 1 : 0;
  return Math.min(1, Math.max(0, task.downloaded_bytes / total));
}

function formatBytes(value?: number | null) {
  if (!value || value <= 0) return "0 B";
  const units = ["B", "KB", "MB", "GB", "TB"];
  let size = value;
  let index = 0;
  while (size >= 1024 && index < units.length - 1) {
    size /= 1024;
    index += 1;
  }
  return `${size >= 10 || index === 0 ? size.toFixed(0) : size.toFixed(1)} ${units[index]}`;
}

function fileFormatLabel(name: string) {
  const extension = name.trim().split(".").pop()?.trim();
  return extension ? extension.toUpperCase() : "未知格式";
}

function currentSpeed(task: DownloadTask) {
  return `${formatBytes(task.current_speed_bytes_per_second ?? 0)}/s`;
}

function taskActionTitle(task: DownloadTask) {
  if ((task.protocol === "torrent" || task.protocol === "magnet") && (task.torrent_files?.length ?? 0) > 0) {
    return "点击查看详情";
  }
  if (task.state === "running") return "点击暂停";
  if (task.state === "finished" || task.state === "handed-off" || task.state === "failed") return "点击重新下载";
  return "点击开始";
}

function taskMatchesSearch(task: DownloadTask, query: string) {
  const normalized = query.trim().toLowerCase();
  if (!normalized) return true;
  return [
    taskTitle(task),
    displayTaskSource(task),
    task.output_dir,
    protocolLabel(task.protocol),
    stateLabel(task.state),
  ]
    .filter(Boolean)
    .some((value) => value.toLowerCase().includes(normalized));
}

function formatTaskProgress(task: DownloadTask) {
  const size = task.total_bytes
    ? `${formatBytes(task.downloaded_bytes)} / ${formatBytes(task.total_bytes)}`
    : formatBytes(task.downloaded_bytes);
  return size;
}

function taskIndicatorLabel(task: DownloadTask) {
  if (task.state === "running") return currentSpeed(task);
  if (task.state === "queued") return "等待启动";
  if (task.state === "paused") return "已暂停";
  if (task.state === "finished") {
    if (!task.finished_at_ms) return "--";
    const date = new Date(task.finished_at_ms);
    const pad = (value: number) => String(value).padStart(2, "0");
    return `${date.getFullYear()}${pad(date.getMonth() + 1)}${pad(date.getDate())} ${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}`;
  }
  if (task.state === "handed-off") return task.handoff_backend ? `已移交 · ${backendLabel(task.handoff_backend)}` : "已移交";
  return "失败";
}

function formatRemainingTime(tasks: DownloadTask[]) {
  const activeTasks = tasks.filter((task) => task.state === "running");
  const speed = activeTasks.reduce(
    (total, task) => total + (task.current_speed_bytes_per_second ?? 0),
    0,
  );
  const remainingBytes = activeTasks.reduce((total, task) => {
    const totalBytes = task.total_bytes ?? 0;
    return total + Math.max(0, totalBytes - task.downloaded_bytes);
  }, 0);
  if (speed <= 0 || remainingBytes <= 0) return "--";
  const seconds = Math.ceil(remainingBytes / speed);
  if (seconds < 60) return `${seconds}s`;
  if (seconds < 3600) return `${Math.ceil(seconds / 60)}m`;
  return `${Math.ceil(seconds / 3600)}h`;
}

function taskEtaLabel(task: DownloadTask) {
  if (task.state !== "running") return "--";
  const speed = task.current_speed_bytes_per_second ?? 0;
  const remaining = (task.total_bytes ?? 0) - task.downloaded_bytes;
  if (speed <= 0 || remaining <= 0) return "--";
  const seconds = Math.ceil(remaining / speed);
  if (seconds < 60) return `${seconds}s`;
  if (seconds < 3600) return `${Math.floor(seconds / 60)}m ${seconds % 60}s`;
  if (seconds < 86400) return `${Math.floor(seconds / 3600)}h ${Math.floor((seconds % 3600) / 60)}m`;
  return `${Math.floor(seconds / 86400)}d ${Math.floor((seconds % 86400) / 3600)}h`;
}

function createBrowserPreviewTask(
  task: Omit<DownloadTask, "id" | "created_at_ms" | "updated_at_ms">,
): DownloadTask {
  // 作者: long
  // 浏览器预览没有后端生成任务标识和时间戳，只在用户提交事件中补齐，不能在组件渲染阶段产生不稳定值。
  const now = Date.now();
  return {
    ...task,
    id: `preview-${now}`,
    created_at_ms: now,
    updated_at_ms: now,
  };
}

function Icon({ name }: { name: IconName }) {
  const Component = iconComponents[name];
  return <Component aria-hidden="true" className={`uiIcon icon-${name}`} />;
}

function App() {
  const [page, setPage] = useState<Page>("queue");
  const [filter, setFilter] = useState<QueueFilter>("all");
  const [settings, setSettings] = useState<Settings>(loadSettings);
  useEffect(() => {
    void invoke("set_total_download_limit", {bytesPerSecond: settings.speedLimitMbps > 0 ? Math.round(settings.speedLimitMbps * 1048576) : null}).catch(() => {});
  }, [settings.speedLimitMbps]);
  const [settingsError, setSettingsError] = useState<string | null>(null);
  const [tasks, setTasks] = useState<DownloadTask[]>([]);
  const [message, setMessage] = useState("就绪");
  const [searchQuery, setSearchQuery] = useState("");
  const [doctorReport, setDoctorReport] = useState<DoctorReport | null>(null);
  const [newDialogOpen, setNewDialogOpen] = useState(false);
  const [batchImportOpen, setBatchImportOpen] = useState(false);
  const [maintenanceOpen,setMaintenanceOpen]=useState(false);
  const [storageTaskId,setStorageTaskId]=useState<string|null>(null);
  const batchSources = useRef<string[]>([]);
  const activeIncomingSource = useRef<string | null>(null);
  const deferredIncoming = useRef(new Set<string>());
  const [incomingSources, setIncomingSources] = useState<string[]>([]);
  const [incomingOpen, setIncomingOpen] = useState(false);
  const [incomingRejected, setIncomingRejected] = useState(0);
  const [incomingRejectionTotal, setIncomingRejectionTotal] = useState(0);
  const rejectionRead = useRef(0);
  const [incomingError, setIncomingError] = useState("");
  const [selecting, setSelecting] = useState(false);
  const [selectedIds, setSelectedIds] = useState<Set<string>>(new Set());
  const [batchBusy, setBatchBusy] = useState(false);
  const [newTaskError, setNewTaskError] = useState("");
  const [creatingTask, setCreatingTask] = useState(false);
  const creatingTaskRef = useRef(false);
  const [source, setSource] = useState("");
  const [sourceSupport, setSourceSupport] = useState<SupportStatus | null>(null);
  const [fileName, setFileName] = useState("");
  const [credentialRef, setCredentialRef] = useState("");
  const fileNameEditedRef = useRef(false);
  const [expectedSha256, setExpectedSha256] = useState("");
  const [torrentFileIndices, setTorrentFileIndices] = useState("");
  const [outputDir, setOutputDir] = useState(settings.outputDir);
  const [scheduledAt, setScheduledAt] = useState("");
  const [activeTaskId, setActiveTaskId] = useState<string | null>(null);
  const [queueActive, setQueueActive] = useState(false);
  const queueRuns = useRef(0);
  const scheduledRuns = useRef(new Set<string>());
  const latestTasks = useRef(tasks);
  latestTasks.current = tasks;
  const [menuTaskId, setMenuTaskId] = useState<string | null>(null);
  const [propertyTask, setPropertyTask] = useState<DownloadTask | null>(null);
  const [editTask, setEditTask] = useState<DownloadTask | null>(null);
  const [action, setAction] = useState<TaskAction>("idle");
  const [updateDialogState, setUpdateDialogState] =
    useState<UpdateDialogState>("closed");
  const [updateReport, setUpdateReport] = useState<UpdateCheckReport | null>(
    null,
  );
  const [updateError, setUpdateError] = useState("");
  const [hlsVariants, setHlsVariants] = useState<HlsVariantInfo[]>([]);
  const [hlsVariantIndex, setHlsVariantIndex] = useState("");
  const [hlsAudioLanguage,setHlsAudioLanguage]=useState("");
  const [hlsKeepTs, setHlsKeepTs] = useState(false);
  const [taskSpeedLimit, setTaskSpeedLimit] = useState("");
  const [torrentName, setTorrentName] = useState<string | null>(null);
  const [torrentFiles, setTorrentFiles] = useState<TorrentDetailsFile[]>([]);
  const [selectedTorrentFileIndices, setSelectedTorrentFileIndices] = useState<number[]>([]);
  const [torrentMetadataLoading, setTorrentMetadataLoading] = useState(false);
  const [torrentMetadataError, setTorrentMetadataError] = useState("");
  const [torrentSelectionOpen, setTorrentSelectionOpen] = useState(false);
  const torrentSelectionConfirmedRef = useRef(false);
  const [torrentDetailsTask, setTorrentDetailsTask] =
    useState<DownloadTask | null>(null);
  const [torrentDetails, setTorrentDetails] = useState<TorrentDetails | null>(
    null,
  );
  const [clipboardSuggestion, setClipboardSuggestion] = useState<string | null>(
    null,
  );
  const lastClipboardRef = useRef<string | null>(null);
  const clipboardSeenRef = useRef(false);
  const dismissedClipboardRef = useRef<Set<string>>(new Set());
  const autoRunKeyRef = useRef("");
  const listGeneration = useRef(0);
  const confirmedQueue = useRef<QueueSnapshot<DownloadTask>>({ cursor: null, tasks: [] });
  const useLegacyList = useRef(false);
  const listRefresh = useRef<Promise<void> | null>(null);
  const [queueReadError, setQueueReadError] = useState<string | null>(null);
  const taskOperations = useRef(new Map<string, number>());
  const updateGeneration = useRef(0);

  const counts = useMemo(() => taskCounts(tasks), [tasks]);
  const visibleTasks = useMemo(
    () =>
      orderWaitingTasks(tasks)
        .filter((task) => filterMatches(task, filter))
        .filter((task) => taskMatchesSearch(task, searchQuery)),
    [filter, searchQuery, tasks],
  );
  const runningTasks = useMemo(
    () => tasks.filter((task) => task.state === "running"),
    [tasks],
  );
  const totalCurrentSpeed = useMemo(
    () =>
      runningTasks.reduce(
        (total, task) => total + (task.current_speed_bytes_per_second ?? 0),
        0,
      ),
    [runningTasks],
  );
  const completedBytes = useMemo(
    () =>
      tasks
        .filter((task) => task.state === "finished")
        .reduce((total, task) => total + task.downloaded_bytes, 0),
    [tasks],
  );

  // 作者: long
  // 完成通知：对比上一轮任务状态，只有从进行中转为完成/失败的任务才通知，
  // 避免启动时对历史任务重复提醒；窗口隐藏（托盘驻留）时这是唯一的完成感知。
  const previousStatesRef = useRef<Map<string, DownloadState>>(new Map());

  const notifyFinishedTasks = useCallback(async (nextTasks: DownloadTask[]) => {
    const previous = previousStatesRef.current;
    const events: Array<{ title: string; body: string }> = [];
    for (const task of nextTasks) {
      const before = previous.get(task.id);
      previous.set(task.id, task.state);
      if (!before || before === task.state) continue;
      if (before !== "running" && before !== "queued") continue;
      const title = taskTitle(task);
      if (task.state === "finished") {
        events.push({ title: "下载完成", body: `${title} 已完成` });
      } else if (task.state === "failed") {
        events.push({
          title: "下载失败",
          body: `${title} 失败：${displayTaskError(task) || "未知错误"}`,
        });
      } else if (task.state === "handed-off") {
        events.push({
          title: "链接已移交",
          body: `${title} 已移交给${task.handoff_backend ? ` ${backendLabel(task.handoff_backend)}` : "外部客户端"}，完成状态请在外部客户端查看`,
        });
      }
    }
    if (!events.length || !settings.notifyOnFinish) return;
    for (const event of events) {
      await invoke("send_notification", {
        title: event.title,
        body: event.body,
      }).catch(() => null);
    }
  }, [settings.notifyOnFinish]);

  const refreshTasks = useCallback(async () => {
    if (listRefresh.current) return listRefresh.current;
    // 作者: long。慢查询只保留一个在途请求；操作变更后再查询，避免旧结果回滚或轮询持续饿死刷新。
    const running = (async () => {
      while (true) {
        const generation = listGeneration.current;
        const previous = confirmedQueue.current;
        let next: QueueSnapshot<DownloadTask> | null = null;
        let readError: string | null = null;
        try {
          if (!useLegacyList.current) {
            const delta = await invoke<QueueDelta<DownloadTask> | null>("list_downloads_delta", { cursor: previous.cursor });
            if (delta && typeof delta.cursor === "string") next = applyQueueDelta(previous, delta);
            else useLegacyList.current = true;
          }
        } catch (error) {
          if (/command.*(?:not found|unknown)|unknown.*command/i.test(String(error))) useLegacyList.current = true;
          else readError = safeErrorText(error);
        }
        if (useLegacyList.current) {
          const result = await invoke<DownloadTask[]>("list_downloads").catch((error) => { readError = safeErrorText(error); return null; });
          if (result) next = { cursor: null, tasks: result };
        }
        if (generation !== listGeneration.current) {
          continue;
        } else if (next) {
          setQueueReadError(null);
          confirmedQueue.current = next;
          setTasks(next.tasks);
          if (next.tasks !== previous.tasks) void notifyFinishedTasks(next.tasks);
        } else if (readError) {
          // 作者: long。读取失败保留最后可信列表并显示错误；空队列也会重试，不能把损坏误当作无任务。
          confirmedQueue.current = { cursor: null, tasks: previous.tasks };
          setQueueReadError(readError);
        }
        // 作者: long。普通定时轮询只复用在途结果，不反复续订循环，否则慢查询会让手动操作永久等待刷新结束。
        return;
      }
    })();
    listRefresh.current = running;
    try { await running; } finally { listRefresh.current = null; }
  }, [notifyFinishedTasks]);

  const runQueue = useCallback(async (taskIds?: string[]) => {
    if (taskIds?.length === 0) return;
    queueRuns.current++;
    setQueueActive(true);
    try {
      const report = await invoke<QueueRunReport>("run_queue_with_options", {
        concurrency: settings.concurrency,
        taskIds: taskIds ?? null,
        retryAttempts: settings.retryAttempts,
        threadCount: settings.threadCount,
        speedLimitMbps:
          settings.speedLimitMbps && settings.speedLimitMbps > 0
            ? settings.speedLimitMbps
            : null,
        restartExisting: false,
        sftpKnownHosts: settings.sftpKnownHosts.trim() || null,
        sftpJump: settings.sftpJump.trim() || null,
        sftpJumpKnownHosts: settings.sftpJumpKnownHosts.trim() || null,
      });
      if (report.started > 0) {
        await refreshTasks();
        setMessage(
          `队列完成：${report.finished} 个完成，${report.handed_off} 个已移交，${report.failed} 个失败`,
        );
      }
    } catch (error) {
      setMessage(
        isMissingTauriBackendError(error)
          ? "Web 预览模式：任务已加入本地预览队列，运行队列需要桌面后端"
          : safeErrorText(error),
      );
    } finally {
      queueRuns.current--;
      setQueueActive(queueRuns.current > 0);
    }
  }, [settings, refreshTasks]);

  const persistCurrentSettings = useCallback((value: Settings) => {
    const error = saveSettings(value);
    setSettingsError(error);
    return error;
  }, []);

  useEffect(() => {
    const error = saveSettings(settings);
    let active = true;
    // 作者: long。存储结果在本轮 effect 完成后反馈，清理时丢弃旧设置的迟到结果。
    queueMicrotask(() => { if (active) setSettingsError(error); });
    return () => { active = false; };
  }, [settings]);

  const runUpdateCheck = useCallback(async () => {
    const generation = ++updateGeneration.current;
    setUpdateDialogState("checking");
    setUpdateError("");
    try {
      const report = await invoke<UpdateCheckReport>("check_update");
      if (generation !== updateGeneration.current) return;
      setUpdateReport(report);
      const ignored = loadIgnoredUpdateVersion();
      // 作者: long
      // 用户对某个版本点过“忽略此版本”后，再次检查时不再按有更新打扰，按最新已忽略处理。
      const suppressed =
        ignored &&
        !compareVersions(report.latest_version, ignored);
      if (!report.has_update || suppressed) {
        setUpdateDialogState("upToDate");
      } else {
        setUpdateDialogState("available");
      }
    } catch (error) {
      if (generation !== updateGeneration.current) return;
      setUpdateError(safeErrorText(error));
      setUpdateDialogState("error");
    }
  }, []);

  const closeUpdateDialog = useCallback(async () => {
    const generation = updateGeneration.current;
    try {
      const cancelled = await invoke<boolean>("cancel_update");
      if (generation !== updateGeneration.current) return;
      if (cancelled === false) {
        setUpdateDialogState("installReady");
        return;
      }
    } catch (error) {
      if (generation !== updateGeneration.current) return;
      setUpdateError(safeErrorText(error));
      setUpdateDialogState("error");
      return;
    }
    updateGeneration.current++;
    setUpdateDialogState("closed");
    setUpdateError("");
  }, []);

  const ignoreUpdateVersion = useCallback(() => {
    if (updateReport?.latest_version) {
      saveIgnoredUpdateVersion(updateReport.latest_version);
      setMessage(`已忽略 ${updateReport.latest_version}，此后检查更新不再提示该版本`);
    }
    setUpdateDialogState("closed");
  }, [updateReport]);

  const openDownloadPage = useCallback(async () => {
    try {
      await invoke("open_download_page");
    } catch (error) {
      setMessage(safeErrorText(error));
    }
  }, []);

  const startOnlineUpdate = useCallback(async () => {
    if (!updateReport?.download_url || !updateReport.download_file_name) return;
    const generation = ++updateGeneration.current;
    setUpdateDialogState("downloading");
    setUpdateError("");
    try {
      await invoke("download_and_install_update", {
        url: updateReport.download_url,
        fileName: updateReport.download_file_name,
      });
      if (generation !== updateGeneration.current) return;
      // 作者: long
      // Rust 端启动系统安装器后会延迟退出应用；这里只负责提示，不必等待。
      setUpdateDialogState("installReady");
    } catch (error) {
      if (generation !== updateGeneration.current) return;
      setUpdateError(safeErrorText(error));
      setUpdateDialogState("error");
    }
  }, [updateReport]);

  function openTorrentDetails(task: DownloadTask) {
    setTorrentDetailsTask(task);
    setTorrentDetails(null);
  }

  function closeTorrentDetails() {
    setTorrentDetailsTask(null);
    setTorrentDetails(null);
  }

  const inspectedTorrent = tasks.find((task) => task.id === torrentDetailsTask?.id)
    ?? torrentDetailsTask;
  const inspectedTorrentId = inspectedTorrent?.id;
  const inspectedTorrentSource = inspectedTorrent?.source;
  const inspectedTorrentState = inspectedTorrent?.state;

  // 作者: long
  // 详情跟随队列刷新；关闭或切换任务既取消后台解析，也丢弃旧响应，避免占用共享解析槽位。
  useEffect(() => {
    if (!inspectedTorrentId || !inspectedTorrentSource) return;
    let cancelled = false;
    let pending = false;
    let previewId: string | null = null;
    let fileSamples = new Map<number, { bytes: number; at: number }>();
    const active = inspectedTorrentState === "running" || inspectedTorrentState === "queued";
    const refresh = async () => {
      if (pending) return;
      pending = true;
      const id = crypto.randomUUID();
      previewId = id;
      try {
        const details = await invoke<TorrentDetails>("metadata_preview", {
          id,
          kind: "torrent",
          taskId: active ? inspectedTorrentId : null,
          source: inspectedTorrentSource,
        });
        if (!cancelled) {
          // 作者: long
          // 文件速率只取同一活动会话两次已下载量的差值，不按文件大小分摊总速率；
          // 暂停、切换、重下或首次采样都重置基线，避免旧任务速度串入新快照。
          const at = performance.now();
          const nextSamples = new Map<number, { bytes: number; at: number }>();
          const files = details.files.map((file) => {
            const bytes = file.progress_bytes;
            const previous = fileSamples.get(file.index);
            let speed: number | null = null;
            if (active && details.runtime && bytes != null && Number.isFinite(bytes) && bytes >= 0) {
              if (previous && at > previous.at && bytes >= previous.bytes) {
                speed = (bytes - previous.bytes) * 1000 / (at - previous.at);
              }
              nextSamples.set(file.index, { bytes, at });
            }
            return { ...file, sampled_speed_bps: speed };
          });
          fileSamples = nextSamples;
          setTorrentDetails({ ...details, files });
        }
      } catch (error) {
        if (!cancelled) {
          fileSamples.clear();
          setTorrentDetails({ runtime: false, files: [], trackers: [], error: safeErrorText(error) });
        }
      } finally {
        if (previewId === id) previewId = null;
        pending = false;
      }
    };
    void refresh();
    const timer = active ? window.setInterval(() => void refresh(), 2000) : null;
    return () => {
      cancelled = true;
      if (timer != null) window.clearInterval(timer);
      if (previewId) void invoke("cancel_metadata_preview", { id: previewId }).catch(() => {});
    };
  }, [inspectedTorrentId, inspectedTorrentSource, inspectedTorrentState]);

  useEffect(() => {
    queueMicrotask(() => void refreshTasks());
    invoke<string>("default_output_dir")
      .then((defaultDir) => {
        setSettings((current) =>
          shouldUseDefaultOutputDir(current.outputDir)
            ? { ...current, outputDir: defaultDir }
            : current,
        );
        setOutputDir((current) =>
          shouldUseDefaultOutputDir(current) ? defaultDir : current,
        );
      })
      .catch(() => {
        // 作者: long
        // 浏览器预览没有 Tauri 后端，此处保留空路径，后续仍可用内存任务检查桌面布局和交互。
      });
    invoke<DoctorReport>("doctor")
      .then(setDoctorReport)
      .catch(() => setDoctorReport(null));
  }, [refreshTasks]);

  useEffect(() => {
    let lastHiddenRefresh = 0;
    const timer = window.setInterval(() => {
      const now = Date.now();
      if (document.visibilityState === "visible" || now - lastHiddenRefresh >= 5000) {
        lastHiddenRefresh = now;
        void refreshTasks();
      }
    }, queueRefreshInterval(queueActive || tasks.some((task) => task.state === "running"), Boolean(queueReadError), settings.refreshIntervalMs));
    const onVisible = () => { if (document.visibilityState === "visible") void refreshTasks(); };
    document.addEventListener("visibilitychange", onVisible);
    window.addEventListener("focus", onVisible);
    return () => {
      window.clearInterval(timer);
      document.removeEventListener("visibilitychange", onVisible);
      window.removeEventListener("focus", onVisible);
    };
  }, [queueActive, queueReadError, refreshTasks, settings.refreshIntervalMs, tasks]);

  // 作者: long
  // 新建任务里输入 m3u8 源时，拉取 master playlist 的清晰度列表供用户选择；
  // 非 master（单一码流）或拉取失败时保持空列表，界面回退到默认行为。
  useEffect(() => {
    const normalizedSource = source.trim();
    const protocol = sourceSupport?.protocol ?? fallbackDetect(normalizedSource);
    if (!newDialogOpen || protocol !== "m3u8" || !normalizedSource) {
      return;
    }
    let cancelled = false;
    const id = crypto.randomUUID();
    let started = false;
    const timer = window.setTimeout(() => {
    started = true;
    invoke<HlsVariantInfo[]>("metadata_preview", { id, kind: "hls", source: normalizedSource })
      .then((variants) => {
        if (!cancelled) setHlsVariants(variants);
      })
      .catch(() => {
        if (!cancelled) setHlsVariants([]);
      });
    }, 260);
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
      if (started) void invoke("cancel_metadata_preview", {id}).catch(() => {});
    };
  }, [newDialogOpen, source, sourceSupport?.protocol]);

  // 作者: long
  // 剪贴板监听：Rust 端读系统剪贴板（不受 WebView 权限限制），检测到新的
  // 可下载链接时显示提示条。首次读取只记录不提示，避免启动时弹旧链接。
  useEffect(() => {
    if (!settings.clipboardMonitor) {
      return;
    }
    let cancelled = false;
    let inFlight = false;
    const tick = async () => {
      if (cancelled || inFlight) return;
      inFlight = true;
      try {
        const text = await invoke<string | null>("read_clipboard_text");
        const normalized = (text ?? "").trim();
        if (!normalized) return;
        const seen = lastClipboardRef.current;
        lastClipboardRef.current = normalized;
        if (!clipboardSeenRef.current) {
          clipboardSeenRef.current = true;
          return;
        }
        if (normalized === seen || dismissedClipboardRef.current.has(normalized)) {
          return;
        }
        // 作者: long。剪贴板与新建框是不同来源，不能借用弹框内链接的识别结果。
        const protocol = fallbackDetect(normalized);
        if (supportedNow.has(protocol)) {
          setClipboardSuggestion(normalized);
        }
      } catch {
        // 剪贴板不可用（无后端/被占用）时静默跳过本轮。
      } finally {
        inFlight = false;
      }
    };
    const timer = window.setInterval(() => void tick(), 1500);
    void tick();
    return () => {
      cancelled = true;
      window.clearInterval(timer);
    };
  }, [settings.clipboardMonitor]);

  function acceptClipboardSuggestion() {
    if (!clipboardSuggestion) return;
    updateNewTaskSource(clipboardSuggestion);
    setClipboardSuggestion(null);
    openNewDialog();
  }

  function dismissClipboardSuggestion() {
    if (clipboardSuggestion) {
      dismissedClipboardRef.current.add(clipboardSuggestion);
    }
    setClipboardSuggestion(null);
  }

  useEffect(() => {
    if (!settings.autoStart) {
      autoRunKeyRef.current = "";
      return;
    }
    if (queueActive || batchBusy || queueRuns.current > 0) return;
    if (tasks.some((task) => task.state === "running")) {
      return;
    }
    const queuedIds = tasks
      .filter((task) => task.state === "queued" && (!task.scheduled_at_ms || task.scheduled_at_ms <= Date.now()))
      .map((task) => task.id)
      .join(",");
    if (!queuedIds) {
      autoRunKeyRef.current = "";
      return;
    }
    if (autoRunKeyRef.current === queuedIds) return;

    // 作者: long
    // 自动开始由队列状态驱动，已有任务运行时新任务只排队，等运行槽位释放后再按并发设置启动。
    autoRunKeyRef.current = queuedIds;
    void runQueue();
  }, [batchBusy, queueActive, runQueue, settings.autoStart, tasks]);

  useEffect(() => {
    // 作者: long。用户显式预约独立于“新任务自动开始”；只调度到期的预约 ID，不带起其他等待任务。
    const timer = window.setInterval(() => {
      if (batchBusy) return;
      const ids = latestTasks.current.filter((task) => task.state === "queued" && task.scheduled_at_ms != null && task.scheduled_at_ms <= Date.now() && !scheduledRuns.current.has(task.id)).map((task) => task.id);
      if (ids.length > 0) {
        ids.forEach((id) => scheduledRuns.current.add(id));
        void runQueue(ids).finally(() => ids.forEach((id) => scheduledRuns.current.delete(id)));
      }
    }, 1000);
    return () => window.clearInterval(timer);
  }, [batchBusy, runQueue]);

  useEffect(() => {
    const normalizedSource = source.trim();
    if (!newDialogOpen || !normalizedSource) {
      return;
    }

    let cancelled = false;
    const timer = window.setTimeout(() => {
      invoke<SupportStatus>("support", { source: normalizedSource })
        .then((status) => {
          if (!cancelled) setSourceSupport(status);
        })
        .catch(() => {
          // 作者: long
          // Web 预览没有 Tauri 后端，保留本地识别结果，避免新建弹框在预览态空白。
        });
    }, 180);

    return () => {
      cancelled = true;
      window.clearTimeout(timer);
    };
  }, [newDialogOpen, source]);

  useEffect(() => {
    const normalizedSource = source.trim();
    const protocol = sourceSupport?.protocol ?? fallbackDetect(normalizedSource);
    const isTorrentLike = protocol === "torrent" || protocol === "magnet";
    if (!newDialogOpen || !isTorrentLike || !normalizedSource) {
      return;
    }

    let cancelled = false;
    const timer = window.setTimeout(() => {
      setTorrentMetadataLoading(true);
      setTorrentMetadataError("");
      started = true;
      invoke<TorrentDetails>("metadata_preview", {
        id, kind: "torrent",
        source: normalizedSource,
      })
        .then((details) => {
          if (cancelled) return;
          if (details.files.length === 0) {
            setTorrentName(details.name ?? null);
            setTorrentFiles([]);
            setSelectedTorrentFileIndices([]);
            setTorrentMetadataError(details.error || "暂未获取到文件列表，请检查 tracker 或网络");
            return;
          }
          const indices = details.files.map((file) => file.index);
          setTorrentName(details.name ?? null);
          setTorrentFiles(details.files);
          setSelectedTorrentFileIndices(indices);
          setTorrentFileIndices(indices.join(","));
          if (!fileNameEditedRef.current && details.name) setFileName(details.name);
          setTorrentMetadataError("");
        })
        .catch((error) => {
          if (!cancelled) {
            setTorrentName(null);
            setTorrentFiles([]);
            setSelectedTorrentFileIndices([]);
            setTorrentMetadataError(safeErrorText(error));
          }
        })
        .finally(() => {
          if (!cancelled) setTorrentMetadataLoading(false);
        });
    }, 260);
    const id = crypto.randomUUID();
    let started = false;
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
      if (started) void invoke("cancel_metadata_preview", {id}).catch(() => {});
    };
  }, [newDialogOpen, source, sourceSupport?.protocol]);

  async function refreshTasksWithMessage() {
    await refreshTasks();
    setMessage("任务列表已刷新");
  }

  async function refreshDoctorReport() {
    try {
      const report = await invoke<DoctorReport>("doctor");
      setDoctorReport(report);
      setMessage("后端自检已更新");
      return true;
    } catch {
      setDoctorReport(null);
      setMessage("Web 预览模式无法调用后端自检");
      return false;
    }
  }

  function updateSettings(patch: Partial<Settings>) {
    if (patch.clipboardMonitor === false) setClipboardSuggestion(null);
    setSettings((current) => ({ ...current, ...patch }));
  }

  async function pickDirectory(initialPath: string) {
    try {
      const selected = await openNativeDialog({
        directory: true,
        multiple: false,
        title: "选择下载保存位置",
        defaultPath: initialPath.trim() || undefined,
      });
      return typeof selected === "string" ? selected : null;
    } catch (error) {
      setMessage(safeErrorText(error));
      return null;
    }
  }

  async function pickKnownHostsFile(initialPath: string) {
    try {
      const selected = await openNativeDialog({
        directory: false,
        multiple: false,
        title: "选择 SFTP known_hosts 文件",
        defaultPath: initialPath.trim() || undefined,
      });
      return typeof selected === "string" ? selected : null;
    } catch (error) {
      setMessage(safeErrorText(error));
      return null;
    }
  }

  async function pickSettingsOutputDir() {
    const selected = await pickDirectory(settings.outputDir);
    if (!selected) return;
    updateSettings({ outputDir: selected });
    setOutputDir(selected);
    setMessage("默认保存位置已更新");
  }

  async function pickSettingsKnownHosts() {
    const selected = await pickKnownHostsFile(settings.sftpKnownHosts);
    if (!selected) return;
    updateSettings({ sftpKnownHosts: selected });
    setMessage("SFTP known_hosts 文件已更新");
  }

  async function pickSettingsJumpKnownHosts() {
    const selected = await pickKnownHostsFile(settings.sftpJumpKnownHosts);
    if (!selected) return;
    updateSettings({ sftpJumpKnownHosts: selected });
    setMessage("SFTP 跳板 known_hosts 文件已更新");
  }

  async function pickNewTaskOutputDir() {
    const selected = await pickDirectory(outputDir || settings.outputDir);
    if (selected) setOutputDir(selected);
  }

  async function createTask() {
    if (creatingTaskRef.current) return;
    setNewTaskError("");
    const scheduledAtMs = scheduledAt ? new Date(scheduledAt).getTime() : null;
    if (scheduledAtMs != null && (!Number.isFinite(scheduledAtMs) || scheduledAtMs <= Date.now())) {
      setNewTaskError("预约时间必须晚于当前时间");
      return;
    }
    const normalizedSource = source.trim();
    if (!normalizedSource) {
      setNewTaskError("下载链接不能为空");
      return;
    }
    if (torrentMetadataLoading) {
      setNewTaskError("正在解析 Torrent 文件列表");
      return;
    }
    const normalizedOutput = outputDir.trim() || settings.outputDir;
    const normalizedSha256 = normalizeExpectedSha256(expectedSha256);
    if (normalizedSha256 === undefined) {
      setNewTaskError("SHA-256 需要是 64 位十六进制");
      return;
    }
    const selectedTorrentFiles = parseTorrentFileIndices(torrentFileIndices);
    if (selectedTorrentFiles === undefined) {
      setNewTaskError("Torrent 文件编号只能填写非负整数");
      return;
    }
    const detectedProtocol = sourceSupport?.protocol ?? fallbackDetect(normalizedSource);
    const isTorrentLike = detectedProtocol === "torrent" || detectedProtocol === "magnet";
    if (isTorrentLike && (torrentMetadataLoading || torrentFiles.length === 0)) {
      setNewTaskError(torrentMetadataError || "请等待资源清单获取成功后再确认下载");
      return;
    }
    if (isTorrentLike && torrentFiles.length > 0 && !torrentSelectionConfirmedRef.current) {
      // 作者: long
      // Torrent/Magnet 只有在用户确认文件清单后才真正入队，避免取消选择后留下空任务。
      setTorrentSelectionOpen(true);
      return;
    }
    // 作者: long
    // 旧队列用空编号表示下载全部；文件树显式取消全选时必须阻止提交，不能反向变成全量下载。
    if (torrentFiles.length > 0 && selectedTorrentFileIndices.length === 0) {
      setNewTaskError("Torrent 至少选择一个文件");
      return;
    }
    const parsedSpeedLimit = Number.parseFloat(taskSpeedLimit.trim());
    const speedLimitMbps =
      taskSpeedLimit.trim() && Number.isFinite(parsedSpeedLimit) && parsedSpeedLimit > 0
        ? parsedSpeedLimit
        : null;
    const parsedVariantIndex = Number.parseInt(hlsVariantIndex.trim(), 10);
    const variantIndex =
      hlsVariantIndex.trim() && Number.isFinite(parsedVariantIndex)
        ? parsedVariantIndex
        : null;
    let task: DownloadTask;
    // 作者: long。提交在受理时锁定，失败保留草稿；连续点击不能重复入队。
    creatingTaskRef.current = true;
    setCreatingTask(true);
    try {
      task = await invoke<DownloadTask>(scheduledAtMs == null ? "enqueue_download" : "enqueue_scheduled_download", {
        scheduledAtMs,
        payload: {
          source: normalizedSource,
          output_dir: normalizedOutput,
          file_name: fileName.trim() || null,
          credential_ref: credentialRef.trim() || null,
          expected_sha256: normalizedSha256,
          torrent_file_indices: selectedTorrentFiles,
          torrent_name: torrentName,
          torrent_files: torrentMetadataFromDetails({
            runtime: false,
            name: torrentName,
            files: torrentFiles,
            trackers: [],
          }),
          speed_limit_mbps: speedLimitMbps,
          hls_variant_index: variantIndex,
          hls_audio_language: hlsAudioLanguage || null,
          hls_keep_transport_stream: hlsKeepTs || null,
        },
      });
    } catch (error) {
      if (!isMissingTauriBackendError(error)) {
        setNewTaskError(safeErrorText(error));
        return;
      }
      // 作者: long
      // 只有浏览器预览没有 Tauri 后端时才创建内存任务；桌面入队失败必须保留真实错误，避免把权限问题伪装成成功。
      const protocol = fallbackDetect(normalizedSource);
      task = createBrowserPreviewTask({
        source: normalizedSource,
        protocol,
        support: fallbackSupport(normalizedSource),
        state: "queued",
        output_dir: normalizedOutput,
        scheduled_at_ms: scheduledAtMs,
        file_name: fileName.trim() || suggestedFileName(normalizedSource),
        credential_ref: credentialRef.trim() || null,
        expected_sha256: normalizedSha256,
        torrent_file_indices: selectedTorrentFiles,
        torrent_name: torrentName,
        torrent_files: torrentMetadataFromDetails({
          runtime: false,
          name: torrentName,
          files: torrentFiles,
          trackers: [],
        }),
        speed_limit_mbps: speedLimitMbps,
        hls_variant_index: variantIndex,
        hls_audio_language: hlsAudioLanguage || null,
        hls_keep_transport_stream: hlsKeepTs,
        total_bytes: null,
        downloaded_bytes: 0,
      });
    } finally {
      creatingTaskRef.current = false;
      setCreatingTask(false);
    }
    listGeneration.current++;
    confirmedQueue.current = { cursor: null, tasks: [] };
    setTasks((current) => [task, ...current.filter((item) => item.id !== task.id)]);
    const handledIncoming = activeIncomingSource.current;
    activeIncomingSource.current = null;
    if (handledIncoming && handledIncoming !== normalizedSource) {
      // 作者: long。改链接创建的是另一个任务；原分享留在收件箱，稍后仍可处理。
      deferredIncoming.current.add(handledIncoming);
    } else if (handledIncoming) {
      // 作者: long。任务已经成功创建；确认持久化失败时保留收件记录，但本次会话不再弹出同一草稿。
      deferredIncoming.current.add(handledIncoming);
      void invoke("acknowledge_incoming_downloads", { sources: [handledIncoming] })
        .then(() => deferredIncoming.current.delete(handledIncoming))
        .catch((error) => setIncomingError(`任务已创建，导入确认待重试：${safeErrorText(error)}`));
    }
    setNewDialogOpen(false);
    updateNewTaskSource("");
    setFileName("");
    setCredentialRef("");
    fileNameEditedRef.current = false;
    setExpectedSha256("");
    setTorrentFileIndices("");
    setTorrentName(null);
    setOutputDir(settings.outputDir);
    setTaskSpeedLimit("");
    setHlsVariantIndex("");
    setHlsKeepTs(false);
    setHlsVariants([]);
    setMessage(`${taskTitle(task)} 已加入队列`);
    const nextSource = batchSources.current.shift();
    if (nextSource) {
      openNewDialog();
      updateNewTaskSource(nextSource);
    }
  }

  async function pasteFromClipboard() {
    try {
      const text = await navigator.clipboard.readText();
      const normalizedText = text.trim();
      if (normalizedText) {
        updateNewTaskSource(normalizedText);
      }
    } catch {
      setMessage("无法读取剪切板");
    }
  }

  async function openPasteDialog() {
    openNewDialog();
    await pasteFromClipboard();
  }

  async function copyText(text: string, successMessage: string) {
    setAction("copy");
    try {
      await navigator.clipboard.writeText(text);
      setMessage(successMessage);
    } catch {
      setMessage("复制失败");
    } finally {
      setAction("idle");
    }
  }

  async function taskOutputPath(task: DownloadTask) {
    return invoke<string>("task_output_path", { id: task.id }).catch(
      () => `${task.output_dir}/${taskTitle(task)}`,
    );
  }

  async function copyTaskPath(task: DownloadTask) {
    const path = await taskOutputPath(task);
    await copyText(path, "文件路径已复制");
  }

  async function openTaskOutput(task: DownloadTask) {
    setAction("open");
    try {
      await invoke("open_task_output", { id: task.id });
      setMessage(`${taskTitle(task)} 已打开`);
    } catch (error) {
      setMessage(safeErrorText(error));
    } finally {
      setAction("idle");
    }
  }

  async function openTorrentFile(task: DownloadTask, fileIndex: number) {
    try {
      await invoke("open_torrent_file", { id: task.id, fileIndex });
      setMessage("已打开 Torrent 文件");
    } catch (error) {
      setMessage(safeErrorText(error));
    }
  }

  async function revealTaskOutput(task: DownloadTask, message = "已在文件夹中显示") {
    setAction("open");
    try {
      await invoke("reveal_task_output", { id: task.id });
      setMessage(message);
    } catch (error) {
      setMessage(safeErrorText(error));
    } finally {
      setAction("idle");
    }
  }

  async function startTask(task: DownloadTask, restartExisting = false) {
    if (!task.support.executable) {
      setMessage(task.support.note || "当前协议不可执行");
      return;
    }
    setAction("start");
    taskOperations.current.set(task.id, (taskOperations.current.get(task.id) ?? 0) + 1);
    setActiveTaskId(task.id);
    listGeneration.current++;
    confirmedQueue.current = { cursor: null, tasks: [] };
    setTasks((current) =>
      current.map((item) =>
        item.id === task.id ? { ...item, state: "running" } : item,
      ),
    );
    try {
      const report = await invoke<TaskRunReport>("start_download_with_options", {
        id: task.id,
        concurrency: settings.concurrency,
        retryAttempts: settings.retryAttempts,
        threadCount: settings.threadCount,
        speedLimitMbps:
          settings.speedLimitMbps && settings.speedLimitMbps > 0
            ? settings.speedLimitMbps
            : null,
        restartExisting,
        sftpKnownHosts: settings.sftpKnownHosts.trim() || null,
        sftpJump: settings.sftpJump.trim() || null,
        sftpJumpKnownHosts: settings.sftpJumpKnownHosts.trim() || null,
      });
      await refreshTasks();
      setMessage(
        report.summary
          ? `已保存 ${formatBytes(report.summary.bytes_written)}`
          : `${taskTitle(report.task)} ${stateLabel(report.task.state)}`,
      );
    } catch (error) {
      setMessage(safeErrorText(error));
      refreshTasks();
    } finally {
      setAction("idle");
      setActiveTaskId(null);
    }
  }

  async function pauseTask(task: DownloadTask) {
    setAction("pause");
    const operation = (taskOperations.current.get(task.id) ?? 0) + 1;
    taskOperations.current.set(task.id, operation);
    listGeneration.current++;
    try {
      const updated = await invoke<DownloadTask>("pause_download", {
        id: task.id,
      });
      if (taskOperations.current.get(task.id) !== operation) return;
      listGeneration.current++;
      confirmedQueue.current = { cursor: null, tasks: [] };
      setTasks((current) =>
        current.map((item) => (item.id === task.id ? updated : item)),
      );
      setMessage(`${taskTitle(task)} 已暂停`);
    } catch (error) {
      setMessage(safeErrorText(error));
    } finally {
      setAction("idle");
    }
  }

  async function saveEditedTask(edit: TaskEdit) {
    taskOperations.current.set(edit.id, (taskOperations.current.get(edit.id) ?? 0) + 1);
    listGeneration.current++;
    const updated = await invoke<DownloadTask>("edit_download", { edit });
    listGeneration.current++;
    confirmedQueue.current = { cursor: null, tasks: [] };
    setTasks((current) => current.map((task) => task.id === updated.id ? updated : task));
  }

  async function removeTask(task: DownloadTask) {
    setAction("remove");
    taskOperations.current.set(task.id, (taskOperations.current.get(task.id) ?? 0) + 1);
    try {
      await invoke<DownloadTask>("remove_download", { id: task.id });
      listGeneration.current++;
      confirmedQueue.current = { cursor: null, tasks: [] };
      setTasks((current) => current.filter((item) => item.id !== task.id));
      setMessage(`${taskTitle(task)} 已删除`);
    } catch (error) {
      setMessage(safeErrorText(error));
    } finally {
      setAction("idle");
    }
  }

  async function redownloadTask(task: DownloadTask) {
    setMenuTaskId(null);
    await startTask(task, true);
  }

  async function operateSelection(operation: string) {
    if (batchBusy) return;
    setBatchBusy(true);
    const ids = tasks.filter((task) => selectedIds.has(task.id)).map((task) => task.id);
    const generations = new Map(ids.map((id) => [id, (taskOperations.current.get(id) ?? 0) + 1]));
    generations.forEach((generation, id) => taskOperations.current.set(id, generation));
    listGeneration.current++;
    try {
      const changed = await invoke<DownloadTask[]>("operate_downloads", {ids, action:operation});
      confirmedQueue.current = {cursor:null, tasks:[]};
      listGeneration.current++;
      await refreshTasks();
      setMessage(`已处理 ${changed.length} 项，其余任务状态不适用`);
      if (operation === "remove") setSelectedIds(new Set());
      if (operation === "resume" || operation === "retry") {
        const eligible = changed.filter(task => task.state === "queued" && taskOperations.current.get(task.id) === generations.get(task.id)).map(task => task.id);
        // 作者: long。批量操作不让自动开始接管未选中的等待项；后续新任务或显式运行队列仍可触发原自动行为。
        const selected = new Set(eligible);
        autoRunKeyRef.current = latestTasks.current.filter(task => task.state === "queued" && !selected.has(task.id)).map(task => task.id).join(",");
        if (eligible.length) void runQueue(eligible);
      }
    } catch (error) { setMessage(safeErrorText(error)); }
    finally { setBatchBusy(false); }
  }

  function toggleTask(task: DownloadTask) {
    if (task.state === "running") {
      pauseTask(task);
    } else {
      startTask(task, clickRestartsTask(task.state));
    }
  }

  function openNewDialog() {
    setNewTaskError("");
    setScheduledAt("");
    setOutputDir(settings.outputDir);
    setCredentialRef("");
    setSourceSupport(source.trim() ? fallbackSupport(source.trim()) : null);
    setHlsVariants([]);
    setTorrentName(null);
    setTorrentFiles([]);
    setSelectedTorrentFileIndices([]);
    const protocol = fallbackDetect(source.trim());
    setTorrentMetadataLoading(protocol === "torrent" || protocol === "magnet");
    setTorrentMetadataError("");
    setTorrentSelectionOpen(false);
    torrentSelectionConfirmedRef.current = false;
    fileNameEditedRef.current = false;
    setNewDialogOpen(true);
  }

  function closeNewDialog() {
    if (creatingTaskRef.current) return;
    const discarded = activeIncomingSource.current;
    activeIncomingSource.current = null;
    // 作者: long。关闭弹框只延后处理，磁盘收件箱保留到创建成功或在收件箱中明确舍弃。
    if (discarded) deferredIncoming.current.add(discarded);
    batchSources.current = [];
    setNewDialogOpen(false);
    setSourceSupport(null);
    setHlsVariants([]);
    setTorrentName(null);
    setTorrentFiles([]);
    setSelectedTorrentFileIndices([]);
    setTorrentMetadataLoading(false);
    setTorrentMetadataError("");
    setTorrentSelectionOpen(false);
    torrentSelectionConfirmedRef.current = false;
    fileNameEditedRef.current = false;
  }

  const incomingHandler = useRef<(source:string)=>boolean>(()=>false);
  useEffect(() => {
    incomingHandler.current = (source) => {
      if(newDialogOpen || batchImportOpen || incomingOpen) return false;
      activeIncomingSource.current = source;
      openNewDialog(); updateNewTaskSource(source);
      return true;
    };
  });
  useEffect(() => {
    let active=true, busy=false;
    const timer=window.setInterval(async()=>{
      if(busy) return; busy=true;
      try {
        let sources:string[];
        try {
          const status=await invoke<{sources:string[],rejected:number,rejected_read?:number}>("incoming_download_status");
          sources=status.sources;
          if(active) {
            rejectionRead.current=Math.max(rejectionRead.current,status.rejected_read ?? 0);
            setIncomingRejectionTotal(status.rejected);
            setIncomingRejected(Math.max(0,status.rejected-rejectionRead.current));
          }
        } catch {
          sources=await invoke<string[]>("peek_incoming_downloads");
        }
        if (!active) return;
        setIncomingError("");
        const taskSources = new Set(latestTasks.current.map(task=>task.source));
        const existing = sources.filter((source) => taskSources.has(source));
        if (existing.length) {
          await invoke("acknowledge_incoming_downloads", { sources: existing });
          existing.forEach(source=>deferredIncoming.current.delete(source));
        }
        const pending = sources.filter((source) => !existing.includes(source));
        if (!active) return;
        setIncomingSources(current => current.length===pending.length && current.every((item,index)=>item===pending[index]) ? current : pending);
        const next = pending.find(source=>!deferredIncoming.current.has(source));
        if (next) incomingHandler.current(next);
      }
      catch (error) { if(active && !isMissingTauriBackendError(error)) setIncomingError(safeErrorText(error)); }
      finally {busy=false;}
    },1000);
    return()=>{active=false;window.clearInterval(timer);};
  },[]);

  function updateNewTaskSource(value: string) {
    setHlsAudioLanguage("");
    setNewTaskError("");
    const normalizedSource = value.trim();
    const detectedProtocol = normalizedSource ? fallbackDetect(normalizedSource) : null;
    setSource(value);
    setSourceSupport(normalizedSource ? fallbackSupport(normalizedSource) : null);
    setHlsVariants([]);
    setHlsVariantIndex("");
    setTorrentName(null);
    setTorrentFiles([]);
    setSelectedTorrentFileIndices([]);
    setTorrentFileIndices("");
    setTorrentMetadataLoading(detectedProtocol === "torrent" || detectedProtocol === "magnet");
    setTorrentMetadataError("");
    setTorrentSelectionOpen(false);
    torrentSelectionConfirmedRef.current = false;
    if (!fileNameEditedRef.current) setFileName(normalizedSource ? suggestedFileName(value) : "");
  }

  function toggleTorrentFile(index: number) {
    const next = selectedTorrentFileIndices.includes(index)
      ? selectedTorrentFileIndices.filter((item) => item !== index)
      : [...selectedTorrentFileIndices, index].sort((left, right) => left - right);
    setSelectedTorrentFileIndices(next);
    setTorrentFileIndices(next.join(","));
  }

  async function confirmTorrentSelection() {
    if (selectedTorrentFileIndices.length === 0) {
      setMessage("Torrent 至少选择一个文件");
      return;
    }
    setTorrentSelectionOpen(false);
    torrentSelectionConfirmedRef.current = true;
    try {
      await createTask();
    } finally {
      torrentSelectionConfirmedRef.current = false;
      requestAnimationFrame(() => document.querySelector<HTMLButtonElement>('[data-testid="new-task-create"]')?.focus());
    }
  }

  const currentMenuTask = tasks.find((task) => task.id === menuTaskId) ?? null;

  return (
    <>
      {page === "queue" ? (
        <main className="appShell" data-testid="queue-page">
          <aside className="sidebar">
            <div>
              <div className="brand">
                <span className="brandMark" aria-label="FluxDown">
                  <img alt="" src={appMark} />
                </span>
                <div>
                  <strong>FluxDown</strong>
                  <span>下载管理</span>
                </div>
              </div>

              <nav className="primaryNav" aria-label="主导航">
                <button className="primaryNavItem active" aria-current="page"><Icon name="download" />任务</button>
                <button className="primaryNavItem" onClick={() => setPage("settings")}><Icon name="settings" />设置</button>
              </nav>
            </div>
            <div className="sidebarFoot">
              <p aria-live="polite" className="systemMessage">{message}</p>
              <span>FluxDown · v{packageInfo.version}</span>
            </div>
          </aside>

          <section className="workspace">
            <header className="workspaceHeader">
              <div className="titleBlock">
                <h1>下载任务</h1>
              </div>
              <div className="toolbar">
                {(incomingSources.length>0 || incomingRejected>0 || incomingError) && <button className="actionButton" data-testid="incoming-open" onClick={()=>setIncomingOpen(true)}>待处理导入 ({incomingSources.length})</button>}
                <button className="iconButton" title="备份与诊断" aria-label="备份与诊断" onClick={()=>setMaintenanceOpen(true)}><HardDrive size={18}/></button>
                <button className="actionButton" onClick={() => setBatchImportOpen(true)}>批量导入</button>
                <button className="actionButton" aria-pressed={selecting} onClick={() => {setSelecting(!selecting); setSelectedIds(new Set());}}>多选</button>
                <label className="searchBox">
                  <Icon name="search" />
                  <input
                    data-testid="task-search-input"
                    onChange={(event) => setSearchQuery(event.target.value)}
                    placeholder="搜索文件名、协议或来源"
                    value={searchQuery}
                  />
                </label>
                <button
                  className="actionButton primary"
                  data-action="new-task"
                  data-testid="new-task-button"
                  onClick={openNewDialog}
                >
                  <Icon name="plus" />
                  新建
                </button>
                <button
                  aria-label="从剪切板新建任务"
                  className="iconButton"
                  data-action="paste-link"
                  data-testid="paste-link-button"
                  onClick={openPasteDialog}
                  title="从剪切板新建任务"
                >
                  <Icon name="clipboard" />
                </button>
                <button
                  className="actionButton"
                  data-action="start-queue"
                  data-testid="start-queue-button"
                  disabled={queueActive}
                      onClick={() => void runQueue()}
                >
                  <Icon name="play" />
                  {queueActive ? "运行中" : "开始队列"}
                </button>
                <div className="iconActions">
                  <button
                    aria-label="刷新列表"
                    data-action="refresh"
                    data-testid="refresh-button"
                    title="刷新列表"
                    onClick={refreshTasksWithMessage}
                  >
                    <Icon name="refresh" />
                  </button>
                  <button
                    aria-label="检查更新"
                    data-action="check-update"
                    data-testid="check-update-button"
                    title="检查更新"
                    onClick={runUpdateCheck}
                  >
                    <Icon name="download" />
                  </button>
                  <button
                    aria-label="打开设置"
                    data-action="settings"
                    data-testid="settings-button"
                    title="设置"
                    onClick={() => setPage("settings")}
                  >
                    <Icon name="settings" />
                  </button>
                </div>
              </div>
            </header>

            {clipboardSuggestion ? (
              <div className="clipboardSuggestion" data-testid="clipboard-suggestion">
                <Icon name="clipboard" />
                <span className="clipboardSuggestionText">
                  检测到下载链接：
                  <strong>{clipboardSuggestion}</strong>
                </span>
                <button
                  className="actionButton primary"
                  data-testid="clipboard-suggestion-accept"
                  onClick={acceptClipboardSuggestion}
                >
                  新建任务
                </button>
                <button
                  className="iconButton"
                  aria-label="忽略此剪贴板链接"
                  data-testid="clipboard-suggestion-dismiss"
                  title="忽略"
                  onClick={dismissClipboardSuggestion}
                >
                  <Icon name="x" />
                </button>
              </div>
            ) : null}

            <section className="contentView queueView">
              <div className="insights">
                <div className="metric accent">
                  <span><Icon name="gauge" />实时速度</span>
                  <strong>{formatBytes(totalCurrentSpeed)}/s</strong>
                  <small>{runningTasks.length} 个下载中</small>
                </div>
                <div className="metric">
                  <span><Icon name="hard-drive" />已完成数据</span>
                  <strong>{formatBytes(completedBytes)}</strong>
                  <small>{counts.ended} 个任务结束</small>
                </div>
                <div className="metric">
                  <span><Icon name="timer" />剩余时间</span>
                  <strong>{formatRemainingTime(tasks)}</strong>
                  <small>预计</small>
                </div>
              </div>

              <nav className="statusNav queueSegments" aria-label="下载任务状态">
                {queueFilters.map((item) => (
                  <button
                    className={`statusButton ${filter === item ? "active" : ""}`}
                    aria-pressed={filter === item}
                    data-filter={item}
                    key={item}
                    onClick={() => setFilter(item)}
                  >
                    <Icon name={filterIcons[item]} />
                    <span>{item === "all" ? "全部任务" : filterLabel(item)}</span>
                    <em>{counts[item]}</em>
                  </button>
                ))}
              </nav>

              {queueReadError ? <div role="alert" className="emptyNote"><span>任务读取失败：{queueReadError}</span><button onClick={() => void refreshTasks()}>重试</button></div> : null}
              {selecting && <BatchActions count={selectedIds.size} busy={batchBusy} onSelectAll={()=>setSelectedIds(new Set(visibleTasks.map(task=>task.id)))} onAction={(action) => void operateSelection(action)} onClose={() => {setSelecting(false); setSelectedIds(new Set());}}/>}
              <DownloadList
                selecting={selecting}
                selectedIds={selectedIds}
                onSelect={(id) => setSelectedIds((previous) => { const next = new Set(previous); if (next.has(id)) next.delete(id); else next.add(id); return next; })}
                activeTaskId={activeTaskId}
                action={action}
                filter={filter}
                menuTaskId={menuTaskId}
                onDetails={openTorrentDetails}
                onMenu={setMenuTaskId}
                onToggle={toggleTask}
                searchQuery={searchQuery}
                tasks={visibleTasks}
                totalTasks={tasks.length}
              />
            </section>
          </section>
        </main>
      ) : (
          <SettingsPage
            persistenceError={settingsError}
            onSave={persistCurrentSettings}
            doctorReport={doctorReport}
            onBack={() => setPage("queue")}
            onChange={updateSettings}
            onPickKnownHosts={pickSettingsKnownHosts}
            onPickJumpKnownHosts={pickSettingsJumpKnownHosts}
            onPickOutputDir={pickSettingsOutputDir}
            onRefreshDoctor={refreshDoctorReport}
            settings={settings}
          />
      )}

      {incomingOpen && <IncomingDialog sources={incomingSources} rejected={incomingRejected} error={incomingError} onRead={async ()=>{
        const through=incomingRejectionTotal;
        const read=await invoke<number>("mark_incoming_rejections_read",{through});
        const newlyRead=Math.max(0,read-rejectionRead.current);
        rejectionRead.current=Math.max(rejectionRead.current,read);
        setIncomingRejected(current=>Math.max(0,current-newlyRead));
      }} onClose={()=>{
        incomingSources.forEach(source=>deferredIncoming.current.add(source));
        setIncomingOpen(false);
      }} onOpen={source=>{
        setIncomingOpen(false); activeIncomingSource.current=source;
        deferredIncoming.current.delete(source); openNewDialog(); updateNewTaskSource(source);
      }} onDiscard={async source=>{
        await invoke("acknowledge_incoming_downloads",{sources:[source]});
        setIncomingSources(current=>current.filter(item=>item!==source));
        deferredIncoming.current.delete(source);
      }}/ >}
      {batchImportOpen && <BatchImportDialog existing={tasks.map((task) => task.source)} onClose={() => setBatchImportOpen(false)} onConfirm={(sources) => {
        batchSources.current = sources.slice(1);
        setBatchImportOpen(false);
        openNewDialog();
        updateNewTaskSource(sources[0]);
      }}/>}
      {maintenanceOpen && <MaintenanceDialog settings={{...settings,sftpJump:stripSftpJumpPassword(settings.sftpJump)}} onRestoreSettings={(value)=>{
        const restored = {...settings};
        for (const key of Object.keys(settings) as (keyof Settings)[]) {
          const candidate = value[key];
          if (typeof candidate === typeof settings[key] && (typeof candidate !== "number" || Number.isFinite(candidate))) Object.assign(restored,{[key]:candidate});
        }
        restored.concurrency=clampNumber(restored.concurrency,1,30,5);
        restored.threadCount=clampNumber(restored.threadCount,1,32,16);
        restored.retryAttempts=clampNumber(restored.retryAttempts,0,10,3);
        restored.speedLimitMbps=clampDecimal(restored.speedLimitMbps,0,10000,0);
        restored.refreshIntervalMs=clampNumber(restored.refreshIntervalMs,300,5000,1000);
        restored.sftpJump=stripSftpJumpPassword(restored.sftpJump);
        updateSettings(restored);
      }} onClose={()=>setMaintenanceOpen(false)} onRestored={()=>void refreshTasks()}/>}
      {storageTaskId && <StorageDialog id={storageTaskId} onClose={()=>setStorageTaskId(null)} onRemoved={()=>void refreshTasks()}/>}
      {newDialogOpen ? (
          <NewTaskDialog
          error={newTaskError}
          busy={creatingTask}
          expectedSha256={expectedSha256}
          fileName={fileName}
          scheduledAt={scheduledAt}
          onScheduledAtChange={setScheduledAt}
          credentialRef={credentialRef}
          hlsVariants={hlsVariants}
          hlsVariantIndex={hlsVariantIndex}
          hlsAudioLanguage={hlsAudioLanguage}
          onHlsAudioLanguageChange={setHlsAudioLanguage}
          hlsKeepTs={hlsKeepTs}
          selectedTorrentFileIndices={selectedTorrentFileIndices}
          taskSpeedLimit={taskSpeedLimit}
          torrentName={torrentName}
          torrentFiles={torrentFiles}
          torrentMetadataError={torrentMetadataError}
          torrentMetadataLoading={torrentMetadataLoading}
          onClose={closeNewDialog}
          deferredImport={activeIncomingSource.current !== null}
          onCreate={createTask}
          onExpectedSha256Change={setExpectedSha256}
          onFileNameChange={(value) => {
            // 作者: long
            // 手工命名只阻止 metadata 覆盖名称，不重新解析链接或重置用户已经勾选的文件。
            fileNameEditedRef.current = true;
            setFileName(value);
          }}
          onCredentialRefChange={setCredentialRef}
          onHlsKeepTsChange={setHlsKeepTs}
          onHlsVariantIndexChange={setHlsVariantIndex}
          onOutputDirChange={setOutputDir}
          onPickOutputDir={pickNewTaskOutputDir}
          onPaste={pasteFromClipboard}
          onOpenTorrentSelection={() => setTorrentSelectionOpen(true)}
          onSourceChange={updateNewTaskSource}
          onTaskSpeedLimitChange={setTaskSpeedLimit}
          onTorrentFileIndicesChange={setTorrentFileIndices}
          outputDir={outputDir}
          source={source}
          support={sourceSupport}
          torrentFileIndices={torrentFileIndices}
        />
      ) : null}

      {torrentDetailsTask ? (
        <TorrentDetailsDialog
          details={torrentDetails}
          onOpenFile={(fileIndex) => {
            if (inspectedTorrent) void openTorrentFile(inspectedTorrent, fileIndex);
          }}
          onClose={closeTorrentDetails}
          task={inspectedTorrent ?? torrentDetailsTask}
        />
      ) : null}

      {torrentSelectionOpen ? (
        <TorrentSelectionDialog
          files={torrentFiles}
          metadataName={torrentName}
          onClose={() => {
            setTorrentSelectionOpen(false);
            requestAnimationFrame(() => document.querySelector<HTMLButtonElement>('[data-testid="new-task-create"]')?.focus());
          }}
          onConfirm={confirmTorrentSelection}
          onSelectAll={(selected) => {
            const next = selected ? torrentFiles.map((file) => file.index) : [];
            setSelectedTorrentFileIndices(next);
            setTorrentFileIndices(next.join(","));
          }}
          onToggle={toggleTorrentFile}
          selectedIndices={selectedTorrentFileIndices}
        />
      ) : null}

      {updateDialogState !== "closed" ? (
        <UpdateDialog
          dialogState={updateDialogState}
          errorText={updateError}
          onClose={closeUpdateDialog}
          onIgnore={ignoreUpdateVersion}
          onOpenDownloadPage={openDownloadPage}
          onRetry={runUpdateCheck}
          onStartUpdate={startOnlineUpdate}
          report={updateReport}
        />
      ) : null}

      {currentMenuTask ? (
        <TaskMenu
          onClose={() => setMenuTaskId(null)}
          onCopyLink={() =>
            copyText(currentMenuTask.source, "下载链接已复制").then(() =>
              setMenuTaskId(null),
            )
          }
          onCopyPath={() =>
            copyTaskPath(currentMenuTask).then(() => setMenuTaskId(null))
          }
          onDetails={() => {
            setMenuTaskId(null);
            openTorrentDetails(currentMenuTask);
          }}
          onOpen={() =>
            openTaskOutput(currentMenuTask).then(() => setMenuTaskId(null))
          }
          onProperties={() => {
            setPropertyTask(currentMenuTask);
            setMenuTaskId(null);
          }}
          onReveal={() =>
            revealTaskOutput(currentMenuTask).then(() => setMenuTaskId(null))
          }
          onRedownload={() => redownloadTask(currentMenuTask)}
          onRemove={() => {
            setMenuTaskId(null);
            removeTask(currentMenuTask);
          }}
          onShare={() =>
            revealTaskOutput(currentMenuTask, "已定位文件，可从系统文件管理器分享").then(
              () => setMenuTaskId(null),
            )
          }
          task={currentMenuTask}
        />
      ) : null}

      {propertyTask ? (
        <PropertyDialog onClose={() => setPropertyTask(null)} task={propertyTask} onEdit={() => { setEditTask(propertyTask); setPropertyTask(null); }} onStorage={()=>{setStorageTaskId(propertyTask.id);setPropertyTask(null);}}/>
      ) : null}
      {editTask && <EditTaskDialog task={editTask} onClose={() => setEditTask(null)} onSave={saveEditedTask} onPickDirectory={pickDirectory} />}
    </>
  );
}

function DownloadList({
  selecting, selectedIds, onSelect,
  activeTaskId,
  action,
  filter,
  menuTaskId,
  onDetails,
  onMenu,
  onToggle,
  searchQuery,
  tasks,
  totalTasks,
}: {
  selecting: boolean;
  selectedIds: Set<string>;
  onSelect: (id:string)=>void;
  activeTaskId: string | null;
  action: TaskAction;
  filter: QueueFilter;
  menuTaskId: string | null;
  onDetails: (task: DownloadTask) => void;
  onMenu: (id: string | null) => void;
  onToggle: (task: DownloadTask) => void;
  searchQuery: string;
  tasks: DownloadTask[];
  totalTasks: number;
}) {
  const emptyTitle = emptyTaskTitle(filter, searchQuery, totalTasks);
  const emptySubtitle = emptyTaskSubtitle(filter, searchQuery, totalTasks);

  return (
    <section className="taskBoard" data-testid="task-board">
      <div className="boardHead">
        <span>任务</span>
        <span>状态</span>
        <span>进度</span>
        <span>指标</span>
        <span aria-hidden="true" />
      </div>
      <VirtualTaskList key={`${filter}:${searchQuery}`} items={tasks} pinnedId={menuTaskId}
        empty={
          <div className="emptyNote">
            <span className="emptyGlyph" aria-hidden="true">
              <Icon name="download" />
            </span>
            <span>{emptyTitle}</span>
            <strong>{emptySubtitle}</strong>
          </div>
        }
        renderItem={(task) => (
            <TaskRow
              selecting={selecting}
              selected={selectedIds.has(task.id)}
              onSelect={onSelect}
              action={activeTaskId === task.id ? action : "idle"}
              key={task.id}
              menuOpen={menuTaskId === task.id}
              onDetails={onDetails}
              onMenu={onMenu}
              onToggle={onToggle}
              task={task}
            />
          )}
      />
    </section>
  );
}

function emptyTaskTitle(
  filter: QueueFilter,
  searchQuery: string,
  totalTasks: number,
) {
  if (searchQuery.trim()) return "没有匹配的任务";
  if (filter === "ended") return "暂无已结束任务";
  if (totalTasks === 0) return "暂无下载记录";
  return "当前状态没有任务";
}

function emptyTaskSubtitle(
  filter: QueueFilter,
  searchQuery: string,
  totalTasks: number,
) {
  if (searchQuery.trim()) return "换个关键词，或清空搜索后查看完整任务列表。";
  if (filter === "ended") return "完成的任务会自动出现在这里。";
  if (totalTasks === 0) return "新建任务后会保留在这里，完成和失败任务也会进入历史记录。";
  return "暂无此状态的任务。";
}

function TaskRow({
  selecting, selected, onSelect,
  action,
  menuOpen,
  onDetails,
  onMenu,
  onToggle,
  task,
}: {
  selecting: boolean;
  selected: boolean;
  onSelect: (id:string)=>void;
  action: TaskAction;
  menuOpen: boolean;
  onDetails: (task: DownloadTask) => void;
  onMenu: (id: string | null) => void;
  onToggle: (task: DownloadTask) => void;
  task: DownloadTask;
}) {
  const progress = progressRatio(task);
  const width = `${Math.round(progress * 100)}%`;
  const longPressTimerRef = useRef<number | null>(null);
  const longPressTriggeredRef = useRef(false);

  useEffect(() => () => {
    if (longPressTimerRef.current !== null) window.clearTimeout(longPressTimerRef.current);
  }, []);

  function cancelLongPress() {
    if (longPressTimerRef.current !== null) {
      window.clearTimeout(longPressTimerRef.current);
      longPressTimerRef.current = null;
    }
  }

  function startLongPress(event: React.PointerEvent<HTMLElement>) {
    if (selecting || event.button !== 0 || (event.target as HTMLElement).closest("button, input")) return;
    longPressTriggeredRef.current = false;
    cancelLongPress();
    // 作者: long
    // 触控板和触摸屏长按沿用移动端任务菜单，普通桌面鼠标仍可使用右键或三点按钮。
    longPressTimerRef.current = window.setTimeout(() => {
      longPressTriggeredRef.current = true;
      onMenu(task.id);
    }, 520);
  }

  function handleRowClick(event: React.MouseEvent<HTMLElement>) {
    if ((event.target as HTMLElement).closest("button, input")) return;
    if (selecting) { onSelect(task.id); return; }
    if (longPressTriggeredRef.current) {
      longPressTriggeredRef.current = false;
      return;
    }
    if ((task.protocol === "torrent" || task.protocol === "magnet") && (task.torrent_files?.length ?? 0) > 0) {
      onDetails(task);
    } else {
      onToggle(task);
    }
  }

  return (
    <article
      className={`taskRow ${task.state}`}
      data-task-id={task.id}
      data-task-output-dir={task.output_dir}
      data-task-protocol={task.protocol}
      data-task-source={displayTaskSource(task)}
      data-task-state={task.state}
      data-task-title={taskTitle(task)}
      data-state={task.state}
      data-testid="task-row"
      aria-label={`${taskActionTitle(task)}：${taskTitle(task)}`}
      onClick={handleRowClick}
      onContextMenu={(event) => {
        event.preventDefault();
        cancelLongPress();
        onMenu(task.id);
      }}
      onKeyDown={(event) => {
        if (event.target !== event.currentTarget) return;
        if (event.key === "Enter" || event.key === " ") {
          event.preventDefault();
          if (selecting) { onSelect(task.id); return; }
          if ((task.protocol === "torrent" || task.protocol === "magnet") && (task.torrent_files?.length ?? 0) > 0) {
            onDetails(task);
          } else {
            onToggle(task);
          }
        }
      }}
      onPointerCancel={cancelLongPress}
      onPointerDown={startLongPress}
      onPointerLeave={cancelLongPress}
      onPointerUp={cancelLongPress}
      style={{ "--value": width } as CSSProperties}
      tabIndex={0}
    >
      <div className="taskFile">
        {selecting && <input type="checkbox" checked={selected} aria-label={`选择 ${taskTitle(task)}`} onChange={() => onSelect(task.id)}/>}
        <div className="fileMark">
          <Icon name={stateIcons[task.state]} />
        </div>
        <div className="taskName">
          <strong>{taskTitle(task)}</strong>
          {task.queue_priority !== undefined && task.queue_priority !== 0 && <small>{task.queue_priority > 0 ? "高优先级" : "低优先级"}</small>}
          <span>
            {protocolLabel(task.protocol)} · {displayTaskSource(task)}
          </span>
          {displayTaskError(task) ? <em>{displayTaskError(task)}</em> : null}
        </div>
      </div>
      <span className="statusPill">{task.state === "running" && task.total_bytes != null ? `${Math.round(progress * 100)}%` : task.state === "queued" && task.scheduled_at_ms ? "预约中" : stateLabel(task.state)}</span>
      <div className="progressCell">
        <div className="progressTrack">
          <span />
        </div>
        <small>
          {formatTaskProgress(task)}
          {taskEtaLabel(task) !== "--" ? ` · 剩余 ${taskEtaLabel(task)}` : ""}
        </small>
      </div>
      <span className="speedCell">{taskIndicatorLabel(task)}</span>
      <div className="rowActions">
        <button
          aria-label="更多任务操作"
          aria-pressed={menuOpen}
          data-testid="task-more-button"
          onClick={(event) => {
            event.stopPropagation();
            onMenu(menuOpen ? null : task.id);
          }}
          onPointerDown={(event) => event.stopPropagation()}
          title="更多任务操作"
        >
          <Icon name="more" />
        </button>
      </div>
      {action === "start" ? <span className="busyDot" /> : null}
    </article>
  );
}

function TorrentFileProgressRow({
  file,
  onOpen,
  speedBps,
  canOpen,
}: {
  file: TorrentDetailsFile;
  onOpen: (fileIndex: number) => void;
  speedBps?: number | null;
  canOpen: boolean;
}) {
  const size = Number.isFinite(file.size) ? Math.max(0, file.size) : 0;
  const downloaded = file.progress_bytes != null && Number.isFinite(file.progress_bytes)
    ? Math.min(size, Math.max(0, file.progress_bytes))
    : null;
  // 作者: long
  // 静态种子没有下载进度，不能冒充 0% 或完成；只有引擎返回已下载量时才显示确定进度。
  const percent = downloaded == null ? null : size === 0 ? 100 : downloaded / size * 100;
  const fileReady = canOpen;
  const displayName = file.name?.trim() || file.path.split(/[\\/]/).pop() || file.path;
  return (
    <div className="torrentFileRow torrentTransferRow" data-file-index={file.index}>
      <span className="torrentFileIndex">#{file.index}</span>
      <div className="torrentFileContent">
        <span className="torrentFilePath" title={file.path}>{displayName || "-"}</span>
        <small className="torrentFileSubpath" title={file.path}>{file.path || "-"}</small>
        <div className="torrentFileMetrics">
          <span>{fileFormatLabel(displayName)}</span>
          <span>{downloaded == null ? "--" : formatBytes(downloaded)} / {formatBytes(size)}</span>
          <span>{percent == null ? "进度未知" : `${percent.toFixed(1)}%`}</span>
          <span>{speedBps != null ? `${formatBytes(speedBps)}/s` : "速度未知"}</span>
        </div>
        <div
          className="torrentFileProgress"
          role="progressbar"
          aria-label={`${file.path || `文件 ${file.index}`} 下载进度`}
          aria-valuemin={0}
          aria-valuemax={100}
          aria-valuenow={percent ?? undefined}
          aria-valuetext={percent == null ? "进度未知" : `${percent.toFixed(1)}%`}
        >
          <span style={{ width: `${percent ?? 0}%` }} />
        </div>
      </div>
      <button
        aria-label={`打开 ${file.path || `文件 ${file.index}`}`}
        className="torrentFileOpen"
        disabled={!fileReady}
        onClick={(event) => {
          event.stopPropagation();
          onOpen(file.index);
        }}
        title={fileReady ? "打开文件" : "文件完成后可打开"}
      >
        <Icon name="external-link" />
      </button>
    </div>
  );
}

function TorrentDetailsDialog({
  details,
  onOpenFile,
  onClose,
  task,
}: {
  details: TorrentDetails | null;
  onOpenFile: (fileIndex: number) => void;
  onClose: () => void;
  task: DownloadTask;
}) {
  const selectedTorrentFileIndices = task.torrent_file_indices ?? [];
  const persistedFiles = task.torrent_files ?? [];
  const sourceFiles = details?.files?.length
    ? details.files
    : persistedFiles.map((file) => ({ ...file, progress_bytes: null, sampled_speed_bps: null }));
  const visibleFiles = sourceFiles
    .filter((file) => selectedTorrentFileIndices.length === 0 || selectedTorrentFileIndices.includes(file.index))
    .map((file) => ({
      ...file,
      progress_bytes: file.progress_bytes ?? (task.state === "finished" ? file.size : null),
      sampled_speed_bps: details?.runtime ? file.sampled_speed_bps : null,
    }));
  const selectedTotalBytes = visibleFiles.reduce((total, file) => total + file.size, 0);
  const selectedDownloadedBytes = visibleFiles.reduce(
    (total, file) => total + (file.progress_bytes ?? 0),
    0,
  );

  return (
    <div
      className="modalBackdrop"
      data-testid="torrent-details-backdrop"
      onMouseDown={onClose}
    >
      <section
        className="taskDialog torrentDetailsDialog"
        data-testid="torrent-details-dialog"
        onMouseDown={(event) => event.stopPropagation()}
      >
        <header className="dialogHeader">
          <div>
            <span className="dialogMark"><Icon name="download" /></span>
            <h2>资源详情</h2>
          </div>
          <div className="dialogTools">
            <button aria-label="关闭" data-testid="torrent-details-close" onClick={onClose}>
              <Icon name="x" />
            </button>
          </div>
        </header>

        {details ? (
          <div className="torrentDetailsBody" data-testid="torrent-details-body">
            <p className="updateStatus">
              {details.runtime ? (
                <>
                  运行中快照 ·{" "}
                  <strong>
                    {formatBytes(details.download_speed_bps)}/s ↓{" "}
                    {formatBytes(details.upload_speed_bps)}/s ↑
                  </strong>
                  {details.eta_seconds ? ` · 剩余 ${details.eta_seconds}s` : ""}
                </>
              ) : (
                <strong>静态解析（任务未在运行，无实时速率）</strong>
              )}
            </p>
            {details.error ? (
              <p className="updateStatus failed">{details.error}</p>
            ) : null}
            <dl className="detailGrid">
              <div>
                <dt>名称</dt>
                <dd>{task.torrent_name ?? details.name ?? taskTitle(task)}</dd>
              </div>
              <div>
                <dt>大小</dt>
                <dd>{selectedTotalBytes > 0 ? formatBytes(selectedTotalBytes) : "--"}</dd>
              </div>
              <div>
                <dt>已完成</dt>
                <dd>{selectedDownloadedBytes > 0 ? formatBytes(selectedDownloadedBytes) : "0 B"}</dd>
              </div>
              <div>
                <dt>已上传</dt>
                <dd>{details.uploaded_bytes != null ? formatBytes(details.uploaded_bytes) : "--"}</dd>
              </div>
              {details.peers ? (
                <div>
                  <dt>Peer</dt>
                  <dd>
                    活跃 {details.peers.live} · 连接中 {details.peers.connecting} · 排队{" "}
                    {details.peers.queued} · 发现 {details.peers.seen}
                  </dd>
                </div>
              ) : null}
            </dl>
            {visibleFiles.length > 0 ? (
              <div className="updateNotesBlock">
                <span>已选择文件（{visibleFiles.length}）</span>
                <div className="torrentFileList" data-testid="torrent-files">
                  {visibleFiles.map((file) => (
                    <TorrentFileProgressRow
                      canOpen={(task.state === "finished"
                          || (file.progress_bytes != null && file.progress_bytes >= file.size))}
                      file={file}
                      key={file.index}
                      onOpen={onOpenFile}
                      speedBps={file.sampled_speed_bps}
                    />
                  ))}
                </div>
              </div>
            ) : null}
            {details.trackers.length > 0 ? (
              <div className="updateNotesBlock">
                <span>Tracker（{details.trackers.length}）</span>
                <div className="torrentFileList" data-testid="torrent-trackers">
                  {details.trackers.map((tracker) => (
                    <div className="torrentFileRow" key={tracker}>
                      <span className="torrentFilePath">{tracker}</span>
                    </div>
                  ))}
                </div>
              </div>
            ) : null}
          </div>
        ) : (
          <p className="updateStatus" data-testid="torrent-details-loading">
            正在读取种子详情…
          </p>
        )}

        <footer className="dialogFooter">
          <button data-testid="torrent-details-close-footer" onClick={onClose}>
            关闭
          </button>
        </footer>
      </section>
    </div>
  );
}

function UpdateDialog({
  dialogState,
  errorText,
  onClose,
  onIgnore,
  onOpenDownloadPage,
  onRetry,
  onStartUpdate,
  report,
}: {
  dialogState: UpdateDialogState;
  errorText: string;
  onClose: () => void;
  onIgnore: () => void;
  onOpenDownloadPage: () => void;
  onRetry: () => void;
  onStartUpdate: () => void;
  report: UpdateCheckReport | null;
}) {
  const currentVersion = report?.current_version ?? "";
  const latestVersion = report?.latest_version ?? "";
  const closeRef = useRef<HTMLButtonElement>(null);
  useEffect(() => {
    const previous = document.activeElement as HTMLElement | null;
    closeRef.current?.focus();
    return () => previous?.focus();
  }, []);

  return (
    <div
      className="modalBackdrop"
      data-testid="update-backdrop"
      onMouseDown={onClose}
    >
      <section
        className="taskDialog updateDialog"
        data-testid="update-dialog"
        role="dialog"
        aria-modal="true"
        aria-label="检查更新"
        onKeyDown={(event) => handleDialogKeys(event, onClose)}
        onMouseDown={(event) => event.stopPropagation()}
      >
        <header className="dialogHeader">
          <div>
            <span className="dialogMark"><Icon name="download" /></span>
            <h2>检查更新</h2>
          </div>
          <div className="dialogTools">
            <button
              aria-label="关闭"
              data-testid="update-header-close"
              ref={closeRef}
              title="关闭"
              onClick={onClose}
            >
              <Icon name="x" />
            </button>
          </div>
        </header>

        {dialogState === "checking" ? (
          <p className="updateStatus" data-testid="update-checking">
            正在检查更新…
          </p>
        ) : null}

        {dialogState === "upToDate" && report ? (
          <div data-testid="update-up-to-date">
            <p className="updateStatus ready">
              当前已是最新版本 v{currentVersion}
            </p>
          </div>
        ) : null}

        {dialogState === "available" && report ? (
          <div data-testid="update-available">
            <p className="updateStatus">
              当前版本为 <strong>v{currentVersion}</strong>，最新版本为{" "}
              <strong>v{latestVersion}</strong>
            </p>
            <div className="updateNotesBlock">
              <span>更新内容</span>
              <pre className="updateNotes" data-testid="update-notes">
                {report.release_notes?.trim() || "暂无更新说明"}
              </pre>
            </div>
          </div>
        ) : null}

        {dialogState === "downloading" ? (
          <p className="updateStatus" data-testid="update-downloading">
            正在下载更新包…完成后将自动启动安装器并退出应用
          </p>
        ) : null}

        {dialogState === "installReady" && report ? (
          <p className="updateStatus ready" data-testid="update-install-ready">
            安装器已启动（{report.download_file_name ?? "更新包"}），应用即将退出以完成更新。
          </p>
        ) : null}

        {dialogState === "error" ? (
          <p className="updateStatus failed" data-testid="update-error">
            {errorText || "检查更新失败，请稍后重试"}
          </p>
        ) : null}

        <footer className="dialogFooter">
          <button data-testid="update-close" onClick={onClose}>
            关闭
          </button>
          {dialogState === "available" ? (
            <button data-testid="update-ignore" onClick={onIgnore}>
              忽略此版本
            </button>
          ) : null}
          {dialogState === "available" ? (
            <button data-testid="update-open-page" onClick={onOpenDownloadPage}>
              打开下载页
            </button>
          ) : null}
          {dialogState === "available" ? (
            <button
              className="primary"
              data-testid="update-install"
              disabled={!report?.download_url}
              title={
                report?.download_url
                  ? "下载最新安装包并启动安装"
                  : "当前平台没有可用的自动更新安装包，请使用“打开下载页”"
              }
              onClick={onStartUpdate}
            >
              在线更新
            </button>
          ) : null}
          {dialogState === "error" ? (
            <button className="primary" data-testid="update-retry" onClick={onRetry}>
              重试
            </button>
          ) : null}
        </footer>
      </section>
    </div>
  );
}

function TorrentSelectionDialog({
  files,
  metadataName,
  onClose,
  onConfirm,
  onSelectAll,
  onToggle,
  selectedIndices,
}: {
  files: TorrentDetailsFile[];
  metadataName: string | null;
  onClose: () => void;
  onConfirm: () => void;
  onSelectAll: (selected: boolean) => void;
  onToggle: (index: number) => void;
  selectedIndices: number[];
}) {
  const allSelected = files.length > 0 && selectedIndices.length === files.length;
  const selectedBytes = files
    .filter((file) => selectedIndices.includes(file.index))
    .reduce((total, file) => total + file.size, 0);

  return (
    <div className="modalBackdrop torrentSelectionBackdrop" data-testid="torrent-selection-backdrop" onMouseDown={onClose}>
      <section
        className="taskDialog torrentSelectionDialog"
        data-testid="torrent-selection-dialog"
        role="dialog"
        aria-modal="true"
        aria-label="确认下载内容"
        onKeyDown={(event) => handleDialogKeys(event, onClose)}
        onMouseDown={(event) => event.stopPropagation()}
      >
        <header className="dialogHeader">
          <div>
            <span className="dialogMark"><Icon name="download" /></span>
            <div>
              <h2>确认下载内容</h2>
              <span className="dialogSubline">{metadataName || "Torrent / Magnet 资源"}</span>
            </div>
          </div>
          <div className="dialogTools">
            <button autoFocus aria-label="关闭" data-testid="torrent-selection-close" onClick={onClose} title="关闭">
              <Icon name="x" />
            </button>
          </div>
        </header>
        <div className="torrentSelectionToolbar">
          <span>选择要下载的文件</span>
          <span>{selectedIndices.length} / {files.length} · {formatBytes(selectedBytes)}</span>
          <button
            type="button"
            onClick={() => onSelectAll(!allSelected)}
          >
            {allSelected ? "全不选" : "全选"}
          </button>
        </div>
        <div className="torrentSelectionList torrentSelectionDialogList" data-testid="torrent-selection-files">
          {files.map((file) => {
            const selected = selectedIndices.includes(file.index);
            const displayName = file.name?.trim() || file.path;
            return (
              <label className={`torrentSelectionRow ${selected ? "selected" : ""}`} key={file.index}>
                <input
                  checked={selected}
                  data-testid={`torrent-selection-file-${file.index}`}
                  onChange={() => onToggle(file.index)}
                  type="checkbox"
                />
                <span className="torrentSelectionFileInfo">
                  <strong title={displayName}>{displayName}</strong>
                  <small title={file.path}>{file.path}</small>
                </span>
                <span className="torrentSelectionFileType">{fileFormatLabel(displayName)}</span>
                <span className="torrentSelectionSize">{formatBytes(file.size)}</span>
              </label>
            );
          })}
        </div>
        <footer className="dialogFooter">
          <button data-testid="torrent-selection-cancel" onClick={onClose}>取消</button>
          <button
            className="primary"
            data-testid="torrent-selection-confirm"
            disabled={selectedIndices.length === 0}
            onClick={onConfirm}
          >
            确认并加入队列
          </button>
        </footer>
      </section>
    </div>
  );
}

function NewTaskDialog({
  deferredImport,
  scheduledAt, onScheduledAtChange,
  hlsAudioLanguage,onHlsAudioLanguageChange,
  error,
  busy,
  expectedSha256,
  fileName,
  credentialRef,
  hlsVariants,
  hlsVariantIndex,
  hlsKeepTs,
  selectedTorrentFileIndices,
  taskSpeedLimit,
  torrentName,
  torrentFiles,
  torrentMetadataError,
  torrentMetadataLoading,
  onClose,
  onCredentialRefChange,
  onCreate,
  onExpectedSha256Change,
  onFileNameChange,
  onHlsKeepTsChange,
  onHlsVariantIndexChange,
  onOutputDirChange,
  onPickOutputDir,
  onPaste,
  onOpenTorrentSelection,
  onSourceChange,
  onTaskSpeedLimitChange,
  onTorrentFileIndicesChange,
  outputDir,
  source,
  support,
  torrentFileIndices,
}: {
  deferredImport: boolean;
  scheduledAt: string;
  onScheduledAtChange: (value: string) => void;
  hlsAudioLanguage:string;
  onHlsAudioLanguageChange:(value:string)=>void;
  error: string;
  busy: boolean;
  expectedSha256: string;
  fileName: string;
  credentialRef: string;
  hlsVariants: HlsVariantInfo[];
  hlsVariantIndex: string;
  hlsKeepTs: boolean;
  selectedTorrentFileIndices: number[];
  taskSpeedLimit: string;
  torrentName: string | null;
  torrentFiles: TorrentDetailsFile[];
  torrentMetadataError: string;
  torrentMetadataLoading: boolean;
  onClose: () => void;
  onCredentialRefChange: (value: string) => void;
  onCreate: () => void;
  onExpectedSha256Change: (value: string) => void;
  onFileNameChange: (value: string) => void;
  onHlsKeepTsChange: (value: boolean) => void;
  onHlsVariantIndexChange: (value: string) => void;
  onOutputDirChange: (value: string) => void;
  onPickOutputDir: () => void;
  onPaste: () => void;
  onOpenTorrentSelection: () => void;
  onSourceChange: (value: string) => void;
  onTaskSpeedLimitChange: (value: string) => void;
  onTorrentFileIndicesChange: (value: string) => void;
  outputDir: string;
  source: string;
  support: SupportStatus | null;
  torrentFileIndices: string;
}) {
  const protocol = support?.protocol ?? fallbackDetect(source);
  const isTorrentLike = protocol === "torrent" || protocol === "magnet";

  return (
    <div className="modalBackdrop" data-testid="new-task-backdrop" onMouseDown={onClose}>
      <section
        className="taskDialog"
        data-testid="new-task-dialog"
        role="dialog"
        aria-modal="true"
        aria-label="新建任务"
        onKeyDown={(event) => handleDialogKeys(event, onClose)}
        onMouseDown={(event) => event.stopPropagation()}
      >
        <header className="dialogHeader">
          <div>
            <span className="dialogMark"><Icon name="plus" /></span>
            <h2>新建任务</h2>
          </div>
          <div className="dialogTools">
            <button aria-label="从剪切板读取" data-testid="new-task-paste" title="从剪切板读取" onClick={onPaste} disabled={busy}>
              <Icon name="clipboard" />
            </button>
            <button aria-label="关闭" data-testid="new-task-close" title="关闭" onClick={onClose} disabled={busy}>
              <Icon name="x" />
            </button>
          </div>
        </header>
        <fieldset className="taskFormFields" disabled={busy}>
        <label className="fieldBlock">
          <span>下载链接</span>
          <textarea
            autoFocus
            disabled={busy}
            data-testid="new-task-source"
            onChange={(event) => onSourceChange(event.target.value)}
            placeholder="粘贴 HTTP、m3u8、torrent、magnet、FTP、SFTP、SMB 等下载源"
            rows={5}
            value={source}
          />
        </label>
        {error ? <p className="formError" role="alert">{error}</p> : null}
        {support ? <SupportPreview status={support} /> : null}
        <label className="fieldBlock">
          <span>另存为文件名</span>
          <input
            data-testid="new-task-file-name"
            onChange={(event) => onFileNameChange(event.target.value)}
            placeholder="留空则按下载资源自动命名"
            value={fileName}
          />
        </label>
        <label className="fieldBlock">
          <span>保存路径</span>
          <div className="pathInputGroup">
            <input
              data-testid="new-task-output-dir"
              aria-label="保存路径"
              onChange={(event) => onOutputDirChange(event.target.value)}
              value={outputDir}
            />
            <button
              aria-label="选择保存目录"
              data-testid="new-task-pick-output-dir"
              onClick={onPickOutputDir}
              title="选择保存目录"
              type="button"
            >
              <Icon name="folder" />
            </button>
          </div>
        </label>
        <label className="fieldBlock"><span>预约开始（可选）</span><input type="datetime-local" value={scheduledAt} onChange={(event) => onScheduledAtChange(event.target.value)} /></label>
        {scheduledAt && <p className="settingNote">应用退出后需重新打开应用，到点任务才会开始。</p>}
        {isTorrentLike ? (
          <div className="fieldBlock torrentSelectionBlock">
            <div className="fieldLabelRow">
              <span>下载内容</span>
              {torrentFiles.length > 0 ? (
                <small>{selectedTorrentFileIndices.length} / {torrentFiles.length}</small>
              ) : null}
            </div>
            {torrentMetadataLoading ? (
              <div className="torrentMetadataState" data-testid="torrent-metadata-loading">正在获取文件列表…</div>
            ) : torrentFiles.length > 0 ? (
              <div className="torrentSelectionSummary" data-testid="new-task-torrent-files">
                <div>
                  <strong>{torrentName || "Torrent 资源"}</strong>
                  <span>已读取 {torrentFiles.length} 个文件，确认后才会加入队列</span>
                </div>
                <button type="button" onClick={onOpenTorrentSelection}>
                  选择文件
                </button>
              </div>
            ) : (
              <>
                <div className="torrentMetadataState warning" data-testid="torrent-metadata-error">
                  {torrentMetadataError || "暂未获取到 metadata，可先创建任务，运行后再查看文件列表。"}
                </div>
                <label className="torrentIndexFallback">
                  <span>文件编号（可选）</span>
                  <input
                    data-testid="new-task-torrent-indices"
                    onChange={(event) => onTorrentFileIndicesChange(event.target.value)}
                    placeholder="如 0,2；留空下载全部文件"
                    value={torrentFileIndices}
                  />
                </label>
              </>
            )}
          </div>
        ) : null}
        {protocol === "m3u8" && hlsVariants.length > 0 ? (
          <label className="fieldBlock">
            <span>清晰度（HLS variant）</span>
            <select
              data-testid="new-task-hls-variant"
              onChange={(event) => onHlsVariantIndexChange(event.target.value)}
              value={hlsVariantIndex}
            >
              <option value="">默认（第一个 variant）</option>
              {hlsVariants.map((variant) => (
                <option key={variant.index} value={String(variant.index)}>
                  #{variant.index}
                  {variant.resolution ? ` · ${variant.resolution}` : ""}
                  {` · ${Math.round(variant.bandwidth / 1000)} kbps`}
                  {variant.codecs ? ` · ${variant.codecs}` : ""}
                </option>
              ))}
            </select>
          </label>
        ) : null}
        {protocol === "m3u8" && <label className="fieldBlock"><span>音轨语言</span><select value={hlsAudioLanguage} onChange={(event)=>onHlsAudioLanguageChange(event.target.value)}><option value="">默认音轨</option>{[...new Set(hlsVariants.flatMap((variant)=>variant.audio_languages??[]))].map((language)=><option key={language} value={language}>{language}</option>)}</select></label>}
        {protocol === "m3u8" ? (
          <label className="fieldBlock inline">
            <input
              checked={hlsKeepTs}
              data-testid="new-task-hls-keep-ts"
              onChange={(event) => onHlsKeepTsChange(event.target.checked)}
              type="checkbox"
            />
            <span>保留 TS 原始流（不转封装为 MP4）</span>
          </label>
        ) : null}
        <details className="advancedOptions" data-testid="new-task-advanced">
          <summary>更多选项</summary>
        <label className="fieldBlock">
          <span>SHA-256 校验</span>
          <input
            data-testid="new-task-sha256"
            onChange={(event) => onExpectedSha256Change(event.target.value)}
            placeholder="可选，64 位十六进制"
            value={expectedSha256}
          />
        </label>
        <label className="fieldBlock">
          <span>凭据引用（可选）</span>
          <input
            data-testid="new-task-credential-ref"
            onChange={(event) => onCredentialRefChange(event.target.value)}
            placeholder="使用设置页或 CLI 保存的系统凭据引用"
            value={credentialRef}
          />
          <small>只保存引用名，用户名和密码不会写入队列文件。</small>
        </label>
        <label className="fieldBlock">
          <span>任务限速（MiB/s，留空跟随全局设置）</span>
          <input
            data-testid="new-task-speed-limit"
            inputMode="decimal"
            onChange={(event) => onTaskSpeedLimitChange(event.target.value)}
            placeholder="例如 2.5"
            value={taskSpeedLimit}
          />
        </label>
        </details>
        </fieldset>
        <footer className="dialogFooter">
          <button data-testid="new-task-cancel" disabled={busy} onClick={onClose}>{deferredImport ? "稍后处理" : "取消"}</button>
          <button className="primary" data-testid="new-task-create" disabled={busy || (isTorrentLike && torrentMetadataLoading)} onClick={onCreate}>
            {busy ? "正在创建…" : "创建任务"}
          </button>
        </footer>
      </section>
    </div>
  );
}

function SupportPreview({ status }: { status: SupportStatus }) {
  const detail = status.missing_command
    ? `缺少 ${status.missing_command}`
    : status.note || backendLabel(status.backend);

  return (
    <div className={`supportPreview ${status.executable ? "ready" : "blocked"}`}>
      <span>{protocolLabel(status.protocol)}</span>
      <span>{backendLabel(status.backend)}</span>
      <strong>{status.executable ? "可下载" : "不可执行"}</strong>
      <em>{detail}</em>
    </div>
  );
}

// 作者: long。弹框键盘操作停留在当前层，Escape 只关闭当前弹层，避免焦点进入背景任务。
function handleDialogKeys(event: React.KeyboardEvent<HTMLElement>, onClose: () => void) {
  if (event.key === "Escape") {
    event.preventDefault();
    event.stopPropagation();
    onClose();
  }
  if (event.key !== "Tab") return;
  const items = Array.from(event.currentTarget.querySelectorAll<HTMLElement>(
    'button:not(:disabled), input:not(:disabled), textarea:not(:disabled), select:not(:disabled), summary, [tabindex="0"]',
  )).filter((item) => item.getClientRects().length > 0);
  const first = items[0], last = items[items.length - 1];
  if (event.shiftKey && document.activeElement === first) {
    event.preventDefault(); last?.focus();
  } else if (!event.shiftKey && document.activeElement === last) {
    event.preventDefault(); first?.focus();
  }
}

function TaskMenu({
  onClose,
  onCopyLink,
  onCopyPath,
  onDetails,
  onOpen,
  onProperties,
  onReveal,
  onRedownload,
  onRemove,
  onShare,
  task,
}: {
  onClose: () => void;
  onCopyLink: () => void;
  onCopyPath: () => void;
  onDetails: () => void;
  onOpen: () => void;
  onProperties: () => void;
  onReveal: () => void;
  onRedownload: () => void;
  onRemove: () => void;
  onShare: () => void;
  task: DownloadTask;
}) {
  const menu = useRef<HTMLElement>(null);
  const readPosition = useCallback(() => {
    const row = Array.from(document.querySelectorAll<HTMLElement>('[data-task-id]'))
      .find((item) => item.dataset.taskId === task.id);
    const box = row?.getBoundingClientRect();
    return box ? { top: Math.max(12, Math.min(box.bottom, window.innerHeight - 520)),
      left: Math.max(12, Math.min(box.right - 330, window.innerWidth - 342)) } : null;
  }, [task.id]);
  const [position, setPosition] = useState(readPosition);
  useEffect(() => {
    const update = () => setPosition(readPosition());
    window.addEventListener('resize', update);
    return () => window.removeEventListener('resize', update);
  }, [readPosition]);
  useEffect(() => {
    const previous = document.activeElement as HTMLElement | null;
    menu.current?.querySelector('button')?.focus();
    return () => {
      if (previous?.isConnected) previous.focus();
      else Array.from(document.querySelectorAll<HTMLElement>('[data-task-id]'))
        .find((row) => row.dataset.taskId === task.id)?.querySelector('button')?.focus();
    };
  }, [task.id]);
  return (
    <div className="menuBackdrop" onMouseDown={onClose}>
      <section ref={menu} className="taskMenu" role="dialog" aria-modal="true" aria-label="任务操作"
        style={position ? {position: "fixed", ...position} : undefined}
        onKeyDown={(event) => handleDialogKeys(event, onClose)} onMouseDown={(event) => event.stopPropagation()}>
        <header>
          <strong>{taskTitle(task)}</strong>
          <button aria-label="关闭" onClick={onClose}><Icon name="x" /></button>
        </header>
        <button onClick={onCopyLink}><Icon name="link" />复制下载链接</button>
        <button onClick={onCopyPath}><Icon name="copy" />复制文件路径</button>
        <button onClick={onOpen}><Icon name="external-link" />打开</button>
        <button onClick={onReveal}><Icon name="folder" />在文件夹中显示</button>
        <button onClick={onShare}><Icon name="share" />分享</button>
        {task.protocol === "torrent" || task.protocol === "magnet" ? (
          <button onClick={onDetails} data-testid="task-details-button">
            <Icon name="download" />详情
          </button>
        ) : null}
        <button onClick={onProperties}><Icon name="info" />属性</button>
        <button onClick={onRedownload}><Icon name="refresh" />重新下载</button>
        <button className="danger" onClick={onRemove}>
          <Icon name="trash" />删除
        </button>
      </section>
    </div>
  );
}

function PropertyDialog({
  onClose,
  task,
  onStorage,
  onEdit,
}: {
  onClose: () => void;
  task: DownloadTask;
  onStorage: () => void;
  onEdit: () => void;
}) {
  return (
    <div className="modalBackdrop" onMouseDown={onClose}>
      <section className="propertyDialog" onMouseDown={(event) => event.stopPropagation()}>
        <header className="dialogHeader">
          <h2>任务属性</h2>
          <button aria-label="关闭" title="关闭" onClick={onClose}>
            <Icon name="x" />
          </button>
        </header>
        <dl>
          <dt>文件名</dt>
          <dd><button className="actionButton" onClick={onStorage}>文件与缓存</button>{(task.state === "queued" || task.state === "paused" || task.state === "failed") && <button className="actionButton" onClick={onEdit}>编辑与预约</button>}</dd>
          <dd>{taskTitle(task)}</dd>
          <dt>下载链接</dt>
          <dd>{displayTaskSource(task)}</dd>
          <dt>保存路径</dt>
          <dd>{task.output_dir}</dd>
          <dt>协议</dt>
          <dd>{protocolLabel(task.protocol)}</dd>
          <dt>状态</dt>
          <dd>{stateLabel(task.state)}</dd>
          {task.scheduled_at_ms && <><dt>预约开始</dt><dd>{new Date(task.scheduled_at_ms).toLocaleString()}</dd></>}
          {task.state === "handed-off" ? (
            <>
              <dt>移交方式</dt>
              <dd>
                {task.handoff_backend ? backendLabel(task.handoff_backend) : "外部客户端"}
              </dd>
              <dt>移交时间</dt>
              <dd>
                {task.handed_off_at_ms
                  ? new Date(task.handed_off_at_ms).toLocaleString()
                  : "--"}
              </dd>
            </>
          ) : null}
          <dt>大小</dt>
          <dd>
            {formatBytes(task.downloaded_bytes)} / {formatBytes(task.total_bytes)}
          </dd>
          {task.expected_sha256 ? (
            <>
              <dt>SHA-256</dt>
              <dd>{task.expected_sha256}</dd>
            </>
          ) : null}
          {task.credential_ref ? (
            <>
              <dt>凭据引用</dt>
              <dd>{task.credential_ref}</dd>
            </>
          ) : null}
          {task.torrent_file_indices?.length ? (
            <>
              <dt>Torrent 文件编号</dt>
              <dd>{task.torrent_file_indices.join(", ")}</dd>
            </>
          ) : null}
        </dl>
      </section>
    </div>
  );
}

function SettingsPage({
  persistenceError,
  onSave,
  doctorReport,
  onBack,
  onChange,
  onPickKnownHosts,
  onPickJumpKnownHosts,
  onPickOutputDir,
  onRefreshDoctor,
  settings,
}: {
  persistenceError: string | null;
  onSave: (settings: Settings) => string | null;
  doctorReport: DoctorReport | null;
  onBack: () => void;
  onChange: (patch: Partial<Settings>) => void;
  onPickKnownHosts: () => void;
  onPickJumpKnownHosts: () => void;
  onPickOutputDir: () => void;
  onRefreshDoctor: () => Promise<boolean>;
  settings: Settings;
}) {
  const [section, setSection] = useState<SettingsSection>("general");
  const speedLimitInputRef = useRef<HTMLInputElement>(null);
  const [notice, setNotice] = useState("设置变更会自动保存到本机");
  const [credentialReference, setCredentialReference] = useState("");
  const [credentialUsername, setCredentialUsername] = useState("");
  const [credentialPassword, setCredentialPassword] = useState("");
  const backends =
    doctorReport?.backends ?? [
      {
        backend: "built-in" as Backend,
        available: true,
        note: "已编译进 FluxDown core",
      },
    ];
  const protocols =
    doctorReport?.protocols ??
    Array.from(supportedNow).map((protocol) => ({
      protocol,
      backend: protocol === "ed2k" ? "system-handoff" : ("built-in" as Backend),
      executable: true,
      note: "当前版本支持清单",
    }));
  const activeSection =
    settingsSections.find((item) => item.id === section) ?? settingsSections[0];
  const availableBackendCount = backends.filter((backend) => backend.available).length;
  const healthScore = backends.length
    ? Math.round((availableBackendCount / backends.length) * 100)
    : 100;

  function updateSetting(patch: Partial<Settings>, label: string) {
    // 作者: long
    // 设置页变更会影响新建任务和队列运行参数，统一走外层状态更新，再由根组件持久化到本机存储。
    onChange(patch);
    setNotice(`${label} 已修改`);
  }

  async function saveCredential() {
    const reference = credentialReference.trim();
    const username = credentialUsername.trim();
    if (!reference || !username) {
      setNotice("凭据引用和用户名不能为空");
      return;
    }
    try {
      await invoke("set_download_credential", {
        reference,
        username,
        password: credentialPassword,
      });
      setCredentialPassword("");
      setNotice(`凭据引用“${reference}”已保存到系统凭据库`);
    } catch (error) {
      setNotice(safeErrorText(error));
    }
  }

  async function deleteCredential() {
    const reference = credentialReference.trim();
    if (!reference) {
      setNotice("请输入要删除的凭据引用");
      return;
    }
    try {
      await invoke("delete_download_credential", { reference });
      setCredentialPassword("");
      setNotice(`凭据引用“${reference}”已从系统凭据库删除`);
    } catch (error) {
      setNotice(safeErrorText(error));
    }
  }

  function saveCurrentSettings() {
    // 作者: long
    // 限速输入采用失焦提交以允许小数；保存按钮可能与 blur 同一事件循环触发，
    // 这里直接读取输入框并合并待保存配置，避免界面显示的新值丢在旧状态之后。
    let nextSettings = settings;
    const input = speedLimitInputRef.current;
    if (input) {
      const parsed = parseDecimalSetting(input.value, 0, 10000);
      if (parsed !== null) {
        nextSettings = { ...settings, speedLimitMbps: parsed };
        if (parsed !== settings.speedLimitMbps) {
          onChange({ speedLimitMbps: parsed });
        }
      }
    }
    const error = onSave(nextSettings);
    setNotice(error ?? "设置已保存到本机");
  }

  function commitSpeedLimit() {
    const input = speedLimitInputRef.current;
    if (!input) return;
    const parsed = parseDecimalSetting(input.value, 0, 10000);
    if (parsed === null) {
      input.value = settings.speedLimitMbps > 0 ? String(settings.speedLimitMbps) : "";
      return;
    }
    input.value = parsed > 0 ? String(parsed) : "";
    updateSetting({ speedLimitMbps: parsed }, "最大下载网速");
  }

  async function runDoctorCheck() {
    const refreshed = await onRefreshDoctor();
    setNotice(refreshed ? "后端自检已更新" : "Web 预览模式无法调用桌面后端自检");
  }

  return (
    <main className="settingsShell" data-testid="settings-page">
      <aside className="settingsSidebar">
        <div className="brand settingsBrand">
          <span className="brandMark" aria-label="FluxDown">
            <img alt="" src={appMark} />
          </span>
          <div>
            <strong>FluxDown</strong>
            <span>偏好设置</span>
          </div>
        </div>

        <nav className="primaryNav" aria-label="主导航"><button className="primaryNavItem" onClick={onBack}><Icon name="download" />任务</button><button className="primaryNavItem active" aria-current="page"><Icon name="settings" />设置</button></nav>

        <nav className="settingsNav" aria-label="设置分类">
          {settingsSections.map((item) => (
            <button
              className={`settingsNavButton ${section === item.id ? "active" : ""}`}
              data-section={item.id}
              data-testid="settings-nav-button"
              key={item.id}
              onClick={() => setSection(item.id)}
            >
              <Icon name={item.icon} />
              <span>
                <strong>{item.title}</strong>
                <span>{item.subtitle}</span>
              </span>
            </button>
          ))}
        </nav>

        <div className="settingsSidebarFoot">
          <strong>当前配置健康度 {healthScore}%</strong>
          <span data-settings-notice="sidebar">
            {availableBackendCount} / {backends.length} 个后端可用，修改后实时生效并自动保存。
          </span>
        </div>
      </aside>

      <section className="settingsDetail">
        <header className="settingsDetailHead">
          <div>
            <h2>{activeSection.title}</h2>
            <p>{activeSection.subtitle}</p>
          </div>
          <div className="settingsDetailActions">
            <button
              aria-label="返回任务"
              className="iconButton"
              data-testid="settings-detail-back-button"
              onClick={onBack}
              title="返回任务"
            >
              <Icon name="arrow-left" />
            </button>
            <button
              className="actionButton"
              data-action="check-backend"
              data-testid="settings-check-backend-button"
              onClick={runDoctorCheck}
            >
              <Icon name="refresh" />
              检查后端
            </button>
            <button
              aria-label="保存设置"
              className="iconButton primary"
              data-action="save-settings"
              data-testid="settings-save-button"
              onClick={saveCurrentSettings}
              title="保存设置"
            >
              <Icon name="check" />
            </button>
          </div>
        </header>
        <div className="settingsNotice" data-settings-notice="detail">
          {persistenceError ?? notice}
        </div>

        <div className="settingsLayout">
          {section === "general" ? (
            <section className="settingsBlock">
              <header>
                <div>
                  <h3>基础设置</h3>
                  <span>定义新任务的默认行为和桌面端刷新节奏。</span>
                </div>
                <div className="settingsBadge">推荐</div>
              </header>
              <SettingRow
                dataSetting="outputDir"
                title="默认保存位置"
                subtitle="新建任务会优先写入此目录，也会用于打开目录动作。"
              >
                <div className="pathInputGroup settingsPathInput">
                  <input
                    data-setting-input="outputDir"
                    data-testid="setting-output-dir"
                    onChange={(event) =>
                      updateSetting({ outputDir: event.target.value }, "默认保存位置")
                    }
                    value={settings.outputDir}
                  />
                  <button
                    aria-label="选择默认保存目录"
                    data-testid="setting-pick-output-dir"
                    onClick={onPickOutputDir}
                    title="选择默认保存目录"
                    type="button"
                  >
                    <Icon name="folder" />
                  </button>
                </div>
              </SettingRow>
              <SettingRow
                dataSetting="autoStart"
                title="创建后自动开始"
                subtitle="任务入队后按并发设置自动启动。"
              >
                <button
                  aria-pressed={settings.autoStart}
                  className={`toggle ${settings.autoStart ? "on" : ""}`}
                  data-setting-input="autoStart"
                  data-testid="setting-auto-start"
                  onClick={() =>
                    updateSetting({ autoStart: !settings.autoStart }, "创建后自动开始")
                  }
                >
                  <span />
                </button>
              </SettingRow>
              <SettingRow
                dataSetting="notifyOnFinish"
                title="完成系统通知"
                subtitle="任务完成或失败时弹出系统通知，驻留托盘时也能感知。"
              >
                <button
                  aria-pressed={settings.notifyOnFinish}
                  className={`toggle ${settings.notifyOnFinish ? "on" : ""}`}
                  data-setting-input="notifyOnFinish"
                  data-testid="setting-notify-on-finish"
                  onClick={() =>
                    updateSetting(
                      { notifyOnFinish: !settings.notifyOnFinish },
                      "完成系统通知",
                    )
                  }
                >
                  <span />
                </button>
              </SettingRow>
              <SettingRow
                dataSetting="clipboardMonitor"
                title="剪贴板监听"
                subtitle="检测到复制的下载链接时提示创建任务。"
              >
                <button
                  aria-pressed={settings.clipboardMonitor}
                  className={`toggle ${settings.clipboardMonitor ? "on" : ""}`}
                  data-setting-input="clipboardMonitor"
                  data-testid="setting-clipboard-monitor"
                  onClick={() =>
                    updateSetting(
                      { clipboardMonitor: !settings.clipboardMonitor },
                      "剪贴板监听",
                    )
                  }
                >
                  <span />
                </button>
              </SettingRow>
              <SettingRow
                dataSetting="refreshIntervalMs"
                title="列表刷新间隔"
                subtitle="下载中任务的状态刷新频率，单位毫秒。"
              >
                <input
                  data-setting-input="refreshIntervalMs"
                  data-testid="setting-refresh-interval"
                  max={5000}
                  min={300}
                  onChange={(event) =>
                    updateSetting(
                      {
                        refreshIntervalMs: clampNumber(
                          event.target.value,
                          300,
                          5000,
                          defaultSettings.refreshIntervalMs,
                        ),
                      },
                      "列表刷新间隔",
                    )
                  }
                  step={100}
                  type="number"
                  value={settings.refreshIntervalMs ?? defaultSettings.refreshIntervalMs}
                />
              </SettingRow>
            </section>
          ) : null}

          {section === "download" ? (
            <section className="settingsBlock">
              <header>
                <div>
                  <h3>下载策略</h3>
                  <span>控制全局队列、单任务线程和失败重试。</span>
                </div>
                <div className="settingsBadge">队列</div>
              </header>
              <SettingRow
                dataSetting="concurrency"
                title="同时运行任务数"
                subtitle="限制全局并发，避免挤占桌面网络。"
              >
                <input
                  data-setting-input="concurrency"
                  data-testid="setting-concurrency"
                  max={30}
                  min={1}
                  onChange={(event) =>
                    updateSetting(
                      {
                        concurrency: clampNumber(
                          event.target.value,
                          1,
                          30,
                          defaultSettings.concurrency,
                        ),
                      },
                      "同时运行任务数",
                    )
                  }
                  type="number"
                  value={settings.concurrency ?? defaultSettings.concurrency}
                />
              </SettingRow>
              <SettingRow
                dataSetting="threadCount"
                title="单任务线程数"
                subtitle="HTTP、FTP 等分段下载协议使用。"
              >
                <input
                  data-setting-input="threadCount"
                  data-testid="setting-thread-count"
                  max={32}
                  min={1}
                  onChange={(event) =>
                    updateSetting(
                      {
                        threadCount: clampNumber(
                          event.target.value,
                          1,
                          32,
                          defaultSettings.threadCount,
                        ),
                      },
                      "单任务线程数",
                    )
                  }
                  type="number"
                  value={settings.threadCount ?? defaultSettings.threadCount}
                />
              </SettingRow>
              <SettingRow
                dataSetting="retryAttempts"
                title="自动重试数"
                subtitle="任务失败后的重试次数，0-10。"
              >
                <input
                  data-setting-input="retryAttempts"
                  data-testid="setting-retry-attempts"
                  max={10}
                  min={0}
                  onChange={(event) =>
                    updateSetting(
                      {
                        retryAttempts: clampNumber(
                          event.target.value,
                          0,
                          10,
                          defaultSettings.retryAttempts,
                        ),
                      },
                      "自动重试数",
                    )
                  }
                  type="number"
                  value={settings.retryAttempts ?? defaultSettings.retryAttempts}
                />
              </SettingRow>
              <SettingRow
                dataSetting="speedLimitMbps"
                title="最大下载网速"
                subtitle="所有任务合计上限，单位 MiB/s；留空不限速。单任务上限同时生效。"
              >
                <input
                  data-setting-input="speedLimitMbps"
                  data-testid="setting-speed-limit"
                  defaultValue={
                    settings.speedLimitMbps > 0 ? String(settings.speedLimitMbps) : ""
                  }
                  inputMode="decimal"
                  // 作者: long
                  // 只重建限速输入即可同步外部配置，保留设置页当前分类和其他交互状态。
                  key={settings.speedLimitMbps}
                  onBlur={commitSpeedLimit}
                  onKeyDown={(event) => {
                    if (event.key === "Enter") commitSpeedLimit();
                  }}
                  placeholder="不限速"
                  ref={speedLimitInputRef}
                  type="text"
                />
              </SettingRow>
            </section>
          ) : null}

          {section === "protocol" ? (
            <section className="settingsBlock" data-testid="settings-section-protocol">
              <header>
                <div>
                  <h3>协议能力</h3>
                  <span>展示本机下载后端和协议执行状态。</span>
                </div>
                <div className="settingsBadge">{availableBackendCount} 可用</div>
              </header>
              <div className="backendList" data-testid="settings-protocol-backends">
                {backends.map((backend, index) => (
                  <div
                    className="backendItem"
                    data-protocol-backend={backend.backend}
                    key={`${backend.backend}-${index}`}
                  >
                    <span>{backendLabel(backend.backend)}</span>
                    <strong>
                      {backend.available
                        ? "可用"
                        : backend.command
                          ? `缺少 ${backend.command}`
                          : "不可用"}
                    </strong>
                  </div>
                ))}
              </div>
              {protocols.length ? (
                <div className="protocolGrid" data-testid="settings-protocol-grid">
                  {protocols.map((item) => (
                    <span
                      className={item.executable ? "ready" : "blocked"}
                      data-protocol-chip={item.protocol}
                      data-protocol-executable={item.executable ? "true" : "false"}
                      key={item.protocol}
                    >
                      {protocolLabel(item.protocol)}
                    </span>
                  ))}
                </div>
              ) : null}
            </section>
          ) : null}

          {section === "storage" ? (
            <section className="settingsBlock">
              <header>
                <div>
                  <h3>存储与完成</h3>
                  <span>对齐当前下载核心已经支持的命名、校验和完成动作。</span>
                </div>
                <div className="settingsBadge">文件</div>
              </header>
              <SettingRow
                dataSetting="fileNaming"
                readOnly
                title="文件命名策略"
                subtitle="新建任务可手动填写文件名，留空时按链接自动推断。"
              >
                <span className="settingValue">自动推断 / 手动覆盖</span>
              </SettingRow>
              <SettingRow
                dataSetting="sha256"
                readOnly
                title="SHA-256 校验"
                subtitle="任务提供摘要时，下载完成后由后端校验文件完整性。"
              >
                <span className="settingValue">按任务启用</span>
              </SettingRow>
              <SettingRow
                dataSetting="torrentFileSelection"
                readOnly
                title="Torrent 文件选择"
                subtitle="磁力和种子任务可填写文件编号，只下载指定文件。"
              >
                <span className="settingValue">新建任务中配置</span>
              </SettingRow>
              <SettingRow
                dataSetting="openWhenFinished"
                readOnly
                title="完成后打开"
                subtitle="任务菜单支持打开文件和在文件夹中显示。"
              >
                <span className="settingValue">任务菜单</span>
              </SettingRow>
            </section>
          ) : null}

          {section === "security" ? (
            <section className="settingsBlock">
              <header>
                <div>
                  <h3>安全与隐私</h3>
                  <span>下载链接、错误提示和外部命令展示保持安全边界。</span>
                </div>
                <div className="settingsBadge">默认开启</div>
              </header>
              <SettingRow
                dataSetting="redactUrl"
                readOnly
                title="敏感链接脱敏"
                subtitle="界面展示 URL 时隐藏用户名、密码和嵌套凭据。"
              >
                <button aria-pressed="true" className="toggle on locked" disabled>
                  <span />
                </button>
              </SettingRow>
              <SettingRow
                dataSetting="redactError"
                readOnly
                title="错误提示脱敏"
                subtitle="下载失败信息会过滤链接中的敏感认证信息。"
              >
                <button aria-pressed="true" className="toggle on locked" disabled>
                  <span />
                </button>
              </SettingRow>
              <SettingRow
                dataSetting="externalBackendNotice"
                readOnly
                title="外部后端提示"
                subtitle="缺少命令时只展示命令名和后端状态，不暴露本地敏感路径。"
              >
                <span className="settingValue">按后端自检展示</span>
              </SettingRow>
              <div className="credentialEditor" data-testid="settings-credential-editor">
                <div className="fieldLabelRow">
                  <strong>系统凭据库</strong>
                  <small>密码只写入 macOS 钥匙串、Windows Credential Manager 或 Linux Secret Service。</small>
                </div>
                <div className="credentialEditorGrid">
                  <input
                    data-testid="settings-credential-reference"
                    onChange={(event) => setCredentialReference(event.target.value)}
                    placeholder="凭据引用，如 office-sftp"
                    value={credentialReference}
                  />
                  <input
                    data-testid="settings-credential-username"
                    onChange={(event) => setCredentialUsername(event.target.value)}
                    placeholder="用户名"
                    value={credentialUsername}
                  />
                  <input
                    autoComplete="new-password"
                    data-testid="settings-credential-password"
                    onChange={(event) => setCredentialPassword(event.target.value)}
                    placeholder="密码（不会保存到设置）"
                    type="password"
                    value={credentialPassword}
                  />
                </div>
                <div className="credentialEditorActions">
                  <button data-testid="settings-credential-save" onClick={saveCredential}>
                    保存凭据
                  </button>
                  <button data-testid="settings-credential-delete" onClick={deleteCredential}>
                    删除引用
                  </button>
                </div>
                <small>新建任务中填写同一个引用名即可使用；队列文件不会写入用户名和密码。</small>
              </div>
              <SettingRow
                dataSetting="sftpKnownHosts"
                title="SFTP 主机密钥"
                subtitle="仅填写时校验服务端身份；留空保持兼容模式。"
              >
                <div className="pathInputGroup settingsPathInput">
                  <input
                    data-setting-input="sftpKnownHosts"
                    data-testid="setting-sftp-known-hosts"
                    onChange={(event) =>
                      updateSetting({ sftpKnownHosts: event.target.value }, "SFTP 主机密钥")
                    }
                    placeholder="选择 known_hosts 文件"
                    value={settings.sftpKnownHosts}
                  />
                  <button
                    aria-label="选择 SFTP known_hosts 文件"
                    data-testid="setting-pick-sftp-known-hosts"
                    onClick={onPickKnownHosts}
                    title="选择 SFTP known_hosts 文件"
                    type="button"
                  >
                    <Icon name="folder" />
                  </button>
                </div>
              </SettingRow>
              <small className="settingsSecurityHint">
                运行队列和单任务下载会使用此文件匹配 SFTP 主机密钥；文件路径不会写入任务记录。
              </small>
              <SettingRow
                dataSetting="sftpJump"
                title="SFTP 跳板地址"
                subtitle="可选单跳转发；留空不启用，省略密码时使用当前 SSH agent。"
              >
                <input
                  data-setting-input="sftpJump"
                  data-testid="setting-sftp-jump"
                  onChange={(event) =>
                    updateSetting({ sftpJump: event.target.value }, "SFTP 跳板地址")
                  }
                  placeholder="sftp://user@bastion.example.com:22/"
                  value={settings.sftpJump}
                />
              </SettingRow>
              <SettingRow
                dataSetting="sftpJumpKnownHosts"
                title="SFTP 跳板 known_hosts"
                subtitle="填写后会单独校验跳板主机身份，不复用目标主机文件。"
              >
                <div className="pathInputGroup settingsPathInput">
                  <input
                    data-setting-input="sftpJumpKnownHosts"
                    data-testid="setting-sftp-jump-known-hosts"
                    onChange={(event) =>
                      updateSetting(
                        { sftpJumpKnownHosts: event.target.value },
                        "SFTP 跳板 known_hosts",
                      )
                    }
                    placeholder="选择跳板 known_hosts 文件"
                    value={settings.sftpJumpKnownHosts}
                  />
                  <button
                    aria-label="选择 SFTP 跳板 known_hosts 文件"
                    data-testid="setting-pick-sftp-jump-known-hosts"
                    onClick={onPickJumpKnownHosts}
                    title="选择 SFTP 跳板 known_hosts 文件"
                    type="button"
                  >
                    <Icon name="folder" />
                  </button>
                </div>
              </SettingRow>
              <small className="settingsSecurityHint">
                跳板和目标主机会分别校验 known_hosts；跳板配置仅本次运行透传，不写入任务 JSON。
              </small>
            </section>
          ) : null}

          {section === "diagnostics" ? (
            <section className="settingsBlock" data-testid="settings-section-diagnostics">
              <header>
                <div>
                  <h3>高级诊断</h3>
                  <span>集中查看本机后端可用性和当前配置健康度。</span>
                </div>
                <div className="settingsBadge">{healthScore}%</div>
              </header>
              <div
                className="healthPanel"
                data-health-score={healthScore}
                data-testid="settings-health-panel"
              >
                <div className="healthScore">{healthScore}</div>
                <div>
                  <strong>能力完整度</strong>
                  <p>
                    {availableBackendCount} / {backends.length} 个后端可用。Web
                    预览模式无法调用 Tauri 后端，桌面客户端中会读取真实自检结果。
                  </p>
                </div>
              </div>
              <div className="backendList" data-testid="settings-diagnostics-backends">
                {backends.map((backend, index) => (
                  <div
                    className={`backendItem ${backend.available ? "" : "warn"}`}
                    data-diagnostics-backend={backend.backend}
                    key={`${backend.backend}-${index}`}
                  >
                    <span>{backendLabel(backend.backend)}</span>
                    <strong>{backend.available ? "可用" : backend.note}</strong>
                  </div>
                ))}
              </div>
            </section>
          ) : null}
        </div>
      </section>
    </main>
  );
}

function SettingRow({
  children,
  dataSetting,
  readOnly = false,
  subtitle,
  title,
}: {
  children: ReactNode;
  dataSetting: string;
  readOnly?: boolean;
  subtitle: string;
  title: string;
}) {
  return (
    <div
      className={`settingRow ${readOnly ? "readOnly" : ""}`}
      data-setting-row={dataSetting}
      data-setting-type={readOnly ? "readonly" : "editable"}
    >
      <div>
        <strong>{title}</strong>
        <span>{subtitle}</span>
      </div>
      <div className="settingControl">{children}</div>
    </div>
  );
}

export default App;
