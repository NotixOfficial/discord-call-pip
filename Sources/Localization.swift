import Foundation

/// User-facing text. The app ships in English; the English text is also the key, so a translation can be
/// added later as Resources/<lang>.lproj/Localizable.strings without touching the code.
@inline(__always)
func L(_ english: String) -> String {
    NSLocalizedString(english, comment: "")
}

/// Localized format string, e.g. LF("Live: %@", title).
func LF(_ english: String, _ args: CVarArg...) -> String {
    String(format: NSLocalizedString(english, comment: ""), arguments: args)
}
