//! Common release validation, native staging and executable publication.
use super::{
    PackageOptions, Service,
    build::{Assembly, mix},
};
use anyhow::{Context, Result, ensure};
use std::fs;
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

use tinfoil_native::Plan;
use tinfoil_runtime::{Bundle, Launch};

enum Source {
    Project,
    Existing,
}

pub(super) fn existing(
    input: &Path,
    output: &Path,
    service: Option<Service>,
    options: &PackageOptions,
) -> Result<()> {
    let metadata = input
        .metadata()
        .with_context(|| format!("locate release {}", input.display()))?;
    let stage;
    let root = if metadata.is_dir() {
        input.canonicalize()?
    } else {
        ensure!(
            metadata.is_file(),
            "expected a release directory or tarball"
        );
        let mut builder = tempfile::Builder::new();
        #[cfg(unix)]
        builder.permissions(fs::Permissions::from_mode(0o700));
        stage = builder.prefix("tinfoil-pack-").tempdir()?;
        super::archive::unpack(input, stage.path())
            .with_context(|| format!("unpack release {}", input.display()))?
    };
    let name = release_name(&root)?;
    let launch = match service {
        Some(Service::Mix) => Launch::MixStart,
        Some(Service::Relx) => Launch::RelxForeground,
        None => {
            let entry =
                mix::entry_override(options.entry.as_deref(), options.application.as_deref())?
                    .unwrap_or_else(|| format!("otp:{name}"));
            Launch::MixEval(entry)
        }
    };
    pack(Assembly { root, launch }, output, options, Source::Existing)
}

pub(super) fn assembled(assembly: Assembly, output: &Path, options: &PackageOptions) -> Result<()> {
    pack(assembly, output, options, Source::Project)
}

fn release_name(root: &Path) -> Result<&str> {
    root.file_name()
        .and_then(|n| n.to_str())
        .context("expected release directory")
}

fn add_files<W: std::io::Write>(tar: &mut tar::Builder<W>, root: &Path, dir: &Path) -> Result<()> {
    let mut entries = fs::read_dir(dir)?.collect::<std::io::Result<Vec<_>>>()?;
    entries.sort_by_key(|e| e.file_name());
    for entry in entries {
        let path = entry.path();
        let name = path.strip_prefix(root)?;
        let kind = entry.file_type()?;
        if kind.is_dir() {
            tar.append_dir(name, &path)?;
            add_files(tar, root, &path)?;
        } else {
            ensure!(
                kind.is_file(),
                "unsupported link or special file {}",
                path.display()
            );
            tar.append_path_with_name(&path, name)?;
        }
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn codesign(path: &Path, args: &[&str]) -> Result<()> {
    let status = std::process::Command::new("/usr/bin/codesign")
        .args(args)
        .arg(path)
        .status()?;
    ensure!(status.success(), "codesign {args:?} returned {status}");
    Ok(())
}

fn pack(
    Assembly { root, launch }: Assembly,
    output: &Path,
    options: &PackageOptions,
    #[cfg_attr(windows, allow(unused_variables))] source: Source,
) -> Result<()> {
    let name = release_name(&root)?;
    let host = std::env::current_exe()?
        .with_file_name(format!("tinfoil-launcher{}", std::env::consts::EXE_SUFFIX));
    tinfoil_runtime::mix::check_release_script(&root, name)?;
    #[cfg(windows)]
    tinfoil_native::check_launcher(&host)?;
    ensure!(
        fs::read_dir(&root)?.flatten().any(|e| e
            .file_name()
            .to_string_lossy()
            .starts_with("erts-")
            && e.path()
                .join(if cfg!(windows) {
                    "bin/erl.exe"
                } else {
                    "bin/beam.smp"
                })
                .is_file()),
        "release must include ERTS"
    );
    let parent = output
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."))
        .canonicalize()?;
    ensure!(
        !parent.starts_with(&root),
        "output must be outside the release"
    );
    match output.symlink_metadata() {
        Ok(meta) => ensure!(
            meta.is_file() && Bundle::open(output).is_ok(),
            "refusing to replace an unrelated file"
        ),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }
    let plan = Plan::inspect(&root)?;
    #[cfg(target_os = "linux")]
    let plan = {
        tinfoil_native::check_launcher(&host)?;
        if options.strip_debug {
            plan.strip_beam_debug()?
        } else {
            plan
        }
    };
    #[cfg(target_os = "macos")]
    {
        let launcher_minimum = tinfoil_native::check_launcher(&host)?;
        let target = plan
            .deployment_target()
            .with_launcher(&host, launcher_minimum);
        if let Some(requested) = options.min_macos {
            target.require_compatible(requested)?;
        }
        if matches!(source, Source::Project) && target.unknown_components().is_empty() {
            if let Some(version) = target.minimum_macos() {
                eprintln!("Minimum macOS: {version}");
            }
        } else {
            eprintln!("{target}");
        }
    }
    let stage = tempfile::tempdir_in(parent)?;
    let staged = stage.path().join("payload");
    let source = if plan.needs_repair() {
        match source {
            #[cfg(target_os = "macos")]
            Source::Project => plan.repair_for_build(&staged, &options.allow)?,
            _ => plan.repair(&staged, &options.allow)?,
        }
        &staged
    } else {
        plan.verify_clean()?;
        &root
    };
    let mut tar = tar::Builder::new(zstd::Encoder::new(Vec::new(), 3)?);
    tar.mode(tar::HeaderMode::Deterministic);
    add_files(&mut tar, source, source)?;
    let archive = tar.into_inner()?.finish()?;

    // Only mutate the staged copy. Verify the complete bundle before publication.
    let path = stage.path().join("launcher");
    fs::copy(&host, &path).with_context(|| format!("copy launcher {}", host.display()))?;
    #[cfg(unix)]
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755))?;
    #[cfg(target_os = "macos")]
    codesign(&path, &["--remove-signature"])?;
    let mut bytes = fs::read(&path)?;
    tinfoil_runtime::attach(&mut bytes, name, &launch, &archive)?;
    fs::write(&path, bytes)?;
    #[cfg(target_os = "macos")]
    {
        codesign(&path, &["-s", "-", "-i", name])?;
        codesign(&path, &["--verify", "--strict"])?;
    }
    Bundle::open(&path)?;
    fs::rename(&path, output)?;
    Ok(())
}
