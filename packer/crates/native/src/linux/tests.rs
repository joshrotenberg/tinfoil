use super::*;
use std::os::unix::fs::symlink;

#[test]
fn private_paths_are_relative_to_each_importer() {
    let leaf = Path::new("native/libleaf.so");
    let bridge = Path::new("native/libbridge.so");
    let nif = Path::new("lib/app-1/priv/native/nif.so");
    assert_eq!(
        origin_path(nif, bridge).unwrap(),
        "$ORIGIN/../../../../native"
    );
    assert_eq!(origin_path(bridge, leaf).unwrap(), "$ORIGIN");
    let base = Path::new("/stage/lib");
    for path in ["$ORIGIN/more", "${ORIGIN}/more"] {
        assert_eq!(expand(base, path).unwrap(), base.join("more"));
    }
    for path in [
        "",
        ".",
        "local",
        "$ORIGIN//etc",
        "$LIB",
        "$ORIGIN/$PLATFORM",
    ] {
        assert!(expand(base, path).is_err());
    }
}

#[test]
fn ambiguous_or_missing_libraries_and_shadowed_system_sonames_fail() {
    let temp = tempfile::tempdir().unwrap();
    let dirs = [temp.path().join("a"), temp.path().join("b")];
    for dir in &dirs {
        fs::create_dir(dir).unwrap();
        fs::write(dir.join("libdemo.so"), []).unwrap();
    }
    assert!(resolve("libdemo.so", &dirs).is_err());
    assert!(resolve("missing.so", &dirs).is_err());
    assert!(resolve("libc.so.6", &dirs).unwrap().is_none());
    fs::write(dirs[0].join("libc.so.6"), []).unwrap();
    assert!(resolve("libc.so.6", &dirs).is_err());
    for name in ["", "..", "../injected", "/tmp/extra.so", "$ORIGIN/a.so"] {
        assert!(resolve(name, &dirs).is_err());
    }
}

#[test]
fn external_symlink_cannot_grant_access_outside_allowed_roots() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("release");
    let allowed = temp.path().join("vendor");
    let output = temp.path().join("finished");
    fs::create_dir(&root).unwrap();
    fs::create_dir(&allowed).unwrap();
    let real = temp.path().join("libdemo.so.1.2");
    fs::write(&real, []).unwrap();
    symlink(&real, allowed.join("libdemo.so.1")).unwrap();
    let source = resolve("libdemo.so.1", std::slice::from_ref(&allowed))
        .unwrap()
        .unwrap();
    assert_eq!(source, real.canonicalize().unwrap());
    let copies = BTreeMap::from([(PathBuf::from("native/libdemo.so.1"), source)]);
    let err = crate::stage(&root, &output, &copies, &[allowed], &[], &[]).unwrap_err();
    assert!(err.to_string().contains("outside allowed roots"));
    assert!(!output.exists());
}

#[test]
fn inspect_reads_program_headers_and_rejects_wrong_architecture() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("test-elf");
    let mut bytes = fs::read(std::env::current_exe().unwrap()).unwrap();
    // Ignore the section table. The dynamic loader only needs program headers.
    bytes[40..48].fill(0);
    bytes[58..64].fill(0);
    fs::write(&path, &bytes).unwrap();
    let image = elf::read(&path).unwrap().unwrap();
    assert!(image.imports.iter().any(|name| name == "libc.so.6"));
    let other = if elf::MACHINE == object::elf::EM_X86_64 {
        object::elf::EM_AARCH64
    } else {
        object::elf::EM_X86_64
    };
    bytes[18..20].copy_from_slice(&other.to_le_bytes());
    fs::write(&path, &bytes).unwrap();
    assert!(elf::read(&path).is_err());
    fs::write(&path, b"\x7fELF").unwrap();
    assert!(elf::read(&path).is_err());
}

#[test]
fn strip_debug_only_changes_staged_erts_and_is_idempotent() -> Result<()> {
    let temp = tempfile::tempdir()?;
    let release = temp.path().join("demo");
    let beam = Path::new("erts-17/bin/beam.smp");
    let helper = Path::new("lib/demo/priv/beam.smp");
    for file in [beam, helper] {
        fs::create_dir_all(release.join(file).parent().unwrap())?;
    }
    let src = temp.path().join("demo.c");
    fs::write(&src, "int main(void) { return 0; }")?;
    assert!(
        Command::new("cc")
            .arg("-g")
            .arg(src)
            .arg("-o")
            .arg(release.join(beam))
            .status()?
            .success()
    );
    fs::set_permissions(release.join(beam), fs::Permissions::from_mode(0o555))?;
    fs::copy(release.join(beam), release.join(helper))?;
    let original = fs::read(release.join(beam))?;
    let output = temp.path().join("staged");
    let plan = Plan::inspect(&release)?.strip_beam_debug()?;
    assert!(plan.needs_repair());
    plan.repair(&output, &[])?;
    assert_eq!(fs::read(release.join(beam))?, original);
    assert_eq!(fs::read(output.join(helper))?, original);
    assert!(!elf::has_debug_sections(&output.join(beam))?);
    assert_eq!(
        output.join(beam).metadata()?.permissions().mode() & 0o777,
        0o555
    );
    Plan::inspect(&output)?.strip_beam_debug()?.verify_clean()
}
