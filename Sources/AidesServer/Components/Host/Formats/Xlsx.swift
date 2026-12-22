extension FormatRegistration {
    static let xlsx = Self(id: "xlsx", engine: .office, extensions: ["xlsx"],
                              actions: ["inspect", "transform"], enabled: true)
}
