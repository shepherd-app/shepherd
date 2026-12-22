import Testing

/// One row of a suite's `everySurfaceRenders` table: the name `SHEPHERD_PREVIEW_ONLY` matches, and how to draw it.
struct SurfaceRender<Suite>: CustomTestStringConvertible, Sendable {
    let name: String
    let render: @MainActor @Sendable (Suite) async throws -> Void

    init(_ name: String, _ render: @escaping @MainActor @Sendable (Suite) async throws -> Void) {
        self.name = name
        self.render = render
    }

    var testDescription: String { name }
}
