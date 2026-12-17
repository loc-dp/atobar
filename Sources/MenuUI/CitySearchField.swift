import Foundation
import SettingsKit
import TimeWeatherKit
#if os(macOS)
import SwiftUI

/// A search box that looks cities up with Open-Meteo geocoding and lists the matches as buttons.
struct CitySearchField: View {
    let placeholder: String
    /// Results for which this returns false are shown but cannot be picked.
    var isPickable: (GeocodingResult) -> Bool = { _ in true }
    let onPick: (GeocodingResult) -> Void

    @State private var query = ""
    @State private var results: [GeocodingResult] = []
    @State private var failed = false
    @State private var searched = false
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField(L(placeholder), text: $query)
                .onChange(of: query) { scheduleSearch($0) }
            if failed {
                Text("Search unavailable").font(.system(size: 10)).foregroundStyle(.secondary)
            } else if searched && results.isEmpty {
                Text("No matches").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            ForEach(results) { result in
                Button {
                    onPick(result)
                    task?.cancel()
                    query = ""
                    results = []
                    searched = false
                } label: {
                    Text(Self.label(for: result)).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless)
                .disabled(!isPickable(result))
            }
        }
        .onDisappear { task?.cancel() }
    }

    static func label(for result: GeocodingResult) -> String {
        [result.name, result.admin1, result.country]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    private func scheduleSearch(_ text: String) {
        task?.cancel()
        failed = false
        searched = false
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else {
            results = []
            return
        }
        let language = AppLanguage.active.hasPrefix("vi") ? "vi" : "en"
        task = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            do {
                let found = try await GeocodingService.search(text, language: language)
                guard !Task.isCancelled else { return }
                results = Array(found.prefix(8))
                searched = true
            } catch {
                guard !Task.isCancelled else { return }
                results = []
                failed = true
            }
        }
    }
}
#endif
