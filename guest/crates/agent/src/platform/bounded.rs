//! Reading, writing and running things on behalf of a guest's users without trusting what they put in
//! their folders. The agent runs as root, and a user decides what the paths it touches are: a file may be
//! a named pipe, a device, a link to somewhere else, or endless.
//!
//! - `read_file`: a regular file of limited size, never a pipe or a device, never blocking.
//! - `read_under` / `write_under`: a file below a home folder, reached without following a single link.
//! - `run_capped`: a helper program's output, with a time limit and a size limit.
use std::ffi::CString;
use std::fs::File;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

/// The most any file a user chooses is read: desktop entries, X authority files and folder lists are
/// a few kilobytes.
pub const USER_FILE_LIMIT: u64 = 1024 * 1024;

fn c_path(path: &Path) -> io::Result<CString> {
    CString::new(path.as_os_str().as_bytes()).map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "a path with a NUL byte"))
}

fn c_name(name: &str) -> io::Result<CString> {
    if name.is_empty() || name == "." || name == ".." || name.contains('/') {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "not a single path component"));
    }
    CString::new(name).map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "a name with a NUL byte"))
}

fn owned(fd: libc::c_int) -> io::Result<OwnedFd> {
    if fd < 0 { Err(io::Error::last_os_error()) } else { Ok(unsafe { OwnedFd::from_raw_fd(fd) }) }
}

/// The contents of an already opened descriptor when it is a regular file of at most `limit` bytes.
fn read_regular(fd: OwnedFd, limit: u64) -> io::Result<Vec<u8>> {
    let file = File::from(fd);
    let meta = file.metadata()?;
    if !meta.is_file() { return Err(io::Error::new(io::ErrorKind::InvalidInput, "not a regular file")); }
    if meta.len() > limit { return Err(io::Error::new(io::ErrorKind::InvalidData, "the file is too large")); }
    let mut data = Vec::new();
    // The size can change after the check (or be a lie, as in /proc): the read itself is limited too.
    file.take(limit + 1).read_to_end(&mut data)?;
    if data.len() as u64 > limit { return Err(io::Error::new(io::ErrorKind::InvalidData, "the file is too large")); }
    Ok(data)
}

/// A regular file's contents, at most `limit` bytes. Links are followed (system folders are full of
/// them), but what is opened must be a regular file: a named pipe or a device is refused without
/// blocking on it, and a larger file is refused, not cut short.
pub fn read_file(path: &Path, limit: u64) -> Option<Vec<u8>> {
    let path = c_path(path).ok()?;
    // Non-blocking, so opening a named pipe nobody writes to returns at once.
    let fd = owned(unsafe { libc::open(path.as_ptr(), libc::O_RDONLY | libc::O_NONBLOCK | libc::O_CLOEXEC) }).ok()?;
    read_regular(fd, limit).ok()
}

/// `read_file` as text; bytes that are not UTF-8 (old Latin-1 names) become replacement characters.
pub fn read_text(path: &Path, limit: u64) -> Option<String> {
    read_file(path, limit).map(|bytes| String::from_utf8_lossy(&bytes).into_owned())
}

/// The folder `components` below `home`, opened without following a link at any step below `home`.
/// With `create`, missing folders are made (they belong to whoever this thread acts as).
fn open_dir_under(home: &Path, components: &[&str], create: bool) -> io::Result<OwnedFd> {
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    let mut dir = owned(unsafe { libc::open(c_path(home)?.as_ptr(), flags) })?;
    for component in components {
        let name = c_name(component)?;
        let mut next = unsafe { libc::openat(dir.as_raw_fd(), name.as_ptr(), flags) };
        if next < 0 && create && io::Error::last_os_error().kind() == io::ErrorKind::NotFound {
            if unsafe { libc::mkdirat(dir.as_raw_fd(), name.as_ptr(), 0o755) } != 0 {
                let error = io::Error::last_os_error();
                if error.kind() != io::ErrorKind::AlreadyExists { return Err(error); }
            }
            next = unsafe { libc::openat(dir.as_raw_fd(), name.as_ptr(), flags) };
        }
        dir = owned(next)?;
    }
    Ok(dir)
}

fn split(relative: &str) -> io::Result<(Vec<&str>, &str)> {
    let mut parts: Vec<&str> = relative.split('/').collect();
    let name = parts.pop().filter(|n| !n.is_empty()).ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "no file name"))?;
    Ok((parts, name))
}

fn read_at(dir: &OwnedFd, name: &str, limit: u64) -> io::Result<Option<Vec<u8>>> {
    let name = c_name(name)?;
    let flags = libc::O_RDONLY | libc::O_NONBLOCK | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    match owned(unsafe { libc::openat(dir.as_raw_fd(), name.as_ptr(), flags) }) {
        Ok(fd) => read_regular(fd, limit).map(Some),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

/// The file `relative` below `home`: `Ok(None)` when it (or a folder on the way) does not exist, an
/// error when anything on the way is a link, when it is not a regular file or when it is too large.
pub fn read_under(home: &Path, relative: &str, limit: u64) -> io::Result<Option<Vec<u8>>> {
    let (folders, name) = split(relative)?;
    match open_dir_under(home, &folders, false) {
        Ok(dir) => read_at(&dir, name, limit),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

/// Writes the file `relative` below `home` with `mode`, making the folders on the way. Nothing on the
/// way may be a link, and a link in the file's own place is replaced, never written through: the
/// contents go to a new file beside it, which then takes its name. Returns false when the file already
/// had these contents.
///
/// Call it as the user the home belongs to (see `linux_desktop::act_as`): what is made then belongs to
/// them, and the kernel refuses what they could not have done themselves.
pub fn write_under(home: &Path, relative: &str, content: &[u8], mode: u32) -> io::Result<bool> {
    let (folders, name) = split(relative)?;
    let dir = open_dir_under(home, &folders, true)?;
    if let Ok(Some(old)) = read_at(&dir, name, USER_FILE_LIMIT) {
        if old == content { return Ok(false); }
    }
    let final_name = c_name(name)?;
    let temporary = c_name(&format!(".{name}.tandem-new"))?;
    unsafe { libc::unlinkat(dir.as_raw_fd(), temporary.as_ptr(), 0); }
    let flags = libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    let fd = owned(unsafe { libc::openat(dir.as_raw_fd(), temporary.as_ptr(), flags, mode as libc::c_uint) })?;
    let mut file = File::from(fd);
    let written = file.write_all(content)
        // The mode again, on the descriptor: the one given at creation went through the umask.
        .and_then(|_| if unsafe { libc::fchmod(file.as_raw_fd(), mode as libc::mode_t) } == 0 { Ok(()) } else { Err(io::Error::last_os_error()) })
        .and_then(|_| {
            if unsafe { libc::renameat(dir.as_raw_fd(), temporary.as_ptr(), dir.as_raw_fd(), final_name.as_ptr()) } == 0 { Ok(()) }
            else { Err(io::Error::last_os_error()) }
        });
    if let Err(error) = written {
        unsafe { libc::unlinkat(dir.as_raw_fd(), temporary.as_ptr(), 0); }
        return Err(error);
    }
    Ok(true)
}

/// Runs `command` and returns whether it succeeded and what it printed, at most `cap` bytes. A program
/// still running after `timeout` is killed, and so is one that prints more than `cap`. None when it
/// could not be started or was killed.
pub fn run_capped(command: &mut Command, timeout: Duration, cap: usize) -> Option<(bool, Vec<u8>)> {
    let mut child = command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().ok()?;
    let stdout = child.stdout.take()?;
    let reader = std::thread::spawn(move || {
        let mut data = Vec::new();
        let _ = stdout.take(cap as u64 + 1).read_to_end(&mut data);
        data
    });
    let deadline = Instant::now() + timeout;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) if Instant::now() < deadline && !reader.is_finished() => std::thread::sleep(Duration::from_millis(10)),
            Ok(None) if Instant::now() < deadline => {
                // It closed its output (or filled the cap): give it a moment to exit by itself.
                std::thread::sleep(Duration::from_millis(20));
                if let Ok(Some(status)) = child.try_wait() { break Some(status); }
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
        }
    };
    // After a kill the pipe is closed, so the reader ends; a grandchild holding it open is not waited for.
    let data = if status.is_some() || reader.is_finished() { reader.join().ok()? } else { return None };
    let status = status?;
    if data.len() > cap { return None; }
    Some((status.success(), data))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{symlink, PermissionsExt};

    fn scratch(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("tandem-bounded-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        // The temporary folder itself may be reached through a link (/tmp on a Mac): start below it.
        dir.canonicalize().unwrap()
    }

    #[test]
    fn reads_regular_files_within_the_limit_only() {
        let dir = scratch("read");
        std::fs::write(dir.join("small"), b"hello").unwrap();
        std::fs::write(dir.join("large"), vec![b'x'; 2000]).unwrap();
        assert_eq!(read_file(&dir.join("small"), 100), Some(b"hello".to_vec()));
        assert_eq!(read_file(&dir.join("large"), 100), None);
        assert_eq!(read_file(&dir.join("missing"), 100), None);
        assert_eq!(read_file(&dir, 100), None);
        // A link to a regular file is read; a link to a device is not.
        symlink(dir.join("small"), dir.join("link")).unwrap();
        assert_eq!(read_file(&dir.join("link"), 100), Some(b"hello".to_vec()));
        symlink("/dev/zero", dir.join("zero.desktop")).unwrap();
        assert_eq!(read_file(&dir.join("zero.desktop"), 100), None);
        std::fs::write(dir.join("latin1"), [b'C', b'a', b'f', 0xe9]).unwrap();
        assert_eq!(read_text(&dir.join("latin1"), 100).unwrap(), "Caf\u{fffd}");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_named_pipe_is_refused_without_waiting() {
        let dir = scratch("fifo");
        let pipe = dir.join("a.desktop");
        let c = CString::new(pipe.as_os_str().as_bytes()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o644) }, 0);
        let started = Instant::now();
        assert_eq!(read_file(&pipe, 100), None);
        assert!(started.elapsed() < Duration::from_secs(2));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn writes_below_the_home_and_makes_folders() {
        let home = scratch("write");
        assert!(write_under(&home, ".config/caja/scripts/Send to Mac", b"#!/bin/sh\n", 0o755).unwrap());
        let path = home.join(".config/caja/scripts/Send to Mac");
        assert_eq!(std::fs::read(&path).unwrap(), b"#!/bin/sh\n");
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o755);
        // The same contents again: nothing to do.
        assert!(!write_under(&home, ".config/caja/scripts/Send to Mac", b"#!/bin/sh\n", 0o755).unwrap());
        assert!(write_under(&home, ".config/caja/scripts/Send to Mac", b"new", 0o644).unwrap());
        assert_eq!(std::fs::read(&path).unwrap(), b"new");
        assert_eq!(read_under(&home, ".config/caja/scripts/Send to Mac", 100).unwrap(), Some(b"new".to_vec()));
        assert_eq!(read_under(&home, ".config/none/file", 100).unwrap(), None);
        for bad in ["", "a/", "../x", "a/../x", "/etc/passwd", "a//b"] {
            assert!(write_under(&home, bad, b"x", 0o644).is_err(), "{bad}");
        }
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn a_link_in_the_files_place_is_replaced_not_followed() {
        let home = scratch("filelink");
        let victim = home.join("victim");
        std::fs::write(&victim, b"precious").unwrap();
        std::fs::create_dir_all(home.join(".config/caja/scripts")).unwrap();
        symlink(&victim, home.join(".config/caja/scripts/Send")).unwrap();
        assert!(write_under(&home, ".config/caja/scripts/Send", b"script", 0o755).unwrap());
        assert_eq!(std::fs::read(&victim).unwrap(), b"precious");
        let meta = std::fs::symlink_metadata(home.join(".config/caja/scripts/Send")).unwrap();
        assert!(meta.is_file());
        // Reading through a link in the file's place is refused too.
        symlink(&victim, home.join(".config/uca.xml")).unwrap();
        assert!(read_under(&home, ".config/uca.xml", 100).is_err());
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn a_link_on_the_way_is_refused() {
        let home = scratch("dirlink");
        let elsewhere = scratch("dirlink-target");
        std::fs::create_dir_all(home.join(".config")).unwrap();
        symlink(&elsewhere, home.join(".config/caja")).unwrap();
        assert!(write_under(&home, ".config/caja/scripts/Send", b"script", 0o755).is_err());
        assert!(read_under(&home, ".config/caja/scripts/Send", 100).is_err());
        assert_eq!(std::fs::read_dir(&elsewhere).unwrap().count(), 0);
        // A home that is itself a link is refused as well.
        let alias = home.join("alias");
        symlink(&elsewhere, &alias).unwrap();
        assert!(write_under(&alias, "x", b"y", 0o644).is_err());
        std::fs::remove_dir_all(home).unwrap();
        std::fs::remove_dir_all(elsewhere).unwrap();
    }

    #[test]
    fn a_helper_is_limited_in_time_and_output() {
        let run = |script: &str, timeout_ms: u64, cap: usize| {
            run_capped(Command::new("/bin/sh").args(["-c", script]), Duration::from_millis(timeout_ms), cap)
        };
        assert_eq!(run("printf hello", 5000, 100), Some((true, b"hello".to_vec())));
        assert_eq!(run("printf no; exit 3", 5000, 100), Some((false, b"no".to_vec())));
        let started = Instant::now();
        assert_eq!(run("sleep 30", 300, 100), None);
        assert_eq!(run("while :; do echo yyyyyyyyyyyyyyyy; done", 5000, 1000), None);
        assert!(started.elapsed() < Duration::from_secs(8));
        assert_eq!(run_capped(&mut Command::new("/nonexistent/tool"), Duration::from_secs(1), 10), None);
    }
}
