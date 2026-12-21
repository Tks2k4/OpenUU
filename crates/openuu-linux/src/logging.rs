//! Dual-sink `tracing` initialization for Linux: writes human-readable logs to both
//! `stderr` (for terminal / systemd journal usage) and a size-capped rolling log file
//! (`<config_dir>/logs/openuu.log`, rotating to `openuu.prev.log` at 8 MiB) so `.desktop`
//! launches retain diagnostics matching macOS and Windows.

use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use tracing_subscriber::fmt::writer::MakeWriter;
use tracing_subscriber::prelude::*;
use tracing_subscriber::EnvFilter;

pub const DEFAULT_MAX_LOG_BYTES: u64 = 8 * 1024 * 1024; // 8 MiB (matches macOS/Windows)

pub fn log_file_path(cfg_dir: &Path) -> PathBuf {
    cfg_dir.join("logs").join("openuu.log")
}

struct RollingFileState {
    log_path: PathBuf,
    prev_path: PathBuf,
    max_bytes: u64,
    written: u64,
    file: Option<File>,
}

impl RollingFileState {
    fn open(log_path: PathBuf, prev_path: PathBuf, max_bytes: u64) -> io::Result<Self> {
        if let Some(parent) = log_path.parent() {
            fs::create_dir_all(parent)?;
        }
        let file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&log_path)?;
        let written = file.metadata().map(|m| m.len()).unwrap_or(0);
        Ok(Self {
            log_path,
            prev_path,
            max_bytes: max_bytes.max(1024),
            written,
            file: Some(file),
        })
    }

    fn rotate(&mut self) -> io::Result<()> {
        if let Some(mut f) = self.file.take() {
            let _ = f.flush();
        }
        let _ = fs::remove_file(&self.prev_path);
        match fs::rename(&self.log_path, &self.prev_path) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        }
        let file = OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&self.log_path)?;
        self.written = 0;
        self.file = Some(file);
        Ok(())
    }

    fn write_bytes(&mut self, buf: &[u8]) -> io::Result<usize> {
        if self.written.saturating_add(buf.len() as u64) > self.max_bytes && self.written > 0 {
            let _ = self.rotate();
        }
        let Some(file) = self.file.as_mut() else {
            return Ok(buf.len());
        };
        let n = file.write(buf)?;
        self.written = self.written.saturating_add(n as u64);
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        if let Some(file) = self.file.as_mut() {
            file.flush()?;
        }
        Ok(())
    }
}

#[derive(Clone)]
pub struct RollingFileMakeWriter {
    state: Arc<Mutex<RollingFileState>>,
}

impl RollingFileMakeWriter {
    pub fn open(log_path: PathBuf, max_bytes: u64) -> io::Result<Self> {
        let prev_path = log_path.with_file_name("openuu.prev.log");
        let state = RollingFileState::open(log_path, prev_path, max_bytes)?;
        Ok(Self {
            state: Arc::new(Mutex::new(state)),
        })
    }
}

pub struct RollingFileGuard {
    state: Arc<Mutex<RollingFileState>>,
}

impl Write for RollingFileGuard {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self.state.lock() {
            Ok(mut guard) => guard.write_bytes(buf),
            Err(poisoned) => poisoned.into_inner().write_bytes(buf),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match self.state.lock() {
            Ok(mut guard) => guard.flush(),
            Err(poisoned) => poisoned.into_inner().flush(),
        }
    }
}

impl<'a> MakeWriter<'a> for RollingFileMakeWriter {
    type Writer = RollingFileGuard;

    fn make_writer(&'a self) -> Self::Writer {
        RollingFileGuard {
            state: Arc::clone(&self.state),
        }
    }
}

/// Initializes `tracing` with `stderr` + rolling file output at `<cfg_dir>/logs/openuu.log`.
/// Returns the active log file path when file logging was initialized successfully.
pub fn init(cfg_dir: &Path) -> Option<PathBuf> {
    let env_filter = EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| EnvFilter::new("info"));
    let stderr_layer = tracing_subscriber::fmt::layer().with_writer(io::stderr);

    let path = log_file_path(cfg_dir);
    match RollingFileMakeWriter::open(path.clone(), DEFAULT_MAX_LOG_BYTES) {
        Ok(file_writer) => {
            let file_layer = tracing_subscriber::fmt::layer()
                .with_ansi(false)
                .with_writer(file_writer);
            let _ = tracing_subscriber::registry()
                .with(env_filter)
                .with(stderr_layer)
                .with(file_layer)
                .try_init();
            Some(path)
        }
        Err(err) => {
            let _ = tracing_subscriber::registry()
                .with(env_filter)
                .with(stderr_layer)
                .try_init();
            eprintln!(
                "Warning: failed to open log file {}: {err}",
                path.display()
            );
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rolling_file_writer_rotates_to_prev_log() {
        let dir = std::env::temp_dir().join(format!(
            "openuu-log-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        ));
        let log_path = dir.join("openuu.log");
        let prev_path = dir.join("openuu.prev.log");

        let make = RollingFileMakeWriter::open(log_path.clone(), 1024).expect("open writer");
        let mut w = make.make_writer();
        let first = vec![b'A'; 700];
        let second = vec![b'B'; 700];
        w.write_all(&first).expect("write first");
        w.write_all(&second).expect("write second");
        w.flush().expect("flush");

        let prev_data = fs::read(&prev_path).expect("read prev log");
        let curr_data = fs::read(&log_path).expect("read curr log");
        assert_eq!(prev_data, first);
        assert_eq!(curr_data, second);

        let _ = fs::remove_dir_all(&dir);
    }
}
