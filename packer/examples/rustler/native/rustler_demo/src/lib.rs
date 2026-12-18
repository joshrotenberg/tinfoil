unsafe extern "C" {
    fn tinfoil_bridge() -> std::ffi::c_int;
}

#[rustler::nif]
fn answer() -> i32 {
    // SAFETY: bridge.c exports this exact C signature and accepts no pointers.
    unsafe { tinfoil_bridge() }
}

rustler::init!("Elixir.RustlerDemo.Native");
