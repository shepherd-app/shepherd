/// Prompts a person could send a new Project, on the Mac and on iPhone and iPad. They name only real context: the first linked
/// Space's own name, never a sample's.
public enum ProjectSuggestions {
    public static func prompts(firstSpace: String?) -> [String] {
        var items = ["Set up this project from my recent threads", "Help me work out a plan for this project"]
        if let firstSpace { items.append("Look around \(firstSpace) and suggest first threads") }
        return items
    }
}
