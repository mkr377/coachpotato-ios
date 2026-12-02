import SwiftUI

let brandBlue = Color(red: 0.0, green: 0.451, blue: 0.608) // #00739B

@main
struct CoachpotatoApp: App {
    @StateObject private var library = LibraryStore()
    @StateObject private var downloader = DownloadEngine.shared

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(library)
                .environmentObject(downloader)
                .tint(brandBlue)
        }
    }
}

struct RootTabView: View {
    @State private var selectedTab = 0
    @State private var activeSearch: SearchRequest?

    var body: some View {
        TabView(selection: $selectedTab) {
            HomeTabView(onOpenSearch: openSearch)
                .tabItem { Label("首页", systemImage: "house") }
                .tag(0)

            FavoritesTabView(onOpenSearch: openSearch)
                .tabItem { Label("收藏", systemImage: "bookmark") }
                .tag(1)

            ProfileTabView(onOpenSearch: openSearch)
                .tabItem { Label("我的", systemImage: "person") }
                .tag(2)
        }
        .fullScreenCover(item: $activeSearch) { req in
            SearchResultsScreen(initialQuery: req.keyword)
        }
    }

    private func openSearch(_ keyword: String) {
        let q = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        activeSearch = SearchRequest(keyword: q)
    }
}

struct SearchRequest: Identifiable {
    let id = UUID()
    let keyword: String
}
