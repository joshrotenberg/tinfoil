//! Runtime-only inputs that Mach-O load commands cannot describe.
//! This recipe covers the Homebrew OpenSSL 3/4 layout used by native OTP builds.
use super::{NATIVE, macho};
use anyhow::{Context, Result, ensure};
use std::fmt;
use std::fs;
use std::path::{Path, PathBuf};

const MIX_HOOK: &str = r#"
# Tinfoil OpenSSL
export OPENSSL_MODULES="$RELEASE_ROOT/native"
export OPENSSL_CONF="${OPENSSL_CONF:-$OPENSSL_MODULES/openssl.cnf}"
"#;
const RELX_ROOT: &str = r#"RELEASE_ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd -P)""#;
const RELX_HOOK: &str = r#"
# Tinfoil OpenSSL
export OPENSSL_MODULES="$RELEASE_ROOT_DIR/native"
export OPENSSL_CONF="${OPENSSL_CONF:-$OPENSSL_MODULES/openssl.cnf}"
"#;
const LICENSE: &str = "OpenSSL-LICENSE.txt";
const PROVIDER: &str = "legacy.dylib";

pub(super) struct Recipe {
    pub provider: PathBuf,
    pub license: PathBuf,
    hook: EnvHook,
}

enum EnvHook {
    Mix(PathBuf),
    Relx(Vec<PathBuf>),
}

pub(super) fn is_libcrypto(path: &Path) -> bool {
    matches!(
        path.file_name().and_then(|s| s.to_str()),
        Some("libcrypto.3.dylib" | "libcrypto.4.dylib")
    )
}

pub(super) fn is_otp_crypto(path: &Path) -> bool {
    let Ok(app) = path.strip_prefix("lib") else {
        return false;
    };
    let Some(name) = app.iter().next().and_then(|s| s.to_str()) else {
        return false;
    };
    let Some(version) = name.strip_prefix("crypto-") else {
        return false;
    };
    version
        .split('.')
        .all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()))
        && app == Path::new(name).join("priv/lib/crypto.so")
}

impl EnvHook {
    fn discover(root: &Path) -> Result<Self> {
        let data = fs::read_to_string(root.join("releases/start_erl.data"))
            .context("OpenSSL recipe requires an assembled OTP release")?;
        let version = data
            .split_whitespace()
            .nth(1)
            .context("missing release version")?;
        ensure!(
            version != "." && version != ".." && !version.contains('/'),
            "invalid release version"
        );
        let dir = Path::new("releases").join(version);
        let mix = dir.join("env.sh");
        if root.join(&mix).is_file() {
            return Ok(Self::Mix(mix));
        }

        // The staging directory may have a different name from the release.
        let manifests = fs::read_dir(root.join(&dir))?.collect::<std::io::Result<Vec<_>>>()?;
        let mut names = manifests.iter().filter_map(|entry| {
            let name = entry.file_name();
            name.to_str()?.strip_suffix(".rel").map(str::to_owned)
        });
        let name = names
            .next()
            .context("missing Relx release manifest for OpenSSL hook")?;
        ensure!(
            !name.is_empty() && names.next().is_none(),
            "ambiguous Relx release name for OpenSSL hook"
        );
        let bin = Path::new("bin");
        let mut scripts = vec![bin.join(&name)];
        let versioned = bin.join(format!("{name}-{version}"));
        if root.join(&versioned).try_exists()? {
            scripts.push(versioned);
        }
        for path in &scripts {
            let script = fs::read_to_string(root.join(path))
                .with_context(|| format!("read Relx launcher {}", path.display()))?;
            ensure!(
                script.starts_with("#!/bin/sh\n")
                    && script.lines().filter(|line| *line == RELX_ROOT).count() == 1
                    && script.lines().any(|line| line == "relx_run_hooks() {"),
                "unsupported Relx launcher for OpenSSL hook: {}",
                path.display()
            );
        }
        Ok(Self::Relx(scripts))
    }

    fn apply(&self, root: &Path) -> Result<()> {
        match self {
            Self::Mix(path) => {
                let path = root.join(path);
                let mut script = fs::read_to_string(&path)?;
                script.push_str(MIX_HOOK);
                fs::write(path, script)?;
            }
            Self::Relx(paths) => {
                let root_line = format!("\n{RELX_ROOT}\n");
                let hooked_line = format!("\n{RELX_ROOT}{RELX_HOOK}");
                for path in paths {
                    let path = root.join(path);
                    let script = fs::read_to_string(&path)?;
                    ensure!(
                        script.contains(&root_line),
                        "Relx launcher changed during repair: {}",
                        path.display()
                    );
                    fs::write(&path, script.replacen(&root_line, &hooked_line, 1))?;
                }
            }
        }
        Ok(())
    }

    fn verify(&self, root: &Path) -> Result<()> {
        match self {
            Self::Mix(path) => ensure!(
                fs::read_to_string(root.join(path))?.contains(MIX_HOOK),
                "missing OpenSSL environment hook in {}",
                path.display()
            ),
            Self::Relx(paths) => {
                let hook = format!("\n{RELX_ROOT}{RELX_HOOK}");
                for path in paths {
                    ensure!(
                        fs::read_to_string(root.join(path))?.contains(&hook),
                        "missing OpenSSL environment hook in {}",
                        path.display()
                    );
                }
            }
        }
        Ok(())
    }

    fn description(&self) -> &'static str {
        match self {
            Self::Mix(_) => "env.sh",
            Self::Relx(_) => "Relx launchers",
        }
    }
}

impl Recipe {
    // All three paths were canonicalized at discovery. Compare against literal names
    // inside one active keg, so a symlink to another file cannot expand permission.
    pub fn homebrew_files<'a>(
        &'a self,
        library: &'a Path,
        homebrew: &Path,
    ) -> Option<[&'a Path; 3]> {
        let formula = match library.file_name()?.to_str()? {
            "libcrypto.3.dylib" => "openssl@3",
            "libcrypto.4.dylib" => "openssl@4",
            _ => return None,
        };
        let keg = homebrew.join("opt").join(formula).canonicalize().ok()?;
        if keg.parent()? != homebrew.join("Cellar").join(formula)
            || library != keg.join("lib").join(library.file_name()?)
            || self.provider != keg.join("lib/ossl-modules").join(PROVIDER)
            || self.license != keg.join("LICENSE.txt")
        {
            return None;
        }
        Some([library, &self.provider, &self.license])
    }

    pub fn discover(library: &Path, root: &Path) -> Result<Self> {
        let dir = library.parent().context("no OpenSSL lib directory")?;
        let prefix = dir.parent().context("no OpenSSL prefix")?;
        let license = prefix
            .join("LICENSE.txt")
            .canonicalize()
            .with_context(|| format!("missing OpenSSL LICENSE.txt under {}", prefix.display()))?;
        let provider = dir.join("ossl-modules").join(PROVIDER);
        let provider = provider.canonicalize().with_context(|| {
            format!(
                "OpenSSL recipe requires a legacy provider at {}",
                provider.display()
            )
        })?;
        ensure!(
            provider.file_name().is_some_and(|p| p == PROVIDER),
            "unsupported OpenSSL provider name"
        );
        let image = macho::read(&provider)?.context("expected a Mach-O OpenSSL provider")?;
        ensure!(
            image.imports.iter().any(|s| Path::new(s).is_absolute()
                && Path::new(s).canonicalize().is_ok_and(|p| p == library)),
            "legacy provider does not reference the selected libcrypto build"
        );
        let hook = EnvHook::discover(root)?;
        Ok(Self {
            provider,
            license,
            hook,
        })
    }

    pub fn apply(&self, tree: &Path) -> Result<()> {
        let dir = tree.join(NATIVE);
        ensure!(
            !dir.join(LICENSE).exists() && !dir.join("openssl.cnf").exists(),
            "OpenSSL recipe conflicts with existing release files"
        );
        fs::copy(&self.license, dir.join(LICENSE))?;
        fs::write(dir.join("openssl.cnf"), "# Use the OpenSSL defaults.\n")?;
        self.hook.apply(tree)
    }
}

pub(super) fn verify(root: &Path) -> Result<()> {
    let dir = root.join(NATIVE);
    if !dir.is_dir() {
        return Ok(());
    }
    for entry in fs::read_dir(&dir)? {
        let name = entry?.file_name();
        if !is_libcrypto(Path::new(&name)) {
            continue;
        }
        EnvHook::discover(root)?.verify(root)?;
        ensure!(
            dir.join(LICENSE).is_file() && dir.join("openssl.cnf").is_file(),
            "incomplete OpenSSL runtime files"
        );
        let provider = dir.join(PROVIDER);
        ensure!(
            provider.is_file(),
            "missing bundled OpenSSL legacy provider"
        );
        let image = macho::read(&provider)?.context("invalid bundled OpenSSL legacy provider")?;
        let expected = format!("@loader_path/{}", name.to_string_lossy());
        ensure!(
            image.imports.contains(&expected),
            "bundled legacy provider must load {expected}"
        );
    }
    Ok(())
}

impl fmt::Display for Recipe {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "OpenSSL: include legacy provider, {}, openssl.cnf, license {}",
            self.hook.description(),
            self.license.display()
        )
    }
}
