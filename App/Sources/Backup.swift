import DashKit
import SwiftUI

/// Copies saved clips to the Synology NAS when it's in reach.
@MainActor final class Backup: ObservableObject {
    @Published private(set) var now: String?
    @Published private(set) var problem: String?
    @AppStorage("backupClear") var clear = false
    @AppStorage("backupOn") var on = false
    private let saver: Saver
    private var task: Task<Void, Never>?
    init(saver: Saver) { self.saver = saver }

    var details: NAS.Details {
        get { (try? JSONDecoder().decode(NAS.Details.self, from: Data(Vault.read("nas").utf8))) ?? NAS.Details() }
        set { Vault.write((try? JSONEncoder().encode(newValue)).map { String(decoding: $0, as: UTF8.self) } ?? "", "nas"); objectWillChange.send() }
    }
    var waiting: [SaveJob] { saver.jobs.filter { $0.url != nil && $0.backedUp == nil && $0.cleared != true } }

    func signIn(_ d: NAS.Details, code: String) async throws {
        var d = d
        // A different address starts afresh rather than trusting the old one's certificate.
        if d.address != details.address { d.pin = ""; d.device = "" }
        details = try await NAS(d).signIn(code: code); on = true; problem = nil; run()
    }
    func run(byHand: Bool = false) {
        guard task == nil, on || byHand, details.ready, !waiting.isEmpty else { return }
        let nas = NAS(details)
        task = Task {
            defer { task = nil; now = nil }
            for j in waiting.reversed() {
                guard let u = j.url, FileManager.default.fileExists(atPath: u.path) else { continue }
                now = j.title
                let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM"
                do { try await nas.upload(u, to: f.string(from: j.recorded), scratch: FileManager.default.temporaryDirectory); saver.backedUp(j.id, clear: clear); problem = nil }
                // Out of reach just means you're not at home, so that's only worth saying when you asked.
                catch LinkError.unreachable { problem = byHand ? LinkError.unreachable.localizedDescription : nil; return }
                catch { if !(error is CancellationError) { problem = error.localizedDescription }; return }
            }
        }
    }
}

struct BackupSettings: View {
    @EnvironmentObject private var backup: Backup
    @State private var d = NAS.Details()
    @State private var code = ""
    @State private var askCode = false
    @State private var note: String?
    @State private var busy = false
    @State private var done = false
    var body: some View {
        List {
            Section {
                TextField("Address, such as 192.168.1.20", text: $d.address).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("User name", text: $d.user).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $d.password)
                TextField("Folder", text: $d.folder).textInputAutocapitalization(.never).autocorrectionDisabled()
                if askCode { TextField("6-digit code", text: $code).keyboardType(.numberPad) }
                Button { go() } label: { HStack { Text(done ? "Connected" : "Connect"); Spacer(); if busy { ProgressView() } else if done { Image(systemName: "checkmark") } } }.disabled(busy || !d.ready)
                if let n = note { Text(n).font(.footnote).foregroundStyle(Color.coral) }
            } header: { Text("Your Synology NAS") } footer: { Text("The folder starts with a shared folder, such as /home/Dashcam. Your sign-in stays in this iPhone's Keychain. Connect at home the first time, so the app can remember your NAS.") }
            Section {
                Toggle("Back up new clips automatically", isOn: backup.$on)
                Toggle("Clear from iPhone once backed up", isOn: backup.$clear)
                Button("Back up now") { backup.run(byHand: true) }.disabled(!backup.details.ready || backup.now != nil || backup.waiting.isEmpty)
                if let n = backup.now { HStack { ProgressView(); Text("Sending \(n)") } } else { Text(backup.waiting.isEmpty ? "Everything is backed up." : "\(backup.waiting.count) to back up").foregroundStyle(Color.soft) }
                if let p = backup.problem { Text(p).font(.footnote).foregroundStyle(Color.coral) }
            } footer: { Text("Each copy's size is checked on the NAS before anything is cleared, and locked clips always stay.") }
        }.scrollContentBackground(.hidden).background(Color.night).navigationTitle("NAS backup").navigationBarTitleDisplayMode(.inline)
        .onAppear { d = backup.details }
    }
    private func go() {
        busy = true; note = nil; done = false
        Task {
            defer { busy = false }
            do { try await backup.signIn(d, code: code); done = true; askCode = false; code = "" }
            catch LinkError.code { askCode = true; note = LinkError.code.localizedDescription }
            catch { note = error.localizedDescription }
        }
    }
}
