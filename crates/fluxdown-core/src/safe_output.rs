use std::fs::{File, OpenOptions};
use std::io;
use std::path::Path;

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
