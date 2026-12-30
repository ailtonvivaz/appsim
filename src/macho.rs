//! Supported inputs are arm64 iOS Simulator images, thin or in a universal
//! container. All offsets are validated within the selected slice.
use crate::storage;
use appsim::wire::{Error, Result};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;

const ARM64: u32 = 0x0100_000c;
const MACH64: u32 = 0xfeed_facf;
const EXECUTE: u32 = 2;
const FAT: u32 = 0xcafe_babe;
const FAT64: u32 = 0xcafe_babf;
const SEGMENT_64: u32 = 0x19;
const LOAD_DYLIB: u32 = 0xc;
const LOAD_WEAK_DYLIB: u32 = 0x8000_0018;
const RPATH: u32 = 0x8000_001c;
const BUILD_VERSION: u32 = 0x32;
const ENCRYPTION_32: u32 = 0x21;
const ENCRYPTION_64: u32 = 0x2c;
const SIMULATOR: u32 = 7;
const CATALYST: u32 = 6;
const INVALID: Error = Error("invalid_build");
const SWIFT: &[u8] = b"/System/iOSSupport/usr/lib/swift";
const RPATH_SIZE: usize = (12 + SWIFT.len() + 1).next_multiple_of(8);

#[derive(Debug)]
pub struct Image {
    offset: u64,
    length: u64,
    platform_offset: u64,
    swift_path: Option<CommandTable>,
    pub minimum: u32,
    pub executable: bool,
}

fn le(bytes: &[u8]) -> u32 {
    u32::from_le_bytes(bytes[..4].try_into().unwrap())
}
fn be(bytes: &[u8]) -> u32 {
    u32::from_be_bytes(bytes[..4].try_into().unwrap())
}
fn le64(bytes: &[u8]) -> u64 {
    u64::from_le_bytes(bytes[..8].try_into().unwrap())
}

// lc_str offsets are relative to their own command, including in a fat slice.
fn command_path(command: &[u8], fixed: usize) -> Result<&[u8]> {
    if command.len() <= fixed {
        return Err(INVALID);
    }
    let start = le(&command[8..]) as usize;
    if start < fixed || start >= command.len() {
        return Err(INVALID);
    }
    let bytes = &command[start..];
    let end = bytes.iter().position(|&b| b == 0).ok_or(INVALID)?;
    if end == 0 {
        return Err(INVALID);
    }
    Ok(&bytes[..end])
}

#[derive(Debug)]
struct CommandTable {
    count: u32,
    bytes: u32,
}

impl CommandTable {
    fn end(&self) -> u64 {
        32 + u64::from(self.bytes)
    }

    fn append_swift_path(&self, out: &mut File) -> Result<()> {
        // Grow the table into verified padding. No segment, section or
        // link-edit payload moves, and import ordering stays intact.
        let mut path = [0; RPATH_SIZE];
        path[..4].copy_from_slice(&RPATH.to_le_bytes());
        path[4..8].copy_from_slice(&(RPATH_SIZE as u32).to_le_bytes());
        path[8..12].copy_from_slice(&12_u32.to_le_bytes());
        path[12..12 + SWIFT.len()].copy_from_slice(SWIFT);
        out.seek(SeekFrom::Start(self.end()))?;
        out.write_all(&path)?;
        out.seek(SeekFrom::Start(16))?;
        out.write_all(&(self.count + 1).to_le_bytes())?;
        out.write_all(&(self.bytes + RPATH_SIZE as u32).to_le_bytes())?;
        Ok(())
    }
}

// Zero bytes alone do not prove free space. Require a mapped header and a
// file-backed section that bounds its padding in the selected slice.
struct Padding {
    first_data: u64,
    mapped: bool,
}

impl Padding {
    fn metadata(&mut self, cmd: &[u8]) -> Result<()> {
        // Guard even a malformed image that points another payload into a
        // zero-filled gap. An unfamiliar command disables table growth.
        let (start, end) = match le(cmd) {
            0x2 => (8, 24),                // LC_SYMTAB
            0xb => (32, 80),               // LC_DYSYMTAB
            0x22 | 0x8000_0022 => (8, 48), // LC_DYLD_INFO[_ONLY]
            // LC_TWOLEVEL_HINTS and linkedit_data_command payloads.
            0x16
            | 0x1d
            | 0x1e
            | 0x26
            | 0x29
            | 0x2b
            | 0x2e
            | 0x8000_0033
            | 0x8000_0034
            | 0x36..=0x38
            | 0x3a => (8, 16),
            0x8000_0028 if cmd.len() == 24 => {
                // LC_MAIN
                self.first_data = self.first_data.min(le64(&cmd[8..]));
                return Ok(());
            }
            0x31 if cmd.len() == 40 => {
                // LC_NOTE
                self.first_data = self.first_data.min(le64(&cmd[24..]));
                return Ok(());
            }
            // Inline identifiers, strings, routines, UUID and source version.
            0xd..=0xf | 0x12..=0x15 | 0x1a | 0x1b | 0x27 | 0x2a | 0x2d | 0x39 => return Ok(()),
            _ => {
                self.first_data = 0;
                return Ok(());
            }
        };
        if cmd.len() != end {
            return Err(INVALID);
        }
        for pair in cmd[start..].chunks_exact(8) {
            if le(&pair[4..]) != 0 {
                self.first_data = self.first_data.min(u64::from(le(pair)));
            }
        }
        Ok(())
    }

    fn segment(&mut self, cmd: &[u8], length: u64) -> Result<()> {
        if cmd.len() < 72 || (cmd.len() - 72) as u64 != u64::from(le(&cmd[64..])) * 80 {
            return Err(INVALID);
        }
        let start = le64(&cmd[40..]);
        let size = le64(&cmd[48..]);
        if start > length || size > length - start {
            return Err(INVALID);
        }
        if start > 0 && size > 0 {
            self.first_data = self.first_data.min(start);
        }
        for section in cmd[72..].chunks_exact(80) {
            if le(&section[60..]) != 0 {
                self.first_data = self.first_data.min(u64::from(le(&section[56..])));
            }
            // S_ZEROFILL, S_GB_ZEROFILL and S_THREAD_LOCAL_ZEROFILL.
            let bytes = le64(&section[40..]);
            if bytes == 0 || matches!(section[64], 1 | 0xc | 0x12) {
                continue;
            }
            let offset = u64::from(le(&section[48..]));
            if offset < start || offset > start + size || bytes > start + size - offset {
                return Err(INVALID);
            }
            self.first_data = self.first_data.min(offset);
            self.mapped |= start == 0 && cmd[8..24].starts_with(b"__TEXT\0");
        }
        Ok(())
    }
}

fn fat_slice(input: &mut impl Read, wide: bool, length: u64) -> Result<(u64, u64)> {
    let mut field = [0; 4];
    input.read_exact(&mut field).map_err(|_| INVALID)?;
    let count = be(&field);
    if !(1..=64).contains(&count) {
        return Err(INVALID);
    }
    let size = if wide { 32 } else { 20 };
    let mut entry = [0; 32];
    for _ in 0..count {
        input.read_exact(&mut entry[..size]).map_err(|_| INVALID)?;
        if be(&entry) != ARM64 {
            continue;
        }
        let (offset, len) = if wide {
            (
                u64::from_be_bytes(entry[8..16].try_into().unwrap()),
                u64::from_be_bytes(entry[16..24].try_into().unwrap()),
            )
        } else {
            (be(&entry[8..]) as u64, be(&entry[12..]) as u64)
        };
        if offset < 8 + size as u64 * count as u64 || offset > length || len > length - offset {
            return Err(INVALID);
        }
        return Ok((offset, len));
    }
    Err(Error("unsupported"))
}

pub fn inspect(input: &mut (impl Read + Seek), length: u64) -> Result<Option<Image>> {
    if length < 4 {
        return Ok(None);
    }
    input.rewind()?;
    let mut header = [0; 32];
    input.read_exact(&mut header[..4])?;
    let (offset, length) = match be(&header) {
        FAT | FAT64 => fat_slice(input, be(&header) == FAT64, length)?,
        _ if le(&header) == MACH64 => (0, length),
        _ => return Ok(None),
    };
    if length < 32 {
        return Err(INVALID);
    }
    input.seek(SeekFrom::Start(offset))?;
    input.read_exact(&mut header)?;
    if le(&header) != MACH64 || le(&header[4..]) != ARM64 {
        return Err(Error("unsupported"));
    }
    let executable = le(&header[12..]) == EXECUTE;
    let table = CommandTable {
        count: le(&header[16..]),
        bytes: le(&header[20..]),
    };
    let count = table.count as usize;
    let total = table.bytes as usize;
    if total > 4 * 1024 * 1024 || count > total / 8 || total as u64 > length - 32 {
        return Err(INVALID);
    }
    let mut commands = vec![0; total];
    input.read_exact(&mut commands)?;
    let mut position = 0;
    let mut image = None;
    let mut padding = Padding {
        first_data: length,
        mapped: false,
    };
    let mut needs_swift = false;
    let mut has_swift = false;
    for _ in 0..count {
        if total - position < 8 {
            return Err(INVALID);
        }
        let remaining = &commands[position..];
        let size = le(&remaining[4..]) as usize;
        if size < 8 || !size.is_multiple_of(8) || size > remaining.len() {
            return Err(INVALID);
        }
        let cmd = &remaining[..size];
        match le(cmd) {
            SEGMENT_64 => padding.segment(cmd, length)?,
            LOAD_DYLIB | LOAD_WEAK_DYLIB | 0x8000_001f | 0x20 | 0x8000_0023 => {
                let name = command_path(cmd, 24)?;
                needs_swift |= name
                    .strip_prefix(b"@rpath/libswift")
                    .is_some_and(|suffix| suffix.ends_with(b".dylib") && !suffix.contains(&b'/'));
            }
            RPATH => {
                let path = command_path(cmd, 12)?;
                has_swift |= path.strip_suffix(b"/").unwrap_or(path) == SWIFT;
            }
            BUILD_VERSION => {
                if size < 24 || image.is_some() || le(&remaining[20..]) as usize != (size - 24) / 8
                {
                    return Err(INVALID);
                }
                if le(&remaining[8..]) != SIMULATOR {
                    return Err(Error("unsupported"));
                }
                image = Some(Image {
                    offset,
                    length,
                    platform_offset: (32 + position + 8) as u64,
                    swift_path: None,
                    minimum: le(&remaining[12..]),
                    executable,
                });
            }
            ENCRYPTION_32 => return Err(INVALID),
            ENCRYPTION_64 => {
                if size != 24 {
                    return Err(INVALID);
                }
                if le(&remaining[16..]) != 0 {
                    return Err(Error("unsupported"));
                }
            }
            _ => padding.metadata(cmd)?,
        }
        position += size;
    }
    if position != total {
        return Err(INVALID);
    }
    let mut image = image.ok_or(Error("unsupported"))?;
    if needs_swift
        && !has_swift
        && padding.mapped
        && table.end() + RPATH_SIZE as u64 <= padding.first_data
    {
        let mut free = [0; RPATH_SIZE];
        input.read_exact(&mut free).map_err(|_| INVALID)?;
        if free.iter().all(|&v| v == 0) {
            image.swift_path = Some(table);
        }
    }
    Ok(Some(image))
}

impl Image {
    pub fn convert(&self, input: &mut File, destination: &Path) -> Result<()> {
        input.seek(SeekFrom::Start(self.offset))?;
        let mut out = storage::create(destination, true)?;
        let copied = std::io::copy(&mut input.take(self.length), &mut out)?;
        if copied != self.length {
            return Err(Error("build_changed"));
        }
        out.seek(SeekFrom::Start(self.platform_offset))?;
        out.write_all(&CATALYST.to_le_bytes())?;
        if let Some(table) = &self.swift_path {
            table.append_swift_path(&mut out)?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    fn put(bytes: &mut [u8], at: usize, value: u32) {
        bytes[at..at + 4].copy_from_slice(&value.to_le_bytes());
    }

    fn sample() -> Vec<u8> {
        [
            MACH64,
            ARM64,
            0,
            2,
            2,
            48,
            0,
            0,
            BUILD_VERSION,
            24,
            7,
            17 << 16,
            0,
            0,
            ENCRYPTION_64,
            24,
            0,
            0,
            0,
            0,
        ]
        .into_iter()
        .flat_map(u32::to_le_bytes)
        .collect()
    }

    fn load(kind: u32, name: &[u8]) -> Vec<u8> {
        let start = if kind == RPATH { 12 } else { 24 };
        let size = (start + name.len() + 1).next_multiple_of(8);
        let mut bytes = vec![0; size];
        put(&mut bytes, 0, kind);
        put(&mut bytes, 4, size as u32);
        put(&mut bytes, 8, start as u32);
        bytes[start..start + name.len()].copy_from_slice(name);
        bytes
    }

    fn with_text(extra: &[Vec<u8>], padding: usize) -> Vec<u8> {
        let mut bytes = sample();
        let segment = bytes.len();
        bytes.resize(segment + 152, 0);
        for cmd in extra {
            bytes.extend_from_slice(cmd);
        }
        let end = bytes.len();
        put(&mut bytes, 16, 3 + extra.len() as u32);
        put(&mut bytes, 20, (end - 32) as u32);
        put(&mut bytes, segment, SEGMENT_64);
        put(&mut bytes, segment + 4, 152);
        bytes[segment + 8..segment + 14].copy_from_slice(b"__TEXT");
        put(&mut bytes, segment + 48, (end + padding + 64) as u32);
        put(&mut bytes, segment + 64, 1);
        put(&mut bytes, segment + 72 + 40, 64);
        put(&mut bytes, segment + 72 + 48, (end + padding) as u32);
        // The section starts with zero bytes that cannot serve as padding.
        bytes.resize(end + padding + 64, 0);
        bytes[end + padding + 63] = 0xab;
        bytes
    }

    fn converted(bytes: &[u8]) -> Vec<u8> {
        let root = tempfile::tempdir().unwrap();
        let src = root.path().join("source");
        let dst = root.path().join("destination");
        std::fs::write(&src, bytes).unwrap();
        let mut file = File::open(&src).unwrap();
        let image = inspect(&mut file, bytes.len() as u64).unwrap().unwrap();
        image.convert(&mut file, &dst).unwrap();
        assert_eq!(std::fs::read(src).unwrap(), bytes);
        std::fs::read(dst).unwrap()
    }

    #[test]
    fn swift_search_path_uses_only_verified_fat_or_thin_padding() {
        let thin = with_text(
            &[
                load(LOAD_DYLIB, b"@rpath/libswiftCore.dylib"),
                load(LOAD_WEAK_DYLIB, b"@rpath/libswiftUIKit.dylib"),
            ],
            RPATH_SIZE,
        );
        let mut fat: Vec<u8> = [FAT64, 1, ARM64, 0, 0, 40, 0, thin.len() as u32, 0, 0]
            .into_iter()
            .flat_map(u32::to_be_bytes)
            .collect();
        fat.extend_from_slice(&thin);
        fat.extend_from_slice(&[0xff; 48]);
        let output = converted(&thin);
        assert_eq!(converted(&fat), output);
        assert_eq!(output.len(), thin.len());
        let start = 32 + le(&thin[20..]) as usize;
        let end = start + RPATH_SIZE;
        assert_eq!(le(&output[16..]), le(&thin[16..]) + 1);
        assert_eq!(le(&output[20..]) as usize, end - 32);
        assert_eq!(le(&output[40..]), CATALYST);
        assert_eq!(&output[44..start], &thin[44..start]);
        assert_eq!(&output[start..end], load(RPATH, SWIFT));
        assert_eq!(&output[end..], &thin[end..]);
    }

    #[test]
    fn leave_existing_paths_and_occupied_or_unproven_space_alone() {
        let swift = load(LOAD_WEAK_DYLIB, b"@rpath/libswiftUIKit.dylib");
        let mut occupied = with_text(std::slice::from_ref(&swift), RPATH_SIZE);
        let start = 32 + le(&occupied[20..]) as usize;
        occupied[start + RPATH_SIZE - 1] = 1;
        let mut metadata = vec![0; 16];
        put(&mut metadata, 0, 0x26); // LC_FUNCTION_STARTS
        put(&mut metadata, 4, 16);
        put(&mut metadata, 8, (start + 16) as u32);
        put(&mut metadata, 12, 8);
        for mut bytes in [
            occupied,
            with_text(std::slice::from_ref(&swift), RPATH_SIZE - 8),
            with_text(&[swift.clone(), metadata], RPATH_SIZE),
            with_text(&[swift.clone(), load(RPATH, SWIFT)], RPATH_SIZE),
            with_text(
                &[load(RPATH, b"/System/iOSSupport/usr/lib/swift/"), swift],
                RPATH_SIZE,
            ),
            with_text(
                &[load(LOAD_DYLIB, b"/usr/lib/swift/libswiftCore.dylib")],
                RPATH_SIZE,
            ),
            with_text(
                &[load(LOAD_DYLIB, b"@rpath/libswiftNested/file.dylib")],
                RPATH_SIZE,
            ),
        ] {
            let output = converted(&bytes);
            put(&mut bytes, 40, CATALYST);
            assert_eq!(output, bytes);
        }
    }

    #[test]
    fn reject_ambiguous_versions_and_malformed_segment_or_string_bounds() {
        let mut import = load(LOAD_DYLIB, b"@rpath/libswiftCore.dylib");
        import[24..].fill(b'x');
        let unterminated = with_text(&[import], RPATH_SIZE);
        let duplicate = with_text(&[sample()[32..56].to_vec()], RPATH_SIZE);
        let mut segment = with_text(&[], RPATH_SIZE);
        put(&mut segment, 80 + 64, 2);
        let mut section = with_text(&[], RPATH_SIZE);
        put(&mut section, 80 + 72 + 48, u32::MAX);
        let mut path = load(RPATH, SWIFT);
        put(&mut path, 8, u32::MAX);
        for bytes in [
            unterminated,
            duplicate,
            segment,
            section,
            with_text(&[path], RPATH_SIZE),
        ] {
            assert_eq!(
                inspect(&mut Cursor::new(&bytes), bytes.len() as u64).unwrap_err(),
                INVALID
            );
        }
    }

    #[test]
    fn reject_bad_commands_devices_encryption_and_truncation() {
        let original = sample();
        let parse = |bytes: &[u8]| inspect(&mut Cursor::new(bytes), bytes.len() as u64);
        assert_eq!(parse(&original).unwrap().unwrap().platform_offset, 40);
        for n in 4..original.len() {
            assert!(parse(&original[..n]).is_err());
        }
        for (at, value) in [
            (36, 0),
            (36, 255),
            (40, 2),
            (52, 1),
            (56, 0x21),
            (72, 1),
            (16, 3),
        ] {
            let mut bytes = original.clone();
            bytes[at] = value;
            assert!(parse(&bytes).is_err());
        }
    }

    #[test]
    fn thin_exactly_one_bounded_fat_slice() {
        let bytes = sample();
        let mut fat: Vec<u8> = [FAT, 1, ARM64, 0, 28, bytes.len() as u32, 0]
            .into_iter()
            .flat_map(u32::to_be_bytes)
            .collect();
        fat.extend_from_slice(&bytes);
        let slice = inspect(&mut Cursor::new(&fat), fat.len() as u64)
            .unwrap()
            .unwrap();
        assert_eq!((slice.offset, slice.length), (28, bytes.len() as u64));
        fat[16..20].fill(255);
        assert!(inspect(&mut Cursor::new(&fat), fat.len() as u64).is_err());
    }
}
