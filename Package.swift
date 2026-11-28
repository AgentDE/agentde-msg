// swift-tools-version:5.10
import PackageDescription

// Messages between the agents in AgentDE's tabs, whatever agent they run: the `agentde-msg` MCP server agents
// use, and the extension that keeps the messages, types them into idle agents' chats and shows them in a
// side-panel tab. extensions.json lists the server as a helper, so the app bundles it.
let package = Package(
    name: "agentde-msg",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AgentDEMsg", targets: ["AgentDEMsg"]),
        .executable(name: "agentde-msg", targets: ["agentde-msg"]),
    ],
    dependencies: [.package(path: "../agentde")],
    targets: [
        .target(name: "AgentMsgKit", path: "Sources/AgentMsgKit"),
        .executableTarget(name: "agentde-msg", dependencies: ["AgentMsgKit"], path: "Sources/agentde-msg"),
        .target(name: "AgentDEMsg", dependencies: ["AgentMsgKit", .product(name: "AgentDEKit", package: "agentde")],
                path: "Sources/AgentDEMsg"),
        .testTarget(name: "AgentMsgKitTests", dependencies: ["AgentMsgKit"], path: "Tests/AgentMsgKitTests", exclude: ["Fixtures"]),
        .testTarget(name: "AgentDEMsgTests", dependencies: ["AgentDEMsg", "AgentMsgKit"], path: "Tests/AgentDEMsgTests"),
    ]
)
