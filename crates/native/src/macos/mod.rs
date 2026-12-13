//! Plan and stage relocatable Mach-O dependencies of a trusted release.
//! No input executable is run. Only the staging tree is edited and signed.
mod deployment;
mod macho;
mod openssl;
#[cfg(test)]
mod plan_tests;

use anyhow::{Context, Result, bail, ensure};
use std::collections::{BTreeMap, VecDeque};
use std::fmt;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Component, Path, PathBuf};
use std::process::Command;
use walkdir::WalkDir;

pub use deployment::{DeploymentTarget, MacOsVersion};

const NATIVE: &str = "native";

#[derive(Debug)]
struct ImagePlan {
    dest: PathBuf,
    id: Option<String>,
    imports: Vec<(String, String)>,
    system: usize,
    remove_rpaths: Vec<String>,
}

impl ImagePlan {
    fn dirty(&self) -> bool {
        self.id.is_some()
            || self.imports.iter().any(|(a, b)| a != b)
            || !self.remove_rpaths.is_empty()
    }
}

/// Paths in the plan refer to the source tree until repair. No files are changed by inspect.
pub struct Plan {
    root: PathBuf,
    images: Vec<ImagePlan>,
    copies: BTreeMap<PathBuf, PathBuf>,
    crypto: Option<openssl::Recipe>,
    otp_libcrypto: Option<PathBuf>,
    deployment: DeploymentTarget,
}

fn system(s: &str) -> bool {
    (s.starts_with("/usr/lib/") || s.starts_with("/System/Library/"))
        && !Path::new(s).components().any(|p| p == Component::ParentDir)
}

fn expand(dir: &Path, s: &str) -> Result<PathBuf> {
    if s == "@loader_path" {
        return Ok(dir.into());
    }
    if let Some(rest) = s.strip_prefix("@loader_path/") {
        ensure!(!rest.starts_with('/'), "invalid loader path {s}");
        return Ok(dir.join(rest));
    }
    ensure!(
        Path::new(s).is_absolute(),
        "unsupported load path {s} (no implicit search of build host)"
    );
    Ok(s.into())
}

fn resolve(file: &Path, import: &str, rpaths: &[String]) -> Result<PathBuf> {
    let dir = file.parent().context("missing parent")?;
    if let Some(rest) = import.strip_prefix("@rpath/") {
        ensure!(!rest.starts_with('/'), "invalid rpath import {import}");
        // Only the importer's explicit run paths are known in this spike.
        let mut resolved = None;
        for base in rpaths {
            let path = expand(dir, base)?.join(rest);
            if path.try_exists()? {
                let path = path.canonicalize()?;
                ensure!(
                    resolved.as_ref().is_none_or(|old| old == &path),
                    "ambiguous {import}"
                );
                resolved = Some(path);
            }
        }
        return resolved.context("no matching library in the importer's LC_RPATH");
    }
    Ok(expand(dir, import)?.canonicalize()?)
}

fn destination(root: &Path, source: &Path) -> Result<PathBuf> {
    if let Ok(relative) = source.strip_prefix(root) {
        return Ok(relative.into());
    }
    Ok(Path::new(NATIVE).join(source.file_name().context("unnamed dependency")?))
}

fn loader_ref(dest: &Path, to: &Path) -> Result<String> {
    let relative = pathdiff::diff_paths(to, dest.parent().context("missing parent")?)
        .context("cannot compute relative load path")?;
    Ok(format!(
        "@loader_path/{}",
        relative.to_str().context("non-UTF8 library name")?
    ))
}

/// A launch-time dependency cannot come from a payload the launcher has yet to unpack.
pub fn check_launcher(path: &Path) -> Result<Option<MacOsVersion>> {
    let image = macho::read(path)?.context("expected a Mach-O launcher")?;
    for name in image.imports {
        ensure!(
            system(&name),
            "launcher requires {name} before extraction; link statically or use a system library"
        );
    }
    Ok(image.minimum_macos)
}

impl Plan {
    pub fn inspect(root: &Path) -> Result<Self> {
        let root = root.canonicalize()?;
        ensure!(root.is_dir(), "expected a release directory");
        let mut plan = Self {
            root: root.clone(),
            images: vec![],
            copies: BTreeMap::new(),
            crypto: None,
            otp_libcrypto: None,
            deployment: DeploymentTarget::default(),
        };
        let mut queue = VecDeque::new();
        let mut seen = std::collections::BTreeSet::new();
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
            let path = item.into_path();
            if let Some(image) =
                macho::read(&path).with_context(|| format!("read {}", path.display()))?
            {
                seen.insert(path.clone());
                queue.push_back((path, image));
            }
        }
        ensure!(!queue.is_empty(), "no Mach-O images in {}", root.display());
        let mut needed = Vec::new();
        while let Some((file, image)) = queue.pop_front() {
            let dest = destination(&root, &file)?;
            plan.deployment.record(&dest, image.minimum_macos);
            let external = !file.starts_with(&root);
            if !external && openssl::is_libcrypto(&file) {
                ensure!(
                    dest.parent() == Some(Path::new(NATIVE)),
                    "unmanaged embedded OpenSSL at {}: provider and config location unknown",
                    dest.display()
                );
            }
            if external {
                ensure!(
                    !file
                        .ancestors()
                        .any(|p| p.extension().is_some_and(|x| x == "framework")),
                    "external framework {} requires its resources and directory layout",
                    file.display()
                );
                ensure!(
                    !root.join(&dest).try_exists()?,
                    "would overwrite {}",
                    dest.display()
                );
                if let Some(other) = plan.copies.insert(dest.clone(), file.clone()) {
                    bail!(
                        "dependency collision at {}: {} and {}",
                        dest.display(),
                        other.display(),
                        file.display()
                    );
                }
                if openssl::is_libcrypto(&file) {
                    ensure!(
                        plan.crypto.is_none(),
                        "multiple OpenSSL runtimes, choose a single provider layout"
                    );
                    let recipe = openssl::Recipe::discover(&file, &root)?;
                    needed.push(recipe.provider.clone());
                    plan.crypto = Some(recipe);
                }
            }
            let mut edits = ImagePlan {
                dest: dest.clone(),
                id: None,
                imports: vec![],
                system: 0,
                remove_rpaths: vec![],
            };
            // LC_ID_DYLIB describes this image. Never follow it as an import.
            if let Some(old) = image.id {
                let id = loader_ref(&dest, &dest)?;
                if old != id && (external || old.starts_with('/')) {
                    edits.id = Some(id);
                }
            }
            for import in image.imports {
                if system(&import) {
                    edits.system += 1;
                    continue;
                }
                let library = resolve(&file, &import, &image.rpaths)
                    .with_context(|| format!("{} needs {import}", file.display()))?;
                if !external && openssl::is_otp_crypto(&dest) && openssl::is_libcrypto(&library) {
                    ensure!(
                        plan.otp_libcrypto
                            .as_ref()
                            .is_none_or(|old| old == &library),
                        "multiple conflicting OTP libcrypto dependencies"
                    );
                    plan.otp_libcrypto = Some(library.clone());
                }
                let target = destination(&root, &library)?;
                edits.imports.push((import, loader_ref(&dest, &target)?));
                needed.push(library);
            }
            // Every @rpath edge above is now direct. Discard build-time search paths.
            edits.remove_rpaths = image.rpaths;
            ensure!(
                !image.universal || !edits.dirty(),
                "cannot edit all slices of {}; thin to the packaging architecture before repair",
                file.display()
            );
            plan.images.push(edits);
            for path in needed.drain(..) {
                if seen.insert(path.clone()) {
                    let dependency = macho::read(&path)
                        .with_context(|| format!("read dependency {}", path.display()))?
                        .with_context(|| format!("dependency {} is not Mach-O", path.display()))?;
                    queue.push_back((path, dependency));
                }
            }
        }
        Ok(plan)
    }

    /// Highest declared macOS minimum among all payload images, including planned copies.
    pub fn minimum_macos(&self) -> Option<MacOsVersion> {
        self.deployment.minimum_macos()
    }

    /// The payload's declared target, limiting paths and any missing declarations.
    pub fn deployment_target(&self) -> DeploymentTarget {
        self.deployment.clone()
    }

    pub fn needs_repair(&self) -> bool {
        !self.copies.is_empty() || self.images.iter().any(ImagePlan::dirty)
    }

    /// Re-scan after edits so the packaged release has no unresolved host-bound imports.
    pub fn verify(root: &Path) -> Result<()> {
        let plan = Self::inspect(root)?;
        plan.verify_clean()
    }

    pub fn verify_clean(&self) -> Result<()> {
        ensure!(
            !self.needs_repair(),
            "release still needs native repair:\n{self}"
        );
        openssl::verify(&self.root)?;
        Ok(())
    }

    /// Build an independent directory. Never update an input tree or an existing output.
    pub fn repair(&self, output: &Path, allow: &[PathBuf]) -> Result<()> {
        self.repair_with_files(output, allow, None)
    }

    /// For a local Mix build only, recognize OTP's installed Homebrew OpenSSL files.
    /// A preassembled release passed to pack or native repair still needs explicit roots.
    pub fn repair_for_build(&self, output: &Path, allow: &[PathBuf]) -> Result<()> {
        #[cfg(target_arch = "aarch64")]
        let homebrew = Path::new("/opt/homebrew");
        #[cfg(target_arch = "x86_64")]
        let homebrew = Path::new("/usr/local");
        let files = self.build_openssl_files(homebrew);
        self.repair_with_files(output, allow, files)
    }

    fn build_openssl_files(&self, homebrew: &Path) -> Option<[&Path; 3]> {
        self.crypto
            .as_ref()?
            .homebrew_files(self.otp_libcrypto.as_deref()?, homebrew)
    }

    fn repair_with_files(
        &self,
        output: &Path,
        allow: &[PathBuf],
        files: Option<[&Path; 3]>,
    ) -> Result<()> {
        let license = self.crypto.as_ref().map(|c| c.license.as_path());
        let stage = crate::stage(
            &self.root,
            output,
            &self.copies,
            allow,
            license.as_slice(),
            files.as_ref().map_or(&[], |paths| paths.as_slice()),
        )?;
        if files.is_some() {
            eprintln!("Bundling OTP's Homebrew libcrypto, legacy provider and license");
        }
        let tree = stage.path();
        if let Some(recipe) = &self.crypto {
            recipe.apply(tree)?;
        }
        for image in &self.images {
            if image.dirty() {
                image
                    .apply(tree)
                    .with_context(|| format!("relocate {}", image.dest.display()))?;
            }
        }
        Self::verify(tree)?;
        fs::rename(tree, output)?;
        Ok(())
    }
}

fn run(cmd: &mut Command) -> Result<()> {
    let result = cmd.output().with_context(|| format!("run {cmd:?}"))?;
    ensure!(
        result.status.success(),
        "{cmd:?}: {}",
        String::from_utf8_lossy(&result.stderr).trim()
    );
    Ok(())
}

impl ImagePlan {
    fn apply(&self, tree: &Path) -> Result<()> {
        let path = tree.join(&self.dest);
        let saved = path.metadata()?.permissions();
        fs::set_permissions(&path, fs::Permissions::from_mode(saved.mode() | 0o200))?;
        let mut tool = Command::new("/usr/bin/install_name_tool");
        if let Some(id) = &self.id {
            tool.arg("-id").arg(id);
        }
        for (old, new) in &self.imports {
            if old != new {
                tool.arg("-change").arg(old).arg(new);
            }
        }
        for rpath in &self.remove_rpaths {
            tool.arg("-delete_rpath").arg(rpath);
        }
        run(tool.arg(&path))?;
        run(Command::new("/usr/bin/codesign")
            .args(["--force", "--sign", "-"])
            .arg(&path))?;
        fs::set_permissions(&path, saved)?;
        run(Command::new("/usr/bin/codesign")
            .args(["--verify", "--strict"])
            .arg(&path))
    }
}

impl fmt::Display for Plan {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for image in &self.images {
            writeln!(
                f,
                "{} ({} system imports)",
                image.dest.display(),
                image.system
            )?;
            if let Some(id) = &image.id {
                writeln!(f, "  set id {id}")?;
            }
            for (old, new) in &image.imports {
                if old == new {
                    writeln!(f, "  bundled {old}")?;
                } else {
                    writeln!(f, "  rewrite {old} -> {new}")?;
                }
            }
            for path in &image.remove_rpaths {
                writeln!(f, "  remove rpath {path}")?;
            }
        }
        for (dest, source) in &self.copies {
            writeln!(f, "copy {} -> {}", source.display(), dest.display())?;
        }
        if let Some(recipe) = &self.crypto {
            writeln!(f, "{recipe}")?;
        }
        writeln!(f, "{}", self.deployment)?;
        write!(
            f,
            "{} images, {} external binaries, images requiring edits: {}",
            self.images.len(),
            self.copies.len(),
            self.images.iter().filter(|i| i.dirty()).count()
        )
    }
}
