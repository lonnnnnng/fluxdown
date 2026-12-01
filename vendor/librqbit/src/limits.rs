use arc_swap::ArcSwapOption;
use governor::DefaultDirectRateLimiter as RateLimiter;
use governor::Quota;
use serde::Deserialize;
use serde::Serialize;
use std::num::NonZeroU32;
use std::sync::Arc;
use std::sync::RwLock;

// 作者: long。宿主按真实 Peer 请求字节分配跨协议预算，不用显示进度事后估算。
pub trait DownloadBudget: Send + Sync {
    fn acquire(&self, bytes: u32) -> futures::future::BoxFuture<'_, anyhow::Result<()>>;
}

#[derive(Default, Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
pub struct LimitsConfig {
    pub upload_bps: Option<NonZeroU32>,
    pub download_bps: Option<NonZeroU32>,
}

struct Limit(ArcSwapOption<RateLimiter>);

impl Limit {
    fn new_inner(bps: Option<NonZeroU32>) -> Option<Arc<RateLimiter>> {
        let bps = bps?;
        // 作者: long。Peer 每次申请完整的 16 KiB 块；低速只延长补充时间，不能因桶容量较小直接拒绝下载。
        let burst = NonZeroU32::new(bps.get().max(16 * 1024)).unwrap();
        Some(Arc::new(RateLimiter::direct(Quota::per_second(bps).allow_burst(burst))))
    }

    fn new(bps: Option<NonZeroU32>) -> Self {
        Self(ArcSwapOption::new(Self::new_inner(bps)))
    }

    async fn acquire(&self, size: NonZeroU32) -> anyhow::Result<()> {
        let lim = self.0.load().clone();
        if let Some(rl) = lim.as_ref() {
            rl.until_n_ready(size).await?;
        }
        Ok(())
    }

    fn set(&self, limit: Option<NonZeroU32>) {
        let new = Self::new_inner(limit);
        self.0.swap(new);
    }
}

pub struct Limits {
    down: Limit,
    up: Limit,
    download_budget: RwLock<Option<Arc<dyn DownloadBudget>>>,
}

impl Limits {
    pub fn new(config: LimitsConfig) -> Self {
        Self {
            down: Limit::new(config.download_bps),
            up: Limit::new(config.upload_bps),
            download_budget: RwLock::new(None),
        }
    }

    pub async fn prepare_for_upload(&self, len: NonZeroU32) -> anyhow::Result<()> {
        self.up.acquire(len).await
    }

    pub async fn prepare_for_download(&self, len: NonZeroU32) -> anyhow::Result<()> {
        let budget = self.download_budget.read().unwrap().clone();
        let shared = async { if let Some(budget) = budget { budget.acquire(len.get()).await } else { Ok(()) } };
        futures::try_join!(shared, self.down.acquire(len))?;
        Ok(())
    }

    pub fn set_download_budget(&self, budget: Arc<dyn DownloadBudget>) {
        *self.download_budget.write().unwrap() = Some(budget);
    }

    pub fn set_upload_bps(&self, bps: Option<NonZeroU32>) {
        self.up.set(bps);
    }

    pub fn set_download_bps(&self, bps: Option<NonZeroU32>) {
        self.down.set(bps);
    }
}
