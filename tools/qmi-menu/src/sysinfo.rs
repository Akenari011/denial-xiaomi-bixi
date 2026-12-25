//! Read-only local kernel version and Qualcomm modem driver module inspection.

use std::fs;
use std::path::Path;

/// Driver modules checked under `/sys/module/<name>`.
pub const MODEM_MODULES: &[&str] = &["qcom_q6v5_pas", "ipa", "qrtr", "rmnet"];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ModuleStatus {
    pub name: String,
    pub present: bool,
    /// e.g. `"live"`, `"built-in"`, `"loading"`, `"not loaded"`.
    pub state: String,
    pub refcnt: Option<i64>,
}

impl ModuleStatus {
    pub fn summary(&self) -> String {
        if !self.present {
            return "not loaded".to_owned();
        }
        match self.refcnt {
            Some(rc) => format!("{} (ref={rc})", self.state),
            None => self.state.clone(),
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HostSystemInfo {
    pub kernel_release: Option<String>,
    pub proc_version: Option<String>,
    pub modules: Vec<ModuleStatus>,
}

/// Extract the kernel release string from `/proc/version` text.
pub fn parse_kernel_release(proc_version: &str) -> Option<String> {
    let mut it = proc_version.split_whitespace();
    let first = it.next()?;
    if first.eq_ignore_ascii_case("linux") && it.next().is_some_and(|w| w.eq_ignore_ascii_case("version")) {
        it.next().map(|s| s.to_owned())
    } else {
        Some(first.to_owned())
    }
}

/// Inspect one module directory under `sys_module_root`.
pub fn inspect_module_in(sys_module_root: &Path, name: &str) -> ModuleStatus {
    let dir = sys_module_root.join(name);
    if !dir.is_dir() {
        return ModuleStatus {
            name: name.to_owned(),
            present: false,
            state: "not loaded".to_owned(),
            refcnt: None,
        };
    }
    let state = fs::read_to_string(dir.join("initstate"))
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "built-in".to_owned());
    let refcnt = fs::read_to_string(dir.join("refcnt"))
        .ok()
        .and_then(|s| s.trim().parse::<i64>().ok());
    ModuleStatus {
        name: name.to_owned(),
        present: true,
        state,
        refcnt,
    }
}

/// Collect kernel and driver module status from arbitrary roots (testable with fixtures).
pub fn collect_host_info_from(
    proc_version_path: &Path,
    osrelease_path: &Path,
    sys_module_root: &Path,
) -> HostSystemInfo {
    let proc_version = fs::read_to_string(proc_version_path)
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    let osrelease = fs::read_to_string(osrelease_path)
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty());
    let kernel_release = osrelease.or_else(|| proc_version.as_deref().and_then(parse_kernel_release));
    let modules = MODEM_MODULES
        .iter()
        .map(|m| inspect_module_in(sys_module_root, m))
        .collect();
    HostSystemInfo {
        kernel_release,
        proc_version,
        modules,
    }
}

/// Read live local kernel version and Qualcomm modem driver module states (read-only).
pub fn collect_host_info() -> HostSystemInfo {
    collect_host_info_from(
        Path::new("/proc/version"),
        Path::new("/proc/sys/kernel/osrelease"),
        Path::new("/sys/module"),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn parses_kernel_release_from_proc_version() {
        let pv = "Linux version 7.3.7-bixi-k77 (builder@ci) (gcc 14) #1 SMP PREEMPT";
        assert_eq!(parse_kernel_release(pv).as_deref(), Some("7.3.7-bixi-k77"));
        assert_eq!(parse_kernel_release("6.12.1-custom").as_deref(), Some("6.12.1-custom"));
        assert_eq!(parse_kernel_release("   "), None);
    }

    #[test]
    fn inspects_module_states_from_fixture_dir() {
        let uniq = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("bixi_qmi_sysinfo_{}_{uniq}", std::process::id()));
        let sys_mod = root.join("module");
        fs::create_dir_all(sys_mod.join("qcom_q6v5_pas")).unwrap();
        fs::write(sys_mod.join("qcom_q6v5_pas/initstate"), "live\n").unwrap();
        fs::write(sys_mod.join("qcom_q6v5_pas/refcnt"), "1\n").unwrap();
        fs::create_dir_all(sys_mod.join("ipa")).unwrap(); // built-in (no initstate)
        let pv_path = root.join("version");
        let osrel_path = root.join("osrelease");
        fs::write(&pv_path, "Linux version 7.3.7-bixi (gcc) #1\n").unwrap();

        let info = collect_host_info_from(&pv_path, &osrel_path, &sys_mod);
        assert_eq!(info.kernel_release.as_deref(), Some("7.3.7-bixi"));
        assert_eq!(info.modules.len(), 4);
        assert_eq!(info.modules[0].name, "qcom_q6v5_pas");
        assert!(info.modules[0].present);
        assert_eq!(info.modules[0].summary(), "live (ref=1)");
        assert_eq!(info.modules[1].name, "ipa");
        assert!(info.modules[1].present);
        assert_eq!(info.modules[1].summary(), "built-in");
        assert_eq!(info.modules[2].name, "qrtr");
        assert!(!info.modules[2].present);
        assert_eq!(info.modules[2].summary(), "not loaded");

        let _ = fs::remove_dir_all(&root);
    }
}
