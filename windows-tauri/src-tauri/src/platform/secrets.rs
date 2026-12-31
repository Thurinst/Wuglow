//! 密钥存储（§3 SecretStore / §4 Credential Manager）。
//!
//! 与 macOS Keychain 对位：API Key / token 只存 Credential Manager
//! （TargetName `Wuglow/<key>`，Generic 类型，本机持久），不落明文
//! 文件、不进 localStorage。`get` 只供 Rust 内部（翻译命令注入
//! Key），不暴露给 WebView 前端——前端只有 set/delete/exists。

use super::{PlatformError, PlatformResult};

/// key 白名单校验（跨平台纯函数）：字母数字与 `._-`，1..=64 字符。
/// 防止 TargetName 注入与路径式 key 混淆。
pub fn validate_key(key: &str) -> PlatformResult<()> {
    if key.is_empty() || key.len() > 64 {
        return Err(PlatformError::invalid("密钥名长度须为 1..=64"));
    }
    if !key
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
    {
        return Err(PlatformError::invalid(format!(
            "密钥名含非法字符：{key}（仅字母数字与 ._-）"
        )));
    }
    Ok(())
}

#[cfg(windows)]
pub fn get(key: &str) -> PlatformResult<Option<String>> {
    validate_key(key)?;
    imp::get(key)
}
#[cfg(not(windows))]
pub fn get(key: &str) -> PlatformResult<Option<String>> {
    validate_key(key)?;
    Err(PlatformError::unsupported("Credential Manager"))
}

#[cfg(windows)]
pub fn set(key: &str, value: &str) -> PlatformResult<()> {
    validate_key(key)?;
    imp::set(key, value)
}
#[cfg(not(windows))]
pub fn set(key: &str, _value: &str) -> PlatformResult<()> {
    validate_key(key)?;
    Err(PlatformError::unsupported("Credential Manager"))
}

#[cfg(windows)]
pub fn delete(key: &str) -> PlatformResult<()> {
    validate_key(key)?;
    imp::delete(key)
}
#[cfg(not(windows))]
pub fn delete(key: &str) -> PlatformResult<()> {
    validate_key(key)?;
    Err(PlatformError::unsupported("Credential Manager"))
}

pub fn exists(key: &str) -> PlatformResult<bool> {
    Ok(get(key)?.is_some())
}

#[cfg(windows)]
mod imp {
    use super::super::win::{map_err, wide};
    use super::super::{PlatformError, PlatformResult};
    use windows::core::PCWSTR;
    use windows::Win32::Foundation::{ERROR_NOT_FOUND, FILETIME};
    use windows::Win32::Security::Credentials::{
        CredDeleteW, CredFree, CredReadW, CredWriteW, CREDENTIALW, CRED_PERSIST_LOCAL_MACHINE,
        CRED_TYPE_GENERIC,
    };

    fn target_name(key: &str) -> Vec<u16> {
        wide(&format!("Wuglow/{key}"))
    }

    fn is_not_found(e: &windows::core::Error) -> bool {
        e.code() == ERROR_NOT_FOUND.to_hresult()
    }

    pub fn get(key: &str) -> PlatformResult<Option<String>> {
        let target = target_name(key);
        let mut cred: *mut CREDENTIALW = std::ptr::null_mut();
        let result = unsafe { CredReadW(PCWSTR(target.as_ptr()), CRED_TYPE_GENERIC, 0, &mut cred) };
        match result {
            Ok(()) => {
                if cred.is_null() {
                    return Ok(None);
                }
                let value = unsafe {
                    let blob = std::slice::from_raw_parts(
                        (*cred).CredentialBlob,
                        (*cred).CredentialBlobSize as usize,
                    );
                    String::from_utf8_lossy(blob).into_owned()
                };
                unsafe { CredFree(cred as *const std::ffi::c_void) };
                Ok(Some(value))
            }
            Err(e) if is_not_found(&e) => Ok(None),
            Err(e) => Err(map_err("CredReadW")(e)),
        }
    }

    pub fn set(key: &str, value: &str) -> PlatformResult<()> {
        if value.is_empty() {
            return Err(PlatformError::invalid("密钥值为空；如需清除请用 delete"));
        }
        let target = target_name(key);
        let user = wide("wuglow");
        let blob = value.as_bytes();
        let cred = CREDENTIALW {
            Flags: Default::default(),
            Type: CRED_TYPE_GENERIC,
            TargetName: windows::core::PWSTR(target.as_ptr() as *mut u16),
            Comment: windows::core::PWSTR::null(),
            LastWritten: FILETIME::default(),
            CredentialBlobSize: blob.len() as u32,
            CredentialBlob: blob.as_ptr() as *mut u8,
            Persist: CRED_PERSIST_LOCAL_MACHINE,
            AttributeCount: 0,
            Attributes: std::ptr::null_mut(),
            TargetAlias: windows::core::PWSTR::null(),
            UserName: windows::core::PWSTR(user.as_ptr() as *mut u16),
        };
        unsafe { CredWriteW(&cred, 0) }.map_err(map_err("CredWriteW"))
    }

    pub fn delete(key: &str) -> PlatformResult<()> {
        let target = target_name(key);
        match unsafe { CredDeleteW(PCWSTR(target.as_ptr()), CRED_TYPE_GENERIC, 0) } {
            Ok(()) => Ok(()),
            // 删除不存在的密钥视为已达成目标状态，不报错。
            Err(e) if is_not_found(&e) => Ok(()),
            Err(e) => Err(map_err("CredDeleteW")(e)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validate_key_whitelist() {
        assert!(validate_key("api_key").is_ok());
        assert!(validate_key("ai.api-key_1").is_ok());
        assert!(validate_key("").is_err());
        assert!(validate_key("a/b").is_err());
        assert!(validate_key("a b").is_err());
        assert!(validate_key(&"x".repeat(65)).is_err());
    }
}
