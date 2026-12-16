import Foundation

/// `bit-desktop`, in Bit.app/Contents/Helpers: the desktop MCP server as its own small program.
/// Kept out of the app's executable so it never registers as a second Bit app.
@main
enum Helper {
    static func main() {
        Task { await Desktop.run(); exit(0) }
        dispatchMain()
    }
}
