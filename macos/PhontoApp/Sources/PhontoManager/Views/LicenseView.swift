import PhontoCore
import SwiftUI

struct LicenseView: View {
    private enum Document: String, CaseIterable, Identifiable {
        case notice
        case gpl
        case thirdParty
        var id: String { rawValue }
        var title: String {
            switch self {
            case .notice: L10n.text("ui.license.notice")
            case .gpl: L10n.text("ui.license.gpl")
            case .thirdParty: L10n.text("ui.license.third_party")
            }
        }
        var filename: String {
            switch self {
            case .notice: "NOTICE"
            case .gpl: "LICENSE"
            case .thirdParty: "THIRD_PARTY_NOTICES.md"
            }
        }
    }

    @State private var document: Document = .notice
    private struct Paragraph: Identifiable {
        let id: String
        let text: String
    }

    @State private var paragraphs: [Paragraph] = []

    private func display(_ text: String, documentID: String) {
        paragraphs = text.components(separatedBy: "\n\n").enumerated().map {
            Paragraph(id: "\(documentID):\($0.offset)", text: $0.element)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Phonto Native").font(.title2).bold()
            Text(L10n.text("ui.license.description"))
                .foregroundStyle(.secondary)
            Link(L10n.text("ui.license.source"), destination: URL(string: "https://github.com/Frankw618/phonto-native")!)
            Picker(L10n.text("ui.license.document"), selection: $document) {
                ForEach(Document.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(paragraphs) { paragraph in
                        Text(verbatim: paragraph.text)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
                .id(document)
            }
            .background(.background)
        }
        .padding(20)
        .frame(minWidth: 580, minHeight: 400)
        .task(id: document) {
            guard let root = Bundle.main.resourceURL else {
                display(L10n.text("ui.license.missing_resources"), documentID: document.filename)
                return
            }
            do {
                display(try String(contentsOf: root.appendingPathComponent(document.filename), encoding: .utf8), documentID: document.filename)
            } catch {
                display(L10n.format("ui.license.read_error", error.localizedDescription), documentID: document.filename)
            }
        }
    }
}
