use crate::{Backend, Protocol, SupportStatus, detect_protocol, support_status};
use percent_encoding::percent_decode_str;
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::path::PathBuf;
use url::Url;
use uuid::Uuid;

/// Torrent 元数据中的一个可下载文件。
///
/// 该结构只保存稳定的文件描述，不混入运行时进度；运行时进度仍由
/// `TorrentDetailsFile` 提供。这样任务重启后仍可直接展示用户确认过的文件树。
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TorrentFileMetadata {
    pub index: usize,
    pub path: String,
    pub name: String,
    pub size: u64,
    #[serde(default)]
    pub is_streamable: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DownloadRequest {
    pub source: String,
    /// 作者: long。链接替换后仍使用原任务的文件归属摘要，不把旧链接或凭据额外存入队列。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_owner: Option<String>,
    /// 作者: long。一次性开始时刻以 UTC 毫秒保存，设备时区变化不会更改预约的绝对时间。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scheduled_at_ms: Option<u64>,
    pub output_dir: PathBuf,
    pub file_name: Option<String>,
    /// 系统凭据库中的引用名；队列只保存引用，不保存用户名或密码。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub credential_ref: Option<String>,
    #[serde(default)]
    pub expected_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub torrent_file_indices: Vec<usize>,
    /// Torrent metadata 目录名；普通下载任务为空。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub torrent_name: Option<String>,
    /// 用户确认时看到的完整 Torrent 文件列表；旧任务缺失时按空列表处理。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub torrent_files: Vec<TorrentFileMetadata>,
    /// 每任务限速（MiB/s）；字段名保留 mbps 以兼容既有队列，None 表示跟随队列/全局策略。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speed_limit_mbps: Option<f64>,
    /// HLS master playlist 的清晰度 variant 下标；None 表示取第一个 variant。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hls_variant_index: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hls_audio_language: Option<String>,
    /// HLS 保留 TS 原始流（跳过 ffmpeg 转封装）；None/Some(false) 表示按默认转封装。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hls_keep_transport_stream: Option<bool>,
    /// 队列任务 id，透传给下载引擎用于运行时状态关联（如 torrent 会话注册表）。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task_id: Option<String>,
}

impl DownloadRequest {
    pub fn new(source: impl Into<String>, output_dir: impl Into<PathBuf>) -> Self {
        Self {
            source: source.into(),
            output_owner: None,
            scheduled_at_ms: None,
            output_dir: output_dir.into(),
            file_name: None,
            credential_ref: None,
            expected_sha256: None,
            torrent_file_indices: Vec::new(),
            torrent_name: None,
            torrent_files: Vec::new(),
            speed_limit_mbps: None,
            hls_variant_index: None,
            hls_audio_language: None,
            hls_keep_transport_stream: None,
            task_id: None,
        }
    }

    pub fn protocol(&self) -> Protocol {
        detect_protocol(&self.source)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum DownloadState {
    Queued,
    Running,
    Finished,
    Failed,
    Paused,
    /// 外部客户端已经接收链接；FluxDown 不掌控外部进程的下载生命周期。
    HandedOff,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DownloadTask {
    pub id: String,
    #[serde(default)]
    pub queue_priority: i8,
    #[serde(default)]
    pub queue_order: i64,
    pub source: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_owner: Option<String>,
    /// 作者: long。一次性开始时刻保存为 UTC 毫秒；手动暂停仍优先，不自动恢复暂停任务。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scheduled_at_ms: Option<u64>,
    pub protocol: Protocol,
    pub support: SupportStatus,
    pub state: DownloadState,
    pub output_dir: PathBuf,
    pub file_name: Option<String>,
    /// 作者: long。核心确认的实际产物相对路径，打开与分享不按 basename 搜索其他任务。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub completed_output_path: Option<PathBuf>,
    /// 系统凭据库中的引用名；展示任务时可以保留引用，但绝不展开凭据内容。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub credential_ref: Option<String>,
    #[serde(default)]
    pub expected_sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub torrent_file_indices: Vec<usize>,
    /// Torrent metadata 目录名；缺失于旧队列时由 metadata 或文件名回退。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub torrent_name: Option<String>,
    /// 用户确认时看到的完整 Torrent 文件列表。
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub torrent_files: Vec<TorrentFileMetadata>,
    pub total_bytes: Option<u64>,
    pub downloaded_bytes: u64,
    #[serde(default)]
    pub current_speed_bytes_per_second: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speed_limit_mbps: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hls_variant_index: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hls_audio_language: Option<String>,
    #[serde(default)]
    pub hls_keep_transport_stream: bool,
    /// 作者: long。移动平台封装/最终哈希尚未完成，重启后继续收尾，不能重新下载或提前显示完成。
    #[serde(default)]
    pub hls_pending_finalize: bool,
    /// 作者: long。重下排队时保留清理意图，真正取得执行锁和并发槽位后才删除旧产物。
    #[serde(default)]
    pub restart_pending: bool,
    pub error: Option<String>,
    pub created_at_ms: u128,
    pub updated_at_ms: u128,
    /// 作者: long。本轮等待单独计时，暂停、失败和下载耗时不能累积为队列优先级。
    #[serde(default)]
    pub queued_at_ms: Option<u128>,
    /// 作者: long。单调版本用于跨运行时比较并发修改，墙钟时间不能充当唯一状态版本。
    #[serde(default)]
    pub revision: u64,
    #[serde(default)]
    pub started_at_ms: Option<u128>,
    #[serde(default)]
    pub finished_at_ms: Option<u128>,
    /// 外部移交使用的后端，仅在 `HandedOff` 状态下存在。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handoff_backend: Option<Backend>,
    /// 外部客户端接收链接的时间；不等同于外部文件完成时间。
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handed_off_at_ms: Option<u128>,
}

impl DownloadTask {
    pub(crate) fn ready_to_queue_run(&self) -> bool {
        self.state == DownloadState::Queued
            && self
                .scheduled_at_ms
                .is_none_or(|at| u128::from(at) <= now_ms())
    }

    pub fn from_request(request: DownloadRequest) -> Self {
        let millis = now_ms();
        let protocol = request.protocol();
        // 作者: long
        // 跨端迁移需要在 Rust 队列中保留移动任务 ID；没有显式 ID 的 CLI/桌面请求仍使用新的 UUID，避免改变既有入队行为。
        let task_id = request
            .task_id
            .filter(|id| !id.trim().is_empty())
            .unwrap_or_else(|| format!("task-{}", Uuid::new_v4()));
        let file_name = request
            .file_name
            .filter(|name| !name.trim().is_empty())
            .map(|name| sanitize_download_file_name(&name, "download.bin"));
        let file_name = file_name.or_else(|| Some(suggested_download_file_name(&request.source)));

        Self {
            id: task_id,
            queue_priority: 0,
            queue_order: millis.min(i64::MAX as u128) as i64,
            protocol,
            support: support_status(protocol),
            source: request.source,
            output_owner: request.output_owner,
            scheduled_at_ms: request.scheduled_at_ms,
            state: DownloadState::Queued,
            output_dir: request.output_dir,
            file_name,
            completed_output_path: None,
            credential_ref: crate::normalize_credential_ref(request.credential_ref),
            expected_sha256: request
                .expected_sha256
                .as_deref()
                .map(normalize_sha256_text),
            torrent_file_indices: normalize_torrent_file_indices(request.torrent_file_indices),
            torrent_name: normalize_torrent_name(request.torrent_name),
            torrent_files: normalize_torrent_file_metadata(request.torrent_files),
            speed_limit_mbps: normalize_speed_limit_mbps(request.speed_limit_mbps),
            hls_variant_index: request.hls_variant_index,
            hls_audio_language: request.hls_audio_language,
            hls_keep_transport_stream: request.hls_keep_transport_stream.unwrap_or(false),
            hls_pending_finalize: false,
            restart_pending: false,
            total_bytes: None,
            downloaded_bytes: 0,
            current_speed_bytes_per_second: 0,
            error: None,
            created_at_ms: millis,
            updated_at_ms: millis,
            queued_at_ms: Some(millis),
            revision: 0,
            started_at_ms: None,
            finished_at_ms: None,
            handoff_backend: None,
            handed_off_at_ms: None,
        }
    }

    pub fn request(&self) -> DownloadRequest {
        DownloadRequest {
            source: self.source.clone(),
            output_owner: self.output_owner.clone(),
            scheduled_at_ms: self.scheduled_at_ms,
            output_dir: self.output_dir.clone(),
            file_name: self
                .file_name
                .as_deref()
                .map(|name| sanitize_download_file_name(name, "download.bin")),
            credential_ref: crate::normalize_credential_ref(self.credential_ref.clone()),
            expected_sha256: self.expected_sha256.as_deref().map(normalize_sha256_text),
            torrent_file_indices: normalize_torrent_file_indices(self.torrent_file_indices.clone()),
            torrent_name: normalize_torrent_name(self.torrent_name.clone()),
            torrent_files: normalize_torrent_file_metadata(self.torrent_files.clone()),
            speed_limit_mbps: normalize_speed_limit_mbps(self.speed_limit_mbps),
            hls_variant_index: self.hls_variant_index,
            hls_audio_language: self.hls_audio_language.clone(),
            hls_keep_transport_stream: Some(self.hls_keep_transport_stream),
            task_id: Some(self.id.clone()),
        }
    }

    pub fn set_state(&mut self, state: DownloadState) {
        self.revision = self.revision.saturating_add(1);
        let millis = now_ms().max(self.updated_at_ms.saturating_add(1));
        if state == DownloadState::Queued && self.state != DownloadState::Queued {
            self.queued_at_ms = Some(millis);
        }
        self.state = state;
        match state {
            DownloadState::Running => {
                if self.started_at_ms.is_none() {
                    self.started_at_ms = Some(millis);
                }
                self.finished_at_ms = None;
                self.error = None;
                self.handoff_backend = None;
                self.handed_off_at_ms = None;
            }
            DownloadState::Finished | DownloadState::Failed => {
                self.finished_at_ms = Some(millis);
                self.current_speed_bytes_per_second = 0;
                self.handoff_backend = None;
                self.handed_off_at_ms = None;
                if state == DownloadState::Finished {
                    self.error = None;
                }
            }
            DownloadState::Queued => {
                self.finished_at_ms = None;
                self.current_speed_bytes_per_second = 0;
                self.error = None;
                self.handoff_backend = None;
                self.handed_off_at_ms = None;
            }
            DownloadState::Paused => {
                self.current_speed_bytes_per_second = 0;
                self.handoff_backend = None;
                self.handed_off_at_ms = None;
            }
            DownloadState::HandedOff => {
                self.finished_at_ms = None;
                self.current_speed_bytes_per_second = 0;
                self.error = None;
                self.handed_off_at_ms = Some(millis);
            }
        }
        self.updated_at_ms = millis;
    }

    pub fn effective_queue_priority(&self, now: u128) -> i8 {
        // 作者: long。旧队列缺少入队时间时使用最后状态时间；只对正在排队的任务老化。
        let age = if self.state == DownloadState::Queued {
            (now.saturating_sub(self.queued_at_ms.unwrap_or(self.updated_at_ms)) / 1_800_000).min(2)
                as i8
        } else {
            0
        };
        (self.queue_priority.clamp(-1, 1) + age).min(1)
    }

    pub fn mark_handed_off(&mut self, backend: Backend) {
        // 作者: long
        // 外部客户端只确认“已接收链接”，不能复用 Finished，否则任务列表会把外部结果误报成 FluxDown 已完成。
        self.set_state(DownloadState::HandedOff);
        // 作者: long
        // 移交没有 FluxDown 可观测的文件产物；清掉旧的内建下载进度，避免用户把上一轮断点误认为外部客户端进度。
        self.downloaded_bytes = 0;
        self.total_bytes = None;
        self.current_speed_bytes_per_second = 0;
        self.handoff_backend = Some(backend);
    }

    pub fn set_progress(&mut self, downloaded_bytes: u64, total_bytes: Option<u64>) {
        self.set_progress_with_speed(downloaded_bytes, total_bytes, 0);
    }

    pub fn set_progress_with_speed(
        &mut self,
        downloaded_bytes: u64,
        total_bytes: Option<u64>,
        current_speed_bytes_per_second: u64,
    ) {
        self.revision = self.revision.saturating_add(1);
        self.downloaded_bytes = downloaded_bytes;
        self.total_bytes = total_bytes;
        self.current_speed_bytes_per_second = current_speed_bytes_per_second;
        self.updated_at_ms = now_ms().max(self.updated_at_ms.saturating_add(1));
    }

    pub fn fail(&mut self, error: impl Into<String>) {
        self.set_state(DownloadState::Failed);
        self.error = Some(error.into());
    }

    pub fn pause_after_interruption(&mut self) {
        // 作者: long
        // 进程异常退出后持久化队列里会残留 running；恢复成 paused 能保留断点，同时释放并发槽位。
        self.set_state(DownloadState::Paused);
        self.error = Some("任务中断，已暂停，可继续下载".to_string());
    }

    pub fn reset_for_restart(&mut self) {
        self.scheduled_at_ms = None;
        self.completed_output_path = None;
        self.hls_pending_finalize = false;
        self.downloaded_bytes = 0;
        self.total_bytes = None;
        self.current_speed_bytes_per_second = 0;
        self.error = None;
        self.started_at_ms = None;
        self.finished_at_ms = None;
        self.handoff_backend = None;
        self.handed_off_at_ms = None;
        self.updated_at_ms = now_ms();
        self.queued_at_ms = Some(self.updated_at_ms);
    }

    pub fn redacted_for_display(&self) -> Self {
        let mut task = self.clone();
        task.source = redact_url_credentials(&task.source);
        task.error = task.error.as_deref().map(redact_url_credentials_in_text);
        task
    }
}

pub fn normalize_torrent_file_indices(indices: Vec<usize>) -> Vec<usize> {
    // 作者: long
    // 多文件种子的选择会直接传给下载引擎，排序去重后持久化，避免重复索引让 CLI/GUI 的展示和实际下载范围不一致。
    indices
        .into_iter()
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect()
}

pub fn normalize_torrent_name(name: Option<String>) -> Option<String> {
    name.and_then(|value| {
        let trimmed = value.trim();
        (!trimmed.is_empty()).then(|| trimmed.to_string())
    })
}

pub fn normalize_torrent_file_metadata(
    mut files: Vec<TorrentFileMetadata>,
) -> Vec<TorrentFileMetadata> {
    // 作者: long
    // metadata 来自本地种子或网络响应，排序去重后再持久化，确保桌面列表、详情页和下载选择使用同一份稳定索引。
    files.sort_by_key(|file| file.index);
    files.dedup_by_key(|file| file.index);
    files
        .into_iter()
        .filter(|file| !file.path.trim().is_empty() && !file.name.trim().is_empty())
        .collect()
}

pub fn normalize_speed_limit_mbps(value: Option<f64>) -> Option<f64> {
    // 作者: long
    // 每任务限速只在大于 0 的有限数值时生效，0/负数/NaN 都视为不限制，与全局设置语义一致。
    value.filter(|limit| limit.is_finite() && *limit > 0.0)
}

pub fn normalize_sha256_text(value: &str) -> String {
    value
        .trim()
        .strip_prefix("sha256:")
        .unwrap_or_else(|| value.trim())
        .trim()
        .to_ascii_lowercase()
}

pub fn validate_sha256_text(value: &str) -> Result<String, String> {
    let normalized = normalize_sha256_text(value);
    if normalized.len() == 64
        && normalized
            .chars()
            .all(|character| character.is_ascii_hexdigit())
    {
        Ok(normalized)
    } else {
        Err(format!(
            "invalid SHA-256 checksum `{value}`; expected 64 hex characters"
        ))
    }
}

pub fn sanitize_download_file_name(name: &str, fallback: &str) -> String {
    let candidate = name
        .trim()
        .chars()
        .map(|character| {
            if character.is_control()
                || matches!(
                    character,
                    '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|'
                )
            {
                '_'
            } else {
                character
            }
        })
        .collect::<String>()
        .trim_matches(|character: char| character.is_whitespace() || character == '.')
        .to_string();

    // 作者: long
    // 下载文件名最终会和保存目录拼成本地路径，空名、当前目录和上级目录都要回退，避免 CLI/桌面任务写出用户选择的目录。
    if candidate.is_empty() || candidate == "." || candidate == ".." {
        sanitize_download_file_name(fallback, "download.bin")
    } else {
        candidate
    }
}

pub fn suggested_download_file_name(source: &str) -> String {
    let protocol = detect_protocol(source);
    let trimmed = source.trim();

    if protocol == Protocol::Magnet {
        if let Some(display_name) = magnet_display_name(trimmed) {
            return sanitize_download_file_name(&display_name, "magnet-download");
        }
        return "magnet-download".to_string();
    }

    if let Ok(url) = Url::parse(trimmed) {
        let segment = url
            .path_segments()
            .and_then(|mut segments| segments.next_back())
            .filter(|segment| !segment.trim().is_empty())
            .map(|segment| percent_decode_str(segment).decode_utf8_lossy().into_owned());
        let fallback = if url.host_str().unwrap_or_default().trim().is_empty() {
            protocol_fallback_file_name(protocol)
        } else {
            url.host_str().unwrap_or_default().to_string()
        };
        let base = segment.unwrap_or(fallback);
        if protocol == Protocol::M3u8 {
            let stem = std::path::Path::new(&base)
                .file_stem()
                .and_then(|value| value.to_str())
                .filter(|value| !value.trim().is_empty())
                .unwrap_or("playlist");
            return sanitize_download_file_name(&format!("{stem}.mp4"), "playlist.mp4");
        }
        return sanitize_download_file_name(&base, &protocol_fallback_file_name(protocol));
    }

    let fallback = protocol_fallback_file_name(protocol);
    let segment = trimmed
        .split('?')
        .next()
        .unwrap_or(trimmed)
        .rsplit(['/', '\\'])
        .next()
        .filter(|segment| !segment.trim().is_empty())
        .unwrap_or(fallback.as_str())
        .to_string();
    if protocol == Protocol::M3u8 {
        let stem = std::path::Path::new(&segment)
            .file_stem()
            .and_then(|value| value.to_str())
            .filter(|value| !value.trim().is_empty())
            .unwrap_or("playlist");
        return sanitize_download_file_name(&format!("{stem}.mp4"), "playlist.mp4");
    }
    sanitize_download_file_name(&segment, &fallback)
}

fn protocol_fallback_file_name(protocol: Protocol) -> String {
    match protocol {
        Protocol::M3u8 => "playlist.mp4",
        Protocol::Torrent => "download.torrent",
        Protocol::Magnet => "magnet-download",
        Protocol::Ed2k => "ed2k-download",
        _ => "download.bin",
    }
    .to_string()
}

fn magnet_display_name(source: &str) -> Option<String> {
    let query = source.strip_prefix("magnet:?")?;
    url::form_urlencoded::parse(query.as_bytes())
        .find(|(key, value)| key == "dn" && !value.trim().is_empty())
        .map(|(_, value)| value.into_owned())
}

pub fn redact_url_credentials(source: &str) -> String {
    let Ok(mut url) = Url::parse(source) else {
        return source.to_string();
    };
    let mut changed = redact_url_userinfo(&mut url);

    let query_pairs = url
        .query_pairs()
        .map(|(key, value)| {
            let redacted_value = redact_url_credentials(&value);
            if redacted_value != value {
                changed = true;
            }
            (key.into_owned(), redacted_value)
        })
        .collect::<Vec<_>>();

    if changed && !query_pairs.is_empty() {
        url.query_pairs_mut().clear().extend_pairs(query_pairs);
    }

    if changed {
        url.to_string()
    } else {
        source.to_string()
    }
}

pub fn redact_url_credentials_in_text(text: &str) -> String {
    let mut output = String::with_capacity(text.len());
    let mut index = 0;

    while let Some(next_url) = next_redactable_url(text, index) {
        let start = next_url.start;
        let end = text[next_url.marker..]
            .find(|character: char| character.is_whitespace() || "\"'`)>]".contains(character))
            .map(|position| next_url.marker + position)
            .unwrap_or(text.len());

        output.push_str(&text[index..start]);

        let candidate = &text[start..end];
        let trimmed_end = candidate
            .trim_end_matches(|character: char| ".,;:".contains(character))
            .len();
        let (url_candidate, suffix) = candidate.split_at(trimmed_end);
        output.push_str(&redact_url_credentials(url_candidate));
        output.push_str(suffix);
        index = end;
    }

    output.push_str(&text[index..]);
    output
}

struct RedactableUrl {
    start: usize,
    marker: usize,
}

fn next_redactable_url(text: &str, index: usize) -> Option<RedactableUrl> {
    let remaining = &text[index..];
    let with_authority = remaining.find("://").map(|relative| {
        let marker = index + relative;
        let start = text[..marker]
            .rfind(|character: char| character.is_whitespace() || "\"'`(<[".contains(character))
            .map(|position| position + 1)
            .unwrap_or(0);
        RedactableUrl { start, marker }
    });
    let magnet = remaining
        .to_ascii_lowercase()
        .find("magnet:?")
        .map(|relative| {
            let start = index + relative;
            RedactableUrl {
                start,
                marker: start,
            }
        });

    match (with_authority, magnet) {
        (Some(authority), Some(magnet)) => {
            if authority.start <= magnet.start {
                Some(authority)
            } else {
                Some(magnet)
            }
        }
        (Some(authority), None) => Some(authority),
        (None, Some(magnet)) => Some(magnet),
        (None, None) => None,
    }
}

fn redact_url_userinfo(url: &mut Url) -> bool {
    let has_username = !url.username().is_empty();
    let has_password = url.password().is_some();
    if !has_username && !has_password {
        return false;
    }

    // 作者: long
    // 展示层只需要定位下载来源，用户名和密码都属于凭据，统一替换成占位符避免 CLI/GUI 输出泄漏。
    let _ = url.set_username("***");
    if has_password {
        let _ = url.set_password(Some("***"));
    } else {
        let _ = url.set_password(None);
    }
    true
}

fn now_ms() -> u128 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_millis())
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deserializes_legacy_task_without_runtime_metrics() {
        let task = DownloadTask::from_request(DownloadRequest::new(
            "https://example.com/file.bin",
            "/tmp",
        ));
        let mut value = serde_json::to_value(task).unwrap();
        let object = value.as_object_mut().unwrap();
        object.remove("current_speed_bytes_per_second");
        object.remove("started_at_ms");
        object.remove("finished_at_ms");
        object.remove("expected_sha256");

        let restored: DownloadTask = serde_json::from_value(value).unwrap();

        assert_eq!(restored.current_speed_bytes_per_second, 0);
        assert_eq!(restored.started_at_ms, None);
        assert_eq!(restored.finished_at_ms, None);
        assert_eq!(restored.expected_sha256, None);
        assert!(restored.torrent_file_indices.is_empty());
    }

    #[test]
    fn deserializes_legacy_task_without_new_option_fields() {
        let task = DownloadTask::from_request(DownloadRequest::new(
            "https://example.com/file.bin",
            "/tmp",
        ));
        let mut value = serde_json::to_value(task).unwrap();
        let object = value.as_object_mut().unwrap();
        object.remove("speed_limit_mbps");
        object.remove("hls_variant_index");
        object.remove("hls_keep_transport_stream");
        object.remove("hls_pending_finalize");
        object.remove("credential_ref");

        let restored: DownloadTask = serde_json::from_value(value).unwrap();

        assert_eq!(restored.speed_limit_mbps, None);
        assert_eq!(restored.hls_variant_index, None);
        assert!(!restored.hls_keep_transport_stream);
        assert!(!restored.hls_pending_finalize);
        assert_eq!(restored.credential_ref, None);
        // 请求重建时新字段随任务字段回填，task_id 用于运行时状态关联。
        assert_eq!(restored.request().task_id, Some(restored.id.clone()));
    }

    #[test]
    fn normalizes_credential_reference_without_persisting_secrets() {
        let mut request = DownloadRequest::new("https://example.com/private.bin", "/tmp");
        request.credential_ref = Some("  office-http  ".to_string());

        let task = DownloadTask::from_request(request);
        let encoded = serde_json::to_string(&task).unwrap();

        assert_eq!(task.credential_ref.as_deref(), Some("office-http"));
        assert_eq!(
            task.request().credential_ref.as_deref(),
            Some("office-http")
        );
        assert!(encoded.contains("office-http"));
        assert!(!encoded.contains("password"));
    }

    #[test]
    fn preserves_explicit_task_id_for_cross_runtime_queue_mapping() {
        let mut request = DownloadRequest::new("https://example.com/file.bin", "/tmp");
        request.task_id = Some("mobile-task-42".to_string());

        let task = DownloadTask::from_request(request);

        assert_eq!(task.id, "mobile-task-42");
        assert_eq!(task.request().task_id, Some("mobile-task-42".to_string()));
    }

    #[test]
    fn normalizes_speed_limit_mbps_values() {
        assert_eq!(normalize_speed_limit_mbps(Some(2.5)), Some(2.5));
        assert_eq!(normalize_speed_limit_mbps(Some(0.0)), None);
        assert_eq!(normalize_speed_limit_mbps(Some(-3.0)), None);
        assert_eq!(normalize_speed_limit_mbps(Some(f64::NAN)), None);
        assert_eq!(normalize_speed_limit_mbps(None), None);
    }

    #[test]
    fn normalizes_expected_sha256_when_creating_task() {
        let mut request = DownloadRequest::new("https://example.com/file.bin", "/tmp");
        request.expected_sha256 = Some(
            " sha256:671E23B189BB7A2041EFF1B29F077B4E59460D30DB56248FDCCCAFA012BABFC8 ".to_string(),
        );

        let task = DownloadTask::from_request(request);

        assert_eq!(
            task.expected_sha256.as_deref(),
            Some("671e23b189bb7a2041eff1b29f077b4e59460d30db56248fdcccafa012babfc8")
        );
        assert_eq!(
            task.request().expected_sha256.as_deref(),
            Some("671e23b189bb7a2041eff1b29f077b4e59460d30db56248fdcccafa012babfc8")
        );
    }

    #[test]
    fn validates_sha256_text_before_queueing_tasks() {
        assert_eq!(
            validate_sha256_text(
                " sha256:671E23B189BB7A2041EFF1B29F077B4E59460D30DB56248FDCCCAFA012BABFC8 "
            )
            .unwrap(),
            "671e23b189bb7a2041eff1b29f077b4e59460d30db56248fdcccafa012babfc8"
        );
        assert!(validate_sha256_text("not-a-sha256").is_err());
    }

    #[test]
    fn suggests_file_names_from_download_links() {
        assert_eq!(
            suggested_download_file_name("http://example.com/"),
            "example.com"
        );
        assert_eq!(
            suggested_download_file_name("https://cdn.example.com/files/archive.zip?token=1"),
            "archive.zip"
        );
        assert_eq!(
            suggested_download_file_name("https://media.example.com/live/index.m3u8?token=1"),
            "index.mp4"
        );
        assert_eq!(
            suggested_download_file_name("magnet:?xt=urn:btih:abc&dn=Big+Buck+Bunny"),
            "Big Buck Bunny"
        );
    }

    #[test]
    fn queued_tasks_store_suggested_file_name_when_name_is_omitted() {
        let task = DownloadTask::from_request(DownloadRequest::new("http://example.com/", "/tmp"));

        assert_eq!(task.file_name.as_deref(), Some("example.com"));
        assert_eq!(task.request().file_name.as_deref(), Some("example.com"));
    }

    #[test]
    fn normalizes_torrent_file_indices_when_creating_task() {
        let mut request = DownloadRequest::new("/tmp/multi.torrent", "/tmp");
        request.torrent_file_indices = vec![3, 1, 3, 0];

        let task = DownloadTask::from_request(request);

        assert_eq!(task.torrent_file_indices, vec![0, 1, 3]);
        assert_eq!(task.request().torrent_file_indices, vec![0, 1, 3]);
    }

    #[test]
    fn persists_torrent_metadata_and_keeps_legacy_defaults() {
        let mut request = DownloadRequest::new("/tmp/multi.torrent", "/tmp");
        request.torrent_name = Some("  Example Bundle  ".to_string());
        request.torrent_files = vec![
            TorrentFileMetadata {
                index: 2,
                path: "bundle/video.mkv".to_string(),
                name: "video.mkv".to_string(),
                size: 20,
                is_streamable: true,
            },
            TorrentFileMetadata {
                index: 2,
                path: "duplicate.bin".to_string(),
                name: "duplicate.bin".to_string(),
                size: 1,
                is_streamable: false,
            },
            TorrentFileMetadata {
                index: 0,
                path: "bundle/readme.txt".to_string(),
                name: "readme.txt".to_string(),
                size: 5,
                is_streamable: false,
            },
        ];

        let task = DownloadTask::from_request(request);
        assert_eq!(task.torrent_name.as_deref(), Some("Example Bundle"));
        assert_eq!(task.torrent_files.len(), 2);
        assert_eq!(task.torrent_files[0].index, 0);
        assert!(task.torrent_files[1].is_streamable);
        assert_eq!(task.request().torrent_files, task.torrent_files);

        let mut legacy = serde_json::to_value(&task).unwrap();
        legacy.as_object_mut().unwrap().remove("torrent_name");
        legacy.as_object_mut().unwrap().remove("torrent_files");
        let decoded: DownloadTask = serde_json::from_value(legacy).unwrap();
        assert_eq!(decoded.torrent_name, None);
        assert!(decoded.torrent_files.is_empty());
    }

    #[test]
    fn sanitizes_requested_file_name_when_creating_task() {
        let mut request = DownloadRequest::new("https://example.com/file.bin", "/tmp");
        request.file_name = Some("../bad:name?.zip".to_string());

        let task = DownloadTask::from_request(request);

        assert_eq!(task.file_name.as_deref(), Some("_bad_name_.zip"));
    }

    #[test]
    fn sanitizes_legacy_task_file_name_when_building_request() {
        let mut task = DownloadTask::from_request(DownloadRequest::new(
            "https://example.com/file.bin",
            "/tmp",
        ));
        task.file_name = Some("../legacy:name.bin".to_string());

        assert_eq!(
            task.request().file_name.as_deref(),
            Some("_legacy_name.bin")
        );
    }

    #[test]
    fn unsafe_file_names_fall_back_to_single_file_name() {
        assert_eq!(
            sanitize_download_file_name("..", "download.bin"),
            "download.bin"
        );
        assert_eq!(
            sanitize_download_file_name(" . ", "download.bin"),
            "download.bin"
        );
        assert_eq!(
            sanitize_download_file_name("folder\\name?.bin", "download.bin"),
            "folder_name_.bin"
        );
    }

    #[test]
    fn redacts_credentials_from_task_display_copy() {
        let mut task = DownloadTask::from_request(DownloadRequest::new(
            "sftp://user:p%40ss@example.com/private/file.bin",
            "/tmp",
        ));
        task.fail(
            "failed to download sftp://user:p%40ss@example.com/private/file.bin: permission denied",
        );

        let display_task = task.redacted_for_display();

        assert_eq!(
            display_task.source,
            "sftp://***:***@example.com/private/file.bin"
        );
        assert_eq!(
            display_task.error.as_deref(),
            Some(
                "failed to download sftp://***:***@example.com/private/file.bin: permission denied"
            )
        );
        assert!(task.source.contains("user:p%40ss"));
    }

    #[test]
    fn redacts_credentials_from_magnet_tracker_urls_in_text() {
        let text = "failed magnet:?xt=urn:btih:abc&tr=https%3A%2F%2Fuser%3Ap%2540ss%40tracker.example.com%2Fannounce.";

        let redacted = redact_url_credentials_in_text(text);

        assert_eq!(
            redacted,
            "failed magnet:?xt=urn%3Abtih%3Aabc&tr=https%3A%2F%2F***%3A***%40tracker.example.com%2Fannounce."
        );
        assert!(!redacted.contains("user"));
        assert!(!redacted.contains("p%2540ss"));
    }

    #[test]
    fn records_real_start_and_finish_timestamps() {
        let mut task = DownloadTask::from_request(DownloadRequest::new(
            "https://example.com/file.bin",
            "/tmp",
        ));

        task.set_state(DownloadState::Running);
        assert!(task.started_at_ms.is_some());
        assert_eq!(task.finished_at_ms, None);

        task.set_state(DownloadState::Finished);
        assert!(task.finished_at_ms.is_some());
        assert!(task.finished_at_ms >= task.started_at_ms);
        assert_eq!(task.current_speed_bytes_per_second, 0);
    }

    #[test]
    fn records_handoff_without_marking_external_download_finished() {
        let mut task = DownloadTask::from_request(DownloadRequest::new(
            "ed2k://|file|example.iso|123|ABCDEF|/",
            "/tmp",
        ));
        task.set_state(DownloadState::Running);
        task.set_progress_with_speed(64, Some(123), 32);

        task.mark_handed_off(Backend::SystemHandoff);

        assert_eq!(task.state, DownloadState::HandedOff);
        assert_eq!(task.handoff_backend, Some(Backend::SystemHandoff));
        assert!(task.handed_off_at_ms.is_some());
        assert_eq!(task.finished_at_ms, None);
        assert_eq!(task.downloaded_bytes, 0);
        assert_eq!(task.total_bytes, None);
        assert_eq!(task.current_speed_bytes_per_second, 0);

        task.reset_for_restart();
        assert_eq!(task.handoff_backend, None);
        assert_eq!(task.handed_off_at_ms, None);
    }

    #[test]
    fn retry_keeps_first_start_time_until_explicit_restart() {
        let mut task = DownloadTask::from_request(DownloadRequest::new(
            "https://example.com/file.bin",
            "/tmp",
        ));

        task.set_state(DownloadState::Running);
        let first_started_at = task.started_at_ms;
        task.fail("temporary failure");

        task.set_state(DownloadState::Running);
        assert_eq!(task.started_at_ms, first_started_at);
        assert_eq!(task.finished_at_ms, None);

        task.reset_for_restart();
        assert_eq!(task.downloaded_bytes, 0);
        assert_eq!(task.total_bytes, None);
        assert_eq!(task.error, None);
        assert_eq!(task.started_at_ms, None);
        assert_eq!(task.finished_at_ms, None);
    }

    #[test]
    fn requeue_and_rerun_clear_interruption_error() {
        let mut task = DownloadTask::from_request(DownloadRequest::new(
            "https://example.com/file.bin",
            "/tmp",
        ));

        task.set_state(DownloadState::Running);
        task.pause_after_interruption();
        assert!(
            task.error
                .as_deref()
                .unwrap_or_default()
                .contains("任务中断")
        );

        // 作者: long
        // 中断提示只属于暂停态；重新排队或再次下载后不能继续污染任务卡片和 CLI JSON。
        task.set_state(DownloadState::Queued);
        assert_eq!(task.error, None);
        task.error = Some("old interruption".to_string());
        task.set_state(DownloadState::Running);
        assert_eq!(task.error, None);
        task.error = Some("old interruption".to_string());
        task.set_state(DownloadState::Finished);
        assert_eq!(task.error, None);
    }

    #[test]
    fn only_current_queue_wait_ages_priority() {
        let mut task =
            DownloadTask::from_request(DownloadRequest::new("https://example.test/file", "/tmp"));
        task.created_at_ms = 1;
        task.queue_priority = -1;
        task.queued_at_ms = Some(10_000_000);
        assert_eq!(task.effective_queue_priority(10_000_001), -1);
        assert_eq!(task.effective_queue_priority(13_600_000), 1);
        task.set_state(DownloadState::Paused);
        assert_eq!(task.effective_queue_priority(u128::MAX), -1);
        task.set_state(DownloadState::Queued);
        assert_eq!(task.queued_at_ms, Some(task.updated_at_ms));
        assert_eq!(task.effective_queue_priority(task.updated_at_ms), -1);
        task.queued_at_ms = None;
        assert_eq!(task.effective_queue_priority(task.updated_at_ms), -1);
    }
}
