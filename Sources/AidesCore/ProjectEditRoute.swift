extension ProjectEditProtocol {
    /// These APIs have their own UI and authority checks. They must remain
    /// usable when a device has rolled back to the text-only chat client.
    package static func standalone(_ route: [String]) -> Bool {
        if route.count == 1 {
            return route == ["resource-choices"] || route == ["project-edit-device"] || route == ["project-edit-devices"]
        }
        if route.count == 3, route.first == "projects", route.last == "edit-folder" { return true }
        return route.count >= 3 && route.first == "tasks" && route[2] == "edit-results"
    }
}
