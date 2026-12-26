import ShepherdProtocol

extension ThreadFilesModel {
    /// The most folders one walk lists.
    nonisolated static let walkFolderLimit = 60
    /// The most files one walk returns.
    nonisolated static let walkFileLimit = 2_000
    /// Folders a walk asks for at a time. The host drops a connection with more than 2 MB of replies unsent, and the thread
    /// on screen shares it: six full listings (`ThreadFilesLimits.listedEntries`, around 200 kB each) leave room for that.
    nonisolated static let walkRequestLimit = 6

    /// The files under a thread's folder, relative to it, for Go to: a breadth-first walk over `files.v1` listings, hidden
    /// entries and `node_modules` left out, that stops at `walkFolderLimit` folders or `walkFileLimit` files so a large tree
    /// stays quick. Folders are asked for side by side but taken in order, so which are listed and the order of the files
    /// don't depend on which answers first. A folder that can't be listed is skipped.
    public nonisolated static func walk(list: @escaping List) async -> [String] {
        var paths: [String] = []
        // Breadth first. It only grows as folders are taken in order, so a folder's place in it is final.
        var folders = [""]
        var answers: [Int: ThreadFileListing?] = [:]
        var asked = 0, answered = 0, taken = 0
        await withTaskGroup(of: (Int, ThreadFileListing?).self) { group in
            while !Task.isCancelled {
                while asked < min(folders.count, walkFolderLimit), asked - answered < walkRequestLimit {
                    let index = asked, folder = folders[index]
                    group.addTask { (index, try? await list(folder, false)) }
                    asked += 1
                }
                guard let (index, listing) = await group.next() else { return }
                answered += 1
                answers.updateValue(listing, forKey: index)
                while let answer = answers.removeValue(forKey: taken) {
                    let folder = folders[taken]
                    taken += 1
                    for entry in answer?.entries ?? [] where !entry.name.hasPrefix(".") && entry.error == nil {
                        let path = folder.isEmpty ? entry.name : folder + "/" + entry.name
                        if entry.isDirectory {
                            if entry.name != "node_modules" { folders.append(path) }
                        } else if paths.count < walkFileLimit {
                            paths.append(path)
                        }
                    }
                    if paths.count >= walkFileLimit {
                        group.cancelAll()
                        return
                    }
                }
            }
        }
        return paths
    }
}
