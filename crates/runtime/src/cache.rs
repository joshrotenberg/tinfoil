use anyhow::{Context, Result, ensure};
#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::{env, fs, io};

pub(crate) fn materialize(archive: &[u8], digest: &[u8; 32], name: &str) -> Result<PathBuf> {
    let cache = match env::var_os("TINFOIL_CACHE_DIR") {
        Some(path) => PathBuf::from(path),
        #[cfg(target_os = "linux")]
        None => linux_cache(
            env::var_os("XDG_CACHE_HOME").map(PathBuf::from),
            env::var_os("HOME").map(PathBuf::from),
        )?,
        #[cfg(target_os = "macos")]
        None => PathBuf::from(env::var_os("HOME").context("set HOME or TINFOIL_CACHE_DIR")?)
            .join("Library/Caches/tinfoil-spike"),
        #[cfg(windows)]
        None => PathBuf::from(
            env::var_os("LOCALAPPDATA").context("set LOCALAPPDATA or TINFOIL_CACHE_DIR")?,
        )
        .join("tinfoil"),
    };
    install(&cache, archive, digest, name).with_context(|| format!("cache {}", cache.display()))
}

#[cfg(target_os = "linux")]
fn linux_cache(xdg: Option<PathBuf>, home: Option<PathBuf>) -> Result<PathBuf> {
    let base = xdg
        .filter(|path| path.is_absolute())
        .or_else(|| {
            home.filter(|path| path.is_absolute())
                .map(|path| path.join(".cache"))
        })
        .context("set HOME, XDG_CACHE_HOME or TINFOIL_CACHE_DIR")?;
    Ok(base.join("tinfoil-spike"))
}

fn install(cache: &Path, archive: &[u8], digest: &[u8; 32], name: &str) -> Result<PathBuf> {
    let mut builder = fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    builder.mode(0o700);
    builder.create(cache)?;
    let meta = cache.symlink_metadata()?;
    ensure!(meta.is_dir(), "expected a private cache directory");
    #[cfg(unix)]
    ensure!(
        meta.permissions().mode() & 0o022 == 0,
        "expected a private cache directory"
    );
    let key: String = digest.iter().map(|b| format!("{b:02x}")).collect();
    let root = cache.join(key);
    match root.symlink_metadata() {
        Ok(_) => {
            return ready(root.clone(), name).with_context(|| {
                format!(
                    "invalid cache entry at {}. Move it aside and relaunch to extract a fresh copy",
                    root.display()
                )
            });
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }

    // Concurrent cold starts may unpack twice. Only a complete tree becomes visible.
    let mut builder = tempfile::Builder::new();
    #[cfg(unix)]
    builder.permissions(fs::Permissions::from_mode(0o700));
    let stage = builder.prefix("stage-").tempdir_in(cache)?;
    unpack(archive, stage.path())?;
    #[cfg(all(target_os = "linux", target_env = "musl"))]
    {
        let published = cache.canonicalize()?.join(root.file_name().unwrap());
        super::musl::prepare(stage.path(), &published)?;
    }
    fs::File::create_new(stage.path().join(".tinfoil-ready"))?;
    ready(stage.path().to_owned(), name)?;
    match fs::rename(stage.path(), &root) {
        Ok(()) => Ok(root),
        Err(err)
            if matches!(
                err.kind(),
                io::ErrorKind::AlreadyExists
                    | io::ErrorKind::DirectoryNotEmpty
                    | io::ErrorKind::PermissionDenied
            ) && root.exists() =>
        {
            ready(root, name)
        }
        Err(err) => Err(err.into()),
    }
}

fn ready(root: PathBuf, name: &str) -> Result<PathBuf> {
    let bin = root.join("bin");
    ensure!(
        root.symlink_metadata()?.is_dir()
            && root.join(".tinfoil-ready").symlink_metadata()?.is_file()
            && bin.symlink_metadata()?.is_dir(),
        "invalid cached release {}",
        root.display()
    );
    super::mix::check_release_script(&root, name)?;
    Ok(root)
}

fn unpack(bytes: &[u8], stage: &Path) -> Result<()> {
    let mut archive = tar::Archive::new(zstd::Decoder::new(bytes)?);
    archive.set_overwrite(false);
    archive.set_mask(0o077);
    for entry in archive.entries()? {
        let mut entry = entry?;
        let kind = entry.header().entry_type();
        ensure!(
            kind.is_file() || kind.is_dir(),
            "unsupported release entry {:?}",
            entry.path()?
        );
        super::check_archive_path(&entry.path()?)?;
        ensure!(
            entry.unpack_in(stage)?,
            "release path escapes staging directory"
        );
    }
    // Read through the frame trailer even if the tar end marker came first.
    io::copy(&mut archive.into_inner(), &mut io::sink())?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_cache_uses_only_absolute_xdg_paths() {
        assert_eq!(
            linux_cache(Some("/custom".into()), None).unwrap(),
            Path::new("/custom/tinfoil-spike")
        );
        for xdg in [None, Some("".into()), Some("relative".into())] {
            assert_eq!(
                linux_cache(xdg, Some("/home/me".into())).unwrap(),
                Path::new("/home/me/.cache/tinfoil-spike")
            );
        }
        assert!(linux_cache(None, None).is_err());
    }

    fn payload(kind: tar::EntryType) -> Vec<u8> {
        let mut tar = tar::Builder::new(Vec::new());
        let mut header = tar::Header::new_gnu();
        header.set_entry_type(kind);
        header.set_mode(0o755);
        header.set_size(0);
        tar.append_data(
            &mut header,
            super::super::mix::release_script(Path::new("."), "demo"),
            io::empty(),
        )
        .unwrap();
        zstd::encode_all(tar.into_inner().unwrap().as_slice(), 1).unwrap()
    }

    #[test]
    fn concurrent_cold_starts_publish_one_release() {
        let parent = tempfile::tempdir().unwrap();
        let cache = parent.path().join("cache");
        let archive = payload(tar::EntryType::Regular);
        let run = || install(&cache, &archive, &[0xab; 32], "demo").unwrap();
        std::thread::scope(|s| {
            let other = s.spawn(run);
            assert_eq!(run(), other.join().unwrap());
        });
        assert_eq!(cache.read_dir().unwrap().count(), 1);
        assert_eq!(run(), cache.join("ab".repeat(32)));
    }

    #[test]
    fn links_and_incomplete_trees_cannot_be_published_or_reused() {
        let parent = tempfile::tempdir().unwrap();
        let cache = parent.path().join("cache");
        let run = |kind| install(&cache, &payload(kind), &[0; 32], "demo");
        assert!(run(tar::EntryType::Symlink).is_err());
        assert_eq!(cache.read_dir().unwrap().count(), 0);
        let root = cache.join("00".repeat(32));
        fs::create_dir(&root).unwrap();
        assert!(run(tar::EntryType::Regular).is_err());
        fs::remove_dir(&root).unwrap();
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(parent.path(), &root).unwrap();
            assert!(run(tar::EntryType::Regular).is_err());
        }
    }
}
