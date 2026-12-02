import CarPlay
import SalemCore
import SalemLibrary

/// The CarPlay scene (plan D11): tabs of lists whose items play as their rules say, then the system's Now Playing.
/// The library and the player live in `AppDelegate`, created at launch even when iOS starts Salem for CarPlay alone.
final class CarPlayScene: UIResponder, CPTemplateApplicationSceneDelegate {
    private var interface: CPInterfaceController?

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController
    ) {
        interface = interfaceController
        let playlists = CPListTemplate(title: "Playlists", sections: [])
        playlists.tabImage = UIImage(systemName: "music.note.list")
        playlists.emptyViewTitleVariants = ["No Playlists"]
        playlists.emptyViewSubtitleVariants = ["Add playlists on your iPhone."]
        interfaceController.setRootTemplate(CPTabBarTemplate(templates: [playlists]), animated: false, completion: nil)
        Task { await showPlaylists(in: playlists) }
    }

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        interface = nil
    }

    /// The Playlists shelf (plan D20), as the iPhone shows it.
    private func showPlaylists(in template: CPListTemplate) async {
        let summaries = (try? await AppDelegate.shared?.scanner?.database.listedPlaylists()) ?? []
        let items = summaries.map { summary in
            let detail: String? =
                switch summary.source {
                case .custom: "Playlist"
                case .folder: summary.subtitle ?? "Folder"
                case .album: summary.subtitle
                }
            let item = CPListItem(text: summary.title, detailText: detail)
            item.handler = { [weak self] _, completion in
                Task {
                    await self?.play(summary.source)
                    completion()
                }
            }
            return item
        }
        template.updateSections([CPListSection(items: items)])
    }

    /// Plays `source` where its `onReturn` rule says, and shows Now Playing once it plays.
    private func play(_ source: PlaylistSource) async {
        guard let app = AppDelegate.shared else { return }
        await app.play(source)
        guard let interface, app.player?.playlist?.source == source,
            interface.topTemplate !== CPNowPlayingTemplate.shared
        else { return }
        _ = try? await interface.pushTemplate(CPNowPlayingTemplate.shared, animated: true)
    }
}
