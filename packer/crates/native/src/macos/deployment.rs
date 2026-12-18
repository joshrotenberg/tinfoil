//! Deployment targets are properties of each Mach-O slice, independent of its SDK.
use anyhow::{Result, ensure};
use std::cmp::Ordering;
use std::fmt;
use std::path::{Path, PathBuf};
use std::str::FromStr;

/// Mach-O packs the major, minor and patch in descending significance (16/8/8).
#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub struct MacOsVersion(pub(crate) u32);

impl FromStr for MacOsVersion {
    type Err = anyhow::Error;

    fn from_str(value: &str) -> Result<Self> {
        let mut parts = [0_u32; 3];
        for (index, part) in value.split('.').enumerate() {
            ensure!(
                index < 3 && !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()),
                "expected a macOS version such as 15, 15.1 or 15.1.2"
            );
            parts[index] = part.parse()?;
        }
        let [major, minor, patch] = parts;
        ensure!(
            (1..=65535).contains(&major) && minor <= 255 && patch <= 255,
            "macOS version {value} outside the Mach-O version range"
        );
        Ok(Self((major << 16) | (minor << 8) | patch))
    }
}

impl fmt::Display for MacOsVersion {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}.{}", self.0 >> 16, (self.0 >> 8) & 0xff)?;
        let patch = self.0 & 0xff;
        if patch != 0 {
            write!(f, ".{patch}")?;
        }
        Ok(())
    }
}

/// Highest known deployment target. Images without a declaration are listed separately.
#[derive(Clone, Debug, Default)]
pub struct DeploymentTarget {
    minimum: Option<MacOsVersion>,
    limiting: Vec<PathBuf>,
    unknown: Vec<PathBuf>,
}

impl DeploymentTarget {
    pub fn minimum_macos(&self) -> Option<MacOsVersion> {
        self.minimum
    }

    pub fn limiting_components(&self) -> &[PathBuf] {
        &self.limiting
    }

    pub fn unknown_components(&self) -> &[PathBuf] {
        &self.unknown
    }

    /// An explicit compatibility claim requires a declaration from every image.
    pub fn require_compatible(&self, requested: MacOsVersion) -> Result<()> {
        ensure!(
            self.unknown.is_empty() && self.minimum.is_some(),
            "cannot establish compatibility with macOS {requested}: missing deployment target\n{self}"
        );
        ensure!(
            self.minimum <= Some(requested),
            "deployment target exceeds requested macOS {requested}\n{self}"
        );
        Ok(())
    }

    /// Include the outer executable, which is separate from the payload's release tree.
    pub fn with_launcher(mut self, path: &Path, minimum: Option<MacOsVersion>) -> Self {
        self.record(path, minimum);
        self
    }

    pub(crate) fn record(&mut self, path: &Path, minimum: Option<MacOsVersion>) {
        if minimum.is_none() {
            self.unknown.push(path.to_owned());
            return;
        }
        match minimum.cmp(&self.minimum) {
            Ordering::Greater => {
                self.minimum = minimum;
                self.limiting.clear();
            }
            Ordering::Equal => {}
            Ordering::Less => return,
        }
        self.limiting.push(path.to_owned());
    }
}

impl fmt::Display for DeploymentTarget {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.minimum {
            Some(version) => write!(f, "Minimum macOS: {version}")?,
            None => write!(f, "Minimum macOS: unknown")?,
        }
        for path in &self.limiting {
            write!(f, "\nLimiting component: {}", path.display())?;
        }
        for path in &self.unknown {
            write!(f, "\nUndeclared macOS minimum: {}", path.display())?;
        }
        Ok(())
    }
}
