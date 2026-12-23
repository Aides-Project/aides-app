/// Explicit allowlist of adapters compiled into the desktop executable. Add a
/// service here only when both its picker and scoped executor are available.
@MainActor
enum AppleDesktopAdapters {
    static func make() -> [any AppleServiceAdapter] {
        [
            AppleCalendarAdapter(),
            AppleRemindersAdapter(),
            AppleContactsAdapter(),
            AppleDictionaryAdapter(),
            AppleTranslationAdapter(),
            AppleWeatherAdapter(),
            ApplePagesAdapter(),
            AppleNumbersAdapter(),
            AppleKeynoteAdapter(),
            AppleNotesAdapter(),
            AppleShortcutsAdapter(),
            ApplePhotosAdapter(),
            AppleMapsAdapter(),
            AppleMusicAdapter(),
            AppleFilesAdapter()
        ]
    }
}
