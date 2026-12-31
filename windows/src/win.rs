//! Small Win32 helpers declared by hand (kernel32, user32, dwmapi, shell32, advapi32, iphlpapi,
//! ntdll): process discovery, listening ports, window z-order, fullscreen detection, theme.
#![allow(non_snake_case, clippy::upper_case_acronyms)]

use std::ffi::c_void;
#[cfg(windows)]
use std::os::windows::ffi::OsStrExt;

#[cfg(not(windows))]
pub trait OsStrExt {
    fn encode_wide(&self) -> Box<dyn Iterator<Item = u16> + '_>;
}
#[cfg(not(windows))]
impl OsStrExt for std::ffi::OsStr {
    fn encode_wide(&self) -> Box<dyn Iterator<Item = u16> + '_> {
        let s = self.to_string_lossy();
        Box::new(s.encode_utf16().collect::<Vec<_>>().into_iter())
    }
}

pub type HANDLE = *mut c_void;
pub type HWND = *mut c_void;

#[repr(C)]
#[derive(Clone, Copy, Default, Debug, PartialEq)]
pub struct RECT {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

#[repr(C)]
#[derive(Clone, Copy, Default, Debug)]
pub struct POINT {
    pub x: i32,
    pub y: i32,
}

#[repr(C)]
struct PROCESSENTRY32W {
    dwSize: u32,
    cntUsage: u32,
    th32ProcessID: u32,
    th32DefaultHeapID: usize,
    th32ModuleID: u32,
    cntThreads: u32,
    th32ParentProcessID: u32,
    pcPriClassBase: i32,
    dwFlags: u32,
    szExeFile: [u16; 260],
}

#[repr(C)]
struct NOTIFYICONDATAW {
    cbSize: u32,
    hWnd: HWND,
    uID: u32,
    uFlags: u32,
    uCallbackMessage: u32,
    hIcon: HANDLE,
    szTip: [u16; 128],
    dwState: u32,
    dwStateMask: u32,
    szInfo: [u16; 256],
    uVersion: u32,
    szInfoTitle: [u16; 64],
    dwInfoFlags: u32,
    guidItem: [u8; 16],
    hBalloonIcon: HANDLE,
}

#[repr(C)]
struct MONITORINFO {
    cbSize: u32,
    rcMonitor: RECT,
    rcWork: RECT,
    dwFlags: u32,
}

#[repr(C)]
struct MONITORINFOEXW {
    info: MONITORINFO,
    szDevice: [u16; 32],
}

/// One display, in physical pixels, with the DPI scale it applies to our windows.
#[derive(Clone, Debug, PartialEq)]
pub struct Monitor {
    /// Device name (`\\.\DISPLAY1`), used to remember which monitor the dock lives on. It
    /// usually survives a reboot but can renumber after docking, undocking or GPU changes,
    /// in which case the dock falls back to the primary monitor.
    pub name: String,
    pub rect: RECT,
    pub work: RECT,
    pub scale: f64,
    pub primary: bool,
}

/// The top-level window under a point.
pub struct WindowProbe {
    pub hwnd: isize,
    pub pid: u32,
    pub class: String,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct MIB_TCPROW_OWNER_PID {
    dwState: u32,
    dwLocalAddr: u32,
    dwLocalPort: u32,
    dwRemoteAddr: u32,
    dwRemotePort: u32,
    dwOwningPid: u32,
}

#[repr(C)]
struct UNICODE_STRING {
    Length: u16,
    MaximumLength: u16,
    Buffer: *mut u16,
}

#[repr(C)]
struct EXCEPTION_RECORD {
    ExceptionCode: u32,
    ExceptionFlags: u32,
    ExceptionRecord: *mut EXCEPTION_RECORD,
    ExceptionAddress: *mut c_void,
    NumberParameters: u32,
    ExceptionInformation: [usize; 15],
}

#[repr(C)]
struct EXCEPTION_POINTERS {
    ExceptionRecord: *mut EXCEPTION_RECORD,
    ContextRecord: *mut c_void,
}

type ExceptionFilter = unsafe extern "system" fn(*const EXCEPTION_POINTERS) -> i32;

#[cfg(windows)]
#[link(name = "kernel32")]
extern "system" {
    fn CreateToolhelp32Snapshot(flags: u32, pid: u32) -> HANDLE;
    fn Process32FirstW(snapshot: HANDLE, entry: *mut PROCESSENTRY32W) -> i32;
    fn Process32NextW(snapshot: HANDLE, entry: *mut PROCESSENTRY32W) -> i32;
    fn OpenProcess(access: u32, inherit: i32, pid: u32) -> HANDLE;
    fn QueryFullProcessImageNameW(process: HANDLE, flags: u32, name: *mut u16, size: *mut u32) -> i32;
    fn CloseHandle(handle: HANDLE) -> i32;
    fn AttachConsole(pid: u32) -> i32;
    fn GetCurrentThread() -> HANDLE;
    fn ProcessIdToSessionId(pid: u32, session: *mut u32) -> i32;
    fn SetThreadPriority(thread: HANDLE, priority: i32) -> i32;
    fn SetUnhandledExceptionFilter(filter: Option<ExceptionFilter>) -> Option<ExceptionFilter>;
    fn GetModuleHandleExW(flags: u32, name: *const u16, module: *mut HANDLE) -> i32;
    fn GetModuleFileNameW(module: HANDLE, name: *mut u16, size: u32) -> u32;
}

#[cfg(windows)]
#[link(name = "user32")]
extern "system" {
    fn GetProcessWindowStation() -> HANDLE;
    fn GetUserObjectInformationW(object: HANDLE, index: i32, info: *mut c_void, length: u32, needed: *mut u32) -> i32;
    fn SetWindowPos(hwnd: HWND, after: HWND, x: i32, y: i32, cx: i32, cy: i32, flags: u32) -> i32;
    fn GetForegroundWindow() -> HWND;
    fn GetTopWindow(hwnd: HWND) -> HWND;
    fn GetWindow(hwnd: HWND, command: u32) -> HWND;
    fn IsIconic(hwnd: HWND) -> i32;
    fn GetLayeredWindowAttributes(hwnd: HWND, key: *mut u32, alpha: *mut u8, flags: *mut u32) -> i32;
    fn GetWindowRect(hwnd: HWND, rect: *mut RECT) -> i32;
    fn GetClassNameW(hwnd: HWND, name: *mut u16, max: i32) -> i32;
    fn GetCursorPos(point: *mut POINT) -> i32;
    fn GetAsyncKeyState(key: i32) -> i16;
    fn ShowWindow(hwnd: HWND, command: i32) -> i32;
    fn IsWindowVisible(hwnd: HWND) -> i32;
    fn MonitorFromWindow(hwnd: HWND, flags: u32) -> HANDLE;
    fn MonitorFromPoint(point: POINT, flags: u32) -> HANDLE;
    fn GetMonitorInfoW(monitor: HANDLE, info: *mut MONITORINFO) -> i32;
    fn GetWindowThreadProcessId(hwnd: HWND, pid: *mut u32) -> u32;
    fn GetWindowLongPtrW(hwnd: HWND, index: i32) -> isize;
    fn SetWindowLongPtrW(hwnd: HWND, index: i32, value: isize) -> isize;
    fn GetShellWindow() -> HWND;
    fn SetForegroundWindow(hwnd: HWND) -> i32;
    fn AllowSetForegroundWindow(process_id: u32) -> i32;
    fn WindowFromPoint(point: POINT) -> HWND;
    fn GetAncestor(hwnd: HWND, flags: u32) -> HWND;
    fn GetWindowTextW(hwnd: HWND, text: *mut u16, max: i32) -> i32;
    fn EnumDisplayMonitors(hdc: HANDLE, clip: *const RECT, callback: MonitorEnumProc, data: isize) -> i32;
}

type MonitorEnumProc = unsafe extern "system" fn(HANDLE, HANDLE, *mut RECT, isize) -> i32;

#[cfg(windows)]
#[link(name = "shcore")]
extern "system" {
    fn GetDpiForMonitor(monitor: HANDLE, kind: u32, x: *mut u32, y: *mut u32) -> i32;
}

#[repr(C)]
struct MARGINS {
    left: i32,
    right: i32,
    top: i32,
    bottom: i32,
}

#[cfg(windows)]
#[link(name = "dwmapi")]
extern "system" {
    fn DwmGetWindowAttribute(hwnd: HWND, attribute: u32, value: *mut c_void, size: u32) -> i32;
    fn DwmSetWindowAttribute(hwnd: HWND, attribute: u32, value: *const c_void, size: u32) -> i32;
    fn DwmExtendFrameIntoClientArea(hwnd: HWND, margins: *const MARGINS) -> i32;
}

#[cfg(windows)]
#[link(name = "shell32")]
extern "system" {
    fn SHQueryUserNotificationState(state: *mut i32) -> i32;
    fn Shell_NotifyIconW(message: u32, data: *mut NOTIFYICONDATAW) -> i32;
    fn ShellExecuteW(hwnd: HWND, operation: *const u16, file: *const u16, parameters: *const u16, directory: *const u16, show: i32) -> isize;
}

#[cfg(windows)]
#[link(name = "advapi32")]
extern "system" {
    fn RegGetValueW(key: isize, subkey: *const u16, value: *const u16, flags: u32, kind: *mut u32, data: *mut c_void, size: *mut u32) -> i32;
}

type SubclassProc = unsafe extern "system" fn(HWND, u32, usize, isize, usize, usize) -> isize;

#[cfg(windows)]
#[link(name = "comctl32")]
extern "system" {
    fn SetWindowSubclass(hwnd: HWND, procedure: SubclassProc, id: usize, data: usize) -> i32;
    fn DefSubclassProc(hwnd: HWND, message: u32, wparam: usize, lparam: isize) -> isize;
}

#[cfg(windows)]
#[link(name = "iphlpapi")]
extern "system" {
    fn GetExtendedTcpTable(table: *mut c_void, size: *mut u32, order: i32, family: u32, class: i32, reserved: u32) -> u32;
}

#[cfg(windows)]
#[link(name = "ntdll")]
extern "system" {
    fn NtQueryInformationProcess(process: HANDLE, class: u32, info: *mut c_void, length: u32, returned: *mut u32) -> i32;
}

#[cfg(not(windows))]
#[allow(unused_variables, non_snake_case, dead_code)]
mod stubs {
    use super::*;
    pub unsafe fn CreateToolhelp32Snapshot(flags: u32, pid: u32) -> HANDLE { std::ptr::null_mut() }
    pub unsafe fn Process32FirstW(snapshot: HANDLE, entry: *mut PROCESSENTRY32W) -> i32 { 0 }
    pub unsafe fn Process32NextW(snapshot: HANDLE, entry: *mut PROCESSENTRY32W) -> i32 { 0 }
    pub unsafe fn OpenProcess(access: u32, inherit: i32, pid: u32) -> HANDLE { std::ptr::null_mut() }
    pub unsafe fn QueryFullProcessImageNameW(process: HANDLE, flags: u32, name: *mut u16, size: *mut u32) -> i32 { 0 }
    pub unsafe fn CloseHandle(handle: HANDLE) -> i32 { 1 }
    pub unsafe fn AttachConsole(pid: u32) -> i32 { 0 }
    pub unsafe fn GetCurrentThread() -> HANDLE { std::ptr::null_mut() }
    pub unsafe fn ProcessIdToSessionId(pid: u32, session: *mut u32) -> i32 { 0 }
    pub unsafe fn SetThreadPriority(thread: HANDLE, priority: i32) -> i32 { 1 }
    pub unsafe fn SetUnhandledExceptionFilter(filter: Option<ExceptionFilter>) -> Option<ExceptionFilter> { None }
    pub unsafe fn GetModuleHandleExW(flags: u32, name: *const u16, module: *mut HANDLE) -> i32 { 0 }
    pub unsafe fn GetModuleFileNameW(module: HANDLE, name: *mut u16, size: u32) -> u32 { 0 }
    pub unsafe fn GetProcessWindowStation() -> HANDLE { std::ptr::null_mut() }
    pub unsafe fn GetUserObjectInformationW(object: HANDLE, index: i32, info: *mut c_void, length: u32, needed: *mut u32) -> i32 { 0 }
    pub unsafe fn SetWindowPos(hwnd: HWND, after: HWND, x: i32, y: i32, cx: i32, cy: i32, flags: u32) -> i32 { 1 }
    pub unsafe fn GetForegroundWindow() -> HWND { std::ptr::null_mut() }
    pub unsafe fn GetTopWindow(hwnd: HWND) -> HWND { std::ptr::null_mut() }
    pub unsafe fn GetWindow(hwnd: HWND, command: u32) -> HWND { std::ptr::null_mut() }
    pub unsafe fn IsIconic(hwnd: HWND) -> i32 { 0 }
    pub unsafe fn GetLayeredWindowAttributes(hwnd: HWND, key: *mut u32, alpha: *mut u8, flags: *mut u32) -> i32 { 0 }
    pub unsafe fn GetWindowRect(hwnd: HWND, rect: *mut RECT) -> i32 { 0 }
    pub unsafe fn GetClassNameW(hwnd: HWND, name: *mut u16, max: i32) -> i32 { 0 }
    pub unsafe fn GetCursorPos(point: *mut POINT) -> i32 { 0 }
    pub unsafe fn GetAsyncKeyState(key: i32) -> i16 { 0 }
    pub unsafe fn ShowWindow(hwnd: HWND, command: i32) -> i32 { 0 }
    pub unsafe fn IsWindowVisible(hwnd: HWND) -> i32 { 0 }
    pub unsafe fn MonitorFromWindow(hwnd: HWND, flags: u32) -> HANDLE { std::ptr::null_mut() }
    pub unsafe fn MonitorFromPoint(point: POINT, flags: u32) -> HANDLE { std::ptr::null_mut() }
    pub unsafe fn GetMonitorInfoW(monitor: HANDLE, info: *mut MONITORINFO) -> i32 { 0 }
    pub unsafe fn GetWindowThreadProcessId(hwnd: HWND, pid: *mut u32) -> u32 { 0 }
    pub unsafe fn GetWindowLongPtrW(hwnd: HWND, index: i32) -> isize { 0 }
    pub unsafe fn SetWindowLongPtrW(hwnd: HWND, index: i32, value: isize) -> isize { 0 }
    pub unsafe fn GetShellWindow() -> HWND { std::ptr::null_mut() }
    pub unsafe fn SetForegroundWindow(hwnd: HWND) -> i32 { 1 }
    pub unsafe fn AllowSetForegroundWindow(process_id: u32) -> i32 { 1 }
    pub unsafe fn WindowFromPoint(point: POINT) -> HWND { std::ptr::null_mut() }
    pub unsafe fn GetAncestor(hwnd: HWND, flags: u32) -> HWND { std::ptr::null_mut() }
    pub unsafe fn GetWindowTextW(hwnd: HWND, text: *mut u16, max: i32) -> i32 { 0 }
    pub unsafe fn EnumDisplayMonitors(hdc: HANDLE, clip: *const RECT, callback: MonitorEnumProc, data: isize) -> i32 { 0 }
    pub unsafe fn GetDpiForMonitor(monitor: HANDLE, kind: u32, x: *mut u32, y: *mut u32) -> i32 { 0 }
    pub unsafe fn DwmGetWindowAttribute(hwnd: HWND, attribute: u32, value: *mut c_void, size: u32) -> i32 { -1 }
    pub unsafe fn DwmSetWindowAttribute(hwnd: HWND, attribute: u32, value: *const c_void, size: u32) -> i32 { 0 }
    pub unsafe fn DwmExtendFrameIntoClientArea(hwnd: HWND, margins: *const MARGINS) -> i32 { 0 }
    pub unsafe fn SHQueryUserNotificationState(state: *mut i32) -> i32 { 0 }
    pub unsafe fn Shell_NotifyIconW(message: u32, data: *mut NOTIFYICONDATAW) -> i32 { 0 }
    pub unsafe fn ShellExecuteW(hwnd: HWND, operation: *const u16, file: *const u16, parameters: *const u16, directory: *const u16, show: i32) -> isize { 0 }
    pub unsafe fn RegGetValueW(key: isize, subkey: *const u16, value: *const u16, flags: u32, kind: *mut u32, data: *mut c_void, size: *mut u32) -> i32 { 1 }
    pub unsafe fn SetWindowSubclass(hwnd: HWND, procedure: SubclassProc, id: usize, data: usize) -> i32 { 1 }
    pub unsafe fn DefSubclassProc(hwnd: HWND, message: u32, wparam: usize, lparam: isize) -> isize { 0 }
    pub unsafe fn GetExtendedTcpTable(table: *mut c_void, size: *mut u32, order: i32, family: u32, class: i32, reserved: u32) -> u32 { 1 }
    pub unsafe fn NtQueryInformationProcess(process: HANDLE, class: u32, info: *mut c_void, length: u32, returned: *mut u32) -> i32 { -1 }
}

#[cfg(not(windows))]
use stubs::*;

const INVALID_HANDLE_VALUE: HANDLE = -1isize as HANDLE;
const TH32CS_SNAPPROCESS: u32 = 0x2;
const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
const PROCESS_COMMAND_LINE_INFORMATION: u32 = 60;
const HWND_TOPMOST: HWND = -1isize as HWND;
const SWP_NOSIZE: u32 = 0x1;
const SWP_NOMOVE: u32 = 0x2;
const SWP_NOACTIVATE: u32 = 0x10;
const SWP_NOOWNERZORDER: u32 = 0x200;
const SW_SHOWNOACTIVATE: i32 = 4;
const SW_HIDE: i32 = 0;
const MONITOR_DEFAULTTOPRIMARY: u32 = 1;
const MONITOR_DEFAULTTONEAREST: u32 = 2;
const GWL_EXSTYLE: i32 = -20;
const WS_EX_NOACTIVATE: isize = 0x0800_0000;
const WS_EX_TOOLWINDOW: isize = 0x0000_0080;
const HKEY_CURRENT_USER: isize = 0x8000_0001u32 as i32 as isize;
const RRF_RT_REG_DWORD: u32 = 0x10;

pub fn wide(text: &str) -> Vec<u16> {
    std::ffi::OsStr::new(text).encode_wide().chain(std::iter::once(0)).collect()
}

fn from_wide(buffer: &[u16]) -> String {
    let end = buffer.iter().position(|c| *c == 0).unwrap_or(buffer.len());
    String::from_utf16_lossy(&buffer[..end])
}

/// (pid, executable file name) for every process.
pub fn processes() -> Vec<(u32, String)> {
    let mut list = Vec::new();
    unsafe {
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if snapshot == INVALID_HANDLE_VALUE || snapshot.is_null() {
            return list;
        }
        let mut entry: PROCESSENTRY32W = std::mem::zeroed();
        entry.dwSize = std::mem::size_of::<PROCESSENTRY32W>() as u32;
        if Process32FirstW(snapshot, &mut entry) != 0 {
            loop {
                list.push((entry.th32ProcessID, from_wide(&entry.szExeFile)));
                if Process32NextW(snapshot, &mut entry) == 0 {
                    break;
                }
            }
        }
        CloseHandle(snapshot);
    }
    list
}

pub fn process_image_path(pid: u32) -> Option<String> {
    unsafe {
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if process.is_null() {
            return None;
        }
        let mut stack_buf = [0u16; 512];
        let mut size = stack_buf.len() as u32;
        if QueryFullProcessImageNameW(process, 0, stack_buf.as_mut_ptr(), &mut size) != 0 {
            CloseHandle(process);
            return Some(String::from_utf16_lossy(&stack_buf[..size as usize]));
        }
        // Only retry with a heap buffer on ERROR_INSUFFICIENT_BUFFER (122), not access-denied processes.
        if std::io::Error::last_os_error().raw_os_error() != Some(122) {
            CloseHandle(process);
            return None;
        }
        let mut heap_buf = vec![0u16; 8192];
        let mut heap_size = heap_buf.len() as u32;
        let ok = QueryFullProcessImageNameW(process, 0, heap_buf.as_mut_ptr(), &mut heap_size);
        CloseHandle(process);
        (ok != 0).then(|| String::from_utf16_lossy(&heap_buf[..heap_size as usize]))
    }
}

/// The full command line of a process owned by this user (Windows 8.1+).
pub fn process_command_line(pid: u32) -> Option<String> {
    unsafe {
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if process.is_null() {
            return None;
        }
        let mut needed = 0u32;
        let _ = NtQueryInformationProcess(process, PROCESS_COMMAND_LINE_INFORMATION, std::ptr::null_mut(), 0, &mut needed);
        let mut result = None;
        if needed > 0 && needed < 1 << 20 {
            // u64 storage keeps the UNICODE_STRING header aligned.
            let mut buffer = vec![0u64; (needed as usize + 7) / 8 + 1];
            let length = (buffer.len() * 8) as u32;
            let status = NtQueryInformationProcess(process, PROCESS_COMMAND_LINE_INFORMATION, buffer.as_mut_ptr() as *mut c_void, length, &mut needed);
            if status >= 0 {
                let header = &*(buffer.as_ptr() as *const UNICODE_STRING);
                if !header.Buffer.is_null() {
                    let chars = std::slice::from_raw_parts(header.Buffer, header.Length as usize / 2);
                    result = Some(String::from_utf16_lossy(chars));
                }
            }
        }
        CloseHandle(process);
        result
    }
}

/// IPv4 TCP ports a process listens on, with the bound address.
pub fn listening_ports(pid: u32) -> Vec<(u16, [u8; 4])> {
    const AF_INET: u32 = 2;
    const TCP_TABLE_OWNER_PID_LISTENER: i32 = 3;
    let mut ports = Vec::new();
    unsafe {
        let mut size = 0u32;
        GetExtendedTcpTable(std::ptr::null_mut(), &mut size, 0, AF_INET, TCP_TABLE_OWNER_PID_LISTENER, 0);
        if size == 0 || size > 16 << 20 {
            return ports;
        }
        let mut buffer = vec![0u32; size as usize / 4 + 1];
        if GetExtendedTcpTable(buffer.as_mut_ptr() as *mut c_void, &mut size, 0, AF_INET, TCP_TABLE_OWNER_PID_LISTENER, 0) != 0 {
            return ports;
        }
        let count = buffer[0] as usize;
        let rows = std::slice::from_raw_parts(buffer.as_ptr().add(1) as *const MIB_TCPROW_OWNER_PID, count);
        for row in rows {
            if row.dwOwningPid == pid {
                let port = u16::from_be((row.dwLocalPort & 0xFFFF) as u16);
                ports.push((port, row.dwLocalAddr.to_ne_bytes()));
            }
        }
    }
    ports.sort();
    ports.dedup();
    ports
}

/// The single-instance plugin forwards within a Windows session only. A service/SSH launch
/// must fail closed before constructing a GUI or starting provider work.
pub fn interactive_gui_session() -> bool {
    #[repr(C)]
    struct UserObjectFlags { inherit: i32, reserved: i32, flags: u32 }
    unsafe {
        let mut session = 0;
        let session = (ProcessIdToSessionId(std::process::id(), &mut session) != 0).then_some(session);
        let station = GetProcessWindowStation();
        let mut flags = UserObjectFlags { inherit: 0, reserved: 0, flags: 0 };
        let visible = if station.is_null() { None } else {
            (GetUserObjectInformationW(station, 1, &mut flags as *mut _ as *mut c_void,
                std::mem::size_of::<UserObjectFlags>() as u32, std::ptr::null_mut()) != 0).then_some(flags.flags & 1 != 0)
        };
        gui_session_allowed(session, visible)
    }
}

fn gui_session_allowed(session: Option<u32>, visible_station: Option<bool>) -> bool {
    session.is_some_and(|id| id != 0) && visible_station == Some(true)
}

#[cfg(test)]
mod session_tests {
    #[test]
    fn notification_text_is_cut_to_fit_with_a_terminator() {
        let mut field = [7u16; 4];
        super::fill_wide(&mut field, "Codex");
        assert_eq!(field, [b'C' as u16, b'o' as u16, b'd' as u16, 0]);
        super::fill_wide(&mut field, "");
        assert_eq!(field[0], 0);
    }

    #[test]
    fn gui_controls_reject_ssh_service_and_unknown_sessions() {
        for session in [None, Some(0), Some(1), Some(2)] {
            for visible in [None, Some(false), Some(true)] {
                assert_eq!(super::gui_session_allowed(session, visible),
                    matches!(session, Some(1) | Some(2)) && visible == Some(true));
            }
        }
    }
}

/// For CLI flags in the GUI build: print to the console that started us, if any.
pub fn attach_parent_console() -> bool {
    unsafe { AttachConsole(0xFFFF_FFFF) != 0 }
}

/// Lowers the calling thread's CPU priority (log scans must never compete with the user).
pub fn lower_thread_priority() {
    const THREAD_PRIORITY_BELOW_NORMAL: i32 = -1;
    unsafe {
        SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_BELOW_NORMAL);
    }
}

pub fn set_topmost(hwnd: HWND) {
    unsafe {
        SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER);
    }
}

/// Moves and sizes a window in physical pixels without activating it, keeping it topmost.
pub fn place(hwnd: HWND, x: i32, y: i32, width: i32, height: i32) {
    unsafe {
        SetWindowPos(hwnd, HWND_TOPMOST, x, y, width, height, SWP_NOACTIVATE | SWP_NOOWNERZORDER);
    }
}

pub fn show_no_activate(hwnd: HWND) {
    unsafe {
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
    }
}

pub fn hide(hwnd: HWND) {
    unsafe {
        ShowWindow(hwnd, SW_HIDE);
    }
}

pub fn is_visible(hwnd: HWND) -> bool {
    unsafe { IsWindowVisible(hwnd) != 0 }
}

/// Turns a window into a borderless popup: no caption, system menu or sizing frame, so the
/// client area is the whole window and DWM draws no title bar over the backdrop.
pub fn make_popup(hwnd: HWND) {
    const GWL_STYLE: i32 = -16;
    const WS_POPUP: isize = 0x8000_0000u32 as i32 as isize;
    const WS_CAPTION: isize = 0x00C0_0000;
    const WS_SYSMENU: isize = 0x0008_0000;
    const WS_THICKFRAME: isize = 0x0004_0000;
    const WS_MINIMIZEBOX: isize = 0x0002_0000;
    const WS_MAXIMIZEBOX: isize = 0x0001_0000;
    const WS_CLIPCHILDREN: isize = 0x0200_0000;
    const SWP_NOZORDER: u32 = 0x4;
    const SWP_FRAMECHANGED: u32 = 0x20;
    unsafe {
        let style = GetWindowLongPtrW(hwnd, GWL_STYLE);
        let cleared = style & !(WS_CAPTION | WS_SYSMENU | WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX);
        SetWindowLongPtrW(hwnd, GWL_STYLE, cleared | WS_POPUP | WS_CLIPCHILDREN);
        SetWindowPos(hwnd, std::ptr::null_mut(), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
    }
}

unsafe extern "system" fn frameless_proc(hwnd: HWND, message: u32, wparam: usize, lparam: isize, _id: usize, _data: usize) -> isize {
    const WM_NCPAINT: u32 = 0x0085;
    const WM_NCACTIVATE: u32 = 0x0086;
    match message {
        // lParam -1 lets activation proceed without repainting a caption over the backdrop.
        WM_NCACTIVATE => DefSubclassProc(hwnd, message, wparam, -1),
        WM_NCPAINT => 0,
        _ => DefSubclassProc(hwnd, message, wparam, lparam),
    }
}

/// Stops Windows from painting a classic caption strip when a frameless window is activated.
/// Must run on the window's own (UI) thread.
pub fn suppress_caption(hwnd: HWND) {
    unsafe {
        SetWindowSubclass(hwnd, frameless_proc, 0xA1_3E7E, 0);
    }
}

/// Shows and activates a window (the panel), so it receives keyboard input and blur events.
pub fn show_activate(hwnd: HWND) {
    const SW_SHOW: i32 = 5;
    unsafe {
        ShowWindow(hwnd, SW_SHOW);
        SetForegroundWindow(hwnd);
    }
}

/// Current visible native bounds, also used to reject an attachment whose target moved in flight.
pub fn native_window_bounds(window: HWND) -> Option<RECT> {
    unsafe {
        if IsWindowVisible(window) == 0 || IsIconic(window) != 0 { return None; }
        let mut cloaked = 0u32;
        if DwmGetWindowAttribute(window, 14, &mut cloaked as *mut _ as *mut c_void, 4) != 0 || cloaked != 0 { return None; }
        let mut rect = window_rect(window);
        let _ = DwmGetWindowAttribute(window, 9, &mut rect as *mut _ as *mut c_void, std::mem::size_of::<RECT>() as u32);
        (rect.right > rect.left && rect.bottom > rect.top).then_some(rect)
    }
}

/// Bounded z-order metadata snapshot. Reads process image names, styles and bounds, never titles/pixels.
pub fn native_window_snapshot() -> (Vec<crate::dock::NativeWindow>, Option<isize>) {
    let mut windows = Vec::new();
    let mut images = std::collections::HashMap::new();
    unsafe {
        let foreground = GetForegroundWindow();
        let mut window = GetTopWindow(std::ptr::null_mut());
        for _ in 0..512 {
            if window.is_null() { break; }
            let next = GetWindow(window, 2); // GW_HWNDNEXT: front to back.
            let mut pid = 0;
            GetWindowThreadProcessId(window, &mut pid);
            if pid != std::process::id() && IsWindowVisible(window) != 0 && IsIconic(window) == 0 {
                let ex_style = GetWindowLongPtrW(window, GWL_EXSTYLE);
                let normal = ex_style & WS_EX_TOOLWINDOW == 0 && GetWindowLongPtrW(window, -16) & 0x4000_0000 == 0
                    && window != GetShellWindow() && class_name(window) != crate::dock::CONSOLE_CLASS;
                let mut cloaked = 0u32;
                let cloak_known = DwmGetWindowAttribute(window, 14, &mut cloaked as *mut _ as *mut c_void, 4) == 0;
                let mut rect = window_rect(window);
                let _ = DwmGetWindowAttribute(window, 9, &mut rect as *mut _ as *mut c_void, std::mem::size_of::<RECT>() as u32);
                let mut alpha = 0u8;
                let mut key = 0u32;
                let mut flags = 0u32;
                let layered = ex_style & 0x0008_0000 != 0;
                let opacity = (layered && GetLayeredWindowAttributes(window, &mut key, &mut alpha, &mut flags) != 0
                    && flags & 2 != 0).then_some(alpha);
                let visible = crate::dock::native_alpha_visible(layered, opacity);
                let opaque = !layered || (opacity == Some(255) && flags & 1 == 0);
                let exe = images.entry(pid).or_insert_with(|| process_image_path(pid).map(|p| crate::dock::exe_name(&p)).unwrap_or_default()).clone();
                windows.push(crate::dock::NativeWindow { id: window as isize, pid, exe, rect, visible,
                    minimized: false, cloaked: !cloak_known || cloaked != 0, normal, opaque });
            }
            window = next;
        }
        (windows, (!foreground.is_null()).then_some(foreground as isize))
    }
}

pub fn is_foreground(hwnd: HWND) -> bool {
    unsafe { GetForegroundWindow() == hwnd }
}

/// Lets whichever process this launch forwards to (the running instance) take the foreground;
/// without it, Windows refuses the panel's SetForegroundWindow after a second launch.
pub fn allow_foreground_handoff() {
    const ASFW_ANY: u32 = u32::MAX;
    unsafe {
        AllowSetForegroundWindow(ASFW_ANY);
    }
}

/// Tool window that never takes focus (tooltips).
pub fn make_no_activate(hwnd: HWND) {
    unsafe {
        let style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, style | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW);
    }
}

pub fn window_rect(hwnd: HWND) -> RECT {
    let mut rect = RECT::default();
    unsafe {
        GetWindowRect(hwnd, &mut rect);
    }
    rect
}

pub fn cursor_pos() -> (i32, i32) {
    let mut point = POINT::default();
    unsafe {
        GetCursorPos(&mut point);
    }
    (point.x, point.y)
}

pub fn left_button_down() -> bool {
    unsafe { (GetAsyncKeyState(0x01) as u16 & 0x8000) != 0 }
}

/// (monitor rect, work area) of the primary monitor in physical pixels.
pub fn primary_monitor() -> (RECT, RECT) {
    unsafe {
        let monitor = MonitorFromPoint(POINT { x: 0, y: 0 }, MONITOR_DEFAULTTOPRIMARY);
        let mut info: MONITORINFO = std::mem::zeroed();
        info.cbSize = std::mem::size_of::<MONITORINFO>() as u32;
        GetMonitorInfoW(monitor, &mut info);
        (info.rcMonitor, info.rcWork)
    }
}

/// Every monitor, in physical pixels; the primary first. Empty only if enumeration fails.
pub fn monitors() -> Vec<Monitor> {
    unsafe extern "system" fn collect(monitor: HANDLE, _dc: HANDLE, _rect: *mut RECT, data: isize) -> i32 {
        const MONITORINFOF_PRIMARY: u32 = 1;
        const MDT_EFFECTIVE_DPI: u32 = 0;
        let list = &mut *(data as *mut Vec<Monitor>);
        let mut info: MONITORINFOEXW = std::mem::zeroed();
        info.info.cbSize = std::mem::size_of::<MONITORINFOEXW>() as u32;
        if GetMonitorInfoW(monitor, &mut info as *mut MONITORINFOEXW as *mut MONITORINFO) != 0 {
            let (mut x, mut y) = (0u32, 0u32);
            let scale = if GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut x, &mut y) == 0 && x > 0 { x as f64 / 96.0 } else { 1.0 };
            list.push(Monitor {
                name: from_wide(&info.szDevice),
                rect: info.info.rcMonitor,
                work: info.info.rcWork,
                scale,
                primary: info.info.dwFlags & MONITORINFOF_PRIMARY != 0,
            });
        }
        1
    }
    let mut list: Vec<Monitor> = Vec::new();
    unsafe {
        EnumDisplayMonitors(std::ptr::null_mut(), std::ptr::null(), collect, &mut list as *mut Vec<Monitor> as isize);
    }
    list.sort_by_key(|m| !m.primary);
    list
}

/// Moves a window without resizing or activating it (its size follows the monitor's DPI).
pub fn move_to(hwnd: HWND, x: i32, y: i32) {
    unsafe {
        SetWindowPos(hwnd, HWND_TOPMOST, x, y, 0, 0, SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER);
    }
}

/// `place` for a size already computed for the target monitor's DPI: the move goes first so
/// the WM_DPICHANGED rescale that a monitor change triggers acts on the old size, then the
/// size is set on the new monitor without being scaled again.
pub fn place_across(hwnd: HWND, x: i32, y: i32, width: i32, height: i32) {
    move_to(hwnd, x, y);
    place(hwnd, x, y, width, height);
}

/// The top-level window under a screen point and the process that owns it. Classic console
/// windows (`ConsoleWindowClass`) report the console's client process, not conhost.exe.
pub fn window_at(x: i32, y: i32) -> Option<WindowProbe> {
    const GA_ROOT: u32 = 2;
    unsafe {
        let hit = WindowFromPoint(POINT { x, y });
        if hit.is_null() {
            return None;
        }
        let root = GetAncestor(hit, GA_ROOT);
        let root = if root.is_null() { hit } else { root };
        let mut pid = 0u32;
        GetWindowThreadProcessId(root, &mut pid);
        Some(WindowProbe { hwnd: root as isize, pid, class: class_name(root) })
    }
}

/// A window's title. For other processes this reads the cached text and never blocks.
pub fn window_title(hwnd: isize) -> String {
    let mut buffer = [0u16; 512];
    let length = unsafe { GetWindowTextW(hwnd as HWND, buffer.as_mut_ptr(), buffer.len() as i32) };
    String::from_utf16_lossy(&buffer[..length.clamp(0, buffer.len() as i32) as usize])
}

fn class_name(hwnd: HWND) -> String {
    let mut buffer = [0u16; 128];
    let length = unsafe { GetClassNameW(hwnd, buffer.as_mut_ptr(), buffer.len() as i32) };
    String::from_utf16_lossy(&buffer[..length.max(0) as usize])
}

/// True while a fullscreen app (game, video, presentation, F11 browser) covers the primary
/// monitor. Our own windows and the desktop never count.
pub fn fullscreen_app_active() -> bool {
    unsafe {
        let mut state = 0i32;
        // QUNS_BUSY = 2, QUNS_RUNNING_D3D_FULL_SCREEN = 3, QUNS_PRESENTATION_MODE = 4.
        if SHQueryUserNotificationState(&mut state) >= 0 && (2..=4).contains(&state) {
            return foreground_covers_primary().unwrap_or(true);
        }
        foreground_covers_primary().unwrap_or(false)
    }
}

fn foreground_covers_primary() -> Option<bool> {
    unsafe {
        let foreground = GetForegroundWindow();
        if foreground.is_null() || foreground == GetShellWindow() {
            return Some(false);
        }
        let mut pid = 0u32;
        GetWindowThreadProcessId(foreground, &mut pid);
        if pid == std::process::id() {
            return Some(false);
        }
        let class = class_name(foreground);
        if ["Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd"].contains(&class.as_str()) {
            return Some(false);
        }
        let monitor = MonitorFromWindow(foreground, MONITOR_DEFAULTTONEAREST);
        let mut info: MONITORINFO = std::mem::zeroed();
        info.cbSize = std::mem::size_of::<MONITORINFO>() as u32;
        GetMonitorInfoW(monitor, &mut info);
        let (primary, _) = primary_monitor();
        if info.rcMonitor != primary {
            return Some(false);
        }
        let rect = window_rect(foreground);
        Some(rect.left <= primary.left && rect.top <= primary.top && rect.right >= primary.right && rect.bottom >= primary.bottom)
    }
}

/// The Windows 11 acrylic material (DWMSBT_TRANSIENTWINDOW) behind the whole window, tinted for
/// the light or dark theme, with rounded corners. The web page above it is transparent.
pub fn apply_backdrop(hwnd: HWND, dark: bool) {
    const DWMWA_USE_IMMERSIVE_DARK_MODE: u32 = 20;
    const DWMWA_SYSTEMBACKDROP_TYPE: u32 = 38;
    const DWMSBT_TRANSIENTWINDOW: u32 = 3;
    unsafe {
        let margins = MARGINS { left: -1, right: -1, top: -1, bottom: -1 };
        DwmExtendFrameIntoClientArea(hwnd, &margins);
        let dark_value: u32 = dark as u32;
        DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark_value as *const u32 as *const c_void, 4);
        let backdrop = DWMSBT_TRANSIENTWINDOW;
        DwmSetWindowAttribute(hwnd, DWMWA_SYSTEMBACKDROP_TYPE, &backdrop as *const u32 as *const c_void, 4);
    }
    style_frame(hwnd, None);
}

/// Rounded corners and an optional border colour (COLORREF 0x00BBGGRR) on Windows 11.
pub fn style_frame(hwnd: HWND, border: Option<u32>) {
    const DWMWA_WINDOW_CORNER_PREFERENCE: u32 = 33;
    const DWMWA_BORDER_COLOR: u32 = 34;
    const DWMWCP_ROUND: u32 = 2;
    unsafe {
        let corner = DWMWCP_ROUND;
        DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &corner as *const u32 as *const c_void, 4);
        if let Some(color) = border {
            DwmSetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, &color as *const u32 as *const c_void, 4);
        }
    }
}

/// Opens an https URL, a folder or an app with the shell.
pub fn shell_open(target: &str) -> bool {
    let operation = wide("open");
    let file = wide(target);
    unsafe { ShellExecuteW(std::ptr::null_mut(), operation.as_ptr(), file.as_ptr(), std::ptr::null(), std::ptr::null(), 1) > 32 }
}

const NIM_MODIFY: u32 = 0x1;
const NIF_INFO: u32 = 0x10;
const NIIF_INFO: u32 = 0x1;
const NIIF_RESPECT_QUIET_TIME: u32 = 0x80;

/// Copies `text` into a fixed, NUL-terminated UTF-16 field, cutting it to fit.
fn fill_wide(field: &mut [u16], text: &str) {
    let units: Vec<u16> = text.encode_utf16().take(field.len() - 1).collect();
    field[..units.len()].copy_from_slice(&units);
    field[units.len()] = 0;
}

/// Shows a notification from an existing tray icon (`hwnd`, `id`) as a balloon, which Windows 10
/// and 11 present as a toast. Needs no AppUserModelID, so it works for the unpackaged exe; quiet
/// hours and Focus Assist hold it back. False when the shell refused it.
pub fn tray_notification(hwnd: HWND, id: u32, title: &str, body: &str) -> bool {
    // Safety: NOTIFYICONDATAW is plain data, and zero is valid for every field.
    let mut data: NOTIFYICONDATAW = unsafe { std::mem::zeroed() };
    data.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
    data.hWnd = hwnd;
    data.uID = id;
    data.uFlags = NIF_INFO;
    data.dwInfoFlags = NIIF_INFO | NIIF_RESPECT_QUIET_TIME;
    fill_wide(&mut data.szInfoTitle, title);
    fill_wide(&mut data.szInfo, body);
    unsafe { Shell_NotifyIconW(NIM_MODIFY, &mut data) != 0 }
}

fn read_dword(subkey: &str, value: &str) -> Option<u32> {
    let subkey = wide(subkey);
    let value = wide(value);
    let mut data = 0u32;
    let mut size = 4u32;
    let status = unsafe {
        RegGetValueW(HKEY_CURRENT_USER, subkey.as_ptr(), value.as_ptr(), RRF_RT_REG_DWORD, std::ptr::null_mut(), &mut data as *mut u32 as *mut c_void, &mut size)
    };
    (status == 0).then_some(data)
}

/// Apps use the light theme (Settings › Personalisation › Colours).
pub fn light_theme() -> bool {
    read_dword(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "AppsUseLightTheme").map(|v| v != 0).unwrap_or(true)
}

/// The taskbar and tray use the light theme.
pub fn system_light_theme() -> bool {
    read_dword(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "SystemUsesLightTheme").map(|v| v != 0).unwrap_or(false)
}

/// The Windows accent colour as `#rrggbb`.
pub fn accent_color() -> Option<String> {
    // AccentColorMenu is ABGR; ColorizationColor is ARGB.
    if let Some(abgr) = read_dword(r"Software\Microsoft\Windows\CurrentVersion\Explorer\Accent", "AccentColorMenu") {
        let (r, g, b) = (abgr & 0xFF, (abgr >> 8) & 0xFF, (abgr >> 16) & 0xFF);
        return Some(format!("#{r:02x}{g:02x}{b:02x}"));
    }
    if let Some(argb) = read_dword(r"Software\Microsoft\Windows\DWM", "ColorizationColor") {
        let (r, g, b) = ((argb >> 16) & 0xFF, (argb >> 8) & 0xFF, argb & 0xFF);
        return Some(format!("#{r:02x}{g:02x}{b:02x}"));
    }
    None
}

// MARK: Native crash breadcrumb

/// Where a native fault is reported; `None` until `install_crash_log` runs.
static CRASH_SINK: std::sync::OnceLock<fn(&str)> = std::sync::OnceLock::new();
/// A fault inside the breadcrumb itself must not recurse.
static CRASH_LOGGED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// One line for a native fault. `information` holds the exception's parameters: for an access
/// violation `[kind, address]`, where kind 0 is a read, 1 a write and 8 an instruction fetch
/// that DEP refused (control flow landed outside any code).
pub fn crash_line(code: u32, address: usize, information: &[usize], module: Option<(&str, usize)>, thread: &str) -> String {
    let target = information.get(1).copied().unwrap_or(0);
    let what = match code {
        0xC000_0005 => match information.first() {
            Some(8) => "access violation: execute (DEP refused an instruction fetch outside code)".to_string(),
            Some(1) => format!("access violation: write to {target:#x}"),
            Some(0) => format!("access violation: read of {target:#x}"),
            _ => "access violation".to_string(),
        },
        0xC000_0409 => format!("fast fail (stack buffer overrun or abort, code {:#x})", information.first().copied().unwrap_or(0)),
        0xC000_00FD => "stack overflow".to_string(),
        0xC000_001D => "illegal instruction".to_string(),
        0xC000_0374 => "heap corruption".to_string(),
        0xC000_0094 => "integer divide by zero".to_string(),
        0xC000_0096 => "privileged instruction".to_string(),
        0xC000_008C..=0xC000_0093 => "floating point exception".to_string(),
        other => format!("exception {other:#010x}"),
    };
    let location = match module {
        Some((name, offset)) => format!("{name}+{offset:#x}"),
        None => "not inside any loaded module".to_string(),
    };
    format!("native crash on thread {thread}: {what} at {address:#x} ({location})")
}

/// Reports an unhandled native fault (access violation, heap corruption, fast fail, ...) through
/// `sink` before Windows Error Reporting takes over. A Rust panic never reaches this path; the
/// panic hook in `main.rs` covers it. Without this, a native crash left no line in app.log and
/// could only be told apart from a panic or a kill by finding its dump.
pub fn install_crash_log(sink: fn(&str)) {
    let _ = CRASH_SINK.set(sink);
    unsafe {
        SetUnhandledExceptionFilter(Some(crash_filter));
    }
}

unsafe extern "system" fn crash_filter(pointers: *const EXCEPTION_POINTERS) -> i32 {
    const EXCEPTION_CONTINUE_SEARCH: i32 = 0;
    if CRASH_LOGGED.swap(true, std::sync::atomic::Ordering::SeqCst) || pointers.is_null() {
        return EXCEPTION_CONTINUE_SEARCH;
    }
    let record = (*pointers).ExceptionRecord;
    if record.is_null() {
        return EXCEPTION_CONTINUE_SEARCH;
    }
    let record = &*record;
    let address = record.ExceptionAddress as usize;
    let count = (record.NumberParameters as usize).min(record.ExceptionInformation.len());
    let module = module_at(address);
    let thread = std::thread::current();
    let line = crash_line(record.ExceptionCode, address, &record.ExceptionInformation[..count], module.as_ref().map(|(name, offset)| (name.as_str(), *offset)), thread.name().unwrap_or("unnamed"));
    if let Some(sink) = CRASH_SINK.get() {
        sink(&line);
    }
    EXCEPTION_CONTINUE_SEARCH
}

/// (file name, offset) of the loaded module containing `address`, or `None` when the address is
/// outside every module (heap, stack or unmapped memory).
fn module_at(address: usize) -> Option<(String, usize)> {
    const GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS: u32 = 0x4;
    const GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT: u32 = 0x2;
    unsafe {
        let mut module: HANDLE = std::ptr::null_mut();
        let ok = GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, address as *const u16, &mut module);
        if ok == 0 || module.is_null() {
            return None;
        }
        let mut buffer = [0u16; 260];
        let length = (GetModuleFileNameW(module, buffer.as_mut_ptr(), buffer.len() as u32) as usize).min(buffer.len());
        let path = String::from_utf16_lossy(&buffer[..length]);
        let name = path.rsplit(['\\', '/']).next().unwrap_or(&path).to_string();
        Some((name, address.wrapping_sub(module as usize)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// An execute fault outside a loaded module should still have a readable diagnostic.
    #[test]
    fn crash_line_names_an_execute_fault_outside_every_module() {
        let line = crash_line(0xC000_0005, 0x1234_5678, &[8, 0x1234_5678], None, "scheduler");
        assert_eq!(line, "native crash on thread scheduler: access violation: execute (DEP refused an instruction fetch outside code) at 0x12345678 (not inside any loaded module)");
    }

    #[test]
    fn crash_line_names_module_offsets_and_other_codes() {
        assert_eq!(crash_line(0xC000_0005, 0x7ff6_db62_511f, &[0, 0x10], Some(("ai-meter.exe", 0x65_511f)), "main"), "native crash on thread main: access violation: read of 0x10 at 0x7ff6db62511f (ai-meter.exe+0x65511f)");
        assert_eq!(crash_line(0xC000_0374, 0x7ffa_9deb_200b, &[0x7ffa_9e05_0000], Some(("ntdll.dll", 0x11_81f5)), "scan-claude"), "native crash on thread scan-claude: heap corruption at 0x7ffa9deb200b (ntdll.dll+0x1181f5)");
        assert_eq!(crash_line(0xC000_0409, 0x1000, &[2], Some(("ai-meter.exe", 0x10)), "main"), "native crash on thread main: fast fail (stack buffer overrun or abort, code 0x2) at 0x1000 (ai-meter.exe+0x10)");
        assert_eq!(crash_line(0xC000_001D, 0x2000, &[], None, "unnamed"), "native crash on thread unnamed: illegal instruction at 0x2000 (not inside any loaded module)");
    }

    fn child_sink(line: &str) {
        let path = std::env::var_os("AI_METER_CRASH_CHILD").expect("child log path");
        std::fs::write(path, line).expect("write crash line");
        std::process::exit(99);
    }

    /// Runs this test again as a child process that faults for real: the filter must report the
    /// write, the thread and the faulting module before the process ends (no panic is involved).
    #[test]
    fn crash_filter_reports_a_native_fault_before_the_process_dies() {
        if std::env::var_os("AI_METER_CRASH_CHILD").is_some() {
            install_crash_log(child_sink);
            unsafe { std::ptr::write_volatile(8 as *mut u8, 1) };
            unreachable!("the write above faults");
        }
        let dir = std::env::temp_dir().join(format!("ai-meter-crash-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("crash.log");
        let status = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "win::tests::crash_filter_reports_a_native_fault_before_the_process_dies", "--nocapture", "--test-threads=1"])
            .env("AI_METER_CRASH_CHILD", &log)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .unwrap();
        let text = std::fs::read_to_string(&log).unwrap_or_default();
        let _ = std::fs::remove_dir_all(&dir);
        assert_eq!(status.code(), Some(99), "the child must leave through the sink, not WER; log: {text:?}");
        assert!(text.starts_with("native crash on thread win::tests::crash_filter_reports_a_native_fault_before_the_process_dies: access violation: write to 0x8 at 0x"), "{text}");
        assert!(text.ends_with(")") && text.contains(".exe+0x"), "the fault is inside the test executable: {text}");
    }
}

/// Native single-file JSON picker. No dependency, shell script, provider sign-in or renderer path input.
#[cfg(windows)]
pub fn select_usage_report(owner: isize) -> Result<Option<std::path::PathBuf>, String> {
    #[repr(C)]
    struct OpenFileName {
        size: u32, owner: HWND, instance: HANDLE, filter: *const u16, custom_filter: *mut u16,
        max_custom_filter: u32, filter_index: u32, file: *mut u16, max_file: u32,
        file_title: *mut u16, max_file_title: u32, initial_dir: *const u16, title: *const u16,
        flags: u32, file_offset: u16, file_extension: u16, default_extension: *const u16,
        custom_data: isize, hook: *const c_void, template_name: *const u16,
        reserved: *mut c_void, reserved_size: u32, flags_ex: u32,
    }
    #[link(name="comdlg32")]
    extern "system" {
        fn GetOpenFileNameW(options: *mut OpenFileName) -> i32;
        fn CommDlgExtendedError() -> u32;
    }
    let filter = wide("Normalized usage report (*.json)\0*.json\0");
    let title = wide("Import normalized usage metadata");
    let extension = wide("json");
    let mut path = vec![0u16;32768];
    let mut options: OpenFileName = unsafe {std::mem::zeroed()};
    options.size=std::mem::size_of::<OpenFileName>() as u32;
    options.owner=owner as HWND; options.filter=filter.as_ptr(); options.filter_index=1;
    options.file=path.as_mut_ptr(); options.max_file=path.len() as u32; options.title=title.as_ptr();
    options.default_extension=extension.as_ptr();
    options.flags=0x0008_0000 | 0x0000_1000 | 0x0000_0800 | 0x0000_0008 | 0x0000_0004; // explorer/file/path exist/no chdir/hide readonly
    if unsafe {GetOpenFileNameW(&mut options)} == 0 {
        return if unsafe {CommDlgExtendedError()}==0 {Ok(None)}else{Err("The usage report picker could not open. Retry from the panel.".into())};
    }
    use std::os::windows::ffi::OsStringExt;
    let end=path.iter().position(|c|*c==0).ok_or_else(||"Selected usage report path is invalid".to_string())?;
    Ok(Some(std::ffi::OsString::from_wide(&path[..end]).into()))
}
#[cfg(not(windows))]
pub fn select_usage_report(_owner: isize) -> Result<Option<std::path::PathBuf>, String> {
    Err("The native usage report picker requires Windows.".into())
}
