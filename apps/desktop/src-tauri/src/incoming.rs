use std::sync::{Mutex, OnceLock};

fn queue() -> &'static Mutex<Vec<String>> {
    static QUEUE: OnceLock<Mutex<Vec<String>>> = OnceLock::new();
    QUEUE.get_or_init(Default::default)
}

pub(crate) fn accept(values: impl IntoIterator<Item = String>) {
    accept_at(values, std::env::current_dir().ok().as_deref());
}

pub(crate) fn accept_at(values: impl IntoIterator<Item = String>, cwd: Option<&std::path::Path>) {
    let mut queue = queue().lock().unwrap_or_else(|error| error.into_inner());
    for value in values {
        let source = if !value.contains("://")
            && !value.starts_with("magnet:")
            && std::path::Path::new(&value).is_relative()
        {
            cwd.map(|path| path.join(&value).to_string_lossy().into_owned())
                .unwrap_or(value)
        } else if value.starts_with("file://") {
            url::Url::parse(&value)
                .ok()
                .and_then(|url| url.to_file_path().ok())
                .map(|path| path.to_string_lossy().into_owned())
                .unwrap_or(value)
        } else {
            value
        };
        // 作者: long。系统启动参数不可信，只有下载链接和种子文件可填入草稿；限制待确认数量。
        if queue.len() < 200
            && source.len() <= 8192
            && matches!(
                fluxdown_core::detect_protocol(&source),
                fluxdown_core::Protocol::Magnet | fluxdown_core::Protocol::Torrent
            )
            && !queue.contains(&source)
        {
            queue.push(source);
        }
    }
}

#[tauri::command]
pub(crate) fn take_incoming_downloads() -> Vec<String> {
    std::mem::take(&mut *queue().lock().unwrap_or_else(|error| error.into_inner()))
}

#[tauri::command]
pub(crate) fn peek_incoming_downloads() -> Vec<String> {
    queue()
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .clone()
}

#[tauri::command]
pub(crate) fn acknowledge_incoming_downloads(sources: Vec<String>) {
    // 作者: long。只有前端已接收入内存草稿才确认移除；切换弹框或 IPC 失败后仍可重取。
    let confirmed: std::collections::HashSet<_> = sources.into_iter().collect();
    queue()
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .retain(|source| !confirmed.contains(source));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unacknowledged_sources_survive_repeated_reads_and_new_arrivals() {
        let a = "magnet:?xt=urn:btih:1111111111111111111111111111111111111111".to_string();
        let b = "magnet:?xt=urn:btih:2222222222222222222222222222222222222222".to_string();
        accept([a.clone()]);
        let first = peek_incoming_downloads();
        assert!(first.contains(&a));
        assert!(peek_incoming_downloads().contains(&a));
        accept([b.clone()]);
        acknowledge_incoming_downloads(vec![a.clone()]);
        let rest = peek_incoming_downloads();
        assert!(!rest.contains(&a));
        assert!(rest.contains(&b));
        acknowledge_incoming_downloads(vec![b]);
    }
}
