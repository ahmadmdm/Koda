import SwiftUI

/// Settings › Appearance › Home sections: which Music Home blocks and Video Home topics show,
/// and the order they show in. Changes apply to the Home screens at once.
struct HomeSectionsView: View {
    @State private var custom = HomeCustomization.shared

    var body: some View {
        Form {
            Section {
                ForEach(custom.musicOrder) { section in
                    Toggle(isOn: Binding(get: { !custom.hiddenMusic.contains(section) },
                                         set: { custom.setMusicHidden(section, !$0) })) {
                        Text(section.title)
                    }
                }
                .onMove { custom.moveMusic(from: $0, to: $1) }
                Button("Reset Music Home") { custom.resetMusic() }
                    .disabled(custom.isMusicDefault)
            } header: {
                Text("Music Home")
            } footer: {
                Text("Turn a section off to hide it from Music Home. Use Edit to change the order.")
            }

            Section {
                ForEach(custom.topicOrder, id: \.self) { key in
                    if let topic = VideoTopic.all.first(where: { $0.key == key }) {
                        Toggle(isOn: Binding(get: { !custom.hiddenTopics.contains(key) },
                                             set: { custom.setTopicHidden(key, !$0) })) {
                            Label {
                                Text(verbatim: topic.title)
                            } icon: {
                                Image(systemName: topic.icon)
                            }
                        }
                        .disabled(!custom.hiddenTopics.contains(key) && !custom.canHideTopic(key))
                    }
                }
                .onMove { custom.moveTopics(from: $0, to: $1) }
                Button("Reset Video Home") { custom.resetTopics() }
                    .disabled(custom.isTopicsDefault)
            } header: {
                Text("Video Home")
            } footer: {
                Text("Choose the topic tabs on Video Home and their order. At least one stays on.")
            }
        }
        .navigationTitle("Home sections")
        .m3ListBackground()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { EditButton() }
    }
}
