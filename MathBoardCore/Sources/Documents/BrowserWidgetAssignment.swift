//
//  BrowserWidgetAssignment.swift
//  MathBoardCore — Documents module
//
//  Data models for browser-based widget assignments.
//  Students visit a URL in a regular browser, complete a quiz, and submit
//  their score to Firestore. MathBoard picks it up, matches the alternate ID
//  to the local roster, and stores the result locally.
//

import Foundation

// MARK: - Assignment

/// Configuration the teacher creates in MathBoard and publishes to Firestore.
/// The browser widget page reads it to validate test codes and alternate IDs.
struct BrowserWidgetAssignment: Identifiable, Codable, Sendable, Hashable {
    var id: UUID
    /// Short code the teacher announces to the class (e.g. "MATH3").
    /// Also used as the Firestore document ID, uppercased.
    var assignmentCode: String
    var widgetURL: URL
    var widgetName: String
    var classroomID: UUID
    var classroomName: String
    var isOpen: Bool
    var createdAt: Date
    /// Received submissions, resolved to roster names after MathBoard picks them up.
    var submissions: [BrowserWidgetSubmission]

    init(
        id: UUID = UUID(),
        assignmentCode: String,
        widgetURL: URL,
        widgetName: String,
        classroomID: UUID,
        classroomName: String,
        isOpen: Bool = true,
        createdAt: Date = Date(),
        submissions: [BrowserWidgetSubmission] = []
    ) {
        self.id = id
        self.assignmentCode = assignmentCode
        self.widgetURL = widgetURL
        self.widgetName = widgetName
        self.classroomID = classroomID
        self.classroomName = classroomName
        self.isOpen = isOpen
        self.createdAt = createdAt
        self.submissions = submissions
    }
}

// MARK: - Submission

/// One student's score packet received from the browser.
/// `alternateIDHash` is a SHA-256 of the normalized alternate ID.
/// MathBoard resolves that hash to `resolvedFirstName`/`resolvedLastName`
/// using the local roster — no names travel through Firestore.
struct BrowserWidgetSubmission: Identifiable, Codable, Sendable, Hashable {
    var id: UUID
    var assignmentCode: String
    var alternateIDHash: String
    /// What the student typed as their name in the browser — displayed large
    /// on the confirmation screen for the teacher to verify visually.
    var selfReportedName: String
    var score: Int
    var possible: Int
    var submittedAt: Date
    /// Any extra stats the widget sends (e.g. {"missed": "2", "hints": "1"}).
    var metadata: [String: String]
    // Resolved locally — not stored in Firestore:
    var resolvedFirstName: String?
    var resolvedLastName: String?

    init(
        id: UUID = UUID(),
        assignmentCode: String,
        alternateIDHash: String,
        selfReportedName: String,
        score: Int,
        possible: Int,
        submittedAt: Date = Date(),
        metadata: [String: String] = [:],
        resolvedFirstName: String? = nil,
        resolvedLastName: String? = nil
    ) {
        self.id = id
        self.assignmentCode = assignmentCode
        self.alternateIDHash = alternateIDHash
        self.selfReportedName = selfReportedName
        self.score = score
        self.possible = possible
        self.submittedAt = submittedAt
        self.metadata = metadata
        self.resolvedFirstName = resolvedFirstName
        self.resolvedLastName = resolvedLastName
    }

    /// Best available name: roster name preferred, self-reported as fallback.
    var displayName: String {
        let resolved = [resolvedFirstName, resolvedLastName]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return resolved.isEmpty ? (selfReportedName.isEmpty ? "Unknown" : selfReportedName) : resolved
    }

    var percentScore: Double? {
        guard possible > 0 else { return nil }
        return Double(score) / Double(possible) * 100.0
    }

    /// True when the submitted hash matched a roster entry.
    var isRosterVerified: Bool { resolvedFirstName != nil }
}

// MARK: - Live Score Info

/// Score data for a single browser widget submission — used by the Live Progress drawer
/// to show a score alongside the green "Submitted" dot without requiring a full roster lookup.
struct BrowserWidgetScoreInfo: Sendable {
    let score: Int
    let possible: Int

    var percentScore: Double {
        guard possible > 0 else { return 0 }
        return Double(score) / Double(possible) * 100.0
    }
}

// MARK: - Errors

enum BrowserWidgetAssignmentError: LocalizedError {
    case teacherNotSignedIn
    case invalidCode
    case assignmentNotFound

    var errorDescription: String? {
        switch self {
        case .teacherNotSignedIn: return "Sign into MathBoard before creating an assignment."
        case .invalidCode:        return "Assignment code cannot be empty."
        case .assignmentNotFound: return "No assignment found for that code."
        }
    }
}
