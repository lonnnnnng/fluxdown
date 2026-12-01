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
    use std::io::Write;
    if content.len() > 32 * 1024 * 1024
        || !std::path::Path::new(&path).is_absolute()
        || std::path::Path::new(&path)
            .extension()
            .and_then(|value| value.to_str())
            != Some("json")
    {
        return Err("导出必须为不超过 32 MiB 的 JSON 文件".into());
    }
    // 作者: long。只创建新文件，不覆盖已有下载、符号链接或用户备份；用户可在系统保存框选择另一个名称。
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(path)
        .map_err(|error| error.to_string())?;
    file.write_all(content.as_bytes())
        .and_then(|_| file.sync_all())
        .map_err(|error| error.to_string())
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
