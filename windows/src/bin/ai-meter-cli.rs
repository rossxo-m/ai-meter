//! Console build of AI Meter's checks, for terminals and SSH sessions where the GUI build's
//! output would detach. Same flags as `ai-meter.exe`.

fn main() {
    let args: Vec<String> = std::env::args().collect();
    match aimeter::cli::run(&args) {
        Some(code) => std::process::exit(code),
        None => {
            aimeter::cli::run(&["ai-meter-cli".into(), "--help".into()]);
            std::process::exit(2);
        }
    }
}
