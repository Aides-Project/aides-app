/// Fixed host implementations. The wire marker does not make a profile callable.
enum GroupAdapters {
    static let all: [any ServiceAdapter.Type] = [
        GroupS01a.self,
        GroupS01b.self,
        GroupS02.self,
        GroupS03a.self,
        GroupS03b.self,
        GroupS03c.self,
        GroupS04.self,
        GroupS05.self,
        GroupS06a.self,
        GroupS06b.self,
        GroupS07a.self,
        GroupS07b.self,
        GroupS08.self,
        GroupS09.self,
        GroupS10a.self,
        GroupS10b.self,
        GroupS11.self,
        GroupS12.self,
        GroupS12orders.self,
        GroupS15a.self,
        GroupS15b.self,
        GroupX03a.self,
        GroupX03b.self,
        GroupX03c.self,
    ]
}
