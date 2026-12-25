// The writing itself, on its own thread: the image onto the stick, synced, then read back and compared.
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::fd::{AsRawFd, OwnedFd};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering};
use std::sync::{Arc, Mutex};
use vyntaris_core::i18n::tr;
use vyntaris_core::trf;

pub const WRITING: u8 = 0;
pub const CHECKING: u8 = 1;
pub const DONE: u8 = 2;
pub const FAILED: u8 = 3;
pub const STOPPED: u8 = 4;

#[derive(Default)]
pub struct Job {
    pub phase: AtomicU8,
    pub bytes: AtomicU64,
    pub stop: AtomicBool,
    pub error: Mutex<String>,
}

const CHUNK: usize = 4 << 20;
const BLKSSZGET: libc::c_ulong = 0x1268;

// O_DIRECT wants its buffer on a page boundary
struct Aligned {
    buf: Vec<u8>,
    at: usize,
}

impl Aligned {
    fn new() -> Self {
        let buf = vec![0u8; CHUNK + 4096];
        let at = buf.as_ptr().align_offset(4096);
        Aligned { buf, at }
    }
    fn get(&mut self) -> &mut [u8] {
        &mut self.buf[self.at..self.at + CHUNK]
    }
}

fn fill(f: &mut File, buf: &mut [u8]) -> io::Result<usize> {
    let mut n = 0;
    while n < buf.len() {
        match f.read(&mut buf[n..]) {
            Ok(0) => break,
            Ok(k) => n += k,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    Ok(n)
}

fn said(e: io::Error) -> String {
    match e.raw_os_error() {
        Some(libc::ENOSPC) => tr("The image doesn't fit on the stick."),
        Some(libc::EIO) | Some(libc::ENODEV) | Some(libc::ENXIO) => tr("The stick stopped answering: was it taken out?"),
        Some(libc::EROFS) | Some(libc::EPERM) | Some(libc::EACCES) => tr("The stick can't be written to: is its write-protect switch on?"),
        _ => e.to_string(),
    }
}

pub fn run(image: PathBuf, fd: OwnedFd, job: Arc<Job>) {
    let end = match go(&image, fd, &job) {
        Ok(true) => DONE,
        Ok(false) => STOPPED,
        Err(e) => {
            *job.error.lock().unwrap() = e;
            FAILED
        }
    };
    job.phase.store(end, Ordering::SeqCst);
}

fn go(image: &Path, fd: OwnedFd, job: &Job) -> Result<bool, String> {
    let mut src = File::open(image).map_err(|e| e.to_string())?;
    let mut dev = File::from(fd);
    let raw = dev.as_raw_fd();
    let mut sector: libc::c_int = 512;
    unsafe { libc::ioctl(raw, BLKSSZGET, &mut sector) };
    let sector = (sector.max(512)) as usize;
    // Straight to the stick, past the page cache: so the progress is the stick's, and the check reads the stick.
    let direct = unsafe {
        let fl = libc::fcntl(raw, libc::F_GETFL);
        fl >= 0 && libc::fcntl(raw, libc::F_SETFL, fl | libc::O_DIRECT) == 0
    };
    let whole = |n: usize| if direct { n.div_ceil(sector) * sector } else { n };

    let mut buf = Aligned::new();
    let mut done = 0u64;
    loop {
        if job.stop.load(Ordering::SeqCst) {
            return Ok(false);
        }
        let b = buf.get();
        let n = fill(&mut src, b).map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        let len = whole(n);
        b[n..len].fill(0);
        dev.write_all(&b[..len]).map_err(said)?;
        if !direct && (done >> 26) != ((done + n as u64) >> 26) {
            dev.sync_data().map_err(said)?;
        }
        done += n as u64;
        job.bytes.store(done, Ordering::SeqCst);
    }
    dev.sync_all().map_err(said)?;

    job.bytes.store(0, Ordering::SeqCst);
    job.phase.store(CHECKING, Ordering::SeqCst);
    unsafe { libc::posix_fadvise(raw, 0, 0, libc::POSIX_FADV_DONTNEED) };
    src.seek(SeekFrom::Start(0)).map_err(|e| e.to_string())?;
    dev.seek(SeekFrom::Start(0)).map_err(said)?;
    let mut back = Aligned::new();
    let mut done = 0u64;
    loop {
        if job.stop.load(Ordering::SeqCst) {
            return Ok(true);
        }
        let want = buf.get();
        let n = fill(&mut src, want).map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        let got = back.get();
        let k = fill(&mut dev, &mut got[..whole(n)]).map_err(said)?;
        if k < n || want[..n] != got[..n] {
            return Err(trf!("The stick reads back differently {0} in: it may be faulty. Try another one.", gtk::glib::format_size(done)));
        }
        done += n as u64;
        job.bytes.store(done, Ordering::SeqCst);
    }
    Ok(true)
}

#[cfg(test)]
mod check {
    use super::*;

    // A file stands in for the stick: written, read back, and an odd-sized image is written whole
    #[test]
    fn writes_and_checks() {
        let dir = std::env::temp_dir().join(format!("flash-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let (img, dev) = (dir.join("a.img"), dir.join("stick"));
        let data: Vec<u8> = (0..(9 << 20) + 777).map(|i: u32| (i.wrapping_mul(2654435761) >> 13) as u8).collect();
        std::fs::write(&img, &data).unwrap();
        let out = std::fs::OpenOptions::new().read(true).write(true).create(true).truncate(true).open(&dev).unwrap();
        let job = Arc::new(Job::default());
        run(img.clone(), OwnedFd::from(out), job.clone());
        assert_eq!(job.phase.load(Ordering::SeqCst), DONE, "{}", job.error.lock().unwrap());
        assert_eq!(&std::fs::read(&dev).unwrap()[..data.len()], &data[..]);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
