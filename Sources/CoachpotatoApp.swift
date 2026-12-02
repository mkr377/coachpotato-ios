import SwiftUI
import UIKit

let brandBlue = Color(red: 0.0, green: 115.0 / 255.0, blue: 155.0 / 255.0) // #00739B

// Keep iOS interactive edge-swipe back gesture active when navigation bars are hidden
extension UINavigationController: UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        viewControllers.count > 1
    }
}

func dismissKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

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
                .preferredColorScheme(.light)
        }
    }
}

struct RootTabView: View {
    @EnvironmentObject var library: LibraryStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab = 0
    @State private var homeResetToken = UUID()
    @State private var favResetToken = UUID()
    @State private var profileResetToken = UUID()
    @State private var lastAutoSync: Date = .distantPast

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                HomeTabView(resetToken: homeResetToken)
                    .opacity(selectedTab == 0 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 0)

                FavoritesTabView(resetToken: favResetToken)
                    .opacity(selectedTab == 1 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 1)

                ProfileTabView(resetToken: profileResetToken)
                    .opacity(selectedTab == 2 ? 1 : 0)
                    .allowsHitTesting(selectedTab == 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            AndroidBottomNavBar(selectedTab: selectedTab) { tapped in
                dismissKeyboard()
                if selectedTab == tapped {
                    // Tapping active tab resets its navigation stack to root (matches Android home()/library()/profile())
                    if tapped == 0 { homeResetToken = UUID() }
                    else if tapped == 1 { favResetToken = UUID() }
                    else { profileResetToken = UUID() }
                } else {
                    if tapped == 0 { homeResetToken = UUID() }
                    else if tapped == 1 { favResetToken = UUID() }
                    else { profileResetToken = UUID() }
                    withAnimation(.easeOut(duration: 0.15)) {
                        selectedTab = tapped
                    }
                }
            }
        }
        .background(Color.white.ignoresSafeArea())
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                autoSyncIfNeeded()
            }
        }
        .onAppear {
            autoSyncIfNeeded()
        }
    }

    private func autoSyncIfNeeded() {
        guard library.davConfig.enabled,
              !library.davConfig.url.isEmpty,
              Date().timeIntervalSince(lastAutoSync) >= 60 else { return }
        lastAutoSync = Date()
        Task {
            if let res = try? await CatalogService.shared.syncWebDav(
                config: library.davConfig,
                favorites: library.favorites,
                history: library.history
            ) {
                await MainActor.run {
                    library.applySync(favorites: res.favorites, history: res.history)
                    library.davStatus = ""
                }
            }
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
