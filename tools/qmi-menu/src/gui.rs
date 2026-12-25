//! Touch-friendly dark Wayland + glow GUI (eframe/egui) for bixi-qmi-menu.
//! Automatically detects a system CJK font for Chinese UI (default when found),
//! with an EN/中文 toggle in the header and automatic English fallback to prevent tofu boxes.

use std::borrow::Cow;
use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use eframe::egui::{self, Color32, CornerRadius, RichText, Stroke, Vec2};

use bixi_qmi_menu::bands::{
    bands_to_mask_words, dl_bandwidth_name, COMMON_LTE_BANDS, COMMON_NR_BANDS, NrMode, RatPreset,
};
use bixi_qmi_menu::diag::DiagMonitor;
use bixi_qmi_menu::dms::BandCapabilities;
use bixi_qmi_menu::modem::{self, diag_default_path, format_snapshot, ModemSession, NetworkSnapshot};
use bixi_qmi_menu::nas::{self, Nr5gState, SelectionPreferences, SelectionUpdate};
use bixi_qmi_menu::qmi::{format_raw_response, parse_num_u16, parse_num_u32, parse_tlv_spec};
use bixi_qmi_menu::wds;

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

const CJK_FONT_CANDIDATES: &[&str] = &[
    "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/noto-cjk/NotoSansCJKsc-Regular.otf",
    "/usr/share/fonts/noto/NotoSansSC-Regular.otf",
    "/usr/share/fonts/noto/NotoSansCJKsc-Regular.otf",
    "/usr/share/fonts/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/adobe-source-han-sans/SourceHanSansSC-Regular.otf",
    "/usr/share/fonts/adobe-source-han-sans/SourceHanSansCN-Regular.otf",
    "/usr/share/fonts/wenquanyi/wqy-zenhei/wqy-zenhei.ttc",
    "/usr/share/fonts/wenquanyi/wqy-microhei/wqy-microhei.ttc",
    "/usr/share/fonts/TTF/NotoSansSC-Regular.otf",
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/opentype/noto/NotoSansCJK-SC-Regular.otf",
    "/usr/share/fonts/truetype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc",
    "/usr/share/fonts/truetype/wqy/wqy-microhei.ttc",
];

const CJK_FONT_DIRS: &[&str] = &[
    "/usr/share/fonts/noto-cjk",
    "/usr/share/fonts/wenquanyi",
];

#[derive(Clone, Copy, PartialEq, Eq)]
enum Lang {
    Zh,
    En,
}

#[inline]
fn tr<'a>(lang: Lang, zh: &'a str, en: &'a str) -> &'a str {
    match lang {
        Lang::Zh => zh,
        Lang::En => en,
    }
}

fn is_supported_font_path(path: &Path) -> bool {
    matches!(
        path.extension()
            .and_then(|e| e.to_str())
            .map(|s| s.to_ascii_lowercase())
            .as_deref(),
        Some("ttf" | "otf" | "ttc" | "otc")
    )
}

/// Parse `fc-match -f '%{file}\n%{index}\n%{lang}' ':lang=zh'` output.
/// Only accepts fonts whose reported `lang` list contains `zh` so Latin-only
/// fontconfig fallbacks do not falsely enable Chinese mode.
fn parse_fc_match_output(out: &str) -> Option<(PathBuf, u32)> {
    let mut lines = out.lines();
    let file = lines.next()?.trim();
    let index_str = lines.next().unwrap_or("0").trim();
    let lang_str = lines.next().unwrap_or("").trim().to_ascii_lowercase();
    if file.is_empty() {
        return None;
    }
    let has_zh = lang_str
        .split(|c: char| !c.is_ascii_alphanumeric() && c != '-')
        .any(|tok| tok == "zh" || tok.starts_with("zh-"));
    if !has_zh {
        return None;
    }
    let path = PathBuf::from(file);
    if !is_supported_font_path(&path) {
        return None;
    }
    let index = index_str.parse::<u32>().unwrap_or(0);
    Some((path, index))
}

fn find_font_via_fc_match() -> Option<(PathBuf, u32)> {
    for pattern in [":lang=zh-cn", ":lang=zh"] {
        let output = Command::new("fc-match")
            .args(["-f", "%{file}\n%{index}\n%{lang}", pattern])
            .output()
            .ok()?;
        if !output.status.success() {
            continue;
        }
        let text = String::from_utf8_lossy(&output.stdout);
        if let Some((path, index)) = parse_fc_match_output(&text) {
            if path.is_file() {
                return Some((path, index));
            }
        }
    }
    None
}

fn find_font_in_dir(dir: &Path, depth: u8) -> Option<PathBuf> {
    let entries = fs::read_dir(dir).ok()?;
    let mut paths: Vec<PathBuf> = entries.filter_map(|e| e.ok().map(|e| e.path())).collect();
    paths.sort();
    for p in paths {
        if p.is_file() && is_supported_font_path(&p) {
            return Some(p);
        } else if p.is_dir() && depth > 0 {
            if let Some(found) = find_font_in_dir(&p, depth - 1) {
                return Some(found);
            }
        }
    }
    None
}

fn detect_cjk_font() -> Option<(PathBuf, u32)> {
    // Prefer fc-match first because it yields the exact SC face index for .ttc collections.
    if let Some(found) = find_font_via_fc_match() {
        return Some(found);
    }
    for cand in CJK_FONT_CANDIDATES {
        let p = PathBuf::from(cand);
        if p.is_file() && is_supported_font_path(&p) {
            return Some((p, 0));
        }
    }
    for dir in CJK_FONT_DIRS {
        if let Some(p) = find_font_in_dir(Path::new(dir), 2) {
            return Some((p, 0));
        }
    }
    None
}

/// Load a detected system CJK font and append it to egui Proportional/Monospace families.
/// Returns `Some(path)` on success, `None` when no usable CJK font exists.
fn install_cjk_font(ctx: &egui::Context) -> Option<String> {
    let (path, index) = detect_cjk_font()?;
    let bytes = fs::read(&path).ok()?;
    if bytes.is_empty() {
        return None;
    }
    let mut fonts = egui::FontDefinitions::default();
    let font_data = egui::FontData {
        font: Cow::Owned(bytes),
        index,
        tweak: Default::default(),
    };
    fonts.font_data.insert("cjk".to_owned(), Arc::new(font_data));
    if let Some(fam) = fonts.families.get_mut(&egui::FontFamily::Proportional) {
        fam.push("cjk".to_owned());
    }
    if let Some(fam) = fonts.families.get_mut(&egui::FontFamily::Monospace) {
        fam.push("cjk".to_owned());
    }
    ctx.set_fonts(fonts);
    Some(path.display().to_string())
}

fn tr_registration(lang: Lang, reg: u8) -> &'static str {
    match lang {
        Lang::Zh => match reg {
            0 => "未注册",
            1 => "已注册",
            2 => "搜索中",
            3 => "注册被拒",
            4 => "未知",
            _ => "其他",
        },
        Lang::En => nas::registration_name(reg),
    }
}

fn tr_attach(lang: Lang, state: u8) -> &'static str {
    match lang {
        Lang::Zh => match state {
            1 => "已附着",
            2 => "未附着",
            _ => "未知",
        },
        Lang::En => nas::attach_name(state),
    }
}

fn tr_nr_short(lang: Lang, st: Nr5gState) -> &'static str {
    match lang {
        Lang::Zh => match st {
            Nr5gState::Serving => "NR5G 服务中",
            Nr5gState::NsaOfferedUnrestricted => "NSA 可用",
            Nr5gState::NsaOfferedDcnrUnknown => "NSA (DCNR 未知)",
            Nr5gState::NsaOfferedDcnrRestricted => "DCNR 受限",
            Nr5gState::NotOffered => "无 NR5G",
            Nr5gState::Unknown => "状态未知",
        },
        Lang::En => st.short_label(),
    }
}

fn tr_nr_detail(lang: Lang, st: Nr5gState) -> &'static str {
    match lang {
        Lang::Zh => match st {
            Nr5gState::Serving => "NR5G 活跃中 (SA 或 EN-DC)",
            Nr5gState::NsaOfferedUnrestricted => "提供 NR5G NSA，DCNR 未受限",
            Nr5gState::NsaOfferedDcnrUnknown => "提供 NR5G NSA，DCNR 未知",
            Nr5gState::NsaOfferedDcnrRestricted => "提供 NR5G NSA，但 DCNR 受限",
            Nr5gState::NotOffered => "未提供 NR5G (TLV 0x4e=0)",
            Nr5gState::Unknown => "NR5G 状态未知 (TLV 0x4e 缺失)",
        },
        Lang::En => st.detail(),
    }
}

fn tr_modem_mode(lang: Lang, mode: u8) -> &'static str {
    match lang {
        Lang::Zh => match mode {
            0 => "在线",
            1 => "飞行/低功耗",
            2 => "工程测试",
            3 => "离线",
            4 => "重启中",
            5 => "关机中",
            6 => "持久低功耗",
            7 => "仅模式低功耗",
            _ => "未知",
        },
        Lang::En => bixi_qmi_menu::dms::operating_mode_name(mode),
    }
}

fn tr_sim_reject(lang: Lang, v: Option<u32>) -> &'static str {
    match lang {
        Lang::Zh => match v {
            Some(0) => "不可用",
            Some(1) => "可用",
            Some(2) => "CS 无效",
            Some(3) => "PS 无效",
            Some(4) => "CS+PS 均无效",
            Some(_) => "其他",
            None => "未知",
        },
        Lang::En => nas::sim_reject_name(v),
    }
}

fn tr_rat_preset(lang: Lang, preset: RatPreset) -> &'static str {
    match lang {
        Lang::Zh => match preset {
            RatPreset::Auto => "自动 (5G/4G/3G/2G)",
            RatPreset::NrOnly => "仅 NR5G",
            RatPreset::NrLte => "NR5G + LTE",
            RatPreset::LteOnly => "仅 LTE",
        },
        Lang::En => preset.label(),
    }
}

fn tr_voice_domain(lang: Lang, v: Option<u32>) -> &'static str {
    match lang {
        Lang::Zh => match v {
            Some(nas::VOICE_CS_ONLY) => "仅 CS",
            Some(nas::VOICE_PS_ONLY) => "仅 PS",
            Some(nas::VOICE_CS_PREFERRED) => "CS 优先",
            Some(nas::VOICE_PS_PREFERRED) => "PS 优先",
            Some(_) => "未知",
            None => "未设置",
        },
        Lang::En => nas::voice_domain_name(v),
    }
}

fn tr_service_domain(lang: Lang, v: Option<u32>) -> &'static str {
    match lang {
        Lang::Zh => match v {
            Some(nas::SERVICE_DOMAIN_CS_ONLY) => "仅 CS",
            Some(nas::SERVICE_DOMAIN_PS_ONLY) => "仅 PS",
            Some(nas::SERVICE_DOMAIN_CS_PS) => "CS + PS",
            Some(nas::SERVICE_DOMAIN_PS_ATTACH) => "PS 附着",
            Some(nas::SERVICE_DOMAIN_PS_DETACH) => "PS 去附着",
            Some(_) => "未知",
            None => "未设置",
        },
        Lang::En => nas::service_domain_name(v),
    }
}

fn tr_usage(lang: Lang, v: Option<u32>) -> &'static str {
    match lang {
        Lang::Zh => match v {
            Some(nas::USAGE_VOICE_CENTRIC) => "语音优先",
            Some(nas::USAGE_DATA_CENTRIC) => "数据优先",
            Some(nas::USAGE_UNKNOWN) => "未知",
            Some(_) => "其他",
            None => "未设置",
        },
        Lang::En => nas::usage_name(v),
    }
}

fn tr_scell_state(lang: Lang, state: u32) -> &'static str {
    match lang {
        Lang::Zh => match state {
            nas::SCELL_STATE_DECONFIGURED => "未配置",
            nas::SCELL_STATE_DEACTIVATED => "未激活",
            nas::SCELL_STATE_ACTIVATED => "已激活",
            _ => "未知",
        },
        Lang::En => nas::scell_state_name(state),
    }
}

fn tr_nr_rrc(lang: Lang, state: i32) -> &'static str {
    match lang {
        Lang::Zh => match state {
            0 => "空闲 (Idle)",
            1 => "已连接 (Connected)",
            2 => "非激活 (Inactive)",
            _ => "未知",
        },
        Lang::En => nas::nr_rrc_state_name(state),
    }
}

fn tr_nr_mode_desc(lang: Lang, p: &SelectionPreferences) -> &'static str {
    let raw = p.nr_mode_description();
    match lang {
        Lang::Zh => match raw {
            "SA Only" => "仅 SA",
            "NSA Only" => "仅 NSA",
            "NR Disabled (empty masks)" => "NR 已禁用（空掩码）",
            "Unknown" => "未知",
            other => other,
        },
        Lang::En => raw,
    }
}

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
enum CellLockRat {
    Lte,
    Nr5g,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum NumField {
    Arfcn,
    Pci,
    NrBand,
}

impl NumField {
    fn max_len(self) -> usize {
        match self {
            NumField::Arfcn => 7,
            NumField::Pci => 4,
            NumField::NrBand => 3,
        }
    }

    fn label(self, rat: CellLockRat) -> &'static str {
        match (rat, self) {
            (CellLockRat::Lte, NumField::Arfcn) => "EARFCN",
            (CellLockRat::Nr5g, NumField::Arfcn) => "NR-ARFCN",
            (_, NumField::Pci) => "PCI",
            (_, NumField::NrBand) => "Band n",
        }
    }
}

/// Apply one key press from the built-in numeric keypad or physical keyboard.
fn apply_keypad_action(buf: &mut String, action: &str, max_len: usize) {
    match action {
        "CLR" => buf.clear(),
        "DEL" => {
            buf.pop();
        }
        s if s.len() == 1 && s.as_bytes()[0].is_ascii_digit() => {
            if buf.len() < max_len {
                buf.push_str(s);
            }
        }
        _ => {}
    }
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

    fn label(self, lang: Lang) -> &'static str {
        match (lang, self) {
            (Lang::Zh, AutoRefresh::Off) => "自动: 关",
            (Lang::Zh, AutoRefresh::Sec2) => "自动: 2秒",
            (Lang::Zh, AutoRefresh::Sec5) => "自动: 5秒",
            (Lang::En, AutoRefresh::Off) => "Auto: Off",
            (Lang::En, AutoRefresh::Sec2) => "Auto: 2s",
            (Lang::En, AutoRefresh::Sec5) => "Auto: 5s",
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
    QueryCellLocks,
    LockLteCell {
        earfcn: u32,
        pci: u16,
    },
    LockNrCellPci {
        arfcn: u32,
        pci: u16,
        scs_khz: u32,
        band: u16,
    },
    LockNrCellArfcn {
        arfcn: u32,
        scs_khz: u32,
    },
    UnlockCells {
        lte: bool,
        nr: bool,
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
    CellLockStatus {
        lte: Result<nas::LteCellLockState, String>,
        nr: Result<nas::NrCellLockState, String>,
    },
    CellLockDone {
        label: String,
        result: Result<String, String>,
    },
    RawResult(Result<String, String>),
}

fn spawn_worker(cmd_rx: Receiver<WorkerCmd>, ev_tx: Sender<WorkerEvent>) {
    thread::spawn(move || {
        let mut session: Option<ModemSession> = None;
        fn ensure_session(s: &mut Option<ModemSession>) -> Result<&ModemSession, bixi_qmi_menu::qmi::Error> {
            if s.is_none() {
                *s = Some(ModemSession::connect()?);
            }
            Ok(s.as_ref().unwrap())
        }

        while let Ok(cmd) = cmd_rx.recv() {
            match cmd {
                WorkerCmd::RefreshSnapshot => {
                    let raw = ensure_session(&mut session).and_then(|s| s.query_snapshot());
                    if let Err(ref e) = raw {
                        if e.is_transport_error() {
                            session = None;
                        }
                    }
                    let _ = ev_tx.send(WorkerEvent::Snapshot(raw.map_err(|e| e.to_string())));
                }
                WorkerCmd::LoadCapsAndPrefs => {
                    let (caps, prefs) = match ensure_session(&mut session) {
                        Ok(s) => (
                            s.query_band_caps().map_err(|e| e.to_string()),
                            s.query_prefs().map_err(|e| e.to_string()),
                        ),
                        Err(e) => {
                            if e.is_transport_error() {
                                session = None;
                            }
                            let msg = e.to_string();
                            (Err(msg.clone()), Err(msg))
                        }
                    };
                    let _ = ev_tx.send(WorkerEvent::CapsAndPrefs { caps, prefs });
                }
                WorkerCmd::ApplyUpdate { label, update } => {
                    let raw = ensure_session(&mut session).and_then(|s| s.apply_update(&update));
                    if let Err(ref e) = raw {
                        if e.is_transport_error() {
                            session = None;
                        }
                    }
                    let _ = ev_tx.send(WorkerEvent::Applied { label, result: raw.map_err(|e| e.to_string()) });
                }
                WorkerCmd::RestoreDefaults { permanent } => {
                    let raw = ensure_session(&mut session).and_then(|s| s.restore_defaults(permanent));
                    if let Err(ref e) = raw {
                        if e.is_transport_error() {
                            session = None;
                        }
                    }
                    let _ = ev_tx.send(WorkerEvent::Restored(raw.map_err(|e| e.to_string())));
                }
                WorkerCmd::QueryCellLocks => {
                    let (lte, nr) = match ensure_session(&mut session) {
                        Ok(s) => (
                            s.query_lte_cell_lock().map_err(|e| e.to_string()),
                            s.query_nr_cell_lock().map_err(|e| e.to_string()),
                        ),
                        Err(e) => {
                            if e.is_transport_error() {
                                session = None;
                            }
                            let msg = e.to_string();
                            (Err(msg.clone()), Err(msg))
                        }
                    };
                    let _ = ev_tx.send(WorkerEvent::CellLockStatus { lte, nr });
                }
                WorkerCmd::LockLteCell { earfcn, pci } => {
                    let raw = ensure_session(&mut session).and_then(|s| {
                        s.lock_lte_cell(earfcn, pci)
                            .map(|()| format!("EARFCN={earfcn} PCI={pci}"))
                    });
                    if let Err(ref e) = raw {
                        if e.is_transport_error() {
                            session = None;
                        }
                    }
                    let _ = ev_tx.send(WorkerEvent::CellLockDone {
                        label: "LTE".to_owned(),
                        result: raw.map_err(|e| e.to_string()),
                    });
                }
                WorkerCmd::LockNrCellPci {
                    arfcn,
                    pci,
                    scs_khz,
                    band,
                } => {
                    let raw = ensure_session(&mut session).and_then(|s| {
                        s.lock_nr_cell_pci(arfcn, pci, scs_khz, band)
                            .map(|()| format!("ARFCN={arfcn} PCI={pci} SCS={scs_khz}kHz n{band}"))
                    });
                    if let Err(ref e) = raw {
                        if e.is_transport_error() {
                            session = None;
                        }
                    }
                    let _ = ev_tx.send(WorkerEvent::CellLockDone {
                        label: "NR".to_owned(),
                        result: raw.map_err(|e| e.to_string()),
                    });
                }
                WorkerCmd::LockNrCellArfcn { arfcn, scs_khz } => {
                    let raw = ensure_session(&mut session).and_then(|s| {
                        s.lock_nr_cell_arfcn(arfcn, scs_khz)
                            .map(|()| format!("ARFCN={arfcn} SCS={scs_khz}kHz"))
                    });
                    if let Err(ref e) = raw {
                        if e.is_transport_error() {
                            session = None;
                        }
                    }
                    let _ = ev_tx.send(WorkerEvent::CellLockDone {
                        label: "NR".to_owned(),
                        result: raw.map_err(|e| e.to_string()),
                    });
                }
                WorkerCmd::UnlockCells { lte, nr } => {
                    let raw = ensure_session(&mut session).and_then(|s| {
                        let mut msgs = Vec::new();
                        if lte {
                            s.clear_lte_cell_lock()?;
                            msgs.push("LTE cleared");
                        }
                        if nr {
                            let sent = s.clear_nr_cell_lock()?;
                            msgs.push(if sent { "NR cleared" } else { "NR already clear" });
                        }
                        Ok(msgs.join(", "))
                    });
                    if let Err(ref e) = raw {
                        if e.is_transport_error() {
                            session = None;
                        }
                    }
                    let _ = ev_tx.send(WorkerEvent::CellLockDone {
                        label: "Unlock".to_owned(),
                        result: raw.map_err(|e| e.to_string()),
                    });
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
    diag_monitor: DiagMonitor,
    has_cjk_font: bool,
    lang: Lang,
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

    // Cell lock state
    cell_lock_rat: CellLockRat,
    cell_lock_earfcn: String,
    cell_lock_pci: String,
    cell_lock_nr_scs: u32,
    cell_lock_nr_band: String,
    lte_cell_lock: Option<nas::LteCellLockState>,
    nr_cell_lock: Option<nas::NrCellLockState>,
    pending_quick_lock: Option<(u32, u16)>,
    active_num_field: Option<NumField>,

    // Raw QMI state
    raw_svc: String,
    raw_msg: String,
    raw_tlvs: String,
    raw_timeout_ms: String,
    raw_output: String,
}

impl QmiApp {
    fn new(cc: &eframe::CreationContext<'_>) -> Self {
        let cjk_font = install_cjk_font(&cc.egui_ctx);
        let has_cjk_font = cjk_font.is_some();
        let lang = if has_cjk_font { Lang::Zh } else { Lang::En };
        configure_theme(&cc.egui_ctx);

        let (cmd_tx, cmd_rx) = mpsc::channel();
        let (ev_tx, ev_rx) = mpsc::channel();
        spawn_worker(cmd_rx, ev_tx);
        let diag_monitor = DiagMonitor::disabled();

        let status_msg = if has_cjk_font {
            "正在通过 QRTR 连接基带...".to_owned()
        } else {
            "Connecting to modem via QRTR... (no CJK font found, using EN)".to_owned()
        };
        let raw_output = tr(
            lang,
            "点击“发送 Raw QMI”向基带发起请求。\nTLV 格式: 0x17:00 0x21:02000000 或原始十六进制字节。",
            "Tap Send Raw QMI to query the modem.\nTLV format: 0x17:00 0x21:02000000 or raw hex bytes.",
        )
        .to_owned();

        let mut app = Self {
            cmd_tx,
            ev_rx,
            diag_monitor,
            has_cjk_font,
            lang,
            tab: Tab::Live,
            band_tab: BandTab::Lte,
            busy: false,
            connected: false,
            status_msg,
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
            cell_lock_rat: CellLockRat::Lte,
            cell_lock_earfcn: String::new(),
            cell_lock_pci: String::new(),
            cell_lock_nr_scs: 30,
            cell_lock_nr_band: "78".to_owned(),
            lte_cell_lock: None,
            nr_cell_lock: None,
            pending_quick_lock: None,
            active_num_field: None,
            raw_svc: "0x03".to_owned(),
            raw_msg: "0x0024".to_owned(),
            raw_tlvs: String::new(),
            raw_timeout_ms: "5000".to_owned(),
            raw_output,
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
        let lang = self.lang;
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
                    let warn_cnt = snap.warnings.len();
                    self.snapshot = Some(snap);
                    if warn_cnt > 0 {
                        self.set_ok(match lang {
                            Lang::Zh => format!("实时网络已更新（{warn_cnt} 条告警，见底部）"),
                            Lang::En => format!("Live updated ({warn_cnt} warning(s), see below)"),
                        });
                    } else {
                        self.set_ok(tr(lang, "实时网络已更新", "Live network updated"));
                    }
                }
                WorkerEvent::Snapshot(Err(e)) => {
                    self.connected = false;
                    self.set_err(match lang {
                        Lang::Zh => format!("刷新失败: {e}"),
                        Lang::En => format!("Refresh failed: {e}"),
                    });
                }
                WorkerEvent::CapsAndPrefs { caps, prefs } => {
                    let mut parts = Vec::new();
                    let mut any_err = false;
                    match caps {
                        Ok(c) => {
                            self.connected = true;
                            parts.push(match lang {
                                Lang::Zh => format!(
                                    "硬件支持: {} LTE, {} NR",
                                    c.lte_bands.len(),
                                    c.nr5g_bands.len()
                                ),
                                Lang::En => format!(
                                    "HW caps: {} LTE, {} NR",
                                    c.lte_bands.len(),
                                    c.nr5g_bands.len()
                                ),
                            });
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
                            parts.push(match lang {
                                Lang::Zh => format!("读取频段失败: {e}"),
                                Lang::En => format!("Caps err: {e}"),
                            });
                        }
                    }
                    match prefs {
                        Ok(p) => {
                            self.connected = true;
                            self.sync_selections_from_prefs(&p);
                            self.prefs = Some(p);
                            parts.push(tr(lang, "已读取偏好", "prefs loaded").to_owned());
                        }
                        Err(e) => {
                            any_err = true;
                            parts.push(match lang {
                                Lang::Zh => format!("读取偏好失败: {e}"),
                                Lang::En => format!("Prefs err: {e}"),
                            });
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
                        self.set_ok(match lang {
                            Lang::Zh => format!("已应用: {label}"),
                            Lang::En => format!("Applied: {label}"),
                        });
                        self.send_cmd(WorkerCmd::RefreshSnapshot);
                    }
                    Err(e) => self.set_err(match lang {
                        Lang::Zh => format!("应用失败 ({label}): {e}"),
                        Lang::En => format!("Apply failed ({label}): {e}"),
                    }),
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
                    self.set_ok(tr(
                        lang,
                        "已恢复硬件默认频段与自动模式",
                        "Restored hardware default bands & Auto RAT",
                    ));
                    self.send_cmd(WorkerCmd::RefreshSnapshot);
                }
                WorkerEvent::Restored(Err(e)) => {
                    self.set_err(match lang {
                        Lang::Zh => format!("恢复失败: {e}"),
                        Lang::En => format!("Restore failed: {e}"),
                    });
                }
                WorkerEvent::CellLockStatus { lte, nr } => {
                    let mut parts = Vec::new();
                    let mut any_err = false;
                    match lte {
                        Ok(s) => {
                            self.connected = true;
                            parts.push(match lang {
                                Lang::Zh => format!("LTE 锁: {}", s.entries.len()),
                                Lang::En => format!("LTE lock: {}", s.entries.len()),
                            });
                            self.lte_cell_lock = Some(s);
                        }
                        Err(e) => {
                            any_err = true;
                            parts.push(format!("LTE err: {e}"));
                        }
                    }
                    match nr {
                        Ok(s) => {
                            self.connected = true;
                            parts.push(format!("NR: {}", nas::nr_cell_lock_type_name(s.lock_type)));
                            self.nr_cell_lock = Some(s);
                        }
                        Err(e) => {
                            any_err = true;
                            parts.push(format!("NR err: {e}"));
                        }
                    }
                    if any_err {
                        self.set_err(parts.join(" | "));
                    } else {
                        self.set_ok(parts.join(" | "));
                    }
                }
                WorkerEvent::CellLockDone { label, result } => match result {
                    Ok(detail) => {
                        self.connected = true;
                        self.pending_quick_lock = None;
                        self.set_ok(match lang {
                            Lang::Zh => format!("小区锁完成 ({label}): {detail}"),
                            Lang::En => format!("Cell lock done ({label}): {detail}"),
                        });
                        self.send_cmd(WorkerCmd::QueryCellLocks);
                    }
                    Err(e) => self.set_err(match lang {
                        Lang::Zh => format!("小区锁失败 ({label}): {e}"),
                        Lang::En => format!("Cell lock failed ({label}): {e}"),
                    }),
                },
                WorkerEvent::RawResult(Ok(text)) => {
                    self.connected = true;
                    self.raw_output = text;
                    self.set_ok(tr(lang, "已收到 Raw QMI 响应", "Raw QMI response received"));
                }
                WorkerEvent::RawResult(Err(e)) => {
                    self.raw_output = format!("ERROR: {e}\n");
                    self.set_err(match lang {
                        Lang::Zh => format!("Raw QMI 失败: {e}"),
                        Lang::En => format!("Raw QMI failed: {e}"),
                    });
                }
            }
        }
    }

    fn save_diag(&mut self) {
        let lang = self.lang;
        let Some(ref snap) = self.snapshot else {
            self.set_err(tr(lang, "暂无快照可保存", "No snapshot to save yet"));
            return;
        };
        let path = diag_default_path();
        let mut merged = snap.clone();
        merged.diag_state = Some(self.diag_monitor.snapshot());
        let content = format_snapshot(&merged);
        match fs::write(&path, content) {
            Ok(()) => self.set_ok(match lang {
                Lang::Zh => format!("已保存诊断到 {}", path.display()),
                Lang::En => format!("Saved diag to {}", path.display()),
            }),
            Err(e) => self.set_err(match lang {
                Lang::Zh => format!("保存失败: {e}"),
                Lang::En => format!("Save failed: {e}"),
            }),
        }
    }

    fn ui_header(&mut self, ui: &mut egui::Ui) {
        let lang = self.lang;
        ui.horizontal(|ui| {
            ui.label(
                RichText::new("BIXI QMI MENU")
                    .size(20.0)
                    .strong()
                    .color(Color32::WHITE),
            );
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let (pill_text, pill_color) = if self.busy {
                    (tr(lang, "忙碌", "BUSY"), WARN_COLOR)
                } else if self.connected {
                    (tr(lang, "基带正常", "MODEM OK"), OK_COLOR)
                } else {
                    (tr(lang, "未连接", "OFFLINE"), ERR_COLOR)
                };
                egui::Frame::new()
                    .fill(pill_color.linear_multiply(0.22))
                    .stroke(Stroke::new(1.0_f32, pill_color))
                    .corner_radius(CornerRadius::same(12))
                    .inner_margin(egui::Margin::symmetric(10, 4))
                    .show(ui, |ui| {
                        ui.label(RichText::new(pill_text).size(12.0).strong().color(pill_color));
                    });

                let toggle_label = match lang {
                    Lang::Zh => "EN",
                    Lang::En => if self.has_cjk_font { "中文" } else { "EN" },
                };
                let toggle_btn = egui::Button::new(
                    RichText::new(toggle_label)
                        .size(12.0)
                        .strong()
                        .color(if self.has_cjk_font { Color32::WHITE } else { TEXT_DIM }),
                )
                .fill(BTN_IDLE)
                .stroke(Stroke::new(1.0_f32, CARD_BORDER))
                .corner_radius(CornerRadius::same(12))
                .min_size(Vec2::new(46.0, 24.0));
                let resp = ui.add_enabled(self.has_cjk_font, toggle_btn);
                if resp.clicked() {
                    self.lang = match self.lang {
                        Lang::Zh => Lang::En,
                        Lang::En => Lang::Zh,
                    };
                }
            });
        });
        ui.add_space(6.0);
        let lang = self.lang;
        ui.horizontal(|ui| {
            let w = (ui.available_width() - 18.0) / 4.0;
            for (tab, label) in [
                (Tab::Live, tr(lang, "实时", "Live")),
                (Tab::Mode, tr(lang, "制式", "RAT/NR")),
                (Tab::Bands, tr(lang, "频段", "Bands")),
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
                    if matches!(tab, Tab::Bands | Tab::Mode) && !self.busy {
                        if self.caps.is_none() {
                            self.send_cmd(WorkerCmd::LoadCapsAndPrefs);
                        } else if tab == Tab::Bands && self.lte_cell_lock.is_none() && self.nr_cell_lock.is_none() {
                            self.send_cmd(WorkerCmd::QueryCellLocks);
                        }
                    }
                }
            }
        });
    }

    fn ui_live(&mut self, ui: &mut egui::Ui) {
        let lang = self.lang;
        ui.horizontal(|ui| {
            let w = (ui.available_width() - 12.0) / 3.0;
            if touch_button(ui, tr(lang, "刷新", "Refresh"), ACCENT_ACTIVE, w, 46.0) && !self.busy {
                self.send_cmd(WorkerCmd::RefreshSnapshot);
            }
            let auto_color = if self.auto_refresh == AutoRefresh::Off {
                BTN_IDLE
            } else {
                ACCENT_ACTIVE
            };
            if touch_button(ui, self.auto_refresh.label(lang), auto_color, w, 46.0) {
                self.auto_refresh = self.auto_refresh.next();
                self.last_refresh = Instant::now();
            }
            if touch_button(ui, tr(lang, "保存诊断", "Save Diag"), BTN_IDLE, w, 46.0) {
                self.save_diag();
            }
        });
        ui.add_space(10.0);

        let Some(snap) = self.snapshot.clone() else {
            card(ui, |ui| {
                ui.label(
                    RichText::new(tr(lang, "暂无实时数据。", "No live data yet."))
                        .size(16.0)
                        .color(TEXT_DIM),
                );
                ui.label(
                    RichText::new(tr(
                        lang,
                        "请确认 QRTR/基带已就绪，然后点击刷新。",
                        "Ensure QRTR/modem is active and tap Refresh.",
                    ))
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
                    let op = snap
                        .serving
                        .operator_name
                        .as_deref()
                        .unwrap_or(tr(lang, "无运营商", "No Operator"));
                    ui.label(RichText::new(op).size(18.0).strong().color(Color32::WHITE));
                    let plmn = match (snap.serving.mcc, snap.serving.mnc) {
                        (Some(c), Some(n)) => format!("{c:03}-{n:02}"),
                        _ => "-".to_owned(),
                    };
                    ui.label(
                        RichText::new(format!("PLMN {plmn} | {}", tr_nr_short(lang, nr_state)))
                            .size(13.0)
                            .color(ACCENT),
                    );
                });
            });
            ui.add_space(6.0);
            kv_row(ui, tr(lang, "注册状态", "Status"), tr_registration(lang, snap.serving.registration));
            kv_row(
                ui,
                tr(lang, "附着状态", "Attach"),
                &format!(
                    "CS {} / PS {}",
                    tr_attach(lang, snap.serving.cs_attach),
                    tr_attach(lang, snap.serving.ps_attach)
                ),
            );
            kv_row(ui, tr(lang, "无线制式", "Radios"), &nas::radio_names(&snap.serving.radios));
            kv_row(ui, "NR5G / DCNR", tr_nr_detail(lang, nr_state));
            if let Some(m) = snap.operating_mode {
                kv_row(
                    ui,
                    tr(lang, "基带模式", "Modem Mode"),
                    &format!("{} ({m})", tr_modem_mode(lang, m)),
                );
            }
            if snap.serving.lac.is_some() || snap.serving.cell_id.is_some() || snap.serving.lte_tac.is_some() {
                kv_row(
                    ui,
                    tr(lang, "服务 ID (0x0024)", "Serving IDs"),
                    &format!(
                        "LAC {} / CID {} / TAC {}",
                        snap.serving.lac.map_or("-".into(), |v| v.to_string()),
                        snap.serving.cell_id.map_or("-".into(), |v| format!("{v:#x}")),
                        snap.serving.lte_tac.map_or("-".into(), |v| v.to_string()),
                    ),
                );
            }
            if let Some(ref si) = snap.system_info {
                kv_row(
                    ui,
                    tr(lang, "SIM 拒网", "SIM Reject"),
                    tr_sim_reject(lang, si.sim_reject_state),
                );
                if let Some(ref l) = si.lte_sys {
                    kv_row(
                        ui,
                        "SysInfo LTE",
                        &format!(
                            "{} | TAC {} | CID {}",
                            l.domain.map_or("-".into(), |v| nas::nas_service_domain_name(v).to_owned()),
                            l.tac.map_or("-".into(), |v| v.to_string()),
                            l.cell_id.map_or("-".into(), |v| format!("{v:#x}")),
                        ),
                    );
                }
                if let Some(ref n) = si.nr5g_sys {
                    kv_row(
                        ui,
                        "SysInfo NR5G",
                        &format!(
                            "{} | TAC {} | CID {}",
                            n.domain.map_or("-".into(), |v| nas::nas_service_domain_name(v).to_owned()),
                            n.tac.map_or("-".into(), |v| v.to_string()),
                            n.cell_id.map_or("-".into(), |v| format!("{v:#x}")),
                        ),
                    );
                }
            }
            kv_row(
                ui,
                tr(lang, "漫游", "Roaming"),
                match snap.serving.roaming {
                    Some(true) => tr(lang, "漫游中", "Yes"),
                    Some(false) => tr(lang, "归属网", "Home"),
                    None => tr(lang, "未知", "Unknown"),
                },
            );
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, tr(lang, "活跃载波 / 载波聚合 (CA)", "ACTIVE CARRIERS / CA"));
            let summary = nas::summarize_carriers(&snap.rf_bands);
            let summary_text = match lang {
                Lang::Zh => summary.format_zh(),
                Lang::En => summary.format_en(),
            };
            let badge_color = if summary.is_ca() {
                OK_COLOR
            } else if summary.count == 1 {
                ACCENT
            } else {
                TEXT_DIM
            };
            egui::Frame::new()
                .fill(badge_color.linear_multiply(0.14))
                .stroke(Stroke::new(1.0_f32, badge_color.linear_multiply(0.6)))
                .corner_radius(CornerRadius::same(8))
                .inner_margin(egui::Margin::symmetric(10, 6))
                .show(ui, |ui| {
                    ui.label(RichText::new(summary_text).size(13.5).strong().color(badge_color));
                });
            ui.add_space(6.0);
            if snap.rf_bands.is_empty() {
                ui.label(
                    RichText::new(tr(lang, "未上报活跃 RF 频段", "No active RF band reported"))
                        .color(TEXT_DIM),
                );
            } else {
                for (idx, b) in snap.rf_bands.iter().enumerate() {
                    let role = if idx == 0 {
                        "PCC".to_owned()
                    } else {
                        format!("SCC{idx}")
                    };
                    let role_color = if idx == 0 { ACCENT } else { OK_COLOR };
                    ui.horizontal(|ui| {
                        egui::Frame::new()
                            .fill(role_color.linear_multiply(0.2))
                            .stroke(Stroke::new(1.0_f32, role_color))
                            .corner_radius(CornerRadius::same(6))
                            .inner_margin(egui::Margin::symmetric(6, 2))
                            .show(ui, |ui| {
                                ui.label(RichText::new(role).size(11.0).strong().color(role_color));
                            });
                        ui.label(
                            RichText::new(format!("{} {}", nas::radio_name(b.radio), b.band_name))
                                .size(13.0)
                                .strong()
                                .color(Color32::WHITE),
                        );
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            ui.label(
                                RichText::new(format!("CH {}  |  {}", b.channel, b.bandwidth_name()))
                                    .size(12.5)
                                    .color(TEXT_DIM),
                            );
                        });
                    });
                    ui.add_space(2.0);
                }
            }

            if let Some(ref ar) = snap.arfcn_list {
                if ar.nr_rrc.is_some() || ar.nr_serving.as_ref().map_or(false, |v| !v.is_empty()) {
                    ui.add_space(6.0);
                    ui.separator();
                    ui.add_space(4.0);
                    if let Some(ref srv) = ar.nr_serving {
                        if srv.len() >= 2 {
                            let nr_badge = match lang {
                                Lang::Zh => format!("NR-CA: {} 载波 (0x00D2)", srv.len()),
                                Lang::En => format!("NR-CA: {} carriers (0x00D2)", srv.len()),
                            };
                            egui::Frame::new()
                                .fill(OK_COLOR.linear_multiply(0.16))
                                .stroke(Stroke::new(1.0_f32, OK_COLOR))
                                .corner_radius(CornerRadius::same(8))
                                .inner_margin(egui::Margin::symmetric(8, 4))
                                .show(ui, |ui| {
                                    ui.label(RichText::new(nr_badge).size(12.5).strong().color(OK_COLOR));
                                });
                            ui.add_space(4.0);
                        } else if !srv.is_empty() {
                            ui.label(
                                RichText::new(tr(lang, "NR 服务频点 (0x00D2)", "NR Serving ARFCN (0x00D2)"))
                                    .size(11.5)
                                    .strong()
                                    .color(TEXT_DIM),
                            );
                        }
                        for (i, ch) in srv.iter().enumerate() {
                            let role = if i == 0 {
                                "NR PCell".to_owned()
                            } else {
                                format!("NR SCell{i}")
                            };
                            kv_row(ui, &role, &format!("ARFCN {ch}"));
                        }
                    }
                    if let Some(rrc) = ar.nr_rrc {
                        kv_row(ui, "NR RRC", tr_nr_rrc(lang, rrc));
                    }
                    if ar.nr_serving.as_ref().map_or(false, |v| v.len() >= 2) {
                        ui.label(
                            RichText::new(tr(
                                lang,
                                "提示: 纯 QMI 对 NR SCell 仅上报频点，不含带宽/PCI。",
                                "Note: QMI reports frequency only for NR SCells.",
                            ))
                            .size(11.0)
                            .color(TEXT_DIM),
                        );
                    }
                }
            }

            if let Some(ref ca) = snap.lte_ca_info {
                if !ca.is_empty() {
                    ui.add_space(6.0);
                    ui.separator();
                    ui.add_space(4.0);
                    ui.label(
                        RichText::new(tr(lang, "LTE CA 辅助详情 (0x00AC)", "LTE Cphy CA Info (0x00AC)"))
                            .size(11.5)
                            .strong()
                            .color(TEXT_DIM),
                    );
                    if let Some(ref p) = ca.pcell {
                        kv_row(
                            ui,
                            &format!("PCell {}", p.band_name),
                            &format!("PCI {} | CH {} | {}", p.pci, p.rx_channel, p.bandwidth_name()),
                        );
                    } else if let Some(bw) = ca.dl_bandwidth {
                        kv_row(ui, "PCell DL BW", dl_bandwidth_name(bw));
                    }
                    for sc in &ca.scells {
                        kv_row(
                            ui,
                            &format!("SCell{} {} [{}]", sc.index, sc.band_name, tr_scell_state(lang, sc.state)),
                            &format!("PCI {} | CH {} | {}", sc.pci, sc.rx_channel, sc.bandwidth_name()),
                        );
                    }
                }
            }
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, tr(lang, "信号指标", "SIGNAL METRICS"));
            if let Some(ref sig) = snap.signal {
                if let Some(pct) = sig.percent() {
                    let bar_color = if pct >= 60 {
                        OK_COLOR
                    } else if pct >= 30 {
                        WARN_COLOR
                    } else {
                        ERR_COLOR
                    };
                    let bar_text = match lang {
                        Lang::Zh => format!("信号强度 {pct}%"),
                        Lang::En => format!("Strength {pct}%"),
                    };
                    ui.add(
                        egui::ProgressBar::new(pct as f32 / 100.0)
                            .text(bar_text)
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
                if let Some(r) = sig.wcdma_rssi_dbm {
                    kv_row(ui, "WCDMA RSSI", &format!("{r} dBm"));
                }
                if let Some(e) = sig.wcdma_ecio_db {
                    kv_row(ui, "WCDMA Ec/Io", &format!("{e:.1} dB"));
                }
                if let Some(g) = sig.gsm_rssi_dbm {
                    kv_row(ui, "GSM RSSI", &format!("{g} dBm"));
                }
            } else {
                ui.label(
                    RichText::new(tr(lang, "信号信息不可用", "Signal info unavailable"))
                        .color(TEXT_DIM),
                );
            }
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, tr(lang, "小区位置", "CELL LOCATION"));
            if let Some(ref cl) = snap.cell_location {
                if let Some(ref nr) = cl.nr5g {
                    kv_row(ui, "NR Cell ID", &format!("{:#x}  PCI {}", nr.global_cell_id, nr.pci));
                    kv_row(
                        ui,
                        "NR TAC / ARFCN",
                        &format!("{}  /  {}", nr.tac, nr.arfcn.map_or("-".into(), |a| a.to_string())),
                    );
                    kv_row(
                        ui,
                        tr(lang, "NR 小区信号", "NR Cell Signal"),
                        &format!(
                            "RSRP {:.1} | RSRQ {:.1} | SNR {:.1}",
                            nr.rsrp_dbm(),
                            nr.rsrq_db(),
                            nr.snr_db()
                        ),
                    );
                } else if let Some(a) = cl.nr5g_arfcn {
                    kv_row(ui, "NR ARFCN", &a.to_string());
                }
                if let Some(ref l) = cl.lte {
                    kv_row(ui, "LTE Cell ID", &format!("{:#x}  PCI {}", l.global_cell_id, l.pci));
                    kv_row(ui, "LTE TAC / EARFCN", &format!("{}  /  {}", l.tac, l.earfcn));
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

                // Inline 2-tap confirm banner for neighbor quick-lock.
                if let Some((earfcn, pci)) = self.pending_quick_lock {
                    ui.add_space(6.0);
                    egui::Frame::new()
                        .fill(WARN_COLOR.linear_multiply(0.14))
                        .stroke(Stroke::new(1.0_f32, WARN_COLOR))
                        .corner_radius(CornerRadius::same(8))
                        .inner_margin(egui::Margin::same(8))
                        .show(ui, |ui| {
                            ui.label(
                                RichText::new(match lang {
                                    Lang::Zh => format!("确认锁定 LTE 小区 EARFCN={earfcn} PCI={pci}？（错误锁定可能导致断网）"),
                                    Lang::En => format!("Lock LTE cell EARFCN={earfcn} PCI={pci}? (Wrong cell may drop service)"),
                                })
                                .size(12.0)
                                .color(WARN_COLOR),
                            );
                            ui.add_space(4.0);
                            ui.horizontal(|ui| {
                                let bw = (ui.available_width() - 6.0) / 2.0;
                                if touch_button(ui, tr(lang, "确认锁定", "Confirm Lock"), ACCENT_ACTIVE, bw, 36.0) && !self.busy {
                                    self.send_cmd(WorkerCmd::LockLteCell { earfcn, pci });
                                }
                                if touch_button(ui, tr(lang, "取消", "Cancel"), BTN_IDLE, bw, 36.0) {
                                    self.pending_quick_lock = None;
                                }
                            });
                        });
                }

            } else {
                ui.label(
                    RichText::new(tr(lang, "小区位置不可用", "Cell location unavailable"))
                        .color(TEXT_DIM),
                );
            }
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, tr(lang, "邻区信息 (0x0043 / 0x00D2)", "NEIGHBOR CELLS (0x0043 / 0x00D2)"));
            let intra_count = snap
                .cell_location
                .as_ref()
                .and_then(|c| c.lte.as_ref())
                .map_or(0, |l| l.neighbors.len());
            let inter_count: usize = snap
                .cell_location
                .as_ref()
                .map_or(0, |c| c.lte_inter_freq.iter().map(|g| g.cells.len()).sum());
            let wcdma_count = snap
                .cell_location
                .as_ref()
                .map_or(0, |c| c.lte_neighbor_wcdma.len());
            let gsm_count = snap
                .cell_location
                .as_ref()
                .map_or(0, |c| c.lte_neighbor_gsm.len());
            let nr_arfcns = snap
                .arfcn_list
                .as_ref()
                .and_then(|a| a.nr_neighbor.as_ref());
            let nr_count = nr_arfcns.map_or(0, |v| v.len());

            let summary = match lang {
                Lang::Zh => format!("LTE 同频 {intra_count} / 异频 {inter_count}  |  NR 频点 {nr_count}"),
                Lang::En => format!("LTE intra {intra_count} / inter {inter_count}  |  NR ARFCN {nr_count}"),
            };
            ui.label(RichText::new(summary).size(12.0).strong().color(ACCENT));

            if intra_count > 0 || inter_count > 0 {
                ui.add_space(4.0);
                if let Some(ref l) = snap.cell_location.as_ref().and_then(|c| c.lte.as_ref()) {
                    for nb in &l.neighbors {
                        self.ui_lte_neighbor_row(ui, lang, l.earfcn, nb, false);
                    }
                }
                if let Some(ref cl) = snap.cell_location {
                    for grp in &cl.lte_inter_freq {
                        for nb in &grp.cells {
                            self.ui_lte_neighbor_row(ui, lang, grp.earfcn, nb, true);
                        }
                    }
                }
            } else {
                ui.add_space(2.0);
                ui.label(
                    RichText::new(tr(
                        lang,
                        "LTE 邻区: 当前未上报",
                        "LTE neighbors: none reported",
                    ))
                    .size(11.5)
                    .color(TEXT_DIM),
                );
            }

            if wcdma_count > 0 || gsm_count > 0 {
                ui.add_space(4.0);
                ui.separator();
                if let Some(ref cl) = snap.cell_location {
                    for nb in &cl.lte_neighbor_wcdma {
                        ui.label(
                            RichText::new(format!(
                                "[3G] PSC {:<3} UARFCN {}  RSCP {:.1}  EcNo {:.1}",
                                nb.psc, nb.uarfcn, nb.rscp_dbm(), nb.ecio_db()
                            ))
                            .size(11.0)
                            .monospace()
                            .color(Color32::WHITE),
                        );
                    }
                    for nb in &cl.lte_neighbor_gsm {
                        ui.label(
                            RichText::new(format!(
                                "[2G] ARFCN {} BSIC {:#04x}  RSSI {:.1}",
                                nb.arfcn, nb.bsic, nb.rssi_dbm()
                            ))
                            .size(11.0)
                            .monospace()
                            .color(Color32::WHITE),
                        );
                    }
                }
            }

            ui.add_space(4.0);
            ui.separator();
            ui.add_space(2.0);
            if let Some(nbs) = nr_arfcns.filter(|v| !v.is_empty()) {
                ui.label(
                    RichText::new(tr(
                        lang,
                        "NR5G 邻区频点 (0x00D2/0x1D，标准 QMI 0x0043 无 NR 邻区 PCI/RSRP):",
                        "NR5G Neighbor ARFCNs (0x00D2/0x1D; no NR neighbor PCI/RSRP in libqmi 0x0043):",
                    ))
                    .size(11.0)
                    .color(TEXT_DIM),
                );
                ui.horizontal_wrapped(|ui| {
                    for arfcn in nbs {
                        egui::Frame::new()
                            .fill(BTN_IDLE)
                            .stroke(Stroke::new(1.0_f32, CARD_BORDER))
                            .corner_radius(CornerRadius::same(6))
                            .inner_margin(egui::Margin::symmetric(8, 3))
                            .show(ui, |ui| {
                                ui.label(
                                    RichText::new(format!("{arfcn}"))
                                        .size(11.5)
                                        .monospace()
                                        .color(Color32::WHITE),
                                );
                            });
                    }
                });
            } else {
                ui.label(
                    RichText::new(tr(
                        lang,
                        "NR5G 邻区频点 (0x00D2): 当前未上报 (标准 QMI 0x0043 无 NR 邻区 PCI/RSRP)",
                        "NR5G neighbor ARFCNs (0x00D2): none reported (no NR neighbor PCI/RSRP in libqmi 0x0043)",
                    ))
                    .size(11.0)
                    .color(TEXT_DIM),
                );
            }
            if let Some(ref cl) = snap.cell_location {
                if !cl.raw_tlvs.is_empty() {
                    ui.collapsing(tr(lang, "0x0043 TLV 布局", "0x0043 TLV layout"), |ui| {
                        ui.label(RichText::new(&cl.raw_tlvs).size(10.5).monospace().color(TEXT_DIM));
                    });
                }
            }
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, tr(lang, "数据会话、速率与 QCI/QoS (WDS)", "DATA SESSION, RATES & QOS (WDS)"));
            if let Some(ref w) = snap.wds_info {
                if let Some(ref apn) = w.apn {
                    kv_row(ui, "APN", apn);
                }
                if let Some((pt, pi)) = w.profile_id {
                    let pname = w.profile_name.as_deref().unwrap_or("-");
                    kv_row(
                        ui,
                        tr(lang, "活跃 Profile", "Active Profile"),
                        &format!("{} #{pi} ({pname})", wds::profile_type_name(pt)),
                    );
                }
                if let Some(ref db) = w.data_bearer {
                    kv_row(ui, tr(lang, "数据承载", "Data Bearer"), &db.describe());
                } else if let Some(et) = w.ext_tech {
                    kv_row(ui, tr(lang, "扩展承载", "Ext Tech"), wds::ext_tech_name(et));
                }
                if let Some(pdp) = w.pdp_type {
                    kv_row(ui, "PDP Type", wds::pdp_type_name(pdp));
                }
                if let Some(ip4) = w.ipv4_addr {
                    let pref = w.ipv4_prefix.map_or(String::new(), |p| format!("/{p}"));
                    kv_row(ui, "IPv4", &format!("{ip4}{pref}"));
                }
                if let Some((ip6, pref)) = w.ipv6_addr {
                    kv_row(ui, "IPv6", &format!("{ip6}/{pref}"));
                }
                if let Some(mtu) = w.mtu {
                    kv_row(ui, "MTU", &mtu.to_string());
                }
                if let Some(ref r) = w.channel_rates {
                    let max_lbl = if r.extended {
                        tr(lang, "空口硬件最大速率 (0x23/0x10)", "Air HW Max (0x23/0x10)")
                    } else {
                        tr(lang, "空口硬件最大速率 (0x23/0x01)", "Air HW Max (0x23/0x01)")
                    };
                    let cur_lbl = if r.extended {
                        tr(lang, "空口当前速率 (0x23/0x10)", "Air Cur Rate (0x23/0x10)")
                    } else {
                        tr(lang, "空口当前速率 (0x23/0x01)", "Air Cur Rate (0x23/0x01)")
                    };
                    kv_row(
                        ui,
                        max_lbl,
                        &format!("DL {} / UL {}", wds::format_bps(r.max_rx_bps), wds::format_bps(r.max_tx_bps)),
                    );
                    kv_row(
                        ui,
                        cur_lbl,
                        &format!("DL {} / UL {}", wds::format_bps(r.rx_bps), wds::format_bps(r.tx_bps)),
                    );
                }
                if let Some(ref q) = w.granted_qos {
                    kv_row(
                        ui,
                        tr(lang, "授予 QoS Max (0x2D)", "Granted Max (0x2D)"),
                        &format!(
                            "DL {} / UL {} ({})",
                            wds::format_bps(u64::from(q.max_dl_bps)),
                            wds::format_bps(u64::from(q.max_ul_bps)),
                            wds::traffic_class_name(q.traffic_class),
                        ),
                    );
                    if q.guaranteed_dl_bps > 0 || q.guaranteed_ul_bps > 0 {
                        kv_row(
                            ui,
                            tr(lang, "授予 QoS GBR", "Granted GBR"),
                            &format!(
                                "DL {} / UL {}",
                                wds::format_bps(u64::from(q.guaranteed_dl_bps)),
                                wds::format_bps(u64::from(q.guaranteed_ul_bps)),
                            ),
                        );
                    }
                }
                if let Some(ref prof) = w.active_profile {
                    if let Some((vstart, vend)) = prof.vlan_range {
                        kv_row(ui, "Profile VLAN (0x50)", &format!("{vstart}-{vend}"));
                    }
                    if let Some(ref lq) = prof.lte_qos {
                        kv_row(
                            ui,
                            tr(lang, "Profile QCI (0x2B)", "Profile QCI (0x2B)"),
                            &wds::format_qci(lq.qci),
                        );
                        kv_row(
                            ui,
                            tr(lang, "Profile MBR", "Profile MBR"),
                            &format!(
                                "DL {} / UL {}",
                                wds::format_bps(u64::from(lq.max_dl_bps)),
                                wds::format_bps(u64::from(lq.max_ul_bps)),
                            ),
                        );
                        if lq.guaranteed_dl_bps > 0 || lq.guaranteed_ul_bps > 0 {
                            kv_row(
                                ui,
                                tr(lang, "Profile GBR", "Profile GBR"),
                                &format!(
                                    "DL {} / UL {}",
                                    wds::format_bps(u64::from(lq.guaranteed_dl_bps)),
                                    wds::format_bps(u64::from(lq.guaranteed_ul_bps)),
                                ),
                            );
                        }
                    } else {
                        kv_row(ui, tr(lang, "Profile QCI (0x2B)", "Profile QCI (0x2B)"), "N/A");
                    }
                } else {
                    kv_row(ui, tr(lang, "Profile QCI (0x2B)", "Profile QCI (0x2B)"), "N/A");
                }
                if let Some(uq) = w.active_profile.as_ref().and_then(|p| p.umts_qos.as_ref()) {
                    kv_row(
                        ui,
                        tr(lang, "Profile QoS (0x17)", "Profile QoS (0x17)"),
                        &format!(
                            "DL {} / UL {} ({})",
                            wds::format_bps(u64::from(uq.max_dl_bps)),
                            wds::format_bps(u64::from(uq.max_ul_bps)),
                            wds::traffic_class_name(uq.traffic_class),
                        ),
                    );
                }
                if w.qos_supported.is_some() || w.qos_bound || w.qos_bind_subscription.is_some() {
                    let sup = match w.qos_supported {
                        Some(true) => tr(lang, "支持", "Supported"),
                        Some(false) => tr(lang, "不支持", "Unsupported"),
                        None => tr(lang, "未知", "Unknown"),
                    };
                    let sub = w.qos_bind_subscription.map_or("-".to_owned(), |v| v.to_string());
                    kv_row(
                        ui,
                        tr(lang, "QoS 服务 (0x04)", "QoS Svc (0x04)"),
                        &format!("{sup} (bound={}, sub={sub})", w.qos_bound),
                    );
                }
                let ds = self.diag_monitor.snapshot();
                if let Some(ref cap) = ds.last_capture {
                    let ambr_txt = cap.format_ambr().unwrap_or_else(|| "N/A".to_owned());
                    kv_row(
                        ui,
                        tr(lang, "运营商签约速率 (AMBR)", "Carrier AMBR"),
                        &format!("{ambr_txt} ({})", cap.source),
                    );
                    let qos_txt = cap.format_qos_id().unwrap_or_else(|| "N/A".to_owned());
                    kv_row(
                        ui,
                        tr(lang, "实时 QCI / 5QI", "Live 5QI / QCI"),
                        &format!("{qos_txt} (ts={})", cap.timestamp_unix),
                    );
                    ui.label(RichText::new(&cap.summary).size(10.5).color(TEXT_DIM).monospace());
                } else {
                    let wait_txt = if ds.permission_denied {
                        tr(lang, "需要 root 权限访问 RPMSG DIAG", "Root required for RPMSG DIAG")
                    } else if ds.connected {
                        tr(lang, "监听中，等待信令捕获...", "Listening, waiting for OTA...")
                    } else {
                        tr(lang, "已安全禁用 (SM8750)", "Disabled on SM8750")
                    };
                    kv_row(
                        ui,
                        tr(lang, "运营商签约速率 (AMBR)", "Carrier AMBR"),
                        wait_txt,
                    );
                    kv_row(
                        ui,
                        tr(lang, "实时 QCI / 5QI", "Live 5QI / QCI"),
                        wait_txt,
                    );
                }
                ui.label(
                    RichText::new(tr(
                        lang,
                        "说明: 原生 RPMSG DIAG_CNTL 会触发 SM8750 基带断言崩溃，已默认禁用以保护网络服务",
                        "Note: Raw RPMSG DIAG_CNTL is disabled by default (crashes SM8750 MPSS glink_channel_migration)",
                    ))
                    .size(11.0)
                    .color(WARN_COLOR),
                );
                ui.label(
                    RichText::new(format!("DIAG: {}", ds.status))
                        .size(10.5)
                        .color(if ds.permission_denied { WARN_COLOR } else { TEXT_DIM }),
                );
                if let Some(ref note) = w.note {
                    let note_disp = if lang == Lang::Zh && note.starts_with("Not reported") {
                        "未上报 / 需活跃绑定会话"
                    } else {
                        note.as_str()
                    };
                    ui.label(RichText::new(note_disp).size(11.5).color(TEXT_DIM));
                }
                if !w.diagnostics.is_empty() {
                    ui.collapsing(tr(lang, "WDS/QoS 探测详情 (TLV)", "WDS/QoS Probe Trace (TLV)"), |ui| {
                        for line in &w.diagnostics {
                            ui.label(RichText::new(line).size(10.5).color(TEXT_DIM).monospace());
                        }
                    });
                }
            } else {
                ui.label(
                    RichText::new(tr(lang, "未上报 / 需会话绑定", "Not reported / requires bound session"))
                        .color(TEXT_DIM),
                );
            }
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, tr(lang, "驱动与基带版本", "DRIVER & BASEBAND VERSION"));
            kv_row(
                ui,
                tr(lang, "内核版本", "Kernel"),
                snap.host_info.kernel_release.as_deref().unwrap_or("N/A"),
            );
            for m in &snap.host_info.modules {
                let st_text = m.summary();
                let color = if m.present { OK_COLOR } else { WARN_COLOR };
                ui.horizontal(|ui| {
                    ui.label(RichText::new(format!("{}:", m.name)).size(12.5).color(TEXT_DIM));
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        ui.label(RichText::new(st_text).size(12.5).color(color));
                    });
                });
            }
            if let Some(ref di) = snap.device_info {
                if !di.is_empty() {
                    ui.add_space(4.0);
                    ui.separator();
                    ui.add_space(4.0);
                    if let Some(ref v) = di.manufacturer {
                        kv_row(ui, tr(lang, "厂商 (0x21)", "Mfr (0x21)"), v);
                    }
                    if let Some(ref v) = di.model {
                        kv_row(ui, tr(lang, "型号 (0x22)", "Model (0x22)"), v);
                    }
                    if let Some(ref v) = di.revision {
                        kv_row(ui, tr(lang, "基带版本 (0x23)", "Revision (0x23)"), v);
                    }
                    if let Some(ref v) = di.hw_revision {
                        kv_row(ui, tr(lang, "硬件版本 (0x2C)", "HW Rev (0x2C)"), v);
                    }
                    if let Some(ref v) = di.sw_version {
                        kv_row(ui, tr(lang, "软件版本 (0x51)", "SW Ver (0x51)"), v);
                    }
                }
            }
        });

        if !snap.warnings.is_empty() {
            ui.add_space(8.0);
            card(ui, |ui| {
                section_title(ui, tr(lang, "告警与 QMI 错误码", "WARNINGS & QMI ERRORS"));
                for w in &snap.warnings {
                    ui.label(RichText::new(format!("! {w}")).size(11.5).color(WARN_COLOR));
                }
            });
        }
    }

    fn ui_lte_neighbor_row(
        &mut self,
        ui: &mut egui::Ui,
        lang: Lang,
        earfcn: u32,
        nb: &nas::LteNeighborCell,
        is_inter: bool,
    ) {
        let tag = if is_inter { "I" } else { "S" };
        egui::Frame::new()
            .fill(BTN_IDLE.linear_multiply(0.75))
            .stroke(Stroke::new(1.0_f32, CARD_BORDER))
            .corner_radius(CornerRadius::same(6))
            .inner_margin(egui::Margin::symmetric(8, 5))
            .show(ui, |ui| {
                ui.horizontal(|ui| {
                    ui.vertical(|ui| {
                        ui.label(
                            RichText::new(format!("[{tag}] PCI {:<3}  CH {earfcn}", nb.pci))
                                .size(11.5)
                                .strong()
                                .monospace()
                                .color(Color32::WHITE),
                        );
                        ui.label(
                            RichText::new(format!(
                                "RSRP {:.1}  RSRQ {:.1}  RSSI {:.1}",
                                nb.rsrp_dbm(),
                                nb.rsrq_db(),
                                nb.rssi_dbm(),
                            ))
                            .size(10.5)
                            .monospace()
                            .color(TEXT_DIM),
                        );
                    });
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        let btn = egui::Button::new(
                            RichText::new(tr(lang, "锁定", "Lock")).size(11.5).strong().color(Color32::WHITE),
                        )
                        .fill(BTN_IDLE)
                        .stroke(Stroke::new(1.0_f32, ACCENT.linear_multiply(0.7)))
                        .corner_radius(CornerRadius::same(6))
                        .min_size(Vec2::new(46.0, 28.0));
                        if ui.add(btn).clicked() {
                            self.cell_lock_rat = CellLockRat::Lte;
                            self.cell_lock_earfcn = earfcn.to_string();
                            self.cell_lock_pci = nb.pci.to_string();
                            self.pending_quick_lock = Some((earfcn, nb.pci));
                        }
                    });
                });
            });
        ui.add_space(2.0);
    }

    fn active_num_buf_mut(&mut self, field: NumField) -> &mut String {
        match field {
            NumField::Arfcn => &mut self.cell_lock_earfcn,
            NumField::Pci => &mut self.cell_lock_pci,
            NumField::NrBand => &mut self.cell_lock_nr_band,
        }
    }

    fn handle_physical_keypad_input(&mut self, ui: &egui::Ui, field: NumField) {
        let mut digits = String::new();
        let mut backspace = false;
        let mut close = false;
        ui.input(|i| {
            for ev in &i.events {
                match ev {
                    egui::Event::Text(t) => {
                        for ch in t.chars() {
                            if ch.is_ascii_digit() {
                                digits.push(ch);
                            }
                        }
                    }
                    egui::Event::Key { key, pressed: true, .. } => match key {
                        egui::Key::Backspace => backspace = true,
                        egui::Key::Enter | egui::Key::Escape => close = true,
                        _ => {}
                    },
                    _ => {}
                }
            }
        });
        let max_len = field.max_len();
        let buf = self.active_num_buf_mut(field);
        for ch in digits.chars() {
            let mut tmp = [0u8; 4];
            apply_keypad_action(buf, ch.encode_utf8(&mut tmp), max_len);
        }
        if backspace {
            apply_keypad_action(buf, "DEL", max_len);
        }
        if close {
            self.active_num_field = None;
        }
    }

    fn ui_num_keypad(&mut self, ui: &mut egui::Ui, lang: Lang, field: NumField) {
        self.handle_physical_keypad_input(ui, field);
        let rat = self.cell_lock_rat;
        egui::Frame::new()
            .fill(BG_DARK)
            .stroke(Stroke::new(1.0_f32, ACCENT.linear_multiply(0.7)))
            .corner_radius(CornerRadius::same(10))
            .inner_margin(egui::Margin::same(8))
            .show(ui, |ui| {
                // Field switcher strip so users can hop directly between ARFCN / PCI / Band.
                ui.horizontal(|ui| {
                    let fields: &[NumField] = match rat {
                        CellLockRat::Lte => &[NumField::Arfcn, NumField::Pci],
                        CellLockRat::Nr5g => &[NumField::Arfcn, NumField::Pci, NumField::NrBand],
                    };
                    let fw = (ui.available_width() - 6.0 * (fields.len() as f32 - 1.0)) / fields.len() as f32;
                    for &f in fields {
                        let label = if self.active_num_field == Some(f) {
                            format!("[{}]", f.label(rat))
                        } else {
                            f.label(rat).to_owned()
                        };
                        if choice_button(ui, &label, self.active_num_field == Some(f), fw, 32.0) {
                            self.active_num_field = Some(f);
                        }
                    }
                });
                ui.add_space(6.0);
                let bw = (ui.available_width() - 12.0) / 3.0;
                let rows: [&[(&str, &str, Color32)]; 4] = [
                    &[("7", "7", BTN_IDLE), ("8", "8", BTN_IDLE), ("9", "9", BTN_IDLE)],
                    &[("4", "4", BTN_IDLE), ("5", "5", BTN_IDLE), ("6", "6", BTN_IDLE)],
                    &[("1", "1", BTN_IDLE), ("2", "2", BTN_IDLE), ("3", "3", BTN_IDLE)],
                    &[
                        (tr(lang, "清空", "CLR"), "CLR", Color32::from_rgb(92, 54, 44)),
                        ("0", "0", BTN_IDLE),
                        (tr(lang, "退格", "DEL"), "DEL", Color32::from_rgb(56, 66, 86)),
                    ],
                ];
                let max_len = field.max_len();
                for row in rows {
                    ui.horizontal(|ui| {
                        for &(label, action, fill) in row {
                            if touch_button(ui, label, fill, bw, 46.0) {
                                let buf = self.active_num_buf_mut(field);
                                apply_keypad_action(buf, action, max_len);
                            }
                        }
                    });
                    ui.add_space(4.0);
                }
                let full_w = ui.available_width();
                if touch_button(ui, tr(lang, "完成", "Done"), ACCENT_ACTIVE, full_w, 42.0) {
                    self.active_num_field = None;
                }
            });
    }

    fn ui_cell_lock_card(&mut self, ui: &mut egui::Ui) {
        let lang = self.lang;
        card(ui, |ui| {
            section_title(ui, tr(lang, "手动锁小区 / 频点 (Cell & ARFCN Lock)", "CELL & ARFCN LOCK"));
            ui.horizontal(|ui| {
                let w = (ui.available_width() - 6.0) / 2.0;
                if choice_button(ui, "LTE", self.cell_lock_rat == CellLockRat::Lte, w, 40.0) {
                    self.cell_lock_rat = CellLockRat::Lte;
                    if self.active_num_field == Some(NumField::NrBand) {
                        self.active_num_field = Some(NumField::Arfcn);
                    }
                }
                if choice_button(ui, "NR5G", self.cell_lock_rat == CellLockRat::Nr5g, w, 40.0) {
                    self.cell_lock_rat = CellLockRat::Nr5g;
                }
            });
            ui.add_space(6.0);
            let arfcn_disp = if self.cell_lock_earfcn.is_empty() {
                tr(lang, "点击输入", "tap").to_owned()
            } else {
                self.cell_lock_earfcn.clone()
            };
            let pci_disp = if self.cell_lock_pci.is_empty() {
                match self.cell_lock_rat {
                    CellLockRat::Lte => tr(lang, "点击输入", "tap").to_owned(),
                    CellLockRat::Nr5g => tr(lang, "可空", "opt").to_owned(),
                }
            } else {
                self.cell_lock_pci.clone()
            };
            match self.cell_lock_rat {
                CellLockRat::Lte => {
                    let w = (ui.available_width() - 6.0) / 2.0;
                    ui.horizontal(|ui| {
                        let arfcn_lbl = format!("EARFCN: {arfcn_disp}");
                        if choice_button(ui, &arfcn_lbl, self.active_num_field == Some(NumField::Arfcn), w, 42.0) {
                            self.active_num_field = Some(NumField::Arfcn);
                        }
                        let pci_lbl = format!("PCI: {pci_disp}");
                        if choice_button(ui, &pci_lbl, self.active_num_field == Some(NumField::Pci), w, 42.0) {
                            self.active_num_field = Some(NumField::Pci);
                        }
                    });
                }
                CellLockRat::Nr5g => {
                    let w = (ui.available_width() - 6.0) / 2.0;
                    ui.horizontal(|ui| {
                        let arfcn_lbl = format!("ARFCN: {arfcn_disp}");
                        if choice_button(ui, &arfcn_lbl, self.active_num_field == Some(NumField::Arfcn), w, 42.0) {
                            self.active_num_field = Some(NumField::Arfcn);
                        }
                        let pci_lbl = format!("PCI: {pci_disp}");
                        if choice_button(ui, &pci_lbl, self.active_num_field == Some(NumField::Pci), w, 42.0) {
                            self.active_num_field = Some(NumField::Pci);
                        }
                    });
                    ui.add_space(4.0);
                    ui.horizontal(|ui| {
                        let band_disp = if self.cell_lock_nr_band.is_empty() {
                            "?".to_owned()
                        } else {
                            format!("n{}", self.cell_lock_nr_band)
                        };
                        let band_lbl = format!("Band: {band_disp}");
                        if choice_button(ui, &band_lbl, self.active_num_field == Some(NumField::NrBand), 108.0, 36.0) {
                            self.active_num_field = Some(NumField::NrBand);
                        }
                        ui.label("SCS:");
                        let sw = ((ui.available_width() - 24.0) / 5.0).max(32.0);
                        for khz in [15u32, 30, 60, 120, 240] {
                            let on = self.cell_lock_nr_scs == khz;
                            if choice_button(ui, &format!("{khz}"), on, sw, 36.0) {
                                self.cell_lock_nr_scs = khz;
                            }
                        }
                    });
                }
            }
            if let Some(active) = self.active_num_field {
                ui.add_space(6.0);
                self.ui_num_keypad(ui, lang, active);
            }
            ui.add_space(4.0);
            ui.label(
                RichText::new(tr(
                    lang,
                    "提示: 锁错小区/频点可能导致无服务；可点击“解除小区锁”或重启恢复。NR 留空 PCI 时仅锁频点。",
                    "Note: Wrong cell/ARFCN may drop service; unlock or reboot to recover. Blank NR PCI = freq lock.",
                ))
                .size(11.5)
                .color(WARN_COLOR),
            );
            ui.add_space(6.0);
            ui.horizontal(|ui| {
                let w = (ui.available_width() - 12.0) / 3.0;
                if touch_button(ui, tr(lang, "应用锁小区", "Lock Cell"), ACCENT_ACTIVE, w, 44.0) && !self.busy {
                    self.apply_manual_cell_lock();
                }
                if touch_button(ui, tr(lang, "解除小区锁", "Unlock"), Color32::from_rgb(108, 72, 32), w, 44.0) && !self.busy {
                    self.send_cmd(WorkerCmd::UnlockCells { lte: true, nr: true });
                }
                if touch_button(ui, tr(lang, "查询锁状态", "Query Lock"), BTN_IDLE, w, 44.0) && !self.busy {
                    self.send_cmd(WorkerCmd::QueryCellLocks);
                }
            });
            if self.lte_cell_lock.is_some() || self.nr_cell_lock.is_some() {
                ui.add_space(6.0);
                if let Some(ref l) = self.lte_cell_lock {
                    let val = if l.entries.is_empty() {
                        tr(lang, "未锁定", "Unlocked").to_owned()
                    } else {
                        l.entries
                            .iter()
                            .map(|e| format!("CH {} PCI {}", e.earfcn, e.pci))
                            .collect::<Vec<_>>()
                            .join(", ")
                    };
                    kv_row(ui, "LTE Lock", &val);
                }
                if let Some(ref n) = self.nr_cell_lock {
                    let val = match n.lock_type {
                        nas::NRCELL_TYPE_NONE => tr(lang, "未锁定", "Unlocked").to_owned(),
                        nas::NRCELL_TYPE_PCI => n.pci.as_ref().map_or("PCI".to_owned(), |p| {
                            format!(
                                "CH {} PCI {} SCS {}kHz",
                                p.arfcn,
                                p.pci,
                                p.scs_khz.map_or("?".into(), |v| v.to_string())
                            )
                        }),
                        nas::NRCELL_TYPE_ARFCN => n.arfcns.first().map_or("ARFCN".to_owned(), |a| {
                            format!(
                                "CH {} SCS {}kHz",
                                a.arfcn,
                                a.scs_khz.map_or("?".into(), |v| v.to_string())
                            )
                        }),
                        other => nas::nr_cell_lock_type_name(other).to_owned(),
                    };
                    kv_row(ui, "NR Lock", &val);
                }
            }
        });
    }

    fn apply_manual_cell_lock(&mut self) {
        let lang = self.lang;
        let arfcn = match self.cell_lock_earfcn.trim().parse::<u32>() {
            Ok(v) => v,
            Err(_) => {
                self.set_err(tr(lang, "EARFCN/ARFCN 必须是正整数", "EARFCN/ARFCN must be an integer"));
                return;
            }
        };
        match self.cell_lock_rat {
            CellLockRat::Lte => {
                let pci = match self.cell_lock_pci.trim().parse::<u16>() {
                    Ok(p) if p <= 503 => p,
                    _ => {
                        self.set_err(tr(lang, "LTE PCI 必须是 0..503", "LTE PCI must be 0..503"));
                        return;
                    }
                };
                self.send_cmd(WorkerCmd::LockLteCell { earfcn: arfcn, pci });
            }
            CellLockRat::Nr5g => {
                let pci_str = self.cell_lock_pci.trim();
                if pci_str.is_empty() {
                    self.send_cmd(WorkerCmd::LockNrCellArfcn {
                        arfcn,
                        scs_khz: self.cell_lock_nr_scs,
                    });
                } else {
                    let pci = match pci_str.parse::<u16>() {
                        Ok(p) if p <= 1007 => p,
                        _ => {
                            self.set_err(tr(lang, "NR PCI 必须是 0..1007", "NR PCI must be 0..1007"));
                            return;
                        }
                    };
                    let b_str = self.cell_lock_nr_band.trim();
                    let b_str = b_str.strip_prefix('n').or_else(|| b_str.strip_prefix('N')).unwrap_or(b_str);
                    let band = match b_str.parse::<u16>() {
                        Ok(b) if (1..=512).contains(&b) => b,
                        _ => {
                            self.set_err(tr(lang, "NR Band 必须是 1..512", "NR Band must be 1..512"));
                            return;
                        }
                    };
                    self.send_cmd(WorkerCmd::LockNrCellPci {
                        arfcn,
                        pci,
                        scs_khz: self.cell_lock_nr_scs,
                        band,
                    });
                }
            }
        }
    }

    fn ui_duration_toggle(&mut self, ui: &mut egui::Ui) {
        let lang = self.lang;
        card(ui, |ui| {
            ui.horizontal(|ui| {
                let w = (ui.available_width() - 6.0) / 2.0;
                if choice_button(ui, tr(lang, "重启失效 (安全)", "Power-Cycle (Safe)"), !self.permanent, w, 42.0) {
                    self.permanent = false;
                }
                if choice_button(ui, tr(lang, "永久保存 (NV)", "Permanent (NV)"), self.permanent, w, 42.0) {
                    self.permanent = true;
                }
            });
            if self.permanent {
                ui.add_space(4.0);
                ui.label(
                    RichText::new(tr(
                        lang,
                        "警告: 永久模式将在基带重启后仍然生效。",
                        "WARNING: Permanent mode persists across modem restarts.",
                    ))
                    .size(12.0)
                    .color(WARN_COLOR),
                );
            } else {
                ui.label(
                    RichText::new(tr(
                        lang,
                        "默认安全模式 (TLV 0x17=0x00): 重启基带后自动还原。",
                        "Default safe mode (TLV 0x17=0x00): reverts on modem restart.",
                    ))
                    .size(12.0)
                    .color(TEXT_DIM),
                );
            }
        });
    }

    fn ui_mode(&mut self, ui: &mut egui::Ui) {
        let lang = self.lang;
        card(ui, |ui| {
            section_title(ui, tr(lang, "网络制式偏好 (RAT)", "RAT PREFERENCE"));
            let w = (ui.available_width() - 6.0) / 2.0;
            ui.horizontal(|ui| {
                if choice_button(ui, tr_rat_preset(lang, RatPreset::Auto), self.sel_rat == RatPreset::Auto, w, 48.0) {
                    self.sel_rat = RatPreset::Auto;
                }
                if choice_button(ui, tr_rat_preset(lang, RatPreset::NrOnly), self.sel_rat == RatPreset::NrOnly, w, 48.0) {
                    self.sel_rat = RatPreset::NrOnly;
                }
            });
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                if choice_button(ui, tr_rat_preset(lang, RatPreset::NrLte), self.sel_rat == RatPreset::NrLte, w, 48.0) {
                    self.sel_rat = RatPreset::NrLte;
                }
                if choice_button(ui, tr_rat_preset(lang, RatPreset::LteOnly), self.sel_rat == RatPreset::LteOnly, w, 48.0) {
                    self.sel_rat = RatPreset::LteOnly;
                }
            });
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, tr(lang, "NR5G 模式 (SA / NSA)", "NR5G MODE (SA / NSA)"));
            let w = (ui.available_width() - 18.0) / 4.0;
            ui.horizontal(|ui| {
                if choice_button(ui, "SA+NSA", self.sel_nr == Some(NrMode::SaAndNsa), w, 44.0) {
                    self.sel_nr = Some(NrMode::SaAndNsa);
                }
                if choice_button(ui, tr(lang, "仅 SA", "SA Only"), self.sel_nr == Some(NrMode::SaOnly), w, 44.0) {
                    self.sel_nr = Some(NrMode::SaOnly);
                }
                if choice_button(ui, tr(lang, "仅 NSA", "NSA Only"), self.sel_nr == Some(NrMode::NsaOnly), w, 44.0) {
                    self.sel_nr = Some(NrMode::NsaOnly);
                }
                if choice_button(ui, tr(lang, "不改动", "Unchanged"), self.sel_nr.is_none(), w, 44.0) {
                    self.sel_nr = None;
                }
            });
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, tr(lang, "语音域偏好", "VOICE DOMAIN"));
            let w = (ui.available_width() - 18.0) / 4.0;
            ui.horizontal(|ui| {
                for (val, zh, en) in [
                    (nas::VOICE_PS_PREFERRED, "PS 优先", "PS Pref"),
                    (nas::VOICE_PS_ONLY, "仅 PS", "PS Only"),
                    (nas::VOICE_CS_PREFERRED, "CS 优先", "CS Pref"),
                    (nas::VOICE_CS_ONLY, "仅 CS", "CS Only"),
                ] {
                    if choice_button(ui, tr(lang, zh, en), self.sel_voice == val, w, 44.0) {
                        self.sel_voice = val;
                    }
                }
            });
            ui.add_space(6.0);
            section_title(ui, tr(lang, "服务域偏好", "SERVICE DOMAIN"));
            let w3 = (ui.available_width() - 12.0) / 3.0;
            ui.horizontal(|ui| {
                for (val, zh, en) in [
                    (nas::SERVICE_DOMAIN_CS_PS, "CS + PS", "CS + PS"),
                    (nas::SERVICE_DOMAIN_PS_ONLY, "仅 PS", "PS Only"),
                    (nas::SERVICE_DOMAIN_CS_ONLY, "仅 CS", "CS Only"),
                ] {
                    if choice_button(ui, tr(lang, zh, en), self.sel_domain == val, w3, 44.0) {
                        self.sel_domain = val;
                    }
                }
            });
            ui.add_space(6.0);
            section_title(ui, tr(lang, "使用倾向", "USAGE SETTING"));
            let w2 = (ui.available_width() - 6.0) / 2.0;
            ui.horizontal(|ui| {
                if choice_button(ui, tr(lang, "数据优先", "Data Centric"), self.sel_usage == nas::USAGE_DATA_CENTRIC, w2, 44.0) {
                    self.sel_usage = nas::USAGE_DATA_CENTRIC;
                }
                if choice_button(ui, tr(lang, "语音优先", "Voice Centric"), self.sel_usage == nas::USAGE_VOICE_CENTRIC, w2, 44.0) {
                    self.sel_usage = nas::USAGE_VOICE_CENTRIC;
                }
            });
        });

        ui.add_space(8.0);
        self.ui_duration_toggle(ui);
        ui.add_space(8.0);

        let full_w = ui.available_width();
        if touch_button(
            ui,
            tr(lang, "应用制式 / NR / 域设置", "APPLY RAT / NR / DOMAIN SETTINGS"),
            ACCENT_ACTIVE,
            full_w,
            52.0,
        ) && !self.busy
        {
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
                        if sa_base.is_empty() {
                            self.set_err(tr(
                                lang,
                                "请先读取硬件频段能力后再切换仅 SA",
                                "Read HW Caps first before switching to SA Only",
                            ));
                            return;
                        }
                        update.nr5g_sa_band_pref = Some(bands_to_mask_words::<8>(&sa_base));
                        update.nr5g_nsa_band_pref = Some([0; 8]);
                    }
                    NrMode::NsaOnly => {
                        if nsa_base.is_empty() {
                            self.set_err(tr(
                                lang,
                                "请先读取硬件频段能力后再切换仅 NSA",
                                "Read HW Caps first before switching to NSA Only",
                            ));
                            return;
                        }
                        update.nr5g_sa_band_pref = Some([0; 8]);
                        update.nr5g_nsa_band_pref = Some(bands_to_mask_words::<8>(&nsa_base));
                    }
                }
            }
            self.send_cmd(WorkerCmd::ApplyUpdate {
                label: tr_rat_preset(lang, self.sel_rat).to_owned(),
                update,
            });
        }

        if let Some(ref p) = self.prefs {
            ui.add_space(8.0);
            card(ui, |ui| {
                section_title(ui, tr(lang, "当前基带偏好", "CURRENT MODEM PREFERENCES"));
                kv_row(ui, tr(lang, "制式偏好", "Mode Pref"), &p.mode_description());
                kv_row(ui, tr(lang, "NR 模式", "NR Mode"), tr_nr_mode_desc(lang, p));
                kv_row(ui, tr(lang, "语音域", "Voice Domain"), tr_voice_domain(lang, p.voice_domain));
                kv_row(ui, tr(lang, "服务域", "Service Domain"), tr_service_domain(lang, p.service_domain));
                kv_row(ui, tr(lang, "使用倾向", "Usage Setting"), tr_usage(lang, p.usage_setting));
            });
        }
    }

    fn ui_bands(&mut self, ui: &mut egui::Ui) {
        let lang = self.lang;
        ui.horizontal(|ui| {
            let w = (ui.available_width() - 6.0) / 2.0;
            if touch_button(ui, tr(lang, "读取硬件频段", "Read HW Caps"), ACCENT_ACTIVE, w, 46.0) && !self.busy {
                self.send_cmd(WorkerCmd::LoadCapsAndPrefs);
            }
            if touch_button(
                ui,
                tr(lang, "恢复硬件默认", "Restore HW Defaults"),
                Color32::from_rgb(108, 72, 32),
                w,
                46.0,
            ) && !self.busy
            {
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
                if ui.button(tr(lang, "全选", "Select All")).clicked() {
                    let set = self.active_band_set_mut();
                    for &b in &available {
                        set.insert(b);
                    }
                    self.confirm_empty_band_lock = false;
                }
                if ui.button(tr(lang, "清空", "Clear")).clicked() {
                    self.active_band_set_mut().clear();
                }
                ui.checkbox(&mut self.show_common_bands, tr(lang, "显示常用列表", "Show Common List"));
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
                RichText::new(tr(
                    lang,
                    "所有 LTE/NR 频段均为空！再次点击“应用”以确认。",
                    "All LTE/NR bands are empty! Tap Apply again to confirm.",
                ))
                .color(ERR_COLOR),
            );
        }

        let full_w = ui.available_width();
        if touch_button(ui, tr(lang, "应用锁频", "APPLY BAND LOCK"), ACCENT_ACTIVE, full_w, 52.0) && !self.busy {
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
            let label = match lang {
                Lang::Zh => format!("锁频 ({} LTE, {} SA, {} NSA)", lte.len(), sa.len(), nsa.len()),
                Lang::En => format!("Band lock ({} LTE, {} SA, {} NSA)", lte.len(), sa.len(), nsa.len()),
            };
            self.send_cmd(WorkerCmd::ApplyUpdate { label, update });
        }

        ui.add_space(10.0);
        self.ui_cell_lock_card(ui);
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
        let lang = self.lang;
        card(ui, |ui| {
            section_title(ui, tr(lang, "快捷指令预设", "QUICK PRESETS"));
            ui.horizontal_wrapped(|ui| {
                for (label, svc, msg, tlvs) in [
                    ("Serving", "0x03", "0x0024", ""),
                    ("SysInfo", "0x03", "0x004d", ""),
                    ("RFBand", "0x03", "0x0031", ""),
                    ("CA Info", "0x03", "0x00ac", ""),
                    ("NR ARFCN", "0x03", "0x00d2", ""),
                    ("WDS Set", "0x01", "0x002d", ""),
                    ("WDS Rate", "0x01", "0x0023", ""),
                    ("WDS Brer", "0x01", "0x0044", ""),
                    ("ProfLst", "0x01", "0x002a", "0x10:00"),
                    ("ProfSet", "0x01", "0x002b", "0x01:0001"),
                    ("DefProf", "0x01", "0x0049", "0x01:0000"),
                    ("QoS Sub?", "0x04", "0x002e", ""),
                    ("QoS Stat", "0x04", "0x0027", ""),
                    ("Signal", "0x03", "0x004f", ""),
                    ("CellLoc", "0x03", "0x0043", ""),
                    ("LTE Lock?", "0x03", "0x00d7", ""),
                    ("NR Lock?", "0x03", "0x010f", ""),
                    ("GetSSP", "0x03", "0x0034", ""),
                    ("DMS Mfr", "0x02", "0x0021", ""),
                    ("DMS Mod", "0x02", "0x0022", ""),
                    ("DMS Rev", "0x02", "0x0023", ""),
                    ("DMS SW", "0x02", "0x0051", ""),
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
            ui.horizontal_wrapped(|ui| {
                ui.label(RichText::new(tr(lang, "快捷服务:", "Svc:")).size(12.0).color(TEXT_DIM));
                for (label, code) in [
                    ("WDS", "0x01"),
                    ("DMS", "0x02"),
                    ("NAS", "0x03"),
                    ("QOS", "0x04"),
                    ("VOICE", "0x09"),
                    ("UIM", "0x0b"),
                ] {
                    let on = self.raw_svc.trim().eq_ignore_ascii_case(code);
                    if choice_button(ui, label, on, 54.0, 30.0) {
                        self.raw_svc = code.to_owned();
                    }
                }
            });
            ui.add_space(4.0);
            ui.horizontal(|ui| {
                ui.label(tr(lang, "服务:", "Service:"));
                ui.add(egui::TextEdit::singleline(&mut self.raw_svc).desired_width(64.0));
                ui.label(tr(lang, "消息:", "Msg ID:"));
                ui.add(egui::TextEdit::singleline(&mut self.raw_msg).desired_width(80.0));
                ui.label(tr(lang, "超时ms:", "Timeout ms:"));
                ui.add(egui::TextEdit::singleline(&mut self.raw_timeout_ms).desired_width(64.0));
            });
            ui.add_space(6.0);
            ui.label(
                RichText::new(tr(
                    lang,
                    "TLV 参数 (tag:hex 或原始 wire 十六进制):",
                    "TLVs (tag:hex pairs or raw wire hex):",
                ))
                .size(12.0)
                .color(TEXT_DIM),
            );
            ui.add(
                egui::TextEdit::multiline(&mut self.raw_tlvs)
                    .desired_rows(2)
                    .desired_width(f32::INFINITY)
                    .font(egui::TextStyle::Monospace),
            );
            ui.add_space(6.0);
            let w = ui.available_width();
            if touch_button(ui, tr(lang, "发送 Raw QMI", "SEND RAW QMI"), ACCENT_ACTIVE, w, 48.0) && !self.busy {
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
                    Err(e) => self.set_err(match lang {
                        Lang::Zh => format!("输入错误: {e}"),
                        Lang::En => format!("Input error: {e}"),
                    }),
                }
            }
        });

        ui.add_space(8.0);
        card(ui, |ui| {
            section_title(ui, tr(lang, "解码响应", "DECODED RESPONSE"));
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
        } else if self.tab == Tab::Live && self.diag_monitor.snapshot().connected {
            ctx.request_repaint_after(Duration::from_secs(1));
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
    if val.len() > 26 || ui.available_width() < 340.0 {
        ui.vertical(|ui| {
            ui.spacing_mut().item_spacing.y = 1.0;
            ui.label(RichText::new(format!("{key}:")).size(11.5).color(TEXT_DIM));
            ui.add(
                egui::Label::new(RichText::new(val).size(12.5).color(Color32::WHITE)).wrap(),
            );
        });
    } else {
        ui.horizontal(|ui| {
            ui.label(RichText::new(format!("{key}:")).size(12.5).color(TEXT_DIM));
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                ui.add(
                    egui::Label::new(RichText::new(val).size(12.5).color(Color32::WHITE)).wrap(),
                );
            });
        });
    }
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
    let stroke = Stroke::new(
        if selected { 2.0_f32 } else { 1.0_f32 },
        if selected { ACCENT } else { CARD_BORDER },
    );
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_fc_match_output_and_rejects_non_zh_fallback() {
        let ok = "/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc\n2\nen|ja|ko|zh-cn|zh-tw\n";
        assert_eq!(
            parse_fc_match_output(ok),
            Some((PathBuf::from("/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc"), 2))
        );

        let ok_zh = "/usr/share/fonts/noto/NotoSansSC-Regular.otf\n0\nzh\n";
        assert_eq!(
            parse_fc_match_output(ok_zh),
            Some((PathBuf::from("/usr/share/fonts/noto/NotoSansSC-Regular.otf"), 0))
        );

        // Latin-only fallback must NOT enable Chinese mode.
        let fallback = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf\n0\nen|fr|de\n";
        assert_eq!(parse_fc_match_output(fallback), None);

        // Unsupported extension or empty file must be rejected.
        let bad_ext = "/usr/share/fonts/foo.woff2\n0\nzh-cn\n";
        assert_eq!(parse_fc_match_output(bad_ext), None);
        assert_eq!(parse_fc_match_output(""), None);
    }

    #[test]
    fn keypad_input_respects_max_len_del_and_clear() {
        let mut buf = String::new();
        for d in ["6", "3", "3", "9", "8", "4", "1", "9"] {
            apply_keypad_action(&mut buf, d, NumField::Arfcn.max_len());
        }
        assert_eq!(buf, "6339841");
        apply_keypad_action(&mut buf, "DEL", NumField::Arfcn.max_len());
        assert_eq!(buf, "633984");
        apply_keypad_action(&mut buf, "x", NumField::Arfcn.max_len());
        assert_eq!(buf, "633984");
        apply_keypad_action(&mut buf, "CLR", NumField::Arfcn.max_len());
        assert!(buf.is_empty());
    }

    #[test]
    fn translation_helpers_switch_cleanly() {
        assert_eq!(tr(Lang::Zh, "实时", "Live"), "实时");
        assert_eq!(tr(Lang::En, "实时", "Live"), "Live");
        assert_eq!(tr_scell_state(Lang::Zh, nas::SCELL_STATE_ACTIVATED), "已激活");
        assert_eq!(tr_scell_state(Lang::En, nas::SCELL_STATE_ACTIVATED), "Activated");
    }
}
