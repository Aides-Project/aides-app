import AidesCore
import Foundation

enum AppleSourceCopy {
    static func title(_ id: String) -> String {
        switch id {
        case "apple.calendar": L10n.text("Calendar")
        case "apple.reminders": L10n.text("Reminders")
        case "apple.contacts": L10n.text("Contacts")
        case "apple.dictionary": L10n.text("Dictionary")
        case "apple.translation": L10n.text("Apple Translation")
        case "apple.weather": L10n.text("Apple Weather")
        case "apple.pages": L10n.text("Pages for Mac")
        case "apple.numbers": L10n.text("Numbers for Mac")
        case "apple.keynote": L10n.text("Keynote for Mac")
        case "apple.notes": L10n.text("Apple Notes")
        case "apple.shortcuts": L10n.text("Shortcuts")
        case "apple.photos": L10n.text("Photos")
        case "apple.maps": L10n.text("Apple Maps")
        case "apple.music": L10n.text("Apple Music")
        case "apple.files": L10n.text("Finder and Quick Look")
        default: L10n.text("Unavailable")
        }
    }

    static func operation(_ id: String) -> String {
        switch id {
        case "addslide": L10n.text("Add a slide")
        case "addtoalbum": L10n.text("Add to an album")
        case "append": L10n.text("Append items")
        case "availability": L10n.text("Check language support")
        case "browse": L10n.text("Browse files")
        case "cells": L10n.text("Edit cells")
        case "chart": L10n.text("Edit charts")
        case "columns": L10n.text("Edit columns")
        case "complete": L10n.text("Mark as complete")
        case "create": L10n.text("Create")
        case "createalbum": L10n.text("Create an album")
        case "createplaylist": L10n.text("Create a playlist")
        case "delete": L10n.text("Delete")
        case "details": L10n.text("Details")
        case "download": L10n.text("Download")
        case "duplicate": L10n.text("Duplicate a slide")
        case "duplicates": L10n.text("Find possible duplicates")
        case "export": L10n.text("Export")
        case "forecast": L10n.text("Get a forecast")
        case "format": L10n.text("Edit formatting")
        case "formula": L10n.text("Edit formulas")
        case "geocode": L10n.text("Find coordinates")
        case "get": L10n.text("View details")
        case "grapher": L10n.text("Open the selected file in Grapher")
        case "image": L10n.text("Insert images")
        case "import": L10n.text("Import")
        case "inspect": L10n.text("Inspect the selection")
        case "layout": L10n.text("Change slide layout")
        case "list": L10n.text("List items")
        case "locate": L10n.text("Use current location")
        case "lookup": L10n.text("Look up words")
        case "next": L10n.text("Next slide")
        case "notes": L10n.text("Edit presenter notes")
        case "open": L10n.text("Open")
        case "page": L10n.text("Edit pages")
        case "paragraph": L10n.text("Edit paragraphs")
        case "pick": L10n.text("Choose photos")
        case "present": L10n.text("Start a slideshow")
        case "preview": L10n.text("Preview")
        case "previous": L10n.text("Previous slide")
        case "read": L10n.text("Read")
        case "removefromalbum": L10n.text("Remove from an album")
        case "reopen": L10n.text("Mark as incomplete")
        case "reorder": L10n.text("Reorder slides")
        case "replace": L10n.text("Replace text")
        case "reveal": L10n.text("Show the selected file in Finder")
        case "route": L10n.text("Get directions")
        case "rows": L10n.text("Edit rows")
        case "run": L10n.text("Run the selected shortcut")
        case "savecopy": L10n.text("Save a copy")
        case "search": L10n.text("Search")
        case "section": L10n.text("Edit sections")
        case "sheet": L10n.text("Edit sheets")
        case "sort": L10n.text("Sort")
        case "stop": L10n.text("Stop the slideshow")
        case "style": L10n.text("Edit styles")
        case "table": L10n.text("Edit tables")
        case "templates": L10n.text("List templates")
        case "text": L10n.text("Edit text")
        case "translate": L10n.text("Translate")
        case "update": L10n.text("Update")
        default: L10n.text("Unavailable")
        }
    }

}

extension AppleSourceCopy {
    static func permission(_ operation: ComponentJSON) -> String {
        let impact = ComponentImpact.labels(operation.strings("effects")).joined(separator: ", ")
        return [Self.operation(operation.fieldID), impact].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
