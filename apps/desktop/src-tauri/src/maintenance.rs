use fluxdown_core::{QueueBackup, TaskStore, default_store_path};
use serde_json::{Value, json};

#[tauri::command]
pub(crate) async fn edit_download(
    edit: fluxdown_core::TaskEdit,
) -> Result<fluxdown_core::DownloadTask, String> {
    TaskStore::new(default_store_path())
        .edit_task(edit)
        .await
        .map_err(|error| error.to_string())
}

#[tauri::command]
pub(crate) fn set_total_download_limit(bytes_per_second: Option<u64>) {
    static BUDGET: std::sync::OnceLock<std::sync::Arc<fluxdown_core::bandwidth::BandwidthBudget>> =
        std::sync::OnceLock::new();
    BUDGET
        .get_or_init(|| {
            fluxdown_core::bandwidth::BandwidthBudget::shared(
                &default_store_path().to_string_lossy(),
                bytes_per_second,
            )
        })
        .set_limit(bytes_per_second);
}

#[tauri::command]
pub(crate) fn save_maintenance_export(path: String, content: String) -> Result<(), String> {
    if content.len() > 32 * 1024 * 1024
        || !std::path::Path::new(&path).is_absolute()
        || std::path::Path::new(&path)
            .extension()
            .and_then(|value| value.to_str())
            != Some("json")
    {
        return Err("导出必须为不超过 32 MiB 的 JSON 文件".into());
    }
    publish_export(std::path::Path::new(&path), |file| {
        use std::io::Write;
        file.write_all(content.as_bytes())
    })
    .map_err(|error| error.to_string())
}

fn publish_export(
    path: &std::path::Path,
    write: impl FnOnce(&mut std::fs::File) -> std::io::Result<()>,
) -> std::io::Result<()> {
    // 作者: long。磁盘满或写入失败时只丢弃临时文件；完整同步后无覆盖发布，保护旧备份及同名链接。
    let mut temporary = tempfile::NamedTempFile::new_in(
        path.parent()
            .ok_or_else(|| std::io::Error::other("导出路径缺少父目录"))?,
    )?;
    write(temporary.as_file_mut())?;
    temporary.as_file().sync_all()?;
    temporary
        .persist_noclobber(path)
        .map_err(|error| error.error)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn export_failure_does_not_publish_partial_file_or_replace_existing_backup() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("backup.json");
        assert!(
            publish_export(&path, |file| {
                file.write_all(b"partial")?;
                Err(std::io::Error::other("injected disk failure"))
            })
            .is_err()
        );
        assert!(!path.exists());
        assert_eq!(std::fs::read_dir(root.path()).unwrap().count(), 0);
        save_maintenance_export(path.to_string_lossy().into_owned(), "{}".into()).unwrap();
        assert!(
            save_maintenance_export(path.to_string_lossy().into_owned(), "new".into()).is_err()
        );
        assert_eq!(std::fs::read(&path).unwrap(), b"{}");
    }
}

#[tauri::command]
pub(crate) async fn task_storage(
    id: String,
    delete: bool,
    preview_token: Option<String>,
) -> Result<Value, String> {
    TaskStore::new(default_store_path())
        .task_storage(&id, delete, preview_token.as_deref())
        .await
        .map_err(|error| error.to_string())
}

#[tauri::command]
pub(crate) async fn queue_maintenance(
    action: String,
    backup: Option<QueueBackup>,
    output_dir: Option<String>,
) -> Result<Value, String> {
    let store = TaskStore::new(default_store_path());
    match action.as_str() {
        "export" => serde_json::to_value(
            store
                .export_backup()
                .await
                .map_err(|error| error.to_string())?,
        )
        .map_err(|error| error.to_string()),
        "diagnostics" => store.diagnostics().await.map_err(|error| error.to_string()),
        "preview" => store
            .preview_backup(&backup.ok_or("缺少备份")?)
            .await
            .map_err(|error| error.to_string()),
        "import" => Ok(
            json!({"imported":store.import_backup(backup.ok_or("缺少备份")?,output_dir.filter(|path|!path.is_empty()).map(Into::into)).await.map_err(|error|error.to_string())?}),
        ),
        _ => Err("未知维护操作".into()),
    }
}
