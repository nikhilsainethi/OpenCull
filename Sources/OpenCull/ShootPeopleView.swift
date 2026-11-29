import CullCore
import SwiftUI

enum PeopleSection: Hashable {
    case matches, ignored
    case person(Int), repeated(String)
}

/// Rebuild once when an index changes. A group photo can occur under several
/// people; quality selections and keyboard focus always address a specific face.
struct PeopleBrowserCatalog {
    private(set) var members: [Int: [ShootPersonFace]] = [:]
    private(set) var pending: [ShootPersonFace] = []
    private(set) var ignored: [ShootPersonFace] = []
    private(set) var assignedByPhoto: [String: Set<Int>] = [:]
    private(set) var personIDs: [Int] = []
    private(set) var referenceByPerson: [Int: ShootPersonFace] = [:]
    private(set) var goodCount = 0
    private var byBucket: [Int: [PersonBucket: [ShootPersonFace]]] = [:]
    private var byID: [String: ShootPersonFace] = [:]

    private(set) var repeatedKeys: [String] = []
    private var repeatedRows: [String: [ShootPersonFace]] = [:]
    private var repeatedKeyByFace: [String: String] = [:]

    init(_ faces: [ShootPersonFace] = [], repeatedMatches: [[String]] = []) {
        for face in faces {
            byID[face.id] = face
            if face.isIgnored { ignored.append(face); continue }
            if let person = face.personID {
                members[person, default: []].append(face)
                byBucket[person, default: [:]][face.bucket, default: []].append(face)
                assignedByPhoto[face.photoID, default: []].insert(person)
                if referenceByPerson[person].map({ Self.referenceRank(face) > Self.referenceRank($0) }) ?? true {
                    referenceByPerson[person] = face
                }
                if face.bucket == .good { goodCount += 1 }
            } else {
                pending.append(face)
            }
        }
        personIDs = members.keys.sorted()
        for ids in repeatedMatches {
            let rows = ids.compactMap { byID[$0] }
            guard let key = rows.first?.id, rows.count > 1, rows.count == ids.count,
                  rows.allSatisfy({ $0.personID == nil && !$0.isIgnored && $0.faceIndex >= 0 }) else { continue }
            repeatedRows[key] = rows
            repeatedKeys.append(key)
            for row in rows { repeatedKeyByFace[row.id] = key }
        }
    }

    private static func referenceRank(_ face: ShootPersonFace) -> Int {
        let support = face.identitySource == .manual || face.identitySource == .seed ? 1 : 0
        return (face.faceIndex >= 0 ? 2 : 0) + support
    }

    func rows(in section: PeopleSection, bucket: PersonBucket?) -> [ShootPersonFace] {
        switch section {
        case .repeated(let key): return repeatedRows[key] ?? []
        case .matches: return pending
        case .ignored: return ignored
        case .person(let id):
            if let bucket { return byBucket[id]?[bucket] ?? [] }
            return members[id] ?? []
        }
    }

    func selected(_ id: String?, in section: PeopleSection, bucket: PersonBucket?) -> ShootPersonFace? {
        guard let id, let face = byID[id] else { return nil }
        switch section {
        case .repeated(let key): return repeatedKeyByFace[id] == key ? face : nil
        case .matches: return face.personID == nil && !face.isIgnored ? face : nil
        case .ignored: return face.isIgnored ? face : nil
        case .person(let person):
            return face.personID == person && (bucket == nil || bucket == face.bucket) ? face : nil
        }
    }

    func availablePeople(forGroup key: String) -> [Int] {
        guard let rows = repeatedRows[key] else { return [] }
        let occupied = rows.reduce(into: Set<Int>()) { $0.formUnion(assignedByPhoto[$1.photoID] ?? []) }
        return personIDs.filter { !occupied.contains($0) }
    }

    func availablePeople(for photoID: String) -> [Int] {
        let occupied = assignedByPhoto[photoID] ?? []
        return personIDs.filter { !occupied.contains($0) }
    }

    func candidates(for face: ShootPersonFace) -> [Int] {
        let occupied = assignedByPhoto[face.photoID] ?? []
        let suggested = face.candidatePersonIDs.filter { members[$0] != nil && !occupied.contains($0) }
        let suggestions = Set(suggested)
        return suggested + availablePeople(for: face.photoID).filter { !suggestions.contains($0) }
    }
}

struct ShootPeopleView: View {
    @Environment(LibraryModel.self) private var model
    @State private var catalog = PeopleBrowserCatalog()
    @State private var section: PeopleSection?
    @State private var selectedID: String?
    @State private var filter: PersonBucket?

    private var activeSection: PeopleSection {
        if let section {
            if case let .repeated(key) = section, !catalog.repeatedKeys.contains(key) { return .matches }
            if case let .person(number) = section, catalog.members[number] == nil {
                return catalog.personIDs.first.map(PeopleSection.person) ?? .matches
            }
            return section
        }
        return catalog.personIDs.first.map(PeopleSection.person) ?? .matches
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading) {
                    Text(model.folder?.lastPathComponent ?? "Shoot").font(.headline)
                    if model.isAnalyzing {
                        Text("Analyzing photos before grouping people…").font(.caption)
                    } else if !model.peopleProgress.isEmpty {
                        Text(model.peopleProgress).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if model.isIndexingPeople || model.isAnalyzing || model.isExporting {
                    ProgressView().controlSize(.small)
                }
                if model.isExporting { Text(model.exportProgress).font(.caption) }
                Button("Refresh people", systemImage: "arrow.clockwise", action: model.retryOrRefreshPeople)
                    .disabled(model.isAnalyzing || model.isIndexingPeople || model.isExporting || model.isChoosingDestination)
                Button("Export Good photos…", systemImage: "square.and.arrow.up", action: model.exportPeoplePicks)
                    .disabled(catalog.goodCount == 0 || model.isAnalyzing || model.isIndexingPeople || model.isExporting || model.isChoosingDestination)
                    .help("Copy each person's Good originals into their own Finder folder")
            }
            .padding(12)
            Divider()
            if !model.hasIndexedPeople && catalog.members.isEmpty && catalog.pending.isEmpty && catalog.ignored.isEmpty {
                ContentUnavailableView(model.isAnalyzing || model.isIndexingPeople ? "Grouping people" : "People index unavailable",
                    systemImage: "person.2", description: Text(model.isAnalyzing ? "Review will be available after photo analysis."
                        : model.isIndexingPeople ? "Matching detected faces within this shoot." : "Choose Refresh people to try again."))
            } else if catalog.members.isEmpty && catalog.pending.isEmpty && catalog.ignored.isEmpty {
                ContentUnavailableView("No faces to group", systemImage: "person.crop.rectangle",
                    description: Text("Refresh after adding photos or retrying analysis."))
            } else {
                HSplitView {
                    sidebar.frame(minWidth: 155, idealWidth: 195, maxWidth: 265)
                    reviewArea.frame(minWidth: 650)
                }
                .disabled(model.isIndexingPeople || model.isExporting || model.isChoosingDestination || model.isAnalyzing)
            }
        }
        .onChange(of: model.peopleRevision, initial: true) { _, _ in
            catalog = PeopleBrowserCatalog(model.shootPeople.faces, repeatedMatches: model.shootPeople.repeatedMatches)
        }
        .task(id: model.isOpening || model.isAnalyzing || model.hasIndexedPeople) {
            if !model.isOpening && !model.isAnalyzing && !model.hasIndexedPeople { model.refreshPeople() }
        }
    }

    private var sidebar: some View {
        List(selection: Binding(get: { Optional(activeSection) }, set: { next in
            if next != section { section = next; selectedID = nil; filter = nil }
        })) {
            Section("Review") {
                Label("Uncertain matches", systemImage: "person.crop.circle.badge.questionmark")
                    .badge(catalog.pending.count).tag(PeopleSection.matches)
                if !catalog.ignored.isEmpty || section == .ignored {
                    Label("Ignored", systemImage: "eye.slash")
                        .badge(catalog.ignored.count).tag(PeopleSection.ignored)
                }
            }
            if !catalog.repeatedKeys.isEmpty {
                Section("Repeated faces to confirm") {
                    ForEach(catalog.repeatedKeys, id: \.self) { key in
                        let rows = catalog.rows(in: .repeated(key), bucket: nil)
                        if let row = rows.first, let item = model.item(withID: row.photoID) {
                            Label(item.fileName, systemImage: "person.2")
                                .lineLimit(1).badge(rows.count).tag(PeopleSection.repeated(key))
                        }
                    }
                }
            }
            Section("People in this shoot") {
                ForEach(catalog.personIDs, id: \.self) { id in
                    Label("Person \(id)", systemImage: "person.fill")
                        .badge(catalog.members[id]?.count ?? 0).tag(PeopleSection.person(id))
                }
            }
        }.listStyle(.sidebar)
    }

    @ViewBuilder private var reviewArea: some View {
        let section = activeSection
        let rows = catalog.rows(in: section, bucket: filter)
        switch section {
        case .repeated(let key):
            VStack(spacing: 0) {
                RepeatedFaceActions(rows: rows, targets: catalog.availablePeople(forGroup: key),
                                    references: catalog.referenceByPerson)
                Divider()
                facesPane(rows: rows, title: "Repeated faces", person: nil)
            }
        case .matches: facesPane(rows: rows, title: "Uncertain matches", person: nil)
        case .ignored: facesPane(rows: rows, title: "Ignored", person: nil)
        case .person(let person): facesPane(rows: rows, title: "Person \(person)", person: person)
        }
    }

    private func facesPane(rows: [ShootPersonFace], title: String, person: Int?) -> some View {
        let active = catalog.selected(selectedID, in: activeSection, bucket: filter) ?? rows.first
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title).font(.title2.bold())
                Spacer()
                if person != nil {
                    Picker("Photo collection", selection: $filter) {
                        Text("All").tag(nil as PersonBucket?)
                        ForEach(PersonBucket.allCases, id: \.self) { bucket in Text(bucket.title).tag(Optional(bucket)) }
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
            }.padding(12)
            Divider()
            if let active {
                HSplitView {
                    List(rows, selection: Binding(get: { Optional(active.id) }, set: { selectedID = $0 })) { row in
                        if let item = model.item(withID: row.photoID) {
                            HStack(spacing: 8) {
                                PhotoImageView(item: item, size: 128)
                                    .frame(width: 44, height: 38)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.fileName).lineLimit(1).truncationMode(.middle)
                                    Text(person == nil ? (row.faceIndex >= 0 ? "Face \(row.faceIndex + 1)" : "Whole photo") : row.bucket.title)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }.tag(row.id)
                        }
                    }
                    .frame(minWidth: 148, idealWidth: 185, maxWidth: 260)
                    ScrollView {
                        if let item = model.item(withID: active.photoID) {
                            PersonFaceReview(face: active, item: item, catalog: catalog)
                                .id(active.id)
                                .padding(14)
                        }
                    }.frame(minWidth: 450, maxWidth: .infinity)
                }
            } else {
                ContentUnavailableView(activeSection == .matches ? "No uncertain matches" : "No photos in this collection",
                    systemImage: person == nil ? "checkmark.circle" : "photo.on.rectangle")
            }
        }
    }
}

private struct PersonFaceReview: View {
    @Environment(LibraryModel.self) private var model
    let face: ShootPersonFace
    let item: PhotoItem
    let catalog: PeopleBrowserCatalog
    @State private var candidate: Int?
    private enum ReviewAction { case quality, correct, add }
    @State private var action = ReviewAction.quality
    @State private var wholePhoto = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(item.fileName).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if face.personID != nil && action == .quality && face.faceIndex >= 0 {
                    Toggle("Whole photo", isOn: $wholePhoto).toggleStyle(.switch)
                }
            }
            if face.isIgnored {
                faceImage(item, index: face.faceIndex, title: "Ignored face")
                Button("Return to uncertain matches") { model.setPersonIgnored(false, faceID: face.id) }
            } else if face.personID == nil || action != .quality {
                identityControls
            } else {
                faceImage(item, index: face.faceIndex, whole: wholePhoto, title: "Selected person's face")
                Text(face.manualBucket == nil ? "Automatic quality assessment" : "Your choice · \(face.bucket.title)").font(.headline)
                Text(face.reason).fixedSize(horizontal: false, vertical: true)
                Picker("Photo quality for Person \(face.personID ?? 0)", selection: Binding(
                    get: { face.bucket },
                    set: { model.setPersonBucket($0, faceID: face.id) })) {
                        ForEach(PersonBucket.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden()
                HStack {
                    if face.manualBucket != nil {
                        Button("Restore automatic \(face.automaticBucket.title)") { model.setPersonBucket(nil, faceID: face.id) }
                    }
                    Spacer()
                    Button("Change person…") { candidate = nil; action = .correct }
                }
                Button("Add a missing person…", systemImage: "person.badge.plus") {
                    candidate = nil
                    action = .add
                }
                .help("File this photo under an additional person whose face was missed.")
            }
        }
    }

    @ViewBuilder private var identityControls: some View {
        let adding = action == .add
        let whole = adding || face.faceIndex < 0
        let suggestions = adding ? [] : face.candidatePersonIDs
        let choices = adding ? catalog.availablePeople(for: face.photoID) : catalog.candidates(for: face)
        let selected = candidate.flatMap { choices.contains($0) ? $0 : nil }
            ?? choices.first(where: { suggestions.contains($0) })
        let reference = selected.flatMap { catalog.referenceByPerson[$0] }
        Text(adding ? "Who else appears in this photo?" : (whole ? "Who appears in this photo?" :
            (face.personID == nil ? "Is this the same person?" : "Choose the correct person"))).font(.headline)
        if adding {
            Text("The photo will appear in that person’s Needs review collection.").font(.subheadline)
        } else if whole {
            Text("Inspect the whole photo before assigning it to a person.").font(.subheadline)
        }
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading) {
                Text(whole ? "Whole photo" : "Face \(face.faceIndex + 1) in this photo").font(.caption)
                faceImage(item, index: face.faceIndex, whole: whole, title: "Face to identify")
            }
            if let reference, let referenceItem = model.item(withID: reference.photoID), let selected {
                VStack(alignment: .leading) {
                    Text("Person \(selected) · \(referenceItem.fileName)").font(.caption).lineLimit(1)
                    faceImage(referenceItem, index: reference.faceIndex, title: "Reference face for Person \(selected)")
                }
            }
        }
        if !choices.isEmpty {
            Picker("Compare with", selection: Binding(get: { selected }, set: { candidate = $0 })) {
                Text("Choose a person").tag(nil as Int?)
                ForEach(choices, id: \.self) { number in
                    Text(suggestions.contains(number) ? "Person \(number) · suggested" : "Person \(number)").tag(Optional(number))
                }
            }
        }
        if let selected {
            Button(adding ? "Add to Person \(selected)" : "Assign to Person \(selected)") {
                filePhoto(with: selected)
            }.buttonStyle(.borderedProminent)
        }
        HStack {
            Button("Create new person") { filePhoto(with: nil) }
            if action != .quality { Button("Cancel") { action = .quality } }
            Spacer()
            if !adding {
                Button("Ignore") { model.setPersonIgnored(true, faceID: face.id) }
                    .help("Keep this face or photo in Ignored. You can return it to review at any time.")
            }
        }
    }

    private func filePhoto(with person: Int?) {
        if action == .add {
            model.addMissingPerson(photoID: face.photoID, to: person)
        } else {
            model.assignPerson(faceID: face.id, to: person)
        }
        action = .quality
    }

    private func faceImage(_ item: PhotoItem, index: Int, whole: Bool = false, title: String) -> some View {
        let hasFace = BurstComparisonSheet.face(at: index, in: item.analysis?.faces ?? []) != nil
        return ZoomablePhotoView(item: item, recipe: .identity, zoom: hasFace && !whole ? .face : .fit,
                                 keyFace: hasFace ? index : nil, inspectingBurst: true)
            .frame(height: 215)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel(hasFace && !whole ? title : "Whole photo, " + item.fileName)
    }
}
