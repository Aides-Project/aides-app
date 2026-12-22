extension FormatRegistration {
    static let pdf = Self(id: "pdf", engine: .native, extensions: ["pdf"],
                              actions: ["inspect", "transform"], enabled: true)
}
