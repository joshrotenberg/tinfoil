//! Inspect the current architecture's slice of an image without loading or executing it.
use crate::MacOsVersion;
use anyhow::{Context, Result, bail, ensure};
use object::LittleEndian as Le;
use object::macho::{self as m, MachHeader64};
use object::read::macho::{
    FatArch, FatArch32, FatArch64, LoadCommandVariant, MachHeader, MachOFatFile,
};
use std::fs::File;
use std::io::{ErrorKind, Read};
use std::path::Path;

#[cfg(target_arch = "aarch64")]
pub(super) const CPU_TYPE: u32 = m::CPU_TYPE_ARM64;
#[cfg(target_arch = "x86_64")]
pub(super) const CPU_TYPE: u32 = m::CPU_TYPE_X86_64;

#[cfg(all(test, target_arch = "aarch64"))]
const OTHER_CPU_TYPE: u32 = m::CPU_TYPE_X86_64;
#[cfg(all(test, target_arch = "x86_64"))]
const OTHER_CPU_TYPE: u32 = m::CPU_TYPE_ARM64;

#[derive(Debug, Default)]
pub(crate) struct Image {
    pub(crate) universal: bool,
    pub minimum_macos: Option<MacOsVersion>,
    pub id: Option<String>,
    pub imports: Vec<String>,
    pub rpaths: Vec<String>,
}

pub(crate) fn read(path: &Path) -> Result<Option<Image>> {
    inspect(File::open(path).with_context(|| format!("open {}", path.display()))?)
        .with_context(|| format!("inspect {}", path.display()))
}

fn inspect(mut file: impl Read) -> Result<Option<Image>> {
    // Most files in a release are ordinary BEAM modules or assets.
    let mut prefix = [0; 4];
    if let Err(error) = file.read_exact(&mut prefix) {
        if error.kind() == ErrorKind::UnexpectedEof {
            return Ok(None);
        }
        return Err(error.into());
    }
    let magic = u32::from_be_bytes(prefix);
    match magic {
        m::MH_CIGAM_64 | m::FAT_MAGIC | m::FAT_MAGIC_64 => {}
        m::MH_MAGIC | m::MH_CIGAM | m::MH_MAGIC_64 | m::FAT_CIGAM | m::FAT_CIGAM_64 => {
            bail!("expected a little-endian 64-bit Mach-O image or standard universal binary")
        }
        _ => return Ok(None),
    }
    let mut bytes = Vec::from(prefix);
    file.read_to_end(&mut bytes)?;
    let universal = matches!(magic, m::FAT_MAGIC | m::FAT_MAGIC_64);
    let slice = match magic {
        // Java class files and 32-bit fat headers both start with CAFEBABE.
        // A high arch count alone cannot identify a class file.
        m::FAT_MAGIC if is_class_header(&bytes[4..]) => return Ok(None),
        m::FAT_MAGIC => native_slice::<FatArch32>(&bytes)?,
        m::FAT_MAGIC_64 => native_slice::<FatArch64>(&bytes)?,
        _ => &bytes,
    };
    let header = MachHeader64::<Le>::parse(slice, 0)?;
    let endian = header.endian()?;
    ensure!(
        header.cputype(endian) == CPU_TYPE,
        "Mach-O image targets a different architecture"
    );

    let mut image = Image {
        universal,
        ..Image::default()
    };
    let mut total = 0;
    let mut has_foreign_target = false;
    let mut macos_minimum = 0;
    for command in header.load_commands(endian, slice, 0)? {
        let command = command?;
        ensure!(
            command.cmdsize().is_multiple_of(8),
            "unaligned load command"
        );
        total += command.cmdsize();
        let path = |field: m::LcStr<Le>, min: usize| -> Result<String> {
            ensure!(
                field.offset.get(endian) as usize >= min,
                "invalid path offset"
            );
            let bytes = command.string(endian, field)?;
            ensure!(!bytes.is_empty(), "empty Mach-O path");
            Ok(str::from_utf8(bytes)
                .context("non-UTF-8 Mach-O path")?
                .to_owned())
        };
        match command.variant()? {
            // Includes weak, lazy, upward and re-exported dependencies.
            LoadCommandVariant::Dylib(d) => image.imports.push(path(d.dylib.name, size_of_val(d))?),
            LoadCommandVariant::IdDylib(d) => {
                ensure!(image.id.is_none(), "duplicate LC_ID_DYLIB");
                image.id = Some(path(d.dylib.name, size_of_val(d))?);
            }
            LoadCommandVariant::Rpath(r) => image.rpaths.push(path(r.path, size_of_val(r))?),
            LoadCommandVariant::BuildVersion(v) => {
                let payload_size = (command.cmdsize() as usize)
                    .checked_sub(size_of_val(v))
                    .context("truncated LC_BUILD_VERSION")?;
                ensure!(
                    payload_size
                        == v.ntools.get(endian) as usize * size_of::<m::BuildToolVersion<Le>>(),
                    "invalid LC_BUILD_VERSION tool count"
                );
                if v.platform.get(endian) == m::PLATFORM_MACOS {
                    macos_minimum = macos_minimum.max(v.minos.get(endian));
                } else {
                    has_foreign_target = true;
                }
            }
            LoadCommandVariant::VersionMin(v) => {
                if command.cmd() == m::LC_VERSION_MIN_MACOSX {
                    macos_minimum = macos_minimum.max(v.version.get(endian));
                } else {
                    has_foreign_target = true;
                }
            }
            _ => {}
        }
    }
    if macos_minimum != 0 {
        ensure!(macos_minimum >> 16 != 0, "invalid macOS deployment target");
        image.minimum_macos = Some(MacOsVersion(macos_minimum));
    }
    // A slice can target both macOS and Mac Catalyst. Only the macOS version applies.
    ensure!(
        !has_foreign_target || image.minimum_macos.is_some(),
        "Mach-O image declares a non-macOS platform without a macOS deployment target"
    );
    ensure!(
        total == header.sizeofcmds(endian),
        "inconsistent load command count"
    );
    Ok(Some(image))
}

fn native_slice<A: FatArch>(data: &[u8]) -> Result<&[u8]> {
    let fat = MachOFatFile::<A>::parse(data)?;
    let arch = fat
        .arches()
        .iter()
        .find(|arch| arch.cputype() == CPU_TYPE)
        .context("universal binary has no slice for this architecture")?;
    Ok(arch.data(data)?)
}

// Check the class-file version, constant pool layout and this_class index
// (JVMS §4). Version and magic alone also match a broken fat architecture table.
fn is_class_header(mut data: &[u8]) -> bool {
    fn u16be(data: &mut &[u8]) -> Option<u16> {
        Some(u16::from_be_bytes(data.split_off(..2)?.try_into().ok()?))
    }

    fn parse(data: &mut &[u8]) -> Option<()> {
        let _minor = u16be(data)?;
        if u16be(data)? < 45 {
            return None;
        }
        let count = usize::from(u16be(data)?);
        if count < 2 || count > data.len() {
            return None;
        }
        let mut tags = vec![0u8; count];
        let mut index = 1;
        while index < count {
            let tag = *data.split_off_first()?;
            tags[index] = tag;
            let size = match tag {
                1 => usize::from(u16be(data)?), // UTF-8
                3 | 4 | 9..=12 | 17 | 18 => 4,  // u32 or two u16s
                5 | 6 if index + 1 < count => {
                    index += 1;
                    8
                } // long, double
                7 | 8 | 16 | 19 | 20 => 2,      // one u16
                15 => 3,                        // method handle
                _ => return None,
            };
            data.split_off(..size)?;
            index += 1;
        }
        let _flags = u16be(data)?;
        let this = usize::from(u16be(data)?);
        let parent = usize::from(u16be(data)?);
        (tags.get(this) == Some(&7) && (parent == 0 || tags.get(parent) == Some(&7))).then_some(())
    }
    parse(&mut data).is_some()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn thin(cpu: u32, commands: &[(u32, &str)]) -> Vec<u8> {
        let mut body = Vec::new();
        for &(kind, path) in commands {
            let offset = if kind == m::LC_RPATH { 12 } else { 24 };
            let size = (offset + path.len() + 1).next_multiple_of(8);
            let start = body.len();
            body.extend(
                [kind, size as u32, offset as u32]
                    .into_iter()
                    .flat_map(u32::to_le_bytes),
            );
            body.resize(start + offset, 0);
            body.extend(path.as_bytes());
            body.resize(start + size, 0);
        }
        let header = [
            m::MH_MAGIC_64,
            cpu,
            0,
            m::MH_DYLIB,
            commands.len() as u32,
            body.len() as u32,
            0,
            0,
        ];
        header
            .into_iter()
            .flat_map(u32::to_le_bytes)
            .chain(body)
            .collect()
    }

    fn with_commands(mut file: Vec<u8>, commands: &[&[u32]]) -> Vec<u8> {
        let count = u32::from_le_bytes(file[16..20].try_into().unwrap());
        file[16..20].copy_from_slice(&(count + commands.len() as u32).to_le_bytes());
        for command in commands {
            file.extend(command.iter().flat_map(|v| v.to_le_bytes()));
        }
        let command_bytes = (file.len() - 32) as u32;
        file[20..24].copy_from_slice(&command_bytes.to_le_bytes());
        file
    }

    #[test]
    fn reads_macos_deployment_target_instead_of_sdk_or_other_platform() -> Result<()> {
        let target = |commands: &[&[u32]]| -> Result<Option<MacOsVersion>> {
            let file = with_commands(thin(CPU_TYPE, &[]), commands);
            Ok(inspect(file.as_slice())?.unwrap().minimum_macos)
        };
        let build = [
            m::LC_BUILD_VERSION,
            24,
            m::PLATFORM_MACOS,
            0x1b0201,
            0x1b0300,
            0,
        ];
        let catalyst = [
            m::LC_BUILD_VERSION,
            24,
            m::PLATFORM_MACCATALYST,
            0x1c0000,
            0x1c0100,
            0,
        ];
        let old = [m::LC_VERSION_MIN_MACOSX, 16, 0x0b0100, 0x0f0000];
        let ios = [m::LC_VERSION_MIN_IPHONEOS, 16, 0x0c0000, 0x100000];
        assert_eq!(target(&[&build, &catalyst])?, Some("27.2.1".parse()?));
        assert_eq!(target(&[&old])?, Some("11.1".parse()?));
        assert!(target(&[&ios]).is_err());
        assert!(target(&[&catalyst]).is_err());
        assert_eq!(target(&[])?, None);
        let mut malformed = build;
        malformed[5] = 1;
        assert!(target(&[&malformed]).is_err());
        assert!(target(&[&[m::LC_BUILD_VERSION, 16, m::PLATFORM_MACOS, 0x1b0200]]).is_err());
        Ok(())
    }

    #[test]
    fn separates_id_rpaths_and_imports_in_order() {
        let file = thin(
            CPU_TYPE,
            &[
                (m::LC_ID_DYLIB, "@rpath/self.dylib"),
                (m::LC_RPATH, "@loader_path/lib"),
                (m::LC_LOAD_DYLIB, "/with space/a"),
                (m::LC_LOAD_WEAK_DYLIB, "b"),
                (m::LC_REEXPORT_DYLIB, "c"),
                (m::LC_LOAD_UPWARD_DYLIB, "d"),
            ],
        );
        let image = inspect(file.as_slice()).unwrap().unwrap();
        assert!(!image.universal);
        assert_eq!(image.id.as_deref(), Some("@rpath/self.dylib"));
        assert_eq!(image.rpaths, ["@loader_path/lib"]);
        assert_eq!(image.imports, ["/with space/a", "b", "c", "d"]);
    }

    #[test]
    fn selects_the_native_slice_and_rejects_missing_architecture() {
        let x86 = with_commands(
            thin(OTHER_CPU_TYPE, &[]),
            &[&[m::LC_VERSION_MIN_MACOSX, 16, 0x0a0e00, 0x0f0000]],
        );
        let arm = with_commands(
            thin(CPU_TYPE, &[(m::LC_LOAD_DYLIB, "arm")]),
            &[&[
                m::LC_BUILD_VERSION,
                24,
                m::PLATFORM_MACOS,
                0x0d0100,
                0x0f0000,
                0,
            ]],
        );
        let fat = [
            m::FAT_MAGIC,
            2,
            OTHER_CPU_TYPE,
            3,
            48,
            x86.len() as u32,
            3,
            CPU_TYPE,
            0,
            48 + x86.len() as u32,
            arm.len() as u32,
            3,
        ];
        let mut file: Vec<_> = fat
            .into_iter()
            .flat_map(u32::to_be_bytes)
            .chain(x86)
            .chain(arm)
            .collect();
        let image = inspect(file.as_slice()).unwrap().unwrap();
        assert!(image.universal);
        assert_eq!(image.imports, ["arm"]);
        assert_eq!(image.minimum_macos.unwrap().to_string(), "13.1");
        // A declaration in the Intel slice must never fill a gap in the arm64 slice.
        let minos = file.len() - 12;
        file[minos..minos + 4].fill(0);
        assert_eq!(
            inspect(file.as_slice()).unwrap().unwrap().minimum_macos,
            None
        );
        file[7] = 1;
        assert!(inspect(file.as_slice()).is_err());
    }

    #[test]
    fn marks_single_slice_fat64_as_universal_too() {
        let arm = thin(CPU_TYPE, &[]);
        let header = [
            m::FAT_MAGIC_64,
            1,
            CPU_TYPE,
            0,
            0,
            40,
            0,
            arm.len() as u32,
            3,
            0,
        ];
        let file: Vec<_> = header
            .into_iter()
            .flat_map(u32::to_be_bytes)
            .chain(arm)
            .collect();
        assert!(inspect(file.as_slice()).unwrap().unwrap().universal);
    }

    #[test]
    fn ignores_assets_but_rejects_damaged_or_foreign_images() {
        assert!(inspect(&b"FOR1...BEAM"[..]).unwrap().is_none());
        assert!(inspect(&b""[..]).unwrap().is_none());
        assert!(inspect(thin(OTHER_CPU_TYPE, &[]).as_slice()).is_err());
        let mut image = thin(CPU_TYPE, &[(m::LC_LOAD_DYLIB, "foo")]);
        image[40] = 1;
        assert!(inspect(image.as_slice()).is_err());
        assert!(inspect(&image[..33]).is_err());
    }

    #[test]
    fn distinguishes_java_classes_from_damaged_fat_images() {
        // Java 17 empty class A with a UTF-8 name, class reference and Object superclass.
        let class = b"\xCA\xFE\xBA\xBE\x00\x00\x00\x3D\x00\x05\x01\x00\x01A\x07\x00\x01\x01\x00\x10java/lang/Object\x07\x00\x03\x00\x21\x00\x02\x00\x04\x00\x00\x00\x00\x00\x00\x00\x00";
        assert!(inspect(class.as_slice()).unwrap().is_none());
        // The arch count is indistinguishable from the version above. The first
        // arm64 arch entry is real, but all following entries are missing.
        let broken: Vec<u8> = [m::FAT_MAGIC, 61, CPU_TYPE, 0, 4096, 32, 3]
            .into_iter()
            .flat_map(u32::to_be_bytes)
            .collect();
        assert!(inspect(broken.as_slice()).is_err());
        assert!(inspect(&class[..12]).is_err());
    }
}
