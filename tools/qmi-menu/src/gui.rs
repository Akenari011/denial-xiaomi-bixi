//! Touch-friendly dark Wayland + glow GUI (eframe/egui) for bixi-qmi-menu.
//! All visible labels are pure English ASCII to avoid missing-glyph boxes on Denial OS.

use std::collections::BTreeSet;
use std::fs;
use std::sync::mpsc::{self, Receiver, Sender};
use std::thread;
use std::time::{Duration, Instant};

use eframe::egui::{self, Color32, CornerRadius, RichText, Stroke, Vec2};

use bixi_qmi_menu::bands::{
    bands_to_mask_words, COMMON_LTE_BANDS, COMMON_NR_BANDS, NrMode, RatPreset,
};
use bixi_qmi_menu::dms::BandCapabilities;
use bixi_qmi_menu::modem::{self, diag_default_path, format_snapshot, ModemSession, NetworkSnapshot};
use bixi_qmi_menu::nas::{self, SelectionPreferences, SelectionUpdate};
use bixi_qmi_menu::qmi::{format_raw_response, parse_num_u16, parse_num_u32, parse_tlv_spec};

const BG_DARK: Color32 = Color32::from_rgb(16, 18, 24);
const CARD_BG: Color32 = Color32::from_rgb(26, 30, 40);
const CARD_BORDER: Color32 = Color32::from_rgb(48, 56, 74);
const ACCENT: Color32 = Color32::from_rgb(46, 184, 172);
const ACCENT_ACTIVE: Color32 = Color32::from_rgb(28, 128, 122);
const WARN_COLOR: Color32 = Color32::from_rgb(235, 168, 52);
const ERR_COLOR: Color32 = Color32::from_rgb(225, 82, 82);
const OK_COLOR: Color32 = Color32::from_rgb(76, 199, 118);
const BTN_IDLE: Color32 = Color32::from_rgb(38, 44, 58);
const TEXT_DIM: Color32 = Color32::from_rgb(154, 164, 184);

#[derive(Clone, Copy, PartialEq, Eq)]
enum Tab {
    Live,
    Mode,
    Bands,
    Raw,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum BandTab {
    Lte,
    NrSa,
    NrNsa,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum AutoRefresh {
    Off,
    Sec2,
    Sec5,
}

impl AutoRefresh {
    fn next(self) -> Self {
        match self {
            AutoRefresh::Off => AutoRefresh::Sec2,
            AutoRefresh::Sec2 => AutoRefresh::Sec5,
            AutoRefresh::Sec5 => AutoRefresh::Off,
        }
    }

    fn label(self) -> &'static str {
        match self {
            AutoRefresh::Off => "Auto: Off",
            AutoRefresh::Sec2 => "Auto: 2s",
            AutoRefresh::Sec5 => "Auto: 5s",
        }
    }

    fn interval(self) -> Option<Duration> {
        match self {
            AutoRefresh::Off => None,
            AutoRefresh::Sec2 => Some(Duration::from_secs(2)),
            AutoRefresh::Sec5 => Some(Duration::from_secs(5)),
        }
    }
}

enum WorkerCmd {
    RefreshSnapshot,
    LoadCapsAndPrefs,
    ApplyUpdate {
        label: String,
        update: SelectionUpdate,
    },
    RestoreDefaults {
        permanent: bool,
    },
    SendRaw {
        service_id: u32,
        msg_id: u16,
        tlvs: Vec<(u8, Vec<u8>)>,
        timeout_ms: u64,
    },
}

enum WorkerEvent {
    Snapshot(Result<NetworkSnapshot, String>),
    CapsAndPrefs {
        caps: Result<BandCapabilities, String>,
        prefs: Result<SelectionPreferences, String>,
    },
    Applied {
        label: String,
        result: Result<(), String>,
    },
    Restored(Result<BandCapabilities, String>),
    RawResult(Result<String, String>),
}

fn spawn_worker(cmd_rx: Receiver<WorkerCmd>, ev_tx: Sender<WorkerEvent>) {
    thread::spawn(move || {
        let mut session: Option<ModemSession> = None;
        fn ensure_session(s: &mut Option<ModemSession>) -> Result<&ModemSession, String> {
            if s.is_none() {
                *s = Some(ModemSession::connect().map_err(|e| e.to_string())?);
            }
            Ok(s.as_ref().unwrap())
        }

        while let Ok(cmd) = cmd_rx.recv() {
            match cmd {
                WorkerCmd::RefreshSnapshot => {
                    let res = ensure_session(&mut session)
                        .and_then(|s| s.query_snapshot().map_err(|e| e.to_string()));
                    if res.is_err() {
                        session = None;
                    }
                    let _ = ev_tx.send(WorkerEvent::Snapshot(res));
                }
                WorkerCmd::LoadCapsAndPrefs => {
                    let (caps, prefs) = match ensure_session(&mut session) {
                        Ok(s) => (
                            s.query_band_caps().map_err(|e| e.to_string()),
                            s.query_prefs().map_err(|e| e.to_string()),
                        ),
                        Err(e) => {
                            session = None;
                            (Err(e.clone()), Err(e))
                        }
                    };
                    let _ = ev_tx.send(WorkerEvent::CapsAndPrefs { caps, prefs });
                }
                WorkerCmd::ApplyUpdate { label, update } => {
                    let result = ensure_session(&mut session)
                        .and_then(|s| s.apply_update(&update).map_err(|e| e.to_string()));
                    if result.is_err() {
                        session = None;
                    }
                    let _ = ev_tx.send(WorkerEvent::Applied { label, result });
                }
                WorkerCmd::RestoreDefaults { permanent } => {
                    let result = ensure_session(&mut session)
                        .and_then(|s| s.restore_defaults(permanent).map_err(|e| e.to_string()));
                    if result.is_err() {
                        session = None;
                    }
                    let _ = ev_tx.send(WorkerEvent::Restored(result));
                }
                WorkerCmd::SendRaw {
                    service_id,
                    msg_id,
                    tlvs,
                    timeout_ms,
                } => {
                    let res = modem::send_raw(
                        service_id,
                        msg_id,
                        tlvs,
                        Duration::from_millis(timeout_ms),
                    )
                    .map(|msg| format_raw_response(service_id, &msg))
                    .map_err(|e| e.to_string());
                    let _ = ev_tx.send(WorkerEvent::RawResult(res));
                }
            }
        }
    });
}

struct QmiApp {
    cmd_tx: Sender<WorkerCmd>,
    ev_rx: Receiver<WorkerEvent>,
    tab: Tab,
    band_tab: BandTab,
    busy: bool,
    connected: bool,
    status_msg: String,
    status_is_err: bool,
    auto_refresh: AutoRefresh,
    last_refresh: Instant,

    snapshot: Option<NetworkSnapshot>,
    caps: Option<BandCapabilities>,
    prefs: Option<SelectionPreferences>,

    // RAT & NR mode selections
    sel_rat: RatPreset,
    sel_nr: Option<NrMode>,
    sel_voice: u32,
    sel_domain: u32,
    sel_usage: u32,
    permanent: bool,

    // Band lock selections
    show_common_bands: bool,
    sel_lte_bands: BTreeSet<u16>,
    sel_nr_sa_bands: BTreeSet<u16>,
    sel_nr_nsa_bands: BTreeSet<u16>,
    confirm_empty_band_lock: bool,

    // Raw QMI state
    raw_svc: String,
    raw_msg: String,
    raw_tlvs: String,
    raw_timeout_ms: String,
    raw_output: String,
}

impl QmiApp {
    fn new(cc: &eframe::CreationContext<'_>) -> Self {
        configure_theme(&cc.egui_ctx);
        let (cmd_tx, cmd_rx) = mpsc::channel();
        let (ev_tx, ev_rx) = mpsc::channel();
        spawn_worker(cmd_rx, ev_tx);

        let mut app = Self {
            cmd_tx,
            ev_rx,
            tab: Tab::Live,
            band_tab: BandTab::Lte,
            busy: false,
            connected: false,
            status_msg: "Connecting to modem via QRTR...".to_owned(),
            status_is_err: false,
            auto_refresh: AutoRefresh::Off,
            last_refresh: Instant::now(),
            snapshot: None,
            caps: None,
            prefs: None,
            sel_rat: RatPreset::Auto,
            sel_nr: Some(NrMode::SaAndNsa),
            sel_voice: nas::VOICE_PS_PREFERRED,
            sel_domain: nas::SERVICE_DOMAIN_CS_PS,
            sel_usage: nas::USAGE_DATA_CENTRIC,
            permanent: false,
            show_common_bands: false,
            sel_lte_bands: BTreeSet::new(),
            sel_nr_sa_bands: BTreeSet::new(),
            sel_nr_nsa_bands: BTreeSet::new(),
            confirm_empty_band_lock: false,
            raw_svc: "0x03".to_owned(),
            raw_msg: "0x0024".to_owned(),
            raw_tlvs: String::new(),
            raw_timeout_ms: "5000".to_owned(),
            raw_output: "Tap Send Raw QMI to query the modem.\nTLV format: 0x17:00 0x21:02000000 or raw hex bytes.".to_owned(),
        };
        app.send_cmd(WorkerCmd::RefreshSnapshot);
        app
    }

    fn send_cmd(&mut self, cmd: WorkerCmd) {
        self.busy = true;
        self.last_refresh = Instant::now();
        let _ = self.cmd_tx.send(cmd);
    }

    fn set_ok(&mut self, msg: impl Into<String>) {
        self.status_msg = msg.into();
        self.status_is_err = false;
    }

    fn set_err(&mut self, msg: impl Into<String>) {
        self.status_msg = msg.into();
        self.status_is_err = true;
    }

    fn sync_selections_from_prefs(&mut self, p: &SelectionPreferences) {
        if let Some(m) = p.mode_pref {
            if let Some(preset) = RatPreset::from_mask(m) {
                self.sel_rat = preset;
            }
        }
        if let Some(v) = p.voice_domain {
            self.sel_voice = v;
        }
        if let Some(d) = p.service_domain {
            self.sel_domain = d;
        }
        if let Some(u) = p.usage_setting {
            self.sel_usage = u;
        }
        let lte = p.lte_bands();
        if !lte.is_empty() {
            self.sel_lte_bands = lte.into_iter().collect();
        }
        let sa = p.nr5g_sa_bands();
        if !sa.is_empty() {
            self.sel_nr_sa_bands = sa.into_iter().collect();
        }
        let nsa = p.nr5g_nsa_bands();
        if !nsa.is_empty() {
            self.sel_nr_nsa_bands = nsa.into_iter().collect();
        }
    }

    fn drain_events(&mut self) {
        while let Ok(ev) = self.ev_rx.try_recv() {
            self.busy = false;
            match ev {
                WorkerEvent::Snapshot(Ok(snap)) => {
                    self.connected = true;
                    if let Some(ref p) = snap.prefs {
                        let cloned = p.clone();
                        if self.prefs.is_none() {
                            self.sync_selections_from_prefs(&cloned);
                        }
                        self.prefs = Some(cloned);
                    }
                    self.snapshot = Some(snap);
                    self.set_ok("Live network updated");
                }
                WorkerEvent::Snapshot(Err(e)) => {
                    self.connected = false;
                    self.set_err(format!("Refresh failed: {e}"));
                }
                WorkerEvent::CapsAndPrefs { caps, prefs } => {
                    let mut parts = Vec::new();
                    let mut any_err = false;
                    match caps {
                        Ok(c) => {
                            self.connected = true;
                            parts.push(format!(
                                "HW caps: {} LTE, {} NR",
                                c.lte_bands.len(),
                                c.nr5g_bands.len()
                            ));
                            if self.sel_lte_bands.is_empty() {
                                self.sel_lte_bands = c.lte_bands.iter().copied().collect();
                            }
                            if self.sel_nr_sa_bands.is_empty() {
                                self.sel_nr_sa_bands = c.nr5g_bands.iter().copied().collect();
                            }
                            if self.sel_nr_nsa_bands.is_empty() {
                                self.sel_nr_nsa_bands = c.nr5g_bands.iter().copied().collect();
                            }
                            self.caps = Some(c);
                        }
                        Err(e) => {
                            any_err = true;
                            parts.push(format!("Caps err: {e}"));
                        }
                    }
                    match prefs {
                        Ok(p) => {
                            self.connected = true;
                            self.sync_selections_from_prefs(&p);
                            self.prefs = Some(p);
                            parts.push("prefs loaded".to_owned());
                        }
                        Err(e) => {
                            any_err = true;
                            parts.push(format!("Prefs err: {e}"));
                        }
                    }
                    if any_err {
                        self.set_err(parts.join(" | "));
                    } else {
                        self.set_ok(parts.join(" | "));
                    }
                }
                WorkerEvent::Applied { label, result } => match result {
                    Ok(()) => {
                        self.connected = true;
                        self.set_ok(format!("Applied: {label}"));
                        self.send_cmd(WorkerCmd::RefreshSnapshot);
                    }
                    Err(e) => self.set_err(format!("Apply failed ({label}): {e}")),
                },
                WorkerEvent::Restored(Ok(c)) => {
                    self.connected = true;
                    self.sel_rat = RatPreset::Auto;
                    self.sel_nr = Some(NrMode::SaAndNsa);
                    self.sel_voice = nas::VOICE_PS_PREFERRED;
                    self.sel_domain = nas::SERVICE_DOMAIN_CS_PS;
                    self.sel_usage = nas::USAGE_DATA_CENTRIC;
                    self.sel_lte_bands = c.lte_bands.iter().copied().collect();
                    self.sel_nr_sa_bands = c.nr5g_bands.iter().copied().collect();
                    self.sel_nr_nsa_bands = c.nr5g_bands.iter().copied().collect();
                    self.caps = Some(c);
                    self.set_ok("Restored hardware default bands & Auto RAT");
                    self.send_cmd(WorkerCmd::RefreshSnapshot);
                }
                WorkerEvent::Restored(Err(e)) => {
                    self.set_err(format!("Restore failed: {e}"));
                }
                WorkerEvent::RawResult(Ok(text)) => {
                    self.connected = true;
                    self.raw_output = text;
                    self.set_ok("Raw QMI response received");
                }
                WorkerEvent::RawResult(Err(e)) => {
                    self.raw_output = format!("ERROR: {e}\n");
                    self.set_err(format!("Raw QMI failed: {e}"));
                }
            }
        }
    }

    fn save_diag(&mut self) {
        let Some(ref snap) = self.snapshot else {
            self.set_err("No snapshot to save yet");
            return;
        };
        let path = diag_default_path();
        let content = format_snapshot(snap);
        match fs::write(&path, content) {
            Ok(()) => self.set_ok(format!("Saved diag to {}", path.display())),
            Err(e) => self.set_err(format!("Save failed: {e}")),
        }
    }

    fn ui_header(&mut self, ui: &mut egui::Ui) {
        ui.horizontal(|ui| {
            ui.label(
                RichText::new("BIXI QMI MENU")
                    .size(20.0)
                    .strong()
                    .color(Color32::WHITE),
            );
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let (pill_text, pill_color) = if self.busy {
                    ("BUSY", WARN_COLOR)
                } else if self.connected {
                    ("MODEM OK", OK_COLOR)
                } else {
                    ("OFFLINE", ERR_COLOR)
                };
                egui::Frame::new()
                    .fill(pill_color.linear_multiply(0.22))
                    .stroke(Stroke::new(1.0_f32, pill_color))
                    .corner_radius(CornerRadius::same(12))
                    .inner_margin(egui::Margin::symmetric(10, 4))
                    .show(ui, |ui| {
                        ui.label(RichText::new(pill_text).size(12.0).strong().color(pill_color));
                    });
            });
        });
        ui.add_space(6.0);
        ui.horizontal(|ui| {
            let w = (ui.available_width() - 18.0) / 4.0;
            for (tab, label) in [
                (Tab::Live, "Live"),
                (Tab::Mode, "RAT/NR"),
                (Tab::Bands, "Bands"),
                (Tab::Raw, "Raw QMI"),
            ] {
                let active = self.tab == tab;
                let btn = egui::Button::new(
                    RichText::new(label)
                        .size(15.0)
                        .strong()
                        .color(if active { Color32::WHITE } else { TEXT_DIM }),
                )
                .fill(if active { ACCENT_ACTIVE } else { BTN_IDLE })
                .stroke(Stroke::new(1.0_f32, if active { ACCENT } else { CARD_BORDER }))
                .corner_radius(CornerRadius::same(10))
                .min_size(Vec2::new(w, 44.0));
                if ui.add(btn).clicked() {
                    self.tab = tab;
                    if tab == Tab::Bands && self.caps.is_none() && !self.busy {
                        self.send_cmd(WorkerCmd::LoadCapsAndPrefs);
                    }
                }
            }
        });
    }

    fn ui_live(&mut self, ui: &mut egui::Ui) {
        ui.horizontal(|ui| {
            let w = (ui.available_width() - 12.0) / 3.0;
            if touch_button(ui, "Refresh", ACCENT_ACTIVE, w, 46.0) && !self.busy {
                self.send_cmd(WorkerCmd::RefreshSnapshot);
            }
            let auto_color = if self.auto_refresh == AutoRefresh::Off {
                BTN_IDLE
            } else {
                ACCENT_ACTIVE
            };
            if touch_button(ui, self.auto_refresh.label(), auto_color, w, 46.0) {
                self.auto_refresh = self.auto_refresh.next();
                self.last_refresh = Instant::now();
            }
            if touch_button(ui, "Save Diag", BTN_IDLE, w, 46.0) {
                self.save_diag();
            }
        });
        ui.add_space(10.0);

        let Some(snap) = self.snapshot.clone() else {
            card(ui, |ui| {
                ui.label(RichText::new("No live data yet.").size(16.0).color(TEXT_DIM));
                ui.label(
                    RichText::new("Ensure QRTR/modem is active and tap Refresh.")
                        .size(13.0)
                        .color(TEXT_DIM),
                );
            });
            return;
        };

        let (tech, nr_state) = snap.effective_tech();
        card(ui, |ui| {
            ui.horizontal(|ui| {
                ui.label(
                    RichText::new(tech.as_str())
                        .size(34.0)
                        .strong()
                        .color(if tech == nas::Technology::G5 { ACCENT } else { Color32::WHITE }),
                );
                ui.add_space(10.0);
                ui.vertical(|ui| {
                    let op = snap.serving.operator_name.as_deref().unwrap_or("No Operator");
                    ui.label(RichText::new(op).size(18.0).strong().color(Color32::WHITE));
                    let plmn = match (snap.serving.mcc, snap.serving.mnc) {
                        (Some(c), Some(n)) => format!("{c:03}-{n:02}"),
                        _ => "-".to_owned(),
                    };
                    ui.label(
                        RichText::new(format!("PLMN {plmn} | {}", nr_state.short_label()))
                            .size(13.0)
                            .color(ACCENT),
                    );
                });
            });
            ui.add_space(6.0);
            kv_row(ui, "Status", nas::registration_name(snap.serving.registration));
            kv_row(
                ui,
                "Attach",
                &format!(
                    "CS {} / PS {}",
                    nas::attach_name(snap.serving.cs_attach),
                    nas::attach_name(snap.serving.ps_attach)
                ),
            );
            kv_row(ui, "Radios", &nas::radio_names(&snap.serving.radios));
            kv_row(ui, "NR5G / DCNR", nr_state.detail());
            if let Some(m) = snap.operating_mode {
                kv_row(ui, "Modem Mode", &format!("{} ({m})", bixi_qmi_menu::dms::operating_mode_name(m)));
            }
            if let Some(ref si) = snap.system_info {
                kv_row(ui, "SIM Reject", nas::sim_reject_name(si.sim_reject_state));
            }
            kv_row(
                ui,
                "Roaming",
                match snap.serving.roaming {
                    Some(true) => "Yes",
                    Some(false) => "Home",
                    None => "Unknown",
                },
            );
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, "ACTIVE RF BANDS");
            if snap.rf_bands.is_empty() {
                ui.label(RichText::new("No active RF band reported").color(TEXT_DIM));
            } else {
                for b in &snap.rf_bands {
                    kv_row(
                        ui,
                        &b.band_name,
                        &format!("CH {}  |  BW {}", b.channel, b.bandwidth_name()),
                    );
                }
            }
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, "SIGNAL METRICS");
            if let Some(ref sig) = snap.signal {
                if let Some(pct) = sig.percent() {
                    let bar_color = if pct >= 60 {
                        OK_COLOR
                    } else if pct >= 30 {
                        WARN_COLOR
                    } else {
                        ERR_COLOR
                    };
                    ui.add(
                        egui::ProgressBar::new(pct as f32 / 100.0)
                            .text(format!("Strength {pct}%"))
                            .fill(bar_color),
                    );
                    ui.add_space(4.0);
                }
                if sig.nr_rsrp_dbm.is_some() || sig.nr_rsrq_db.is_some() || sig.nr_snr_db.is_some() {
                    kv_row(
                        ui,
                        "NR5G RSRP",
                        &sig.nr_rsrp_dbm.map_or("-".into(), |v| format!("{v} dBm")),
                    );
                    kv_row(
                        ui,
                        "NR5G RSRQ",
                        &sig.nr_rsrq_db.map_or("-".into(), |v| format!("{v} dB")),
                    );
                    kv_row(
                        ui,
                        "NR5G SNR",
                        &sig.nr_snr_db.map_or("-".into(), |v| format!("{v:.1} dB")),
                    );
                }
                if sig.lte_rsrp_dbm.is_some() || sig.lte_rsrq_db.is_some() || sig.lte_snr_db.is_some() {
                    kv_row(
                        ui,
                        "LTE RSRP",
                        &sig.lte_rsrp_dbm.map_or("-".into(), |v| format!("{v} dBm")),
                    );
                    kv_row(
                        ui,
                        "LTE RSRQ",
                        &sig.lte_rsrq_db.map_or("-".into(), |v| format!("{v} dB")),
                    );
                    kv_row(
                        ui,
                        "LTE SNR",
                        &sig.lte_snr_db.map_or("-".into(), |v| format!("{v:.1} dB")),
                    );
                    kv_row(
                        ui,
                        "LTE RSSI",
                        &sig.lte_rssi_dbm.map_or("-".into(), |v| format!("{v} dBm")),
                    );
                }
                if let Some(r) = sig.wcdma_rscp_dbm {
                    kv_row(ui, "WCDMA RSCP", &format!("{r} dBm"));
                }
                if let Some(g) = sig.gsm_rssi_dbm {
                    kv_row(ui, "GSM RSSI", &format!("{g} dBm"));
                }
            } else {
                ui.label(RichText::new("Signal info unavailable").color(TEXT_DIM));
            }
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, "CELL LOCATION");
            if let Some(ref cl) = snap.cell_location {
                if let Some(ref nr) = cl.nr5g {
                    kv_row(ui, "NR Cell ID", &format!("{:#x}  PCI {}", nr.global_cell_id, nr.pci));
                    kv_row(
                        ui,
                        "NR TAC / ARFCN",
                        &format!("{}  /  {}", nr.tac, nr.arfcn.map_or("-".into(), |a| a.to_string())),
                    );
                } else if let Some(a) = cl.nr5g_arfcn {
                    kv_row(ui, "NR ARFCN", &a.to_string());
                }
                if let Some(ref l) = cl.lte {
                    kv_row(ui, "LTE Cell ID", &format!("{:#x}  PCI {}", l.global_cell_id, l.pci));
                    kv_row(ui, "LTE TAC / EARFCN", &format!("{}  /  {}", l.tac, l.earfcn));
                    kv_row(ui, "LTE Neighbors", &l.neighbors.len().to_string());
                }
                if let Some(ta) = cl.lte_timing_advance {
                    kv_row(ui, "LTE TA", &ta.to_string());
                }
                if let Some(ref u) = cl.umts {
                    kv_row(ui, "UMTS CID / PSC", &format!("{} / {}", u.cell_id, u.psc));
                }
                if let Some(ref g) = cl.geran {
                    kv_row(ui, "GERAN CID / LAC", &format!("{} / {}", g.cell_id, g.lac));
                }
            } else {
                ui.label(RichText::new("Cell location unavailable").color(TEXT_DIM));
            }
        });
    }

    fn ui_duration_toggle(&mut self, ui: &mut egui::Ui) {
        card(ui, |ui| {
            ui.horizontal(|ui| {
                let w = (ui.available_width() - 6.0) / 2.0;
                if choice_button(ui, "Power-Cycle (Safe)", !self.permanent, w, 42.0) {
                    self.permanent = false;
                }
                if choice_button(ui, "Permanent (NV)", self.permanent, w, 42.0) {
                    self.permanent = true;
                }
            });
            if self.permanent {
                ui.add_space(4.0);
                ui.label(
                    RichText::new("WARNING: Permanent mode persists across modem restarts.")
                        .size(12.0)
                        .color(WARN_COLOR),
                );
            } else {
                ui.label(
                    RichText::new("Default safe mode (TLV 0x17=0x00): reverts on modem restart.")
                        .size(12.0)
                        .color(TEXT_DIM),
                );
            }
        });
    }

    fn ui_mode(&mut self, ui: &mut egui::Ui) {
        card(ui, |ui| {
            section_title(ui, "RAT PREFERENCE");
            let w = (ui.available_width() - 6.0) / 2.0;
            ui.horizontal(|ui| {
                if choice_button(ui, RatPreset::Auto.label(), self.sel_rat == RatPreset::Auto, w, 48.0) {
                    self.sel_rat = RatPreset::Auto;
                }
                if choice_button(ui, RatPreset::NrOnly.label(), self.sel_rat == RatPreset::NrOnly, w, 48.0) {
                    self.sel_rat = RatPreset::NrOnly;
                }
            });
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                if choice_button(ui, RatPreset::NrLte.label(), self.sel_rat == RatPreset::NrLte, w, 48.0) {
                    self.sel_rat = RatPreset::NrLte;
                }
                if choice_button(ui, RatPreset::LteOnly.label(), self.sel_rat == RatPreset::LteOnly, w, 48.0) {
                    self.sel_rat = RatPreset::LteOnly;
                }
            });
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, "NR5G MODE (SA / NSA)");
            let w = (ui.available_width() - 18.0) / 4.0;
            ui.horizontal(|ui| {
                if choice_button(ui, "SA+NSA", self.sel_nr == Some(NrMode::SaAndNsa), w, 44.0) {
                    self.sel_nr = Some(NrMode::SaAndNsa);
                }
                if choice_button(ui, "SA Only", self.sel_nr == Some(NrMode::SaOnly), w, 44.0) {
                    self.sel_nr = Some(NrMode::SaOnly);
                }
                if choice_button(ui, "NSA Only", self.sel_nr == Some(NrMode::NsaOnly), w, 44.0) {
                    self.sel_nr = Some(NrMode::NsaOnly);
                }
                if choice_button(ui, "Unchanged", self.sel_nr.is_none(), w, 44.0) {
                    self.sel_nr = None;
                }
            });
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, "VOICE DOMAIN");
            let w = (ui.available_width() - 18.0) / 4.0;
            ui.horizontal(|ui| {
                for (val, label) in [
                    (nas::VOICE_PS_PREFERRED, "PS Pref"),
                    (nas::VOICE_PS_ONLY, "PS Only"),
                    (nas::VOICE_CS_PREFERRED, "CS Pref"),
                    (nas::VOICE_CS_ONLY, "CS Only"),
                ] {
                    if choice_button(ui, label, self.sel_voice == val, w, 44.0) {
                        self.sel_voice = val;
                    }
                }
            });
            ui.add_space(6.0);
            section_title(ui, "SERVICE DOMAIN");
            let w3 = (ui.available_width() - 12.0) / 3.0;
            ui.horizontal(|ui| {
                for (val, label) in [
                    (nas::SERVICE_DOMAIN_CS_PS, "CS + PS"),
                    (nas::SERVICE_DOMAIN_PS_ONLY, "PS Only"),
                    (nas::SERVICE_DOMAIN_CS_ONLY, "CS Only"),
                ] {
                    if choice_button(ui, label, self.sel_domain == val, w3, 44.0) {
                        self.sel_domain = val;
                    }
                }
            });
            ui.add_space(6.0);
            section_title(ui, "USAGE SETTING");
            let w2 = (ui.available_width() - 6.0) / 2.0;
            ui.horizontal(|ui| {
                if choice_button(ui, "Data Centric", self.sel_usage == nas::USAGE_DATA_CENTRIC, w2, 44.0) {
                    self.sel_usage = nas::USAGE_DATA_CENTRIC;
                }
                if choice_button(ui, "Voice Centric", self.sel_usage == nas::USAGE_VOICE_CENTRIC, w2, 44.0) {
                    self.sel_usage = nas::USAGE_VOICE_CENTRIC;
                }
            });
        });

        ui.add_space(8.0);
        self.ui_duration_toggle(ui);
        ui.add_space(8.0);

        let full_w = ui.available_width();
        if touch_button(ui, "APPLY RAT / NR / DOMAIN SETTINGS", ACCENT_ACTIVE, full_w, 52.0) && !self.busy {
            let mut update = SelectionUpdate {
                mode_pref: Some(self.sel_rat.mode_mask()),
                voice_domain: Some(self.sel_voice),
                service_domain: Some(self.sel_domain),
                usage_setting: Some(self.sel_usage),
                permanent: self.permanent,
                ..SelectionUpdate::default()
            };
            if let Some(nr) = self.sel_nr {
                let sa_base: Vec<u16> = self
                    .caps
                    .as_ref()
                    .map(|c| c.nr5g_bands.clone())
                    .filter(|v| !v.is_empty())
                    .unwrap_or_else(|| self.sel_nr_sa_bands.iter().copied().collect());
                let nsa_base: Vec<u16> = self
                    .caps
                    .as_ref()
                    .map(|c| c.nr5g_bands.clone())
                    .filter(|v| !v.is_empty())
                    .unwrap_or_else(|| self.sel_nr_nsa_bands.iter().copied().collect());
                match nr {
                    NrMode::SaAndNsa => {
                        if !sa_base.is_empty() {
                            update.nr5g_sa_band_pref = Some(bands_to_mask_words::<8>(&sa_base));
                        }
                        if !nsa_base.is_empty() {
                            update.nr5g_nsa_band_pref = Some(bands_to_mask_words::<8>(&nsa_base));
                        }
                    }
                    NrMode::SaOnly => {
                        if !sa_base.is_empty() {
                            update.nr5g_sa_band_pref = Some(bands_to_mask_words::<8>(&sa_base));
                        }
                        update.nr5g_nsa_band_pref = Some([0; 8]);
                    }
                    NrMode::NsaOnly => {
                        update.nr5g_sa_band_pref = Some([0; 8]);
                        if !nsa_base.is_empty() {
                            update.nr5g_nsa_band_pref = Some(bands_to_mask_words::<8>(&nsa_base));
                        }
                    }
                }
            }
            self.send_cmd(WorkerCmd::ApplyUpdate {
                label: self.sel_rat.label().to_owned(),
                update,
            });
        }

        if let Some(ref p) = self.prefs {
            ui.add_space(8.0);
            card(ui, |ui| {
                section_title(ui, "CURRENT MODEM PREFERENCES");
                kv_row(ui, "Mode Pref", &p.mode_description());
                kv_row(ui, "NR Mode", p.nr_mode_description());
                kv_row(ui, "Voice Domain", nas::voice_domain_name(p.voice_domain));
                kv_row(ui, "Service Domain", nas::service_domain_name(p.service_domain));
                kv_row(ui, "Usage Setting", nas::usage_name(p.usage_setting));
            });
        }
    }

    fn ui_bands(&mut self, ui: &mut egui::Ui) {
        ui.horizontal(|ui| {
            let w = (ui.available_width() - 6.0) / 2.0;
            if touch_button(ui, "Read HW Caps", ACCENT_ACTIVE, w, 46.0) && !self.busy {
                self.send_cmd(WorkerCmd::LoadCapsAndPrefs);
            }
            if touch_button(ui, "Restore HW Defaults", Color32::from_rgb(108, 72, 32), w, 46.0) && !self.busy {
                self.confirm_empty_band_lock = false;
                self.send_cmd(WorkerCmd::RestoreDefaults {
                    permanent: self.permanent,
                });
            }
        });
        ui.add_space(8.0);

        ui.horizontal(|ui| {
            let w = (ui.available_width() - 12.0) / 3.0;
            if choice_button(ui, &format!("LTE ({})", self.sel_lte_bands.len()), self.band_tab == BandTab::Lte, w, 44.0) {
                self.band_tab = BandTab::Lte;
            }
            if choice_button(ui, &format!("NR-SA ({})", self.sel_nr_sa_bands.len()), self.band_tab == BandTab::NrSa, w, 44.0) {
                self.band_tab = BandTab::NrSa;
            }
            if choice_button(ui, &format!("NR-NSA ({})", self.sel_nr_nsa_bands.len()), self.band_tab == BandTab::NrNsa, w, 44.0) {
                self.band_tab = BandTab::NrNsa;
            }
        });
        ui.add_space(6.0);

        let available: Vec<u16> = match self.band_tab {
            BandTab::Lte => match &self.caps {
                Some(c) if !c.lte_bands.is_empty() && !self.show_common_bands => c.lte_bands.clone(),
                _ => COMMON_LTE_BANDS.to_vec(),
            },
            BandTab::NrSa | BandTab::NrNsa => match &self.caps {
                Some(c) if !c.nr5g_bands.is_empty() && !self.show_common_bands => c.nr5g_bands.clone(),
                _ => COMMON_NR_BANDS.to_vec(),
            },
        };

        let prefix = match self.band_tab {
            BandTab::Lte => "B",
            BandTab::NrSa | BandTab::NrNsa => "n",
        };

        card(ui, |ui| {
            ui.horizontal(|ui| {
                if ui.button("Select All").clicked() {
                    let set = self.active_band_set_mut();
                    for &b in &available {
                        set.insert(b);
                    }
                    self.confirm_empty_band_lock = false;
                }
                if ui.button("Clear").clicked() {
                    self.active_band_set_mut().clear();
                }
                ui.checkbox(&mut self.show_common_bands, "Show Common List");
            });
            ui.add_space(6.0);
            let cols = ((ui.available_width() / 76.0).floor() as usize).max(3);
            let cell_w = (ui.available_width() - (cols as f32 - 1.0) * 6.0) / cols as f32;
            for chunk in available.chunks(cols) {
                ui.horizontal(|ui| {
                    for &b in chunk {
                        let on = self.active_band_set().contains(&b);
                        let label = format!("{prefix}{b}");
                        if choice_button(ui, &label, on, cell_w, 44.0) {
                            let set = self.active_band_set_mut();
                            if on {
                                set.remove(&b);
                            } else {
                                set.insert(b);
                            }
                            self.confirm_empty_band_lock = false;
                        }
                    }
                });
                ui.add_space(4.0);
            }
        });

        ui.add_space(8.0);
        self.ui_duration_toggle(ui);
        ui.add_space(8.0);

        let all_empty = self.sel_lte_bands.is_empty()
            && self.sel_nr_sa_bands.is_empty()
            && self.sel_nr_nsa_bands.is_empty();
        if all_empty && self.confirm_empty_band_lock {
            ui.label(
                RichText::new("All LTE/NR bands are empty! Tap Apply again to confirm.")
                    .color(ERR_COLOR),
            );
        }

        let full_w = ui.available_width();
        if touch_button(ui, "APPLY BAND LOCK", ACCENT_ACTIVE, full_w, 52.0) && !self.busy {
            if all_empty && !self.confirm_empty_band_lock {
                self.confirm_empty_band_lock = true;
                return;
            }
            self.confirm_empty_band_lock = false;
            let lte: Vec<u16> = self.sel_lte_bands.iter().copied().collect();
            let sa: Vec<u16> = self.sel_nr_sa_bands.iter().copied().collect();
            let nsa: Vec<u16> = self.sel_nr_nsa_bands.iter().copied().collect();
            let update = SelectionUpdate {
                ext_lte_band_pref: Some(bands_to_mask_words::<4>(&lte)),
                nr5g_sa_band_pref: Some(bands_to_mask_words::<8>(&sa)),
                nr5g_nsa_band_pref: Some(bands_to_mask_words::<8>(&nsa)),
                permanent: self.permanent,
                ..SelectionUpdate::default()
            };
            self.send_cmd(WorkerCmd::ApplyUpdate {
                label: format!("Band lock ({} LTE, {} SA, {} NSA)", lte.len(), sa.len(), nsa.len()),
                update,
            });
        }
    }

    fn active_band_set(&self) -> &BTreeSet<u16> {
        match self.band_tab {
            BandTab::Lte => &self.sel_lte_bands,
            BandTab::NrSa => &self.sel_nr_sa_bands,
            BandTab::NrNsa => &self.sel_nr_nsa_bands,
        }
    }

    fn active_band_set_mut(&mut self) -> &mut BTreeSet<u16> {
        match self.band_tab {
            BandTab::Lte => &mut self.sel_lte_bands,
            BandTab::NrSa => &mut self.sel_nr_sa_bands,
            BandTab::NrNsa => &mut self.sel_nr_nsa_bands,
        }
    }

    fn ui_raw(&mut self, ui: &mut egui::Ui) {
        card(ui, |ui| {
            section_title(ui, "QUICK PRESETS");
            ui.horizontal_wrapped(|ui| {
                for (label, svc, msg, tlvs) in [
                    ("Serving", "0x03", "0x0024", ""),
                    ("SysInfo", "0x03", "0x004d", ""),
                    ("RFBand", "0x03", "0x0031", ""),
                    ("Signal", "0x03", "0x004f", ""),
                    ("CellLoc", "0x03", "0x0043", ""),
                    ("GetSSP", "0x03", "0x0034", ""),
                    ("DMS Caps", "0x02", "0x0045", ""),
                    ("DMS Mode", "0x02", "0x002d", ""),
                ] {
                    if ui.add(egui::Button::new(label).min_size(Vec2::new(76.0, 36.0))).clicked() {
                        self.raw_svc = svc.to_owned();
                        self.raw_msg = msg.to_owned();
                        self.raw_tlvs = tlvs.to_owned();
                    }
                }
            });
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            ui.horizontal(|ui| {
                ui.label("Service:");
                ui.add(egui::TextEdit::singleline(&mut self.raw_svc).desired_width(70.0));
                ui.label("Msg ID:");
                ui.add(egui::TextEdit::singleline(&mut self.raw_msg).desired_width(86.0));
                ui.label("Timeout ms:");
                ui.add(egui::TextEdit::singleline(&mut self.raw_timeout_ms).desired_width(70.0));
            });
            ui.add_space(6.0);
            ui.label(RichText::new("TLVs (tag:hex pairs or raw wire hex):").size(12.0).color(TEXT_DIM));
            ui.add(
                egui::TextEdit::multiline(&mut self.raw_tlvs)
                    .desired_rows(2)
                    .desired_width(f32::INFINITY)
                    .font(egui::TextStyle::Monospace),
            );
            ui.add_space(6.0);
            let w = ui.available_width();
            if touch_button(ui, "SEND RAW QMI", ACCENT_ACTIVE, w, 48.0) && !self.busy {
                let parsed = (|| -> Result<(u32, u16, Vec<(u8, Vec<u8>)>, u64), String> {
                    let svc = parse_num_u32(&self.raw_svc).map_err(|e| e.to_string())?;
                    let msg = parse_num_u16(&self.raw_msg).map_err(|e| e.to_string())?;
                    let tlvs = parse_tlv_spec(&self.raw_tlvs).map_err(|e| e.to_string())?;
                    let tmo = self
                        .raw_timeout_ms
                        .trim()
                        .parse::<u64>()
                        .map_err(|_| "invalid timeout_ms".to_owned())?;
                    Ok((svc, msg, tlvs, tmo))
                })();
                match parsed {
                    Ok((service_id, msg_id, tlvs, timeout_ms)) => {
                        self.send_cmd(WorkerCmd::SendRaw {
                            service_id,
                            msg_id,
                            tlvs,
                            timeout_ms,
                        });
                    }
                    Err(e) => self.set_err(format!("Input error: {e}")),
                }
            }
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, "DECODED RESPONSE");
            egui::ScrollArea::horizontal().show(ui, |ui| {
                ui.add(
                    egui::TextEdit::multiline(&mut self.raw_output)
                        .desired_rows(12)
                        .desired_width(f32::INFINITY)
                        .font(egui::TextStyle::Monospace),
                );
            });
        });
    }
}

impl eframe::App for QmiApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        self.drain_events();

        if self.busy {
            ctx.request_repaint_after(Duration::from_millis(80));
        } else if let Some(interval) = self.auto_refresh.interval() {
            if self.tab == Tab::Live && self.last_refresh.elapsed() >= interval {
                self.send_cmd(WorkerCmd::RefreshSnapshot);
            } else {
                ctx.request_repaint_after(Duration::from_millis(250));
            }
        }

        egui::TopBottomPanel::top("header")
            .frame(
                egui::Frame::new()
                    .fill(BG_DARK)
                    .inner_margin(egui::Margin::symmetric(12, 10)),
            )
            .show(ctx, |ui| {
                self.ui_header(ui);
            });

        egui::TopBottomPanel::bottom("status")
            .frame(
                egui::Frame::new()
                    .fill(CARD_BG)
                    .stroke(Stroke::new(1.0_f32, CARD_BORDER))
                    .inner_margin(egui::Margin::symmetric(12, 8)),
            )
            .show(ctx, |ui| {
                let color = if self.status_is_err { ERR_COLOR } else { TEXT_DIM };
                ui.label(RichText::new(&self.status_msg).size(12.0).color(color));
            });

        egui::CentralPanel::default()
            .frame(
                egui::Frame::new()
                    .fill(BG_DARK)
                    .inner_margin(egui::Margin::symmetric(12, 8)),
            )
            .show(ctx, |ui| {
                egui::ScrollArea::vertical().show(ui, |ui| {
                    match self.tab {
                        Tab::Live => self.ui_live(ui),
                        Tab::Mode => self.ui_mode(ui),
                        Tab::Bands => self.ui_bands(ui),
                        Tab::Raw => self.ui_raw(ui),
                    }
                    ui.add_space(16.0);
                });
            });
    }
}

fn configure_theme(ctx: &egui::Context) {
    let mut visuals = egui::Visuals::dark();
    visuals.panel_fill = BG_DARK;
    visuals.window_fill = BG_DARK;
    visuals.widgets.inactive.bg_fill = BTN_IDLE;
    visuals.widgets.hovered.bg_fill = Color32::from_rgb(52, 62, 82);
    visuals.widgets.active.bg_fill = ACCENT_ACTIVE;
    ctx.set_visuals(visuals);

    let mut style = (*ctx.style()).clone();
    style.spacing.item_spacing = Vec2::new(6.0, 6.0);
    ctx.set_style(style);
}

fn card(ui: &mut egui::Ui, add_contents: impl FnOnce(&mut egui::Ui)) {
    egui::Frame::new()
        .fill(CARD_BG)
        .stroke(Stroke::new(1.0_f32, CARD_BORDER))
        .corner_radius(CornerRadius::same(12))
        .inner_margin(egui::Margin::same(12))
        .show(ui, add_contents);
}

fn section_title(ui: &mut egui::Ui, text: &str) {
    ui.label(RichText::new(text).size(12.0).strong().color(ACCENT));
    ui.add_space(4.0);
}

fn kv_row(ui: &mut egui::Ui, key: &str, val: &str) {
    ui.horizontal(|ui| {
        ui.label(RichText::new(format!("{key}:")).size(13.0).color(TEXT_DIM));
        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
            ui.label(RichText::new(val).size(13.0).color(Color32::WHITE));
        });
    });
}

fn touch_button(ui: &mut egui::Ui, label: &str, fill: Color32, w: f32, h: f32) -> bool {
    ui.add(
        egui::Button::new(RichText::new(label).size(14.0).strong().color(Color32::WHITE))
            .fill(fill)
            .stroke(Stroke::new(1.0_f32, CARD_BORDER))
            .corner_radius(CornerRadius::same(10))
            .min_size(Vec2::new(w, h)),
    )
    .clicked()
}

fn choice_button(ui: &mut egui::Ui, label: &str, selected: bool, w: f32, h: f32) -> bool {
    let fill = if selected { ACCENT_ACTIVE } else { BTN_IDLE };
    let stroke = Stroke::new(if selected { 2.0_f32 } else { 1.0_f32 }, if selected { ACCENT } else { CARD_BORDER });
    ui.add(
        egui::Button::new(
            RichText::new(label)
                .size(13.5)
                .strong()
                .color(if selected { Color32::WHITE } else { TEXT_DIM }),
        )
        .fill(fill)
        .stroke(stroke)
        .corner_radius(CornerRadius::same(10))
        .min_size(Vec2::new(w, h)),
    )
    .clicked()
}

pub fn run() -> Result<(), eframe::Error> {
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_title("Bixi QMI Menu")
            .with_app_id("bixi-qmi-menu")
            .with_inner_size([460.0, 820.0])
            .with_min_inner_size([320.0, 480.0]),
        ..Default::default()
    };
    eframe::run_native(
        "Bixi QMI Menu",
        options,
        Box::new(|cc| Ok(Box::new(QmiApp::new(cc)))),
    )
}
