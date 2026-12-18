//! PE32+ launchers carry the bundle in an overlay after the executable image.
use anyhow::{Context, Result, ensure};
use object::{Architecture, Object, ObjectKind, ObjectSection, read::pe::PeFile64};

pub(crate) fn bundle_data(buf: &[u8]) -> Result<&[u8]> {
    let image = PeFile64::parse(buf).context("expected a PE32+ launcher")?;
    ensure!(
        image.architecture() == Architecture::X86_64
            && image.kind() == ObjectKind::Executable
            && image.entry() != 0
            && image.section_by_name(".tfhost").is_some_and(|section| {
                section.data().is_ok_and(|bytes| bytes.first() == Some(&1))
            }),
        "expected a matching Windows x86-64 tinfoil-launcher build"
    );
    Ok(buf)
}

pub(crate) fn append(host: &mut Vec<u8>, payload: &[u8]) -> Result<()> {
    bundle_data(host)?;
    host.extend_from_slice(payload);
    Ok(())
}
