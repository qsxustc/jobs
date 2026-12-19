import SwiftUI

@main
struct AutumnJobs: App {
    static let mainWindowID = "main"
    @StateObject private var store = AppStore()
    @StateObject private var router = WorkspaceRouter()
    @AppStorage("showMenuBar") private var showMenuBar = true
    @StateObject private var mailInbox = MailInboxStore()
    @StateObject private var mailAI = MailAIStore()
    @NSApplicationDelegateAdaptor(BackgroundIdleService.self) private var backgroundIdleService

    var body: some Scene {
        Window("秋招助手", id: Self.mainWindowID) {
            MainWindowView(backgroundIdleService: backgroundIdleService)
                .environmentObject(store)
                .environmentObject(router)
                .environmentObject(mailInbox)
                .environmentObject(mailAI)
                .frame(minWidth: 1_080, minHeight: 700)
        }
        .defaultSize(width: 1_280, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建投递") {
                    router.pending = .newApplication
                    backgroundIdleService.openMainWindow?()
                }
                .keyboardShortcut("n", modifiers: .command)
                Button("全局搜索…") {
                    router.pending = .search
                    backgroundIdleService.openMainWindow?()
                }
                .keyboardShortcut("k", modifiers: .command)
            }
        }
        MenuBarExtra("秋招助手", systemImage: "briefcase", isInserted: $showMenuBar) {
            MenuBarView()
                .environmentObject(store)
                .environmentObject(router)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MainWindowView: View {
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var mailInbox: MailInboxStore
    let backgroundIdleService: BackgroundIdleService

    var body: some View {
        TimelineView(.everyMinute) { _ in
            RootView(summary: WorkspaceSummary(store: store, now: Date()))
        }
        .onAppear {
            backgroundIdleService.attach(store: store, mailInbox: mailInbox)
            // Keep the scene action available even after its window closes.
            backgroundIdleService.openMainWindow = { [openWindow] in
                openWindow(id: AutumnJobs.mainWindowID)
            }
        }
        .task {
            await ReminderService.refresh(store: store)
            await mailInbox.startIfEnabled()
        }
    }
}

extension Notification.Name {
    static let newApplication = Notification.Name("AutumnJobs.newApplication")
}
