import Foundation

@main
enum Entry {
    static func main() {
        if CommandLine.arguments.dropFirst().first == "mcp" {
            MCPServer.run()
        } else {
            BoothApp.main()
        }
    }
}
