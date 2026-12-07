//! Compiles the vendored emulator controller proto with a pure-Rust compiler (no `protoc` needed).

fn main() {
    println!("cargo:rerun-if-changed=proto/emulator_controller.proto");
    println!("cargo:rerun-if-changed=build.rs");
    let fds = match protox::compile(["proto/emulator_controller.proto"], ["proto"]) {
        Ok(fds) => fds,
        Err(err) => {
            eprintln!("proto compile failed: {err}");
            std::process::exit(1);
        }
    };
    if let Err(err) = tonic_prost_build::configure()
        .build_server(false)
        .compile_fds(fds)
    {
        eprintln!("tonic codegen failed: {err}");
        std::process::exit(1);
    }
}
