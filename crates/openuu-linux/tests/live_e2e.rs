//! End-to-end integration tests verifying:
//! 1. Live QUIC Host <-> Controller session on a real X11 desktop (`Xvfb + openbox + picom + xterm`):
//!    App discovery, `XComposite` single-window H.264 capture & RGBA decode, remote window resize,
//!    `TextCommitEvent` live shell execution inside `xterm`, QUIC file drop transfer, and full-screen desktop streaming.
//! 2. Live Session D-Bus contract test for `WaylandGnomeBridge` (`org.openuu.GnomeBridge`).

use std::collections::HashSet;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use openuu_linux::bridge::CoreBridge;
use openuu_linux::client::session::RemotePeerSession;
use openuu_linux::host::manager::HostSessionCoordinator;
use openuu_linux::host::wayland_gnome::WaylandGnomeBridge;
use openuu_linux::host::x11_backend::X11HostBackend;
use openuu_linux::models::{LinuxPrefs, FULL_DESKTOP_WINDOW_ID};
use openuu_linux::ui::main_window::HostUiController;

#[test]
fn live_x11_quic_single_window_and_fullscreen_e2e() {
    if std::env::var("OPENUU_RUN_LIVE_X11_E2E").unwrap_or_default() != "1" {
        eprintln!("Skipping live_x11_quic_single_window_and_fullscreen_e2e (set OPENUU_RUN_LIVE_X11_E2E=1)");
        return;
    }

    let tmp_root = std::env::temp_dir().join(format!("openuu-e2e-{}", uuid::Uuid::new_v4()));
    let host_dir = tmp_root.join("host_cfg");
    let client_dir = tmp_root.join("client_cfg");
    std::fs::create_dir_all(&host_dir).unwrap();
    std::fs::create_dir_all(&client_dir).unwrap();

    let mut host_prefs = LinuxPrefs::default();
    host_prefs.host_enabled = true;
    host_prefs.host_port = 0; // Ephemeral UDP port
    host_prefs.host_pin = "654321".to_string();
    host_prefs.target_fps = 30;

    let host_bridge = CoreBridge::new(Some("Ubuntu-Host-E2E"), Some(&host_dir)).expect("host bridge");
    let host_coord = HostSessionCoordinator::start_new(host_bridge, &host_prefs);
    let port = host_coord.active_port();
    assert!(port > 0, "Host must bind a valid QUIC UDP port");

    let client = RemotePeerSession::connect(
        &format!("127.0.0.1:{port}"),
        port,
        "654321",
        Some(&client_dir),
        0,
        false,
    )
    .expect("client connect start");

    // 1. Wait for connection & App Library list containing running `xterm`
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut xterm_target: Option<(String, u32)> = None;
    while Instant::now() < deadline {
        if client.is_connected() {
            client.refresh_apps(false);
            for app in client.apps() {
                let hay = format!("{} {} {}", app.bundle_id, app.name, app.english_name)
                    .to_ascii_lowercase();
                if hay.contains("xterm") && !app.windows.is_empty() {
                    xterm_target = Some((app.bundle_id.clone(), app.windows[0].window_id));
                    break;
                }
            }
            if xterm_target.is_some() {
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(200));
    }

    let (xterm_bundle, xterm_wid) =
        xterm_target.expect("Controller must discover running xterm window on X11 Host");
    eprintln!("[E2E] Discovered xterm bundle='{xterm_bundle}' wid={xterm_wid}");

    // 2. Start Single-App Window stream (`XComposite` -> H.264 -> QUIC -> GStreamer decode -> RGBA)
    client.start_app_window(&xterm_bundle, xterm_wid);
    let dec = client.decoder_for(xterm_wid);
    let rx = dec.frame_receiver();

    let mut first_frame = None;
    let frame_deadline = Instant::now() + Duration::from_secs(8);
    while Instant::now() < frame_deadline {
        if let Ok(f) = rx.try_recv() {
            first_frame = Some(f);
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let frame = first_frame.expect("Controller must decode live H.264 RGBA frame of xterm single window");
    eprintln!(
        "[E2E] Decoded xterm single-window frame: {}x{} (logical {}x{})",
        frame.width, frame.height, frame.logical_width, frame.logical_height
    );
    assert!(frame.width >= 160 && frame.height >= 100);

    // 3. Remote Window Resize (`ResizeWindowRequest` -> X11 `configure_window`)
    assert_eq!(client.bridge().send_resize_window(xterm_wid, 680.0, 440.0), 0);
    let x11_probe = X11HostBackend::connect().expect("probe x11");
    let mut resized_ok = false;
    let resize_deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < resize_deadline {
        if let Ok(wins) = x11_probe.list_windows(&HashSet::new()) {
            if let Some(w) = wins.iter().find(|w| w.window_id == xterm_wid) {
                // xterm snaps to character cells (~6-10px), so allow 24px cell-rounding tolerance
                if (w.width as i32 - 680).abs() <= 28 && (w.height as i32 - 440).abs() <= 28 {
                    eprintln!("[E2E] xterm resized cleanly to {}x{}", w.width, w.height);
                    resized_ok = true;
                    break;
                }
            }
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(resized_ok, "xterm X11 window must resize in response to ResizeWindowRequest");

    // 4. Click inside xterm + TextCommitEvent live shell command injection (including CJK UTF-8!)
    assert_eq!(client.bridge().send_mouse_event(xterm_wid, 80.0, 80.0, 1, 0, 1, 0), 0);
    assert_eq!(client.bridge().send_mouse_event(xterm_wid, 80.0, 80.0, 2, 0, 1, 0), 0);
    std::thread::sleep(Duration::from_millis(120));

    let marker_file = tmp_root.join("xterm_cmd_proof.txt");
    let cmd = format!("echo OPENUU_X11_你好 > {}\n", marker_file.display());
    assert_eq!(client.bridge().send_text_commit(xterm_wid, &cmd), 0);

    let cmd_deadline = Instant::now() + Duration::from_secs(5);
    let mut cmd_ran = false;
    while Instant::now() < cmd_deadline {
        if let Ok(txt) = std::fs::read_to_string(&marker_file) {
            if txt.trim() == "OPENUU_X11_你好" {
                cmd_ran = true;
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(cmd_ran, "TextCommitEvent (ASCII + Chinese CJK) injected into xterm must execute shell command");
    eprintln!("[E2E] TextCommitEvent (ASCII + Chinese '你好') executed inside xterm!");

    // 5. File Drop over QUIC Blob Stream (0x03)
    let drop_name = format!("drop_proof_{}.txt", uuid::Uuid::new_v4());
    let drop_src = tmp_root.join(&drop_name);
    std::fs::write(&drop_src, b"OPENUU_FILE_DROP_PAYLOAD_2026").unwrap();
    assert!(client.drop_file_to_window(xterm_wid, 40.0, 40.0, &drop_src));

    let expected_dst = dirs::download_dir()
        .or_else(dirs::home_dir)
        .unwrap()
        .join("OpenUU")
        .join(&drop_name);
    let drop_deadline = Instant::now() + Duration::from_secs(5);
    let mut drop_ok = false;
    while Instant::now() < drop_deadline {
        if let Ok(bytes) = std::fs::read(&expected_dst) {
            if bytes == b"OPENUU_FILE_DROP_PAYLOAD_2026" {
                drop_ok = true;
                let _ = std::fs::remove_file(&expected_dst);
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    assert!(drop_ok, "QUIC Blob FileDrop must arrive intact on Linux Host");
    eprintln!("[E2E] QUIC FileDrop verified!");

    // 6. Switch to Full-Screen Desktop Mode
    client.start_full_desktop();
    let fs_dec = client.decoder_for(FULL_DESKTOP_WINDOW_ID);
    let fs_rx = fs_dec.frame_receiver();
    let mut fs_frame = None;
    let fs_deadline = Instant::now() + Duration::from_secs(8);
    while Instant::now() < fs_deadline {
        if let Ok(f) = fs_rx.try_recv() {
            fs_frame = Some(f);
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let fs = fs_frame.expect("Controller must decode Full-Screen X11 Desktop H.264 stream");
    eprintln!("[E2E] Decoded Full-Screen X11 Desktop frame: {}x{}", fs.width, fs.height);
    assert_eq!((fs.logical_width, fs.logical_height), (1280, 800));

    client.disconnect();
    host_coord.shutdown();
    let _ = std::fs::remove_dir_all(&tmp_root);
}

struct MockGnomeBridgeService {
    calls: Arc<Mutex<Vec<String>>>,
}

#[zbus::interface(name = "org.openuu.GnomeBridge")]
impl MockGnomeBridgeService {
    fn ping(&self) -> String {
        "ok".to_string()
    }

    fn get_monitor_geometry(&self) -> String {
        r#"{"x":0,"y":0,"width":2560,"height":1440,"stage_width":2560,"stage_height":1440,"scale":1}"#
            .to_string()
    }

    fn list_windows(&self) -> String {
        r#"[{"window_id":1001,"mutter_id":4294968297,"parent_window_id":0,"kind":0,"pid":4321,"wm_class":"org.gnome.Nautilus","gtk_app_id":"org.gnome.Nautilus","title":"Files","x":120,"y":80,"width":960,"height":640,"ext_left":0,"ext_right":0,"ext_top":0,"ext_bottom":0,"is_minimized":false,"is_fullscreen":false,"is_maximized":false,"z_order":0}]"#
            .to_string()
    }

    fn focus_window(&self, window_id: u32) -> bool {
        self.calls.lock().unwrap().push(format!("focus:{window_id}"));
        true
    }

    fn resize_window(&self, window_id: u32, width: i32, height: i32) -> bool {
        self.calls
            .lock()
            .unwrap()
            .push(format!("resize:{window_id}:{width}x{height}"));
        true
    }

    fn move_resize_window(&self, window_id: u32, x: i32, y: i32, width: i32, height: i32) -> bool {
        self.calls
            .lock()
            .unwrap()
            .push(format!("moveresize:{window_id}:{x},{y},{width}x{height}"));
        true
    }

    fn close_window(&self, window_id: u32) -> bool {
        self.calls.lock().unwrap().push(format!("close:{window_id}"));
        true
    }
}

#[test]
fn wayland_gnome_bridge_dbus_contract_e2e() {
    if std::env::var("DBUS_SESSION_BUS_ADDRESS").unwrap_or_default().is_empty() {
        eprintln!("Skipping wayland_gnome_bridge_dbus_contract_e2e (no session D-Bus)");
        return;
    }

    let calls = Arc::new(Mutex::new(Vec::new()));
    let svc = MockGnomeBridgeService {
        calls: calls.clone(),
    };

    let _server_conn = zbus::blocking::connection::Builder::session()
        .expect("session builder")
        .name("org.openuu.GnomeBridge")
        .expect("request bus name")
        .serve_at("/org/openuu/GnomeBridge", svc)
        .expect("serve_at")
        .build()
        .expect("start mock GnomeBridge D-Bus server");

    let client = WaylandGnomeBridge::connect().expect("connect WaylandGnomeBridge");
    let geom = client.monitor_geometry();
    assert_eq!((geom.width, geom.height), (2560, 1440));

    let (wins, mutter_ids) = client.list_windows().expect("list_windows");
    assert_eq!(wins.len(), 1);
    assert_eq!(wins[0].window_id, 1001);
    assert_eq!(wins[0].gtk_app_id, "org.gnome.Nautilus");
    assert_eq!(mutter_ids.get(&1001), Some(&4294968297u64));

    client.focus_window(1001);
    client.resize_window(1001, 800, 600);
    client.move_resize_window(1001, 50, 60, 700, 500);
    client.close_window(1001);

    let recorded = calls.lock().unwrap().clone();
    assert_eq!(
        recorded,
        vec![
            "focus:1001",
            "resize:1001:800x600",
            "moveresize:1001:50,60,700x500",
            "close:1001",
        ]
    );
}

#[test]
fn live_gtk4_im_multicontext_keyboard_routing_issue_49_e2e() {
    if std::env::var("OPENUU_RUN_LIVE_X11_E2E").unwrap_or_default() != "1" {
        eprintln!("Skipping live_gtk4_im_multicontext_keyboard_routing_issue_49_e2e (set OPENUU_RUN_LIVE_X11_E2E=1)");
        return;
    }

    use std::cell::RefCell;
    use std::rc::Rc;

    use gtk4::gdk;
    use gtk4::glib;
    use gtk4::prelude::*;
    use openuu_linux::client::key_router::{
        KeyInputRouter, KeyPressPlan, KeyReleasePlan, KeyWireEvent, LocalModifierState,
    };
    use openuu_linux::keycode::{MOD_CMD, MOD_CTRL};
    use openuu_linux::models::KeyboardInputMode;

    gtk4::init().expect("gtk4::init on live Xvfb display");

    let win = gtk4::Window::builder()
        .title("OpenUU-GTK4-Issue49-E2E")
        .default_width(420)
        .default_height(300)
        .build();
    let overlay = gtk4::Overlay::new();
    overlay.set_hexpand(true);
    overlay.set_vexpand(true);
    overlay.set_focusable(true);
    win.set_child(Some(&overlay));

    let im_ctx = gtk4::IMMulticontext::new();
    im_ctx.set_client_widget(Some(&overlay));

    let router = Rc::new(RefCell::new(KeyInputRouter::new(
        KeyboardInputMode::SmartIme,
    )));
    let commits: Rc<RefCell<Vec<String>>> = Rc::new(RefCell::new(Vec::new()));
    let key_events: Rc<RefCell<Vec<KeyWireEvent>>> = Rc::new(RefCell::new(Vec::new()));

    {
        let r = router.clone();
        let c = commits.clone();
        im_ctx.connect_commit(move |_, text| {
            if let Some(clean) = r.borrow().sanitize_ime_commit(text) {
                c.borrow_mut().push(clean);
            }
        });
    }

    let key_ctrl = gtk4::EventControllerKey::new();
    {
        let r = router.clone();
        let im = im_ctx.clone();
        let ke = key_events.clone();
        key_ctrl.connect_key_pressed(move |ctrl, _keyval, keycode, state| {
            let local_mods = LocalModifierState {
                shift: state.contains(gdk::ModifierType::SHIFT_MASK),
                ctrl: state.contains(gdk::ModifierType::CONTROL_MASK),
                alt: state.contains(gdk::ModifierType::ALT_MASK),
                super_meta: state.contains(gdk::ModifierType::SUPER_MASK)
                    || state.contains(gdk::ModifierType::META_MASK),
            };
            // Simulate controlling a macOS Host (`map_ctrl_to_mac_cmd = true`)
            let plan = r.borrow_mut().begin_key_press(777, keycode, local_mods, true);
            match plan {
                KeyPressPlan::Ignore => {}
                KeyPressPlan::SendPhysical(evts) => ke.borrow_mut().extend(evts),
                KeyPressPlan::FilterViaIme { fallback_candidate } => {
                    let consumed = ctrl
                        .current_event()
                        .is_some_and(|ev| im.filter_keypress(&ev));
                    if !consumed {
                        if let Some(cand) = fallback_candidate {
                            let evts = r.borrow_mut().complete_unconsumed_ime_press(keycode, cand);
                            ke.borrow_mut().extend(evts);
                        }
                    }
                }
            }
            glib::Propagation::Stop
        });
    }
    {
        let r = router.clone();
        let im = im_ctx.clone();
        let ke = key_events.clone();
        key_ctrl.connect_key_released(move |ctrl, _keyval, keycode, _state| {
            match r.borrow_mut().begin_key_release(keycode) {
                KeyReleasePlan::Ignore => {}
                KeyReleasePlan::SendPhysical(evt) => ke.borrow_mut().push(evt),
                KeyReleasePlan::FilterViaIme => {
                    if let Some(ev) = ctrl.current_event() {
                        let _ = im.filter_keypress(&ev);
                    }
                }
            }
        });
    }
    overlay.add_controller(key_ctrl);

    win.present();
    overlay.grab_focus();
    im_ctx.focus_in();

    let pump_gtk = |ms: u64| {
        let ctx = glib::MainContext::default();
        let until = Instant::now() + Duration::from_millis(ms);
        while Instant::now() < until {
            while ctx.iteration(false) {}
            std::thread::sleep(Duration::from_millis(10));
        }
    };
    pump_gtk(250);

    // Focus our real GTK4 window in X11 and inject real XTest hardware keystrokes!
    let x11 = X11HostBackend::connect().expect("connect X11HostBackend");
    let wins = x11.list_windows(&HashSet::new()).expect("list X11 windows");
    let gtk_xid = wins
        .iter()
        .find(|w| w.title.contains("OpenUU-GTK4-Issue49-E2E"))
        .map(|w| w.window_id)
        .expect("locate live GTK4 window on X11");
    x11.focus_and_unminimize_window(gtk_xid);
    if let Some((rx, ry)) = x11.window_point_to_root(gtk_xid, 100.0, 100.0) {
        x11.inject_mouse(rx, ry, 1, 0);
        x11.inject_mouse(rx, ry, 2, 0);
    }
    pump_gtk(150);

    // 1. Type ordinary physical ASCII keys: 'a' (cg=0), 'b' (cg=11), '1' (cg=18), Space (cg=49)
    for cg in [0u32, 11, 18, 49] {
        x11.inject_key(cg, true, 0);
        pump_gtk(30);
        x11.inject_key(cg, false, 0);
        pump_gtk(30);
    }

    // 2. Press physical Ctrl+C (`MOD_CTRL` on Linux X11 -> mapped to `MOD_CMD` for remote macOS!)
    x11.inject_key(8, true, MOD_CTRL);
    pump_gtk(30);
    x11.inject_key(8, false, MOD_CTRL);
    pump_gtk(30);

    // 3. Press physical Enter (`cg=36`)
    x11.inject_key(36, true, 0);
    pump_gtk(30);
    x11.inject_key(36, false, 0);
    pump_gtk(80);

    let committed_str: String = commits.borrow().concat();
    let recorded_keys = key_events.borrow().clone();

    eprintln!(
        "[E2E-Issue49] Real GTK4 IMMulticontext commits='{}', physical_key_events={:?}",
        committed_str, recorded_keys
    );

    // Depending on active GTK IM backend, each printable key is either committed once via IMMulticontext
    // (the standard GTK4 path that triggered #49) or, if unconsumed, forwarded once as Down+Up — NEVER lost or duplicated!
    assert_eq!(
        committed_str, "ab1 ",
        "GTK4 IMMulticontext must commit all single-character ASCII keys ('ab1 ')"
    );
    assert_eq!(
        recorded_keys,
        vec![
            KeyWireEvent {
                window_id: 777,
                cg_keycode: 8,
                is_down: true,
                is_repeat: false,
                modifiers: MOD_CMD,
            },
            KeyWireEvent {
                window_id: 777,
                cg_keycode: 8,
                is_down: false,
                is_repeat: false,
                modifiers: MOD_CMD,
            },
            KeyWireEvent {
                window_id: 777,
                cg_keycode: 36,
                is_down: true,
                is_repeat: false,
                modifiers: 0,
            },
            KeyWireEvent {
                window_id: 777,
                cg_keycode: 36,
                is_down: false,
                is_repeat: false,
                modifiers: 0,
            },
        ],
        "Only Ctrl+C (-> Cmd+C) and Enter may emit physical KeyEvents; zero duplicate ASCII keys and zero orphan KeyUps!"
    );

    im_ctx.reset();
    im_ctx.focus_out();
    im_ctx.set_client_widget(None::<&gtk4::Widget>);
    win.close();
    pump_gtk(50);
}
