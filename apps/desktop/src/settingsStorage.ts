export function stripSftpJumpPassword(value: string): string {
  const trimmed = value.trim();
  if (!trimmed) return "";
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol !== "sftp:" || !parsed.hostname) return "";
    parsed.password = "";
    return parsed.toString();
  } catch {
    // 作者: long。未输完的 user:password@host 也可能含密码；无法安全解析时不把原文持久化。
    return "";
  }
}

export function persistSettings<T extends { sftpJump: string }>(
  settings: T,
  storage: Pick<Storage, "setItem">,
  key: string,
): string | null {
  try {
    storage.setItem(key, JSON.stringify({ ...settings, sftpJump: stripSftpJumpPassword(settings.sftpJump) }));
    return null;
  } catch {
    // 作者: long。会话中的新值仍可用，但写入失败不能向用户宣称重启后会保留。
    return "设置未能保存到本机，重启后可能丢失。请检查存储权限或空间后重试保存。";
  }
}
