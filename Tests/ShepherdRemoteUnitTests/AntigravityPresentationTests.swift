import Foundation
import ShepherdProtocol
import Testing
@testable import ShepherdRemote

@Suite("Antigravity settings presentation")
struct AntigravityPresentationTests {
    private func row(_ auth: HostProviderStatus.Auth, version: String? = "1.6.2", problem: String? = nil) -> HostProviderStatus {
        HostProviderStatus(id: "google", name: "Google", badge: "Subscription", auth: auth, detail: version, problem: problem)
    }

    private func harness(installed: Bool?, note: String = "1.6.2") -> HostSettings.Harness {
        .init(id: "antigravity", name: "Antigravity", note: note, on: false, installed: installed)
    }

    @Test func aReadyAgyShowsItsVersionAndSignIn() {
        let mac = AntigravityPresentation(account: row(.signedIn), harness: harness(installed: true))
        #expect(mac.status == "1.6.2 installed on this Mac" && mac.signIn == "Signed in" && mac.offersSwitch)
        let phone = AntigravityPresentation(account: row(.notSignedIn), harness: harness(installed: true), host: "Studio", saysInstalled: false)
        #expect(phone.status == "1.6.2 on Studio")
        #expect(phone.signIn == "Not signed in" && phone.offersSignIn && !phone.offersCheck)
        let signedOut = AntigravityPresentation(account: row(.notSignedIn), harness: harness(installed: true))
        #expect(signedOut.signIn == "Not signed in" && signedOut.offersSignIn && !mac.offersSignIn && !mac.offersCheck)
        let unknown = AntigravityPresentation(account: row(.notSignedIn, problem: "Couldn’t check sign-in."), harness: harness(installed: true))
        #expect(unknown.signIn == "Couldn’t check sign-in." && unknown.signInFailed && !unknown.statusFailed && unknown.offersCheck)
        #expect(!mac.statusFailed && !mac.signInFailed && !phone.signInFailed, "not signed in is no problem")
    }

    @Test func theGoogleRowCarriesTheLimitsOnceHeard() {
        var account = row(.signedIn)
        account.usage = [HostUsageWindow(name: "Week", usedPercent: 62)]
        #expect(AntigravityPresentation(account: account, harness: nil).signIn == "Week: 38% left")
        account.auth = .notSignedIn
        #expect(AntigravityPresentation(account: account, harness: nil).signIn == "Not signed in")
    }

    @Test func anAgyThatCannotRunSaysWhyWithNoSwitchOrSignIn() {
        let reason = AntigravityPresentation.notInstalled
        let missing = row(.notSignedIn, version: nil, problem: reason)
        let mac = AntigravityPresentation(account: missing, harness: harness(installed: false, note: "Not installed"))
        #expect(mac.status == reason && mac.signIn == nil && !mac.offersSwitch)
        let phone = AntigravityPresentation(account: missing, harness: nil, host: "Studio")
        #expect(phone.status == "Install Antigravity in Settings ▸ Antigravity on Studio.")
        #expect(!mac.statusFailed && !phone.statusFailed, "not installed is no problem")
        #expect(mac.isMissing && phone.isMissing)
        for problem in ["Antigravity 1.4.8 is too old. Update it to 1.6.1 or later.",
                        "Antigravity isn’t signed by Google, so Shepherd won’t run it. Reinstall it."] {
            let broken = AntigravityPresentation(account: row(.notSignedIn, version: nil, problem: problem), harness: harness(installed: false))
            #expect(broken.status == problem && broken.statusFailed && broken.offersCheck && !broken.offersSignIn && !broken.signInFailed && !broken.isMissing)
        }
    }

    @Test func theSwitchRowStandsInUntilTheAccountIsRead() {
        #expect(AntigravityPresentation(account: nil, harness: harness(installed: nil, note: "Checking")).status == "")
        #expect(AntigravityPresentation(account: nil, harness: harness(installed: true)).status == "1.6.2 installed on this Mac")
        let old = AntigravityPresentation(account: nil, harness: harness(installed: false, note: "1.4.8, needs 1.6.1"))
        #expect(old.status == "1.4.8, needs 1.6.1" && !old.offersSwitch && old.signIn == nil && !old.isMissing)
        #expect(AntigravityPresentation(account: nil, harness: harness(installed: false, note: "Not installed")).isMissing)
    }
}
