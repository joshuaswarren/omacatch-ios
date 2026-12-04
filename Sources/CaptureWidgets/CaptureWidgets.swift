#if canImport(WidgetKit)
import WidgetKit
import SwiftUI

#if canImport(WidgetKit)
/// The capture widget family: one single-note capture tile plus a grid
/// variant, both deep-linking into the editor with the store pre-opened.
struct CaptureEntry: TimelineEntry {
    let date: Date
}

struct CaptureProvider: TimelineProvider {
    func placeholder(in context: Context) -> CaptureEntry {
        CaptureEntry(date: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (CaptureEntry) -> Void) {
        completion(CaptureEntry(date: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CaptureEntry>) -> Void) {
        completion(Timeline(entries: [CaptureEntry(date: Date())], policy: .never))
    }
}

struct SingleCaptureView: View {
    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: "square.and.pencil")
            Text("Capture").font(.caption)
        }
        .widgetURL(URL(string: "omacatch://capture"))
    }
}

struct CaptureWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CaptureWidget", provider: CaptureProvider()) { _ in
            SingleCaptureView()
        }
        .configurationDisplayName("Capture")
        .description("Start a note instantly.")
        // accessoryRectangular is iOS/watchOS/lock-screen only; the macOS
        // host build (swift test) compiles this file, so gate the family.
        #if os(iOS)
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
        #else
        .supportedFamilies([.systemSmall, .systemMedium])
        #endif
    }
}

#endif
#endif
