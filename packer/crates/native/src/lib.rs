//! Inspect and stage native dependencies for the platform building the release.
//! Neither backend executes the release being inspected.

#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "macos")]
pub use macos::{DeploymentTarget, MacOsVersion, Plan, check_launcher};

#[cfg(all(
    target_os = "linux",
    any(target_env = "gnu", target_env = "musl"),
    any(target_arch = "x86_64", target_arch = "aarch64")
))]
mod linux;
#[cfg(all(
    target_os = "linux",
    any(target_env = "gnu", target_env = "musl"),
    any(target_arch = "x86_64", target_arch = "aarch64")
))]
pub use linux::{Plan, check_launcher};

#[cfg(all(windows, target_arch = "x86_64"))]
mod windows;
#[cfg(all(windows, target_arch = "x86_64"))]
pub use windows::{Plan, check_launcher};

#[cfg(not(any(
    all(windows, target_arch = "x86_64"),
    target_os = "macos",
    all(
        target_os = "linux",
        any(target_env = "gnu", target_env = "musl"),
        any(target_arch = "x86_64", target_arch = "aarch64")
    )
)))]
compile_error!("unsupported packaging target");

use anyhow::{Context, Result, bail, ensure};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use walkdir::WalkDir;

/// Validate canonical source paths before copying. Backends patch and re-inspect
/// this private sibling of the destination, then publish it with one rename.
fn stage(
    root: &Path,
    output: &Path,
    copies: &BTreeMap<PathBuf, PathBuf>,
    allow: &[PathBuf],
    extra_files: &[&Path],
    automatic: &[&Path],
) -> Result<tempfile::TempDir> {
    let parent = output
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."))
        .canonicalize()?;
    ensure!(
        !parent.starts_with(root),
        "output must be outside the source release"
    );
    match output.symlink_metadata() {
        Ok(_) => bail!("refusing to replace {}", output.display()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }
    let allowed = allow
        .iter()
        .map(|p| {
            let canonical = p
                .canonicalize()
                .with_context(|| format!("resolve allowed path {}", p.display()))?;
            ensure!(
                canonical.is_dir(),
                "--allow requires a directory: {}",
                p.display()
            );
            Ok(canonical)
        })
        .collect::<Result<Vec<_>>>()?;
    for source in copies
        .values()
        .map(PathBuf::as_path)
        .chain(extra_files.iter().copied())
    {
        ensure!(
            allowed.iter().any(|p| source.starts_with(p)) || automatic.contains(&source),
            "external file {} is outside allowed roots; review native inspect and pass --allow <directory>",
            source.display()
        );
    }
    let stage = tempfile::tempdir_in(parent)?;
    let tree = stage.path();
    for item in WalkDir::new(root).min_depth(1) {
        let item = item?;
        let dest = tree.join(item.path().strip_prefix(root)?);
        if item.file_type().is_dir() {
            fs::create_dir(&dest)?;
        } else {
            ensure!(
                item.file_type().is_file(),
                "unsupported link or special file {}",
                item.path().display()
            );
            fs::copy(item.path(), dest)?;
        }
    }
    if !copies.is_empty() {
        fs::create_dir_all(tree.join("native"))?;
        for (dest, source) in copies {
            fs::File::create_new(tree.join(dest)).with_context(|| {
                format!(
                    "cannot reserve {}; check filename collisions",
                    dest.display()
                )
            })?;
            fs::copy(source, tree.join(dest))?;
        }
    }
    Ok(stage)
}
