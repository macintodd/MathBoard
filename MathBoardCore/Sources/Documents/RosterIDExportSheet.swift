//
//  RosterIDExportSheet.swift
//  MathBoardCore — Documents module
//
//  Sheet that lets a teacher choose List or ID Tags format, pick which classes to include,
//  then generate and share the PDF.
//

import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
import UIKit
#endif

// MARK: - Export sheet

struct RosterIDExportSheet: View {
    @Environment(ClassroomRosterStore.self) private var rosterStore
    @Environment(\.dismiss) private var dismiss

    /// Pre-selects this classroom when the sheet opens.
    let currentClassroomID: UUID?

    @State private var selectedFormat: RosterIDExportFormat = .list
    @State private var selectedClassIDs: Set<UUID> = []
    @State private var isGenerating = false
    @State private var generatedURL: URL?
    @State private var errorMessage: String?
    @State private var isSharePresented = false

    // MARK: - Body

    var body: some View {
        NavigationStack {
            Form {
                formatSection
                classesSection
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Export Student IDs")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    exportButton
                }
            }
        }
        .onAppear {
            if let id = currentClassroomID {
                selectedClassIDs = [id]
            }
        }
        .onChange(of: selectedFormat) { _, _ in clearGeneratedPDF() }
        .onChange(of: selectedClassIDs) { _, _ in clearGeneratedPDF() }
        #if os(iOS)
        .sheet(isPresented: $isSharePresented) {
            if let url = generatedURL {
                ActivityViewController(activityItems: [url])
                    .ignoresSafeArea()
            }
        }
        #endif
    }

    // MARK: - Sections

    private var formatSection: some View {
        Section {
            Picker("Format", selection: $selectedFormat) {
                Text("List").tag(RosterIDExportFormat.list)
                Text("ID Tags").tag(RosterIDExportFormat.idTags)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(selectedFormat == .list
                 ? "A single-spaced list with the class name at the top and each student's name next to their Alternate ID."
                 : "A 2 × 10 grid of cut-out tickets. Print and cut along the dashed lines to hand one ticket to each student.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("Export Format")
        }
    }

    private var classesSection: some View {
        Section {
            if rosterStore.classrooms.isEmpty {
                Text("No classes found.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(rosterStore.classrooms) { classroom in
                    Toggle(isOn: toggleBinding(for: classroom.id)) {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(classroom.color.swiftUIColor)
                                .frame(width: 10, height: 10)
                            Text(classroom.name)
                            Spacer()
                            let withIDs = studentsWithIDs(in: classroom)
                            Text("\(withIDs) with ID\(withIDs == 1 ? "" : "s")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(studentsWithIDs(in: classroom) == 0 && selectedFormat == .idTags)
                }
            }
        } header: {
            Text("Include Classes")
        } footer: {
            if selectedFormat == .idTags && !selectedClassIDs.isEmpty {
                let total = totalIDCount
                if total == 0 {
                    Text("None of the selected classes have Alternate IDs yet. Use Generate IDs first.")
                        .foregroundStyle(.orange)
                } else {
                    Text("\(total) tag\(total == 1 ? "" : "s") across \(selectedClassroomsWithIDs.count) class\(selectedClassroomsWithIDs.count == 1 ? "" : "es").")
                }
            }
        }
    }

    @ViewBuilder
    private var exportButton: some View {
        if isGenerating {
            ProgressView()
        } else {
            Button {
                generateAndShare()
            } label: {
                Label("Export PDF", systemImage: "square.and.arrow.up")
            }
            .disabled(!canExport)
        }
    }

    // MARK: - Computed helpers

    private func studentsWithIDs(in classroom: Classroom) -> Int {
        classroom.students.filter { !$0.alternateStudentID.isEmpty }.count
    }

    private var selectedClassrooms: [Classroom] {
        rosterStore.classrooms.filter { selectedClassIDs.contains($0.id) }
    }

    private var selectedClassroomsWithIDs: [Classroom] {
        selectedClassrooms.filter { studentsWithIDs(in: $0) > 0 }
    }

    private var totalIDCount: Int {
        selectedClassrooms.reduce(0) { $0 + studentsWithIDs(in: $1) }
    }

    private var canExport: Bool {
        guard !selectedClassIDs.isEmpty else { return false }
        switch selectedFormat {
        case .list:
            // List can include students without IDs (shows em dash)
            return selectedClassrooms.contains { !$0.students.isEmpty }
        case .idTags:
            return totalIDCount > 0
        }
    }

    // MARK: - Actions

    private func toggleBinding(for classroomID: UUID) -> Binding<Bool> {
        Binding(
            get: { selectedClassIDs.contains(classroomID) },
            set: { isOn in
                if isOn { selectedClassIDs.insert(classroomID) }
                else    { selectedClassIDs.remove(classroomID) }
            }
        )
    }

    private func clearGeneratedPDF() {
        generatedURL = nil
        errorMessage = nil
    }

    private func generateAndShare() {
        #if canImport(UIKit)
        isGenerating = true
        errorMessage = nil

        let classrooms = selectedClassrooms
        let format = selectedFormat

        Task {
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    try RosterIDPDFExporter.saveToTemporaryFile(for: classrooms, format: format)
                }.value
                generatedURL = url
                isGenerating = false
                isSharePresented = true
            } catch {
                errorMessage = error.localizedDescription
                isGenerating = false
            }
        }
        #endif
    }
}

// MARK: - UIActivityViewController wrapper (iOS only)

#if os(iOS)
private struct ActivityViewController: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif
