use clap::Parser;

#[derive(Parser, Debug, Clone, Default)]
#[command(name = "talkmate", about = "TalkMate - Speech to Text")]
pub struct CliArgs {
    /// Start with the main window hidden
    #[arg(long)]
    pub start_hidden: bool,

    /// Disable the system tray icon
    #[arg(long)]
    pub no_tray: bool,

    /// Toggle transcription on/off (sent to running instance)
    #[arg(long)]
    pub toggle_transcription: bool,

    /// Cancel the current operation (sent to running instance)
    #[arg(long)]
    pub cancel: bool,

    /// Enable debug mode with verbose logging
    #[arg(long)]
    pub debug: bool,

    /// Check that the app's own native speech code loads, then exit. Used as
    /// the packaged-binary smoke test in CI.
    #[arg(long)]
    pub asr_status: bool,
}
