fn main() {
    println!("cargo:rerun-if-env-changed=TINFOIL_FIXTURE_LIBS");
    let dir = std::env::var("TINFOIL_FIXTURE_LIBS").expect("build using ./build.sh");
    println!("cargo:rustc-link-search=native={dir}");
    println!("cargo:rustc-link-lib=dylib=tinfoil_bridge");
    match std::env::var("CARGO_CFG_TARGET_OS").unwrap().as_str() {
        "macos" => println!("cargo:rustc-link-arg=-Wl,-headerpad_max_install_names"),
        "linux" => {
            println!("cargo:rustc-link-arg=-Wl,--enable-new-dtags,-rpath");
            println!("cargo:rustc-link-arg=-Xlinker");
            println!("cargo:rustc-link-arg={dir}");
        }
        os => panic!("unsupported fixture platform: {os}"),
    }
}
