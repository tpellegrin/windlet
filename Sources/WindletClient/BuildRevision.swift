import Foundation

/// The code this copy of Windlet was built from. Measurements mean little without it.
public enum BuildRevision {
    /// Written into the app by Scripts/package-app.sh, for example `50d49953a27c`, followed by
    /// `+changes` if the folder had uncommitted ones. Nil if the program does not run from an app.
    public static func current() -> String? {
        guard let program = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        // The same for Contents/MacOS/Windlet and Contents/Helpers/windlet.
        let contents = program.deletingLastPathComponent().deletingLastPathComponent()
        let information = try? NSDictionary(contentsOf: contents.appendingPathComponent("Info.plist"), error: ())
        return information?["WindletRevision"] as? String
    }
}
