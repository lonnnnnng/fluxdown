use super::*;

#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_hls_variants_async(source: *const c_char) -> *mut c_char {
    let source = cstr_to_string(source);
    preview::start(async move {
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(30),
            fluxdown_core::hls_variants(&source),
        )
        .await;
        match result {
            Ok(value) => value
                .map_err(|error| error.to_string())
                .and_then(|value| serde_json::to_value(value).map_err(|error| error.to_string())),
            Err(_) => Err("读取 HLS 音轨超时".into()),
        }
        .map(|value| json!({"variants":value}))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_bandwidth_reserve(
    store_path: *const c_char,
    payload: *const c_char,
) -> *mut c_char {
    static BUDGETS: OnceLock<
        StdMutex<HashMap<String, Arc<fluxdown_core::bandwidth::BandwidthBudget>>>,
    > = OnceLock::new();
    let scope = cstr_to_string(store_path);
    let output = (|| {
        let value: serde_json::Value =
            serde_json::from_str(&cstr_to_string(payload)).map_err(|error| error.to_string())?;
        let limit = value["limit"].as_u64().filter(|limit| *limit > 0);
        let bytes = value["bytes"].as_u64().unwrap_or(0).min(32 * 1024 * 1024);
        let budget = fluxdown_core::bandwidth::BandwidthBudget::shared(&scope, limit);
        if bytes == 0 {
            budget.set_limit(limit);
        }
        let granted = budget.consume(bytes);
        let mut budgets = BUDGETS.get_or_init(Default::default).lock().unwrap();
        if budgets.len() >= 4 {
            budgets.retain(|key, budget| key == &scope || Arc::strong_count(budget) > 1);
        }
        budgets.insert(scope, budget);
        Ok(json!({"grantedBytes":granted}))
    })();
    string_to_cstr(envelope::<serde_json::Value>(output))
}

#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_maintenance(
    store_path: *const c_char,
    payload: *const c_char,
) -> *mut c_char {
    let path = cstr_to_string(store_path);
    let payload = cstr_to_string(payload);
    let result=runtime().block_on(async {
        // 作者: long。32 MiB 限制属于备份本体，额外预留操作名和目录包装，避免临界合法备份无法恢复。
        if payload.len()>32*1024*1024+65536 {return Err("备份请求过大".into());}
        let value:serde_json::Value=serde_json::from_str(&payload).map_err(|error|error.to_string())?;
        let store=open_store(&path);
        match value["action"].as_str().unwrap_or("") {
            "storage"|"deleteFiles"=>store.task_storage(value["id"].as_str().ok_or("缺少任务ID")?,value["action"]=="deleteFiles",value["previewToken"].as_str()).await.map_err(|error|error.to_string()),
            "export"=>serde_json::to_value(store.export_backup().await.map_err(|error|error.to_string())?).map_err(|error|error.to_string()),
            "diagnostics"=>store.diagnostics().await.map_err(|error|error.to_string()),
            "editTask" => {
                let edit: fluxdown_core::TaskEdit = serde_json::from_value(value["edit"].clone()).map_err(|error|error.to_string())?;
                serde_json::to_value(store.edit_task(edit).await.map_err(|error|error.to_string())?).map_err(|error|error.to_string())
            },
            "preview"=>store.preview_backup(&serde_json::from_value(value["backup"].clone()).map_err(|error|error.to_string())?).await.map_err(|error|error.to_string()),
            "import"=>Ok(json!({"imported":store.import_backup(serde_json::from_value(value["backup"].clone()).map_err(|error|error.to_string())?,value["outputDir"].as_str().filter(|value|!value.is_empty()).map(Into::into)).await.map_err(|error|error.to_string())?})),
            "importMobile"=> {
                let tasks=value["tasks"].as_array().ok_or("缺少移动任务")?.iter().map(task_from_import_payload).collect::<Result<Vec<_>,_>>()?;
                let backup=fluxdown_core::QueueBackup{format:"fluxdown-queue".into(),version:1,tasks};
                Ok(json!({"imported":store.import_backup(backup,value["outputDir"].as_str().filter(|value|!value.is_empty()).map(Into::into)).await.map_err(|error|error.to_string())?}))
            },
            "importMixed" => {
                let backup: fluxdown_core::QueueBackup = serde_json::from_value(value["backup"].clone()).map_err(|error|error.to_string())?;
                let native = value["nativeTasks"].as_array().ok_or("缺少原生任务")?.iter().map(task_from_import_payload).collect::<Result<Vec<_>,_>>()?;
                let mobile = value["mobileTasks"].as_array().ok_or("缺少移动投影任务")?.clone();
                let mobile_path = value["mobileQueuePath"].as_str().ok_or("缺少移动队列路径")?;
                let imported = store.import_mixed_backup(backup, native, value["outputDir"].as_str().filter(|v|!v.is_empty()).map(Into::into), mobile_path.into(), mobile).await.map_err(|error|error.to_string())?;
                Ok(json!({"imported":imported}))
            },
            "recoverRestore" => {
                store.recover_backup_restore().await.map_err(|error|error.to_string())?;
                Ok(json!({"recovered":true}))
            },
            _=>Err("不支持的维护操作".into()),
        }
    });
    string_to_cstr(envelope::<serde_json::Value>(result))
}

#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_operate_many(
    store_path: *const c_char,
    payload: *const c_char,
) -> *mut c_char {
    let path = cstr_to_string(store_path);
    let payload = cstr_to_string(payload);
    let result = runtime().block_on(async {
        let value: serde_json::Value =
            serde_json::from_str(&payload).map_err(|error| error.to_string())?;
        let ids: Vec<String> =
            serde_json::from_value(value["ids"].clone()).map_err(|error| error.to_string())?;
        let action = value["action"].as_str().ok_or("缺少操作名称")?;
        let tasks = open_store(&path)
            .operate_many(&ids, action)
            .await
            .map_err(|error| error.to_string())?;
        serde_json::to_value(tasks).map_err(|error| error.to_string())
    });
    string_to_cstr(envelope::<serde_json::Value>(result))
}

#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_torrent_runtime_details(task_id: *const c_char) -> *mut c_char {
    // 作者: long。仅查询当前执行句柄；详情页轮询不得在任务暂停后重新联网解析 Magnet。
    let id = cstr_to_string(task_id);
    string_to_cstr(envelope(
        fluxdown_core::torrent_details::runtime_details(&id)
            .map(serde_json::to_value)
            .transpose()
            .map_err(|error| error.to_string()),
    ))
}

static SNAPSHOTS: OnceLock<
    Mutex<std::collections::VecDeque<(String, fluxdown_core::QueueSnapshotCache)>>,
> = OnceLock::new();

#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_delta(
    store_path: *const c_char,
    cursor: *const c_char,
) -> *mut c_char {
    let path = cstr_to_string(store_path);
    let cursor = cstr_to_string(cursor);
    let result = runtime().block_on(async {
        let mut snapshots = SNAPSHOTS.get_or_init(Default::default).lock().await;
        let store = open_store(&path);
        store
            .recover_stale_running(std::time::Duration::from_secs(300))
            .await
            .map_err(|error| error.to_string())?;
        let mut cache = snapshots
            .iter()
            .position(|(key, _)| key == &path)
            .and_then(|index| snapshots.remove(index))
            .map(|(_, cache)| cache)
            .unwrap_or_default();
        let result = store
            .delta((!cursor.is_empty()).then_some(cursor.as_str()), &mut cache)
            .await
            .map_err(|error| error.to_string())?;
        // 作者: long。最多保留四个队列的摘要，临时测试/导入路径不能使 FFI 缓存无限增长。
        if snapshots.len() >= 4 {
            snapshots.pop_front();
        }
        snapshots.push_back((path, cache));
        serde_json::to_value(result).map_err(|error| error.to_string())
    });
    string_to_cstr(envelope::<serde_json::Value>(result))
}

#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_queue_remove_many(
    store_path: *const c_char,
    ids_json: *const c_char,
) -> *mut c_char {
    let path = cstr_to_string(store_path);
    let ids = cstr_to_string(ids_json);
    let result = runtime().block_on(async {
        let ids: Vec<String> = serde_json::from_str(&ids).map_err(|error| error.to_string())?;
        if ids.iter().any(|id| id.trim().is_empty()) {
            return Err("任务 ID 不能为空".into());
        }
        open_store(&path)
            .remove_many(&ids)
            .await
            .map_err(|error| error.to_string())?;
        // 作者: long。不存在但已落盘的 tombstone 也属于成功确认，移动端无需永久重试。
        Ok(json!({"acknowledged": ids}))
    });
    string_to_cstr(envelope::<serde_json::Value>(result))
}
