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
    bands_to_mask_words, dl_bandwidth_name, rat_mode, COMMON_LTE_BANDS, COMMON_NR_BANDS, NrMode,
    RatPreset,
};
use bixi_qmi_menu::diag::{DiagMonitor, NrNeighborCell};
use bixi_qmi_menu::dms::BandCapabilities;
use bixi_qmi_menu::modem::{self, diag_default_path, format_snapshot, ModemSession, NetworkSnapshot};
use bixi_qmi_menu::nas::{self, Nr5gState, SelectionPreferences, SelectionUpdate};
use bixi_qmi_menu::qmi::{format_raw_response, parse_num_u16, parse_num_u32, parse_tlv_spec};
use bixi_qmi_menu::wds;

// Material Design 3 Dark Tonal Palette
const BG_DARK: Color32 = Color32::from_rgb(0x11, 0x13, 0x18);              // Surface
const CARD_BG: Color32 = Color32::from_rgb(0x1D, 0x20, 0x26);              // Surface Container
const TILE_BG: Color32 = Color32::from_rgb(0x28, 0x2A, 0x30);              // Surface Container High
const CARD_BORDER: Color32 = Color32::from_rgb(0x3C, 0x40, 0x48);          // Outline Variant
const ACCENT: Color32 = Color32::from_rgb(0xA8, 0xC7, 0xFA);               // Primary
const ACCENT_ACTIVE: Color32 = Color32::from_rgb(0x08, 0x42, 0xA0);        // Primary Container
const ON_PRIMARY_CONTAINER: Color32 = Color32::from_rgb(0xD3, 0xE3, 0xFD); // On Primary Container
const ON_PRIMARY: Color32 = Color32::from_rgb(0x06, 0x2E, 0x6F);           // On Primary
const WARN_COLOR: Color32 = Color32::from_rgb(0xFD, 0xD6, 0x63);           // Warning
const ERR_COLOR: Color32 = Color32::from_rgb(0xF2, 0xB8, 0xB5);            // Error
const OK_COLOR: Color32 = Color32::from_rgb(0x81, 0xC9, 0x95);             // Tertiary / Green
const BTN_IDLE: Color32 = Color32::from_rgb(0x28, 0x2A, 0x30);             // Surface Container High
const TEXT_PRIMARY: Color32 = Color32::from_rgb(0xE2, 0xE2, 0xE9);         // On Surface
const TEXT_DIM: Color32 = Color32::from_rgb(0xC4, 0xC7, 0xD0);             // On Surface Variant
const TEXT_MUTED: Color32 = Color32::from_rgb(0x8E, 0x91, 0x99);           // Secondary Muted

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
    SetSimSlot(u8),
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
        mismatches: Vec<String>,
        readback: Option<SelectionPreferences>,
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

fn spawn_worker(cmd_rx: Receiver<WorkerCmd>, ev_tx: Sender<WorkerEvent>, initial_slot: u8) {
    thread::spawn(move || {
        let mut session: Option<ModemSession> = None;
        let mut active_slot: u8 = if initial_slot == 2 { 2 } else { 1 };
        fn ensure_session(s: &mut Option<ModemSession>, slot: u8) -> Result<&ModemSession, bixi_qmi_menu::qmi::Error> {
            if s.as_ref().is_none_or(|cur| cur.sim_slot() != slot) {
                *s = Some(ModemSession::connect_for_slot(slot)?);
            }
            Ok(s.as_ref().unwrap())
        }

        while let Ok(cmd) = cmd_rx.recv() {
            match cmd {
                WorkerCmd::SetSimSlot(slot) => {
                    active_slot = if slot == 2 { 2 } else { 1 };
                    let raw = match session.as_mut() {
                        Some(s) => s.set_sim_slot(active_slot).and_then(|()| s.query_snapshot()),
                        None => ensure_session(&mut session, active_slot).and_then(|s| s.query_snapshot()),
                    };
                    if let Err(ref e) = raw {
                        if e.is_transport_error() {
                            session = None;
                        }
                    }
                    let _ = ev_tx.send(WorkerEvent::Snapshot(raw.map_err(|e| e.to_string())));
                }
                WorkerCmd::RefreshSnapshot => {
                    let raw = ensure_session(&mut session, active_slot).and_then(|s| s.query_snapshot());
                    if let Err(ref e) = raw {
                        if e.is_transport_error() {
                            session = None;
                        }
                    }
                    let _ = ev_tx.send(WorkerEvent::Snapshot(raw.map_err(|e| e.to_string())));
                }
                WorkerCmd::LoadCapsAndPrefs => {
                    let (caps, prefs) = match ensure_session(&mut session, active_slot) {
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
                    let (result, mismatches, readback) = match ensure_session(&mut session, active_slot) {
                        Ok(s) => match s.apply_update(&update) {
                            Ok(()) => {
                                let rb = s.query_prefs().ok();
                                let mm = rb
                                    .as_ref()
                                    .map(|actual| check_update_readback(&update, actual))
                                    .unwrap_or_default();
                                (Ok(()), mm, rb)
                            }
                            Err(e) => {
                                if e.is_transport_error() {
                                    session = None;
                                }
                                (Err(e.to_string()), Vec::new(), None)
                            }
                        },
                        Err(e) => {
                            if e.is_transport_error() {
                                session = None;
                            }
                            (Err(e.to_string()), Vec::new(), None)
                        }
                    };
                    let _ = ev_tx.send(WorkerEvent::Applied {
                        label,
                        result,
                        mismatches,
                        readback,
                    });
                }
                WorkerCmd::RestoreDefaults { permanent } => {
                    let raw = ensure_session(&mut session, active_slot).and_then(|s| s.restore_defaults(permanent));
                    if let Err(ref e) = raw {
                        if e.is_transport_error() {
                            session = None;
                        }
                    }
                    let _ = ev_tx.send(WorkerEvent::Restored(raw.map_err(|e| e.to_string())));
                }
                WorkerCmd::QueryCellLocks => {
                    let (lte, nr) = match ensure_session(&mut session, active_slot) {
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
                    let raw = ensure_session(&mut session, active_slot).and_then(|s| {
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
                    let raw = ensure_session(&mut session, active_slot).and_then(|s| {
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
                    let raw = ensure_session(&mut session, active_slot).and_then(|s| {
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
                    let raw = ensure_session(&mut session, active_slot).and_then(|s| {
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
    sim_slot: u8,
    busy: bool,
    connected: bool,
    status_msg: String,
    status_is_err: bool,
    auto_refresh: AutoRefresh,
    last_refresh: Instant,

    snapshot: Option<NetworkSnapshot>,
    cell_loc_cached: bool,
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
    fn new(cc: &eframe::CreationContext<'_>, initial_sim_slot: u8) -> Self {
        let cjk_font = install_cjk_font(&cc.egui_ctx);
        let has_cjk_font = cjk_font.is_some();
        let lang = if has_cjk_font { Lang::Zh } else { Lang::En };
        configure_theme(&cc.egui_ctx);

        let sim_slot = if initial_sim_slot == 2 { 2 } else { 1 };
        let (cmd_tx, cmd_rx) = mpsc::channel();
        let (ev_tx, ev_rx) = mpsc::channel();
        spawn_worker(cmd_rx, ev_tx, sim_slot);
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
            sim_slot,
            busy: false,
            connected: false,
            status_msg,
            status_is_err: false,
            auto_refresh: AutoRefresh::Off,
            last_refresh: Instant::now(),
            snapshot: None,
            cell_loc_cached: false,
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

    fn switch_sim_slot(&mut self, slot: u8) {
        let target = if slot == 2 { 2 } else { 1 };
        if target == self.sim_slot {
            return;
        }
        self.sim_slot = target;
        self.snapshot = None;
        self.cell_loc_cached = false;
        self.prefs = None;
        self.caps = None;
        self.sel_lte_bands.clear();
        self.sel_nr_sa_bands.clear();
        self.sel_nr_nsa_bands.clear();
        self.lte_cell_lock = None;
        self.nr_cell_lock = None;
        self.pending_quick_lock = None;
        self.confirm_empty_band_lock = false;
        let lang = self.lang;
        self.set_ok(match lang {
            Lang::Zh => format!("正在切换到 SIM {target}..."),
            Lang::En => format!("Switching to SIM {target}..."),
        });
        self.send_cmd(WorkerCmd::SetSimSlot(target));
        if matches!(self.tab, Tab::Mode | Tab::Bands) {
            self.send_cmd(WorkerCmd::LoadCapsAndPrefs);
        }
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
                WorkerEvent::Snapshot(Ok(mut snap)) => {
                    self.connected = true;
                    if let Some(ref p) = snap.prefs {
                        let cloned = p.clone();
                        if self.prefs.is_none() {
                            self.sync_selections_from_prefs(&cloned);
                        }
                        self.prefs = Some(cloned);
                    }
                    let mut used_cache = false;
                    if snap.serving.registration == 1 && snap.serving.mcc.is_some() {
                        let no_net = snap.warnings.iter().any(|w| {
                            w.contains("NoNetworkFound") || w.contains("0x000d")
                        });
                        if let Some(ref prev) = self.snapshot {
                            let same_plmn = prev.serving.mcc == snap.serving.mcc
                                && prev.serving.mnc == snap.serving.mnc;
                            if same_plmn && (no_net || snap.cell_location.is_none()) {
                                if snap.cell_location.is_none() && prev.cell_location.is_some() {
                                    snap.cell_location = prev.cell_location.clone();
                                    used_cache = true;
                                }
                                if snap.arfcn_list.is_none() && prev.arfcn_list.is_some() {
                                    snap.arfcn_list = prev.arfcn_list.clone();
                                    used_cache = true;
                                }
                            }
                        }
                    }
                    self.cell_loc_cached = used_cache;
                    let fb = snap.effective_cell_summary();
                    let has_cell_fallback = fb.arfcn.is_some() || fb.tac.is_some() || fb.cell_id.is_some();
                    let actionable_warns = snap
                        .warnings
                        .iter()
                        .filter(|w| {
                            let is_idle_0043 = snap.serving.registration == 1
                                && has_cell_fallback
                                && w.contains("NAS cell location")
                                && (w.contains("NoNetworkFound") || w.contains("0x000d"));
                            !is_idle_0043
                        })
                        .count();
                    self.snapshot = Some(snap);
                    let ts = format_hms_local();
                    if actionable_warns > 0 {
                        self.set_ok(match lang {
                            Lang::Zh => format!("实时网络已更新  {ts}（{actionable_warns} 条提示）"),
                            Lang::En => format!("Live updated  {ts} ({actionable_warns} notice(s))"),
                        });
                    } else {
                        self.set_ok(match lang {
                            Lang::Zh => format!("实时网络已更新  {ts}"),
                            Lang::En => format!("Live updated  {ts}"),
                        });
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
                WorkerEvent::Applied {
                    label,
                    result,
                    mismatches,
                    readback,
                } => match result {
                    Ok(()) => {
                        self.connected = true;
                        if let Some(actual) = readback {
                            self.prefs = Some(actual);
                        }
                        if mismatches.is_empty() {
                            self.set_ok(match lang {
                                Lang::Zh => format!("已应用并校验: {label}"),
                                Lang::En => format!("Applied & verified: {label}"),
                            });
                        } else {
                            let detail = mismatches.join(", ");
                            self.set_err(match lang {
                                Lang::Zh => format!("基带回读与勾选不一致 ({label}): {detail}"),
                                Lang::En => format!("Read-back mismatch ({label}): {detail}"),
                            });
                        }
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
                    let slot = self.sim_slot;
                    self.set_ok(match lang {
                        Lang::Zh => format!("SIM {slot}: 已恢复硬件默认频段与自动模式"),
                        Lang::En => format!("SIM {slot}: Restored hardware default bands & Auto RAT"),
                    });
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
                RichText::new(tr(lang, "QMI 信号与频段", "BIXI QMI"))
                    .size(19.0)
                    .strong()
                    .color(TEXT_PRIMARY),
            );
            ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                let toggle_label = match lang {
                    Lang::Zh => "EN",
                    Lang::En => if self.has_cjk_font { "中文" } else { "EN" },
                };
                let toggle_btn = egui::Button::new(
                    RichText::new(toggle_label)
                        .size(12.0)
                        .strong()
                        .color(if self.has_cjk_font { TEXT_PRIMARY } else { TEXT_MUTED }),
                )
                .fill(TILE_BG)
                .stroke(Stroke::new(1.0_f32, CARD_BORDER))
                .corner_radius(CornerRadius::same(24))
                .min_size(Vec2::new(46.0, 28.0));
                let resp = ui.add_enabled(self.has_cjk_font, toggle_btn);
                if resp.clicked() {
                    self.lang = match self.lang {
                        Lang::Zh => Lang::En,
                        Lang::En => Lang::Zh,
                    };
                }

                let (pill_text, pill_color) = if self.busy {
                    (tr(lang, "刷新中", "Syncing"), WARN_COLOR)
                } else if self.connected {
                    (tr(lang, "已连接", "Connected"), OK_COLOR)
                } else {
                    (tr(lang, "未连接", "Offline"), ERR_COLOR)
                };
                egui::Frame::new()
                    .fill(pill_color.linear_multiply(0.14))
                    .stroke(Stroke::new(1.0_f32, pill_color.linear_multiply(0.45)))
                    .corner_radius(CornerRadius::same(24))
                    .inner_margin(egui::Margin::symmetric(10, 4))
                    .show(ui, |ui| {
                        ui.horizontal(|ui| {
                            ui.spacing_mut().item_spacing.x = 5.0;
                            let (rect, _) = ui.allocate_exact_size(Vec2::splat(7.0), egui::Sense::hover());
                            ui.painter().circle_filled(rect.center(), 3.5, pill_color);
                            ui.label(RichText::new(pill_text).size(11.5).strong().color(pill_color));
                        });
                    });
            });
        });
        ui.add_space(10.0);
        let lang = self.lang;
        let tabs = [
            (Tab::Live, tr(lang, "实时", "Live")),
            (Tab::Mode, tr(lang, "制式", "Mode")),
            (Tab::Bands, tr(lang, "频段", "Bands")),
            (Tab::Raw, "Raw"),
        ];
        let active_idx = tabs.iter().position(|(t, _)| *t == self.tab).unwrap_or(0);
        let labels: Vec<&str> = tabs.iter().map(|(_, l)| *l).collect();
        if let Some(new_idx) = m3_segmented_bar(ui, &labels, active_idx, 40.0) {
            let tab = tabs[new_idx].0;
            self.tab = tab;
            if matches!(tab, Tab::Bands | Tab::Mode) && !self.busy {
                if self.caps.is_none() {
                    self.send_cmd(WorkerCmd::LoadCapsAndPrefs);
                } else if tab == Tab::Bands && self.lte_cell_lock.is_none() && self.nr_cell_lock.is_none() {
                    self.send_cmd(WorkerCmd::QueryCellLocks);
                }
            }
        }
        ui.add_space(6.0);
        let sim_labels = ["SIM 1", "SIM 2"];
        if let Some(new_sim) = m3_segmented_bar(ui, &sim_labels, usize::from(self.sim_slot == 2), 34.0) {
            self.switch_sim_slot((new_sim + 1) as u8);
        }
    }

    fn ui_live(&mut self, ui: &mut egui::Ui, card_w: f32) {
        let lang = self.lang;
        let inner_w = compute_card_inner_w(card_w);
        ui.horizontal(|ui| {
            ui.spacing_mut().item_spacing.x = 8.0;
            let w = compute_tile_w(card_w, 3, 8.0);
            if m3_tonal_button(ui, tr(lang, "刷新", "Refresh"), true, w, 40.0) && !self.busy {
                self.send_cmd(WorkerCmd::RefreshSnapshot);
            }
            let auto_active = self.auto_refresh != AutoRefresh::Off;
            if m3_tonal_button(ui, self.auto_refresh.label(lang), auto_active, w, 40.0) {
                self.auto_refresh = self.auto_refresh.next();
                self.last_refresh = Instant::now();
            }
            if m3_tonal_button(ui, tr(lang, "保存", "Save"), false, w, 40.0) {
                self.save_diag();
            }
        });
        ui.add_space(12.0);

        let Some(snap) = self.snapshot.clone() else {
            card(ui, card_w, |ui| {
                ui.label(
                    RichText::new(tr(lang, "暂无实时数据", "No live data yet"))
                        .size(15.0)
                        .strong()
                        .color(TEXT_PRIMARY),
                );
                ui.add_space(4.0);
                ui.label(
                    RichText::new(tr(
                        lang,
                        "请确认 QRTR/基带已就绪，然后点击刷新。",
                        "Ensure QRTR/modem is active and tap Refresh.",
                    ))
                    .size(12.5)
                    .color(TEXT_MUTED),
                );
            });
            return;
        };

        let (tech, nr_state) = snap.effective_tech();
        let ca_summary = nas::summarize_carriers(&snap.rf_bands);

        // 1) M3 Hero Summary Card: headline + 3-column RF signal metric tiles
        card(ui, card_w, |ui| {
            let mode_tag = format_mode_tag(tech, nr_state, &snap.serving.radios, &snap.rf_bands);
            let band_short = snap.rf_bands.first().map(|b| {
                b.band_name
                    .trim_start_matches("NR ")
                    .trim_start_matches("LTE ")
                    .to_owned()
            });
            let apn_short = snap.wds_info.as_ref().and_then(|w| w.apn.as_deref()).map(|a| a.to_ascii_uppercase());
            let mut hero_parts = vec![mode_tag.to_owned()];
            if let Some(ref b) = band_short {
                hero_parts.push(b.clone());
            }
            if let Some(ref a) = apn_short {
                hero_parts.push(a.clone());
            }

            let badge = if snap.serving.roaming == Some(true) {
                Some((tr(lang, "漫游", "Roam").to_owned(), WARN_COLOR))
            } else {
                snap.signal.as_ref().and_then(|s| s.percent()).map(|pct| {
                    let c = if pct >= 60 { OK_COLOR } else if pct >= 30 { WARN_COLOR } else { ERR_COLOR };
                    (format!("{pct}%"), c)
                })
            };
            let head_w = (inner_w - 72.0).max(100.0);
            ui.horizontal(|ui| {
                ui.spacing_mut().item_spacing.x = 8.0;
                ui.allocate_ui_with_layout(
                    Vec2::new(head_w, 0.0),
                    egui::Layout::top_down(egui::Align::LEFT),
                    |ui| {
                        ui.set_min_width(head_w);
                        ui.set_max_width(head_w);
                        ui.spacing_mut().item_spacing.y = 2.0;
                        ui.add(
                            egui::Label::new(
                                RichText::new(hero_parts.join(" · "))
                                    .size(21.0)
                                    .strong()
                                    .color(if tech == nas::Technology::G5 { ACCENT } else { TEXT_PRIMARY }),
                            )
                            .wrap(),
                        );
                        let op = snap
                            .serving
                            .operator_name
                            .as_deref()
                            .unwrap_or(tr(lang, "无运营商", "No Operator"));
                        let plmn = match (snap.serving.mcc, snap.serving.mnc) {
                            (Some(c), Some(n)) => format!("{c:03}-{n:02}"),
                            _ => "-".to_owned(),
                        };
                        let reg = tr_registration(lang, snap.serving.registration);
                        let subtitle = if nr_state == Nr5gState::Serving {
                            format!("{op} · {plmn} · {reg}")
                        } else {
                            format!("{op} · {plmn} · {reg} · {}", tr_nr_short(lang, nr_state))
                        };
                        ui.add(
                            egui::Label::new(RichText::new(subtitle).size(12.5).color(TEXT_DIM))
                                .wrap(),
                        );
                    },
                );
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Min), |ui| {
                    ui.vertical(|ui| {
                        ui.spacing_mut().item_spacing.y = 4.0;
                        let sim_col = if snap.sim_slot == 2 { WARN_COLOR } else { ACCENT };
                        m3_badge(ui, &format!("SIM {}", snap.sim_slot), sim_col);
                        if let Some((b_txt, b_col)) = badge {
                            m3_badge(ui, &b_txt, b_col);
                        }
                    });
                });
            });

            // 3 equal-width M3 RF Signal Metric Tiles (RSRP / RSRQ / SINR)
            ui.add_space(12.0);
            let (rsrp_val, rsrp_frac, rsrp_col, rsrq_val, rsrq_frac, rsrq_col, sinr_val, sinr_frac, sinr_col) =
                extract_hero_rf(&snap);
            let tw = compute_tile_w(inner_w, 3, 8.0);
            ui.horizontal_top(|ui| {
                ui.spacing_mut().item_spacing.x = 8.0;
                m3_metric_tile(ui, "RSRP", &rsrp_val, "dBm", Some((rsrp_frac, rsrp_col)), tw);
                m3_metric_tile(ui, "RSRQ", &rsrq_val, "dB", Some((rsrq_frac, rsrq_col)), tw);
                m3_metric_tile(ui, "SINR", &sinr_val, "dB", Some((sinr_frac, sinr_col)), tw);
            });
        });

        // 2) Cell & Carriers Card (2-column Metric Grid, no raw hex protocol tags)
        ui.add_space(12.0);
        card(ui, card_w, |ui| {
            let cell_sum = snap.effective_cell_summary();
            let cell_title = if self.cell_loc_cached {
                tr(lang, "小区与载波 · 缓存", "Cell & Carriers · cached")
            } else {
                tr(lang, "小区与载波", "Cell & Carriers")
            };
            section_title(ui, cell_title);
            let pci_s = cell_sum.pci.map_or("-".to_owned(), |v| v.to_string());
            let arfcn_s = cell_sum.arfcn.map_or("-".to_owned(), |v| v.to_string());
            let tac_s = cell_sum.tac.map_or("-".to_owned(), |v| v.to_string());
            let cid_s = cell_sum.cell_id.map_or("-".to_owned(), |v| format!("{v:#x}"));
            let rrc_s = snap
                .arfcn_list
                .as_ref()
                .and_then(|a| a.nr_rrc)
                .map(|r| tr_nr_rrc(lang, r).to_owned())
                .or_else(|| {
                    snap.arfcn_list
                        .as_ref()
                        .and_then(|a| a.lte_rrc)
                        .map(|r| nas::lte_rrc_state_name(r).to_owned())
                })
                .unwrap_or_else(|| "-".to_owned());
            let carriers = snap.effective_carriers();
            let ca_s = if let Some(nr_cc) = snap.arfcn_list.as_ref().map(|a| a.nr_ca_count()).filter(|&n| n >= 2) {
                match lang {
                    Lang::Zh => format!("NR-CA {nr_cc} 载波"),
                    Lang::En => format!("NR-CA {nr_cc} CC"),
                }
            } else if ca_summary.count > 0 || !carriers.is_empty() {
                let cnt = ca_summary.count.max(carriers.len());
                let bw_txt = if ca_summary.known_bw_count > 0 {
                    if (ca_summary.total_mhz - ca_summary.total_mhz.round()).abs() < 0.05 {
                        format!(" · {:.0} MHz", ca_summary.total_mhz)
                    } else {
                        format!(" · {:.1} MHz", ca_summary.total_mhz)
                    }
                } else {
                    String::new()
                };
                match lang {
                    Lang::Zh => format!("{cnt} 载波{bw_txt}"),
                    Lang::En => format!("{cnt} CC{bw_txt}"),
                }
            } else {
                "-".to_owned()
            };

            let gw = compute_tile_w(inner_w, 2, 8.0);
            ui.horizontal_top(|ui| {
                ui.spacing_mut().item_spacing.x = 8.0;
                m3_grid_cell(ui, "PCI", &pci_s, gw);
                m3_grid_cell(ui, "ARFCN", &arfcn_s, gw);
            });
            ui.add_space(6.0);
            ui.horizontal_top(|ui| {
                ui.spacing_mut().item_spacing.x = 8.0;
                m3_grid_cell(ui, "TAC", &tac_s, gw);
                m3_grid_cell(ui, "Cell ID", &cid_s, gw);
            });
            ui.add_space(6.0);
            ui.horizontal_top(|ui| {
                ui.spacing_mut().item_spacing.x = 8.0;
                m3_grid_cell(ui, tr(lang, "RRC 状态", "RRC State"), &rrc_s, gw);
                m3_grid_cell(ui, tr(lang, "CA 载波", "Carriers"), &ca_s, gw);
            });

            if !carriers.is_empty() {
                ui.add_space(10.0);
                for row in &carriers {
                    m3_carrier_row(ui, row, inner_w);
                    ui.add_space(6.0);
                }
            }
        });

        // 3) Neighbor Cells Card (compact, clean, no protocol clutter)
        ui.add_space(12.0);
        let ds = self.diag_monitor.snapshot();
        card(ui, card_w, |ui| {
            section_title(ui, tr(lang, "邻区信息", "Neighbor Cells"));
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
            let nr_diag_count = ds.nr_neighbors.len();

            let summary = match lang {
                Lang::Zh => format!(
                    "LTE 同频 {intra_count} · 异频 {inter_count} · NR 小区 {nr_diag_count} · NR 频点 {nr_count}"
                ),
                Lang::En => format!(
                    "LTE intra {intra_count} · inter {inter_count} · NR cells {nr_diag_count} · NR ARFCN {nr_count}"
                ),
            };
            ui.add(egui::Label::new(RichText::new(summary).size(12.0).color(TEXT_DIM)).wrap());

            ui.add_space(6.0);
            let toggle_label = if self.diag_monitor.is_enabled() {
                tr(lang, "停止 DIAG 监听 (QRTR 4097)", "Stop DIAG Listener (QRTR 4097)")
            } else {
                tr(
                    lang,
                    "开启 DIAG 监听（NR 邻区 / 签约速率 / 5QI）",
                    "Enable DIAG (NR Nbr / AMBR / 5QI)",
                )
            };
            if m3_tonal_button(ui, toggle_label, self.diag_monitor.is_enabled(), inner_w, 34.0) {
                if self.diag_monitor.is_enabled() {
                    self.diag_monitor.stop();
                } else {
                    self.diag_monitor = DiagMonitor::start_qrtr();
                }
            }
            if ds.enabled || ds.nr_meas_note.is_some() {
                ui.add_space(4.0);
                let status_line = match &ds.nr_meas_note {
                    Some(note) => format!("DIAG: {} · {note}", ds.status),
                    None => format!("DIAG: {} (pkts={})", ds.status, ds.packets_seen),
                };
                ui.add(
                    egui::Label::new(
                        RichText::new(status_line)
                            .size(10.5)
                            .monospace()
                            .color(if ds.handshake_done { OK_COLOR } else { TEXT_MUTED }),
                    )
                    .wrap(),
                );
            }

            if !ds.nr_neighbors.is_empty() {
                ui.add_space(8.0);
                for nb in &ds.nr_neighbors {
                    ui_nr_neighbor_row(ui, nb, inner_w);
                }
            }

            // Inline 2-tap confirm banner for neighbor quick-lock.
            if let Some((earfcn, pci)) = self.pending_quick_lock {
                ui.add_space(8.0);
                egui::Frame::new()
                    .fill(WARN_COLOR.linear_multiply(0.12))
                    .stroke(Stroke::new(1.0_f32, WARN_COLOR.linear_multiply(0.6)))
                    .corner_radius(CornerRadius::same(12))
                    .inner_margin(egui::Margin::same(12))
                    .show(ui, |ui| {
                        ui.add(
                            egui::Label::new(
                                RichText::new(match lang {
                                    Lang::Zh => format!("确认锁定 LTE 小区 EARFCN={earfcn} PCI={pci}？"),
                                    Lang::En => format!("Lock LTE cell EARFCN={earfcn} PCI={pci}?"),
                                })
                                .size(12.5)
                                .color(WARN_COLOR),
                            )
                            .wrap(),
                        );
                        ui.add_space(8.0);
                        ui.horizontal(|ui| {
                            ui.spacing_mut().item_spacing.x = 8.0;
                            let bw = (ui.available_width() - 8.0) / 2.0;
                            if m3_tonal_button(ui, tr(lang, "确认锁定", "Confirm"), true, bw, 36.0) && !self.busy {
                                self.send_cmd(WorkerCmd::LockLteCell { earfcn, pci });
                            }
                            if m3_tonal_button(ui, tr(lang, "取消", "Cancel"), false, bw, 36.0) {
                                self.pending_quick_lock = None;
                            }
                        });
                    });
            }

            if intra_count > 0 || inter_count > 0 {
                ui.add_space(8.0);
                if let Some(ref l) = snap.cell_location.as_ref().and_then(|c| c.lte.as_ref()) {
                    for nb in &l.neighbors {
                        self.ui_lte_neighbor_row(ui, lang, l.earfcn, nb, false, inner_w);
                    }
                }
                if let Some(ref cl) = snap.cell_location {
                    for grp in &cl.lte_inter_freq {
                        for nb in &grp.cells {
                            self.ui_lte_neighbor_row(ui, lang, grp.earfcn, nb, true, inner_w);
                        }
                    }
                }
            }

            if wcdma_count > 0 || gsm_count > 0 {
                ui.add_space(6.0);
                if let Some(ref cl) = snap.cell_location {
                    for nb in &cl.lte_neighbor_wcdma {
                        ui.add(
                            egui::Label::new(
                                RichText::new(format!(
                                    "3G · PSC {:<3} · CH {} · RSCP {:.1} · EcNo {:.1}",
                                    nb.psc, nb.uarfcn, nb.rscp_dbm(), nb.ecio_db()
                                ))
                                .size(11.5)
                                .monospace()
                                .color(TEXT_DIM),
                            )
                            .wrap(),
                        );
                    }
                    for nb in &cl.lte_neighbor_gsm {
                        ui.add(
                            egui::Label::new(
                                RichText::new(format!(
                                    "2G · CH {} · BSIC {:#04x} · RSSI {:.1}",
                                    nb.arfcn, nb.bsic, nb.rssi_dbm()
                                ))
                                .size(11.5)
                                .monospace()
                                .color(TEXT_DIM),
                            )
                            .wrap(),
                        );
                    }
                }
            }

            if let Some(nbs) = nr_arfcns.filter(|v| !v.is_empty()) {
                ui.add_space(8.0);
                ui.label(
                    RichText::new(tr(lang, "NR 邻区频点", "NR Neighbor ARFCNs"))
                        .size(11.5)
                        .color(TEXT_MUTED),
                );
                ui.add_space(4.0);
                ui.horizontal_wrapped(|ui| {
                    ui.spacing_mut().item_spacing = Vec2::new(6.0, 6.0);
                    for arfcn in nbs {
                        egui::Frame::new()
                            .fill(TILE_BG)
                            .stroke(Stroke::new(1.0_f32, CARD_BORDER))
                            .corner_radius(CornerRadius::same(24))
                            .inner_margin(egui::Margin::symmetric(10, 4))
                            .show(ui, |ui| {
                                ui.label(
                                    RichText::new(format!("{arfcn}"))
                                        .size(11.5)
                                        .monospace()
                                        .color(TEXT_PRIMARY),
                                );
                            });
                    }
                });
            } else if intra_count == 0
                && inter_count == 0
                && wcdma_count == 0
                && gsm_count == 0
                && nr_diag_count == 0
            {
                ui.add_space(4.0);
                ui.label(
                    RichText::new(tr(
                        lang,
                        "当前未上报邻区",
                        "No neighbor cells reported",
                    ))
                    .size(12.0)
                    .color(TEXT_MUTED),
                );
            }
        });

        // 4) Data & Rates Card (clean key values only)
        ui.add_space(12.0);
        card(ui, card_w, |ui| {
            section_title(ui, tr(lang, "数据与速率", "Data & Rates"));
            let mut showed_any = false;
            if let Some(ref w) = snap.wds_info {
                showed_any = true;
                if let Some(ref apn) = w.apn {
                    kv_row(ui, "APN", apn);
                }
                if let Some(ref db) = w.data_bearer {
                    kv_row(ui, tr(lang, "承载", "Bearer"), &db.describe());
                } else if let Some(et) = w.ext_tech {
                    kv_row(ui, tr(lang, "承载", "Bearer"), wds::ext_tech_name(et));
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
                    kv_row(
                        ui,
                        tr(lang, "空口峰值速率", "Air Peak Rate"),
                        &format!("DL {} · UL {}", wds::format_bps(r.max_rx_bps), wds::format_bps(r.max_tx_bps)),
                    );
                    if (r.rx_bps > 0 && r.rx_bps != wds::RATE_UNAVAILABLE)
                        || (r.tx_bps > 0 && r.tx_bps != wds::RATE_UNAVAILABLE)
                    {
                        kv_row(
                            ui,
                            tr(lang, "空口当前速率", "Air Cur Rate"),
                            &format!("DL {} · UL {}", wds::format_bps(r.rx_bps), wds::format_bps(r.tx_bps)),
                        );
                    }
                }
            }
            if let Some(ref cap) = ds.last_capture {
                showed_any = true;
                let ambr_txt = cap.format_ambr().unwrap_or_else(|| "N/A".to_owned());
                kv_row(ui, tr(lang, "签约速率 (AMBR)", "Carrier AMBR"), &ambr_txt);
                let qos_txt = cap.format_qos_id().unwrap_or_else(|| "N/A".to_owned());
                kv_row(ui, tr(lang, "实时 5QI / QCI", "Live 5QI / QCI"), &qos_txt);
            } else if ds.enabled {
                showed_any = true;
                ui.add(
                    egui::Label::new(
                        RichText::new(tr(
                            lang,
                            "签约速率 / 5QI 等待信令捕获（切换一次飞行模式可触发）",
                            "AMBR / 5QI waiting for OTA (toggle airplane mode to trigger)",
                        ))
                        .size(11.0)
                        .color(TEXT_MUTED),
                    )
                    .wrap(),
                );
            }
            if !showed_any {
                ui.label(
                    RichText::new(tr(lang, "当前无活跃数据会话", "No active data session"))
                        .size(12.5)
                        .color(TEXT_MUTED),
                );
            }
        });

        // 5) Collapsed Advanced Diagnostics (TLV traces, firmware, QCI/VLAN, DIAG status, warnings)
        ui.add_space(12.0);
        let adv_title = if snap.warnings.is_empty() {
            tr(lang, "高级诊断详情", "Advanced Diagnostics").to_owned()
        } else {
            match lang {
                Lang::Zh => format!("高级诊断详情 ({} 项提示)", snap.warnings.len()),
                Lang::En => format!("Advanced Diagnostics ({} notices)", snap.warnings.len()),
            }
        };
        card(ui, card_w, |ui| {
            egui::CollapsingHeader::new(RichText::new(adv_title).size(13.5).strong().color(TEXT_DIM))
                .default_open(false)
                .show(ui, |ui| {
                    ui.add_space(6.0);
                    // Registration & System Info
                    section_title(ui, tr(lang, "注册与系统信息", "Serving & SysInfo"));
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
                        kv_row(ui, tr(lang, "基带模式", "Modem Mode"), &format!("{} ({m})", tr_modem_mode(lang, m)));
                    }
                    if let Some(ref si) = snap.system_info {
                        kv_row(ui, tr(lang, "SIM 拒网", "SIM Reject"), tr_sim_reject(lang, si.sim_reject_state));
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
                    if let Some(ref ar) = snap.arfcn_list {
                        if let Some(ref srv) = ar.nr_serving {
                            for (i, ch) in srv.iter().enumerate() {
                                let role = if i == 0 { "NR PCell (0xD2)".to_owned() } else { format!("NR SCell{i} (0xD2)") };
                                kv_row(ui, &role, &format!("ARFCN {ch}"));
                            }
                        }
                    }
                    if let Some(ref ca) = snap.lte_ca_info {
                        if let Some(ref p) = ca.pcell {
                            kv_row(ui, &format!("PCell {} (0xAC)", p.band_name), &format!("PCI {} · CH {} · {}", p.pci, p.rx_channel, p.bandwidth_name()));
                        } else if let Some(bw) = ca.dl_bandwidth {
                            kv_row(ui, "PCell DL BW (0xAC)", dl_bandwidth_name(bw));
                        }
                        for sc in &ca.scells {
                            kv_row(ui, &format!("SCell{} {} [{}]", sc.index, sc.band_name, tr_scell_state(lang, sc.state)), &format!("PCI {} · CH {} · {}", sc.pci, sc.rx_channel, sc.bandwidth_name()));
                        }
                    }
                    if let Some(ref cl) = snap.cell_location {
                        if let Some(ta) = cl.lte_timing_advance {
                            kv_row(ui, "LTE TA", &ta.to_string());
                        }
                        if !cl.raw_tlvs.is_empty() {
                            kv_row(ui, "0x0043 TLVs", &cl.raw_tlvs);
                        }
                    }

                    // Extra WDS / Profile / QoS / DIAG
                    if let Some(ref w) = snap.wds_info {
                        ui.add_space(8.0);
                        ui.separator();
                        ui.add_space(6.0);
                        section_title(ui, tr(lang, "WDS / QoS 与 DIAG", "WDS / QoS & DIAG"));
                        if let Some((pt, pi)) = w.profile_id {
                            let pname = w.profile_name.as_deref().unwrap_or("-");
                            kv_row(ui, "Profile", &format!("{} #{pi} ({pname})", wds::profile_type_name(pt)));
                        }
                        if let Some(pdp) = w.pdp_type {
                            kv_row(ui, "PDP Type", wds::pdp_type_name(pdp));
                        }
                        if let Some(ref r) = w.channel_rates {
                            let src = if r.extended { "0x23/0x10" } else { "0x23/0x01" };
                            kv_row(ui, &format!("Air Max ({src})"), &format!("DL {} / UL {}", wds::format_bps(r.max_rx_bps), wds::format_bps(r.max_tx_bps)));
                        }
                        if let Some(ref q) = w.granted_qos {
                            kv_row(ui, "Granted QoS (0x2D)", &format!("DL {} / UL {} ({})", wds::format_bps(u64::from(q.max_dl_bps)), wds::format_bps(u64::from(q.max_ul_bps)), wds::traffic_class_name(q.traffic_class)));
                        }
                        if let Some(ref prof) = w.active_profile {
                            if let Some((vs, ve)) = prof.vlan_range {
                                kv_row(ui, "Profile VLAN (0x50)", &format!("{vs}-{ve}"));
                            }
                            if let Some(ref lq) = prof.lte_qos {
                                kv_row(ui, "Profile QCI (0x2B)", &wds::format_qci(lq.qci));
                                kv_row(ui, "Profile MBR", &format!("DL {} / UL {}", wds::format_bps(u64::from(lq.max_dl_bps)), wds::format_bps(u64::from(lq.max_ul_bps))));
                            }
                            if let Some(ref uq) = prof.umts_qos {
                                kv_row(ui, "Profile QoS (0x17)", &format!("DL {} / UL {}", wds::format_bps(u64::from(uq.max_dl_bps)), wds::format_bps(u64::from(uq.max_ul_bps))));
                            }
                        }
                        if w.qos_supported.is_some() || w.qos_bound || w.qos_bind_subscription.is_some() {
                            let sup = match w.qos_supported { Some(true) => "Yes", Some(false) => "No", None => "Unknown" };
                            let sub = w.qos_bind_subscription.map_or("-".to_owned(), |v| v.to_string());
                            kv_row(ui, "QoS Svc (0x04)", &format!("{sup} (bound={}, sub={sub})", w.qos_bound));
                        }
                        ui.add(egui::Label::new(RichText::new(format!("DIAG: {}", ds.status)).size(10.5).color(TEXT_MUTED).monospace()).wrap());
                        let cmds_txt = ds.format_cmd_counts();
                        if !cmds_txt.is_empty() {
                            ui.add(egui::Label::new(RichText::new(format!("DIAG Cmds: {cmds_txt}")).size(10.0).color(TEXT_MUTED).monospace()).wrap());
                        }
                        let logs_txt = ds.format_log_id_counts();
                        if !logs_txt.is_empty() {
                            ui.add(egui::Label::new(RichText::new(format!("DIAG LogIDs: {logs_txt}")).size(10.0).color(TEXT_MUTED).monospace()).wrap());
                        }
                        if let Some(ref sample) = ds.sample_hex {
                            ui.add(egui::Label::new(RichText::new(format!("DIAG Sample: {sample}")).size(10.0).color(TEXT_MUTED).monospace()).wrap());
                        }
                        if let Some(ref b97f) = ds.b97f_sample_hex {
                            ui.add(egui::Label::new(RichText::new(format!("0xB97F Raw: {b97f}")).size(10.0).color(TEXT_MUTED).monospace()).wrap());
                        }
                        if let Some(ref note) = w.note {
                            ui.add(egui::Label::new(RichText::new(note).size(10.5).color(TEXT_MUTED).monospace()).wrap());
                        }
                        for line in &w.diagnostics {
                            ui.add(egui::Label::new(RichText::new(line).size(10.0).color(TEXT_MUTED).monospace()).wrap());
                        }
                    }

                    // Kernel / Drivers / Modem Firmware (DMS)
                    ui.add_space(8.0);
                    ui.separator();
                    ui.add_space(6.0);
                    section_title(ui, tr(lang, "驱动与基带版本", "Driver & Modem FW"));
                    kv_row(ui, tr(lang, "内核版本", "Kernel"), snap.host_info.kernel_release.as_deref().unwrap_or("-"));
                    for m in &snap.host_info.modules {
                        kv_row(ui, &m.name, &m.summary());
                    }
                    if let Some(ref di) = snap.device_info {
                        if let Some(ref v) = di.manufacturer { kv_row(ui, tr(lang, "厂商", "Mfr"), v); }
                        if let Some(ref v) = di.model { kv_row(ui, tr(lang, "型号", "Model"), v); }
                        if let Some(ref v) = di.revision { kv_row(ui, tr(lang, "基带版本", "Revision"), v); }
                        if let Some(ref v) = di.hw_revision { kv_row(ui, tr(lang, "硬件版本", "HW Rev"), v); }
                        if let Some(ref v) = di.sw_version { kv_row(ui, tr(lang, "软件版本", "SW Ver"), v); }
                    }

                    // Warnings
                    if !snap.warnings.is_empty() {
                        ui.add_space(8.0);
                        ui.separator();
                        ui.add_space(6.0);
                        section_title(ui, tr(lang, "告警与错误码", "Warnings & Errors"));
                        for w in &snap.warnings {
                            ui.add(egui::Label::new(RichText::new(format!("! {w}")).size(11.0).color(WARN_COLOR)).wrap());
                        }
                    }
                });
        });
    }

    fn ui_lte_neighbor_row(
        &mut self,
        ui: &mut egui::Ui,
        lang: Lang,
        earfcn: u32,
        nb: &nas::LteNeighborCell,
        is_inter: bool,
        parent_inner_w: f32,
    ) {
        let tag = if is_inter { "I" } else { "S" };
        let row_inner_w = (parent_inner_w - 26.0).max(120.0);
        let text_w = (row_inner_w - 56.0).max(80.0);
        egui::Frame::new()
            .fill(TILE_BG)
            .stroke(Stroke::new(1.0_f32, CARD_BORDER))
            .corner_radius(CornerRadius::same(12))
            .inner_margin(egui::Margin::symmetric(12, 8))
            .show(ui, |ui| {
                ui.set_min_width(row_inner_w);
                ui.set_width(row_inner_w);
                ui.set_max_width(row_inner_w);
                ui.horizontal(|ui| {
                    ui.spacing_mut().item_spacing.x = 8.0;
                    ui.allocate_ui_with_layout(
                        Vec2::new(text_w, 0.0),
                        egui::Layout::top_down(egui::Align::LEFT),
                        |ui| {
                            ui.set_min_width(text_w);
                            ui.set_max_width(text_w);
                            ui.spacing_mut().item_spacing.y = 2.0;
                            ui.add(
                                egui::Label::new(
                                    RichText::new(format!("[{tag}] PCI {:<3} · CH {earfcn}", nb.pci))
                                        .size(12.0)
                                        .strong()
                                        .monospace()
                                        .color(TEXT_PRIMARY),
                                )
                                .truncate(),
                            );
                            ui.add(
                                egui::Label::new(
                                    RichText::new(format!(
                                        "RSRP {:.1} · RSRQ {:.1} · RSSI {:.1}",
                                        nb.rsrp_dbm(),
                                        nb.rsrq_db(),
                                        nb.rssi_dbm(),
                                    ))
                                    .size(10.5)
                                    .monospace()
                                    .color(TEXT_MUTED),
                                )
                                .wrap(),
                            );
                        },
                    );
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        let btn = egui::Button::new(
                            RichText::new(tr(lang, "锁", "Lock")).size(11.5).strong().color(ON_PRIMARY_CONTAINER),
                        )
                        .fill(ACCENT_ACTIVE)
                        .stroke(Stroke::NONE)
                        .corner_radius(CornerRadius::same(24))
                        .min_size(Vec2::new(44.0, 28.0));
                        if ui.add(btn).clicked() {
                            self.cell_lock_rat = CellLockRat::Lte;
                            self.cell_lock_earfcn = earfcn.to_string();
                            self.cell_lock_pci = nb.pci.to_string();
                            self.pending_quick_lock = Some((earfcn, nb.pci));
                        }
                    });
                });
            });
        ui.add_space(4.0);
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
                    let fw = (ui.available_width() - 8.0 * (fields.len() as f32 - 1.0)) / fields.len() as f32;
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
                let bw = (ui.available_width() - 16.0) / 3.0;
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

    fn ui_cell_lock_card(&mut self, ui: &mut egui::Ui, card_w: f32) {
        let lang = self.lang;
        card(ui, card_w, |ui| {
            section_title(ui, tr(lang, "手动锁小区 / 频点 (Cell & ARFCN Lock)", "CELL & ARFCN LOCK"));
            ui.horizontal(|ui| {
                let w = (ui.available_width() - 8.0) / 2.0;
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
                    let w = (ui.available_width() - 8.0) / 2.0;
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
                    let w = (ui.available_width() - 8.0) / 2.0;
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
                    let band_disp = if self.cell_lock_nr_band.is_empty() {
                        "?".to_owned()
                    } else {
                        format!("n{}", self.cell_lock_nr_band)
                    };
                    let band_lbl = format!("Band: {band_disp}");
                    if choice_button(ui, &band_lbl, self.active_num_field == Some(NumField::NrBand), ui.available_width(), 38.0) {
                        self.active_num_field = Some(NumField::NrBand);
                    }
                    ui.add_space(4.0);
                    ui.label(RichText::new("SCS (kHz)").size(11.0).color(TEXT_MUTED));
                    ui.horizontal(|ui| {
                        ui.spacing_mut().item_spacing.x = 6.0;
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
                let w = (ui.available_width() - 16.0) / 3.0;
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

    fn ui_duration_toggle(&mut self, ui: &mut egui::Ui, card_w: f32) {
        let lang = self.lang;
        card(ui, card_w, |ui| {
            let labels = [
                tr(lang, "重启失效 (安全)", "Power-Cycle"),
                tr(lang, "永久保存 (NV)", "Permanent"),
            ];
            if let Some(idx) = m3_segmented_bar(ui, &labels, usize::from(self.permanent), 40.0) {
                self.permanent = idx == 1;
            }
            ui.add_space(6.0);
            if self.permanent {
                ui.label(
                    RichText::new(tr(
                        lang,
                        "警告: 永久模式将在基带重启后仍然生效。",
                        "WARNING: Permanent mode persists across modem restarts.",
                    ))
                    .size(11.5)
                    .color(WARN_COLOR),
                );
            } else {
                ui.label(
                    RichText::new(tr(
                        lang,
                        "默认安全模式：重启基带后自动还原。",
                        "Default safe mode: reverts on modem restart.",
                    ))
                    .size(11.5)
                    .color(TEXT_MUTED),
                );
            }
        });
    }

    fn ui_mode(&mut self, ui: &mut egui::Ui, card_w: f32) {
        let lang = self.lang;
        card(ui, card_w, |ui| {
            section_title(ui, tr(lang, "网络制式偏好 (RAT)", "RAT PREFERENCE"));
            let w = (ui.available_width() - 8.0) / 2.0;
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

        ui.add_space(12.0);
        card(ui, card_w, |ui| {
            section_title(ui, tr(lang, "NR5G 模式 (SA / NSA)", "NR5G MODE (SA / NSA)"));
            let w = (ui.available_width() - 24.0) / 4.0;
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

        ui.add_space(12.0);
        card(ui, card_w, |ui| {
            section_title(ui, tr(lang, "语音域偏好", "VOICE DOMAIN"));
            let w = (ui.available_width() - 24.0) / 4.0;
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
            let w3 = (ui.available_width() - 16.0) / 3.0;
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
            let w2 = (ui.available_width() - 8.0) / 2.0;
            ui.horizontal(|ui| {
                if choice_button(ui, tr(lang, "数据优先", "Data Centric"), self.sel_usage == nas::USAGE_DATA_CENTRIC, w2, 44.0) {
                    self.sel_usage = nas::USAGE_DATA_CENTRIC;
                }
                if choice_button(ui, tr(lang, "语音优先", "Voice Centric"), self.sel_usage == nas::USAGE_VOICE_CENTRIC, w2, 44.0) {
                    self.sel_usage = nas::USAGE_VOICE_CENTRIC;
                }
            });
        });

        ui.add_space(12.0);
        self.ui_duration_toggle(ui, card_w);
        ui.add_space(12.0);

        let full_w = ui.available_width();
        if m3_primary_button(
            ui,
            tr(lang, "应用制式 / NR / 域设置", "APPLY RAT / NR / DOMAIN SETTINGS"),
            full_w,
            48.0,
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
                label: format!("SIM {} · {}", self.sim_slot, tr_rat_preset(lang, self.sel_rat)),
                update,
            });
        }

        if let Some(ref p) = self.prefs {
            ui.add_space(12.0);
            card(ui, card_w, |ui| {
                section_title(ui, tr(lang, "当前基带偏好", "CURRENT MODEM PREFERENCES"));
                kv_row(ui, tr(lang, "制式偏好", "Mode Pref"), &p.mode_description());
                kv_row(ui, tr(lang, "NR 模式", "NR Mode"), tr_nr_mode_desc(lang, p));
                kv_row(ui, tr(lang, "语音域", "Voice Domain"), tr_voice_domain(lang, p.voice_domain));
                kv_row(ui, tr(lang, "服务域", "Service Domain"), tr_service_domain(lang, p.service_domain));
                kv_row(ui, tr(lang, "使用倾向", "Usage Setting"), tr_usage(lang, p.usage_setting));
            });
        }
    }

    fn ui_bands(&mut self, ui: &mut egui::Ui, card_w: f32) {
        let lang = self.lang;
        ui.horizontal(|ui| {
            ui.spacing_mut().item_spacing.x = 8.0;
            let w = (ui.available_width() - 8.0) / 2.0;
            if m3_tonal_button(ui, tr(lang, "读取硬件频段", "Read HW Caps"), true, w, 42.0) && !self.busy {
                self.send_cmd(WorkerCmd::LoadCapsAndPrefs);
            }
            if m3_tonal_button(ui, tr(lang, "恢复默认", "Restore"), false, w, 42.0) && !self.busy {
                self.confirm_empty_band_lock = false;
                self.send_cmd(WorkerCmd::RestoreDefaults {
                    permanent: self.permanent,
                });
            }
        });
        ui.add_space(12.0);

        let band_tabs = [
            format!("LTE ({})", self.sel_lte_bands.len()),
            format!("NR-SA ({})", self.sel_nr_sa_bands.len()),
            format!("NR-NSA ({})", self.sel_nr_nsa_bands.len()),
        ];
        let band_refs: Vec<&str> = band_tabs.iter().map(String::as_str).collect();
        let cur_b = match self.band_tab {
            BandTab::Lte => 0,
            BandTab::NrSa => 1,
            BandTab::NrNsa => 2,
        };
        if let Some(idx) = m3_segmented_bar(ui, &band_refs, cur_b, 40.0) {
            self.band_tab = match idx {
                0 => BandTab::Lte,
                1 => BandTab::NrSa,
                _ => BandTab::NrNsa,
            };
        }
        ui.add_space(10.0);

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

        card(ui, card_w, |ui| {
            ui.horizontal_wrapped(|ui| {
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
                    ui.spacing_mut().item_spacing.x = 6.0;
                    for &b in chunk {
                        let on = self.active_band_set().contains(&b);
                        let label = if on { format!("✓ {prefix}{b}") } else { format!("{prefix}{b}") };
                        if m3_filter_chip(ui, &label, on, cell_w, 40.0) {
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

        ui.add_space(12.0);
        self.ui_duration_toggle(ui, card_w);
        ui.add_space(12.0);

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
        if m3_primary_button(ui, tr(lang, "应用锁频", "APPLY BAND LOCK"), full_w, 48.0) && !self.busy {
            if all_empty && !self.confirm_empty_band_lock {
                self.confirm_empty_band_lock = true;
                return;
            }
            self.confirm_empty_band_lock = false;
            let lte: Vec<u16> = self.sel_lte_bands.iter().copied().collect();
            let sa: Vec<u16> = self.sel_nr_sa_bands.iter().copied().collect();
            let nsa: Vec<u16> = self.sel_nr_nsa_bands.iter().copied().collect();
            let cur_mode = self.prefs.as_ref().and_then(|p| p.mode_pref);
            let update = build_band_lock_update(&lte, &sa, &nsa, cur_mode, self.permanent);
            let label = match lang {
                Lang::Zh => format!("SIM {} · 锁频 ({} LTE, {} SA, {} NSA)", self.sim_slot, lte.len(), sa.len(), nsa.len()),
                Lang::En => format!("SIM {} · Band lock ({} LTE, {} SA, {} NSA)", self.sim_slot, lte.len(), sa.len(), nsa.len()),
            };
            self.send_cmd(WorkerCmd::ApplyUpdate { label, update });
        }

        ui.add_space(10.0);
        self.ui_cell_lock_card(ui, card_w);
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

    fn ui_raw(&mut self, ui: &mut egui::Ui, card_w: f32) {
        let lang = self.lang;
        card(ui, card_w, |ui| {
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
        card(ui, card_w, |ui| {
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
            ui.horizontal_wrapped(|ui| {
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
        card(ui, card_w, |ui| {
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
        } else if self.tab == Tab::Live && self.diag_monitor.is_enabled() {
            ctx.request_repaint_after(Duration::from_secs(1));
        }

        egui::TopBottomPanel::top("header")
            .frame(
                egui::Frame::new()
                    .fill(BG_DARK)
                    .inner_margin(egui::Margin::symmetric(16, 12)),
            )
            .show(ctx, |ui| {
                self.ui_header(ui);
            });

        egui::TopBottomPanel::bottom("status")
            .frame(
                egui::Frame::new()
                    .fill(CARD_BG)
                    .stroke(Stroke::new(1.0_f32, CARD_BORDER))
                    .inner_margin(egui::Margin::symmetric(16, 8)),
            )
            .show(ctx, |ui| {
                let color = if self.status_is_err { ERR_COLOR } else { TEXT_DIM };
                ui.add(egui::Label::new(RichText::new(&self.status_msg).size(11.5).color(color)).wrap());
            });

        egui::CentralPanel::default()
            .frame(
                egui::Frame::new()
                    .fill(BG_DARK)
                    .inner_margin(egui::Margin::symmetric(16, 8)),
            )
            .show(ctx, |ui| {
                let viewport_w = ui.available_width();
                let scroll_gutter = if ui.style().spacing.scroll.floating {
                    2.0
                } else {
                    ui.style().spacing.scroll.bar_width + ui.style().spacing.scroll.bar_inner_margin + 2.0
                };
                let card_w = (viewport_w - scroll_gutter).max(200.0);
                egui::ScrollArea::vertical()
                    .auto_shrink([false, false])
                    .show(ui, |ui| {
                        ui.allocate_ui_with_layout(
                            Vec2::new(card_w, 0.0),
                            egui::Layout::top_down(egui::Align::LEFT),
                            |ui| {
                                ui.set_min_width(card_w);
                                ui.set_max_width(card_w);
                                match self.tab {
                                    Tab::Live => self.ui_live(ui, card_w),
                                    Tab::Mode => self.ui_mode(ui, card_w),
                                    Tab::Bands => self.ui_bands(ui, card_w),
                                    Tab::Raw => self.ui_raw(ui, card_w),
                                }
                                ui.add_space(16.0);
                            },
                        );
                    });
            });
    }
}

fn ui_nr_neighbor_row(ui: &mut egui::Ui, nb: &NrNeighborCell, inner_w: f32) {
    let row_inner = (inner_w - 24.0).max(160.0);
    let tag = if nb.is_serving { "NR·S" } else { "NR" };
    let band_mhz = nas::nr_arfcn_to_mhz(nb.arfcn)
        .map(|mhz| format!(" · {} {:.2} MHz", nas::infer_nr_band(mhz), mhz))
        .unwrap_or_default();
    let rsrp_txt = nb
        .rsrp_dbm()
        .map_or("-".to_owned(), |v| format!("{v:.1} dBm"));
    let rsrq_txt = nb
        .rsrq_db()
        .map_or("-".to_owned(), |v| format!("{v:.1} dB"));
    let beams_txt = if nb.num_beams > 0 {
        format!(" · {}B", nb.num_beams)
    } else {
        String::new()
    };
    let tag_color = if nb.is_serving { OK_COLOR } else { TEXT_PRIMARY };
    egui::Frame::new()
        .fill(TILE_BG)
        .stroke(Stroke::new(1.0_f32, CARD_BORDER))
        .corner_radius(CornerRadius::same(12))
        .inner_margin(egui::Margin::symmetric(12, 8))
        .show(ui, |ui| {
            ui.set_min_width(row_inner);
            ui.set_max_width(row_inner);
            ui.spacing_mut().item_spacing.y = 2.0;
            ui.add(
                egui::Label::new(
                    RichText::new(format!("[{tag}] PCI {:<3} · CH {}{band_mhz}", nb.pci, nb.arfcn))
                        .size(12.0)
                        .strong()
                        .monospace()
                        .color(tag_color),
                )
                .truncate(),
            );
            ui.add(
                egui::Label::new(
                    RichText::new(format!("RSRP {rsrp_txt} · RSRQ {rsrq_txt}{beams_txt}"))
                        .size(10.5)
                        .monospace()
                        .color(TEXT_MUTED),
                )
                .wrap(),
            );
        });
    ui.add_space(4.0);
}

fn configure_theme(ctx: &egui::Context) {
    let mut visuals = egui::Visuals::dark();
    visuals.panel_fill = BG_DARK;
    visuals.window_fill = BG_DARK;
    visuals.override_text_color = Some(TEXT_PRIMARY);
    visuals.widgets.inactive.bg_fill = TILE_BG;
    visuals.widgets.inactive.weak_bg_fill = TILE_BG;
    visuals.widgets.inactive.bg_stroke = Stroke::new(1.0_f32, CARD_BORDER);
    visuals.widgets.hovered.bg_fill = Color32::from_rgb(0x33, 0x35, 0x3C);
    visuals.widgets.active.bg_fill = ACCENT_ACTIVE;
    visuals.selection.bg_fill = ACCENT_ACTIVE;
    visuals.selection.stroke = Stroke::new(1.0_f32, ACCENT);
    ctx.set_visuals(visuals);

    let mut style = (*ctx.style()).clone();
    style.spacing.item_spacing = Vec2::new(8.0, 8.0);
    ctx.set_style(style);
}

const CARD_MARGIN_X: f32 = 16.0;
const CARD_STROKE_W: f32 = 1.0;
const CARD_CHROME_W: f32 = (CARD_MARGIN_X + CARD_STROKE_W) * 2.0;

fn compute_card_inner_w(card_w: f32) -> f32 {
    (card_w - CARD_CHROME_W).max(120.0)
}

fn compute_tile_w(inner_w: f32, cols: usize, gap: f32) -> f32 {
    let gaps = gap * (cols.saturating_sub(1) as f32);
    ((inner_w - gaps) / cols.max(1) as f32).floor().max(56.0)
}

fn card(ui: &mut egui::Ui, card_w: f32, add_contents: impl FnOnce(&mut egui::Ui)) {
    let inner_w = compute_card_inner_w(card_w);
    egui::Frame::new()
        .fill(CARD_BG)
        .stroke(Stroke::new(CARD_STROKE_W, CARD_BORDER))
        .corner_radius(CornerRadius::same(16))
        .inner_margin(egui::Margin::same(CARD_MARGIN_X as i8))
        .show(ui, |ui| {
            ui.set_min_width(inner_w);
            ui.set_width(inner_w);
            ui.set_max_width(inner_w);
            add_contents(ui);
        });
}

fn section_title(ui: &mut egui::Ui, text: &str) {
    ui.label(RichText::new(text).size(12.5).strong().color(ACCENT));
    ui.add_space(6.0);
}

fn kv_row(ui: &mut egui::Ui, key: &str, val: &str) {
    let row_w = ui.available_width();
    let stack = val.len() > 26 || row_w < 230.0 || (key.chars().count() + val.chars().count()) > 34;
    if stack {
        ui.allocate_ui_with_layout(
            Vec2::new(row_w, 0.0),
            egui::Layout::top_down(egui::Align::LEFT),
            |ui| {
                ui.set_min_width(row_w);
                ui.set_max_width(row_w);
                ui.spacing_mut().item_spacing.y = 1.0;
                ui.add(egui::Label::new(RichText::new(key).size(11.5).color(TEXT_MUTED)).truncate());
                ui.add(egui::Label::new(RichText::new(val).size(12.5).color(TEXT_PRIMARY)).wrap());
            },
        );
    } else {
        ui.allocate_ui_with_layout(
            Vec2::new(row_w, 0.0),
            egui::Layout::left_to_right(egui::Align::Center),
            |ui| {
                ui.set_min_width(row_w);
                ui.set_max_width(row_w);
                ui.label(RichText::new(key).size(12.5).color(TEXT_MUTED));
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    ui.add(egui::Label::new(RichText::new(val).size(12.5).color(TEXT_PRIMARY)).truncate());
                });
            },
        );
    }
}

fn format_hms_local() -> String {
    let now = unsafe { libc::time(std::ptr::null_mut()) };
    if now >= 0 {
        let mut tm: libc::tm = unsafe { std::mem::zeroed() };
        if !unsafe { libc::localtime_r(&now, &mut tm) }.is_null() {
            return format!("{:02}:{:02}:{:02}", tm.tm_hour, tm.tm_min, tm.tm_sec);
        }
    }
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    format!("{:02}:{:02}:{:02}", (secs / 3600) % 24, (secs / 60) % 60, secs % 60)
}

fn m3_carrier_row(ui: &mut egui::Ui, row: &modem::CarrierRow, parent_inner_w: f32) {
    let row_inner_w = (parent_inner_w - 22.0).max(120.0);
    let is_pcc = row.role == "PCC";
    let role_col = if is_pcc { ACCENT } else { OK_COLOR };
    let title = if row.band.eq_ignore_ascii_case(&row.rat) {
        row.band.clone()
    } else {
        format!("{} {}", row.rat, row.band)
    };
    let mut meta = Vec::new();
    if let Some(a) = row.arfcn {
        meta.push(format!("ARFCN {a}"));
    }
    if let Some(f) = row.freq_mhz {
        meta.push(format!("{f:.2} MHz"));
    }
    if let Some(p) = row.pci {
        meta.push(format!("PCI {p}"));
    }
    egui::Frame::new()
        .fill(TILE_BG)
        .stroke(Stroke::new(1.0_f32, CARD_BORDER))
        .corner_radius(CornerRadius::same(12))
        .inner_margin(egui::Margin::symmetric(10, 8))
        .show(ui, |ui| {
            ui.set_min_width(row_inner_w);
            ui.set_width(row_inner_w);
            ui.set_max_width(row_inner_w);
            ui.spacing_mut().item_spacing.y = 4.0;
            ui.allocate_ui_with_layout(
                Vec2::new(row_inner_w, 0.0),
                egui::Layout::left_to_right(egui::Align::Center),
                |ui| {
                    ui.set_min_width(row_inner_w);
                    ui.set_max_width(row_inner_w);
                    ui.spacing_mut().item_spacing.x = 6.0;
                    m3_badge(ui, &row.role, role_col);
                    ui.add(egui::Label::new(RichText::new(&title).size(13.0).strong().color(TEXT_PRIMARY)).truncate());
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        ui.spacing_mut().item_spacing.x = 4.0;
                        if let Some(ref st) = row.state {
                            m3_badge(ui, st, TEXT_DIM);
                        }
                        if let Some(ref bw) = row.bandwidth {
                            m3_badge(ui, bw, role_col);
                        }
                    });
                },
            );
            if !meta.is_empty() {
                ui.add(
                    egui::Label::new(RichText::new(meta.join(" · ")).size(11.0).monospace().color(TEXT_MUTED))
                        .wrap(),
                );
            }
        });
}

fn m3_badge(ui: &mut egui::Ui, text: &str, color: Color32) {
    egui::Frame::new()
        .fill(color.linear_multiply(0.14))
        .stroke(Stroke::new(1.0_f32, color.linear_multiply(0.45)))
        .corner_radius(CornerRadius::same(24))
        .inner_margin(egui::Margin::symmetric(10, 3))
        .show(ui, |ui| {
            ui.label(RichText::new(text).size(11.0).strong().color(color));
        });
}

fn m3_segmented_bar(ui: &mut egui::Ui, labels: &[&str], active: usize, height: f32) -> Option<usize> {
    let mut clicked = None;
    egui::Frame::new()
        .fill(TILE_BG)
        .stroke(Stroke::new(1.0_f32, CARD_BORDER))
        .corner_radius(CornerRadius::same(12))
        .inner_margin(egui::Margin::same(3))
        .show(ui, |ui| {
            ui.horizontal(|ui| {
                ui.spacing_mut().item_spacing.x = 2.0;
                let n = labels.len().max(1);
                let w = (ui.available_width() - (n as f32 - 1.0) * 2.0) / n as f32;
                for (i, label) in labels.iter().enumerate() {
                    let on = i == active;
                    let btn = egui::Button::new(
                        RichText::new(*label)
                            .size(13.0)
                            .strong()
                            .color(if on { ON_PRIMARY_CONTAINER } else { TEXT_DIM }),
                    )
                    .fill(if on { ACCENT_ACTIVE } else { Color32::TRANSPARENT })
                    .stroke(Stroke::NONE)
                    .corner_radius(CornerRadius::same(9))
                    .min_size(Vec2::new(w, (height - 6.0).max(28.0)));
                    if ui.add(btn).clicked() {
                        clicked = Some(i);
                    }
                }
            });
        });
    clicked
}

fn m3_tonal_button(ui: &mut egui::Ui, label: &str, emphasized: bool, w: f32, h: f32) -> bool {
    let fill = if emphasized { ACCENT_ACTIVE } else { TILE_BG };
    let fg = if emphasized { ON_PRIMARY_CONTAINER } else { TEXT_PRIMARY };
    let stroke = if emphasized {
        Stroke::NONE
    } else {
        Stroke::new(1.0_f32, CARD_BORDER)
    };
    ui.add(
        egui::Button::new(RichText::new(label).size(13.0).strong().color(fg))
            .fill(fill)
            .stroke(stroke)
            .corner_radius(CornerRadius::same(24))
            .min_size(Vec2::new(w, h)),
    )
    .clicked()
}

fn m3_primary_button(ui: &mut egui::Ui, label: &str, w: f32, h: f32) -> bool {
    ui.add(
        egui::Button::new(RichText::new(label).size(14.0).strong().color(ON_PRIMARY))
            .fill(ACCENT)
            .stroke(Stroke::NONE)
            .corner_radius(CornerRadius::same(24))
            .min_size(Vec2::new(w, h)),
    )
    .clicked()
}

fn m3_filter_chip(ui: &mut egui::Ui, label: &str, selected: bool, w: f32, h: f32) -> bool {
    let fill = if selected { ACCENT_ACTIVE } else { Color32::TRANSPARENT };
    let fg = if selected { ON_PRIMARY_CONTAINER } else { TEXT_DIM };
    let border = if selected { ACCENT } else { CARD_BORDER };
    ui.add(
        egui::Button::new(RichText::new(label).size(12.5).strong().color(fg))
            .fill(fill)
            .stroke(Stroke::new(1.0_f32, border))
            .corner_radius(CornerRadius::same(12))
            .min_size(Vec2::new(w, h)),
    )
    .clicked()
}

fn m3_metric_tile(
    ui: &mut egui::Ui,
    label: &str,
    value: &str,
    unit: &str,
    bar: Option<(f32, Color32)>,
    width: f32,
) {
    let inner_w = (width - 16.0).max(40.0);
    let inner_h = 50.0;
    egui::Frame::new()
        .fill(TILE_BG)
        .corner_radius(CornerRadius::same(12))
        .inner_margin(egui::Margin::symmetric(8, 10))
        .show(ui, |ui| {
            ui.allocate_ui_with_layout(
                Vec2::new(inner_w, inner_h),
                egui::Layout::top_down(egui::Align::LEFT),
                |ui| {
                    ui.set_min_width(inner_w);
                    ui.set_max_width(inner_w);
                    ui.set_min_height(inner_h);
                    ui.set_max_height(inner_h);
                    ui.spacing_mut().item_spacing.y = 4.0;
                    ui.add(
                        egui::Label::new(RichText::new(label).size(11.0).strong().color(TEXT_MUTED))
                            .truncate(),
                    );
                    let val_col = bar.map_or(TEXT_PRIMARY, |(_, c)| c);
                    let val_size = if width >= 108.0 { 15.5 } else { 13.5 };
                    let val_text = if value == "-" || unit.is_empty() {
                        value.to_owned()
                    } else {
                        format!("{value} {unit}")
                    };
                    ui.add(
                        egui::Label::new(RichText::new(val_text).size(val_size).strong().color(val_col))
                            .truncate(),
                    );
                    if let Some((frac, col)) = bar {
                        let f = frac.clamp(0.0, 1.0);
                        let (rect, _) = ui.allocate_exact_size(Vec2::new(inner_w, 4.0), egui::Sense::hover());
                        ui.painter().rect_filled(rect, CornerRadius::same(2), CARD_BORDER);
                        let fill_rect = egui::Rect::from_min_size(rect.min, Vec2::new(rect.width() * f, rect.height()));
                        ui.painter().rect_filled(fill_rect, CornerRadius::same(2), col);
                    }
                },
            );
        });
}

fn m3_grid_cell(ui: &mut egui::Ui, key: &str, value: &str, width: f32) {
    let inner_w = (width - 20.0).max(56.0);
    let inner_h = 38.0;
    egui::Frame::new()
        .fill(TILE_BG)
        .corner_radius(CornerRadius::same(12))
        .inner_margin(egui::Margin::symmetric(10, 8))
        .show(ui, |ui| {
            ui.allocate_ui_with_layout(
                Vec2::new(inner_w, inner_h),
                egui::Layout::top_down(egui::Align::LEFT),
                |ui| {
                    ui.set_min_width(inner_w);
                    ui.set_max_width(inner_w);
                    ui.set_min_height(inner_h);
                    ui.set_max_height(inner_h);
                    ui.spacing_mut().item_spacing.y = 2.0;
                    ui.add(egui::Label::new(RichText::new(key).size(10.5).color(TEXT_MUTED)).truncate());
                    ui.add(
                        egui::Label::new(RichText::new(value).size(12.5).strong().monospace().color(TEXT_PRIMARY))
                            .truncate(),
                    );
                },
            );
        });
}

pub(crate) fn format_mode_tag(
    tech: nas::Technology,
    nr_state: Nr5gState,
    serving_radios: &[u8],
    rf_bands: &[nas::RfBandEntry],
) -> &'static str {
    let has_lte = serving_radios.contains(&nas::RADIO_LTE)
        || rf_bands.iter().any(|b| b.radio == nas::RADIO_LTE);
    match (tech, nr_state) {
        (nas::Technology::G5, Nr5gState::Serving) if has_lte => "5G NSA",
        (
            nas::Technology::G5,
            Nr5gState::NsaOfferedUnrestricted | Nr5gState::NsaOfferedDcnrUnknown,
        ) => "5G NSA",
        (nas::Technology::G5, Nr5gState::Serving) => "5G SA",
        (nas::Technology::G5, _) => "5G NSA",
        (
            _,
            Nr5gState::NsaOfferedUnrestricted
            | Nr5gState::NsaOfferedDcnrUnknown
            | Nr5gState::NsaOfferedDcnrRestricted,
        ) => "4G · NSA",
        (other, _) => other.as_str(),
    }
}

fn extract_hero_rf(snap: &NetworkSnapshot) -> (String, f32, Color32, String, f32, Color32, String, f32, Color32) {
    let rsrp = snap
        .signal
        .as_ref()
        .and_then(|s| s.nr_rsrp_dbm.or(s.lte_rsrp_dbm).map(|v| v as f32))
        .or_else(|| snap.cell_location.as_ref().and_then(|c| c.nr5g.as_ref()).map(|n| n.rsrp_dbm()));
    let rsrq = snap
        .signal
        .as_ref()
        .and_then(|s| s.nr_rsrq_db.map(|v| v as f32).or_else(|| s.lte_rsrq_db.map(|v| v as f32)))
        .or_else(|| snap.cell_location.as_ref().and_then(|c| c.nr5g.as_ref()).map(|n| n.rsrq_db()));
    let sinr = snap
        .signal
        .as_ref()
        .and_then(|s| s.nr_snr_db.or(s.lte_snr_db))
        .or_else(|| snap.cell_location.as_ref().and_then(|c| c.nr5g.as_ref()).map(|n| n.snr_db()));

    let (p_txt, p_f, p_c) = match rsrp {
        Some(v) => {
            let f = ((v + 125.0) / 50.0).clamp(0.05, 1.0);
            let c = if v >= -95.0 { OK_COLOR } else if v >= -110.0 { WARN_COLOR } else { ERR_COLOR };
            (format!("{v:.0}"), f, c)
        }
        None => ("-".to_owned(), 0.0, TEXT_MUTED),
    };
    let (q_txt, q_f, q_c) = match rsrq {
        Some(v) => {
            let f = ((v + 20.0) / 17.0).clamp(0.05, 1.0);
            let c = if v >= -12.0 { OK_COLOR } else if v >= -16.0 { WARN_COLOR } else { ERR_COLOR };
            (format!("{v:.0}"), f, c)
        }
        None => ("-".to_owned(), 0.0, TEXT_MUTED),
    };
    let (s_txt, s_f, s_c) = match sinr {
        Some(v) => {
            let f = ((v + 5.0) / 30.0).clamp(0.05, 1.0);
            let c = if v >= 13.0 { OK_COLOR } else if v >= 3.0 { WARN_COLOR } else { ERR_COLOR };
            (format!("{v:.1}"), f, c)
        }
        None => ("-".to_owned(), 0.0, TEXT_MUTED),
    };
    (p_txt, p_f, p_c, q_txt, q_f, q_c, s_txt, s_f, s_c)
}

fn touch_button(ui: &mut egui::Ui, label: &str, fill: Color32, w: f32, h: f32) -> bool {
    ui.add(
        egui::Button::new(RichText::new(label).size(13.5).strong().color(TEXT_PRIMARY))
            .fill(fill)
            .stroke(Stroke::new(1.0_f32, CARD_BORDER))
            .corner_radius(CornerRadius::same(24))
            .min_size(Vec2::new(w, h)),
    )
    .clicked()
}

fn choice_button(ui: &mut egui::Ui, label: &str, selected: bool, w: f32, h: f32) -> bool {
    let fill = if selected { ACCENT_ACTIVE } else { TILE_BG };
    let stroke = Stroke::new(
        if selected { 1.5_f32 } else { 1.0_f32 },
        if selected { ACCENT } else { CARD_BORDER },
    );
    ui.add(
        egui::Button::new(
            RichText::new(label)
                .size(13.0)
                .strong()
                .color(if selected { ON_PRIMARY_CONTAINER } else { TEXT_DIM }),
        )
        .fill(fill)
        .stroke(stroke)
        .corner_radius(CornerRadius::same(12))
        .min_size(Vec2::new(w, h)),
    )
    .clicked()
}

/// Build a `SelectionUpdate` for the Band Lock tab that works cleanly on SM8750:
/// - Never sends an all-zero LTE mask when NR bands are enabled; instead clears the LTE bit
///   from `mode_pref` (and ensures `NR5G` is set).
/// - Never sends all-zero NR masks when LTE bands are enabled; instead clears the NR5G bit
///   from `mode_pref` (and ensures `LTE` is set).
/// - When both LTE and NR bands are selected, ensures both `LTE` and `NR5G` bits are enabled
///   so re-enabling LTE after an all-off apply takes effect immediately.
fn build_band_lock_update(
    lte: &[u16],
    sa: &[u16],
    nsa: &[u16],
    cur_mode_pref: Option<u16>,
    permanent: bool,
) -> SelectionUpdate {
    let has_lte = !lte.is_empty();
    let has_nr = !sa.is_empty() || !nsa.is_empty();
    let base_mode = cur_mode_pref.unwrap_or(rat_mode::NR5G_LTE);

    match (has_lte, has_nr) {
        (false, true) => SelectionUpdate {
            mode_pref: Some((base_mode & !rat_mode::LTE) | rat_mode::NR5G),
            ext_lte_band_pref: None,
            nr5g_sa_band_pref: Some(bands_to_mask_words::<8>(sa)),
            nr5g_nsa_band_pref: Some(bands_to_mask_words::<8>(nsa)),
            permanent,
            ..SelectionUpdate::default()
        },
        (true, false) => SelectionUpdate {
            mode_pref: Some((base_mode & !rat_mode::NR5G) | rat_mode::LTE),
            ext_lte_band_pref: Some(bands_to_mask_words::<4>(lte)),
            nr5g_sa_band_pref: None,
            nr5g_nsa_band_pref: None,
            permanent,
            ..SelectionUpdate::default()
        },
        (true, true) => SelectionUpdate {
            mode_pref: Some(base_mode | rat_mode::LTE | rat_mode::NR5G),
            ext_lte_band_pref: Some(bands_to_mask_words::<4>(lte)),
            nr5g_sa_band_pref: Some(bands_to_mask_words::<8>(sa)),
            nr5g_nsa_band_pref: Some(bands_to_mask_words::<8>(nsa)),
            permanent,
            ..SelectionUpdate::default()
        },
        (false, false) => SelectionUpdate {
            ext_lte_band_pref: Some([0; 4]),
            nr5g_sa_band_pref: Some([0; 8]),
            nr5g_nsa_band_pref: Some([0; 8]),
            permanent,
            ..SelectionUpdate::default()
        },
    }
}

/// Compare the requested `SelectionUpdate` against a fresh `GetSystemSelectionPreference (0x0034)` read-back.
fn check_update_readback(update: &SelectionUpdate, actual: &SelectionPreferences) -> Vec<String> {
    let mut mismatches = Vec::new();
    if let Some(want_mode) = update.mode_pref {
        if actual.mode_pref != Some(want_mode) {
            let got = actual
                .mode_pref
                .map_or("-".to_owned(), |m| format!("{m:#06x}"));
            mismatches.push(format!("mode={got} (want {want_mode:#06x})"));
        }
    }
    if let Some(want_lte) = update.ext_lte_band_pref {
        if actual.effective_lte_mask() != want_lte {
            mismatches.push("LTE bands mismatch".to_owned());
        }
    }
    if let Some(want_sa) = update.nr5g_sa_band_pref {
        if actual.nr5g_sa_band_pref.unwrap_or([0; 8]) != want_sa {
            mismatches.push("NR-SA bands mismatch".to_owned());
        }
    }
    if let Some(want_nsa) = update.nr5g_nsa_band_pref {
        if actual.nr5g_nsa_band_pref.unwrap_or([0; 8]) != want_nsa {
            mismatches.push("NR-NSA bands mismatch".to_owned());
        }
    }
    mismatches
}

pub fn run_with_sim(initial_sim_slot: u8) -> Result<(), eframe::Error> {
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
        Box::new(move |cc| Ok(Box::new(QmiApp::new(cc, initial_sim_slot)))),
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

    #[test]
    fn m3_width_helpers_never_overflow_narrow_viewports() {
        for viewport in [320.0_f32, 360.0, 412.0, 460.0] {
            let card_w = (viewport - 34.0).max(200.0);
            let inner_w = compute_card_inner_w(card_w);
            let tile_w = compute_tile_w(inner_w, 3, 8.0);
            let cell_w = compute_tile_w(inner_w, 2, 8.0);
            assert!(tile_w * 3.0 + 16.0 <= inner_w + 0.01, "3-col tiles overflow at {viewport}");
            assert!(cell_w * 2.0 + 8.0 <= inner_w + 0.01, "2-col cells overflow at {viewport}");
        }
    }

    #[test]
    fn empty_lte_bands_clears_lte_from_mode_pref_instead_of_zero_mask() {
        // Case 1: LTE cleared, NR-SA kept -> drop LTE bit, omit zero LTE mask.
        let u1 = build_band_lock_update(&[], &[78], &[], Some(rat_mode::NR5G_LTE), true);
        assert_eq!(u1.mode_pref, Some(rat_mode::NR5G_ONLY));
        assert_eq!(u1.ext_lte_band_pref, None);
        assert_eq!(u1.nr5g_sa_band_pref, Some(bands_to_mask_words::<8>(&[78])));
        assert!(u1.permanent);

        // Case 1b: Preserve GSM/UMTS when base mode was AUTO_ALL.
        let u1b = build_band_lock_update(&[], &[78], &[78], Some(rat_mode::AUTO_ALL), false);
        assert_eq!(u1b.mode_pref, Some(rat_mode::AUTO_ALL & !rat_mode::LTE));
        assert_eq!(u1b.ext_lte_band_pref, None);

        // Case 2: NR cleared, LTE kept -> drop NR5G bit, omit zero NR masks.
        let u2 = build_band_lock_update(&[1, 3], &[], &[], Some(rat_mode::NR5G_LTE), false);
        assert_eq!(u2.mode_pref, Some(rat_mode::LTE_ONLY));
        assert_eq!(u2.nr5g_sa_band_pref, None);
        assert_eq!(u2.nr5g_nsa_band_pref, None);
        assert_eq!(u2.ext_lte_band_pref, Some(bands_to_mask_words::<4>(&[1, 3])));

        // Case 3: Re-enabling LTE bands from NR5G_ONLY -> turns LTE bit back on.
        let u3 = build_band_lock_update(&[3], &[78], &[], Some(rat_mode::NR5G_ONLY), false);
        assert_eq!(u3.mode_pref, Some(rat_mode::NR5G_LTE));
        assert_eq!(u3.ext_lte_band_pref, Some(bands_to_mask_words::<4>(&[3])));

        // Read-back verification detects mismatch and passes on match.
        let ok_prefs = SelectionPreferences {
            mode_pref: Some(rat_mode::NR5G_ONLY),
            nr5g_sa_band_pref: Some(bands_to_mask_words::<8>(&[78])),
            nr5g_nsa_band_pref: Some([0; 8]),
            ..SelectionPreferences::default()
        };
        assert!(check_update_readback(&u1, &ok_prefs).is_empty());

        let bad_prefs = SelectionPreferences {
            mode_pref: Some(rat_mode::NR5G_LTE),
            nr5g_sa_band_pref: Some(bands_to_mask_words::<8>(&[78])),
            nr5g_nsa_band_pref: Some([0; 8]),
            ..SelectionPreferences::default()
        };
        let mm = check_update_readback(&u1, &bad_prefs);
        assert_eq!(mm.len(), 1);
        assert!(mm[0].contains("mode=0x0050"));
    }

    #[test]
    fn formats_5g_sa_nsa_and_4g_mode_tags() {
        let nr_band = vec![nas::RfBandEntry {
            radio: nas::RADIO_5GNR,
            band_enum: 269,
            band_name: "NR n78".to_owned(),
            channel: 633984,
            bandwidth: Some(17),
        }];
        let lte_band = vec![nas::RfBandEntry {
            radio: nas::RADIO_LTE,
            band_enum: 122,
            band_name: "LTE B3".to_owned(),
            channel: 1650,
            bandwidth: Some(5),
        }];

        assert_eq!(format_mode_tag(nas::Technology::G5, Nr5gState::Serving, &[nas::RADIO_5GNR], &nr_band), "5G SA");
        assert_eq!(format_mode_tag(nas::Technology::G5, Nr5gState::Serving, &[nas::RADIO_LTE, nas::RADIO_5GNR], &nr_band), "5G NSA");
        assert_eq!(format_mode_tag(nas::Technology::G5, Nr5gState::Serving, &[nas::RADIO_5GNR], &lte_band), "5G NSA");
        assert_eq!(format_mode_tag(nas::Technology::G5, Nr5gState::NsaOfferedUnrestricted, &[nas::RADIO_LTE], &lte_band), "5G NSA");
        assert_eq!(format_mode_tag(nas::Technology::G5, Nr5gState::NsaOfferedDcnrUnknown, &[nas::RADIO_LTE], &lte_band), "5G NSA");
        assert_eq!(format_mode_tag(nas::Technology::G4, Nr5gState::NsaOfferedDcnrRestricted, &[nas::RADIO_LTE], &lte_band), "4G · NSA");
        assert_eq!(format_mode_tag(nas::Technology::G4, Nr5gState::NotOffered, &[nas::RADIO_LTE], &lte_band), "4G");
    }
}
