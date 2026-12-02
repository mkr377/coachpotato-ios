import SwiftUI

@main
struct CoachpotatoApp: App {
    @StateObject private var library = LibraryStore()
    @StateObject private var downloader = DownloadEngine.shared

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(library)
                .environmentObject(downloader)
        }
    }
}

struct RootTabView: View {
    @State private var selectedTab = 0
    @State private var pendingSearch = ""

    var body: some View {
        TabView(selection: $selectedTab) {
            HomeTabView(onSelectSearch: triggerSearch)
                .tabItem { Label("推荐", systemImage: "house") }
                .tag(0)

            SearchTabView(externalQuery: $pendingSearch)
                .tabItem { Label("搜索", systemImage: "magnifyingglass") }
                .tag(1)

            DownloadsTabView()
                .tabItem { Label("离线下载", systemImage: "arrow.down.circle") }
                .tag(2)

            ProfileTabView(onSelectSearch: triggerSearch)
                .tabItem { Label("我的", systemImage: "person") }
                .tag(3)
        }
    }

    private func triggerSearch(_ keyword: String) {
        pendingSearch = keyword
        selectedTab = 1
    }
}
