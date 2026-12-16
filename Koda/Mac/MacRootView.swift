import KodaCore
import SwiftUI

/// A place in the Mac's sidebar.
enum MacSection: Hashable {
    case home, radio, browse, search
    case recent, history, liked, albums, playlists, artists, downloads, offline
    case userPlaylist(UUID)
    /// An album, playlist or artist pinned to the top of the sidebar.
    case pinned(Pin)
}
