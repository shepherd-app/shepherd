import ShepherdProtocol

extension SessionServer {
    /// Models a Project can launch on this owner, with harness-qualified IDs as stored in its settings.
    /// May ask a harness for its catalog; call off the main actor and the server queue.
    public func projectModelListing() -> ModelListing { offeredModels().forNewThreads }
}
