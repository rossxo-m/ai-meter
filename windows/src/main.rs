// The GUI build has no console; CLI flags attach to the parent console when there is one.
#![cfg_attr(not(test), windows_subsystem = "windows")]

mod gui;

fn main() {
    // A panic used to end the app (task result 0x65) without any record: log where and why first.
    let default_hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let payload = info.payload();
        let message = payload.downcast_ref::<&str>().map(|s| s.to_string())
            .or_else(|| payload.downcast_ref::<String>().cloned())
            .unwrap_or_else(|| "non-text panic".into());
        // Capped: a panic message may quote data, and app.log never holds more than metadata.
        let message: String = message.chars().take(300).collect();
        let location = info.location().map(|l| format!("{}:{}", l.file(), l.line())).unwrap_or_else(|| "unknown".into());
        let thread = std::thread::current().name().unwrap_or("unnamed").to_string();
        aimeter::util::log(&format!("panic on thread {thread} at {location}: {message}"));
        default_hook(info);
    }));
    // A native fault (access violation, heap corruption) bypasses the panic hook: record it too.
    aimeter::win::install_crash_log(aimeter::util::log);
    let args: Vec<String> = std::env::args().collect();
    if aimeter::cli::is_cli(&args) {
        aimeter::win::attach_parent_console();
        std::process::exit(aimeter::cli::run(&args).unwrap_or(0));
    }
    gui::run();
}
