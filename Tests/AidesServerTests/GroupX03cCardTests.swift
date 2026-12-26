import Foundation
import Testing
@testable import AidesServer

struct GroupX03cCardTests {
    let fixture = [
        "BEGIN:VCARD","VERSION:3.0","UID:unique","FN:Ji\\, 林","N:林;Ji;;;",
        "ORG:Sky\\; Lab;Engineering","item1.TEL;TYPE=voice;TYPE=home:+12025550100",
        "item1.X-ABLabel:Cabin","TEL;TYPE=\"work,voice\":+12025550101",
        "EMAIL;TYPE=work:work@example.invalid","PHOTO;ENCODING=b;TYPE=JPEG:AAAA",
        " BBBB","X-PRIVATE;X-META=\"x:y;z\":literal","END:VCARD",""
    ].joined(separator:"\r\n")

    @Test func editOneItemWithoutTranscodingOthers() throws {
        let doc = try CardDocument(fixture)
        #expect(doc.editable)
        #expect(doc.name == "Ji, 林")
        #expect(doc.organization == "Sky; Lab")
        #expect(try doc.details("phone").map(\.label) == ["Cabin","work,voice"])
        let updated = try doc.changing(field:"phone",index:2,previous:"+12025550101",value:"+12025550102")
        #expect(updated.data == Data(fixture.replacingOccurrences(of:"101\r\n",with:"102\r\n").utf8))
        let org = try doc.changing(field:"organization",index:0,previous:"Sky; Lab",value:"A;B")
        #expect(org.data == Data(fixture.replacingOccurrences(of:"Sky\\; Lab",with:"A\\;B").utf8))
        let add = try doc.changing(field:"email",index:0,previous:"",value:"other@example.invalid")
        #expect(try add.details("email").map(\.value) == ["work@example.invalid","other@example.invalid"])
    }

    @Test func malformedAndUnversionedDataNeverBecomeWritable() throws {
        for bad in ["","BEGIN:VCARD\nFN:X","BEGIN:VCARD\nFN:X\nEND:VCARD\n" + fixture] {
            #expect(throws:ComponentAdapterError.self) { try CardDocument(bad) }
        }
        for marker in ["UID:other","VERSION:2.1","FN:other","KIND:group","X-EXTRA;ENCODING=QUOTED-PRINTABLE:abc"] {
            let doc = try CardDocument(fixture.replacingOccurrences(of:"END:VCARD",with:marker+"\r\nEND:VCARD"))
            #expect(!doc.editable)
            #expect(throws:ComponentAdapterError.denied) {
                try doc.changing(field:"name",index:0,previous:doc.name,value:"new")
            }
        }
        let partial = try CardDocument("BEGIN:VCARD\nFN:Alex\nORG:Lab\nEND:VCARD")
        #expect(!partial.editable)
        let doc = try CardDocument(fixture)
        #expect(throws:ComponentAdapterError.conflict) {
            try doc.changing(field:"phone",index:1,previous:"+12025550101",value:"+12025550103")
        }
        #expect(throws:ComponentAdapterError.invalid) {
            try doc.changing(field:"name",index:0,previous:doc.name,value:"Test\r\nTEL:1")
        }
    }

    @Test func utf8FoldingEscapesAndTelephoneURIs() throws {
        let name = String(repeating:"李\\,;",count:25)
        let doc = try CardDocument.create(id:UUID(),name:name,organization:"Lab",phone:"",email:"")
        #expect(doc.name == name)
        #expect(String(decoding:doc.data,as:UTF8.self).components(separatedBy:"\r\n").allSatisfy { $0.utf8.count <= 75 })
        let card = try CardDocument("BEGIN:VCARD\r\nVERSION:4.0\r\nFN:X\r\nUID:urn:uuid:abc\r\nTEL;VALUE=uri:tel:+12025550100\r\nEND:VCARD\r\n")
        let changed = try card.changing(field:"phone",index:1,previous:"+12025550100",value:"+12025550105")
        #expect(String(decoding:changed.data,as:UTF8.self).contains("TEL;VALUE=uri:tel:+12025550105"))
    }
}
