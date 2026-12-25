//! A small window for StaySpicy. It answers one question, "is everything up to date?", and has
//! one button, which fixes whatever is wrong. Everything else is on the settings page.
//!
//! It only reads the files the script leaves behind, so it opens instantly and does no work
//! of its own. The buttons run the installed script, which stays the only thing that ever
//! touches Spotify or Spicetify.
#![windows_subsystem = "windows"]

use eframe::egui;
use egui::{Align, Button, Color32, FontFamily, FontId, Layout, RichText, Sense, Stroke, TextStyle, Ui, vec2};
use serde_json::{Map, Value};
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, SystemTime};

const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const CHECK: Action = Action::Run(&["-Now"], "Checking...");
const SWITCH: Action = Action::Run(&["-Downgrade", "-Yes"], "Switching Spotify...");
const TURN_ON: Action = Action::Run(&["-Apply"], "Turning on...");
const SPOTIFY_DOWNLOAD: &str = "https://www.spotify.com/download/windows/";

const BACKGROUND: Color32 = Color32::from_rgb(18, 18, 18);
const CARD: Color32 = Color32::from_rgb(31, 31, 31);
const CONTROL: Color32 = Color32::from_rgb(51, 51, 51);
const HOVER: Color32 = Color32::from_rgb(68, 68, 68);
const TEXT: Color32 = Color32::from_rgb(245, 245, 245);
const MUTED: Color32 = Color32::from_rgb(179, 179, 179);
const GREEN: Color32 = Color32::from_rgb(30, 215, 96);
const AMBER: Color32 = Color32::from_rgb(255, 183, 77);

/// What the last check found, as saved by the script.
#[derive(Clone)]
struct Seen {
    stayspicy: String,
    spicetify: String,
    spotify: String,
    latest_stayspicy: String,
    latest_spicetify: String,
    held: String, // Spotify version whose updates are paused, if any
    note: String, // what the script is waiting for
    applied: bool,
    off: bool, // by the user's choice
    too_new: bool,
    waiting: bool,
}

#[derive(Clone, Copy, PartialEq)]
enum Page {
    Main,
    Settings,
}

#[derive(Clone, Copy, PartialEq)]
enum Mood {
    Good,
    Attention,
    Off,
    Busy,
}

/// What the main button does.
#[derive(Clone, Copy)]
enum Action {
    Run(&'static [&'static str], &'static str), // the script's switches, and what to call it meanwhile
    Open(&'static str),
}

/// The main page: how things stand, and the one thing to do about it.
struct View {
    mood: Mood,
    title: &'static str,
    detail: String,
    button: &'static str,
    action: Action,
}

struct App {
    dir: PathBuf,
    page: Page,
    seen: Option<Seen>,
    settings: Map<String, Value>,
    log_size: usize,
    checked_at: Option<SystemTime>,
    running: Option<(Child, &'static str)>,
    problem: String,
}

fn read_json(path: &Path) -> Map<String, Value> {
    // Windows PowerShell starts UTF-8 files with a byte order mark.
    std::fs::read_to_string(path)
        .ok()
        .and_then(|text| serde_json::from_str(text.trim_start_matches('\u{feff}')).ok())
        .unwrap_or_default()
}

fn modified(path: &Path) -> Option<SystemTime> {
    std::fs::metadata(path).and_then(|m| m.modified()).ok()
}

fn ago(time: SystemTime) -> String {
    // An error means the time is in the future: the PC's clock was moved back.
    match time.elapsed().map(|d| d.as_secs() / 60) {
        Ok(0) => "just now".into(),
        Ok(1) => "1 minute ago".into(),
        Ok(m) if m < 120 => format!("{m} minutes ago"),
        Ok(m) if m < 48 * 60 => format!("{} hours ago", m / 60),
        Ok(m) => format!("{} days ago", m / (24 * 60)),
        Err(_) => "time unknown".into(),
    }
}

/// "1.3.14.3042" becomes "1.3.14", the way Spicetify writes them.
fn short_version(version: &str) -> String {
    version.split('.').take(3).collect::<Vec<_>>().join(".")
}

/// Whether the newest known version is newer than the one in use.
fn behind(have: &str, latest: &str) -> bool {
    let parts = |v: &str| v.split('.').map(|p| p.parse::<u32>().unwrap_or(0)).collect::<Vec<_>>();
    !latest.is_empty() && parts(latest) > parts(have)
}

/// The last error in the part of the log a command added.
fn last_error(added: &str) -> Option<String> {
    let line = added.lines().rev().find(|l| l.contains("[ERROR]"))?;
    line.split_once("] ").map(|(_, text)| text.to_owned())
}

fn semibold(size: f32) -> FontId {
    FontId::new(size, FontFamily::Name("semibold".into()))
}

/// Windows' own font, which is far easier to read at small sizes than egui's.
fn set_style(ctx: &egui::Context) {
    let mut fonts = egui::FontDefinitions::default();
    let fallback = fonts.families[&FontFamily::Proportional].clone();
    let folder = PathBuf::from(std::env::var_os("WINDIR").unwrap_or_else(|| "C:\\Windows".into())).join("Fonts");
    for (family, file) in [(FontFamily::Proportional, "segoeui.ttf"), (FontFamily::Name("semibold".into()), "seguisb.ttf")] {
        let mut names = fallback.clone();
        if let Ok(data) = std::fs::read(folder.join(file)) {
            fonts.font_data.insert(file.into(), egui::FontData::from_owned(data).into());
            names.insert(0, file.into());
        }
        fonts.families.insert(family, names);
    }
    ctx.set_fonts(fonts);

    ctx.set_theme(egui::Theme::Dark);
    ctx.all_styles_mut(|style| {
        style.text_styles.insert(TextStyle::Body, FontId::proportional(15.0));
        style.text_styles.insert(TextStyle::Button, FontId::proportional(15.0));
        style.text_styles.insert(TextStyle::Small, FontId::proportional(13.0));
        style.spacing.button_padding = vec2(14.0, 7.0);
        style.spacing.item_spacing = vec2(8.0, 6.0);
        style.spacing.interact_size.y = 32.0;
        let visuals = &mut style.visuals;
        visuals.override_text_color = Some(TEXT);
        visuals.weak_text_color = Some(MUTED);
        visuals.panel_fill = BACKGROUND;
        visuals.window_fill = CARD;
        visuals.selection.bg_fill = Color32::from_rgb(24, 105, 52);
        let widgets = &mut visuals.widgets;
        for (widget, fill) in [
            (&mut widgets.inactive, CONTROL),
            (&mut widgets.hovered, HOVER),
            (&mut widgets.active, HOVER),
            (&mut widgets.open, HOVER),
        ] {
            widget.bg_fill = fill;
            widget.weak_bg_fill = fill;
            widget.bg_stroke = Stroke::NONE;
            widget.corner_radius = egui::CornerRadius::same(8);
            widget.expansion = 0.0;
        }
    });
}

fn card(ui: &mut Ui, contents: impl FnOnce(&mut Ui)) {
    egui::Frame::new().fill(CARD).corner_radius(12).inner_margin(egui::Margin::symmetric(16, 10)).show(ui, |ui| {
        ui.set_width(ui.available_width());
        contents(ui);
    });
}

/// A line with a name on the left and something on the right.
fn row(ui: &mut Ui, name: &str, right: impl FnOnce(&mut Ui)) {
    ui.horizontal(|ui| {
        ui.set_min_height(38.0);
        ui.label(name);
        ui.with_layout(Layout::right_to_left(Align::Center), right);
    });
}

/// A drop-down. Returns the new value when another one is picked.
fn pick<T: PartialEq + Clone>(ui: &mut Ui, id: &str, current: &T, options: &[(T, String)]) -> Option<T> {
    let mut picked = current.clone();
    let shown = options.iter().find(|o| o.0 == *current).map_or("Custom", |o| o.1.as_str());
    egui::ComboBox::from_id_salt(id).width(180.0).selected_text(shown).show_ui(ui, |ui| {
        for (value, text) in options {
            ui.selectable_value(&mut picked, value.clone(), text);
        }
    });
    (picked != *current).then_some(picked)
}

fn switch(ui: &mut Ui, on: bool, name: &str) -> bool {
    let (rect, response) = ui.allocate_exact_size(vec2(46.0, 26.0), Sense::click());
    let enabled = ui.is_enabled();
    response.widget_info(|| egui::WidgetInfo::selected(egui::Role::Switch, enabled, on, name));
    let slide = ui.ctx().animate_bool_responsive(response.id, on);
    let track = if on { GREEN } else if response.hovered() { HOVER } else { Color32::from_rgb(90, 90, 90) };
    ui.painter().rect_filled(rect, 13.0, track);
    let x = egui::lerp(rect.left() + 13.0..=rect.right() - 13.0, slide);
    ui.painter().circle_filled(egui::pos2(x, rect.center().y), 10.0, Color32::WHITE);
    if response.has_focus() {
        ui.painter().rect_stroke(rect.expand(2.0), 15.0, Stroke::new(1.5, TEXT), egui::StrokeKind::Outside);
    }
    response.clicked()
}

/// The main button: green when there is something to do, grey when all is well.
fn main_button(ui: &mut Ui, text: &str, wanted: bool) -> bool {
    let (fill, color) = if wanted { (GREEN, Color32::BLACK) } else { (CONTROL, TEXT) };
    let button = Button::new(RichText::new(text).font(semibold(16.0)).color(color)).fill(fill).corner_radius(22);
    let layout = Layout::centered_and_justified(egui::Direction::TopDown);
    ui.allocate_ui_with_layout(vec2(ui.available_width(), 44.0), layout, |ui| ui.add(button).clicked()).inner
}

fn badge(ui: &mut Ui, mood: Mood) {
    let (rect, _) = ui.allocate_exact_size(vec2(64.0, 64.0), Sense::hover());
    let (c, p) = (rect.center(), ui.painter());
    let color = match mood {
        Mood::Good => GREEN,
        Mood::Attention => AMBER,
        Mood::Off => Color32::from_rgb(90, 90, 90),
        Mood::Busy => {
            egui::Spinner::new().size(52.0).color(GREEN).paint_at(ui, rect.shrink(6.0));
            return;
        }
    };
    p.circle_filled(c, 32.0, color);
    let pen = Stroke::new(5.5, if mood == Mood::Off { TEXT } else { Color32::BLACK });
    let line = |from: (f32, f32), to: (f32, f32)| {
        let (a, b) = (c + vec2(from.0, from.1), c + vec2(to.0, to.1));
        p.line_segment([a, b], pen);
        p.circle_filled(a, 2.75, pen.color);
        p.circle_filled(b, 2.75, pen.color);
    };
    match mood {
        Mood::Good => {
            line((-13.0, 1.0), (-4.0, 10.0));
            line((-4.0, 10.0), (14.0, -9.0));
        }
        Mood::Attention => {
            line((0.0, -15.0), (0.0, 4.0));
            p.circle_filled(c + vec2(0.0, 14.5), 3.6, pen.color);
        }
        _ => line((-11.0, 0.0), (11.0, 0.0)),
    }
}

impl App {
    fn new(ctx: &egui::Context) -> Self {
        set_style(ctx);
        let dir = PathBuf::from(std::env::var_os("LOCALAPPDATA").unwrap_or_default()).join("StaySpicy");
        let mut app = Self {
            dir,
            page: Page::Main,
            seen: None,
            settings: Map::new(),
            log_size: 0,
            checked_at: None,
            running: None,
            problem: String::new(),
        };
        app.reload();
        app
    }

    fn script(&self) -> PathBuf {
        self.dir.join("StaySpicy.ps1")
    }

    fn read_log(&self) -> String {
        std::fs::read(self.dir.join("updater.log")).map(|b| String::from_utf8_lossy(&b).into_owned()).unwrap_or_default()
    }

    fn reload(&mut self) {
        let state_path = self.dir.join("state.json");
        let changed_at = modified(&state_path);
        let state = read_json(&state_path);
        // Caught while being written: keep what is shown, and look again at the next refresh.
        if state.is_empty() && self.seen.is_some() {
            return;
        }
        self.checked_at = changed_at;
        let text = |map: &Map<String, Value>, key: &str| map.get(key).and_then(Value::as_str).unwrap_or("").to_owned();
        self.seen = state.get("Seen").and_then(Value::as_object).map(|seen| {
            let flag = |key: &str| seen.get(key).and_then(Value::as_bool).unwrap_or(false);
            Seen {
                stayspicy: text(seen, "StaySpicy"),
                spicetify: text(seen, "Spicetify"),
                latest_stayspicy: text(&state, "LatestSelf"),
                latest_spicetify: text(&state, "LatestVersion"),
                spotify: short_version(&text(seen, "Spotify")),
                held: text(seen, "Held"),
                note: text(&state, "LastNote"),
                applied: flag("Applied"),
                off: flag("Off"),
                too_new: flag("TooNew"),
                waiting: flag("Waiting"),
            }
        });
        let settings = read_json(&self.dir.join("settings.json"));
        if !settings.is_empty() {
            self.settings = settings;
        }
    }

    fn run(&mut self, switches: &[&str], doing: &'static str) {
        let powershell = PathBuf::from(std::env::var_os("WINDIR").unwrap_or_else(|| "C:\\Windows".into()))
            .join("System32\\WindowsPowerShell\\v1.0\\powershell.exe");
        let started = Command::new(powershell)
            .args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File"])
            .arg(self.script())
            .args(switches)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(CREATE_NO_WINDOW)
            .spawn();
        self.page = Page::Main;
        self.log_size = self.read_log().len();
        match started {
            Ok(child) => {
                self.problem.clear();
                self.running = Some((child, doing));
            }
            Err(error) => self.problem = format!("Could not start: {error}"),
        }
    }

    fn act(&mut self, action: Action) {
        match action {
            Action::Run(switches, doing) => self.run(switches, doing),
            Action::Open(address) => self.open("explorer.exe", address.as_ref()),
        }
    }

    fn open(&mut self, program: &str, what: &std::ffi::OsStr) {
        if let Err(error) = Command::new(program).arg(what).spawn() {
            self.problem = format!("Could not open it: {error}");
        }
    }

    fn save_settings(&mut self) {
        let saved = serde_json::to_string_pretty(&self.settings)
            .map_err(|e| e.to_string())
            .and_then(|text| std::fs::write(self.dir.join("settings.json"), text).map_err(|e| e.to_string()));
        self.problem = saved.err().map(|e| format!("Could not save: {e}")).unwrap_or_default();
    }

    /// Notices a finished command, and checks made by the scheduled task.
    fn refresh(&mut self) {
        if let Some((child, _)) = &mut self.running {
            let failed = match child.try_wait() {
                Ok(None) => return,
                Ok(Some(status)) => !status.success(),
                Err(_) => true,
            };
            self.running = None;
            let log = self.read_log();
            // A log that was started afresh meanwhile is shorter than before.
            let added = log.get(self.log_size..).unwrap_or(&log);
            self.problem = match last_error(added) {
                Some(error) => error,
                None if failed => "Something went wrong.".into(),
                None => String::new(),
            };
            self.reload();
        } else if modified(&self.dir.join("state.json")) != self.checked_at {
            self.reload();
        }
    }

    fn wants_supported(&self) -> bool {
        self.settings.get("SpotifyVersion").and_then(Value::as_str) != Some("Newest")
    }

    fn view(&self) -> View {
        let view = |mood, title, detail: &str, button, action| View { mood, title, detail: detail.to_owned(), button, action };
        if let Some((_, doing)) = &self.running {
            return view(Mood::Busy, doing, "", "Check for updates", CHECK);
        }
        if !self.problem.is_empty() {
            return view(Mood::Attention, "That didn't work", "", "Try again", CHECK);
        }
        let Some(seen) = &self.seen else {
            return view(Mood::Attention, "Not checked yet", "", "Check for updates", CHECK);
        };
        let updates = self.settings.get("UpdateSpicetify").and_then(Value::as_bool) != Some(false);
        if seen.spicetify.is_empty() {
            let install = Action::Run(&["-Install"], "Installing...");
            view(Mood::Attention, "Spicetify is missing", "", "Install it", install)
        } else if seen.spotify.is_empty() {
            let detail = "Get it from spotify.com, not the Microsoft Store";
            view(Mood::Attention, "Spotify is missing", detail, "Get Spotify", Action::Open(SPOTIFY_DOWNLOAD))
        } else if seen.off {
            view(Mood::Off, "Spicetify is off", "", "Turn on", TURN_ON)
        } else if seen.note.contains("not been opened") {
            view(Mood::Attention, "Open Spotify once", "Then Spicetify can be added", "Check again", CHECK)
        } else if seen.waiting && seen.note.contains("Waiting until Spotify is") {
            let detail = if seen.note.contains("paused") { "Pause your music to finish" } else { "Close Spotify to finish" };
            let restart = Action::Run(&["-Now", "-RestartNow"], "Updating...");
            view(Mood::Attention, "Update ready", detail, "Restart Spotify now", restart)
        } else if seen.waiting && seen.note.contains("Could not check") {
            view(Mood::Attention, "Couldn't check for updates", "Trying again soon", "Try again", CHECK)
        } else if seen.waiting {
            view(Mood::Attention, "Almost done", "Trying again in a few minutes", "Try again", CHECK)
        } else if !seen.applied {
            view(Mood::Attention, "Spicetify isn't working yet", "Trying again later", "Try again", CHECK)
        } else if seen.too_new && self.wants_supported() {
            view(Mood::Attention, "Spotify updated too soon", "Spicetify may not work properly", "Fix it", SWITCH)
        } else if updates && behind(&seen.spicetify, &seen.latest_spicetify) {
            let detail = if seen.note.contains("package manager") { "Update it where you installed it" } else { "Trying again later" };
            view(Mood::Attention, "Spicetify is out of date", detail, "Try again", CHECK)
        } else {
            let checked = self.checked_at.map(|t| format!("Checked {}", ago(t))).unwrap_or_default();
            view(Mood::Good, "Everything is up to date", &checked, "Check for updates", CHECK)
        }
    }

    fn hero(&self, ui: &mut Ui, mood: Mood, title: &str, detail: &str) {
        ui.vertical_centered(|ui| {
            ui.add_space(18.0);
            badge(ui, mood);
            ui.add_space(8.0);
            ui.label(RichText::new(title).font(semibold(24.0)));
            // Always takes up a line, so nothing jumps when it appears; an error may take two.
            let (text, color) = if self.problem.is_empty() { (detail, MUTED) } else { (self.problem.as_str(), AMBER) };
            let text = if text.is_empty() { " " } else { text };
            let mut job = egui::text::LayoutJob::simple(text.to_owned(), FontId::proportional(15.0), color, ui.available_width());
            job.wrap.max_rows = 2;
            job.halign = Align::Center;
            ui.label(job).on_hover_text(text);
            ui.add_space(12.0);
        });
    }

    /// Each program, its version, and whether that is the one to have.
    fn versions(&self, ui: &mut Ui, seen: &Seen) {
        let own = if seen.stayspicy.is_empty() { env!("CARGO_PKG_VERSION") } else { &seen.stayspicy };
        let fresh = |have: &str, latest: &str| {
            if behind(have, latest) { ("Update available", AMBER) } else { ("Up to date", MUTED) }
        };
        let spotify = if seen.too_new && self.wants_supported() && !seen.off {
            ("Too new for Spicetify", AMBER)
        } else if !seen.held.is_empty() {
            ("Newest that works", MUTED)
        } else {
            ("Up to date", MUTED)
        };
        for (name, version, (status, color)) in [
            ("Spotify", seen.spotify.as_str(), spotify),
            ("Spicetify", seen.spicetify.as_str(), fresh(&seen.spicetify, &seen.latest_spicetify)),
            ("StaySpicy", own, fresh(own, &seen.latest_stayspicy)),
        ] {
            if version.is_empty() {
                continue;
            }
            row(ui, name, |ui| {
                ui.label(RichText::new(status).color(color));
                ui.with_layout(Layout::left_to_right(Align::Center), |ui| ui.label(RichText::new(version).color(MUTED)));
            });
        }
    }

    fn main_page(&mut self, ui: &mut Ui) {
        let view = self.view();
        self.hero(ui, view.mood, view.title, &view.detail);
        if let Some(seen) = &self.seen {
            card(ui, |ui| self.versions(ui, seen));
        }
        ui.with_layout(Layout::bottom_up(Align::Center), |ui| {
            if ui.add(Button::new(RichText::new("Settings").color(MUTED)).frame(false)).clicked() {
                self.page = Page::Settings;
            }
            ui.add_enabled_ui(self.running.is_none(), |ui| {
                if main_button(ui, view.button, !matches!(view.mood, Mood::Good | Mood::Busy)) {
                    self.act(view.action);
                }
            });
        });
    }

    fn settings_page(&mut self, ui: &mut Ui) {
        ui.horizontal(|ui| {
            if ui.button("Back").clicked() {
                self.page = Page::Main;
            }
            ui.add_space(4.0);
            ui.label(RichText::new("Settings").font(semibold(20.0)));
        });
        ui.add_space(10.0);
        let named = |options: &[(&str, &str)]| options.iter().map(|o| (o.0.to_owned(), o.1.to_owned())).collect::<Vec<_>>();
        let text = |key: &str, or: &str| self.settings.get(key).and_then(Value::as_str).unwrap_or(or).to_owned();
        let mut change: Option<(&str, Value)> = None;
        let mut action = None;
        let seen = self.seen.clone();

        ui.add_enabled_ui(self.running.is_none(), |ui| {
            card(ui, |ui| {
                if let Some(seen) = seen.as_ref().filter(|s| !s.spicetify.is_empty() && !s.spotify.is_empty()) {
                    row(ui, "Spicetify", |ui| {
                        if switch(ui, !seen.off, "Spicetify") {
                            action = Some(if seen.off { TURN_ON } else { Action::Run(&["-TurnOff"], "Turning off...") });
                        }
                    });
                }
                row(ui, "Spotify version", |ui| {
                    let options = named(&[("Supported", "Newest that works"), ("Newest", "Always newest")]);
                    if let Some(version) = pick(ui, "version", &text("SpotifyVersion", "Supported"), &options) {
                        let seen = seen.as_ref();
                        action = if version == "Newest" {
                            Some(Action::Run(&["-AllowSpotifyUpdates"], "Saving..."))
                        } else if seen.is_some_and(|s| s.too_new && !s.off) {
                            Some(SWITCH)
                        } else {
                            Some(CHECK)
                        };
                        change = Some(("SpotifyVersion", version.into()));
                    }
                });
                row(ui, "Restart Spotify", |ui| {
                    let options = named(&[
                        ("RestartIfIdle", "When music stops"),
                        ("WaitUntilClosed", "When I close it"),
                        ("AlwaysRestart", "Right away"),
                    ]);
                    if let Some(when) = pick(ui, "restart", &text("WhenSpotifyIsRunning", "RestartIfIdle"), &options) {
                        change = Some(("WhenSpotifyIsRunning", when.into()));
                    }
                });
                row(ui, "Check for updates", |ui| {
                    let options = [1.0, 3.0, 6.0, 12.0, 24.0].map(|h| {
                        (h, if h == 1.0 { "Every hour".to_owned() } else { format!("Every {h} hours") })
                    });
                    let current = self.settings.get("CheckEveryHours").and_then(Value::as_f64).unwrap_or(6.0);
                    if let Some(hours) = pick(ui, "hours", &current, &options) {
                        change = Some(("CheckEveryHours", (hours as u64).into()));
                        action = Some(Action::Run(&["-Install"], "Saving...")); // the schedule lives in Task Scheduler
                    }
                });
                row(ui, "Notifications", |ui| {
                    let on = self.settings.get("Notifications").and_then(Value::as_bool).unwrap_or(true);
                    if switch(ui, on, "Notifications") {
                        change = Some(("Notifications", (!on).into()));
                    }
                });
            });
        });
        ui.with_layout(Layout::bottom_up(Align::Center), |ui| {
            if ui.add(Button::new(RichText::new("Open log").color(MUTED)).frame(false)).clicked() {
                self.open("notepad.exe", self.dir.join("updater.log").as_os_str());
            }
        });

        if let Some((key, value)) = change {
            self.settings.insert(key.into(), value);
            self.save_settings();
        }
        if let Some(action) = action {
            self.act(action);
        }
    }
}

impl eframe::App for App {
    fn ui(&mut self, ui: &mut Ui, _frame: &mut eframe::Frame) {
        self.refresh();
        // Draws only on input or at this pace, so an open window costs next to nothing.
        let pace = if self.running.is_some() { 150 } else { 2000 };
        ui.ctx().request_repaint_after(Duration::from_millis(pace));

        let frame = egui::Frame::new().fill(BACKGROUND).inner_margin(egui::Margin::same(16));
        egui::CentralPanel::default().frame(frame).show(ui, |ui| {
            if !self.script().exists() {
                self.hero(ui, Mood::Attention, "StaySpicy is not installed", "Run Install.cmd first");
                return;
            }
            match self.page {
                Page::Main => self.main_page(ui),
                Page::Settings => self.settings_page(ui),
            }
        });
    }
}

/// A green dot with a white tick mark, drawn here so there is no image file to load.
fn icon() -> egui::IconData {
    const SIZE: i32 = 64;
    let near = |x: f32, y: f32, a: (f32, f32), b: (f32, f32)| {
        let (dx, dy) = (b.0 - a.0, b.1 - a.1);
        let t = (((x - a.0) * dx + (y - a.1) * dy) / (dx * dx + dy * dy)).clamp(0.0, 1.0);
        (x - a.0 - t * dx).hypot(y - a.1 - t * dy) < 4.5
    };
    let mut rgba = Vec::with_capacity((SIZE * SIZE * 4) as usize);
    for y in 0..SIZE {
        for x in 0..SIZE {
            let (x, y) = (x as f32 + 0.5, y as f32 + 0.5);
            let tick = near(x, y, (19.0, 33.0), (28.0, 42.0)) || near(x, y, (28.0, 42.0), (45.0, 23.0));
            let inside = (x - 32.0).hypot(y - 32.0) < 30.0;
            rgba.extend(match (inside, tick) {
                (true, true) => [255, 255, 255, 255],
                (true, false) => [46, 160, 90, 255],
                _ => [0, 0, 0, 0],
            });
        }
    }
    egui::IconData { rgba, width: SIZE as u32, height: SIZE as u32 }
}

fn main() -> eframe::Result {
    let mut viewport = egui::ViewportBuilder::default()
        .with_inner_size([400.0, 476.0])
        .with_resizable(false)
        .with_maximize_button(false)
        .with_icon(icon());
    if cfg!(feature = "test-window") {
        viewport = viewport.with_position([-20000.0, -20000.0]).with_active(false);
    }
    let options = eframe::NativeOptions { viewport, ..Default::default() };
    eframe::run_native("StaySpicy", options, Box::new(|cc| Ok(Box::new(App::new(&cc.egui_ctx)))))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn versions_are_compared_as_numbers() {
        assert!(behind("2.46.7", "2.46.10"));
        assert!(!behind("2.46.7", "2.46.7"));
        assert!(!behind("2.47.0", "2.46.7"));
        assert!(!behind("2.46.7", ""));
    }

    #[test]
    fn times_read_naturally() {
        let back = |minutes: u64| ago(SystemTime::now() - Duration::from_secs(minutes * 60 + 5));
        assert_eq!(back(0), "just now");
        assert_eq!(back(1), "1 minute ago");
        assert_eq!(back(90), "90 minutes ago");
        assert_eq!(back(180), "3 hours ago");
        assert_eq!(back(4 * 24 * 60), "4 days ago");
        assert_eq!(ago(SystemTime::now() + Duration::from_secs(600)), "time unknown");
    }

    #[test]
    fn powershell_json_is_read() {
        let path = std::env::temp_dir().join(format!("stayspicy-json-{}.json", std::process::id()));
        std::fs::write(&path, "\u{feff}{\"Notifications\": false}").unwrap();
        let map = read_json(&path);
        std::fs::remove_file(&path).unwrap();
        assert_eq!(map.get("Notifications"), Some(&Value::Bool(false)));
        assert!(read_json(Path::new("missing.json")).is_empty());
    }
}
