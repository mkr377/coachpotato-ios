import SwiftUI

let brandBlue = Color(red: 0.0, green: 0.451, blue: 0.608) // #00739B

enum AppRoute: Hashable {
    case detail(MediaTitle)
    case posterSearch(String)
    case aggregateSearch(String)
    case history
    case downloads
    case sources
    case ruleRepository
}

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

    var body: some View {
        TabView(selection: $selectedTab) {
            HomeTabView()
                .tabItem { Label("首页", systemImage: "house") }
                .tag(0)

            FavoritesTabView()
                .tabItem { Label("收藏", systemImage: "bookmark") }
                .tag(1)

            ProfileTabView()
                .tabItem { Label("我的", systemImage: "person") }
                .tag(2)
        }
    }
}

extension View {
    func appDestinations() -> some View {
        self.navigationDestination(for: AppRoute.self) { route in
            switch route {
            case .detail(let item):
                CatalogDetailScreen(item: item)
            case .posterSearch(let keyword):
                PosterSearchScreen(initialQuery: keyword)
            case .aggregateSearch(let keyword):
                AggregateSearchScreen(initialQuery: keyword)
            case .history:
                HistoryListView()
            case .downloads:
                DownloadsManageView()
            case .sources:
                SourcesManageView()
            case .ruleRepository:
                RuleRepositoryView()
            }
        }
    }
}
