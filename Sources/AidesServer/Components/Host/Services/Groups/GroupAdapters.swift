/// Fixed host implementations. The wire marker does not make a profile callable.
enum GroupAdapters {
    static let all: [any ServiceAdapter.Type] = [
        GroupS01a.self,
        GroupS01b.self,
        GroupS02.self,
        GroupS03a.self,
        GroupS07a.self,
        GroupS07b.self,
        GroupS10a.self,
        GroupS10b.self,
        GroupS15a.self,
        GroupS15b.self,
        GroupX03a.self,
    ]
}
