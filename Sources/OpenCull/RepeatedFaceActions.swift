import CullCore
import SwiftUI

/// The photographer sees all members before applying a single identity decision.
struct RepeatedFaceActions: View {
    let rows: [ShootPersonFace]
    let targets: [Int]
    let references: [Int: ShootPersonFace]
    @State private var reviewing: ReviewedSet?

    private struct ReviewedSet: Identifiable {
        let id = UUID()
        let rows: [ShootPersonFace]
        let targets: [Int]
        let references: [Int: ShootPersonFace]
    }

    var body: some View {
        HStack {
            Text("\(rows.count) appearances may belong to the same person.")
            Spacer()
            Button("Review together…") {
                reviewing = ReviewedSet(rows: rows, targets: targets, references: references)
            }
        }
        .padding(10)
        .sheet(item: $reviewing) { snapshot in
            RepeatedFaceSheet(rows: snapshot.rows, targets: snapshot.targets, references: snapshot.references)
        }
    }
}

private struct RepeatedFaceSheet: View {
    @Environment(LibraryModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let rows: [ShootPersonFace]
    let targets: [Int]
    let references: [Int: ShootPersonFace]
    private enum Destination: Hashable { case newPerson, person(Int) }
    @State private var destination: Destination?
    @State private var changed = false

    private var target: Int? {
        if case let .person(id) = destination { return id }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Do these \(rows.count) photos show the same person?").font(.title2.bold())
            Text("If one differs, close this view and review that face individually.")
                .foregroundStyle(.secondary)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110))]) {
                    ForEach(rows) { row in
                        if let item = model.item(withID: row.photoID) {
                            RepeatedFaceCrop(row: row, item: item)
                        }
                    }
                }
            }
            Picker("File under", selection: $destination) {
                Text("Choose a person…").tag(nil as Destination?)
                Text("New person").tag(Optional(Destination.newPerson))
                ForEach(targets, id: \.self) { id in Text("Person \(id)").tag(Optional(Destination.person(id))) }
            }
            if let target, let ref = references[target], let item = model.item(withID: ref.photoID) {
                HStack {
                    RepeatedFaceCrop(row: ref, item: item).frame(width: 116)
                    Text("Reference for Person \(target)").font(.callout)
                }
            }
            if changed {
                Text("This set changed. Close this view and review its current members.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("File \(rows.count) appearances") {
                    if model.assignRepeatedPeople(faceIDs: rows.map(\.id), to: target) { dismiss() }
                    else { changed = true }
                }.buttonStyle(.borderedProminent).disabled(destination == nil || changed)
            }
        }.padding(20).frame(width: 680, height: 540)
    }
}

private struct RepeatedFaceCrop: View {
    let row: ShootPersonFace
    let item: PhotoItem
    @State private var crop: CGImage?
    @State private var finished = false

    var body: some View {
        VStack {
            Group {
                if let crop {
                    Image(decorative: crop, scale: 1).resizable().scaledToFit()
                } else if finished {
                    Image(systemName: "photo.badge.exclamationmark").accessibilityLabel("Preview unavailable")
                } else { ProgressView().controlSize(.small) }
            }.frame(height: 86)
            Text(item.fileName).font(.caption).lineLimit(1).truncationMode(.middle)
        }
        .task(id: row.id) {
            crop = nil; finished = false
            let preview = await PreviewCache.shared.burstPreview(for: item, size: 1200)
            guard !Task.isCancelled else { return }
            if case .image(let image) = preview.result {
                if let box = row.boundingBox {
                    let w = CGFloat(image.width), h = CGFloat(image.height)
                    let rect = CGRect(x: box.minX * w, y: box.minY * h, width: box.width * w, height: box.height * h)
                    let region = rect.insetBy(dx: -rect.width * 0.2, dy: -rect.height * 0.2)
                        .intersection(CGRect(x: 0, y: 0, width: w, height: h)).integral
                    if !region.isEmpty { crop = image.cropping(to: region) }
                } else { crop = image }
            }
            finished = true
        }
    }
}
