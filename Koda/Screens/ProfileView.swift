import SwiftUI

// Compatibility entry point: the single-account app opens settings directly.
struct ProfileView: View {
    @Environment(AppModel.self) private var app
    var body: some View { SettingsView().appEnvironment(app) }
}
