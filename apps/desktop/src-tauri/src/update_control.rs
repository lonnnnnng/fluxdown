use std::sync::atomic::{AtomicU64, Ordering};

// 作者: long。最低位标记安装交接，代次和阶段在同一次 CAS 中仲裁，关闭弹框不能抢在检查后启动安装器。
pub struct UpdateControl(AtomicU64);

impl UpdateControl {
    pub const fn new() -> Self {
        Self(AtomicU64::new(0))
    }

    pub fn begin(&self) -> Result<u64, String> {
        self.0
            .try_update(Ordering::SeqCst, Ordering::SeqCst, |state| {
                (state & 1 == 0).then_some(state.wrapping_add(2))
            })
            .map(|old| old.wrapping_add(2))
            .map_err(|_| "安装器已接管更新，请等待安装完成".into())
    }

    pub fn is_current(&self, generation: u64) -> bool {
        self.0.load(Ordering::SeqCst) == generation
    }

    pub fn cancel(&self) -> bool {
        self.0
            .try_update(Ordering::SeqCst, Ordering::SeqCst, |state| {
                (state & 1 == 0).then_some(state.wrapping_add(2))
            })
            .is_ok()
    }

    pub fn handoff(&self, generation: u64) -> Result<(), String> {
        self.0
            .compare_exchange(
                generation,
                generation | 1,
                Ordering::SeqCst,
                Ordering::SeqCst,
            )
            .map(|_| ())
            .map_err(|_| "已取消更新".into())
    }

    pub fn release_handoff(&self, generation: u64) {
        let _ = self.0.compare_exchange(
            generation | 1,
            generation.wrapping_add(2),
            Ordering::SeqCst,
            Ordering::SeqCst,
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cancel_before_handoff_prevents_launch() {
        let control = UpdateControl::new();
        let generation = control.begin().unwrap();
        assert!(control.cancel());
        assert!(control.handoff(generation).is_err());
    }

    #[test]
    fn installer_handoff_cannot_be_reported_as_cancelled() {
        let control = UpdateControl::new();
        let generation = control.begin().unwrap();
        control.handoff(generation).unwrap();
        assert!(!control.cancel());
        assert!(control.begin().is_err());
        control.release_handoff(generation);
        assert!(control.begin().is_ok());
    }
}
