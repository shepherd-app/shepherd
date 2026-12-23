import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

/// Settings ▸ MCP, Subagents, Sign-in and Spaces on the iPhone and the iPad say what the host's
/// inventory says, in the Mac's words, and point to the Mac for what they can't do.
@Suite("Host inventory presentation")
struct HostInventoryPresentationTests {
    typealias P = HostInventoryPresentation

    @Test func claudeUsageOnlyShowsLiveSubscriptionWindowsOnTheViewingDevice() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var status = HostProviderStatus(id: "subscription", name: "Claude", badge: "Subscription", auth: .signedIn,
                                        usage: [.init(name: "5-hour", usedPercent: 25, resetsAt: 1_800_000_030),
                                                .init(name: "Week", usedPercent: 50, resetsAt: 1_799_999_999)])
        status.usageObservedAt = 1_799_999_990
        let line = try #require(P.subscriptionUsage(status, now: now))
        #expect(line.contains("5-hour: 75% left") && line.contains("Resets") && line.contains("As of"))
        #expect(!line.contains("Week"))
        #expect(P.subscriptionUsage(status, now: now.addingTimeInterval(31)) == nil)
        status.auth = .notSignedIn
        #expect(P.subscriptionUsage(status, now: now) == nil)
    }

    @Test func unconfiguredKeysBelongInTheAddMenuNotTheSavedAccountsList() {
        let available = HostProviderStatus(id: "acme", name: "Acme", badge: "API key", auth: .notSignedIn,
                                           signIn: HostProviderSignIn(id: "acme", name: "Acme", apiKey: "Acme credentials", keyForm: false))
        let saved = HostProviderStatus(id: "saved", name: "Saved", badge: "API key", auth: .apiKey)
        let account = HostProviderStatus(id: "account", name: "Account", badge: "Subscription", auth: .notSignedIn)
        let page = P.providerPage([available, saved, account])
        #expect(page.addableKeys == [available])
        #expect(page.groups["API key"] == [saved] && page.groups["Subscription"] == [account])
    }

    @Test func mcpRowsAndValue() {
        let github = HostMCPServer(name: "github", kind: .remote, endpoint: "https://api.githubcopilot.com/mcp/", status: .connected, tools: 12)
        let postgres = HostMCPServer(name: "postgres", kind: .local, endpoint: "npx server-postgres", status: .error, note: "connection refused", tools: nil)
        let off = HostMCPServer(name: "old", kind: .remote, endpoint: "https://example.invalid", status: .off, enabled: false)
        #expect(P.serverLine(github).contains("https://api.githubcopilot.com/mcp/") && P.serverLine(github).contains("12 tools"))
        #expect(P.serverLine(postgres) == "connection refused")
        let single = P.serverLine(HostMCPServer(name: "x", kind: .local, endpoint: "cmd", status: .idle, tools: 1))
        #expect(single.contains("cmd") && single.contains("1 tool") && !single.contains("1 tools"))
        #expect(P.tone(.connected) == .done && P.tone(.needsYou) == .attention && P.tone(.error) == .failed && P.tone(.off) == .idle)
        #expect(P.statusWord(.idle) == "Not checked yet")
        let value = P.mcpValue(HostMCPInventory(servers: [github, postgres, off], configPath: "~/mcp.json"))
        #expect(value.hasPrefix("2") && value.contains("1 needs you"), "two on, one of them needs you")
        #expect(P.mcpValue(HostMCPInventory(servers: [github, off], configPath: "~/mcp.json")) == "1")
        #expect(P.mcpValue(HostMCPInventory(servers: [off], configPath: "~/mcp.json")) == "Off")
        #expect(P.mcpValue(HostMCPInventory(servers: [], configPath: "~/mcp.json")) == "None")
        #expect(P.mcpGuidance(host: "studio", configPath: "~/mcp.json").contains("Settings ▸ MCP on studio"))
    }

    @Test func subagentRowsSayWhatTheMacsListSays() {
        let scout = HostSubagentProfile(file: "scout.md", name: "scout", description: "Finds things.", tools: ["read", "grep"], context: "fork", isDefault: true)
        let worker = HostSubagentProfile(file: "worker.md", name: "worker", description: "Edits.", tools: nil)
        let broken = HostSubagentProfile(file: "team/broken.md", name: "broken", error: "No front matter")
        let off = HostSubagentProfile(file: "off.md", name: "off", description: "Idle.", disabled: true)
        #expect(P.capability(scout).contains("read-only") && P.capability(scout).contains("fork") && P.capability(worker) == "can edit")
        #expect(P.profileLine(scout) == "Finds things." && P.profileLine(broken) == "No front matter" && P.profileLine(off) == "Disabled")
        #expect(P.tone(scout) == .done && P.tone(broken) == .failed && P.tone(off) == .idle)
    }

    @Test func providerRowsNeverNeedAValueAndPointToTheMac() {
        let expired = HostProviderStatus(id: "anthropic", name: "Anthropic", badge: "Subscription", auth: .expired, detail: "Claude Pro or Max",
                                         accounts: 2, activeAccount: "work")
        let key = HostProviderStatus(id: "openai", name: "OpenAI", badge: "API key", auth: .apiKey, detail: "$OPENAI_API_KEY")
        let none = HostProviderStatus(id: "google", name: "Google", badge: "Subscription", auth: .notSignedIn)
        #expect(["Expired", "sign in again", "Claude Pro or Max", "2 accounts", "work"].allSatisfy(P.providerLine(expired).contains))
        #expect(P.providerLine(key).contains("API key") && P.providerLine(key).contains("$OPENAI_API_KEY"))
        #expect(P.providerLine(none) == "Not signed in")
        var metered = key
        metered.usage = [HostUsageWindow(name: "5-hour", usedPercent: 23), HostUsageWindow(name: "Week", usedPercent: 84.4)]
        metered.balance = HostBalance(amount: 18.4, currency: "USD", label: "Credit")
        let line = P.providerLine(metered)
        #expect(line.hasPrefix("API key · 84% of the week used · Credit ") && line.hasSuffix(" · $OPENAI_API_KEY"))
        var subscription = metered
        subscription.auth = .signedIn
        subscription.detail = "Acme account"
        #expect(P.providerLine(subscription).hasPrefix("84% of the week used · Credit "), "the dot says signed in")
        var signedOut = metered
        signedOut.auth = .notSignedIn
        #expect(P.providerLine(signedOut) == "Not signed in · $OPENAI_API_KEY", "an old reading isn’t shown once signed out")
        #expect(P.tone(.expired) == .attention && P.tone(.apiKey) == .done && P.tone(.notSignedIn) == .idle)
        #expect(P.providersValue([expired, key, none]) == "1 expired")
        #expect(P.providersValue([key, none]) == "1" && P.providersValue([none]) == "None")
        #expect(P.providersGuidance(host: "studio").contains("Settings ▸ Sign-in on studio"))
    }

    @Test func subscriptionLimitsHideExpiredReadingsAndClampOverage() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        var row = HostProviderStatus(id: "meta", name: "Meta", badge: "Subscription", auth: .signedIn, usage: [
            .init(name: "5-hour", usedPercent: 38, resetsAt: now.timeIntervalSince1970 + 3600),
            .init(name: "Week", usedPercent: 104, resetsAt: now.timeIntervalSince1970 + 86400)
        ])
        row.usageObservedAt = now.timeIntervalSince1970 - 60
        let lines = try #require(P.subscriptionUsage(row, now: now)).split(separator: "\n")
        #expect(lines.count == 3)
        #expect(lines.first?.hasPrefix("5-hour: 62% left · Resets ") == true)
        #expect(lines.contains { $0.hasPrefix("Week: 0% left · Resets ") })
        #expect(lines.last?.hasPrefix("As of ") == true)
        #expect(P.subscriptionUsage(row, now: now.addingTimeInterval(3600))?.hasPrefix("Week:") == true)
        #expect(P.subscriptionUsage(row, now: now.addingTimeInterval(86400)) == nil)
        row.auth = .notSignedIn
        #expect(P.subscriptionUsage(row, now: now) == nil)
    }

    @Test func aBalanceIsMoneyInItsCurrencyOrAnAmountInTheProvidersUnit() {
        let us = Locale(identifier: "en_US")
        let money = P.balanceWords(HostBalance(amount: 18.4, currency: "USD", label: "Credit"), locale: us)
        #expect(money.hasPrefix("Credit") && money.contains("$") && money.contains("18.40"))
        let yuan = P.balanceWords(HostBalance(amount: 110, currency: "cny"), locale: us)
        #expect(yuan.hasPrefix("Balance") && yuan.contains("110.00") && yuan.contains("¥"), "an unlabelled balance is a Balance")
        let units = P.balanceWords(HostBalance(amount: 1200, currency: "credits"), locale: us)
        #expect(units.contains("1,200") && units.hasSuffix("credits"), "a unit that isn't a currency stays a plain amount")
    }

    @Test func spaceRowsAndTrust() {
        let ready = ProjectSummary(directory: "/r", name: "repo", displayPath: "~/repo", summary: "AGENTS.md · 2 skills")
        let broken = ProjectSummary(directory: "/g", name: "gone", displayPath: "~/gone", summary: "directory unavailable", minimal: true, error: "not found")
        #expect(P.spaceLine(ready) == "AGENTS.md · 2 skills" && P.spaceLine(broken) == "not found")
        let configured = ProjectSummary(directory: "/c", name: "configured", displayPath: "~/configured", summary: "AGENTS.md · pi settings · 1 extension")
        #expect(P.spaceLine(configured) == "AGENTS.md · harness settings · 1 extension")
        #expect(P.tone(ready) == .done && P.tone(broken) == .failed)
    }

    /// An older host's sign-in words, written for its own Mac, read as the state alone.
    @Test func anOlderHostsSignInWordsNameNoMachine() {
        #expect(P.signInWord("Sign in on the Mac") == "Not signed in")
        #expect(P.signInWord("Expired · sign in on the Mac") == "Expired")
        #expect(P.signInWord("Signed in") == "Signed in" && P.signInWord(nil) == nil)
        #expect(P.authWord(.environment) == "From the host’s environment")
    }

    @Test func anAccountSaysWhetherItIsInUseOrLimited() {
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(P.accountLine(HostProviderAccount(id: "a", name: "work", active: true), now: now) == "In use")
        #expect(P.accountLine(HostProviderAccount(id: "b", name: "home", active: false, limitedUntil: 500), now: now) == "Saved")
        #expect(P.accountLine(HostProviderAccount(id: "b", name: "home", active: false, limitedUntil: 5_000), now: now).hasPrefix("Limited until"))
    }

    @Test func anExtensionRowSaysWhyItIsLeftOutOrWhereItCameFrom() {
        let fine = HostExtension(id: "your-extensions/added/acme-login", name: "acme-login", subtitle: "Added from https://example.invalid/acme/pi-login", on: true, added: true)
        let broken = HostExtension(id: "your-extensions/added/acme-tools", name: "acme-tools", subtitle: "Added", on: true, failure: "Cannot find module", added: true)
        #expect(P.extensionLine(fine) == "Added from https://example.invalid/acme/pi-login" && P.tone(fine) == .done)
        var off = fine
        off.on = false
        #expect(P.tone(off) == .idle)
        #expect(P.extensionLine(broken) == "Cannot find module" && P.tone(broken) == .failed)
        #expect(P.supportWord(fine) == nil && P.supportWord(broken) == "Didn’t load")
        var partly = fine
        partly.support = .partly
        #expect(P.supportWord(partly) == "Partly" && P.tone(partly) == .done)
        partly.support = .works
        #expect(P.supportWord(partly) == "Works" && P.tone(partly) == .done)
    }
}
