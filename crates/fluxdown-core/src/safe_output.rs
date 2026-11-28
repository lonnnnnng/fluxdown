use std::fs::{File, OpenOptions};
use std::io;
use std::path::{Component, Path, PathBuf};

pub(crate) fn prepare_parent(root: &Path, target: &Path) -> io::Result<PathBuf> {
    let relative = target
        .strip_prefix(root)
        .map_err(|_| io::Error::new(io::ErrorKind::PermissionDenied, "下载路径超出保存目录"))?;
    if !relative
        .components()
        .all(|part| matches!(part, Component::Normal(_)))
    {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "下载路径包含非法目录",
        ));
    }
    std::fs::create_dir_all(root)?;
    let mut parent = std::fs::canonicalize(root)?;
    // 作者: long。用户选定的根目录可以是系统别名；种子提供的每级子目录必须是真目录，
    // 在创建下一层前检查，避免已有目录链接把新文件和归属标记写到根目录之外。
    for part in relative.parent().unwrap_or(Path::new("")).components() {
        parent.push(part);
        match std::fs::create_dir(&parent) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error),
        }
        let metadata = std::fs::symlink_metadata(&parent)?;
        if !metadata.is_dir() || metadata.file_type().is_symlink() {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "下载子目录是链接或非目录",
            ));
        }
        #[cfg(windows)]
        {
            use std::os::windows::fs::MetadataExt;
            if metadata.file_attributes() & 0x400 != 0 {
                return Err(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    "下载子目录是重解析链接",
                ));
            }
        }
    }
    Ok(parent)
}

// 作者: long。下载目标和旁挂状态不能跟随最终符号链接；先打开再检查句柄，
// 防止检查后被替换的链接把截断操作引向用户的其他文件。
pub(crate) fn open(path: &Path, create: bool, truncate: bool) -> io::Result<File> {
    let mut options = OpenOptions::new();
    options.read(true).write(true).create(create);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        options.custom_flags(0x00200000); // FILE_FLAG_OPEN_REPARSE_POINT
    }
    let file = options.open(path)?;
    let metadata = file.metadata()?;
    if !metadata.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "下载目标不是普通文件",
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if metadata.nlink() > 1 {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "下载目标存在硬链接，拒绝修改",
            ));
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if metadata.file_attributes() & 0x400 != 0 {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "下载目标是重解析链接",
            ));
        }
    }
    if truncate {
        file.set_len(0)?;
    }
    Ok(file)
}

pub(crate) async fn open_async(
    path: &Path,
    create: bool,
    truncate: bool,
) -> io::Result<tokio::fs::File> {
    let path = path.to_path_buf();
    let file = tokio::task::spawn_blocking(move || open(&path, create, truncate))
        .await
        .map_err(io::Error::other)??;
    Ok(tokio::fs::File::from_std(file))
}
