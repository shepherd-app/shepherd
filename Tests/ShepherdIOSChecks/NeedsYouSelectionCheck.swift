import Foundation

// Verifies that the iPad Needs you split latches the shown question so a newer question inserted
// ahead of it never hijacks the detail pane before the person answers.
@main
struct NeedsYouSelectionCheck {
    private struct Item: Identifiable, Equatable {
        let id: String
    }

    static func main() {
        let first = Item(id: "host/thread-a/dialog-1")
        let second = Item(id: "host/thread-b/dialog-2")
        let third = Item(id: "host/thread-c/dialog-3")

        // Opening the screen latches the first shown question without the person tapping it.
        var chosen = NeedsYouSelection.latch(chosen: nil, in: [first])
        check(chosen == first.id, "initial open latches the first question")
        check(NeedsYouSelection.current(chosen: chosen, in: [first]) == first, "detail shows the first question")

        // A new question arrives at the front of the list: the latched question stays shown.
        let withNewAtFront = [second, first]
        chosen = NeedsYouSelection.latch(chosen: chosen, in: withNewAtFront)
        check(chosen == first.id, "inserting a newer question ahead keeps the latched question")
        check(NeedsYouSelection.current(chosen: chosen, in: withNewAtFront) == first, "detail still shows the first question")

        // Answering the latched question removes it; selection advances and latches the next item.
        chosen = NeedsYouSelection.latch(chosen: chosen, in: [second])
        check(chosen == second.id, "removing the latched question latches the next one")

        // Another question arriving at the front after that advance also keeps the newly latched question.
        chosen = NeedsYouSelection.latch(chosen: chosen, in: [third, second])
        check(chosen == second.id, "a question inserted after an advance does not hijack the detail")
        check(NeedsYouSelection.current(chosen: chosen, in: [third, second]) == second, "detail stays on the newly latched question")

        // Emptying the list clears the latch.
        chosen = NeedsYouSelection.latch(chosen: chosen, in: [Item]())
        check(chosen == nil, "an empty list clears selection")

        print("NEEDS YOU SELECTION CHECK COMPLETE")
    }

    private static func check(_ condition: Bool, _ message: String) {
        guard condition else {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }
}
