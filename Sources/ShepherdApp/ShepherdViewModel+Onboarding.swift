import Foundation
import ShepherdCore

extension ShepherdViewModel {
    /// Setup starts on the first launch of a support folder with no space in it. Someone who already has spaces (an update) is never shown it.
    /// Setup already under way is left alone: a window opening again must not scan again and drop a folder chosen by hand.
    func beginOnboardingIfNeeded() async {
        guard runsOnboarding, !onboarding.finishedBefore, !onboarding.isActive else { return }
        for _ in 0..<200 where !didAdopt { try? await Task.sleep(for: .milliseconds(50)) }
        guard !state.spaces.contains(where: { !$0.hidden }) else { onboarding.finish(); return }
        await onboarding.scan()
        onboarding.begin(managedPiInstalled: settings.harnessManager.map { $0.state("pi").version != nil })
        if let manager = settings.harnessManager {
            onboarding.selectHarness(manager.preferred(in: harnessesOn.map { $0.id.rawValue }))
        }
    }
}
