/// Fixed host implementations. The wire marker does not make a profile callable.
enum GroupAdapters {
    static let all: [any ServiceAdapter.Type] = [
        GroupS01a.self,
        GroupS01b.self,
        GroupS10a.self,
        GroupS15a.self,
        GroupX03a.self,
    ]
}
