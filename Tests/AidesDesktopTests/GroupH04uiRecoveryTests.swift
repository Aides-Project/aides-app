import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

extension GroupH04uiTests {
    @Test(arguments: ["discord", "telegram"])
    func recoveryStepsAreScopedAndReadOnly(_ platform: String) async throws {
        let fixture = Fixture(platform)
        let english = platform == "discord" ? "Review command deliveries" : "Review private deliveries"
        let chinese = platform == "discord" ? "查看命令投递情况" : "查看私信投递情况"
        for lang in ["en", "zh-Hans"] {
            let zh = lang == "zh-Hans"
            let client = fixture.client
            client.componentPreferences = [lang]
            fixture.scopes = []
            await client.refresh(force: true)
            let offline = try #require(BotChannelRecovery(client: client, binding: fixture.binding, online: false).guidance)
            #expect(offline.contains(zh ? "设置 → 服务器" : "Settings → Server"))
            #expect(!offline.contains("bot.receive"))
            let missing = try #require(BotChannelRecovery(client: client, binding: fixture.binding, online: true).guidance)
            #expect(missing.contains(zh ? "设置 → 账户" : "Settings → Accounts"))
            #expect(missing.contains(zh ? "添加账户…" : "Add account…"))
            #expect(missing.contains("bot.receive") && !missing.contains("bot.send"))
            #expect(missing.contains(zh ? "领域设置 → 组件" : "Area Settings → Components"))
            #expect(missing.contains(zh ? "允许的操作" : "Allowed operations"))
            #expect(missing.contains(zh ? chinese : english))
            #expect(!missing.contains(zh ? english : chinese))
            #expect(!missing.contains("component.operation."))
            let prior = try #require(BotChannelRecovery(client: client, binding: fixture.binding, online: true,
                                                       unavailableAccount: true).guidance)
            #expect(prior.contains(zh ? "恢复现有" : "Restore the existing"))
            #expect(!prior.contains(zh ? "添加账户" : "Add account"))
            fixture.scopes = ["bot.receive"]
            await client.refresh(force: true)
            let retry = try #require(BotChannelRecovery(client: client, binding: fixture.binding, online: true).guidance)
            #expect(retry.contains(zh ? "重新加载" : "Reload"))
            #expect(!retry.contains("bot.send"))
            for other in [fixture.binding.updating("kind", .string("widget")),
                          fixture.binding.updating("installation", .string(UUID().uuidString)),
                          fixture.binding.updating("entry", .string("other"))] {
                #expect(BotChannelRecovery(client: client, binding: other, online: true).guidance == nil)
            }
            #expect(fixture.log.isEmpty)
            #expect(client.connections.first?.strings("scopes") == ["bot.receive"])
        }
    }
}

#if DEBUG
import AppKit
import SwiftUI

extension GroupH04uiTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_BOT_UI_EVIDENCE"] != nil))
    func recoveryLayout() async throws {
        let output = try #require(ProcessInfo.processInfo.environment["AIDES_BOT_UI_EVIDENCE"])
        let directory = URL(fileURLWithPath: output)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for chinese in [false, true] {
            let f = Fixture(chinese ? "telegram" : "discord")
            f.scopes = []
            let lang = chinese ? "zh-Hans" : "en"
            f.client.componentPreferences = [lang]
            await f.client.refresh(force: true)
            let type = DesktopTypography(ui: 18)
            let sample = VStack(alignment: .leading, spacing: 12) {
                Text(chinese ? "离线" : "Offline").desktopUIFont(.headline)
                BotChannelRecovery(client: f.client, binding: f.binding, online: false)
                Divider()
                Text(chinese ? "需要复核" : "Review required").desktopUIFont(.headline)
                BotChannelRecovery(client: f.client, binding: f.binding, online: true)
            }
            .padding(16)
            .frame(width: 358, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(chinese ? Color.black : Color.white)
            .environment(\.desktopTypography, type)
            .environment(\.colorScheme, chinese ? .dark : .light)
            let rendered = try #require(ImageRenderer(content: sample).cgImage)
            #expect(rendered.width == 358 && rendered.height > 180)
            let image = NSBitmapImageRep(cgImage: rendered)
            let png = try #require(image.representation(using: .png, properties: [:]))
            try png.write(to: directory.appending(path: "recovery-" + lang + ".png"))
            #expect(f.log.isEmpty)
        }
    }
}
#endif
