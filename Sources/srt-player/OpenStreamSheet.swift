//
//  OpenStreamSheet.swift
//  srt-player
//
//  Listen, call or meet: the address, its options, how to render it, and
//  the addresses opened before.
//

import SwiftUI
import SwiftSrt
import SwiftSrtMedia

struct OpenStreamSheet: View {

    @Bindable var model: PlayerModel

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Meet the peer by", selection: $model.openForm.mode) {
                        Text("Listen").tag(SrtURL.Mode.listener)
                        Text("Call").tag(SrtURL.Mode.caller)
                        Text("Rendezvous").tag(SrtURL.Mode.rendezvous)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if model.openForm.mode != .listener {
                        TextField("Host", text: $model.openForm.host, prompt: Text("name, IPv4 or [IPv6]"))
                    }
                    TextField(model.openForm.mode == .listener ? "Listen on port" : "Port", value: $model.openForm.port, format: .number.grouping(.never))
                    if model.openForm.mode == .rendezvous {
                        TextField("From local port", value: $model.openForm.localPort, format: .number.grouping(.never))
                    }
                    TextField("Stream ID", text: $model.openForm.streamId, prompt: Text("optional"))
                    LabeledContent("Passphrase") {
                        HStack {
                            SecureField("Passphrase", text: $model.openForm.passphrase, prompt: Text("none"))
                                .labelsHidden()
                            Picker("Key", selection: $model.openForm.keyLength) {
                                Text("Follow peer").tag(SrtKeyLength?.none)
                                ForEach(SrtKeyLength.allCases, id: \.self) { length in
                                    Text("AES-\(length.rawValue * 8)").tag(SrtKeyLength?.some(length))
                                }
                            }
                            .labelsHidden()
                            .frame(width: 130)
                        }
                    }
                    if let problem = model.openForm.passphraseProblem {
                        Text("A passphrase is \(problem).")
                            .font(.caption)
                            .foregroundStyle(Theme.live)
                    }
                    TextField("Latency, ms", value: $model.openForm.latencyMs, format: .number.grouping(.never))
                } footer: {
                    Text("Latency is how long packets are held for loss recovery; the larger of the two ends wins.")
                }

                Section("Picture") {
                    TextField("Presentation delay, ms", value: $model.openForm.delayMs, format: .number.grouping(.never))
                    Picker("After loss", selection: $model.openForm.lossRecovery) {
                        Text("Wait for the next keyframe").tag(LossRecovery.waitForKeyframe)
                        Text("Keep decoding, show damage").tag(LossRecovery.decodeThrough)
                    }
                    TextField("Rewind buffer, s", value: $model.openForm.rewindSeconds, format: .number.grouping(.never))
                }

                if !model.recents.isEmpty {
                    Section("Recent") {
                        ForEach(model.recents, id: \.self) { recent in
                            Button(recent) { model.useRecent(recent) }
                                .buttonStyle(.plain)
                                .font(.callout.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                if let url = model.openForm.url {
                    Text(url.redacted)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Open", action: model.submitOpenForm)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.openForm.url == nil || model.openForm.passphraseProblem != nil)
            }
            .padding()
        }
        .frame(width: 520, height: 620)
        .navigationTitle("Open Stream")
    }

    private func cancel() {
        dismiss()
    }
}
