//! Read the same program headers the loader uses, including on stripped binaries.
//! Never execute the input or ask ldd to load it.
use anyhow::{Context, Result, bail, ensure};
use object::LittleEndian;
use object::elf;
use object::read::StringTable;
use object::read::elf::{Dyn, FileHeader, ProgramHeader};
use std::fs::File;
use std::io::{ErrorKind, Read};
use std::path::Path;

#[cfg(target_arch = "aarch64")]
pub(super) const MACHINE: u16 = elf::EM_AARCH64;
#[cfg(target_arch = "x86_64")]
pub(super) const MACHINE: u16 = elf::EM_X86_64;
#[cfg(all(target_arch = "aarch64", target_env = "gnu"))]
pub(super) const INTERPRETER: &str = "/lib/ld-linux-aarch64.so.1";
#[cfg(all(target_arch = "x86_64", target_env = "gnu"))]
pub(super) const INTERPRETER: &str = "/lib64/ld-linux-x86-64.so.2";

#[cfg(all(target_arch = "aarch64", target_env = "musl"))]
pub(super) const INTERPRETER: &str = "/lib/ld-musl-aarch64.so.1";
#[cfg(all(target_arch = "x86_64", target_env = "musl"))]
pub(super) const INTERPRETER: &str = "/lib/ld-musl-x86_64.so.1";

#[derive(Default)]
pub(super) struct Image {
    pub imports: Vec<String>,
    pub search: Option<String>,
    pub legacy_rpath: bool,
    #[cfg(target_env = "musl")]
    pub relocate_interpreter: bool,
}

pub(super) fn has_debug_sections(path: &Path) -> Result<bool> {
    use object::{Object, ObjectSection, read::elf::ElfFile64};

    let bytes = std::fs::read(path)?;
    let file = ElfFile64::<LittleEndian>::parse(bytes.as_slice())
        .with_context(|| format!("read {}", path.display()))?;
    for section in file.sections() {
        let name = section.name_bytes()?;
        if name.starts_with(b".debug_") || name.starts_with(b".zdebug_") {
            return Ok(true);
        }
    }
    Ok(false)
}

pub(super) fn read(path: &Path) -> Result<Option<Image>> {
    let mut file = File::open(path)?;
    let mut prefix = [0; 4];
    if let Err(error) = file.read_exact(&mut prefix) {
        if error.kind() == ErrorKind::UnexpectedEof {
            return Ok(None);
        }
        return Err(error.into());
    }
    if prefix != elf::ELFMAG {
        return Ok(None);
    }
    let mut bytes = Vec::from(prefix);
    file.read_to_end(&mut bytes)?;
    parse(&bytes)
        .map(Some)
        .with_context(|| format!("inspect ELF image {}", path.display()))
}

fn parse(bytes: &[u8]) -> Result<Image> {
    let header = elf::FileHeader64::<LittleEndian>::parse(bytes)?;
    let endian = header.endian()?;
    ensure!(
        header.e_machine(endian) == MACHINE,
        "expected {} ELF",
        std::env::consts::ARCH
    );
    ensure!(
        matches!(header.e_type(endian), elf::ET_DYN | elf::ET_EXEC),
        "expected a shared object or executable"
    );
    let segments = header.program_headers(endian, bytes)?;
    ensure!(
        segments
            .iter()
            .any(|seg| seg.p_type(endian) == elf::PT_LOAD),
        "missing PT_LOAD"
    );
    let mut dynamic = None;
    let mut image = Image::default();
    for segment in segments {
        if let Some(interp) = segment.interpreter(endian, bytes)? {
            #[cfg(target_env = "musl")]
            let staged = interp == tinfoil_runtime::musl::placeholder().as_bytes();
            #[cfg(not(target_env = "musl"))]
            let staged = false;
            ensure!(
                interp == INTERPRETER.as_bytes() || staged,
                "unsupported Linux interpreter {} (expected {INTERPRETER})",
                String::from_utf8_lossy(interp)
            );
            #[cfg(target_env = "musl")]
            {
                image.relocate_interpreter = !staged;
            }
        }
        if let Some(entries) = segment.dynamic(endian, bytes)? {
            ensure!(dynamic.replace(entries).is_none(), "duplicate PT_DYNAMIC");
        }
    }
    let Some(dynamic) = dynamic else {
        return Ok(image);
    };
    let count = dynamic
        .iter()
        .position(|entry| entry.tag32(endian) == Some(elf::DT_NULL))
        .context("unterminated dynamic segment")?;
    let entries = &dynamic[..count];
    let value = |tag| {
        entries
            .iter()
            .find(|entry| entry.tag32(endian) == Some(tag))
            .map(|entry| entry.d_val(endian))
    };
    let address = value(elf::DT_STRTAB).context("missing DT_STRTAB")?;
    let size = value(elf::DT_STRSZ).context("missing DT_STRSZ")?;
    let mut table = None;
    for segment in segments
        .iter()
        .filter(|seg| seg.p_type(endian) == elf::PT_LOAD)
    {
        if let Some(data) = segment
            .data_range(endian, bytes, address, size)
            .map_err(|_| anyhow::anyhow!("invalid load segment"))?
        {
            table = Some(StringTable::new(data, 0, size));
            break;
        }
    }
    let strings = table.context("dynamic string table is outside loadable segments")?;
    for entry in entries {
        let string =
            || -> Result<String> { Ok(str::from_utf8(entry.string(endian, strings)?)?.to_owned()) };
        match entry.tag32(endian) {
            Some(elf::DT_NEEDED) => image.imports.push(string()?),
            Some(tag @ (elf::DT_RPATH | elf::DT_RUNPATH)) => {
                ensure!(image.search.is_none(), "multiple ELF search paths");
                image.search = Some(string()?);
                image.legacy_rpath = tag == elf::DT_RPATH;
            }
            Some(elf::DT_FILTER | elf::DT_AUXILIARY | elf::DT_AUDIT | elf::DT_DEPAUDIT) => {
                bail!("unsupported ELF filter or audit dependency");
            }
            _ => {}
        }
    }
    Ok(image)
}
