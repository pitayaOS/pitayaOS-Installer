import SwiftUI

/// The window: the picture and the title, which stay, and the page of the current step below them.
struct InstallerView: View {
    let model: InstallerModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// False right after a change of the page. The buttons are in the same place on each page, so the second click of a double click would press one that nobody has seen yet.
    @State private var takesClicks = true

    var body: some View {
        ZStack {
            Color.installerBackground
            header
            page
                .id(model.step)
                .transition(.opacity)
                .allowsHitTesting(takesClicks)
        }
        .frame(width: Metrics.window.width, height: Metrics.window.height)
        .padding(.top, -Metrics.titleBar)
        .frame(width: Metrics.window.width, height: Metrics.window.height - Metrics.titleBar)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: model.step)
        .task {
            model.monitor.start()
            model.pi.watch()
            await model.askForLists()
            #if DEBUG
            if let step = UserDefaults.standard.string(forKey: "InstallerStep").flatMap(InstallerStep.init) {
                try? await Task.sleep(for: .milliseconds(600)) // until the drives are known
                await model.jump(to: step)
            }
            // To look at a sheet: -InstallerSheet feedback
            if let sheet = UserDefaults.standard.string(forKey: "InstallerSheet").flatMap(InstallerModel.HelpSheet.init) { try? await Task.sleep(for: .seconds(3)); model.helpSheet = sheet }
            #endif
        }
        .sheet(item: Bindable(model).helpSheet) { sheet in
            switch sheet {
            case .notice: NoticeSheet()
            case .feedback: FeedbackSheet(model: model)
            }
        }
        .onChange(of: model.step) { takesClicks = false; AccessibilityNotification.ScreenChanged().post() }
        .task(id: model.step) {
            try? await Task.sleep(for: .seconds(max(0.4, NSEvent.doubleClickInterval)))
            if !Task.isCancelled { takesClicks = true }
        }
        .onChange(of: model.monitor.drives) { model.drivesChanged() }
        // Another board, another question
        .onChange(of: model.pi.state) { if model.pi.state != .offering { model.showsAllDrives = false } }
        // The user may have installed something in the meantime
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if model.step == .components { Task { await model.findComponents() } }
        }
    }

    private var isWelcome: Bool { model.step == .welcome }

    @ViewBuilder private var header: some View {
        if model.step != .finished {
            HeroPicture()
                .frame(width: isWelcome ? 300 : 180, height: isWelcome ? 300 : 180)
                .position(x: Metrics.middle, y: isWelcome ? 266 : 165)
            Text("pitayaOS")
                .installerTitle()
                .position(x: Metrics.middle, y: isWelcome ? Metrics.welcomeTitle : Metrics.title)
        }
    }

    @ViewBuilder private var page: some View {
        switch model.step {
        case .welcome: WelcomePage(model: model)
        case .components: ComponentsPage(model: model)
        case .board: BoardPage(model: model)
        case .macOS: MacOSPage(model: model)
        case .options: OptionsPage(model: model)
        case .destination: DestinationPage(model: model)
        case .imageSettings: ImageSettingsPage(model: model)
        case .summary: SummaryPage(model: model)
        case .building: BuildingPage(model: model)
        case .finished: FinishedPage(model: model)
        }
    }
}
