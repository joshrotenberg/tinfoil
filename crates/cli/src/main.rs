mod archive;
mod build;
mod pack;

use anyhow::Result;
use clap::{Args, Parser, Subcommand, ValueEnum};
use std::path::PathBuf;
#[cfg(target_os = "macos")]
use tinfoil_native::MacOsVersion;
use tinfoil_native::Plan;
use tinfoil_runtime::Bundle;

#[derive(Parser)]
#[command(version, about = "Bundle a BEAM application for the current platform")]
struct Cli {
    #[command(subcommand)]
    action: Action,
}

#[derive(Subcommand)]
enum Action {
    /// Inspect or stage native dependencies in an unpacked release.
    Native {
        #[command(subcommand)]
        action: Native,
    },
    /// Build a standalone executable from the current project (Mix).
    Build {
        /// Select a named release instead of the project's default.
        #[arg(long, value_name = "NAME")]
        release: Option<String>,
        /// Use dependencies already available in the project.
        #[arg(long)]
        no_deps_get: bool,
        /// Write the executable here (default: dist/<release>).
        #[arg(short, long)]
        output: Option<PathBuf>,
        #[command(flatten)]
        options: PackageOptions,
    },
    /// Pack an ERTS-inclusive release directory or gzip tarball with the stock launcher.
    Pack {
        /// Assembled release directory or release tarball (.tar.gz or .tgz).
        release: PathBuf,
        /// Run the release's normal foreground boot command.
        #[arg(long, value_enum, conflicts_with_all = ["entry", "application"])]
        service: Option<Service>,
        #[command(flatten)]
        options: PackageOptions,
        #[arg(short, long)]
        output: PathBuf,
    },
    /// Verify the embedded digest and print metadata without running the file.
    Inspect { file: PathBuf },
}

#[derive(Clone, Copy, ValueEnum)]
enum Service {
    Mix,
    Relx,
}

#[derive(Args)]
struct PackageOptions {
    /// Toolchain entry point. For Mix, an Elixir module implementing main/1.
    #[arg(long, conflicts_with = "application")]
    entry: Option<String>,
    /// OTP application to start.
    #[arg(long)]
    application: Option<String>,
    /// Permit bundling libraries and recipe files under this directory. Repeatable.
    #[arg(long)]
    allow: Vec<PathBuf>,
    #[cfg(target_os = "linux")]
    /// Remove debug sections from the bundled ERTS beam.smp using GNU strip.
    #[arg(long)]
    strip_debug: bool,
    #[cfg(target_os = "macos")]
    /// Reject a launcher or payload that cannot declare support for this macOS version.
    #[arg(long, value_name = "VERSION")]
    min_macos: Option<MacOsVersion>,
}

#[derive(Subcommand)]
enum Native {
    /// Show dependencies and planned edits without running or changing the release.
    Inspect { release: PathBuf },
    /// Produce a repaired copy in a new directory.
    Repair {
        release: PathBuf,
        #[arg(short, long)]
        output: PathBuf,
        #[arg(long)]
        allow: Vec<PathBuf>,
    },
    /// Fail on unresolved libraries or remaining host paths.
    Verify {
        release: PathBuf,
        #[cfg(target_os = "macos")]
        /// Require every image to declare a deployment target at or below this version.
        #[arg(long, value_name = "VERSION")]
        min_macos: Option<MacOsVersion>,
    },
}

fn main() -> Result<()> {
    match Cli::parse().action {
        Action::Native { action } => match action {
            Native::Inspect { release } => println!("{}", Plan::inspect(&release)?),
            Native::Repair {
                release,
                output,
                allow,
            } => {
                let plan = Plan::inspect(&release)?;
                plan.repair(&output, &allow)?;
                println!("{}\nVerified {}", plan, output.display());
            }
            Native::Verify {
                release,
                #[cfg(target_os = "macos")]
                min_macos,
            } => {
                let plan = Plan::inspect(&release)?;
                plan.verify_clean()?;
                #[cfg(target_os = "macos")]
                {
                    let target = plan.deployment_target();
                    if let Some(requested) = min_macos {
                        target.require_compatible(requested)?;
                    }
                    println!("{target}");
                }
                println!("Verified {}", release.display());
            }
        },
        Action::Build {
            release,
            output,
            no_deps_get,
            options,
        } => {
            let output = build::run(release, output, no_deps_get, options)?;
            println!("{}", output.display());
        }
        Action::Pack {
            release,
            service,
            options,
            output,
        } => {
            pack::existing(&release, &output, service, &options)?;
            println!("{}", output.display());
        }
        Action::Inspect { file } => {
            let bundle = Bundle::open(&file)?;
            println!(
                "release={}\nprotocol={}\nentry={}",
                bundle.name(),
                bundle.protocol(),
                bundle.entry()
            );
            println!("archive_bytes={}", bundle.archive_bytes());
            println!(
                "sha256={}",
                bundle
                    .digest()
                    .iter()
                    .map(|b| format!("{b:02x}"))
                    .collect::<String>()
            );
        }
    }
    Ok(())
}
