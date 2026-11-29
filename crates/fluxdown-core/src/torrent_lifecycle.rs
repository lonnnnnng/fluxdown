use librqbit::{ManagedTorrent, Session};
use std::sync::Arc;

pub(crate) struct TorrentLifecycle {
    session: Option<Arc<Session>>,
    registered: Option<(String, Arc<ManagedTorrent>)>,
    waiter: Option<tokio::task::AbortHandle>,
}

impl TorrentLifecycle {
    pub fn new(session: Arc<Session>) -> Self {
        Self {
            session: Some(session),
            registered: None,
            waiter: None,
        }
    }
    pub fn register(&mut self, id: &str, handle: Arc<ManagedTorrent>) {
        crate::torrent_details::register_runtime_handle(id, handle.clone());
        self.registered = Some((id.into(), handle));
    }
    pub fn set_waiter(&mut self, waiter: tokio::task::AbortHandle) {
        self.waiter = Some(waiter);
    }
    fn detach(&mut self) {
        if let Some(waiter) = self.waiter.take() {
            waiter.abort();
        }
        if let Some((id, handle)) = self.registered.take() {
            crate::torrent_details::unregister_runtime_handle_if_matches(&id, &handle);
        }
    }
    pub async fn stop(&mut self) {
        self.detach();
        // 作者: long。stop 自身被中止时仍保留 session，让 Drop 再次安排清理。
        if let Some(session) = &self.session {
            session.stop().await;
        }
        self.session = None;
    }
}

impl Drop for TorrentLifecycle {
    fn drop(&mut self) {
        self.detach();
        if let Some(session) = self.session.take() {
            session.cancellation_token().cancel();
            // 作者: long。Future abort 不会走普通返回分支；立即移除展示句柄，再由当前 runtime 完成网络异步清理。
            if let Ok(runtime) = tokio::runtime::Handle::try_current() {
                runtime.spawn(async move {
                    session.stop().await;
                });
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn dropping_guard_releases_listener() {
        let temp = tempfile::tempdir().unwrap();
        let probe = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = probe.local_addr().unwrap().port();
        drop(probe);
        let session = Session::new_with_opts(
            temp.path().to_path_buf(),
            librqbit::SessionOptions {
                listen_port_range: Some(port..port + 1),
                disable_dht: true,
                ..Default::default()
            },
        )
        .await
        .unwrap();
        let lifecycle = TorrentLifecycle::new(session.clone());
        assert_eq!(session.tcp_listen_port(), Some(port));
        assert!(std::net::TcpListener::bind(("0.0.0.0", port)).is_err());
        drop(lifecycle);
        drop(session);
        tokio::time::timeout(std::time::Duration::from_secs(3), async {
            loop {
                if std::net::TcpListener::bind(("0.0.0.0", port)).is_ok() {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            }
        })
        .await
        .unwrap();
    }
}
