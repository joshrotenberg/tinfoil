#[cfg(unix)]
use std::os::unix::process::CommandExt;
use std::{env, ffi::OsString};

#[cfg(windows)]
mod windows;

use anyhow::{Result, ensure};
use tinfoil_runtime::Bundle;

// Mark the stock host so the packer rejects unrelated executables.
#[used]
#[cfg_attr(target_os = "macos", unsafe(link_section = "__TEXT,__tfhost_v3"))]
#[cfg_attr(target_os = "linux", unsafe(link_section = ".tinfoil.v3"))]
#[cfg_attr(windows, unsafe(link_section = ".tfhost"))]
static TINFOIL_LAUNCHER: u8 = 1;

fn main() -> Result<()> {
    // Keep the marker live when the ELF linker discards unused sections.
    #[cfg(any(target_os = "linux", windows))]
    std::hint::black_box(&TINFOIL_LAUNCHER);
    let executable = env::current_exe()?;
    let bundle = Bundle::open(&executable)?;
    let mut args = env::args_os().skip(1).peekable();
    ensure!(
        !bundle.is_service() || args.peek().is_none(),
        "service bundles take no arguments; configure the release through its environment"
    );
    #[cfg(windows)]
    let runtime_dir = tempfile::Builder::new().prefix("tinfoil-run-").tempdir()?;
    let mut command = bundle.command(
        #[cfg(windows)]
        runtime_dir.path(),
    )?;
    if !bundle.is_service() {
        // Let one interrupt terminate the CLI without Erlang's interactive BREAK menu.
        let mut flags = OsString::from("+B ");
        flags.push(env::var_os("ERL_AFLAGS").unwrap_or_default());
        command.env("ERL_AFLAGS", flags);
    }
    command.env("TINFOIL_BIN_PATH", executable).args(args);
    #[cfg(unix)]
    return Err(command.exec().into());
    #[cfg(windows)]
    {
        let status = windows::run(&mut command)?;
        drop(runtime_dir);
        std::process::exit(status.code().unwrap_or(1));
    }
}
