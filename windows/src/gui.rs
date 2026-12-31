//! Tauri shell: the top dock, the drop-down panel, the hover tooltip and the tray icon.
//! Window placement and z-order use Win32 directly (physical pixels, never activating the dock).

use aimeter::dock;
use aimeter::engine::{Change, Engine};
use aimeter::model::Provider;
use aimeter::win;
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};
use tauri::image::Image;
use tauri::menu::{CheckMenuItem, Menu, MenuItem, PredefinedMenuItem, Submenu};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, Manager, RunEvent, WebviewUrl, WebviewWindow, WebviewWindowBuilder, WindowEvent, Wry};

const TASK_NAME: &str = "AI Meter";
const CACHED_PANEL_FLAG: &str = "--panel-cached";

struct TrayItems {
    show_dock: CheckMenuItem<Wry>,
    compact: CheckMenuItem<Wry>,
    standard: CheckMenuItem<Wry>,
    expanded: CheckMenuItem<Wry>,
    dock_modes: [CheckMenuItem<Wry>; 3],
    window_modes: [CheckMenuItem<Wry>; 3],
    autostart: CheckMenuItem<Wry>,
}

/// Dock styles in menu order, with their menu ids and labels.
const DOCK_MODES: [(&str, &str, &str); 3] = [
    ("minimal", "dock_minimal", "Minimal"),
    ("standard", "dock_standard", "Standard"),
    ("detailed", "dock_detailed", "Detailed"),
];

const WINDOW_MODES: [(&str, &str, &str); 3] = [
    ("manual", "dock_window_manual", "Manual position"),
    ("visible_ai", "dock_window_visible_ai", "When a native AI window is visible"),
    ("attach_ai", "dock_window_attach_ai", "Attach to a visible native AI window"),
];

fn window_mode_menu(app: &AppHandle, mode: &str) -> tauri::Result<(Submenu<Wry>, [CheckMenuItem<Wry>; 3])> {
    let [a, b, c] = WINDOW_MODES.map(|(value, id, label)| CheckMenuItem::with_id(app, id, label, true, value == mode, None::<&str>));
    let items = [a?, b?, c?];
    let menu = Submenu::with_items(app, "Dock visibility", true, &[&items[0], &items[1], &items[2]])?;
    Ok((menu, items))
}

#[derive(Default)]
struct Ui {
    /// Logical size the dock's page asked for.
    dock_size: (f64, f64),
    panel_size: (f64, f64),
    /// Last target monitor work area sent to the panel: logical width and height, and the
    /// height free beside the dock (where the panel opens).
    panel_work: Option<(f64, f64, f64)>,
    panel_visible: bool,
    /// Temporary visual check override, cleared when the panel closes.
    visual_density: Option<String>,
    last_panel_hide: Option<Instant>,
    /// Provider id and anchor (left, width) in dock page pixels.
    tip_anchor: Option<(String, f64, f64)>,
    tip_visible: bool,
    hidden_for_fullscreen: bool,
    /// Auto-show mode decided the cursor is not over an AI window.
    hidden_for_auto: bool,
    /// Whether the dock window was last shown or hidden by `sync_dock`.
    dock_shown: Option<bool>,
    window_target: Option<dock::NativeWindow>,
    /// Invalidates pending probes and queued moves across interactions, modes and size changes.
    placement_generation: u64,
    dragging: bool,
    autostart: bool,
    applied_show_dock: Option<bool>,
    applied_density: Option<String>,
    applied_dock_mode: Option<String>,
    applied_window_mode: Option<String>,
    tray_text: String,
    tray_meter: Option<aimeter::view::TrayMeter>,
    applied_light: Option<bool>,
}

struct AppState {
    engine: Arc<Engine>,
    ui: Mutex<Ui>,
    dirty: Mutex<(bool, bool)>,
    dirty_cv: Condvar,
    last_panel_sig: Mutex<Option<(u64, usize)>>,
    modal_dialog_open: AtomicBool,
    /// Held across a dock show/hide decision and its main-thread enqueue, so decisions made
    /// on different threads reach the main thread in the order they were made.
    dock_sync: Mutex<()>,
}

impl Ui {
    fn invalidate_placement(&mut self) { self.placement_generation = self.placement_generation.wrapping_add(1); }
}

impl AppState {
    fn ui(&self) -> std::sync::MutexGuard<'_, Ui> {
        self.ui.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn mark_dirty(&self, state_dirty: bool, activity_dirty: bool) {
        let mut flags = self.dirty.lock().unwrap_or_else(|p| p.into_inner());
        flags.0 |= state_dirty;
        flags.1 |= activity_dirty;
        self.dirty_cv.notify_one();
    }
}

fn bytes_sig(bytes: &[u8]) -> (u64, usize) {
    let mut hash = 0xcbf29ce484222325_u64;
    for &b in bytes {
        hash = (hash ^ b as u64).wrapping_mul(0x100000001b3);
    }
    (hash, bytes.len())
}

fn dock_state_from_view(view: &Value) -> Value {
    json!({
        "theme": view["theme"],
        "settings": {
            "dock_mode": view["settings"]["dock_mode"],
            "ring_only": view["settings"]["ring_only"],
            "pinned": view["settings"]["pinned"],
            "panel_opacity": view["settings"]["panel_opacity"],
        },
        "dock": view["dock"],
        "refreshing": view["refreshing"],
        "badge": view["badge"],
    })
}

fn hwnd(window: &WebviewWindow) -> Option<isize> {
    #[cfg(windows)]
    {
        window.hwnd().ok().map(|h| h.0 as isize)
    }
    #[cfg(not(windows))]
    {
        let _ = window;
        None
    }
}

fn raw(h: isize) -> win::HWND {
    h as win::HWND
}

// MARK: Layout

/// The saved dock place, or the pre-0.7 top-edge offset migrated onto the primary monitor.
fn saved_place(app: &AppHandle, monitors: &[win::Monitor]) -> dock::DockPlace {
    let state = app.state::<AppState>();
    let engine = state.engine.lock();
    let settings = &engine.settings;
    settings.dock_place.clone().unwrap_or_else(|| {
        let primary = monitors.iter().find(|m| m.primary).or(monitors.first()).map(|m| m.name.as_str()).unwrap_or("");
        dock::migrate(settings.dock_offset, primary)
    })
}

fn pointer_over_dock(app: &AppHandle) -> bool {
    dock_rect(app).map(|r| {
        let (x, y) = win::cursor_pos();
        x >= r.left && x < r.right && y >= r.top && y < r.bottom
    }).unwrap_or(false)
}

fn placement_guard(app: &AppHandle) -> dock::PlacementGuard {
    let pointer = pointer_over_dock(app);
    let state = app.state::<AppState>();
    let engine = state.engine.lock();
    let ui = state.ui();
    guard_for(&engine.settings, &ui, pointer)
}

fn guard_for(settings: &aimeter::settings::Settings, ui: &Ui, pointer: bool) -> dock::PlacementGuard {
    dock::PlacementGuard { generation: ui.placement_generation, mode: settings.dock_window_mode.clone(),
        show_dock: settings.show_dock, dragging: ui.dragging,
        held: ui.panel_visible || ui.tip_visible || ui.dragging || settings.pinned || pointer,
        target: ui.window_target.as_ref().map(|t| (t.id, t.rect)) }
}

/// Queue a generation-checked layout; calculate geometry only when the main queue receives it.
fn place_dock(app: &AppHandle) {
    let queued = placement_guard(app);
    if !queued.can_apply(&queued) { return; }
    let handle = app.clone();
    app.run_on_main_thread(move || {
        // Compute from fresh state on the main queue, then revalidate just before Win32 applies it.
        if !queued.can_apply(&placement_guard(&handle)) { return; }
        let state = handle.state::<AppState>();
        let Some(h) = handle.get_webview_window("dock").and_then(|d| hwnd(&d)) else { return };
        let (width, height) = state.ui().dock_size;
        if width <= 0.0 { return; }
        let monitors = win::monitors();
        let attached = if queued.mode == "attach_ai" {
            if let Some((id, expected)) = queued.target {
                if win::native_window_bounds(raw(id)) != Some(expected) { return; }
                dock::attach_frame(expected, &monitors, (width, height))
            } else { None }
        } else { None };
        let rect = attached.or_else(|| dock::restore(&saved_place(&handle, &monitors), &monitors, (width, height)).map(|(r, _)| r));
        let Some(rect) = rect else { return };
        if !queued.can_apply(&placement_guard(&handle)) || win::window_rect(raw(h)) == rect { return; }
        win::place_across(raw(h), rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top);
    }).ok();
}

/// The dock's window rect, shown or not (a hidden dock keeps its place).
fn dock_frame(app: &AppHandle) -> Option<win::RECT> {
    let dock = app.get_webview_window("dock")?;
    let h = hwnd(&dock)?;
    Some(win::window_rect(raw(h)))
}

/// The dock's window rect while it is shown.
fn dock_rect(app: &AppHandle) -> Option<win::RECT> {
    let dock = app.get_webview_window("dock")?;
    let h = hwnd(&dock)?;
    win::is_visible(raw(h)).then(|| win::window_rect(raw(h)))
}

/// The monitor under a rect's centre, else the primary.
fn monitor_of<'a>(rect: Option<win::RECT>, monitors: &'a [win::Monitor]) -> Option<&'a win::Monitor> {
    rect.and_then(|r| dock::monitor_at((r.left + r.right) / 2, (r.top + r.bottom) / 2, monitors)).or_else(|| monitors.iter().find(|m| m.primary)).or(monitors.first())
}

/// Centres the panel on the dock, below it when the dock is in the upper half of its monitor
/// and above it otherwise, inside that monitor's work area.
fn place_panel(app: &AppHandle) {
    let state = app.state::<AppState>();
    let Some(panel) = app.get_webview_window("panel") else { return };
    let Some(h) = hwnd(&panel) else { return };
    let monitors = win::monitors();
    let dock = dock_frame(app);
    let Some(monitor) = monitor_of(dock, &monitors) else { return };
    let (work, scale) = (monitor.work, monitor.scale);
    let margin = (8.0 * scale).round() as i32;
    let below = dock.map(|d| dock::opens_below(d, work)).unwrap_or(true);
    // Horizontal centre and the vertical span the panel may use.
    let (centre, lo, hi) = match dock {
        Some(d) if below => ((d.left + d.right) / 2, d.bottom + margin, work.bottom - margin),
        Some(d) => ((d.left + d.right) / 2, work.top + margin, d.top - margin),
        None => ((work.left + work.right) / 2, work.top + margin, work.bottom - margin),
    };
    // The page sizes each density from this monitor's work area (logical pixels, so DPI-aware).
    let target = dock::panel_work(work, scale, lo, hi);
    let ((width, height), work_changed) = {
        let mut ui = state.ui();
        let changed = ui.panel_work != Some(target);
        ui.panel_work = Some(target);
        (ui.panel_size, changed)
    };
    if work_changed {
        let _ = panel.emit("panel-work", json!({"width": target.0, "height": target.1, "span": target.2}));
    }
    // The page needs its target area even before its first fit request.
    if width <= 0.0 {
        return;
    }
    let w = ((width * scale).round() as i32).min(work.right - work.left - 2 * margin).max(1);
    let hgt = ((height * scale).round() as i32).min(hi - lo).max(1);
    let top = if below { lo } else { hi - hgt };
    let x = (centre - w / 2).clamp(work.left + margin, (work.right - margin - w).max(work.left + margin));
    app.run_on_main_thread(move || win::place_across(raw(h), x, top, w, hgt)).ok();
}

fn place_tip(app: &AppHandle, width: f64, height: f64) {
    let state = app.state::<AppState>();
    let Some(tip) = app.get_webview_window("tip") else { return };
    let Some(h) = hwnd(&tip) else { return };
    let Some((_, left, anchor_width)) = state.ui().tip_anchor.clone() else { return };
    let Some(dock) = dock_rect(app) else { return };
    let monitors = win::monitors();
    let Some(monitor) = monitor_of(Some(dock), &monitors) else { return };
    let (work, scale) = (monitor.work, monitor.scale);
    let (w, hgt) = ((width * scale).round() as i32, (height * scale).round() as i32);
    let centre = dock.left + ((left + anchor_width / 2.0) * scale).round() as i32;
    let margin = (6.0 * scale).round() as i32;
    let x = (centre - w / 2).clamp(work.left + margin, (work.right - margin - w).max(work.left + margin));
    let y = if dock::opens_below(dock, work) { dock.bottom + margin } else { dock.top - margin - hgt };
    app.run_on_main_thread(move || {
        win::place_across(raw(h), x, y, w, hgt);
        win::show_no_activate(raw(h));
    })
    .ok();
    { let mut ui = state.ui(); if !ui.tip_visible { ui.invalidate_placement(); } ui.tip_visible = true; }
}

fn hide_tip(app: &AppHandle) {
    let state = app.state::<AppState>();
    {
        let mut ui = state.ui();
        if ui.tip_anchor.is_some() || ui.tip_visible { ui.invalidate_placement(); }
        ui.tip_anchor = None;
        ui.tip_visible = false;
    }
    if let Some(h) = app.get_webview_window("tip").and_then(|t| hwnd(&t)) {
        app.run_on_main_thread(move || win::hide(raw(h))).ok();
    }
}

fn show_panel(app: &AppHandle) {
    present_panel(app, None);
    app.state::<AppState>().engine.tick(false);
}

/// Open and render the current view without asking the provider scheduler for a refresh.
fn present_panel(app: &AppHandle, visual_density: Option<String>) {
    let state = app.state::<AppState>();
    hide_tip(app);
    {
        let mut ui = state.ui();
        if !ui.panel_visible { ui.invalidate_placement(); }
        ui.panel_visible = true;
        ui.visual_density = visual_density;
    }
    sync_dock(app);
    place_panel(app);
    if let Some(panel) = app.get_webview_window("panel") {
        let fresh = build_view(&state, &state.engine.state_copy());
        if let Ok(bytes) = serde_json::to_vec(&fresh) {
            *state.last_panel_sig.lock().unwrap_or_else(|p| p.into_inner()) = Some(bytes_sig(&bytes));
        }
        let _ = panel.emit("state", &fresh);
        // Win32 show/hide keeps tao from re-applying its caption styles.
        if let Some(h) = hwnd(&panel) {
            app.run_on_main_thread(move || win::show_activate(raw(h))).ok();
        }
        let _ = panel.emit("panel-shown", ());
    }
    state.mark_dirty(true, false);
}

fn hide_panel(app: &AppHandle) {
    let state = app.state::<AppState>();
    {
        let mut ui = state.ui();
        if !ui.panel_visible {
            return;
        }
        ui.invalidate_placement();
        ui.panel_visible = false;
        ui.visual_density = None;
        ui.last_panel_hide = Some(Instant::now());
    }
    *state.last_panel_sig.lock().unwrap_or_else(|p| p.into_inner()) = None;
    if let Some(panel) = app.get_webview_window("panel") {
        let _ = panel.emit("panel-hidden", ());
        if let Some(h) = hwnd(&panel) {
            app.run_on_main_thread(move || win::hide(raw(h))).ok();
        }
    }
    state.mark_dirty(true, false);
}

fn panel_window_visible(app: &AppHandle) -> bool {
    app.get_webview_window("panel").and_then(|p| hwnd(&p)).map(|h| win::is_visible(raw(h))).unwrap_or(false)
}

/// Closes the panel unless it has focus (a focused panel closes on its own next blur).
fn hide_panel_unless_focused(app: &AppHandle) {
    let focused = app.get_webview_window("panel").and_then(|p| hwnd(&p)).map(|h| win::is_foreground(raw(h))).unwrap_or(false);
    if !focused {
        hide_panel(app);
    }
}

fn toggle_panel_now(app: &AppHandle) {
    let state = app.state::<AppState>();
    let (flagged, just_hidden) = {
        let ui = state.ui();
        (ui.panel_visible, ui.last_panel_hide.map(|t| t.elapsed() < Duration::from_millis(300)).unwrap_or(false))
    };
    // The flag can outlive a panel that Windows hid without a blur event; trust the window,
    // or every later click on the dock lands out of phase (first click closes, second opens).
    let visible = flagged && panel_window_visible(app);
    if flagged && !visible {
        {
            let mut ui = state.ui();
            ui.invalidate_placement();
            ui.panel_visible = false;
            ui.visual_density = None;
        }
        *state.last_panel_sig.lock().unwrap_or_else(|p| p.into_inner()) = None;
        let _ = app.emit_to("panel", "panel-hidden", ());
    }
    if visible {
        hide_panel(app);
    } else if !just_hidden {
        // A click on the dock first blurs the open panel; that click means "close", not "reopen".
        show_panel(app);
    }
}

fn set_dock_visible(app: &AppHandle, visible: bool) {
    let Some(h) = app.get_webview_window("dock").and_then(|d| hwnd(&d)) else { return };
    if visible {
        place_dock(app);
        app.run_on_main_thread(move || {
            win::show_no_activate(raw(h));
            win::set_topmost(raw(h));
        })
        .ok();
    } else {
        hide_tip(app);
        app.run_on_main_thread(move || win::hide(raw(h))).ok();
    }
}

/// Shows or hides the dock from the three reasons it can be hidden: the user hid it, a
/// fullscreen app, or auto-show mode with the cursor away from AI windows.
fn sync_dock(app: &AppHandle) {
    let state = app.state::<AppState>();
    let _ordered = state.dock_sync.lock().unwrap_or_else(|p| p.into_inner());
    let pointer = pointer_over_dock(app);
    let (show_dock, auto, mode, pinned) = {
        let settings = &state.engine.lock().settings;
        (settings.show_dock, settings.dock_auto_show, settings.dock_window_mode.clone(), settings.pinned)
    };
    let want = {
        let mut ui = state.ui();
        let held = ui.panel_visible || ui.dragging || ui.tip_visible || pinned || pointer;
        let contextual = dock::native_mode_visible(show_dock, &mode, held, ui.window_target.is_some());
        let want = contextual && !ui.hidden_for_fullscreen && !(mode == "manual" && auto && ui.hidden_for_auto);
        if ui.dock_shown == Some(want) {
            return;
        }
        ui.dock_shown = Some(want);
        want
    };
    set_dock_visible(app, want);
}

// MARK: Start at login (Scheduled Task)

fn schtasks(args: &[&str]) -> Option<String> {
    let mut command = aimeter::util::hidden_command("schtasks.exe");
    command.args(args);
    let output = aimeter::util::output_with_timeout(command, Duration::from_secs(15))?;
    output.status.success().then(|| String::from_utf8_lossy(&output.stdout).into_owned())
}

/// Reads the task definition as XML (not localised display text): a task exists and its
/// `<Settings><Enabled>` is not false.
fn autostart_enabled() -> bool {
    match schtasks(&["/Query", "/TN", TASK_NAME, "/XML"]) {
        Some(xml) => task_enabled_from_xml(&xml),
        None => false,
    }
}

fn task_enabled_from_xml(xml: &str) -> bool {
    let compact: String = xml.chars().filter(|c| !c.is_whitespace()).collect();
    let Some(settings) = compact.find("<Settings>").map(|i| &compact[i..]) else { return true };
    let end = settings.find("</Settings>").unwrap_or(settings.len());
    !settings[..end].contains("<Enabled>false</Enabled>")
}

fn set_autostart(enabled: bool) -> bool {
    if schtasks(&["/Query", "/TN", TASK_NAME]).is_some() {
        return schtasks(&["/Change", "/TN", TASK_NAME, if enabled { "/ENABLE" } else { "/DISABLE" }]).is_some();
    }
    if !enabled {
        return true;
    }
    let exe = std::env::current_exe().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default();
    let action = format!("\"{exe}\"");
    schtasks(&["/Create", "/TN", TASK_NAME, "/TR", &action, "/SC", "ONLOGON", "/RL", "LIMITED", "/IT", "/F"]).is_some()
}

// MARK: Tray

/// The 32×32 tray ring (drawn by `view::tray_rgba`, where it is tested).
fn tray_image(meter: &aimeter::view::TrayMeter, light_taskbar: bool) -> Image<'static> {
    Image::new_owned(aimeter::view::tray_rgba(meter, light_taskbar), 32, 32)
}

fn build_tray(app: &AppHandle) -> tauri::Result<()> {
    let state = app.state::<AppState>();
    let (show, density, dock_mode, window_mode) = {
        let engine = state.engine.lock();
        (engine.settings.show_dock, engine.settings.density.clone(), engine.settings.dock_mode.clone(), engine.settings.dock_window_mode.clone())
    };
    let autostart = state.ui().autostart;
    let open = MenuItem::with_id(app, "open", "Open panel", true, None::<&str>)?;
    let show_dock = CheckMenuItem::with_id(app, "show_dock", "Show dock", true, show, None::<&str>)?;
    let compact = CheckMenuItem::with_id(app, "density_compact", "Compact", true, density == "compact", None::<&str>)?;
    let standard = CheckMenuItem::with_id(app, "density_standard", "Standard", true, density == "standard", None::<&str>)?;
    let expanded = CheckMenuItem::with_id(app, "density_expanded", "Expanded", true, density == "expanded", None::<&str>)?;
    let density_menu = Submenu::with_items(app, "Density", true, &[&compact, &standard, &expanded])?;
    let [minimal, dock_standard, detailed] = DOCK_MODES.map(|(mode, id, label)| CheckMenuItem::with_id(app, id, label, true, dock_mode == mode, None::<&str>));
    let dock_modes = [minimal?, dock_standard?, detailed?];
    let style_menu = Submenu::with_items(app, "Dock style", true, &[&dock_modes[0], &dock_modes[1], &dock_modes[2]])?;
    let (window_menu, window_modes) = window_mode_menu(app, &window_mode)?;
    let autostart_item = CheckMenuItem::with_id(app, "autostart", "Start at login", true, autostart, None::<&str>)?;
    let refresh = MenuItem::with_id(app, "refresh", "Refresh now", true, None::<&str>)?;
    let quit = MenuItem::with_id(app, "quit", "Quit AI Meter", true, None::<&str>)?;
    let menu = Menu::with_items(app, &[
        &open, &show_dock, &style_menu, &window_menu, &density_menu, &autostart_item,
        &PredefinedMenuItem::separator(app)?, &refresh,
        &PredefinedMenuItem::separator(app)?, &quit,
    ])?;
    app.manage(TrayItems { show_dock, compact, standard, expanded, dock_modes, window_modes, autostart: autostart_item });
    TrayIconBuilder::with_id("main")
        .icon(tray_image(&Default::default(), win::system_light_theme()))
        .tooltip("AI Meter")
        .menu(&menu)
        .show_menu_on_left_click(false)
        .on_menu_event(|app, event| handle_menu(app, event.id().as_ref()))
        .on_tray_icon_event(|tray, event| {
            if let TrayIconEvent::Click { button: MouseButton::Left, button_state: MouseButtonState::Up, .. } = event {
                toggle_panel_now(tray.app_handle());
            }
        })
        .build(app)?;
    Ok(())
}

fn handle_menu(app: &AppHandle, id: &str) {
    let state = app.state::<AppState>();
    match id {
        "open" => show_panel(app),
        "show_dock" => {
            let show = !state.engine.lock().settings.show_dock;
            set_dock_enabled(app, show);
        }
        "density_compact" | "density_standard" | "density_expanded" => {
            let density = id.trim_start_matches("density_").to_string();
            state.engine.update_settings(|s| s.density = density);
        }
        "dock_minimal" | "dock_standard" | "dock_detailed" => {
            let mode = id.trim_start_matches("dock_").to_string();
            state.engine.update_settings(|s| s.dock_mode = mode);
        }
        "dock_window_manual" | "dock_window_visible_ai" | "dock_window_attach_ai" => {
            set_window_mode(app, id.trim_start_matches("dock_window_"));
        }
        "dock_auto_show" => {
            let on = !state.engine.lock().settings.dock_auto_show;
            set_auto_show(app, on);
        }
        "autostart" => {
            let wanted = !state.ui().autostart;
            let engine = state.engine.clone();
            let handle = app.clone();
            std::thread::spawn(move || {
                set_autostart(wanted);
                let actual = autostart_enabled();
                handle.state::<AppState>().ui().autostart = actual;
                if let Some(items) = handle.try_state::<TrayItems>() {
                    let _ = items.autostart.set_checked(actual);
                }
                engine.notify(Change::State);
            });
        }
        "refresh" => state.engine.tick(true),
        "ring_only" => {
            let on = !state.engine.lock().settings.ring_only;
            state.engine.update_settings(|s| s.ring_only = on);
        }
        "hide_dock" => set_dock_enabled(app, false),
        "settings" => {
            let _ = app.emit_to("panel", "show-settings", ());
            show_panel(app);
        }
        "quit" => quit_app(app, QUIT_TRAY),
        _ => {}
    }
}

// MARK: Lifecycle record

// Where an explicit quit came from. A quit exits with code 0 and logs no panic, so without this
// line app.log cannot tell it apart from the process being killed.
const QUIT_TRAY: &str = "tray menu";
const QUIT_PANEL: &str = "panel Quit button";
const QUIT_FLAG: &str = "--quit from another launch";

fn quit_app(app: &AppHandle, source: &str) {
    aimeter::util::log(&quit_line(std::process::id(), source));
    app.exit(0);
}

fn quit_line(pid: u32, source: &str) -> String {
    format!("quit pid {pid} requested by {source}")
}

/// Flag names only: a value after a flag (a provider name, a density) never reaches app.log.
fn start_line(pid: u32, version: &str, args: &[String]) -> String {
    let flags: Vec<&str> = args.iter().skip(1).map(String::as_str).filter(|a| a.starts_with("--")).collect();
    let flags = if flags.is_empty() { "(no flags)".to_string() } else { flags.join(" ") };
    format!("start pid {pid} v{version} {flags}")
}

// MARK: Commands

/// Builds the display model without holding either the engine or the UI lock.
fn build_view(state: &AppState, copy: &aimeter::engine::State) -> Value {
    let (extra, visual_density) = {
        let ui = state.ui();
        let work = ui.panel_work.map(|(width, height, span)| json!({"width": width, "height": height, "span": span}));
        (json!({"autostart": ui.autostart, "panel_visible": ui.panel_visible, "panel_work": work}), ui.visual_density.clone())
    };
    aimeter::visual_check::view_for_density(copy, &extra, visual_density)
}

// Commands that build documents are async so they run off the UI thread.

#[tauri::command]
async fn get_view(app: AppHandle) -> Value {
    let state = app.state::<AppState>();
    build_view(&state, &state.engine.state_copy())
}

#[tauri::command]
async fn get_activity(app: AppHandle) -> Value {
    let copy = app.state::<AppState>().engine.state_copy();
    aimeter::view::activity_view(&copy)
}

#[tauri::command]
async fn get_usage_tracking(app: AppHandle) -> Value {
    let copy = app.state::<AppState>().engine.state_copy();
    tauri::async_runtime::spawn_blocking(move || aimeter::usage_tracking::view(&copy))
        .await
        .unwrap_or_else(|_| json!({
            "schema": "ai-meter.usage-tracking/1",
            "rows": [],
            "statuses": [],
            "warning": "Could not load usage sources.",
        }))
}

#[tauri::command]
async fn quota_history(
    app: AppHandle, window: WebviewWindow, request: aimeter::quota_archive::Request,
) -> Result<Value, String> {
    if window.label() != "panel" { return Err("Open the panel to inspect quota history.".into()); }
    let copy = app.state::<AppState>().engine.state_copy();
    tauri::async_runtime::spawn_blocking(move || aimeter::quota_archive::display(&copy, request))
        .await.map_err(|_| "Could not open quota history.")?
}

/// A native picker supplies the path; parsing, validation and durable publication run off the UI thread.
#[tauri::command]
async fn import_usage_report(app: AppHandle, window: WebviewWindow) -> Value {
    static BUSY: AtomicBool = AtomicBool::new(false);
    if window.label() != "panel" { return json!({"state":"error","message":"Open the panel to import usage metadata."}); }
    if BUSY.compare_exchange(false,true,Ordering::SeqCst,Ordering::SeqCst).is_err() {
        return json!({"state":"error","message":"A usage import is already open."});
    }
    let owner = hwnd(&window).unwrap_or(0);
    let app_state = app.state::<AppState>();
    let engine = app_state.engine.clone();
    app_state.modal_dialog_open.store(true, Ordering::SeqCst);
    let result = tauri::async_runtime::spawn_blocking(move || {
        match win::select_usage_report(owner) {
            Ok(None) => json!({"state":"cancelled","message":"Import cancelled."}),
            Err(message) => json!({"state":"error","message":message}),
            Ok(Some(path)) => match engine.import_usage_report_path(&path) {
                Ok(()) => json!({"state":"imported","message":"Usage metadata imported. Reports remain independent."}),
                Err(message) => json!({"state":"error","message":message}),
            },
        }
    }).await.unwrap_or_else(|_|json!({"state":"error","message":"Usage import could not finish. Previous reports were kept."}));
    app.state::<AppState>().modal_dialog_open.store(false, Ordering::SeqCst);
    BUSY.store(false,Ordering::SeqCst);
    result
}

#[tauri::command]
fn fit(app: AppHandle, window: WebviewWindow, width: f64, height: f64) {
    let state = app.state::<AppState>();
    match window.label() {
        "dock" => {
            { let mut ui = state.ui(); if ui.dock_size != (width, height) { ui.invalidate_placement(); } ui.dock_size = (width, height); }
            place_dock(&app);
            if state.ui().panel_visible {
                place_panel(&app);
            }
        }
        "panel" => {
            state.ui().panel_size = (width, height);
            place_panel(&app);
        }
        "tip" => {
            if state.ui().tip_anchor.is_some() {
                place_tip(&app, width, height);
            }
        }
        _ => {}
    }
}

/// The dock's right-click menu, as on macOS. Built per click so its check marks are current;
/// choices arrive through the shared menu handler (`handle_menu`).
#[tauri::command]
fn dock_menu(app: AppHandle, window: WebviewWindow) {
    let state = app.state::<AppState>();
    let (density, ring_only, dock_mode, auto_show, window_mode) = {
        let engine = state.engine.lock();
        let s = &engine.settings;
        (s.density.clone(), s.ring_only, s.dock_mode.clone(), s.dock_auto_show, s.dock_window_mode.clone())
    };
    let check = |id: &str, label: &str, on: bool| CheckMenuItem::with_id(&app, id, label, true, on, None::<&str>);
    let item = |id: &str, label: &str| MenuItem::with_id(&app, id, label, true, None::<&str>);
    let menu = (|| {
        let compact = check("density_compact", "Compact", density == "compact")?;
        let standard = check("density_standard", "Standard", density == "standard")?;
        let expanded = check("density_expanded", "Expanded", density == "expanded")?;
        let density_menu = Submenu::with_items(&app, "Density", true, &[&compact, &standard, &expanded])?;
        let [minimal, dock_standard, detailed] = DOCK_MODES.map(|(mode, id, label)| check(id, label, dock_mode == mode));
        let (minimal, dock_standard, detailed) = (minimal?, dock_standard?, detailed?);
        let style_menu = Submenu::with_items(&app, "Dock style", true, &[&minimal, &dock_standard, &detailed])?;
        let ring = check("ring_only", "Ring only", ring_only)?;
        let auto_enabled = !["visible_ai", "attach_ai"].contains(&window_mode.as_str());
        let auto = CheckMenuItem::with_id(&app, "dock_auto_show", "Pointer over AI apps (manual mode)", auto_enabled, auto_show, None::<&str>)?;
        let (window_menu, _window_items) = window_mode_menu(&app, &window_mode)?;
        let (refresh, settings, hide) = (item("refresh", "Refresh now")?, item("settings", "Settings…")?, item("hide_dock", "Hide dock")?);
        let (sep1, sep2) = (PredefinedMenuItem::separator(&app)?, PredefinedMenuItem::separator(&app)?);
        Menu::with_items(&app, &[&style_menu, &ring, &window_menu, &auto, &density_menu, &sep1, &refresh, &settings, &sep2, &hide])
    })();
    if let Ok(menu) = menu {
        let _ = window.popup_menu(&menu);
    }
}

#[tauri::command]
fn toggle_panel(app: AppHandle) {
    toggle_panel_now(&app);
}

#[tauri::command]
fn open_panel(app: AppHandle) {
    if !panel_window_visible(&app) {
        show_panel(&app);
    }
}

#[tauri::command]
fn close_panel(app: AppHandle) {
    hide_panel(&app);
}

#[tauri::command]
async fn refresh(app: AppHandle) {
    app.state::<AppState>().engine.tick(true);
}

#[tauri::command]
async fn refresh_updates(app: AppHandle) {
    app.state::<AppState>().engine.refresh_updates();
}

#[tauri::command]
async fn fix(app: AppHandle, provider: String) {
    if let Some(provider) = Provider::from_id(&provider) {
        app.state::<AppState>().engine.perform_fix(provider);
    }
}

#[tauri::command]
async fn renew_login(app: AppHandle, dir: String, generation: String) {
    app.state::<AppState>().engine.renew_login(&dir, &generation);
}

#[tauri::command]
async fn set_up_login(app: AppHandle, generation: String) {
    app.state::<AppState>().engine.set_up_desktop_login(&generation);
}

#[tauri::command]
fn open_url(url: String) {
    if url.starts_with("https://") && !url.contains(char::is_whitespace) {
        win::shell_open(&url);
    }
}

#[tauri::command]
fn open_data_folder() {
    let dir = aimeter::util::app_data_dir();
    let _ = std::fs::create_dir_all(&dir);
    win::shell_open(&dir.to_string_lossy());
}

/// Page errors, for diagnosis (no account data is passed here).
#[tauri::command]
fn ui_log(window: WebviewWindow, message: String) {
    let text: String = message.chars().take(600).collect();
    aimeter::util::log(&format!("[{}] {}", window.label(), text));
}

#[tauri::command]
fn quit(app: AppHandle) {
    quit_app(&app, QUIT_PANEL);
}

#[tauri::command]
async fn calibration_action(window: WebviewWindow, app: AppHandle, provider: aimeter::model::Provider,
                            action: String, target: Option<String>) -> Result<(), String> {
    if window.label() != "panel" { return Err("Calibration is configured in the panel.".into()); }
    let engine = app.state::<AppState>().engine.clone();
    tauri::async_runtime::spawn_blocking(move || engine.calibration_action(provider, &action, target.as_deref()))
        .await.map_err(|_| "Calibration action could not finish".to_string())?
}

#[tauri::command]
async fn set_account_category(window: WebviewWindow, app: AppHandle, token: String,
                              category: aimeter::settings::AccountCategory) -> Result<(), String> {
    if window.label() != "panel" { return Err("Account categories are edited in the panel.".into()); }
    app.state::<AppState>().engine.set_account_category(&token, category)
}

#[tauri::command]
async fn set_setting(app: AppHandle, key: String, value: Value) {
    let engine = app.state::<AppState>().engine.clone();
    match key.as_str() {
        "density" => {
            if let Some(v) = value.as_str().filter(|v| aimeter::settings::Settings::density_valid(v)) {
                let v = v.to_string();
                engine.update_settings(|s| s.density = v);
            }
        }
        "pinned" => {
            let pinned = value.as_bool().unwrap_or(false);
            app.state::<AppState>().ui().invalidate_placement();
            engine.update_settings(|s| s.pinned = pinned);
            // Pinning opens the panel; unpinning from the dock closes it, because a panel
            // without focus never gets the blur that would otherwise close it.
            if pinned && !panel_window_visible(&app) {
                show_panel(&app);
            } else if !pinned {
                hide_panel_unless_focused(&app);
            }
        }
        "show_dock" => set_dock_enabled(&app, value.as_bool().unwrap_or(true)),
        "hide_emails" => engine.update_settings(|s| s.hide_emails = value.as_bool().unwrap_or(false)),
        "sync_enabled" => engine.update_settings(|s| s.sync_enabled = value.as_bool().unwrap_or(true)),
        "hide_over_fullscreen" => engine.update_settings(|s| s.hide_over_fullscreen = value.as_bool().unwrap_or(true)),
        "reset_alerts" => engine.update_settings(|s| s.reset_alerts = value.as_bool().unwrap_or(true)),
        "ring_only" => engine.update_settings(|s| s.ring_only = value.as_bool().unwrap_or(false)),
        "dock_mode" => {
            if let Some(v) = value.as_str().filter(|v| aimeter::settings::Settings::dock_mode_valid(v)) {
                let v = v.to_string();
                engine.update_settings(|s| s.dock_mode = v);
            }
        }
        "panel_opacity" => {
            if let Some(value) = value.as_f64() {
                let opacity = aimeter::settings::Settings::clamp_panel_opacity(value);
                if engine.lock().settings.panel_opacity != opacity {
                    engine.update_settings(|s| s.panel_opacity = opacity);
                }
            }
        }
        "show_activity" => engine.update_settings(|s| s.show_activity = value.as_bool().unwrap_or(true)),
        "dock_auto_show" => set_auto_show(&app, value.as_bool().unwrap_or(false)),
        "dock_window_mode" => {
            if let Some(mode) = value.as_str().filter(|v| aimeter::settings::Settings::dock_window_mode_valid(v)) {
                set_window_mode(&app, mode);
            }
        }
        "chart" => {
            let pref = value.get("key").and_then(Value::as_str).zip(value.get("value").and_then(Value::as_str));
            if let Some((key, v)) = pref.filter(|(k, v)| aimeter::settings::Settings::chart_pref_valid(k, v)) {
                let (key, v) = (key.to_string(), v.to_string());
                engine.update_settings(|s| {
                    s.charts.insert(key, v);
                });
            }
        }
        "work_type" => {
            if let Some(v) = value.as_str().filter(|v| aimeter::routing::WORK_TYPES.iter().any(|(id, _)| id == v)) {
                let v = v.to_string();
                engine.update_settings(|s| s.work_type = v);
            }
        }
        "activity_scope" => {
            if let Some(v) = value.as_str().filter(|v| matches!(*v, "all" | "codex" | "claude" | "cursor")) {
                let v = v.to_string();
                engine.update_settings(|s| s.activity_scope = v);
            }
        }
        "activity_devices" => {
            if let Some(v) = value.as_str().filter(|v| aimeter::settings::Settings::activity_devices_valid(v)) {
                let v = if v == "this" { "local".into() } else { v.to_string() };
                engine.update_settings(|s| s.activity_devices = v);
            }
        }
        "activity_range" => {
            if let Some(v) = value.as_i64().filter(|v| [0, 7, 30, 90].contains(v)) {
                engine.update_settings(|s| s.activity_range = v);
            }
        }
        "provider" => {
            let id = value.get("id").and_then(Value::as_str).and_then(Provider::from_id);
            let on = value.get("enabled").and_then(Value::as_bool).unwrap_or(true);
            if let Some(provider) = id {
                engine.update_settings(|s| {
                    let mut list = s.enabled_providers();
                    list.retain(|p| *p != provider);
                    if on {
                        list.push(provider);
                    }
                    list.sort();
                    s.enabled = Some(list);
                });
                engine.tick(false);
            }
        }
        "autostart" => {
            let wanted = value.as_bool().unwrap_or(true);
            let handle = app.clone();
            std::thread::spawn(move || {
                set_autostart(wanted);
                let actual = autostart_enabled();
                handle.state::<AppState>().ui().autostart = actual;
                if let Some(items) = handle.try_state::<TrayItems>() {
                    let _ = items.autostart.set_checked(actual);
                }
                engine.notify(Change::State);
            });
        }
        _ => {}
    }
}

fn set_dock_enabled(app: &AppHandle, show: bool) {
    let state = app.state::<AppState>();
    {
        let mut ui = state.ui();
        ui.invalidate_placement();
        ui.window_target = None;
    }
    state.engine.update_settings(|s| s.show_dock = show);
    sync_dock(app);
}

/// Turns "Show dock only over AI apps" on or off. Starts from "shown" (on: the poller hides the
/// dock once the cursor has been away; off: the dock comes back) and undoes any page fade.
fn set_auto_show(app: &AppHandle, on: bool) {
    let state = app.state::<AppState>();
    { let mut ui = state.ui(); ui.invalidate_placement(); ui.hidden_for_auto = false; }
    state.engine.update_settings(|s| s.dock_auto_show = on);
    sync_dock(app);
    let _ = app.emit_to("dock", "dock-auto", json!({"shown": true}));
}

/// Mode switches restore the saved free position; automatic attachment never persists coordinates.
fn set_window_mode(app: &AppHandle, mode: &str) {
    if !aimeter::settings::Settings::dock_window_mode_valid(mode) { return; }
    let state = app.state::<AppState>();
    if state.engine.lock().settings.dock_window_mode == mode { return; }
    state.ui().invalidate_placement();
    state.engine.update_settings(|s| s.dock_window_mode = mode.to_string());
    {
        let mut ui = state.ui();
        ui.invalidate_placement();
        ui.window_target = None;
        ui.hidden_for_auto = false;
    }
    place_dock(app);
    sync_dock(app);
    let _ = app.emit_to("dock", "dock-auto", json!({"shown": true}));
}

#[tauri::command]
fn tip_show(app: AppHandle, provider: String, left: f64, width: f64) {
    let state = app.state::<AppState>();
    {
        let mut ui = state.ui();
        if ui.dragging || ui.panel_visible {
            return;
        }
        ui.invalidate_placement();
        ui.tip_anchor = Some((provider.clone(), left, width));
    }
    if let Some(tip) = app.get_webview_window("tip") {
        let dock_state = aimeter::view::dock_view(&state.engine.state_copy());
        let _ = tip.emit("dock-state", &dock_state);
        let _ = tip.emit("tip", json!({"provider": provider}));
    }
}

#[tauri::command]
fn tip_hide(app: AppHandle) {
    hide_tip(&app);
}

/// Follows the mouse while the left button is held, moving the dock anywhere on any monitor
/// and snapping it to the work-area edges, corners and top/bottom centre of the monitor under
/// the cursor. On release the place (monitor, anchor, offsets) is saved.
#[tauri::command]
fn dock_drag(app: AppHandle) {
    let state = app.state::<AppState>();
    // Only mark a drag once there is a window to move; otherwise tooltips would stay disabled.
    let Some(h) = app.get_webview_window("dock").and_then(|d| hwnd(&d)) else { return };
    {
        let mut ui = state.ui();
        if ui.dragging {
            return;
        }
        ui.invalidate_placement();
        ui.dragging = true;
    }
    // An intentional drag takes ownership of placement; preserve the attached grasp point.
    let contextual = state.engine.lock().settings.dock_window_mode != "manual";
    if contextual { set_window_mode(&app, "manual"); }
    hide_tip(&app);
    std::thread::spawn(move || {
        let state = app.state::<AppState>();
        let monitors = win::monitors();
        let start_rect = win::window_rect(raw(h));
        let (start_x, start_y) = win::cursor_pos();
        // Keep the same relative grasp point as the dock resizes across monitor DPI.
        let grip = dock::drag_grip(start_rect, start_x, start_y);
        let mut last = start_rect;
        let mut landed: Option<(win::RECT, dock::HAnchor, dock::VAnchor, win::Monitor)> = None;
        let deadline = Instant::now() + Duration::from_secs(60);
        while win::left_button_down() && Instant::now() < deadline {
            let (x, y) = win::cursor_pos();
            let current = win::window_rect(raw(h));
            let free = dock::drag_rect(current, grip, x, y);
            let Some(monitor) = dock::monitor_at(x, y, &monitors) else { break };
            let (rect, ha, va) = dock::snap(free, monitor);
            landed = Some((rect, ha, va, monitor.clone()));
            if (rect.left, rect.top) != (last.left, last.top) {
                last = rect;
                app.run_on_main_thread(move || win::move_to(raw(h), rect.left, rect.top)).ok();
                if state.ui().panel_visible {
                    place_panel(&app);
                }
            }
            std::thread::sleep(Duration::from_millis(8));
        }
        if let Some((rect, ha, va, monitor)) = landed {
            // A dock left straddling two monitors is pulled onto the one under the cursor.
            let rect = dock::clamp_into(rect, monitor.work, monitor.scale);
            if (rect.left, rect.top) != (last.left, last.top) {
                app.run_on_main_thread(move || win::move_to(raw(h), rect.left, rect.top)).ok();
            }
            let place = dock::encode(rect, ha, va, &monitor);
            state.engine.update_settings(|s| s.dock_place = Some(place));
        }
        { let mut ui = state.ui(); ui.invalidate_placement(); ui.dragging = false; }
        if state.ui().panel_visible {
            place_panel(&app);
        }
    });
}

// MARK: Background loops

/// Coalesces engine notifications and pushes state to the pages (and the tray) at most ~6×/s,
/// and only when the display model actually changed.
fn start_emitter(app: AppHandle) {
    std::thread::spawn(move || {
        let mut last_dock_sig: Option<(u64, usize)> = None;
        let mut last_tip_sig: Option<(u64, usize)> = None;
        let mut last_panel_version = 0u64;
        loop {
            let state = app.state::<AppState>();
            {
                let mut flags = state.dirty.lock().unwrap_or_else(|p| p.into_inner());
                while !flags.0 && !flags.1 {
                    flags = state.dirty_cv.wait(flags).unwrap_or_else(|p| p.into_inner());
                }
            }
            std::thread::sleep(Duration::from_millis(160));
            let (state_dirty, activity_dirty) = {
                let mut flags = state.dirty.lock().unwrap_or_else(|p| p.into_inner());
                std::mem::replace(&mut *flags, (false, false))
            };
            if !state_dirty && !activity_dirty {
                continue;
            }
            for alert in state.engine.take_alerts() {
                show_notification(&app, &alert);
            }
            let copy = state.engine.state_copy();
            let (panel_visible, tip_visible) = {
                let ui = state.ui();
                (ui.panel_visible, ui.tip_visible)
            };
            if !tip_visible {
                last_tip_sig = None;
            }
            if panel_visible && copy.activity_version != last_panel_version {
                last_panel_version = copy.activity_version;
                let _ = app.emit_to("panel", "activity-changed", last_panel_version);
            }
            if !state_dirty && !panel_visible {
                continue;
            }
            let (dock_state, full_view) = if panel_visible {
                let full = build_view(&state, &copy);
                let dock = dock_state_from_view(&full);
                (dock, Some(full))
            } else {
                (aimeter::view::dock_view(&copy), None)
            };
            if let Some(full) = &full_view {
                if let Ok(bytes) = serde_json::to_vec(full) {
                    let sig = bytes_sig(&bytes);
                    let changed = {
                        let mut last = state.last_panel_sig.lock().unwrap_or_else(|p| p.into_inner());
                        if *last == Some(sig) {
                            false
                        } else {
                            *last = Some(sig);
                            true
                        }
                    };
                    if changed {
                        let _ = app.emit_to("panel", "state", full);
                    }
                }
            }
            let dock_sig = serde_json::to_vec(&dock_state).ok().map(|b| bytes_sig(&b));
            if dock_sig.is_some() && dock_sig != last_dock_sig {
                last_dock_sig = dock_sig;
                let _ = app.emit_to("dock", "dock-state", &dock_state);
            }
            if tip_visible && dock_sig.is_some() && dock_sig != last_tip_sig {
                last_tip_sig = dock_sig;
                let _ = app.emit_to("tip", "dock-state", &dock_state);
            }
            let (settings, tray) = (copy.settings.clone(), aimeter::view::tray_summary(&copy));
            apply_settings(&app, &settings.show_dock, &settings.density, &settings.dock_mode, &settings.dock_window_mode);
            update_tray(&app, tray);
            // Windows switched between light and dark: retint the backdrop.
            let light = win::light_theme();
            let changed = {
                let mut ui = state.ui();
                let changed = ui.applied_light.is_some() && ui.applied_light != Some(light);
                ui.applied_light = Some(light);
                changed
            };
            if changed {
                let handles: Vec<isize> = ["dock", "panel", "tip"].iter().filter_map(|l| app.get_webview_window(l)).filter_map(|w| hwnd(&w)).collect();
                app.run_on_main_thread(move || handles.iter().for_each(|h| win::apply_backdrop(raw(*h), !light))).ok();
            }
        }
    });
}

#[cfg(test)]
mod tests {
    // 2026-10-06: WebView2 refused a startup window (0x80070578) and the setup error became a panic.
    #[test]
    fn window_retry_recovers_from_a_transient_failure_and_stops_at_the_limit() {
        let mut calls = 0;
        let mut waits = Vec::new();
        let ok: Result<u32, String> = super::retry(3, || { calls += 1; if calls < 2 { Err(format!("fail {calls}")) } else { Ok(calls) } }, |n, e| waits.push((n, e.clone())));
        assert_eq!(ok, Ok(2));
        assert_eq!(waits, vec![(1, "fail 1".to_string())]);

        let mut calls = 0;
        let mut waits = 0;
        let failed: Result<(), u32> = super::retry(3, || { calls += 1; Err(calls) }, |_, _| waits += 1);
        assert_eq!(failed, Err(3), "the last error is returned");
        assert_eq!(waits, 2, "no wait after the final attempt");

        let mut calls = 0;
        let first: Result<(), ()> = super::retry(3, || { calls += 1; Ok(()) }, |_, _| panic!("waited after a success"));
        assert_eq!((first, calls), (Ok(()), 1));
    }

    // 2026-10-06: a --quit launch with nothing running built every WebView before quitting, and panicked.
    #[test]
    fn a_first_instance_launched_to_quit_has_nothing_to_do() {
        let args = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert!(super::nothing_to_do(&args(&["ai-meter.exe", "--quit"])));
        assert!(!super::nothing_to_do(&args(&["ai-meter.exe", "--autostart"])));
        assert!(!super::nothing_to_do(&args(&["ai-meter.exe"])));
        assert!(!super::nothing_to_do(&args(&["ai-meter.exe", "--tip", "--quit-later"])));
    }

    #[test]
    fn cached_panel_controls_are_separate_from_regular_open_and_refresh() {
        use super::{cached_panel_action, CachedPanelAction};
        let args = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(cached_panel_action(&args(&["ai-meter.exe", "--panel", "--refresh"])), None);
        assert_eq!(cached_panel_action(&args(&["ai-meter.exe", "--density", "standard", "--panel-cached"])), Some(CachedPanelAction::Open));
        assert_eq!(cached_panel_action(&args(&["ai-meter.exe", "--panel-cached", "--close-panel"])), Some(CachedPanelAction::Close));
    }

    #[test]
    fn auto_show_rechecks_ai_window_and_disabled_mode_after_fade() {
        assert!(!super::auto_show_over(true, false, || false));
        // Returning to an AI window during the fade cancels the pending hide.
        assert!(super::auto_show_over(true, false, || true));
        // Disabling the mode cancels it even with the cursor still over a non-AI app.
        assert!(super::auto_show_over(false, false, || panic!("disabled mode probed a window")));
        // The held flag includes the pinned override, even when the panel is closed.
        assert!(super::auto_show_over(true, true, || panic!("held dock probed a window")));
        assert!(!super::auto_show_over(true, false, || false));
    }

    // 2026-10-06: a deliberate Quit left nothing in app.log, so it was read as a silent crash.
    #[test]
    fn lifecycle_lines_name_each_quit_source_and_drop_flag_values() {
        let quits: Vec<String> = [super::QUIT_TRAY, super::QUIT_PANEL, super::QUIT_FLAG].iter().map(|s| super::quit_line(7, s)).collect();
        assert_eq!(quits[0], "quit pid 7 requested by tray menu");
        assert_eq!(quits[1], "quit pid 7 requested by panel Quit button");
        assert_eq!(quits[2], "quit pid 7 requested by --quit from another launch");
        let args = |list: &[&str]| list.iter().map(|a| a.to_string()).collect::<Vec<String>>();
        let launch = args(&["C:\\AIMeter\\ai-meter.exe", "--autostart", "--tip", "claude", "--density", "compact"]);
        assert_eq!(super::start_line(7, "0.6.0", &launch), "start pid 7 v0.6.0 --autostart --tip --density");
        assert_eq!(super::start_line(7, "0.6.0", &args(&["C:\\AIMeter\\ai-meter.exe"])), "start pid 7 v0.6.0 (no flags)");
    }

    #[test]
    fn task_xml_enabled_flag() {
        let enabled = "<Task><Settings>\n  <Enabled>true</Enabled>\n</Settings></Task>";
        let disabled = "<Task><Triggers><LogonTrigger><Enabled>true</Enabled></LogonTrigger></Triggers><Settings><Enabled>false</Enabled></Settings></Task>";
        let default = "<Task><Settings><Hidden>false</Hidden></Settings></Task>";
        assert!(super::task_enabled_from_xml(enabled));
        assert!(!super::task_enabled_from_xml(disabled));
        assert!(super::task_enabled_from_xml(default));
    }
}

fn apply_settings(app: &AppHandle, show_dock: &bool, density: &str, dock_mode: &str, window_mode: &str) {
    let state = app.state::<AppState>();
    let (dock_changed, density_changed, mode_changed, window_mode_changed) = {
        let mut ui = state.ui();
        let dock_changed = ui.applied_show_dock != Some(*show_dock);
        let density_changed = ui.applied_density.as_deref() != Some(density);
        let mode_changed = ui.applied_dock_mode.as_deref() != Some(dock_mode);
        ui.applied_show_dock = Some(*show_dock);
        ui.applied_density = Some(density.to_string());
        ui.applied_dock_mode = Some(dock_mode.to_string());
        let window_mode_changed = ui.applied_window_mode.as_deref() != Some(window_mode);
        ui.applied_window_mode = Some(window_mode.to_string());
        (dock_changed, density_changed, mode_changed, window_mode_changed)
    };
    if dock_changed {
        sync_dock(app);
    }
    if let Some(items) = app.try_state::<TrayItems>() {
        if dock_changed {
            let _ = items.show_dock.set_checked(*show_dock);
        }
        if density_changed {
            let _ = items.compact.set_checked(density == "compact");
            let _ = items.standard.set_checked(density == "standard");
            let _ = items.expanded.set_checked(density == "expanded");
        }
        if window_mode_changed {
            for ((mode, _, _), item) in WINDOW_MODES.iter().zip(&items.window_modes) {
                let _ = item.set_checked(*mode == window_mode);
            }
        }
        if mode_changed {
            for ((mode, _, _), item) in DOCK_MODES.iter().zip(&items.dock_modes) {
                let _ = item.set_checked(*mode == dock_mode);
            }
        }
    }
}

fn update_tray(app: &AppHandle, (text, meter): (String, aimeter::view::TrayMeter)) {
    let state = app.state::<AppState>();
    let changed = {
        let mut ui = state.ui();
        let changed = ui.tray_text != text || ui.tray_meter != Some(meter);
        ui.tray_text = text.clone();
        ui.tray_meter = Some(meter);
        changed
    };
    if !changed {
        return;
    }
    if let Some(tray) = app.tray_by_id("main") {
        let _ = tray.set_tooltip(Some(text));
        let _ = tray.set_icon(Some(tray_image(&meter, win::system_light_theme())));
    }
}

/// Shows a notification from the tray icon. tray-icon numbers its icons from 1 and AI Meter
/// creates only "main", so its shell id is 1; recheck if Tauri's tray-icon changes.
fn show_notification(app: &AppHandle, alert: &aimeter::universal_reset::ResetAlert) {
    const MAIN_TRAY_ID: u32 = 1;
    let Some(tray) = app.tray_by_id("main") else { return };
    #[cfg(windows)]
    let hwnd = tray.with_inner_tray_icon(|inner| inner.window_handle() as usize);
    #[cfg(not(windows))]
    let hwnd: tauri::Result<usize> = { let _ = tray; Ok(0) };
    if let Ok(hwnd) = hwnd {
        win::tray_notification(hwnd as win::HWND, MAIN_TRAY_ID, &alert.title, &alert.body);
    }
}

/// Keeps the dock (and a pinned panel) on top, and hides the dock over fullscreen apps.
fn start_zorder(app: AppHandle) {
    std::thread::spawn(move || loop {
        std::thread::sleep(Duration::from_millis(1_500));
        let state = app.state::<AppState>();
        let (show_dock, hide_over_fullscreen, pinned, panel_visible, was_hidden) = {
            let engine = state.engine.lock();
            let ui = state.ui();
            (
                engine.settings.show_dock,
                engine.settings.hide_over_fullscreen,
                engine.settings.pinned,
                ui.panel_visible,
                ui.hidden_for_fullscreen,
            )
        };
        let pinned_panel = panel_visible && pinned;
        if !show_dock && !pinned_panel {
            if was_hidden {
                state.ui().hidden_for_fullscreen = false;
            }
            continue;
        }
        let fullscreen = show_dock && hide_over_fullscreen && win::fullscreen_app_active();
        if fullscreen != was_hidden {
            state.ui().hidden_for_fullscreen = fullscreen;
            if show_dock {
                sync_dock(&app);
            }
        }
        let dock_visible = show_dock && !fullscreen && state.ui().dock_shown == Some(true);
        if !dock_visible && !pinned_panel {
            continue;
        }
        let dock = dock_visible.then(|| app.get_webview_window("dock").and_then(|d| hwnd(&d))).flatten();
        let panel = pinned_panel.then(|| app.get_webview_window("panel").and_then(|p| hwnd(&p))).flatten();
        if dock.is_none() && panel.is_none() {
            continue;
        }
        app.run_on_main_thread(move || {
            if let Some(h) = dock {
                if win::is_visible(raw(h)) {
                    win::set_topmost(raw(h));
                }
            }
            if let Some(h) = panel {
                if win::is_visible(raw(h)) {
                    win::set_topmost(raw(h));
                }
            }
        })
        .ok();
    });
}

/// A pin intentionally holds the dock even while its panel is closed. The AI probe stays
/// lazy while auto-show is disabled or one of our windows/interactions already holds it.
fn auto_show_over(enabled: bool, held: bool, ai: impl FnOnce() -> bool) -> bool {
    !enabled || held || ai()
}

/// Hold the current temporary frame during panel/hover/drag interactions. Missing targets hide
/// only the window, never Show dock or the user's saved DockPlace.
fn update_native_window_mode(app: &AppHandle, mode: &str, show: bool, _pinned: bool) {
    let state = app.state::<AppState>();
    if !show {
        if state.ui().dock_shown != Some(false) {
            sync_dock(app);
        }
        return;
    }
    let queued = placement_guard(app);
    if queued.held {
        if state.ui().dock_shown != Some(true) {
            sync_dock(app);
        }
        return;
    }
    if queued.mode != mode || !queued.can_publish_probe(&queued) { return; }
    let monitors = win::monitors();
    let (windows, foreground) = win::native_window_snapshot();
    let target = dock::native_target(&windows, &monitors, std::process::id(), foreground,
        queued.target.map(|(id, _)| id)).cloned();
    // A panel, drag, pin, hover or settings change during enumeration invalidates its result.
    if !queued.can_publish_probe(&placement_guard(app)) { return; }
    if mode != "attach_ai" {
        let ui = state.ui();
        let want_visible = target.is_some() && !ui.hidden_for_fullscreen;
        if ui.window_target == target && !ui.hidden_for_auto && ui.dock_shown == Some(want_visible) {
            return;
        }
    }
    let handle = app.clone();
    app.run_on_main_thread(move || {
        let pointer = pointer_over_dock(&handle);
        let state = handle.state::<AppState>();
        let auto_was_hidden = {
            // Publish under the same lock order as a guard snapshot, closing the check/write gap.
            let engine = state.engine.lock();
            let mut ui = state.ui();
            if !queued.can_publish_probe(&guard_for(&engine.settings, &ui, pointer)) { return; }
            if ui.window_target != target { ui.invalidate_placement(); }
            ui.window_target = target;
            let auto_was_hidden = ui.hidden_for_auto;
            ui.hidden_for_auto = false;
            auto_was_hidden
        };
        sync_dock(&handle);
        if queued.mode == "attach_ai" { place_dock(&handle); }
        if auto_was_hidden {
            let _ = handle.emit_to("dock", "dock-auto", json!({"shown": true}));
        }
    }).ok();
}

/// "Show dock only over AI apps": while the mode is on, polls the window under the cursor every
/// 150 ms and shows the dock after 250 ms over an AI window, hiding it 1.5 s after the cursor
/// left one. Our own windows, an open panel and a drag hold it shown. Nothing is activated.
fn start_auto_show(app: AppHandle) {
    const POLL: Duration = Duration::from_millis(150);
    const SHOW_AFTER: Duration = Duration::from_millis(250);
    const HIDE_AFTER: Duration = Duration::from_millis(1_500);
    const FADE: Duration = Duration::from_millis(120);
    // Re-read settings, interactions and the window under the cursor for each decision.
    fn over(app: &AppHandle) -> bool {
        let state = app.state::<AppState>();
        let (enabled, pinned) = {
            let settings = &state.engine.lock().settings;
            (settings.dock_auto_show && settings.dock_window_mode == "manual", settings.pinned)
        };
        let held = {
            let ui = state.ui();
            ui.panel_visible || ui.dragging || pinned
        };
        let hidden = state.ui().hidden_for_auto;
        auto_show_over(enabled, held, || {
            let (x, y) = win::cursor_pos();
            // Pointing at where a hidden dock sits calls it back; WindowFromPoint cannot see it.
            if hidden {
                let monitors = win::monitors();
                let frame = dock_frame(app);
                if let Some((rect, monitor)) = frame.zip(monitor_of(frame, &monitors)) {
                    if dock::in_reveal_zone(rect, monitor.scale, x, y) {
                        return true;
                    }
                }
            }
            win::window_at(x, y).map(|p| {
                if p.pid == std::process::id() {
                    return true;
                }
                let exe = win::process_image_path(p.pid).map(|path| dock::exe_name(&path)).unwrap_or_default();
                dock::ai_window(&exe, &p.class, || win::window_title(p.hwnd))
            }).unwrap_or(false)
        })
    }
    std::thread::spawn(move || {
        let (mut over_since, mut away_since): (Option<Instant>, Option<Instant>) = (None, None);
        loop {
            let state = app.state::<AppState>();
            let (enabled, show, mode, pinned) = {
                let s = &state.engine.lock().settings;
                (s.dock_auto_show, s.show_dock, s.dock_window_mode.clone(), s.pinned)
            };
            if mode != "manual" {
                (over_since, away_since) = (None, None);
                update_native_window_mode(&app, &mode, show, pinned);
                std::thread::sleep(POLL * 3);
                continue;
            }
            if !enabled {
                (over_since, away_since) = (None, None);
                if state.ui().hidden_for_auto {
                    state.ui().hidden_for_auto = false;
                    sync_dock(&app);
                    let _ = app.emit_to("dock", "dock-auto", json!({"shown": true}));
                }
                std::thread::sleep(POLL * 3);
                continue;
            }
            let is_over = over(&app);
            let now = Instant::now();
            if is_over {
                away_since = None;
                over_since.get_or_insert(now);
            } else {
                over_since = None;
                away_since.get_or_insert(now);
            }
            let hidden = state.ui().hidden_for_auto;
            let hide = if hidden { !over_since.map(|t| now - t >= SHOW_AFTER).unwrap_or(false) } else { away_since.map(|t| now - t >= HIDE_AFTER).unwrap_or(false) };
            if hide != hidden {
                if hide {
                    // Let the page fade before the window goes (no-op under reduced motion).
                    let _ = app.emit_to("dock", "dock-auto", json!({"shown": false}));
                    std::thread::sleep(FADE);
                    // Cancel if the cursor reached any AI window, an interaction holds the
                    // dock, or the user disabled auto-show while the page was fading.
                    if over(&app) {
                        let _ = app.emit_to("dock", "dock-auto", json!({"shown": true}));
                        away_since = None;
                        std::thread::sleep(POLL);
                        continue;
                    }
                }
                state.ui().hidden_for_auto = hide;
                sync_dock(&app);
                if !hide {
                    let _ = app.emit_to("dock", "dock-auto", json!({"shown": true}));
                }
            }
            std::thread::sleep(POLL);
        }
    });
}

// MARK: Windows

// 2026-10-06: WebView2 refused a window with 0x80070578 ("Invalid window handle") at startup, and the
// error left the setup hook, which Tauri turns into a panic. A short retry covers a desktop that is not
// ready yet; anything longer is left to the scheduled relaunch (scripts/install.ps1, every 15 minutes).
const WINDOW_ATTEMPTS: u32 = 3;
const WINDOW_RETRY: Duration = Duration::from_millis(750);

/// Runs `attempt` up to `attempts` times, calling `between` with the failed attempt number and its
/// error before each retry. Returns the first success or the last error.
fn retry<T, E>(attempts: u32, mut attempt: impl FnMut() -> Result<T, E>, mut between: impl FnMut(u32, &E)) -> Result<T, E> {
    let mut n = 1;
    loop {
        match attempt() {
            Err(e) if n < attempts => between(n, &e),
            done => return done,
        }
        n += 1;
    }
}

fn build_window(app: &AppHandle, label: &str, page: &str, width: f64, height: f64) -> tauri::Result<WebviewWindow> {
    retry(WINDOW_ATTEMPTS, || build_window_once(app, label, page, width, height), |n, e| {
        let e: String = e.to_string().chars().take(200).collect();
        aimeter::util::log(&format!("{label} window attempt {n} failed, retrying: {e}"));
        // A half-made window would hold the label and fail the retry with a duplicate-label error.
        if let Some(window) = app.get_webview_window(label) {
            let _ = window.destroy();
        }
        std::thread::sleep(WINDOW_RETRY);
    })
}

fn build_window_once(app: &AppHandle, label: &str, page: &str, width: f64, height: f64) -> tauri::Result<WebviewWindow> {
    let window = WebviewWindowBuilder::new(app, label, WebviewUrl::App(page.into()))
        .title(if label == "panel" { "AI Meter Panel" } else { "AI Meter" })
        .inner_size(width, height)
        .decorations(false)
        .transparent(true)
        .shadow(false)
        .always_on_top(true)
        .skip_taskbar(true)
        .resizable(false)
        .maximizable(false)
        .minimizable(false)
        .visible(false)
        .focused(false)
        .build()?;
    if let Some(h) = hwnd(&window) {
        win::make_popup(raw(h));
        win::suppress_caption(raw(h));
        win::apply_backdrop(raw(h), !win::light_theme());
    }
    Ok(window)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CachedPanelAction {
    Open,
    Close,
}

fn cached_panel_action(args: &[String]) -> Option<CachedPanelAction> {
    args.iter().any(|a| a == CACHED_PANEL_FLAG).then(|| {
        if args.iter().any(|a| a == "--close-panel") {
            CachedPanelAction::Close
        } else {
            CachedPanelAction::Open
        }
    })
}

fn handle_args(app: &AppHandle, args: &[String]) {
    let state = app.state::<AppState>();
    let has = |flag: &str| args.iter().any(|a| a == flag);
    let value = |flag: &str| args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned();
    let density = || value("--density").filter(|d| aimeter::settings::Settings::density_valid(d));
    if let Some(action) = cached_panel_action(args) {
        // Visual checks must never reach the ordinary open/refresh or settings-write paths.
        match action {
            CachedPanelAction::Open => present_panel(app, density()),
            CachedPanelAction::Close => hide_panel(app),
        }
        return;
    }
    if has("--quit") {
        quit_app(app, QUIT_FLAG);
        return;
    }
    if let Some(density) = density() {
        state.engine.update_settings(|s| s.density = density);
    }
    if let Some(mode) = value("--dock-mode").filter(|m| aimeter::settings::Settings::dock_mode_valid(m)) {
        state.engine.update_settings(|s| s.dock_mode = mode);
    }
    if has("--refresh") {
        state.engine.tick(true);
    }
    if has("--panel") {
        show_panel(app);
    }
    if has("--close-panel") {
        hide_panel(app);
    }
    if let Some(provider) = value("--tip") {
        let left = value("--tip-left").and_then(|v| v.parse().ok()).unwrap_or(40.0);
        let _ = app.get_webview_window("dock").map(|d| d.emit("show-tip", json!({"provider": provider, "left": left})));
    }
}

pub fn run() {
    // Check before Engine::new, Tauri, WebViews or the session-local single-instance plugin.
    if !win::interactive_gui_session() {
        let message = "AI Meter GUI controls require an interactive desktop in the same Windows session. SSH and noninteractive GUI launches are unsupported.";
        win::attach_parent_console();
        eprintln!("{message}");
        aimeter::util::log("GUI launch rejected: no interactive Windows session");
        std::process::exit(2);
    }
    // A second launch (Start menu, shortcut, `--panel`) only forwards its arguments; this lets
    // the running instance's panel take focus instead of opening behind and closing on blur.
    win::allow_foreground_handoff();
    // Transparent page background so the acrylic backdrop shows through (read by WebView2).
    std::env::set_var("WEBVIEW2_DEFAULT_BACKGROUND_COLOR", "00000000");
    let app = tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app, args, _cwd| {
            if app.try_state::<AppState>().is_none() { return; }
            // A bare relaunch opens the panel. The scheduled task (scripts/install.ps1) relaunches
            // every 15 minutes with --autostart, which handle_args ignores, so that stays silent.
            if args.len() <= 1 {
                show_panel(app);
            } else {
                handle_args(app, &args);
            }
        }))
        .invoke_handler(tauri::generate_handler![
            set_account_category,
            calibration_action,
            get_view, get_activity, get_usage_tracking, quota_history, import_usage_report, fit, dock_menu, toggle_panel, open_panel, close_panel, refresh, refresh_updates, fix, renew_login, set_up_login, open_url, open_data_folder, quit, set_setting, tip_show, tip_hide, dock_drag, ui_log
        ])
        .setup(move |app| {
            // Only the first instance gets here: a second launch forwards its flags and exits.
            let args: Vec<String> = std::env::args().collect();
            if cached_panel_action(&args).is_some() {
                // Never start an engine if the running desktop instance closed before forwarding.
                std::process::exit(3);
            }
            aimeter::util::log(&start_line(std::process::id(), aimeter::APP_VERSION, &args));
            // 2026-10-06: a --quit with nothing running became the first instance and built every
            // WebView just to quit, and panicked when WebView2 refused one. There is nothing to quit.
            if nothing_to_do(&args) {
                aimeter::util::log(&format!("quit pid {} found no running instance", std::process::id()));
                std::process::exit(0);
            }
            let engine = Engine::new();
            app.manage(AppState { engine: engine.clone(), ui: Mutex::new(Ui::default()), dirty: Mutex::new((true, true)), dirty_cv: Condvar::new(), last_panel_sig: Mutex::new(None), modal_dialog_open: AtomicBool::new(false), dock_sync: Mutex::new(()) });
            // A setup error becomes a Tauri panic (tauri app.rs "Failed to setup app"): log and exit instead.
            if let Err(e) = start_ui(app.handle(), &args, &engine) {
                let e: String = e.to_string().chars().take(200).collect();
                aimeter::util::log(&format!("startup failed pid {}: {e}", std::process::id()));
                std::process::exit(1);
            }
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("AI Meter failed to start");
    app.run(|app, event| match event {
        // Hidden windows are not a reason to quit; only an explicit Quit is.
        RunEvent::ExitRequested { api, code: None, .. } => api.prevent_exit(),
        // A start line with no exit line after it means the process was killed or crashed natively.
        RunEvent::Exit => {
            if let Some(state) = app.try_state::<AppState>() { state.engine.save_on_exit(); }
            aimeter::util::log(&format!("exit pid {}", std::process::id()));
        }
        _ => {}
    });
}

/// A first instance launched only to quit another one has nothing to do.
fn nothing_to_do(args: &[String]) -> bool {
    args.iter().any(|a| a == "--quit")
}

fn start_ui(app: &AppHandle, args: &[String], engine: &Arc<Engine>) -> tauri::Result<()> {
    let handle = app.clone();
    handle.state::<AppState>().ui().autostart = autostart_enabled();
    build_window(&handle, "dock", "dock.html", 360.0, 40.0)?;
    let panel = build_window(&handle, "panel", "panel.html", 900.0, 600.0)?;
    let tip = build_window(&handle, "tip", "tip.html", 240.0, 90.0)?;
    let _ = tip.set_ignore_cursor_events(true);
    if let Some(h) = hwnd(&tip) {
        win::make_no_activate(raw(h));
    }
    let panel_handle = handle.clone();
    panel.on_window_event(move |event| match event {
        WindowEvent::Focused(false) => {
            let state = panel_handle.state::<AppState>();
            let pinned = state.engine.lock().settings.pinned;
            if !pinned && !state.modal_dialog_open.load(Ordering::SeqCst) {
                hide_panel(&panel_handle);
            }
        }
        WindowEvent::CloseRequested { api, .. } => {
            api.prevent_close();
            hide_panel(&panel_handle);
        }
        _ => {}
    });
    for label in ["dock", "tip"] {
        if let Some(window) = handle.get_webview_window(label) {
            window.on_window_event(|event| {
                if let WindowEvent::CloseRequested { api, .. } = event {
                    api.prevent_close();
                }
            });
        }
    }
    build_tray(&handle)?;
    let notify = handle.clone();
    engine.subscribe(move |change| {
        let state = notify.state::<AppState>();
        state.mark_dirty(true, change == Change::Activity);
    });
    start_emitter(handle.clone());
    start_zorder(handle.clone());
    start_auto_show(handle.clone());
    engine.start();
    handle_args(&handle, args);
    Ok(())
}
