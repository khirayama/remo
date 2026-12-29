import SwiftUI

/// One entry of `shared/licenses/manual-licenses.json`.
struct AssetLicense: Decodable, Identifiable {
    let id: String
    let name: String
    let license: String
    let source: String
    let text: String

    static func bundled() -> [AssetLicense] {
        guard let url = Bundle.main.url(forResource: "manual-licenses", withExtension: "json"),
              let data = try? Data(contentsOf: url)
        else { return [] }
        return (try? JSONDecoder().decode([AssetLicense].self, from: data)) ?? []
    }
}

/// The licenses of the bundled icons. The iOS app has no third-party packages,
/// so unlike LicensesDialog on the web and Android it has no list of those.
struct LicensesSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var licenses: [AssetLicense] = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                Text(tr("同梱アセット"))
                    .font(RemoFont.titleMedium)
                    .foregroundStyle(RemoStyle.ink)
                    .accessibilityAddTraits(.isHeader)
                ForEach(licenses) { license in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 12) {
                            if let url = URL(string: license.source) { Link(license.source, destination: url).font(RemoFont.bodySmall) }
                            Text(license.text)
                                .font(RemoFont.bodySmall)
                                .foregroundStyle(RemoStyle.inkSecondary)
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 8)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(license.name).font(RemoFont.bodyLarge).foregroundStyle(RemoStyle.ink)
                            Text(license.license).font(RemoFont.bodySmall).foregroundStyle(RemoStyle.inkSecondary)
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 28)
            .padding(.bottom, 16)
        }
        .tint(RemoStyle.green)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button(tr("閉じる")) { dismiss() }.buttonStyle(TextActionStyle())
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RemoStyle.surface)
        }
        .onEscapeKey { dismiss() }
        .presentationDetents([.large])
        .presentationCornerRadius(RemoRadius.extraLarge)
        .presentationBackground(RemoStyle.surface)
        .onAppear { licenses = AssetLicense.bundled() }
    }
}
