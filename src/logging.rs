//! Append-only session log and structured diagnostic telemetry.

use std::fs::OpenOptions;
use std::io::Write;
use std::path::PathBuf;
use std::sync::OnceLock;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Instant;

use windows::Win32::System::SystemInformation::GetLocalTime;

const MAX_LOG_SIZE: u64 = 1024 * 1024;
const MAX_TELEMETRY_SIZE: u64 = 20 * 1024 * 1024;

static ECHO: AtomicBool = AtomicBool::new(true);
static DIAGNOSTICS: AtomicBool = AtomicBool::new(false);
static PROCESS_START: OnceLock<Instant> = OnceLock::new();
static EVENT_SEQUENCE: AtomicU64 = AtomicU64::new(0);
static TELEMETRY_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

pub fn set_echo(echo: bool) {
    ECHO.store(echo, Ordering::Relaxed);
}

pub fn set_diagnostics(enabled: bool) {
    DIAGNOSTICS.store(enabled, Ordering::Relaxed);
}

pub fn diagnostics_enabled() -> bool {
    DIAGNOSTICS.load(Ordering::Relaxed)
}

pub fn elapsed_us() -> u128 {
    PROCESS_START.get_or_init(Instant::now).elapsed().as_micros()
}

/// `vdisplay.log` next to the executable if writable, otherwise in %TEMP%.
pub fn path() -> &'static PathBuf {
    static PATH: OnceLock<PathBuf> = OnceLock::new();
    PATH.get_or_init(|| {
        let beside_exe = std::env::current_exe().ok().and_then(|exe| {
            let p = exe.with_file_name("vdisplay.log");
            OpenOptions::new()
                .create(true)
                .append(true)
                .open(&p)
                .ok()
                .map(|_| p)
        });
        beside_exe.unwrap_or_else(|| std::env::temp_dir().join("vdisplay.log"))
    })
}

/// Structured, append-only JSONL telemetry. This is deliberately separate from the
/// human-readable log so tools can correlate events without parsing prose.
pub fn telemetry_path() -> &'static PathBuf {
    static PATH: OnceLock<PathBuf> = OnceLock::new();
    PATH.get_or_init(|| {
        let beside_exe = std::env::current_exe().ok().and_then(|exe| {
            let p = exe.with_file_name("vdisplay-telemetry.jsonl");
            OpenOptions::new()
                .create(true)
                .append(true)
                .open(&p)
                .ok()
                .map(|_| p)
        });
        beside_exe.unwrap_or_else(|| std::env::temp_dir().join("vdisplay-telemetry.jsonl"))
    })
}

fn json_escape(value: &str) -> String {
    let mut escaped = String::with_capacity(value.len() + 8);
    for ch in value.chars() {
        match ch {
            '"' => escaped.push_str("\\\""),
            '\\\\' => escaped.push_str("\\\\\\\\"),
            '\\n' => escaped.push_str("\\\\n"),
            '\\r' => escaped.push_str("\\\\r"),
            '\\t' => escaped.push_str("\\\\t"),
            c if c.is_control() => escaped.push(' '),
            c => escaped.push(c),
        }
    }
    escaped
}

/// Records a single structured event. `details` is intentionally a string rather
/// than arbitrary JSON so callers cannot accidentally emit malformed telemetry.
pub fn event(name: &str, details: &str) {
    let _guard = TELEMETRY_LOCK.get_or_init(|| Mutex::new(())).lock().ok();
    let t = unsafe { GetLocalTime() };
    let seq = EVENT_SEQUENCE.fetch_add(1, Ordering::Relaxed) + 1;
    let elapsed = elapsed_us();
    let line = format!(
        "{{\\"seq\\":{seq},\\"wall_time\\":\\"{:04}-{:02}-{:02}T{:02}:{:02}:{:02}.{:03}\\",\\"elapsed_us\\":{elapsed},\\"pid\\":{},\\"event\\":\\"{}\\",\\"details\\":\\"{}\\"}}\\n",
        t.wYear,
        t.wMonth,
        t.wDay,
        t.wHour,
        t.wMinute,
        t.wSecond,
        t.wMilliseconds,
        std::process::id(),
        json_escape(name),
        json_escape(details)
    );

    let path = telemetry_path();
    if std::fs::metadata(path).is_ok_and(|m| m.len() > MAX_TELEMETRY_SIZE) {
        let old = path.with_extension("jsonl.old");
        let _ = std::fs::remove_file(&old);
        let _ = std::fs::rename(path, old);
    }
    if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(path) {
        let _ = file.write_all(line.as_bytes());
    }
}

pub fn write(msg: &str) {
    let t = unsafe { GetLocalTime() };
    let elapsed = elapsed_us() as f64 / 1_000_000.0;
    let line = format!(
        "[{:04}-{:02}-{:02} {:02}:{:02}:{:02}.{:03}] [+{:010.3}s] [{}] {msg}\\n",
        t.wYear,
        t.wMonth,
        t.wDay,
        t.wHour,
        t.wMinute,
        t.wSecond,
        t.wMilliseconds,
        elapsed,
        std::process::id()
    );
    if ECHO.load(Ordering::Relaxed) {
        let _ = std::io::stdout().write_all(line.as_bytes());
    }
    let path = path();
    if std::fs::metadata(path).is_ok_and(|m| m.len() > MAX_LOG_SIZE) {
        let old = path.with_extension("log.old");
        let _ = std::fs::remove_file(&old);
        let _ = std::fs::rename(path, old);
    }
    if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(path) {
        let _ = f.write_all(line.as_bytes());
    }
}

#[macro_export]
macro_rules! log {
    ($($arg:tt)*) => {
        $crate::logging::write(&format!($($arg)*))
    };
}

#[macro_export]
macro_rules! diag {
    ($($arg:tt)*) => {
        if $crate::logging::diagnostics_enabled() {
            $crate::logging::event("diagnostic", &format!($($arg)*));
        }
    };
}
