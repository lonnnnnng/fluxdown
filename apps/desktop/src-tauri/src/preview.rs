use fluxdown_core::{CancelToken, hls_variants, torrent_details};
use serde_json::Value;
use std::{
    collections::HashMap,
    sync::{LazyLock, Mutex},
    time::{Duration, Instant},
};
static PREVIEWS: LazyLock<Mutex<HashMap<String, (CancelToken, Instant)>>> =
    LazyLock::new(Default::default);
struct Guard(String);
impl Drop for Guard {
    fn drop(&mut self) {
        PREVIEWS.lock().unwrap().remove(&self.0);
    }
}

#[tauri::command]
pub(crate) fn cancel_metadata_preview(id: String) {
    if id.len() > 128 {
        return;
    }
    let mut previews = PREVIEWS.lock().unwrap();
    previews.retain(|_, (_, at)| at.elapsed() < Duration::from_secs(120));
    if previews.len() >= 64 && !previews.contains_key(&id) {
        return;
    }
    // 作者: long。取消可能先于异步命令调度到达，短期保留取消标记，避免关闭后仍开始网络请求。
    previews
        .entry(id)
        .or_insert_with(|| (CancelToken::default(), Instant::now()))
        .0
        .cancel();
}

#[tauri::command]
pub(crate) async fn metadata_preview(
    id: String,
    kind: String,
    source: String,
    task_id: Option<String>,
) -> Result<Value, String> {
    if id.len() > 128 || source.len() > 8192 {
        return Err("资源解析参数过长".into());
    }
    let cancel = {
        let mut previews = PREVIEWS.lock().unwrap();
        previews.retain(|_, (_, at)| at.elapsed() < Duration::from_secs(120));
        if previews
            .values()
            .filter(|(token, _)| !token.is_cancelled())
            .count()
            >= 4
        {
            return Err("正在解析的资源过多，请稍后重试".into());
        }
        previews
            .entry(id.clone())
            .or_insert_with(|| (CancelToken::default(), Instant::now()))
            .0
            .clone()
    };
    let _guard = Guard(id);
    let cancelled = async {
        while !cancel.is_cancelled() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    };
    let work = async {
        if kind == "hls" {
            serde_json::to_value(hls_variants(&source).await.map_err(|e| e.to_string())?)
                .map_err(|e| e.to_string())
        } else if kind == "torrent" {
            serde_json::to_value(
                torrent_details(&source, task_id.as_deref())
                    .await
                    .map_err(|e| e.to_string())?,
            )
            .map_err(|e| e.to_string())
        } else {
            Err("未知资源预览类型".into())
        }
    };
    tokio::select! {biased; _=cancelled=>Err("已取消资源解析".into()), result=tokio::time::timeout(Duration::from_secs(95),work)=>result.map_err(|_|"资源解析超时".to_string())?}
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn cancelled_preview_never_starts_network_and_releases_registration() {
        let id = "preview-cancel-before-start-test".to_string();
        cancel_metadata_preview(id.clone());
        let result = metadata_preview(
            id.clone(),
            "torrent".into(),
            "magnet:?xt=urn:btih:0123456789012345678901234567890123456789".into(),
            Some("inactive-task".into()),
        )
        .await;
        assert_eq!(result.unwrap_err(), "已取消资源解析");
        assert!(!PREVIEWS.lock().unwrap().contains_key(&id));
    }

    #[tokio::test]
    async fn closing_pending_details_interrupts_network_wait() {
        use tokio::{io::AsyncReadExt, net::TcpListener, sync::oneshot};
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let (started, received) = oneshot::channel();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut request = [0; 1024];
            stream.read(&mut request).await.unwrap();
            let _ = started.send(());
            // 作者: long。服务端停滞时关闭详情也必须释放解析占位，不能等完整的网络超时。
            std::future::pending::<()>().await;
        });
        let id = "preview-cancel-active-test".to_string();
        let worker = tokio::spawn(metadata_preview(
            id.clone(),
            "torrent".into(),
            format!("http://{address}/stalled.torrent"),
            Some("inactive-task".into()),
        ));
        tokio::time::timeout(Duration::from_secs(5), received)
            .await
            .unwrap()
            .unwrap();
        cancel_metadata_preview(id.clone());
        let result = tokio::time::timeout(Duration::from_secs(2), worker)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(result.unwrap_err(), "已取消资源解析");
        assert!(!PREVIEWS.lock().unwrap().contains_key(&id));
        server.abort();
    }
}
