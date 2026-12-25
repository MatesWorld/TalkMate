// Prevents additional console window on Windows in release, DO NOT REMOVE!!
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use clap::Parser;
use talkmate_app_lib::CliArgs;

#[cfg(windows)]
mod windows_runtime;

fn main() {
    let cli_args = CliArgs::parse();

    #[cfg(windows)]
    if !cli_args.asr_status && windows_runtime::redirect() {
        return;
    }

    #[cfg(target_os = "linux")]
    {
        // DMABUF renderer causes crashes on various GPU/display server configurations
        // See: https://github.com/tauri-apps/tauri/issues/9394
        std::env::set_var("WEBKIT_DISABLE_DMABUF_RENDERER", "1");
    }

    talkmate_app_lib::run(cli_args)
}
