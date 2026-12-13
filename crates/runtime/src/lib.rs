//! Internal bundle format and extraction shared by the packer and its launcher.
mod cache;
#[cfg(target_os = "linux")]
#[path = "elf.rs"]
mod executable;
#[cfg(target_os = "macos")]
#[path = "macho.rs"]
mod executable;
#[cfg(windows)]
#[path = "pe.rs"]
mod executable;
pub mod mix;
#[cfg(all(target_os = "linux", target_env = "musl"))]
pub mod musl;

use anyhow::{Context, Result, ensure};
use sha2::{Digest, Sha256};
use std::{fs, path::Path, process::Command};

const MAGIC: &[u8; 8] = b"TFOIL001";
const TRAILER: usize = 32 + 8 + MAGIC.len();

pub fn valid_app(name: &str) -> bool {
    name.starts_with(|c: char| c.is_ascii_lowercase())
        && name.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_')
}

/// Accept only ordinary relative paths from an archive.
pub fn check_archive_path(path: &Path) -> Result<()> {
    use std::path::Component;

    for part in path.components() {
        match part {
            Component::CurDir => {}
            Component::Normal(name) => {
                #[cfg(windows)]
                {
                    let name = name.to_str().context("invalid Windows archive filename")?;
                    let device = name
                        .split('.')
                        .next()
                        .unwrap()
                        .trim_end()
                        .to_ascii_uppercase();
                    ensure!(
                        !name.ends_with(['.', ' '])
                            && !name.contains([':', '<', '>', '"', '|', '?', '*', '\\'])
                            && !name.chars().any(char::is_control)
                            && !matches!(device.as_str(), "AUX" | "CON" | "NUL" | "PRN")
                            && !["COM", "LPT"].iter().any(|prefix| {
                                device.strip_prefix(prefix).is_some_and(|port| {
                                    matches!(
                                        port,
                                        "1" | "2"
                                            | "3"
                                            | "4"
                                            | "5"
                                            | "6"
                                            | "7"
                                            | "8"
                                            | "9"
                                            | "¹"
                                            | "²"
                                            | "³"
                                    )
                                })
                            }),
                        "unsupported Windows archive path {path:?}"
                    );
                }
                #[cfg(unix)]
                let _ = name;
            }
            _ => anyhow::bail!("unsafe release archive path {path:?}"),
        }
    }
    Ok(())
}

/// Adapters select a known launch protocol. Bundle metadata can never supply
/// an executable path, shell command, or arbitrary eval expression.
pub enum Launch {
    MixEval(String),
    MixStart,
    RelxForeground,
}

impl Launch {
    pub fn protocol(&self) -> &'static str {
        match self {
            Self::MixEval(_) => "mix-eval",
            Self::MixStart => "mix-start",
            Self::RelxForeground => "relx-foreground",
        }
    }

    pub fn entry(&self) -> &str {
        match self {
            Self::MixEval(entry) => entry,
            Self::MixStart => "start",
            Self::RelxForeground => "foreground",
        }
    }

    fn validate(&self) -> Result<()> {
        #[cfg(windows)]
        ensure!(
            matches!(self, Self::MixEval(_)),
            "Windows supports Mix CLI bundles"
        );
        match self {
            Self::MixEval(entry) => mix::validate_entry(entry),
            Self::MixStart | Self::RelxForeground => Ok(()),
        }
    }

    fn decode(field: &str) -> Result<Self> {
        match field {
            "mix-start:start" => return Ok(Self::MixStart),
            "relx-foreground:foreground" => return Ok(Self::RelxForeground),
            _ => {}
        }
        // The first spike stored untagged module names and otp:APP.
        let launch = Self::MixEval(field.strip_prefix("mix-eval:").unwrap_or(field).into());
        launch.validate()?;
        Ok(launch)
    }

    fn command(
        &self,
        root: &Path,
        name: &str,
        #[cfg(windows)] runtime_dir: &Path,
    ) -> Result<Command> {
        match self {
            Self::MixEval(entry) => mix::command(
                root,
                name,
                entry,
                #[cfg(windows)]
                runtime_dir,
            ),
            Self::MixStart | Self::RelxForeground => {
                let mut cmd = Command::new(root.join("bin").join(name));
                cmd.arg(self.entry());
                Ok(cmd)
            }
        }
    }
}

/// Attach the bundle to a stock launcher. On macOS the caller removes the
/// original signature first and signs the result.
pub fn attach(host: &mut Vec<u8>, name: &str, launch: &Launch, archive: &[u8]) -> Result<()> {
    ensure!(valid_app(name), "invalid release name");
    launch.validate()?;
    ensure!(!host.ends_with(MAGIC), "launcher already bundled");
    let mut payload = format!("{name}\n{}:{}\n", launch.protocol(), launch.entry()).into_bytes();
    payload.extend_from_slice(archive);
    let len = payload.len() as u64;
    payload.extend_from_slice(&Sha256::digest(&payload));
    payload.extend_from_slice(&len.to_le_bytes());
    payload.extend_from_slice(MAGIC);
    executable::append(host, &payload)
}

pub struct Bundle {
    name: String,
    launch: Launch,
    digest: [u8; 32],
    archive: Vec<u8>,
}

impl Bundle {
    pub fn open(path: &Path) -> Result<Self> {
        let file = fs::read(path).with_context(|| format!("read {}", path.display()))?;
        Self::parse(executable::bundle_data(&file)?)
    }

    fn parse(data: &[u8]) -> Result<Self> {
        ensure!(
            data.len() >= TRAILER && data.ends_with(MAGIC),
            "missing Tinfoil v1 trailer"
        );
        let (prefix, trailer) = data.split_at(data.len() - TRAILER);
        let len = usize::try_from(u64::from_le_bytes(trailer[32..40].try_into()?))?;
        let start = prefix
            .len()
            .checked_sub(len)
            .context("invalid payload length")?;
        let body = &prefix[start..];
        let digest: [u8; 32] = Sha256::digest(body).into();
        ensure!(digest == trailer[..32], "payload digest mismatch");
        let mut fields = body.splitn(3, |&b| b == b'\n');
        let name = str::from_utf8(fields.next().context("missing name")?)?;
        let entry = str::from_utf8(fields.next().context("missing entry")?)?;
        let archive = fields.next().context("missing archive")?.to_vec();
        ensure!(valid_app(name), "invalid release name");
        let launch = Launch::decode(entry)?;
        Ok(Self {
            name: name.into(),
            launch,
            digest,
            archive,
        })
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn entry(&self) -> &str {
        self.launch.entry()
    }

    pub fn protocol(&self) -> &'static str {
        self.launch.protocol()
    }

    pub fn is_service(&self) -> bool {
        matches!(self.launch, Launch::MixStart | Launch::RelxForeground)
    }

    pub fn digest(&self) -> &[u8; 32] {
        &self.digest
    }

    pub fn archive_bytes(&self) -> usize {
        self.archive.len()
    }

    /// Prepare the release, leaving argv, I/O and process ownership to the caller.
    pub fn command(&self, #[cfg(windows)] runtime_dir: &Path) -> Result<Command> {
        let root = cache::materialize(&self.archive, &self.digest, &self.name)?;
        self.launch.command(
            &root,
            &self.name,
            #[cfg(windows)]
            runtime_dir,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn metadata_is_never_arbitrary_elixir_or_a_path() {
        assert!(Launch::decode("Demo.CLI").is_ok());
        assert!(Launch::decode("otp:hexpm_mcp").is_ok());
        assert!(Launch::decode("otp:").is_err());
        assert!(Launch::decode("otp:bad)\nIO.inspect(1)").is_err());
        assert!(!valid_app("../demo"));
        assert_eq!(
            Launch::decode("mix-eval:Demo.CLI").unwrap().entry(),
            "Demo.CLI"
        );
        assert!(Launch::decode("shell:rm").is_err());
        assert!(Launch::decode("Foo.bar()").is_err());
        assert!(Launch::decode("Bad\nName").is_err());
    }

    #[cfg(unix)]
    #[test]
    fn service_protocols_select_only_the_fixed_foreground_command() -> Result<()> {
        for (protocol, mode) in [("mix-start", "start"), ("relx-foreground", "foreground")] {
            let launch = Launch::decode(&format!("{protocol}:{mode}"))?;
            let command = launch.command(Path::new("/release"), "example")?;
            assert_eq!(command.get_program(), "/release/bin/example");
            assert_eq!(command.get_args().collect::<Vec<_>>(), [mode]);
            assert!(Launch::decode(&format!("{protocol}:stop")).is_err());
        }
        Ok(())
    }

    #[test]
    fn short_and_impossible_payloads_return_errors() {
        assert!(Bundle::parse(MAGIC).is_err());
        let mut bytes = vec![255; 40];
        bytes.extend_from_slice(MAGIC);
        assert!(Bundle::parse(&bytes).is_err());
    }
}
