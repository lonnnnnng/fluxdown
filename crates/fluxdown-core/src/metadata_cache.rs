use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, VecDeque},
    sync::{Arc, LazyLock, Mutex, Weak},
    time::{Duration, Instant},
};
use tokio::sync::{Mutex as AsyncMutex, OwnedMutexGuard, Semaphore};

struct Entry {
    key: [u8; 32],
    created: Instant,
    bytes: Vec<u8>,
}
static CACHE: LazyLock<Mutex<VecDeque<Entry>>> = LazyLock::new(Default::default);
static LOCKS: LazyLock<Mutex<HashMap<[u8; 32], Weak<AsyncMutex<()>>>>> =
    LazyLock::new(Default::default);
pub(crate) static SLOTS: Semaphore = Semaphore::const_new(4);
fn key(source: &str) -> [u8; 32] {
    Sha256::digest(source.trim().as_bytes()).into()
}

pub(crate) async fn lock(source: &str) -> OwnedMutexGuard<()> {
    let lock = {
        let mut locks = LOCKS.lock().unwrap();
        locks.retain(|_, entry| entry.strong_count() > 0);
        let key = key(source);
        match locks.get(&key).and_then(Weak::upgrade) {
            Some(value) => value,
            None => {
                let value = Arc::new(AsyncMutex::new(()));
                locks.insert(key, Arc::downgrade(&value));
                value
            }
        }
    };
    lock.lock_owned().await
}

pub(crate) fn get(source: &str) -> Option<Vec<u8>> {
    let mut cache = CACHE.lock().unwrap();
    cache.retain(|entry| entry.created.elapsed() < Duration::from_secs(300));
    let index = cache.iter().position(|entry| entry.key == key(source))?;
    let entry = cache.remove(index)?;
    let result = entry.bytes.clone();
    cache.push_back(entry);
    Some(result)
}

pub(crate) fn put(source: &str, bytes: Vec<u8>) {
    // 作者: long。只有内容寻址的磁力可直接复用；可变 HTTP 地址在缺少远端身份验证时不能缓存为已确认清单。
    if !source.trim().starts_with("magnet:") || bytes.len() > 8 * 1024 * 1024 {
        return;
    }
    let key = key(source);
    let mut cache = CACHE.lock().unwrap();
    cache.retain(|entry| entry.key != key && entry.created.elapsed() < Duration::from_secs(300));
    // 作者: long。预览保存原始种子字节供确认下载复用，最多16份/32MiB/5分钟；缓存键不保存带令牌的URL。
    while cache.len() >= 16
        || cache.iter().map(|entry| entry.bytes.len()).sum::<usize>() + bytes.len()
            > 32 * 1024 * 1024
    {
        cache.pop_front();
    }
    cache.push_back(Entry {
        key,
        created: Instant::now(),
        bytes,
    });
}
