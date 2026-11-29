use super::*;

pub(crate) async fn read_local_torrent(source: &str) -> Result<Vec<u8>, DownloadError> {
    let path = if source.starts_with("file://") {
        Url::parse(source)
            .ok()
            .and_then(|url| url.to_file_path().ok())
            .ok_or_else(|| DownloadError::TorrentSourceUnreadable("无效的本地种子路径".into()))?
    } else {
        PathBuf::from(source)
    };
    let file = File::open(path).await?;
    if !file.metadata().await?.is_file() {
        return Err(DownloadError::TorrentSourceUnreadable(
            "种子来源必须是普通文件".into(),
        ));
    }
    // 作者: long。不能只检查 metadata 长度，读取期间文件仍可能增长；最多分配上限加一个字节。
    let mut bytes = Vec::new();
    file.take(MAX_METADATA_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .await?;
    if bytes.len() > MAX_METADATA_BYTES {
        return Err(DownloadError::TorrentSourceUnreadable(
            "种子文件超过 8 MiB 安全上限".into(),
        ));
    }
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn local_torrent_limit_and_file_url_are_consistent() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("test space.torrent");
        fs::write(&path, b"small").await.unwrap();
        let url = Url::from_file_path(&path).unwrap();
        assert_eq!(read_local_torrent(url.as_str()).await.unwrap(), b"small");
        let file = File::create(&path).await.unwrap();
        file.set_len(MAX_METADATA_BYTES as u64).await.unwrap();
        assert_eq!(
            read_local_torrent(path.to_str().unwrap())
                .await
                .unwrap()
                .len(),
            MAX_METADATA_BYTES
        );
        file.set_len(MAX_METADATA_BYTES as u64 + 1).await.unwrap();
        assert!(
            read_local_torrent(path.to_str().unwrap())
                .await
                .unwrap_err()
                .to_string()
                .contains("8 MiB")
        );
        assert!(
            read_local_torrent(temp.path().to_str().unwrap())
                .await
                .is_err()
        );
    }
}
