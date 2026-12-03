use super::DownloadError;
use std::path::Path;

pub(super) fn check(directory: &Path, required: u64) -> Result<(), DownloadError> {
    // 作者: long。容量查询只是提前预警，虚拟文件系统无法报告时继续依赖真实写入错误。
    if required > 0
        && let Some(available) = available(directory)
        && required > available
    {
        return Err(DownloadError::InsufficientSpace {
            required,
            available,
        });
    }
    Ok(())
}

#[cfg(unix)]
fn available(directory: &Path) -> Option<u64> {
    let stat = rustix::fs::statvfs(directory).ok()?;
    let block = if stat.f_frsize != 0 {
        stat.f_frsize
    } else {
        stat.f_bsize
    };
    Some(stat.f_bavail.saturating_mul(block))
}

#[cfg(windows)]
fn available(directory: &Path) -> Option<u64> {
    use std::{os::windows::ffi::OsStrExt, ptr::null_mut};
    let path: Vec<u16> = directory.as_os_str().encode_wide().chain([0]).collect();
    let mut bytes = 0;
    // 作者: long。使用当前账户允许的空间（含配额），而不是整卷的总空闲容量。
    let ok = unsafe {
        windows_sys::Win32::Storage::FileSystem::GetDiskFreeSpaceExW(
            path.as_ptr(),
            &mut bytes,
            null_mut(),
            null_mut(),
        )
    };
    (ok != 0).then_some(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn accepts_known_capacity_and_reports_shortfall_before_writing() {
        let dir = tempfile::tempdir().unwrap();
        assert!(available(dir.path()).is_some());
        assert!(check(dir.path(), 0).is_ok());
        assert!(matches!(
            check(dir.path(), u64::MAX),
            Err(DownloadError::InsufficientSpace { .. })
        ));
    }
}
