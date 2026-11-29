use crate::{CancelToken, DownloadError};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex, OnceLock, Weak},
    time::{Duration, Instant},
};

#[derive(Debug)]
pub struct BandwidthBudget {
    state: Mutex<State>,
}
#[derive(Debug)]
struct State {
    limit: Option<u64>,
    available: f64,
    updated: Instant,
}

impl BandwidthBudget {
    pub fn new(limit: Option<u64>) -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(State {
                limit: limit.filter(|v| *v > 0),
                available: 0.0,
                updated: Instant::now(),
            }),
        })
    }
    /// 作者: long。领取已有预算不修改配置，避免后续任务用旧参数覆盖用户刚调整的上限。
    pub fn shared(scope: &str, initial_limit: Option<u64>) -> Arc<Self> {
        static BUDGETS: OnceLock<Mutex<HashMap<String, Weak<BandwidthBudget>>>> = OnceLock::new();
        let mut budgets = BUDGETS.get_or_init(Default::default).lock().unwrap();
        budgets.retain(|_, budget| budget.strong_count() > 0);
        if let Some(budget) = budgets.get(scope).and_then(Weak::upgrade) {
            return budget;
        }
        let budget = Self::new(initial_limit);
        budgets.insert(scope.into(), Arc::downgrade(&budget));
        budget
    }
    pub fn set_limit(&self, limit: Option<u64>) {
        let mut state = self.state.lock().unwrap();
        let limit = limit.filter(|v| *v > 0);
        if state.limit != limit {
            state.limit = limit;
            state.available = 0.0;
            state.updated = Instant::now();
        }
    }
    /// 作者: long。只消耗已有额度，不预订未来数秒带宽；取消或丢弃 Future 不会阻塞其他任务。
    pub fn consume(&self, bytes: u64) -> u64 {
        let mut state = self.state.lock().unwrap();
        let Some(limit) = state.limit else {
            return bytes;
        };
        let now = Instant::now();
        state.available = (state.available
            + now.duration_since(state.updated).as_secs_f64() * limit as f64)
            .min((limit as f64 / 10.0).max(1.0));
        state.updated = now;
        let granted = bytes.min(state.available.floor() as u64);
        state.available -= granted as f64;
        granted
    }
    pub async fn wait(
        &self,
        mut bytes: u64,
        cancel: Option<&CancelToken>,
    ) -> Result<(), DownloadError> {
        while bytes > 0 {
            if cancel.is_some_and(CancelToken::is_cancelled) {
                return Err(DownloadError::Paused);
            }
            bytes -= self.consume(bytes);
            if bytes > 0 {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        }
        Ok(())
    }
    pub fn wait_blocking(
        &self,
        mut bytes: u64,
        cancel: Option<&CancelToken>,
    ) -> Result<(), DownloadError> {
        while bytes > 0 {
            if cancel.is_some_and(CancelToken::is_cancelled) {
                return Err(DownloadError::Paused);
            }
            bytes -= self.consume(bytes);
            if bytes > 0 {
                std::thread::sleep(Duration::from_millis(10));
            }
        }
        Ok(())
    }
}
impl librqbit::limits::DownloadBudget for BandwidthBudget {
    fn acquire(&self, bytes: u32) -> futures_util::future::BoxFuture<'_, anyhow::Result<()>> {
        Box::pin(async move { self.wait(bytes as u64, None).await.map_err(Into::into) })
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn parallel_transfers_share_limit_and_configuration_survives_lookup() {
        let key = uuid::Uuid::new_v4().to_string();
        let budget = BandwidthBudget::shared(&key, Some(1000));
        let started = Instant::now();
        let (a, b) = tokio::join!(budget.wait(100, None), budget.wait(100, None));
        a.unwrap();
        b.unwrap();
        assert!(started.elapsed() >= Duration::from_millis(190));
        budget.set_limit(None);
        BandwidthBudget::shared(&key, Some(1));
        assert_eq!(budget.consume(1000000), 1000000);
    }
    #[tokio::test]
    async fn abort_and_dynamic_limit_do_not_leave_reservations() {
        let budget = BandwidthBudget::new(Some(1000));
        let cloned = budget.clone();
        let handle = tokio::spawn(async move { cloned.wait(1000000, None).await });
        tokio::time::sleep(Duration::from_millis(30)).await;
        handle.abort();
        let _ = handle.await;
        tokio::time::timeout(Duration::from_millis(200), budget.wait(100, None))
            .await
            .unwrap()
            .unwrap();
        let cloned = budget.clone();
        let handle = tokio::spawn(async move { cloned.wait(1000000, None).await });
        budget.set_limit(None);
        tokio::time::timeout(Duration::from_millis(100), handle)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
    }
}
