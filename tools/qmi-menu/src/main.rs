#[cfg(feature = "gui")]
mod gui;

use bixi_qmi_menu::cli::{self, Command};

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let cmd = match cli::parse_args(&args) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("error: {e}");
            eprintln!("Run `bixi-qmi-menu --help` for usage.");
            std::process::exit(2);
        }
    };

    if cmd == Command::Gui {
        #[cfg(feature = "gui")]
        {
            if let Err(e) = gui::run() {
                eprintln!("GUI error: {e}");
                std::process::exit(1);
            }
            return;
        }
        #[cfg(not(feature = "gui"))]
        {
            eprintln!("This build does not include the GUI feature. Pass a CLI subcommand.");
            std::process::exit(2);
        }
    }

    if let Err(e) = cli::run_command(cmd) {
        eprintln!("error: {e}");
        std::process::exit(1);
    }
}
