//! Project tools stop at an assembled release and a validated launch target.
//! The packer owns native repair, archiving, signing and publication.
pub(super) mod mix;

use super::{PackageOptions, pack};
use anyhow::{Context, Result, ensure};
use std::fs;
use std::path::{Path, PathBuf};

pub(super) struct Assembly {
    pub root: PathBuf,
    pub launch: tinfoil_runtime::Launch,
}

struct Request<'a> {
    release: Option<&'a str>,
    entry: Option<&'a str>,
    application: Option<&'a str>,
    fetch_deps: bool,
}

/// Built-in adapters run only when the project has their manifest. A future
/// toolchain can change the assembly process without copying the packer.
trait Adapter {
    fn matches(&self, project: &Path) -> bool;
    fn assemble(&self, project: &Path, stage: &Path, request: Request<'_>) -> Result<Assembly>;
}

const ADAPTERS: &[&dyn Adapter] = &[&mix::Mix];

pub(super) fn run(
    release: Option<String>,
    output: Option<PathBuf>,
    no_deps_get: bool,
    options: PackageOptions,
) -> Result<PathBuf> {
    let project = std::env::current_dir()?;
    let adapter = ADAPTERS.iter().find(|a| a.matches(&project)).context(
        "no supported project here; run tinfoil build in a directory containing mix.exs",
    )?;
    let stage = tempfile::Builder::new()
        .prefix("tinfoil-build-")
        .tempdir()?;
    let assembly = adapter.assemble(
        &project,
        &stage.path().canonicalize()?,
        Request {
            release: release.as_deref(),
            entry: options.entry.as_deref(),
            application: options.application.as_deref(),
            fetch_deps: !no_deps_get,
        },
    )?;
    let name = assembly.root.file_name().context("missing release name")?;
    let output = output.unwrap_or_else(|| Path::new("dist").join(name));
    ensure!(output.file_name().is_some(), "expected an output file");
    if let Some(dir) = output.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(dir)
            .with_context(|| format!("create output directory {}", dir.display()))?;
    }
    eprintln!(
        "Packing {} ({})",
        name.to_string_lossy(),
        assembly.launch.entry()
    );
    pack::assembled(assembly, &output, &options)?;
    Ok(output)
}
