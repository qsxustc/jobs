import SwiftUI

struct TrashView: View {
    @EnvironmentObject private var store: AppStore
    let onOpenApplication: (UUID) -> Void
    @State private var pendingDelete: DeletedApplication?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                PageHeading(title: "回收站", subtitle: "已删除的投递保留在本机，可随时恢复。只有手动永久删除才会移出回收站。")
                if store.deletedApplications.isEmpty {
                    EmptyStateView(icon: "trash", title: "回收站为空", message: "删除投递后，可在这里找回岗位、日程、待办和状态历史。")
                }
                ForEach(store.deletedApplications) { entry in
                    HStack(spacing: 14) {
                        CompanyAvatar(name: entry.company.name, size: 42)
                        VStack(alignment: .leading, spacing: 5) {
                            Text("\(entry.company.name) · \(entry.application.position)").font(.headline)
                            Text("\(entry.events.count) 项日程 · \(entry.todos.count) 项待办 · \(entry.history.count) 条状态历史")
                            Text("删除于 \(AppFormatters.fullDate.string(from: entry.deletedAt))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("恢复") {
                            if store.restoreApplication(id: entry.id) {
                                Task { await ReminderService.refresh(store: store) }
                                onOpenApplication(entry.id)
                            }
                        }.buttonStyle(.borderedProminent)
                        Button("永久删除", role: .destructive) { pendingDelete = entry }
                    }
                    .padding(18)
                    .appSurface(cornerRadius: 14)
                }
            }
            .padding(30)
            .frame(maxWidth: 940)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("回收站")
        .alert("永久删除这条投递？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { entry in
            Button("永久删除", role: .destructive) { store.permanentlyDeleteApplication(id: entry.id) }
            Button("取消", role: .cancel) {}
        } message: { entry in
            Text("“\(entry.company.name) · \(entry.application.position)”及关联日程、待办和历史将从回收站移除，无法撤销。已有备份不受影响。")
        }
    }
}
