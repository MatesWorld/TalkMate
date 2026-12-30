/// What Settings says is in use.
public enum SettingsSummary {
    public static let notDownloaded = "Not downloaded"

    /// Gemini Smart, Lite and imported models use their own formatting. GPT-Realtime-2.1 and a
    /// separate cleanup provider follow the user's writing style and format.
    public static func followsStyle(api: PersonalAPIChoice, model: CleanupModel) -> Bool {
        !api.usesSmart && (api.usesRealtime || api.cloudCleanup != nil || (model != .lite && !model.isCustom))
    }

    /// What AI Text Cleanup's row says, such as "MiniDictate 01 · Casual". `model` is what cleans,
    /// nil until it is downloaded. `style` is nil for a model that ignores it, and the format with it.
    public static func cleanup(on: Bool, model: String?, style: String?, format: WritingFormat) -> String {
        guard on else { return "Off" }
        guard let model else { return notDownloaded }
        guard let style else { return model }
        return [model, style, format == .email ? "Email" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}
