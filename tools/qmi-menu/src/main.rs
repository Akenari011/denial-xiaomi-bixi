#[cfg(feature = "gui")]
mod gui;

use bixi_qmi_menu::cli::{self, Command};

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (cmd, cli_slot) = match cli::parse_args_with_sim(&args) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("error: {e}");
            eprintln!("Run `bixi-qmi-menu --help` for usage.");
            std::process::exit(2);
        }
    };
    let sim_slot = match cli::resolve_sim_slot(cli_slot) {
        Ok(slot) => slot,
        Err(e) => {
            eprintln!("error: {e}");
            std::process::exit(2);
        }
    };

    if cmd == Command::Gui {
        #[cfg(feature = "gui")]
        {
            if let Err(e) = gui::run_with_sim(sim_slot) {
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

    if let Err(e) = cli::run_command_for_slot(cmd, sim_slot) {
        eprintln!("error: {e}");
        std::process::exit(1);
    }
}
