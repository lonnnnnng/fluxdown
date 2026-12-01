use crate::{CancelToken, DownloadState, TaskStore};
use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{Arc, Mutex, OnceLock, Weak},
    time::Duration,
};

struct Watch {
    id: String,
    cancel: CancelToken,
    shutdown: CancelToken,
}
pub(super) struct StateObserver {
    watches: Mutex<Vec<Weak<Watch>>>,
}
pub(super) struct Observation {
    _observer: Arc<StateObserver>,
    _watch: Arc<Watch>,
}

impl StateObserver {
    pub fn observe(
        store: TaskStore,
        id: String,
        cancel: CancelToken,
        shutdown: CancelToken,
    ) -> Observation {
        static OBSERVERS: OnceLock<Mutex<HashMap<PathBuf, Weak<StateObserver>>>> = OnceLock::new();
        let mut registry = OBSERVERS.get_or_init(Default::default).lock().unwrap();
        registry.retain(|_, observer| observer.strong_count() > 0);
        let observer = registry
            .get(store.path())
            .and_then(Weak::upgrade)
            .unwrap_or_else(|| {
                let observer = Arc::new(Self {
                    watches: Mutex::new(Vec::new()),
                });
                let weak = Arc::downgrade(&observer);
                registry.insert(store.path().to_path_buf(), weak.clone());
                tokio::spawn(async move {
                    let mut timer = tokio::time::interval(Duration::from_millis(200));
                    loop {
                        timer.tick().await;
                        let Some(observer) = weak.upgrade() else {
                            break;
                        };
                        let watches = {
                            let mut entries = observer.watches.lock().unwrap();
                            entries.retain(|entry| entry.strong_count() > 0);
                            entries.iter().filter_map(Weak::upgrade).collect::<Vec<_>>()
                        };
                        drop(observer);
                        if watches.is_empty() {
                            continue;
                        }
                        // 作者: long。同一队列只读一次状态；注册后才读取，避免旧快照取消刚取得执行权的新任务。
                        let states = store.states().await;
                        for watch in watches {
                            if watch.shutdown.is_cancelled()
                                || states
                                    .as_ref()
                                    .ok()
                                    .and_then(|states| states.get(&watch.id))
                                    != Some(&DownloadState::Running)
                            {
                                watch.cancel.cancel();
                            }
                        }
                    }
                });
                observer
            });
        let watch = Arc::new(Watch {
            id,
            cancel,
            shutdown,
        });
        observer
            .watches
            .lock()
            .unwrap()
            .push(Arc::downgrade(&watch));
        Observation {
            _observer: observer,
            _watch: watch,
        }
    }
}
