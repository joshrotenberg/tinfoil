//! Minimal support for thin 64-bit Mach-O executables produced by Apple's linker.
//! We store the bundle at the end of __LINKEDIT, before the ad hoc signature.
use anyhow::{Context, Result, ensure};

#[cfg(target_arch = "aarch64")]
const CPU_TYPE: u32 = 0x0100_000c;
#[cfg(target_arch = "x86_64")]
const CPU_TYPE: u32 = 0x0100_0007;

struct Layout {
    linkedit: usize,
    signature: Option<usize>,
}

fn word(buf: &[u8], at: usize) -> Result<u32> {
    let bytes = buf.get(at..at + 4).context("truncated Mach-O command")?;
    Ok(u32::from_le_bytes(bytes.try_into()?))
}

fn layout(buf: &[u8], reading: bool) -> Result<Layout> {
    ensure!(
        word(buf, 0)? == 0xfeed_facf && word(buf, 4)? == CPU_TYPE && word(buf, 12)? == 2,
        "expected a thin macOS executable for this architecture"
    );
    let mut pos = 32;
    let commands_end = pos + word(buf, 20)? as usize;
    ensure!(commands_end <= buf.len(), "truncated load commands");
    let mut is_launcher = false;
    let mut linkedit = None;
    let mut signature = None;
    for _ in 0..word(buf, 16)? {
        let size = word(buf, pos + 4)? as usize;
        ensure!(
            size >= 8 && pos + size <= commands_end,
            "invalid load command"
        );
        let cmd = &buf[pos..pos + size];
        match word(cmd, 0)? {
            0x19 if cmd.get(8..15) == Some(b"__TEXT\0") => {
                // segment_command_64 followed by nsects section_64 records.
                let count = word(cmd, 64)? as usize;
                ensure!(size == 72 + 80 * count, "invalid __TEXT sections");
                is_launcher |= cmd[72..].as_chunks::<80>().0.iter().any(|section| {
                    section.starts_with(b"__tfhost_v3\0")
                        || (reading
                            && (section.starts_with(b"__tfhost_v2\0")
                                || section.starts_with(b"__tfhost_v1\0")))
                });
            }
            0x19 if cmd.get(8..19) == Some(b"__LINKEDIT\0") => {
                ensure!(size >= 72, "truncated __LINKEDIT");
                linkedit = Some(pos);
            }
            0x1d => {
                let offset = word(cmd, 8)? as usize;
                ensure!(
                    offset + word(cmd, 12)? as usize == buf.len(),
                    "invalid code signature bounds"
                );
                signature = Some(offset);
            }
            _ => {}
        }
        pos += size;
    }
    ensure!(pos == commands_end, "inconsistent load command table");
    ensure!(is_launcher, "expected a matching tinfoil-launcher build");
    let linkedit = linkedit.context("missing __LINKEDIT")?;
    let read64 = |i| u64::from_le_bytes(buf[linkedit + i..linkedit + i + 8].try_into().unwrap());
    ensure!(
        read64(40).checked_add(read64(48)) == Some(buf.len() as u64),
        "unexpected data after __LINKEDIT"
    );
    Ok(Layout {
        linkedit,
        signature,
    })
}

pub(crate) fn bundle_data(buf: &[u8]) -> Result<&[u8]> {
    let end = layout(buf, true)?
        .signature
        .context("expected signed executable")?;
    Ok(&buf[..end])
}

pub(crate) fn append(host: &mut Vec<u8>, payload: &[u8]) -> Result<()> {
    let Layout {
        linkedit: pos,
        signature,
    } = layout(host, false)?;
    ensure!(
        signature.is_none(),
        "remove the old signature before bundling"
    );
    let offset = u64::from_le_bytes(host[pos + 40..pos + 48].try_into()?);
    // codesign aligns its blob to 16 bytes. Put any padding BEFORE the body.
    let end = (host.len() + payload.len()).next_multiple_of(16);
    ensure!(end < u32::MAX as usize, "bundle too large");
    host.resize(end - payload.len(), 0);
    host.extend_from_slice(payload);
    let size = end as u64 - offset;
    host[pos + 32..pos + 40].copy_from_slice(&size.next_multiple_of(16384).to_le_bytes());
    host[pos + 48..pos + 56].copy_from_slice(&size.to_le_bytes());
    Ok(())
}
