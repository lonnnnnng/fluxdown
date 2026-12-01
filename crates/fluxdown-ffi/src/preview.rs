use super::*;
use std::sync::atomic::AtomicBool;

fn cancellations() -> &'static StdMutex<HashMap<String, Arc<AtomicBool>>> {
    static VALUES: OnceLock<StdMutex<HashMap<String, Arc<AtomicBool>>>> = OnceLock::new();
    VALUES.get_or_init(Default::default)
}

pub(crate) fn start(
    work: impl std::future::Future<Output = Result<serde_json::Value, String>> + Send + 'static,
) -> *mut c_char {
    let id = next_async_run_id();
    let cancelled = Arc::new(AtomicBool::new(false));
    {
        let mut active = cancellations().lock().unwrap();
        if active.len() >= 4 {
            return string_to_cstr(envelope::<serde_json::Value>(Err(
                "正在解析的资源过多，请稍后重试".into(),
            )));
        }
        active.insert(id.clone(), cancelled.clone());
    }
    let state = Arc::new(StdMutex::new(AsyncRunState::Running));
    async_runs()
        .lock()
        .unwrap()
        .insert(id.clone(), state.clone());
    let run_id = id.clone();
    runtime().spawn(async move {
        let wait_cancel = async {
            while !cancelled.load(Ordering::Acquire) { tokio::time::sleep(std::time::Duration::from_millis(20)).await; }
        };
        // 作者: long。取消只作用于预览句柄，丢弃解析 Future 会触发 TorrentLifecycle 收尾，不能取消正式下载。
        let result = tokio::select! { biased; _=wait_cancel => Err("已取消资源解析".into()), result=work => result };
        *state.lock().unwrap() = match result { Ok(value)=>AsyncRunState::Finished(value), Err(error)=>AsyncRunState::Failed(error) };
        cancellations().lock().unwrap().remove(&run_id);
        expire_completed_run(&state);
    });
    string_to_cstr(envelope::<serde_json::Value>(Ok(json!({"runId":id}))))
}

#[unsafe(no_mangle)]
pub extern "C" fn fluxdown_preview_cancel(run_id: *const c_char) -> *mut c_char {
    let id = cstr_to_string(run_id);
    let active = cancellations().lock().unwrap();
    if let Some(cancelled) = active.get(&id) {
        cancelled.store(true, Ordering::Release);
    }
    string_to_cstr(envelope::<serde_json::Value>(Ok(
        json!({"cancelRequested":active.contains_key(&id)}),
    )))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cancelling_preview_reaches_terminal_and_releases_capacity() {
        let pointer = start(std::future::pending());
        let value: serde_json::Value =
            serde_json::from_slice(unsafe { CStr::from_ptr(pointer) }.to_bytes()).unwrap();
        fluxdown_string_free(pointer);
        let id = CString::new(value["data"]["runId"].as_str().unwrap()).unwrap();
        fluxdown_string_free(fluxdown_preview_cancel(id.as_ptr()));
        let state = async_runs()
            .lock()
            .unwrap()
            .get(id.to_str().unwrap())
            .unwrap()
            .clone();
        for _ in 0..100 {
            if matches!(*state.lock().unwrap(), AsyncRunState::Failed(_)) {
                assert!(
                    !cancellations()
                        .lock()
                        .unwrap()
                        .contains_key(id.to_str().unwrap())
                );
                fluxdown_string_free(fluxdown_queue_run_forget(id.as_ptr()));
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        panic!("取消预览未完成收尾");
    }
}
