//
//  BrowserWidgetAssignmentService.swift
//  MathBoardCore — Documents module
//
//  Manages the Firestore lifetime of browser-based widget assignments:
//    1. Teacher calls publishAssignment → Firestore document created with
//       the SHA-256 hashes of every student's alternate ID.
//    2. The browser widget page reads that document to validate the test code
//       and alternate ID, then writes a submission sub-document.
//    3. MathBoard calls startListening → snapshot listener receives every new
//       submission, resolves the hash against the local roster, and surfaces
//       the result to the caller.
//    4. Teacher calls closeAssignment → isOpen = false; further browser
//       submissions are rejected by Firestore security rules.
//

import CryptoKit
import FirebaseFirestore
import Foundation

@MainActor
final class BrowserWidgetAssignmentService {
    private let firestore: Firestore
    private(set) var teacherUserID: String?
    private var listeners: [String: ListenerRegistration] = [:]

    private static let collection = "browserAssignments"

    init(teacherUserID: String? = nil, firestore: Firestore = Firestore.firestore()) {
        self.teacherUserID = teacherUserID
        self.firestore = firestore
    }

    // MARK: - Publishing

    /// Creates (or replaces) the Firestore assignment document for `code`.
    /// Hashes every student's alternate ID across all supplied classrooms —
    /// no plaintext names or IDs leave the teacher's device.
    /// Pass all classrooms currently assigned to this widget so the combined
    /// hash list stays correct when multiple periods share the same widget URL.
    func publishAssignment(
        code: String,
        widgetURL: URL,
        widgetName: String,
        classrooms: [Classroom]
    ) async throws {
        guard let teacherUserID, !teacherUserID.isEmpty else {
            throw BrowserWidgetAssignmentError.teacherNotSignedIn
        }
        let normalizedCode = Self.normalizedCode(code)
        guard !normalizedCode.isEmpty else {
            throw BrowserWidgetAssignmentError.invalidCode
        }

        let hashes: [String] = classrooms.flatMap(\.students).compactMap { student in
            let raw = student.alternateStudentID
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return raw.isEmpty ? nil : Self.identifierHash(for: raw)
        }

        // Main document — no hash list (kept private so browsers cannot read it)
        let document: [String: Any] = [
            "teacherFirebaseUID": teacherUserID,
            "widgetURL": widgetURL.absoluteString,
            "widgetName": widgetName,
            "isOpen": true,
            "createdAt": FieldValue.serverTimestamp()
        ]

        // Hash list lives in private/roster — readable only by the teacher via
        // security rule get() calls; anonymous browsers never see it directly.
        let rosterDocument: [String: Any] = [
            "allowedAlternateIDHashes": hashes
        ]

        let ref = assignmentDocument(for: normalizedCode)
        try await ref.setData(document)
        try await ref.collection("private").document("roster").setData(rosterDocument)
    }

    /// Starts a Firestore snapshot listener on the sessions sub-collection for `code`.
    /// Calls `onActiveHashesChanged` with the set of Macintodd ID hashes that have
    /// a non-complete session that was active within the last 15 minutes.
    /// Teacher must be signed in. Uses listener key "sessions:{normalizedCode}".
    func startSessionListener(
        forCode code: String,
        onActiveHashesChanged: @escaping @MainActor (Set<String>) -> Void
    ) {
        let normalizedCode = Self.normalizedCode(code)
        let key = "sessions:\(normalizedCode)"
        listeners[key]?.remove()

        let ref = assignmentDocument(for: normalizedCode).collection("sessions")
        let listener = ref.addSnapshotListener { snapshot, _ in
            guard let snapshot else { return }
            let staleThreshold = Date().addingTimeInterval(-15 * 60)
            var active = Set<String>()
            for document in snapshot.documents {
                let data = document.data()
                guard let isComplete = data["isComplete"] as? Bool, !isComplete else { continue }
                guard let lastActive = (data["lastActiveAt"] as? Timestamp)?.dateValue(),
                      lastActive > staleThreshold else { continue }
                active.insert(document.documentID)
            }
            Task { @MainActor in
                onActiveHashesChanged(active)
            }
        }
        listeners[key] = listener
    }

    func stopSessionListener(forCode code: String) {
        let key = "sessions:\(Self.normalizedCode(code))"
        listeners[key]?.remove()
        listeners.removeValue(forKey: key)
    }

    func stopAllSessionListeners() {
        for key in listeners.keys where key.hasPrefix("sessions:") {
            listeners[key]?.remove()
            listeners.removeValue(forKey: key)
        }
    }

    // MARK: - Submission Hash Listener (live-view green dot)

    /// Starts a Firestore snapshot listener on the submissions sub-collection for `code`.
    /// Calls `onChanged` with a dict mapping each student's alternateIDHash to their
    /// score data. Used by the Live Progress drawer to show a green dot and score text.
    /// Uses listener key "submissionHashes:{normalizedCode}".
    func startSubmissionHashListener(
        forCode code: String,
        onChanged: @escaping @MainActor ([String: BrowserWidgetScoreInfo]) -> Void
    ) {
        let normalizedCode = Self.normalizedCode(code)
        let key = "submissionHashes:\(normalizedCode)"
        listeners[key]?.remove()

        let ref = assignmentDocument(for: normalizedCode).collection("submissions")
        let listener = ref.addSnapshotListener { snapshot, _ in
            guard let snapshot else { return }
            var scores: [String: BrowserWidgetScoreInfo] = [:]
            for document in snapshot.documents {
                let data = document.data()
                guard let hash = data["alternateIDHash"] as? String,
                      let score = data["score"] as? Int,
                      let possible = data["possible"] as? Int else { continue }
                scores[hash] = BrowserWidgetScoreInfo(score: score, possible: possible)
            }
            Task { @MainActor in
                onChanged(scores)
            }
        }
        listeners[key] = listener
    }

    func stopSubmissionHashListener(forCode code: String) {
        let key = "submissionHashes:\(Self.normalizedCode(code))"
        listeners[key]?.remove()
        listeners.removeValue(forKey: key)
    }

    func stopAllSubmissionHashListeners() {
        for key in listeners.keys where key.hasPrefix("submissionHashes:") {
            listeners[key]?.remove()
            listeners.removeValue(forKey: key)
        }
    }

    // MARK: - One-shot submission fetch (Assignments & Reports refresh)

    /// One-shot fetch of all submissions for `code`. Returns raw submissions with
    /// no roster resolution — caller supplies the classroom to look up studentID.
    func fetchSubmissions(forCode code: String) async throws -> [BrowserWidgetSubmission] {
        let normalizedCode = Self.normalizedCode(code)
        let snapshot = try await assignmentDocument(for: normalizedCode)
            .collection("submissions")
            .getDocuments()
        return snapshot.documents
            .compactMap { parseSubmission(from: $0.data(), code: normalizedCode) }
            .sorted { $0.submittedAt < $1.submittedAt }
    }

    /// Sets `isOpen = false`. The Firestore security rules then reject any
    /// further submissions from the browser.
    func closeAssignment(code: String) async throws {
        let normalizedCode = Self.normalizedCode(code)
        try await assignmentDocument(for: normalizedCode).updateData(["isOpen": false])
    }

    // MARK: - Listening

    /// Starts a Firestore snapshot listener on the submissions sub-collection.
    /// Every time a new submission arrives it is resolved against `classroom`
    /// and the full sorted list is delivered to `onReceived`.
    func startListening(
        forCode code: String,
        classroom: Classroom,
        onReceived: @escaping @MainActor ([BrowserWidgetSubmission]) -> Void
    ) {
        let normalizedCode = Self.normalizedCode(code)
        stopListening(forCode: code)

        let ref = assignmentDocument(for: normalizedCode)
            .collection("submissions")

        let listener = ref.addSnapshotListener { [weak self] snapshot, error in
            guard let self, let snapshot else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let submissions = snapshot.documents
                    .compactMap { self.submission(from: $0.data(), code: normalizedCode, classroom: classroom) }
                    .sorted { $0.submittedAt < $1.submittedAt }
                onReceived(submissions)
            }
        }
        listeners[normalizedCode] = listener
    }

    func stopListening(forCode code: String) {
        let normalizedCode = Self.normalizedCode(code)
        listeners[normalizedCode]?.remove()
        listeners.removeValue(forKey: normalizedCode)
    }

    func stopAllListeners() {
        listeners.values.forEach { $0.remove() }
        listeners.removeAll()
    }

    // MARK: - Helpers

    private func assignmentDocument(for normalizedCode: String) -> DocumentReference {
        firestore.collection(Self.collection).document(normalizedCode)
    }

    // MARK: - Submission parsing

    /// Core submission parser — no roster lookup.
    private func parseSubmission(from data: [String: Any], code: String) -> BrowserWidgetSubmission? {
        guard let hash = data["alternateIDHash"] as? String,
              let score = data["score"] as? Int,
              let possible = data["possible"] as? Int else { return nil }
        let selfReported = data["selfReportedName"] as? String ?? ""
        let submittedAt: Date = (data["submittedAt"] as? Timestamp)?.dateValue() ?? Date()
        let rawMetadata = data["metadata"] as? [String: Any] ?? [:]
        let metadata = rawMetadata.compactMapValues { $0 as? String }
        let idStr = data["id"] as? String ?? UUID().uuidString
        let id = UUID(uuidString: idStr) ?? UUID()
        return BrowserWidgetSubmission(
            id: id,
            assignmentCode: code,
            alternateIDHash: hash,
            selfReportedName: selfReported,
            score: score,
            possible: possible,
            submittedAt: submittedAt,
            metadata: metadata
        )
    }

    private func submission(
        from data: [String: Any],
        code: String,
        classroom: Classroom
    ) -> BrowserWidgetSubmission? {
        guard var sub = parseSubmission(from: data, code: code) else { return nil }
        // Match hash → roster student (name stays local, never in Firestore)
        let student = classroom.students.first { student in
            let normalized = student.alternateStudentID
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return Self.identifierHash(for: normalized) == sub.alternateIDHash
        }
        sub.resolvedFirstName = student?.firstName
        sub.resolvedLastName = student?.lastName
        return sub
    }

    // MARK: - Static helpers

    static func normalizedCode(_ code: String) -> String {
        code.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// SHA-256 of the normalized (lowercased, trimmed) alternate ID.
    /// Must match the Web Crypto SubtleCrypto SHA-256 used in the browser widget.
    static func identifierHash(for normalizedIdentifier: String) -> String {
        let digest = SHA256.hash(data: Data(normalizedIdentifier.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
