//! Resolve a bundled musl interpreter once, before publishing the cache entry.
use anyhow::{Context, Result, ensure};
use object::{
    LittleEndian, elf,
    read::elf::{FileHeader, ProgramHeader},
};
use std::{
    fs::{self, File},
    io::{Read, Seek, SeekFrom, Write},
    os::unix::{ffi::OsStrExt, fs::PermissionsExt},
    path::Path,
};
use walkdir::WalkDir;

#[cfg(target_arch = "x86_64")]
pub const LOADER: &str = "native/libc.musl-x86_64.so.1";
#[cfg(target_arch = "aarch64")]
pub const LOADER: &str = "native/libc.musl-aarch64.so.1";
const MARKER: &str = "/tinfoil/private-musl-interpreter/";
const CAPACITY: usize = 4096;

pub fn placeholder() -> String {
    format!("{MARKER}{}", "_".repeat(CAPACITY - 1 - MARKER.len()))
}

pub(crate) fn prepare(stage: &Path, published: &Path) -> Result<()> {
    if !stage.join(LOADER).is_file() {
        return Ok(());
    }
    let loader = published.join(LOADER);
    let path = loader.as_os_str().as_bytes();
    ensure!(
        path.len() < CAPACITY,
        "cache path is too long for the musl interpreter"
    );
    let mut bytes = [0; CAPACITY];
    bytes[..path.len()].copy_from_slice(path);
    let expected = placeholder();
    for entry in WalkDir::new(stage) {
        let entry = entry?;
        if entry.file_type().is_file() {
            patch(entry.path(), expected.as_bytes(), &bytes)
                .with_context(|| format!("prepare musl executable {}", entry.path().display()))?;
        }
    }
    Ok(())
}

fn patch(image: &Path, expected: &[u8], replacement: &[u8]) -> Result<()> {
    let mut file = File::open(image)?;
    let mut prefix = [0; 4];
    if file.read(&mut prefix)? != prefix.len() || prefix != elf::ELFMAG {
        return Ok(());
    }
    let mut data = Vec::from(prefix);
    file.read_to_end(&mut data)?;
    let header = elf::FileHeader64::<LittleEndian>::parse(data.as_slice())?;
    let endian = header.endian()?;
    for segment in header.program_headers(endian, data.as_slice())? {
        if let Some(interpreter) = segment.interpreter(endian, data.as_slice())? {
            ensure!(
                interpreter == expected,
                "unexpected interpreter in bundled musl executable"
            );
            ensure!(
                segment.p_filesz(endian) as usize == replacement.len(),
                "invalid interpreter slot"
            );
            let offset = segment.p_offset(endian);
            let permissions = file.metadata()?.permissions();
            fs::set_permissions(
                image,
                fs::Permissions::from_mode(permissions.mode() | 0o200),
            )?;
            let result = (|| -> std::io::Result<()> {
                let mut output = fs::OpenOptions::new().write(true).open(image)?;
                output.seek(SeekFrom::Start(offset))?;
                output.write_all(replacement)
            })();
            fs::set_permissions(image, permissions)?;
            result?;
            break;
        }
    }
    Ok(())
}
