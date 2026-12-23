extension FormatRegistration {
    static let data = Self(id: "data", engine: .native, extensions: ["csv", "json", "xml", "yaml", "yml"],
                              actions: ["inspect", "transform"], enabled: true, fileLimit: 1, byteLimit: 4 << 20)
}
