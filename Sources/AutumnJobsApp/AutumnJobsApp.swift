import SwiftUI

@main
struct AutumnJobs: App {
    static let mainWindowID = "main"
    @StateObject private var store = AppStore()
    @StateObject private var mailInbox = MailInboxStore()
    @StateObject private var mailAI = MailAIStore()
    @NSApplicationDelegateAdaptor(BackgroundIdleService.self) private var backgroundIdleService

    var body: some Scene {
        Window("秋招助手", id: Self.mainWindowID) {
            MainWindowView(backgroundIdleService: backgroundIdleService)
                .environmentObject(store)
                .environmentObject(mailInbox)
                .environmentObject(mailAI)
                .frame(minWidth: 1_080, minHeight: 700)
        }
        .defaultSize(width: 1_280, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建投递") {
                    NotificationCenter.default.post(name: .newApplication, object: nil)
                }
                .keyboardShortcut("n", modifiers: .command)
            }
        }
    }
}

private struct MainWindowView: View {
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var mailInbox: MailInboxStore
    let backgroundIdleService: BackgroundIdleService

    var body: some View {
        RootView()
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
