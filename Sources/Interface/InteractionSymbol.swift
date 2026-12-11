/// The symbol that stands for a message or a call where there is no picture of it.
///
/// Some system symbols may only stand for one product of Apple's (`Documentation/Lessons.md`):
/// `message` for Messages and `video` for FaceTime. Each is shown only for an interaction in
/// that app; one in any other app shows a symbol free of restrictions, `bubble` or `phone`.
nonisolated enum InteractionSymbol {
    /// Apple's Messages, on every platform, in lower case.
    private static let messages = "com.apple.mobilesms"
    /// Apple's FaceTime, on every platform, in lower case.
    private static let faceTime = "com.apple.facetime"

    /// - Returns: `message` for a message in Messages, or one the system gave without an app,
    ///   which is its own; `video` for a call in FaceTime that is not said to be an audio
    ///   call; `phone`, which is free of restrictions, for every other call, Apple's Phone
    ///   among them; `bubble` for anything else.
    static func name(for interaction: InteractionValue) -> String {
        let app = interaction.bundleID?.lowercased()
        if interaction.isCall {
            return app == faceTime && interaction.type != "INStartAudioCallIntent" ? "video" : "phone"
        }
        return interaction.type == "INSendMessageIntent" && (app == nil || app == messages) ? "message" : "bubble"
    }
}
