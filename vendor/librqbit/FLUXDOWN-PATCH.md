# FluxDown local patch

Upstream: https://github.com/ikatson/rqbit, crates.io `librqbit` 8.1.1, Apache-2.0.
The published crate sources are preserved here. FluxDown adds `limits::DownloadBudget`
and `Limits::set_download_budget` so each peer request can share the same byte budget
as HTTP/HLS/FTP/SFTP/SMB. The default remains unchanged without an injected budget.
The hook is installed on session limits only; per-torrent limits remain independent.

Source revision: `00b97485160ff5b5aa2b379ea0815d568ec665f0`, path `crates/librqbit`
(from the published package's `.cargo_vcs_info.json`). `LICENSE` preserves the
upstream repository notice at that revision. The local budget waits concurrently
with the session limit so applying both does not halve a task's allowed speed.

Low-rate limits allow one 16 KiB protocol block as the minimum burst while retaining
the configured refill rate. This prevents `InsufficientCapacity` below 16 KiB/s;
the host regression checks the first block and the next block's actual wait.
