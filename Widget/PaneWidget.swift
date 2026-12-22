import SwiftUI
import WidgetKit

struct PaneEntry: TimelineEntry {
    let date: Date
    let content: WidgetContent
}

struct PaneProvider: TimelineProvider {
    func placeholder(in context: Context) -> PaneEntry { PaneEntry(date: .now, content: WidgetContent()) }

    func getSnapshot(in context: Context, completion: @escaping (PaneEntry) -> Void) {
        completion(PaneEntry(date: .now, content: PaneShared.widgetContent))
    }

    // Pane reloads the widget when favorites change.
    func getTimeline(in context: Context, completion: @escaping (Timeline<PaneEntry>) -> Void) {
        completion(Timeline(entries: [PaneEntry(date: .now, content: PaneShared.widgetContent)], policy: .never))
    }
}

struct PaneWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: PaneEntry

    var body: some View {
        switch family {
        case .accessoryCircular:
            Image(systemName: "plus.magnifyingglass")
                .font(.title2.weight(.semibold))
                .accessibilityLabel("New Tab")
                .widgetURL(PaneShared.newTabURL)
                .containerBackground(for: .widget) { AccessoryWidgetBackground() }
        case .systemMedium:
            medium
                .containerBackground(.background, for: .widget)
        default:
            VStack(alignment: .leading) {
                Image(systemName: "magnifyingglass")
                    .font(.title.weight(.semibold))
                    .foregroundStyle(.tint)
                    .widgetAccentable()
                Spacer()
                Text("New Tab").font(.headline)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .widgetURL(PaneShared.newTabURL)
            .containerBackground(.background, for: .widget)
        }
    }

    private var medium: some View {
        VStack(spacing: 14) {
            Link(destination: PaneShared.newTabURL) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                    Text("Search or enter website").lineLimit(1)
                    Spacer(minLength: 0)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(.fill.tertiary, in: .capsule)
            }
            if entry.content.favorites.isEmpty {
                Text(entry.content.isHidden ? "Favorites stay hidden while Pane is set to lock." : "Favorites you add in Pane appear here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(entry.content.favorites.prefix(4)) { favorite in
                        Link(destination: PaneShared.openURL(for: favorite.url)) { tile(favorite) }
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
    }

    private func tile(_ favorite: WidgetFavorite) -> some View {
        VStack(spacing: 5) {
            Group {
                if let icon = favorite.icon.flatMap(UIImage.init(data:)) {
                    Image(uiImage: icon).resizable().scaledToFit().padding(7)
                } else {
                    Text(favorite.title.prefix(1).uppercased()).font(.title3.weight(.semibold)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 44, height: 44)
            .background(.fill.tertiary, in: .rect(cornerRadius: 12))
            Text(favorite.title).font(.caption2).foregroundStyle(.primary).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

@main
struct PaneWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "PaneFavorites", provider: PaneProvider()) { PaneWidgetView(entry: $0) }
            .configurationDisplayName("Favorites and New Tab")
            .description("Start a search or open a favorite in Pane.")
            .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular])
    }
}
