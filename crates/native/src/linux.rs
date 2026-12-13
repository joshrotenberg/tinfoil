//! Linux ELF backend. Preserve glibc system dependencies or stage a musl runtime.
mod elf;
#[cfg(test)]
mod tests;

use anyhow::{Context, Result, ensure};
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::{fmt, fs};
use walkdir::WalkDir;

#[derive(Default)]
struct Edit {
    runpath: Option<String>,
    strip_debug: bool,
    #[cfg(target_env = "musl")]
    relocate_interpreter: bool,
}

pub struct Plan {
    root: PathBuf,
    images: Vec<PathBuf>,
    copies: BTreeMap<PathBuf, PathBuf>,
    edits: BTreeMap<PathBuf, Edit>,
    system: BTreeSet<String>,
}

#[cfg(target_env = "musl")]
fn system(_: &str) -> bool {
    false
}

#[cfg(target_env = "gnu")]
fn system(name: &str) -> bool {
    name == Path::new(elf::INTERPRETER).file_name().unwrap()
        || matches!(
            name,
            "libc.so.6"
                | "libpthread.so.0"
                | "libdl.so.2"
                | "libm.so.6"
                | "librt.so.1"
                | "libresolv.so.2"
                | "libutil.so.1"
                | "libgcc_s.so.1"
                | "libstdc++.so.6"
                | "libatomic.so.1"
                | "libz.so.1"
                | "libtinfo.so.6"
                | "libncursesw.so.6"
                | "libncurses.so.6"
                | "libcrypto.so.3"
                | "libssl.so.3"
        )
}

pub fn check_launcher(path: &Path) -> Result<()> {
    let image = elf::read(path)?.context("expected an ELF launcher for this architecture")?;
    ensure!(
        image.search.is_none(),
        "launcher has a private library search path"
    );
    for name in image.imports {
        ensure!(system(&name), "launcher requires {name} before extraction");
    }
    Ok(())
}

// Never fall back to cwd, LD_LIBRARY_PATH, or an implicit build-host search.
fn expand(origin: &Path, value: &str) -> Result<PathBuf> {
    for prefix in ["$ORIGIN", "${ORIGIN}"] {
        if value == prefix {
            return Ok(origin.to_owned());
        }
        if let Some(rest) = value.strip_prefix(prefix).and_then(|s| s.strip_prefix('/')) {
            ensure!(
                !rest.starts_with('/') && !rest.contains('$'),
                "invalid ELF search path {value}"
            );
            return Ok(origin.join(rest));
        }
    }
    ensure!(
        Path::new(value).is_absolute() && !value.contains('$'),
        "unsupported ELF search path {value:?}"
    );
    Ok(value.into())
}

fn resolve(name: &str, dirs: &[PathBuf]) -> Result<Option<PathBuf>> {
    ensure!(
        !name.is_empty() && !name.contains(['/', '$']) && name != "." && name != "..",
        "expected a bare ELF soname"
    );
    let mut found = None;
    for dir in dirs {
        let candidate = dir.join(name);
        if candidate.try_exists()? {
            let path = candidate.canonicalize()?;
            ensure!(path.is_file(), "not a library: {}", path.display());
            ensure!(
                found.as_ref().is_none_or(|other| other == &path),
                "ambiguous library {name}"
            );
            found = Some(path);
        }
    }
    #[cfg(target_env = "musl")]
    if found.is_none() {
        for dir in ["/lib", "/usr/lib", "/usr/local/lib"] {
            let candidate = Path::new(dir).join(name);
            if candidate.is_file() {
                found = Some(candidate.canonicalize()?);
                break;
            }
        }
    }
    if system(name) {
        if let Some(path) = found {
            ensure!(
                matches!(
                    path.parent().and_then(Path::to_str),
                    Some(
                        "/usr/lib/aarch64-linux-gnu"
                            | "/usr/lib/x86_64-linux-gnu"
                            | "/usr/lib64"
                            | "/usr/lib"
                            | "/lib/aarch64-linux-gnu"
                            | "/lib/x86_64-linux-gnu"
                            | "/lib64"
                            | "/lib"
                    )
                ),
                "private file {} shadows a system library",
                path.display()
            );
        }
        return Ok(None);
    }
    Ok(Some(found.context(
        "no matching library in the importer's RUNPATH or RPATH",
    )?))
}

fn origin_path(dest: &Path, target: &Path) -> Result<String> {
    let relative = pathdiff::diff_paths(target.parent().unwrap(), dest.parent().unwrap())
        .context("cannot compute relative ELF search path")?;
    let relative = relative.to_str().context("non-UTF-8 library directory")?;
    ensure!(
        !relative.contains([':', '$', ';']),
        "unsupported ELF library directory"
    );
    Ok(if relative.is_empty() {
        "$ORIGIN".into()
    } else {
        format!("$ORIGIN/{relative}")
    })
}

impl Plan {
    pub fn inspect(root: &Path) -> Result<Self> {
        let root = root.canonicalize()?;
        ensure!(root.is_dir(), "expected a release directory");
        let mut plan = Self {
            root: root.clone(),
            images: vec![],
            copies: BTreeMap::new(),
            edits: BTreeMap::new(),
            system: BTreeSet::new(),
        };
        let mut queue = VecDeque::new();
        let mut internal = BTreeSet::new();
        for item in WalkDir::new(&root).sort_by_file_name() {
            let item = item?;
            if item.file_type().is_dir() {
                continue;
            }
            ensure!(
                item.file_type().is_file(),
                "unsupported link or special file {}",
                item.path().display()
            );
            let source = item.into_path();
            if let Some(image) = elf::read(&source)? {
                let dest = source.strip_prefix(&root)?.to_owned();
                internal.insert(dest.clone());
                queue.push_back((source, dest, image));
            }
        }
        ensure!(!queue.is_empty(), "no ELF images in {}", root.display());
        let mut resolved = BTreeMap::new();
        while let Some((file, dest, image)) = queue.pop_front() {
            #[cfg(target_env = "musl")]
            if image.relocate_interpreter {
                let loader = PathBuf::from(tinfoil_runtime::musl::LOADER);
                ensure!(!root.join(&loader).exists(), "musl loader already present");
                plan.copies
                    .insert(loader, Path::new(elf::INTERPRETER).canonicalize()?);
                plan.edits
                    .entry(dest.clone())
                    .or_default()
                    .relocate_interpreter = true;
            }
            let dirs = image
                .search
                .iter()
                .flat_map(|s| s.split([':', ';']))
                .map(|dir| expand(file.parent().unwrap(), dir))
                .collect::<Result<Vec<_>>>()?;
            let mut paths = BTreeSet::new();
            for name in image.imports {
                let Some(source) = resolve(&name, &dirs)
                    .with_context(|| format!("{} needs {name}", file.display()))?
                else {
                    plan.system.insert(name);
                    continue;
                };
                if let Some(other) = resolved.insert(name.clone(), source.clone()) {
                    ensure!(
                        source == other,
                        "incompatible copies of {name}: {} and {}",
                        other.display(),
                        source.display()
                    );
                }
                let target = if let Ok(relative) = source.strip_prefix(&root) {
                    ensure!(
                        internal.contains(relative),
                        "not an ELF dependency: {}",
                        source.display()
                    );
                    // Input symlinks are rejected, so the loader's soname must
                    // match this file's actual basename inside the release.
                    ensure!(
                        relative.ends_with(&name),
                        "unsupported internal alias {name}"
                    );
                    relative.to_owned()
                } else {
                    // Preserve the requested soname even when it is a symlink
                    // to a fully versioned file outside the release.
                    let target = Path::new("native").join(&name);
                    ensure!(
                        !root.join(&target).try_exists()?,
                        "would overwrite {}",
                        target.display()
                    );
                    if plan.copies.insert(target.clone(), source.clone()).is_none() {
                        let child = elf::read(&source)?.with_context(|| {
                            format!("not an ELF dependency: {}", source.display())
                        })?;
                        queue.push_back((source, target.clone(), child));
                    }
                    target
                };
                paths.insert(origin_path(&dest, &target)?);
            }
            let runpath = paths.into_iter().collect::<Vec<_>>().join(":");
            if image.legacy_rpath || image.search.as_deref().unwrap_or_default() != runpath {
                plan.edits.entry(dest.clone()).or_default().runpath = Some(runpath);
            }
            plan.images.push(dest);
        }
        Ok(plan)
    }

    /// Schedule debug removal only for the runtime in the release layout.
    /// Never strip a NIF, an application helper, or the original release.
    pub fn strip_beam_debug(mut self) -> Result<Self> {
        let mut found = false;
        for dest in &self.images {
            if dest.components().count() == 3
                && dest.as_os_str().as_encoded_bytes().starts_with(b"erts-")
                && dest.ends_with("bin/beam.smp")
            {
                found = true;
                if elf::has_debug_sections(&self.root.join(dest))? {
                    self.edits.entry(dest.clone()).or_default().strip_debug = true;
                }
            }
        }
        ensure!(found, "expected an ELF runtime at erts-*/bin/beam.smp");
        Ok(self)
    }

    pub fn needs_repair(&self) -> bool {
        !self.copies.is_empty() || !self.edits.is_empty()
    }

    pub fn verify_clean(&self) -> Result<()> {
        ensure!(
            !self.needs_repair(),
            "release still needs native repair:\n{self}"
        );
        Ok(())
    }

    pub fn repair(&self, output: &Path, allow: &[PathBuf]) -> Result<()> {
        let stage = crate::stage(&self.root, output, &self.copies, allow, &[], &[])?;
        for (dest, edit) in &self.edits {
            let path = stage.path().join(dest);
            let saved = path.metadata()?.permissions();
            fs::set_permissions(&path, fs::Permissions::from_mode(saved.mode() | 0o200))?;
            if edit.strip_debug {
                let before = path.metadata()?.len();
                run_tool(Command::new("/usr/bin/strip").arg("--strip-debug"), &path)
                    .context("strip beam.smp debug info (requires GNU binutils)")?;
                ensure!(
                    !elf::has_debug_sections(&path)?,
                    "debug sections remain in {}",
                    dest.display()
                );
                eprintln!(
                    "Stripped {} ({} -> {} bytes)",
                    dest.display(),
                    before,
                    path.metadata()?.len()
                );
            }
            #[cfg(target_env = "musl")]
            if edit.relocate_interpreter {
                run_tool(
                    Command::new("patchelf")
                        .arg("--set-interpreter")
                        .arg(tinfoil_runtime::musl::placeholder()),
                    &path,
                )?;
            }
            if let Some(runpath) = &edit.runpath {
                let mut cmd = Command::new("patchelf");
                if runpath.is_empty() {
                    cmd.arg("--remove-rpath");
                } else {
                    cmd.arg("--set-rpath").arg(runpath);
                }
                run_tool(&mut cmd, &path)?;
            }
            fs::set_permissions(&path, saved)?;
        }
        Self::inspect(stage.path())?.verify_clean()?;
        fs::rename(stage.path(), output)?;
        Ok(())
    }
}

fn run_tool(cmd: &mut Command, path: &Path) -> Result<()> {
    let result = cmd
        .arg(path)
        .output()
        .with_context(|| format!("run {cmd:?}"))?;
    ensure!(
        result.status.success(),
        "{cmd:?}: {}",
        String::from_utf8_lossy(&result.stderr).trim()
    );
    Ok(())
}

impl fmt::Display for Plan {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for image in &self.images {
            writeln!(f, "{}", image.display())?;
            let Some(edit) = self.edits.get(image) else {
                continue;
            };
            if edit.strip_debug {
                writeln!(f, "  strip debug sections")?;
            }
            if let Some(path) = &edit.runpath {
                if path.is_empty() {
                    writeln!(f, "  remove search path")?;
                } else {
                    writeln!(f, "  set RUNPATH {path}")?;
                }
            }
        }
        for (dest, source) in &self.copies {
            writeln!(f, "copy {} -> {}", source.display(), dest.display())?;
        }
        for name in &self.system {
            writeln!(f, "system {name}")?;
        }
        write!(
            f,
            "{} images, {} external binaries, images requiring edits: {}",
            self.images.len(),
            self.copies.len(),
            self.edits.len()
        )
    }
}
