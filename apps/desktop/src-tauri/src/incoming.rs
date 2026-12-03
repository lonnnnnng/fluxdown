use serde::{Deserialize, Serialize};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

static INBOX_LOCK: Mutex<()> = Mutex::new(());
static PENDING: Mutex<Vec<String>> = Mutex::new(Vec::new());
static REJECTED_PENDING: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

#[derive(Default, Serialize, Deserialize)]
pub(crate) struct Inbox {
    sources: Vec<String>,
    #[serde(default)]
    rejected: usize,
    #[serde(default)]
    rejected_read: usize,
}

fn queue_path() -> PathBuf {
    let mut path = fluxdown_core::default_store_path();
    path.set_file_name("incoming-downloads.json");
    path
}

fn valid(source: &str) -> bool {
    source.len() <= 8192
        && matches!(
            fluxdown_core::detect_protocol(source),
            fluxdown_core::Protocol::Magnet | fluxdown_core::Protocol::Torrent
        )
}

fn with_inbox<T>(path: &Path, operation: impl FnOnce(&mut Inbox) -> T) -> Result<T, String> {
    let _local = INBOX_LOCK.lock().unwrap_or_else(|error| error.into_inner());
    let parent = path.parent().ok_or("收件箱路径无父目录")?;
    std::fs::create_dir_all(parent).map_err(|error| error.to_string())?;
    let mut options = std::fs::OpenOptions::new();
    options.read(true).write(true).create(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW);
    }
    let lock = options
        .open(path.with_extension("json.lock"))
        .map_err(|error| error.to_string())?;
    lock.lock().map_err(|error| error.to_string())?;
    if std::fs::symlink_metadata(path).is_ok_and(|metadata| metadata.file_type().is_symlink()) {
        return Err("收件箱文件不能是符号链接".into());
    }
    let mut inbox = match std::fs::File::open(path) {
        Ok(file) => {
            let mut bytes = Vec::new();
            file.take(2 * 1024 * 1024 + 1)
                .read_to_end(&mut bytes)
                .map_err(|error| error.to_string())?;
            if bytes.len() > 2 * 1024 * 1024 {
                return Err("收件箱超过容量限制".into());
            }
            let inbox: Inbox = serde_json::from_slice(&bytes)
                .map_err(|error| format!("收件箱损坏，原文件已保留：{error}"))?;
            if inbox.sources.len() > 200 || inbox.sources.iter().any(|value| !valid(value)) {
                return Err("收件箱内容无效，原文件已保留".into());
            }
            inbox
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Inbox::default(),
        Err(error) => return Err(error.to_string()),
    };
    let before = serde_json::to_vec(&inbox).map_err(|error| error.to_string())?;
    let result = operation(&mut inbox);
    let bytes = serde_json::to_vec(&inbox).map_err(|error| error.to_string())?;
    if bytes != before {
        let mut temporary =
            tempfile::NamedTempFile::new_in(parent).map_err(|error| error.to_string())?;
        temporary
            .write_all(&bytes)
            .and_then(|_| temporary.as_file().sync_all())
            .map_err(|error| error.to_string())?;
        temporary.persist(path).map_err(|error| error.to_string())?;
    }
    Ok(result)
}

fn append(inbox: &mut Inbox, sources: &[String]) {
    for source in sources {
        if inbox.sources.contains(source) {
            continue;
        }
        if valid(source) && inbox.sources.len() < 200 {
            inbox.sources.push(source.clone());
        } else {
            inbox.rejected = inbox.rejected.saturating_add(1);
        }
    }
}

fn flush_pending() -> Result<(), String> {
    let mut pending = PENDING.lock().unwrap_or_else(|error| error.into_inner());
    let rejected = REJECTED_PENDING.load(std::sync::atomic::Ordering::SeqCst);
    if pending.is_empty() && rejected == 0 {
        return Ok(());
    }
    // 作者: long。多个启动进程以同一旁路锁合并收件；写失败留在内存重试，不能确认消费或覆盖磁盘旧内容。
    with_inbox(&queue_path(), |inbox| {
        append(inbox, &pending);
        inbox.rejected = inbox.rejected.saturating_add(rejected);
    })?;
    REJECTED_PENDING.fetch_sub(rejected, std::sync::atomic::Ordering::SeqCst);
    pending.clear();
    Ok(())
}

pub(crate) fn accept(values: impl IntoIterator<Item = String>) {
    accept_at(values, std::env::current_dir().ok().as_deref());
}

pub(crate) fn accept_at(values: impl IntoIterator<Item = String>, cwd: Option<&Path>) {
    let mut pending = PENDING.lock().unwrap_or_else(|error| error.into_inner());
    for value in values {
        let source = if value.starts_with("file://") {
            url::Url::parse(&value)
                .ok()
                .and_then(|url| url.to_file_path().ok())
                .map(|path| path.to_string_lossy().into_owned())
                .unwrap_or(value)
        } else if !value.contains("://")
            && !value.starts_with("magnet:")
            && Path::new(&value).is_relative()
        {
            cwd.map(|cwd| cwd.join(&value).to_string_lossy().into_owned())
                .unwrap_or(value)
        } else {
            value
        };
        if !pending.contains(&source) {
            if pending.len() < 200 && source.len() <= 8192 {
                pending.push(source);
            } else {
                REJECTED_PENDING.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            }
        }
    }
    drop(pending);
    let _ = flush_pending();
}

#[tauri::command]
pub(crate) fn incoming_download_status() -> Result<Inbox, String> {
    flush_pending()?;
    with_inbox(&queue_path(), |inbox| Inbox {
        sources: inbox.sources.clone(),
        ..*inbox
    })
}

#[tauri::command]
pub(crate) fn peek_incoming_downloads() -> Result<Vec<String>, String> {
    Ok(incoming_download_status()?.sources)
}

#[tauri::command]
pub(crate) fn take_incoming_downloads() -> Result<Vec<String>, String> {
    // 作者: long。旧接口也不再破坏性取出；创建或明确舍弃之后才可 acknowledge。
    peek_incoming_downloads()
}

#[tauri::command]
pub(crate) fn acknowledge_incoming_downloads(sources: Vec<String>) -> Result<(), String> {
    flush_pending()?;
    let confirmed: std::collections::HashSet<_> = sources.into_iter().collect();
    with_inbox(&queue_path(), |inbox| {
        inbox.sources.retain(|source| !confirmed.contains(source));
    })
}

#[tauri::command]
pub(crate) fn mark_incoming_rejections_read(through: usize) -> Result<usize, String> {
    flush_pending()?;
    with_inbox(&queue_path(), |inbox| inbox.mark_read(through))
}

impl Inbox {
    fn mark_read(&mut self, through: usize) -> usize {
        // 作者: long。只确认用户实际看到的累计序号；重复确认不会吞掉随后到达的新提示。
        self.rejected_read = self.rejected_read.max(through.min(self.rejected));
        self.rejected_read
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reading_rejections_is_idempotent_and_preserves_new_arrivals() {
        let mut inbox = Inbox::default();
        append(&mut inbox, &["invalid".into(), "invalid2".into()]);
        let displayed = inbox.rejected;
        append(&mut inbox, &["invalid3".into()]);
        assert_eq!(inbox.mark_read(displayed), 2);
        assert_eq!(inbox.mark_read(displayed), 2);
        assert_eq!(inbox.rejected - inbox.rejected_read, 1);
    }
    #[test]
    fn persistent_inbox_survives_restart_keeps_unconfirmed_and_bounds_capacity() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("incoming.json");
        let a = "https://example.test/a.torrent".to_string();
        let b = "https://example.test/b.torrent".to_string();
        with_inbox(&path, |inbox| append(inbox, &[a.clone(), a.clone()])).unwrap();
        assert_eq!(
            with_inbox(&path, |inbox| inbox.sources.clone()).unwrap(),
            [a.clone()]
        );
        with_inbox(&path, |inbox| append(inbox, std::slice::from_ref(&b))).unwrap();
        with_inbox(&path, |inbox| inbox.sources.retain(|source| source != &a)).unwrap();
        assert_eq!(
            with_inbox(&path, |inbox| inbox.sources.clone()).unwrap(),
            [b]
        );
        with_inbox(&path, |inbox| {
            append(
                inbox,
                &(0..205)
                    .map(|n| format!("https://example.test/{n}.torrent"))
                    .collect::<Vec<_>>(),
            )
        })
        .unwrap();
        assert_eq!(
            with_inbox(&path, |inbox| (inbox.sources.len(), inbox.rejected)).unwrap(),
            (200, 6)
        );
        std::fs::write(&path, "corrupt").unwrap();
        assert!(with_inbox(&path, |inbox| inbox.sources.clear()).is_err());
        assert_eq!(std::fs::read_to_string(path).unwrap(), "corrupt");
    }
}
