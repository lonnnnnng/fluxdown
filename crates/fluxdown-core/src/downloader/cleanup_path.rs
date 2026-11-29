use std::{
    fs::{File, Metadata},
    io,
    path::{Component, Path},
};

pub(super) fn identity(metadata: &Metadata) -> String {
    let base = format!("{}:{:?}", metadata.len(), metadata.modified());
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        format!("{base}:{}:{}", metadata.dev(), metadata.ino())
    }
    #[cfg(not(unix))]
    {
        base
    }
}

/// 作者: long。删除使用已打开的父目录句柄；即使中间目录被换成链接，也不会重新沿字符串路径删除目录外的文件。
#[cfg(unix)]
pub(super) fn remove(
    root: &Path,
    relative: &Path,
    expected: &str,
    directory: bool,
) -> io::Result<()> {
    use std::{
        ffi::CString,
        os::{
            fd::{AsRawFd, FromRawFd},
            unix::{ffi::OsStrExt, fs::OpenOptionsExt},
        },
    };
    let mut parent = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(root)?;
    let parts = relative.components().collect::<Vec<_>>();
    if parts.is_empty()
        || parts
            .iter()
            .any(|part| !matches!(part, Component::Normal(_)))
    {
        return Err(io::Error::other("非法清理路径"));
    }
    for part in &parts[..parts.len() - 1] {
        let name = CString::new(part.as_os_str().as_bytes())?;
        let fd = unsafe {
            libc::openat(
                parent.as_raw_fd(),
                name.as_ptr(),
                libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            )
        };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        parent = unsafe { File::from_raw_fd(fd) };
    }
    let name = CString::new(parts.last().unwrap().as_os_str().as_bytes())?;
    let fd = unsafe {
        libc::openat(
            parent.as_raw_fd(),
            name.as_ptr(),
            libc::O_RDONLY
                | libc::O_NOFOLLOW
                | libc::O_CLOEXEC
                | if directory {
                    libc::O_DIRECTORY
                } else {
                    libc::O_NONBLOCK
                },
        )
    };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let file = unsafe { File::from_raw_fd(fd) };
    let metadata = file.metadata()?;
    if metadata.is_dir() != directory
        || (!directory && (!metadata.is_file() || identity(&metadata) != expected))
    {
        return Err(io::Error::other("文件已变化，请重新预览"));
    }
    let result = unsafe {
        libc::unlinkat(
            parent.as_raw_fd(),
            name.as_ptr(),
            if directory { libc::AT_REMOVEDIR } else { 0 },
        )
    };
    if result != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(windows)]
pub(super) fn remove(
    root: &Path,
    relative: &Path,
    expected: &str,
    directory: bool,
) -> io::Result<()> {
    use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
    let mut path = root.to_owned();
    let mut guards = Vec::<File>::new();
    for part in relative.parent().unwrap_or(Path::new("")).components() {
        if !matches!(part, Component::Normal(_)) {
            return Err(io::Error::other("非法清理路径"));
        }
        path.push(part);
        // 作者: long。父目录句柄不共享删除权限，阻止清理期间被重命名或换成 junction。
        let guard = std::fs::OpenOptions::new()
            .read(true)
            .share_mode(3)
            .custom_flags(0x02200000)
            .open(&path)?;
        if !guard.metadata()?.is_dir() || guard.metadata()?.file_attributes() & 0x400 != 0 {
            return Err(io::Error::other("拒绝重解析目录"));
        }
        guards.push(guard);
    }
    path.push(
        relative
            .file_name()
            .ok_or_else(|| io::Error::other("非法清理路径"))?,
    );
    let metadata = std::fs::symlink_metadata(&path)?;
    if metadata.file_attributes() & 0x400 != 0
        || metadata.is_dir() != directory
        || (!directory && identity(&metadata) != expected)
    {
        return Err(io::Error::other("文件已变化，请重新预览"));
    }
    if directory {
        std::fs::remove_dir(&path)
    } else {
        std::fs::remove_file(&path)
    }
}
