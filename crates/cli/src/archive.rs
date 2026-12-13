//! Expand a release archive in a private staging directory for the packer.
use anyhow::{Context, Result, ensure};
use flate2::read::MultiGzDecoder;
use std::ffi::OsStr;
#[cfg(unix)]
use std::io::Read;
#[cfg(unix)]
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::{fs, io};
use tinfoil_runtime::check_archive_path;

pub(super) fn unpack(input: &Path, stage: &Path) -> Result<PathBuf> {
    let filename = input.as_os_str().as_encoded_bytes();
    ensure!(
        filename.ends_with(b".tar.gz") || filename.ends_with(b".tgz"),
        "expected a .tar.gz or .tgz release archive"
    );
    let contents = stage.join("contents");
    fs::create_dir(&contents)?;
    let mut archive = tar::Archive::new(MultiGzDecoder::new(fs::File::open(input)?));
    archive.set_overwrite(false);
    archive.set_mask(0o022);
    #[cfg(unix)]
    let mut sidecars = Vec::new();
    for entry in archive.entries()? {
        let mut entry = entry?;
        let path = entry.path()?;
        check_archive_path(&path)?;
        let kind = entry.header().entry_type();
        if kind.is_dir() {
            // Some tar writers list read-only directories before their children.
            // Staging directories must remain writable for extraction and cleanup.
            fs::create_dir_all(contents.join(path))?;
        } else {
            ensure!(
                kind.is_file(),
                "unsupported link or special file in release archive: {path:?}"
            );
            ensure!(path.file_name().is_some(), "empty release file path");
            #[cfg(unix)]
            if path
                .file_name()
                .is_some_and(|name| name.as_bytes().starts_with(b"._"))
            {
                sidecars.push(contents.join(path));
            }
            ensure!(entry.unpack_in(&contents)?, "unsafe release archive path");
        }
    }
    // Tar iteration can end before the decoder has checked the gzip trailer.
    io::copy(&mut archive.into_inner(), &mut io::sink())?;
    #[cfg(unix)]
    for path in sidecars {
        remove_appledouble(&path)?;
    }

    let root = release_root(contents)?;
    let name = manifest_name(&root)?;
    let releases = stage.join("release");
    fs::create_dir(&releases)?;
    let named = releases.join(name);
    fs::rename(root, &named)?;
    Ok(named)
}

// macOS tar stores extended attributes in ._ entries alongside their files.
// An application can also ship ordinary ._ files, so check the AppleDouble v2
// signature, sibling and entry offsets before dropping a sidecar.
#[cfg(unix)]
fn remove_appledouble(path: &Path) -> io::Result<()> {
    let Some(sibling) = path
        .file_name()
        .and_then(|name| name.as_bytes().strip_prefix(b"._"))
    else {
        return Ok(());
    };
    let sibling = Path::new(OsStr::from_bytes(sibling));
    if sibling.file_name().is_none() || !path.with_file_name(sibling).try_exists()? {
        return Ok(());
    }
    let file = fs::File::open(path)?;
    let size = file.metadata()?.len();
    let mut header = [0; 26];
    if size < header.len() as u64 {
        return Ok(());
    }
    let mut reader = io::BufReader::new(file);
    reader.read_exact(&mut header)?;
    let entries = u64::from(u16::from_be_bytes([header[24], header[25]]));
    let data_start = 26 + 12 * entries;
    if !header.starts_with(b"\0\x05\x16\x07\0\x02\0\0") || entries == 0 || data_start > size {
        return Ok(());
    }
    for _ in 0..entries {
        let mut descriptor = [[0; 4]; 3];
        for field in &mut descriptor {
            reader.read_exact(field)?;
        }
        let [id, offset, length] = descriptor.map(|field| u64::from(u32::from_be_bytes(field)));
        if id == 0 || offset < data_start || offset + length > size {
            return Ok(());
        }
    }
    fs::remove_file(path)
}

fn release_root(contents: PathBuf) -> Result<PathBuf> {
    if contents.join("releases/start_erl.data").is_file() {
        return Ok(contents);
    }
    let expected =
        "expected releases/start_erl.data at the archive root or in one enclosing directory";
    let mut entries = fs::read_dir(contents)?;
    let first = entries.next().transpose()?.context(expected)?.path();
    ensure!(
        entries.next().transpose()?.is_none() && first.join("releases/start_erl.data").is_file(),
        "{expected}"
    );
    Ok(first)
}

fn manifest_name(root: &Path) -> Result<String> {
    let releases = root.join("releases");
    let data = fs::read_to_string(releases.join("start_erl.data"))?;
    let fields: Vec<_> = data.split_whitespace().collect();
    let [_, version] = fields[..] else {
        anyhow::bail!("expected ERTS and release versions in releases/start_erl.data");
    };
    ensure!(
        version != "." && version != ".." && !version.contains('/'),
        "invalid release version in releases/start_erl.data"
    );
    let mut name = None;
    for entry in fs::read_dir(releases.join(version))
        .with_context(|| format!("locate releases/{version} from releases/start_erl.data"))?
    {
        let entry = entry?;
        let path = entry.path();
        if path.extension() == Some(OsStr::new("rel")) && entry.file_type()?.is_file() {
            ensure!(
                name.is_none(),
                "multiple .rel manifests in releases/{version}"
            );
            let stem = path
                .file_stem()
                .and_then(OsStr::to_str)
                .context("invalid release name")?;
            ensure!(
                tinfoil_runtime::valid_app(stem),
                "invalid release name {stem:?}"
            );
            name = Some(stem.to_owned());
        }
    }
    name.with_context(|| format!("missing .rel manifest in releases/{version}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::{Compression, write::GzEncoder};
    #[cfg(unix)]
    use std::os::unix::fs::PermissionsExt;
    use tar::{Builder, EntryType, Header};

    fn write_archive(path: &Path, enclosing: &Path, extra: &[(&str, EntryType)]) -> Result<()> {
        let output = GzEncoder::new(fs::File::create(path)?, Compression::fast());
        let mut tar = Builder::new(output);
        let mut append = |name: &str, kind, mode, bytes: &[u8]| -> Result<()> {
            let mut header = Header::new_gnu();
            header.set_entry_type(kind);
            header.set_mode(mode);
            header.set_size(bytes.len() as u64);
            tar.append_data(&mut header, enclosing.join(name), bytes)?;
            Ok(())
        };
        append(".", EntryType::Directory, 0o555, b"")?;
        append("bin", EntryType::Directory, 0o555, b"")?;
        append("bin/demo", EntryType::Regular, 0o755, b"launcher")?;
        append(
            "releases/start_erl.data",
            EntryType::Regular,
            0o644,
            b"17 1.2.3\n",
        )?;
        append("releases/1.2.3/demo.rel", EntryType::Regular, 0o644, b"")?;
        for &(name, kind) in extra {
            append(name, kind, 0o644, b"")?;
        }
        tar.into_inner()?.finish()?;
        Ok(())
    }

    #[test]
    fn archive_entries_must_stay_relative_to_the_release() {
        assert!(check_archive_path(Path::new("./bin/demo")).is_ok());
        for path in ["/bin/demo", "../bin/demo", "bin/../demo"] {
            assert!(check_archive_path(Path::new(path)).is_err(), "{path}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn discards_mac_metadata_but_preserves_application_dot_underscore_files() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let mut header = [0; 38]; // One empty resource fork at the end of the entry table.
        header[..8].copy_from_slice(b"\0\x05\x16\x07\0\x02\0\0");
        header[25] = 1;
        header[29] = 2;
        header[33] = 38;
        let sidecar = tmp.path().join("._demo");
        fs::write(&sidecar, header)?;
        remove_appledouble(&sidecar)?;
        assert!(sidecar.exists());
        fs::write(tmp.path().join("demo"), b"application file")?;
        let mut invalid = header;
        invalid[33] = 0; // Offset points inside the header.
        for contents in [
            b"ordinary file".as_slice(),
            &header[..26],
            &invalid,
            &header,
        ] {
            fs::write(&sidecar, contents)?;
            remove_appledouble(&sidecar)?;
            assert_eq!(sidecar.exists(), contents != header);
        }
        Ok(())
    }

    #[test]
    fn flat_and_wrapped_releases_take_their_name_from_the_active_manifest() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        for (filename, enclosing) in [("renamed.tar.gz", "."), ("artifact.tgz", "outer")] {
            let input = tmp.path().join(filename);
            write_archive(
                &input,
                Path::new(enclosing),
                &[("releases/0.9/old.rel", EntryType::Regular)],
            )?;
            let stage = tempfile::tempdir_in(tmp.path())?;
            let root = unpack(&input, stage.path())?;
            assert_eq!(root.file_name().unwrap(), "demo");
            let launcher = root.join("bin/demo");
            assert_eq!(fs::read(&launcher)?, b"launcher");
            #[cfg(unix)]
            assert_ne!(launcher.metadata()?.permissions().mode() & 0o100, 0);
        }
        Ok(())
    }

    #[test]
    fn rejects_links_duplicate_files_and_ambiguous_release_manifests() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        for (name, kind) in [
            ("linked-dir", EntryType::Symlink),
            ("linked-file", EntryType::Link),
            ("bin/demo", EntryType::Regular),
            ("releases/1.2.3/other.rel", EntryType::Regular),
        ] {
            let input = tmp.path().join("demo.tgz");
            write_archive(&input, Path::new("."), &[(name, kind)])?;
            let stage = tempfile::tempdir_in(tmp.path())?;
            assert!(unpack(&input, stage.path()).is_err(), "accepted {name}");
        }
        Ok(())
    }

    #[test]
    fn validates_gzip_trailer_after_the_last_tar_entry() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let input = tmp.path().join("demo.tgz");
        write_archive(&input, Path::new("."), &[])?;
        let file = fs::File::options().write(true).open(&input)?;
        file.set_len(file.metadata()?.len() - 1)?;
        let stage = tempfile::tempdir_in(tmp.path())?;
        assert!(unpack(&input, stage.path()).is_err());
        Ok(())
    }
}
