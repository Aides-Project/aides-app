import AidesCore
import Foundation

typealias AutomationDescriptor = NSAppleEventDescriptor

/// Conversion is used only on four-byte constants from the trusted enums.
func automationCode(_ name: String) -> UInt32 {
    precondition(name.utf8.count == 4)
    return name.utf8.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
}

extension AutomationDescriptor {
    static func aeRecord(_ fields: [String: AutomationDescriptor], as type: String? = nil) throws -> AutomationDescriptor {
        let record = AutomationDescriptor.record()
        for (key, field) in fields { record.setDescriptor(field, forKeyword: automationCode(key)) }
        guard let type else { return record }
        guard let typed = record.coerce(toDescriptorType: automationCode(type)) else { throw AppleFailure.invalid }
        return typed
    }

    static func aeList(_ elements: [AutomationDescriptor]) -> AutomationDescriptor {
        let list = AutomationDescriptor.list()
        for value in elements { list.insert(value, at: 0) }
        return list
    }

    static func aeText(_ value: String, limit: Int = 524_288) throws -> AutomationDescriptor {
        guard value.utf8.count <= limit else { throw AppleFailure.tooLarge }
        guard !value.utf8.contains(0) else { throw AppleFailure.invalid }
        return AutomationDescriptor(string: value)
    }

    static func aeInteger(_ value: Int) throws -> AutomationDescriptor {
        guard let integer = Int32(exactly: value) else { throw AppleFailure.invalid }
        return AutomationDescriptor(int32: integer)
    }

    static func aeNumber(_ value: Double) throws -> AutomationDescriptor {
        guard value.isFinite else { throw AppleFailure.invalid }
        return AutomationDescriptor(double: value)
    }

    static func aeReference(_ object: AEObject) throws -> AutomationDescriptor {
        guard object.steps.count <= 16 else { throw AppleFailure.invalid }
        var from = AutomationDescriptor.null()
        for step in object.steps {
            let kind: String, form: String, key: AutomationDescriptor
            switch step {
            case let .child(type, selector):
                kind = type.rawValue
                switch selector {
                case let .index(index):
                    guard (1...1_000_000).contains(index) else { throw AppleFailure.invalid }
                    form = "indx"
                    key = try aeInteger(index)
                case let .id(value), let .name(value):
                    guard !value.isEmpty else { throw AppleFailure.invalid }
                    form = selector == .id(value) ? "ID  " : "name"
                    key = try aeText(value, limit: 4096)
                }
            case let .property(field):
                kind = "prop"
                form = "prop"
                key = AutomationDescriptor(typeCode: automationCode(field.rawValue))
            }
            from = try aeRecord([
                "want": AutomationDescriptor(typeCode: automationCode(kind)),
                "form": AutomationDescriptor(enumCode: automationCode(form)),
                "seld": key, "from": from
            ], as: "obj ")
        }
        return from
    }

    static func aeInsertion(_ object: AEObject, after: Bool) throws -> AutomationDescriptor {
        try aeRecord(["kobj": aeReference(object),
                      "kpos": AutomationDescriptor(enumCode: automationCode(after ? "afte" : "end "))], as: "insl")
    }
}

/// Refuse unexpected types instead of treating nil or a failed coercion as a
/// valid zero, empty string or "unlocked" flag.
struct AEReply {
    let descriptor: AutomationDescriptor

    var isMissing: Bool {
        descriptor.descriptorType == typeNull ||
            (descriptor.descriptorType == typeType && descriptor.typeCodeValue == automationCode("msng"))
    }

    func text() throws -> String {
        guard [typeUnicodeText, typeUTF8Text, typeUTF16ExternalRepresentation, typeChar, typeStyledText,
               typeAEText].contains(descriptor.descriptorType),
              let text = descriptor.stringValue, !text.utf8.contains(0) else { throw AppleFailure.invalid }
        guard text.utf8.count <= 1_048_576 else { throw AppleFailure.tooLarge }
        return text
    }

    func int() throws -> Int {
        let number = try double()
        guard let value = Int(exactly: number) else { throw AppleFailure.invalid }
        return value
    }

    func bool() throws -> Bool {
        guard [typeBoolean, typeTrue, typeFalse].contains(descriptor.descriptorType) else {
            throw AppleFailure.invalid
        }
        return descriptor.booleanValue
    }

    func double() throws -> Double {
        guard [typeSInt16, typeSInt32, typeSInt64, typeUInt32, typeIEEE32BitFloatingPoint,
               typeIEEE64BitFloatingPoint].contains(descriptor.descriptorType),
              let number = descriptor.coerce(toDescriptorType: DescType(typeIEEE64BitFloatingPoint))?.doubleValue,
              number.isFinite else { throw AppleFailure.invalid }
        return number
    }

    func date() throws -> Date {
        guard descriptor.descriptorType == typeLongDateTime, let date = descriptor.dateValue else {
            throw AppleFailure.invalid
        }
        return date
    }

    func url() throws -> URL {
        guard descriptor.descriptorType == typeFileURL || descriptor.descriptorType == typeAlias,
              let url = descriptor.fileURLValue, url.isFileURL else { throw AppleFailure.invalid }
        return url
    }

    /// Extract the identity, never relay an arbitrary object descriptor back
    /// to an application. open sometimes replies with a single-item list.
    func selector(_ kind: AEKind) throws -> AEKey {
        let object: AutomationDescriptor
        if descriptor.descriptorType == typeAEList {
            guard descriptor.numberOfItems == 1, let first = descriptor.atIndex(1) else { throw AppleFailure.conflict }
            object = first
        } else { object = descriptor }
        guard object.descriptorType == typeObjectSpecifier,
              object.forKeyword(automationCode("want"))?.typeCodeValue == automationCode(kind.rawValue),
              let form = object.forKeyword(automationCode("form"))?.enumCodeValue,
              let key = object.forKeyword(automationCode("seld")) else { throw AppleFailure.conflict }
        if form == automationCode("ID  ") { return .id(try AEReply(descriptor: key).text()) }
        if form == automationCode("indx") { return .index(try AEReply(descriptor: key).int()) }
        throw AppleFailure.conflict
    }
}
