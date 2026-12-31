import SwiftUI

@main
struct pitayaOS_InstallerApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = InstallerModel(engine: Self.engine, defaults: .standard)

    private static var engine: any BuildEngine {
        #if DEBUG
        // To look at the last pages without building anything: -InstallerSeconds 2, with -InstallerFailure "Building RP1"
        let seconds = UserDefaults.standard.double(forKey: "InstallerSeconds")
        if seconds > 0 { return SimulatedBuildEngine(seconds: seconds, failingStage: UserDefaults.standard.string(forKey: "InstallerFailure")) }
        #endif
        return ProjectBuildEngine()
    }

    var body: some Scene {
        Window("pitayaOS Installer", id: "installer") {
            InstallerView(model: model)
                .background(WindowReader())
                .onAppear { delegate.model = model }
                .windowResizeBehavior(.disabled)
                .windowFullScreenBehavior(.disabled)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .commands { HelpCommands(model: model) }
    }
}
