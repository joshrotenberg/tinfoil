//! The v1 bundle uses Mix release scripts and Elixir eval expressions.
//! New release formats need an explicit launch protocol before they can run.
use super::valid_app;
use anyhow::{Context, Result, bail, ensure};
use std::{path::Path, process::Command};

enum Entry<'a> {
    Application(&'a str),
    Main(&'a str),
    Escript { app: &'a str, module: &'a str },
}

fn parse(entry: &str) -> Result<Entry<'_>> {
    fn app(name: &str) -> Result<&str> {
        ensure!(valid_app(name), "invalid OTP application name");
        Ok(name)
    }
    fn module(name: &str) -> Result<&str> {
        ensure!(
            name.split('.')
                .all(|part| part.starts_with(|c: char| c.is_ascii_uppercase())
                    && part.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_')),
            "expected a module such as Demo.CLI"
        );
        Ok(name)
    }
    match entry.split_once(':') {
        None => Ok(Entry::Main(module(entry)?)),
        Some(("otp", name)) => Ok(Entry::Application(app(name)?)),
        Some(("escript", rest)) => {
            let Some((name, main)) = rest.split_once(':') else {
                bail!("missing escript module")
            };
            Ok(Entry::Escript {
                app: app(name)?,
                module: module(main)?,
            })
        }
        _ => bail!("invalid Mix entry"),
    }
}

pub fn validate_entry(entry: &str) -> Result<()> {
    parse(entry).map(|_| ())
}

pub(super) fn command(
    root: &Path,
    name: &str,
    entry: &str,
    #[cfg(windows)] runtime_dir: &Path,
) -> Result<Command> {
    // Only validated identifiers enter the expression. The release script passes
    // user arguments separately after -- so Elixir sees them in System.argv().
    let expression = match parse(entry)? {
        Entry::Application(app) => format!(
            "{{:ok, _}} = Application.ensure_all_started(:{app}, :permanent)\nProcess.sleep(:infinity)"
        ),
        Entry::Main(module) => format!("{module}.main(System.argv())"),
        Entry::Escript { app, module } => format!(
            "{{:ok, _}} = Application.ensure_all_started(:{app})\n{module}.main(System.argv())"
        ),
    };
    #[cfg(unix)]
    {
        let mut cmd = Command::new(release_script(root, name));
        cmd.env("RELEASE_DISTRIBUTION", "none")
            .arg("eval")
            .arg(expression);
        Ok(cmd)
    }
    #[cfg(windows)]
    windows_command(root, name, &expression, runtime_dir)
}

pub(crate) fn release_script(root: &Path, name: &str) -> std::path::PathBuf {
    let bin = root.join("bin");
    #[cfg(unix)]
    return bin.join(name);
    #[cfg(windows)]
    return bin.join(format!("{name}.bat"));
}

pub fn check_release_script(root: &Path, name: &str) -> Result<()> {
    let path = release_script(root, name);
    let metadata = path
        .symlink_metadata()
        .with_context(|| format!("read {}", path.display()))?;
    ensure!(metadata.is_file(), "expected {}", path.display());
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        ensure!(
            metadata.permissions().mode() & 0o100 != 0,
            "expected executable {}",
            path.display()
        );
    }
    Ok(())
}

#[cfg(windows)]
fn windows_command(
    root: &Path,
    name: &str,
    expression: &str,
    runtime_dir: &Path,
) -> Result<Command> {
    use std::fs;

    let data = fs::read_to_string(root.join("releases/start_erl.data"))?;
    let mut versions = data.split_whitespace();
    let erts = versions.next().context("missing ERTS version")?;
    let version = versions.next().context("missing release version")?;
    for field in [erts, version] {
        ensure!(
            field != "."
                && field != ".."
                && field
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || b".-_+".contains(&byte)),
            "invalid release version {field:?}"
        );
    }
    let release = root.join("releases").join(version);
    let mut config = std::env::var_os("RELEASE_SYS_CONFIG")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| release.join("sys"));
    let mut filename = config.as_os_str().to_os_string();
    filename.push(".config");
    let data = fs::read(filename).context("read release sys.config")?;
    let marker = b"RUNTIME_CONFIG=true";
    if data.windows(marker.len()).any(|bytes| bytes == marker) {
        config = runtime_dir.join("sys");
        fs::write(config.with_extension("config"), data)?;
    }
    let mut command = Command::new(root.join(format!("erts-{erts}/bin/erl.exe")));
    command
        .env("RELEASE_ROOT", root)
        .env("RELEASE_SYS_CONFIG", &config)
        .env("RELEASE_NAME", name)
        .env("RELEASE_VSN", version)
        .env("RELEASE_COMMAND", "eval")
        .env("RELEASE_DISTRIBUTION", "none")
        .arg("-noshell")
        .arg("-boot")
        .arg(release.join("start_clean"))
        .args(["-boot_var", "RELEASE_LIB"])
        .arg(root.join("lib"))
        .arg("-config")
        .arg(config)
        .arg("-args_file")
        .arg(release.join("vm.args"))
        .args([
            "-s",
            "elixir",
            "start_cli",
            "-extra",
            "-e",
            expression,
            "--",
        ]);
    Ok(command)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escript_metadata_requires_two_safe_identifiers() {
        assert!(validate_entry("escript:tool:Tool.CLI").is_ok());
        for entry in [
            "escript:tool",
            "escript::Tool",
            "escript:foo):Tool",
            "escript:foo:Foo.run()",
            "escript:tool:Foo:Bar",
        ] {
            assert!(validate_entry(entry).is_err(), "{entry}");
        }
    }
}
