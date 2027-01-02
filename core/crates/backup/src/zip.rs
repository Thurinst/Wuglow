//! Minimal ZIP writer/reader mirroring the Mac shell's `ZipArchive`
//! (LocalBackup.swift): store (no compression) on write, store + deflate
//! on read, same structural safety limits (BACKUP_FORMAT_SPEC §2):
//! ≤64 entries, single file ≤2 GiB, total ≤4 GiB, compression ratio
//! >100:1 rejected, path traversal / absolute paths / backslashes /
//! symlinks / duplicate entries reject the whole archive.

use std::io::Read;
use wuglow_types::{CoreError, Result};

#[derive(Clone, Debug)]
pub struct Entry {
    pub path: String,
    pub data: Vec<u8>,
}

fn invalid(m: impl Into<String>) -> CoreError {
    CoreError::invalid(m)
}

pub fn crc32(data: &[u8]) -> u32 {
    let mut table = [0u32; 256];
    for (n, slot) in table.iter_mut().enumerate() {
        let mut c = n as u32;
        for _ in 0..8 {
            c = if c & 1 != 0 {
                0xEDB8_8320 ^ (c >> 1)
            } else {
                c >> 1
            };
        }
        *slot = c;
    }
    let mut crc = 0xFFFF_FFFFu32;
    for &byte in data {
        crc = table[((crc ^ byte as u32) & 0xFF) as usize] ^ (crc >> 8);
    }
    crc ^ 0xFFFF_FFFF
}

/// Write entries in the given order, stored uncompressed, fixed
/// 1980-01-01 timestamps — byte-layout identical to the Mac writer.
pub fn write(entries: &[Entry]) -> Vec<u8> {
    let mut out: Vec<u8> = Vec::new();
    let mut central: Vec<u8> = Vec::new();
    let u16le = |v: u16| v.to_le_bytes();
    let u32le = |v: u32| v.to_le_bytes();
    for entry in entries {
        let name = entry.path.as_bytes();
        let crc = crc32(&entry.data);
        let offset = out.len() as u32;
        let size = entry.data.len() as u32;
        out.extend(u32le(0x0403_4b50));
        out.extend(u16le(20)); // version needed
        out.extend(u16le(0x0800)); // UTF-8 flag
        out.extend(u16le(0)); // store
        out.extend(u16le(0)); // time
        out.extend(u16le(0x21)); // date 1980-01-01
        out.extend(u32le(crc));
        out.extend(u32le(size));
        out.extend(u32le(size));
        out.extend(u16le(name.len() as u16));
        out.extend(u16le(0)); // extra
        out.extend(name);
        out.extend(&entry.data);

        central.extend(u32le(0x0201_4b50));
        central.extend(u16le(20)); // version made by
        central.extend(u16le(20)); // version needed
        central.extend(u16le(0x0800));
        central.extend(u16le(0));
        central.extend(u16le(0));
        central.extend(u16le(0x21));
        central.extend(u32le(crc));
        central.extend(u32le(size));
        central.extend(u32le(size));
        central.extend(u16le(name.len() as u16));
        central.extend(u16le(0)); // extra
        central.extend(u16le(0)); // comment
        central.extend(u16le(0)); // disk
        central.extend(u16le(0)); // internal attrs
        central.extend(u32le(0)); // external attrs
        central.extend(u32le(offset));
        central.extend(name);
    }
    let central_offset = out.len() as u32;
    let central_size = central.len() as u32;
    out.extend(central);
    out.extend(u32le(0x0605_4b50));
    out.extend(u16le(0));
    out.extend(u16le(0));
    out.extend(u16le(entries.len() as u16));
    out.extend(u16le(entries.len() as u16));
    out.extend(u32le(central_size));
    out.extend(u32le(central_offset));
    out.extend(u16le(0));
    out
}

const MAX_ENTRIES: usize = 64;
const MAX_FILE: u64 = 2 * 1024 * 1024 * 1024;
const MAX_TOTAL: u64 = 4 * 1024 * 1024 * 1024;

pub fn read(data: &[u8]) -> Result<Vec<Entry>> {
    let u16at = |off: usize| -> usize {
        data.get(off).copied().unwrap_or(0) as usize
            | (data.get(off + 1).copied().unwrap_or(0) as usize) << 8
    };
    let u32at = |off: usize| -> usize {
        (0..4).fold(0usize, |acc, i| {
            acc | (data.get(off + i).copied().unwrap_or(0) as usize) << (8 * i)
        })
    };
    if data.len() < 22 {
        return Err(invalid("备份文件过小，不是有效 ZIP"));
    }
    // End Of Central Directory: scan back from the tail (tolerate comment).
    let mut eocd: Option<usize> = None;
    let floor = data.len().saturating_sub(22 + 65536);
    let mut i = data.len() - 22;
    loop {
        if u32at(i) == 0x0605_4b50 {
            eocd = Some(i);
            break;
        }
        if i == floor {
            break;
        }
        i -= 1;
    }
    let eocd = eocd.ok_or_else(|| invalid("不是有效 ZIP（缺中央目录）"))?;
    let count = u16at(eocd + 10);
    if count > MAX_ENTRIES {
        return Err(invalid(format!("备份文件条目过多（{count} > 64），拒绝")));
    }
    let mut pos = u32at(eocd + 16);
    let mut entries: Vec<Entry> = Vec::new();
    let mut seen: Vec<String> = Vec::new();
    let mut total: u64 = 0;
    for _ in 0..count {
        if pos + 46 > data.len() || u32at(pos) != 0x0201_4b50 {
            return Err(invalid("ZIP 中央目录损坏"));
        }
        let method = u16at(pos + 10);
        let crc = u32at(pos + 16) as u32;
        let comp_size = u32at(pos + 20);
        let size = u32at(pos + 24);
        let name_len = u16at(pos + 28);
        let extra_len = u16at(pos + 30);
        let comment_len = u16at(pos + 32);
        let ext_attrs = u32at(pos + 38);
        let local_offset = u32at(pos + 42);
        if pos + 46 + name_len > data.len() {
            return Err(invalid("ZIP 条目名损坏"));
        }
        let name = String::from_utf8(data[pos + 46..pos + 46 + name_len].to_vec())
            .map_err(|_| invalid("ZIP 条目名损坏"))?;
        pos += 46 + name_len + extra_len + comment_len;
        if name.ends_with('/') {
            continue; // directory entry, ignored like Mac
        }
        if name.starts_with('/') || name.contains("..") || name.contains('\\') {
            return Err(invalid(format!("备份含非法路径 {name}，整包拒绝")));
        }
        // Unix symlink: external attrs high 16 bits file type 0o120000.
        if (ext_attrs >> 16) & 0o170000 == 0o120000 {
            return Err(invalid(format!("备份含符号链接 {name}，整包拒绝")));
        }
        if seen.contains(&name) {
            return Err(invalid(format!("备份含重复条目 {name}，整包拒绝")));
        }
        seen.push(name.clone());
        if size as u64 > MAX_FILE {
            return Err(invalid(format!("备份条目 {name} 超过 2GiB 上限，拒绝")));
        }
        total += size as u64;
        if total > MAX_TOTAL {
            return Err(invalid("备份解压总大小超过 4GiB 上限，拒绝"));
        }
        if comp_size > 0 && size / comp_size.max(1) > 100 {
            return Err(invalid(format!("备份条目 {name} 压缩比异常，拒绝")));
        }
        if local_offset + 30 > data.len() || u32at(local_offset) != 0x0403_4b50 {
            return Err(invalid(format!("ZIP 本地头损坏（{name}）")));
        }
        let l_name_len = u16at(local_offset + 26);
        let l_extra_len = u16at(local_offset + 28);
        let data_start = local_offset + 30 + l_name_len + l_extra_len;
        if data_start + comp_size > data.len() {
            return Err(invalid(format!("ZIP 数据截断（{name}）")));
        }
        let payload = &data[data_start..data_start + comp_size];
        let raw: Vec<u8> = match method {
            0 => payload.to_vec(),
            8 => {
                let mut decoder = flate2::read::DeflateDecoder::new(payload);
                let mut buf = Vec::with_capacity(size);
                // Cap the read at the declared size + 1 so a lying header
                // cannot expand past the checked limits.
                decoder
                    .by_ref()
                    .take(size as u64 + 1)
                    .read_to_end(&mut buf)
                    .map_err(|_| invalid(format!("ZIP 条目 {name} 解压失败")))?;
                buf
            }
            other => return Err(invalid(format!("不支持的 ZIP 压缩方法 {other}（{name}）"))),
        };
        if raw.len() != size || crc32(&raw) != crc {
            return Err(invalid(format!("ZIP 条目 {name} 校验失败（CRC/大小）")));
        }
        entries.push(Entry {
            path: name,
            data: raw,
        });
    }
    Ok(entries)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn entry(path: &str, data: &[u8]) -> Entry {
        Entry {
            path: path.into(),
            data: data.to_vec(),
        }
    }

    #[test]
    fn store_roundtrip_and_crc() {
        let entries = vec![
            entry("manifest.json", b"{}"),
            entry("a/b.txt", "你好".as_bytes()),
        ];
        let bytes = write(&entries);
        let back = read(&bytes).unwrap();
        assert_eq!(back.len(), 2);
        assert_eq!(back[1].data, "你好".as_bytes());
        assert_eq!(crc32(b"123456789"), 0xCBF4_3926);
    }

    #[test]
    fn deflate_entries_read() {
        // Hand-build a deflated archive the way external tools (and a
        // future compressed Mac writer) would produce it.
        // Incompressible-ish payload: a run of one byte would (correctly)
        // trip the >100:1 zip-bomb rejection.
        let mut state = 0x1234_5678_9abc_def0u64;
        let raw: Vec<u8> = (0..5000)
            .map(|_| {
                state ^= state << 13;
                state ^= state >> 7;
                state ^= state << 17;
                (state >> 32) as u8
            })
            .collect();
        let mut enc =
            flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::default());
        enc.write_all(&raw).unwrap();
        let comp = enc.finish().unwrap();
        let name = b"history/history.json";
        let mut out = Vec::new();
        let mut central = Vec::new();
        let crc = crc32(&raw);
        out.extend(0x04034b50u32.to_le_bytes());
        out.extend(20u16.to_le_bytes());
        out.extend(0x0800u16.to_le_bytes());
        out.extend(8u16.to_le_bytes());
        out.extend(0u16.to_le_bytes());
        out.extend(0x21u16.to_le_bytes());
        out.extend(crc.to_le_bytes());
        out.extend((comp.len() as u32).to_le_bytes());
        out.extend((raw.len() as u32).to_le_bytes());
        out.extend((name.len() as u16).to_le_bytes());
        out.extend(0u16.to_le_bytes());
        out.extend(name);
        out.extend(&comp);
        central.extend(0x02014b50u32.to_le_bytes());
        central.extend(20u16.to_le_bytes());
        central.extend(20u16.to_le_bytes());
        central.extend(0x0800u16.to_le_bytes());
        central.extend(8u16.to_le_bytes());
        central.extend(0u16.to_le_bytes());
        central.extend(0x21u16.to_le_bytes());
        central.extend(crc.to_le_bytes());
        central.extend((comp.len() as u32).to_le_bytes());
        central.extend((raw.len() as u32).to_le_bytes());
        central.extend((name.len() as u16).to_le_bytes());
        central.extend(0u16.to_le_bytes());
        central.extend(0u16.to_le_bytes());
        central.extend(0u16.to_le_bytes());
        central.extend(0u16.to_le_bytes());
        central.extend(0u32.to_le_bytes());
        central.extend(0u32.to_le_bytes());
        central.extend(name);
        let coff = out.len() as u32;
        let csize = central.len() as u32;
        out.extend(central);
        out.extend(0x06054b50u32.to_le_bytes());
        out.extend(0u16.to_le_bytes());
        out.extend(0u16.to_le_bytes());
        out.extend(1u16.to_le_bytes());
        out.extend(1u16.to_le_bytes());
        out.extend(csize.to_le_bytes());
        out.extend(coff.to_le_bytes());
        out.extend(0u16.to_le_bytes());
        let back = read(&out).unwrap();
        assert_eq!(back[0].data, raw);
    }

    #[test]
    fn traversal_duplicate_symlink_rejected() {
        assert!(read(&write(&[entry("../evil", b"x")])).is_err());
        assert!(read(&write(&[entry("/abs", b"x")])).is_err());
        assert!(read(&write(&[entry("a.txt", b"x"), entry("a.txt", b"y")])).is_err());
        // Symlink: patch external attrs in the central directory.
        let mut bytes = write(&[entry("link", b"target")]);
        let cen = bytes
            .windows(4)
            .position(|w| w == 0x02014b50u32.to_le_bytes())
            .unwrap();
        bytes[cen + 38..cen + 42].copy_from_slice(&(0o120777u32 << 16).to_le_bytes());
        assert!(read(&bytes).is_err());
    }
}
