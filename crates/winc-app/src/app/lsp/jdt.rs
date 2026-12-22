//! Eclipse JDT.LS 扩展支持：`jdt://` 虚拟类文件缓存、`java/classFileContents` 拉取与只读只看标签页，
//! 以及为每个 Java 项目分配独立的 `-data` 工作区目录。

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};
use winc_i18n::t;
use winc_lsp::{
    InteractiveRequest, InteractiveResponse, Request, RequestError, RequestId, Response,
};

use super::*;
use crate::app::editor::definition::Place;

/// 正在向 `jdtls` 拉取内容的 `jdt://` 跳转目标。
pub(super) struct PendingJdt {
    /// 目标服务器此次运行的唤醒标识。
    pub(super) wake: u64,
    /// 请求标识。
    pub(super) id: RequestId,
    /// 原始内容到达后要打开的位置。
    pub(super) place: Place,
    /// 符号名称。
    pub(super) name: String,
    /// 是否在旁边窗格打开。
    pub(super) beside: bool,
}

/// 进程内共用的 `jdt://` 虚拟类文件 URI 与本机缓存路径映射。
#[derive(Default)]
pub(super) struct JdtCache {
    /// `jdt://...` -> 本机只读缓存路径。
    uri_to_path: HashMap<String, PathBuf>,
    /// 本机只读缓存路径 -> 原始 `jdt://...`。
    path_to_uri: HashMap<PathBuf, String>,
    /// 本机只读缓存路径 -> 供界面展示的可读相对路径（如 `java.base/java.util/ArrayList.java`）。
    path_to_display: HashMap<PathBuf, String>,
}

impl JdtCache {
    /// 登记一个 `jdt://` URI，返回其确定的本机缓存文件路径。
    pub(super) fn register(&mut self, uri: &str) -> PathBuf {
        if let Some(existing) = self.uri_to_path.get(uri) {
            return existing.clone();
        }
        let path = cache_path_for(uri);
        let display = display_label(uri);
        self.uri_to_path.insert(uri.to_owned(), path.clone());
        self.path_to_uri.insert(path.clone(), uri.to_owned());
        self.path_to_display.insert(path.clone(), display);
        path
    }

    /// 如果 `path` 是已登记的 `jdt://` 缓存文件，返回其原始 `jdt://` URI。
    pub(super) fn uri_of(&self, path: &Path) -> Option<&str> {
        self.path_to_uri.get(path).map(String::as_str)
    }

    /// 如果 `path` 是已登记的 `jdt://` 缓存文件，返回其可读显示路径。
    pub(super) fn display_of(&self, path: &Path) -> Option<&str> {
        self.path_to_display.get(path).map(String::as_str)
    }

    /// `path` 是否为已登记的 `jdt://` 虚拟类文件。
    pub(super) fn contains_path(&self, path: &Path) -> bool {
        self.path_to_uri.contains_key(path)
    }
}

/// 判断 URI 是否为 Eclipse JDT.LS 虚拟类文件协议。
pub(super) fn is_jdt_uri(uri: &str) -> bool {
    uri.starts_with("jdt://")
}

/// 为 Java 项目根目录 `root` 计算独立的 `jdtls -data` 工作区目录。
pub(super) fn jdtls_data_dir(root: &Path) -> Option<PathBuf> {
    let base = cache_root()?;
    let hash = short_sha256(root.to_string_lossy().as_bytes());
    Some(base.join("jdtls").join(hash))
}

/// 本机缓存根目录：优先使用应用缓存目录，不可用时回退到系统临时目录。
fn cache_root() -> Option<PathBuf> {
    winc_config::files::cache_dir().or_else(|| Some(std::env::temp_dir().join("winc-cache")))
}

/// 按 `jdt://` URI 推导唯一的本机缓存文件路径：`<cache>/jdt/<sha256前16位>/<ClassName>.java`。
fn cache_path_for(uri: &str) -> PathBuf {
    let base = cache_root().unwrap_or_else(std::env::temp_dir);
    let hash = short_sha256(uri.as_bytes());
    let file_name = class_file_name(uri);
    base.join("jdt").join(hash).join(file_name)
}

/// 从 `jdt://` URI 中提取可读的展示路径，如 `java.base/java.util/ArrayList.java`。
pub(super) fn display_label(uri: &str) -> String {
    let body = uri
        .strip_prefix("jdt://contents/")
        .or_else(|| uri.strip_prefix("jdt://"))
        .unwrap_or(uri);
    let path_part = body.split('?').next().unwrap_or(body);
    let decoded = percent_decode_lossy(path_part);
    let trimmed = decoded.trim_matches('/');
    if trimmed.is_empty() {
        return class_file_name(uri);
    }
    if let Some(stem) = trimmed.strip_suffix(".class") {
        format!("{stem}.java")
    } else {
        trimmed.to_owned()
    }
}

/// 从 `jdt://` URI 提取适合作为标签名和磁盘文件名的 `.java` 文件名。
fn class_file_name(uri: &str) -> String {
    let body = uri
        .strip_prefix("jdt://contents/")
        .or_else(|| uri.strip_prefix("jdt://"))
        .unwrap_or(uri);
    let path_part = body.split('?').next().unwrap_or(body);
    let decoded = percent_decode_lossy(path_part);
    let last = decoded
        .rsplit('/')
        .find(|seg| !seg.is_empty())
        .unwrap_or("ClassFile.java");
    let stem = last
        .strip_suffix(".class")
        .or_else(|| last.strip_suffix(".java"))
        .unwrap_or(last);
    let safe: String = stem
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.' | '$') {
                c
            } else {
                '_'
            }
        })
        .collect();
    let safe = safe.trim_matches('.');
    if safe.is_empty() {
        "ClassFile.java".to_owned()
    } else {
        format!("{safe}.java")
    }
}

/// 将 `java/classFileContents` 返回的源码写入本机缓存文件，并确保父目录存在。
#[allow(
    clippy::disallowed_methods,
    reason = "只访问本机：jdt:// 类文件缓存在本机"
)]
pub(super) fn write_class_file(path: &Path, content: &str) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    if path.exists() {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
        }
        let _ = std::fs::remove_file(path);
    }
    std::fs::write(path, content.as_bytes())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o444));
    }
    #[cfg(not(unix))]
    if let Ok(meta) = std::fs::metadata(path) {
        let mut perms = meta.permissions();
        perms.set_readonly(true);
        let _ = std::fs::set_permissions(path, perms);
    }
    Ok(())
}

/// 计算字节串的 SHA-256 前 16 位小写十六进制，用作目录隔离名。
fn short_sha256(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(16);
    for byte in &digest[..8] {
        use std::fmt::Write as _;
        let _ = write!(out, "{byte:02x}");
    }
    out
}

/// 宽松解码 URL 百分号编码，非法序列按原样保留。
fn percent_decode_lossy(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let Ok(hex) = std::str::from_utf8(&bytes[i + 1..i + 3])
            && let Ok(val) = u8::from_str_radix(hex, 16)
        {
            out.push(val);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

impl App {
    /// 判断 `path` 是否为已登记的 `jdt://` 只读虚拟类文件缓存。
    pub(in crate::app) fn is_jdt_path(&self, path: &Path) -> bool {
        self.lsp_hub().borrow().jdt.contains_path(path)
    }

    /// 如果 `place.path` 对应尚未拉取落盘的 `jdt://` 虚拟类文件，向 `jdtls` 发起
    /// `java/classFileContents` 请求并返回 `true`；已缓存或非 `jdt://` 时返回 `false`。
    #[allow(
        clippy::disallowed_methods,
        reason = "只访问本机：检查 jdt:// 本机缓存文件是否已存在"
    )]
    pub(in crate::app) fn try_fetch_jdt_place(
        &mut self,
        place: &Place,
        name: &str,
        beside: bool,
    ) -> bool {
        let jdt_uri = {
            let hub = self.lsp_hub();
            let hub = hub.borrow();
            hub.jdt.uri_of(&place.path).map(str::to_owned)
        };
        let Some(jdt_uri) = jdt_uri else {
            return false;
        };
        if place.path.is_file() {
            return false;
        }
        let owner = self.lsp_owner();
        let preferred = place
            .protocol_range
            .as_ref()
            .and_then(|r| r.source.as_ref())
            .map(|s| s.0.as_ref().clone());
        let hub = self.lsp_hub();
        let sent = {
            let mut hub = hub.borrow_mut();
            let target_key = preferred
                .filter(|k| hub.get(k).is_some_and(Server::live))
                .or_else(|| {
                    hub.servers()
                        .find(|(k, s)| {
                            s.live()
                                && configured::server_name(&k.program).eq_ignore_ascii_case("jdtls")
                        })
                        .map(|(k, _)| k.clone())
                });
            target_key.and_then(|key| {
                let wake = hub.get(&key)?.wake;
                let request = Request::Interactive(InteractiveRequest::JavaClassFileContents(
                    jdt_uri.clone(),
                ));
                let id = hub.request(&key, owner, jdt_uri, 0, request)?;
                Some((wake, id))
            })
        };
        if let Some((wake, id)) = sent {
            self.lsp.pending_jdt = Some(PendingJdt {
                wake,
                id,
                place: place.clone(),
                name: name.to_owned(),
                beside,
            });
            true
        } else {
            self.hint_at_name(t!("editor-definition-in-dependencies", name = name));
            true
        }
    }

    /// 收到 `java/classFileContents` 应答：将源码写入只读缓存并打开对应行。
    pub(super) fn jdt_class_file_answered(&mut self, result: Result<Response, RequestError>) {
        let Some(pending) = self.lsp.pending_jdt.take() else {
            return;
        };
        let content = match result {
            Ok(Response::Interactive(InteractiveResponse::ClassFileContents(Some(text))))
                if !text.is_empty() =>
            {
                text
            }
            _ => {
                self.hint_at_name(t!(
                    "editor-definition-in-dependencies",
                    name = pending.name.as_str()
                ));
                return;
            }
        };
        if write_class_file(&pending.place.path, &content).is_err() {
            self.hint_at_name(t!(
                "editor-definition-in-dependencies",
                name = pending.name.as_str()
            ));
            return;
        }
        if pending.beside {
            self.open_place_beside(&pending.place, &pending.name);
        } else {
            self.open_place(&pending.place, &pending.name);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn jdt_uri_extracts_readable_display_and_java_filename() {
        let uri = "jdt://contents/java.base/java.util/ArrayList.class?=demo/%5C/jdk";
        assert!(is_jdt_uri(uri));
        assert_eq!(display_label(uri), "java.base/java.util/ArrayList.java");
        assert_eq!(class_file_name(uri), "ArrayList.java");
    }

    #[test]
    fn jdt_cache_round_trips_uri_and_path() {
        let mut cache = JdtCache::default();
        let uri =
            "jdt://contents/spring-core-6.1.jar/org.springframework.util/StringUtils.class?=app";
        let path = cache.register(uri);
        assert_eq!(
            path.file_name().and_then(|n| n.to_str()),
            Some("StringUtils.java")
        );
        assert_eq!(cache.uri_of(&path), Some(uri));
        assert_eq!(
            cache.display_of(&path),
            Some("spring-core-6.1.jar/org.springframework.util/StringUtils.java")
        );
        // 再次登记同一 URI 返回相同路径。
        assert_eq!(cache.register(uri), path);
    }
}
