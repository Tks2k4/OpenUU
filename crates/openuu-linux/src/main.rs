use std::path::PathBuf;
use std::time::Duration;

use gtk4::prelude::*;
use openuu_linux::bridge::CoreBridge;
use openuu_linux::host::manager::HostSessionCoordinator;
use openuu_linux::host::platform::detect_host_environment;
use openuu_linux::i18n::set_language;
use openuu_linux::models::{app_config_dir, LinuxPrefs};
use openuu_linux::ui::main_window::{HostUiController, MainWindow};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|a| a == "--version" || a == "-V") {
        println!("openuu {}", CoreBridge::core_version());
        return;
    }
    if args.iter().any(|a| a == "--help" || a == "-h") {
        println!(
            "OpenUU Linux v{}\n\nUsage:\n  openuu [OPTIONS]\n\nOptions:\n  \
             --headless-host       Run Host service without opening the GTK control panel\n  \
             --port <PORT>         Bind Host QUIC UDP port (default: 39481, 0 = auto)\n  \
             --pin <PIN>           Set initial Host pairing PIN\n  \
             --config-dir <DIR>    Override OpenUU configuration directory\n  \
             -V, --version         Print version\n  \
             -h, --help            Print help",
            CoreBridge::core_version()
        );
        return;
    }

    let mut headless_host = false;
    let mut port_override: Option<u16> = None;
    let mut pin_override: Option<String> = None;

    let mut idx = 1;
    while idx < args.len() {
        match args[idx].as_str() {
            "--headless-host" => headless_host = true,
            "--port" if idx + 1 < args.len() => {
                port_override = args[idx + 1].parse().ok();
                idx += 1;
            }
            "--pin" if idx + 1 < args.len() => {
                pin_override = Some(args[idx + 1].clone());
                idx += 1;
            }
            "--config-dir" if idx + 1 < args.len() => {
                std::env::set_var("OPENUU_CONFIG_DIR", &args[idx + 1]);
                idx += 1;
            }
            _ => {}
        }
        idx += 1;
    }

    let cfg_dir: PathBuf = app_config_dir();
    if let Some(log_path) = openuu_linux::logging::init(&cfg_dir) {
        tracing::info!(
            "OpenUU Linux v{} starting (log={})",
            CoreBridge::core_version(),
            log_path.display()
        );
    }

    let _ = gstreamer::init();

    let mut prefs = LinuxPrefs::load();
    set_language(prefs.language);

    if let Some(p) = port_override {
        prefs.host_port = p;
    }
    if let Some(pin) = pin_override {
        prefs.host_pin = pin;
    }

    if headless_host {
        prefs.host_enabled = true;
        let core = CoreBridge::new(None, Some(&cfg_dir)).expect("initialize OpenUU CoreBridge");
        let host = HostSessionCoordinator::start_new(core.clone(), &prefs);
        let snap = core.identity_snapshot();
        let env = detect_host_environment();
        println!(
            "OPENUU_HOST_READY port={} pin={} device_code=\"{}\" backend={:?}",
            host.active_port(),
            host.active_pin(),
            snap.formatted_code,
            env.backend_kind
        );
        loop {
            std::thread::sleep(Duration::from_secs(3600));
        }
    }

    let _ = libadwaita::init();
    let app = gtk4::Application::builder()
        .application_id("ren.onekb.openuu")
        .flags(gtk4::gio::ApplicationFlags::NON_UNIQUE)
        .build();

    app.connect_activate(move |gtk_app| {
        let core = match CoreBridge::new(None, Some(&cfg_dir)) {
            Ok(c) => c,
            Err(err) => {
                eprintln!("Failed to initialize OpenUU runtime: {err}");
                return;
            }
        };
        let host = HostSessionCoordinator::start_new(core.clone(), &prefs);
        if prefs.host_pin.is_empty() && !host.active_pin().is_empty() {
            let mut updated = prefs.clone();
            updated.host_pin = host.active_pin();
            updated.save();
            let _mw = MainWindow::build(gtk_app, core, host, updated);
        } else {
            let _mw = MainWindow::build(gtk_app, core, host, prefs.clone());
        }
    });

    let empty_args: [&str; 0] = [];
    app.run_with_args(&empty_args);
}
