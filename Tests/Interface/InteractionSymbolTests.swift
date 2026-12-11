import Foundation
import Testing
@testable import App

/// A symbol that may only stand for a product of Apple's is shown only for that product.
struct InteractionSymbolTests {
    private func symbol(_ type: String, in app: String?) -> String {
        InteractionSymbol.name(for: InteractionValue(type: type, bundleID: app, direction: "received", entities: []))
    }

    @Test func aMessageInMessagesShowsItsSymbolAndOneInAnotherAppABubble() {
        #expect(symbol("INSendMessageIntent", in: "com.apple.MobileSMS") == "message")
        #expect(symbol("INSendMessageIntent", in: "com.apple.mobilesms") == "message")
        // Without an app the message is the system's own.
        #expect(symbol("INSendMessageIntent", in: nil) == "message")
        for app in ["com.burbn.instagram", "com.atebits.Tweetie2", "net.whatsapp.WhatsApp", "com.apple.mobilemail"] {
            #expect(symbol("INSendMessageIntent", in: app) == "bubble")
        }
        // Something else that happened in Messages is not a message.
        #expect(symbol("INRequestPaymentIntent", in: "com.apple.MobileSMS") == "bubble")
        #expect(symbol("INPlayMediaIntent", in: nil) == "bubble")
    }

    @Test func aCallInFaceTimeShowsItsSymbolAndEveryOtherCallThePhone() {
        #expect(symbol("INStartCallIntent", in: "com.apple.facetime") == "video")
        #expect(symbol("INStartVideoCallIntent", in: "com.apple.FaceTime") == "video")
        #expect(symbol("INStartAudioCallIntent", in: "com.apple.facetime") == "phone")
        for app in ["com.apple.InCallService", "com.apple.mobilephone", "net.whatsapp.WhatsApp", nil] {
            #expect(symbol("INStartCallIntent", in: app) == "phone")
            #expect(symbol("INStartVideoCallIntent", in: app) == "phone")
        }
    }

    /// The system's own list says what each symbol shown may stand for: the two of Apple's
    /// apps name that app, and the two for every other app have no entry.
    @Test func theSymbolsShownForOtherAppsAreFreeOfRestrictions() throws {
        let url = URL(fileURLWithPath: "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/symbol_restrictions.strings")
        let restrictions = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String])
        #expect(restrictions["bubble"] == nil)
        #expect(restrictions["phone"] == nil)
        #expect(restrictions["message"]?.contains("Apple’s Messages app") == true)
        #expect(restrictions["video"]?.contains("Apple’s FaceTime app") == true)
    }
}
