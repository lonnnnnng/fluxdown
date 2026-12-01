use super::*;
#[path = "cleanup_path.rs"]
mod cleanup_path;

pub(crate) async fn task_storage(
    task: &crate::DownloadTask,
    delete: bool,
    preview_token: Option<&str>,
) -> Result<serde_json::Value, DownloadError> {
    if task.state == crate::DownloadState::Running {
        return Err(std::io::Error::other("请先暂停任务并等待传输停止").into());
    }
    let request = task.request();
    let mut paths = if matches!(task.protocol, Protocol::Torrent | Protocol::Magnet) {
        task.torrent_files
            .iter()
            .filter(|file| {
                task.torrent_file_indices.is_empty()
                    || task.torrent_file_indices.contains(&file.index)
            })
            .map(|file| task.output_dir.join(&file.path))
            .collect::<Vec<_>>()
    } else {
        output_file_candidates_for_request(&request)
    };
    if let Some(path) = &task.completed_output_path {
        if !matches!(task.protocol, Protocol::Torrent | Protocol::Magnet) {
            paths.push(task.output_dir.join(path));
        }
    }
    paths.sort();
    paths.dedup();
    let root = std::fs::canonicalize(&task.output_dir)?;
    let owner = task
        .output_owner
        .clone()
        .unwrap_or_else(|| sha256_bytes(format!("{}\n{}", task.id, task.source)));
    let mut files = Vec::<(PathBuf, u64, String)>::new();
    let mut directories = Vec::new();
    let mut guarded = Vec::new();
    for path in paths {
        if !path.exists() {
            continue;
        }
        let relative = path
            .strip_prefix(&task.output_dir)
            .map_err(|_| std::io::Error::other("路径超出保存目录"))?;
        if relative
            .components()
            .any(|part| !matches!(part, std::path::Component::Normal(_)))
        {
            return Err(std::io::Error::other("路径包含非法层级").into());
        }
        let mut current = root.clone();
        for component in relative.components() {
            current.push(component);
            if std::fs::symlink_metadata(&current)?
                .file_type()
                .is_symlink()
            {
                return Err(std::io::Error::other("拒绝清理链接路径").into());
            }
        }
        let marker = path.parent().unwrap().join(format!(
            ".{}.fluxdown-owner",
            path.file_name().unwrap().to_string_lossy()
        ));
        // 作者: long。只清理具有本任务归属标记的路径，不用“打开文件”的目录兜底结果删除用户目录。
        let mut lock = crate::safe_output::open(&marker, false, false)?;
        if !crate::store::try_lock_store_file(&lock)? {
            return Err(DownloadError::OutputConflict(path.display().to_string()));
        }
        let mut identity = String::new();
        std::io::Read::take(&mut lock, 65).read_to_string(&mut identity)?;
        if identity != owner {
            return Err(DownloadError::OutputConflict(path.display().to_string()));
        }
        guarded.push(lock);
        collect_files(&path, &mut files, &mut directories)?;
        if path.is_file() {
            for sidecar in [http_resume_path(&path), protocol_resume_path(&path)] {
                if sidecar.exists() {
                    let mut bytes = Vec::new();
                    std::io::Read::take(crate::safe_output::open(&sidecar, false, false)?, 65537)
                        .read_to_end(&mut bytes)?;
                    let trusted = bytes.len() <= 65536
                        && serde_json::from_slice::<HttpCheckpoint>(&bytes).is_ok_and(
                            |checkpoint| {
                                checkpoint.source_hash == sha256_bytes(task.source.as_bytes())
                            },
                        );
                    if trusted {
                        collect_files(&sidecar, &mut files, &mut directories)?;
                    }
                }
            }
        }
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));
    files.dedup_by(|a, b| a.0 == b.0);
    directories.sort_by(|a, b| a.0.cmp(&b.0));
    directories.dedup_by(|a, b| a.0 == b.0);
    let token = sha256_bytes(
        serde_json::to_vec(&(task.id.as_str(), task.revision, &files, &directories))
            .map_err(std::io::Error::other)?,
    );
    let report = serde_json::json!({"taskId":task.id,"previewToken":token,"bytes":files.iter().map(|(_,size,_)|size).sum::<u64>(),"files":files.iter().map(|(path,size,_)|serde_json::json!({"path":path,"bytes":size})).collect::<Vec<_>>(),"deleted":delete});
    if delete {
        if preview_token != Some(token.as_str()) {
            return Err(std::io::Error::other("文件清单已变化，请重新预览后确认").into());
        }
        for (path, _, identity) in files {
            cleanup_path::remove(
                &root,
                path.strip_prefix(&task.output_dir).unwrap(),
                &identity,
                false,
            )?;
        }
        directories.sort_by_key(|(path, _)| std::cmp::Reverse(path.components().count()));
        for (path, _) in directories {
            // 作者: long。只删除空目录；用户额外放入的文件保留，清理不递归扩大到整个保存位置。
            let _ = cleanup_path::remove(
                &root,
                path.strip_prefix(&task.output_dir).unwrap(),
                "",
                true,
            );
        }
    }
    drop(guarded);
    Ok(report)
}

fn collect_files(
    path: &Path,
    files: &mut Vec<(PathBuf, u64, String)>,
    directories: &mut Vec<(PathBuf, String)>,
) -> Result<(), std::io::Error> {
    if files.len() > 100000 {
        return Err(std::io::Error::other("文件数量超过安全上限"));
    }
    let metadata = std::fs::symlink_metadata(path)?;
    if metadata.file_type().is_symlink() {
        return Err(std::io::Error::other("缓存包含链接，拒绝清理"));
    }
    if metadata.is_dir() {
        directories.push((path.to_path_buf(), cleanup_path::identity(&metadata)));
        for entry in std::fs::read_dir(path)? {
            let entry = entry?;
            let name = entry.file_name().to_string_lossy().into_owned();
            let segment = name
                .strip_suffix(".ts")
                .or_else(|| name.strip_suffix(".ts.tmp"))
                .is_some_and(|stem| {
                    stem.len() == 8 && stem.bytes().all(|byte| byte.is_ascii_digit())
                });
            let managed_track = ["video", "audio"].iter().any(|stem| {
                [
                    format!("{stem}.ts"),
                    format!("{stem}.mp4"),
                    format!(".{stem}.mp4.ts"),
                    format!(".{stem}.hls-parts"),
                ]
                .iter()
                .any(|base| name == *base || name == format!(".{base}.fluxdown-owner"))
            });
            let managed = segment || name == "manifest.json" || managed_track;
            if managed {
                collect_files(&entry.path(), files, directories)?;
            }
        }
    } else if metadata.is_file() {
        crate::safe_output::open(path, false, false)?;
        files.push((
            path.to_path_buf(),
            metadata.len(),
            cleanup_path::identity(&metadata),
        ));
    } else {
        return Err(std::io::Error::other("拒绝清理特殊文件"));
    }
    Ok(())
}
