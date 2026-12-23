/// Approved wording is part of the original summary. Only these complete
/// host-authored lines may be localized, never component or user content.
package enum AppleImpact: String, CaseIterable, Sendable {
    case calendar = "Changes may sync to other devices and notify people who share the calendar."
    case occurrence = "This occurrence only"
    case future = "This occurrence and all following occurrences"
    case reminders = "Apple Reminders handles alerts. Changes may sync to other devices and be visible to anyone sharing the list."
    case complete = "Completing a repeating reminder may create the next occurrence."
    case deleteReminder = "Deleting a repeating reminder may affect future occurrences."
    case noteOpen = "Notes will open on the selected Mac."
    case noteWrite = "Changes to Apple Notes may sync to other devices."
    case shortcut = "Aides cannot verify this shortcut’s steps or destinations. It may send data externally or change files. Review its current steps before approving this run."
    case mapLocation = "Request the selected Mac’s location once. You can choose a point manually instead."
    case mapOpen = "Open this point in Apple Maps on the selected Mac."
    case mapRequest = "Send this request to Apple Maps from the selected Mac."
    case contacts = "Changes to Contacts may sync through the selected account."
    case contactSeparate = "Create a separate contact without merging possible duplicates."
    case contactAdd = "Add an entry to the selected contact. Existing entries will stay in place."
    case contactReplace = "Replace only the selected entry. Check the previous and new values."
    case contactName = "Update the supplied name or organization fields on the selected contact."
    case translation = "Download language files from Apple on the selected Mac. You may need to confirm there."
    case weather = "Request a forecast from Apple Weather for the location saved with this source."
    case iwork = "The app may come to the foreground on the selected Mac."
    case inspect = "Read the selected document through a temporary copy."
    case openCopy = "Open a temporary copy on the selected Mac. Changes there will not update the original."
    case newFile = "Save a new file in the selected folder. Existing files stay unchanged. The folder may sync to other devices."
    case image = "Include the picture chosen for this source in the new file."
    case pagesBody = "The supplied text replaces the template’s body."
    case pagesReplace = "Replace all text in the selected object. Formatting may change."
    case pagesFind = "Replace the matching text in the selected object. Formatting may change."
    case pagesParagraph = "Replace the entire selected paragraph. Formatting may change."
    case workbook = "Export the entire workbook, including other sheets and tables."
    case csv = "Export only the displayed values in the selected range to CSV."
    case rows = "This affects a whole row in the selected table."
    case columns = "This affects a whole column in the selected table."
    case sort = "Reorder all data rows in the selected table."
    case formula = "Write a formula in the selected cell using references within the approved range."
    case keynoteNative = "The new Keynote file can include skipped slides and presenter notes."
    case keynoteInspect = "Include presenter notes for the selected slide in the result."
    case keynoteExport = "Export visible slides only, without presenter notes."
    case keynotePPTX = "PowerPoint export stops if the presentation contains skipped slides or presenter notes."
    case present = "Start a Keynote slideshow on the selected Mac. People watching its displays may see the slides. Use only a trusted, silent presentation with automatic playback off."
    case next = "Advance the current Keynote slideshow on the selected Mac. This may reveal content to viewers or end the show."
    case previous = "Go back in the current Keynote slideshow on the selected Mac. Viewers may see earlier content."
    case stop = "End the current Keynote slideshow on the selected Mac. Viewers may see the app window."
    case photoPick = "Choose one photo on the selected Mac, replacing your previous selection. Photos may download it from iCloud."
    case photoFile = "Choose one local image file on the selected Mac, replacing your previous selection."
    case photoImport = "Add a new JPEG copy to Photos without the original metadata. It may be resized, duplicate an existing photo or show personal details."
    case photoExport = "Save a new JPEG copy without the original metadata in the selected folder. The image may be resized and the folder may sync."
    case photoSync = "Changes to Photos may sync through iCloud."
    case albumCreate = "Create an empty album in Photos. Access to the new album requires separate authorization."
    case albumAdd = "Add the selected photo to the destination album and keep it in the source album."
    case albumRemove = "Remove the photo from the selected album only. The photo stays in the library."
    case musicRead = "Request library information from Apple Music using the selected Mac."
    case musicOpen = "Open the selected item’s details in Music on the selected Mac without starting playback."
    case playlistCreate = "Create an empty private playlist in your Apple Music cloud library."
    case playlistPublic = "Add one song to a public Apple Music playlist. Others may see it. Check the playlist, song and artist."
    case playlistPrivate = "Add one song to a private playlist in your Apple Music cloud library. Check the playlist, song and artist."
    case playlistUnknown = "Verify playlist visibility before adding this song to Apple Music."
    case reveal = "Reveal the item in Finder on the selected Mac. Nearby file names may be visible."
    case openFile = "Open the document in its default app on the selected Mac. The app can read its contents."
    case preview = "Show a preview on the selected Mac. Anyone viewing that screen may see the contents."
    case grapher = "Open the selected graph in Grapher on the selected Mac."
    case download = "Download the selected iCloud Drive file to the selected Mac. This uses network data and disk space."

    package static func lines(_ route: AppleRoute, input: ComponentJSON) -> [Self] {
        guard route.requiresApproval || route.effects.contains("outbound") else { return [] }
        let operation = route.operation
        switch route.profile {
        case "apple.calendar":
            if operation != "create" {
                if input["span"] == .string("this") { return [.occurrence, .calendar] }
                if input["span"] == .string("future") { return [.future, .calendar] }
            }
            return [.calendar]
        case "apple.reminders":
            if operation == "complete" { return [.reminders, .complete] }
            if operation == "delete" { return [.reminders, .deleteReminder] }
            return [.reminders]
        case "apple.contacts":
            if operation == "create" { return [.contactSeparate, .contacts] }
            if input["field"] == .string("name") { return [.contactName, .contacts] }
            return [input["entry"] == nil ? .contactAdd : .contactReplace, .contacts]
        case "apple.notes": return operation == "open" ? [.noteOpen] : [.noteWrite]
        case "apple.translation": return [.translation]
        case "apple.weather": return [.weather]
        case "apple.shortcuts": return [.shortcut]
        case "apple.pages", "apple.numbers", "apple.keynote":
            return document(route, input: input)
        case "apple.maps":
            if operation == "locate" { return [.mapLocation] }
            if operation == "open" { return [.mapOpen] }
            return [.mapRequest]
        case "apple.music":
            switch operation {
            case "open": return [.musicOpen]
            case "createplaylist": return [.playlistCreate]
            case "append":
                guard let visible = input["isPublic"]?.boolValue else { return [.playlistUnknown] }
                return visible ? [.playlistPublic] : [.playlistPrivate]
            default: return [.musicRead]
            }
        case "apple.photos":
            switch operation {
            case "pick": return input["source"] == .string("file") ? [.photoFile] : [.photoPick]
            case "import": return [.photoImport, .photoSync]
            case "export": return [.photoExport]
            case "createalbum": return [.albumCreate, .photoSync]
            case "addtoalbum": return [.albumAdd, .photoSync]
            case "removefromalbum": return [.albumRemove, .photoSync]
            default: return []
            }
        case "apple.files":
            switch operation {
            case "open": return [.openFile]
            case "reveal": return [.reveal]
            case "preview": return [.preview]
            case "grapher": return [.grapher]
            case "download": return [.download]
            case "create": return [.newFile] // Only via an approved two-ended copy.
            default: return []
            }
        default: return []
        }
    }

    private static func document(_ route: AppleRoute, input: ComponentJSON) -> [Self] {
        let keynote = route.profile == "apple.keynote"
        switch route.operation {
        case "present": return [.present]
        case "next": return [.next]
        case "previous": return [.previous]
        case "stop": return [.stop]
        case "templates": return [.iwork]
        case "open": return [.openCopy, .iwork]
        case "inspect":
            if keynote, input["includeNotes"] == .bool(true) { return [.inspect, .keynoteInspect, .iwork] }
            return [.inspect, .iwork]
        default: break
        }
        var lines: [Self] = [.iwork, .newFile]
        if keynote && route.operation != "export" { lines.append(.keynoteNative) }
        switch route.operation {
        case "export":
            if route.profile == "apple.numbers" {
                lines.append(input["format"] == .string("csv") ? .csv : .workbook)
            } else if keynote {
                lines.append(.keynoteExport)
                if input["format"] == .string("pptx") { lines.append(.keynotePPTX) }
            }
        case "image": lines.append(.image)
        case "create" where route.profile == "apple.pages" && input["text"]?.stringValue?.isEmpty == false:
            lines.append(.pagesBody)
        case "replace": lines.append(input["find"]?.stringValue?.isEmpty == false ? .pagesFind : .pagesReplace)
        case "paragraph": lines.append(.pagesParagraph)
        case "formula": lines.append(.formula)
        case "rows": lines.append(.rows)
        case "columns": lines.append(.columns)
        case "sort": lines.append(.sort)
        default: break
        }
        return lines
    }
}
