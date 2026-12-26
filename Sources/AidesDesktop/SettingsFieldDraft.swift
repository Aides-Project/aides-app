/// One field has one editing base. Receiving a change to a sibling field must
/// neither discard this draft nor silently approve overwriting a peer's edit.
struct SettingsFieldDraft<Value: Equatable>: Equatable {
    private(set) var latest: Value
    var value: Value {
        didSet { if value == latest { conflict = false } }
    }
    private(set) var conflict = false
    var dirty: Bool { value != latest }

    init(_ value: Value) {
        self.value = value
        latest = value
    }

    mutating func receive(_ next: Value) {
        guard next != latest else { return }
        if !dirty || value == next { self = Self(next) }
        else {
            latest = next
            conflict = true
        }
    }

    mutating func keepDraft() { conflict = false }
    mutating func useLatest() { self = Self(latest) }
}
