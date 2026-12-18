//! Validate a self-contained Windows release and its PE imports.
use anyhow::{Context, Result, ensure};
use object::{Architecture, Object, ObjectKind, read::pe::PeFile64};
use std::{
    collections::BTreeSet,
    fmt, fs,
    path::{Path, PathBuf},
};
use walkdir::WalkDir;

pub struct Plan {
    root: PathBuf,
    images: usize,
}

fn imports(bytes: &[u8]) -> Result<Vec<String>> {
    let image = PeFile64::parse(bytes).context("expected a PE32+ image")?;
    ensure!(
        image.architecture() == Architecture::X86_64
            && matches!(image.kind(), ObjectKind::Executable | ObjectKind::Dynamic),
        "expected a Windows x86-64 executable or DLL"
    );
    image
        .imports()?
        .iter()
        .map(|import| Ok(str::from_utf8(import.library())?.to_ascii_lowercase()))
        .collect()
}

fn system_dir() -> Result<PathBuf> {
    Ok(PathBuf::from(std::env::var_os("SystemRoot").context("set SystemRoot")?).join("System32"))
}

fn bare_dll(name: &str) -> bool {
    name.ends_with(".dll")
        && name
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b".-_".contains(&byte))
}

fn is_system(name: &str, system: &Path) -> bool {
    bare_dll(name)
        && (name.starts_with("api-ms-win-")
            || name.starts_with("ext-ms-win-")
            || system.join(name).is_file())
}

pub fn check_launcher(path: &Path) -> Result<()> {
    let system = system_dir()?;
    for name in imports(&fs::read(path)?)? {
        ensure!(
            is_system(&name, &system),
            "launcher requires {name} before extraction"
        );
    }
    Ok(())
}

impl Plan {
    pub fn inspect(root: &Path) -> Result<Self> {
        let root = root.canonicalize()?;
        ensure!(root.is_dir(), "expected a release directory");
        let system = system_dir()?;
        let mut images = Vec::new();
        let mut runtime_bins = BTreeSet::new();
        for entry in WalkDir::new(&root) {
            let entry = entry?;
            if entry.file_type().is_dir() {
                continue;
            }
            ensure!(
                entry.file_type().is_file(),
                "unsupported link or special file {}",
                entry.path().display()
            );
            let extension = entry
                .path()
                .extension()
                .and_then(|ext| ext.to_str())
                .unwrap_or("");
            if extension.eq_ignore_ascii_case("dll") || extension.eq_ignore_ascii_case("exe") {
                if entry.file_name().eq_ignore_ascii_case("erl.exe") {
                    runtime_bins.insert(entry.path().parent().unwrap().to_owned());
                }
                images.push(entry.into_path());
            }
        }
        ensure!(!images.is_empty(), "no PE images in {}", root.display());
        ensure!(runtime_bins.len() == 1, "expected one ERTS bin directory");
        let erts = runtime_bins.first().unwrap();
        for image in &images {
            let required = imports(&fs::read(image)?)
                .with_context(|| format!("inspect {}", image.display()))?;
            for name in required {
                ensure!(
                    bare_dll(&name)
                        && (is_system(&name, &system)
                            || image.with_file_name(&name).is_file()
                            || erts.join(&name).is_file()),
                    "{} needs {name}, which is absent from the release and System32",
                    image.display()
                );
            }
        }
        Ok(Self {
            root,
            images: images.len(),
        })
    }

    pub fn needs_repair(&self) -> bool {
        false
    }

    pub fn verify_clean(&self) -> Result<()> {
        Ok(())
    }

    pub fn repair(&self, output: &Path, allow: &[PathBuf]) -> Result<()> {
        let stage = crate::stage(&self.root, output, &Default::default(), allow, &[], &[])?;
        Self::inspect(stage.path())?;
        fs::rename(stage.path(), output)?;
        Ok(())
    }
}

impl fmt::Display for Plan {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{} PE images in {}", self.images, self.root.display())
    }
}
