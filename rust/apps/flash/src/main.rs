mod write;

use adw::prelude::*;
use gtk::{gdk, gio, glib};
use serde_json::Value;
use std::cell::{Cell, RefCell};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};
use vyntaris_core::i18n::tr;
use vyntaris_core::trf;

thread_local! {
    static APP: RefCell<Option<Rc<Flash>>> = const { RefCell::new(None) };
}

fn main() -> glib::ExitCode {
    vyntaris_ui::run_with("org.vyntaris.Flash", build, |_, call, arg| {
        if call == "open" && !arg.is_empty() && let Some(f) = APP.with_borrow(Clone::clone) {
            f.pick_image(&gio::File::for_commandline_arg(arg));
        }
    })
}

fn size(bytes: u64) -> String {
    glib::format_size(bytes).to_string()
}

struct Image {
    path: PathBuf,
    name: String,
    size: u64,
    label: String,
    // Starts from a USB stick written as it is: a hybrid ISO or a disk image has a partition table at its start
    bootable: bool,
    iso: bool,
}

fn probe(path: &Path) -> Result<Image, String> {
    use std::io::{Read, Seek, SeekFrom};
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let lower = name.to_lowercase();
    if [".xz", ".gz", ".zst", ".zip", ".bz2", ".7z"].iter().any(|e| lower.ends_with(e)) {
        return Err(tr("This file is compressed: unpack it first, then pick the image inside."));
    }
    let mut f = std::fs::File::open(path).map_err(|e| e.to_string())?;
    let meta = f.metadata().map_err(|e| e.to_string())?;
    if !meta.is_file() || meta.len() < 4096 {
        return Err(tr("This isn't a disk image."));
    }
    let mut mbr = [0u8; 512];
    f.read_exact(&mut mbr).map_err(|e| e.to_string())?;
    let mut pvd = [0u8; 72];
    let iso = f.seek(SeekFrom::Start(0x8000)).is_ok() && f.read_exact(&mut pvd).is_ok() && &pvd[1..6] == b"CD001";
    let label = if iso { String::from_utf8_lossy(&pvd[40..72]).replace(|c: char| c.is_control(), " ").trim().to_string() } else { String::new() };
    Ok(Image { path: path.to_path_buf(), name, size: meta.len(), label, bootable: mbr[510] == 0x55 && mbr[511] == 0xAA, iso })
}

#[derive(Clone, PartialEq)]
struct Drive {
    path: String,
    name: String,
    size: u64,
    mounted: Vec<String>,
}

fn flag(v: &Value) -> bool {
    v.as_bool().unwrap_or(false) || v.as_str() == Some("1") || v.as_i64() == Some(1)
}

// USB sticks and memory cards only: never a disk the running system is on.
fn drives() -> Vec<Drive> {
    let out = std::process::Command::new("lsblk")
        .args(["-J", "-b", "-o", "PATH,SIZE,MODEL,VENDOR,TRAN,RM,HOTPLUG,TYPE,RO,MOUNTPOINTS,LABEL"])
        .output();
    let Ok(out) = out else { return Vec::new() };
    let Ok(v) = serde_json::from_slice::<Value>(&out.stdout) else { return Vec::new() };
    fn walk(v: &Value, f: &mut dyn FnMut(&Value)) {
        f(v);
        for c in v["children"].as_array().into_iter().flatten() {
            walk(c, f);
        }
    }
    let mut list = Vec::new();
    for d in v["blockdevices"].as_array().into_iter().flatten() {
        let path = d["path"].as_str().unwrap_or("").to_string();
        let size = d["size"].as_u64().unwrap_or(0);
        let outside = d["tran"].as_str() == Some("usb") || flag(&d["rm"]) || flag(&d["hotplug"]) || path.starts_with("/dev/mmcblk");
        if d["type"].as_str() != Some("disk") || flag(&d["ro"]) || size == 0 || !outside {
            continue;
        }
        let (mut system, mut mounted, mut label) = (false, Vec::new(), String::new());
        walk(d, &mut |p| {
            if label.is_empty() {
                label = p["label"].as_str().unwrap_or("").to_string();
            }
            let at: Vec<&str> = p["mountpoints"].as_array().into_iter().flatten().filter_map(Value::as_str).collect();
            if at.iter().any(|m| !(m.starts_with("/run/media/") || m.starts_with("/media/") || m.starts_with("/mnt/"))) {
                system = true;
            }
            if !at.is_empty() {
                mounted.push(p["path"].as_str().unwrap_or("").to_string());
            }
        });
        if system {
            continue;
        }
        let words = |k: &str| d[k].as_str().unwrap_or("").split_whitespace().collect::<Vec<_>>().join(" ");
        let mut name = [words("vendor"), words("model")].into_iter().filter(|s| !s.is_empty()).collect::<Vec<_>>().join(" ");
        if name.is_empty() {
            name = if label.is_empty() { tr("USB drive") } else { label.clone() };
        }
        list.push(Drive { path, name, size, mounted });
    }
    list
}

async fn run(argv: &[&str]) -> Result<(), String> {
    let args: Vec<&std::ffi::OsStr> = argv.iter().map(std::ffi::OsStr::new).collect();
    let p = gio::Subprocess::newv(&args, gio::SubprocessFlags::STDOUT_SILENCE | gio::SubprocessFlags::STDERR_PIPE).map_err(|e| e.to_string())?;
    let (_, err) = p.communicate_utf8_future(None).await.map_err(|e| e.to_string())?;
    if p.is_successful() { Ok(()) } else { Err(err.map(|s| s.trim().to_string()).unwrap_or_default()) }
}

// udisks opens the stick for us, after asking for the password: nothing here runs as root.
async fn open_drive(path: &str) -> Result<std::os::fd::OwnedFd, glib::Error> {
    let bus = gio::bus_get_future(gio::BusType::System).await?;
    let spec = glib::VariantDict::new(None);
    spec.insert_value("path", &path.to_variant());
    let none = glib::VariantDict::new(None).end();
    let found = bus.call_future(
        Some("org.freedesktop.UDisks2"), "/org/freedesktop/UDisks2/Manager", "org.freedesktop.UDisks2.Manager", "ResolveDevice",
        Some(&glib::Variant::tuple_from_iter([spec.end(), none.clone()])), Some(glib::VariantTy::new("(ao)").unwrap()),
        gio::DBusCallFlags::NONE, -1,
    ).await?;
    let object = found.child_value(0).iter().next().and_then(|o| o.str().map(String::from))
        .ok_or_else(|| glib::Error::new(gio::IOErrorEnum::NotFound, &tr("The stick isn't there any more.")))?;
    let options = glib::VariantDict::new(None);
    options.insert_value("flags", &(libc::O_EXCL | libc::O_CLOEXEC).to_variant());
    let (reply, fds) = bus.call_with_unix_fd_list_future(
        Some("org.freedesktop.UDisks2"), &object, "org.freedesktop.UDisks2.Block", "OpenDevice",
        Some(&("rw", options.end()).to_variant()), Some(glib::VariantTy::new("(h)").unwrap()),
        gio::DBusCallFlags::ALLOW_INTERACTIVE_AUTHORIZATION, -1, None::<&gio::UnixFDList>,
    ).await?;
    let handle = reply.child_value(0).get::<glib::variant::Handle>().map_or(0, |h| h.0);
    fds.ok_or_else(|| glib::Error::new(gio::IOErrorEnum::Failed, "udisks gave no file"))?.get(handle)
}

#[derive(Clone, Copy, PartialEq)]
enum State {
    Idle,
    Busy,
    Done,
    Failed,
}

struct Flash {
    image: RefCell<Option<Image>>,
    list: RefCell<Vec<Drive>>,
    drive: RefCell<Option<Drive>>,
    state: Cell<State>,
    job: RefCell<Option<Arc<write::Job>>>,
    rate: Cell<(Instant, u64, f64)>,
    hold: RefCell<Option<gio::ApplicationHoldGuard>>,
    ejected: Cell<bool>,
    _volumes: gio::VolumeMonitor,

    win: RefCell<Option<adw::ApplicationWindow>>,
    steps: gtk::Box,
    image_name: gtk::Label,
    image_about: gtk::Label,
    image_pick: gtk::Button,
    drive_name: gtk::Label,
    drive_about: gtk::Label,
    drive_pick: gtk::MenuButton,
    drive_rows: gtk::ListBox,
    go: gtk::Button,
    note: gtk::Label,
    progress: gtk::Revealer,
    phase: gtk::Label,
    percent: gtk::Label,
    bar: vyntaris_ui::Segments,
    speed: gtk::Label,
    stop: gtk::Button,
    finished: gtk::Revealer,
    finished_icon: gtk::Image,
    finished_title: gtk::Label,
    finished_about: gtk::Label,
    eject: gtk::Button,
    again: gtk::Button,
}

impl Flash {
    fn pick_image(self: &Rc<Self>, file: &gio::File) {
        if self.state.get() == State::Busy {
            return;
        }
        let Some(path) = file.path() else { return };
        match probe(&path) {
            Ok(img) => {
                self.image.replace(Some(img));
                self.note.set_visible(false);
            }
            Err(e) => {
                self.image.replace(None);
                self.say(&e, true);
            }
        }
        self.state.set(State::Idle);
        self.show();
    }

    fn say(&self, text: &str, error: bool) {
        self.note.set_label(text);
        self.note.set_css_classes(if error { &["vyntaris-note", "card", "error"] } else { &["vyntaris-note", "card"] });
        self.note.set_visible(!text.is_empty());
    }

    fn refresh_drives(self: &Rc<Self>) {
        let list = drives();
        let picked = self.drive.borrow().clone();
        let still = picked.and_then(|p| list.iter().find(|d| d.path == p.path).cloned());
        let fits = |d: &Drive| self.image.borrow().as_ref().is_none_or(|i| i.size <= d.size);
        let only: Vec<&Drive> = list.iter().filter(|d| fits(d)).collect();
        // One stick plugged in: that's the one
        let now = still.or_else(|| if only.len() == 1 { Some(only[0].clone()) } else { None });
        if self.state.get() != State::Busy {
            self.drive.replace(now);
        }
        self.list.replace(list);
        self.show();
    }

    fn fill_drive_list(self: &Rc<Self>) {
        while let Some(row) = self.drive_rows.first_child() {
            self.drive_rows.remove(&row);
        }
        let image = self.image.borrow().as_ref().map_or(0, |i| i.size);
        for d in self.list.borrow().iter() {
            let small = image > d.size;
            let row = adw::ActionRow::builder().title(&d.name).use_markup(false).activatable(!small)
                .subtitle(if small { trf!("{0} · too small for this image", size(d.size)) } else { format!("{} · {}", size(d.size), d.path) })
                .build();
            row.add_prefix(&gtk::Image::from_icon_name("drive-removable-media-symbolic"));
            if self.drive.borrow().as_ref() == Some(d) {
                row.add_suffix(&gtk::Image::from_icon_name("object-select-symbolic"));
            }
            row.set_sensitive(!small);
            let (f, d) = (self.clone(), d.clone());
            row.connect_activated(move |_| {
                f.drive.replace(Some(d.clone()));
                f.drive_pick.popdown();
                f.show();
            });
            self.drive_rows.append(&row);
        }
    }

    fn show(self: &Rc<Self>) {
        let state = self.state.get();
        let image = self.image.borrow();
        match image.as_ref() {
            Some(i) => {
                self.image_name.set_label(&i.name);
                self.image_about.set_label(&[size(i.size), i.label.clone()].into_iter().filter(|s| !s.is_empty()).collect::<Vec<_>>().join(" · "));
                self.image_pick.set_label(&tr("Change"));
                if state == State::Idle && i.iso && !i.bootable {
                    self.say(&tr("This ISO starts a computer from a DVD, not from a USB stick (Windows' ISOs are like that): written as it is, the stick won't start one."), false);
                }
            }
            None => {
                self.image_name.set_label(&tr("Image"));
                self.image_about.set_label(&tr("An ISO or .img file, or drop one here"));
                self.image_pick.set_label(&tr("Pick image…"));
            }
        }
        let list = self.list.borrow();
        let drive = self.drive.borrow();
        match drive.as_ref() {
            Some(d) => {
                self.drive_name.set_label(&d.name);
                self.drive_about.set_label(&format!("{} · {}", size(d.size), d.path));
            }
            None => {
                self.drive_name.set_label(&tr("USB stick"));
                self.drive_about.set_label(&if list.is_empty() { tr("Plug one in") } else { trf!("{0} plugged in", list.len()) });
            }
        }
        drop(list);
        drop(drive);
        drop(image);
        self.fill_drive_list();
        let list = self.list.borrow();
        let drive = self.drive.borrow();
        let image = self.image.borrow();
        self.drive_pick.set_visible(!list.is_empty());
        self.drive_pick.set_label(&if drive.is_some() { tr("Change") } else { tr("Pick stick…") });
        let fits = matches!((image.as_ref(), drive.as_ref()), (Some(i), Some(d)) if i.size <= d.size);
        self.go.set_sensitive(fits && state != State::Busy);
        self.steps.set_sensitive(state != State::Busy);
        self.progress.set_reveal_child(state == State::Busy);
        self.finished.set_reveal_child(matches!(state, State::Done | State::Failed));
        self.steps.set_visible(!matches!(state, State::Done | State::Failed));
    }

    fn confirm(self: &Rc<Self>) {
        let (Some(win), Some(d)) = (self.win.borrow().clone(), self.drive.borrow().clone()) else { return };
        let ask = adw::AlertDialog::new(
            Some(&trf!("Erase {0}?", d.name)),
            Some(&trf!("Everything on it ({0}) is erased, and the image is written in its place.", size(d.size))),
        );
        ask.add_responses(&[("cancel", &tr("Cancel")), ("write", &tr("Erase and write"))]);
        ask.set_response_appearance("write", adw::ResponseAppearance::Destructive);
        ask.set_default_response(Some("cancel"));
        ask.set_close_response("cancel");
        let f = self.clone();
        glib::spawn_future_local(async move {
            if ask.choose_future(Some(&win)).await == "write" {
                f.start(d).await;
            }
        });
    }

    async fn start(self: &Rc<Self>, d: Drive) {
        let Some(path) = self.image.borrow().as_ref().map(|i| i.path.clone()) else { return };
        self.note.set_visible(false);
        self.state.set(State::Busy);
        self.phase.set_label(&tr("Getting the stick ready…"));
        self.percent.set_label("");
        self.speed.set_label("");
        self.stop.set_visible(false);
        self.bar.pulse();
        self.show();
        for part in &d.mounted {
            if let Err(e) = run(&["udisksctl", "unmount", "-b", part]).await {
                self.state.set(State::Idle);
                self.say(&trf!("{0} is in use, so it can't be erased: close what has it open. ({1})", d.name, e), true);
                return self.show();
            }
        }
        let fd = match open_drive(&d.path).await {
            Ok(fd) => fd,
            Err(e) => {
                self.state.set(State::Idle);
                let no = e.matches(gio::DBusError::AccessDenied) || e.message().contains("NotAuthorized") || e.message().contains("ismissed");
                self.say(&if no { String::new() } else { trf!("The stick couldn't be opened: {0}", e.message()) }, true);
                return self.show();
            }
        };
        let job = Arc::new(write::Job::default());
        self.job.replace(Some(job.clone()));
        self.rate.set((Instant::now(), 0, 0.0));
        self.ejected.set(false);
        if let Some(app) = self.win.borrow().as_ref().and_then(|w| w.application()) {
            self.hold.replace(Some(app.hold()));
        }
        self.stop.set_visible(true);
        self.stop.set_label(&tr("Stop"));
        let j = job.clone();
        std::thread::spawn(move || write::run(path, fd, j));
        let f = self.clone();
        glib::timeout_add_local(Duration::from_millis(200), move || f.tick());
    }

    fn tick(self: &Rc<Self>) -> glib::ControlFlow {
        let Some(job) = self.job.borrow().clone() else { return glib::ControlFlow::Break };
        let total = self.image.borrow().as_ref().map_or(1, |i| i.size.max(1));
        let (phase, bytes) = (job.phase.load(Ordering::SeqCst), job.bytes.load(Ordering::SeqCst));
        match phase {
            write::WRITING | write::CHECKING => {
                let (at, was, speed) = self.rate.get();
                let (dt, moved) = (at.elapsed().as_secs_f64(), bytes as f64 - was as f64);
                let mut speed = speed;
                if dt >= 1.0 {
                    let now = if moved >= 0.0 { moved / dt } else { 0.0 };
                    speed = if speed <= 0.0 { now } else { speed * 0.6 + now * 0.4 };
                    self.rate.set((Instant::now(), bytes, speed));
                }
                self.phase.set_label(&if phase == write::WRITING { tr("Writing…") } else { tr("Checking what was written…") });
                self.stop.set_label(&if phase == write::WRITING { tr("Stop") } else { tr("Skip the check") });
                self.percent.set_label(&format!("{}%", bytes * 100 / total));
                self.bar.set_fraction(bytes as f64 / total as f64);
                if speed > 0.0 && bytes > 0 {
                    let left = ((total - bytes.min(total)) as f64 / speed).round() as u64;
                    let left = if left < 60 { trf!("{0} s left", left) } else { trf!("{0} min left", left.div_ceil(60)) };
                    self.speed.set_label(&format!("{}/s · {}", size(speed as u64), left));
                } else {
                    self.speed.set_label("");
                }
                glib::ControlFlow::Continue
            }
            _ => {
                self.job.replace(None);
                self.hold.replace(None);
                self.finish(phase, &job.error.lock().unwrap());
                glib::ControlFlow::Break
            }
        }
    }

    fn finish(self: &Rc<Self>, phase: u8, error: &str) {
        let image = self.image.borrow().as_ref().map(|i| i.name.clone()).unwrap_or_default();
        let drive = self.drive.borrow().as_ref().map(|d| d.name.clone()).unwrap_or_default();
        let ok = phase == write::DONE;
        self.state.set(if ok { State::Done } else { State::Failed });
        self.finished_icon.set_icon_name(Some(if ok { "object-select-symbolic" } else { "dialog-warning-symbolic" }));
        self.finished_icon.set_css_classes(if ok { &["accent"] } else { &["error"] });
        self.finished_title.set_label(&if ok { tr("Ready") } else if phase == write::STOPPED { tr("Stopped") } else { tr("Not written") });
        self.finished_about.set_label(&if ok {
            trf!("{0} is on {1}: it can start a computer now.", image, drive)
        } else if phase == write::STOPPED {
            tr("The stick is only partly written: write it again before using it.")
        } else {
            error.to_string()
        });
        self.eject.set_visible(ok);
        self.eject.set_sensitive(true);
        self.eject.set_label(&tr("Remove safely"));
        self.again.set_label(&if ok { tr("Write another") } else { tr("Try again") });
        self.show();
        let win = self.win.borrow().clone();
        if let Some(app) = win.filter(|w| !w.is_active()).and_then(|w| w.application()) {
            let n = gio::Notification::new(&if ok { tr("The USB stick is ready") } else { tr("The USB stick wasn't written") });
            n.set_body(Some(&self.finished_about.label()));
            n.set_icon(&gio::ThemedIcon::new("usb-creator-gtk"));
            app.send_notification(Some("flash"), &n);
        }
    }

    fn eject(self: &Rc<Self>) {
        let Some(d) = self.drive.borrow().clone() else { return };
        self.eject.set_sensitive(false);
        let f = self.clone();
        glib::spawn_future_local(async move {
            match run(&["udisksctl", "power-off", "-b", &d.path]).await {
                Ok(()) => {
                    f.ejected.set(true);
                    f.eject.set_visible(false);
                    f.finished_about.set_label(&trf!("{0} can be taken out now.", d.name));
                }
                Err(e) => {
                    f.eject.set_sensitive(true);
                    f.finished_about.set_label(&trf!("It can't be removed safely yet: {0}", e));
                }
            }
        });
    }
}

fn build(app: &adw::Application) -> adw::ApplicationWindow {
    let label = |classes: &[&str]| gtk::Label::builder().xalign(0.5).justify(gtk::Justification::Center).wrap(true).css_classes(classes).build();
    let one_line = |classes: &[&str]| gtk::Label::builder().ellipsize(gtk::pango::EllipsizeMode::Middle).max_width_chars(22).css_classes(classes).build();
    let f = Rc::new(Flash {
        image: RefCell::default(),
        list: RefCell::default(),
        drive: RefCell::default(),
        state: Cell::new(State::Idle),
        job: RefCell::default(),
        rate: Cell::new((Instant::now(), 0, 0.0)),
        hold: RefCell::default(),
        ejected: Cell::new(false),
        _volumes: gio::VolumeMonitor::get(),
        win: RefCell::default(),
        steps: gtk::Box::builder().spacing(12).homogeneous(true).build(),
        image_name: one_line(&["heading"]),
        image_about: one_line(&["dim-label", "caption"]),
        image_pick: gtk::Button::builder().css_classes(["pill"]).halign(gtk::Align::Center).build(),
        drive_name: one_line(&["heading"]),
        drive_about: one_line(&["dim-label", "caption"]),
        drive_pick: gtk::MenuButton::builder().css_classes(["pill"]).halign(gtk::Align::Center).always_show_arrow(false).build(),
        drive_rows: gtk::ListBox::builder().selection_mode(gtk::SelectionMode::None).width_request(360).css_classes(["boxed-list"]).build(),
        go: gtk::Button::builder().label(tr("Write")).css_classes(["suggested-action", "pill"]).halign(gtk::Align::Center).build(),
        note: gtk::Label::builder().xalign(0.0).wrap(true).visible(false).css_classes(["vyntaris-note", "card"]).build(),
        progress: gtk::Revealer::builder().transition_type(gtk::RevealerTransitionType::SlideDown).build(),
        phase: gtk::Label::builder().xalign(0.0).hexpand(true).css_classes(["heading"]).build(),
        percent: gtk::Label::builder().css_classes(["numeric", "dim-label"]).build(),
        bar: vyntaris_ui::Segments::new(),
        speed: gtk::Label::builder().xalign(0.0).hexpand(true).css_classes(["numeric", "dim-label", "caption"]).build(),
        stop: gtk::Button::builder().css_classes(["destructive-action", "pill"]).build(),
        finished: gtk::Revealer::builder().transition_type(gtk::RevealerTransitionType::Crossfade).build(),
        finished_icon: gtk::Image::builder().pixel_size(48).build(),
        finished_title: label(&["title-2"]),
        finished_about: label(&["dim-label"]),
        eject: gtk::Button::builder().css_classes(["suggested-action", "pill"]).build(),
        again: gtk::Button::builder().css_classes(["pill"]).build(),
    });

    // Three steps side by side, as they're done: the image, the stick, writing.
    let step = |n: &str, icon: &str, name: &gtk::Label, about: &gtk::Label, action: &gtk::Widget| {
        let card = gtk::Box::builder().orientation(gtk::Orientation::Vertical).spacing(6).css_classes(["card"]).build();
        card.append(&gtk::Label::builder().label(n).halign(gtk::Align::Start).margin_top(12).margin_start(12).css_classes(["vyntaris-badge"]).build());
        card.append(&gtk::Image::builder().icon_name(icon).pixel_size(48).margin_bottom(8).css_classes(["accent"]).build());
        card.append(name);
        card.append(about);
        action.set_margin_top(12);
        action.set_margin_bottom(20);
        card.append(action);
        card
    };
    let pop = gtk::Popover::builder().child(&gtk::ScrolledWindow::builder().hscrollbar_policy(gtk::PolicyType::Never)
        .propagate_natural_height(true).propagate_natural_width(true).max_content_height(320).child(&f.drive_rows).build()).build();
    f.drive_pick.set_popover(Some(&pop));
    let write_name = one_line(&["heading"]);
    write_name.set_label(&tr("Write"));
    let write_about = one_line(&["dim-label", "caption"]);
    write_about.set_label(&tr("Then checked, byte by byte"));
    f.steps.append(&step("1", "media-optical-symbolic", &f.image_name, &f.image_about, f.image_pick.upcast_ref()));
    f.steps.append(&step("2", "drive-removable-media-symbolic", &f.drive_name, &f.drive_about, f.drive_pick.upcast_ref()));
    f.steps.append(&step("3", "media-flash-symbolic", &write_name, &write_about, f.go.upcast_ref()));

    let line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    line.append(&f.phase);
    line.append(&f.percent);
    let under = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    under.append(&f.speed);
    under.append(&f.stop);
    let busy = gtk::Box::builder().orientation(gtk::Orientation::Vertical).spacing(10).css_classes(["card"]).build();
    for w in [line.upcast_ref::<gtk::Widget>(), f.bar.widget().upcast_ref(), under.upcast_ref()] {
        w.set_margin_start(16);
        w.set_margin_end(16);
        busy.append(w);
    }
    line.set_margin_top(14);
    under.set_margin_bottom(14);
    f.progress.set_child(Some(&busy));

    let buttons = gtk::Box::builder().spacing(12).halign(gtk::Align::Center).margin_top(12).build();
    buttons.append(&f.again);
    buttons.append(&f.eject);
    let end = gtk::Box::builder().orientation(gtk::Orientation::Vertical).spacing(8).margin_top(24).margin_bottom(24)
        .margin_start(24).margin_end(24).build();
    for w in [f.finished_icon.upcast_ref::<gtk::Widget>(), f.finished_title.upcast_ref(), f.finished_about.upcast_ref(), buttons.upcast_ref()] {
        end.append(w);
    }
    let end_card = gtk::Box::builder().css_classes(["card"]).build();
    end.set_hexpand(true);
    end_card.append(&end);
    f.finished.set_child(Some(&end_card));

    let page = gtk::Box::builder().orientation(gtk::Orientation::Vertical).spacing(18).valign(gtk::Align::Center)
        .margin_top(18).margin_bottom(24).margin_start(18).margin_end(18).build();
    for w in [f.steps.upcast_ref::<gtk::Widget>(), f.note.upcast_ref(), f.progress.upcast_ref(), f.finished.upcast_ref()] {
        page.append(w);
    }
    let scroll = gtk::ScrolledWindow::builder().hscrollbar_policy(gtk::PolicyType::Never).vexpand(true)
        .child(&adw::Clamp::builder().maximum_size(760).child(&page).build()).build();
    let view = adw::ToolbarView::new();
    view.add_top_bar(&adw::HeaderBar::builder().title_widget(&adw::WindowTitle::new(&tr("Flash"), &tr("Image to USB stick"))).build());
    view.set_content(Some(&scroll));

    let win = adw::ApplicationWindow::builder().application(app).title(tr("Flash")).default_width(760).default_height(500)
        .width_request(620).height_request(420).content(&view).build();
    vyntaris_ui::escape_closes(&win);
    f.win.replace(Some(win.clone()));

    let ff = f.clone();
    f.image_pick.connect_clicked(move |_| {
        let ff = ff.clone();
        let images = gtk::FileFilter::new();
        images.set_name(Some(&tr("Disk images")));
        for p in ["*.iso", "*.ISO", "*.img", "*.IMG", "*.raw"] {
            images.add_pattern(p);
        }
        images.add_mime_type("application/x-cd-image");
        let filters = gio::ListStore::new::<gtk::FileFilter>();
        filters.append(&images);
        let dialog = gtk::FileDialog::builder().title(tr("Pick an image")).modal(true).filters(&filters).default_filter(&images).build();
        if let Some(dir) = glib::user_special_dir(glib::UserDirectory::Downloads) {
            dialog.set_initial_folder(Some(&gio::File::for_path(dir)));
        }
        let win = ff.win.borrow().clone();
        glib::spawn_future_local(async move {
            if let Ok(file) = dialog.open_future(win.as_ref()).await {
                ff.pick_image(&file);
                ff.refresh_drives();
            }
        });
    });
    let ff = f.clone();
    f.go.connect_clicked(move |_| ff.confirm());
    let ff = f.clone();
    f.stop.connect_clicked(move |b| {
        if let Some(job) = ff.job.borrow().as_ref() {
            job.stop.store(true, Ordering::SeqCst);
            b.set_sensitive(false);
        }
    });
    f.stop.connect_visible_notify(|b| b.set_sensitive(true));
    let ff = f.clone();
    f.eject.connect_clicked(move |_| ff.eject());
    let ff = f.clone();
    f.again.connect_clicked(move |_| {
        ff.state.set(State::Idle);
        ff.stop.set_sensitive(true);
        if ff.ejected.get() {
            ff.drive.replace(None);
        }
        ff.refresh_drives();
    });

    // An image dropped anywhere on the window
    let drop = gtk::DropTarget::new(gio::File::static_type(), gdk::DragAction::COPY);
    let ff = f.clone();
    drop.connect_drop(move |_, v, _, _| {
        let Ok(file) = v.get::<gio::File>() else { return false };
        ff.pick_image(&file);
        ff.refresh_drives();
        true
    });
    win.add_controller(drop);

    // Sticks coming and going; lsblk sees them a moment after
    let later = {
        let ff = f.clone();
        move || {
            let ff = ff.clone();
            glib::timeout_add_local_once(Duration::from_millis(700), move || ff.refresh_drives());
        }
    };
    let l = later.clone();
    f._volumes.connect_drive_connected(move |_, _| l());
    let l = later.clone();
    f._volumes.connect_drive_disconnected(move |_, _| l());
    let l = later.clone();
    f._volumes.connect_drive_changed(move |_, _| l());
    let l = later;
    win.connect_is_active_notify(move |w| if w.is_active() { l() });

    f.refresh_drives();
    APP.with_borrow_mut(|a| *a = Some(f));
    win
}
