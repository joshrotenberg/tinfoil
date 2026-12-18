//! Linux ignores bytes beyond the ELF load segments. Keep the original image
//! intact and place the existing bundle trailer at the physical end of file.
use anyhow::{Context, Result, ensure};
use object::{Architecture, Object, ObjectKind, ObjectSection, read::elf::ElfFile64};

#[cfg(target_arch = "aarch64")]
const ARCHITECTURE: Architecture = Architecture::Aarch64;
#[cfg(target_arch = "x86_64")]
const ARCHITECTURE: Architecture = Architecture::X86_64;

fn check_launcher(buf: &[u8], reading: bool) -> Result<()> {
    let elf: ElfFile64<'_> = ElfFile64::parse(buf).context("expected an ELF64 executable")?;
    ensure!(
        elf.architecture() == ARCHITECTURE
            && elf.is_little_endian()
            && matches!(elf.kind(), ObjectKind::Executable | ObjectKind::Dynamic)
            && elf.entry() != 0,
        "expected a Linux {} executable",
        std::env::consts::ARCH
    );
    let marker = |name| {
        elf.section_by_name(name)
            .and_then(|section| section.data().ok())
    };
    ensure!(
        marker(".tinfoil.v3") == Some(&[1][..])
            || (reading && marker(".tinfoil.v2") == Some(&[1][..])),
        "expected a matching tinfoil-launcher build"
    );
    Ok(())
}

pub(crate) fn bundle_data(buf: &[u8]) -> Result<&[u8]> {
    check_launcher(buf, true)?;
    Ok(buf)
}

pub(crate) fn append(host: &mut Vec<u8>, payload: &[u8]) -> Result<()> {
    check_launcher(host, false)?;
    host.extend_from_slice(payload);
    Ok(())
}
