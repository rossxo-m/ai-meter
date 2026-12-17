//! Dock behaviour that needs no window: where the dock sits (snap, remember, restore across
//! monitors and DPI), which side the panel opens on, and which windows count as "AI windows"
//! for the show-only-over-AI-apps mode. Everything here is pure and unit-tested; `gui.rs`
//! feeds it Win32 facts.

use crate::win::{Monitor, RECT};
use serde::{Deserialize, Serialize};

/// Gap between a snapped dock and the work-area edge, logical pixels.
pub const MARGIN: f64 = 6.0;
/// Magnet range for snapping, logical pixels.
pub const SNAP: f64 = 16.0;
/// How close the cursor must come to a dock that auto-show hid to bring it back, logical pixels.
pub const REVEAL: f64 = 12.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum HAnchor {
    Free,
    Left,
    Centre,
    Right,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum VAnchor {
    Free,
    Top,
    Bottom,
}

/// Where the dock sits: a monitor, an anchor on its work area (an edge, a corner, top/bottom
/// centre, or free) and offsets from that anchor in logical pixels. Snapped offsets are 0, so a
/// snapped dock stays flush when the resolution or DPI changes.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct DockPlace {
    pub monitor: String,
    pub h: HAnchor,
    pub v: VAnchor,
    pub x: f64,
    pub y: f64,
}

fn margin_px(scale: f64) -> i32 {
    (MARGIN * scale).round() as i32
}

/// Reference x for an anchor: where the dock's left edge sits at offset 0.
fn h_origin(h: HAnchor, work: RECT, width: i32, scale: f64) -> i32 {
    let margin = margin_px(scale);
    match h {
        HAnchor::Free => work.left,
        HAnchor::Left => work.left + margin,
        HAnchor::Centre => (work.left + work.right - width) / 2,
        HAnchor::Right => work.right - margin - width,
    }
}

fn v_origin(v: VAnchor, work: RECT, height: i32, scale: f64) -> i32 {
    let margin = margin_px(scale);
    match v {
        VAnchor::Free => work.top,
        VAnchor::Top => work.top + margin,
        VAnchor::Bottom => work.bottom - margin - height,
    }
}

/// Magnet snapping of a dock rect (physical pixels) against one monitor's work area: within
/// `SNAP` of an edge the dock sits flush with `MARGIN`; the horizontal centre only snaps along
/// the top or bottom edge. Returns the snapped rect and the anchors it landed on.
pub fn snap(rect: RECT, monitor: &Monitor) -> (RECT, HAnchor, VAnchor) {
    let (width, height) = (rect.right - rect.left, rect.bottom - rect.top);
    let (work, scale) = (monitor.work, monitor.scale);
    let range = (SNAP * scale).round() as i32;
    let near = |value: i32, target: i32| (value - target).abs() <= range;
    let v = [VAnchor::Top, VAnchor::Bottom].into_iter().find(|v| near(rect.top, v_origin(*v, work, height, scale))).unwrap_or(VAnchor::Free);
    let mut candidates = vec![HAnchor::Left, HAnchor::Right];
    if v != VAnchor::Free {
        candidates.push(HAnchor::Centre);
    }
    let h = candidates.into_iter().find(|h| near(rect.left, h_origin(*h, work, width, scale))).unwrap_or(HAnchor::Free);
    let left = if h == HAnchor::Free { rect.left } else { h_origin(h, work, width, scale) };
    let top = if v == VAnchor::Free { rect.top } else { v_origin(v, work, height, scale) };
    (RECT { left, top, right: left + width, bottom: top + height }, h, v)
}

/// The cursor's relative grasp point in the dock, independent of its current DPI.
pub fn drag_grip(rect: RECT, x: i32, y: i32) -> (f64, f64) {
    ((x - rect.left) as f64 / (rect.right - rect.left).max(1) as f64,
     (y - rect.top) as f64 / (rect.bottom - rect.top).max(1) as f64)
}

/// Follows the cursor using the dock's size today, preserving the grasp point across DPI.
pub fn drag_rect(current: RECT, grip: (f64, f64), x: i32, y: i32) -> RECT {
    let (width, height) = (current.right - current.left, current.bottom - current.top);
    let left = x - (grip.0 * width as f64).round() as i32;
    let top = y - (grip.1 * height as f64).round() as i32;
    RECT { left, top, right: left + width, bottom: top + height }
}

/// Remembers a (snapped) dock rect relative to its monitor.
pub fn encode(rect: RECT, h: HAnchor, v: VAnchor, monitor: &Monitor) -> DockPlace {
    let (width, height) = (rect.right - rect.left, rect.bottom - rect.top);
    let x = (rect.left - h_origin(h, monitor.work, width, monitor.scale)) as f64 / monitor.scale;
    let y = (rect.top - v_origin(v, monitor.work, height, monitor.scale)) as f64 / monitor.scale;
    DockPlace { monitor: monitor.name.clone(), h, v, x: round1(x), y: round1(y) }
}

fn round1(value: f64) -> f64 {
    (value * 10.0).round() / 10.0
}

/// Keeps a rect inside a work area with `MARGIN`, moving (never resizing) it.
pub fn clamp_into(rect: RECT, work: RECT, scale: f64) -> RECT {
    let margin = margin_px(scale);
    let (width, height) = (rect.right - rect.left, rect.bottom - rect.top);
    let left = rect.left.clamp(work.left + margin, (work.right - margin - width).max(work.left + margin));
    let top = rect.top.clamp(work.top + margin, (work.bottom - margin - height).max(work.top + margin));
    RECT { left, top, right: left + width, bottom: top + height }
}

/// The remembered monitor, else the primary, else the first.
pub fn monitor_named<'a>(name: &str, monitors: &'a [Monitor]) -> Option<&'a Monitor> {
    monitors.iter().find(|m| m.name == name).or_else(|| monitors.iter().find(|m| m.primary)).or_else(|| monitors.first())
}

/// The monitor containing a point, else the nearest one.
pub fn monitor_at(x: i32, y: i32, monitors: &[Monitor]) -> Option<&Monitor> {
    let inside = |m: &&Monitor| x >= m.rect.left && x < m.rect.right && y >= m.rect.top && y < m.rect.bottom;
    monitors.iter().find(inside).or_else(|| {
        monitors.iter().min_by_key(|m| {
            let dx = (m.rect.left - x).max(0).max(x - m.rect.right + 1) as i64;
            let dy = (m.rect.top - y).max(0).max(y - m.rect.bottom + 1) as i64;
            dx * dx + dy * dy
        })
    })
}

/// Where a remembered dock of the given logical size goes today: its monitor (or the primary if
/// that one is gone), its anchor re-applied to the current work area and DPI, clamped on screen.
pub fn restore<'a>(place: &DockPlace, monitors: &'a [Monitor], logical: (f64, f64)) -> Option<(RECT, &'a Monitor)> {
    let monitor = monitor_named(&place.monitor, monitors)?;
    let (work, scale) = (monitor.work, monitor.scale);
    let (width, height) = ((logical.0 * scale).round() as i32, (logical.1 * scale).round() as i32);
    let left = h_origin(place.h, work, width, scale) + (place.x * scale).round() as i32;
    let top = v_origin(place.v, work, height, scale) + (place.y * scale).round() as i32;
    Some((clamp_into(RECT { left, top, right: left + width, bottom: top + height }, work, scale), monitor))
}

/// The pre-0.7 setting (centre offset along the top edge of the primary monitor) as a place.
pub fn migrate(dock_offset: f64, primary: &str) -> DockPlace {
    DockPlace { monitor: primary.to_string(), h: HAnchor::Centre, v: VAnchor::Top, x: round1(dock_offset), y: 0.0 }
}

/// The panel (and tip) open below a dock in the upper half of its monitor, above it otherwise.
pub fn opens_below(dock: RECT, work: RECT) -> bool {
    dock.top + dock.bottom < work.top + work.bottom
}

/// What the panel sizes itself from, in logical pixels (physical divided by the monitor's DPI
/// scale): the work-area width and height, and the height free between `lo` and `hi` on the
/// dock's side, where the panel opens.
pub fn panel_work(work: RECT, scale: f64, lo: i32, hi: i32) -> (f64, f64, f64) {
    let logical = |px: i32| (px.max(0) as f64 / scale).round();
    (logical(work.right - work.left), logical(work.bottom - work.top), logical(hi - lo))
}

// MARK: AI windows

/// AI desktop apps; `claude.exe` is both Claude Desktop and the Claude Code CLI binary, whose
/// classic console window reports the CLI as its owner. T3 Code is a desktop front end for the
/// Codex and Claude Code CLIs.
pub const AI_APPS: &[&str] = &[
    "claude.exe", "chatgpt.exe", "codex.exe", "cursor.exe", "antigravity.exe", "t3 code.exe", "t3 code (alpha).exe",
];

pub const IDES: &[&str] = &[
    "code.exe", "code - insiders.exe", "vscodium.exe", "windsurf.exe", "zed.exe", "devenv.exe",
    "idea64.exe", "pycharm64.exe", "webstorm64.exe", "rider64.exe", "clion64.exe", "goland64.exe",
    "rustrover64.exe", "phpstorm64.exe", "datagrip64.exe", "studio64.exe",
];

/// Terminals count only while their title names an AI CLI. Shells are listed because a classic
/// console window (`ConsoleWindowClass`) reports the shell that owns it, not conhost.exe.
pub const TERMINALS: &[&str] = &[
    "windowsterminal.exe", "openconsole.exe", "conhost.exe", "wezterm-gui.exe", "alacritty.exe", "hyper.exe",
    "mintty.exe", "tabby.exe", "cmd.exe", "pwsh.exe", "powershell.exe",
];

/// Lower-case title fragments naming an AI CLI; "✳" is Claude Code's title marker.
pub const TERMINAL_TITLE_MARKERS: &[&str] = &["claude", "codex", "✳"];

pub const CONSOLE_CLASS: &str = "ConsoleWindowClass";

/// Whether a top-level window is an "AI window". `exe` is the owning process's file name; the
/// title is read only for terminals, through `title`.
pub fn ai_window(exe: &str, class: &str, title: impl FnOnce() -> String) -> bool {
    let exe = exe.to_ascii_lowercase();
    if AI_APPS.contains(&exe.as_str()) || IDES.contains(&exe.as_str()) {
        return true;
    }
    if TERMINALS.contains(&exe.as_str()) || class == CONSOLE_CLASS {
        let title = title().to_lowercase();
        return TERMINAL_TITLE_MARKERS.iter().any(|m| title.contains(m));
    }
    false
}

/// Whether the cursor points at a dock that auto-show hid. A hidden window is invisible to
/// `WindowFromPoint`, so without this the app beneath would decide and a dock hidden over a
/// non-AI window could never be called back by pointing at it.
pub fn in_reveal_zone(dock: RECT, scale: f64, x: i32, y: i32) -> bool {
    let slop = (REVEAL * scale).round() as i32;
    dock.right > dock.left && x >= dock.left - slop && x < dock.right + slop && y >= dock.top - slop && y < dock.bottom + slop
}

/// The file name of an image path, as `ai_window` expects.
pub fn exe_name(path: &str) -> String {
    path.rsplit(['\\', '/']).next().unwrap_or(path).to_ascii_lowercase()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn monitor(name: &str, left: i32, top: i32, width: i32, height: i32, scale: f64, primary: bool) -> Monitor {
        let rect = RECT { left, top, right: left + width, bottom: top + height };
        // A 48 px taskbar at the bottom.
        let work = RECT { bottom: rect.bottom - 48, ..rect };
        Monitor { name: name.into(), rect, work, scale, primary }
    }

    fn rect(left: i32, top: i32, width: i32, height: i32) -> RECT {
        RECT { left, top, right: left + width, bottom: top + height }
    }

    #[test]
    fn snaps_edges_corners_and_top_centre_within_range_only() {
        let m = monitor(r"\\.\DISPLAY1", 0, 0, 2000, 1000, 2.0, true);
        // 12 px (6 logical) margin, 32 px (16 logical) magnet range at 200 %.
        let (snapped, h, v) = snap(rect(30, 20, 400, 80), &m);
        assert_eq!((snapped.left, snapped.top, h, v), (12, 12, HAnchor::Left, VAnchor::Top));
        let (snapped, h, v) = snap(rect(1580, 870, 400, 80), &m);
        assert_eq!((snapped.left, snapped.top, h, v), (1588, 860, HAnchor::Right, VAnchor::Bottom));
        let (snapped, h, v) = snap(rect(820, 30, 400, 80), &m);
        assert_eq!((snapped.left, snapped.top, h, v), (800, 12, HAnchor::Centre, VAnchor::Top));
        // Mid-screen: the horizontal centre does not snap and a free dock stays put.
        let (snapped, h, v) = snap(rect(820, 400, 400, 80), &m);
        assert_eq!((snapped, h, v), (rect(820, 400, 400, 80), HAnchor::Free, VAnchor::Free));
        // Just outside the magnet range along the top edge: top snaps, x stays free.
        let (snapped, h, v) = snap(rect(60, 20, 400, 80), &m);
        assert_eq!((snapped.left, snapped.top, h, v), (60, 12, HAnchor::Free, VAnchor::Top));
    }

    #[test]
    fn drag_keeps_centre_and_offcentre_grips_in_both_dpi_directions() {
        for (before, after) in [((300, 40), (600, 80)), ((600, 80), (300, 40))] {
            for (gx, gy) in [(0.5, 0.5), (0.2, 0.75)] {
                let start = rect(-600, 100, before.0, before.1);
                let grip = drag_grip(start, start.left + (gx * before.0 as f64) as i32,
                    start.top + (gy * before.1 as f64) as i32);
                let moved = drag_rect(rect(2000, -100, after.0, after.1), grip, 2100, -80);
                assert_eq!(moved, rect(2100 - (gx * after.0 as f64) as i32,
                    -80 - (gy * after.1 as f64) as i32, after.0, after.1));
                let returned = drag_rect(start, grip, 2100, -80);
                assert_eq!((returned.left, returned.top), (2100 - (gx * before.0 as f64) as i32,
                    -80 - (gy * before.1 as f64) as i32));
            }
        }
    }

    #[test]
    fn snapped_place_survives_resolution_and_dpi_changes() {
        let before = monitor(r"\\.\DISPLAY2", 2560, -200, 2000, 1000, 2.0, false);
        // Work area ends at y 752 (taskbar), so bottom-right flush is (4148, 660) at 200 %.
        let (snapped, h, v) = snap(rect(4140, 670, 400, 80), &before);
        let place = encode(snapped, h, v, &before);
        assert_eq!(place, DockPlace { monitor: r"\\.\DISPLAY2".into(), h: HAnchor::Right, v: VAnchor::Bottom, x: 0.0, y: 0.0 });
        let after = monitor(r"\\.\DISPLAY2", 1920, 0, 1920, 1080, 1.0, false);
        let primary = monitor(r"\\.\DISPLAY1", 0, 0, 1920, 1080, 1.0, true);
        let today = [primary.clone(), after.clone()];
        let (restored, on) = restore(&place, &today, (200.0, 40.0)).unwrap();
        assert_eq!(on.name, after.name);
        assert_eq!(restored, rect(1920 + 1920 - 6 - 200, 1080 - 48 - 6 - 40, 200, 40));
        // Free placement keeps its offsets from the work area's top-left, scaled.
        let free = encode(rect(2800, 300, 400, 80), HAnchor::Free, VAnchor::Free, &before);
        assert_eq!((free.x, free.y), (120.0, 250.0));
        let (restored, _) = restore(&free, &[primary, after], (200.0, 40.0)).unwrap();
        assert_eq!((restored.left, restored.top), (1920 + 120, 250));
    }

    #[test]
    fn missing_monitor_falls_back_to_primary_and_clamps() {
        let primary = monitor(r"\\.\DISPLAY1", 0, 0, 1920, 1080, 1.0, true);
        let gone = DockPlace { monitor: r"\\.\DISPLAY9".into(), h: HAnchor::Free, v: VAnchor::Free, x: 5000.0, y: -300.0 };
        let only_primary = [primary.clone()];
        let (restored, on) = restore(&gone, &only_primary, (300.0, 40.0)).unwrap();
        assert!(on.primary);
        assert_eq!(restored, rect(1920 - 6 - 300, 6, 300, 40));
        assert!(restore(&gone, &[], (300.0, 40.0)).is_none());
        let far = monitor(r"\\.\DISPLAY2", 1920, 0, 1920, 1080, 1.0, false);
        assert_eq!(monitor_at(100, 100, &[primary.clone(), far.clone()]).unwrap().name, primary.name);
        assert_eq!(monitor_at(5000, 100, &[primary.clone(), far.clone()]).unwrap().name, far.name);
        assert_eq!(monitor_at(-50, 2000, &[primary.clone(), far]).unwrap().name, primary.name);
    }

    #[test]
    fn legacy_offset_migrates_to_top_centre_of_the_primary() {
        let primary = monitor(r"\\.\DISPLAY1", 0, 0, 1920, 1080, 1.5, true);
        let place = migrate(-100.0, &primary.name);
        assert_eq!((place.h, place.v, place.x, place.y), (HAnchor::Centre, VAnchor::Top, -100.0, 0.0));
        let (restored, _) = restore(&place, &[primary], (200.0, 40.0)).unwrap();
        assert_eq!((restored.left, restored.top), ((1920 - 300) / 2 - 150, 9));
        let json = serde_json::to_string(&place).unwrap();
        assert!(json.contains(r#""h":"centre""#) && json.contains(r#""v":"top""#));
        assert_eq!(serde_json::from_str::<DockPlace>(&json).unwrap(), place);
    }

    #[test]
    fn panel_work_area_is_logical_on_any_monitor_and_dpi() {
        // 2560 x 1440 at 100 % with a 48 px taskbar; the dock sits above the taskbar.
        let flat = monitor(r"\\.\DISPLAY1", 0, 0, 2560, 1440, 1.0, true);
        assert_eq!(panel_work(flat.work, flat.scale, 8, 1346 - 8), (2560.0, 1392.0, 1330.0));
        // The same logical desktop at 150 % on a second monitor to the left.
        let scaled = monitor(r"\\.\DISPLAY2", -3840, 0, 3840, 2160, 1.5, false);
        assert_eq!(panel_work(scaled.work, scaled.scale, 12, 2000), (2560.0, 1408.0, 1325.0));
        // A dock wedged against the far edge leaves no span, never a negative one.
        assert_eq!(panel_work(flat.work, flat.scale, 900, 880).2, 0.0);
    }

    #[test]
    fn panel_opens_below_an_upper_dock_and_above_a_lower_one() {
        let work = rect(0, 0, 1920, 1032);
        assert!(opens_below(rect(800, 6, 300, 40), work));
        assert!(!opens_below(rect(800, 986, 300, 40), work));
    }

    #[test]
    fn ai_windows_match_apps_ides_and_titled_terminals_only() {
        let never = || -> String { panic!("title read for a non-terminal") };
        assert!(ai_window("Claude.exe", "Chrome_WidgetWin_1", never));
        assert!(ai_window("ChatGPT.exe", "Chrome_WidgetWin_1", never));
        assert!(ai_window("rider64.exe", "SunAwtFrame", never));
        assert!(ai_window("Code - Insiders.exe", "Chrome_WidgetWin_1", never));
        assert!(!ai_window("chrome.exe", "Chrome_WidgetWin_1", || "Claude - Google Chrome".into()));
        assert!(!ai_window("msedge.exe", "Chrome_WidgetWin_1", || "codex".into()));
        assert!(ai_window("WindowsTerminal.exe", "CASCADIA_HOSTING_WINDOW_CLASS", || "✳ Claude Code".into()));
        assert!(ai_window("WindowsTerminal.exe", "CASCADIA_HOSTING_WINDOW_CLASS", || "Codex - repo".into()));
        assert!(!ai_window("WindowsTerminal.exe", "CASCADIA_HOSTING_WINDOW_CLASS", || "Administrator: Windows PowerShell".into()));
        // A classic console reports its shell; the class marks it as a terminal regardless.
        assert!(ai_window("cmd.exe", CONSOLE_CLASS, || "CLAUDE".into()));
        assert!(ai_window("node.exe", CONSOLE_CLASS, || "✳ fixing the dock".into()));
        assert!(!ai_window("node.exe", CONSOLE_CLASS, || "next-server".into()));
        assert_eq!(exe_name(r"C:\Program Files\WindowsApps\Claude_1_x64\app\claude.exe"), "claude.exe");
        assert_eq!(exe_name("Code.exe"), "code.exe");
        // T3 Code runs Codex and Claude Code sessions in its own window.
        assert!(ai_window(&exe_name(r"C:\Users\x\AppData\Local\Programs\t3code\T3 Code (Alpha).exe"), "Chrome_WidgetWin_1", never));
    }

    #[test]
    fn hidden_dock_reveals_when_pointed_at_with_dpi_scaled_slop() {
        // A dock hidden above the taskbar, bottom-right, at 150 %: 18 px of slop.
        let dock = rect(2100, 1346, 454, 40);
        assert!(in_reveal_zone(dock, 1.5, 2300, 1366));
        assert!(in_reveal_zone(dock, 1.5, 2100 - 18, 1346 - 18));
        assert!(!in_reveal_zone(dock, 1.5, 2100 - 19, 1366));
        assert!(!in_reveal_zone(dock, 1.5, 2300, 1386 + 18));
        assert!(!in_reveal_zone(dock, 1.0, 1300, 700));
        // A dock that was never sized has no zone.
        assert!(!in_reveal_zone(RECT::default(), 1.0, 0, 0));
    }
}

/// Native-window modes are independent of the older pointer/title based opt-in.
pub const NATIVE_AI_APPS: &[&str] = &["codex.exe", "claude.exe", "chatgpt.exe", "cursor.exe", "antigravity.exe"];

#[derive(Clone, Debug, PartialEq)]
pub struct NativeWindow {
    pub id: isize,
    pub pid: u32,
    pub exe: String,
    pub rect: RECT,
    pub visible: bool,
    pub minimized: bool,
    pub cloaked: bool,
    pub normal: bool,
    /// Whole-window style/alpha only; per-pixel transparency and shape remain unknown.
    pub opaque: bool,
}

fn intersection(a: RECT, b: RECT) -> Option<RECT> {
    let r = RECT { left: a.left.max(b.left), top: a.top.max(b.top), right: a.right.min(b.right), bottom: a.bottom.min(b.bottom) };
    (r.right > r.left && r.bottom > r.top).then_some(r)
}

/// A union subtraction, bounded so complex desktops cannot make the poll expensive.
fn uncovered(rect: RECT, covers: &[RECT]) -> bool {
    let mut fragments = vec![rect];
    for cover in covers {
        let mut remaining = Vec::new();
        for f in fragments {
            let Some(o) = intersection(f, *cover) else { remaining.push(f); continue };
            remaining.extend([
                RECT { left: f.left, top: f.top, right: f.right, bottom: o.top },
                RECT { left: f.left, top: o.bottom, right: f.right, bottom: f.bottom },
                RECT { left: f.left, top: o.top, right: o.left, bottom: o.bottom },
                RECT { left: o.right, top: o.top, right: f.right, bottom: o.bottom },
            ].into_iter().filter(|r| r.right > r.left && r.bottom > r.top));
            if remaining.len() > 128 { return true; }
        }
        fragments = remaining;
        if fragments.is_empty() { return false; }
    }
    true
}

/// Front-to-back native metadata only. Own, minimized, cloaked and offscreen windows are excluded.
/// An active AI app wins; otherwise retain the previous eligible target to avoid jumping.
pub fn native_target<'a>(windows: &'a [NativeWindow], monitors: &[Monitor], own_pid: u32,
                         foreground: Option<isize>, previous: Option<isize>) -> Option<&'a NativeWindow> {
    let mut covers = Vec::new();
    let mut eligible = Vec::new();
    for window in windows.iter().take(512) {
        if window.pid == own_pid || !window.visible || window.minimized || window.cloaked { continue; }
        let areas: Vec<_> = monitors.iter().filter_map(|m| intersection(window.rect, m.rect)).collect();
        if areas.is_empty() { continue; }
        if window.normal && NATIVE_AI_APPS.contains(&window.exe.to_ascii_lowercase().as_str())
            && i64::from(window.rect.right) - i64::from(window.rect.left) >= 160
            && i64::from(window.rect.bottom) - i64::from(window.rect.top) >= 100
            && areas.iter().any(|r| uncovered(*r, &covers)) { eligible.push(window); }
        if window.opaque { covers.push(window.rect); }
    }
    eligible.iter().find(|w| Some(w.id) == foreground).copied()
        .or_else(|| eligible.iter().find(|w| Some(w.id) == previous).copied()).or_else(|| eligible.first().copied())
}

/// A temporary frame on the display with the largest target intersection. No DockPlace is changed.
pub fn attach_frame(target: RECT, monitors: &[Monitor], logical: (f64, f64)) -> Option<RECT> {
    let monitor = monitors.iter().filter_map(|m| intersection(target, m.rect).map(|r| (m,
        (i64::from(r.right) - i64::from(r.left)) * (i64::from(r.bottom) - i64::from(r.top)))))
        .max_by_key(|(_, area)| *area)?.0;
    let margin = margin_px(monitor.scale);
    let width = ((logical.0 * monitor.scale).round() as i32).max(1)
        .min((monitor.work.right - monitor.work.left - 2 * margin).max(1));
    let height = ((logical.1 * monitor.scale).round() as i32).max(1)
        .min((monitor.work.bottom - monitor.work.top - 2 * margin).max(1));
    let left = ((i64::from(target.left) + i64::from(target.right) - i64::from(width)) / 2) as i32;
    Some(clamp_into(RECT { left, top: target.top.saturating_add(margin), right: left.saturating_add(width),
        bottom: target.top.saturating_add(margin).saturating_add(height) }, monitor.work, monitor.scale))
}

/// A known whole-window zero alpha is invisible. Per-pixel or unavailable alpha remains unknown.
pub fn native_alpha_visible(layered: bool, alpha: Option<u8>) -> bool {
    !layered || alpha != Some(0)
}

/// Captured before asynchronous work, then compared again on the main queue before moving.
/// The generation invalidates work even when an interaction starts and ends before publication.
#[derive(Clone, Debug, PartialEq)]
pub struct PlacementGuard {
    pub generation: u64,
    pub mode: String,
    pub show_dock: bool,
    pub dragging: bool,
    pub held: bool,
    pub target: Option<(isize, RECT)>,
}
impl PlacementGuard {
    pub fn can_apply(&self, current: &Self) -> bool {
        self == current && current.show_dock && !current.dragging
            && !(current.mode == "attach_ai" && current.target.is_some() && current.held)
    }
    pub fn can_publish_probe(&self, current: &Self) -> bool {
        self == current && current.show_dock && !current.held && !current.dragging
            && matches!(current.mode.as_str(), "visible_ai" | "attach_ai")
    }
}

pub fn native_mode_visible(show_dock: bool, mode: &str, held: bool, target_found: bool) -> bool {
    show_dock && (!matches!(mode, "visible_ai" | "attach_ai") || held || target_found)
}

#[cfg(test)]
mod native_window_tests {
    use super::*;
    fn rect(x: i32, y: i32, w: i32, h: i32) -> RECT { RECT { left: x, top: y, right: x + w, bottom: y + h } }
    fn monitor(name: &str, x: i32, scale: f64) -> Monitor {
        Monitor { name: name.into(), rect: rect(x, 0, 1200, 900), work: rect(x, 0, 1200, 860), scale, primary: x == 0 }
    }
    fn window(id: isize, exe: &str, rect: RECT) -> NativeWindow {
        NativeWindow { id, pid: id as u32, exe: exe.into(), rect, visible: true, minimized: false,
            cloaked: false, normal: true, opaque: true }
    }
    #[test]
    fn native_modes_exclude_browsers_terminals_and_noncontrol_windows() {
        let monitors = [monitor("main", 0, 1.0)];
        for exe in ["chrome.exe", "msedge.exe", "windowsterminal.exe", "cmd.exe", "code.exe", "codex-helper.exe"] {
            assert!(native_target(&[window(1, exe, rect(20, 20, 800, 600))], &monitors, 99, None, None).is_none());
        }
        for exe in NATIVE_AI_APPS {
            let ai = window(1, exe, rect(20, 20, 800, 600));
            assert!(native_target(&[ai.clone()], &monitors, 99, None, None).is_some());
            for excluded in [NativeWindow { visible: false, ..ai.clone() }, NativeWindow { minimized: true, ..ai.clone() },
                NativeWindow { cloaked: true, ..ai.clone() }, NativeWindow { normal: false, ..ai.clone() },
                NativeWindow { pid: 99, ..ai.clone() }, NativeWindow { rect: rect(1300, 0, 800, 600), ..ai.clone() },
                NativeWindow { rect: rect(0, 0, 100, 50), ..ai.clone() }] {
                assert!(native_target(&[excluded], &monitors, 99, None, None).is_none());
            }
        }
    }
    #[test]
    fn native_modes_use_union_occlusion_and_keep_partially_visible_windows() {
        let monitors = [monitor("main", 0, 1.0)];
        let ai = window(1, "Codex.exe", rect(0, 0, 800, 600));
        let left = window(2, "other.exe", rect(0, 0, 400, 600));
        let right = window(3, "other.exe", rect(400, 0, 400, 600));
        let choose = |ws: &[NativeWindow]| native_target(ws, &monitors, 99, None, None).map(|w| w.id);
        assert_eq!(choose(&[left.clone(), right, ai.clone()]), None, "two higher windows jointly cover the target");
        assert_eq!(choose(&[left.clone(), ai.clone()]), Some(1), "partial cover retains visibility");
        assert_eq!(choose(&[ai.clone(), left.clone()]), Some(1), "lower windows cannot cover higher targets");
        assert_eq!(choose(&[window(4, "other.exe", ai.rect), ai.clone()]), None, "single-window full cover");
        assert_eq!(choose(&[NativeWindow { opaque: false, rect: ai.rect, ..left.clone() }, ai.clone()]), Some(1));
        assert_eq!(choose(&[NativeWindow { pid: 99, rect: ai.rect, ..left.clone() }, ai.clone()]), Some(1), "own overlays do not erase the target");
        let offscreen = NativeWindow { rect: rect(-400, 0, 800, 600), ..ai };
        assert_eq!(choose(&[left, offscreen]), None, "offscreen remnants cannot prove visibility");
    }
    #[test]
    fn target_selection_prefers_active_then_previous_eligible_native_window() {
        let monitors = [monitor("main", 0, 1.0)];
        let windows = [window(1, "claude.exe", rect(0, 0, 400, 500)), window(2, "cursor.exe", rect(500, 0, 400, 500))];
        assert_eq!(native_target(&windows, &monitors, 99, Some(2), Some(1)).map(|w| w.id), Some(2));
        assert_eq!(native_target(&windows, &monitors, 99, Some(98), Some(2)).map(|w| w.id), Some(2));
    }
    #[test]
    fn attachment_uses_visible_intersection_dpi_and_never_mutates_the_saved_place() {
        let monitors = [monitor("left", -1200, 1.0), monitor("main", 0, 2.0)];
        let saved = DockPlace { monitor: "left".into(), h: HAnchor::Free, v: VAnchor::Free, x: 40.0, y: 400.0 };
        let free_before = restore(&saved, &monitors, (250.0, 34.0));
        let attached = attach_frame(rect(1050, 50, 900, 600), &monitors, (250.0, 34.0)).unwrap();
        assert_eq!((attached.right - attached.left, attached.bottom - attached.top), (500, 68));
        assert!(attached.left >= 12 && attached.right <= 1188 && attached.top >= 12 && attached.bottom <= 848,
                "offscreen midpoint still uses the intersecting display and clamps to its work area");
        let left = attach_frame(rect(-1100, 50, 1300, 600), &monitors, (250.0, 34.0)).unwrap();
        assert!(left.right <= 0 && left.right - left.left == 250, "greatest intersection picks the left display");
        assert_eq!(restore(&saved, &monitors, (250.0, 34.0)), free_before, "switching modes restores the unchanged free position");
    }
    #[test]
    fn utility_overlays_occlude_and_known_zero_alpha_is_invisible() {
        let monitors = [monitor("main", 0, 1.0)];
        let ai = window(1, "codex.exe", rect(0, 0, 800, 600));
        let tool = NativeWindow { normal: false, ..window(2, "utility.exe", ai.rect) };
        assert!(native_target(&[tool.clone(), ai.clone()], &monitors, 99, None, None).is_none(),
                "a non-target opaque utility still fully occludes the AI window");
        assert!(native_target(&[NativeWindow { opaque: false, ..tool }, ai.clone()], &monitors, 99, None, None).is_some());
        assert!(!native_alpha_visible(true, Some(0)));
        assert!(native_alpha_visible(true, Some(128)) && native_alpha_visible(true, None));
        assert!(native_alpha_visible(false, None));
        let transparent = NativeWindow { visible: native_alpha_visible(true, Some(0)), opaque: false, ..ai };
        assert!(native_target(&[transparent], &monitors, 99, None, None).is_none());
    }
    #[test]
    fn queued_placement_and_probe_reject_changed_modes_targets_or_interactions() {
        let queued = PlacementGuard { generation: 7, mode: "attach_ai".into(), show_dock: true,
            dragging: false, held: false, target: Some((1, rect(0, 0, 800, 600))) };
        assert!(queued.can_apply(&queued) && queued.can_publish_probe(&queued));
        for current in [PlacementGuard { generation: 8, ..queued.clone() },
            PlacementGuard { mode: "manual".into(), ..queued.clone() },
            PlacementGuard { show_dock: false, ..queued.clone() },
            PlacementGuard { dragging: true, ..queued.clone() },
            PlacementGuard { held: true, ..queued.clone() },
            PlacementGuard { target: Some((2, rect(0, 0, 800, 600))), ..queued.clone() },
            PlacementGuard { target: Some((1, rect(20, 0, 800, 600))), ..queued.clone() }] {
            assert!(!queued.can_apply(&current) && !queued.can_publish_probe(&current));
        }
        let held = PlacementGuard { held: true, ..queued.clone() };
        assert!(!held.can_apply(&held) && !held.can_publish_probe(&held), "held attachment freezes its current frame");
        let manual = PlacementGuard { mode: "manual".into(), target: None, held: true, ..queued };
        assert!(manual.can_apply(&manual), "a current manual layout can still size a panel interaction");
    }

    #[test]
    fn hidden_preference_wins_and_interactions_hold_only_enabled_docks() {
        for mode in ["manual", "visible_ai", "attach_ai"] {
            for held in [false, true] { for found in [false, true] {
                assert!(!native_mode_visible(false, mode, held, found), "Show dock off always wins");
            }}
        }
        for mode in ["visible_ai", "attach_ai"] {
            assert!(!native_mode_visible(true, mode, false, false));
            assert!(native_mode_visible(true, mode, false, true));
            assert!(native_mode_visible(true, mode, true, false), "panel, pin, hover and drag hold the last frame");
        }
        assert!(native_mode_visible(true, "manual", false, false));
    }
}
