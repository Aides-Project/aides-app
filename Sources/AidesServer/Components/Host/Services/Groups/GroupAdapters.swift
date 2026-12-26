/// Fixed host implementations. The wire marker does not make a profile callable.
enum GroupAdapters {
    static let all: [any ServiceAdapter.Type] = [
        GroupS01a.self,
        GroupS10a.self,
        GroupS15a.self,
    ]
}
