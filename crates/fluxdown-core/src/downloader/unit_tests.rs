use super::*;
use crate::TorrentFileMetadata;
use aes::cipher::{BlockEncryptMut, block_padding::Pkcs7};
use std::fs as std_fs;
use std::sync::{
    OnceLock,
    atomic::{AtomicUsize, Ordering as AtomicOrdering},
};
use tokio::net::TcpListener;
use tokio::sync::Mutex as AsyncMutex;

type Aes128CbcEnc = cbc::Encryptor<aes::Aes128>;

#[test]
fn ftps_data_tls_error_carries_guidance() {
    let error = DownloadError::FtpsDataTls {
        source: suppaftp::FtpError::SecureError("bad record".into()),
    };
    let text = error.to_string();
    assert!(text.contains("TLS session reuse"), "unexpected: {text}");
    assert!(text.contains("suppaftp issue #93"), "unexpected: {text}");
}

#[test]
fn ftp_data_errors_stay_transparent_for_plain_ftp() {
    let error = map_ftp_data_error(
        Protocol::Ftp,
        suppaftp::FtpError::SecureError("bad record".into()),
    );
    assert!(matches!(error, DownloadError::Ftp(_)));
    let error = map_ftp_data_error(
        Protocol::Ftps,
        suppaftp::FtpError::SecureError("bad record".into()),
    );
    assert!(matches!(error, DownloadError::FtpsDataTls { .. }));
}

#[test]
fn download_errors_expose_actionable_retry_policy() {
    let storage_full = DownloadError::Io(std::io::Error::from(std::io::ErrorKind::StorageFull));
    assert!(!storage_full.is_retryable());
    assert!(storage_full.user_message().contains("磁盘空间不足"));

    let permission_denied =
        DownloadError::Io(std::io::Error::from(std::io::ErrorKind::PermissionDenied));
    assert!(!permission_denied.is_retryable());
    assert!(permission_denied.user_message().contains("不可写"));

    let incomplete = DownloadError::IncompleteTransfer {
        protocol: Protocol::Ftp,
        expected_bytes: 10,
        actual_bytes: 4,
    };
    assert!(incomplete.is_retryable());
    assert!(incomplete.user_message().contains("4/10"));

    let oversized = DownloadError::IncompleteTransfer {
        protocol: Protocol::Sftp,
        expected_bytes: 4,
        actual_bytes: 10,
    };
    assert!(!oversized.is_retryable());
    assert!(oversized.user_message().contains("本地文件大小异常"));

    let ftp_auth = DownloadError::Ftp(suppaftp::FtpError::UnexpectedResponse(
        suppaftp::types::Response::new(
            suppaftp::Status::NotLoggedIn,
            b"530 Login incorrect".to_vec(),
        ),
    ));
    assert!(!ftp_auth.is_retryable());
    assert!(ftp_auth.user_message().contains("FTP 认证失败"));

    let ftps_tls = DownloadError::FtpsDataTls {
        source: suppaftp::FtpError::SecureError("handshake failed".into()),
    };
    assert!(!ftps_tls.is_retryable());
    assert!(ftps_tls.user_message().contains("暂不兼容"));

    let sftp_auth = DownloadError::Sftp(ssh2::Error::new(
        ssh2::ErrorCode::Session(-18),
        "authentication failed",
    ));
    assert!(!sftp_auth.is_retryable());
    assert!(sftp_auth.user_message().contains("SFTP 认证失败"));

    let smb_timeout = DownloadError::Smb(smb2::Error::Timeout);
    assert!(smb_timeout.is_retryable());
    assert!(smb_timeout.user_message().contains("SMB 连接中断"));

    let smb_auth = DownloadError::Smb(smb2::Error::Auth {
        message: "bad credentials".to_string(),
    });
    assert!(!smb_auth.is_retryable());
    assert!(smb_auth.user_message().contains("SMB 认证失败"));

    let hls_invalid = DownloadError::InvalidM3u8;
    assert!(!hls_invalid.is_retryable());
    assert!(hls_invalid.user_message().contains("HLS 播放列表无效"));

    let no_peer = DownloadError::TorrentStalled {
        downloaded_bytes: 0,
        total_bytes: 10,
        elapsed_secs: 45,
    };
    assert!(no_peer.is_retryable());
    assert!(no_peer.user_message().contains("Peer"));
}

#[test]
fn torrent_output_details_use_single_file_name() {
    let temp_dir = tempfile::tempdir().unwrap();
    let files = vec![PathBuf::from("20260614.mp4")];

    let (output_path, display_name) =
        torrent_output_details(temp_dir.path(), Some("download.torrent"), &files, 1);

    assert_eq!(output_path, temp_dir.path().join("20260614.mp4"));
    assert_eq!(display_name.as_deref(), Some("20260614.mp4"));
}

#[test]
fn torrent_output_details_keeps_selected_multi_file_under_metadata_folder() {
    let temp_dir = tempfile::tempdir().unwrap();
    let files = vec![PathBuf::from("a-selected.bin")];

    let (output_path, display_name) =
        torrent_output_details(temp_dir.path(), Some("bundle"), &files, 2);

    assert_eq!(output_path, temp_dir.path().join("bundle/a-selected.bin"));
    assert_eq!(display_name.as_deref(), Some("a-selected.bin"));
}

#[test]
fn torrent_output_details_use_common_top_level_folder() {
    let temp_dir = tempfile::tempdir().unwrap();
    let root = temp_dir.path().join("20260614_bundle");
    std_fs::create_dir_all(&root).unwrap();
    let files = vec![
        PathBuf::from("20260614_bundle/20260614.mp4"),
        PathBuf::from("20260614_bundle/readme.txt"),
    ];

    let (output_path, display_name) =
        torrent_output_details(temp_dir.path(), Some("metadata-name"), &files, files.len());

    assert_eq!(output_path, root);
    assert_eq!(display_name.as_deref(), Some("20260614_bundle"));
}

#[test]
fn torrent_output_details_fall_back_to_metadata_name_without_common_root() {
    let temp_dir = tempfile::tempdir().unwrap();
    let files = vec![PathBuf::from("video.mp4"), PathBuf::from("readme.txt")];

    let (output_path, display_name) =
        torrent_output_details(temp_dir.path(), Some("loose-files"), &files, files.len());

    assert_eq!(output_path, temp_dir.path());
    assert_eq!(display_name.as_deref(), Some("loose-files"));
}

#[test]
fn torrent_output_details_use_existing_metadata_folder_without_common_root() {
    let temp_dir = tempfile::tempdir().unwrap();
    let metadata_dir = temp_dir.path().join("loose-files");
    std_fs::create_dir_all(&metadata_dir).unwrap();
    let files = vec![PathBuf::from("video.mp4"), PathBuf::from("readme.txt")];

    let (output_path, display_name) =
        torrent_output_details(temp_dir.path(), Some("loose-files"), &files, files.len());

    assert_eq!(output_path, metadata_dir);
    assert_eq!(display_name.as_deref(), Some("loose-files"));
}

#[test]
fn torrent_progress_only_counts_confirmed_files() {
    let mut request = DownloadRequest::new("magnet:?xt=urn:btih:test", "/tmp");
    request.torrent_file_indices = vec![1, 1];
    request.torrent_files = vec![
        TorrentFileMetadata {
            index: 0,
            path: "bundle/skipped.txt".to_string(),
            name: "skipped.txt".to_string(),
            size: 21,
            is_streamable: false,
        },
        TorrentFileMetadata {
            index: 1,
            path: "bundle/selected.txt".to_string(),
            name: "selected.txt".to_string(),
            size: 22,
            is_streamable: false,
        },
    ];

    let (downloaded, total) = torrent_progress_for_request(&request, &[21, 11], 32, 43, false);
    assert_eq!((downloaded, total), (11, 22));
}

#[test]
fn torrent_progress_preserves_whole_resource_without_selection() {
    let request = DownloadRequest::new("magnet:?xt=urn:btih:test", "/tmp");
    assert_eq!(
        torrent_progress_for_request(&request, &[21, 22], 43, 43, false),
        (43, 43)
    );
}

#[test]
fn torrent_initializing_progress_never_counts_piece_checking_as_downloaded() {
    let request = DownloadRequest::new("magnet:?xt=urn:btih:test", "/tmp");
    assert_eq!(
        torrent_progress_for_request(&request, &[], 43, 43, true),
        (0, 43)
    );
}

#[test]
fn parses_ftp_download_specs() {
    let url = Url::parse("ftp://user:p%40ss@example.com:2121/pub/releases/file%20one.bin").unwrap();
    let spec = FtpDownloadSpec::from_url(&url, None).unwrap();

    assert_eq!(spec.address, "example.com:2121");
    assert_eq!(spec.username, "user");
    assert_eq!(spec.password, "p@ss");
    assert_eq!(spec.remote_path, "pub/releases/file one.bin");
    assert_eq!(spec.file_name, "file one.bin");
    assert!(!spec.allow_bad_certificate);
}

#[test]
fn sanitizes_inferred_and_requested_file_names() {
    let http_url = Url::parse("https://example.com/files/bad%2Fname%3F.bin").unwrap();
    assert_eq!(infer_file_name(&http_url, "download.bin"), "bad_name_.bin");

    let ftp_url = Url::parse("ftp://example.com/pub/bad%2Fname.bin").unwrap();
    let ftp_spec =
        FtpDownloadSpec::from_url(&ftp_url, Some("../custom:name.bin".to_string())).unwrap();
    assert_eq!(ftp_spec.file_name, "_custom_name.bin");

    let hls_request = DownloadRequest {
        source: "https://example.com/live/index.m3u8".to_string(),
        output_owner: None,
        scheduled_at_ms: None,
        output_dir: PathBuf::from("/tmp/fluxdown"),
        file_name: Some("../movie:name.m3u8".to_string()),
        credential_ref: None,
        expected_sha256: None,
        torrent_file_indices: Vec::new(),
        torrent_name: None,
        torrent_files: Vec::new(),
        speed_limit_mbps: None,
        hls_variant_index: None,
        hls_keep_transport_stream: None,
        hls_audio_language: None,
        task_id: None,
    };
    let candidates = output_file_candidates_for_request(&hls_request);
    assert!(candidates.contains(&PathBuf::from("/tmp/fluxdown/_movie_name.mp4")));
}

#[test]
fn uses_anonymous_ftp_defaults_and_requested_name() {
    let url = Url::parse("ftp://example.com/pub/file.bin").unwrap();
    let spec = FtpDownloadSpec::from_url(&url, Some("renamed.bin".to_string())).unwrap();

    assert_eq!(spec.address, "example.com:21");
    assert_eq!(spec.host, "example.com");
    assert_eq!(spec.username, "anonymous");
    assert_eq!(spec.password, "anonymous@");
    assert_eq!(spec.remote_path, "pub/file.bin");
    assert_eq!(spec.file_name, "renamed.bin");
    assert!(!spec.implicit_tls);
}

#[test]
fn parses_ftps_download_specs() {
    let url = Url::parse("ftps://example.com/pub/file.bin").unwrap();
    let spec = FtpDownloadSpec::from_url(&url, None).unwrap();

    assert_eq!(spec.address, "example.com:990");
    assert_eq!(spec.host, "example.com");
    assert_eq!(spec.file_name, "file.bin");
    assert!(spec.implicit_tls);
    assert!(!spec.allow_bad_certificate);
}

#[test]
fn parses_local_ftps_bad_certificate_opt_in() {
    let url = Url::parse("ftps://user:pass@127.0.0.1:2121/pub/file.bin?allowBadCertificate=true")
        .unwrap();
    let spec = FtpDownloadSpec::from_url(&url, None).unwrap();

    assert_eq!(spec.address, "127.0.0.1:2121");
    assert!(!spec.implicit_tls);
    assert!(spec.allow_bad_certificate);
}

#[test]
fn protocol_specs_keep_local_file_names_inside_output_dir() {
    let ftp_url = Url::parse("ftp://example.com/pub/bad%2Fname.bin").unwrap();
    let sftp_url = Url::parse("sftp://user:pass@example.com/pub/%2Fescape.bin").unwrap();
    let smb_url = Url::parse("smb://nas/Share/path/bad%5Cname?.bin").unwrap();

    assert_eq!(
        FtpDownloadSpec::from_url(&ftp_url, None).unwrap().file_name,
        "bad_name.bin"
    );
    assert_eq!(
        SftpDownloadSpec::from_url(&sftp_url, None)
            .unwrap()
            .file_name,
        "_escape.bin"
    );
    assert_eq!(
        SmbDownloadSpec::from_url(&smb_url, None).unwrap().file_name,
        "bad_name"
    );
}

#[test]
fn parses_sftp_download_specs() {
    let url =
        Url::parse("sftp://user:p%40ss@example.com:2222/pub/releases/file%20one.bin").unwrap();
    let spec = SftpDownloadSpec::from_url(&url, None).unwrap();

    assert_eq!(spec.address, "example.com:2222");
    assert_eq!(spec.username, "user");
    assert_eq!(spec.password.as_deref(), Some("p@ss"));
    assert_eq!(spec.remote_path, "pub/releases/file one.bin");
    assert_eq!(spec.file_name, "file one.bin");
}

#[test]
fn parses_sftp_download_spec_without_password_for_ssh_agent() {
    let url = Url::parse("sftp://agent@example.com/pub/releases/file.bin").unwrap();
    let spec = SftpDownloadSpec::from_url(&url, None).unwrap();

    assert_eq!(spec.username, "agent");
    assert_eq!(spec.password, None);
    assert_eq!(spec.remote_path, "pub/releases/file.bin");
}

#[test]
fn sftp_known_hosts_option_keeps_non_empty_path_and_drops_empty_path() {
    let path = PathBuf::from("/tmp/fluxdown-known-hosts");
    let options = DownloadOptions::default().with_sftp_known_hosts(Some(path.clone()));
    assert_eq!(options.sftp_known_hosts, Some(path));

    let empty = DownloadOptions::default().with_sftp_known_hosts(Some(PathBuf::new()));
    assert_eq!(empty.sftp_known_hosts, None);
}

#[test]
fn missing_sftp_known_hosts_is_a_non_retryable_host_key_error() {
    let spec = SftpDownloadSpec::from_url(
        &Url::parse("sftp://user:pass@example.com:2222/pub/file.bin").unwrap(),
        None,
    )
    .unwrap();
    let session = SshSession::new().expect("create SSH session for preflight check");
    let missing = tempfile::tempdir()
        .unwrap()
        .path()
        .join("missing-known-hosts");

    let error = verify_sftp_host_key(&session, &spec.host, spec.port, &missing).unwrap_err();
    assert!(matches!(
        error,
        DownloadError::SftpHostKeyVerification { .. }
    ));
    assert!(!error.is_retryable());
    assert!(error.user_message().contains("known_hosts"));
}

#[test]
fn sftp_host_key_mismatch_is_not_automatically_retried() {
    let error = DownloadError::SftpHostKeyVerification {
        message: "known_hosts 中的主机密钥与服务端不一致".to_string(),
    };
    assert!(!error.is_retryable());
    assert!(error.user_message().contains("主机身份校验失败"));
}

#[test]
fn parses_smb_download_specs() {
    let url = Url::parse(
            "smb://DOMAIN%5Cuser:p%40ss@nas.example.com:1445/Media/Shows/file%20one.mkv?domain=WORKGROUP",
        )
        .unwrap();
    let spec = SmbDownloadSpec::from_url(&url, None).unwrap();

    assert_eq!(spec.address, "nas.example.com:1445");
    assert_eq!(spec.username, "DOMAIN\\user");
    assert_eq!(spec.password, "p@ss");
    assert_eq!(spec.domain, "WORKGROUP");
    assert_eq!(spec.share, "Media");
    assert_eq!(spec.remote_path, "Shows/file one.mkv");
    assert_eq!(spec.file_name, "file one.mkv");
}

#[test]
fn parses_smb_requested_file_name_and_ipv6_address() {
    let url = Url::parse("smb://[2001:db8::1]/Share/path/file.bin").unwrap();
    let spec = SmbDownloadSpec::from_url(&url, Some("renamed.bin".to_string())).unwrap();

    assert_eq!(spec.address, "[2001:db8::1]:445");
    assert_eq!(spec.file_name, "renamed.bin");
    assert_eq!(spec.remote_path, "path/file.bin");
}

#[test]
fn rejects_smb_urls_without_share_and_path() {
    let url = Url::parse("smb://nas/Media").unwrap();
    assert!(SmbDownloadSpec::from_url(&url, None).is_err());
}

#[tokio::test]
async fn accepts_magnet_sources_for_builtin_torrent_engine() {
    let add = torrent_source(
        "magnet:?xt=urn:btih:0123456789012345678901234567890123456789",
        Protocol::Magnet,
    )
    .await
    .unwrap();

    assert!(matches!(add, AddTorrent::Url(_)));
}

#[tokio::test]
async fn reads_http_torrent_into_bytes_before_session_add() {
    // 作者: long
    // 这个回归用例锁定远程种子的加载边界：HTTP 地址必须先读取为字节，
    // 这样正式 session 才会和本地种子走同一条 from_bytes 路径并正常 announce。
    const TORRENT: &[u8] =
        b"d8:announce31:http://tracker.example/announce4:infod4:name4:demoe6:lengthi3eee";
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/fixture.torrent", server.local_addr().unwrap());
    let server_task = tokio::spawn(async move {
        let (mut stream, _) = server.accept().await.unwrap();
        let mut request = [0_u8; 2048];
        let _ = stream.read(&mut request).await.unwrap();
        let header = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nContent-Type: application/x-bittorrent\r\nConnection: close\r\n\r\n",
            TORRENT.len()
        );
        stream.write_all(header.as_bytes()).await.unwrap();
        stream.write_all(TORRENT).await.unwrap();
    });

    let add = torrent_source(&source, Protocol::Torrent).await.unwrap();
    assert!(matches!(add, AddTorrent::TorrentFileBytes(_)));
    server_task.await.unwrap();
}

#[tokio::test]
async fn runs_ed2k_cli_backend_when_available() {
    static PATH_LOCK: OnceLock<AsyncMutex<()>> = OnceLock::new();
    let _guard = PATH_LOCK.get_or_init(|| AsyncMutex::new(())).lock().await;
    let temp_dir = tempfile::tempdir().unwrap();
    let log_path = temp_dir.path().join("ed2k-args.log");
    let command_path = fake_ed2k_command(temp_dir.path(), &log_path);
    let original_path = std::env::var_os("PATH").unwrap_or_default();
    let mut paths = vec![temp_dir.path().to_path_buf()];
    paths.extend(std::env::split_paths(&original_path));
    let test_path = std::env::join_paths(paths).unwrap();
    unsafe {
        std::env::set_var("PATH", test_path);
    }

    let summary = DownloadEngine::new()
        .download(DownloadRequest::new(
            "ed2k://|file|example.iso|123|ABCDEF|/",
            temp_dir.path(),
        ))
        .await
        .unwrap();

    unsafe {
        std::env::set_var("PATH", original_path);
    }

    assert_eq!(summary.backend, Backend::Amule);
    assert_eq!(summary.output_path, temp_dir.path());
    assert_eq!(
        std_fs::read_to_string(log_path).unwrap(),
        "ed2k://|file|example.iso|123|ABCDEF|/\n"
    );
    assert!(command_path.exists());
}

#[cfg(unix)]
fn fake_ed2k_command(dir: &Path, log_path: &Path) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;

    let path = dir.join("ed2k");
    std_fs::write(
            &path,
            format!("#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then exit 0; fi\nprintf '%s\\n' \"$1\" > '{}'\n", log_path.display()),
        )
        .unwrap();
    std_fs::set_permissions(&path, std_fs::Permissions::from_mode(0o755)).unwrap();
    path
}

#[cfg(windows)]
fn fake_ed2k_command(dir: &Path, log_path: &Path) -> PathBuf {
    let source_path = dir.join("ed2k-fake.rs");
    let path = dir.join("ed2k.exe");
    let log_literal = format!("{:?}", log_path.display().to_string());
    std_fs::write(
        &source_path,
        format!(
            r#"
fn main() {{
    let first = match std::env::args().nth(1) {{
        Some(arg) => arg,
        None => std::process::exit(1),
    }};

    if first == "--version" {{
        return;
    }}

    std::fs::write({log_literal}, format!("{{first}}\n")).unwrap();
}}
"#
        ),
    )
    .unwrap();
    let output = std::process::Command::new("rustc")
        .arg(&source_path)
        .arg("-o")
        .arg(&path)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "failed to build fake ed2k command: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    path
}

#[test]
fn detects_bad_certificate_opt_in_case_insensitively() {
    let url = Url::parse("https://127.0.0.1/file.txt?allowBadCertificate=TRUE").unwrap();

    assert!(allows_bad_certificate(&url));
}

#[test]
fn maps_webdav_urls_to_http_urls() {
    assert_eq!(
        webdav_http_url("webdav://cloud.example.com/remote.php/dav/files/a.zip").unwrap(),
        "http://cloud.example.com/remote.php/dav/files/a.zip",
    );
    assert_eq!(
        webdav_http_url("webdavs://user:pass@cloud.example.com/files/a.zip?download=1").unwrap(),
        "https://user:pass@cloud.example.com/files/a.zip?download=1",
    );
}

#[test]
fn extracts_url_credentials_for_basic_auth() {
    let mut url = Url::parse("https://user:p%40ss@example.com/file.bin").unwrap();
    let credentials = url_credentials(&mut url).unwrap();

    assert_eq!(
        credentials,
        Some(("user".to_string(), Some("p@ss".to_string())))
    );
    assert_eq!(url.as_str(), "https://example.com/file.bin");
}

#[test]
fn runtime_mobile_credential_is_injected_without_serializing_secret_options() {
    let mut request = DownloadRequest::new("https://example.com/private.bin", "/tmp");
    request.credential_ref = Some("office-http".to_string());
    let credential = StoredCredential {
        username: "alice".to_string(),
        password: "secret-pass".to_string(),
    };
    let resolved = request_with_credentials(request, Some(&credential)).unwrap();
    assert!(resolved.source.contains("alice"));
    assert!(resolved.source.contains("secret-pass"));

    let options = DownloadOptions::default().with_runtime_credential(Some(credential));
    let serialized = serde_json::to_string(&options).unwrap();
    assert!(!serialized.contains("secret-pass"));
}

#[test]
fn credential_reference_rejects_url_credentials_before_keyring_lookup() {
    let mut request = DownloadRequest::new("https://user:password@example.com/private.bin", "/tmp");
    request.credential_ref = Some("office-http".to_string());

    let error = request_with_credentials(request, None).unwrap_err();

    assert!(matches!(error, DownloadError::CredentialConflict));
    assert!(!error.is_retryable());
    assert!(error.user_message().contains("不能同时使用凭据引用"));
    assert!(!error.user_message().contains("password"));
}

#[test]
fn credential_reference_rejects_unsupported_protocol_before_keyring_lookup() {
    let mut request = DownloadRequest::new("magnet:?xt=urn:btih:abc", "/tmp");
    request.credential_ref = Some("office-http".to_string());

    let error = request_with_credentials(request, None).unwrap_err();

    assert!(matches!(
        error,
        DownloadError::CredentialUnsupportedProtocol(Protocol::Magnet)
    ));
    assert!(!error.is_retryable());
    assert!(error.user_message().contains("MAGNET 协议"));
}

#[test]
fn invalid_credential_reference_is_non_retryable_and_redacted() {
    let mut request = DownloadRequest::new("https://example.com/private.bin", "/tmp");
    request.credential_ref = Some("   ".to_string());

    let error = request_with_credentials(request, None).unwrap_err();

    assert!(matches!(error, DownloadError::CredentialUnavailable { .. }));
    assert!(!error.is_retryable());
    assert!(error.user_message().contains("下载凭据不可用"));
    assert!(!error.user_message().contains("office"));
}

#[tokio::test]
async fn speed_limiter_paces_initial_chunk() {
    let limiter = DownloadSpeedLimiter::new(Some(256 * 1024));
    let started = Instant::now();

    limiter.wait_with_cancel(64 * 1024, None).await.unwrap();

    assert!(started.elapsed() >= Duration::from_millis(220));
}

#[tokio::test]
async fn speed_limiter_wait_can_be_cancelled() {
    let limiter = DownloadSpeedLimiter::new(Some(256 * 1024));
    let cancel = CancelToken::default();
    let cancel_after_delay = cancel.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(50)).await;
        cancel_after_delay.cancel();
    });

    let result = tokio::time::timeout(
        Duration::from_secs(1),
        limiter.wait_with_cancel(512 * 1024, Some(&cancel)),
    )
    .await
    .expect("cancelled limiter wait should return promptly");

    assert!(matches!(result, Err(DownloadError::Paused)));
}

#[tokio::test]
async fn downloads_http_ranges_when_threads_requested() {
    let payload = Arc::new(
        (0..(256 * 1024))
            .map(|index| (index % 251) as u8)
            .collect::<Vec<_>>(),
    );
    let range_hits = Arc::new(AtomicUsize::new(0));
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/payload.bin", server.local_addr().unwrap());
    let server_payload = Arc::clone(&payload);
    let server_range_hits = Arc::clone(&range_hits);
    let server_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = server.accept().await else {
                return;
            };
            let payload = Arc::clone(&server_payload);
            let range_hits = Arc::clone(&server_range_hits);
            tokio::spawn(async move {
                let mut buffer = [0; 2048];
                let Ok(read) = stream.read(&mut buffer).await else {
                    return;
                };
                let request = String::from_utf8_lossy(&buffer[..read]);
                let method = request
                    .lines()
                    .next()
                    .and_then(|line| line.split_whitespace().next())
                    .unwrap_or("GET");

                if method == "HEAD" {
                    let header = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\nETag: \"fixture-v1\"\r\nConnection: close\r\n\r\n",
                        payload.len()
                    );
                    let _ = stream.write_all(header.as_bytes()).await;
                    let _ = stream.shutdown().await;
                    return;
                }

                let (status, extra_header, body) =
                    if let Some((start, end)) = requested_range(&request) {
                        range_hits.fetch_add(1, AtomicOrdering::SeqCst);
                        let body = payload[start..=end].to_vec();
                        (
                            "206 Partial Content",
                            format!("Content-Range: bytes {start}-{end}/{}\r\n", payload.len()),
                            body,
                        )
                    } else {
                        ("200 OK", String::new(), payload.to_vec())
                    };
                let header = format!(
                    "HTTP/1.1 {status}\r\nContent-Length: {}\r\n{extra_header}ETag: \"fixture-v1\"\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = stream.write_all(header.as_bytes()).await;
                let _ = stream.write_all(&body).await;
                let _ = stream.shutdown().await;
            });
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let summary = DownloadEngine::new()
        .download_with_options(
            DownloadRequest::new(source, temp_dir.path()),
            DownloadOptions::new(4, None),
        )
        .await
        .unwrap();

    assert_eq!(summary.bytes_written, payload.len() as u64);
    assert_eq!(
        fs::read(temp_dir.path().join("payload.bin")).await.unwrap(),
        payload.as_slice(),
    );
    assert!(range_hits.load(AtomicOrdering::SeqCst) >= 2);
    server_task.abort();
}

#[tokio::test]
async fn failed_http_range_download_does_not_poison_retry() {
    let payload = Arc::new(
        (0..(128 * 1024))
            .map(|index| (index % 197) as u8)
            .collect::<Vec<_>>(),
    );
    let failed_ranges = Arc::new(AtomicUsize::new(0));
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/payload.bin", server.local_addr().unwrap());
    let server_payload = Arc::clone(&payload);
    let server_failed_ranges = Arc::clone(&failed_ranges);
    let server_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = server.accept().await else {
                return;
            };
            let payload = Arc::clone(&server_payload);
            let failed_ranges = Arc::clone(&server_failed_ranges);
            tokio::spawn(async move {
                let mut buffer = [0; 2048];
                let Ok(read) = stream.read(&mut buffer).await else {
                    return;
                };
                let request = String::from_utf8_lossy(&buffer[..read]);
                let method = request
                    .lines()
                    .next()
                    .and_then(|line| line.split_whitespace().next())
                    .unwrap_or("GET");

                if method == "HEAD" {
                    let header = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\nETag: \"fixture-v1\"\r\nConnection: close\r\n\r\n",
                        payload.len()
                    );
                    let _ = stream.write_all(header.as_bytes()).await;
                    let _ = stream.shutdown().await;
                    return;
                }

                let Some((start, end)) = requested_range(&request) else {
                    let header = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nETag: \"fixture-v1\"\r\nConnection: close\r\n\r\n";
                    let _ = stream.write_all(header.as_bytes()).await;
                    let _ = stream.shutdown().await;
                    return;
                };
                let mut body = payload[start..=end].to_vec();
                if failed_ranges.fetch_add(1, AtomicOrdering::SeqCst) == 0 {
                    body.truncate(body.len().saturating_sub(8));
                }
                let header = format!(
                    "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {start}-{end}/{}\r\nAccept-Ranges: bytes\r\nETag: \"fixture-v1\"\r\nConnection: close\r\n\r\n",
                    body.len(),
                    payload.len()
                );
                let _ = stream.write_all(header.as_bytes()).await;
                let _ = stream.write_all(&body).await;
                let _ = stream.shutdown().await;
            });
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let request = DownloadRequest::new(source, temp_dir.path());
    let first = DownloadEngine::new()
        .download_with_options(request.clone(), DownloadOptions::new(4, None))
        .await;

    assert!(first.is_err());
    assert!(!temp_dir.path().join("payload.bin").exists());
    assert!(!range_temp_output_path(&temp_dir.path().join("payload.bin")).exists());

    let summary = DownloadEngine::new()
        .download_with_options(request, DownloadOptions::new(4, None))
        .await
        .unwrap();

    assert_eq!(summary.bytes_written, payload.len() as u64);
    assert_eq!(
        fs::read(temp_dir.path().join("payload.bin")).await.unwrap(),
        payload.as_slice(),
    );
    server_task.abort();
}

fn requested_range(request: &str) -> Option<(usize, usize)> {
    let range = request.lines().find_map(|line| {
        let (name, value) = line.split_once(':')?;
        if name.eq_ignore_ascii_case("range") {
            Some(value.trim())
        } else {
            None
        }
    })?;
    let value = range.strip_prefix("bytes=")?;
    let (start, end) = value.split_once('-')?;
    Some((start.parse().ok()?, end.parse().ok()?))
}

#[test]
fn parses_explicit_hls_iv() {
    let iv = parse_hls_hex_iv("0x0000000000000000000000000000000f").unwrap();

    assert_eq!(iv, [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 15]);
}

#[test]
fn derives_hls_iv_from_media_sequence() {
    assert_eq!(
        hls_sequence_iv(258),
        [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2],
    );
}

#[test]
fn decrypts_hls_aes128_segments() {
    let key = *b"0123456789abcdef";
    let iv = hls_sequence_iv(7);
    let plain = b"clear transport stream bytes";
    let ciphertext =
        Aes128CbcEnc::new(&key.into(), &iv.into()).encrypt_padded_vec_mut::<Pkcs7>(plain);
    let allocation = ciphertext.as_ptr();

    let decrypted = decrypt_hls_aes128(ciphertext, key, iv).unwrap();

    assert_eq!(decrypted, plain);
    assert_eq!(decrypted.as_ptr(), allocation);
}

#[tokio::test]
async fn plaintext_hls_keeps_download_buffer() {
    let bytes = vec![7_u8; 1024];
    let allocation = bytes.as_ptr();
    let decoded = DownloadEngine::new()
        .decode_hls_segment(
            &Url::parse("https://example.test/index.m3u8").unwrap(),
            None,
            bytes,
            0,
            &HlsKeyCache::default(),
        )
        .await
        .unwrap();
    assert_eq!(decoded.as_ptr(), allocation);
    assert_eq!(decoded, vec![7_u8; 1024]);
}

#[test]
fn hls_complete_download_excludes_trick_tracks_and_unfinished_event() {
    let m3u8_rs::Playlist::MasterPlaylist(master) = m3u8_rs::parse_playlist_res(b"#EXTM3U\n#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=8,URI=\"trick.m3u8\"\n#EXT-X-STREAM-INF:BANDWIDTH=100\nmovie.m3u8\n").unwrap() else { panic!() };
    assert_eq!(
        playable_variants(&master)
            .map(|(i, _)| i)
            .collect::<Vec<_>>(),
        [1]
    );
    assert_eq!(select_hls_variant(&master, None).unwrap().uri, "movie.m3u8");
    assert_eq!(
        select_hls_variant(&master, Some(1)).unwrap().uri,
        "movie.m3u8"
    );
    assert!(select_hls_variant(&master, Some(0)).is_err());
    let m3u8_rs::Playlist::MediaPlaylist(media) =
        m3u8_rs::parse_playlist_res(b"#EXTM3U\n#EXT-X-PLAYLIST-TYPE:EVENT\n#EXTINF:1,\na.ts\n")
            .unwrap()
    else {
        panic!()
    };
    assert!(matches!(
        ensure_hls_media_has_segments(&media, false),
        Err(DownloadError::UnfinishedHls)
    ));
    assert!(ensure_hls_media_has_segments(&media, true).is_ok());
}

#[test]
fn rejects_empty_hls_media_playlist() {
    let playlist = m3u8_rs::parse_playlist_res(b"#EXTM3U\n#EXT-X-ENDLIST\n").unwrap();
    let m3u8_rs::Playlist::MediaPlaylist(media) = playlist else {
        panic!("expected media playlist");
    };

    assert!(matches!(
        ensure_hls_media_has_segments(&media, false),
        Err(DownloadError::InvalidM3u8)
    ));
}

#[test]
fn torrent_session_options_enable_peer_listener() {
    let options = torrent_session_options(Some(1024));

    assert_eq!(
        options.listen_port_range,
        Some(TORRENT_LISTEN_PORT_START..TORRENT_LISTEN_PORT_END)
    );
    assert!(options.disable_dht_persistence);
    assert!(options.ratelimits.download_bps.is_some());
}

#[tokio::test]
async fn downloads_aes128_hls_playlist() {
    let key = *b"0123456789abcdef";
    let first_plain = b"first clear transport chunk".to_vec();
    let second_plain = b"second clear transport stream chunk".to_vec();
    let first_encrypted = Aes128CbcEnc::new(&key.into(), &hls_sequence_iv(7).into())
        .encrypt_padded_vec_mut::<Pkcs7>(&first_plain);
    let second_encrypted = Aes128CbcEnc::new(&key.into(), &hls_sequence_iv(8).into())
        .encrypt_padded_vec_mut::<Pkcs7>(&second_plain);
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/playlist.m3u8", server.local_addr().unwrap());
    let server_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = server.accept().await else {
                return;
            };
            let mut buffer = [0; 1024];
            let Ok(read) = stream.read(&mut buffer).await else {
                continue;
            };
            let request = String::from_utf8_lossy(&buffer[..read]);
            let path = request
                .lines()
                .next()
                .and_then(|line| line.split_whitespace().nth(1))
                .unwrap_or("/");
            let (status, content_type, body): (&str, &str, Vec<u8>) = match path {
                    "/playlist.m3u8" => (
                        "200 OK",
                        "application/vnd.apple.mpegurl",
                        b"#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-MEDIA-SEQUENCE:7\n#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\"\n#EXTINF:1,\nseg-1.ts\n#EXTINF:1,\nseg-2.ts\n#EXT-X-ENDLIST\n"
                            .to_vec(),
                    ),
                    "/key.bin" => ("200 OK", "application/octet-stream", key.to_vec()),
                    "/seg-1.ts" => (
                        "200 OK",
                        "video/mp2t",
                        first_encrypted.clone(),
                    ),
                    "/seg-2.ts" => (
                        "200 OK",
                        "video/mp2t",
                        second_encrypted.clone(),
                    ),
                    _ => ("404 Not Found", "text/plain", b"not found".to_vec()),
                };
            let header = format!(
                "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(header.as_bytes()).await;
            let _ = stream.write_all(&body).await;
            let _ = stream.shutdown().await;
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let summary = DownloadEngine::new()
        .download(DownloadRequest::new(source, temp_dir.path()))
        .await
        .unwrap();

    assert_eq!(summary.segments_written, Some(2));
    assert_eq!(
        summary.bytes_written,
        (first_plain.len() + second_plain.len()) as u64
    );
    assert_eq!(
        fs::read(temp_dir.path().join("playlist.ts")).await.unwrap(),
        [first_plain, second_plain].concat(),
    );
    server_task.abort();
}

#[tokio::test]
async fn downloads_hls_byte_range_segments() {
    let first_segment = b"core hls byte range first".to_vec();
    let second_segment = b"second range segment".to_vec();
    let first_len = first_segment.len();
    let second_len = second_segment.len();
    let media = [first_segment.clone(), second_segment.clone()].concat();
    let requested_ranges = Arc::new(AsyncMutex::new(Vec::new()));
    let server_requested_ranges = Arc::clone(&requested_ranges);
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/playlist.m3u8", server.local_addr().unwrap());
    let server_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = server.accept().await else {
                return;
            };
            let media = media.clone();
            let requested_ranges = Arc::clone(&server_requested_ranges);
            tokio::spawn(async move {
                let mut buffer = [0; 2048];
                let Ok(read) = stream.read(&mut buffer).await else {
                    return;
                };
                let request = String::from_utf8_lossy(&buffer[..read]);
                let path = request
                    .lines()
                    .next()
                    .and_then(|line| line.split_whitespace().nth(1))
                    .unwrap_or("/");
                let range = request.lines().find_map(|line| {
                    let (name, value) = line.split_once(':')?;
                    if name.eq_ignore_ascii_case("range") {
                        Some(value.trim().to_string())
                    } else {
                        None
                    }
                });
                let (status, content_type, headers, body): (&str, &str, String, Vec<u8>) =
                        match path {
                            "/playlist.m3u8" => (
                                "200 OK",
                                "application/vnd.apple.mpegurl",
                                String::new(),
                                format!(
                                    "#EXTM3U\n#EXT-X-VERSION:4\n#EXTINF:1,\n#EXT-X-BYTERANGE:{}@0\nmedia.ts\n#EXTINF:1,\n#EXT-X-BYTERANGE:{}\nmedia.ts\n#EXT-X-ENDLIST\n",
                                    first_len,
                                    second_len
                                )
                                .into_bytes(),
                            ),
                            "/media.ts" => {
                                requested_ranges
                                    .lock()
                                    .await
                                    .push(range.clone().unwrap_or_default());
                                let (start, end) = requested_range(
                                    &format!(
                                        "GET /media.ts HTTP/1.1\r\nRange: {}\r\n\r\n",
                                        range.as_deref().unwrap_or_default()
                                    ),
                                )
                                .unwrap();
                                (
                                    "206 Partial Content",
                                    "video/mp2t",
                                    format!(
                                        "Content-Range: bytes {start}-{end}/{}\r\n",
                                        media.len()
                                    ),
                                    media[start..=end].to_vec(),
                                )
                            }
                            _ => (
                                "404 Not Found",
                                "text/plain",
                                String::new(),
                                b"not found".to_vec(),
                            ),
                        };
                let header = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\n{headers}Content-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = stream.write_all(header.as_bytes()).await;
                let _ = stream.write_all(&body).await;
                let _ = stream.shutdown().await;
            });
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let summary = DownloadEngine::new()
        .download(DownloadRequest::new(source, temp_dir.path()))
        .await
        .unwrap();

    assert_eq!(summary.segments_written, Some(2));
    assert_eq!(
        summary.bytes_written,
        (first_segment.len() + second_segment.len()) as u64
    );
    assert_eq!(
        fs::read(temp_dir.path().join("playlist.ts")).await.unwrap(),
        [first_segment.clone(), second_segment.clone()].concat(),
    );
    let mut ranges = requested_ranges.lock().await.clone();
    ranges.sort();
    let mut expected = vec![
        format!("bytes=0-{}", first_segment.len() - 1),
        format!(
            "bytes={}-{}",
            first_segment.len(),
            first_segment.len() + second_segment.len() - 1
        ),
    ];
    expected.sort();
    assert_eq!(ranges, expected);
    server_task.abort();
}

#[tokio::test]
async fn retries_hls_segment_connection_reset() {
    let failed_segment_requests = Arc::new(AtomicUsize::new(0));
    let server_failed_segment_requests = Arc::clone(&failed_segment_requests);
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/playlist.m3u8", server.local_addr().unwrap());
    let server_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = server.accept().await else {
                return;
            };
            let mut buffer = [0; 1024];
            let Ok(read) = stream.read(&mut buffer).await else {
                continue;
            };
            let request = String::from_utf8_lossy(&buffer[..read]);
            let path = request
                .lines()
                .next()
                .and_then(|line| line.split_whitespace().nth(1))
                .unwrap_or("/");
            if path == "/seg-1.ts"
                && server_failed_segment_requests.fetch_add(1, AtomicOrdering::SeqCst) == 0
            {
                continue;
            }
            let (status, content_type, body): (&str, &str, Vec<u8>) = match path {
                    "/playlist.m3u8" => (
                        "200 OK",
                        "application/vnd.apple.mpegurl",
                        b"#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:1,\nseg-1.ts\n#EXTINF:1,\nseg-2.ts\n#EXT-X-ENDLIST\n"
                            .to_vec(),
                    ),
                    "/seg-1.ts" => ("200 OK", "video/mp2t", b"first segment".to_vec()),
                    "/seg-2.ts" => ("200 OK", "video/mp2t", b"second segment".to_vec()),
                    _ => ("404 Not Found", "text/plain", b"not found".to_vec()),
                };
            let header = format!(
                "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(header.as_bytes()).await;
            let _ = stream.write_all(&body).await;
            let _ = stream.shutdown().await;
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let summary = DownloadEngine::new()
        .download_with_options(
            DownloadRequest::new(source, temp_dir.path()),
            DownloadOptions::new(1, None),
        )
        .await
        .unwrap();

    assert_eq!(failed_segment_requests.load(AtomicOrdering::SeqCst), 2);
    assert_eq!(summary.segments_written, Some(2));
    assert_eq!(
        fs::read(temp_dir.path().join("playlist.ts")).await.unwrap(),
        b"first segmentsecond segment"
    );
    server_task.abort();
}

#[tokio::test]
async fn does_not_retry_hls_segment_not_found() {
    let segment_requests = Arc::new(AtomicUsize::new(0));
    let server_segment_requests = Arc::clone(&segment_requests);
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/playlist.m3u8", server.local_addr().unwrap());
    let server_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = server.accept().await else {
                return;
            };
            let mut buffer = [0; 1024];
            let Ok(read) = stream.read(&mut buffer).await else {
                continue;
            };
            let request = String::from_utf8_lossy(&buffer[..read]);
            let path = request
                .lines()
                .next()
                .and_then(|line| line.split_whitespace().nth(1))
                .unwrap_or("/");
            let (status, content_type, body): (&str, &str, &[u8]) = match path {
                "/playlist.m3u8" => (
                    "200 OK",
                    "application/vnd.apple.mpegurl",
                    b"#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:1,\nmissing.ts\n#EXT-X-ENDLIST\n",
                ),
                "/missing.ts" => {
                    server_segment_requests.fetch_add(1, AtomicOrdering::SeqCst);
                    ("404 Not Found", "text/plain", b"not found")
                }
                _ => ("404 Not Found", "text/plain", b"not found"),
            };
            let header = format!(
                "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(header.as_bytes()).await;
            let _ = stream.write_all(body).await;
            let _ = stream.shutdown().await;
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let error = DownloadEngine::new()
        .download_with_options(
            DownloadRequest::new(source, temp_dir.path()),
            DownloadOptions::new(1, None),
        )
        .await
        .unwrap_err();

    assert!(matches!(error, DownloadError::Http(_)));
    assert!(!error.is_retryable());
    assert_eq!(segment_requests.load(AtomicOrdering::SeqCst), 1);
    server_task.abort();
}

#[tokio::test]
async fn downloads_hls_master_playlist_through_first_variant() {
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/master.m3u8", server.local_addr().unwrap());
    let server_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = server.accept().await else {
                return;
            };
            let mut buffer = [0; 1024];
            let Ok(read) = stream.read(&mut buffer).await else {
                continue;
            };
            let request = String::from_utf8_lossy(&buffer[..read]);
            let path = request
                .lines()
                .next()
                .and_then(|line| line.split_whitespace().nth(1))
                .unwrap_or("/");
            let (status, content_type, body): (&str, &str, Vec<u8>) = match path {
                    "/master.m3u8" => (
                        "200 OK",
                        "application/vnd.apple.mpegurl",
                        b"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=64000\nvariants/low.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=256000\nvariants/high.m3u8\n"
                            .to_vec(),
                    ),
                    "/variants/low.m3u8" => (
                        "200 OK",
                        "application/vnd.apple.mpegurl",
                        b"#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:1,\nlow-1.ts\n#EXTINF:1,\nlow-2.ts\n#EXT-X-ENDLIST\n"
                            .to_vec(),
                    ),
                    "/variants/low-1.ts" => {
                        ("200 OK", "video/mp2t", b"low variant segment one".to_vec())
                    }
                    "/variants/low-2.ts" => {
                        ("200 OK", "video/mp2t", b"low variant segment two".to_vec())
                    }
                    "/variants/high.m3u8" | "/variants/high-1.ts" => (
                        "500 Internal Server Error",
                        "text/plain",
                        b"high variant should not be requested".to_vec(),
                    ),
                    _ => ("404 Not Found", "text/plain", b"not found".to_vec()),
                };
            let header = format!(
                "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(header.as_bytes()).await;
            let _ = stream.write_all(&body).await;
            let _ = stream.shutdown().await;
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let summary = DownloadEngine::new()
        .download(DownloadRequest::new(source, temp_dir.path()))
        .await
        .unwrap();

    assert_eq!(summary.segments_written, Some(2));
    assert_eq!(summary.bytes_written, 46);
    assert_eq!(
        fs::read(temp_dir.path().join("master.ts")).await.unwrap(),
        b"low variant segment onelow variant segment two"
    );
    server_task.abort();
}

#[tokio::test]
async fn downloads_hls_master_playlist_variant_by_index() {
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/master.m3u8", server.local_addr().unwrap());
    let server_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = server.accept().await else {
                return;
            };
            let mut buffer = [0; 1024];
            let Ok(read) = stream.read(&mut buffer).await else {
                continue;
            };
            let request = String::from_utf8_lossy(&buffer[..read]);
            let path = request
                .lines()
                .next()
                .and_then(|line| line.split_whitespace().nth(1))
                .unwrap_or("/");
            let (status, content_type, body): (&str, &str, Vec<u8>) = match path {
                    "/master.m3u8" => (
                        "200 OK",
                        "application/vnd.apple.mpegurl",
                        b"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=64000\nvariants/low.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=256000\nvariants/high.m3u8\n"
                            .to_vec(),
                    ),
                    "/variants/high.m3u8" => (
                        "200 OK",
                        "application/vnd.apple.mpegurl",
                        b"#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:1,\nhigh-1.ts\n#EXT-X-ENDLIST\n"
                            .to_vec(),
                    ),
                    "/variants/high-1.ts" => {
                        ("200 OK", "video/mp2t", b"high variant only".to_vec())
                    }
                    "/variants/low.m3u8" | "/variants/low-1.ts" => (
                        "500 Internal Server Error",
                        "text/plain",
                        b"low variant should not be requested".to_vec(),
                    ),
                    _ => ("404 Not Found", "text/plain", b"not found".to_vec()),
                };
            let header = format!(
                "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(header.as_bytes()).await;
            let _ = stream.write_all(&body).await;
            let _ = stream.shutdown().await;
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let mut request = DownloadRequest::new(source, temp_dir.path());
    request.hls_variant_index = Some(1);
    let summary = DownloadEngine::new().download(request).await.unwrap();

    assert_eq!(summary.segments_written, Some(1));
    assert_eq!(
        fs::read(temp_dir.path().join("master.ts")).await.unwrap(),
        b"high variant only"
    );
    server_task.abort();
}

#[tokio::test]
async fn downloads_hls_fmp4_without_ffmpeg() {
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/master.m3u8", server.local_addr().unwrap());
    let init = vec![
        0, 0, 0, 24, b'f', b't', b'y', b'p', b'i', b's', b'o', b'm', 0, 0, 0, 0, b'i', b's', b'o',
        b'm', b'i', b's', b'o', b'6',
    ];
    let first = vec![1, 2, 3, 4];
    let second = vec![5, 6, 7];
    let expected_len = (init.len() + first.len() + second.len()) as u64;
    let server_init = init.clone();
    let server_first = first.clone();
    let server_second = second.clone();
    let server_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = server.accept().await else {
                return;
            };
            let mut buffer = [0; 1024];
            let Ok(read) = stream.read(&mut buffer).await else {
                continue;
            };
            let request = String::from_utf8_lossy(&buffer[..read]);
            let path = request
                .lines()
                .next()
                .and_then(|line| line.split_whitespace().nth(1))
                .unwrap_or("/");
            let (status, content_type, body): (&str, &str, Vec<u8>) = match path {
                    "/master.m3u8" => (
                        "200 OK",
                        "application/vnd.apple.mpegurl",
                        b"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=64000\nvariant.m3u8\n".to_vec(),
                    ),
                    "/variant.m3u8" => (
                        "200 OK",
                        "application/vnd.apple.mpegurl",
                        b"#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-MAP:URI=\"init.mp4\"\n#EXTINF:1,\nfirst.m4s\n#EXTINF:1,\nsecond.m4s\n#EXT-X-ENDLIST\n".to_vec(),
                    ),
                    "/init.mp4" => ("200 OK", "video/mp4", server_init.clone()),
                    "/first.m4s" => ("200 OK", "video/iso.segment", server_first.clone()),
                    "/second.m4s" => ("200 OK", "video/iso.segment", server_second.clone()),
                    _ => ("404 Not Found", "text/plain", b"not found".to_vec()),
                };
            let header = format!(
                "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(header.as_bytes()).await;
            let _ = stream.write_all(&body).await;
            let _ = stream.shutdown().await;
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let summary = DownloadEngine::new()
        .download(DownloadRequest::new(source, temp_dir.path()))
        .await
        .unwrap();

    assert_eq!(summary.display_name.as_deref(), Some("master.mp4"));
    assert_eq!(summary.segments_written, Some(2));
    assert_eq!(summary.bytes_written, expected_len);
    let mut expected = init;
    expected.extend(first);
    expected.extend(second);
    assert_eq!(
        fs::read(temp_dir.path().join("master.mp4")).await.unwrap(),
        expected
    );
    assert!(!temp_dir.path().join("master.ts").exists());
    server_task.abort();
}

#[tokio::test]
async fn http_range_416_falls_back_to_single_connection_download() {
    let payload = Arc::new(
        (0..(128 * 1024))
            .map(|index| (index % 191) as u8)
            .collect::<Vec<_>>(),
    );
    let rejected = Arc::new(AtomicUsize::new(0));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/payload.bin", listener.local_addr().unwrap());
    let server_payload = Arc::clone(&payload);
    let server_rejected = Arc::clone(&rejected);
    let server = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = listener.accept().await else {
                return;
            };
            let payload = Arc::clone(&server_payload);
            let rejected = Arc::clone(&server_rejected);
            tokio::spawn(async move {
                let mut buffer = [0; 2048];
                let Ok(read) = stream.read(&mut buffer).await else {
                    return;
                };
                let request = String::from_utf8_lossy(&buffer[..read]);
                let method = request
                    .lines()
                    .next()
                    .and_then(|line| line.split_whitespace().next())
                    .unwrap_or("GET");
                if method == "HEAD" {
                    let header = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\nETag: \"fixture-v1\"\r\nConnection: close\r\n\r\n",
                        payload.len()
                    );
                    let _ = stream.write_all(header.as_bytes()).await;
                    return;
                }

                if let Some((start, end)) = requested_range(&request) {
                    if rejected.fetch_add(1, AtomicOrdering::SeqCst) == 0 {
                        let _ = stream
                                .write_all(
                                    b"HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nETag: \"fixture-v1\"\r\nConnection: close\r\n\r\n",
                                )
                                .await;
                        return;
                    }
                    let body = payload[start..=end].to_vec();
                    let header = format!(
                        "HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes {start}-{end}/{}\r\nETag: \"fixture-v1\"\r\nConnection: close\r\n\r\n",
                        body.len(),
                        payload.len()
                    );
                    let _ = stream.write_all(header.as_bytes()).await;
                    let _ = stream.write_all(&body).await;
                    return;
                }

                let header = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nETag: \"fixture-v1\"\r\nConnection: close\r\n\r\n",
                    payload.len()
                );
                let _ = stream.write_all(header.as_bytes()).await;
                let _ = stream.write_all(&payload).await;
            });
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let summary = DownloadEngine::new()
        .download_with_options(
            DownloadRequest::new(source, temp_dir.path()),
            DownloadOptions::new(4, None),
        )
        .await
        .unwrap();
    assert_eq!(summary.bytes_written, payload.len() as u64);
    assert_eq!(
        fs::read(temp_dir.path().join("payload.bin")).await.unwrap(),
        payload.as_slice()
    );
    assert!(rejected.load(AtomicOrdering::SeqCst) >= 1);
    server.abort();
}

#[tokio::test]
async fn http_resume_416_discards_stale_partial_and_restarts() {
    let payload = b"fresh remote payload".to_vec();
    let range_hits = Arc::new(AtomicUsize::new(0));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/payload.bin", listener.local_addr().unwrap());
    let server_payload = payload.clone();
    let server_range_hits = Arc::clone(&range_hits);
    let server = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = listener.accept().await else {
                return;
            };
            let payload = server_payload.clone();
            let range_hits = Arc::clone(&server_range_hits);
            tokio::spawn(async move {
                let mut buffer = [0; 2048];
                let Ok(read) = stream.read(&mut buffer).await else {
                    return;
                };
                let request = String::from_utf8_lossy(&buffer[..read]);
                let method = request
                    .lines()
                    .next()
                    .and_then(|line| line.split_whitespace().next())
                    .unwrap_or("GET");
                if method == "HEAD" {
                    let header = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n",
                        payload.len()
                    );
                    let _ = stream.write_all(header.as_bytes()).await;
                    return;
                }

                if request.lines().any(|line| {
                    line.split_once(':')
                        .is_some_and(|(name, _)| name.eq_ignore_ascii_case("range"))
                }) {
                    range_hits.fetch_add(1, AtomicOrdering::SeqCst);
                    let header = format!(
                        "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                        payload.len()
                    );
                    let _ = stream.write_all(header.as_bytes()).await;
                    return;
                }

                let header = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    payload.len()
                );
                let _ = stream.write_all(header.as_bytes()).await;
                let _ = stream.write_all(&payload).await;
            });
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    fs::write(
        temp_dir.path().join("payload.bin"),
        [payload.as_slice(), b"stale tail"].concat(),
    )
    .await
    .unwrap();
    let mut request = DownloadRequest::new(source, temp_dir.path());
    request.file_name = Some("payload.bin".to_string());
    let old_bytes = [payload.as_slice(), b"stale tail"].concat();
    fs::write(
        temp_dir.path().join(".payload.bin.fluxdown-owner"),
        sha256_bytes(format!("direct\n{}", request.source).as_bytes()),
    )
    .await
    .unwrap();
    let checkpoint = HttpCheckpoint {
        source_hash: sha256_bytes(request.source.as_bytes()),
        final_url_hash: sha256_bytes(request.source.as_bytes()),
        validator: Some(HttpValidator {
            kind: "etag".into(),
            value: "\"old\"".into(),
        }),
        total: Some(old_bytes.len() as u64),
        bytes: old_bytes.len() as u64,
        sha256: sha256_bytes(&old_bytes),
    };
    fs::write(
        http_resume_path(&temp_dir.path().join("payload.bin")),
        serde_json::to_vec(&checkpoint).unwrap(),
    )
    .await
    .unwrap();
    let summary = DownloadEngine::new()
        .download_with_options(request, DownloadOptions::new(1, None))
        .await
        .unwrap();

    assert_eq!(summary.bytes_written, payload.len() as u64);
    assert_eq!(
        fs::read(temp_dir.path().join("payload.bin")).await.unwrap(),
        payload
    );
    assert_eq!(range_hits.load(AtomicOrdering::SeqCst), 1);
    server.abort();
}

#[tokio::test]
async fn streams_large_hls_playlist_in_order_and_cleans_cache() {
    const SEGMENT_COUNT: usize = 48;
    const SEGMENT_SIZE: usize = 128 * 1024;
    let segments = Arc::new(
        (0..SEGMENT_COUNT)
            .map(|segment_index| {
                (0..SEGMENT_SIZE)
                    .map(|byte_index| ((segment_index.wrapping_mul(31) + byte_index) % 251) as u8)
                    .collect::<Vec<_>>()
            })
            .collect::<Vec<_>>(),
    );
    let playlist = format!(
        "#EXTM3U\n#EXT-X-VERSION:3\n{}#EXT-X-ENDLIST\n",
        (0..SEGMENT_COUNT)
            .map(|index| format!("#EXTINF:1,\nseg-{index}.ts\n"))
            .collect::<String>()
    );
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/playlist.m3u8", server.local_addr().unwrap());
    let server_segments = Arc::clone(&segments);
    let server_playlist = playlist.clone().into_bytes();
    let server_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = server.accept().await else {
                return;
            };
            let server_segments = Arc::clone(&server_segments);
            let server_playlist = server_playlist.clone();
            tokio::spawn(async move {
                let mut buffer = [0; 2048];
                let Ok(read) = stream.read(&mut buffer).await else {
                    return;
                };
                let request = String::from_utf8_lossy(&buffer[..read]);
                let path = request
                    .lines()
                    .next()
                    .and_then(|line| line.split_whitespace().nth(1))
                    .unwrap_or("/");
                let body = if path == "/playlist.m3u8" {
                    server_playlist
                } else if let Some(index) = path
                    .strip_prefix("/seg-")
                    .and_then(|value| value.strip_suffix(".ts"))
                    .and_then(|value| value.parse::<usize>().ok())
                    .filter(|index| *index < server_segments.len())
                {
                    server_segments[index].clone()
                } else {
                    let header =
                        b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                    let _ = stream.write_all(header).await;
                    let _ = stream.shutdown().await;
                    return;
                };
                let header = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = stream.write_all(header.as_bytes()).await;
                let _ = stream.write_all(&body).await;
                let _ = stream.shutdown().await;
            });
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let mut request = DownloadRequest::new(source, temp_dir.path());
    request.file_name = Some("large-playlist.m3u8".to_string());
    request.hls_keep_transport_stream = Some(true);
    let summary = DownloadEngine::new()
        .download_with_options(request, DownloadOptions::new(8, None))
        .await
        .unwrap();

    let mut expected = Vec::with_capacity(SEGMENT_COUNT * SEGMENT_SIZE);
    for segment in segments.iter() {
        expected.extend_from_slice(segment);
    }
    let output_path = temp_dir.path().join("large-playlist.ts");
    assert_eq!(summary.segments_written, Some(SEGMENT_COUNT));
    assert_eq!(summary.bytes_written, expected.len() as u64);
    assert_eq!(fs::read(&output_path).await.unwrap(), expected);
    // 作者: long
    // 成功合并后不保留临时分片目录，避免大媒体缓存长期占用设备空间。
    assert!(!hls_segment_cache_dir(&hls_mp4_output_name(&output_path)).exists());
    server_task.abort();
}

#[tokio::test]
async fn hls_segment_cache_revalidates_entity_before_reusing_bytes() {
    let server = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/playlist.m3u8", server.local_addr().unwrap());
    let playlist_text =
        "#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:1,\nseg-1.ts\n#EXTINF:1,\nseg-2.ts\n#EXT-X-ENDLIST\n";
    let playlist_text_for_server = playlist_text.to_string();
    let server_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = server.accept().await else {
                return;
            };
            let mut buffer = [0; 1024];
            let Ok(read) = stream.read(&mut buffer).await else {
                continue;
            };
            let request = String::from_utf8_lossy(&buffer[..read]);
            let path = request
                .lines()
                .next()
                .and_then(|line| line.split_whitespace().nth(1))
                .unwrap_or("/");
            let (status, content_type, body): (&str, &str, Vec<u8>) = match path {
                "/playlist.m3u8" => (
                    "200 OK",
                    "application/vnd.apple.mpegurl",
                    playlist_text_for_server.as_bytes().to_vec(),
                ),
                // 作者: long
                // 强 ETag 证明缓存仍是远端同一内容，只有 HEAD 可用也无需重复下载正文。
                "/seg-1.ts" if request.starts_with("HEAD ") => ("200 OK", "video/mp2t", Vec::new()),
                "/seg-1.ts" => ("404 Not Found", "text/plain", b"gone".to_vec()),
                "/seg-2.ts" => ("200 OK", "video/mp2t", b"second segment".to_vec()),
                _ => ("404 Not Found", "text/plain", b"not found".to_vec()),
            };
            let header = format!(
                "HTTP/1.1 {status}\r\nETag: \"v1\"\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(header.as_bytes()).await;
            let _ = stream.write_all(&body).await;
            let _ = stream.shutdown().await;
        }
    });

    let temp_dir = tempfile::tempdir().unwrap();
    let output_path = temp_dir.path().join("playlist.ts");
    let cache_dir = hls_segment_cache_dir(&hls_mp4_output_name(&output_path));
    let request = DownloadRequest::new(source.clone(), temp_dir.path());
    drop(claim_output_paths(&request, false).await.unwrap());
    fs::create_dir_all(&cache_dir).await.unwrap();
    fs::write(hls_segment_cache_file(&cache_dir, 0), b"first segment")
        .await
        .unwrap();
    let playlist_url = Url::parse(&source).unwrap();
    let segment_specs = vec![
        HlsSegmentSpec {
            index: 0,
            url: playlist_url.join("seg-1.ts").unwrap(),
            media_sequence: 0,
            key: None,
            byte_range: None,
        },
        HlsSegmentSpec {
            index: 1,
            url: playlist_url.join("seg-2.ts").unwrap(),
            media_sequence: 1,
            key: None,
            byte_range: None,
        },
    ];
    let mut cache_manifest = hls_cache_manifest(&playlist_url, playlist_text, &segment_specs);
    cache_manifest.segments[0].cached_length = Some("first segment".len() as u64);
    cache_manifest.segments[0].cached_sha256 = Some(sha256_bytes(b"first segment"));
    cache_manifest.segments[0].remote_etag = Some("\"v1\"".into());
    cache_manifest.segments[0].final_url_sha256 = Some(sha256_bytes(segment_specs[0].url.as_str()));
    write_hls_cache_manifest(&cache_dir, &cache_manifest)
        .await
        .unwrap();

    let summary = DownloadEngine::new()
        .download(DownloadRequest::new(source, temp_dir.path()))
        .await
        .unwrap();

    assert_eq!(summary.segments_written, Some(2));
    assert_eq!(
        fs::read(temp_dir.path().join("playlist.ts")).await.unwrap(),
        b"first segmentsecond segment"
    );
    // 成功完成后分片缓存必须被清理。
    assert!(!cache_dir.exists());
    server_task.abort();
}

#[test]
fn hls_cache_manifest_rejects_playlist_source_changes() {
    let playlist_url = Url::parse("https://example.test/video/playlist.m3u8").unwrap();
    let segment_specs = vec![HlsSegmentSpec {
        index: 0,
        url: playlist_url.join("segment.ts").unwrap(),
        media_sequence: 7,
        key: None,
        byte_range: None,
    }];
    let original = hls_cache_manifest(&playlist_url, "playlist-v1", &segment_specs);
    let changed_playlist = hls_cache_manifest(&playlist_url, "playlist-v2", &segment_specs);
    let changed_url = hls_cache_manifest(
        &Url::parse("https://example.test/video/other.m3u8").unwrap(),
        "playlist-v1",
        &segment_specs,
    );

    assert!(hls_cache_manifest_matches_source(&original, &original));
    assert!(!hls_cache_manifest_matches_source(
        &original,
        &changed_playlist
    ));
    assert!(!hls_cache_manifest_matches_source(&original, &changed_url));
}

#[tokio::test]
async fn hls_cache_validation_rejects_corrupted_segment_bytes() {
    let temp_dir = tempfile::tempdir().unwrap();
    let path = temp_dir.path().join("00000000.ts");
    let expected = b"expected bytes";
    fs::write(&path, vec![b'x'; expected.len()]).await.unwrap();
    let metadata = HlsCacheSegmentMetadata {
        index: 0,
        url_sha256: sha256_bytes("https://example.test/segment.ts"),
        media_sequence: 0,
        byte_range: None,
        cached_length: Some(expected.len() as u64),
        cached_sha256: Some(sha256_bytes(expected)),
        key_identity: None,
        remote_etag: None,
        final_url_sha256: None,
    };

    assert_eq!(
        validate_hls_cached_segment(&path, Some(&metadata))
            .await
            .unwrap(),
        None
    );
    fs::write(&path, expected).await.unwrap();
    assert_eq!(
        validate_hls_cached_segment(&path, Some(&metadata))
            .await
            .unwrap(),
        Some(expected.len() as u64)
    );
    fs::write(&path, &expected[..3]).await.unwrap();
    assert_eq!(
        validate_hls_cached_segment(&path, Some(&metadata))
            .await
            .unwrap(),
        None
    );
}

#[tokio::test]
async fn http_resume_without_checkpoint_restarts_same_length_old_file() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let source = format!("http://{}/file.bin", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut buffer = [0; 2048];
        let size = stream.read(&mut buffer).await.unwrap();
        let request = String::from_utf8_lossy(&buffer[..size]).to_ascii_lowercase();
        assert!(!request.contains("range:"));
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nNEW!")
            .await
            .unwrap();
    });
    let temp = tempfile::tempdir().unwrap();
    fs::write(
        temp.path().join(".file.bin.fluxdown-owner"),
        sha256_bytes(format!("direct\n{source}").as_bytes()),
    )
    .await
    .unwrap();
    fs::write(temp.path().join("file.bin"), b"OLD!")
        .await
        .unwrap();
    let summary = DownloadEngine::new()
        .download_with_options(
            DownloadRequest::new(source, temp.path()),
            DownloadOptions::new(1, None),
        )
        .await
        .unwrap();
    assert_eq!(summary.resumed_from, 0);
    assert_eq!(fs::read(summary.output_path).await.unwrap(), b"NEW!");
    server.await.unwrap();
}

#[tokio::test]
async fn hls_pause_cancels_waiting_playlist_and_key_requests() {
    for wait_for_key in [false, true] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let source = format!("http://{}/video.m3u8", listener.local_addr().unwrap());
        let (waiting, reached) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let mut waiting = Some(waiting);
            loop {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut buffer = [0; 2048];
                let read = stream.read(&mut buffer).await.unwrap();
                let request = String::from_utf8_lossy(&buffer[..read]);
                let body: &[u8] = if !wait_for_key || request.contains("/key") {
                    waiting.take().unwrap().send(()).unwrap();
                    std::future::pending().await
                } else if request.contains("/video.m3u8") {
                    b"#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"key\"\n#EXTINF:1,\nsegment.ts\n#EXT-X-ENDLIST\n"
                } else {
                    b"0123456789abcdef"
                };
                let header = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                stream.write_all(header.as_bytes()).await.unwrap();
                stream.write_all(body).await.unwrap();
            }
        });
        let temp = tempfile::tempdir().unwrap();
        let request = DownloadRequest::new(source, temp.path());
        let cancel = CancelToken::default();
        let signal = cancel.clone();
        let run = tokio::spawn(async move {
            DownloadEngine::new()
                .download_with_control(request, None, Some(signal))
                .await
        });
        tokio::time::timeout(Duration::from_secs(3), reached)
            .await
            .unwrap()
            .unwrap();
        cancel.cancel();
        assert!(matches!(
            tokio::time::timeout(Duration::from_secs(1), run)
                .await
                .unwrap()
                .unwrap(),
            Err(DownloadError::Paused)
        ));
        server.abort();
    }
}
