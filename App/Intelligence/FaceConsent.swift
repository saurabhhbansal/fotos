import SwiftUI
import Photos

/// May this app look for faces and put them into groups of people, and may a copy of that go to the owner's Drime? Two questions on
/// one page. No face is looked for before a yes; everything else in Search works without it.
/// Who used People before the question existed is asked once: until then the groups stay as they are, and nothing new is looked at.
@MainActor @Observable
final class FaceConsent {
    static let shared = FaceConsent()
    nonisolated private static let key = "people.allowed", copyKey = "people.inDrime", eraseKey = "people.eraseInDrime"

    /// nil: not answered yet
    private(set) var allowed = UserDefaults.standard.object(forKey: FaceConsent.key) as? Bool
    private(set) var inDrime = UserDefaults.standard.object(forKey: FaceConsent.copyKey) as? Bool ?? false
    /// What is in Drime about people is still to be deleted there (no connection, or Drime did not answer)
    private(set) var erasing = UserDefaults.standard.bool(forKey: FaceConsent.eraseKey)
    private(set) var working = false
    private(set) var problem: String?
    @ObservationIgnored private var finishing = false
    @ObservationIgnored private var tried = Date.distantPast

    private init() {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["HR_ASK_PEOPLE"] == "new" {      // nobody was asked yet
            for k in [Self.key, Self.copyKey, Self.eraseKey] { UserDefaults.standard.removeObject(forKey: k) }
            allowed = nil; inDrime = false; erasing = false
        }
        #endif
    }

    /// Faces may be looked for.
    nonisolated static var given: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? false }
    /// People are also kept in Drime. Apple's groups (iOS 27) always stay on this iPhone.
    nonisolated static var keepsCopy: Bool { given && !FaceStore.usesApple && UserDefaults.standard.object(forKey: copyKey) as? Bool ?? false }

    /// The page is shown by itself once: there are photos to look at, and somebody can be recognised.
    var due: Bool {
        #if DEBUG && targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["HR_ASK_PEOPLE"] != nil else { return false }     // not in the way of the other tests
        #endif
        let photos = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return allowed == nil && VisionIndexer.shared.enabled && (photos == .authorized || photos == .limited || DrimeAPI.shared.isConnected)
    }

    func answer(_ yes: Bool, inDrime copy: Bool) {
        allowed = yes; UserDefaults.standard.set(yes, forKey: Self.key)
        Log.note("people: \(yes ? "allowed" : "not allowed")\(yes && copy ? ", with a copy in Drime" : "")")
        guard yes else {
            inDrime = copy; UserDefaults.standard.set(copy, forKey: Self.copyKey)
            VisionIndexer.shared.restart(); return
        }
        keepCopy(copy)
        VisionIndexer.shared.restart()
    }

    /// The copy in Drime: read again right away (another device may have left people there), then written with this iPhone's
    func keepCopy(_ on: Bool) {
        inDrime = on; UserDefaults.standard.set(on, forKey: Self.copyKey)
        guard on, !FaceStore.usesApple else { return }
        VisionSync.readAgain()
        VisionSync.exportSoon()
    }

    /// Everything about people on this iPhone, and in Drime: faces, groups, names, corrections. Only asked for by hand.
    func erase() async {
        guard !working else { return }
        working = true; problem = nil
        defer { working = false }
        await VisionIndexer.shared.rest()
        let people = FaceStore.shared.allPeople().map(\.id)
        do { if FaceStore.usesApple { try await ApplePeople.startOver() } } catch { problem = error.localizedDescription }
        FaceStore.shared.erase()
        if FaceStore.usesApple { FaceStore.eraseOlder() }
        VisionStore.shared.forgetFaces()
        PeopleGroups.shared.forgetAll()
        ContactNaming.shared.forgetFaces()
        ContactLinks.forgetAll()
        for p in people { PersonThumbs.forget(p); ImageCache.shared.bumpPerson(p) }
        AgentCenter.peopleErased()
        VisionIndexer.shared.peopleErased()
        NotificationCenter.default.post(name: .peopleChanged, object: nil)
        Log.note("people: everything deleted on this iPhone")
        await eraseCopy()
        VisionIndexer.shared.restart()
    }

    /// Only the copy in Drime
    func eraseCopy() async {
        erasing = true; UserDefaults.standard.set(true, forKey: Self.eraseKey)
        tried = .distantPast
        await finishErasing()
    }

    /// Tried again when the app is opened, until Drime has done it
    func finishErasing() async {
        guard erasing, !finishing, Date().timeIntervalSince(tried) > 60, DrimeAPI.shared.isConnected else { return }
        finishing = true; tried = Date()
        defer { finishing = false }
        do {
            try await VisionSync.erasePeople()
            erasing = false; UserDefaults.standard.removeObject(forKey: Self.eraseKey)
            Log.note("people: deleted in Drime")
        } catch { Log.note("people: not deleted in Drime yet: \(error.localizedDescription)") }
    }
}

/// The question itself
struct FaceConsentPage: View {
    @Environment(\.dismiss) private var dismiss
    /// Not ticked for somebody new. Who has people in the copy already sees it as it was.
    @State private var copy = FaceConsent.shared.inDrime || FaceConsent.shared.allowed == nil && FaceStore.shared.faceCount > 0 && DrimeAPI.shared.isConnected

    var body: some View {
        ConsentPage(icon: "person.2.crop.square.stack", title: "Group People in Your Photos?", points: points, yes: "Group People", no: "Not Now", id: "people.ask") { yes in
            FaceConsent.shared.answer(yes, inDrime: yes && copy)
            dismiss()
        } extra: {
            if !FaceStore.usesApple {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Keep People in Drime", isOn: $copy).accessibilityIdentifier("people.ask.copy")
                    Text("Saves the faces’ places and numbers, the groups, and the names and birthdays you give in a file in your own Drime. Your other devices and a new installation then know everyone at once. Drime could technically read it.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding(16).background(Color.card, in: .rect(cornerRadius: 20))
            }
            Text("You can change this and delete everything about people at any time under Search & People.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var points: [InfoTopic.Point] {
        var p = [InfoTopic.Point("person.crop.rectangle.stack", "Fotos looks for faces in your photos and puts photos of the same person together."),
                 .init("iphone", "This happens on this iPhone. No photo is sent anywhere for it."),
                 FaceStore.usesApple ? .init("lock", "iOS compares the faces. The groups and the names you give stay on this iPhone.")
                     : .init("number", "For each face the app keeps where it is and numbers that describe it, to recognise the same person again."),
                 .init("text.magnifyingglass", "Without it you still find things, places and text.")]
        if FaceConsent.shared.allowed == nil, FaceStore.shared.faceCount > 0 {
            p.append(.init("person.2", "The people you have already stay until you delete them. New photos are only added if you agree."))
        }
        return p
    }
}

/// In place of people that nobody has allowed to look for
struct PeopleOffer: View {
    @State private var consent = FaceConsent.shared
    @State private var asking = false

    var body: some View {
        Group {
            if consent.allowed != true, VisionIndexer.shared.enabled {
                EmptyCard(icon: "person.crop.circle", title: String(localized: "Group Photos by Person"), action: ("Turn On…", { asking = true }))
                    .accessibilityIdentifier("people.offer")
            } else {
                EmptyCard(icon: "person.crop.circle", title: String(localized: "Noch keine Personen"))
            }
        }
        .sheet(isPresented: $asking) { FaceConsentPage() }
    }
}

/// Under Search & People: the two switches, and what happens with the people found so far when one is turned off
struct PeopleSwitches: View {
    @State private var consent = FaceConsent.shared
    @State private var indexer = VisionIndexer.shared
    @State private var asking = false
    @State private var turningOff = false
    @State private var copyOff = false
    @State private var deleting = false
    @State private var deletingCopy = false

    var body: some View {
        InfoToggle(title: "Group People", topic: .people, id: "people.allowed",
                   locked: consent.working, isOn: Binding(get: { consent.allowed == true }, set: { if $0 { asking = true } else { turningOff = true } }))
            .sheet(isPresented: $asking) { FaceConsentPage() }
            .confirmationDialog("Stop looking for people?", isPresented: $turningOff, titleVisibility: .visible) {
                Button("Turn Off and Delete People", role: .destructive) { consent.answer(false, inDrime: false); Task { await consent.erase() } }
                Button("Turn Off, Keep People") { consent.answer(false, inDrime: false) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Deleting removes faces, groups, names and corrections on this iPhone and in your Drime, for good. Kept people stay as they are and get no new photos. Your photos are not touched.")
            }
        if consent.allowed == true, !FaceStore.usesApple {
            Toggle("Keep People in Drime", isOn: Binding(get: { consent.inDrime }, set: { if $0 { consent.keepCopy(true); indexer.restart() } else { copyOff = true } }))
                .accessibilityIdentifier("people.inDrime").disabled(consent.working)
                .confirmationDialog("Stop saving people in Drime?", isPresented: $copyOff, titleVisibility: .visible) {
                    Button("Delete the Copy in Drime", role: .destructive) { consent.keepCopy(false); Task { await consent.eraseCopy() } }
                    Button("Keep It as It Is") { consent.keepCopy(false) }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("People on this iPhone stay. Without the copy, a new installation has to find everyone again and doesn’t know their names.") }
        }
        if consent.allowed == true, !consent.inDrime, !consent.erasing, VisionSync.hasPeopleCopy {
            Button("Delete Earlier Copy in Drime…", role: .destructive) { deletingCopy = true }.accessibilityIdentifier("people.deleteCopy")
                .confirmationDialog("Delete the copy of people in Drime?", isPresented: $deletingCopy, titleVisibility: .visible) {
                    Button("Delete the Copy in Drime", role: .destructive) { Task { await consent.eraseCopy() } }
                } message: { Text("People on this iPhone stay. Devices that use the copy have to find everyone again.") }
        }
        if consent.allowed != true, FaceStore.shared.faceCount > 0 {
            Button("Delete People…", role: .destructive) { deleting = true }.disabled(consent.working).accessibilityIdentifier("people.delete")
                .confirmationDialog("Delete everything about people?", isPresented: $deleting, titleVisibility: .visible) {
                    Button("Delete People", role: .destructive) { Task { await consent.erase() } }
                } message: { Text("Faces, groups, names and corrections are removed on this iPhone and in your Drime, for good. Your photos are not touched.") }
        }
        if consent.working { HStack { Text("Deleting…").foregroundStyle(.secondary); Spacer(); ProgressView() } }
        else if consent.erasing { Text("What is saved about people in Drime is deleted as soon as Drime can be reached.").font(.footnote).foregroundStyle(.secondary) }
        if let p = consent.problem { Text(verbatim: p).font(.footnote).foregroundStyle(.secondary) }
    }
}
