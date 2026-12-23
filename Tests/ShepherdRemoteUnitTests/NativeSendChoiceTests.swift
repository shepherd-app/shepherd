import Testing
import ShepherdProtocol
@testable import ShepherdRemote

/// The two ways to send while pi works, and the words each goes by on every platform.
@Suite("Send choices")
struct NativeSendChoiceTests {
    /// From the gentlest to the most urgent: the Send menu lists them in this order. Steering at
    /// the next step is not among them: no surface offers it.
    @Test func theChoicesAreWaitingAndSteeringNow() {
        #expect(NativeSendChoice.allCases == [.wait, .now])
        #expect(NativeSendChoice.allCases.map(\.delivery) == [.followUp, .interrupt])
        #expect(!NativeSendChoice.allCases.map(\.delivery).contains(.steer))
        #expect(NativeSendChoice(rawValue: "nextStep") == nil)
    }

    /// `steer` stays on the wire for older clients and for Steer now against a host that can't
    /// stop pi, so the protocol still names it even though no choice sends it.
    @Test func theProtocolStillCarriesSteer() {
        #expect(NativeThreadDelivery.allCases == [.followUp, .steer, .interrupt])
        #expect(NativeThreadDelivery(rawValue: "steer") == .steer)
    }

    /// Stop takes Send's corner only while pi works and the composer holds nothing at all.
    @Test(arguments: [(true, false, true), (true, true, false), (false, false, false), (false, true, false)])
    func stopReplacesSendOnlyWhileWorkingWithNoInput(running: Bool, hasInput: Bool, stops: Bool) {
        #expect(NativeSendChoice.stopsInPlaceOfSend(running: running, hasInput: hasInput) == stops)
    }

    /// An accepted send puts only the on-screen keyboard away, and only with nothing typed or attached since.
    @Test(arguments: [(false, false, true), (false, true, false), (true, false, false), (true, true, false)])
    func anAcceptedSendKeepsTheFocusForAHardwareKeyboardOrTheNextMessage(hardware: Bool, typing: Bool, dropped: Bool) {
        #expect(NativeSendChoice.putsKeyboardAwayAfterSend(hardwareKeyboard: hardware, hasNextInput: typing) == dropped)
    }

    @Test(arguments: [
        // regular width, Duo, side bars, running, question waiting, shows
        (true, false, false, true, false, false),  // iPad, running: the composer's Stop
        (true, false, false, false, true, true),   // iPad, a question (iPadQuestion)
        (true, false, false, false, false, false),
        (true, true, true, true, false, true),     // open Duo, running (DuoOpenThread)
        (true, true, false, true, false, true),    // open Duo held upright
        (true, true, true, false, true, true),
        (true, true, true, false, false, false),
        (false, true, true, false, true, true),    // closed Duo, a question
        (false, true, true, true, false, false),
        (false, false, false, true, true, false),  // a phone: its menu has Stop agent
    ])
    func theBarKeepsAStop(regular: Bool, duo: Bool, sideBars: Bool, running: Bool, waiting: Bool, shows: Bool) {
        #expect(NativeSendChoice.barShowsStop(regularWidth: regular, foldable: duo, sideBars: sideBars,
                                              running: running, questionWaiting: waiting) == shows)
    }

    @Test func eachChoiceSaysWhatItDoes() {
        #expect(NativeSendChoice.allCases.map(\.title) == ["Wait for the turn to end", "Steer now"])
        #expect(NativeSendChoice.allCases.allSatisfy { !$0.detail.isEmpty })
        #expect(NativeSendChoice.now.detail.contains("Stops"), "steering now stops the agent, and says so")
        #expect(NativeSendChoice.steerNowHelp == "Stop the agent and send this now")
        #expect(NativeSendChoice.steerAllNowHelp.contains("Stop"))
    }

    /// The raw values are ids in the Send menu, so they never change.
    @Test func choiceIDsAreStable() {
        #expect(NativeSendChoice.allCases.map(\.id) == ["wait", "now"])
    }
}
