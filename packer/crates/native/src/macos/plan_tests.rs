//! Loader resolution tests use synthetic load commands. They never execute the images.
use super::*;
use object::macho as m;
use tempfile::tempdir;

fn write_image(path: &Path, imports: &[&str], rpaths: &[&str]) -> Result<()> {
    write_targeted_image(path, imports, rpaths, None)
}

fn write_targeted_image(
    path: &Path,
    imports: &[&str],
    rpaths: &[&str],
    minimum: Option<u32>,
) -> Result<()> {
    let mut body = Vec::new();
    for (kind, offset, value) in imports
        .iter()
        .map(|p| (m::LC_LOAD_DYLIB, 24usize, *p))
        .chain(rpaths.iter().map(|p| (m::LC_RPATH, 12, *p)))
    {
        let start = body.len();
        let size = (offset + value.len() + 1).next_multiple_of(8);
        body.extend(
            [kind, size as u32, offset as u32]
                .into_iter()
                .flat_map(u32::to_le_bytes),
        );
        body.resize(start + offset, 0);
        body.extend(value.as_bytes());
        body.resize(start + size, 0);
    }
    if let Some(minimum) = minimum {
        body.extend(
            [
                m::LC_BUILD_VERSION,
                24,
                m::PLATFORM_MACOS,
                minimum,
                0x1c0000,
                0,
            ]
            .into_iter()
            .flat_map(u32::to_le_bytes),
        );
    }
    let header = [
        m::MH_MAGIC_64,
        super::macho::CPU_TYPE,
        0,
        m::MH_EXECUTE,
        (imports.len() + rpaths.len()) as u32 + u32::from(minimum.is_some()),
        body.len() as u32,
        0,
        0,
    ];
    fs::create_dir_all(path.parent().unwrap())?;
    fs::write(
        path,
        header
            .into_iter()
            .flat_map(u32::to_le_bytes)
            .chain(body)
            .collect::<Vec<_>>(),
    )?;
    Ok(())
}

#[test]
fn reports_tied_limiting_components_including_transitive_copies_and_launcher() -> Result<()> {
    let d = tempdir()?;
    let root = d.path().join("release");
    let bridge = d.path().join("sdk/bridge.dylib");
    let leaf = d.path().join("sdk/leaf.dylib");
    write_targeted_image(&leaf, &[], &[], Some(0x0f0a01))?;
    write_targeted_image(&bridge, &["@loader_path/leaf.dylib"], &[], Some(0x0f0200))?;
    write_targeted_image(
        &root.join("app"),
        &[bridge.to_str().unwrap()],
        &[],
        Some(0x0b0000),
    )?;
    write_targeted_image(&root.join("nif.so"), &[], &[], Some(0x0f0a01))?;
    let plan = Plan::inspect(&root)?;
    assert_eq!(plan.minimum_macos(), Some("15.10.1".parse()?));
    let target = plan.deployment_target();
    assert_eq!(
        target.limiting_components(),
        &[PathBuf::from("nif.so"), PathBuf::from("native/leaf.dylib")]
    );
    assert!(plan.to_string().contains("Minimum macOS: 15.10.1\n"));
    target.require_compatible("15.10.1".parse()?)?;
    let error = target
        .require_compatible("15.10".parse()?)
        .unwrap_err()
        .to_string();
    assert!(
        error.contains("native/leaf.dylib") && error.contains("nif.so"),
        "{error}"
    );

    let launcher = d.path().join("launcher");
    write_targeted_image(&launcher, &[], &[], Some(0x1b0200))?;
    let bundle = target.with_launcher(&launcher, check_launcher(&launcher)?);
    assert_eq!(bundle.minimum_macos(), Some("27.2".parse()?));
    assert_eq!(bundle.limiting_components(), &[launcher]);
    assert!(bundle.require_compatible("27".parse()?).is_err());
    bundle.require_compatible("27.2".parse()?)?;
    Ok(())
}

#[test]
fn missing_declarations_prevent_claiming_compatibility() -> Result<()> {
    let d = tempdir()?;
    write_image(&d.path().join("unknown"), &[], &[])?;
    let plan = Plan::inspect(d.path())?;
    assert_eq!(plan.minimum_macos(), None);
    assert!(plan.to_string().contains("Minimum macOS: unknown"));
    write_targeted_image(&d.path().join("known"), &[], &[], Some(0x0b0000))?;
    let target = Plan::inspect(d.path())?.deployment_target();
    assert_eq!(target.minimum_macos(), Some("11".parse()?));
    assert_eq!(target.unknown_components(), &[PathBuf::from("unknown")]);
    assert!(target.require_compatible("27.2".parse()?).is_err());
    Ok(())
}

#[test]
fn macos_versions_use_numeric_components_in_macho_range() -> Result<()> {
    for (input, expected) in [
        ("15", "15.0"),
        ("15.10.0", "15.10"),
        ("65535.255.255", "65535.255.255"),
    ] {
        assert_eq!(input.parse::<MacOsVersion>()?.to_string(), expected);
    }
    for bad in [
        "", "0", "1.", "-1", "1.-1", "+1", "1..2", "1.2.3.4", "65536", "15.256", "15.2.256",
    ] {
        assert!(bad.parse::<MacOsVersion>().is_err(), "{bad}");
    }
    Ok(())
}

#[test]
fn importer_rpaths_resolve_in_release_without_copying() -> Result<()> {
    let d = tempdir()?;
    write_image(
        &d.path().join("bin/tool"),
        &["@rpath/libfoo.dylib"],
        &[
            "@loader_path/absent",
            "@loader_path/../lib",
            "@loader_path/../lib/.",
        ],
    )?;
    write_image(
        &d.path().join("lib/libfoo.dylib"),
        &["/usr/lib/libSystem.B.dylib"],
        &[],
    )?;
    let plan = Plan::inspect(d.path())?;
    assert!(plan.copies.is_empty());
    let tool = plan
        .images
        .iter()
        .find(|i| i.dest == Path::new("bin/tool"))
        .unwrap();
    assert_eq!(
        tool.imports,
        [(
            "@rpath/libfoo.dylib".into(),
            "@loader_path/../lib/libfoo.dylib".into()
        )]
    );
    Ok(())
}

#[test]
fn rpaths_report_missing_and_ambiguous_candidates() -> Result<()> {
    let d = tempdir()?;
    let tool = d.path().join("bin/tool");
    write_image(
        &tool,
        &["@rpath/libfoo.dylib"],
        &["@loader_path/one", "@loader_path/two"],
    )?;
    let err = format!(
        "{:#}",
        Plan::inspect(d.path()).err().expect("missing import")
    );
    assert!(
        err.contains("libfoo.dylib") && err.contains("no matching"),
        "{err}"
    );
    for dir in ["one", "two"] {
        write_image(
            &tool.parent().unwrap().join(dir).join("libfoo.dylib"),
            &[],
            &[],
        )?;
    }
    let err = format!(
        "{:#}",
        Plan::inspect(d.path()).err().expect("ambiguous import")
    );
    assert!(err.contains("ambiguous @rpath/libfoo.dylib"), "{err}");
    Ok(())
}

#[test]
fn rejects_distinct_external_libraries_with_same_destination_name() -> Result<()> {
    let d = tempdir()?;
    let root = d.path().join("release");
    let a = d.path().join("sdk1/libfoo.dylib");
    let b = d.path().join("sdk2/libfoo.dylib");
    write_image(&a, &[], &[])?;
    write_image(&b, &[], &[])?;
    write_image(
        &root.join("app"),
        &[a.to_str().unwrap(), b.to_str().unwrap()],
        &[],
    )?;
    let err = format!("{:#}", Plan::inspect(&root).err().expect("copy collision"));
    assert!(
        err.contains("collision") && err.contains("libfoo.dylib"),
        "{err}"
    );
    Ok(())
}

#[test]
fn launcher_allows_system_dependencies_only() -> Result<()> {
    let d = tempdir()?;
    let binary = d.path().join("launcher");
    write_image(
        &binary,
        &[
            "/usr/lib/libSystem.B.dylib",
            "/System/Library/Frameworks/Test.framework/Test",
        ],
        &[],
    )?;
    check_launcher(&binary)?;
    for bad in [
        "/usr/library/test",
        "/System/LibraryFake/Test",
        "/usr/lib/../local/libx.dylib",
        "@loader_path/../libfoo.dylib",
        "@rpath/libfoo.dylib",
        "/opt/vendor/libfoo.dylib",
    ] {
        write_image(&binary, &[bad], &[])?;
        let message = check_launcher(&binary).unwrap_err().to_string();
        assert!(
            message.contains("before extraction") && message.contains(bad),
            "{message}"
        );
    }
    Ok(())
}

#[test]
fn refuses_unapproved_copies_without_creating_output() -> Result<()> {
    let d = tempdir()?;
    let root = d.path().join("release");
    let sdk = d.path().join("sdk/libfoo.dylib");
    let output = d.path().join("staged");
    write_image(&sdk, &[], &[])?;
    write_image(&root.join("bin/tool"), &[sdk.to_str().unwrap()], &[])?;
    let plan = Plan::inspect(&root)?;
    let err = plan.repair(&output, &[]).unwrap_err().to_string();
    assert!(err.contains("outside allowed roots"), "{err}");
    assert!(!output.exists());
    Ok(())
}

#[test]
fn build_only_recognizes_the_three_active_keg_files_used_by_otp() -> Result<()> {
    use std::os::unix::fs::symlink;
    let tmp = tempdir()?;
    let homebrew = tmp.path().canonicalize()?.join("opt/homebrew");
    let keg = homebrew.join("Cellar/openssl@4/4.1.0");
    let opt = homebrew.join("opt/openssl@4");
    fs::create_dir_all(opt.parent().unwrap())?;
    let library = keg.join("lib/libcrypto.4.dylib");
    let provider = keg.join("lib/ossl-modules/legacy.dylib");
    let license = keg.join("LICENSE.txt");
    let extra = keg.join("lib/libunrelated.dylib");
    write_image(&library, &[], &[])?;
    write_image(&provider, &[library.to_str().unwrap()], &[])?;
    fs::write(&license, "test")?;
    symlink(&keg, &opt)?;

    let release = tmp.path().join("release");
    let output = tmp.path().join("repaired");
    fs::create_dir_all(release.join("releases/1.0"))?;
    fs::write(release.join("releases/start_erl.data"), "17 1.0")?;
    fs::write(release.join("releases/1.0/env.sh"), "")?;
    let otp = release.join("lib/crypto-5.10.1/priv/lib/crypto.so");
    write_image(
        &otp,
        &[opt.join("lib/libcrypto.4.dylib").to_str().unwrap()],
        &[],
    )?;
    let plan = Plan::inspect(&release)?;
    // A project-owned replica of a keg never qualifies under the production policy.
    for result in [
        plan.repair(&output, &[]),
        plan.repair_for_build(&output, &[]),
    ] {
        assert!(
            result
                .unwrap_err()
                .to_string()
                .contains("outside allowed roots")
        );
    }
    let files = plan.build_openssl_files(&homebrew).unwrap();
    assert_eq!(
        files,
        [library.as_path(), provider.as_path(), license.as_path()]
    );
    // An unrelated library in that same keg still needs explicit permission.
    write_image(&extra, &[], &[])?;
    write_image(&release.join("bin/other"), &[extra.to_str().unwrap()], &[])?;
    let plan = Plan::inspect(&release)?;
    let error = plan
        .repair_with_files(&output, &[], plan.build_openssl_files(&homebrew))
        .unwrap_err()
        .to_string();
    assert!(error.contains("libunrelated.dylib"), "{error}");
    assert!(!output.exists());

    // The opt link may not point outside the approved formula's Cellar.
    let fake = tmp.path().join("unrelated-keg");
    fs::create_dir(&fake)?;
    fs::remove_file(&opt)?;
    symlink(&fake, &opt)?;
    assert!(plan.build_openssl_files(&homebrew).is_none());
    fs::remove_file(&opt)?;
    symlink(&keg, &opt)?;

    // A non-OTP importer with a matching filename cannot trigger the exception.
    fs::rename(&otp, release.join("bin/crypto.so"))?;
    assert!(
        Plan::inspect(&release)?
            .build_openssl_files(&homebrew)
            .is_none()
    );
    Ok(())
}
