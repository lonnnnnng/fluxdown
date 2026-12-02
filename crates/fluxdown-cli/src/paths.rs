use anyhow::{Result, bail};
use fluxdown_core::{DownloadRequest, DownloadTask, Protocol, detect_protocol};
use std::path::{Path, PathBuf};

pub fn absolute(path: &Path) -> Result<PathBuf> {
    Ok(std::path::absolute(path)?)
}

pub fn source(value: String) -> Result<String> {
    if detect_protocol(&value) == Protocol::Torrent && url::Url::parse(&value).is_err() {
        return Ok(absolute(Path::new(&value))?.to_string_lossy().into_owned());
    }
    Ok(value)
}

pub fn request(value: String, output: PathBuf) -> Result<DownloadRequest> {
    // 作者: long。任务可能由另一个工作目录中的 CLI 执行，入队时就固定本地源和输出路径。
    Ok(DownloadRequest::new(source(value)?, absolute(&output)?))
}

pub fn require_bound(task: &DownloadTask) -> Result<()> {
    if !task.output_dir.is_absolute()
        || (task.protocol == Protocol::Torrent
            && url::Url::parse(&task.source).is_err()
            && !Path::new(&task.source).is_absolute())
    {
        bail!(
            "旧任务 {} 未记录创建时目录；请先执行 bind-paths {} --base-dir <原工作目录>，避免写入错误位置",
            task.id,
            task.id
        );
    }
    Ok(())
}
