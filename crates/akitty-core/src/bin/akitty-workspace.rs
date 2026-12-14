fn main() -> std::process::ExitCode {
    match akitty_core::workspace::run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("akitty-workspace: {error}");
            std::process::ExitCode::FAILURE
        }
    }
}
