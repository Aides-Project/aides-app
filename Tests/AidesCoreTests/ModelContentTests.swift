import AidesCore
import Testing

struct ModelContentTests {
    @Test func labelsAndIdentifierSuffixesDoNotSupplyValues() {
        for text in ["Password:", "The only text on screen is “Password:”",
                     "The word designToken is in this style guide.", "请排版‘密码：’",
                     #"{"title":"Password:","count":1}"#, #"{"label":"API_key = "}"#,
                     #"["refreshToken:", "other"]"#, #"{"password":""}"#] {
            #expect(ModelContent.classify(text) == .ordinary, "\(text)")
            #expect(ModelContent.classify(text, inherited: .sensitive) == .sensitive)
        }
        #expect(ModelContent.classify("Password:", field: "password") == .credential)
        #expect(ModelContent.classify("text", inherited: .credential) == .credential)
    }

    @Test func shortValuesAndNormalizedFieldsAreProtected() {
        for text in ["password: a", "Password: !", "密码是甲", "密码是什么", "passcode is z",
                     "Bearer x", "Bearer bonds", "accessToken=x", "refreshToken: y", "id_token=a",
                     "实际token=x", "我的密码：x", "请用ｐａｓｓｗｏｒｄ＝x", "to\u{200B}ken:x",
                     #"{"password":"x"}"#, #"{"password":","}"#, #"{"token":"]"}"#,
                     "密钥：“x”", "‘口令’：甲", #"{"title":"Password:","secret":"s"}"#] {
            #expect(ModelContent.classify(text) == .credential, "\(text)")
            #expect(ModelContent.classify(text, inherited: .localOnly) == .credential)
        }
    }

    @Test func bearerCredentialsAreDelimitedEvenAfterHanText() {
        for value in ["Bearer abc-123", "请核对Bearer abc-123", "凭证ｂＥＡＲＥＲ abc-123", "use: Bearer x"] {
            #expect(ModelContent.classify(value) == .credential)
        }
        for text in ["Bearer", "说明Bearer", "Bearer 凭据格式", "StandardBearer guide",
                     "v2Bearer example", String(repeating: "a", count: 2048) + "Bearer sensitive"] {
            #expect(ModelContent.classify(text) == .ordinary)
        }
    }

    @Test func identityNumbersKeepTheirOwnMarkers() {
        for text in ["护照 VISA", "证件 PAPER", "信用卡 DEBIT", "护照 VISA 2026"] {
            #expect(ModelContent.classify(text) == .ordinary, "\(text)")
        }
        for text in ["身份证号 ABCD", "护照号码 ABCD", "护照：ABCD", "证件为ABCD",
                     "护照 A1BC", "证件 １２３４", "护照 AB٣X", "护照 AB-XY",
                     "护照 VISA，另有身份证号 ABCD"] {
            #expect(ModelContent.classify(text) == .sensitive, "\(text)")
            #expect(ModelContent.classify(text, inherited: .localOnly) == .localOnly)
        }
        #expect(ModelContent.classify("VISA", field: "护照号") == .sensitive)
    }
}
