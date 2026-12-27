import ShepherdSessions
import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdUI
import ShepherdRemote

/// Update from the base (BranchUpdateBase board): fetches origin's base when it opens, then
/// rebases or merges on Update. A conflict stops there: the files both sides changed, Abort
/// (the branch exactly as it was), Open in editor, or Ask the agent to resolve.
struct BranchUpdateSheet: View {
    let vm: ShepherdViewModel
    let agentID: AgentID
    let branch: String
    /// The worktree's recorded base; nil reads origin's default branch when the sheet opens.
    let recordedBase: String?
    let cwd: String
    /// Set by previews: the sheet opens there and runs no git.
    var staged: Stage?
    @State private var confirmation: BranchCardGit?
    @State private var resolvedBase: String?
    private var base: String { resolvedBase ?? recordedBase ?? "main" }

    enum Stage: Equatable {
        case reading
        /// `fetched`: false when the fetch failed and the cached ref stands; nil when origin has no such base.
        case ready(behind: Int, fetched: Bool? = true)
        case running
        case conflict(BranchGit.Conflict)
        case failed(String)
    }

    @State private var stage: Stage = .reading
    @State private var rebase = true

    var body: some View {
        SHCardSheet("Update from origin/\(base)", message: message, width: AppLayout.branchSheetWidth) {
            VStack(alignment: .leading, spacing: 0) {
                switch stage {
                case .conflict(let conflict):
                    SHCardSheetLabel(Self.conflictLabel(conflict))
                    SHCardSheetList {
                        ForEach(conflict.files, id: \.self) { file in
                            let (directory, name) = reviewPathParts(file)
                            SHCardSheetFileRow(name: name, directory: directory.trimmingCharacters(in: CharacterSet(charactersIn: "/")), word: "Conflict")
                        }
                    }
                    Text("Nothing is lost. Abort puts the branch back exactly as it was.")
                        .font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textSecondary)
                        .padding(.top, SH.Space.l)
                case .failed(let text):
                    updateBy
                    Text(text).font(.sh(.caption)).foregroundStyle(Color.sh.failed).textSelection(.enabled).padding(.top, SH.Space.m)
                default:
                    updateBy
                }
            }
        } actions: {
            actions
        }
        .shAnimation(.disclosure, value: stage)
        .task {
            if let staged { stage = staged; return }
            await read()
        }
    }

    private var updateBy: some View {
        SHSegmentedPicker("Update by", selection: $rebase, options: [(true, "Rebase"), (false, "Merge")])
            .fixedSize()
            .disabled(!isReady)
            .padding(.top, SHCardSheetMetrics.labelTop)
    }

    private var isReady: Bool { if case .ready = stage { true } else { false } }

    /// What the sheet says under its title: the state of the update, or where a conflict stopped it.
    private var message: Text {
        func code(_ text: String) -> Text { Text(text).font(.sh(.mono)) }
        switch stage {
        case .reading: return Text("Fetching origin/\(base)…")
        case .ready(let behind, let fetched): return Text(Self.readyMessage(branch: branch, behind: behind, fetched: fetched))
        case .running: return Text("Updating \(branch)…")
        case .conflict(let conflict):
            return Text("Updating ") + code(branch) + Text(" from ") + code("origin/\(base)")
                + Text(" stopped on conflicts in \(conflict.files.count) file\(conflict.files.count == 1 ? "" : "s").")
        case .failed: return code(branch) + Text(" onto ") + code("origin/\(base)") + Text(".")
        }
    }

    @ViewBuilder private var actions: some View {
        switch stage {
        case .conflict(let conflict):
            Button("Abort") { abort(conflict.kind) }.buttonStyle(.shCardSheet(.dim))
            Button("Open in editor") { openFiles(conflict.files) }.buttonStyle(.shCardSheet(.dim))
            Button("Ask the agent to resolve") { ask(conflict) }.buttonStyle(.shCardSheet(.pill)).keyboardShortcut(.defaultAction)
        default:
            Button("Cancel") { vm.branchSheet = nil }.buttonStyle(.shCardSheet(.dim)).keyboardShortcut(.cancelAction)
            Button(rebase ? "Rebase" : "Merge") { update() }
                .buttonStyle(.shCardSheet(.pill)).keyboardShortcut(.defaultAction)
                .disabled(!isReady)
        }
    }

    nonisolated static func readyMessage(branch: String, behind: Int, fetched: Bool?) -> String {
        let state = behind == 0 ? "\(branch) is up to date" : "\(branch) is \(behind) behind"
        return switch fetched {
        case true?: "\(state). Fetched just now."
        case false?: "\(state) · cached — fetch failed"
        case nil: "\(state)."
        }
    }

    /// "Stopped at commit 2 of 3", or "Stopped" for a merge.
    static func conflictLabel(_ conflict: BranchGit.Conflict) -> String {
        if let step = conflict.step, let steps = conflict.steps { return "Stopped at commit \(step) of \(steps)" }
        return "Stopped"
    }

    private func read() async {
        let (cwd, recorded) = (cwd, recordedBase)
        let (conflict, status, fetched) = await Task.detached { () -> (BranchGit.Conflict?, BranchCardGit, Bool?) in
            let initial = BranchCardGitReader.read(cwd: cwd, base: recorded)
            let base = initial.base
            if let conflict = BranchGit.conflict(cwd: cwd) { return (conflict, initial, nil) }
            var fetched: Bool? = true
            if let base, !GitWorktree.fetch(repo: cwd, branch: base) {
                fetched = BranchGit.hasOriginRef(cwd: cwd, base: base) ? false : nil
            }
            return (nil, BranchCardGitReader.read(cwd: cwd, base: recorded), fetched)
        }.value
        confirmation = status
        let base = status.base
        let behind = status.behind
        resolvedBase = base
        if conflict == nil, base == nil { stage = .failed("This checkout has no base to update from: origin has no default branch."); return }
        stage = conflict.map(Stage.conflict) ?? .ready(behind: behind, fetched: fetched)
    }

    private func update() {
        stage = .running
        guard let confirmation else { stage = .failed("Refresh the branch first."); return }
        let (cwd, base, rebase, branch) = (cwd, base, rebase, branch)
        Task {
            let end = await vm.personWriteBegan(agentID)
            defer { end?() }
            do {
                switch try await Task.detached(operation: { try BranchGit.update(cwd: cwd, base: base, rebase: rebase, expectedBranch: branch, confirmation: confirmation) }).value {
                case .done: vm.branchSheet = nil
                case .conflict(let conflict): stage = .conflict(conflict)
                }
            } catch {
                stage = .failed(ActionError.describe(error))
            }
            vm.readCheckoutOnHost(agentID)
        }
    }

    private func abort(_ kind: BranchGit.Conflict.Kind) {
        let cwd = cwd
        Task {
            let end = await vm.personWriteBegan(agentID)
            defer { end?() }
            do {
                try await Task.detached { try BranchGit.abort(cwd: cwd, kind) }.value
                vm.branchSheet = nil
            } catch {
                stage = .failed(ActionError.describe(error))
            }
            vm.readCheckoutOnHost(agentID)
        }
    }

    private func openFiles(_ files: [String]) {
        let root = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath)
        for file in files.map(root.appendingPathComponent) { ShepherdViewModel.openInEditor(file, editor: vm.settings.editor(for: file)) }
    }

    private func ask(_ conflict: BranchGit.Conflict) {
        let verb = conflict.kind == .rebase ? "rebase" : "merge"
        let text = "Updating \(branch) from origin/\(base) stopped on conflicts in "
            + conflict.files.map { "`\($0)`" }.joined(separator: ", ")
            + ". Resolve them keeping both sides' intent, stage the files, and run `git \(verb) --continue` until the \(verb) finishes."
        vm.branchSheet = nil
        Task {
            do { try await vm.sendUserMessage(text, to: agentID) }
            catch { vm.actionError = ActionError(title: "Couldn’t ask the agent", message: ActionError.describe(error)) }
        }
    }
}

/// Sync with the branch's own upstream (BaseSyncMacDiverged): origin is fetched as it opens, then the person picks rebase or merge.
/// Nothing is pushed. Only behind, it pulls; uncommitted files or a refusal say so; a conflict stops as Update's does.
struct BranchSyncSheet: View {
    let vm: ShepherdViewModel
    let agentID: AgentID
    let branch: String
    let cwd: String
    /// Why the pull that opened the sheet stopped.
    var problem: String?
    /// Set by previews: the sheet opens there and runs no git.
    var staged: Stage?

    enum Stage: Equatable {
        case reading, running
        case ready(BranchSyncStatus, dirty: Bool)
        case conflict(BranchGit.Conflict)
        case failed(String)
    }

    @State private var stage: Stage = .reading
    @State private var rebase = true
    @State private var refusal: String?

    var body: some View {
        if case .conflict(let conflict) = stage {
            BranchUpdateSheet(vm: vm, agentID: agentID, branch: branch, recordedBase: branch, cwd: cwd, staged: .conflict(conflict))
        } else {
            sheet
        }
    }

    private var sheet: some View {
        SHCardSheet("Sync with origin/\(branch)", message: message, width: AppLayout.branchSheetWidth) {
            VStack(alignment: .leading, spacing: SH.Space.m) {
                if diverged {
                    SHSegmentedPicker("Sync by", selection: $rebase, options: [(true, "Rebase"), (false, "Merge")])
                        .fixedSize()
                        .disabled(stage == .running)
                }
                if let detail { Text(detail).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textSecondary) }
                if let warning { Text(warning).font(.sh(.caption)).foregroundStyle(Color.sh.failed).textSelection(.enabled) }
            }
            .padding(.top, SHCardSheetMetrics.labelTop)
        } actions: {
            Button(canSync || stage == .running || stage == .reading ? "Cancel" : "Close") { vm.branchSheet = nil }
                .buttonStyle(.shCardSheet(.dim)).keyboardShortcut(.cancelAction)
            if dirty {
                Button("Commit…") { vm.branchSheet = .commit(agentID) }.buttonStyle(.shCardSheet(.pill)).keyboardShortcut(.defaultAction)
            } else if canSync || stage == .running {
                Button(diverged ? (rebase ? "Rebase" : "Merge") : "Pull") { run() }
                    .buttonStyle(.shCardSheet(.pill)).keyboardShortcut(.defaultAction)
                    .disabled(!canSync)
            }
        }
        .shAnimation(.disclosure, value: stage)
        .task {
            if let staged { stage = staged; return }
            refusal = problem
            await read()
        }
    }

    private var status: BranchSyncStatus? { if case .ready(let status, _) = stage { status } else { nil } }
    private var dirty: Bool { if case .ready(let status, true) = stage { (status.behind ?? 0) > 0 } else { false } }
    private var diverged: Bool { (status?.ahead ?? 0) > 0 && (status?.behind ?? 0) > 0 }
    private var canSync: Bool { status?.readOnlyReason == nil && (status?.behind ?? 0) > 0 && !dirty }

    private var message: Text {
        let name = Text(branch).font(.sh(.mono))
        switch stage {
        case .reading: return Text("Fetching origin/\(branch)…")
        case .running: return Text("Syncing \(branch)…")
        case .failed, .conflict: return name + Text(" is as it was.")
        case .ready(let status, _):
            guard let ahead = status.ahead, let behind = status.behind, status.readOnlyReason == nil else { return Text(BranchSyncPresentation(status).label) }
            return switch (ahead, behind) {
            case (_, 0): Text(BranchSyncPresentation(status).label)
            case (0, _): name + Text(" has \(BranchSyncPresentation.commits(behind)) to pull.")
            default: name + Text(" has \(BranchSyncPresentation.commits(ahead)) to push and \(behind) to pull.")
            }
        }
    }

    private var detail: String? {
        guard diverged, let ahead = status?.ahead, let behind = status?.behind else { return nil }
        return rebase ? "Your \(BranchSyncPresentation.commits(ahead)) go\(ahead == 1 ? "es" : "") on top of the \(behind) new one\(behind == 1 ? "" : "s"). Nothing is pushed."
            : "Adds a merge commit. Nothing is pushed."
    }

    private var warning: String? {
        if case .failed(let text) = stage { return text }
        if dirty { return "Commit or revert the uncommitted changes first." }
        // Diverged says itself above, better than the pull's refusal.
        return diverged ? nil : refusal ?? status?.readOnlyReason
    }

    private func read() async {
        let (cwd, branch) = (cwd, branch)
        stage = await Task.detached { () -> Stage in
            if let conflict = BranchGit.conflict(cwd: cwd) { return .conflict(conflict) }
            let fetched = GitWorktree.fetch(repo: cwd, branch: branch)
            let git = BranchCardGitReader.read(cwd: cwd, base: nil)
            guard let sync = git.sync, sync.branch == branch else { return .failed("The checkout moved to another branch.") }
            guard fetched else { return .failed("Couldn’t fetch origin/\(branch). It may be deleted, or origin can’t be reached.") }
            return .ready(sync, dirty: BranchGit.isDirty(cwd: cwd))
        }.value
    }

    private func run() {
        guard let expected = status else { return }
        let (cwd, method) = (cwd, diverged ? (rebase ? BranchGit.SyncMethod.rebase : .merge) : .pull)
        refusal = nil
        stage = .running
        Task {
            let end = await vm.personWriteBegan(agentID)
            defer { end?() }
            do {
                switch try await Task.detached(operation: { try BranchGit.sync(cwd: cwd, expected: expected, method: method) }).value {
                case .done: vm.branchSheet = nil
                case .conflict(let conflict): stage = .conflict(conflict)
                }
            } catch {
                refusal = ActionError.describe(error)
                await read()
            }
            vm.readCheckoutOnHost(agentID)
            vm.branchCardStore(for: agentID).requestRefresh()
            vm.reloadChanges(of: agentID)
        }
    }
}

/// Publish again…: origin's copy was deleted, so creating it is confirmed.
struct BranchPublishSheet: View {
    let vm: ShepherdViewModel
    let agentID: AgentID
    let expected: BranchSyncStatus
    let cwd: String

    var body: some View {
        SHCardSheet("Publish \(expected.branch) again",
                    message: Text("Creates origin/\(expected.branch) from this branch, for everyone who uses origin. If origin still has it, nothing is pushed."),
                    width: AppLayout.branchSheetWidth) {
            EmptyView()
        } actions: {
            Button("Cancel") { vm.branchSheet = nil }.buttonStyle(.shCardSheet(.dim)).keyboardShortcut(.cancelAction)
            Button("Publish") {
                let (cwd, expected) = (cwd, expected)
                vm.branchSheet = nil
                vm.branchGit(agentID, "Couldn’t publish \(expected.branch)") { try BranchGit.publishAgain(cwd: cwd, expected: expected) }
            }
            .buttonStyle(.shCardSheet(.pill)).keyboardShortcut(.defaultAction)
        }
    }
}

/// New branch from here… and Rename branch…: one name field, checked as it is typed.
struct BranchNameSheet: View {
    let vm: ShepherdViewModel
    let agentID: AgentID
    let branch: String
    let cwd: String
    let rename: Bool
    @State private var name: String
    @State private var problem: String?
    @FocusState private var focused: Bool

    init(vm: ShepherdViewModel, agentID: AgentID, branch: String, cwd: String, rename: Bool) {
        self.vm = vm
        self.agentID = agentID
        self.branch = branch
        self.cwd = cwd
        self.rename = rename
        _name = State(initialValue: rename ? branch : "")
    }

    var body: some View {
        SHCardSheet(rename ? "Rename branch" : "New branch from here",
                    message: Text(rename ? "Renames \(branch) here. A pushed branch keeps its name on origin."
                                         : "Starts a branch at \(branch)’s last commit and switches to it. Uncommitted changes come along."),
                    width: AppLayout.branchSheetWidth) {
            VStack(alignment: .leading, spacing: SH.Space.s) {
                TextField("Branch name", text: $name)
                    .focused($focused)
                    .shField(focused: focused, mono: true)
                    .onSubmit(save)
                if let problem, !name.isEmpty, name != branch { Text(problem).font(.sh(.caption)).foregroundStyle(Color.sh.failed).textSelection(.enabled) }
            }
            .padding(.top, SHCardSheetMetrics.labelTop)
        } actions: {
            Button("Cancel") { vm.branchSheet = nil }.buttonStyle(.shCardSheet(.dim)).keyboardShortcut(.cancelAction)
            Button(rename ? "Rename" : "Create") { save() }
                .buttonStyle(.shCardSheet(.pill)).keyboardShortcut(.defaultAction)
                .disabled(problem != nil || name == branch)
        }
        .onAppear { focused = true }
        .task(id: name) {
            let (cwd, name) = (cwd, name)
            problem = await Task.detached { BranchGit.invalidName(name, cwd: cwd) }.value
        }
    }

    private func save() {
        guard problem == nil, name != branch else { return }
        let (cwd, old, new) = (cwd, branch, name.trimmingCharacters(in: .whitespacesAndNewlines))
        vm.branchSheet = nil
        if rename {
            vm.branchGit(agentID, "Couldn’t rename \(old)", record: { _ in (new, nil) }) { try BranchGit.renameBranch(cwd: cwd, from: old, to: new) }
        } else {
            vm.branchGit(agentID, "Couldn’t create \(new)", record: { _ in (new, nil) }) { try BranchGit.createBranch(cwd: cwd, name: new) }
        }
    }
}

/// The sheet `vm.branchSheet` names, for the agent as it is now.
struct BranchSheetView: View {
    let vm: ShepherdViewModel
    let sheet: BranchSheet

    var body: some View {
        switch sheet {
        case .commit(let id):
            if let cwd = vm.checkoutDirectory(of: id) { BranchCommitSheet(vm: vm, agentID: id, cwd: cwd) }
        case .update(let id):
            if let agent = agent(id), let label = AgentBranchLabel(agent: agent), let cwd = vm.checkoutDirectory(of: id) {
                BranchUpdateSheet(vm: vm, agentID: id, branch: label.branch, recordedBase: agent.changesBase(in: vm.state), cwd: cwd)
            }
        case .sync(let id, let problem):
            if let agent = agent(id), let label = AgentBranchLabel(agent: agent), let cwd = vm.checkoutDirectory(of: id) {
                BranchSyncSheet(vm: vm, agentID: id, branch: vm.branchCardStores[id]?.status?.git.sync?.branch ?? label.branch, cwd: cwd, problem: problem)
            }
        case .publishAgain(let id):
            if let expected = vm.branchCardStores[id]?.status?.git.sync, let cwd = vm.checkoutDirectory(of: id) {
                BranchPublishSheet(vm: vm, agentID: id, expected: expected, cwd: cwd)
            }
        case .newBranch(let id), .renameBranch(let id):
            if let agent = agent(id), let label = AgentBranchLabel(agent: agent), let cwd = vm.checkoutDirectory(of: id) {
                BranchNameSheet(vm: vm, agentID: id, branch: label.branch, cwd: cwd, rename: sheet == .renameBranch(id))
            }
        }
    }

    private func agent(_ id: AgentID) -> Agent? { vm.state.agents.first { $0.id == id } }
}
