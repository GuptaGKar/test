// swift-tools-version: 5.9
import PackageDescription
import AppleProductTypes

let package = Package(
    name: "Buds Control",
    platforms: [.iOS("16.0")],
    products: [
        .iOSApplication(
            name: "Buds Control",
            targets: ["AppModule"],
            bundleIdentifier: "app.budscontrol.ipad",
            displayVersion: "1.0",
            bundleVersion: "1",
            appIcon: .asset("AppIcon"),
            accentColor: .presetColor(.orange),
            supportedDeviceFamilies: [.pad, .phone],
            supportedInterfaceOrientations: [.portrait, .landscapeRight, .landscapeLeft, .portraitUpsideDown(.when(deviceFamilies: [.pad]))],
            capabilities: [.bluetoothAlways(purposeString: "To change the settings of your earbuds.")]
        )
    ],
    targets: [.executableTarget(name: "AppModule", path: ".", exclude: ["Info.plist", "README.md"], resources: [.process("Resources")])]
)
