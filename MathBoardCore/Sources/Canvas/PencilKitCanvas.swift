//
//  PencilKitCanvas.swift
//  MathBoardCore — Canvas module (iPad)
//
//  PencilKit drawing surface wrapped for SwiftUI. The container owns the
//  in-memory `PKDrawing`, hands a binding to a `UIViewRepresentable`
//  wrapper around `PKCanvasView`, loads from disk on first appear, and
//  writes back to disk on every stroke change (400ms debounced).
//
//  External-display publishing lives in the Coordinator. Committed strokes
//  publish through `PKDrawing.image(from:scale:)`; live in-progress strokes
//  publish as lightweight vector points from a non-canceling Apple Pencil
//  gesture recognizer. The live path deliberately avoids snapshotting
//  `PKCanvasView`, because PencilKit's live rendering can flicker when
//  captured mid-composite.
//
//  `updateUIView` also kicks a committed-frame publish on external drawing changes as a
//  belt-and-suspenders measure — in case PencilKit doesn't fire
//  `canvasViewDrawingDidChange` for a programmatic `canvas.drawing` set.
//

#if os(iOS)

import SwiftUI
import PencilKit
import PDFKit
import UIKit
import WidgetEngine
@_spi(Textual) import SwiftUIMath

private enum PencilKitCanvasGeometry {
    static let drawingOriginOffset = CGPoint(x: 3000, y: 3000)
    static let boardSurfaceColor = UIColor.white
    static let paperBorderColor = UIColor.black.withAlphaComponent(0.22)
    static let paperShadowColor = UIColor.black.withAlphaComponent(0.18)
    static let canvasEdgeColor = UIColor(red: 0.35, green: 0.65, blue: 0.90, alpha: 0.72)

    static var storageToCanvasTransform: CGAffineTransform {
        CGAffineTransform(
            translationX: drawingOriginOffset.x,
            y: drawingOriginOffset.y
        )
    }

    static var canvasToStorageTransform: CGAffineTransform {
        CGAffineTransform(
            translationX: -drawingOriginOffset.x,
            y: -drawingOriginOffset.y
        )
    }
}

private extension CanvasStrokeColorRecord {
    var uiColor: UIColor {
        UIColor(
            red: Self.clamped(red),
            green: Self.clamped(green),
            blue: Self.clamped(blue),
            alpha: Self.clamped(alpha)
        )
    }

    private static func clamped(_ value: CGFloat) -> CGFloat {
        min(max(value, 0), 1)
    }
}

private extension CanvasStrokeColor {
    var uiColor: UIColor {
        UIColor(
            red: Self.clamped(red),
            green: Self.clamped(green),
            blue: Self.clamped(blue),
            alpha: Self.clamped(alpha)
        )
    }

    private static func clamped(_ value: CGFloat) -> CGFloat {
        min(max(value, 0), 1)
    }
}

private extension CanvasTextObject {
    var uiColor: UIColor {
        UIColor(red: red, green: green, blue: blue, alpha: alpha)
    }

    var backgroundUIColor: UIColor? {
        guard let backgroundColorComponents else { return nil }
        return UIColor(
            red: backgroundColorComponents.red,
            green: backgroundColorComponents.green,
            blue: backgroundColorComponents.blue,
            alpha: backgroundColorComponents.alpha
        )
    }

    func uiFont(size: CGFloat) -> UIFont {
        let resolvedFontName = Self.postScriptFontName(for: fontName)
        let baseFont: UIFont
        if let resolvedFontName, let namedFont = UIFont(name: resolvedFontName, size: size) {
            baseFont = namedFont
        } else {
            baseFont = .systemFont(ofSize: size)
        }

        var traits: UIFontDescriptor.SymbolicTraits = []
        if isBold {
            traits.insert(.traitBold)
        }
        if isItalic {
            traits.insert(.traitItalic)
        }

        guard !traits.isEmpty,
              let descriptor = baseFont.fontDescriptor.withSymbolicTraits(traits) else {
            return baseFont
        }
        return UIFont(descriptor: descriptor, size: size)
    }

    private static func postScriptFontName(for fontName: String?) -> String? {
        switch fontName {
        case "Serif":
            return "Georgia"
        case "Rounded":
            return "ArialRoundedMTBold"
        case "Monospaced":
            return "Menlo-Regular"
        case "Avenir Next":
            return "AvenirNext-Regular"
        case "Futura":
            return "Futura-Medium"
        case "Helvetica Neue":
            return "HelveticaNeue"
        case "Georgia":
            return "Georgia"
        case "Chalkboard SE":
            return "ChalkboardSE-Regular"
        case "Marker Felt":
            return "MarkerFelt-Thin"
        default:
            return fontName
        }
    }

    func textAttributes(size: CGFloat) -> [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: uiFont(size: size),
            .foregroundColor: uiColor
        ]
        if isUnderlined {
            attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        return attributes
    }

    var shouldRecordLibraryTextDerivative: Bool {
        guard let librarySourceText,
              !hasRecordedLibraryDerivative else {
            return false
        }

        let currentText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceText = librarySourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        return !currentText.isEmpty && currentText != sourceText
    }
}

private extension CanvasToolCommand.EraserMode {
    var pencilKitType: PKEraserTool.EraserType {
        switch self {
        case .pixel:
            return .fixedWidthBitmap
        case .stroke:
            return .vector
        }
    }
}

private extension PKStroke {
    func replacingInkColor(_ color: UIColor) -> PKStroke {
        PKStroke(
            ink: PKInk(ink.inkType, color: color),
            path: path,
            transform: transform,
            mask: mask,
            randomSeed: randomSeed
        )
    }

    func translatedBy(x: CGFloat, y: CGFloat) -> PKStroke {
        PKStroke(
            ink: ink,
            path: path,
            transform: transform.translatedBy(x: x, y: y),
            mask: mask,
            randomSeed: randomSeed
        )
    }

    func translatedInCanvasSpaceBy(x: CGFloat, y: CGFloat) -> PKStroke {
        var translatedTransform = transform
        translatedTransform.tx += x
        translatedTransform.ty += y
        return PKStroke(
            ink: ink,
            path: path,
            transform: translatedTransform,
            mask: mask,
            randomSeed: randomSeed
        )
    }

    func applyingCanvasTransform(_ canvasTransform: CGAffineTransform) -> PKStroke {
        PKStroke(
            ink: ink,
            path: path,
            transform: transform.concatenating(canvasTransform),
            mask: mask,
            randomSeed: randomSeed
        )
    }

    func applyingStoragePointTransform(_ storageTransform: CGAffineTransform, sizeScale: CGFloat = 1) -> PKStroke {
        let controlPoints = path.map { point in
            let clampedSizeScale = max(sizeScale, 0.05)
            return PKStrokePoint(
                location: point.location.applying(transform).applying(storageTransform),
                timeOffset: point.timeOffset,
                size: CGSize(width: point.size.width * clampedSizeScale, height: point.size.height * clampedSizeScale),
                opacity: point.opacity,
                force: point.force,
                azimuth: point.azimuth,
                altitude: point.altitude,
                secondaryScale: point.secondaryScale
            )
        }
        return PKStroke(
            ink: ink,
            path: PKStrokePath(controlPoints: controlPoints, creationDate: path.creationDate),
            transform: .identity,
            mask: mask,
            randomSeed: randomSeed
        )
    }

    func liveStroke(maximumPoints: Int) -> CanvasLiveStroke? {
        let sourcePoints = path.map { $0 }
        guard !sourcePoints.isEmpty else { return nil }
        let sampledPoints = Self.sampledStrokePoints(sourcePoints, maximumCount: maximumPoints)
        let samples = sampledPoints.map { point in
            CanvasLiveStrokePoint(
                location: point.location.applying(transform),
                pressure: point.force,
                timestamp: point.timeOffset
            )
        }
        guard !samples.isEmpty else { return nil }
        let uiColor = ink.color
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 1
        uiColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let representativeSize = sampledPoints.reduce(CGFloat(0)) { partialResult, point in
            partialResult + max(point.size.width, point.size.height)
        } / CGFloat(sampledPoints.count)
        return CanvasLiveStroke(
            samples: samples,
            lineWidth: max(representativeSize, 1),
            color: CanvasStrokeColor(red: red, green: green, blue: blue, alpha: alpha)
        )
    }

    private static func sampledStrokePoints(_ points: [PKStrokePoint], maximumCount: Int) -> [PKStrokePoint] {
        guard maximumCount > 1, points.count > maximumCount else { return points }
        let stride = Double(points.count - 1) / Double(maximumCount - 1)
        return (0..<maximumCount).map { index in
            points[min(Int((Double(index) * stride).rounded()), points.count - 1)]
        }
    }

}

struct PencilKitCanvasContainer: View {
    let drawingURL: URL
    let widgetAssetBaseURL: URL?
    let background: CanvasBackground?
    let canvasDeskColor: CanvasStrokeColor
    let presentationMode: CanvasPresentationMode
    let initialViewportState: CanvasViewportState?
    let viewportCommand: CanvasViewportCommand?
    let editCommand: CanvasEditCommand?
    let toolCommand: CanvasToolCommand?
    let objectCommand: CanvasObjectCommand?
    let animationPlaybackState: CanvasAnimationPlaybackState
    @Binding var selectionState: CanvasSelectionState
    let showsSystemToolPicker: Bool
    let onFrameUpdate: (@MainActor (CGImage, CGRect, CGRect) -> Void)?
    let onViewportSourceRectChange: (@MainActor (CGRect) -> Void)?
    let onLiveStrokeUpdate: (@MainActor (CanvasLiveStroke?) -> Void)?
    let onLiveTransformedStrokesUpdate: (@MainActor ([CanvasLiveStroke]) -> Void)?
    let onPencilHoverUpdate: (@MainActor (CanvasPencilHover?) -> Void)?
    let onDrawingDataChange: (@MainActor (Data) -> Void)?
    let onWidgetObjectsChange: (@MainActor ([WidgetObject], WidgetCanvasViewport, CGSize, String) -> Void)?
    let onCanvasObjectStateChange: (@MainActor () -> Void)?
    let onViewportStateChange: (@MainActor (CanvasViewportState) -> Void)?
    let onEditStateChange: (@MainActor (CanvasEditState) -> Void)?
    let onInteractionBegan: (@MainActor () -> Void)?
    let onTextEditingBegan: (@MainActor () -> Void)?
    let onTextEditingEnded: (@MainActor () -> Void)?
    let onTextPlacementRequested: (@MainActor (CGPoint) -> Void)?
    let onLibraryTextDerivativeCreated: (@MainActor (CanvasTextObject) -> Bool)?
    let onExtractedRegionSend: (@MainActor (CanvasExtractedRegion) -> Void)?
    let onExtractedRegionPlaced: (@MainActor (CanvasExtractedRegion) -> Void)?
    let onExtractActionCompleted: (@MainActor () -> Void)?
    let onWidgetEditRequested: (@MainActor (WidgetObject) -> Void)?
    let onWidgetMathInputRequested: (@MainActor (WidgetMathInputKeypadRequest) -> Void)?
    let onWidgetImageInsertionRequested: (@MainActor (WidgetCanvasImageInsertionRequest) -> Void)?
    let allowsWidgetAuthoring: Bool
    let showsTeacherDemoWebApplets: Bool
    let hidesStudentInk: Bool

    @State private var drawing: PKDrawing = PKDrawing()
    @State private var textObjects: [CanvasTextObject] = []
    @State private var imageObjects: [CanvasImageObject] = []
    @State private var latexObjects: [CanvasLaTeXObject] = []
    @State private var geometryObjects: [CanvasGeometryObject] = []
    @State private var coverObjects: [CanvasCoverObject] = []
    @State private var widgetObjects: [WidgetObject] = []
    @State private var objectLayerState = CanvasObjectLayerState()
    @State private var animationState = CanvasAnimationState()
    @State private var didLoad = false
    @State private var saveTask: Task<Void, Never>?
    @State private var textSaveTask: Task<Void, Never>?
    @State private var imageObjectSaveTask: Task<Void, Never>?
    @State private var latexObjectSaveTask: Task<Void, Never>?
    @State private var geometryObjectSaveTask: Task<Void, Never>?
    @State private var coverObjectSaveTask: Task<Void, Never>?
    @State private var widgetObjectSaveTask: Task<Void, Never>?
    @State private var objectLayerSaveTask: Task<Void, Never>?
    @State private var animationSaveTask: Task<Void, Never>?
    @State private var hasPendingSave = false
    @State private var hasPendingTextSave = false
    @State private var hasPendingImageObjectSave = false
    @State private var hasPendingLaTeXObjectSave = false
    @State private var hasPendingGeometryObjectSave = false
    @State private var hasPendingCoverObjectSave = false
    @State private var hasPendingWidgetObjectSave = false
    @State private var hasPendingObjectLayerSave = false
    @State private var hasPendingAnimationSave = false
    @State private var undoStack: [CanvasUndoSnapshot] = []
    @State private var redoStack: [CanvasUndoSnapshot] = []
    @State private var isApplyingEditCommand = false
    @State private var objectDragUndoStartSnapshot: CanvasUndoSnapshot?
    @State private var appliedEditCommandID: CanvasEditCommand.ID?
    // Incrementing this UUID forces dismantleUIView + makeUIView on the representable,
    // giving PencilKit a completely fresh PKCanvasView. Used to recover from the
    // inactive-canvas stroke corruption that no property-level reset can fix.
    @State private var canvasResetID = UUID()

    private static let saveDebounce: Duration = .milliseconds(400)
    private static let maximumUndoDepth = 50
    private static let absoluteBlack = UIColor(red: 0.0001, green: 0.0001, blue: 0.0001, alpha: 1)

    var body: some View {
        persistenceObservedRepresentable
    }

    private var persistenceObservedRepresentable: some View {
        sidecarObservedRepresentable
            .onChange(of: coverObjects) { oldCoverObjects, newCoverObjects in
                handleCoverObjectsChange(from: oldCoverObjects, to: newCoverObjects)
            }
            .onChange(of: widgetObjects) { oldWidgetObjects, newWidgetObjects in
                handleWidgetObjectsChange(from: oldWidgetObjects, to: newWidgetObjects)
            }
            .onChange(of: objectLayerState) { oldObjectLayerState, newObjectLayerState in
                handleObjectLayerStateChange(from: oldObjectLayerState, to: newObjectLayerState)
            }
            .onChange(of: animationState) { oldAnimationState, newAnimationState in
                handleAnimationStateChange(from: oldAnimationState, to: newAnimationState)
            }
            .onChange(of: editCommand) { _, command in
                applyEditCommandIfNeeded(command)
            }
            .onDisappear {
                flushPendingCanvasState()
            }
    }

    private var sidecarObservedRepresentable: some View {
        baseObservedRepresentable
            .onChange(of: textObjects) { oldTextObjects, newTextObjects in
                handleTextObjectsChange(from: oldTextObjects, to: newTextObjects)
            }
            .onChange(of: imageObjects) { oldImageObjects, newImageObjects in
                handleImageObjectsChange(from: oldImageObjects, to: newImageObjects)
            }
            .onChange(of: latexObjects) { oldLaTeXObjects, newLaTeXObjects in
                handleLaTeXObjectsChange(from: oldLaTeXObjects, to: newLaTeXObjects)
            }
            .onChange(of: geometryObjects) { oldGeometryObjects, newGeometryObjects in
                handleGeometryObjectsChange(from: oldGeometryObjects, to: newGeometryObjects)
            }
    }

    private var baseObservedRepresentable: some View {
        representable
            .id(canvasResetID)
            .background(Color.white)
            .task(id: drawingURL) {
                await loadCanvasState()
            }
            .onChange(of: drawing) { oldDrawing, newDrawing in
                handleDrawingChange(from: oldDrawing, to: newDrawing)
            }
    }

    private var representable: PencilKitCanvasRepresentable {
        PencilKitCanvasRepresentable(
            drawingURL: drawingURL,
            widgetAssetBaseURL: widgetAssetBaseURL,
            drawing: $drawing,
            textObjects: $textObjects,
            imageObjects: $imageObjects,
            latexObjects: $latexObjects,
            geometryObjects: $geometryObjects,
            coverObjects: $coverObjects,
            widgetObjects: $widgetObjects,
            objectLayerState: $objectLayerState,
            animationState: $animationState,
            background: background,
            canvasDeskColor: canvasDeskColor,
            presentationMode: presentationMode,
            initialViewportState: initialViewportState,
            viewportCommand: viewportCommand,
            toolCommand: toolCommand,
            objectCommand: objectCommand,
            animationPlaybackState: animationPlaybackState,
            selectionState: $selectionState,
            showsSystemToolPicker: showsSystemToolPicker,
            onFrameUpdate: onFrameUpdate,
            onViewportSourceRectChange: onViewportSourceRectChange,
            onLiveStrokeUpdate: onLiveStrokeUpdate,
            onLiveTransformedStrokesUpdate: onLiveTransformedStrokesUpdate,
            onPencilHoverUpdate: onPencilHoverUpdate,
            onDrawingDataChange: onDrawingDataChange,
            onWidgetObjectsChange: onWidgetObjectsChange,
            onCanvasObjectStateChange: onCanvasObjectStateChange,
            onViewportStateChange: onViewportStateChange,
            onInteractionBegan: onInteractionBegan,
            onObjectDragUndoBatchChanged: { isActive in
                if isActive {
                    beginObjectDragUndoBatch()
                } else {
                    endObjectDragUndoBatch()
                }
            },
            onTextEditingBegan: onTextEditingBegan,
            onTextEditingEnded: onTextEditingEnded,
            onTextPlacementRequested: onTextPlacementRequested,
            onLibraryTextDerivativeCreated: onLibraryTextDerivativeCreated,
            onExtractedRegionSend: onExtractedRegionSend,
            onExtractedRegionPlaced: onExtractedRegionPlaced,
            onExtractActionCompleted: onExtractActionCompleted,
            onWidgetEditRequested: onWidgetEditRequested,
            onWidgetMathInputRequested: onWidgetMathInputRequested,
            onWidgetImageInsertionRequested: onWidgetImageInsertionRequested,
            allowsWidgetAuthoring: allowsWidgetAuthoring,
            showsTeacherDemoWebApplets: showsTeacherDemoWebApplets,
            hidesStudentInk: hidesStudentInk,
            onNeedsReset: {
                canvasResetID = UUID()
            }
        )
    }

    private func loadCanvasState() async {
        didLoad = false
        textSaveTask?.cancel()
        textSaveTask = nil
        imageObjectSaveTask?.cancel()
        imageObjectSaveTask = nil
        latexObjectSaveTask?.cancel()
        latexObjectSaveTask = nil
        geometryObjectSaveTask?.cancel()
        geometryObjectSaveTask = nil
        coverObjectSaveTask?.cancel()
        coverObjectSaveTask = nil
        widgetObjectSaveTask?.cancel()
        widgetObjectSaveTask = nil
        objectLayerSaveTask?.cancel()
        objectLayerSaveTask = nil
        animationSaveTask?.cancel()
        animationSaveTask = nil
        hasPendingTextSave = false
        hasPendingImageObjectSave = false
        hasPendingLaTeXObjectSave = false
        hasPendingGeometryObjectSave = false
        hasPendingCoverObjectSave = false
        hasPendingWidgetObjectSave = false
        hasPendingObjectLayerSave = false
        hasPendingAnimationSave = false
        drawing = (try? Self.loadDrawing(at: drawingURL)) ?? PKDrawing()
        textObjects = CanvasTextObject.load(from: CanvasTextObject.sidecarURL(forDrawingURL: drawingURL))
        imageObjects = CanvasImageObject.load(from: CanvasImageObject.sidecarURL(forDrawingURL: drawingURL))
        latexObjects = CanvasLaTeXObject.load(from: CanvasLaTeXObject.sidecarURL(forDrawingURL: drawingURL))
        geometryObjects = CanvasGeometryObject.load(from: CanvasGeometryObject.sidecarURL(forDrawingURL: drawingURL))
        coverObjects = CanvasCoverObject.load(from: CanvasCoverObject.sidecarURL(forDrawingURL: drawingURL))
        widgetObjects = WidgetObject.load(from: WidgetObject.sidecarURL(forDrawingURL: drawingURL))
        objectLayerState = CanvasObjectLayerState.load(from: CanvasObjectLayerState.sidecarURL(forDrawingURL: drawingURL))
        animationState = CanvasAnimationState.load(from: CanvasAnimationState.sidecarURL(forDrawingURL: drawingURL))
        animationState.removeMissingTargets(validTargets: validAnimationTargets)
        undoStack = []
        redoStack = []
        isApplyingEditCommand = false
        objectDragUndoStartSnapshot = nil
        appliedEditCommandID = nil
        await Task.yield()
        didLoad = true
        publishEditState()
    }

    private func flushPendingCanvasState() {
        flushPendingSave()
        flushPendingTextSave()
        flushPendingImageObjectSave()
        flushPendingLaTeXObjectSave()
        flushPendingGeometryObjectSave()
        flushPendingCoverObjectSave()
        flushPendingWidgetObjectSave()
        flushPendingObjectLayerSave()
        flushPendingAnimationSave()
    }

    private func handleDrawingChange(from oldDrawing: PKDrawing, to newDrawing: PKDrawing) {
        guard didLoad else { return }
        if shouldRecordImmediateUndo, oldDrawing != newDrawing {
            pushUndoSnapshot(snapshot(drawing: oldDrawing))
        }
        publishEditState()
        scheduleSave(of: newDrawing)
        onDrawingDataChange?(newDrawing.dataRepresentation())
    }

    private func handleTextObjectsChange(from oldTextObjects: [CanvasTextObject], to newTextObjects: [CanvasTextObject]) {
        guard didLoad else { return }
        if shouldRecordImmediateUndo, oldTextObjects != newTextObjects {
            pushUndoSnapshot(snapshot(textObjects: oldTextObjects))
        }
        scheduleTextSave(of: newTextObjects)
    }

    private func handleImageObjectsChange(from oldImageObjects: [CanvasImageObject], to newImageObjects: [CanvasImageObject]) {
        guard didLoad else { return }
        if shouldRecordImmediateUndo, oldImageObjects != newImageObjects {
            pushUndoSnapshot(snapshot(imageObjects: oldImageObjects))
        }
        scheduleImageObjectSave(of: newImageObjects)
    }

    private func handleLaTeXObjectsChange(from oldLaTeXObjects: [CanvasLaTeXObject], to newLaTeXObjects: [CanvasLaTeXObject]) {
        guard didLoad else { return }
        if shouldRecordImmediateUndo, oldLaTeXObjects != newLaTeXObjects {
            pushUndoSnapshot(snapshot(latexObjects: oldLaTeXObjects))
        }
        scheduleLaTeXObjectSave(of: newLaTeXObjects)
    }

    private func handleGeometryObjectsChange(from oldGeometryObjects: [CanvasGeometryObject], to newGeometryObjects: [CanvasGeometryObject]) {
        guard didLoad else { return }
        if shouldRecordImmediateUndo, oldGeometryObjects != newGeometryObjects {
            pushUndoSnapshot(snapshot(geometryObjects: oldGeometryObjects))
        }
        scheduleGeometryObjectSave(of: newGeometryObjects)
    }

    private func handleCoverObjectsChange(from oldCoverObjects: [CanvasCoverObject], to newCoverObjects: [CanvasCoverObject]) {
        guard didLoad else { return }
        if shouldRecordImmediateUndo, oldCoverObjects != newCoverObjects {
            pushUndoSnapshot(snapshot(coverObjects: oldCoverObjects))
        }
        scheduleCoverObjectSave(of: newCoverObjects)
    }

    private func handleWidgetObjectsChange(from oldWidgetObjects: [WidgetObject], to newWidgetObjects: [WidgetObject]) {
        guard didLoad else { return }
        if shouldRecordImmediateUndo, oldWidgetObjects != newWidgetObjects {
            pushUndoSnapshot(snapshot(widgetObjects: oldWidgetObjects))
        }
        scheduleWidgetObjectSave(of: newWidgetObjects)
    }

    private func handleObjectLayerStateChange(from oldObjectLayerState: CanvasObjectLayerState, to newObjectLayerState: CanvasObjectLayerState) {
        guard didLoad else { return }
        if shouldRecordImmediateUndo, oldObjectLayerState != newObjectLayerState {
            pushUndoSnapshot(snapshot(objectLayerState: oldObjectLayerState))
        }
        scheduleObjectLayerSave(of: newObjectLayerState)
    }

    private func handleAnimationStateChange(from oldAnimationState: CanvasAnimationState, to newAnimationState: CanvasAnimationState) {
        guard didLoad else { return }
        if shouldRecordImmediateUndo, oldAnimationState != newAnimationState {
            pushUndoSnapshot(snapshot(animationState: oldAnimationState))
        }
        scheduleAnimationSave(of: newAnimationState)
    }

    private var validAnimationTargets: Set<CanvasAnimatedObjectRef> {
        Self.validAnimationTargets(
            textObjects: textObjects,
            imageObjects: imageObjects,
            geometryObjects: geometryObjects,
            widgetObjects: widgetObjects
        )
    }

    fileprivate static func validAnimationTargets(
        textObjects: [CanvasTextObject],
        imageObjects: [CanvasImageObject],
        geometryObjects: [CanvasGeometryObject],
        widgetObjects: [WidgetObject]
    ) -> Set<CanvasAnimatedObjectRef> {
        Set(textObjects.map { CanvasAnimatedObjectRef(kind: .text, id: $0.id) })
            .union(imageObjects.map { CanvasAnimatedObjectRef(kind: .image, id: $0.id) })
            .union(geometryObjects.map { CanvasAnimatedObjectRef(kind: .geometry, id: $0.id) })
            .union(widgetObjects.map { CanvasAnimatedObjectRef(kind: .widget, id: $0.id) })
    }

    private func snapshot(
        drawing: PKDrawing? = nil,
        textObjects: [CanvasTextObject]? = nil,
        imageObjects: [CanvasImageObject]? = nil,
        latexObjects: [CanvasLaTeXObject]? = nil,
        geometryObjects: [CanvasGeometryObject]? = nil,
        coverObjects: [CanvasCoverObject]? = nil,
        widgetObjects: [WidgetObject]? = nil,
        objectLayerState: CanvasObjectLayerState? = nil,
        animationState: CanvasAnimationState? = nil
    ) -> CanvasUndoSnapshot {
        CanvasUndoSnapshot(
            drawing: drawing ?? self.drawing,
            textObjects: textObjects ?? self.textObjects,
            imageObjects: imageObjects ?? self.imageObjects,
            latexObjects: latexObjects ?? self.latexObjects,
            geometryObjects: geometryObjects ?? self.geometryObjects,
            coverObjects: coverObjects ?? self.coverObjects,
            widgetObjects: widgetObjects ?? self.widgetObjects,
            objectLayerState: objectLayerState ?? self.objectLayerState,
            animationState: animationState ?? self.animationState
        )
    }

    private func pushUndoSnapshot(_ snapshot: CanvasUndoSnapshot) {
        undoStack.append(snapshot)
        if undoStack.count > Self.maximumUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maximumUndoDepth)
        }
        redoStack = []
    }

    private var shouldRecordImmediateUndo: Bool {
        !isApplyingEditCommand && objectDragUndoStartSnapshot == nil
    }

    private func beginObjectDragUndoBatch() {
        guard didLoad, !isApplyingEditCommand, objectDragUndoStartSnapshot == nil else { return }
        objectDragUndoStartSnapshot = snapshot()
    }

    private func endObjectDragUndoBatch() {
        guard let startSnapshot = objectDragUndoStartSnapshot else { return }
        objectDragUndoStartSnapshot = nil
        if snapshot() != startSnapshot {
            pushUndoSnapshot(startSnapshot)
        }
        publishEditState()
    }

    private func applyEditCommandIfNeeded(_ command: CanvasEditCommand?) {
        guard let command, appliedEditCommandID != command.id else { return }
        appliedEditCommandID = command.id

        switch command.action {
        case .undo:
            undoLastDrawingChange()
        case .redo:
            redoLastDrawingChange()
        }
    }

    private func undoLastDrawingChange() {
        guard let previousSnapshot = undoStack.popLast() else {
            publishEditState()
            return
        }
        redoStack.append(snapshot())
        applyUndoSnapshot(previousSnapshot)
    }

    private func redoLastDrawingChange() {
        guard let nextSnapshot = redoStack.popLast() else {
            publishEditState()
            return
        }
        undoStack.append(snapshot())
        if undoStack.count > Self.maximumUndoDepth {
            undoStack.removeFirst(undoStack.count - Self.maximumUndoDepth)
        }
        applyUndoSnapshot(nextSnapshot)
    }

    private func applyUndoSnapshot(_ snapshot: CanvasUndoSnapshot) {
        isApplyingEditCommand = true
        drawing = snapshot.drawing
        textObjects = snapshot.textObjects
        imageObjects = snapshot.imageObjects
        latexObjects = snapshot.latexObjects
        geometryObjects = snapshot.geometryObjects
        coverObjects = snapshot.coverObjects
        widgetObjects = snapshot.widgetObjects
        objectLayerState = snapshot.objectLayerState
        animationState = snapshot.animationState
        scheduleSave(of: snapshot.drawing)
        scheduleTextSave(of: snapshot.textObjects)
        scheduleImageObjectSave(of: snapshot.imageObjects)
        scheduleLaTeXObjectSave(of: snapshot.latexObjects)
        scheduleGeometryObjectSave(of: snapshot.geometryObjects)
        scheduleCoverObjectSave(of: snapshot.coverObjects)
        scheduleWidgetObjectSave(of: snapshot.widgetObjects)
        scheduleObjectLayerSave(of: snapshot.objectLayerState)
        scheduleAnimationSave(of: snapshot.animationState)
        onDrawingDataChange?(snapshot.drawing.dataRepresentation())
        onCanvasObjectStateChange?()
        publishEditState()
        Task { @MainActor in
            await Task.yield()
            isApplyingEditCommand = false
        }
    }

    private func publishEditState() {
        onEditStateChange?(CanvasEditState(
            canUndo: !undoStack.isEmpty,
            canRedo: !redoStack.isEmpty
        ))
    }

    private func scheduleSave(of newDrawing: PKDrawing) {
        hasPendingSave = true
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: Self.saveDebounce)
            guard !Task.isCancelled else { return }
            save(newDrawing, to: drawingURL)
            hasPendingSave = false
        }
    }

    private func flushPendingSave() {
        saveTask?.cancel()
        saveTask = nil
        guard hasPendingSave else { return }
        save(drawing, to: drawingURL)
        hasPendingSave = false
    }

    private func scheduleTextSave(of newTextObjects: [CanvasTextObject]) {
        hasPendingTextSave = true
        textSaveTask?.cancel()
        textSaveTask = Task { @MainActor in
            try? await Task.sleep(for: Self.saveDebounce)
            guard !Task.isCancelled else { return }
            saveTextObjects(newTextObjects, to: CanvasTextObject.sidecarURL(forDrawingURL: drawingURL))
            hasPendingTextSave = false
        }
    }

    private func flushPendingTextSave() {
        textSaveTask?.cancel()
        textSaveTask = nil
        guard hasPendingTextSave else { return }
        saveTextObjects(textObjects, to: CanvasTextObject.sidecarURL(forDrawingURL: drawingURL))
        hasPendingTextSave = false
    }

    private func scheduleImageObjectSave(of newImageObjects: [CanvasImageObject]) {
        hasPendingImageObjectSave = true
        imageObjectSaveTask?.cancel()
        imageObjectSaveTask = Task { @MainActor in
            try? await Task.sleep(for: Self.saveDebounce)
            guard !Task.isCancelled else { return }
            saveImageObjects(newImageObjects, to: CanvasImageObject.sidecarURL(forDrawingURL: drawingURL))
            hasPendingImageObjectSave = false
        }
    }

    private func flushPendingImageObjectSave() {
        imageObjectSaveTask?.cancel()
        imageObjectSaveTask = nil
        guard hasPendingImageObjectSave else { return }
        saveImageObjects(imageObjects, to: CanvasImageObject.sidecarURL(forDrawingURL: drawingURL))
        hasPendingImageObjectSave = false
    }

    private func scheduleLaTeXObjectSave(of newLaTeXObjects: [CanvasLaTeXObject]) {
        hasPendingLaTeXObjectSave = true
        latexObjectSaveTask?.cancel()
        latexObjectSaveTask = Task { @MainActor in
            try? await Task.sleep(for: Self.saveDebounce)
            guard !Task.isCancelled else { return }
            saveLaTeXObjects(newLaTeXObjects, to: CanvasLaTeXObject.sidecarURL(forDrawingURL: drawingURL))
            hasPendingLaTeXObjectSave = false
        }
    }

    private func flushPendingLaTeXObjectSave() {
        latexObjectSaveTask?.cancel()
        latexObjectSaveTask = nil
        guard hasPendingLaTeXObjectSave else { return }
        saveLaTeXObjects(latexObjects, to: CanvasLaTeXObject.sidecarURL(forDrawingURL: drawingURL))
        hasPendingLaTeXObjectSave = false
    }

    private func scheduleGeometryObjectSave(of newGeometryObjects: [CanvasGeometryObject]) {
        hasPendingGeometryObjectSave = true
        geometryObjectSaveTask?.cancel()
        geometryObjectSaveTask = Task { @MainActor in
            try? await Task.sleep(for: Self.saveDebounce)
            guard !Task.isCancelled else { return }
            saveGeometryObjects(newGeometryObjects, to: CanvasGeometryObject.sidecarURL(forDrawingURL: drawingURL))
            hasPendingGeometryObjectSave = false
        }
    }

    private func flushPendingGeometryObjectSave() {
        geometryObjectSaveTask?.cancel()
        geometryObjectSaveTask = nil
        guard hasPendingGeometryObjectSave else { return }
        saveGeometryObjects(geometryObjects, to: CanvasGeometryObject.sidecarURL(forDrawingURL: drawingURL))
        hasPendingGeometryObjectSave = false
    }

    private func scheduleCoverObjectSave(of newCoverObjects: [CanvasCoverObject]) {
        hasPendingCoverObjectSave = true
        coverObjectSaveTask?.cancel()
        coverObjectSaveTask = Task { @MainActor in
            try? await Task.sleep(for: Self.saveDebounce)
            guard !Task.isCancelled else { return }
            saveCoverObjects(newCoverObjects, to: CanvasCoverObject.sidecarURL(forDrawingURL: drawingURL))
            hasPendingCoverObjectSave = false
        }
    }

    private func flushPendingCoverObjectSave() {
        coverObjectSaveTask?.cancel()
        coverObjectSaveTask = nil
        guard hasPendingCoverObjectSave else { return }
        saveCoverObjects(coverObjects, to: CanvasCoverObject.sidecarURL(forDrawingURL: drawingURL))
        hasPendingCoverObjectSave = false
    }

    private func scheduleWidgetObjectSave(of newWidgetObjects: [WidgetObject]) {
        hasPendingWidgetObjectSave = true
        widgetObjectSaveTask?.cancel()
        widgetObjectSaveTask = Task { @MainActor in
            try? await Task.sleep(for: Self.saveDebounce)
            guard !Task.isCancelled else { return }
            saveWidgetObjects(newWidgetObjects, to: WidgetObject.sidecarURL(forDrawingURL: drawingURL))
            hasPendingWidgetObjectSave = false
        }
    }

    private func flushPendingWidgetObjectSave() {
        widgetObjectSaveTask?.cancel()
        widgetObjectSaveTask = nil
        guard hasPendingWidgetObjectSave else { return }
        saveWidgetObjects(widgetObjects, to: WidgetObject.sidecarURL(forDrawingURL: drawingURL))
        hasPendingWidgetObjectSave = false
    }

    private func scheduleObjectLayerSave(of newObjectLayerState: CanvasObjectLayerState) {
        hasPendingObjectLayerSave = true
        objectLayerSaveTask?.cancel()
        objectLayerSaveTask = Task { @MainActor in
            try? await Task.sleep(for: Self.saveDebounce)
            guard !Task.isCancelled else { return }
            saveObjectLayerState(newObjectLayerState, to: CanvasObjectLayerState.sidecarURL(forDrawingURL: drawingURL))
            hasPendingObjectLayerSave = false
        }
    }

    private func flushPendingObjectLayerSave() {
        objectLayerSaveTask?.cancel()
        objectLayerSaveTask = nil
        guard hasPendingObjectLayerSave else { return }
        saveObjectLayerState(objectLayerState, to: CanvasObjectLayerState.sidecarURL(forDrawingURL: drawingURL))
        hasPendingObjectLayerSave = false
    }

    private func scheduleAnimationSave(of newAnimationState: CanvasAnimationState) {
        hasPendingAnimationSave = true
        animationSaveTask?.cancel()
        animationSaveTask = Task { @MainActor in
            try? await Task.sleep(for: Self.saveDebounce)
            guard !Task.isCancelled else { return }
            saveAnimationState(newAnimationState, to: CanvasAnimationState.sidecarURL(forDrawingURL: drawingURL))
            hasPendingAnimationSave = false
        }
    }

    private func flushPendingAnimationSave() {
        animationSaveTask?.cancel()
        animationSaveTask = nil
        guard hasPendingAnimationSave else { return }
        saveAnimationState(animationState, to: CanvasAnimationState.sidecarURL(forDrawingURL: drawingURL))
        hasPendingAnimationSave = false
    }

    private static func loadDrawing(at url: URL) throws -> PKDrawing {
        let data = try Data(contentsOf: url)
        let drawing = try PKDrawing(data: data)
        let colorRecords = CanvasStrokeColorRecord.load(
            from: CanvasStrokeColorRecord.sidecarURL(forDrawingURL: url)
        )
        let repairedDrawing = colorRecords.isEmpty
            ? normalizeMacNeutralInk(in: drawing)
            : applyStoredStrokeColors(colorRecords, to: drawing)
        return repairedDrawing
            .transformed(using: PencilKitCanvasGeometry.storageToCanvasTransform)
    }

    private static func applyStoredStrokeColors(
        _ records: [CanvasStrokeColorRecord],
        to drawing: PKDrawing
    ) -> PKDrawing {
        let recordsByKey = Dictionary(uniqueKeysWithValues: records.map { ($0.stableKey, $0) })
        var didRepair = false
        let strokes = drawing.strokes.map { stroke in
            let key = CanvasStrokeColorRecord.stableKey(
                for: stroke.path.creationDate.timeIntervalSinceReferenceDate
            )
            guard let record = recordsByKey[key] else { return stroke }
            didRepair = true
            return stroke.replacingInkColor(record.uiColor)
        }
        return didRepair ? PKDrawing(strokes: strokes) : drawing
    }

    private static func normalizeMacNeutralInk(in drawing: PKDrawing) -> PKDrawing {
        var didNormalize = false
        let strokes = drawing.strokes.map { stroke in
            guard shouldNormalizeToBlack(stroke.ink.color) else { return stroke }
            didNormalize = true
            return stroke.replacingInkColor(Self.absoluteBlack)
        }
        return didNormalize ? PKDrawing(strokes: strokes) : drawing
    }

    private static func shouldNormalizeToBlack(_ color: UIColor) -> Bool {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha), alpha > 0.1 else {
            return false
        }

        let components = [red, green, blue]
        if components.contains(where: { !$0.isFinite || $0 < -0.001 || $0 > 1.001 }) {
            return true
        }

        let maxComponent = max(red, green, blue)
        let minComponent = min(red, green, blue)
        let saturationRange = maxComponent - minComponent
        let isBlackLike = maxComponent < 0.12
        let isWhiteLike = minComponent > 0.88
        let isProblemNeutral = saturationRange < 0.04 && (isBlackLike || isWhiteLike)
        return isProblemNeutral
    }

    private func save(_ drawing: PKDrawing, to url: URL) {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let storageDrawing = drawing
                .transformed(using: PencilKitCanvasGeometry.canvasToStorageTransform)
            try storageDrawing.dataRepresentation().write(to: url, options: .atomic)
        } catch {
            print("[Canvas] save error: \(error)")
        }
    }

    private func saveTextObjects(_ textObjects: [CanvasTextObject], to url: URL) {
        do {
            try CanvasTextObject.save(textObjects, to: url)
            onCanvasObjectStateChange?()
        } catch {
            print("[Canvas] text object save error: \(error)")
        }
    }

    private func saveImageObjects(_ imageObjects: [CanvasImageObject], to url: URL) {
        do {
            try CanvasImageObject.save(imageObjects, to: url)
            onCanvasObjectStateChange?()
        } catch {
            print("[Canvas] image object save error: \(error)")
        }
    }

    private func saveLaTeXObjects(_ latexObjects: [CanvasLaTeXObject], to url: URL) {
        do {
            try CanvasLaTeXObject.save(latexObjects, to: url)
            onCanvasObjectStateChange?()
        } catch {
            print("[Canvas] LaTeX object save error: \(error)")
        }
    }

    private func saveGeometryObjects(_ geometryObjects: [CanvasGeometryObject], to url: URL) {
        do {
            try CanvasGeometryObject.save(geometryObjects, to: url)
            onCanvasObjectStateChange?()
        } catch {
            print("[Canvas] geometry object save error: \(error)")
        }
    }

    private func saveCoverObjects(_ coverObjects: [CanvasCoverObject], to url: URL) {
        do {
            try CanvasCoverObject.save(coverObjects, to: url)
            onCanvasObjectStateChange?()
        } catch {
            print("[Canvas] cover object save error: \(error)")
        }
    }

    private func saveWidgetObjects(_ widgetObjects: [WidgetObject], to url: URL) {
        do {
            try WidgetObject.save(widgetObjects, to: url)
            onCanvasObjectStateChange?()
        } catch {
            print("[Canvas] widget object save error: \(error)")
        }
    }

    private func saveObjectLayerState(_ state: CanvasObjectLayerState, to url: URL) {
        do {
            try CanvasObjectLayerState.save(state, to: url)
            onCanvasObjectStateChange?()
        } catch {
            print("[Canvas] object layer save error: \(error)")
        }
    }

    private func saveAnimationState(_ state: CanvasAnimationState, to url: URL) {
        do {
            try CanvasAnimationState.save(state, to: url)
            onCanvasObjectStateChange?()
        } catch {
            print("[Canvas] animation save error: \(error)")
        }
    }
}

private struct CanvasUndoSnapshot: Equatable {
    var drawing: PKDrawing
    var textObjects: [CanvasTextObject]
    var imageObjects: [CanvasImageObject]
    var latexObjects: [CanvasLaTeXObject]
    var geometryObjects: [CanvasGeometryObject]
    var coverObjects: [CanvasCoverObject]
    var widgetObjects: [WidgetObject]
    var objectLayerState: CanvasObjectLayerState
    var animationState: CanvasAnimationState
}

private final class CanvasWidgetObjectsView: UIView {
    var interactiveFrames: [CGRect] = []
    var resizeHandleFrames: [CGRect] = []

    func containsInteractiveFrame(at point: CGPoint) -> Bool {
        interactiveFrames.contains { frame in
            frame.insetBy(dx: -8, dy: -8).contains(point)
        } || resizeHandleFrames.contains { frame in
            frame.contains(point)
        }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let touches = event?.allTouches, touches.count > 1 {
            return nil
        }
        guard containsInteractiveFrame(at: point) else {
            return nil
        }
        return super.hitTest(point, with: event)
    }
}

private final class CanvasStrokeTransformPreviewView: UIView {
    private let frozenInkImageView = UIImageView()
    private let imageView = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isHidden = true
        frozenInkImageView.backgroundColor = .clear
        frozenInkImageView.isOpaque = false
        frozenInkImageView.contentMode = .scaleToFill
        imageView.backgroundColor = .clear
        imageView.isOpaque = false
        imageView.contentMode = .scaleToFill
        addSubview(frozenInkImageView)
        addSubview(imageView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateFrozenInk(image: UIImage?, frame: CGRect) {
        UIView.performWithoutAnimation {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            isHidden = false
            frozenInkImageView.image = image
            frozenInkImageView.frame = image == nil ? .zero : frame
            CATransaction.commit()
        }
    }

    func updateSelectedInk(image: UIImage?, frame: CGRect) {
        guard let image, !frame.isNull, frame.width > 0, frame.height > 0 else {
            clearSelectedInk()
            return
        }
        UIView.performWithoutAnimation {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            isHidden = false
            imageView.image = image
            imageView.frame = frame
            CATransaction.commit()
        }
    }

    func clearSelectedInk() {
        UIView.performWithoutAnimation {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageView.image = nil
            imageView.frame = .zero
            if frozenInkImageView.image == nil {
                isHidden = true
            }
            CATransaction.commit()
        }
    }

    func clear() {
        UIView.performWithoutAnimation {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            isHidden = true
            frozenInkImageView.image = nil
            frozenInkImageView.frame = .zero
            imageView.image = nil
            imageView.frame = .zero
            CATransaction.commit()
        }
    }
}

private final class PencilKitCanvasHostView: UIView {
    let backgroundView = PDFCanvasBackgroundView()
    let canvasEdgeView = CanvasEdgeBoundaryView()
    let canvas = PKCanvasView()
    let imageObjectsView = CanvasImageObjectsView()
    let geometryObjectsView = CanvasGeometryObjectsView()
    let textObjectsView = CanvasTextObjectsView()
    let strokeTransformPreviewView = CanvasStrokeTransformPreviewView()
    let widgetObjectsView = CanvasWidgetObjectsView()
    let coverObjectsView = CanvasCoverObjectsView()
    let regionSelectionOverlayView = CanvasRegionSelectionOverlayView()
    let laserOverlayView = CanvasLaserOverlayView()
    let textPlacementOverlayView = CanvasTextPlacementOverlayView()
    private var usableCanvasSize: CGSize?
    private var widgetOverlayController: UIHostingController<WidgetCanvasOverlayView>?
    private var widgetObjectsBinding: Binding<[WidgetObject]>?
    // Stable closure — never recreated, so SwiftUI does not see a changed value
    // on every scroll/zoom frame and spuriously re-render WidgetContainerView.
    private lazy var widgetDisplayFrameCallback: (WidgetObject.ID, CGRect?) -> Void = { [weak self] id, frame in
        self?.updateActiveWidgetDisplayFrame(id: id, frame: frame)
    }
    private var widgetScoreSheet = WidgetActivityScoreSheet(records: [])
    private var widgetAssetBaseURL: URL?
    private var widgetInteractiveFrames: [CGRect] = []
    private var widgetResizeHandleFrames: [CGRect] = []
    private var activeWidgetDisplayFrames: [WidgetObject.ID: CGRect] = [:]
    private var widgetCanvasIdentity = ""
    private var onEditWidget: (@MainActor (WidgetObject) -> Void)?
    private var onWidgetInteractionChanged: (@MainActor (Bool) -> Void)?
    private var onWidgetMathInputRequested: (@MainActor (WidgetMathInputKeypadRequest) -> Void)?
    private var onWidgetImageInsertionRequested: (@MainActor (WidgetCanvasImageInsertionRequest) -> Void)?
    private var allowsWidgetAuthoring = true
    private var showsTeacherDemoWebApplets = true
    // Tracks whether any widget gesture is active so the deferred scroll
    // re-enable (in onWidgetInteractionChanged) can abort if a new
    // interaction started before the Task had a chance to fire.
    fileprivate var widgetIsInteracting = false {
        didSet {
            guard widgetIsInteracting != oldValue else { return }
            MBDiagnosticLogger.emit("Widget", widgetIsInteracting ? "interactionBegan" : "interactionEnded")
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = CanvasStrokeColor.defaultCanvasDesk.uiColor
        isOpaque = true
        overrideUserInterfaceStyle = .light
        clipsToBounds = true
        backgroundView.isUserInteractionEnabled = false
        canvasEdgeView.isUserInteractionEnabled = false
        imageObjectsView.isUserInteractionEnabled = false
        geometryObjectsView.isUserInteractionEnabled = false
        textObjectsView.isUserInteractionEnabled = false
        strokeTransformPreviewView.isUserInteractionEnabled = false
        widgetObjectsView.backgroundColor = .clear
        coverObjectsView.isUserInteractionEnabled = true
        regionSelectionOverlayView.acceptsRegionSelectionInput = false
        laserOverlayView.acceptsLaserInput = false
        textPlacementOverlayView.acceptsTextPlacement = false
        // Paint order (bottom → top): blue-gray desk, white board surface,
        // optional PDF paper, content object layers, handwriting ink, covers,
        // then transient interaction overlays with the laser pointer topmost.
        addSubview(canvasEdgeView)
        addSubview(backgroundView)
        addSubview(imageObjectsView)
        addSubview(geometryObjectsView)
        addSubview(textObjectsView)
        addSubview(canvas)
        addSubview(strokeTransformPreviewView)
        addSubview(widgetObjectsView)
        // Tape covers paint above the ink/content so they can hide anything,
        // but below the transient overlays so the laser stays topmost.
        addSubview(coverObjectsView)
        addSubview(regionSelectionOverlayView)
        addSubview(textPlacementOverlayView)
        addSubview(laserOverlayView)
        updateObjectLayerState(CanvasObjectLayerState())
    }

    func updateDeskColor(_ color: UIColor) {
        backgroundColor = color
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        canvas.frame = bounds
        canvasEdgeView.frame = bounds
        imageObjectsView.frame = bounds
        geometryObjectsView.frame = bounds
        textObjectsView.frame = bounds
        strokeTransformPreviewView.frame = bounds
        widgetObjectsView.frame = bounds
        widgetOverlayController?.view.frame = widgetObjectsView.bounds
        coverObjectsView.frame = bounds
        regionSelectionOverlayView.frame = bounds
        laserOverlayView.frame = bounds
        textPlacementOverlayView.frame = bounds
        updateBackgroundFrame(using: canvas)
        updateCanvasEdgeFrame(using: canvas)
        updateImageObjectFrame(using: canvas)
        updateGeometryObjectFrame(using: canvas)
        updateTextObjectFrame(using: canvas)
        updateWidgetObjectFrame(using: canvas)
        updateCoverObjectFrame(using: canvas)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Properly embed the widget overlay UIHostingController as a child so UIKit
        // propagates trait collections and safe areas through the view controller
        // hierarchy. Called here (not at creation time) because the parent view
        // controller is not in the responder chain until the view is in a window.
        guard window != nil,
              let controller = widgetOverlayController,
              controller.parent == nil,
              let parentVC = nearestViewController() else { return }
        parentVC.addChild(controller)
        controller.didMove(toParent: parentVC)
    }

    private func nearestViewController() -> UIViewController? {
        sequence(first: self as UIResponder, next: { $0.next })
            .first(where: { $0 is UIViewController }) as? UIViewController
    }

    func updateBackground(_ background: CanvasBackground?, using canvas: PKCanvasView) {
        backgroundView.configure(background)
        updateBackgroundFrame(using: canvas)
    }

    func updateTextObjects(
        _ textObjects: [CanvasTextObject],
        using canvas: PKCanvasView,
        hiddenTextObjectID: UUID? = nil,
        selectedTextObjectID: UUID? = nil,
        animationState: CanvasAnimationState = CanvasAnimationState(),
        animationPlaybackState: CanvasAnimationPlaybackState = CanvasAnimationPlaybackState()
    ) {
        textObjectsView.configure(
            textObjects,
            hiddenTextObjectID: hiddenTextObjectID,
            selectedTextObjectID: selectedTextObjectID,
            animationState: animationState,
            animationPlaybackState: animationPlaybackState
        )
        updateTextObjectFrame(using: canvas)
    }

    func updateImageObjects(
        _ imageObjects: [CanvasImageObject],
        assetDirectoryURL: URL,
        using canvas: PKCanvasView,
        selectedImageObjectID: UUID? = nil,
        animationState: CanvasAnimationState = CanvasAnimationState(),
        animationPlaybackState: CanvasAnimationPlaybackState = CanvasAnimationPlaybackState()
    ) {
        imageObjectsView.configure(
            imageObjects,
            assetDirectoryURL: assetDirectoryURL,
            selectedImageObjectID: selectedImageObjectID,
            animationState: animationState,
            animationPlaybackState: animationPlaybackState
        )
        updateImageObjectFrame(using: canvas)
    }

    func updateGeometryObjects(
        _ geometryObjects: [CanvasGeometryObject],
        using canvas: PKCanvasView,
        selectedGeometryObjectID: UUID? = nil,
        resizingGeometryObjectID: UUID? = nil,
        animationState: CanvasAnimationState = CanvasAnimationState(),
        animationPlaybackState: CanvasAnimationPlaybackState = CanvasAnimationPlaybackState()
    ) {
        geometryObjectsView.configure(
            geometryObjects,
            selectedGeometryObjectID: selectedGeometryObjectID,
            resizingGeometryObjectID: resizingGeometryObjectID,
            animationState: animationState,
            animationPlaybackState: animationPlaybackState
        )
        updateGeometryObjectFrame(using: canvas)
    }

    func updateObjectLayerState(_ state: CanvasObjectLayerState) {
        canvasEdgeView.layer.zPosition = 0
        backgroundView.layer.zPosition = 5
        geometryObjectsView.layer.zPosition = 20
        textObjectsView.layer.zPosition = 40
        canvas.layer.zPosition = 60
        strokeTransformPreviewView.layer.zPosition = 65
        widgetObjectsView.layer.zPosition = 95
        coverObjectsView.layer.zPosition = 70
        regionSelectionOverlayView.layer.zPosition = 80
        textPlacementOverlayView.layer.zPosition = 90
        laserOverlayView.layer.zPosition = 100

        switch state.imageLayerPosition {
        case .belowGeometry:
            imageObjectsView.layer.zPosition = 10
        case .betweenGeometryAndText:
            imageObjectsView.layer.zPosition = 30
        case .aboveText:
            imageObjectsView.layer.zPosition = 50
        }
    }

    func updateBackgroundFrame(using canvas: PKCanvasView) {
        guard let pageBounds = backgroundView.pageBounds else {
            backgroundView.isHidden = true
            return
        }

        let zoomScale = canvas.zoomScale
        let origin = PencilKitCanvasGeometry.drawingOriginOffset
        backgroundView.isHidden = false
        backgroundView.frame = CGRect(
            x: origin.x * zoomScale - canvas.contentOffset.x,
            y: origin.y * zoomScale - canvas.contentOffset.y,
            width: pageBounds.width * zoomScale,
            height: pageBounds.height * zoomScale
        )
    }

    func updateUsableCanvasSize(_ size: CGSize, using canvas: PKCanvasView) {
        usableCanvasSize = size
        updateCanvasEdgeFrame(using: canvas)
    }

    func updateCanvasEdgeFrame(using canvas: PKCanvasView) {
        let zoomScale = canvas.zoomScale
        let contentSize = canvas.contentSize
        guard contentSize.width > 0, contentSize.height > 0 else {
            canvasEdgeView.usableCanvasFrame = nil
            return
        }

        let origin = PencilKitCanvasGeometry.drawingOriginOffset
        let stableUsableCanvasSize = usableCanvasSize ?? CGSize(
            width: max(contentSize.width - origin.x, 1),
            height: max(contentSize.height - origin.y, 1)
        )

        canvasEdgeView.usableCanvasFrame = CGRect(
            x: origin.x * zoomScale - canvas.contentOffset.x,
            y: origin.y * zoomScale - canvas.contentOffset.y,
            width: stableUsableCanvasSize.width * zoomScale,
            height: stableUsableCanvasSize.height * zoomScale
        )
    }

    func updateTextObjectFrame(using canvas: PKCanvasView) {
        textObjectsView.updateViewport(
            zoomScale: canvas.zoomScale,
            contentOffset: canvas.contentOffset,
            canvasOrigin: PencilKitCanvasGeometry.drawingOriginOffset
        )
    }

    func updateImageObjectFrame(using canvas: PKCanvasView) {
        imageObjectsView.updateViewport(
            zoomScale: canvas.zoomScale,
            contentOffset: canvas.contentOffset,
            canvasOrigin: PencilKitCanvasGeometry.drawingOriginOffset
        )
    }

    func updateGeometryObjectFrame(using canvas: PKCanvasView) {
        geometryObjectsView.updateViewport(
            zoomScale: canvas.zoomScale,
            contentOffset: canvas.contentOffset,
            canvasOrigin: PencilKitCanvasGeometry.drawingOriginOffset
        )
    }

    func configureCoverObjectActions(
        onSelect: @escaping (CanvasCoverObject.ID) -> Void,
        onToggleReveal: @escaping (CanvasCoverObject.ID) -> Void,
        onDelete: @escaping (CanvasCoverObject.ID) -> Void,
        onDuplicate: @escaping (CanvasCoverObject.ID) -> Void,
        onAlphaChange: @escaping (CanvasCoverObject.ID, CGFloat) -> Void,
        onColorChange: @escaping (CanvasCoverObject.ID, CGFloat, CGFloat, CGFloat) -> Void,
        onLockToggle: @escaping (CanvasCoverObject.ID) -> Void,
        onMove: @escaping (CanvasCoverObject.ID, CGPoint) -> Void,
        onResize: @escaping (CanvasCoverObject.ID, CGPoint) -> Void,
        onInteractionChanged: @escaping (Bool) -> Void
    ) {
        coverObjectsView.onSelect = onSelect
        coverObjectsView.onToggleReveal = onToggleReveal
        coverObjectsView.onDelete = onDelete
        coverObjectsView.onDuplicate = onDuplicate
        coverObjectsView.onAlphaChange = onAlphaChange
        coverObjectsView.onColorChange = onColorChange
        coverObjectsView.onLockToggle = onLockToggle
        coverObjectsView.onMove = onMove
        coverObjectsView.onResize = onResize
        coverObjectsView.onInteractionChanged = onInteractionChanged
    }

    func updateCoverObjects(
        _ coverObjects: [CanvasCoverObject],
        using canvas: PKCanvasView,
        showsControls: Bool = true
    ) {
        coverObjectsView.showsControls = showsControls
        coverObjectsView.configure(coverObjects)
        updateCoverObjectFrame(using: canvas)
    }

    func updateWidgetObjects(
        _ widgets: Binding<[WidgetObject]>,
        scoreSheet: WidgetActivityScoreSheet,
        using canvas: PKCanvasView,
        canvasIdentity: String,
        widgetAssetBaseURL: URL? = nil,
        onEditWidget: (@MainActor (WidgetObject) -> Void)? = nil,
        allowsWidgetAuthoring: Bool = true,
        showsTeacherDemoWebApplets: Bool = true,
        onWidgetInteractionChanged: (@MainActor (Bool) -> Void)? = nil,
        onWidgetMathInputRequested: (@MainActor (WidgetMathInputKeypadRequest) -> Void)? = nil,
        onWidgetImageInsertionRequested: (@MainActor (WidgetCanvasImageInsertionRequest) -> Void)? = nil
    ) {
        if widgetCanvasIdentity != canvasIdentity {
            widgetCanvasIdentity = canvasIdentity
            activeWidgetDisplayFrames = [:]
        }
        widgetObjectsBinding = widgets
        widgetScoreSheet = scoreSheet
        self.widgetAssetBaseURL = widgetAssetBaseURL
        self.onEditWidget = onEditWidget
        self.allowsWidgetAuthoring = allowsWidgetAuthoring
        self.showsTeacherDemoWebApplets = showsTeacherDemoWebApplets
        self.onWidgetInteractionChanged = onWidgetInteractionChanged
        self.onWidgetMathInputRequested = onWidgetMathInputRequested
        self.onWidgetImageInsertionRequested = onWidgetImageInsertionRequested
        let viewport = WidgetCanvasViewport(
            zoomScale: canvas.zoomScale,
            contentOffset: canvas.contentOffset,
            canvasOrigin: PencilKitCanvasGeometry.drawingOriginOffset
        )
        let renderableWidgets = widgets.wrappedValue.filter { widget in
            showsTeacherDemoWebApplets || widget.builtInInteractiveKind?.isTeacherDemoWebApplet != true
        }
        let interactiveFrames = renderableWidgets.map { widget in
            widget.isPinnedToCanvas
                ? viewport.pinnedDisplayFrame(for: widget.frame)
                : viewport.displayFrame(for: widget.frame)
        }
        let resizeHandleFrames = renderableWidgets
            .filter { !$0.isPinnedToCanvas }
            .map { Self.resizeHandleFrame(for: viewport.displayFrame(for: $0.frame)) }
        updateWidgetInteractiveFrames(interactiveFrames)
        updateWidgetResizeHandleFrames(resizeHandleFrames)
        let rootView = WidgetCanvasOverlayView(
            widgets: widgets,
            viewport: viewport,
            canvasIdentity: canvasIdentity,
            widgetAssetBaseURL: widgetAssetBaseURL,
            scoreSheet: scoreSheet,
            onEditWidget: onEditWidget,
            allowsWidgetAuthoring: allowsWidgetAuthoring,
            onWidgetInteractionChanged: onWidgetInteractionChanged,
            onWidgetDisplayFrameChanged: widgetDisplayFrameCallback,
            onMathInputRequested: onWidgetMathInputRequested,
            onImageInsertionRequested: onWidgetImageInsertionRequested,
            showsTeacherDemoWebApplets: showsTeacherDemoWebApplets
        )

        if let widgetOverlayController {
            widgetOverlayController.rootView = rootView
        } else {
            let controller = UIHostingController(rootView: rootView)
            controller.view.backgroundColor = .clear
            controller.view.frame = widgetObjectsView.bounds
            controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            widgetObjectsView.addSubview(controller.view)
            widgetOverlayController = controller
        }
    }

    func updateWidgetObjectFrame(using canvas: PKCanvasView) {
        guard let widgetOverlayController, let widgetObjectsBinding else { return }
        let viewport = WidgetCanvasViewport(
            zoomScale: canvas.zoomScale,
            contentOffset: canvas.contentOffset,
            canvasOrigin: PencilKitCanvasGeometry.drawingOriginOffset
        )
        let renderableWidgets = widgetObjectsBinding.wrappedValue.filter { widget in
            showsTeacherDemoWebApplets || widget.builtInInteractiveKind?.isTeacherDemoWebApplet != true
        }
        let interactiveFrames = renderableWidgets.map { widget in
            widget.isPinnedToCanvas
                ? viewport.pinnedDisplayFrame(for: widget.frame)
                : viewport.displayFrame(for: widget.frame)
        }
        let resizeHandleFrames = renderableWidgets
            .filter { !$0.isPinnedToCanvas }
            .map { Self.resizeHandleFrame(for: viewport.displayFrame(for: $0.frame)) }
        updateWidgetInteractiveFrames(interactiveFrames)
        updateWidgetResizeHandleFrames(resizeHandleFrames)
        widgetOverlayController.rootView = WidgetCanvasOverlayView(
            widgets: widgetObjectsBinding,
            viewport: viewport,
            canvasIdentity: widgetCanvasIdentity,
            widgetAssetBaseURL: widgetAssetBaseURL,
            scoreSheet: widgetScoreSheet,
            onEditWidget: onEditWidget,
            allowsWidgetAuthoring: allowsWidgetAuthoring,
            onWidgetInteractionChanged: onWidgetInteractionChanged,
            onWidgetDisplayFrameChanged: widgetDisplayFrameCallback,
            onMathInputRequested: onWidgetMathInputRequested,
            onImageInsertionRequested: onWidgetImageInsertionRequested,
            showsTeacherDemoWebApplets: showsTeacherDemoWebApplets
        )
    }

    func updateCoverObjectFrame(using canvas: PKCanvasView) {
        coverObjectsView.updateViewport(
            zoomScale: canvas.zoomScale,
            contentOffset: canvas.contentOffset,
            canvasOrigin: PencilKitCanvasGeometry.drawingOriginOffset
        )
    }

    func containsWidget(atHostPoint point: CGPoint) -> Bool {
        let widgetPoint = convert(point, to: widgetObjectsView)
        return widgetObjectsView.containsInteractiveFrame(at: widgetPoint)
    }

    private func updateWidgetInteractiveFrames(_ frames: [CGRect]) {
        widgetInteractiveFrames = frames
        for (id, frame) in activeWidgetDisplayFrames where frames.contains(where: { $0.isApproximatelyEqual(to: frame) }) {
            activeWidgetDisplayFrames[id] = nil
        }
        refreshWidgetInteractionExclusions()
    }

    private func updateWidgetResizeHandleFrames(_ frames: [CGRect]) {
        widgetResizeHandleFrames = frames
        refreshWidgetInteractionExclusions()
    }

    private func updateActiveWidgetDisplayFrame(id: WidgetObject.ID, frame: CGRect?) {
        activeWidgetDisplayFrames[id] = frame
        refreshWidgetInteractionExclusions()
    }

    private func refreshWidgetInteractionExclusions() {
        let activeFrames = Array(activeWidgetDisplayFrames.values)
        let frames = widgetInteractiveFrames + activeFrames
        let resizeHandleFrames = widgetResizeHandleFrames + activeFrames.map(Self.resizeHandleFrame(for:))
        widgetObjectsView.interactiveFrames = frames
        widgetObjectsView.resizeHandleFrames = resizeHandleFrames
        regionSelectionOverlayView.excludedInteractiveFrames = frames + resizeHandleFrames
    }

    private static func resizeHandleFrame(for widgetFrame: CGRect) -> CGRect {
        let hitSize: CGFloat = 72
        return CGRect(
            x: widgetFrame.maxX - hitSize,
            y: widgetFrame.maxY - hitSize,
            width: hitSize + 18,
            height: hitSize + 18
        )
    }
}

private extension CGRect {
    func isApproximatelyEqual(to other: CGRect, tolerance: CGFloat = 1) -> Bool {
        abs(minX - other.minX) <= tolerance
            && abs(minY - other.minY) <= tolerance
            && abs(width - other.width) <= tolerance
            && abs(height - other.height) <= tolerance
    }
}

private final class CanvasCoverObjectsView: UIView {
    var onSelect: ((CanvasCoverObject.ID) -> Void)?
    var onToggleReveal: ((CanvasCoverObject.ID) -> Void)?
    var onDelete: ((CanvasCoverObject.ID) -> Void)?
    var onDuplicate: ((CanvasCoverObject.ID) -> Void)?
    var onAlphaChange: ((CanvasCoverObject.ID, CGFloat) -> Void)?
    var onColorChange: ((CanvasCoverObject.ID, CGFloat, CGFloat, CGFloat) -> Void)?
    var onLockToggle: ((CanvasCoverObject.ID) -> Void)?
    var onMove: ((CanvasCoverObject.ID, CGPoint) -> Void)?
    var onResize: ((CanvasCoverObject.ID, CGPoint) -> Void)?
    var onInteractionChanged: ((Bool) -> Void)?
    var showsControls = true {
        didSet {
            guard showsControls != oldValue else { return }
            selectedCoverID = nil
            syncControlViews()
        }
    }
    private var coverObjects: [CanvasCoverObject] = []
    private var zoomScale: CGFloat = 1
    private var contentOffset: CGPoint = .zero
    private var canvasOrigin: CGPoint = .zero
    private var selectedCoverID: CanvasCoverObject.ID?
    var hasSelection: Bool { selectedCoverID != nil }
    private var controlViews: [CanvasCoverObject.ID: CanvasCoverControlView] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(_ coverObjects: [CanvasCoverObject]) {
        guard self.coverObjects != coverObjects else { return }
        self.coverObjects = coverObjects
        syncControlViews()
        setNeedsDisplay()
    }

    func updateViewport(zoomScale: CGFloat, contentOffset: CGPoint, canvasOrigin: CGPoint) {
        self.zoomScale = zoomScale
        self.contentOffset = contentOffset
        self.canvasOrigin = canvasOrigin
        syncControlViews()
        setNeedsDisplay()
    }

    func clearSelection() {
        guard selectedCoverID != nil else { return }
        selectedCoverID = nil
        syncControlViews()
    }

    private func selectCover(_ id: CanvasCoverObject.ID) {
        selectedCoverID = id
        syncControlViews()
        onSelect?(id)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hitView = super.hitTest(point, with: event)
        return hitView === self ? nil : hitView
    }

    override func draw(_ rect: CGRect) {
        UIColor.clear.setFill()
        UIRectFill(rect)
        // Teacher sees semi-transparent masks; students/non-interactive see fully opaque masks.
        let fillAlpha: CGFloat = showsControls ? 0.5 : 1.0
        for object in coverObjects {
            guard object.points.count >= 2 else { continue }

            if !object.isRevealed {
                let path = UIBezierPath()
                path.move(to: screenPoint(object.points[0]))
                for point in object.points.dropFirst() {
                    path.addLine(to: screenPoint(point))
                }
                path.close()
                UIColor(red: object.red, green: object.green, blue: object.blue, alpha: fillAlpha).setFill()
                path.fill()
            }

            // Teacher always sees the red indicator bar — even after revealing — so
            // they know a mask is still present on the slide.
            if showsControls {
                let box = object.boundingBox
                let topLeft = screenPoint(CGPoint(x: box.minX, y: box.minY))
                let topRight = screenPoint(CGPoint(x: box.maxX, y: box.minY))
                let headerRect = CGRect(x: topLeft.x, y: topLeft.y, width: topRight.x - topLeft.x, height: 10)
                UIColor.systemRed.setFill()
                UIRectFill(headerRect)
            }
        }
    }

    private func syncControlViews() {
        guard showsControls else {
            for (_, view) in controlViews {
                view.removeFromSuperview()
            }
            controlViews.removeAll()
            return
        }

        let activeIDs = Set(coverObjects.map(\.id))
        for (id, view) in controlViews where !activeIDs.contains(id) {
            view.removeFromSuperview()
            controlViews[id] = nil
        }

        for object in coverObjects {
            let controlView = controlViews[object.id] ?? CanvasCoverControlView()
            if controlViews[object.id] == nil {
                controlView.onSelect = { [weak self] id in
                    self?.selectCover(id)
                }
                controlView.onToggleReveal = { [weak self] id in self?.onToggleReveal?(id) }
                controlView.onDelete = { [weak self] id in self?.onDelete?(id) }
                controlView.onDuplicate = { [weak self] id in self?.onDuplicate?(id) }
                controlView.onAlphaChange = { [weak self] id, alpha in self?.onAlphaChange?(id, alpha) }
                controlView.onColorChange = { [weak self] id, r, g, b in self?.onColorChange?(id, r, g, b) }
                controlView.onLockToggle = { [weak self] id in self?.onLockToggle?(id) }
                controlView.onMove = { [weak self] id, displayDelta in
                    guard let self else { return }
                    self.selectCover(id)
                    self.onMove?(id, self.sourceDelta(fromDisplayDelta: displayDelta))
                }
                controlView.onResize = { [weak self] id, displayDelta in
                    guard let self else { return }
                    self.selectCover(id)
                    self.onResize?(id, self.sourceDelta(fromDisplayDelta: displayDelta))
                }
                controlView.onInteractionChanged = { [weak self] isInteracting in
                    self?.onInteractionChanged?(isInteracting)
                }
                addSubview(controlView)
                controlViews[object.id] = controlView
            }
            controlView.configure(id: object.id, cover: object, isSelected: object.id == selectedCoverID)
            controlView.frame = displayFrame(for: object.boundingBox)
        }
    }

    private func displayFrame(for sourceRect: CGRect) -> CGRect {
        guard !sourceRect.isNull else { return .zero }
        let minPoint = screenPoint(CGPoint(x: sourceRect.minX, y: sourceRect.minY))
        let maxPoint = screenPoint(CGPoint(x: sourceRect.maxX, y: sourceRect.maxY))
        return CGRect(
            x: min(minPoint.x, maxPoint.x),
            y: min(minPoint.y, maxPoint.y),
            width: max(abs(maxPoint.x - minPoint.x), CanvasCoverControlView.minimumWidth),
            height: max(abs(maxPoint.y - minPoint.y), CanvasCoverControlView.minimumHeight)
        )
    }

    private func sourceDelta(fromDisplayDelta delta: CGPoint) -> CGPoint {
        CGPoint(
            x: delta.x / max(zoomScale, 0.001),
            y: delta.y / max(zoomScale, 0.001)
        )
    }

    private func screenPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(
            x: (canvasOrigin.x + point.x) * zoomScale - contentOffset.x,
            y: (canvasOrigin.y + point.y) * zoomScale - contentOffset.y
        )
    }
}

private final class CanvasCoverControlView: UIView {
    static let minimumWidth: CGFloat = 60
    static let minimumHeight: CGFloat = 40
    private static let hudHeight: CGFloat = 48
    private static let buttonSize: CGFloat = 34
    private static let resizeHandleSize: CGFloat = 14

    var onSelect: ((CanvasCoverObject.ID) -> Void)?
    var onToggleReveal: ((CanvasCoverObject.ID) -> Void)?
    var onDelete: ((CanvasCoverObject.ID) -> Void)?
    var onDuplicate: ((CanvasCoverObject.ID) -> Void)?
    var onAlphaChange: ((CanvasCoverObject.ID, CGFloat) -> Void)?
    var onColorChange: ((CanvasCoverObject.ID, CGFloat, CGFloat, CGFloat) -> Void)?
    var onLockToggle: ((CanvasCoverObject.ID) -> Void)?
    var onMove: ((CanvasCoverObject.ID, CGPoint) -> Void)?
    var onResize: ((CanvasCoverObject.ID, CGPoint) -> Void)?
    var onInteractionChanged: ((Bool) -> Void)?

    private var coverID: CanvasCoverObject.ID?
    private var isLocked = false

    // Floating HUD styled to match FloatingActionHUD
    private let hudView = UIView()
    private let revealButton = UIButton()
    private let duplicateButton = UIButton()
    private let colorWell = UIColorWell()
    private let lockButton = UIButton()
    private let deleteButton = UIButton()
    private let separators: [UIView] = (0..<4).map { _ in
        let v = UIView()
        v.backgroundColor = UIColor.black.withAlphaComponent(0.12)
        return v
    }
    private let resizeHandleView = UIView()
    private var bodyPanRecognizer = UIPanGestureRecognizer()
    private var resizePanRecognizer = UIPanGestureRecognizer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = false

        // HUD container — matches FloatingActionHUD gradient/border/shadow style
        hudView.backgroundColor = UIColor(red: 0.90, green: 0.95, blue: 1.0, alpha: 0.97)
        hudView.layer.cornerRadius = 18
        hudView.layer.cornerCurve = .continuous
        hudView.layer.borderColor = UIColor.white.withAlphaComponent(0.72).cgColor
        hudView.layer.borderWidth = 1
        hudView.layer.shadowColor = UIColor.black.cgColor
        hudView.layer.shadowOpacity = 0.24
        hudView.layer.shadowRadius = 12
        hudView.layer.shadowOffset = CGSize(width: 0, height: 6)
        hudView.isHidden = true
        addSubview(hudView)

        let symCfg = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        let eyeCfg = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        setupCircleButton(revealButton, image: "eye.slash", tint: .systemBlue, symConfig: eyeCfg, action: #selector(tapToggleReveal))
        setupCircleButton(duplicateButton, image: "doc.on.doc", tint: .label, symConfig: symCfg, action: #selector(tapDuplicate))
        setupCircleButton(lockButton, image: "lock.open", tint: .systemGreen, symConfig: symCfg, action: #selector(tapLockToggle))
        setupCircleButton(deleteButton, image: "trash", tint: .systemRed, symConfig: symCfg, action: #selector(tapDelete))

        colorWell.supportsAlpha = false
        colorWell.addTarget(self, action: #selector(colorWellChanged), for: .valueChanged)

        [revealButton, duplicateButton, colorWell, lockButton, deleteButton].forEach { hudView.addSubview($0) }
        separators.forEach { hudView.addSubview($0) }

        resizeHandleView.backgroundColor = UIColor.white.withAlphaComponent(0.9)
        resizeHandleView.layer.cornerRadius = 3
        resizeHandleView.layer.borderColor = UIColor.systemGray3.cgColor
        resizeHandleView.layer.borderWidth = 1
        addSubview(resizeHandleView)

        resizePanRecognizer.cancelsTouchesInView = true
        resizePanRecognizer.addTarget(self, action: #selector(handleResizePan(_:)))
        resizeHandleView.addGestureRecognizer(resizePanRecognizer)

        bodyPanRecognizer.cancelsTouchesInView = false
        bodyPanRecognizer.addTarget(self, action: #selector(handleBodyPan(_:)))
        addGestureRecognizer(bodyPanRecognizer)

        let bodyTap = UITapGestureRecognizer(target: self, action: #selector(tapSelect))
        bodyTap.cancelsTouchesInView = false
        addGestureRecognizer(bodyTap)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupCircleButton(_ button: UIButton, image: String, tint: UIColor, symConfig: UIImage.SymbolConfiguration, action: Selector) {
        var cfg = UIButton.Configuration.filled()
        cfg.image = UIImage(systemName: image, withConfiguration: symConfig)
        cfg.baseBackgroundColor = UIColor(red: 0.84, green: 0.90, blue: 0.96, alpha: 0.96)
        cfg.baseForegroundColor = tint
        cfg.background.cornerRadius = Self.buttonSize / 2
        cfg.background.strokeColor = UIColor.white.withAlphaComponent(0.72)
        cfg.background.strokeWidth = 1
        cfg.contentInsets = .zero
        button.configuration = cfg
        button.addTarget(self, action: action, for: .touchUpInside)
        button.configurationUpdateHandler = { btn in btn.alpha = btn.isEnabled ? 1.0 : 0.38 }
    }

    func configure(id: CanvasCoverObject.ID, cover: CanvasCoverObject, isSelected: Bool) {
        coverID = id
        isLocked = cover.isLocked
        hudView.isHidden = !isSelected
        resizeHandleView.isHidden = !isSelected || cover.isLocked

        let symCfg = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        let eyeCfg = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)

        var revealCfg = revealButton.configuration ?? UIButton.Configuration.filled()
        revealCfg.image = UIImage(systemName: cover.isRevealed ? "eye" : "eye.slash", withConfiguration: eyeCfg)
        revealCfg.baseForegroundColor = .systemBlue
        revealButton.configuration = revealCfg

        var lockCfg = lockButton.configuration ?? UIButton.Configuration.filled()
        lockCfg.image = UIImage(systemName: cover.isLocked ? "lock.fill" : "lock.open", withConfiguration: symCfg)
        lockCfg.baseForegroundColor = cover.isLocked ? .systemRed : .systemGreen
        lockButton.configuration = lockCfg

        colorWell.selectedColor = UIColor(red: cover.red, green: cover.green, blue: cover.blue, alpha: 1)

        deleteButton.isEnabled = !cover.isLocked
        bodyPanRecognizer.isEnabled = !cover.isLocked
        resizePanRecognizer.isEnabled = !cover.isLocked
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = Self.hudHeight
        let padding: CGFloat = 7
        let buttonW = Self.buttonSize
        let colorW: CGFloat = 30
        let totalW = buttonW * 4 + colorW + 10 + padding * 2 + 4
        let hudX = (bounds.width - totalW) / 2
        hudView.frame = CGRect(x: hudX, y: -h - 8, width: totalW, height: h)

        func sep(_ x: CGFloat) -> CGRect { CGRect(x: x, y: 8, width: 1, height: h - 16) }
        let midY = h / 2
        var x = padding
        revealButton.frame = CGRect(x: x, y: midY - buttonW / 2, width: buttonW, height: buttonW); x += buttonW
        separators[0].frame = sep(x); x += 1
        duplicateButton.frame = CGRect(x: x, y: midY - buttonW / 2, width: buttonW, height: buttonW); x += buttonW
        separators[1].frame = sep(x); x += 1
        colorWell.frame = CGRect(x: x + 5, y: midY - 15, width: colorW, height: 30); x += colorW + 10
        separators[2].frame = sep(x); x += 1
        lockButton.frame = CGRect(x: x, y: midY - buttonW / 2, width: buttonW, height: buttonW); x += buttonW
        separators[3].frame = sep(x); x += 1
        deleteButton.frame = CGRect(x: x, y: midY - buttonW / 2, width: buttonW, height: buttonW)

        resizeHandleView.frame = CGRect(
            x: bounds.maxX - Self.resizeHandleSize - 2,
            y: bounds.maxY - Self.resizeHandleSize - 2,
            width: Self.resizeHandleSize,
            height: Self.resizeHandleSize
        )
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if !hudView.isHidden {
            let hp = convert(point, to: hudView)
            if hudView.bounds.contains(hp), let hit = hudView.hitTest(hp, with: event) {
                return hit
            }
        }
        if !resizeHandleView.isHidden {
            let rp = convert(point, to: resizeHandleView)
            if resizeHandleView.bounds.insetBy(dx: -12, dy: -12).contains(rp) {
                return resizeHandleView
            }
        }
        guard bounds.contains(point) else { return nil }
        if event?.allTouches?.first?.type == .pencil { return nil }
        return self
    }

    @objc private func tapSelect() {
        guard let coverID else { return }
        onSelect?(coverID)
    }

    @objc private func tapToggleReveal() {
        guard let coverID else { return }
        onSelect?(coverID)
        onToggleReveal?(coverID)
    }

    @objc private func tapDelete() {
        guard let coverID else { return }
        onDelete?(coverID)
    }

    @objc private func tapDuplicate() {
        guard let coverID else { return }
        onDuplicate?(coverID)
    }

    @objc private func tapLockToggle() {
        guard let coverID else { return }
        onLockToggle?(coverID)
    }

    @objc private func colorWellChanged(_ well: UIColorWell) {
        guard let coverID, let color = well.selectedColor else { return }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        onColorChange?(coverID, r, g, b)
    }

    @objc private func handleBodyPan(_ recognizer: UIPanGestureRecognizer) {
        guard let coverID else { return }
        if recognizer.state == .began {
            onSelect?(coverID)
            onInteractionChanged?(true)
        }
        let isEnding = recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed
        let translation = recognizer.translation(in: self)
        if translation != .zero {
            onMove?(coverID, translation)
            recognizer.setTranslation(.zero, in: self)
        }
        if isEnding {
            onInteractionChanged?(false)
        }
    }

    @objc private func handleResizePan(_ recognizer: UIPanGestureRecognizer) {
        guard let coverID else { return }
        if recognizer.state == .began {
            onSelect?(coverID)
            onInteractionChanged?(true)
        }
        let isEnding = recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed
        let translation = recognizer.translation(in: self)
        if translation != .zero {
            onResize?(coverID, translation)
            recognizer.setTranslation(.zero, in: self)
        }
        if isEnding {
            onInteractionChanged?(false)
        }
    }
}

private final class CanvasTextPlacementOverlayView: UIView {
    var acceptsTextPlacement = false {
        didSet {
            isUserInteractionEnabled = acceptsTextPlacement
            MBDiagnosticLogger.emit("Overlay", "textPlacement=\(acceptsTextPlacement)")
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        acceptsTextPlacement && super.point(inside: point, with: event)
    }
}

private final class CanvasEdgeBoundaryView: UIView {
    var usableCanvasFrame: CGRect? {
        didSet {
            guard usableCanvasFrame != oldValue else { return }
            setNeedsDisplay()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ rect: CGRect) {
        guard let usableCanvasFrame,
              usableCanvasFrame.intersects(bounds.insetBy(dx: -12, dy: -12)),
              let context = UIGraphicsGetCurrentContext() else {
            return
        }

        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: 5),
            blur: 12,
            color: PencilKitCanvasGeometry.paperShadowColor.cgColor
        )
        context.setFillColor(PencilKitCanvasGeometry.boardSurfaceColor.cgColor)
        context.fill(usableCanvasFrame)
        context.restoreGState()

        context.saveGState()
        context.setLineJoin(.round)
        context.setLineCap(.round)
        context.setShadow(
            offset: .zero,
            blur: 4,
            color: PencilKitCanvasGeometry.canvasEdgeColor.withAlphaComponent(0.16).cgColor
        )
        context.setStrokeColor(PencilKitCanvasGeometry.canvasEdgeColor.cgColor)
        context.setLineWidth(4)
        context.stroke(usableCanvasFrame.insetBy(dx: 2, dy: 2))
        context.restoreGState()

        context.saveGState()
        context.setStrokeColor(PencilKitCanvasGeometry.canvasEdgeColor.withAlphaComponent(0.38).cgColor)
        context.setLineWidth(1)
        context.stroke(usableCanvasFrame.insetBy(dx: 6, dy: 6))
        context.restoreGState()
    }
}

private final class CanvasRegionSelectionOverlayView: UIView {
    enum Mode {
        case lasso
        case marquee
    }

    var acceptsRegionSelectionInput = false {
        didSet {
            isUserInteractionEnabled = acceptsRegionSelectionInput
            MBDiagnosticLogger.emit("Overlay", "regionSelection=\(acceptsRegionSelectionInput)")
        }
    }
    var excludedInteractiveFrames: [CGRect] = []

    private var mode: Mode = .marquee
    private var points: [CGPoint] = []
    private var marqueeStart: CGPoint?
    private var marqueeEnd: CGPoint?
    private var selectedRects: [CGRect] = []
    private var selectedPivot: CGPoint?
    private var selectedGroupCorners: [CGPoint] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard acceptsRegionSelectionInput,
              super.point(inside: point, with: event) else {
            return false
        }
        return !excludedInteractiveFrames.contains { frame in
            frame.insetBy(dx: -8, dy: -8).contains(point)
        }
    }

    func begin(at point: CGPoint, mode: Mode) {
        self.mode = mode
        points = [point]
        marqueeStart = point
        marqueeEnd = point
        selectedRects = []
        selectedPivot = nil
        selectedGroupCorners = []
        setNeedsDisplay()
    }

    func updateSelectedRects(_ rects: [CGRect], pivot: CGPoint? = nil, groupCorners: [CGPoint] = []) {
        selectedRects = rects
        selectedPivot = pivot
        selectedGroupCorners = groupCorners
        setNeedsDisplay()
    }

    func update(to point: CGPoint) {
        switch mode {
        case .lasso:
            points.append(point)
        case .marquee:
            marqueeEnd = point
        }
        setNeedsDisplay()
    }

    func update(with newPoints: [CGPoint]) {
        guard !newPoints.isEmpty else { return }
        switch mode {
        case .lasso:
            points.append(contentsOf: newPoints)
        case .marquee:
            marqueeEnd = newPoints.last
        }
        setNeedsDisplay()
    }

    func clear() {
        points = []
        marqueeStart = nil
        marqueeEnd = nil
        selectedRects = []
        selectedPivot = nil
        selectedGroupCorners = []
        setNeedsDisplay()
    }

    func finishSelectionShape() {
        points = []
        marqueeStart = nil
        marqueeEnd = nil
        setNeedsDisplay()
    }

    func closeLasso() {
        guard mode == .lasso,
              let first = points.first,
              let last = points.last,
              hypot(last.x - first.x, last.y - first.y) > 1 else {
            return
        }
        points.append(first)
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }

        context.saveGState()
        UIColor.systemBlue.withAlphaComponent(0.14).setFill()
        UIColor.systemBlue.withAlphaComponent(0.95).setStroke()
        context.setLineWidth(2)
        context.setLineDash(phase: 0, lengths: [8, 5])

        switch mode {
        case .lasso:
            if points.count > 1 {
                let path = UIBezierPath()
                path.move(to: points[0])
                for point in points.dropFirst() {
                    path.addLine(to: point)
                }
                if points.count > 2, points.first == points.last {
                    path.close()
                    path.fill()
                }
                path.stroke()
            }
        case .marquee:
            if let marqueeStart, let marqueeEnd {
                let selectionRect = CGRect(
                    x: min(marqueeStart.x, marqueeEnd.x),
                    y: min(marqueeStart.y, marqueeEnd.y),
                    width: abs(marqueeEnd.x - marqueeStart.x),
                    height: abs(marqueeEnd.y - marqueeStart.y)
                )
                UIBezierPath(roundedRect: selectionRect, cornerRadius: 6).fill()
                UIBezierPath(roundedRect: selectionRect, cornerRadius: 6).stroke()
            }
        }

        context.setLineDash(phase: 0, lengths: [])
        UIColor.systemBlue.withAlphaComponent(0.95).setStroke()
        context.setLineWidth(2)
        context.setLineDash(phase: 0, lengths: [8, 5])
        let drawableSelectedRects = selectedRects.filter { !$0.isNull && !$0.isEmpty }
        for rect in drawableSelectedRects {
            let highlight = rect.insetBy(dx: -4, dy: -4)
            let path = UIBezierPath(roundedRect: highlight, cornerRadius: 7)
            path.stroke()
        }
        if !drawableSelectedRects.isEmpty {
            let groupRect = drawableSelectedRects
                .dropFirst()
                .reduce(drawableSelectedRects[0]) { $0.union($1) }
                .insetBy(dx: -10, dy: -10)
            let groupCorners = selectedGroupCorners.count == 4 ? selectedGroupCorners : [
                CGPoint(x: groupRect.minX, y: groupRect.minY),
                CGPoint(x: groupRect.maxX, y: groupRect.minY),
                CGPoint(x: groupRect.maxX, y: groupRect.maxY),
                CGPoint(x: groupRect.minX, y: groupRect.maxY)
            ]
            UIColor.systemBlue.withAlphaComponent(0.98).setStroke()
            context.setLineWidth(4)
            context.setLineDash(phase: 0, lengths: [])
            let groupPath = UIBezierPath()
            groupPath.move(to: groupCorners[0])
            groupPath.addLine(to: groupCorners[1])
            groupPath.addLine(to: groupCorners[2])
            groupPath.addLine(to: groupCorners[3])
            groupPath.close()
            groupPath.stroke()

            let topCenter = CGPoint(
                x: (groupCorners[0].x + groupCorners[1].x) / 2,
                y: (groupCorners[0].y + groupCorners[1].y) / 2
            )
            let bottomCenter = CGPoint(
                x: (groupCorners[2].x + groupCorners[3].x) / 2,
                y: (groupCorners[2].y + groupCorners[3].y) / 2
            )
            let height = max(hypot(bottomCenter.x - topCenter.x, bottomCenter.y - topCenter.y), 1)
            let outward = CGPoint(
                x: (topCenter.x - bottomCenter.x) / height,
                y: (topCenter.y - bottomCenter.y) / height
            )
            let knob = CGPoint(x: topCenter.x + outward.x * 34, y: topCenter.y + outward.y * 34)
            let stem = UIBezierPath()
            stem.move(to: topCenter)
            stem.addLine(to: knob)
            stem.lineWidth = 2
            UIColor.systemBlue.setStroke()
            stem.stroke()

            let knobRect = CGRect(x: knob.x - 9, y: knob.y - 9, width: 18, height: 18)
            UIColor.white.setFill()
            UIBezierPath(ovalIn: knobRect).fill()
            let knobPath = UIBezierPath(ovalIn: knobRect)
            knobPath.lineWidth = 2
            UIColor.systemBlue.setStroke()
            knobPath.stroke()

            let pivot = selectedPivot ?? CGPoint(x: groupRect.midX, y: groupRect.midY)
            let pivotRect = CGRect(x: pivot.x - 6, y: pivot.y - 6, width: 12, height: 12)
            UIColor.systemGreen.setFill()
            UIBezierPath(ovalIn: pivotRect).fill()
            let pivotPath = UIBezierPath(ovalIn: pivotRect)
            pivotPath.lineWidth = 2
            UIColor.white.setStroke()
            pivotPath.stroke()

            let handleSize: CGFloat = 18
            let resizePoint = groupCorners[2]
            let handleRect = CGRect(
                x: resizePoint.x - handleSize / 2,
                y: resizePoint.y - handleSize / 2,
                width: handleSize,
                height: handleSize
            )
            UIColor.white.setFill()
            let handlePath = UIBezierPath(roundedRect: handleRect, cornerRadius: 5)
            handlePath.fill()
            handlePath.lineWidth = 2
            UIColor.systemBlue.setStroke()
            handlePath.stroke()
        }

        context.restoreGState()
    }
}

private extension CanvasRegionSelectionOverlayView.Mode {
    init(_ mode: CanvasToolCommand.SelectionMode) {
        switch mode {
        case .tap:
            self = .marquee
        case .lasso:
            self = .lasso
        case .marquee:
            self = .marquee
        }
    }
}

private final class CanvasLaserOverlayView: UIView {
    private static let pointerLifetime: TimeInterval = 0.14

    private var stroke: CanvasLiveStroke?
    private var displayLink: CADisplayLink?
    var acceptsLaserInput = false {
        didSet {
            isUserInteractionEnabled = acceptsLaserInput
            MBDiagnosticLogger.emit("Overlay", "laser=\(acceptsLaserInput)")
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(stroke: CanvasLiveStroke?) {
        self.stroke = stroke
        if stroke?.isTransient == true {
            startDisplayLink()
        } else {
            stopDisplayLink()
        }
        setNeedsDisplay()
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        acceptsLaserInput && super.point(inside: point, with: event)
    }

    override func draw(_ rect: CGRect) {
        guard let stroke,
              let context = UIGraphicsGetCurrentContext(),
              !stroke.points.isEmpty else {
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let visibleSamples = visibleLaserSamples(for: stroke, now: now)
        guard let lastVisibleSample = visibleSamples.last else {
            DispatchQueue.main.async { [weak self] in
                self?.update(stroke: nil)
            }
            return
        }

        let color = stroke.color.uiColor
        context.saveGState()

        switch stroke.kind {
        case .laserDot:
            let diameter = max(stroke.lineWidth, 3)
            let alpha = laserAlpha(for: lastVisibleSample, in: stroke, now: now, maximum: 1)
            let dotRect = CGRect(
                x: lastVisibleSample.location.x - diameter / 2,
                y: lastVisibleSample.location.y - diameter / 2,
                width: diameter,
                height: diameter
            )
            drawLaserDot(in: context, rect: dotRect, color: color, alpha: alpha)

        case .laserTrail:
            guard visibleSamples.count > 1 else {
                let diameter = max(stroke.lineWidth, 3)
                let alpha = laserAlpha(for: lastVisibleSample, in: stroke, now: now, maximum: 1)
                drawLaserDot(in: context, rect: CGRect(
                    x: lastVisibleSample.location.x - diameter / 2,
                    y: lastVisibleSample.location.y - diameter / 2,
                    width: diameter,
                    height: diameter
                ), color: color, alpha: alpha)
                context.restoreGState()
                return
            }

            for pair in zip(visibleSamples, visibleSamples.dropFirst()) {
                let alpha = laserAlpha(for: pair.1, in: stroke, now: now, maximum: 1)
                let path = UIBezierPath()
                path.move(to: pair.0.location)
                path.addLine(to: pair.1.location)
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                drawLaserPath(path, baseWidth: stroke.lineWidth, color: color, alpha: alpha)
            }

        case .ink:
            break
        }

        context.restoreGState()
    }

    private func drawLaserDot(in context: CGContext, rect: CGRect, color: UIColor, alpha: CGFloat) {
        let blurWidth = max(rect.width, 3)
        let whiteBloomRect = rect.insetBy(dx: rect.width * 0.18, dy: rect.height * 0.18)
        let colorCoreRect = rect.insetBy(dx: rect.width * 0.30, dy: rect.height * 0.30)
        let hotRect = rect.insetBy(dx: rect.width * 0.43, dy: rect.height * 0.43)

        context.saveGState()
        context.setShadow(offset: .zero, blur: blurWidth * 3, color: color.withAlphaComponent(alpha * 0.55).cgColor)
        color.withAlphaComponent(alpha * 0.24).setFill()
        context.fillEllipse(in: rect)
        context.restoreGState()

        context.saveGState()
        context.setShadow(offset: .zero, blur: blurWidth, color: color.withAlphaComponent(alpha * 0.85).cgColor)
        color.withAlphaComponent(alpha * 0.7).setFill()
        context.fillEllipse(in: rect)
        context.restoreGState()

        context.saveGState()
        context.setBlendMode(.screen)
        color.withAlphaComponent(alpha).setFill()
        context.fillEllipse(in: rect)
        UIColor.white.withAlphaComponent(alpha * 0.38).setFill()
        context.fillEllipse(in: whiteBloomRect)
        color.withAlphaComponent(alpha * 0.92).setFill()
        context.fillEllipse(in: colorCoreRect)
        UIColor.white.withAlphaComponent(alpha * 0.72).setFill()
        context.fillEllipse(in: hotRect)
        color.withAlphaComponent(alpha * 0.45).setFill()
        context.fillEllipse(in: hotRect.insetBy(dx: -rect.width * 0.04, dy: -rect.height * 0.04))
        context.restoreGState()
    }

    private func drawLaserPath(_ path: UIBezierPath, baseWidth: CGFloat, color: UIColor, alpha: CGFloat) {
        let beamWidth = max(baseWidth, 3)

        path.lineWidth = max(beamWidth * 1.65, 6)
        color.withAlphaComponent(alpha * 0.30).setStroke()
        path.stroke(with: .normal, alpha: 1)

        guard let context = UIGraphicsGetCurrentContext() else { return }

        context.saveGState()
        context.setShadow(offset: .zero, blur: beamWidth * 3, color: color.withAlphaComponent(alpha * 0.55).cgColor)
        path.lineWidth = max(beamWidth * 0.95, 4)
        color.withAlphaComponent(alpha * 0.25).setStroke()
        path.stroke()
        context.restoreGState()

        context.saveGState()
        context.setShadow(offset: .zero, blur: beamWidth, color: color.withAlphaComponent(alpha * 0.9).cgColor)
        path.lineWidth = max(beamWidth * 0.72, 3)
        color.withAlphaComponent(alpha * 0.75).setStroke()
        path.stroke()
        context.restoreGState()

        context.saveGState()
        context.setBlendMode(.screen)
        path.lineWidth = max(beamWidth * 0.46, 2)
        color.withAlphaComponent(alpha).setStroke()
        path.stroke()
        path.lineWidth = max(beamWidth * 0.28, 1.5)
        UIColor.white.withAlphaComponent(alpha * 0.38).setStroke()
        path.stroke()
        path.lineWidth = max(beamWidth * 0.22, 1.5)
        color.withAlphaComponent(alpha * 0.86).setStroke()
        path.stroke()
        path.lineWidth = max(beamWidth * 0.10, 1)
        UIColor.white.withAlphaComponent(alpha * 0.68).setStroke()
        path.stroke()
        context.restoreGState()
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(displayLinkDidTick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func displayLinkDidTick() {
        setNeedsDisplay()
    }

    private func visibleLaserSamples(for stroke: CanvasLiveStroke, now: TimeInterval) -> [CanvasLiveStrokePoint] {
        let lifetime = effectiveLifetime(for: stroke)
        let liveSamples = stroke.samples.filter { sample in
            now - sample.timestamp <= lifetime
        }

        switch stroke.kind {
        case .laserDot:
            return liveSamples.last.map { [$0] } ?? []
        case .laserTrail:
            return stroke.displayDuration <= 0
                ? liveSamples.last.map { [$0] } ?? []
                : liveSamples
        case .ink:
            return []
        }
    }

    private func laserAlpha(
        for sample: CanvasLiveStrokePoint,
        in stroke: CanvasLiveStroke,
        now: TimeInterval,
        maximum: CGFloat
    ) -> CGFloat {
        let lifetime = max(effectiveLifetime(for: stroke), 0.001)
        let progress = min(max((now - sample.timestamp) / lifetime, 0), 1)
        return maximum * CGFloat(1 - progress)
    }

    private func effectiveLifetime(for stroke: CanvasLiveStroke) -> TimeInterval {
        stroke.displayDuration <= 0 ? Self.pointerLifetime : stroke.displayDuration
    }
}

private final class PDFCanvasBackgroundView: UIView {
    private var background: CanvasBackground?
    private var page: PDFPage?
    private(set) var pageBounds: CGRect?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .white
        isOpaque = true
        contentMode = .redraw
        layer.borderColor = PencilKitCanvasGeometry.paperBorderColor.cgColor
        layer.borderWidth = 1
        layer.shadowColor = PencilKitCanvasGeometry.paperShadowColor.cgColor
        layer.shadowOpacity = 1
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 3)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(_ background: CanvasBackground?) {
        if self.background == background, page != nil {
            return
        }
        self.background = background

        guard let background,
              let pdfData = try? Data(contentsOf: background.pdfURL),
              let document = PDFDocument(data: pdfData),
              let page = document.page(at: background.pageIndex) else {
            self.page = nil
            pageBounds = nil
            setNeedsDisplay()
            return
        }

        self.page = page
        self.pageBounds = page.bounds(for: .mediaBox)
        layer.shadowPath = UIBezierPath(rect: bounds).cgPath
        setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.shadowPath = UIBezierPath(rect: bounds).cgPath
    }

    override func draw(_ rect: CGRect) {
        guard let page, let pageBounds, let context = UIGraphicsGetCurrentContext() else { return }
        PDFCanvasBackgroundRenderer.draw(
            page: page,
            pageBounds: pageBounds,
            in: bounds,
            context: context
        )
    }
}

private final class CanvasImageObjectsView: UIView {
    private var imageObjects: [CanvasImageObject] = []
    private var assetDirectoryURL: URL?
    private var selectedImageObjectID: UUID?
    private var zoomScale: CGFloat = 1
    private var contentOffset: CGPoint = .zero
    private var canvasOrigin: CGPoint = .zero
    private var animationState = CanvasAnimationState()
    private var animationPlaybackState = CanvasAnimationPlaybackState()
    private var isAnimationRedrawScheduled = false
    private var imageCache: [String: UIImage] = [:]
    private static let rotationStemLength: CGFloat = 30

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        _ imageObjects: [CanvasImageObject],
        assetDirectoryURL: URL,
        selectedImageObjectID: UUID? = nil,
        animationState: CanvasAnimationState = CanvasAnimationState(),
        animationPlaybackState: CanvasAnimationPlaybackState = CanvasAnimationPlaybackState()
    ) {
        guard self.imageObjects != imageObjects
                || self.assetDirectoryURL != assetDirectoryURL
                || self.selectedImageObjectID != selectedImageObjectID
                || self.animationState != animationState
                || self.animationPlaybackState != animationPlaybackState else {
            return
        }
        self.imageObjects = imageObjects
        self.assetDirectoryURL = assetDirectoryURL
        self.selectedImageObjectID = selectedImageObjectID
        self.animationState = animationState
        self.animationPlaybackState = animationPlaybackState
        imageCache = imageCache.filter { fileName, _ in
            imageObjects.contains { $0.imageFileName == fileName }
        }
        setNeedsDisplay()
    }

    func updateViewport(zoomScale: CGFloat, contentOffset: CGPoint, canvasOrigin: CGPoint) {
        self.zoomScale = zoomScale
        self.contentOffset = contentOffset
        self.canvasOrigin = canvasOrigin
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        UIColor.clear.setFill()
        UIRectFill(rect)

        for object in imageObjects {
            guard let image = image(for: object) else { continue }
            let effect = animationState.renderEffect(
                for: CanvasAnimatedObjectRef(kind: .image, id: object.id),
                playback: animationPlaybackState
            )
            guard effect.isVisible else { continue }
            let frame = screenRect(for: object.frame)
            if let context = UIGraphicsGetCurrentContext() {
                context.saveGState()
                context.setAlpha(effect.opacity)
                let center = screenPoint(object.center)
                context.translateBy(
                    x: center.x + effect.translation.width * zoomScale,
                    y: center.y + effect.translation.height * zoomScale
                )
                context.scaleBy(x: effect.scale, y: effect.scale)
                context.rotate(by: object.rotation)
                let rotatedFrame = CGRect(
                    x: -frame.width / 2,
                    y: -frame.height / 2,
                    width: frame.width,
                    height: frame.height
                )
                image.draw(in: rotatedFrame)
                context.restoreGState()
            } else {
                image.draw(in: frame)
            }
            if object.id == selectedImageObjectID {
                drawSelectionFrame(for: object)
            }
        }
        scheduleAnimationRedrawIfNeeded()
    }

    private func scheduleAnimationRedrawIfNeeded() {
        guard !isAnimationRedrawScheduled,
              animationState.needsRenderTicks(for: .image, playback: animationPlaybackState) else {
            return
        }
        isAnimationRedrawScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30.0) { [weak self] in
            self?.isAnimationRedrawScheduled = false
            self?.setNeedsDisplay()
        }
    }

    private func image(for object: CanvasImageObject) -> UIImage? {
        if let cached = imageCache[object.imageFileName] {
            return cached
        }
        guard let assetDirectoryURL else { return nil }
        let url = assetDirectoryURL.appendingPathComponent(object.imageFileName)
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        imageCache[object.imageFileName] = image
        return image
    }

    private func screenRect(for sourceRect: CGRect) -> CGRect {
        CGRect(
            x: (canvasOrigin.x + sourceRect.minX) * zoomScale - contentOffset.x,
            y: (canvasOrigin.y + sourceRect.minY) * zoomScale - contentOffset.y,
            width: sourceRect.width * zoomScale,
            height: sourceRect.height * zoomScale
        )
    }

    private func screenPoint(_ sourcePoint: CGPoint) -> CGPoint {
        CGPoint(
            x: (canvasOrigin.x + sourcePoint.x) * zoomScale - contentOffset.x,
            y: (canvasOrigin.y + sourcePoint.y) * zoomScale - contentOffset.y
        )
    }

    private func rotatedSourcePoint(_ point: CGPoint, object: CanvasImageObject) -> CGPoint {
        let center = object.center
        let dx = point.x - center.x
        let dy = point.y - center.y
        let cosR = cos(object.rotation)
        let sinR = sin(object.rotation)
        return CGPoint(x: center.x + dx * cosR - dy * sinR, y: center.y + dx * sinR + dy * cosR)
    }

    private func drawSelectionFrame(for object: CanvasImageObject) {
        let topLeft = screenPoint(rotatedSourcePoint(CGPoint(x: object.frame.minX, y: object.frame.minY), object: object))
        let topRight = screenPoint(rotatedSourcePoint(CGPoint(x: object.frame.maxX, y: object.frame.minY), object: object))
        let bottomRight = screenPoint(rotatedSourcePoint(CGPoint(x: object.frame.maxX, y: object.frame.maxY), object: object))
        let bottomLeft = screenPoint(rotatedSourcePoint(CGPoint(x: object.frame.minX, y: object.frame.maxY), object: object))

        let path = UIBezierPath()
        path.move(to: topLeft)
        path.addLine(to: topRight)
        path.addLine(to: bottomRight)
        path.addLine(to: bottomLeft)
        path.close()
        UIColor.systemBlue.setStroke()
        path.lineWidth = 2
        path.setLineDash([6, 4], count: 2, phase: 0)
        path.stroke()

        if object.isLocked == true {
            drawLockBadge(at: topRight)
            return
        }

        let topCenter = screenPoint(rotatedSourcePoint(CGPoint(x: object.frame.midX, y: object.frame.minY), object: object))
        let up = CGVector(dx: sin(object.rotation), dy: -cos(object.rotation))
        let knob = CGPoint(
            x: topCenter.x + up.dx * Self.rotationStemLength,
            y: topCenter.y + up.dy * Self.rotationStemLength
        )
        let stem = UIBezierPath()
        stem.move(to: topCenter)
        stem.addLine(to: knob)
        stem.lineWidth = 2
        UIColor.systemBlue.setStroke()
        stem.stroke()
        drawRotationKnob(at: knob)

        let handleSize: CGFloat = 18
        let handleRect = CGRect(
            x: bottomRight.x - handleSize / 2,
            y: bottomRight.y - handleSize / 2,
            width: handleSize,
            height: handleSize
        )
        let handlePath = UIBezierPath(roundedRect: handleRect, cornerRadius: 5)
        UIColor.white.setFill()
        handlePath.fill()
        UIColor.systemBlue.setStroke()
        handlePath.lineWidth = 2
        handlePath.stroke()
    }

    private func drawLockBadge(at point: CGPoint) {
        let badgeRect = CGRect(x: point.x - 11, y: point.y - 11, width: 22, height: 22)
        let badgePath = UIBezierPath(ovalIn: badgeRect)
        UIColor.white.setFill()
        badgePath.fill()
        UIColor.systemBlue.setStroke()
        badgePath.lineWidth = 2
        badgePath.stroke()

        if let lockImage = UIImage(systemName: "lock.fill") {
            lockImage
                .withTintColor(.systemBlue, renderingMode: .alwaysOriginal)
                .draw(in: badgeRect.insetBy(dx: 5, dy: 5))
        }
    }

    private func drawRotationKnob(at point: CGPoint) {
        let r = CGRect(x: point.x - 9, y: point.y - 9, width: 18, height: 18)
        UIColor.white.setFill()
        UIBezierPath(ovalIn: r).fill()
        UIColor.systemBlue.setStroke()
        let ring = UIBezierPath(ovalIn: r)
        ring.lineWidth = 2
        ring.stroke()
    }
}

private final class CanvasGeometryObjectsView: UIView {
    private var geometryObjects: [CanvasGeometryObject] = []
    private var selectedGeometryObjectID: UUID?
    private var resizingGeometryObjectID: UUID?
    private var zoomScale: CGFloat = 1
    private var contentOffset: CGPoint = .zero
    private var canvasOrigin: CGPoint = .zero
    private var animationState = CanvasAnimationState()
    private var animationPlaybackState = CanvasAnimationPlaybackState()
    private var isAnimationRedrawScheduled = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        _ geometryObjects: [CanvasGeometryObject],
        selectedGeometryObjectID: UUID? = nil,
        resizingGeometryObjectID: UUID? = nil,
        animationState: CanvasAnimationState = CanvasAnimationState(),
        animationPlaybackState: CanvasAnimationPlaybackState = CanvasAnimationPlaybackState()
    ) {
        guard self.geometryObjects != geometryObjects
                || self.selectedGeometryObjectID != selectedGeometryObjectID
                || self.resizingGeometryObjectID != resizingGeometryObjectID
                || self.animationState != animationState
                || self.animationPlaybackState != animationPlaybackState else {
            return
        }
        self.geometryObjects = geometryObjects
        self.selectedGeometryObjectID = selectedGeometryObjectID
        self.resizingGeometryObjectID = resizingGeometryObjectID
        self.animationState = animationState
        self.animationPlaybackState = animationPlaybackState
        setNeedsDisplay()
    }

    func updateViewport(zoomScale: CGFloat, contentOffset: CGPoint, canvasOrigin: CGPoint) {
        self.zoomScale = zoomScale
        self.contentOffset = contentOffset
        self.canvasOrigin = canvasOrigin
        setNeedsDisplay()
    }

    // Rotation stem length (screen points) from the top edge to the rotate knob.
    static let rotationStemLength: CGFloat = 30

    override func draw(_ rect: CGRect) {
        UIColor.clear.setFill()
        UIRectFill(rect)
        guard let context = UIGraphicsGetCurrentContext() else { return }

        for object in geometryObjects {
            let effect = animationState.renderEffect(
                for: CanvasAnimatedObjectRef(kind: .geometry, id: object.id),
                playback: animationPlaybackState
            )
            guard effect.isVisible else { continue }
            let normalized = object.normalizedFrame
            let boundingRect = screenRect(for: normalized)
            let start = screenPoint(x: object.x, y: object.y)
            let end = screenPoint(x: object.x + object.width, y: object.y + object.height)
            let pivot = screenPoint(x: object.pivot.x, y: object.pivot.y)
            context.saveGState()
            context.setAlpha(effect.opacity)
            context.translateBy(x: pivot.x + effect.translation.width * zoomScale, y: pivot.y + effect.translation.height * zoomScale)
            context.scaleBy(x: effect.scale, y: effect.scale)
            context.translateBy(x: -pivot.x, y: -pivot.y)
            CanvasGeometryRenderer.draw(
                object,
                boundingRect: boundingRect,
                start: start,
                end: end,
                lineWidthScale: zoomScale,
                pivot: pivot,
                in: context
            )
            context.restoreGState()
            if object.id == selectedGeometryObjectID {
                drawSelection(for: object)
            }
        }
        scheduleAnimationRedrawIfNeeded()
    }

    private func scheduleAnimationRedrawIfNeeded() {
        guard !isAnimationRedrawScheduled,
              animationState.needsRenderTicks(for: .geometry, playback: animationPlaybackState) else {
            return
        }
        isAnimationRedrawScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30.0) { [weak self] in
            self?.isAnimationRedrawScheduled = false
            self?.setNeedsDisplay()
        }
    }

    private func screenRect(for sourceRect: CGRect) -> CGRect {
        CGRect(
            x: (canvasOrigin.x + sourceRect.minX) * zoomScale - contentOffset.x,
            y: (canvasOrigin.y + sourceRect.minY) * zoomScale - contentOffset.y,
            width: sourceRect.width * zoomScale,
            height: sourceRect.height * zoomScale
        )
    }

    private func screenPoint(x: CGFloat, y: CGFloat) -> CGPoint {
        CGPoint(
            x: (canvasOrigin.x + x) * zoomScale - contentOffset.x,
            y: (canvasOrigin.y + y) * zoomScale - contentOffset.y
        )
    }

    private func rotatedScreenPoint(_ point: CGPoint, pivotSource: CGPoint, rotation: CGFloat) -> CGPoint {
        let dx = point.x - pivotSource.x
        let dy = point.y - pivotSource.y
        let cosR = cos(rotation)
        let sinR = sin(rotation)
        return screenPoint(x: pivotSource.x + dx * cosR - dy * sinR,
                           y: pivotSource.y + dx * sinR + dy * cosR)
    }

    private func drawSelection(for object: CanvasGeometryObject) {
        let normalized = object.renderedBounds
        let pivotSource = object.pivot
        let rotation = object.rotation
        func rs(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            rotatedScreenPoint(CGPoint(x: x, y: y), pivotSource: pivotSource, rotation: rotation)
        }

        let topLeft = rs(normalized.minX, normalized.minY)
        let topRight = rs(normalized.maxX, normalized.minY)
        let bottomRight = rs(normalized.maxX, normalized.maxY)
        let bottomLeft = rs(normalized.minX, normalized.maxY)

        let box = UIBezierPath()
        box.move(to: topLeft)
        box.addLine(to: topRight)
        box.addLine(to: bottomRight)
        box.addLine(to: bottomLeft)
        box.close()
        UIColor.systemBlue.setStroke()
        box.lineWidth = 2
        box.setLineDash([6, 4], count: 2, phase: 0)
        box.stroke()

        // While actively resizing a circle/rectangle/right triangle, show a
        // dotted diagonal corner-to-corner of the box when it is equal-sided
        // (perfect circle / square / isosceles right triangle). It is a transient
        // resize guide only — nothing is drawn once the resize ends.
        if object.id == resizingGeometryObjectID,
           object.shape == .circle || object.shape == .rectangle || object.shape == .rightTriangle,
           CanvasGeometryRenderer.isEqualSided(width: object.width, height: object.height) {
            let diagonal = UIBezierPath()
            diagonal.move(to: topLeft)
            diagonal.addLine(to: bottomRight)
            diagonal.lineWidth = 4
            diagonal.lineCapStyle = .round
            diagonal.setLineDash([4, 5], count: 2, phase: 0)
            UIColor.systemBlue.setStroke()
            diagonal.stroke()
        }

        // Rotation stem + knob, extending outward from the top edge center.
        let topCenter = rs(normalized.midX, normalized.minY)
        let up = CGVector(dx: sin(rotation), dy: -cos(rotation))
        let knob = CGPoint(
            x: topCenter.x + up.dx * Self.rotationStemLength,
            y: topCenter.y + up.dy * Self.rotationStemLength
        )
        let stem = UIBezierPath()
        stem.move(to: topCenter)
        stem.addLine(to: knob)
        stem.lineWidth = 2
        UIColor.systemBlue.setStroke()
        stem.stroke()
        drawRotationKnob(at: knob)

        // Resize handle follows the signed resize corner, so dragging through
        // the origin can flip directional shapes such as right triangles.
        let resizeCorner = rotatedScreenPoint(
            CGPoint(x: object.x + object.width, y: object.y + object.height),
            pivotSource: pivotSource,
            rotation: rotation
        )
        drawResizeHandle(at: resizeCorner)

        // Green rotation pivot dot (invariant under the object's own rotation).
        drawPivotDot(at: screenPoint(x: pivotSource.x, y: pivotSource.y))

        if object.shape == .triangle {
            drawApexHandle(at: rotatedScreenPoint(object.triangleApexSourcePoint, pivotSource: pivotSource, rotation: rotation))
        }
    }

    private func drawResizeHandle(at point: CGPoint) {
        let r = CGRect(x: point.x - 7, y: point.y - 7, width: 14, height: 14)
        UIColor.white.setFill()
        UIBezierPath(roundedRect: r, cornerRadius: 4).fill()
        UIColor.systemBlue.setStroke()
        let path = UIBezierPath(roundedRect: r, cornerRadius: 4)
        path.lineWidth = 2
        path.stroke()
    }

    private func drawRotationKnob(at point: CGPoint) {
        let r = CGRect(x: point.x - 9, y: point.y - 9, width: 18, height: 18)
        UIColor.white.setFill()
        UIBezierPath(ovalIn: r).fill()
        UIColor.systemBlue.setStroke()
        let ring = UIBezierPath(ovalIn: r)
        ring.lineWidth = 2
        ring.stroke()
    }

    private func drawPivotDot(at point: CGPoint) {
        let r = CGRect(x: point.x - 8, y: point.y - 8, width: 16, height: 16)
        UIColor.systemGreen.setFill()
        UIBezierPath(ovalIn: r).fill()
        UIColor.white.setStroke()
        let ring = UIBezierPath(ovalIn: r)
        ring.lineWidth = 2
        ring.stroke()
    }

    private func drawApexHandle(at point: CGPoint) {
        let path = UIBezierPath()
        path.move(to: CGPoint(x: point.x, y: point.y - 8))
        path.addLine(to: CGPoint(x: point.x + 8, y: point.y))
        path.addLine(to: CGPoint(x: point.x, y: point.y + 8))
        path.addLine(to: CGPoint(x: point.x - 8, y: point.y))
        path.close()
        UIColor.systemOrange.setFill()
        path.fill()
        UIColor.white.setStroke()
        path.lineWidth = 2
        path.stroke()
    }
}

private final class CanvasTextObjectsView: UIView {
    private var textObjects: [CanvasTextObject] = []
    private var hiddenTextObjectID: UUID?
    private var selectedTextObjectID: UUID?
    private var zoomScale: CGFloat = 1
    private var contentOffset: CGPoint = .zero
    private var canvasOrigin: CGPoint = .zero
    private var animationState = CanvasAnimationState()
    private var animationPlaybackState = CanvasAnimationPlaybackState()
    private var isAnimationRedrawScheduled = false
    private static let rotationStemLength: CGFloat = 30

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        _ textObjects: [CanvasTextObject],
        hiddenTextObjectID: UUID? = nil,
        selectedTextObjectID: UUID? = nil,
        animationState: CanvasAnimationState = CanvasAnimationState(),
        animationPlaybackState: CanvasAnimationPlaybackState = CanvasAnimationPlaybackState()
    ) {
        guard self.textObjects != textObjects
                || self.hiddenTextObjectID != hiddenTextObjectID
                || self.selectedTextObjectID != selectedTextObjectID
                || self.animationState != animationState
                || self.animationPlaybackState != animationPlaybackState else {
            return
        }
        self.textObjects = textObjects
        self.hiddenTextObjectID = hiddenTextObjectID
        self.selectedTextObjectID = selectedTextObjectID
        self.animationState = animationState
        self.animationPlaybackState = animationPlaybackState
        setNeedsDisplay()
    }

    func updateViewport(zoomScale: CGFloat, contentOffset: CGPoint, canvasOrigin: CGPoint) {
        self.zoomScale = zoomScale
        self.contentOffset = contentOffset
        self.canvasOrigin = canvasOrigin
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        UIColor.clear.setFill()
        UIRectFill(rect)

        for object in textObjects where !object.text.isEmpty && object.id != hiddenTextObjectID {
            let effect = animationState.renderEffect(
                for: CanvasAnimatedObjectRef(kind: .text, id: object.id),
                playback: animationPlaybackState
            )
            let frame = CGRect(
                x: (canvasOrigin.x + object.x) * zoomScale - contentOffset.x,
                y: (canvasOrigin.y + object.y) * zoomScale - contentOffset.y,
                width: object.width * zoomScale,
                height: object.height * zoomScale
            )
            if effect.isVisible, let context = UIGraphicsGetCurrentContext() {
                context.saveGState()
                let center = screenPoint(object.center)
                context.setAlpha(effect.opacity)
                context.translateBy(
                    x: center.x + effect.translation.width * zoomScale,
                    y: center.y + effect.translation.height * zoomScale
                )
                context.scaleBy(x: effect.scale, y: effect.scale)
                context.rotate(by: object.rotation)
                drawTextEffectBacking(effect, in: CGRect(x: -frame.width / 2, y: -frame.height / 2, width: frame.width, height: frame.height))
                drawTextObject(
                    object,
                    in: CGRect(x: -frame.width / 2, y: -frame.height / 2, width: frame.width, height: frame.height),
                    scale: zoomScale,
                    effect: effect
                )
                context.restoreGState()
            } else if effect.isVisible {
                CanvasMathTextRenderer.draw(renderObject(object, effect: effect), in: frame, scale: zoomScale)
            }
            if object.id == selectedTextObjectID {
                drawSelectionFrame(for: object)
                if animationState.containsAnimation(for: CanvasAnimatedObjectRef(kind: .text, id: object.id)) {
                    drawTextEffectFrame(for: object)
                }
            }
        }
        scheduleAnimationRedrawIfNeeded()
    }

    private func drawTextObject(
        _ object: CanvasTextObject,
        in frame: CGRect,
        scale: CGFloat,
        effect: CanvasAnimationRenderEffect
    ) {
        guard let context = UIGraphicsGetCurrentContext() else {
            CanvasMathTextRenderer.draw(renderObject(object, effect: effect), in: frame, scale: scale)
            return
        }

        context.saveGState()
        if let clipFraction = effect.clipFraction {
            context.clip(to: CGRect(x: frame.minX, y: frame.minY, width: frame.width * clipFraction, height: frame.height))
        }
        if effect.glowAlpha > 0 {
            context.setShadow(
                offset: .zero,
                blur: 12 * scale,
                color: UIColor.systemCyan.withAlphaComponent(0.75 * effect.glowAlpha).cgColor
            )
        }
        if effect.titleShadowAlpha > 0 {
            context.setShadow(
                offset: CGSize(width: 7 * scale, height: 7 * scale),
                blur: 1,
                color: UIColor.systemPurple.withAlphaComponent(0.75 * effect.titleShadowAlpha).cgColor
            )
        }
        CanvasMathTextRenderer.draw(renderObject(object, effect: effect), in: frame, scale: scale)
        context.restoreGState()
    }

    private func renderObject(_ object: CanvasTextObject, effect: CanvasAnimationRenderEffect) -> CanvasTextObject {
        guard let textRevealFraction = effect.textRevealFraction else {
            if let visibleCharacterCount = effect.visibleCharacterCount, visibleCharacterCount < object.text.count {
                var copy = object
                copy.text = String(object.text.prefix(max(0, visibleCharacterCount)))
                return copy
            }
            return object
        }

        var copy = object
        let characterCount = Int(ceil(CGFloat(object.text.count) * textRevealFraction))
        copy.text = String(object.text.prefix(max(0, min(object.text.count, characterCount))))
        return copy
    }

    private func drawTextEffectBacking(_ effect: CanvasAnimationRenderEffect, in frame: CGRect) {
        guard let highlightProgress = effect.highlightProgress else { return }
        let sweepWidth = max(frame.width * 0.28, 24)
        let sweepX = frame.minX - sweepWidth + (frame.width + sweepWidth * 2) * highlightProgress
        let highlightRect = CGRect(x: sweepX, y: frame.minY, width: sweepWidth, height: frame.height)
        UIColor.systemYellow.withAlphaComponent(0.42).setFill()
        UIBezierPath(roundedRect: highlightRect, cornerRadius: 6).fill()
    }

    private func drawTextEffectFrame(for object: CanvasTextObject) {
        let inset: CGFloat = -11 / max(zoomScale, 0.001)
        let frame = object.frame.insetBy(dx: inset, dy: inset)
        let topLeft = screenPoint(rotatedSourcePoint(CGPoint(x: frame.minX, y: frame.minY), object: object))
        let topRight = screenPoint(rotatedSourcePoint(CGPoint(x: frame.maxX, y: frame.minY), object: object))
        let bottomRight = screenPoint(rotatedSourcePoint(CGPoint(x: frame.maxX, y: frame.maxY), object: object))
        let bottomLeft = screenPoint(rotatedSourcePoint(CGPoint(x: frame.minX, y: frame.maxY), object: object))

        let path = UIBezierPath()
        path.move(to: topLeft)
        path.addLine(to: topRight)
        path.addLine(to: bottomRight)
        path.addLine(to: bottomLeft)
        path.close()
        UIColor.systemPurple.withAlphaComponent(0.95).setStroke()
        path.lineWidth = 2.5
        path.stroke()
    }

    private func scheduleAnimationRedrawIfNeeded() {
        guard !isAnimationRedrawScheduled,
              animationState.needsRenderTicks(for: .text, playback: animationPlaybackState) else {
            return
        }
        isAnimationRedrawScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30.0) { [weak self] in
            self?.isAnimationRedrawScheduled = false
            self?.setNeedsDisplay()
        }
    }

    private func screenPoint(_ sourcePoint: CGPoint) -> CGPoint {
        CGPoint(
            x: (canvasOrigin.x + sourcePoint.x) * zoomScale - contentOffset.x,
            y: (canvasOrigin.y + sourcePoint.y) * zoomScale - contentOffset.y
        )
    }

    private func rotatedSourcePoint(_ point: CGPoint, object: CanvasTextObject) -> CGPoint {
        let center = object.center
        let dx = point.x - center.x
        let dy = point.y - center.y
        let cosR = cos(object.rotation)
        let sinR = sin(object.rotation)
        return CGPoint(x: center.x + dx * cosR - dy * sinR, y: center.y + dx * sinR + dy * cosR)
    }

    private func drawSelectionFrame(for object: CanvasTextObject) {
        let inset: CGFloat = -6 / max(zoomScale, 0.001)
        let frame = object.frame.insetBy(dx: inset, dy: inset)
        let topLeft = screenPoint(rotatedSourcePoint(CGPoint(x: frame.minX, y: frame.minY), object: object))
        let topRight = screenPoint(rotatedSourcePoint(CGPoint(x: frame.maxX, y: frame.minY), object: object))
        let bottomRight = screenPoint(rotatedSourcePoint(CGPoint(x: frame.maxX, y: frame.maxY), object: object))
        let bottomLeft = screenPoint(rotatedSourcePoint(CGPoint(x: frame.minX, y: frame.maxY), object: object))

        let path = UIBezierPath()
        path.move(to: topLeft)
        path.addLine(to: topRight)
        path.addLine(to: bottomRight)
        path.addLine(to: bottomLeft)
        path.close()
        UIColor.systemBlue.setStroke()
        path.lineWidth = 2
        path.setLineDash([6, 4], count: 2, phase: 0)
        path.stroke()

        UIColor.systemBlue.withAlphaComponent(0.75).setFill()
        for point in [topLeft, topRight, bottomLeft] {
            UIBezierPath(ovalIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)).fill()
        }

        if object.isLocked == true {
            drawTextLockBadge(at: topRight)
            return
        }

        let topCenter = screenPoint(rotatedSourcePoint(CGPoint(x: frame.midX, y: frame.minY), object: object))
        let up = CGVector(dx: sin(object.rotation), dy: -cos(object.rotation))
        let knob = CGPoint(
            x: topCenter.x + up.dx * Self.rotationStemLength,
            y: topCenter.y + up.dy * Self.rotationStemLength
        )
        let stem = UIBezierPath()
        stem.move(to: topCenter)
        stem.addLine(to: knob)
        stem.lineWidth = 2
        UIColor.systemBlue.setStroke()
        stem.stroke()
        drawRotationKnob(at: knob)

        let resizeHandleRect = CGRect(x: bottomRight.x - 7, y: bottomRight.y - 7, width: 14, height: 14)
        UIColor.white.setFill()
        UIBezierPath(roundedRect: resizeHandleRect, cornerRadius: 4).fill()
        UIColor.systemBlue.setStroke()
        let handlePath = UIBezierPath(roundedRect: resizeHandleRect, cornerRadius: 4)
        handlePath.lineWidth = 2
        handlePath.stroke()
    }

    private func drawTextLockBadge(at point: CGPoint) {
        let badgeRect = CGRect(x: point.x - 11, y: point.y - 11, width: 22, height: 22)
        let badgePath = UIBezierPath(ovalIn: badgeRect)
        UIColor.white.setFill()
        badgePath.fill()
        badgePath.lineWidth = 2
        UIColor.systemBlue.setStroke()
        badgePath.stroke()

        if let lockImage = UIImage(systemName: "lock.fill") {
            lockImage
                .withTintColor(.systemBlue, renderingMode: .alwaysOriginal)
                .draw(in: badgeRect.insetBy(dx: 5, dy: 5))
        }
    }

    private func drawRotationKnob(at point: CGPoint) {
        let rect = CGRect(x: point.x - 9, y: point.y - 9, width: 18, height: 18)
        UIColor.white.setFill()
        UIBezierPath(ovalIn: rect).fill()
        UIColor.systemBlue.setStroke()
        let ring = UIBezierPath(ovalIn: rect)
        ring.lineWidth = 2
        ring.stroke()
    }
}

private enum CanvasMathTextRenderer {
    private static let mathBlockSpacing: CGFloat = 8
    private static let fallbackPadding: CGFloat = 6
    private static let textInset: CGFloat = 8

    static func draw(_ object: CanvasTextObject, in frame: CGRect, scale: CGFloat) {
        let resolvedScale = max(scale, 0.001)
        if let backgroundColor = object.backgroundUIColor {
            backgroundColor.setFill()
            UIBezierPath(roundedRect: frame, cornerRadius: 8 * resolvedScale).fill()
        }
        let attributes = object.textAttributes(size: object.fontSize * resolvedScale)
        let segments = CanvasMathTextParser.segments(in: object.text)
        guard segments.contains(where: \.isMath) else {
            object.text.draw(in: frame, withAttributes: attributes)
            return
        }

        let contentFrame = frame.insetBy(
            dx: textInset * resolvedScale,
            dy: max(object.fontSize * resolvedScale * 0.25, fallbackPadding)
        )
        var cursorY = contentFrame.minY
        for segment in segments {
            guard cursorY < contentFrame.maxY else { break }

            switch segment {
            case .text(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let height = measuredTextHeight(trimmed, width: contentFrame.width, attributes: attributes)
                let drawRect = CGRect(
                    x: contentFrame.minX,
                    y: cursorY,
                    width: contentFrame.width,
                    height: min(height, contentFrame.maxY - cursorY)
                )
                trimmed.draw(in: drawRect, withAttributes: attributes)
                cursorY = drawRect.maxY + mathBlockSpacing
            case .math(let latex):
                let image = mathImage(for: latex, object: object, scale: resolvedScale)
                let imageSize = image?.size ?? fallbackSize(for: latex, width: contentFrame.width, attributes: attributes)
                let fittedSize = fittedMathSize(imageSize, maxWidth: contentFrame.width)
                let drawRect = CGRect(
                    x: contentFrame.minX,
                    y: cursorY,
                    width: fittedSize.width,
                    height: min(fittedSize.height, contentFrame.maxY - cursorY)
                )
                if let image {
                    image.draw(in: drawRect)
                } else {
                    fallbackText(for: latex).draw(in: drawRect, withAttributes: attributes)
                }
                cursorY = drawRect.maxY + mathBlockSpacing
            }
        }
    }

    private static func measuredTextHeight(
        _ text: String,
        width: CGFloat,
        attributes: [NSAttributedString.Key: Any]
    ) -> CGFloat {
        let bounds = (text as NSString).boundingRect(
            with: CGSize(width: max(width, 1), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attributes,
            context: nil
        ).integral
        return max(bounds.height, 1)
    }

    static func fittingSize(for object: CanvasTextObject, maxWidth: CGFloat) -> CGSize? {
        let segments = CanvasMathTextParser.segments(in: object.text)
        guard segments.contains(where: \.isMath) else { return nil }

        let fontSize = max(object.fontSize, 8)
        let attributes = object.textAttributes(size: fontSize)
        let contentWidth = max(maxWidth - textInset * 2, 1)
        let verticalInset = max(fontSize * 0.25, fallbackPadding)
        var width: CGFloat = 0
        var height: CGFloat = verticalInset * 2

        for segment in segments {
            switch segment {
            case .text(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let textHeight = measuredTextHeight(trimmed, width: contentWidth, attributes: attributes)
                let textWidth = measuredTextWidth(trimmed, attributes: attributes)
                width = max(width, min(textWidth, contentWidth))
                height += textHeight + mathBlockSpacing
            case .math(let latex):
                let mathSize = mathImageSize(for: latex, fontSize: fontSize)
                let fittedSize = fittedMathSize(mathSize, maxWidth: contentWidth)
                width = max(width, fittedSize.width)
                height += fittedSize.height + mathBlockSpacing
            }
        }

        return CGSize(
            width: min(max(width + textInset * 2, max(fontSize * 5, 160)), maxWidth),
            height: max(height - mathBlockSpacing, max(fontSize * 1.9, 56))
        )
    }

    private static func measuredTextWidth(
        _ text: String,
        attributes: [NSAttributedString.Key: Any]
    ) -> CGFloat {
        let bounds = (text as NSString).boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attributes,
            context: nil
        ).integral
        return max(bounds.width, 1)
    }

    private static func mathImage(for latex: String, object: CanvasTextObject, scale: CGFloat) -> UIImage? {
        let fontSize = max(object.fontSize * scale, 8)
        let size = mathImageSize(for: latex, fontSize: fontSize)
        guard size.width > 0, size.height > 0 else {
            return nil
        }

        return MainActor.assumeIsolated {
            let mathFont = Math.Font(name: .latinModern, size: fontSize)
            let content = Math(latex)
                .mathTypesettingStyle(.display)
                .mathFont(mathFont)
                .foregroundStyle(Color(uiColor: object.uiColor))
                .fixedSize()
                .padding(.horizontal, max(fontSize * 1.4, fallbackPadding * 3))
                .padding(.vertical, max(fontSize * 0.9, fallbackPadding * 3))
            let renderer = ImageRenderer(content: content)
            renderer.proposedSize = ProposedViewSize(size)
            renderer.scale = UIScreen.main.scale
            return renderer.uiImage
        }
    }

    private static func mathImageSize(for latex: String, fontSize: CGFloat) -> CGSize {
        let mathFont = Math.Font(name: .latinModern, size: fontSize)
        let bounds = Math.typographicBounds(
            for: latex,
            fitting: ProposedViewSize(width: 100_000, height: 100_000),
            font: mathFont,
            style: .display
        )
        let horizontalPadding = max(fallbackPadding * 6, fontSize * 2.8)
        let verticalPadding = max(fallbackPadding * 6, fontSize * 1.8)
        return CGSize(
            width: ceil(bounds.size.width + horizontalPadding),
            height: ceil(bounds.size.height + verticalPadding)
        )
    }

    private static func fittedMathSize(_ size: CGSize, maxWidth: CGFloat) -> CGSize {
        guard size.width > maxWidth, size.width > 0 else { return size }
        let scale = maxWidth / size.width
        return CGSize(width: maxWidth, height: size.height * scale)
    }

    private static func fallbackText(for latex: String) -> String {
        "$$\(latex)$$"
    }

    private static func fallbackSize(
        for latex: String,
        width: CGFloat,
        attributes: [NSAttributedString.Key: Any]
    ) -> CGSize {
        let text = fallbackText(for: latex)
        return CGSize(
            width: width,
            height: measuredTextHeight(text, width: width, attributes: attributes)
        )
    }
}

private enum CanvasMathTextSegment: Equatable {
    case text(String)
    case math(String)

    var isMath: Bool {
        if case .math = self { return true }
        return false
    }
}

private enum CanvasMathTextParser {
    static func segments(in text: String) -> [CanvasMathTextSegment] {
        var segments: [CanvasMathTextSegment] = []
        var searchStart = text.startIndex

        while let openingRange = text.range(of: "$$", range: searchStart..<text.endIndex) {
            if openingRange.lowerBound > searchStart {
                segments.append(.text(String(text[searchStart..<openingRange.lowerBound])))
            }

            let bodyStart = openingRange.upperBound
            guard let closingRange = text.range(of: "$$", range: bodyStart..<text.endIndex) else {
                segments.append(.text(String(text[openingRange.lowerBound..<text.endIndex])))
                return segments
            }

            let latex = String(text[bodyStart..<closingRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if latex.isEmpty {
                segments.append(.text(String(text[openingRange.lowerBound..<closingRange.upperBound])))
            } else {
                segments.append(.math(latex))
            }
            searchStart = closingRange.upperBound
        }

        if searchStart < text.endIndex {
            segments.append(.text(String(text[searchStart..<text.endIndex])))
        }
        return segments
    }
}

private enum PDFCanvasBackgroundRenderer {
    static func draw(page: PDFPage, pageBounds: CGRect, in rect: CGRect, context: CGContext) {
        context.saveGState()
        UIColor.white.setFill()
        context.fill(rect)
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(
            x: rect.width / max(pageBounds.width, 0.001),
            y: -rect.height / max(pageBounds.height, 0.001)
        )
        context.translateBy(x: -pageBounds.minX, y: -pageBounds.minY)
        page.draw(with: .mediaBox, to: context)
        context.restoreGState()
    }
}

private struct PencilKitCanvasRepresentable: UIViewRepresentable {
    let drawingURL: URL
    let widgetAssetBaseURL: URL?
    @Binding var drawing: PKDrawing
    @Binding var textObjects: [CanvasTextObject]
    @Binding var imageObjects: [CanvasImageObject]
    @Binding var latexObjects: [CanvasLaTeXObject]
    @Binding var geometryObjects: [CanvasGeometryObject]
    @Binding var coverObjects: [CanvasCoverObject]
    @Binding var widgetObjects: [WidgetObject]
    @Binding var objectLayerState: CanvasObjectLayerState
    @Binding var animationState: CanvasAnimationState
    let background: CanvasBackground?
    let canvasDeskColor: CanvasStrokeColor
    let presentationMode: CanvasPresentationMode
    let initialViewportState: CanvasViewportState?
    let viewportCommand: CanvasViewportCommand?
    let toolCommand: CanvasToolCommand?
    let objectCommand: CanvasObjectCommand?
    let animationPlaybackState: CanvasAnimationPlaybackState
    @Binding var selectionState: CanvasSelectionState
    let showsSystemToolPicker: Bool
    let onFrameUpdate: (@MainActor (CGImage, CGRect, CGRect) -> Void)?
    let onViewportSourceRectChange: (@MainActor (CGRect) -> Void)?
    let onLiveStrokeUpdate: (@MainActor (CanvasLiveStroke?) -> Void)?
    let onLiveTransformedStrokesUpdate: (@MainActor ([CanvasLiveStroke]) -> Void)?
    let onPencilHoverUpdate: (@MainActor (CanvasPencilHover?) -> Void)?
    let onDrawingDataChange: (@MainActor (Data) -> Void)?
    let onWidgetObjectsChange: (@MainActor ([WidgetObject], WidgetCanvasViewport, CGSize, String) -> Void)?
    let onCanvasObjectStateChange: (@MainActor () -> Void)?
    let onViewportStateChange: (@MainActor (CanvasViewportState) -> Void)?
    let onInteractionBegan: (@MainActor () -> Void)?
    let onObjectDragUndoBatchChanged: (@MainActor (Bool) -> Void)?
    let onTextEditingBegan: (@MainActor () -> Void)?
    let onTextEditingEnded: (@MainActor () -> Void)?
    let onTextPlacementRequested: (@MainActor (CGPoint) -> Void)?
    let onLibraryTextDerivativeCreated: (@MainActor (CanvasTextObject) -> Bool)?
    let onExtractedRegionSend: (@MainActor (CanvasExtractedRegion) -> Void)?
    let onExtractedRegionPlaced: (@MainActor (CanvasExtractedRegion) -> Void)?
    let onExtractActionCompleted: (@MainActor () -> Void)?
    let onWidgetEditRequested: (@MainActor (WidgetObject) -> Void)?
    let onWidgetMathInputRequested: (@MainActor (WidgetMathInputKeypadRequest) -> Void)?
    let onWidgetImageInsertionRequested: (@MainActor (WidgetCanvasImageInsertionRequest) -> Void)?
    let allowsWidgetAuthoring: Bool
    let showsTeacherDemoWebApplets: Bool
    let hidesStudentInk: Bool
    let onNeedsReset: (@MainActor () -> Void)?

    func makeUIView(context: Context) -> PencilKitCanvasHostView {
        let hostView = PencilKitCanvasHostView()
        let canvas = hostView.canvas
        let coordinator = context.coordinator
        hostView.updateDeskColor(canvasDeskColor.uiColor)
        canvas.drawing = drawing
        canvas.delegate = context.coordinator
        canvas.drawingPolicy = .anyInput
        canvas.overrideUserInterfaceStyle = .light
        canvas.backgroundColor = .clear
        canvas.isOpaque = false

        coordinator.hostView = hostView
        hostView.configureCoverObjectActions(
            onSelect: { [weak coordinator] id in coordinator?.selectCover(id: id) },
            onToggleReveal: { [weak coordinator] id in coordinator?.toggleCoverReveal(id: id) },
            onDelete: { [weak coordinator] id in coordinator?.deleteCover(id: id) },
            onDuplicate: { [weak coordinator] id in coordinator?.duplicateCover(id: id) },
            onAlphaChange: { [weak coordinator] id, alpha in coordinator?.setCoverAlpha(id: id, alpha: alpha) },
            onColorChange: { [weak coordinator] id, r, g, b in coordinator?.setCoverColor(id: id, red: r, green: g, blue: b) },
            onLockToggle: { [weak coordinator] id in coordinator?.toggleCoverLock(id: id) },
            onMove: { [weak coordinator] id, delta in coordinator?.moveCover(id: id, by: delta) },
            onResize: { [weak coordinator] id, delta in coordinator?.resizeCover(id: id, by: delta) },
            onInteractionChanged: { [weak coordinator] isInteracting in
                coordinator?.setObjectDragUndoBatchActive(isInteracting)
            }
        )
        coordinator.configureViewport(for: canvas)
        context.coordinator.canvas = canvas
        context.coordinator.installLiveStrokeRecognizer(on: canvas)
        context.coordinator.installHoverRecognizer(on: canvas)
        context.coordinator.installLaserStrokeRecognizer(on: hostView.laserOverlayView, canvas: canvas)
        context.coordinator.installTextPlacementRecognizer(on: hostView.textPlacementOverlayView, canvas: canvas)
        context.coordinator.installTextSelectionRecognizers(on: canvas)
        context.coordinator.installTextEditorDismissRecognizer(on: hostView)
        context.coordinator.installRegionSelectionRecognizer(on: hostView)
        context.coordinator.installGeometryCreationRecognizer(on: hostView)
        context.coordinator.installCoverCreationRecognizer(on: hostView)
        hostView.updateDeskColor(canvasDeskColor.uiColor)
        hostView.updateBackground(background, using: canvas)
        hostView.updateImageObjects(
            imageObjects,
            assetDirectoryURL: CanvasImageObject.assetDirectoryURL(forDrawingURL: drawingURL),
            using: canvas,
            animationState: animationState,
            animationPlaybackState: animationPlaybackState
        )
        hostView.updateGeometryObjects(
            geometryObjects,
            using: canvas,
            animationState: animationState,
            animationPlaybackState: animationPlaybackState
        )
        hostView.updateCoverObjects(coverObjects, using: canvas, showsControls: allowsWidgetAuthoring)
        hostView.updateWidgetObjects(
            $widgetObjects,
            scoreSheet: WidgetActivityScoreSheet(widgets: widgetObjects),
            using: canvas,
            canvasIdentity: drawingURL.path,
            widgetAssetBaseURL: widgetAssetBaseURL,
            onEditWidget: onWidgetEditRequested,
            allowsWidgetAuthoring: allowsWidgetAuthoring,
            showsTeacherDemoWebApplets: showsTeacherDemoWebApplets,
            onWidgetInteractionChanged: { [weak hostView, weak canvas] isInteracting in
                if isInteracting {
                    hostView?.widgetIsInteracting = true
                    canvas?.isScrollEnabled = false
                    MBDiagnosticLogger.emit("Scroll", "disabled (widget drag began)")
                } else {
                    hostView?.widgetIsInteracting = false
                    // Defer re-enabling scroll to the next run-loop cycle so UIKit's
                    // gesture recogniser state machine can fully settle after the
                    // gesture ends before PKCanvasView's pan recogniser goes live again.
                    Task { @MainActor [weak hostView, weak canvas] in
                        if hostView?.widgetIsInteracting == false {
                            canvas?.isScrollEnabled = true
                            MBDiagnosticLogger.emit("Scroll", "re-enabled (widget drag ended)")
                        } else {
                            MBDiagnosticLogger.emit("Scroll", "re-enable skipped (new interaction active)")
                        }
                    }
                }
            },
            onWidgetMathInputRequested: onWidgetMathInputRequested,
            onWidgetImageInsertionRequested: onWidgetImageInsertionRequested
        )
        context.coordinator.publishWidgetObjects(using: canvas)
        hostView.updateTextObjects(
            textObjects,
            using: canvas,
            animationState: animationState,
            animationPlaybackState: animationPlaybackState
        )
        hostView.updateObjectLayerState(objectLayerState)

        // Tool picker has to be installed after the view is in a window;
        // schedule it on the next runloop pass so the view hierarchy has
        // a chance to attach first.
        DispatchQueue.main.async {
            context.coordinator.configureViewport(for: canvas)
            context.coordinator.installToolPicker(on: canvas, isVisible: showsSystemToolPicker)
            context.coordinator.applyObjectCommandIfNeeded(objectCommand, to: canvas)
            context.coordinator.applyToolCommandIfNeeded(toolCommand, to: canvas)
            hostView.updateDeskColor(self.canvasDeskColor.uiColor)
            hostView.updateBackground(self.background, using: canvas)
            hostView.updateImageObjects(
                self.imageObjects,
                assetDirectoryURL: CanvasImageObject.assetDirectoryURL(forDrawingURL: self.drawingURL),
                using: canvas,
                selectedImageObjectID: context.coordinator.selectedImageObjectForDisplayID,
                animationState: self.animationState,
                animationPlaybackState: self.animationPlaybackState
            )
            hostView.updateGeometryObjects(
                self.geometryObjects,
                using: canvas,
                selectedGeometryObjectID: context.coordinator.selectedGeometryObjectForDisplayID,
                animationState: self.animationState,
                animationPlaybackState: self.animationPlaybackState
            )
            hostView.updateCoverObjects(self.coverObjects, using: canvas, showsControls: self.allowsWidgetAuthoring)
            hostView.updateWidgetObjects(
                self.$widgetObjects,
                scoreSheet: WidgetActivityScoreSheet(widgets: self.widgetObjects),
                using: canvas,
                canvasIdentity: self.drawingURL.path,
                widgetAssetBaseURL: self.widgetAssetBaseURL,
                onEditWidget: self.onWidgetEditRequested,
                allowsWidgetAuthoring: self.allowsWidgetAuthoring,
                showsTeacherDemoWebApplets: self.showsTeacherDemoWebApplets,
                onWidgetInteractionChanged: { isInteracting in
                    // hostView and canvas are already strongly captured by the
                    // enclosing DispatchQueue.main.async block — no capture list needed.
                    if isInteracting {
                        hostView.widgetIsInteracting = true
                        canvas.isScrollEnabled = false
                    } else {
                        hostView.widgetIsInteracting = false
                        Task { @MainActor in
                            guard !hostView.widgetIsInteracting else { return }
                            canvas.isScrollEnabled = true
                        }
                    }
                },
                onWidgetMathInputRequested: self.onWidgetMathInputRequested,
                onWidgetImageInsertionRequested: self.onWidgetImageInsertionRequested
            )
            context.coordinator.publishWidgetObjects(using: canvas)
            hostView.updateTextObjects(
                self.textObjects,
                using: canvas,
                hiddenTextObjectID: context.coordinator.activeEditingTextObjectID,
                selectedTextObjectID: context.coordinator.selectedTextObjectForDisplayID,
                animationState: self.animationState,
                animationPlaybackState: self.animationPlaybackState
            )
            hostView.updateObjectLayerState(self.objectLayerState)
            context.coordinator.publishImageFromModel()
        }
        return hostView
    }

    func updateUIView(_ hostView: PencilKitCanvasHostView, context: Context) {
        let canvas = hostView.canvas
        hostView.overrideUserInterfaceStyle = .light
        canvas.overrideUserInterfaceStyle = .light
        canvas.alpha = hidesStudentInk ? 0 : 1
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.hostView = hostView
        hostView.configureCoverObjectActions(
            onSelect: { [weak coordinator] id in coordinator?.selectCover(id: id) },
            onToggleReveal: { [weak coordinator] id in coordinator?.toggleCoverReveal(id: id) },
            onDelete: { [weak coordinator] id in coordinator?.deleteCover(id: id) },
            onDuplicate: { [weak coordinator] id in coordinator?.duplicateCover(id: id) },
            onAlphaChange: { [weak coordinator] id, alpha in coordinator?.setCoverAlpha(id: id, alpha: alpha) },
            onColorChange: { [weak coordinator] id, r, g, b in coordinator?.setCoverColor(id: id, red: r, green: g, blue: b) },
            onLockToggle: { [weak coordinator] id in coordinator?.toggleCoverLock(id: id) },
            onMove: { [weak coordinator] id, delta in coordinator?.moveCover(id: id, by: delta) },
            onResize: { [weak coordinator] id, delta in coordinator?.resizeCover(id: id, by: delta) },
            onInteractionChanged: { [weak coordinator] isInteracting in
                coordinator?.setObjectDragUndoBatchActive(isInteracting)
            }
        )
        coordinator.canvas = canvas
        context.coordinator.configureViewport(for: canvas)
        hostView.updateDeskColor(canvasDeskColor.uiColor)
        hostView.updateBackground(background, using: canvas)
        hostView.updateImageObjects(
            imageObjects,
            assetDirectoryURL: CanvasImageObject.assetDirectoryURL(forDrawingURL: drawingURL),
            using: canvas,
            selectedImageObjectID: context.coordinator.selectedImageObjectForDisplayID,
            animationState: animationState,
            animationPlaybackState: animationPlaybackState
        )
        hostView.updateGeometryObjects(
            geometryObjects,
            using: canvas,
            selectedGeometryObjectID: context.coordinator.selectedGeometryObjectForDisplayID,
            animationState: animationState,
            animationPlaybackState: animationPlaybackState
        )
        hostView.updateCoverObjects(coverObjects, using: canvas, showsControls: allowsWidgetAuthoring)
        hostView.updateWidgetObjects(
            $widgetObjects,
            scoreSheet: WidgetActivityScoreSheet(widgets: widgetObjects),
            using: canvas,
            canvasIdentity: drawingURL.path,
            widgetAssetBaseURL: widgetAssetBaseURL,
            onEditWidget: onWidgetEditRequested,
            allowsWidgetAuthoring: allowsWidgetAuthoring,
            showsTeacherDemoWebApplets: showsTeacherDemoWebApplets,
            onWidgetInteractionChanged: { [weak hostView, weak canvas] isInteracting in
                if isInteracting {
                    onObjectDragUndoBatchChanged?(true)
                    hostView?.widgetIsInteracting = true
                    canvas?.isScrollEnabled = false
                } else {
                    hostView?.widgetIsInteracting = false
                    Task { @MainActor [weak hostView, weak canvas] in
                        guard hostView?.widgetIsInteracting == false else { return }
                        canvas?.isScrollEnabled = true
                    }
                    onObjectDragUndoBatchChanged?(false)
                }
            },
            onWidgetMathInputRequested: onWidgetMathInputRequested,
            onWidgetImageInsertionRequested: onWidgetImageInsertionRequested
        )
        context.coordinator.publishWidgetObjects(using: canvas)
        hostView.updateTextObjects(
            textObjects,
            using: canvas,
            hiddenTextObjectID: context.coordinator.activeEditingTextObjectID,
            selectedTextObjectID: context.coordinator.selectedTextObjectForDisplayID,
            animationState: animationState,
            animationPlaybackState: animationPlaybackState
        )
        hostView.updateObjectLayerState(objectLayerState)
        context.coordinator.updateActiveTextEditorFrame(on: canvas)
        context.coordinator.applyViewportCommandIfNeeded(viewportCommand, to: canvas)
        context.coordinator.updateToolPickerVisibility(isVisible: showsSystemToolPicker, for: canvas)
        context.coordinator.applyObjectCommandIfNeeded(objectCommand, to: canvas)
        let didApplyToolCommand = context.coordinator.applyToolCommandIfNeeded(toolCommand, to: canvas)

        if context.coordinator.presentationModeDidChange(to: presentationMode) {
            context.coordinator.clearLiveStrokeAfterViewUpdate()
            DispatchQueue.main.async {
                context.coordinator.publishImageFromModel()
            }
        }

        if context.coordinator.textObjectsDidChange(to: textObjects) {
            DispatchQueue.main.async {
                context.coordinator.publishImageFromModel()
            }
        }

        if context.coordinator.animationPlaybackDidChange(to: animationPlaybackState) {
            DispatchQueue.main.async {
                context.coordinator.publishImageFromModel()
            }
        }

        context.coordinator.noteModelDrawingSeen(drawing)
        if !coordinator.hasActiveStrokeTransformPreview, canvas.drawing != drawing {
            guard !context.coordinator.shouldSkipStaleDrawingReset(
                modelDrawing: drawing,
                canvasDrawing: canvas.drawing,
                reason: didApplyToolCommand ? "toolSwitch" : "modelCatchUp"
            ) else {
                return
            }
            MBDiagnosticLogger.emit("Canvas", "updateUIView-drawingReset", extra: [
                "canvasStrokes": "\(canvas.drawing.strokes.count)",
                "modelStrokes": "\(drawing.strokes.count)"
            ])
            canvas.drawing = drawing
            // Belt and suspenders: if PencilKit doesn't fire
            // canvasViewDrawingDidChange for this programmatic assignment,
            // we still want the TV to update.
            DispatchQueue.main.async {
                context.coordinator.publishImageFromModel()
            }
        }
    }

    static func dismantleUIView(_ uiView: PencilKitCanvasHostView, coordinator: Coordinator) {
        coordinator.cancelPendingViewportFramePublish()
        coordinator.cancelAnimationFramePublish()
        coordinator.clearLiveStroke()
        coordinator.cancelForegroundActivationObserver()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    @MainActor
    final class Coordinator: NSObject, PKCanvasViewDelegate, UIGestureRecognizerDelegate, UITextViewDelegate {
        var parent: PencilKitCanvasRepresentable
        weak var hostView: PencilKitCanvasHostView?
        weak var canvas: PKCanvasView?
        private var publishedPresentationMode: CanvasPresentationMode
        private var publishedTextObjects: [CanvasTextObject]
        private var publishedAnimationPlaybackState: CanvasAnimationPlaybackState
        private var lastPublishedWidgetViewport: WidgetCanvasViewport?
        private var lastPublishedWidgetCount: Int = -1

        private static let targetAspect: CGFloat = 16.0 / 9.0
        private static let publishScale: CGFloat = 2
        private static let minimumZoomScale: CGFloat = 0.1
        private static let maximumZoomScale: CGFloat = 4.0
        private static let minimumContentSize = CanvasBoardMetrics.defaultUsableSize
        private static let viewportFramePublishDebounce: Duration = .milliseconds(120)
        private static let committedInkFramePublishDebounce: Duration = .milliseconds(320)
        private static let committedFrameOverscan: CGFloat = 2.0
        private static let maximumCommittedFramePixelDimension: CGFloat = 6_144
        private static let minimumLiveStrokePublishInterval: TimeInterval = 1.0 / 60.0
        private static let maximumLiveStrokePreviewPoints = 220
        private static let minimumLiveStrokeWidthPreviewScale: CGFloat = 0.45
        private static let maximumLiveStrokeWidthPreviewScale: CGFloat = 0.85
        private static let minimumRegionStrokeResizeLongestSide: CGFloat = 24
        private static let maximumRegionStrokeResizeLongestSide: CGFloat = 3_200
        private static let minimumRegionStrokeResizeScale: CGFloat = 0.12
        private static let maximumRegionStrokeResizeScale: CGFloat = 16
        private static let laserPointerLifetime: TimeInterval = 0.14
        private static let minimumRegionSelectionDragDistance: CGFloat = 8

        private var toolPicker: PKToolPicker?
        private var liveStrokeRecognizer: PencilLiveStrokeGestureRecognizer?
        private var laserStrokeRecognizer: PencilLiveStrokeGestureRecognizer?
        private var hoverRecognizer: PencilHoverGestureRecognizer?
        private var writeRecognizer: PencilWriteGestureRecognizer?
        private var lastHoverPoint: CGPoint?
        private var lastHoverAltitude: CGFloat = .pi / 2
        private var lastHoverAzimuth: CGFloat = 0
        private var pendingHoverLiftWorkItem: DispatchWorkItem?
        private var textPlacementRecognizer: UITapGestureRecognizer?
        private var textSelectionTapRecognizer: UITapGestureRecognizer?
        private var textSelectionDoubleTapRecognizer: UITapGestureRecognizer?
        private var textSelectionPanRecognizer: CanvasObjectDragGestureRecognizer?
        private var selectionLongPressRecognizer: UILongPressGestureRecognizer?
        private var textEditorDismissRecognizer: UITapGestureRecognizer?
        private var regionSelectionRecognizer: PencilLiveStrokeGestureRecognizer?
        private var geometryCreationRecognizer: PencilLiveStrokeGestureRecognizer?
        private var appliedViewportCommandID: CanvasViewportCommand.ID?
        private var appliedToolCommandID: CanvasToolCommand.ID?
        private var appliedObjectCommandID: CanvasObjectCommand.ID?
        private var foregroundActivationObserver: NSObjectProtocol?
        private var willEnterForegroundObserver: NSObjectProtocol?
        private var willResignActiveObserver: NSObjectProtocol?
        private var didRestoreInitialViewport = false
        private var fittedBackground: CanvasBackground?
        private var configuredBoundsSize: CGSize = .zero
        private var usableCanvasSize = CanvasBoardMetrics.defaultUsableSize
        private var didSetInitialContentOffset = false
        private var viewportFramePublishTask: Task<Void, Never>?
        private var animationFramePublishTask: Task<Void, Never>?
        private var objectDragDisplayLink: CADisplayLink?
        private var hasPendingObjectDragPublish = false
        private var dragCachedDrawingImage: UIImage?
        private let objectDragRenderQueue = DispatchQueue(label: "com.mathboard.canvas.drag-render", qos: .userInteractive)
        private var objectDragRenderGeneration: Int = 0
        private var objectDragRenderInProgress = false
        // Text layer pre-rendered on the main thread once per drag (source rect
        // doesn't change while an object is being dragged, so this never needs
        // re-rendering mid-drag). Cleared on drag end.
        private var dragTextLayerCache: (sourceRect: CGRect, destinationSize: CGSize, image: UIImage)?
        private var isUsingPencilKitTool = false
        private var needsCommittedInkFrameRefresh = false
        private var committedFrameBackgroundCache: CommittedFrameBackgroundCache?
        private var committedFrameImageAssetDirectoryURL: URL?
        private var committedFrameImageCache: [String: UIImage] = [:]
        private var lastLiveStrokePublishTime: TimeInterval = 0
        private var activeLiveStrokeColor: CanvasStrokeColor?
        private var activeLiveStrokeWidth: CGFloat?
        private var activeLiveStrokeTool: ActiveLiveStrokeTool?
        private var activeTextColor: CanvasStrokeColor?
        private var activeTextFontSize: CGFloat = 28
        private var activeTextIsBold = false
        private var activeTextIsItalic = false
        private var activeTextIsUnderlined = false
        private var activeTextFontName: String?
        private var isTextSelectionEnabled = false
        private var isRegionSelectionEnabled = false
        private var activeSelectionTarget: CanvasToolCommand.SelectionTarget = .object
        private var activeRegionSelectionMode: CanvasToolCommand.SelectionMode = .marquee
        private var activeSelectionBehavior: CanvasToolCommand.SelectionBehavior = .single
        private var activeExtractAction: CanvasToolCommand.ExtractAction = .copy
        private var activeRegionSelection: RegionSelection?
        private var activeRegionSourcePoints: [CGPoint] = []
        private var activeRegionOverlayPoints: [CGPoint] = []
        private var activeRegionConsumedSampleCount = 0
        private var isActiveRegionSelectionDrag = false
        private var activeRegionSelectedTextObjectIDs: Set<UUID> = []
        private var activeRegionSelectedImageObjectIDs: Set<UUID> = []
        private var activeRegionSelectedGeometryObjectIDs: Set<UUID> = []
        private var activeRegionSelectedStrokeIndexes: Set<Int> = []
        private var activeGroupTransform: GroupTransformKind?
        private var activeGroupStartSourcePoint: CGPoint = .zero
        private var activeGroupStartBounds: CGRect = .null
        private var activeGroupStartCenter: CGPoint = .zero
        private var activeGroupRotationCenter: CGPoint?
        private var activeGroupStartRotationCenter: CGPoint = .zero
        private var activeGroupSelectionCorners: [CGPoint] = []
        private var activeGroupStartSelectionCorners: [CGPoint] = []
        private var activeGroupStartAngle: CGFloat = 0
        private var activeGroupStartTextObjects: [CanvasTextObject] = []
        private var activeGroupStartImageObjects: [CanvasImageObject] = []
        private var activeGroupStartGeometryObjects: [CanvasGeometryObject] = []
        private var activeGroupStartDrawing = PKDrawing()
        private var activeGroupStartStrokes: [(index: Int, stroke: PKStroke)] = []
        private var pendingGroupTransformedDrawing: PKDrawing?
        private var isApplyingLiveStrokeTransform = false
        var hasActiveStrokeTransformPreview: Bool {
            !activeGroupStartStrokes.isEmpty
        }
        private var selectedTextObjectID: UUID?
        private var lastSelectedTextObjectID: UUID?
        private var selectedImageObjectID: UUID?
        private var lastSelectedImageObjectID: UUID?
        private var movingTextObjectID: UUID?
        private var movingImageObjectID: UUID?
        private var movingTextObjectStartOrigin: CGPoint = .zero
        private var movingImageObjectStartOrigin: CGPoint = .zero
        private var movingTextStartSourcePoint: CGPoint = .zero
        private var movingImageStartSourcePoint: CGPoint = .zero
        private var resizingTextObjectID: UUID?
        private var resizingTextObjectStartSize: CGSize = .zero
        private var resizingTextStartAnchorSourcePoint: CGPoint = .zero
        private var resizingTextStartRotation: CGFloat = 0
        private var rotatingTextObjectID: UUID?
        private var rotatingTextStartRotation: CGFloat = 0
        private var rotatingTextStartAngle: CGFloat = 0
        private var resizingImageObjectID: UUID?
        private var resizingImageObjectStartSize: CGSize = .zero
        private var resizingImageStartAnchorSourcePoint: CGPoint = .zero
        private var resizingImageStartRotation: CGFloat = 0
        private var rotatingImageObjectID: UUID?
        private var rotatingImageStartRotation: CGFloat = 0
        private var rotatingImageStartAngle: CGFloat = 0
        private var selectedGeometryObjectID: UUID?
        private var lastSelectedGeometryObjectID: UUID?
        private var movingGeometryObjectID: UUID?
        private var movingGeometryObjectStartOrigin: CGPoint = .zero
        private var movingGeometryObjectStartPivot: CGPoint?
        private var movingGeometryStartSourcePoint: CGPoint = .zero
        private var resizingGeometryObjectID: UUID?
        private var resizingGeometryObjectStartOrigin: CGPoint = .zero
        private var resizingGeometryObjectStartSize: CGSize = .zero
        private var resizingGeometryStartAnchorSourcePoint: CGPoint = .zero
        private var resizingGeometryStartPivot: CGPoint = .zero
        private var resizingGeometryStartRotation: CGFloat = 0
        private var resizingGeometryStartLocalPoint: CGPoint = .zero
        private var rotatingGeometryObjectID: UUID?
        private var rotatingGeometryStartRotation: CGFloat = 0
        private var rotatingGeometryStartAngle: CGFloat = 0
        private var pivotDraggingGeometryObjectID: UUID?
        private var apexDraggingGeometryObjectID: UUID?
        private var pendingGeometryHandleHit: (id: UUID, kind: GeometryHandleKind)?
        private var creatingGeometryObjectID: UUID?
        private var creatingGeometryStartSourcePoint: CGPoint = .zero
        private var creatingGeometryConsumedSampleCount = 0
        private var activeGeometryConfig: GeometryToolConfig?
        private var coverCreationRecognizer: PencilLiveStrokeGestureRecognizer?
        private var activeCoverConfig: CoverToolConfig?
        private var creatingCoverObjectID: UUID?
        private var creatingCoverSourcePoints: [CGPoint] = []
        private var creatingCoverConsumedSampleCount = 0
        private var activeLaserDuration: TimeInterval = 0
        private var activeLaserMode: CanvasToolCommand.LaserMode = .trail
        private var laserClearTask: Task<Void, Never>?
        private weak var activeTextEditor: UITextView?
        private var activeTextObjectID: UUID?
        private var isApplyingTextEditorUpdate = false
        private var latestLocalCanvasDrawing: PKDrawing?
        private var isWaitingForModelDrawingToCatchUp = false
        private var deferredEraserExitToolCommandID: CanvasToolCommand.ID?

        private struct CommittedFrameBackgroundCache {
            let pdfURL: URL
            let pageIndex: Int
            let page: PDFPage
            let pageBounds: CGRect
        }

        // @unchecked Sendable: UIImage and PDFPage are not formally Sendable but
        // are safe to read from a background UIGraphicsImageRenderer closure —
        // all access is read-only and within a single renderer context.
        private struct DragRenderSnapshot: @unchecked Sendable {
            let sourceRect: CGRect
            let visibleSourceRect: CGRect
            let destinationSize: CGSize
            let rendererScale: CGFloat
            let drawingImage: UIImage
            let usableCanvasSize: CGSize
            let deskColor: CanvasStrokeColor
            let backgroundCache: CommittedFrameBackgroundCache?
            let imageLayerPosition: CanvasObjectLayerState.ImageLayerPosition
            // Text objects are pre-rendered to a transparent UIImage on the main
            // thread (see renderTextLayerImage) so the background render queue
            // never calls CanvasMathTextRenderer, which asserts MainActor isolation.
            let textLayerImage: UIImage?
            let imageObjects: [CanvasImageObject]
            let loadedImages: [String: UIImage]
            let geometryObjects: [CanvasGeometryObject]
            let coverObjects: [CanvasCoverObject]
        }

        private enum ActiveLiveStrokeTool {
            case pen
            case fountainPen
            case marker
            case laser
        }

        struct GeometryToolConfig {
            var shape: CanvasGeometryShape
            var strokeColor: CanvasStrokeColor
            var strokeWidth: CGFloat
            var fillColor: CanvasStrokeColor
            var fillOpacity: CGFloat
            var polygonSides: Int
            var arrow: CanvasGeometryArrow
        }

        struct CoverToolConfig {
            var color: CanvasStrokeColor
            var mode: CanvasToolCommand.SelectionMode
        }

        private enum RegionSelection {
            case lasso([CGPoint])
            case marquee(CGRect)

            var bounds: CGRect {
                switch self {
                case .lasso(let points):
                    guard let first = points.first else { return .null }
                    return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { rect, point in
                        rect.union(CGRect(origin: point, size: .zero))
                    }
                case .marquee(let rect):
                    return rect
                }
            }

            func intersects(_ rect: CGRect) -> Bool {
                guard !rect.isNull, !rect.isEmpty, bounds.intersects(rect) else { return false }
                switch self {
                case .marquee(let selectionRect):
                    return selectionRect.intersects(rect)
                case .lasso(let points):
                    guard points.count > 2 else { return false }
                    let testPoints = [
                        CGPoint(x: rect.midX, y: rect.midY),
                        CGPoint(x: rect.minX, y: rect.minY),
                        CGPoint(x: rect.maxX, y: rect.minY),
                        CGPoint(x: rect.minX, y: rect.maxY),
                        CGPoint(x: rect.maxX, y: rect.maxY)
                    ]
                    return testPoints.contains { contains($0) }
                }
            }

            private func contains(_ point: CGPoint) -> Bool {
                guard case .lasso(let points) = self, points.count > 2 else { return false }
                var isInside = false
                var previous = points[points.count - 1]
                for current in points {
                    let crossesY = (current.y > point.y) != (previous.y > point.y)
                    if crossesY {
                        let denominator = previous.y - current.y
                        guard abs(denominator) > 0.0001 else {
                            previous = current
                            continue
                        }
                        let xIntersection = (previous.x - current.x) * (point.y - current.y) / denominator + current.x
                        if point.x < xIntersection {
                            isInside.toggle()
                        }
                    }
                    previous = current
                }
                return isInside
            }
        }

        init(parent: PencilKitCanvasRepresentable) {
            self.parent = parent
            self.publishedPresentationMode = parent.presentationMode
            self.publishedTextObjects = parent.textObjects
            self.publishedAnimationPlaybackState = parent.animationPlaybackState
            super.init()
            subscribeToForegroundActivation()
        }

        // MARK: - Foreground activation restore

        private func subscribeToForegroundActivation() {
            // Phase 1 — willEnterForeground: restore canvas opacity SYNCHRONOUSLY.
            // This fires before UIKit delivers any touch events from the pencil tap
            // that activated the app, so canvas.layer.opacity = 1 is guaranteed to
            // be set before the activation touch reaches PKCanvasView.
            //
            // IMPORTANT: only restore opacity here — do NOT call becomeFirstResponder()
            // or applyToolCommandIfNeeded() at this stage. The window is not yet key
            // during willEnterForeground, so calling becomeFirstResponder() too early
            // breaks UIKit's activation sequence and leaves PencilKit unable to process
            // pencil input (drawing fails on both teacher iPad and secondary display).
            willEnterForegroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let canvas = self.canvas else { return }
                    if self.hasActiveStrokeTransformPreview {
                        self.commitPendingGroupStrokeTransform(on: canvas)
                        self.clearLiveTransformedStrokes()
                        self.clearObjectDragState()
                        self.stopObjectDragPublishLink()
                    } else {
                        self.setCanvasHiddenForLiveStrokeTransform(false, on: canvas)
                        self.hostView?.strokeTransformPreviewView.clear()
                    }
                    MBDiagnosticLogger.emit("Canvas", "earlyOpacityRestoreOnWillEnterForeground")
                }
            }
            // Phase 2 — didBecomeActive: full restore (drawing policy, first responder,
            // tool). Uses Task { @MainActor } so it runs after UIKit has finished its own
            // activation sequence. Running synchronously here (MainActor.assumeIsolated)
            // was found to break PencilKit — becomeFirstResponder() mid-activation breaks
            // the drawing gesture recognizer, causing all drawing to fail.
            foregroundActivationObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.restoreDrawingInputAfterActivation()
                }
            }
            // Diagnostic: log canvas first-responder and gesture state at the moment
            // the app resigns active (split-view focus change or full background entry).
            // This helps trace why drawing breaks after a stroke on an inactive canvas.
            willResignActiveObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let canvas = self.canvas else { return }
                    MBDiagnosticLogger.emit("Canvas", "willResignActive", extra: [
                        "isFirstResponder": "\(canvas.isFirstResponder)",
                        "gestureEnabled": "\(canvas.drawingGestureRecognizer.isEnabled)"
                    ])
                }
            }
        }

        func cancelForegroundActivationObserver() {
            if let observer = willEnterForegroundObserver {
                NotificationCenter.default.removeObserver(observer)
                willEnterForegroundObserver = nil
            }
            if let observer = foregroundActivationObserver {
                NotificationCenter.default.removeObserver(observer)
                foregroundActivationObserver = nil
            }
            if let observer = willResignActiveObserver {
                NotificationCenter.default.removeObserver(observer)
                willResignActiveObserver = nil
            }
        }

        // Called async (Task { @MainActor }) when the app is fully active.
        // Handles drawing policy, first-responder, and tool re-application.
        // Canvas opacity is handled earlier in the willEnterForeground phase;
        // this method also restores opacity as a belt-and-suspenders for cases
        // where willEnterForeground did not fire (e.g. slide-over/focus changes).
        private func restoreDrawingInputAfterActivation() {
            guard let canvas else { return }
            canvas.drawingPolicy = .anyInput
            let becameFirstResponder = canvas.becomeFirstResponder()
            MBDiagnosticLogger.emit("Canvas", "restoreActivation-becomeFirstResponder", extra: [
                "result": "\(becameFirstResponder)",
                "isFirstResponder": "\(canvas.isFirstResponder)"
            ])
            // Unconditionally restore canvas visibility and clear any stale preview
            // overlay. Safe to call even when no transform was in progress.
            if hasActiveStrokeTransformPreview {
                commitPendingGroupStrokeTransform(on: canvas)
                clearLiveTransformedStrokes()
                clearObjectDragState()
                stopObjectDragPublishLink()
            } else {
                setCanvasHiddenForLiveStrokeTransform(false, on: canvas)
                hostView?.strokeTransformPreviewView.clear()
            }
            appliedToolCommandID = nil
            _ = applyToolCommandIfNeeded(parent.toolCommand, to: canvas)
            // Cycle the drawing gesture recognizer only when the current tool uses it.
            // This resets any stuck .failed/.cancelled state caused by the activation
            // pencil touch reaching the canvas mid-recognizer-setup. We skip the cycle
            // for select/laser/cover/idle tools, which intentionally leave the recognizer
            // disabled — re-enabling it for those tools would incorrectly allow ink drawing.
            if canvas.drawingGestureRecognizer.isEnabled {
                canvas.drawingGestureRecognizer.isEnabled = false
                canvas.drawingGestureRecognizer.isEnabled = true
            }
            // Cycle the region-selection recognizer unconditionally. Unlike the drawing
            // gesture, it is always enabled (control is via isRegionSelectionEnabled flag),
            // so there is no isEnabled guard. No active lasso is in progress here — the
            // app just became active — so the cycle is safe and resets any stuck state
            // that would cause the extract lasso to silently fail until a slide switch.
            if let regionSelectionRecognizer {
                regionSelectionRecognizer.isEnabled = false
                regionSelectionRecognizer.isEnabled = true
            }
            MBDiagnosticLogger.emit("Canvas", "restoredAfterForegroundActivation")
            // Deferred safety-net: if the activation pencil tap lands on a selection handle
            // it can briefly trigger beginGroupTransform (opacity=0) after the willEnterForeground
            // restore. 200ms is enough for all touch-end callbacks to settle.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self, let canvas = self.canvas else { return }
                if self.hasActiveStrokeTransformPreview {
                    // Still "active" 200ms post-activation — the .ended callback didn't
                    // fire for the tap; force-commit so the canvas becomes visible.
                    self.commitPendingGroupStrokeTransform(on: canvas)
                    self.clearLiveTransformedStrokes()
                    self.clearObjectDragState()
                    self.stopObjectDragPublishLink()
                } else {
                    self.setCanvasHiddenForLiveStrokeTransform(false, on: canvas)
                    self.hostView?.strokeTransformPreviewView.clear()
                }
                MBDiagnosticLogger.emit("Canvas", "deferredActivationRestore")
            }
        }

        func installToolPicker(on canvas: PKCanvasView, isVisible: Bool) {
            guard isVisible else {
                toolPicker?.removeObserver(canvas)
                toolPicker = nil
                return
            }

            let picker = toolPicker ?? PKToolPicker()
            picker.addObserver(canvas)
            picker.setVisible(true, forFirstResponder: canvas)
            canvas.becomeFirstResponder()
            self.toolPicker = picker
        }

        func updateToolPickerVisibility(isVisible: Bool, for canvas: PKCanvasView) {
            if isVisible {
                installToolPicker(on: canvas, isVisible: true)
                canvas.becomeFirstResponder()
            } else {
                toolPicker?.setVisible(false, forFirstResponder: canvas)
                toolPicker?.removeObserver(canvas)
                toolPicker = nil
            }
        }

        func noteModelDrawingSeen(_ modelDrawing: PKDrawing) {
            guard isWaitingForModelDrawingToCatchUp,
                  let latestLocalCanvasDrawing,
                  modelDrawing == latestLocalCanvasDrawing else {
                return
            }
            isWaitingForModelDrawingToCatchUp = false
            self.latestLocalCanvasDrawing = nil
        }

        func shouldSkipStaleDrawingReset(
            modelDrawing: PKDrawing,
            canvasDrawing: PKDrawing,
            reason: String
        ) -> Bool {
            guard isWaitingForModelDrawingToCatchUp,
                  let latestLocalCanvasDrawing,
                  canvasDrawing == latestLocalCanvasDrawing,
                  modelDrawing != latestLocalCanvasDrawing else {
                return false
            }

            MBDiagnosticLogger.emit("Canvas", "skippedStaleDrawingReset", extra: [
                "canvasStrokes": "\(canvasDrawing.strokes.count)",
                "modelStrokes": "\(modelDrawing.strokes.count)",
                "reason": reason
            ])
            return true
        }

        @discardableResult
        func applyToolCommandIfNeeded(_ command: CanvasToolCommand?, to canvas: PKCanvasView) -> Bool {
            guard let command, appliedToolCommandID != command.id else { return false }
            if shouldDeferEraserExit(command, on: canvas) {
                appliedToolCommandID = command.id
                deferredEraserExitToolCommandID = command.id
                latestLocalCanvasDrawing = canvas.drawing
                isWaitingForModelDrawingToCatchUp = true
                parent.drawing = canvas.drawing
                MBDiagnosticLogger.emit("Tool", "deferredEraserExit", extra: [
                    "target": command.action.diagnosticName,
                    "strokes": "\(canvas.drawing.strokes.count)"
                ])
                Task { @MainActor [weak self, weak canvas] in
                    await Task.yield()
                    guard let self, let canvas else { return }
                    self.appliedToolCommandID = nil
                    _ = self.applyToolCommandIfNeeded(command, to: canvas)
                }
                return true
            }
            appliedToolCommandID = command.id
            if deferredEraserExitToolCommandID == command.id {
                deferredEraserExitToolCommandID = nil
            }
            guard parent.allowsWidgetAuthoring || command.action.isAllowedWithoutObjectAuthoring else {
                finishTextEditing()
                isTextSelectionEnabled = false
                isRegionSelectionEnabled = false
                activeCoverConfig = nil
                activeRegionSelection = nil
                setSelectedTextObjectID(nil)
                setSelectedGeometryObjectID(nil)
                hostView?.textPlacementOverlayView.acceptsTextPlacement = false
                hostView?.regionSelectionOverlayView.acceptsRegionSelectionInput = false
                coverCreationRecognizer?.isEnabled = false
                geometryCreationRecognizer?.isEnabled = false
                updateHostTextObjects(using: canvas)
                updateHostGeometryObjects(using: canvas)
                return true
            }

            // Geometry creation is only active for the geometry tool; the
            // `.geometry` case re-enables it. Clearing here keeps every other
            // tool from leaving a live create gesture armed.
            geometryCreationRecognizer?.isEnabled = false
            if case .geometry = command.action {} else {
                activeGeometryConfig = nil
                finishCreatingGeometryObject(commit: false)
            }

            // Cover (tape) creation is only active for the cover tool.
            coverCreationRecognizer?.isEnabled = false
            if case .cover = command.action {} else {
                activeCoverConfig = nil
                creatingCoverSourcePoints = []
                creatingCoverConsumedSampleCount = 0
            }

            MBDiagnosticLogger.emit("Tool", command.action.diagnosticName)

            // If a stroke-transform drag was in progress, commit and clean up
            // before switching tools. Without this, the canvas can be left hidden
            // (opacity=0) with a stale frozenInkImageView sitting on top, causing
            // already-erased strokes to appear to reappear after tool switches.
            if hasActiveStrokeTransformPreview {
                commitPendingGroupStrokeTransform(on: canvas)
                clearLiveTransformedStrokes()
                clearObjectDragState()
                stopObjectDragPublishLink()
                MBDiagnosticLogger.emit("Canvas", "toolSwitch-committedActiveTransform")
            }

            switch command.action {
            case .idle:
                finishTextEditing()
                activeLiveStrokeColor = nil
                activeLiveStrokeWidth = nil
                activeLiveStrokeTool = nil
                activeTextColor = nil
                isTextSelectionEnabled = false
                isRegionSelectionEnabled = false
                setSelectedTextObjectID(nil)
                activeLaserDuration = 0
                liveStrokeRecognizer?.isEnabled = false
                liveStrokeRecognizer?.cancelsTouchesInView = false
                canvas.drawingGestureRecognizer.isEnabled = false
                canvas.panGestureRecognizer.minimumNumberOfTouches = 2
                hostView?.laserOverlayView.acceptsLaserInput = false
                hostView?.textPlacementOverlayView.acceptsTextPlacement = false
                hostView?.regionSelectionOverlayView.acceptsRegionSelectionInput = false
                clearRegionSelection()
                updateHostTextObjects(using: canvas)
                clearLaserOverlay()
            case .select(let target, let mode, let behavior, let extractAction):
                finishTextEditing()
                activeLiveStrokeColor = nil
                activeLiveStrokeWidth = nil
                activeLiveStrokeTool = nil
                activeTextColor = nil
                let didSelectionConfigurationChange = activeSelectionTarget != target
                    || activeRegionSelectionMode != mode
                    || activeSelectionBehavior != behavior
                activeSelectionTarget = target
                isTextSelectionEnabled = target == .object
                isRegionSelectionEnabled = target == .region || mode != .tap
                activeRegionSelectionMode = mode
                activeSelectionBehavior = behavior
                if let extractAction {
                    activeExtractAction = extractAction
                }
                if target == .region {
                    setSelectedTextObjectID(nil)
                } else if didSelectionConfigurationChange {
                    clearRegionSelection()
                }
                activeLaserDuration = 0
                liveStrokeRecognizer?.isEnabled = false
                liveStrokeRecognizer?.cancelsTouchesInView = false
                canvas.drawingGestureRecognizer.isEnabled = false
                canvas.panGestureRecognizer.minimumNumberOfTouches = 2
                hostView?.laserOverlayView.acceptsLaserInput = false
                hostView?.textPlacementOverlayView.acceptsTextPlacement = false
                hostView?.regionSelectionOverlayView.acceptsRegionSelectionInput = false
                updateHostTextObjects(using: canvas)
                clearLaserOverlay()
            case .copySelection:
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    if self.activeSelectionTarget == .region {
                        self.copySelectedRegionToPasteboard(using: canvas)
                    } else {
                        self.copySelectedSemanticObjectToPasteboard(using: canvas)
                    }
                }
            case .pasteSelection:
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    if self.activeSelectionTarget == .region {
                        self.pasteExtractedImageFromPasteboard(using: canvas)
                    } else {
                        self.pasteClipboardObjectFromPasteboard(using: canvas)
                    }
                }
            case .duplicateSelection:
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.duplicateSelectedTextObject(using: canvas)
                }
            case .deleteSelection:
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.deleteSelectedTextObject(using: canvas)
                }
            case .extractSelectionAsImageSticker:
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.extractSelectedRegionAsImageSticker(using: canvas)
                }
            case .sendSelectionToNextSlide:
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.sendSelectedRegionToNextSlide(using: canvas)
                }
            case .setExtractAction(let action):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.activeExtractAction = action
                    _ = self.performActiveExtractActionIfPossible(using: canvas)
                }
            case .pen(let color, let width):
                finishTextEditing()
                let markerFallbackWidth: CGFloat? = {
                    switch width {
                    case 25: return 12
                    case 26: return 14
                    case 27: return 16
                    default: return nil
                    }
                }()
                let shouldUseWidePenFallback = markerFallbackWidth != nil
                let inkType: PKInkingTool.InkType = shouldUseWidePenFallback ? .marker : .pen
                let clampedWidth = clampedWidth(markerFallbackWidth ?? width, for: inkType)
                activeLiveStrokeColor = color
                activeLiveStrokeWidth = clampedWidth
                activeLiveStrokeTool = .pen
                activeTextColor = nil
                isTextSelectionEnabled = false
                isRegionSelectionEnabled = false
                setSelectedTextObjectID(nil)
                activeLaserDuration = 0
                liveStrokeRecognizer?.isEnabled = true
                liveStrokeRecognizer?.cancelsTouchesInView = false
                canvas.drawingGestureRecognizer.isEnabled = true
                canvas.panGestureRecognizer.minimumNumberOfTouches = 1
                hostView?.laserOverlayView.acceptsLaserInput = false
                hostView?.textPlacementOverlayView.acceptsTextPlacement = false
                hostView?.regionSelectionOverlayView.acceptsRegionSelectionInput = false
                clearRegionSelection()
                updateHostTextObjects(using: canvas)
                clearLaserOverlay()
                canvas.tool = PKInkingTool(inkType, color: color.uiColor, width: clampedWidth)
            case .fountainPen(let color, let width):
                finishTextEditing()
                let clampedWidth = clampedWidth(width, for: .fountainPen)
                activeLiveStrokeColor = color
                activeLiveStrokeWidth = clampedWidth
                activeLiveStrokeTool = .fountainPen
                activeTextColor = nil
                isTextSelectionEnabled = false
                isRegionSelectionEnabled = false
                setSelectedTextObjectID(nil)
                activeLaserDuration = 0
                liveStrokeRecognizer?.isEnabled = true
                liveStrokeRecognizer?.cancelsTouchesInView = false
                canvas.drawingGestureRecognizer.isEnabled = true
                canvas.panGestureRecognizer.minimumNumberOfTouches = 1
                hostView?.laserOverlayView.acceptsLaserInput = false
                hostView?.textPlacementOverlayView.acceptsTextPlacement = false
                hostView?.regionSelectionOverlayView.acceptsRegionSelectionInput = false
                clearRegionSelection()
                updateHostTextObjects(using: canvas)
                clearLaserOverlay()
                canvas.tool = PKInkingTool(.fountainPen, color: color.uiColor, width: clampedWidth)
            case .marker(let color, let width):
                finishTextEditing()
                let clampedWidth = clampedWidth(width, for: .marker)
                activeLiveStrokeColor = color
                activeLiveStrokeWidth = clampedWidth
                activeLiveStrokeTool = .marker
                activeTextColor = nil
                isTextSelectionEnabled = false
                isRegionSelectionEnabled = false
                setSelectedTextObjectID(nil)
                activeLaserDuration = 0
                liveStrokeRecognizer?.isEnabled = true
                liveStrokeRecognizer?.cancelsTouchesInView = false
                canvas.drawingGestureRecognizer.isEnabled = true
                canvas.panGestureRecognizer.minimumNumberOfTouches = 1
                hostView?.laserOverlayView.acceptsLaserInput = false
                hostView?.textPlacementOverlayView.acceptsTextPlacement = false
                hostView?.regionSelectionOverlayView.acceptsRegionSelectionInput = false
                clearRegionSelection()
                updateHostTextObjects(using: canvas)
                clearLaserOverlay()
                canvas.tool = PKInkingTool(
                    .marker,
                    color: color.uiColor,
                    width: clampedWidth
                )
            case .eraser(let mode, let width):
                finishTextEditing()
                activeLiveStrokeColor = nil
                activeLiveStrokeWidth = nil
                activeLiveStrokeTool = nil
                activeTextColor = nil
                isTextSelectionEnabled = false
                isRegionSelectionEnabled = false
                setSelectedTextObjectID(nil)
                activeLaserDuration = 0
                liveStrokeRecognizer?.isEnabled = false
                liveStrokeRecognizer?.cancelsTouchesInView = false
                canvas.drawingGestureRecognizer.isEnabled = true
                canvas.panGestureRecognizer.minimumNumberOfTouches = 1
                hostView?.laserOverlayView.acceptsLaserInput = false
                hostView?.textPlacementOverlayView.acceptsTextPlacement = false
                hostView?.regionSelectionOverlayView.acceptsRegionSelectionInput = false
                clearRegionSelection()
                updateHostTextObjects(using: canvas)
                clearLaserOverlay()
                let eraserType = mode.pencilKitType
                canvas.tool = PKEraserTool(eraserType, width: clampedWidth(width, for: eraserType))
            case .laser(let color, let diameter, let duration, let mode):
                finishTextEditing()
                activeLiveStrokeColor = color
                activeLiveStrokeWidth = min(max(diameter, 8), 84)
                activeLiveStrokeTool = .laser
                activeTextColor = nil
                isTextSelectionEnabled = false
                isRegionSelectionEnabled = false
                setSelectedTextObjectID(nil)
                activeLaserDuration = min(max(duration, 0), 10)
                activeLaserMode = mode
                liveStrokeRecognizer?.isEnabled = false
                liveStrokeRecognizer?.cancelsTouchesInView = false
                canvas.drawingGestureRecognizer.isEnabled = false
                canvas.panGestureRecognizer.minimumNumberOfTouches = 2
                hostView?.laserOverlayView.acceptsLaserInput = true
                hostView?.textPlacementOverlayView.acceptsTextPlacement = false
                hostView?.regionSelectionOverlayView.acceptsRegionSelectionInput = false
                clearRegionSelection()
                updateHostTextObjects(using: canvas)
                clearLaserOverlay()
            case .text(let color, let fontSize, let isBold, let isItalic, let isUnderlined, let fontName):
                let isStylingExistingTextObject = activeTextObjectIndex != nil
                activeLiveStrokeColor = nil
                activeLiveStrokeWidth = nil
                activeLiveStrokeTool = nil
                activeTextColor = color
                activeTextFontSize = min(max(fontSize, 8), 96)
                activeTextIsBold = isBold
                activeTextIsItalic = isItalic
                activeTextIsUnderlined = isUnderlined
                activeTextFontName = fontName?.isEmpty == true ? nil : fontName
                isTextSelectionEnabled = false
                isRegionSelectionEnabled = false
                if !isStylingExistingTextObject {
                    setSelectedTextObjectID(nil)
                }
                activeLaserDuration = 0
                liveStrokeRecognizer?.isEnabled = false
                liveStrokeRecognizer?.cancelsTouchesInView = false
                canvas.drawingGestureRecognizer.isEnabled = false
                canvas.panGestureRecognizer.minimumNumberOfTouches = 2
                hostView?.laserOverlayView.acceptsLaserInput = false
                hostView?.textPlacementOverlayView.acceptsTextPlacement = !isStylingExistingTextObject
                hostView?.regionSelectionOverlayView.acceptsRegionSelectionInput = false
                clearRegionSelection()
                updateHostTextObjects(using: canvas)
                applyActiveTextStyleToSelectedObject(using: canvas)
                clearLaserOverlay()
            case .geometry(let shape, let strokeColor, let strokeWidth, let fillColor, let fillOpacity, let polygonSides, let arrow):
                finishTextEditing()
                activeLiveStrokeColor = nil
                activeLiveStrokeWidth = nil
                activeLiveStrokeTool = nil
                activeTextColor = nil
                let isEditingSelectedGeometry = selectedGeometryObjectIDFromSharedState != nil || selectedGeometryObjectID != nil
                isTextSelectionEnabled = isEditingSelectedGeometry
                isRegionSelectionEnabled = false
                if !isEditingSelectedGeometry {
                    setSelectedTextObjectID(nil)
                }
                activeLaserDuration = 0
                if isEditingSelectedGeometry {
                    activeGeometryConfig = nil
                } else {
                    setSelectedGeometryObjectID(nil)
                    activeGeometryConfig = GeometryToolConfig(
                        shape: shape,
                        strokeColor: strokeColor,
                        strokeWidth: strokeWidth,
                        fillColor: fillColor,
                        fillOpacity: fillOpacity,
                        polygonSides: polygonSides,
                        arrow: arrow
                    )
                }
                liveStrokeRecognizer?.isEnabled = false
                liveStrokeRecognizer?.cancelsTouchesInView = false
                canvas.drawingGestureRecognizer.isEnabled = false
                canvas.panGestureRecognizer.minimumNumberOfTouches = 2
                activeSelectionTarget = .object
                geometryCreationRecognizer?.isEnabled = !isEditingSelectedGeometry
                hostView?.laserOverlayView.acceptsLaserInput = false
                hostView?.textPlacementOverlayView.acceptsTextPlacement = false
                hostView?.regionSelectionOverlayView.acceptsRegionSelectionInput = false
                clearRegionSelection()
                updateHostTextObjects(using: canvas)
                clearLaserOverlay()
            case .cover(let color, let mode):
                finishTextEditing()
                activeLiveStrokeColor = nil
                activeLiveStrokeWidth = nil
                activeLiveStrokeTool = nil
                activeTextColor = nil
                isTextSelectionEnabled = false
                isRegionSelectionEnabled = false
                setSelectedTextObjectID(nil)
                setSelectedGeometryObjectID(nil)
                activeLaserDuration = 0
                activeCoverConfig = CoverToolConfig(color: color, mode: mode)
                creatingCoverSourcePoints = []
                creatingCoverConsumedSampleCount = 0
                liveStrokeRecognizer?.isEnabled = false
                liveStrokeRecognizer?.cancelsTouchesInView = false
                canvas.drawingGestureRecognizer.isEnabled = false
                canvas.panGestureRecognizer.minimumNumberOfTouches = 2
                coverCreationRecognizer?.isEnabled = true
                hostView?.laserOverlayView.acceptsLaserInput = false
                hostView?.textPlacementOverlayView.acceptsTextPlacement = false
                hostView?.regionSelectionOverlayView.acceptsRegionSelectionInput = false
                clearRegionSelection()
                updateHostTextObjects(using: canvas)
                clearLaserOverlay()
            }
            return true
        }

        private func shouldDeferEraserExit(_ command: CanvasToolCommand, on canvas: PKCanvasView) -> Bool {
            guard deferredEraserExitToolCommandID != command.id,
                  canvas.tool is PKEraserTool,
                  command.action.isInkTool else {
                return false
            }
            return true
        }

        func applyObjectCommandIfNeeded(_ command: CanvasObjectCommand?, to canvas: PKCanvasView) {
            guard let command, appliedObjectCommandID != command.id else { return }
            appliedObjectCommandID = command.id
            guard parent.allowsWidgetAuthoring || command.action == .reloadObjectState else { return }

            switch command.action {
            case .insertText(let insertion):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.insertTextObject(insertion, using: canvas)
                }
            case .insertImage(let insertion):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    _ = self.saveImageObject(
                        pngData: insertion.pngData,
                        imageFileExtension: insertion.imageFileExtension,
                        frame: insertion.frame,
                        selectAfterInsert: insertion.selectAfterInsert,
                        isLocked: insertion.isLocked,
                        using: canvas
                    )
                }
            case .insertImageAtCanvasPoint(let insertion):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    let frame = self.sourceFrame(forDroppedImageInsertion: insertion, on: canvas)
                    _ = self.saveImageObject(
                        pngData: insertion.pngData,
                        imageFileExtension: insertion.imageFileExtension,
                        frame: frame,
                        selectAfterInsert: insertion.selectAfterInsert,
                        isLocked: insertion.isLocked,
                        using: canvas
                    )
                }
            case .insertImageNearViewport(let insertion):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    let frame = self.sourceFrame(forViewportImageInsertion: insertion, on: canvas)
                    _ = self.saveImageObject(
                        pngData: insertion.pngData,
                        imageFileExtension: insertion.imageFileExtension,
                        frame: frame,
                        selectAfterInsert: insertion.selectAfterInsert,
                        isLocked: insertion.isLocked,
                        using: canvas
                    )
                }
            case .insertImagesNearViewport(let insertions):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    let cascadeOffset = max(24 / max(canvas.zoomScale, 0.001), 12)
                    for (index, insertion) in insertions.enumerated() {
                        var frame = self.sourceFrame(forViewportImageInsertion: insertion, on: canvas)
                        let offset = CGFloat(index) * cascadeOffset
                        frame.origin.x += offset
                        frame.origin.y += offset
                        _ = self.saveImageObject(
                            pngData: insertion.pngData,
                            imageFileExtension: insertion.imageFileExtension,
                            frame: frame,
                            selectAfterInsert: insertion.selectAfterInsert && index == insertions.index(before: insertions.endIndex),
                            isLocked: insertion.isLocked,
                            using: canvas
                        )
                    }
                }
            case .insertLaTeX(let insertion):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.insertLaTeXObject(insertion, using: canvas)
                }
            case .updateLaTeX(let update):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.updateLaTeXObject(update, using: canvas)
                }
            case .insertWidget(let insertion):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.insertWidgetObject(insertion, using: canvas)
                }
            case .updateWidget(let update):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.updateWidgetObject(update, using: canvas)
                }
            case .updateText(let update):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.updateTextObject(update, using: canvas)
                }
            case .updateGeometry(let update):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.updateGeometryObject(update, using: canvas)
                }
            case .setTextLocked(let id, let isLocked):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.setTextObjectLocked(id, isLocked: isLocked, using: canvas)
                }
            case .clearSelection:
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.clearObjectSelection(using: canvas)
                }
            case .copy(let object):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.copySemanticObject(object, using: canvas)
                }
            case .pasteClipboard:
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.pasteClipboardObjectFromPasteboard(using: canvas)
                }
            case .duplicate(.text(let id)):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.duplicateTextObject(id, using: canvas)
                }
            case .duplicate(.image(let id)):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.duplicateImageObject(id, using: canvas)
                }
            case .delete(.text(let id)):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.deleteTextObject(id, using: canvas)
                }
            case .delete(.image(let id)):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.deleteImageObject(id, using: canvas)
                }
            case .reorderImage(let id, let action):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.reorderImageObject(id, action: action, using: canvas)
                }
            case .setImageLocked(let id, let isLocked):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.setImageObjectLocked(id, isLocked: isLocked, using: canvas)
                }
            case .setGeometryLocked(let id, let isLocked):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.setGeometryObjectLocked(id, isLocked: isLocked, using: canvas)
                }
            case .reloadObjectState:
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.reloadObjectState(using: canvas)
                }
            case .duplicate(.geometry(let id)):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.duplicateGeometryObject(id, using: canvas)
                }
            case .delete(.geometry(let id)):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.deleteGeometryObject(id, using: canvas)
                }
            case .groupSelection:
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.groupSelectedObjects(using: canvas)
                }
            case .ungroupSelection:
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.ungroupSelectedObjects(using: canvas)
                }
            case .lockSelection:
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.lockSelectedRegion(using: canvas)
                }
            case .setAnimationPreset(let target, let preset):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.parent.animationState.setPreset(preset, for: target)
                    self.updateAnimatedObjectLayers(using: canvas)
                    self.publishImageFromModel()
                }
            case .removeAnimation(let target):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.parent.animationState.removeAnimation(for: target)
                    self.updateAnimatedObjectLayers(using: canvas)
                    self.publishImageFromModel()
                }
            case .setTextEffect(let id, let preset):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.parent.animationState.setTextEffect(preset, forTextObjectID: id)
                    self.updateAnimatedObjectLayers(using: canvas)
                    self.publishImageFromModel()
                }
            case .toggleTextEffectHidden(let id):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.parent.animationState.toggleHidden(for: CanvasAnimatedObjectRef(kind: .text, id: id))
                    self.updateAnimatedObjectLayers(using: canvas)
                    self.publishImageFromModel()
                }
            case .playTextEffect(let id):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.parent.animationState.playEffect(for: CanvasAnimatedObjectRef(kind: .text, id: id))
                    self.updateAnimatedObjectLayers(using: canvas)
                    self.publishImageFromModel()
                    self.startAnimationFramePublishIfNeeded()
                }
            case .pauseTextEffect(let id):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.parent.animationState.pauseEffect(for: CanvasAnimatedObjectRef(kind: .text, id: id))
                    self.updateAnimatedObjectLayers(using: canvas)
                    self.publishImageFromModel()
                }
            case .setTextEffectRepeatMode(let id, let repeatMode):
                Task { @MainActor [weak self, weak canvas] in
                    guard let self, let canvas else { return }
                    self.parent.animationState.setRepeatMode(repeatMode, for: CanvasAnimatedObjectRef(kind: .text, id: id))
                    self.updateAnimatedObjectLayers(using: canvas)
                    self.publishImageFromModel()
                }
            }
        }

        private func clampedWidth(_ width: CGFloat, for inkType: PKInkingTool.InkType) -> CGFloat {
            let range = inkType.validWidthRange
            return min(max(width, range.lowerBound), range.upperBound)
        }

        private func clampedWidth(_ width: CGFloat, for eraserType: PKEraserTool.EraserType) -> CGFloat {
            let range = eraserType.validWidthRange
            return min(max(width, range.lowerBound), range.upperBound)
        }

        func configureViewport(for canvas: PKCanvasView) {
            canvas.minimumZoomScale = Self.minimumZoomScale
            canvas.maximumZoomScale = Self.maximumZoomScale
            canvas.bounces = false
            canvas.bouncesZoom = false
            canvas.alwaysBounceHorizontal = false
            canvas.alwaysBounceVertical = false
            canvas.scrollsToTop = false

            let boundsSize = canvas.bounds.size
            guard boundsSize.width > 0, boundsSize.height > 0 else { return }

            let minimumZoomScale = minimumCenteredBoardZoom(
                for: boundsSize,
                drawableSize: usableCanvasSize
            )
            if abs(canvas.minimumZoomScale - minimumZoomScale) > 0.0001 {
                canvas.minimumZoomScale = minimumZoomScale
                if canvas.zoomScale < minimumZoomScale {
                    canvas.setZoomScale(minimumZoomScale, animated: false)
                }
            }

            if configuredBoundsSize != boundsSize {
                configuredBoundsSize = boundsSize
                configureContentArea(for: canvas, boundsSize: boundsSize)
            }

            if parent.initialViewportState == nil {
                fitInitialBackgroundIfNeeded(on: canvas)
            }
            restoreInitialViewportIfNeeded(on: canvas)
        }

        private func configureContentArea(for canvas: PKCanvasView, boundsSize: CGSize) {
            let drawingOriginOffset = PencilKitCanvasGeometry.drawingOriginOffset
            let drawableSize = Self.minimumContentSize
            usableCanvasSize = drawableSize
            let contentSize = CGSize(
                width: drawingOriginOffset.x * 2 + drawableSize.width,
                height: drawingOriginOffset.y * 2 + drawableSize.height
            )
            if canvas.contentSize != contentSize {
                canvas.contentSize = contentSize
            }

            if canvas.contentInset != .zero {
                canvas.contentInset = .zero
            }
            if canvas.scrollIndicatorInsets != .zero {
                canvas.scrollIndicatorInsets = .zero
            }
            hostView?.updateUsableCanvasSize(drawableSize, using: canvas)

            if !didSetInitialContentOffset {
                didSetInitialContentOffset = true
                let initialZoom = initialBoardZoom(
                    for: canvas,
                    drawableSize: drawableSize
                )
                canvas.setZoomScale(initialZoom, animated: false)
                canvas.contentOffset = centeredBoardContentOffset(
                    for: canvas,
                    drawableSize: drawableSize,
                    zoomScale: initialZoom
                )
            }

            // Setting contentSize or zoomScale on a PKCanvasView (a UIScrollView subclass)
            // can put the drawing gesture recognizer into .failed/.cancelled. This races
            // with restoreDrawingInputAfterActivation() during full-screen transitions:
            // layout may run after the restore has already cycled the recognizer, leaving
            // it broken with no subsequent fix. Defer a cycle to after layout settles.
            if canvas.drawingGestureRecognizer.isEnabled {
                Task { @MainActor [weak self] in
                    guard let canvas = self?.canvas,
                          canvas.drawingGestureRecognizer.isEnabled else { return }
                    canvas.drawingGestureRecognizer.isEnabled = false
                    canvas.drawingGestureRecognizer.isEnabled = true
                }
            }
        }

        private func minimumCenteredBoardZoom(for boundsSize: CGSize, drawableSize: CGSize) -> CGFloat {
            let origin = PencilKitCanvasGeometry.drawingOriginOffset
            let horizontalZoom = boundsSize.width / max((origin.x + drawableSize.width / 2) * 2, 1)
            let verticalZoom = boundsSize.height / max((origin.y + drawableSize.height / 2) * 2, 1)
            return min(
                max(Self.minimumZoomScale, horizontalZoom, verticalZoom),
                Self.maximumZoomScale
            )
        }

        private func initialBoardZoom(for canvas: PKCanvasView, drawableSize: CGSize) -> CGFloat {
            let viewportSize = canvas.bounds.size
            guard viewportSize.width > 0, viewportSize.height > 0 else { return canvas.zoomScale }

            let horizontalMargin: CGFloat = 0.24
            let verticalMargin: CGFloat = 0.10
            let targetWidth = viewportSize.width * (1 - horizontalMargin)
            let targetHeight = viewportSize.height * (1 - verticalMargin)
            let fittedZoom = min(
                targetWidth / max(drawableSize.width, 1),
                targetHeight / max(drawableSize.height, 1)
            )
            return min(max(fittedZoom, canvas.minimumZoomScale), canvas.maximumZoomScale)
        }

        private func centeredBoardContentOffset(
            for canvas: PKCanvasView,
            drawableSize: CGSize,
            zoomScale: CGFloat
        ) -> CGPoint {
            let origin = PencilKitCanvasGeometry.drawingOriginOffset
            let viewportSize = canvas.bounds.size
            return CGPoint(
                x: origin.x * zoomScale + drawableSize.width * zoomScale / 2 - viewportSize.width / 2,
                y: origin.y * zoomScale + drawableSize.height * zoomScale / 2 - viewportSize.height / 2
            )
        }

        private func restoreInitialViewportIfNeeded(on canvas: PKCanvasView) {
            guard !didRestoreInitialViewport else { return }
            didRestoreInitialViewport = true
            guard let initialViewportState = parent.initialViewportState else { return }

            let clampedZoom = min(
                max(initialViewportState.zoomScale, canvas.minimumZoomScale),
                canvas.maximumZoomScale
            )
            canvas.setZoomScale(clampedZoom, animated: false)
            canvas.setContentOffset(initialViewportState.contentOffset, animated: false)
        }

        private func fitInitialBackgroundIfNeeded(on canvas: PKCanvasView) {
            guard let background = parent.background,
                  fittedBackground != background else { return }
            fittedBackground = background
            fitCombinedContentToViewfinder(on: canvas, animated: false, marginFactor: 0.92)
        }

        func applyViewportCommandIfNeeded(_ command: CanvasViewportCommand?, to canvas: PKCanvasView) {
            guard let command, appliedViewportCommandID != command.id else { return }
            appliedViewportCommandID = command.id

            switch command.action {
            case .zoomIn:
                setZoomScale(canvas.zoomScale * 1.25, on: canvas, animated: true)
            case .zoomOut:
                setZoomScale(canvas.zoomScale / 1.25, on: canvas, animated: true)
            case .reset:
                let resetZoom = initialBoardZoom(for: canvas, drawableSize: usableCanvasSize)
                canvas.setZoomScale(resetZoom, animated: true)
                canvas.setContentOffset(
                    centeredBoardContentOffset(
                        for: canvas,
                        drawableSize: usableCanvasSize,
                        zoomScale: resetZoom
                    ),
                    animated: true
                )
            case .fitToViewfinder:
                fitContentToViewfinder(on: canvas)
            }

            DispatchQueue.main.async { [weak self, weak canvas] in
                guard let self, let canvas else { return }
                self.publishViewportState(from: canvas)
                self.publishImageFromModel()
            }
        }

        private func setZoomScale(_ zoomScale: CGFloat, on canvas: PKCanvasView, animated: Bool) {
            let clampedZoom = min(max(zoomScale, canvas.minimumZoomScale), canvas.maximumZoomScale)
            let currentZoom = max(canvas.zoomScale, 0.001)
            let viewportSize = canvas.bounds.size
            guard viewportSize.width > 0, viewportSize.height > 0 else {
                canvas.setZoomScale(clampedZoom, animated: animated)
                return
            }

            let visibleCenter = CGPoint(
                x: (canvas.contentOffset.x + viewportSize.width / 2) / currentZoom,
                y: (canvas.contentOffset.y + viewportSize.height / 2) / currentZoom
            )
            let targetSize = CGSize(
                width: viewportSize.width / clampedZoom,
                height: viewportSize.height / clampedZoom
            )
            let targetRect = CGRect(
                x: visibleCenter.x - targetSize.width / 2,
                y: visibleCenter.y - targetSize.height / 2,
                width: targetSize.width,
                height: targetSize.height
            )

            canvas.zoom(to: targetRect, animated: animated)
        }

        private func fitContentToViewfinder(on canvas: PKCanvasView) {
            fitCombinedContentToViewfinder(on: canvas, animated: true, marginFactor: 0.9)
        }

        private func fitCombinedContentToViewfinder(
            on canvas: PKCanvasView,
            animated: Bool,
            marginFactor: CGFloat
        ) {
            guard let contentBounds = combinedTeachingContentBounds(),
                  contentBounds.width > 0,
                  contentBounds.height > 0 else { return }

            let viewportSize = canvas.bounds.size
            guard viewportSize.width > 0, viewportSize.height > 0 else { return }

            let viewfinder = viewfinderRect(in: viewportSize)
            let targetWidth = viewfinder.width * marginFactor
            let targetHeight = viewfinder.height * marginFactor

            let zoomByWidth = targetWidth / contentBounds.width
            let zoomByHeight = targetHeight / contentBounds.height
            let targetZoom = min(
                max(min(zoomByWidth, zoomByHeight), canvas.minimumZoomScale),
                canvas.maximumZoomScale
            )

            let newContentOffset = CGPoint(
                x: contentBounds.midX * targetZoom - viewfinder.midX,
                y: contentBounds.midY * targetZoom - viewfinder.midY
            )

            canvas.setZoomScale(targetZoom, animated: animated)
            canvas.setContentOffset(newContentOffset, animated: animated)
            hostView?.updateBackgroundFrame(using: canvas)
            hostView?.updateCanvasEdgeFrame(using: canvas)
            hostView?.updateTextObjectFrame(using: canvas)
            hostView?.updateWidgetObjectFrame(using: canvas)
        }

        private func combinedTeachingContentBounds() -> CGRect? {
            CanvasContentBounds.combinedBounds(
                drawingBounds: parent.drawing.bounds,
                backgroundSize: parent.background.flatMap { pdfPageBounds(for: $0)?.size },
                textObjects: parent.textObjects,
                canvasOrigin: PencilKitCanvasGeometry.drawingOriginOffset
            )
        }

        private func publishViewportState(from canvas: PKCanvasView) {
            parent.onViewportStateChange?(viewportState(from: canvas))
        }

        private func stabilizeBackgroundViewportIfNeeded(on canvas: PKCanvasView) {
            guard parent.background != nil else { return }

            let viewportSize = canvas.bounds.size
            guard viewportSize.width > 0, viewportSize.height > 0 else { return }

            let viewfinder = viewfinderRect(in: viewportSize)
            let overhangSlack = CGSize(
                width: max(viewfinder.width * 0.25, 160),
                height: max(viewfinder.height * 0.25, 160)
            )
            let minimumOffset = CGPoint(
                x: PencilKitCanvasGeometry.drawingOriginOffset.x * canvas.zoomScale - viewfinder.maxX + overhangSlack.width,
                y: PencilKitCanvasGeometry.drawingOriginOffset.y * canvas.zoomScale - viewfinder.maxY + overhangSlack.height
            )
            let stabilizedOffset = CGPoint(
                x: max(canvas.contentOffset.x, minimumOffset.x),
                y: max(canvas.contentOffset.y, minimumOffset.y)
            )

            guard stabilizedOffset != canvas.contentOffset else { return }
            canvas.setContentOffset(stabilizedOffset, animated: false)
        }


        private func viewportState(from canvas: PKCanvasView) -> CanvasViewportState {
            CanvasViewportState(
                zoomScale: canvas.zoomScale,
                contentOffset: canvas.contentOffset,
                minimumZoomScale: canvas.minimumZoomScale,
                maximumZoomScale: canvas.maximumZoomScale
            )
        }

        private func recenterBoardAtMinimumZoomIfNeeded(on canvas: PKCanvasView) {
            guard canvas.zoomScale <= canvas.minimumZoomScale + 0.001 else { return }

            let centeredOffset = centeredBoardContentOffset(
                for: canvas,
                drawableSize: usableCanvasSize,
                zoomScale: canvas.zoomScale
            )
            guard hypot(
                centeredOffset.x - canvas.contentOffset.x,
                centeredOffset.y - canvas.contentOffset.y
            ) > 0.5 else { return }

            canvas.setContentOffset(centeredOffset, animated: false)
        }

        func installLiveStrokeRecognizer(on canvas: PKCanvasView) {
            guard liveStrokeRecognizer == nil else { return }

            let recognizer = PencilLiveStrokeGestureRecognizer { [weak self] samples, phase in
                self?.publishLiveStroke(samples: samples, phase: phase)
            }
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            canvas.addGestureRecognizer(recognizer)
            liveStrokeRecognizer = recognizer
        }

        func installHoverRecognizer(on canvas: PKCanvasView) {
            guard hoverRecognizer == nil else { return }
            let hover = PencilHoverGestureRecognizer { [weak self] viewPoint, altitude, azimuth, phase in
                self?.handlePencilHover(viewPoint: viewPoint, altitudeAngle: altitude, azimuthAngle: azimuth, phase: phase, on: canvas)
            }
            canvas.addGestureRecognizer(hover)
            hoverRecognizer = hover

            let write = PencilWriteGestureRecognizer { [weak self] viewPoint, altitude, azimuth, phase in
                self?.handlePencilHover(viewPoint: viewPoint, altitudeAngle: altitude, azimuthAngle: azimuth, phase: phase, on: canvas)
            }
            canvas.addGestureRecognizer(write)
            writeRecognizer = write
        }

        private func handlePencilHover(
            viewPoint: CGPoint,
            altitudeAngle: CGFloat,
            azimuthAngle: CGFloat,
            phase: PencilHoverPhase,
            on canvas: PKCanvasView
        ) {
            guard let onPencilHoverUpdate = parent.onPencilHoverUpdate else { return }
            let zoomScale = max(canvas.zoomScale, 0.001)
            let drawingPoint = CGPoint(
                x: viewPoint.x / zoomScale,
                y: viewPoint.y / zoomScale
            )

            switch phase {
            case .hovering:
                pendingHoverLiftWorkItem?.cancel()
                pendingHoverLiftWorkItem = nil
                lastHoverPoint = drawingPoint
                lastHoverAltitude = altitudeAngle
                lastHoverAzimuth = azimuthAngle
                onPencilHoverUpdate(CanvasPencilHover(
                    canvasPoint: drawingPoint, altitudeAngle: altitudeAngle,
                    azimuthAngle: azimuthAngle, isWriting: false
                ))
            case .writing:
                // Belt-and-suspenders: PencilWriteGestureRecognizer fired (real-time position)
                pendingHoverLiftWorkItem?.cancel()
                pendingHoverLiftWorkItem = nil
                lastHoverPoint = drawingPoint
                lastHoverAltitude = altitudeAngle
                lastHoverAzimuth = azimuthAngle
                onPencilHoverUpdate(CanvasPencilHover(
                    canvasPoint: drawingPoint, altitudeAngle: altitudeAngle,
                    azimuthAngle: azimuthAngle, isWriting: true
                ))
            case .lifted:
                // Delay clearing: pen may be touching screen; canvasViewDidBeginUsingTool
                // fires next and will cancel this work item to show the writing indicator.
                pendingHoverLiftWorkItem?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingHoverLiftWorkItem = nil
                    MainActor.assumeIsolated { onPencilHoverUpdate(nil) }
                }
                pendingHoverLiftWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
            }
        }

        func installLaserStrokeRecognizer(on overlayView: CanvasLaserOverlayView, canvas: PKCanvasView) {
            guard laserStrokeRecognizer == nil else { return }

            let recognizer = PencilLiveStrokeGestureRecognizer { [weak self, weak overlayView, weak canvas] samples, phase in
                guard let self, let overlayView, let canvas else { return }
                if phase == .began {
                    self.parent.onInteractionBegan?()
                }
                let convertedSamples = self.canvasSamples(from: samples, overlayView: overlayView, canvas: canvas)
                self.publishLiveStroke(samples: convertedSamples, phase: phase)
            }
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            overlayView.addGestureRecognizer(recognizer)
            laserStrokeRecognizer = recognizer
        }

        func installTextPlacementRecognizer(on overlayView: CanvasTextPlacementOverlayView, canvas: PKCanvasView) {
            guard textPlacementRecognizer == nil else { return }

            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleTextPlacementTap(_:)))
            recognizer.numberOfTouchesRequired = 1
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            canvas.addGestureRecognizer(recognizer)
            textPlacementRecognizer = recognizer
        }

        func installTextSelectionRecognizers(on canvas: PKCanvasView) {
            guard textSelectionTapRecognizer == nil else { return }

            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleTextSelectionDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.numberOfTouchesRequired = 1
            doubleTap.cancelsTouchesInView = false
            doubleTap.delaysTouchesBegan = false
            doubleTap.delaysTouchesEnded = false
            doubleTap.delegate = self
            canvas.addGestureRecognizer(doubleTap)

            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTextSelectionTap(_:)))
            tap.numberOfTouchesRequired = 1
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            tap.delegate = self
            tap.require(toFail: doubleTap)
            canvas.addGestureRecognizer(tap)

            let pan = CanvasObjectDragGestureRecognizer(
                allowedTouchTypes: [.direct, .pencil],
                target: self,
                action: #selector(handleTextSelectionPan(_:))
            )
            pan.cancelsTouchesInView = true
            pan.delaysTouchesBegan = false
            pan.delaysTouchesEnded = false
            pan.delegate = self
            canvas.addGestureRecognizer(pan)
            canvas.panGestureRecognizer.require(toFail: pan)

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleSelectionLongPress(_:)))
            longPress.minimumPressDuration = 0.45
            longPress.cancelsTouchesInView = false
            longPress.delaysTouchesBegan = false
            longPress.delaysTouchesEnded = false
            longPress.delegate = self
            canvas.addGestureRecognizer(longPress)

            textSelectionTapRecognizer = tap
            textSelectionDoubleTapRecognizer = doubleTap
            textSelectionPanRecognizer = pan
            selectionLongPressRecognizer = longPress
        }

        func installTextEditorDismissRecognizer(on hostView: PencilKitCanvasHostView) {
            guard textEditorDismissRecognizer == nil else { return }

            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleTextEditorDismissTap(_:)))
            recognizer.numberOfTouchesRequired = 1
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            hostView.addGestureRecognizer(recognizer)
            textPlacementRecognizer?.require(toFail: recognizer)
            textEditorDismissRecognizer = recognizer
        }

        func installRegionSelectionRecognizer(on hostView: PencilKitCanvasHostView) {
            guard regionSelectionRecognizer == nil else { return }

            let recognizer = PencilLiveStrokeGestureRecognizer(
                allowedTouchTypes: [.direct, .pencil]
            ) { [weak self, weak hostView] samples, phase in
                guard let self, let hostView else { return }
                self.handleRegionSelectionSamples(samples, phase: phase, hostView: hostView)
            }
            recognizer.cancelsTouchesInView = false
            recognizer.delegate = self
            hostView.addGestureRecognizer(recognizer)
            regionSelectionRecognizer = recognizer
        }

        func installGeometryCreationRecognizer(on hostView: PencilKitCanvasHostView) {
            guard geometryCreationRecognizer == nil else { return }

            let recognizer = PencilLiveStrokeGestureRecognizer(
                allowedTouchTypes: [.direct, .pencil]
            ) { [weak self, weak hostView] samples, phase in
                guard let self, let hostView else { return }
                self.handleGeometryCreationSamples(samples, phase: phase, hostView: hostView)
            }
            recognizer.cancelsTouchesInView = false
            recognizer.isEnabled = false
            recognizer.delegate = self
            hostView.addGestureRecognizer(recognizer)
            geometryCreationRecognizer = recognizer
        }

        func installCoverCreationRecognizer(on hostView: PencilKitCanvasHostView) {
            guard coverCreationRecognizer == nil else { return }

            let recognizer = PencilLiveStrokeGestureRecognizer(
                allowedTouchTypes: [.direct, .pencil]
            ) { [weak self, weak hostView] samples, phase in
                guard let self, let hostView else { return }
                self.handleCoverCreationSamples(samples, phase: phase, hostView: hostView)
            }
            recognizer.cancelsTouchesInView = false
            recognizer.isEnabled = false
            recognizer.delegate = self
            hostView.addGestureRecognizer(recognizer)
            coverCreationRecognizer = recognizer
        }

        private func handleCoverCreationSamples(
            _ samples: [CanvasLiveStrokePoint],
            phase: PencilLiveStrokeGestureRecognizer.Phase,
            hostView: PencilKitCanvasHostView
        ) {
            guard let config = activeCoverConfig, let canvas else {
                creatingCoverConsumedSampleCount = 0
                return
            }

            func sourcePointFromSample(_ sample: CanvasLiveStrokePoint) -> CGPoint {
                let canvasPoint = hostView.convert(sample.location, to: canvas)
                return sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            }

            switch phase {
            case .began:
                parent.onInteractionBegan?()
                creatingCoverObjectID = nil
                creatingCoverSourcePoints = samples.map(sourcePointFromSample)
                creatingCoverConsumedSampleCount = samples.count
            case .moved:
                let newPoints = samples.dropFirst(creatingCoverConsumedSampleCount).map(sourcePointFromSample)
                creatingCoverConsumedSampleCount = samples.count
                creatingCoverSourcePoints.append(contentsOf: newPoints)
                updateCoverPreview(config: config, using: canvas)
            case .ended, .cancelled:
                let newPoints = samples.dropFirst(creatingCoverConsumedSampleCount).map(sourcePointFromSample)
                creatingCoverSourcePoints.append(contentsOf: newPoints)
                creatingCoverConsumedSampleCount = 0
                finishCover(cancelled: phase == .cancelled, using: canvas)
            }
        }

        private func coverBoundingBox(of points: [CGPoint]) -> CGRect {
            guard let first = points.first else { return .null }
            var minX = first.x, minY = first.y, maxX = first.x, maxY = first.y
            for point in points.dropFirst() {
                minX = min(minX, point.x)
                minY = min(minY, point.y)
                maxX = max(maxX, point.x)
                maxY = max(maxY, point.y)
            }
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }

        private func coverPreviewPoints(config: CoverToolConfig) -> [CGPoint] {
            switch config.mode {
            case .tap:
                let bounds = coverBoundingBox(of: creatingCoverSourcePoints)
                return [
                    CGPoint(x: bounds.minX, y: bounds.minY),
                    CGPoint(x: bounds.maxX, y: bounds.minY),
                    CGPoint(x: bounds.maxX, y: bounds.maxY),
                    CGPoint(x: bounds.minX, y: bounds.maxY)
                ]
            case .marquee:
                let bounds = coverBoundingBox(of: creatingCoverSourcePoints)
                return [
                    CGPoint(x: bounds.minX, y: bounds.minY),
                    CGPoint(x: bounds.maxX, y: bounds.minY),
                    CGPoint(x: bounds.maxX, y: bounds.maxY),
                    CGPoint(x: bounds.minX, y: bounds.maxY)
                ]
            case .lasso:
                return creatingCoverSourcePoints
            }
        }

        private func updateCoverPreview(config: CoverToolConfig, using canvas: PKCanvasView) {
            guard creatingCoverSourcePoints.count >= 2 else { return }
            let points = coverPreviewPoints(config: config)
            var coverObjects = parent.coverObjects
            if let id = creatingCoverObjectID,
               let index = coverObjects.firstIndex(where: { $0.id == id }) {
                coverObjects[index].points = points
            } else {
                let cover = CanvasCoverObject(
                    points: points,
                    red: config.color.red,
                    green: config.color.green,
                    blue: config.color.blue,
                    alpha: 1
                )
                creatingCoverObjectID = cover.id
                coverObjects.append(cover)
            }
            parent.coverObjects = coverObjects
            updateHostCoverObjects(using: canvas)
        }

        private func finishCover(cancelled: Bool, using canvas: PKCanvasView) {
            let bounds = coverBoundingBox(of: creatingCoverSourcePoints)
            let wasDrag = max(bounds.width, bounds.height) >= 12

            if cancelled || !wasDrag {
                // A tap (or cancel) is not a cover placement. Reveal/hide now
                // lives on each tape header's eye button instead of body taps.
                if let id = creatingCoverObjectID {
                    parent.coverObjects.removeAll { $0.id == id }
                }
            }
            // A real drag leaves the provisional cover in place as the final cover.
            creatingCoverObjectID = nil
            creatingCoverSourcePoints = []
            updateHostCoverObjects(using: canvas)
            publishImageFromModel()
        }

        func selectCover(id: CanvasCoverObject.ID) {
            guard parent.coverObjects.contains(where: { $0.id == id }) else { return }
            finishTextEditing()
            selectedTextObjectID = nil
            selectedImageObjectID = nil
            selectedGeometryObjectID = nil
            lastSelectedTextObjectID = nil
            lastSelectedImageObjectID = nil
            lastSelectedGeometryObjectID = nil
            clearObjectDragState()
            clearRegionSelection()
            updateSharedSelectionState()
            if let canvas {
                updateHostTextObjects(using: canvas)
                updateHostImageObjects(using: canvas)
                updateHostGeometryObjects(using: canvas)
            }
        }

        func toggleCoverReveal(id: CanvasCoverObject.ID) {
            guard parent.allowsWidgetAuthoring else { return }
            guard let index = parent.coverObjects.firstIndex(where: { $0.id == id }) else { return }
            var coverObjects = parent.coverObjects
            coverObjects[index].isRevealed.toggle()
            parent.coverObjects = coverObjects
            if let canvas {
                updateHostCoverObjects(using: canvas)
                publishImageFromModel()
            }
        }

        func deleteCover(id: CanvasCoverObject.ID) {
            guard parent.allowsWidgetAuthoring else { return }
            guard parent.coverObjects.first(where: { $0.id == id })?.isLocked != true else { return }
            let originalCount = parent.coverObjects.count
            parent.coverObjects.removeAll { $0.id == id }
            guard parent.coverObjects.count != originalCount else { return }
            if let canvas {
                updateHostCoverObjects(using: canvas)
                publishImageFromModel()
            }
        }

        func moveCover(id: CanvasCoverObject.ID, by sourceDelta: CGPoint) {
            guard parent.allowsWidgetAuthoring else { return }
            guard sourceDelta != .zero,
                  let index = parent.coverObjects.firstIndex(where: { $0.id == id }),
                  parent.coverObjects[index].isLocked == false else { return }
            var coverObjects = parent.coverObjects
            coverObjects[index].points = coverObjects[index].points.map { point in
                CGPoint(x: point.x + sourceDelta.x, y: point.y + sourceDelta.y)
            }
            parent.coverObjects = coverObjects
            if let canvas {
                updateHostCoverObjects(using: canvas)
                publishImageFromModel()
            }
        }

        func resizeCover(id: CanvasCoverObject.ID, by sourceDelta: CGPoint) {
            guard parent.allowsWidgetAuthoring else { return }
            guard sourceDelta != .zero,
                  let index = parent.coverObjects.firstIndex(where: { $0.id == id }),
                  parent.coverObjects[index].isLocked == false else { return }
            let object = parent.coverObjects[index]
            let bounds = object.boundingBox
            guard !bounds.isNull, bounds.width > 0, bounds.height > 0 else { return }
            let newWidth = max(bounds.width + sourceDelta.x, 24)
            let newHeight = max(bounds.height + sourceDelta.y, 24)
            let scaleX = newWidth / bounds.width
            let scaleY = newHeight / bounds.height
            var coverObjects = parent.coverObjects
            coverObjects[index].points = object.points.map { point in
                CGPoint(
                    x: bounds.minX + (point.x - bounds.minX) * scaleX,
                    y: bounds.minY + (point.y - bounds.minY) * scaleY
                )
            }
            parent.coverObjects = coverObjects
            if let canvas {
                updateHostCoverObjects(using: canvas)
                publishImageFromModel()
            }
        }

        func toggleCoverLock(id: CanvasCoverObject.ID) {
            guard parent.allowsWidgetAuthoring else { return }
            guard let index = parent.coverObjects.firstIndex(where: { $0.id == id }) else { return }
            var coverObjects = parent.coverObjects
            coverObjects[index].isLocked.toggle()
            parent.coverObjects = coverObjects
            if let canvas {
                updateHostCoverObjects(using: canvas)
                publishImageFromModel()
            }
        }

        func duplicateCover(id: CanvasCoverObject.ID) {
            guard parent.allowsWidgetAuthoring else { return }
            guard let original = parent.coverObjects.first(where: { $0.id == id }) else { return }
            let offset: CGFloat = 20
            let dupe = CanvasCoverObject(
                points: original.points.map { CGPoint(x: $0.x + offset, y: $0.y + offset) },
                red: original.red, green: original.green, blue: original.blue,
                alpha: original.alpha,
                isRevealed: original.isRevealed,
                isLocked: false,
                inkData: original.inkData
            )
            var coverObjects = parent.coverObjects
            coverObjects.append(dupe)
            parent.coverObjects = coverObjects
            if let canvas {
                updateHostCoverObjects(using: canvas)
                publishImageFromModel()
            }
        }

        func setCoverAlpha(id: CanvasCoverObject.ID, alpha: CGFloat) {
            guard parent.allowsWidgetAuthoring else { return }
            guard let index = parent.coverObjects.firstIndex(where: { $0.id == id }) else { return }
            var coverObjects = parent.coverObjects
            coverObjects[index].alpha = alpha
            parent.coverObjects = coverObjects
            if let canvas {
                updateHostCoverObjects(using: canvas)
            }
        }

        func setCoverColor(id: CanvasCoverObject.ID, red: CGFloat, green: CGFloat, blue: CGFloat) {
            guard parent.allowsWidgetAuthoring else { return }
            guard let index = parent.coverObjects.firstIndex(where: { $0.id == id }) else { return }
            var coverObjects = parent.coverObjects
            coverObjects[index].red = red
            coverObjects[index].green = green
            coverObjects[index].blue = blue
            parent.coverObjects = coverObjects
            if let canvas {
                updateHostCoverObjects(using: canvas)
                publishImageFromModel()
            }
        }

        private func updateHostCoverObjects(using canvas: PKCanvasView) {
            hostView?.updateCoverObjects(
                parent.coverObjects,
                using: canvas,
                showsControls: parent.allowsWidgetAuthoring
            )
        }

        private func handleGeometryCreationSamples(
            _ samples: [CanvasLiveStrokePoint],
            phase: PencilLiveStrokeGestureRecognizer.Phase,
            hostView: PencilKitCanvasHostView
        ) {
            guard let config = activeGeometryConfig, let canvas else {
                creatingGeometryConsumedSampleCount = 0
                return
            }

            func sourcePointFromSample(_ sample: CanvasLiveStrokePoint) -> CGPoint {
                let canvasPoint = hostView.convert(sample.location, to: canvas)
                return sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            }

            switch phase {
            case .began:
                guard let first = samples.first else { return }
                creatingGeometryConsumedSampleCount = samples.count
                parent.onInteractionBegan?()
                setSelectedTextObjectID(nil)
                let start = sourcePointFromSample(first)
                creatingGeometryStartSourcePoint = start
                let object = CanvasGeometryObject(
                    shape: config.shape,
                    x: start.x,
                    y: start.y,
                    width: 0,
                    height: 0,
                    strokeRed: config.strokeColor.red,
                    strokeGreen: config.strokeColor.green,
                    strokeBlue: config.strokeColor.blue,
                    strokeAlpha: config.strokeColor.alpha,
                    strokeWidth: config.strokeWidth,
                    fillRed: config.fillColor.red,
                    fillGreen: config.fillColor.green,
                    fillBlue: config.fillColor.blue,
                    fillOpacity: config.fillOpacity,
                    polygonSides: config.polygonSides,
                    arrow: config.arrow
                )
                creatingGeometryObjectID = object.id
                var geometryObjects = parent.geometryObjects
                geometryObjects.append(object)
                parent.geometryObjects = geometryObjects
                setSelectedGeometryObjectID(object.id)
                updateHostGeometryObjects(using: canvas)
            case .moved, .ended, .cancelled:
                guard let last = samples.last else { return }
                creatingGeometryConsumedSampleCount = samples.count
                let current = sourcePointFromSample(last)
                updateCreatingGeometryObject(to: current, using: canvas)
                if phase == .ended || phase == .cancelled {
                    finishCreatingGeometryObject(commit: true)
                    publishImageFromModel()
                }
            }
        }

        private func updateCreatingGeometryObject(to current: CGPoint, using canvas: PKCanvasView) {
            guard let id = creatingGeometryObjectID,
                  let index = parent.geometryObjects.firstIndex(where: { $0.id == id }) else {
                return
            }
            var geometryObjects = parent.geometryObjects
            geometryObjects[index].x = creatingGeometryStartSourcePoint.x
            geometryObjects[index].y = creatingGeometryStartSourcePoint.y
            geometryObjects[index].width = current.x - creatingGeometryStartSourcePoint.x
            geometryObjects[index].height = current.y - creatingGeometryStartSourcePoint.y
            parent.geometryObjects = geometryObjects
            updateHostGeometryObjects(using: canvas)
        }

        /// Ends any in-progress geometry create gesture. When `commit` is false
        /// or the shape is too small to be intentional, the provisional object
        /// is removed.
        private func finishCreatingGeometryObject(commit: Bool) {
            creatingGeometryConsumedSampleCount = 0
            guard let id = creatingGeometryObjectID else { return }
            creatingGeometryObjectID = nil
            guard let index = parent.geometryObjects.firstIndex(where: { $0.id == id }) else { return }
            let object = parent.geometryObjects[index]
            let isLine = object.shape == .line
            let extent = isLine
                ? hypot(object.width, object.height)
                : max(abs(object.width), abs(object.height))
            if !commit || extent < 8 {
                var geometryObjects = parent.geometryObjects
                geometryObjects.remove(at: index)
                parent.geometryObjects = geometryObjects
                if selectedGeometryObjectID == id {
                    setSelectedGeometryObjectID(nil)
                }
                if let canvas {
                    updateHostGeometryObjects(using: canvas)
                }
            } else {
                activeGeometryConfig = nil
                activeSelectionTarget = .object
                isTextSelectionEnabled = true
                isRegionSelectionEnabled = false
                geometryCreationRecognizer?.isEnabled = false
                setSelectedGeometryObjectID(id)
                if let canvas {
                    updateHostGeometryObjects(using: canvas)
                }
            }
        }

        @objc private func handleTextSelectionTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  isTextSelectionEnabled,
                  let canvas else {
                return
            }

            let location = recognizer.location(in: canvas)
            if activeTextEditor != nil {
                handleActiveTextEditorTap(atCanvasPoint: location, on: canvas)
                return
            }
            if activeSelectionTarget == .object {
                handleObjectSelectionTap(at: location, on: canvas)
                return
            }

            clearRegionSelection()
            if let handle = textHandleHit(at: location, on: canvas) {
                setSelectedTextObjectID(handle.id)
                updateHostTextObjects(using: canvas)
                return
            }
            if let handle = geometryHandleHit(at: location, on: canvas) {
                setSelectedGeometryObjectID(handle.id)
                updateHostGeometryObjects(using: canvas)
                return
            }
            if let id = hitSelectedTextObjectID(at: location, on: canvas) {
                setSelectedTextObjectID(id)
                updateHostTextObjects(using: canvas)
                return
            }
            if let id = hitSelectedGeometryObjectID(at: location, on: canvas) {
                setSelectedGeometryObjectID(id)
                updateHostGeometryObjects(using: canvas)
                return
            }
            if let object = topObjectHit(at: location, on: canvas, includeLockedImages: true) {
                switch object {
                case .text(let id):
                    setSelectedTextObjectID(id)
                case .image(let id):
                    setSelectedImageObjectID(id)
                case .geometry(let id):
                    setSelectedGeometryObjectID(id)
                }
            } else {
                setSelectedTextObjectID(nil)
            }
            updateHostTextObjects(using: canvas)
            updateHostGeometryObjects(using: canvas)
            updateHostImageObjects(using: canvas)
        }

        private func handleObjectSelectionTap(at canvasPoint: CGPoint, on canvas: PKCanvasView) {
            switch activeSelectionBehavior {
            case .single:
                handleObjectSingleSelectionTap(at: canvasPoint, on: canvas)
            case .multi:
                handleObjectMultiSelectionTap(at: canvasPoint, on: canvas)
            }
        }

        private func handleObjectSingleSelectionTap(at canvasPoint: CGPoint, on canvas: PKCanvasView) {
            if hasActiveObjectRegionSelection,
               groupTransformHit(at: canvasPoint, on: canvas) != nil {
                return
            }
            guard let object = topObjectHit(at: canvasPoint, on: canvas, includeLockedImages: true) else {
                clearSingleObjectSelection()
                clearLastSingleObjectSelection()
                clearRegionSelection()
                updateHostTextObjects(using: canvas)
                updateHostGeometryObjects(using: canvas)
                updateHostImageObjects(using: canvas)
                return
            }
            if let group = savedObjectGroup(containing: object) {
                selectSavedObjectGroup(group, on: canvas)
                return
            }

            clearRegionSelection()
            clearLastSingleObjectSelection()

            switch object {
            case .text(let id):
                setSelectedTextObjectID(id)
            case .image(let id):
                setSelectedImageObjectID(id)
            case .geometry(let id):
                setSelectedGeometryObjectID(id)
            }

            updateHostTextObjects(using: canvas)
            updateHostGeometryObjects(using: canvas)
            updateHostImageObjects(using: canvas)
        }

        private func handleObjectMultiSelectionTap(at canvasPoint: CGPoint, on canvas: PKCanvasView) {
            if hasActiveObjectRegionSelection,
               groupTransformHit(at: canvasPoint, on: canvas) != nil {
                return
            }
            guard let object = topObjectHit(at: canvasPoint, on: canvas, includeLockedImages: false) else {
                clearSingleObjectSelection()
                clearLastSingleObjectSelection()
                clearRegionSelection()
                updateHostTextObjects(using: canvas)
                updateHostGeometryObjects(using: canvas)
                updateHostImageObjects(using: canvas)
                return
            }
            if let group = savedObjectGroup(containing: object) {
                selectSavedObjectGroup(group, on: canvas)
                return
            }

            clearSingleObjectSelection()
            clearLastSingleObjectSelection()
            activeRegionSelection = nil
            activeRegionSourcePoints = []
            activeRegionOverlayPoints = []
            activeRegionSelectedStrokeIndexes = []

            switch object {
            case .text(let id):
                toggle(id, in: &activeRegionSelectedTextObjectIDs)
            case .image(let id):
                toggle(id, in: &activeRegionSelectedImageObjectIDs)
            case .geometry(let id):
                toggle(id, in: &activeRegionSelectedGeometryObjectIDs)
            }

            switch activeObjectRegionSelectionCount {
            case 0:
                clearRegionSelection()
                updateSharedSelectionState()
            case 1:
                hostView?.regionSelectionOverlayView.updateSelectedRects([])
                promoteSingleObjectRegionSelection(on: canvas)
            default:
                updateRegionSelectionHighlight(on: canvas)
                updateSharedSelectionState()
            }

            updateHostTextObjects(using: canvas)
            updateHostGeometryObjects(using: canvas)
            updateHostImageObjects(using: canvas)
        }

        @objc private func handleTextEditorDismissTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  activeTextEditor != nil,
                  let hostView else {
                return
            }

            handleActiveTextEditorTap(atHostPoint: recognizer.location(in: hostView))
        }

        @objc private func handleTextSelectionDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  isTextSelectionEnabled,
                  activeTextEditor == nil,
                  let canvas else {
                return
            }

            let location = recognizer.location(in: canvas)
            if let handle = geometryHandleHit(at: location, on: canvas),
               handle.kind == .pivot,
               let index = parent.geometryObjects.firstIndex(where: { $0.id == handle.id }) {
                parent.onInteractionBegan?()
                clearRegionSelection()
                setSelectedGeometryObjectID(handle.id)
                var geometryObjects = parent.geometryObjects
                geometryObjects[index].pivotX = nil
                geometryObjects[index].pivotY = nil
                parent.geometryObjects = geometryObjects
                updateSharedSelectionState()
                updateHostGeometryObjects(using: canvas)
                publishImageFromModel()
                return
            }

            guard let id = hitTextObjectID(at: location, on: canvas),
                  let object = parent.textObjects.first(where: { $0.id == id }) else {
                return
            }

            clearRegionSelection()
            setSelectedTextObjectID(id)
            activeTextColor = CanvasStrokeColor(red: object.red, green: object.green, blue: object.blue, alpha: object.alpha)
            activeTextFontSize = object.fontSize
            activeTextIsBold = object.isBold
            activeTextIsItalic = object.isItalic
            activeTextIsUnderlined = object.isUnderlined
            activeTextFontName = object.fontName
            updateHostTextObjects(using: canvas)
        }

        func setObjectDragUndoBatchActive(_ isActive: Bool) {
            parent.onObjectDragUndoBatchChanged?(isActive)
        }

        private func beginObjectDragInteraction() {
            parent.onInteractionBegan?()
            parent.onObjectDragUndoBatchChanged?(true)
        }

        @objc private func handleTextSelectionPan(_ recognizer: CanvasObjectDragGestureRecognizer) {
            guard isTextSelectionEnabled,
                  activeTextEditor == nil,
                  let canvas else {
                return
            }

            switch recognizer.state {
            case .began:
                let startLocation = recognizer.location(in: canvas)
                if let groupTransform = groupTransformHit(at: startLocation, on: canvas) {
                    beginGroupTransform(groupTransform, at: startLocation, on: canvas)
                    return
                }
                let geometryHandleAtStart = geometryHandleHit(at: startLocation, on: canvas) ?? pendingGeometryHandleHit
                pendingGeometryHandleHit = nil
                if let handle = textHandleHit(at: startLocation, on: canvas),
                   let object = parent.textObjects.first(where: { $0.id == handle.id }) {
                    beginObjectDragInteraction()
                    clearRegionSelection()
                    setSelectedTextObjectID(handle.id)
                    clearObjectDragState()
                    let startSource = sourcePoint(forCanvasPoint: startLocation, on: canvas)
                    switch handle.kind {
                    case .resize:
                        resizingTextObjectID = handle.id
                        resizingTextObjectStartSize = CGSize(width: object.width, height: object.height)
                        resizingTextStartRotation = object.rotation
                        resizingTextStartAnchorSourcePoint = rotateSourcePoint(
                            CGPoint(x: object.frame.minX, y: object.frame.minY),
                            about: object.center,
                            by: object.rotation
                        )
                    case .rotate:
                        rotatingTextObjectID = handle.id
                        rotatingTextStartRotation = object.rotation
                        let center = object.center
                        rotatingTextStartAngle = atan2(startSource.y - center.y, startSource.x - center.x)
                    }
                    updateHostTextObjects(using: canvas)
                    return
                }

                if let handle = geometryHandleAtStart,
                   let object = parent.geometryObjects.first(where: { $0.id == handle.id }) {
                    beginObjectDragInteraction()
                    clearRegionSelection()
                    setSelectedGeometryObjectID(handle.id)
                    clearObjectDragState()
                    let startSource = sourcePoint(forCanvasPoint: startLocation, on: canvas)
                    switch handle.kind {
                    case .resize:
                        resizingGeometryObjectID = handle.id
                        var resizeObject = object
                        if resizeObject.pivotX != nil || resizeObject.pivotY != nil,
                           let index = parent.geometryObjects.firstIndex(where: { $0.id == handle.id }) {
                            var geometryObjects = parent.geometryObjects
                            geometryObjects[index].pivotX = nil
                            geometryObjects[index].pivotY = nil
                            parent.geometryObjects = geometryObjects
                            resizeObject = geometryObjects[index]
                        }
                        resizingGeometryObjectStartOrigin = CGPoint(x: resizeObject.x, y: resizeObject.y)
                        resizingGeometryObjectStartSize = CGSize(width: resizeObject.width, height: resizeObject.height)
                        resizingGeometryStartPivot = resizeObject.pivot
                        resizingGeometryStartRotation = resizeObject.rotation
                        resizingGeometryStartAnchorSourcePoint = rotateSourcePoint(
                            resizingGeometryObjectStartOrigin,
                            about: resizingGeometryStartPivot,
                            by: resizingGeometryStartRotation
                        )
                        resizingGeometryStartLocalPoint = geometryLocalPoint(
                            startSource,
                            pivot: resizingGeometryStartPivot,
                            rotation: resizingGeometryStartRotation
                        )
                    case .rotate:
                        rotatingGeometryObjectID = handle.id
                        rotatingGeometryStartRotation = object.rotation
                        let pivot = object.pivot
                        rotatingGeometryStartAngle = atan2(startSource.y - pivot.y, startSource.x - pivot.x)
                    case .pivot:
                        pivotDraggingGeometryObjectID = handle.id
                    case .apex:
                        apexDraggingGeometryObjectID = handle.id
                    }
                    updateHostGeometryObjects(using: canvas)
                    return
                }

                if let handle = imageHandleHit(at: startLocation, on: canvas),
                   let object = parent.imageObjects.first(where: { $0.id == handle.id }) {
                    beginObjectDragInteraction()
                    clearRegionSelection()
                    setSelectedImageObjectID(handle.id)
                    clearObjectDragState()
                    let startSource = sourcePoint(forCanvasPoint: startLocation, on: canvas)
                    switch handle.kind {
                    case .resize:
                        resizingImageObjectID = handle.id
                        resizingImageObjectStartSize = CGSize(width: object.width, height: object.height)
                        resizingImageStartRotation = object.rotation
                        resizingImageStartAnchorSourcePoint = rotateSourcePoint(
                            CGPoint(x: object.frame.minX, y: object.frame.minY),
                            about: object.center,
                            by: object.rotation
                        )
                    case .rotate:
                        rotatingImageObjectID = handle.id
                        rotatingImageStartRotation = object.rotation
                        let center = object.center
                        rotatingImageStartAngle = atan2(startSource.y - center.y, startSource.x - center.x)
                    }
                    updateHostImageObjects(using: canvas)
                    return
                }

                if activeSelectionBehavior == .single,
                   let object = topObjectHit(at: startLocation, on: canvas, includeLockedImages: false) {
                    beginSingleSelectionObjectDrag(object, at: startLocation, on: canvas)
                    return
                }

                let textObjectHitID = hitSelectedTextObjectID(at: startLocation, on: canvas)
                guard let id = textObjectHitID,
                      let object = parent.textObjects.first(where: { $0.id == id }) else {
                    let geometryObjectHitID = hitSelectedGeometryObjectID(at: startLocation, on: canvas)
                    if let id = geometryObjectHitID,
                       let object = parent.geometryObjects.first(where: { $0.id == id }) {
                        beginObjectDragInteraction()
                        clearRegionSelection()
                        setSelectedGeometryObjectID(id)
                        clearObjectDragState()
                        movingGeometryObjectID = id
                        movingGeometryObjectStartOrigin = CGPoint(x: object.x, y: object.y)
                        movingGeometryObjectStartPivot = (object.pivotX != nil || object.pivotY != nil) ? object.pivot : nil
                        movingGeometryStartSourcePoint = sourcePoint(forCanvasPoint: startLocation, on: canvas)
                        updateHostGeometryObjects(using: canvas)
                        return
                    }

                    let imageObjectHitID = hitSelectedImageObjectID(at: startLocation, on: canvas)
                    if let id = imageObjectHitID,
                       let object = parent.imageObjects.first(where: { $0.id == id }) {
                        beginObjectDragInteraction()
                        clearRegionSelection()
                        setSelectedImageObjectID(id)
                        clearObjectDragState()
                        movingImageObjectID = id
                        movingImageObjectStartOrigin = CGPoint(x: object.x, y: object.y)
                        movingImageStartSourcePoint = sourcePoint(forCanvasPoint: startLocation, on: canvas)
                        updateHostImageObjects(using: canvas)
                        return
                    }
                    clearObjectDragState()
                    return
                }
                beginObjectDragInteraction()
                clearRegionSelection()
                setSelectedTextObjectID(id)
                clearObjectDragState()
                movingTextObjectID = id
                movingTextObjectStartOrigin = CGPoint(x: object.x, y: object.y)
                movingTextStartSourcePoint = sourcePoint(forCanvasPoint: startLocation, on: canvas)
                updateHostTextObjects(using: canvas)
            case .changed:
                if let activeGroupTransform {
                    updateGroupTransform(activeGroupTransform, at: recognizer.location(in: canvas), on: canvas)
                    return
                }
                if let resizingTextObjectID,
                   let index = parent.textObjects.firstIndex(where: { $0.id == resizingTextObjectID }) {
                    let currentSource = sourcePoint(forCanvasPoint: recognizer.location(in: canvas), on: canvas)
                    var anchoredSize = anchoredResizeSize(
                        from: resizingTextStartAnchorSourcePoint,
                        to: currentSource,
                        rotation: resizingTextStartRotation
                    )
                    let startWidth = max(resizingTextObjectStartSize.width, 1)
                    let startHeight = max(resizingTextObjectStartSize.height, 1)
                    anchoredSize.width = max(anchoredSize.width, max(parent.textObjects[index].fontSize * 4, 80))
                    anchoredSize.height = max(anchoredSize.height, max(parent.textObjects[index].fontSize * 1.4, 36))
                    if anchoredSize.width.isNaN || anchoredSize.height.isNaN {
                        anchoredSize = CGSize(width: startWidth, height: startHeight)
                    }
                    let origin = anchoredResizeOrigin(
                        anchorSource: resizingTextStartAnchorSourcePoint,
                        size: anchoredSize,
                        rotation: resizingTextStartRotation
                    )
                    commitTextObjectUpdate(at: index, using: canvas) { object in
                        object.x = origin.x
                        object.y = origin.y
                        object.width = anchoredSize.width
                        object.height = anchoredSize.height
                    }
                    updateHostTextObjects(using: canvas)
                    flagObjectDragPublish()
                    return
                }

                if let rotatingTextObjectID,
                   let index = parent.textObjects.firstIndex(where: { $0.id == rotatingTextObjectID }) {
                    let center = parent.textObjects[index].center
                    let currentSource = sourcePoint(forCanvasPoint: recognizer.location(in: canvas), on: canvas)
                    let currentAngle = atan2(currentSource.y - center.y, currentSource.x - center.x)
                    commitTextObjectUpdate(at: index, using: canvas) { object in
                        object.rotation = rotatingTextStartRotation + (currentAngle - rotatingTextStartAngle)
                    }
                    updateHostTextObjects(using: canvas)
                    flagObjectDragPublish()
                    return
                }

                if let rotatingImageObjectID,
                   let index = parent.imageObjects.firstIndex(where: { $0.id == rotatingImageObjectID }) {
                    let center = parent.imageObjects[index].center
                    let currentSource = sourcePoint(forCanvasPoint: recognizer.location(in: canvas), on: canvas)
                    let currentAngle = atan2(currentSource.y - center.y, currentSource.x - center.x)
                    var imageObjects = parent.imageObjects
                    imageObjects[index].rotation = rotatingImageStartRotation + (currentAngle - rotatingImageStartAngle)
                    parent.imageObjects = imageObjects
                    if selectedImageObjectID == rotatingImageObjectID {
                        updateSharedSelectionState()
                    }
                    updateHostImageObjects(using: canvas)
                    flagObjectDragPublish()
                    return
                }

                if let resizingImageObjectID,
                   let index = parent.imageObjects.firstIndex(where: { $0.id == resizingImageObjectID }) {
                    let currentSource = sourcePoint(forCanvasPoint: recognizer.location(in: canvas), on: canvas)
                    var anchoredSize = anchoredResizeSize(
                        from: resizingImageStartAnchorSourcePoint,
                        to: currentSource,
                        rotation: resizingImageStartRotation
                    )
                    let startWidth = max(resizingImageObjectStartSize.width, 1)
                    let startHeight = max(resizingImageObjectStartSize.height, 1)
                    let widthScale = anchoredSize.width / startWidth
                    let heightScale = anchoredSize.height / startHeight
                    let projectedScale = (
                        widthScale * startWidth * startWidth
                            + heightScale * startHeight * startHeight
                    ) / (startWidth * startWidth + startHeight * startHeight)
                    let minimumScale = max(24 / startWidth, 24 / startHeight)
                    let scale = max(projectedScale, minimumScale)
                    anchoredSize = CGSize(
                        width: startWidth * scale,
                        height: startHeight * scale
                    )
                    let origin = anchoredResizeOrigin(
                        anchorSource: resizingImageStartAnchorSourcePoint,
                        size: anchoredSize,
                        rotation: resizingImageStartRotation
                    )
                    var imageObjects = parent.imageObjects
                    imageObjects[index].x = origin.x
                    imageObjects[index].y = origin.y
                    imageObjects[index].width = anchoredSize.width
                    imageObjects[index].height = anchoredSize.height
                    parent.imageObjects = imageObjects
                    if selectedImageObjectID == resizingImageObjectID {
                        updateSharedSelectionState()
                    }
                    updateHostImageObjects(using: canvas)
                    flagObjectDragPublish()
                    return
                }

                if let rotatingGeometryObjectID,
                   let index = parent.geometryObjects.firstIndex(where: { $0.id == rotatingGeometryObjectID }) {
                    let pivot = parent.geometryObjects[index].pivot
                    let currentSource = sourcePoint(forCanvasPoint: recognizer.location(in: canvas), on: canvas)
                    let currentAngle = atan2(currentSource.y - pivot.y, currentSource.x - pivot.x)
                    var geometryObjects = parent.geometryObjects
                    geometryObjects[index].rotation = rotatingGeometryStartRotation + (currentAngle - rotatingGeometryStartAngle)
                    parent.geometryObjects = geometryObjects
                    if selectedGeometryObjectID == rotatingGeometryObjectID {
                        updateSharedSelectionState()
                    }
                    updateHostGeometryObjects(using: canvas)
                    flagObjectDragPublish()
                    return
                }

                if let pivotDraggingGeometryObjectID,
                   let index = parent.geometryObjects.firstIndex(where: { $0.id == pivotDraggingGeometryObjectID }) {
                    let source = sourcePoint(forCanvasPoint: recognizer.location(in: canvas), on: canvas)
                    var geometryObjects = parent.geometryObjects
                    let object = geometryObjects[index]
                    let oldPivot = object.pivot
                    let newOrigin = originPreservingRenderedPosition(
                        origin: CGPoint(x: object.x, y: object.y),
                        oldPivot: oldPivot,
                        newPivot: source,
                        rotation: object.rotation
                    )
                    geometryObjects[index].x = newOrigin.x
                    geometryObjects[index].y = newOrigin.y
                    geometryObjects[index].pivotX = source.x
                    geometryObjects[index].pivotY = source.y
                    parent.geometryObjects = geometryObjects
                    if selectedGeometryObjectID == pivotDraggingGeometryObjectID {
                        updateSharedSelectionState()
                    }
                    updateHostGeometryObjects(using: canvas)
                    flagObjectDragPublish()
                    return
                }

                if let apexDraggingGeometryObjectID,
                   let index = parent.geometryObjects.firstIndex(where: { $0.id == apexDraggingGeometryObjectID }) {
                    let source = sourcePoint(forCanvasPoint: recognizer.location(in: canvas), on: canvas)
                    let object = parent.geometryObjects[index]
                    let local = geometryLocalPoint(source, object: object)
                    let frame = object.normalizedFrame
                    guard frame.width > 0.001 else { return }
                    let renderedOffset = (local.x - frame.minX) / frame.width
                    var geometryObjects = parent.geometryObjects
                    geometryObjects[index].apexOffset = object.isFlippedHorizontal ? 1 - renderedOffset : renderedOffset
                    parent.geometryObjects = geometryObjects
                    if selectedGeometryObjectID == apexDraggingGeometryObjectID {
                        updateSharedSelectionState()
                    }
                    updateHostGeometryObjects(using: canvas)
                    flagObjectDragPublish()
                    return
                }

                if let resizingGeometryObjectID,
                   let index = parent.geometryObjects.firstIndex(where: { $0.id == resizingGeometryObjectID }) {
                    let currentSource = sourcePoint(forCanvasPoint: recognizer.location(in: canvas), on: canvas)
                    var geometryObjects = parent.geometryObjects
                    if geometryObjects[index].shape == .line {
                        let currentLocal = geometryLocalPoint(
                            currentSource,
                            pivot: resizingGeometryStartPivot,
                            rotation: resizingGeometryStartRotation
                        )
                        let delta = CGPoint(
                            x: currentLocal.x - resizingGeometryStartLocalPoint.x,
                            y: currentLocal.y - resizingGeometryStartLocalPoint.y
                        )
                        // Keep the start endpoint fixed and move the end point so
                        // the line's direction is preserved.
                        geometryObjects[index].width = resizingGeometryObjectStartSize.width + delta.x
                        geometryObjects[index].height = resizingGeometryObjectStartSize.height + delta.y
                    } else {
                        var anchoredSize = anchoredResizeSize(
                            from: resizingGeometryStartAnchorSourcePoint,
                            to: currentSource,
                            rotation: resizingGeometryStartRotation
                        )
                        anchoredSize.width = signedGeometryDimension(anchoredSize.width)
                        anchoredSize.height = signedGeometryDimension(anchoredSize.height)
                        // Snap circles/rectangles/right triangles to an equal-sided
                        // shape (perfect circle, square, or isosceles right triangle)
                        // when the width and height get close, so the user can lift on
                        // an exact equal-sided shape. Projects both onto their average
                        // magnitude (the 45° diagonal) while preserving each sign.
                        if geometryObjects[index].shape == .circle
                            || geometryObjects[index].shape == .rectangle
                            || geometryObjects[index].shape == .rightTriangle {
                            let widthMagnitude = abs(anchoredSize.width)
                            let heightMagnitude = abs(anchoredSize.height)
                            let maxMagnitude = max(widthMagnitude, heightMagnitude)
                            let snapTolerance = max(maxMagnitude * 0.06, 14)
                            if maxMagnitude > 0.5, abs(widthMagnitude - heightMagnitude) <= snapTolerance {
                                let snapped = (widthMagnitude + heightMagnitude) / 2
                                anchoredSize.width = anchoredSize.width < 0 ? -snapped : snapped
                                anchoredSize.height = anchoredSize.height < 0 ? -snapped : snapped
                            }
                        }
                        let origin = anchoredResizeOrigin(
                            anchorSource: resizingGeometryStartAnchorSourcePoint,
                            size: anchoredSize,
                            rotation: resizingGeometryStartRotation
                        )
                        geometryObjects[index].x = origin.x
                        geometryObjects[index].y = origin.y
                        geometryObjects[index].width = anchoredSize.width
                        geometryObjects[index].height = anchoredSize.height
                    }
                    parent.geometryObjects = geometryObjects
                    if selectedGeometryObjectID == resizingGeometryObjectID {
                        updateSharedSelectionState()
                    }
                    updateHostGeometryObjects(using: canvas)
                    flagObjectDragPublish()
                    return
                }

                if let movingTextObjectID,
                   let index = parent.textObjects.firstIndex(where: { $0.id == movingTextObjectID }) {
                    let currentSourcePoint = sourcePoint(forCanvasPoint: recognizer.location(in: canvas), on: canvas)
                    let delta = CGPoint(
                        x: currentSourcePoint.x - movingTextStartSourcePoint.x,
                        y: currentSourcePoint.y - movingTextStartSourcePoint.y
                    )
                    commitTextObjectUpdate(at: index, using: canvas) { object in
                        object.x = movingTextObjectStartOrigin.x + delta.x
                        object.y = movingTextObjectStartOrigin.y + delta.y
                    }
                    updateHostTextObjects(using: canvas)
                    flagObjectDragPublish()
                }
                if let movingImageObjectID,
                   let index = parent.imageObjects.firstIndex(where: { $0.id == movingImageObjectID }) {
                    let currentSourcePoint = sourcePoint(forCanvasPoint: recognizer.location(in: canvas), on: canvas)
                    let delta = CGPoint(
                        x: currentSourcePoint.x - movingImageStartSourcePoint.x,
                        y: currentSourcePoint.y - movingImageStartSourcePoint.y
                    )
                    var imageObjects = parent.imageObjects
                    imageObjects[index].x = movingImageObjectStartOrigin.x + delta.x
                    imageObjects[index].y = movingImageObjectStartOrigin.y + delta.y
                    parent.imageObjects = imageObjects
                    if selectedImageObjectID == movingImageObjectID {
                        updateSharedSelectionState()
                    }
                    updateHostImageObjects(using: canvas)
                    flagObjectDragPublish()
                }
                if let movingGeometryObjectID,
                   let index = parent.geometryObjects.firstIndex(where: { $0.id == movingGeometryObjectID }) {
                    let currentSourcePoint = sourcePoint(forCanvasPoint: recognizer.location(in: canvas), on: canvas)
                    let delta = CGPoint(
                        x: currentSourcePoint.x - movingGeometryStartSourcePoint.x,
                        y: currentSourcePoint.y - movingGeometryStartSourcePoint.y
                    )
                    var geometryObjects = parent.geometryObjects
                    geometryObjects[index].x = movingGeometryObjectStartOrigin.x + delta.x
                    geometryObjects[index].y = movingGeometryObjectStartOrigin.y + delta.y
                    if let movingGeometryObjectStartPivot {
                        geometryObjects[index].pivotX = movingGeometryObjectStartPivot.x + delta.x
                        geometryObjects[index].pivotY = movingGeometryObjectStartPivot.y + delta.y
                    }
                    parent.geometryObjects = geometryObjects
                    if selectedGeometryObjectID == movingGeometryObjectID {
                        updateSharedSelectionState()
                    }
                    updateHostGeometryObjects(using: canvas)
                    flagObjectDragPublish()
                }
            case .ended, .cancelled, .failed:
                commitPendingGroupStrokeTransform(on: canvas)
                clearLiveTransformedStrokes()
                clearObjectDragState()
                stopObjectDragPublishLink()
                // Refresh geometry overlay so the transient resize guide (the
                // equal-sided diagonal) clears now that no resize is in progress.
                updateHostGeometryObjects(using: canvas)
                publishImageFromModel()
                parent.onObjectDragUndoBatchChanged?(false)
            default:
                break
            }
        }

        private func beginSingleSelectionObjectDrag(
            _ object: CanvasSelectionState.Object,
            at startLocation: CGPoint,
            on canvas: PKCanvasView
        ) {
            if let group = savedObjectGroup(containing: object) {
                selectSavedObjectGroup(group, on: canvas)
                beginGroupTransform(.move, at: startLocation, on: canvas)
                return
            }

            switch object {
            case .text(let id):
                guard let object = parent.textObjects.first(where: { $0.id == id }),
                      object.isLocked != true else { return }
                beginObjectDragInteraction()
                clearRegionSelection()
                clearLastSingleObjectSelection()
                clearObjectDragState()
                setSelectedTextObjectID(id)
                movingTextObjectID = id
                movingTextObjectStartOrigin = CGPoint(x: object.x, y: object.y)
                movingTextStartSourcePoint = sourcePoint(forCanvasPoint: startLocation, on: canvas)
                updateHostTextObjects(using: canvas)
            case .image(let id):
                guard let object = parent.imageObjects.first(where: { $0.id == id }),
                      object.isLocked != true else { return }
                beginObjectDragInteraction()
                clearRegionSelection()
                clearLastSingleObjectSelection()
                clearObjectDragState()
                setSelectedImageObjectID(id)
                movingImageObjectID = id
                movingImageObjectStartOrigin = CGPoint(x: object.x, y: object.y)
                movingImageStartSourcePoint = sourcePoint(forCanvasPoint: startLocation, on: canvas)
                updateHostImageObjects(using: canvas)
            case .geometry(let id):
                guard let object = parent.geometryObjects.first(where: { $0.id == id }),
                      object.isLocked != true else { return }
                beginObjectDragInteraction()
                clearRegionSelection()
                clearLastSingleObjectSelection()
                clearObjectDragState()
                setSelectedGeometryObjectID(id)
                movingGeometryObjectID = id
                movingGeometryObjectStartOrigin = CGPoint(x: object.x, y: object.y)
                movingGeometryObjectStartPivot = (object.pivotX != nil || object.pivotY != nil) ? object.pivot : nil
                movingGeometryStartSourcePoint = sourcePoint(forCanvasPoint: startLocation, on: canvas)
                updateHostGeometryObjects(using: canvas)
            }
        }

        private func beginGroupTransform(_ kind: GroupTransformKind, at canvasPoint: CGPoint, on canvas: PKCanvasView) {
            guard let groupScreenRect = selectedObjectGroupScreenRect(on: canvas) else { return }
            beginObjectDragInteraction()
            clearObjectDragState()
            activeGroupTransform = kind
            activeGroupStartSourcePoint = sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            if activeGroupSelectionCorners.count == 4,
               let bounds = sourceBoundingRect(for: activeGroupSelectionCorners) {
                activeGroupStartSelectionCorners = activeGroupSelectionCorners
                activeGroupStartBounds = bounds
            } else {
                let topLeft = sourcePoint(forCanvasPoint: CGPoint(
                    x: (groupScreenRect.minX + canvas.contentOffset.x),
                    y: (groupScreenRect.minY + canvas.contentOffset.y)
                ), on: canvas)
                let bottomRight = sourcePoint(forCanvasPoint: CGPoint(
                    x: (groupScreenRect.maxX + canvas.contentOffset.x),
                    y: (groupScreenRect.maxY + canvas.contentOffset.y)
                ), on: canvas)
                activeGroupStartBounds = CGRect(
                    x: min(topLeft.x, bottomRight.x),
                    y: min(topLeft.y, bottomRight.y),
                    width: abs(bottomRight.x - topLeft.x),
                    height: abs(bottomRight.y - topLeft.y)
                )
                activeGroupStartSelectionCorners = sourceCorners(for: activeGroupStartBounds)
            }
            activeGroupStartCenter = CGPoint(x: activeGroupStartBounds.midX, y: activeGroupStartBounds.midY)
            activeGroupStartRotationCenter = activeGroupRotationCenter ?? activeGroupStartCenter
            activeGroupStartAngle = atan2(
                activeGroupStartSourcePoint.y - activeGroupStartRotationCenter.y,
                activeGroupStartSourcePoint.x - activeGroupStartRotationCenter.x
            )
            activeGroupStartTextObjects = parent.textObjects.filter { activeRegionSelectedTextObjectIDs.contains($0.id) }
            activeGroupStartImageObjects = parent.imageObjects.filter { activeRegionSelectedImageObjectIDs.contains($0.id) }
            activeGroupStartGeometryObjects = parent.geometryObjects.filter { activeRegionSelectedGeometryObjectIDs.contains($0.id) }
            activeGroupStartDrawing = parent.drawing
            pendingGroupTransformedDrawing = nil
            activeGroupStartStrokes = activeGroupStartDrawing.strokes.enumerated().compactMap { index, stroke in
                activeRegionSelectedStrokeIndexes.contains(index) ? (index, stroke) : nil
            }
            if !activeGroupStartStrokes.isEmpty {
                let unselectedDrawing = drawingExcludingActiveGroupStrokes()
                renderFrozenStrokePreview(on: canvas, drawing: unselectedDrawing)
                setCanvasDrawingForLiveStrokeTransform(unselectedDrawing, on: canvas)
                setCanvasHiddenForLiveStrokeTransform(true, on: canvas)
                renderActiveGroupStrokePreview(on: canvas, strokes: activeGroupStartStrokes.map(\.stroke))
            }
        }

        private func updateGroupTransform(_ kind: GroupTransformKind, at canvasPoint: CGPoint, on canvas: PKCanvasView) {
            let currentSource = sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            switch kind {
            case .move:
                let delta = CGPoint(
                    x: currentSource.x - activeGroupStartSourcePoint.x,
                    y: currentSource.y - activeGroupStartSourcePoint.y
                )
                applyGroupMove(delta: delta, on: canvas)
                activeGroupSelectionCorners = activeGroupStartSelectionCorners.map {
                    CGPoint(x: $0.x + delta.x, y: $0.y + delta.y)
                }
                if activeGroupRotationCenter != nil {
                    activeGroupRotationCenter = CGPoint(
                        x: activeGroupStartRotationCenter.x + delta.x,
                        y: activeGroupStartRotationCenter.y + delta.y
                    )
                }
            case .resize:
                let startWidth = max(activeGroupStartBounds.width, 1)
                let startHeight = max(activeGroupStartBounds.height, 1)
                let startVector = CGVector(
                    dx: activeGroupStartSourcePoint.x - activeGroupStartBounds.minX,
                    dy: activeGroupStartSourcePoint.y - activeGroupStartBounds.minY
                )
                let currentVector = CGVector(
                    dx: currentSource.x - activeGroupStartBounds.minX,
                    dy: currentSource.y - activeGroupStartBounds.minY
                )
                let startDistance = max(hypot(startVector.dx / startWidth, startVector.dy / startHeight), 0.001)
                let currentDistance = hypot(currentVector.dx / startWidth, currentVector.dy / startHeight)
                let scale = clampedRegionStrokeResizeScale(currentDistance / startDistance)
                applyGroupScale(scale, on: canvas)
                activeGroupSelectionCorners = activeGroupStartSelectionCorners.map { scaledGroupSelectionPoint($0, scale: scale) }
                if activeGroupRotationCenter != nil {
                    activeGroupRotationCenter = CGPoint(
                        x: activeGroupStartBounds.minX + (activeGroupStartRotationCenter.x - activeGroupStartBounds.minX) * scale,
                        y: activeGroupStartBounds.minY + (activeGroupStartRotationCenter.y - activeGroupStartBounds.minY) * scale
                    )
                }
            case .rotate:
                let currentAngle = atan2(currentSource.y - activeGroupStartRotationCenter.y, currentSource.x - activeGroupStartRotationCenter.x)
                let rotationDelta = currentAngle - activeGroupStartAngle
                applyGroupRotation(rotationDelta, on: canvas)
                activeGroupSelectionCorners = activeGroupStartSelectionCorners.map {
                    rotateSourcePoint($0, about: activeGroupStartRotationCenter, by: rotationDelta)
                }
            case .pivot:
                activeGroupRotationCenter = CGPoint(
                    x: activeGroupStartRotationCenter.x + currentSource.x - activeGroupStartSourcePoint.x,
                    y: activeGroupStartRotationCenter.y + currentSource.y - activeGroupStartSourcePoint.y
                )
            }
            updateRegionSelectionHighlight(on: canvas)
            updateHostTextObjects(using: canvas)
            updateHostImageObjects(using: canvas)
            updateHostGeometryObjects(using: canvas)
            flagObjectDragPublish()
        }

        private func applyGroupMove(delta: CGPoint, on canvas: PKCanvasView) {
            var textObjects = parent.textObjects
            for start in activeGroupStartTextObjects {
                guard let index = textObjects.firstIndex(where: { $0.id == start.id }) else { continue }
                textObjects[index].x = start.x + delta.x
                textObjects[index].y = start.y + delta.y
            }
            parent.textObjects = textObjects

            var imageObjects = parent.imageObjects
            for start in activeGroupStartImageObjects {
                guard let index = imageObjects.firstIndex(where: { $0.id == start.id }) else { continue }
                imageObjects[index].x = start.x + delta.x
                imageObjects[index].y = start.y + delta.y
            }
            parent.imageObjects = imageObjects

            var geometryObjects = parent.geometryObjects
            for start in activeGroupStartGeometryObjects {
                guard let index = geometryObjects.firstIndex(where: { $0.id == start.id }) else { continue }
                geometryObjects[index].x = start.x + delta.x
                geometryObjects[index].y = start.y + delta.y
                if start.pivotX != nil || start.pivotY != nil {
                    let pivot = start.pivot
                    geometryObjects[index].pivotX = pivot.x + delta.x
                    geometryObjects[index].pivotY = pivot.y + delta.y
                }
            }
            parent.geometryObjects = geometryObjects

            transformActiveGroupStrokes(on: canvas) { stroke in
                stroke.translatedInCanvasSpaceBy(x: delta.x, y: delta.y)
            }
        }

        private func applyGroupScale(_ scale: CGFloat, on canvas: PKCanvasView) {
            func scaledPoint(_ point: CGPoint) -> CGPoint {
                scaledGroupSelectionPoint(point, scale: scale)
            }

            var textObjects = parent.textObjects
            for start in activeGroupStartTextObjects {
                guard let index = textObjects.firstIndex(where: { $0.id == start.id }) else { continue }
                let origin = scaledPoint(CGPoint(x: start.x, y: start.y))
                textObjects[index].x = origin.x
                textObjects[index].y = origin.y
                textObjects[index].width = max(start.width * scale, 24)
                textObjects[index].height = max(start.height * scale, 18)
                textObjects[index].fontSize = max(start.fontSize * scale, 8)
            }
            parent.textObjects = textObjects

            var imageObjects = parent.imageObjects
            for start in activeGroupStartImageObjects {
                guard let index = imageObjects.firstIndex(where: { $0.id == start.id }) else { continue }
                let origin = scaledPoint(CGPoint(x: start.x, y: start.y))
                imageObjects[index].x = origin.x
                imageObjects[index].y = origin.y
                imageObjects[index].width = max(start.width * scale, 24)
                imageObjects[index].height = max(start.height * scale, 24)
            }
            parent.imageObjects = imageObjects

            var geometryObjects = parent.geometryObjects
            for start in activeGroupStartGeometryObjects {
                guard let index = geometryObjects.firstIndex(where: { $0.id == start.id }) else { continue }
                let origin = scaledPoint(CGPoint(x: start.x, y: start.y))
                geometryObjects[index].x = origin.x
                geometryObjects[index].y = origin.y
                geometryObjects[index].width = start.width * scale
                geometryObjects[index].height = start.height * scale
                geometryObjects[index].strokeWidth = max(start.strokeWidth * scale, 1)
                if start.pivotX != nil || start.pivotY != nil {
                    let pivot = scaledPoint(start.pivot)
                    geometryObjects[index].pivotX = pivot.x
                    geometryObjects[index].pivotY = pivot.y
                }
            }
            parent.geometryObjects = geometryObjects

            let pivot = CGPoint(x: activeGroupStartBounds.minX, y: activeGroupStartBounds.minY)
            let canvasPivot = CGPoint(
                x: pivot.x + PencilKitCanvasGeometry.drawingOriginOffset.x,
                y: pivot.y + PencilKitCanvasGeometry.drawingOriginOffset.y
            )
            let transform = CGAffineTransform(translationX: canvasPivot.x, y: canvasPivot.y)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -canvasPivot.x, y: -canvasPivot.y)
            transformActiveGroupStrokes(on: canvas) { stroke in
                stroke.applyingStoragePointTransform(transform, sizeScale: scale)
            }
        }

        private func scaledGroupSelectionPoint(_ point: CGPoint, scale: CGFloat) -> CGPoint {
            CGPoint(
                x: activeGroupStartBounds.minX + (point.x - activeGroupStartBounds.minX) * scale,
                y: activeGroupStartBounds.minY + (point.y - activeGroupStartBounds.minY) * scale
            )
        }

        private func clampedRegionStrokeResizeScale(_ proposedScale: CGFloat) -> CGFloat {
            let longestSide = max(activeGroupStartBounds.width, activeGroupStartBounds.height, 1)
            let minScale = max(
                Self.minimumRegionStrokeResizeScale,
                Self.minimumRegionStrokeResizeLongestSide / longestSide
            )
            let maxScale = min(
                Self.maximumRegionStrokeResizeScale,
                Self.maximumRegionStrokeResizeLongestSide / longestSide
            )
            guard maxScale >= minScale else { return minScale }
            return min(max(proposedScale, minScale), maxScale)
        }

        private func applyGroupRotation(_ rotationDelta: CGFloat, on canvas: PKCanvasView) {
            var textObjects = parent.textObjects
            for start in activeGroupStartTextObjects {
                guard let index = textObjects.firstIndex(where: { $0.id == start.id }) else { continue }
                let rotatedCenter = rotateSourcePoint(start.center, about: activeGroupStartRotationCenter, by: rotationDelta)
                textObjects[index].x = rotatedCenter.x - start.width / 2
                textObjects[index].y = rotatedCenter.y - start.height / 2
                textObjects[index].rotation = start.rotation + rotationDelta
            }
            parent.textObjects = textObjects

            var imageObjects = parent.imageObjects
            for start in activeGroupStartImageObjects {
                guard let index = imageObjects.firstIndex(where: { $0.id == start.id }) else { continue }
                let rotatedCenter = rotateSourcePoint(start.center, about: activeGroupStartRotationCenter, by: rotationDelta)
                imageObjects[index].x = rotatedCenter.x - start.width / 2
                imageObjects[index].y = rotatedCenter.y - start.height / 2
                imageObjects[index].rotation = start.rotation + rotationDelta
            }
            parent.imageObjects = imageObjects

            var geometryObjects = parent.geometryObjects
            for start in activeGroupStartGeometryObjects {
                guard let index = geometryObjects.firstIndex(where: { $0.id == start.id }) else { continue }
                let newRotation = start.rotation + rotationDelta
                let pivot = rotateSourcePoint(start.pivot, about: activeGroupStartRotationCenter, by: rotationDelta)
                let renderedOrigin = rotateSourcePoint(
                    rotateSourcePoint(CGPoint(x: start.x, y: start.y), about: start.pivot, by: start.rotation),
                    about: activeGroupStartRotationCenter,
                    by: rotationDelta
                )
                let localOrigin = rotateSourcePoint(renderedOrigin, about: pivot, by: -newRotation)
                geometryObjects[index].x = localOrigin.x
                geometryObjects[index].y = localOrigin.y
                geometryObjects[index].rotation = newRotation
                geometryObjects[index].pivotX = pivot.x
                geometryObjects[index].pivotY = pivot.y
            }
            parent.geometryObjects = geometryObjects

            let canvasCenter = CGPoint(
                x: activeGroupStartRotationCenter.x + PencilKitCanvasGeometry.drawingOriginOffset.x,
                y: activeGroupStartRotationCenter.y + PencilKitCanvasGeometry.drawingOriginOffset.y
            )
            let transform = CGAffineTransform(translationX: canvasCenter.x, y: canvasCenter.y)
                .rotated(by: rotationDelta)
                .translatedBy(x: -canvasCenter.x, y: -canvasCenter.y)
            transformActiveGroupStrokes(on: canvas) { stroke in
                stroke.applyingStoragePointTransform(transform)
            }
        }

        private func transformActiveGroupStrokes(on canvas: PKCanvasView, _ transform: (PKStroke) -> PKStroke) {
            guard !activeGroupStartStrokes.isEmpty else { return }
            var strokes = activeGroupStartDrawing.strokes
            var transformedSelectedStrokes: [PKStroke] = []
            for start in activeGroupStartStrokes where strokes.indices.contains(start.index) {
                let transformedStroke = transform(start.stroke)
                strokes[start.index] = transformedStroke
                transformedSelectedStrokes.append(transformedStroke)
            }
            let transformedDrawing = PKDrawing(strokes: strokes)
            pendingGroupTransformedDrawing = transformedDrawing
            renderActiveGroupStrokePreview(on: canvas, strokes: transformedSelectedStrokes)
            publishLiveTransformedStrokes(transformedSelectedStrokes, on: canvas)
        }

        private func publishLiveTransformedStrokes(_ strokes: [PKStroke], on canvas: PKCanvasView) {
            guard let onLiveTransformedStrokesUpdate = parent.onLiveTransformedStrokesUpdate else { return }
            let viewportSize = canvas.bounds.size
            guard viewportSize.width > 0, viewportSize.height > 0 else { return }
            let outputRect = outputRect(in: viewportSize)
            let visibleSourceRect = sourceRect(for: outputRect, on: canvas)
            let liveStrokes = strokes.compactMap {
                $0.liveStroke(maximumPoints: Self.maximumLiveStrokePreviewPoints)
            }
            parent.onViewportSourceRectChange?(visibleSourceRect)
            onLiveTransformedStrokesUpdate(liveStrokes)
        }

        private func clearLiveTransformedStrokes() {
            parent.onLiveTransformedStrokesUpdate?([])
        }

        private func drawingExcludingActiveGroupStrokes() -> PKDrawing {
            guard !activeGroupStartStrokes.isEmpty else { return activeGroupStartDrawing }
            let selectedIndexes = Set(activeGroupStartStrokes.map(\.index))
            let strokes = activeGroupStartDrawing.strokes.enumerated().compactMap { index, stroke in
                selectedIndexes.contains(index) ? nil : stroke
            }
            return PKDrawing(strokes: strokes)
        }

        private func renderActiveGroupStrokePreview(on canvas: PKCanvasView, strokes: [PKStroke]) {
            guard !strokes.isEmpty, let hostView else {
                hostView?.strokeTransformPreviewView.clearSelectedInk()
                return
            }
            let sourceRect = strokes
                .map { sourceBounds(for: $0) }
                .reduce(CGRect.null) { $0.union($1) }
            guard !sourceRect.isNull, sourceRect.width > 0, sourceRect.height > 0 else {
                hostView.strokeTransformPreviewView.clearSelectedInk()
                return
            }
            let imageRect = canvasImageRect(forSourceRect: sourceRect)
            let scale = canvas.window?.screen.scale ?? UIScreen.main.scale
            let image = PKDrawing(strokes: strokes).image(from: imageRect, scale: scale)
            hostView.strokeTransformPreviewView.updateSelectedInk(
                image: image,
                frame: overlayRect(forSourceRect: sourceRect, on: canvas)
            )
        }

        private func renderFrozenStrokePreview(on canvas: PKCanvasView, drawing: PKDrawing) {
            guard let hostView else { return }
            let zoomScale = max(canvas.zoomScale, 0.001)
            let visibleDrawingRect = CGRect(
                x: canvas.contentOffset.x / zoomScale,
                y: canvas.contentOffset.y / zoomScale,
                width: canvas.bounds.width / zoomScale,
                height: canvas.bounds.height / zoomScale
            )
            let scale = (canvas.window?.screen.scale ?? UIScreen.main.scale) * zoomScale
            let image = drawing.image(from: visibleDrawingRect, scale: scale)
            hostView.strokeTransformPreviewView.updateFrozenInk(
                image: image,
                frame: canvas.frame
            )
        }

        private func canvasImageRect(forSourceRect sourceRect: CGRect) -> CGRect {
            let origin = PencilKitCanvasGeometry.drawingOriginOffset
            return CGRect(
                x: sourceRect.minX + origin.x,
                y: sourceRect.minY + origin.y,
                width: sourceRect.width,
                height: sourceRect.height
            )
        }

        private func setCanvasDrawingForLiveStrokeTransform(_ drawing: PKDrawing, on canvas: PKCanvasView) {
            isApplyingLiveStrokeTransform = true
            UIView.performWithoutAnimation {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                canvas.drawing = drawing
                canvas.setNeedsDisplay()
                canvas.layoutIfNeeded()
                CATransaction.commit()
            }
            DispatchQueue.main.async { [weak self] in
                self?.isApplyingLiveStrokeTransform = false
            }
        }

        private func setCanvasHiddenForLiveStrokeTransform(_ isHidden: Bool, on canvas: PKCanvasView) {
            UIView.performWithoutAnimation {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                canvas.layer.opacity = isHidden ? 0 : 1
                CATransaction.commit()
            }
        }

        private func commitPendingGroupStrokeTransform(on canvas: PKCanvasView) {
            hostView?.strokeTransformPreviewView.clear()
            setCanvasHiddenForLiveStrokeTransform(false, on: canvas)
            if let pendingGroupTransformedDrawing {
                parent.drawing = pendingGroupTransformedDrawing
                setCanvasDrawingForLiveStrokeTransform(pendingGroupTransformedDrawing, on: canvas)
                self.pendingGroupTransformedDrawing = nil
            } else if !activeGroupStartStrokes.isEmpty {
                setCanvasDrawingForLiveStrokeTransform(parent.drawing, on: canvas)
            }
        }

        private func clearObjectDragState() {
            activeGroupTransform = nil
            activeGroupStartTextObjects = []
            activeGroupStartImageObjects = []
            activeGroupStartGeometryObjects = []
            activeGroupStartDrawing = PKDrawing()
            activeGroupStartStrokes = []
            pendingGroupTransformedDrawing = nil
            isApplyingLiveStrokeTransform = false
            hostView?.strokeTransformPreviewView.clear()
            if let canvas {
                setCanvasHiddenForLiveStrokeTransform(false, on: canvas)
            }
            movingTextObjectID = nil
            movingImageObjectID = nil
            movingGeometryObjectID = nil
            movingGeometryObjectStartPivot = nil
            resizingTextObjectID = nil
            resizingImageObjectID = nil
            resizingGeometryObjectID = nil
            rotatingTextObjectID = nil
            rotatingImageObjectID = nil
            rotatingGeometryObjectID = nil
            pivotDraggingGeometryObjectID = nil
            apexDraggingGeometryObjectID = nil
            pendingGeometryHandleHit = nil
        }

        private func handleRegionSelectionSamples(
            _ samples: [CanvasLiveStrokePoint],
            phase: PencilLiveStrokeGestureRecognizer.Phase,
            hostView: PencilKitCanvasHostView
        ) {
            guard isRegionSelectionEnabled,
                  activeTextEditor == nil,
                  let canvas else {
                activeRegionConsumedSampleCount = 0
                return
            }

            let overlayView = hostView.regionSelectionOverlayView

            switch phase {
            case .began:
                activeRegionSelection = nil
                activeRegionSourcePoints = []
                activeRegionOverlayPoints = []
                activeRegionConsumedSampleCount = 0
                isActiveRegionSelectionDrag = false
                _ = appendRegionSelectionSamples(
                    samples,
                    hostView: hostView,
                    overlayView: overlayView,
                    canvas: canvas
                )
            case .moved:
                let newOverlayPoints = appendRegionSelectionSamples(
                    samples,
                    hostView: hostView,
                    overlayView: overlayView,
                    canvas: canvas
                )
                beginActiveRegionSelectionDragIfNeeded(overlayView: overlayView, canvas: canvas)
                guard isActiveRegionSelectionDrag else { return }
                overlayView.update(with: newOverlayPoints)
                updateActiveRegionSelection()
                updateRegionSelectionTargetState(using: canvas)
            case .ended, .cancelled:
                let newOverlayPoints = appendRegionSelectionSamples(
                    samples,
                    hostView: hostView,
                    overlayView: overlayView,
                    canvas: canvas
                )
                beginActiveRegionSelectionDragIfNeeded(overlayView: overlayView, canvas: canvas)
                guard isActiveRegionSelectionDrag else {
                    activeRegionSelection = nil
                    activeRegionSourcePoints = []
                    activeRegionOverlayPoints = []
                    activeRegionConsumedSampleCount = 0
                    overlayView.clear()
                    return
                }
                overlayView.update(with: newOverlayPoints)
                closeActiveRegionSourceLassoIfNeeded()
                overlayView.closeLasso()
                updateActiveRegionSelection()
                updateRegionSelectionTargetState(using: canvas)
                if activeSelectionTarget == .object {
                    overlayView.finishSelectionShape()
                } else {
                    _ = performActiveExtractActionIfPossible(using: canvas)
                }
                activeRegionConsumedSampleCount = 0
                isActiveRegionSelectionDrag = false
                publishImageFromModel()
            }
        }

        private func beginActiveRegionSelectionDragIfNeeded(
            overlayView: CanvasRegionSelectionOverlayView,
            canvas: PKCanvasView
        ) {
            guard !isActiveRegionSelectionDrag,
                  let firstPoint = activeRegionOverlayPoints.first,
                  let lastPoint = activeRegionOverlayPoints.last,
                  hypot(lastPoint.x - firstPoint.x, lastPoint.y - firstPoint.y) >= Self.minimumRegionSelectionDragDistance else {
                return
            }

            parent.onInteractionBegan?()
            clearSingleObjectSelection()
            activeRegionSelectedTextObjectIDs = []
            activeRegionSelectedImageObjectIDs = []
            activeRegionSelectedGeometryObjectIDs = []
            activeRegionSelectedStrokeIndexes = []
            isActiveRegionSelectionDrag = true
            overlayView.begin(
                at: firstPoint,
                mode: CanvasRegionSelectionOverlayView.Mode(activeRegionSelectionMode)
            )
            updateActiveRegionSelection()
            updateRegionSelectionTargetState(using: canvas)
        }

        private func appendRegionSelectionSamples(
            _ samples: [CanvasLiveStrokePoint],
            hostView: PencilKitCanvasHostView,
            overlayView: CanvasRegionSelectionOverlayView,
            canvas: PKCanvasView
        ) -> [CGPoint] {
            guard activeRegionConsumedSampleCount < samples.count else { return [] }

            let newSamples = samples.dropFirst(activeRegionConsumedSampleCount)
            activeRegionConsumedSampleCount = samples.count

            var newOverlayPoints: [CGPoint] = []
            for sample in newSamples {
                let overlayPoint = hostView.convert(sample.location, to: overlayView)
                if let last = activeRegionOverlayPoints.last,
                   hypot(last.x - overlayPoint.x, last.y - overlayPoint.y) < 1 {
                    continue
                }

                let canvasPoint = hostView.convert(sample.location, to: canvas)
                let sourcePoint = sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
                activeRegionOverlayPoints.append(overlayPoint)
                activeRegionSourcePoints.append(sourcePoint)
                newOverlayPoints.append(overlayPoint)
            }

            return newOverlayPoints
        }

        private func updateRegionSelectionTargetState(using canvas: PKCanvasView) {
            if activeSelectionTarget == .object {
                updateActiveRegionTargets(using: canvas)
            } else {
                clearObjectRegionTargets()
            }
        }

        private func clearRegionSelection() {
            activeRegionSelection = nil
            activeRegionSourcePoints = []
            isActiveRegionSelectionDrag = false
            activeGroupRotationCenter = nil
            activeGroupSelectionCorners = []
            activeGroupStartSelectionCorners = []
            clearLiveTransformedStrokes()
            clearObjectRegionTargets()
            hostView?.regionSelectionOverlayView.clear()
        }

        private var hasActiveObjectRegionSelection: Bool {
            !activeRegionSelectedTextObjectIDs.isEmpty
                || !activeRegionSelectedImageObjectIDs.isEmpty
                || !activeRegionSelectedGeometryObjectIDs.isEmpty
                || !activeRegionSelectedStrokeIndexes.isEmpty
        }

        private var activeObjectRegionSelectionCount: Int {
            activeRegionSelectedTextObjectIDs.count
                + activeRegionSelectedImageObjectIDs.count
                + activeRegionSelectedGeometryObjectIDs.count
                + activeRegionSelectedStrokeIndexes.count
        }

        private var activePersistableObjectRegionSelectionCount: Int {
            activeRegionSelectedTextObjectIDs.count
                + activeRegionSelectedImageObjectIDs.count
                + activeRegionSelectedGeometryObjectIDs.count
        }


        private func promoteSingleObjectRegionSelection(on canvas: PKCanvasView) {
            if let id = activeRegionSelectedTextObjectIDs.first {
                setSelectedTextObjectID(id)
            } else if let id = activeRegionSelectedImageObjectIDs.first {
                setSelectedImageObjectID(id)
            } else if let id = activeRegionSelectedGeometryObjectIDs.first {
                setSelectedGeometryObjectID(id)
            } else {
                updateSharedSelectionState()
            }
            updateHostTextObjects(using: canvas)
            updateHostImageObjects(using: canvas)
            updateHostGeometryObjects(using: canvas)
        }

        private func toggle(_ id: UUID, in selectedIDs: inout Set<UUID>) {
            if selectedIDs.contains(id) {
                selectedIDs.remove(id)
            } else {
                selectedIDs.insert(id)
            }
        }

        private func isObjectSelectedInActiveGroup(_ object: CanvasSelectionState.Object) -> Bool {
            switch object {
            case .text(let id):
                return activeRegionSelectedTextObjectIDs.contains(id)
            case .image(let id):
                return activeRegionSelectedImageObjectIDs.contains(id)
            case .geometry(let id):
                return activeRegionSelectedGeometryObjectIDs.contains(id)
            }
        }

        private func activeObjectGroup() -> CanvasObjectGroup? {
            guard activePersistableObjectRegionSelectionCount > 1 else { return nil }
            return CanvasObjectGroup(
                textObjectIDs: activeRegionSelectedTextObjectIDs,
                imageObjectIDs: activeRegionSelectedImageObjectIDs,
                geometryObjectIDs: activeRegionSelectedGeometryObjectIDs
            )
        }

        private func matchingSavedObjectGroupID() -> UUID? {
            guard let activeGroup = activeObjectGroup() else { return nil }
            return parent.objectLayerState.objectGroups.first { savedGroup in
                savedGroup.isExplicit
                    && savedGroup.textObjectIDs == activeGroup.textObjectIDs
                    && savedGroup.imageObjectIDs == activeGroup.imageObjectIDs
                    && savedGroup.geometryObjectIDs == activeGroup.geometryObjectIDs
            }?.id
        }

        private func savedObjectGroup(containing object: CanvasSelectionState.Object) -> CanvasObjectGroup? {
            parent.objectLayerState.objectGroups.first { group in
                group.isExplicit && group.objectCount > 1 && group.contains(object)
            }
        }

        private func selectSavedObjectGroup(_ group: CanvasObjectGroup, on canvas: PKCanvasView) {
            clearSingleObjectSelection()
            clearLastSingleObjectSelection()
            activeRegionSelection = nil
            activeRegionSourcePoints = []
            activeRegionOverlayPoints = []
            activeRegionSelectedStrokeIndexes = []
            activeRegionSelectedTextObjectIDs = group.textObjectIDs.filter { id in
                parent.textObjects.contains { $0.id == id }
            }
            activeRegionSelectedImageObjectIDs = group.imageObjectIDs.filter { id in
                parent.imageObjects.contains { $0.id == id }
            }
            activeRegionSelectedGeometryObjectIDs = group.geometryObjectIDs.filter { id in
                parent.geometryObjects.contains { $0.id == id }
            }
            guard activeObjectRegionSelectionCount > 1 else {
                clearRegionSelection()
                updateSharedSelectionState()
                return
            }
            updateRegionSelectionHighlight(on: canvas)
            updateHostTextObjects(using: canvas)
            updateHostImageObjects(using: canvas)
            updateHostGeometryObjects(using: canvas)
        }

        private func clearObjectRegionTargets() {
            activeRegionSelectedTextObjectIDs = []
            activeRegionSelectedImageObjectIDs = []
            activeRegionSelectedGeometryObjectIDs = []
            activeRegionSelectedStrokeIndexes = []
            activeGroupSelectionCorners = []
            activeGroupStartSelectionCorners = []
            clearLiveTransformedStrokes()
            hostView?.regionSelectionOverlayView.updateSelectedRects([])
        }

        private func updateActiveRegionSelection() {
            switch activeRegionSelectionMode {
            case .tap:
                activeRegionSelection = nil
            case .lasso:
                guard activeRegionSourcePoints.count > 2 else {
                    activeRegionSelection = nil
                    return
                }
                activeRegionSelection = .lasso(activeRegionSourcePoints)
            case .marquee:
                guard let first = activeRegionSourcePoints.first,
                      let last = activeRegionSourcePoints.last else {
                    activeRegionSelection = nil
                    return
                }
                activeRegionSelection = .marquee(CGRect(
                    x: min(first.x, last.x),
                    y: min(first.y, last.y),
                    width: abs(last.x - first.x),
                    height: abs(last.y - first.y)
                ))
            }
        }

        private func closeActiveRegionSourceLassoIfNeeded() {
            guard activeRegionSelectionMode == .lasso,
                  let first = activeRegionSourcePoints.first,
                  let last = activeRegionSourcePoints.last,
                  hypot(last.x - first.x, last.y - first.y) > 1 else {
                return
            }
            activeRegionSourcePoints.append(first)
        }

        private func updateActiveRegionTargets(using canvas: PKCanvasView) {
            guard let activeRegionSelection else {
                activeRegionSelectedTextObjectIDs = []
                activeRegionSelectedImageObjectIDs = []
                activeRegionSelectedGeometryObjectIDs = []
                activeRegionSelectedStrokeIndexes = []
                hostView?.regionSelectionOverlayView.updateSelectedRects([])
                return
            }

            activeRegionSelectedTextObjectIDs = Set(parent.textObjects.compactMap { object in
                !object.text.isEmpty && object.isLocked != true && activeRegionSelection.intersects(object.frame) ? object.id : nil
            })
            activeRegionSelectedImageObjectIDs = Set(parent.imageObjects.compactMap { object in
                object.isLocked == true ? nil : (activeRegionSelection.intersects(object.renderedBounds) ? object.id : nil)
            })
            activeRegionSelectedGeometryObjectIDs = Set(parent.geometryObjects.compactMap { object in
                object.isLocked == true ? nil : (activeRegionSelection.intersects(object.renderedBounds) ? object.id : nil)
            })
            activeRegionSelectedStrokeIndexes = Set(selectedStrokeIndexes(in: activeRegionSelection))
            updateRegionSelectionHighlight(on: canvas)
            updateSharedSelectionState()
        }

        private func updateRegionSelectionHighlight(on canvas: PKCanvasView) {
            hostView?.regionSelectionOverlayView.updateSelectedRects(
                selectedObjectRegionScreenRects(on: canvas),
                pivot: activeGroupRotationCenter.map { screenPoint(for: $0, on: canvas) },
                groupCorners: activeGroupSelectionCorners.map { screenPoint(for: $0, on: canvas) }
            )
            updateSharedSelectionState()
        }

        private func hitTextResizeHandleID(at canvasPoint: CGPoint, on canvas: PKCanvasView) -> UUID? {
            guard let hit = textHandleHit(at: canvasPoint, on: canvas), hit.kind == .resize else {
                return nil
            }
            return hit.id
        }

        private func textHandleHit(at canvasPoint: CGPoint, on canvas: PKCanvasView) -> (id: UUID, kind: TextHandleKind)? {
            guard let selectedID = selectedTextObjectIDFromSharedState ?? selectedTextObjectID ?? lastSelectedTextObjectID,
                  let object = parent.textObjects.first(where: { $0.id == selectedID }),
                  !object.text.isEmpty,
                  object.isLocked != true else {
                return nil
            }
            let touchCandidates = [
                canvasPoint,
                CGPoint(
                    x: canvasPoint.x - canvas.contentOffset.x,
                    y: canvasPoint.y - canvas.contentOffset.y
                ),
                hostPoint(forCanvasPoint: canvasPoint, on: canvas)
            ]
            let zoom = max(canvas.zoomScale, 0.001)
            let sourceTouchCandidates = touchCandidates.map { point in
                CGPoint(
                    x: (point.x + canvas.contentOffset.x) / zoom - PencilKitCanvasGeometry.drawingOriginOffset.x,
                    y: (point.y + canvas.contentOffset.y) / zoom - PencilKitCanvasGeometry.drawingOriginOffset.y
                )
            } + [
                sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            ]
            let radius: CGFloat = 44
            let sourceRadius = radius / zoom
            let frame = object.frame.insetBy(dx: -6 / zoom, dy: -6 / zoom)
            let topCenterSource = textRotatedSourcePoint(CGPoint(x: frame.midX, y: frame.minY), object: object)
            let resizeSource = textRotatedSourcePoint(CGPoint(x: frame.maxX, y: frame.maxY), object: object)
            let up = CGPoint(x: sin(object.rotation), y: -cos(object.rotation))
            let knobSource = CGPoint(
                x: topCenterSource.x + up.x * (30 / zoom),
                y: topCenterSource.y + up.y * (30 / zoom)
            )
            let topCenterScreen = screenPoint(for: topCenterSource, on: canvas)
            let knobScreen = CGPoint(
                x: topCenterScreen.x + up.x * 30,
                y: topCenterScreen.y + up.y * 30
            )
            let resizeScreen = screenPoint(for: resizeSource, on: canvas)

            func distance(to point: CGPoint) -> CGFloat {
                touchCandidates.map { hypot($0.x - point.x, $0.y - point.y) }.min() ?? .greatestFiniteMagnitude
            }

            func sourceDistance(to point: CGPoint) -> CGFloat {
                sourceTouchCandidates.map { hypot($0.x - point.x, $0.y - point.y) }.min() ?? .greatestFiniteMagnitude
            }

            func normalizedDistance(screen: CGPoint, source: CGPoint) -> CGFloat {
                min(distance(to: screen), sourceDistance(to: source) * zoom)
            }

            let rotateDistance = normalizedDistance(screen: knobScreen, source: knobSource)
            let resizeDistance = normalizedDistance(screen: resizeScreen, source: resizeSource)
            if min(rotateDistance, resizeDistance) > radius {
                return nil
            }
            return rotateDistance <= resizeDistance ? (object.id, .rotate) : (object.id, .resize)
        }

        private func hitSelectedTextObjectID(at canvasPoint: CGPoint, on canvas: PKCanvasView) -> UUID? {
            guard let selectedTextObjectID = selectedTextObjectID ?? selectedTextObjectIDFromSharedState,
                  let object = parent.textObjects.first(where: { $0.id == selectedTextObjectID }),
                  !object.text.isEmpty,
                  object.isLocked != true else {
                return nil
            }

            let sourcePoint = sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            let hitMargin = selectedObjectDragHitMargin(on: canvas)
            let localPoint = textLocalPoint(sourcePoint, object: object)
            return object.frame.insetBy(dx: -hitMargin, dy: -hitMargin).contains(localPoint) ? object.id : nil
        }

        private var selectedTextObjectIDFromSharedState: UUID? {
            guard case .text(let id) = parent.selectionState.selectedObject else {
                return nil
            }
            return id
        }

        private func hitTextObjectID(at canvasPoint: CGPoint, on canvas: PKCanvasView) -> UUID? {
            let sourcePoint = sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            let hitMargin = max(16 / max(canvas.zoomScale, 0.001), 4)
            return parent.textObjects.reversed().first { object in
                let localPoint = textLocalPoint(sourcePoint, object: object)
                return !object.text.isEmpty && object.frame.insetBy(dx: -hitMargin, dy: -hitMargin).contains(localPoint)
            }?.id
        }

        private func hitSelectedImageObjectID(at canvasPoint: CGPoint, on canvas: PKCanvasView) -> UUID? {
            guard let selectedImageObjectID = selectedImageObjectID ?? selectedImageObjectIDFromSharedState,
                  let object = parent.imageObjects.first(where: { $0.id == selectedImageObjectID }),
                  object.isLocked != true else {
                return nil
            }

            let sourcePoint = sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            let hitMargin = selectedObjectDragHitMargin(on: canvas)
            let localPoint = imageLocalPoint(sourcePoint, object: object)
            return object.frame.insetBy(dx: -hitMargin, dy: -hitMargin).contains(localPoint) ? object.id : nil
        }

        private var selectedImageObjectIDFromSharedState: UUID? {
            guard case .image(let id) = parent.selectionState.selectedObject else {
                return nil
            }
            return id
        }

        private func selectedObjectDragHitMargin(on canvas: PKCanvasView) -> CGFloat {
            max(72 / max(canvas.zoomScale, 0.001), 24)
        }

        private func signedGeometryDimension(_ value: CGFloat, minimumMagnitude: CGFloat = 6) -> CGFloat {
            if value < 0 {
                return min(value, -minimumMagnitude)
            }
            return max(value, minimumMagnitude)
        }

        private func hitImageResizeHandleID(at canvasPoint: CGPoint, on canvas: PKCanvasView) -> UUID? {
            guard let hit = imageHandleHit(at: canvasPoint, on: canvas), hit.kind == .resize else {
                return nil
            }
            return hit.id
        }

        private func imageHandleHit(at canvasPoint: CGPoint, on canvas: PKCanvasView) -> (id: UUID, kind: ImageHandleKind)? {
            guard let selectedID = selectedImageObjectIDFromSharedState ?? selectedImageObjectID ?? lastSelectedImageObjectID,
                  let object = parent.imageObjects.first(where: { $0.id == selectedID }),
                  object.isLocked != true else {
                return nil
            }

            let touchCandidates = [
                canvasPoint,
                CGPoint(x: canvasPoint.x - canvas.contentOffset.x, y: canvasPoint.y - canvas.contentOffset.y),
                hostPoint(forCanvasPoint: canvasPoint, on: canvas)
            ]
            let zoom = max(canvas.zoomScale, 0.001)
            let sourceTouchCandidates = touchCandidates.map { point in
                CGPoint(
                    x: (point.x + canvas.contentOffset.x) / zoom - PencilKitCanvasGeometry.drawingOriginOffset.x,
                    y: (point.y + canvas.contentOffset.y) / zoom - PencilKitCanvasGeometry.drawingOriginOffset.y
                )
            } + [
                sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            ]
            let radius: CGFloat = 44
            let sourceRadius = radius / zoom

            func distance(to point: CGPoint) -> CGFloat {
                touchCandidates
                    .map { hypot($0.x - point.x, $0.y - point.y) }
                    .min() ?? .greatestFiniteMagnitude
            }

            func sourceDistance(to point: CGPoint) -> CGFloat {
                sourceTouchCandidates
                    .map { hypot($0.x - point.x, $0.y - point.y) }
                    .min() ?? .greatestFiniteMagnitude
            }

            func hits(screen screenPoint: CGPoint, source sourcePoint: CGPoint) -> Bool {
                distance(to: screenPoint) <= radius || sourceDistance(to: sourcePoint) <= sourceRadius
            }

            let topCenterSource = imageRotatedSourcePoint(
                CGPoint(x: object.frame.midX, y: object.frame.minY),
                object: object
            )
            let topCenter = screenPoint(for: topCenterSource, on: canvas)
            let up = CGPoint(x: sin(object.rotation), y: -cos(object.rotation))
            let sourceStem = Self.geometryRotationStemLength / zoom
            let knobSource = CGPoint(
                x: topCenterSource.x + up.x * sourceStem,
                y: topCenterSource.y + up.y * sourceStem
            )
            let knob = CGPoint(
                x: topCenter.x + up.x * Self.geometryRotationStemLength,
                y: topCenter.y + up.y * Self.geometryRotationStemLength
            )
            let resizeSource = imageRotatedSourcePoint(
                CGPoint(x: object.frame.maxX, y: object.frame.maxY),
                object: object
            )
            let resize = screenPoint(for: resizeSource, on: canvas)

            let rotateDistance = min(distance(to: knob), sourceDistance(to: knobSource) * zoom)
            let resizeDistance = min(distance(to: resize), sourceDistance(to: resizeSource) * zoom)
            if rotateDistance <= resizeDistance, hits(screen: knob, source: knobSource) {
                return (object.id, .rotate)
            }
            if hits(screen: resize, source: resizeSource) {
                return (object.id, .resize)
            }
            return nil
        }

        private func hitImageObjectID(at canvasPoint: CGPoint, on canvas: PKCanvasView) -> UUID? {
            let sourcePoint = sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            let hitMargin = max(16 / max(canvas.zoomScale, 0.001), 4)
            return parent.imageObjects.reversed().first { object in
                guard object.isLocked != true else { return false }
                let localPoint = imageLocalPoint(sourcePoint, object: object)
                return object.frame.insetBy(dx: -hitMargin, dy: -hitMargin).contains(localPoint)
            }?.id
        }

        private func hitAnyImageObjectID(at canvasPoint: CGPoint, on canvas: PKCanvasView) -> UUID? {
            let sourcePoint = sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            let hitMargin = max(16 / max(canvas.zoomScale, 0.001), 4)
            return parent.imageObjects.reversed().first { object in
                let localPoint = imageLocalPoint(sourcePoint, object: object)
                return object.frame.insetBy(dx: -hitMargin, dy: -hitMargin).contains(localPoint)
            }?.id
        }

        private func topObjectHit(
            at canvasPoint: CGPoint,
            on canvas: PKCanvasView,
            includeLockedImages: Bool
        ) -> CanvasSelectionState.Object? {
            let imageID = includeLockedImages
                ? hitAnyImageObjectID(at: canvasPoint, on: canvas)
                : hitImageObjectID(at: canvasPoint, on: canvas)
            let geometryID = hitGeometryObjectID(at: canvasPoint, on: canvas, includeLocked: includeLockedImages)
            let textID = hitTextObjectID(at: canvasPoint, on: canvas)

            switch parent.objectLayerState.imageLayerPosition {
            case .aboveText:
                if let imageID { return .image(imageID) }
                if let textID { return .text(textID) }
                if let geometryID { return .geometry(geometryID) }
            case .betweenGeometryAndText:
                if let textID { return .text(textID) }
                if let imageID { return .image(imageID) }
                if let geometryID { return .geometry(geometryID) }
            case .belowGeometry:
                if let textID { return .text(textID) }
                if let geometryID { return .geometry(geometryID) }
                if let imageID { return .image(imageID) }
            }

            return nil
        }

        private var selectedGeometryObjectIDFromSharedState: UUID? {
            guard case .geometry(let id) = parent.selectionState.selectedObject else { return nil }
            return id
        }

        private func geometryHitFrame(_ object: CanvasGeometryObject) -> CGRect {
            if object.shape == .line {
                let lineBounds = CGRect(
                    x: min(object.x, object.x + object.width),
                    y: min(object.y, object.y + object.height),
                    width: abs(object.width),
                    height: abs(object.height)
                )
                return lineBounds.insetBy(dx: -max(object.strokeWidth, 6), dy: -max(object.strokeWidth, 6))
            }
            let normalized = object.renderedBounds
            if normalized.width < 1 || normalized.height < 1 {
                return normalized.insetBy(dx: -6, dy: -6)
            }
            return normalized
        }

        // MARK: Geometry handle hit-testing (pure source space, like text resize)

        private static let geometryHandleHitRadius: CGFloat = 44
        private static let geometryRotationStemLength: CGFloat = 30

        private func rotateSourcePoint(_ point: CGPoint, about pivot: CGPoint, by rotation: CGFloat) -> CGPoint {
            let dx = point.x - pivot.x
            let dy = point.y - pivot.y
            let cosR = cos(rotation)
            let sinR = sin(rotation)
            return CGPoint(x: pivot.x + dx * cosR - dy * sinR, y: pivot.y + dx * sinR + dy * cosR)
        }

        private func rotateSourceVector(_ vector: CGVector, by rotation: CGFloat) -> CGVector {
            let cosR = cos(rotation)
            let sinR = sin(rotation)
            return CGVector(
                dx: vector.dx * cosR - vector.dy * sinR,
                dy: vector.dx * sinR + vector.dy * cosR
            )
        }

        private func anchoredResizeSize(from anchorSource: CGPoint, to handleSource: CGPoint, rotation: CGFloat) -> CGSize {
            let sourceDelta = CGVector(
                dx: handleSource.x - anchorSource.x,
                dy: handleSource.y - anchorSource.y
            )
            let localDelta = rotateSourceVector(sourceDelta, by: -rotation)
            return CGSize(width: localDelta.dx, height: localDelta.dy)
        }

        private func anchoredResizeOrigin(anchorSource: CGPoint, size: CGSize, rotation: CGFloat) -> CGPoint {
            let localSize = CGVector(dx: size.width, dy: size.height)
            let rotatedSize = rotateSourceVector(localSize, by: rotation)
            return CGPoint(
                x: anchorSource.x - localSize.dx / 2 + rotatedSize.dx / 2,
                y: anchorSource.y - localSize.dy / 2 + rotatedSize.dy / 2
            )
        }

        private func originPreservingRenderedPosition(
            origin: CGPoint,
            oldPivot: CGPoint,
            newPivot: CGPoint,
            rotation: CGFloat
        ) -> CGPoint {
            let renderedOrigin = rotateSourcePoint(origin, about: oldPivot, by: rotation)
            return rotateSourcePoint(renderedOrigin, about: newPivot, by: -rotation)
        }

        /// Un-rotates a source point into the object's local (unrotated) space so
        /// a rotated object can be hit-tested against its axis-aligned frame.
        private func geometryLocalPoint(_ source: CGPoint, object: CanvasGeometryObject) -> CGPoint {
            rotateSourcePoint(source, about: object.pivot, by: -object.rotation)
        }

        private func geometryLocalPoint(_ source: CGPoint, pivot: CGPoint, rotation: CGFloat) -> CGPoint {
            rotateSourcePoint(source, about: pivot, by: -rotation)
        }

        private func imageRotatedSourcePoint(_ point: CGPoint, object: CanvasImageObject) -> CGPoint {
            rotateSourcePoint(point, about: object.center, by: object.rotation)
        }

        private func imageLocalPoint(_ source: CGPoint, object: CanvasImageObject) -> CGPoint {
            rotateSourcePoint(source, about: object.center, by: -object.rotation)
        }

        private func textRotatedSourcePoint(_ point: CGPoint, object: CanvasTextObject) -> CGPoint {
            rotateSourcePoint(point, about: object.center, by: object.rotation)
        }

        private func textLocalPoint(_ source: CGPoint, object: CanvasTextObject) -> CGPoint {
            rotateSourcePoint(source, about: object.center, by: -object.rotation)
        }

        private func groupTransformHit(at canvasPoint: CGPoint, on canvas: PKCanvasView) -> GroupTransformKind? {
            guard activeObjectRegionSelectionCount > 0,
                  let groupRect = selectedObjectGroupScreenRect(on: canvas),
                  let groupCorners = selectedObjectGroupScreenCorners(on: canvas),
                  groupCorners.count == 4 else { return nil }
            let pointCandidates = [
                canvasPoint,
                CGPoint(
                    x: canvasPoint.x - canvas.contentOffset.x,
                    y: canvasPoint.y - canvas.contentOffset.y
                ),
                hostPoint(forCanvasPoint: canvasPoint, on: canvas)
            ]
            let handleRadius: CGFloat = 28
            let resizePoint = groupCorners[2]
            if pointCandidates.contains(where: { hypot($0.x - resizePoint.x, $0.y - resizePoint.y) <= handleRadius }) {
                return .resize
            }
            let topCenter = CGPoint(
                x: (groupCorners[0].x + groupCorners[1].x) / 2,
                y: (groupCorners[0].y + groupCorners[1].y) / 2
            )
            let bottomCenter = CGPoint(
                x: (groupCorners[2].x + groupCorners[3].x) / 2,
                y: (groupCorners[2].y + groupCorners[3].y) / 2
            )
            let height = max(hypot(bottomCenter.x - topCenter.x, bottomCenter.y - topCenter.y), 1)
            let outward = CGPoint(
                x: (topCenter.x - bottomCenter.x) / height,
                y: (topCenter.y - bottomCenter.y) / height
            )
            let rotatePoint = CGPoint(x: topCenter.x + outward.x * 34, y: topCenter.y + outward.y * 34)
            if pointCandidates.contains(where: { hypot($0.x - rotatePoint.x, $0.y - rotatePoint.y) <= handleRadius }) {
                return .rotate
            }
            let pivotPoint = activeGroupRotationCenter.map { screenPoint(for: $0, on: canvas) }
                ?? CGPoint(x: groupRect.midX, y: groupRect.midY)
            if pointCandidates.contains(where: { hypot($0.x - pivotPoint.x, $0.y - pivotPoint.y) <= handleRadius }) {
                return .pivot
            }
            if pointCandidates.contains(where: { groupRect.insetBy(dx: -12, dy: -12).contains($0) }) {
                return .move
            }
            return nil
        }

        private func selectedObjectGroupScreenRect(on canvas: PKCanvasView) -> CGRect? {
            if activeGroupSelectionCorners.count == 4,
               let rect = screenBoundingRect(for: activeGroupSelectionCorners.map({ screenPoint(for: $0, on: canvas) })) {
                return rect
            }
            let rects = selectedObjectRegionScreenRects(on: canvas)
            guard let first = rects.first else { return nil }
            return rects.dropFirst().reduce(first) { $0.union($1) }.insetBy(dx: -10, dy: -10)
        }

        private func selectedObjectGroupScreenCorners(on canvas: PKCanvasView) -> [CGPoint]? {
            if activeGroupSelectionCorners.count == 4 {
                return activeGroupSelectionCorners.map { screenPoint(for: $0, on: canvas) }
            }
            guard let groupRect = selectedObjectGroupScreenRect(on: canvas) else { return nil }
            return [
                CGPoint(x: groupRect.minX, y: groupRect.minY),
                CGPoint(x: groupRect.maxX, y: groupRect.minY),
                CGPoint(x: groupRect.maxX, y: groupRect.maxY),
                CGPoint(x: groupRect.minX, y: groupRect.maxY)
            ]
        }

        private func sourceCorners(for rect: CGRect) -> [CGPoint] {
            [
                CGPoint(x: rect.minX, y: rect.minY),
                CGPoint(x: rect.maxX, y: rect.minY),
                CGPoint(x: rect.maxX, y: rect.maxY),
                CGPoint(x: rect.minX, y: rect.maxY)
            ]
        }

        private func sourceBoundingRect(for points: [CGPoint]) -> CGRect? {
            guard let first = points.first else { return nil }
            var minX = first.x
            var maxX = first.x
            var minY = first.y
            var maxY = first.y
            for point in points.dropFirst() {
                minX = min(minX, point.x)
                maxX = max(maxX, point.x)
                minY = min(minY, point.y)
                maxY = max(maxY, point.y)
            }
            return CGRect(x: minX, y: minY, width: max(maxX - minX, 1), height: max(maxY - minY, 1))
        }

        enum GeometryHandleKind {
            case rotate
            case pivot
            case apex
            case resize
        }

        enum ImageHandleKind {
            case rotate
            case resize
        }

        enum TextHandleKind {
            case rotate
            case resize
        }

        enum GroupTransformKind {
            case move
            case resize
            case rotate
            case pivot
        }

        private func hostPoint(forCanvasPoint canvasPoint: CGPoint, on canvas: PKCanvasView) -> CGPoint {
            if let hostView {
                return canvas.convert(canvasPoint, to: hostView)
            }
            return CGPoint(
                x: canvasPoint.x - canvas.contentOffset.x,
                y: canvasPoint.y - canvas.contentOffset.y
            )
        }

        private func screenPoint(for sourcePoint: CGPoint, on canvas: PKCanvasView) -> CGPoint {
            let zoom = max(canvas.zoomScale, 0.001)
            return CGPoint(
                x: (PencilKitCanvasGeometry.drawingOriginOffset.x + sourcePoint.x) * zoom - canvas.contentOffset.x,
                y: (PencilKitCanvasGeometry.drawingOriginOffset.y + sourcePoint.y) * zoom - canvas.contentOffset.y
            )
        }

        private func rotatedGeometryScreenPoint(
            _ point: CGPoint,
            object: CanvasGeometryObject,
            on canvas: PKCanvasView
        ) -> CGPoint {
            screenPoint(for: rotateSourcePoint(point, about: object.pivot, by: object.rotation), on: canvas)
        }

        /// Hit test for the selected geometry object's handles in the same
        /// screen-space coordinates used by `CanvasGeometryObjectsView.draw`.
        private func geometryHandleHit(at canvasPoint: CGPoint, on canvas: PKCanvasView) -> (id: UUID, kind: GeometryHandleKind)? {
            guard let selectedID = selectedGeometryObjectIDFromSharedState ?? selectedGeometryObjectID ?? lastSelectedGeometryObjectID,
                  let object = parent.geometryObjects.first(where: { $0.id == selectedID }),
                  object.isLocked != true else {
                return nil
            }
            let touchCandidates = [
                canvasPoint,
                CGPoint(
                    x: canvasPoint.x - canvas.contentOffset.x,
                    y: canvasPoint.y - canvas.contentOffset.y
                ),
                hostPoint(forCanvasPoint: canvasPoint, on: canvas)
            ]
            let zoom = max(canvas.zoomScale, 0.001)
            let sourceTouchCandidates = touchCandidates.map { point in
                CGPoint(
                    x: (point.x + canvas.contentOffset.x) / zoom - PencilKitCanvasGeometry.drawingOriginOffset.x,
                    y: (point.y + canvas.contentOffset.y) / zoom - PencilKitCanvasGeometry.drawingOriginOffset.y
                )
            } + [
                sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            ]
            let radius = Self.geometryHandleHitRadius
            let sourceRadius = radius / zoom
            let renderedBounds = object.renderedBounds

            func distance(to point: CGPoint) -> CGFloat {
                touchCandidates
                    .map { hypot($0.x - point.x, $0.y - point.y) }
                    .min() ?? .greatestFiniteMagnitude
            }

            func sourceDistance(to point: CGPoint) -> CGFloat {
                sourceTouchCandidates
                    .map { hypot($0.x - point.x, $0.y - point.y) }
                    .min() ?? .greatestFiniteMagnitude
            }

            func hits(screen screenPoint: CGPoint, source sourcePoint: CGPoint) -> Bool {
                distance(to: screenPoint) <= radius || sourceDistance(to: sourcePoint) <= sourceRadius
            }

            let topCenterSource = rotateSourcePoint(
                CGPoint(x: renderedBounds.midX, y: renderedBounds.minY),
                about: object.pivot,
                by: object.rotation
            )
            let topCenter = screenPoint(for: topCenterSource, on: canvas)
            let up = CGPoint(x: sin(object.rotation), y: -cos(object.rotation))
            let sourceStem = Self.geometryRotationStemLength / zoom
            let knobSource = CGPoint(
                x: topCenterSource.x + up.x * sourceStem,
                y: topCenterSource.y + up.y * sourceStem
            )
            let knob = CGPoint(
                x: topCenter.x + up.x * Self.geometryRotationStemLength,
                y: topCenter.y + up.y * Self.geometryRotationStemLength
            )

            let pivotScreen = screenPoint(for: object.pivot, on: canvas)

            let apexSource: CGPoint?
            let apexScreen: CGPoint?
            if object.shape == .triangle {
                let source = rotateSourcePoint(
                    object.triangleApexSourcePoint,
                    about: object.pivot,
                    by: object.rotation
                )
                apexSource = source
                apexScreen = screenPoint(for: source, on: canvas)
            } else {
                apexSource = nil
                apexScreen = nil
            }

            let resizeCornerSource = rotateSourcePoint(
                CGPoint(x: object.x + object.width, y: object.y + object.height),
                about: object.pivot,
                by: object.rotation
            )
            let resizeCornerScreen = screenPoint(for: resizeCornerSource, on: canvas)

            // Nearest-handle-wins. The rotation knob and the apex handle sit only
            // ~30pt apart, so a fixed priority + radius can't separate them; instead
            // pick whichever handle center the touch is closest to (within radius).
            // Distances are normalized to screen units so screen and source
            // candidates compare fairly.
            func normalizedDistance(screen screenPoint: CGPoint, source sourcePoint: CGPoint) -> CGFloat {
                min(distance(to: screenPoint), sourceDistance(to: sourcePoint) * zoom)
            }

            var best: (kind: GeometryHandleKind, distance: CGFloat)?
            func consider(_ kind: GeometryHandleKind, _ candidateDistance: CGFloat) {
                guard candidateDistance <= radius else { return }
                if best == nil || candidateDistance < best!.distance {
                    best = (kind, candidateDistance)
                }
            }

            consider(.rotate, normalizedDistance(screen: knob, source: knobSource))
            consider(.pivot, normalizedDistance(screen: pivotScreen, source: object.pivot))
            if let apexScreen, let apexSource {
                consider(.apex, normalizedDistance(screen: apexScreen, source: apexSource))
            }
            consider(.resize, normalizedDistance(screen: resizeCornerScreen, source: resizeCornerSource))

            if let best {
                return (object.id, best.kind)
            }
            return nil
        }

        private func hitSelectedGeometryObjectID(at canvasPoint: CGPoint, on canvas: PKCanvasView) -> UUID? {
            guard let selectedID = selectedGeometryObjectID ?? selectedGeometryObjectIDFromSharedState ?? lastSelectedGeometryObjectID,
                  let object = parent.geometryObjects.first(where: { $0.id == selectedID }),
                  object.isLocked != true else {
                return nil
            }
            let source = sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            let local = geometryLocalPoint(source, object: object)
            let hitMargin = selectedObjectDragHitMargin(on: canvas)
            return geometryHitFrame(object).insetBy(dx: -hitMargin, dy: -hitMargin).contains(local) ? object.id : nil
        }

        private func hitGeometryObjectID(
            at canvasPoint: CGPoint,
            on canvas: PKCanvasView,
            includeLocked: Bool = false
        ) -> UUID? {
            let source = sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            let hitMargin = max(16 / max(canvas.zoomScale, 0.001), 8)
            return parent.geometryObjects.reversed().first { object in
                guard includeLocked || object.isLocked != true else { return false }
                let local = geometryLocalPoint(source, object: object)
                return geometryHitFrame(object).insetBy(dx: -hitMargin, dy: -hitMargin).contains(local)
            }?.id
        }

        private func setSelectedTextObjectID(_ id: UUID?) {
            guard selectedTextObjectID != id
                    || selectedImageObjectID != nil
                    || selectedGeometryObjectID != nil
                    || hostView?.coverObjectsView.hasSelection == true
                    || parent.selectionState.selectedObject != id.map(CanvasSelectionState.Object.text) else {
                return
            }
            selectedTextObjectID = id
            selectedImageObjectID = nil
            selectedGeometryObjectID = nil
            hostView?.coverObjectsView.clearSelection()
            if let id {
                lastSelectedTextObjectID = id
            }
            updateSharedSelectionState()
        }

        private func clearSingleObjectSelection() {
            selectedTextObjectID = nil
            selectedImageObjectID = nil
            selectedGeometryObjectID = nil
            hostView?.coverObjectsView.clearSelection()
            parent.selectionState = CanvasSelectionState()
        }

        private func clearLastSingleObjectSelection() {
            lastSelectedTextObjectID = nil
            lastSelectedImageObjectID = nil
            lastSelectedGeometryObjectID = nil
        }

        private func setSelectedImageObjectID(_ id: UUID?) {
            guard selectedImageObjectID != id
                    || selectedTextObjectID != nil
                    || selectedGeometryObjectID != nil
                    || hostView?.coverObjectsView.hasSelection == true
                    || parent.selectionState.selectedObject != id.map(CanvasSelectionState.Object.image) else {
                return
            }
            selectedImageObjectID = id
            selectedTextObjectID = nil
            selectedGeometryObjectID = nil
            hostView?.coverObjectsView.clearSelection()
            if let id {
                lastSelectedImageObjectID = id
            }
            updateSharedSelectionState()
        }

        private func setSelectedGeometryObjectID(_ id: UUID?) {
            guard selectedGeometryObjectID != id
                    || selectedTextObjectID != nil
                    || selectedImageObjectID != nil
                    || hostView?.coverObjectsView.hasSelection == true
                    || parent.selectionState.selectedObject != id.map(CanvasSelectionState.Object.geometry) else {
                return
            }
            selectedGeometryObjectID = id
            selectedTextObjectID = nil
            selectedImageObjectID = nil
            hostView?.coverObjectsView.clearSelection()
            if let id {
                lastSelectedGeometryObjectID = id
            }
            updateSharedSelectionState()
        }

        private func updateSharedSelectionState() {
            if selectedTextObjectID == nil,
               selectedImageObjectID == nil,
               selectedGeometryObjectID == nil,
               let groupSelection = activeObjectGroupSelectionState() {
                parent.selectionState = groupSelection
            } else if let selectedTextObjectID,
               let object = parent.textObjects.first(where: { $0.id == selectedTextObjectID }) {
                parent.selectionState = CanvasSelectionState(
                    selectedObject: .text(object.id),
                    selectedTextObject: object,
                    viewportFrame: canvas.flatMap { screenBoundingRect(for: textSelectionScreenPoints(for: object, on: $0)) }
                )
            } else if let selectedImageObjectID,
                      let object = parent.imageObjects.first(where: { $0.id == selectedImageObjectID }) {
                let index = parent.imageObjects.firstIndex(where: { $0.id == selectedImageObjectID })
                let isLocked = object.isLocked == true
                parent.selectionState = CanvasSelectionState(
                    selectedObject: .image(object.id),
                    selectedImageObject: object,
                    selectedLaTeXObject: parent.latexObjects.first(where: { $0.imageObjectID == object.id }),
                    selectedImageCanMoveBackward: !isLocked && canMoveSelectedImageBackward(index: index),
                    selectedImageCanMoveForward: !isLocked && canMoveSelectedImageForward(index: index),
                    viewportFrame: canvas.map { overlayRect(forSourceRect: object.renderedBounds, on: $0) }
                )
            } else if let selectedGeometryObjectID,
                      let object = parent.geometryObjects.first(where: { $0.id == selectedGeometryObjectID }) {
                parent.selectionState = CanvasSelectionState(
                    selectedObject: .geometry(object.id),
                    selectedGeometryObject: object,
                    viewportFrame: canvas.map { overlayRect(forSourceRect: object.renderedBounds, on: $0) }
                )
            } else {
                parent.selectionState = CanvasSelectionState()
            }
        }

        private func activeObjectGroupSelectionState() -> CanvasSelectionState? {
            guard let canvas else { return nil }
            let screenRects = selectedObjectRegionScreenRects(on: canvas)
            guard !screenRects.isEmpty,
                  let groupScreenRect = selectedObjectGroupScreenRect(on: canvas) else { return nil }
            return CanvasSelectionState(
                viewportFrame: groupScreenRect,
                selectedGroupObjectCount: screenRects.count,
                selectedObjectGroupID: matchingSavedObjectGroupID()
            )
        }

        private func selectedObjectRegionScreenRects(on canvas: PKCanvasView) -> [CGRect] {
            let textRects = parent.textObjects.compactMap { object -> CGRect? in
                guard activeRegionSelectedTextObjectIDs.contains(object.id), !object.text.isEmpty else { return nil }
                return screenBoundingRect(for: textSelectionScreenPoints(for: object, on: canvas))?.insetBy(dx: -6, dy: -6)
            }
            let imageRects = parent.imageObjects.compactMap { object -> CGRect? in
                guard activeRegionSelectedImageObjectIDs.contains(object.id) else { return nil }
                return screenBoundingRect(for: imageSelectionScreenPoints(for: object, on: canvas))
            }
            let geometryRects = parent.geometryObjects.compactMap { object -> CGRect? in
                guard activeRegionSelectedGeometryObjectIDs.contains(object.id) else { return nil }
                return screenBoundingRect(for: geometrySelectionScreenPoints(for: object, on: canvas))
            }
            let selectionDrawing = pendingGroupTransformedDrawing ?? parent.drawing
            let strokeRects = selectionDrawing.strokes.enumerated().compactMap { index, stroke -> CGRect? in
                guard activeRegionSelectedStrokeIndexes.contains(index) else { return nil }
                return overlayRect(forSourceRect: sourceBounds(for: stroke), on: canvas)
            }
            return textRects + imageRects + geometryRects + strokeRects
        }

        private func textSelectionScreenPoints(for object: CanvasTextObject, on canvas: PKCanvasView) -> [CGPoint] {
            [
                textRotatedSourcePoint(CGPoint(x: object.frame.minX, y: object.frame.minY), object: object),
                textRotatedSourcePoint(CGPoint(x: object.frame.maxX, y: object.frame.minY), object: object),
                textRotatedSourcePoint(CGPoint(x: object.frame.maxX, y: object.frame.maxY), object: object),
                textRotatedSourcePoint(CGPoint(x: object.frame.minX, y: object.frame.maxY), object: object)
            ].map { screenPoint(for: $0, on: canvas) }
        }

        private func imageSelectionScreenPoints(for object: CanvasImageObject, on canvas: PKCanvasView) -> [CGPoint] {
            [
                imageRotatedSourcePoint(CGPoint(x: object.frame.minX, y: object.frame.minY), object: object),
                imageRotatedSourcePoint(CGPoint(x: object.frame.maxX, y: object.frame.minY), object: object),
                imageRotatedSourcePoint(CGPoint(x: object.frame.maxX, y: object.frame.maxY), object: object),
                imageRotatedSourcePoint(CGPoint(x: object.frame.minX, y: object.frame.maxY), object: object)
            ].map { screenPoint(for: $0, on: canvas) }
        }

        private func geometrySelectionScreenPoints(for object: CanvasGeometryObject, on canvas: PKCanvasView) -> [CGPoint] {
            if object.shape == .line {
                let start = CGPoint(x: object.x, y: object.y)
                let end = CGPoint(x: object.x + object.width, y: object.y + object.height)
                return [
                    rotatedGeometryScreenPoint(start, object: object, on: canvas),
                    rotatedGeometryScreenPoint(end, object: object, on: canvas)
                ]
            }

            let bounds = object.renderedBounds
            return [
                CGPoint(x: bounds.minX, y: bounds.minY),
                CGPoint(x: bounds.maxX, y: bounds.minY),
                CGPoint(x: bounds.maxX, y: bounds.maxY),
                CGPoint(x: bounds.minX, y: bounds.maxY)
            ].map { rotatedGeometryScreenPoint($0, object: object, on: canvas) }
        }

        private func screenBoundingRect(for points: [CGPoint]) -> CGRect? {
            guard let first = points.first else { return nil }
            var minX = first.x
            var maxX = first.x
            var minY = first.y
            var maxY = first.y
            for point in points.dropFirst() {
                minX = min(minX, point.x)
                maxX = max(maxX, point.x)
                minY = min(minY, point.y)
                maxY = max(maxY, point.y)
            }
            return CGRect(x: minX, y: minY, width: max(maxX - minX, 1), height: max(maxY - minY, 1))
                .insetBy(dx: -6, dy: -6)
        }

        private func canMoveSelectedImageBackward(index: Int?) -> Bool {
            guard let index else { return false }
            return index > 0 || parent.objectLayerState.imageLayerPosition != .belowGeometry
        }

        private func canMoveSelectedImageForward(index: Int?) -> Bool {
            guard let index else { return false }
            return index < parent.imageObjects.index(before: parent.imageObjects.endIndex)
                || parent.objectLayerState.imageLayerPosition != .aboveText
        }

        private func clearObjectSelection(using canvas: PKCanvasView) {
            finishTextEditing()
            selectedTextObjectID = nil
            selectedImageObjectID = nil
            selectedGeometryObjectID = nil
            lastSelectedTextObjectID = nil
            lastSelectedImageObjectID = nil
            lastSelectedGeometryObjectID = nil
            clearObjectDragState()
            hostView?.coverObjectsView.clearSelection()
            clearRegionSelection()
            updateSharedSelectionState()
            updateHostTextObjects(using: canvas)
            updateHostImageObjects(using: canvas)
            updateHostGeometryObjects(using: canvas)
            publishImageFromModel()
        }

        private func groupSelectedObjects(using canvas: PKCanvasView) {
            guard let activeGroup = activeObjectGroup() else {
                _ = convertSelectedStrokesToImageObject(isLocked: false, using: canvas)
                return
            }
            if matchingSavedObjectGroupID() != nil { return }
            parent.onInteractionBegan?()
            var layerState = parent.objectLayerState
            layerState.objectGroups.removeAll { group in
                !group.textObjectIDs.isDisjoint(with: activeGroup.textObjectIDs)
                    || !group.imageObjectIDs.isDisjoint(with: activeGroup.imageObjectIDs)
                    || !group.geometryObjectIDs.isDisjoint(with: activeGroup.geometryObjectIDs)
            }
            layerState.objectGroups.append(CanvasObjectGroup(
                id: activeGroup.id,
                textObjectIDs: activeGroup.textObjectIDs,
                imageObjectIDs: activeGroup.imageObjectIDs,
                geometryObjectIDs: activeGroup.geometryObjectIDs,
                isExplicit: true
            ))
            parent.objectLayerState = layerState
            updateRegionSelectionHighlight(on: canvas)
        }

        private func lockSelectedRegion(using canvas: PKCanvasView) {
            guard activeObjectRegionSelectionCount > 0 else { return }
            parent.onInteractionBegan?()

            if !activeRegionSelectedTextObjectIDs.isEmpty {
                parent.textObjects = parent.textObjects.map { object in
                    var updated = object
                    if activeRegionSelectedTextObjectIDs.contains(object.id) {
                        updated.isLocked = true
                    }
                    return updated
                }
            }
            if !activeRegionSelectedImageObjectIDs.isEmpty {
                parent.imageObjects = parent.imageObjects.map { object in
                    var updated = object
                    if activeRegionSelectedImageObjectIDs.contains(object.id) {
                        updated.isLocked = true
                    }
                    return updated
                }
            }
            if !activeRegionSelectedGeometryObjectIDs.isEmpty {
                parent.geometryObjects = parent.geometryObjects.map { object in
                    var updated = object
                    if activeRegionSelectedGeometryObjectIDs.contains(object.id) {
                        updated.isLocked = true
                    }
                    return updated
                }
            }

            if !activeRegionSelectedStrokeIndexes.isEmpty {
                _ = convertSelectedStrokesToImageObject(isLocked: true, using: canvas)
                return
            }

            updateHostTextObjects(using: canvas)
            updateHostImageObjects(using: canvas)
            updateHostGeometryObjects(using: canvas)
            updateRegionSelectionHighlight(on: canvas)
            updateSharedSelectionState()
            publishImageFromModel()
        }

        private func ungroupSelectedObjects(using canvas: PKCanvasView) {
            guard activeObjectRegionSelectionCount > 1 else { return }
            let savedGroupID = matchingSavedObjectGroupID()
            guard let savedGroupID else { return }
            parent.onInteractionBegan?()
            var layerState = parent.objectLayerState
            layerState.objectGroups.removeAll { $0.id == savedGroupID }
            parent.objectLayerState = layerState
            updateRegionSelectionHighlight(on: canvas)
        }

        private func duplicateSelectedTextObject(using canvas: PKCanvasView) {
            finishTextEditing()
            if activeSelectionTarget == .region {
                _ = duplicateSelectedRegionAsImageObject(using: canvas)
                return
            }
            if duplicateSelectedRegion(using: canvas) {
                return
            }
            if let targetID = selectedGeometryObjectID {
                duplicateGeometryObject(targetID, using: canvas)
                return
            }
            if let targetID = selectedImageObjectID ?? lastSelectedImageObjectID {
                duplicateImageObject(targetID, using: canvas)
                return
            }
            guard let targetID = selectedTextObjectID ?? lastSelectedTextObjectID,
                  let object = parent.textObjects.first(where: { $0.id == targetID }) else {
                return
            }
            duplicateTextObject(targetID, object: object, using: canvas)
        }

        private func duplicateTextObject(_ id: UUID, using canvas: PKCanvasView) {
            guard let object = parent.textObjects.first(where: { $0.id == id }) else { return }
            duplicateTextObject(id, object: object, using: canvas)
        }

        private func duplicateTextObject(_ id: UUID, object: CanvasTextObject, using canvas: PKCanvasView) {
            parent.onInteractionBegan?()
            let offset = max(24 / max(canvas.zoomScale, 0.001), 12)
            let duplicate = CanvasTextObject(
                text: object.text,
                x: object.x + offset,
                y: object.y + offset,
                width: object.width,
                height: object.height,
                fontSize: object.fontSize,
                red: object.red,
                green: object.green,
                blue: object.blue,
                alpha: object.alpha,
                backgroundRed: object.backgroundRed,
                backgroundGreen: object.backgroundGreen,
                backgroundBlue: object.backgroundBlue,
                backgroundAlpha: object.backgroundAlpha,
                isBold: object.isBold,
                isItalic: object.isItalic,
                isUnderlined: object.isUnderlined,
                fontName: object.fontName,
                rotation: object.rotation,
                isLocked: object.isLocked
            )
            var textObjects = parent.textObjects
            textObjects.append(duplicate)
            parent.textObjects = textObjects
            setSelectedTextObjectID(duplicate.id)
            updateHostTextObjects(using: canvas)
            publishImageFromModel()
        }

        private func deleteSelectedTextObject(using canvas: PKCanvasView) {
            finishTextEditing()
            if activeSelectionTarget == .region {
                _ = fillSelectedRegionWithBackground(using: canvas)
                return
            }
            if deleteSelectedRegion(using: canvas) {
                return
            }
            if let targetID = selectedGeometryObjectID {
                deleteGeometryObject(targetID, using: canvas)
                return
            }
            if let targetID = selectedImageObjectID ?? lastSelectedImageObjectID {
                deleteImageObject(targetID, using: canvas)
                return
            }
            guard let targetID = selectedTextObjectID ?? lastSelectedTextObjectID,
                  let index = parent.textObjects.firstIndex(where: { $0.id == targetID }) else {
                return
            }
            deleteTextObject(at: index, using: canvas)
        }

        private func deleteTextObject(_ id: UUID, using canvas: PKCanvasView) {
            guard let index = parent.textObjects.firstIndex(where: { $0.id == id }) else { return }
            deleteTextObject(at: index, using: canvas)
        }

        private func deleteTextObject(at index: Int, using canvas: PKCanvasView) {
            guard parent.textObjects[index].isLocked != true else { return }
            parent.onInteractionBegan?()
            var textObjects = parent.textObjects
            let removedID = textObjects[index].id
            textObjects.remove(at: index)
            parent.textObjects = textObjects
            setSelectedTextObjectID(nil)
            lastSelectedTextObjectID = nil
            movingTextObjectID = nil
            resizingTextObjectID = nil
            parent.animationState.removeAnimation(
                for: CanvasAnimatedObjectRef(kind: .text, id: removedID)
            )
            updateHostTextObjects(using: canvas)
            publishImageFromModel()
        }

        private func setTextObjectLocked(_ id: UUID, isLocked: Bool, using canvas: PKCanvasView) {
            guard let index = parent.textObjects.firstIndex(where: { $0.id == id }) else { return }
            parent.onInteractionBegan?()
            var textObjects = parent.textObjects
            textObjects[index].isLocked = isLocked ? true : nil
            parent.textObjects = textObjects
            setSelectedTextObjectID(id)
            clearObjectDragState()
            updateSharedSelectionState()
            updateHostTextObjects(using: canvas)
            publishImageFromModel()
        }

        private func duplicateImageObject(_ id: UUID, using canvas: PKCanvasView) {
            guard let object = parent.imageObjects.first(where: { $0.id == id }) else { return }
            parent.onInteractionBegan?()
            let offset = max(24 / max(canvas.zoomScale, 0.001), 12)
            let duplicate = CanvasImageObject(
                imageFileName: object.imageFileName,
                x: object.x + offset,
                y: object.y + offset,
                width: object.width,
                height: object.height,
                rotation: object.rotation,
                isLocked: object.isLocked
            )
            parent.imageObjects.append(duplicate)
            if let latexObject = parent.latexObjects.first(where: { $0.imageObjectID == object.id }) {
                parent.latexObjects.append(CanvasLaTeXObject(
                    imageObjectID: duplicate.id,
                    latexSource: latexObject.latexSource,
                    librarySourceLaTeX: latexObject.librarySourceLaTeX,
                    hasRecordedLibraryDerivative: latexObject.hasRecordedLibraryDerivative
                ))
            }
            setSelectedImageObjectID(duplicate.id)
            updateHostImageObjects(using: canvas)
            publishImageFromModel()
        }

        private func deleteImageObject(_ id: UUID, using canvas: PKCanvasView) {
            guard let object = parent.imageObjects.first(where: { $0.id == id }),
                  object.isLocked != true else { return }
            parent.onInteractionBegan?()
            parent.imageObjects.removeAll { $0.id == id }
            parent.latexObjects.removeAll { $0.imageObjectID == id }
            setSelectedImageObjectID(nil)
            lastSelectedImageObjectID = nil
            movingImageObjectID = nil
            resizingImageObjectID = nil
            rotatingImageObjectID = nil
            parent.animationState.removeAnimation(for: CanvasAnimatedObjectRef(kind: .image, id: id))
            updateHostImageObjects(using: canvas)
            publishImageFromModel()
        }

        private func reorderImageObject(
            _ id: UUID,
            action: CanvasObjectCommand.ImageLayerAction,
            using canvas: PKCanvasView
        ) {
            guard let currentIndex = parent.imageObjects.firstIndex(where: { $0.id == id }),
                  parent.imageObjects[currentIndex].isLocked != true else { return }
            let lastIndex = parent.imageObjects.index(before: parent.imageObjects.endIndex)
            var targetIndex = currentIndex
            var layerState = parent.objectLayerState
            switch action {
            case .bringForward:
                if currentIndex < lastIndex {
                    targetIndex = currentIndex + 1
                } else {
                    layerState.imageLayerPosition = layerState.imageLayerPosition.raised
                }
            case .sendBackward:
                if currentIndex > 0 {
                    targetIndex = currentIndex - 1
                } else {
                    layerState.imageLayerPosition = layerState.imageLayerPosition.lowered
                }
            case .bringToFront:
                layerState.imageLayerPosition = .aboveText
                targetIndex = lastIndex
            case .sendToBack:
                layerState.imageLayerPosition = .belowGeometry
                targetIndex = 0
            }
            guard targetIndex != currentIndex || layerState != parent.objectLayerState else { return }

            parent.onInteractionBegan?()
            if targetIndex != currentIndex {
                var imageObjects = parent.imageObjects
                let object = imageObjects.remove(at: currentIndex)
                imageObjects.insert(object, at: targetIndex)
                parent.imageObjects = imageObjects
            }
            parent.objectLayerState = layerState
            setSelectedImageObjectID(id)
            updateSharedSelectionState()
            updateHostImageObjects(using: canvas)
            hostView?.updateObjectLayerState(layerState)
            publishImageFromModel()
        }

        private func setImageObjectLocked(_ id: UUID, isLocked: Bool, using canvas: PKCanvasView) {
            guard let index = parent.imageObjects.firstIndex(where: { $0.id == id }) else { return }
            parent.onInteractionBegan?()
            var imageObjects = parent.imageObjects
            imageObjects[index].isLocked = isLocked ? true : nil
            parent.imageObjects = imageObjects
            setSelectedImageObjectID(id)
            clearObjectDragState()
            updateSharedSelectionState()
            updateHostImageObjects(using: canvas)
            publishImageFromModel()
        }

        private func duplicateGeometryObject(_ id: UUID, using canvas: PKCanvasView) {
            guard let object = parent.geometryObjects.first(where: { $0.id == id }) else { return }
            parent.onInteractionBegan?()
            let offset = max(24 / max(canvas.zoomScale, 0.001), 12)
            let duplicate = CanvasGeometryObject(
                shape: object.shape,
                x: object.x + offset,
                y: object.y + offset,
                width: object.width,
                height: object.height,
                strokeRed: object.strokeRed,
                strokeGreen: object.strokeGreen,
                strokeBlue: object.strokeBlue,
                strokeAlpha: object.strokeAlpha,
                strokeWidth: object.strokeWidth,
                fillRed: object.fillRed,
                fillGreen: object.fillGreen,
                fillBlue: object.fillBlue,
                fillOpacity: object.fillOpacity,
                polygonSides: object.polygonSides,
                arrow: object.arrow,
                apexOffset: object.apexOffset,
                rotation: object.rotation,
                pivotX: object.pivotX.map { $0 + offset },
                pivotY: object.pivotY.map { $0 + offset },
                isLocked: object.isLocked
            )
            var geometryObjects = parent.geometryObjects
            geometryObjects.append(duplicate)
            parent.geometryObjects = geometryObjects
            setSelectedGeometryObjectID(duplicate.id)
            updateHostGeometryObjects(using: canvas)
            publishImageFromModel()
        }

        private func updateGeometryObject(_ update: CanvasGeometryUpdate, using canvas: PKCanvasView) {
            guard let index = parent.geometryObjects.firstIndex(where: { $0.id == update.id }) else { return }
            var geometryObjects = parent.geometryObjects
            geometryObjects[index].shape = update.shape
            geometryObjects[index].strokeRed = update.strokeColor.red
            geometryObjects[index].strokeGreen = update.strokeColor.green
            geometryObjects[index].strokeBlue = update.strokeColor.blue
            geometryObjects[index].strokeAlpha = update.strokeColor.alpha
            geometryObjects[index].strokeWidth = update.strokeWidth
            geometryObjects[index].fillRed = update.fillColor.red
            geometryObjects[index].fillGreen = update.fillColor.green
            geometryObjects[index].fillBlue = update.fillColor.blue
            geometryObjects[index].fillOpacity = update.fillOpacity
            geometryObjects[index].polygonSides = update.polygonSides
            geometryObjects[index].arrow = update.arrow
            parent.geometryObjects = geometryObjects
            if selectedGeometryObjectID == update.id {
                updateSharedSelectionState()
            }
            updateHostGeometryObjects(using: canvas)
            publishImageFromModel()
        }

        private func setGeometryObjectLocked(_ id: UUID, isLocked: Bool, using canvas: PKCanvasView) {
            guard let index = parent.geometryObjects.firstIndex(where: { $0.id == id }) else { return }
            parent.onInteractionBegan?()
            var geometryObjects = parent.geometryObjects
            geometryObjects[index].isLocked = isLocked ? true : nil
            parent.geometryObjects = geometryObjects
            setSelectedGeometryObjectID(id)
            clearObjectDragState()
            updateSharedSelectionState()
            updateHostGeometryObjects(using: canvas)
            publishImageFromModel()
        }

        private func deleteGeometryObject(_ id: UUID, using canvas: PKCanvasView) {
            guard parent.geometryObjects.contains(where: { $0.id == id }) else { return }
            parent.onInteractionBegan?()
            parent.geometryObjects.removeAll { $0.id == id }
            setSelectedGeometryObjectID(nil)
            lastSelectedGeometryObjectID = nil
            clearObjectDragState()
            parent.animationState.removeAnimation(for: CanvasAnimatedObjectRef(kind: .geometry, id: id))
            updateHostGeometryObjects(using: canvas)
            publishImageFromModel()
        }

        private func copySelectedRegionToPasteboard(using canvas: PKCanvasView) {
            guard let snapshot = makeRegionSnapshot() else { return }
            let payload = CanvasExtractedImageClipboardPayload(
                pngData: snapshot.pngData,
                sourceBounds: snapshot.sourceBounds
            )
            if let data = try? JSONEncoder().encode(payload) {
                UIPasteboard.general.items = [[
                    Self.extractedImagePasteboardType: data,
                    "public.png": snapshot.pngData
                ]]
            }
        }

        private static let semanticObjectPasteboardType = "com.mathboard.canvas.semantic-object"
        private static let extractedImagePasteboardType = "com.mathboard.canvas.extracted-image"

        private struct CanvasExtractedImageClipboardPayload: Codable {
            var pngData: Data
            var sourceBounds: CGRect
        }

        private func copySelectedSemanticObjectToPasteboard(using canvas: PKCanvasView) {
            finishTextEditing()
            if let targetID = selectedGeometryObjectID ?? lastSelectedGeometryObjectID {
                copySemanticObject(.geometry(targetID), using: canvas)
                return
            }
            if let targetID = selectedImageObjectID ?? lastSelectedImageObjectID {
                copySemanticObject(.image(targetID), using: canvas)
                return
            }
            if let targetID = selectedTextObjectID ?? lastSelectedTextObjectID {
                copySemanticObject(.text(targetID), using: canvas)
                return
            }
        }

        private func copySemanticObject(_ object: CanvasSelectionState.Object, using canvas: PKCanvasView) {
            switch object {
            case .text(let id):
                guard let textObject = parent.textObjects.first(where: { $0.id == id }) else { return }
                writeSemanticObjectToPasteboard(.text(textObject))
            case .geometry(let id):
                guard let geometryObject = parent.geometryObjects.first(where: { $0.id == id }) else { return }
                writeSemanticObjectToPasteboard(.geometry(geometryObject))
            case .image(let id):
                guard let imageObject = parent.imageObjects.first(where: { $0.id == id }) else { return }
                let imageURL = CanvasImageObject.assetDirectoryURL(forDrawingURL: parent.drawingURL)
                    .appendingPathComponent(imageObject.imageFileName)
                guard let data = try? Data(contentsOf: imageURL) else { return }
                if let latexObject = parent.latexObjects.first(where: { $0.imageObjectID == imageObject.id }) {
                    writeSemanticObjectToPasteboard(.latex(imageObject, latexObject, data), imageData: data)
                } else {
                    writeSemanticObjectToPasteboard(.image(imageObject, data), imageData: data)
                }
            }
        }

        private func writeSemanticObjectToPasteboard(_ payload: CanvasSemanticClipboardPayload, imageData: Data? = nil) {
            guard let data = try? JSONEncoder().encode(payload) else { return }
            if let imageData {
                UIPasteboard.general.items = [[
                    Self.semanticObjectPasteboardType: data,
                    "public.png": imageData
                ]]
            } else {
                UIPasteboard.general.setData(data, forPasteboardType: Self.semanticObjectPasteboardType)
            }
        }

        private func semanticObjectPayloadFromPasteboard() -> CanvasSemanticClipboardPayload? {
            guard let data = UIPasteboard.general.data(forPasteboardType: Self.semanticObjectPasteboardType) else {
                return nil
            }
            return try? JSONDecoder().decode(CanvasSemanticClipboardPayload.self, from: data)
        }

        private func extractedImagePayloadFromPasteboard() -> CanvasExtractedImageClipboardPayload? {
            if let data = UIPasteboard.general.data(forPasteboardType: Self.extractedImagePasteboardType),
               let payload = try? JSONDecoder().decode(CanvasExtractedImageClipboardPayload.self, from: data) {
                return payload
            }
            guard let image = UIPasteboard.general.image,
                  let pngData = image.pngData() else {
                return nil
            }
            return CanvasExtractedImageClipboardPayload(
                pngData: pngData,
                sourceBounds: CGRect(origin: .zero, size: image.size)
            )
        }

        private func canPasteClipboardObject() -> Bool {
            semanticObjectPayloadFromPasteboard() != nil || extractedImagePayloadFromPasteboard() != nil
        }

        private func pasteClipboardObjectFromPasteboard(using canvas: PKCanvasView, at sourcePoint: CGPoint? = nil) {
            if semanticObjectPayloadFromPasteboard() != nil {
                pasteSemanticObjectFromPasteboard(using: canvas, at: sourcePoint)
            } else {
                pasteExtractedImageFromPasteboard(using: canvas, at: sourcePoint)
            }
        }

        private func pasteSemanticObjectFromPasteboard(using canvas: PKCanvasView, at sourcePoint: CGPoint? = nil) {
            guard let payload = semanticObjectPayloadFromPasteboard() else { return }
            parent.onInteractionBegan?()
            let offset = max(24 / max(canvas.zoomScale, 0.001), 12)

            switch payload {
            case .text(let object):
                let pastedOrigin = sourcePoint ?? CGPoint(x: object.x + offset, y: object.y + offset)
                let pasted = CanvasTextObject(
                    text: object.text,
                    x: pastedOrigin.x,
                    y: pastedOrigin.y,
                    width: object.width,
                    height: object.height,
                    fontSize: object.fontSize,
                    red: object.red,
                    green: object.green,
                    blue: object.blue,
                    alpha: object.alpha,
                    backgroundRed: object.backgroundRed,
                    backgroundGreen: object.backgroundGreen,
                    backgroundBlue: object.backgroundBlue,
                    backgroundAlpha: object.backgroundAlpha,
                    isBold: object.isBold,
                    isItalic: object.isItalic,
                    isUnderlined: object.isUnderlined,
                    fontName: object.fontName,
                    rotation: object.rotation,
                    isLocked: object.isLocked
                )
                var textObjects = parent.textObjects
                textObjects.append(pasted)
                parent.textObjects = textObjects
                setSelectedTextObjectID(pasted.id)
                updateHostTextObjects(using: canvas)
            case .image(let object, let data):
                let pastedOrigin = sourcePoint ?? CGPoint(x: object.x + offset, y: object.y + offset)
                let fileName = "\(UUID().uuidString).png"
                let assetDirectoryURL = CanvasImageObject.assetDirectoryURL(forDrawingURL: parent.drawingURL)
                let assetURL = assetDirectoryURL.appendingPathComponent(fileName)
                do {
                    try FileManager.default.createDirectory(
                        at: assetDirectoryURL,
                        withIntermediateDirectories: true
                    )
                    try data.write(to: assetURL, options: .atomic)
                } catch {
                    print("[Canvas] semantic image paste save error: \(error)")
                    return
                }
                let pasted = CanvasImageObject(
                    imageFileName: fileName,
                    x: pastedOrigin.x,
                    y: pastedOrigin.y,
                    width: object.width,
                    height: object.height,
                    rotation: object.rotation,
                    isLocked: object.isLocked
                )
                var imageObjects = parent.imageObjects
                imageObjects.append(pasted)
                parent.imageObjects = imageObjects
                setSelectedImageObjectID(pasted.id)
                updateHostImageObjects(using: canvas)
            case .latex(let object, let latexObject, let data):
                let pastedOrigin = sourcePoint ?? CGPoint(x: object.x + offset, y: object.y + offset)
                guard let pasted = createImageObject(
                    pngData: data,
                    frame: CGRect(
                        x: pastedOrigin.x,
                        y: pastedOrigin.y,
                        width: object.width,
                        height: object.height
                    ),
                    isLocked: object.isLocked == true
                ) else {
                    return
                }
                var imageObjects = parent.imageObjects
                imageObjects.append(pasted)
                parent.imageObjects = imageObjects
                var latexObjects = parent.latexObjects
                latexObjects.append(CanvasLaTeXObject(
                    imageObjectID: pasted.id,
                    latexSource: latexObject.latexSource,
                    librarySourceLaTeX: latexObject.librarySourceLaTeX,
                    hasRecordedLibraryDerivative: latexObject.hasRecordedLibraryDerivative
                ))
                parent.latexObjects = latexObjects
                setSelectedImageObjectID(pasted.id)
                updateHostImageObjects(using: canvas)
            case .geometry(let object):
                let pastedOrigin = sourcePoint ?? CGPoint(x: object.x + offset, y: object.y + offset)
                let deltaX = pastedOrigin.x - object.x
                let deltaY = pastedOrigin.y - object.y
                let pasted = CanvasGeometryObject(
                    shape: object.shape,
                    x: pastedOrigin.x,
                    y: pastedOrigin.y,
                    width: object.width,
                    height: object.height,
                    strokeRed: object.strokeRed,
                    strokeGreen: object.strokeGreen,
                    strokeBlue: object.strokeBlue,
                    strokeAlpha: object.strokeAlpha,
                    strokeWidth: object.strokeWidth,
                    fillRed: object.fillRed,
                    fillGreen: object.fillGreen,
                    fillBlue: object.fillBlue,
                    fillOpacity: object.fillOpacity,
                    polygonSides: object.polygonSides,
                    arrow: object.arrow,
                    apexOffset: object.apexOffset,
                    rotation: object.rotation,
                    pivotX: object.pivotX.map { $0 + deltaX },
                    pivotY: object.pivotY.map { $0 + deltaY },
                    isLocked: object.isLocked
                )
                var geometryObjects = parent.geometryObjects
                geometryObjects.append(pasted)
                parent.geometryObjects = geometryObjects
                setSelectedGeometryObjectID(pasted.id)
                updateHostGeometryObjects(using: canvas)
            }
            publishImageFromModel()
        }

        private func pasteExtractedImageFromPasteboard(using canvas: PKCanvasView, at sourcePoint: CGPoint? = nil) {
            guard let payload = extractedImagePayloadFromPasteboard() else { return }
            let offset = max(24 / max(canvas.zoomScale, 0.001), 12)
            let origin = sourcePoint ?? CGPoint(
                x: payload.sourceBounds.minX + offset,
                y: payload.sourceBounds.minY + offset
            )
            let frame = CGRect(
                x: origin.x,
                y: origin.y,
                width: max(payload.sourceBounds.width, 1),
                height: max(payload.sourceBounds.height, 1)
            )
            guard saveImageObject(
                pngData: payload.pngData,
                frame: frame,
                selectAfterInsert: true,
                notifyExtractedPlacement: true,
                using: canvas
            ) else {
                return
            }
            clearRegionSelection()
            publishImageFromModel()
        }

        private func extractSelectedRegionAsImageSticker(using canvas: PKCanvasView) {
            _ = recordSelectedRegionAsLibrarySticker()
        }

        private func recordSelectedRegionAsLibrarySticker() -> Bool {
            guard let snapshot = makeRegionSnapshot() else { return false }
            parent.onExtractedRegionPlaced?(CanvasExtractedRegion(
                pngData: snapshot.pngData,
                sourceBounds: snapshot.sourceBounds
            ))
            clearRegionSelection()
            return true
        }

        private func sendSelectedRegionToNextSlide(using canvas: PKCanvasView) {
            guard let snapshot = makeRegionSnapshot() else { return }
            parent.onExtractedRegionSend?(CanvasExtractedRegion(
                pngData: snapshot.pngData,
                sourceBounds: snapshot.sourceBounds
            ))
            clearRegionSelection()
            publishImageFromModel()
        }

        private func performActiveExtractActionIfPossible(using canvas: PKCanvasView) -> Bool {
            guard activeSelectionTarget == .region,
                  activeRegionSelection != nil else { return false }

            let didComplete: Bool
            switch activeExtractAction {
            case .copy:
                guard makeRegionSnapshot() != nil else { return false }
                copySelectedRegionToPasteboard(using: canvas)
                didComplete = true
            case .clone:
                didComplete = duplicateSelectedRegionAsImageObject(using: canvas)
            case .send:
                guard makeRegionSnapshot() != nil else { return false }
                sendSelectedRegionToNextSlide(using: canvas)
                didComplete = true
            case .sticker:
                didComplete = recordSelectedRegionAsLibrarySticker()
            case .delete:
                didComplete = fillSelectedRegionWithBackground(using: canvas)
            }

            if didComplete && shouldFinishActiveExtractAction {
                parent.onExtractActionCompleted?()
            }
            return didComplete
        }

        private var shouldFinishActiveExtractAction: Bool {
            switch activeExtractAction {
            case .copy, .sticker, .send:
                return false
            case .clone, .delete:
                return true
            }
        }

        private func fillSelectedRegionWithBackground(using canvas: PKCanvasView) -> Bool {
            guard let activeRegionSelection else { return false }
            let sourceBounds = normalizedRegionBounds(activeRegionSelection.bounds)
            guard sourceBounds.width >= 2, sourceBounds.height >= 2 else { return false }

            let destinationSize = CGSize(
                width: max(sourceBounds.width, 1),
                height: max(sourceBounds.height, 1)
            )
            let format = UIGraphicsImageRendererFormat()
            format.scale = 2
            format.opaque = false
            let image = UIGraphicsImageRenderer(size: destinationSize, format: format).image { rendererContext in
                let context = rendererContext.cgContext
                context.clear(CGRect(origin: .zero, size: destinationSize))
                context.saveGState()
                applyRegionClip(activeRegionSelection, sourceBounds: sourceBounds, in: context)
                context.setFillColor(UIColor.white.cgColor)
                context.fill(CGRect(origin: .zero, size: destinationSize))
                context.restoreGState()
            }
            guard let pngData = image.pngData() else { return false }
            guard saveRegionImageObject(
                pngData: pngData,
                sourceBounds: sourceBounds,
                offset: .zero,
                selectAfterInsert: false,
                isLocked: true,
                notifyExtractedPlacement: false,
                using: canvas
            ) else {
                return false
            }
            clearRegionSelection()
            updateSharedSelectionState()
            publishImageFromModel()
            return true
        }

        private func makeRegionSnapshot() -> (image: UIImage, pngData: Data, sourceBounds: CGRect)? {
            guard let activeRegionSelection else { return nil }
            let sourceBounds = normalizedRegionBounds(activeRegionSelection.bounds)
            guard sourceBounds.width >= 2, sourceBounds.height >= 2 else { return nil }
            let image = renderRegionSnapshot(selection: activeRegionSelection, sourceBounds: sourceBounds)
            guard let pngData = image.pngData() else { return nil }
            return (image, pngData, sourceBounds)
        }

        private func makeSelectedStrokesSnapshot() -> (pngData: Data, sourceBounds: CGRect)? {
            let indexes = activeRegionSelectedStrokeIndexes.sorted()
            guard !indexes.isEmpty else { return nil }
            let strokes = parent.drawing.strokes
            let selectedStrokes = indexes.compactMap { index in
                strokes.indices.contains(index) ? strokes[index] : nil
            }
            guard !selectedStrokes.isEmpty else { return nil }

            let strokeBounds = selectedStrokes
                .map(sourceBounds(for:))
                .reduce(CGRect.null) { $0.union($1) }
            let sourceBounds = normalizedRegionBounds(strokeBounds)
            guard sourceBounds.width >= 2, sourceBounds.height >= 2 else { return nil }

            let destinationSize = CGSize(width: max(sourceBounds.width, 1), height: max(sourceBounds.height, 1))
            let destinationRect = CGRect(origin: .zero, size: destinationSize)
            let canvasSourceRect = sourceBounds.offsetBy(
                dx: PencilKitCanvasGeometry.drawingOriginOffset.x,
                dy: PencilKitCanvasGeometry.drawingOriginOffset.y
            )
            let format = UIGraphicsImageRendererFormat()
            format.scale = 2
            format.opaque = false
            let drawing = PKDrawing(strokes: selectedStrokes)
            let image = UIGraphicsImageRenderer(size: destinationSize, format: format).image { context in
                context.cgContext.clear(destinationRect)
                drawing.image(from: canvasSourceRect, scale: format.scale).draw(in: destinationRect)
            }
            guard let pngData = image.pngData() else { return nil }
            return (pngData, sourceBounds)
        }

        private func normalizedRegionBounds(_ bounds: CGRect) -> CGRect {
            bounds.integral.insetBy(dx: -2, dy: -2)
        }

        private func saveRegionImageObject(
            pngData: Data,
            sourceBounds: CGRect,
            offset: CGPoint,
            selectAfterInsert: Bool,
            isLocked: Bool = false,
            notifyExtractedPlacement: Bool = true,
            using canvas: PKCanvasView
        ) -> Bool {
            let fileName = "\(UUID().uuidString).png"
            let assetDirectoryURL = CanvasImageObject.assetDirectoryURL(forDrawingURL: parent.drawingURL)
            let assetURL = assetDirectoryURL.appendingPathComponent(fileName)
            do {
                try FileManager.default.createDirectory(
                    at: assetDirectoryURL,
                    withIntermediateDirectories: true
                )
                try pngData.write(to: assetURL, options: .atomic)
            } catch {
                print("[Canvas] region snapshot save error: \(error)")
                return false
            }

            parent.onInteractionBegan?()
            let imageObject = CanvasImageObject(
                imageFileName: fileName,
                x: sourceBounds.minX + offset.x,
                y: sourceBounds.minY + offset.y,
                width: sourceBounds.width,
                height: sourceBounds.height,
                isLocked: isLocked ? true : nil
            )
            parent.imageObjects.append(imageObject)
            if selectAfterInsert {
                setSelectedImageObjectID(imageObject.id)
            }
            updateHostImageObjects(using: canvas)
            if notifyExtractedPlacement {
                parent.onExtractedRegionPlaced?(CanvasExtractedRegion(
                    pngData: pngData,
                    sourceBounds: sourceBounds.offsetBy(dx: offset.x, dy: offset.y)
                ))
            }
            return true
        }

        private func convertSelectedStrokesToImageObject(isLocked: Bool, using canvas: PKCanvasView) -> Bool {
            let matchingStrokeIndexes = activeRegionSelectedStrokeIndexes
            guard !matchingStrokeIndexes.isEmpty,
                  let snapshot = makeSelectedStrokesSnapshot() else { return false }
            guard saveRegionImageObject(
                pngData: snapshot.pngData,
                sourceBounds: snapshot.sourceBounds,
                offset: .zero,
                selectAfterInsert: true,
                isLocked: isLocked,
                notifyExtractedPlacement: false,
                using: canvas
            ) else {
                return false
            }

            let remainingStrokes = parent.drawing.strokes.enumerated().compactMap { index, stroke in
                matchingStrokeIndexes.contains(index) ? nil : stroke
            }
            parent.drawing = PKDrawing(strokes: remainingStrokes)
            canvas.drawing = parent.drawing
            activeRegionSelectedStrokeIndexes = []
            clearRegionSelection()
            updateSharedSelectionState()
            updateHostImageObjects(using: canvas)
            publishImageFromModel()
            return true
        }

        private func saveImageObject(
            pngData: Data,
            imageFileExtension: String = "png",
            frame: CGRect,
            selectAfterInsert: Bool,
            isLocked: Bool = false,
            notifyExtractedPlacement: Bool = false,
            using canvas: PKCanvasView
        ) -> Bool {
            let fileName = "\(UUID().uuidString).\(Self.imageFileExtension(for: pngData, preferredExtension: imageFileExtension))"
            let assetDirectoryURL = CanvasImageObject.assetDirectoryURL(forDrawingURL: parent.drawingURL)
            let assetURL = assetDirectoryURL.appendingPathComponent(fileName)
            do {
                try FileManager.default.createDirectory(
                    at: assetDirectoryURL,
                    withIntermediateDirectories: true
                )
                try pngData.write(to: assetURL, options: .atomic)
            } catch {
                print("[Canvas] image paste save error: \(error)")
                return false
            }

            parent.onInteractionBegan?()
            let imageObject = CanvasImageObject(
                imageFileName: fileName,
                x: frame.minX,
                y: frame.minY,
                width: frame.width,
                height: frame.height,
                isLocked: isLocked ? true : nil
            )
            parent.imageObjects.append(imageObject)
            if selectAfterInsert {
                setSelectedImageObjectID(imageObject.id)
            }
            updateHostImageObjects(using: canvas)
            if notifyExtractedPlacement {
                parent.onExtractedRegionPlaced?(CanvasExtractedRegion(
                    pngData: pngData,
                    sourceBounds: frame
                ))
            }
            return true
        }

        private static func normalizedImageFileExtension(_ fileExtension: String) -> String {
            let normalized = fileExtension
                .trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespacesAndNewlines))
                .lowercased()
            return normalized.isEmpty ? "png" : normalized
        }

        private static func imageFileExtension(for data: Data, preferredExtension: String) -> String {
            if data.starts(with: [0xFF, 0xD8, 0xFF]) {
                return "jpg"
            }
            if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
                return "png"
            }
            return normalizedImageFileExtension(preferredExtension)
        }

        private func insertLaTeXObject(_ insertion: CanvasLaTeXInsertion, using canvas: PKCanvasView) {
            let frame: CGRect
            if let canvasPoint = insertion.canvasPoint {
                frame = sourceFrame(
                    forDroppedImageInsertion: CanvasDroppedImageInsertion(
                        pngData: insertion.pngData,
                        displaySize: insertion.displaySize,
                        canvasPoint: canvasPoint
                    ),
                    on: canvas
                )
            } else {
                frame = sourceFrame(
                    forViewportImageInsertion: CanvasViewportImageInsertion(
                        pngData: insertion.pngData,
                        displaySize: insertion.displaySize,
                        referenceRect: insertion.referenceRect,
                        containerSize: insertion.containerSize,
                        margin: insertion.margin
                    ),
                    on: canvas
                )
            }

            guard let imageObject = createImageObject(
                pngData: insertion.pngData,
                frame: frame,
                isLocked: false
            ) else {
                return
            }

            parent.onInteractionBegan?()
            parent.imageObjects.append(imageObject)
            parent.latexObjects.append(CanvasLaTeXObject(
                imageObjectID: imageObject.id,
                latexSource: insertion.latexSource,
                librarySourceLaTeX: insertion.librarySourceLaTeX,
                hasRecordedLibraryDerivative: insertion.hasRecordedLibraryDerivative
            ))
            setSelectedImageObjectID(imageObject.id)
            updateHostImageObjects(using: canvas)
            publishImageFromModel()
        }

        private func updateLaTeXObject(_ update: CanvasLaTeXUpdate, using canvas: PKCanvasView) {
            guard let imageIndex = parent.imageObjects.firstIndex(where: { $0.id == update.imageObjectID }),
                  let latexIndex = parent.latexObjects.firstIndex(where: { $0.imageObjectID == update.imageObjectID }) else {
                return
            }
            let imageObject = parent.imageObjects[imageIndex]
            let oldFileName = imageObject.imageFileName
            let assetDirectoryURL = CanvasImageObject.assetDirectoryURL(forDrawingURL: parent.drawingURL)
            let newFileName = "\(UUID().uuidString).png"
            let assetURL = assetDirectoryURL.appendingPathComponent(newFileName)
            do {
                try FileManager.default.createDirectory(
                    at: assetDirectoryURL,
                    withIntermediateDirectories: true
                )
                try update.pngData.write(to: assetURL, options: .atomic)
            } catch {
                print("[Canvas] LaTeX image update save error: \(error)")
                return
            }

            parent.onInteractionBegan?()
            parent.latexObjects[latexIndex].latexSource = update.latexSource
            if let hasRecordedLibraryDerivative = update.hasRecordedLibraryDerivative {
                parent.latexObjects[latexIndex].hasRecordedLibraryDerivative = hasRecordedLibraryDerivative
            }
            parent.imageObjects[imageIndex].imageFileName = newFileName
            let updatedAspectRatio = max(update.displaySize.width, 1) / max(update.displaySize.height, 1)
            let center = imageObject.center
            let updatedHeight = max(imageObject.height, 1)
            let updatedWidth = max(updatedHeight * updatedAspectRatio, 1)
            parent.imageObjects[imageIndex].x = center.x - updatedWidth / 2
            parent.imageObjects[imageIndex].y = center.y - updatedHeight / 2
            parent.imageObjects[imageIndex].width = updatedWidth
            parent.imageObjects[imageIndex].height = updatedHeight
            if !parent.imageObjects.contains(where: { $0.id != update.imageObjectID && $0.imageFileName == oldFileName }) {
                try? FileManager.default.removeItem(at: assetDirectoryURL.appendingPathComponent(oldFileName))
            }
            setSelectedImageObjectID(update.imageObjectID)
            updateSharedSelectionState()
            updateHostImageObjects(using: canvas)
            publishImageFromModel()
        }

        private func createImageObject(
            pngData: Data,
            frame: CGRect,
            isLocked: Bool
        ) -> CanvasImageObject? {
            let fileName = "\(UUID().uuidString).png"
            let assetDirectoryURL = CanvasImageObject.assetDirectoryURL(forDrawingURL: parent.drawingURL)
            let assetURL = assetDirectoryURL.appendingPathComponent(fileName)
            do {
                try FileManager.default.createDirectory(
                    at: assetDirectoryURL,
                    withIntermediateDirectories: true
                )
                try pngData.write(to: assetURL, options: .atomic)
            } catch {
                print("[Canvas] image object save error: \(error)")
                return nil
            }

            return CanvasImageObject(
                imageFileName: fileName,
                x: frame.minX,
                y: frame.minY,
                width: frame.width,
                height: frame.height,
                isLocked: isLocked ? true : nil
            )
        }

        private func insertWidgetObject(_ insertion: CanvasWidgetInsertion, using canvas: PKCanvasView) {
            parent.onInteractionBegan?()
            var widgetObject = insertion.widgetObject
            widgetObject.frame = sourceFrame(forWidgetInsertion: insertion, on: canvas)
            parent.widgetObjects.append(widgetObject)
            updateHostWidgetObjects(using: canvas)
        }

        private func updateWidgetObject(_ update: CanvasWidgetUpdate, using canvas: PKCanvasView) {
            guard let index = parent.widgetObjects.firstIndex(where: { $0.id == update.id }) else { return }
            parent.onInteractionBegan?()
            parent.widgetObjects[index].name = update.name
            parent.widgetObjects[index].codeString = update.codeString
            if update.resetsRuntimeState {
                parent.widgetObjects[index].activityRuntimeState = nil
            }
            if let hasRecordedLibraryDerivative = update.hasRecordedLibraryDerivative {
                parent.widgetObjects[index].hasRecordedLibraryDerivative = hasRecordedLibraryDerivative
            }
            updateHostWidgetObjects(using: canvas)
        }

        private func sourceFrame(
            forViewportImageInsertion insertion: CanvasViewportImageInsertion,
            on canvas: PKCanvasView
        ) -> CGRect {
            let containerSize = insertion.containerSize ?? canvas.bounds.size
            let margin = max(insertion.margin, 0)
            let displaySize = CGSize(
                width: min(max(insertion.displaySize.width, 1), max(containerSize.width - margin * 2, 1)),
                height: min(max(insertion.displaySize.height, 1), max(containerSize.height - margin * 2, 1))
            )
            let overlayFrame = viewportImageOverlayFrame(
                displaySize: displaySize,
                referenceRect: insertion.referenceRect,
                containerSize: containerSize,
                margin: margin
            )
            let zoomScale = max(canvas.zoomScale, 0.001)
            let sourceOrigin = CGPoint(
                x: (canvas.contentOffset.x + overlayFrame.minX) / zoomScale - PencilKitCanvasGeometry.drawingOriginOffset.x,
                y: (canvas.contentOffset.y + overlayFrame.minY) / zoomScale - PencilKitCanvasGeometry.drawingOriginOffset.y
            )

            return CGRect(
                x: sourceOrigin.x,
                y: sourceOrigin.y,
                width: overlayFrame.width / zoomScale,
                height: overlayFrame.height / zoomScale
            )
        }

        private func sourceFrame(
            forDroppedImageInsertion insertion: CanvasDroppedImageInsertion,
            on canvas: PKCanvasView
        ) -> CGRect {
            let containerSize = canvas.bounds.size
            let margin: CGFloat = 24
            let displaySize = CGSize(
                width: min(max(insertion.displaySize.width, 1), max(containerSize.width - margin * 2, 1)),
                height: min(max(insertion.displaySize.height, 1), max(containerSize.height - margin * 2, 1))
            )
            let zoomScale = max(canvas.zoomScale, 0.001)
            let sourceCenter = CGPoint(
                x: (canvas.contentOffset.x + insertion.canvasPoint.x) / zoomScale - PencilKitCanvasGeometry.drawingOriginOffset.x,
                y: (canvas.contentOffset.y + insertion.canvasPoint.y) / zoomScale - PencilKitCanvasGeometry.drawingOriginOffset.y
            )
            let sourceSize = CGSize(
                width: displaySize.width / zoomScale,
                height: displaySize.height / zoomScale
            )
            return CGRect(
                x: sourceCenter.x - sourceSize.width / 2,
                y: sourceCenter.y - sourceSize.height / 2,
                width: sourceSize.width,
                height: sourceSize.height
            )
        }

        private func sourceFrame(
            forWidgetInsertion insertion: CanvasWidgetInsertion,
            on canvas: PKCanvasView
        ) -> CGRect {
            if insertion.isPinnedToCanvas {
                return centeredPinnedWidgetFrame(for: insertion, on: canvas)
            }

            let containerSize = insertion.containerSize ?? canvas.bounds.size
            let margin = max(insertion.margin, 0)
            let displaySize = CGSize(
                width: min(max(insertion.displaySize.width, 1), max(containerSize.width - margin * 2, 1)),
                height: min(max(insertion.displaySize.height, 1), max(containerSize.height - margin * 2, 1))
            )

            if let canvasPoint = insertion.canvasPoint {
                let zoomScale = max(canvas.zoomScale, 0.001)
                let sourceCenter = CGPoint(
                    x: (canvas.contentOffset.x + canvasPoint.x) / zoomScale - PencilKitCanvasGeometry.drawingOriginOffset.x,
                    y: (canvas.contentOffset.y + canvasPoint.y) / zoomScale - PencilKitCanvasGeometry.drawingOriginOffset.y
                )
                return CGRect(
                    x: sourceCenter.x - displaySize.width / 2,
                    y: sourceCenter.y - displaySize.height / 2,
                    width: displaySize.width,
                    height: displaySize.height
                )
            }

            let overlayFrame = viewportImageOverlayFrame(
                displaySize: displaySize,
                referenceRect: insertion.referenceRect,
                containerSize: containerSize,
                margin: margin
            )
            let zoomScale = max(canvas.zoomScale, 0.001)
            let sourceOrigin = CGPoint(
                x: (canvas.contentOffset.x + overlayFrame.minX) / zoomScale - PencilKitCanvasGeometry.drawingOriginOffset.x,
                y: (canvas.contentOffset.y + overlayFrame.minY) / zoomScale - PencilKitCanvasGeometry.drawingOriginOffset.y
            )

            return CGRect(
                x: sourceOrigin.x,
                y: sourceOrigin.y,
                width: overlayFrame.width,
                height: overlayFrame.height
            )
        }

        private func centeredPinnedWidgetFrame(
            for insertion: CanvasWidgetInsertion,
            on canvas: PKCanvasView
        ) -> CGRect {
            let boardSize = usableCanvasSize
            let output = outputRect(in: canvas.bounds.size)
            guard boardSize.width > 0, boardSize.height > 0, output.width > 0 else {
                return CGRect(origin: .zero, size: insertion.displaySize)
            }

            let paperTopScreenOffset: CGFloat = 10
            let widgetTopScreenInset: CGFloat = 5
            let targetZoom = min(max((output.width * 0.9) / boardSize.width, canvas.minimumZoomScale), canvas.maximumZoomScale)
            let targetOffset = CGPoint(
                x: (PencilKitCanvasGeometry.drawingOriginOffset.x + boardSize.width / 2) * targetZoom - output.midX,
                y: PencilKitCanvasGeometry.drawingOriginOffset.y * targetZoom - output.minY - paperTopScreenOffset
            )

            canvas.setZoomScale(targetZoom, animated: true)
            canvas.setContentOffset(targetOffset, animated: true)
            hostView?.updateBackgroundFrame(using: canvas)
            hostView?.updateCanvasEdgeFrame(using: canvas)
            hostView?.updateTextObjectFrame(using: canvas)
            hostView?.updateWidgetObjectFrame(using: canvas)
            publishViewportState(from: canvas)

            let sourceWidth = min((output.width * 0.7) / targetZoom, boardSize.width)
            let sourceHeight = boardSize.height / 2
            let sourceX = min(max((boardSize.width - sourceWidth) / 2, 0), max(boardSize.width - sourceWidth, 0))
            let sourceY = widgetTopScreenInset / targetZoom

            return CGRect(
                x: sourceX,
                y: sourceY,
                width: sourceWidth,
                height: sourceHeight
            )
        }

        private func viewportImageOverlayFrame(
            displaySize: CGSize,
            referenceRect: CGRect?,
            containerSize: CGSize,
            margin: CGFloat
        ) -> CGRect {
            guard let referenceRect else {
                return CGRect(
                    x: (containerSize.width - displaySize.width) / 2,
                    y: (containerSize.height - displaySize.height) / 2,
                    width: displaySize.width,
                    height: displaySize.height
                )
            }

            let leftSpace = referenceRect.minX
            let rightSpace = containerSize.width - referenceRect.maxX
            let x: CGFloat
            if rightSpace >= leftSpace {
                x = referenceRect.maxX + margin
            } else {
                x = referenceRect.minX - margin - displaySize.width
            }
            let y = referenceRect.midY - displaySize.height / 2
            let maxX = max(containerSize.width - margin - displaySize.width, margin)
            let maxY = max(containerSize.height - margin - displaySize.height, margin)

            return CGRect(
                x: min(max(x, margin), maxX),
                y: min(max(y, margin), maxY),
                width: displaySize.width,
                height: displaySize.height
            )
        }

        private func duplicateSelectedRegion(using canvas: PKCanvasView) -> Bool {
            let matchingTextObjects = parent.textObjects.filter { object in
                activeRegionSelectedTextObjectIDs.contains(object.id)
            }
            let matchingImageObjects = parent.imageObjects.filter { object in
                activeRegionSelectedImageObjectIDs.contains(object.id)
            }
            let matchingGeometryObjects = parent.geometryObjects.filter { object in
                activeRegionSelectedGeometryObjectIDs.contains(object.id)
            }
            let matchingStrokeIndexes = activeRegionSelectedStrokeIndexes.sorted()
            guard !matchingTextObjects.isEmpty || !matchingImageObjects.isEmpty
                || !matchingGeometryObjects.isEmpty || !matchingStrokeIndexes.isEmpty else { return false }

            parent.onInteractionBegan?()
            let offset = max(24 / max(canvas.zoomScale, 0.001), 12)
            if !matchingTextObjects.isEmpty {
                let duplicates = matchingTextObjects.map { object in
                    CanvasTextObject(
                        text: object.text,
                        x: object.x + offset,
                        y: object.y + offset,
                        width: object.width,
                        height: object.height,
                        fontSize: object.fontSize,
                        red: object.red,
                        green: object.green,
                        blue: object.blue,
                        alpha: object.alpha,
                        backgroundRed: object.backgroundRed,
                        backgroundGreen: object.backgroundGreen,
                        backgroundBlue: object.backgroundBlue,
                        backgroundAlpha: object.backgroundAlpha,
                        isBold: object.isBold,
                        isItalic: object.isItalic,
                        isUnderlined: object.isUnderlined,
                        fontName: object.fontName,
                        rotation: object.rotation,
                        isLocked: object.isLocked
                    )
                }
                parent.textObjects.append(contentsOf: duplicates)
            }
            if !matchingImageObjects.isEmpty {
                let duplicates = matchingImageObjects.map { object in
                    CanvasImageObject(
                        imageFileName: object.imageFileName,
                        x: object.x + offset,
                        y: object.y + offset,
                        width: object.width,
                        height: object.height,
                        rotation: object.rotation,
                        isLocked: object.isLocked
                    )
                }
                parent.imageObjects.append(contentsOf: duplicates)
            }
            if !matchingGeometryObjects.isEmpty {
                let duplicates = matchingGeometryObjects.map { object -> CanvasGeometryObject in
                    CanvasGeometryObject(
                        shape: object.shape,
                        x: object.x + offset,
                        y: object.y + offset,
                        width: object.width,
                        height: object.height,
                        strokeRed: object.strokeRed,
                        strokeGreen: object.strokeGreen,
                        strokeBlue: object.strokeBlue,
                        strokeAlpha: object.strokeAlpha,
                        strokeWidth: object.strokeWidth,
                        fillRed: object.fillRed,
                        fillGreen: object.fillGreen,
                        fillBlue: object.fillBlue,
                        fillOpacity: object.fillOpacity,
                        polygonSides: object.polygonSides,
                        arrow: object.arrow,
                        apexOffset: object.apexOffset,
                        rotation: object.rotation,
                        pivotX: object.pivotX.map { $0 + offset },
                        pivotY: object.pivotY.map { $0 + offset },
                        isLocked: object.isLocked
                    )
                }
                parent.geometryObjects.append(contentsOf: duplicates)
            }

            if !matchingStrokeIndexes.isEmpty {
                let strokes = parent.drawing.strokes
                let duplicateStrokes = matchingStrokeIndexes.map { index in
                    strokes[index].translatedBy(x: offset, y: offset)
                }
                parent.drawing = PKDrawing(strokes: strokes + duplicateStrokes)
                canvas.drawing = parent.drawing
            }

            setSelectedTextObjectID(nil)
            updateHostTextObjects(using: canvas)
            updateHostImageObjects(using: canvas)
            updateHostGeometryObjects(using: canvas)
            if activeRegionSelection != nil {
                updateActiveRegionTargets(using: canvas)
            } else {
                clearRegionSelection()
                updateSharedSelectionState()
            }
            publishImageFromModel()
            return true
        }

        private func deleteSelectedRegion(using canvas: PKCanvasView) -> Bool {
            let matchingTextIDs = activeRegionSelectedTextObjectIDs
            let matchingImageIDs = activeRegionSelectedImageObjectIDs
            let matchingGeometryIDs = activeRegionSelectedGeometryObjectIDs
            let matchingStrokeIndexes = activeRegionSelectedStrokeIndexes
            guard !matchingTextIDs.isEmpty || !matchingImageIDs.isEmpty
                || !matchingGeometryIDs.isEmpty || !matchingStrokeIndexes.isEmpty else { return false }

            parent.onInteractionBegan?()
            if !matchingTextIDs.isEmpty {
                parent.textObjects.removeAll { matchingTextIDs.contains($0.id) }
            }
            if !matchingImageIDs.isEmpty {
                parent.imageObjects.removeAll { matchingImageIDs.contains($0.id) }
                parent.latexObjects.removeAll { matchingImageIDs.contains($0.imageObjectID) }
            }
            if !matchingGeometryIDs.isEmpty {
                parent.geometryObjects.removeAll { matchingGeometryIDs.contains($0.id) }
            }
            if !matchingStrokeIndexes.isEmpty {
                let remainingStrokes = parent.drawing.strokes.enumerated().compactMap { index, stroke in
                    matchingStrokeIndexes.contains(index) ? nil : stroke
                }
                parent.drawing = PKDrawing(strokes: remainingStrokes)
                canvas.drawing = parent.drawing
            }

            setSelectedTextObjectID(nil)
            lastSelectedTextObjectID = nil
            clearObjectDragState()
            clearRegionSelection()
            updateSharedSelectionState()
            updateHostTextObjects(using: canvas)
            updateHostImageObjects(using: canvas)
            updateHostGeometryObjects(using: canvas)
            publishImageFromModel()
            return true
        }

        private func duplicateSelectedRegionAsImageObject(using canvas: PKCanvasView) -> Bool {
            guard let snapshot = makeRegionSnapshot() else { return false }
            let offset = max(24 / max(canvas.zoomScale, 0.001), 12)
            guard saveRegionImageObject(
                pngData: snapshot.pngData,
                sourceBounds: snapshot.sourceBounds,
                offset: CGPoint(x: offset, y: offset),
                selectAfterInsert: true,
                using: canvas
            ) else {
                return false
            }
            clearRegionSelection()
            publishImageFromModel()
            return true
        }

        private func renderRegionSnapshot(
            selection: RegionSelection,
            sourceBounds: CGRect
        ) -> UIImage {
            let destinationSize = CGSize(
                width: max(sourceBounds.width, 1),
                height: max(sourceBounds.height, 1)
            )
            let destinationRect = CGRect(origin: .zero, size: destinationSize)
            let canvasSourceRect = sourceBounds.offsetBy(
                dx: PencilKitCanvasGeometry.drawingOriginOffset.x,
                dy: PencilKitCanvasGeometry.drawingOriginOffset.y
            )
            let format = UIGraphicsImageRendererFormat()
            format.scale = 2
            format.opaque = false

            return UIGraphicsImageRenderer(size: destinationSize, format: format).image { rendererContext in
                let context = rendererContext.cgContext
                context.clear(destinationRect)
                context.saveGState()
                applyRegionClip(selection, sourceBounds: sourceBounds, in: context)
                // Keep blank-canvas extracts transparent, but include any PDF paper/content
                // that intersects the selected region so PDF snippets copy as visible images.
                drawBackground(
                    in: context,
                    sourceRect: canvasSourceRect,
                    destinationRect: destinationRect
                )
                drawContentObjectLayers(
                    in: context,
                    sourceRect: canvasSourceRect,
                    destinationRect: destinationRect
                )
                parent.drawing.image(from: canvasSourceRect, scale: format.scale).draw(in: destinationRect)
                context.restoreGState()
            }
        }

        private func applyRegionClip(
            _ selection: RegionSelection,
            sourceBounds: CGRect,
            in context: CGContext
        ) {
            switch selection {
            case .marquee:
                context.clip(to: CGRect(origin: .zero, size: sourceBounds.size))
            case .lasso(let points):
                guard points.count > 2 else {
                    context.clip(to: CGRect(origin: .zero, size: sourceBounds.size))
                    return
                }
                let path = UIBezierPath()
                path.move(to: CGPoint(
                    x: points[0].x - sourceBounds.minX,
                    y: points[0].y - sourceBounds.minY
                ))
                for point in points.dropFirst() {
                    path.addLine(to: CGPoint(
                        x: point.x - sourceBounds.minX,
                        y: point.y - sourceBounds.minY
                    ))
                }
                path.close()
                path.addClip()
            }
        }

        private func selectedStrokeIndexes(in selection: RegionSelection) -> [Int] {
            parent.drawing.strokes.enumerated().compactMap { index, stroke in
                selection.intersects(sourceBounds(for: stroke)) ? index : nil
            }
        }

        private func sourceBounds(for stroke: PKStroke) -> CGRect {
            stroke.renderBounds
                .applying(PencilKitCanvasGeometry.canvasToStorageTransform)
                .insetBy(dx: -8, dy: -8)
        }

        private func overlayRect(forSourceRect sourceRect: CGRect, on canvas: PKCanvasView) -> CGRect {
            let zoomScale = max(canvas.zoomScale, 0.001)
            let origin = PencilKitCanvasGeometry.drawingOriginOffset
            return CGRect(
                x: (sourceRect.minX + origin.x) * zoomScale - canvas.contentOffset.x,
                y: (sourceRect.minY + origin.y) * zoomScale - canvas.contentOffset.y,
                width: sourceRect.width * zoomScale,
                height: sourceRect.height * zoomScale
            )
        }

        private func sourcePoint(forCanvasPoint canvasPoint: CGPoint, on canvas: PKCanvasView) -> CGPoint {
            let zoomScale = max(canvas.zoomScale, 0.001)
            return CGPoint(
                x: canvasPoint.x / zoomScale - PencilKitCanvasGeometry.drawingOriginOffset.x,
                y: canvasPoint.y / zoomScale - PencilKitCanvasGeometry.drawingOriginOffset.y
            )
        }

        @objc private func handleTextPlacementTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let canvas,
                  hostView?.textPlacementOverlayView.acceptsTextPlacement == true,
                  let activeTextColor else {
                return
            }

            let canvasPoint = recognizer.location(in: canvas)
            if activeTextEditor != nil {
                handleActiveTextEditorTap(atCanvasPoint: canvasPoint, on: canvas)
                return
            }

            let sourcePoint = sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            parent.onInteractionBegan?()
            parent.onTextPlacementRequested?(sourcePoint)
        }

        @objc private func handleSelectionLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began,
                  let canvas,
                  activeSelectionTarget == .object,
                  isTextSelectionEnabled,
                  canPasteClipboardObject() else {
                return
            }

            let canvasPoint = recognizer.location(in: canvas)
            guard isEmptySelectionCanvasPoint(canvasPoint, on: canvas) else { return }

            clearRegionSelection()
            let sourcePoint = sourcePoint(forCanvasPoint: canvasPoint, on: canvas)
            presentSelectionPasteMenu(from: canvasPoint, on: canvas) { [weak self, weak canvas] in
                guard let self, let canvas else { return }
                self.pasteClipboardObjectFromPasteboard(using: canvas, at: sourcePoint)
            }
        }

        private func isEmptySelectionCanvasPoint(_ point: CGPoint, on canvas: PKCanvasView) -> Bool {
            textHandleHit(at: point, on: canvas) == nil
                && hitTextObjectID(at: point, on: canvas) == nil
                && geometryHandleHit(at: point, on: canvas) == nil
                && hitGeometryObjectID(at: point, on: canvas) == nil
                && imageHandleHit(at: point, on: canvas) == nil
                && hitAnyImageObjectID(at: point, on: canvas) == nil
        }

        private func presentSelectionPasteMenu(
            from canvasPoint: CGPoint,
            on canvas: PKCanvasView,
            pasteAction: @escaping () -> Void
        ) {
            guard let presenter = canvas.window?.rootViewController?.topPresentedViewController else {
                pasteAction()
                return
            }

            let menu = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
            menu.addAction(UIAlertAction(title: "Paste", style: .default) { _ in
                pasteAction()
            })
            menu.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            if let popover = menu.popoverPresentationController {
                popover.sourceView = canvas
                popover.sourceRect = CGRect(
                    x: canvasPoint.x,
                    y: canvasPoint.y,
                    width: 1,
                    height: 1
                )
                popover.permittedArrowDirections = []
            }
            presenter.present(menu, animated: true)
        }

        private func insertTextObject(_ insertion: CanvasTextInsertion, using canvas: PKCanvasView) {
            let text = insertion.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }

            parent.onInteractionBegan?()
            let size = insertion.displaySize ?? measuredTextObjectSize(for: insertion)
            let sourcePoint = insertion.canvasPoint.map {
                sourcePointForCanvasViewPoint($0, on: canvas)
            } ?? insertion.sourcePoint
            let origin = insertion.canvasPoint == nil ? sourcePoint : CGPoint(
                x: sourcePoint.x - size.width / 2,
                y: sourcePoint.y - size.height / 2
            )
            let textObject = CanvasTextObject(
                text: text,
                x: origin.x,
                y: origin.y,
                width: size.width,
                height: size.height,
                fontSize: insertion.fontSize,
                red: insertion.color.red,
                green: insertion.color.green,
                blue: insertion.color.blue,
                alpha: insertion.color.alpha,
                backgroundRed: insertion.backgroundColor?.red,
                backgroundGreen: insertion.backgroundColor?.green,
                backgroundBlue: insertion.backgroundColor?.blue,
                backgroundAlpha: insertion.backgroundColor?.alpha,
                isBold: insertion.isBold,
                isItalic: insertion.isItalic,
                isUnderlined: insertion.isUnderlined,
                fontName: insertion.fontName,
                librarySourceText: insertion.librarySourceText,
                hasRecordedLibraryDerivative: insertion.hasRecordedLibraryDerivative
            )

            var textObjects = parent.textObjects
            textObjects.append(textObject)
            parent.textObjects = textObjects
            setSelectedTextObjectID(textObject.id)
            updateHostTextObjects(using: canvas)
            publishImageFromModel()
        }

        private func sourcePointForCanvasViewPoint(_ point: CGPoint, on canvas: PKCanvasView) -> CGPoint {
            let zoomScale = max(canvas.zoomScale, 0.001)
            return CGPoint(
                x: (canvas.contentOffset.x + point.x) / zoomScale - PencilKitCanvasGeometry.drawingOriginOffset.x,
                y: (canvas.contentOffset.y + point.y) / zoomScale - PencilKitCanvasGeometry.drawingOriginOffset.y
            )
        }

        private func updateTextObject(_ update: CanvasTextUpdate, using canvas: PKCanvasView) {
            let text = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty,
                  let index = parent.textObjects.firstIndex(where: { $0.id == update.id }),
                  parent.textObjects[index].isLocked != true else {
                return
            }

            parent.onInteractionBegan?()
            commitTextObjectUpdate(at: index, using: canvas) { object in
                object.text = text
                object.fontSize = update.fontSize
                if let color = update.color {
                    object.red = color.red
                    object.green = color.green
                    object.blue = color.blue
                    object.alpha = color.alpha
                }
                if update.updatesBackgroundColor {
                    if let backgroundColor = update.backgroundColor {
                        object.setBackgroundColor(
                            red: backgroundColor.red,
                            green: backgroundColor.green,
                            blue: backgroundColor.blue,
                            alpha: backgroundColor.alpha
                        )
                    } else {
                        object.clearBackgroundColor()
                    }
                }
                object.isBold = update.isBold
                object.isItalic = update.isItalic
                object.isUnderlined = update.isUnderlined
                object.fontName = update.fontName

                if update.expandsToFitContent {
                    let fittedSize = measuredTextObjectSize(for: object)
                    object.width = max(object.width, fittedSize.width)
                    object.height = max(object.height, fittedSize.height)
                }
                if let hasRecordedLibraryDerivative = update.hasRecordedLibraryDerivative {
                    object.hasRecordedLibraryDerivative = hasRecordedLibraryDerivative
                }
            }
            setSelectedTextObjectID(update.id)
            updateHostTextObjects(using: canvas)
            publishImageFromModel()
        }

        private func measuredTextObjectSize(for insertion: CanvasTextInsertion) -> CGSize {
            let fontSize = max(insertion.fontSize, 8)
            let sizingObject = CanvasTextObject(
                text: insertion.text,
                x: 0,
                y: 0,
                width: 1,
                height: 1,
                fontSize: fontSize,
                red: insertion.color.red,
                green: insertion.color.green,
                blue: insertion.color.blue,
                alpha: insertion.color.alpha,
                isBold: insertion.isBold,
                isItalic: insertion.isItalic,
                isUnderlined: insertion.isUnderlined,
                fontName: insertion.fontName
            )
            let attributes = sizingObject.textAttributes(size: fontSize)
            let maximumWidth: CGFloat = max(900, fontSize * 12)
            if let mathSize = CanvasMathTextRenderer.fittingSize(for: sizingObject, maxWidth: maximumWidth) {
                return mathSize
            }
            let boundingSize = CGSize(width: maximumWidth, height: .greatestFiniteMagnitude)
            let bounds = (insertion.text as NSString).boundingRect(
                with: boundingSize,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attributes,
                context: nil
            ).integral
            return CGSize(
                width: min(max(bounds.width + 28, max(fontSize * 5, 160)), maximumWidth),
                height: max(bounds.height + 20, max(fontSize * 1.6, 44))
            )
        }

        private func measuredTextObjectSize(for object: CanvasTextObject) -> CGSize {
            let fontSize = max(object.fontSize, 8)
            let attributes = object.textAttributes(size: fontSize)
            let maximumWidth: CGFloat = max(900, fontSize * 12)
            if let mathSize = CanvasMathTextRenderer.fittingSize(for: object, maxWidth: maximumWidth) {
                return mathSize
            }
            let boundingSize = CGSize(width: maximumWidth, height: .greatestFiniteMagnitude)
            let bounds = (object.text as NSString).boundingRect(
                with: boundingSize,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attributes,
                context: nil
            ).integral
            return CGSize(
                width: min(max(bounds.width + 28, max(fontSize * 5, 160)), maximumWidth),
                height: max(bounds.height + 20, max(fontSize * 1.6, 44))
            )
        }

        private func applyActiveTextStyleToSelectedObject(using canvas: PKCanvasView) {
            guard let index = activeTextObjectIndex else {
                return
            }

            let updatedObject = commitTextObjectUpdate(at: index, using: canvas) { object in
                object.fontSize = activeTextFontSize
                if let activeTextColor {
                    object.red = activeTextColor.red
                    object.green = activeTextColor.green
                    object.blue = activeTextColor.blue
                    object.alpha = activeTextColor.alpha
                }
                object.isBold = activeTextIsBold
                object.isItalic = activeTextIsItalic
                object.isUnderlined = activeTextIsUnderlined
                object.fontName = activeTextFontName
                let fittedSize = measuredTextObjectSize(for: object)
                object.width = max(object.width, fittedSize.width)
                object.height = max(object.height, fittedSize.height)
            }
            if let updatedObject {
                updateActiveTextEditorContent(from: updatedObject, on: canvas)
                updateActiveTextEditorFrame(on: canvas)
            }
            updateHostTextObjects(using: canvas)
            publishImageFromModel()
        }

        var activeEditingTextObjectID: UUID? {
            activeTextEditor == nil ? nil : activeTextObjectID
        }

        var selectedTextObjectForDisplayID: UUID? {
            guard activeTextEditor == nil,
                  case .text(let id) = parent.selectionState.selectedObject else {
                return nil
            }
            return id
        }

        var selectedImageObjectForDisplayID: UUID? {
            guard activeTextEditor == nil,
                  case .image(let id) = parent.selectionState.selectedObject else {
                return nil
            }
            return id
        }

        var selectedGeometryObjectForDisplayID: UUID? {
            guard activeTextEditor == nil,
                  case .geometry(let id) = parent.selectionState.selectedObject else {
                return nil
            }
            return id
        }

        private var activeTextObjectIndex: Int? {
            if activeTextEditor != nil {
                if let activeTextObjectID,
                   let index = parent.textObjects.firstIndex(where: { $0.id == activeTextObjectID }) {
                    return index
                }
                guard let index = parent.textObjects.indices.last else { return nil }
                activeTextObjectID = parent.textObjects[index].id
                return index
            }
            if let selectedID = selectedTextObjectIDFromSharedState ?? selectedTextObjectID,
               let index = parent.textObjects.firstIndex(where: { $0.id == selectedID }) {
                return index
            }
            return nil
        }

        private func beginEditingTextObject(_ id: UUID, on canvas: PKCanvasView, selectAll: Bool) {
            guard let hostView,
                  let object = parent.textObjects.first(where: { $0.id == id }) else {
                return
            }

            let textView = activeTextEditor ?? UITextView()
            activeTextObjectID = id
            if activeTextEditor == nil {
                textView.delegate = self
                textView.backgroundColor = UIColor.white.withAlphaComponent(0.20)
                textView.layer.borderColor = UIColor.systemBlue.cgColor
                textView.layer.borderWidth = 2
                textView.layer.cornerRadius = 5
                textView.textContainerInset = UIEdgeInsets(top: 2, left: 3, bottom: 2, right: 3)
                textView.textContainer.lineFragmentPadding = 0
                textView.isScrollEnabled = false
                textView.keyboardDismissMode = .interactive
                textView.autocorrectionType = .yes
                textView.spellCheckingType = .yes
                textView.smartDashesType = .no
                textView.smartQuotesType = .no
                hostView.addSubview(textView)
                activeTextEditor = textView
            }

            updateActiveTextEditorContent(from: object, on: canvas)
            updateActiveTextEditorFrame(on: canvas)
            textView.becomeFirstResponder()
            parent.onTextEditingBegan?()
            if selectAll {
                textView.selectedRange = NSRange(location: 0, length: (textView.text as NSString).length)
            }
        }

        private func updateActiveTextEditorContent(from object: CanvasTextObject, on canvas: PKCanvasView) {
            guard let textView = activeTextEditor else { return }

            let selectedRange = textView.selectedRange
            let zoomScale = max(canvas.zoomScale, 0.001)
            let attributes = object.textAttributes(size: object.fontSize * zoomScale)
            let displayText = object.text.isEmpty ? "Text" : object.text
            isApplyingTextEditorUpdate = true
            textView.attributedText = NSAttributedString(string: displayText, attributes: attributes)
            textView.typingAttributes = attributes
            textView.font = attributes[.font] as? UIFont
            textView.textColor = attributes[.foregroundColor] as? UIColor
            let fullRange = NSRange(location: 0, length: (textView.text as NSString).length)
            if fullRange.length > 0 {
                textView.layoutManager.invalidateDisplay(forCharacterRange: fullRange)
                textView.layoutManager.ensureLayout(for: textView.textContainer)
            }
            textView.setNeedsDisplay()
            isApplyingTextEditorUpdate = false
            let textLength = (textView.text as NSString).length
            if selectedRange.location <= textLength {
                textView.selectedRange = NSRange(
                    location: selectedRange.location,
                    length: min(selectedRange.length, textLength - selectedRange.location)
                )
            }
        }

        func updateActiveTextEditorFrame(on canvas: PKCanvasView) {
            guard let activeTextObjectID,
                  let textView = activeTextEditor,
                  let object = parent.textObjects.first(where: { $0.id == activeTextObjectID }) else {
                return
            }

            textView.frame = viewportFrame(for: object, on: canvas).insetBy(dx: -4, dy: -4)
        }

        private func viewportFrame(for object: CanvasTextObject, on canvas: PKCanvasView) -> CGRect {
            let zoomScale = max(canvas.zoomScale, 0.001)
            return CGRect(
                x: (PencilKitCanvasGeometry.drawingOriginOffset.x + object.x) * zoomScale - canvas.contentOffset.x,
                y: (PencilKitCanvasGeometry.drawingOriginOffset.y + object.y) * zoomScale - canvas.contentOffset.y,
                width: object.width * zoomScale,
                height: object.height * zoomScale
            )
        }

        private func finishTextEditing() {
            activeTextEditor?.resignFirstResponder()
            activeTextEditor?.removeFromSuperview()
            activeTextEditor = nil
            activeTextObjectID = nil
            if let canvas {
                updateHostTextObjects(using: canvas)
            }
        }

        private func handleActiveTextEditorTap(atCanvasPoint canvasPoint: CGPoint, on canvas: PKCanvasView) {
            guard let hostView else {
                finishTextEditing()
                publishImageFromModel()
                return
            }

            handleActiveTextEditorTap(atHostPoint: hostView.convert(canvasPoint, from: canvas))
        }

        private func handleActiveTextEditorTap(atHostPoint hostPoint: CGPoint) {
            guard let textView = activeTextEditor else {
                finishTextEditing()
                publishImageFromModel()
                return
            }

            guard !textView.frame.insetBy(dx: -12, dy: -12).contains(hostPoint) else {
                return
            }

            finishTextEditing()
            publishImageFromModel()
            parent.onTextEditingEnded?()
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isApplyingTextEditorUpdate else { return }
            guard let activeTextObjectID,
                  let canvas,
                  let index = parent.textObjects.firstIndex(where: { $0.id == activeTextObjectID }) else {
                return
            }

            commitTextObjectUpdate(at: index, using: canvas) { object in
                object.text = textView.text
            }
            updateHostTextObjects(using: canvas)
            publishImageFromModel()
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if let activeTextObjectID,
               let canvas,
               let index = parent.textObjects.firstIndex(where: { $0.id == activeTextObjectID }) {
                recordLibraryTextDerivativeIfNeeded(at: index, using: canvas)
            }

            guard let activeTextObjectID,
                  let index = parent.textObjects.firstIndex(where: { $0.id == activeTextObjectID }),
                  parent.textObjects[index].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return
            }
            if let canvas {
                commitTextObjectUpdate(at: index, using: canvas) { object in
                    object.text = "Text"
                }
                updateHostTextObjects(using: canvas)
                publishImageFromModel()
            }
        }

        private func recordLibraryTextDerivativeIfNeeded(at index: Int, using canvas: PKCanvasView) {
            guard parent.textObjects.indices.contains(index),
                  parent.textObjects[index].shouldRecordLibraryTextDerivative,
                  parent.onLibraryTextDerivativeCreated?(parent.textObjects[index]) == true else {
                return
            }

            commitTextObjectUpdate(at: index, using: canvas) { object in
                object.hasRecordedLibraryDerivative = true
            }
            updateHostTextObjects(using: canvas)
            publishImageFromModel()
        }

        @discardableResult
        private func commitTextObjectUpdate(
            at index: Int,
            using canvas: PKCanvasView,
            _ update: (inout CanvasTextObject) -> Void
        ) -> CanvasTextObject? {
            var textObjects = parent.textObjects
            guard textObjects.indices.contains(index) else { return nil }
            update(&textObjects[index])
            let updatedObject = textObjects[index]
            parent.textObjects = textObjects
            if selectedTextObjectID == updatedObject.id {
                updateSharedSelectionState()
            }
            return updatedObject
        }

        private func reloadObjectState(using canvas: PKCanvasView) {
            parent.textObjects = CanvasTextObject.load(from: CanvasTextObject.sidecarURL(forDrawingURL: parent.drawingURL))
            parent.imageObjects = CanvasImageObject.load(from: CanvasImageObject.sidecarURL(forDrawingURL: parent.drawingURL))
            parent.latexObjects = CanvasLaTeXObject.load(from: CanvasLaTeXObject.sidecarURL(forDrawingURL: parent.drawingURL))
            parent.geometryObjects = CanvasGeometryObject.load(from: CanvasGeometryObject.sidecarURL(forDrawingURL: parent.drawingURL))
            parent.coverObjects = CanvasCoverObject.load(from: CanvasCoverObject.sidecarURL(forDrawingURL: parent.drawingURL))
            parent.widgetObjects = WidgetObject.load(from: WidgetObject.sidecarURL(forDrawingURL: parent.drawingURL))
            parent.objectLayerState = CanvasObjectLayerState.load(from: CanvasObjectLayerState.sidecarURL(forDrawingURL: parent.drawingURL))
            parent.animationState = CanvasAnimationState.load(from: CanvasAnimationState.sidecarURL(forDrawingURL: parent.drawingURL))
            parent.animationState.removeMissingTargets(validTargets: PencilKitCanvasContainer.validAnimationTargets(
                textObjects: parent.textObjects,
                imageObjects: parent.imageObjects,
                geometryObjects: parent.geometryObjects,
                widgetObjects: parent.widgetObjects
            ))
            parent.selectionState = CanvasSelectionState()
            activeTextObjectID = nil
            activeTextEditor?.removeFromSuperview()
            activeTextEditor = nil
            updateSharedSelectionState()
            hostView?.updateObjectLayerState(parent.objectLayerState)
            updateHostTextObjects(using: canvas)
            updateHostImageObjects(using: canvas)
            updateHostGeometryObjects(using: canvas)
            updateHostCoverObjects(using: canvas)
            updateHostWidgetObjects(using: canvas)
            publishImageFromModel()
        }

        private func updateHostTextObjects(using canvas: PKCanvasView) {
            hostView?.updateTextObjects(
                parent.textObjects,
                using: canvas,
                hiddenTextObjectID: activeEditingTextObjectID,
                selectedTextObjectID: selectedTextObjectForDisplayID,
                animationState: parent.animationState,
                animationPlaybackState: parent.animationPlaybackState
            )
        }

        private func updateHostImageObjects(using canvas: PKCanvasView) {
            hostView?.updateImageObjects(
                parent.imageObjects,
                assetDirectoryURL: CanvasImageObject.assetDirectoryURL(forDrawingURL: parent.drawingURL),
                using: canvas,
                selectedImageObjectID: selectedImageObjectForDisplayID,
                animationState: parent.animationState,
                animationPlaybackState: parent.animationPlaybackState
            )
        }

        private func updateHostGeometryObjects(using canvas: PKCanvasView) {
            hostView?.updateGeometryObjects(
                parent.geometryObjects,
                using: canvas,
                selectedGeometryObjectID: selectedGeometryObjectForDisplayID,
                resizingGeometryObjectID: resizingGeometryObjectID,
                animationState: parent.animationState,
                animationPlaybackState: parent.animationPlaybackState
            )
        }

        private func updateAnimatedObjectLayers(using canvas: PKCanvasView) {
            updateHostTextObjects(using: canvas)
            updateHostImageObjects(using: canvas)
            updateHostGeometryObjects(using: canvas)
        }

        private func updateHostWidgetObjects(using canvas: PKCanvasView) {
            hostView?.updateWidgetObjects(
                parent.$widgetObjects,
                scoreSheet: WidgetActivityScoreSheet(widgets: parent.widgetObjects),
                using: canvas,
                canvasIdentity: parent.drawingURL.path,
                widgetAssetBaseURL: parent.widgetAssetBaseURL,
                onEditWidget: parent.onWidgetEditRequested,
                allowsWidgetAuthoring: parent.allowsWidgetAuthoring,
                showsTeacherDemoWebApplets: parent.showsTeacherDemoWebApplets,
                onWidgetInteractionChanged: { [weak self, weak canvas] isInteracting in
                    if isInteracting {
                        self?.parent.onObjectDragUndoBatchChanged?(true)
                        self?.hostView?.widgetIsInteracting = true
                        canvas?.isScrollEnabled = false
                    } else {
                        self?.hostView?.widgetIsInteracting = false
                        Task { @MainActor [weak self, weak canvas] in
                            guard self?.hostView?.widgetIsInteracting == false else { return }
                            canvas?.isScrollEnabled = true
                        }
                        self?.parent.onObjectDragUndoBatchChanged?(false)
                    }
                },
                onWidgetMathInputRequested: parent.onWidgetMathInputRequested,
                onWidgetImageInsertionRequested: parent.onWidgetImageInsertionRequested
            )
            publishWidgetObjects(using: canvas)
        }

        func publishWidgetObjects(using canvas: PKCanvasView) {
            guard let onWidgetObjectsChange = parent.onWidgetObjectsChange else { return }
            let viewport = WidgetCanvasViewport(
                zoomScale: canvas.zoomScale,
                contentOffset: canvas.contentOffset,
                canvasOrigin: PencilKitCanvasGeometry.drawingOriginOffset
            )
            let currentCount = parent.widgetObjects.count
            guard viewport != lastPublishedWidgetViewport || currentCount != lastPublishedWidgetCount else { return }
            lastPublishedWidgetViewport = viewport
            lastPublishedWidgetCount = currentCount
            onWidgetObjectsChange(
                parent.widgetObjects,
                viewport,
                hostView?.bounds.size ?? canvas.bounds.size,
                parent.drawingURL.path
            )
        }

        private func canvasSamples(
            from samples: [CanvasLiveStrokePoint],
            overlayView: UIView,
            canvas: PKCanvasView
        ) -> [CanvasLiveStrokePoint] {
            samples.map { sample in
                CanvasLiveStrokePoint(
                    location: overlayView.convert(sample.location, to: canvas),
                    pressure: sample.pressure,
                    timestamp: sample.timestamp
                )
            }
        }

        private func overlaySamples(
            from samples: [CanvasLiveStrokePoint],
            canvas: PKCanvasView
        ) -> [CanvasLiveStrokePoint] {
            guard let overlayView = hostView?.laserOverlayView else { return samples }
            return samples.map { sample in
                CanvasLiveStrokePoint(
                    location: canvas.convert(sample.location, to: overlayView),
                    pressure: sample.pressure,
                    timestamp: sample.timestamp
                )
            }
        }

        private func publishLiveStroke(
            samples: [CanvasLiveStrokePoint],
            phase: PencilLiveStrokeGestureRecognizer.Phase
        ) {
            guard let canvas, let onLiveStrokeUpdate = parent.onLiveStrokeUpdate else { return }

            let isLaser = activeLiveStrokeTool == .laser
            if phase == .ended || phase == .cancelled || samples.isEmpty {
                lastLiveStrokePublishTime = 0
                if isLaser, phase == .ended, !samples.isEmpty {
                    publishLaserStroke(samples: samples, on: canvas, onLiveStrokeUpdate: onLiveStrokeUpdate)
                    scheduleLaserClear(after: activeLaserDuration)
                } else {
                    clearLiveStroke()
                }
                return
            }

            guard isLaser || canvas.tool is PKInkingTool else {
                onLiveStrokeUpdate(nil)
                return
            }

            let viewportSize = canvas.bounds.size
            guard viewportSize.width > 0, viewportSize.height > 0 else { return }
            guard shouldPublishLiveStroke(for: phase) else { return }

            let zoomScale = max(canvas.zoomScale, 0.001)
            let outputRect = outputRect(in: viewportSize)
            let visibleContentRect = CGRect(
                x: canvas.contentOffset.x + outputRect.minX,
                y: canvas.contentOffset.y + outputRect.minY,
                width: outputRect.width,
                height: outputRect.height
            )
            let visibleSourceRect = sourceRect(for: outputRect, on: canvas)
            let mappedSamples = previewSamples(from: samples).compactMap { sample -> CanvasLiveStrokePoint? in
                guard visibleContentRect.contains(sample.location) else { return nil }
                return CanvasLiveStrokePoint(
                    location: CGPoint(
                        x: sample.location.x / zoomScale,
                        y: sample.location.y / zoomScale
                    ),
                    pressure: sample.pressure,
                    timestamp: sample.timestamp
                )
            }
            guard !mappedSamples.isEmpty else { return }

            if isLaser {
                let localStroke = CanvasLiveStroke(
                    samples: laserSamples(from: overlaySamples(from: previewSamples(from: samples), canvas: canvas)),
                    lineWidth: liveLineWidth(on: canvas),
                    color: currentStrokeColor(on: canvas),
                    kind: laserStrokeKind,
                    displayDuration: activeLaserDuration
                )
                laserClearTask?.cancel()
                hostView?.laserOverlayView.update(stroke: localStroke)
            }

            parent.onViewportSourceRectChange?(visibleSourceRect)
            onLiveStrokeUpdate(
                CanvasLiveStroke(
                    samples: isLaser ? laserSamples(from: mappedSamples) : mappedSamples,
                    lineWidth: liveLineWidth(on: canvas),
                    color: currentStrokeColor(on: canvas),
                    kind: isLaser ? laserStrokeKind : .ink,
                    displayDuration: isLaser ? activeLaserDuration : 0
                )
            )
        }

        private func publishLaserStroke(
            samples: [CanvasLiveStrokePoint],
            on canvas: PKCanvasView,
            onLiveStrokeUpdate: @MainActor (CanvasLiveStroke?) -> Void
        ) {
            let viewportSize = canvas.bounds.size
            guard viewportSize.width > 0, viewportSize.height > 0 else { return }

            let zoomScale = max(canvas.zoomScale, 0.001)
            let outputRect = outputRect(in: viewportSize)
            let visibleContentRect = CGRect(
                x: canvas.contentOffset.x + outputRect.minX,
                y: canvas.contentOffset.y + outputRect.minY,
                width: outputRect.width,
                height: outputRect.height
            )
            let visibleSourceRect = sourceRect(for: outputRect, on: canvas)
            let preview = previewSamples(from: samples)
            let mappedSamples = preview.compactMap { sample -> CanvasLiveStrokePoint? in
                guard visibleContentRect.contains(sample.location) else { return nil }
                return CanvasLiveStrokePoint(
                    location: CGPoint(
                        x: sample.location.x / zoomScale,
                        y: sample.location.y / zoomScale
                    ),
                    pressure: sample.pressure,
                    timestamp: sample.timestamp
                )
            }
            guard !mappedSamples.isEmpty else { return }

            let lineWidth = liveLineWidth(on: canvas)
            let color = currentStrokeColor(on: canvas)
            let kind = laserStrokeKind
            let duration = activeLaserDuration
            let localStroke = CanvasLiveStroke(
                samples: laserSamples(from: overlaySamples(from: preview, canvas: canvas)),
                lineWidth: lineWidth,
                color: color,
                kind: kind,
                displayDuration: duration
            )
            let displayStroke = CanvasLiveStroke(
                samples: laserSamples(from: mappedSamples),
                lineWidth: lineWidth,
                color: color,
                kind: kind,
                displayDuration: duration
            )

            parent.onViewportSourceRectChange?(visibleSourceRect)
            hostView?.laserOverlayView.update(stroke: localStroke)
            onLiveStrokeUpdate(displayStroke)
        }

        private var laserStrokeKind: CanvasLiveStroke.Kind {
            activeLaserDuration > 0 ? .laserTrail : .laserDot
        }

        private func laserSamples(from samples: [CanvasLiveStrokePoint]) -> [CanvasLiveStrokePoint] {
            activeLaserDuration > 0 ? samples : samples.last.map { [$0] } ?? []
        }

        private func scheduleLaserClear(after duration: TimeInterval) {
            laserClearTask?.cancel()
            let lifetime = duration <= 0 ? Self.laserPointerLifetime : duration

            laserClearTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(lifetime * 1000)))
                guard !Task.isCancelled else { return }
                self?.clearLiveStroke()
            }
        }

        private func shouldPublishLiveStroke(for phase: PencilLiveStrokeGestureRecognizer.Phase) -> Bool {
            let now = CACurrentMediaTime()
            guard phase != .began else {
                lastLiveStrokePublishTime = now
                return true
            }
            guard now - lastLiveStrokePublishTime >= Self.minimumLiveStrokePublishInterval else {
                return false
            }
            lastLiveStrokePublishTime = now
            return true
        }

        private func previewSamples(from samples: [CanvasLiveStrokePoint]) -> [CanvasLiveStrokePoint] {
            guard samples.count > Self.maximumLiveStrokePreviewPoints else { return samples }
            let pointStride = max(samples.count / Self.maximumLiveStrokePreviewPoints, 1)
            var preview = stride(from: 0, to: samples.count, by: pointStride).map { samples[$0] }
            if preview.last != samples.last, let lastSample = samples.last {
                preview.append(lastSample)
            }
            return preview
        }

        private func liveLineWidth(on canvas: PKCanvasView) -> CGFloat {
            if let activeLiveStrokeWidth {
                switch activeLiveStrokeTool {
                case .pen:
                    return activeLiveStrokeWidth * liveStrokeWidthPreviewScale(forWidth: activeLiveStrokeWidth, inkType: .pen)
                case .fountainPen:
                    return activeLiveStrokeWidth * liveStrokeWidthPreviewScale(forWidth: activeLiveStrokeWidth, inkType: .fountainPen)
                case .marker:
                    return activeLiveStrokeWidth
                case .laser:
                    return activeLiveStrokeWidth
                case nil:
                    break
                }
            }

            if let inkingTool = canvas.tool as? PKInkingTool {
                // PencilKit's committed Apple Pencil strokes render narrower
                // than the raw PKInkingTool width, but the mismatch is not
                // linear: thin strokes need more live width, thick strokes need
                // less. This only calibrates the temporary TV overlay.
                return inkingTool.width * liveStrokeWidthPreviewScale(for: inkingTool)
            }
            return 4
        }

        private func liveStrokeWidthPreviewScale(for tool: PKInkingTool) -> CGFloat {
            liveStrokeWidthPreviewScale(forWidth: tool.width, inkType: tool.ink.inkType)
        }

        private func liveStrokeWidthPreviewScale(forWidth width: CGFloat, inkType: PKInkingTool.InkType) -> CGFloat {
            let range = inkType.validWidthRange
            let span = max(range.upperBound - range.lowerBound, 0.001)
            let normalizedWidth = min(max((width - range.lowerBound) / span, 0), 1)
            let curvedProgress = sqrt(normalizedWidth)
            return Self.maximumLiveStrokeWidthPreviewScale
                - ((Self.maximumLiveStrokeWidthPreviewScale - Self.minimumLiveStrokeWidthPreviewScale) * curvedProgress)
        }

        private func currentStrokeColor(on canvas: PKCanvasView) -> CanvasStrokeColor {
            if let activeLiveStrokeColor {
                return activeLiveStrokeColor
            }

            let uiColor: UIColor
            if let inkingTool = canvas.tool as? PKInkingTool {
                uiColor = inkingTool.color
            } else {
                uiColor = .black
            }

            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var alpha: CGFloat = 1
            uiColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            return CanvasStrokeColor(red: red, green: green, blue: blue, alpha: alpha)
        }

        fileprivate func clearLiveStroke() {
            laserClearTask?.cancel()
            laserClearTask = nil
            clearLaserOverlay()
            parent.onLiveStrokeUpdate?(nil)
        }

        private func clearLaserOverlay() {
            hostView?.laserOverlayView.update(stroke: nil)
        }

        fileprivate func clearLiveStrokeAfterViewUpdate() {
            Task { @MainActor [weak self] in
                await Task.yield()
                self?.clearLiveStroke()
            }
        }

        fileprivate func presentationModeDidChange(to mode: CanvasPresentationMode) -> Bool {
            guard publishedPresentationMode != mode else { return false }
            publishedPresentationMode = mode
            return true
        }

        fileprivate func animationPlaybackDidChange(to playbackState: CanvasAnimationPlaybackState) -> Bool {
            guard publishedAnimationPlaybackState != playbackState else { return false }
            publishedAnimationPlaybackState = playbackState
            startAnimationFramePublishIfNeeded()
            return true
        }

        fileprivate func cancelAnimationFramePublish() {
            animationFramePublishTask?.cancel()
            animationFramePublishTask = nil
        }

        private func startAnimationFramePublishIfNeeded() {
            cancelAnimationFramePublish()
            guard parent.animationState.needsRenderTicks(playback: parent.animationPlaybackState) else { return }
            animationFramePublishTask = Task { @MainActor [weak self] in
                guard let self else { return }
                while !Task.isCancelled,
                      self.parent.animationState.needsRenderTicks(playback: self.parent.animationPlaybackState) {
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled, let canvas = self.canvas else { continue }
                    self.updateAnimatedObjectLayers(using: canvas)
                    self.publishImageFromModel()
                }
                self.animationFramePublishTask = nil
            }
        }

        fileprivate func textObjectsDidChange(to textObjects: [CanvasTextObject]) -> Bool {
            guard publishedTextObjects != textObjects else { return false }
            publishedTextObjects = textObjects
            return true
        }

        // MARK: - UIGestureRecognizerDelegate

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === textEditorDismissRecognizer {
                return activeTextEditor != nil
            }
            if gestureRecognizer === textPlacementRecognizer {
                return hostView?.textPlacementOverlayView.acceptsTextPlacement == true
                    && activeTextEditor == nil
            }
            if gestureRecognizer === geometryCreationRecognizer {
                return activeGeometryConfig != nil
            }
            if gestureRecognizer === coverCreationRecognizer {
                return activeCoverConfig != nil
            }
            if gestureRecognizer === regionSelectionRecognizer {
                if let hostView,
                   hostView.containsWidget(atHostPoint: gestureRecognizer.location(in: hostView)) {
                    return false
                }
                if activeSelectionTarget == .object,
                   let canvas,
                   let hostView {
                    let location = hostView.convert(gestureRecognizer.location(in: hostView), to: canvas)
                    if groupTransformHit(at: location, on: canvas) != nil
                        || textHandleHit(at: location, on: canvas) != nil
                        || hitTextObjectID(at: location, on: canvas) != nil
                        || geometryHandleHit(at: location, on: canvas) != nil
                        || hitGeometryObjectID(at: location, on: canvas) != nil
                        || imageHandleHit(at: location, on: canvas) != nil
                        || hitImageObjectID(at: location, on: canvas) != nil {
                        return false
                    }
                }
                return isRegionSelectionEnabled
            }
            if gestureRecognizer === textSelectionTapRecognizer
                || gestureRecognizer === textSelectionDoubleTapRecognizer {
                return isTextSelectionEnabled
            }
            if gestureRecognizer === selectionLongPressRecognizer {
                guard isTextSelectionEnabled,
                      activeSelectionTarget == .object,
                      canPasteClipboardObject(),
                      let canvas else {
                    return false
                }
                return isEmptySelectionCanvasPoint(gestureRecognizer.location(in: canvas), on: canvas)
            }
            if gestureRecognizer === textSelectionPanRecognizer {
                guard isTextSelectionEnabled,
                      let canvas,
                      let hostView else {
                    pendingGeometryHandleHit = nil
                    return false
                }
                if hostView.containsWidget(atHostPoint: gestureRecognizer.location(in: hostView)) {
                    pendingGeometryHandleHit = nil
                    return false
                }
                let startLocation = gestureRecognizer.location(in: canvas)
                let geometryHandle = geometryHandleHit(at: startLocation, on: canvas)
                pendingGeometryHandleHit = geometryHandle
                return groupTransformHit(at: startLocation, on: canvas) != nil
                    || textHandleHit(at: startLocation, on: canvas) != nil
                    || geometryHandle != nil
                    || imageHandleHit(at: startLocation, on: canvas) != nil
                    || hitSelectedTextObjectID(at: startLocation, on: canvas) != nil
                    || hitSelectedGeometryObjectID(at: startLocation, on: canvas) != nil
                    || hitSelectedImageObjectID(at: startLocation, on: canvas) != nil
                    || (activeSelectionBehavior == .single
                        && topObjectHit(at: startLocation, on: canvas, includeLockedImages: false) != nil)
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if let coverObjectsView = hostView?.coverObjectsView,
               let touchedView = touch.view,
               touchedView.isDescendant(of: coverObjectsView) {
                return false
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if gestureRecognizer === selectionLongPressRecognizer || otherGestureRecognizer === selectionLongPressRecognizer {
                return true
            }
            if gestureRecognizer === textSelectionPanRecognizer || otherGestureRecognizer === textSelectionPanRecognizer {
                return !isCanvasViewportGesture(gestureRecognizer) && !isCanvasViewportGesture(otherGestureRecognizer)
            }
            if isCanvasViewportGesture(gestureRecognizer) || isCanvasViewportGesture(otherGestureRecognizer) {
                return true
            }
            if gestureRecognizer === textEditorDismissRecognizer
                || otherGestureRecognizer === textEditorDismissRecognizer {
                return true
            }
            if (gestureRecognizer === regionSelectionRecognizer && otherGestureRecognizer === textSelectionTapRecognizer)
                || (otherGestureRecognizer === regionSelectionRecognizer && gestureRecognizer === textSelectionTapRecognizer) {
                return true
            }
            if gestureRecognizer === regionSelectionRecognizer
                || otherGestureRecognizer === regionSelectionRecognizer
                || gestureRecognizer === geometryCreationRecognizer
                || otherGestureRecognizer === geometryCreationRecognizer
                || gestureRecognizer === coverCreationRecognizer
                || otherGestureRecognizer === coverCreationRecognizer {
                return false
            }
            return true
        }

        private func isCanvasViewportGesture(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let canvas else { return false }
            return gestureRecognizer === canvas.panGestureRecognizer
                || gestureRecognizer === canvas.pinchGestureRecognizer
        }

        // MARK: - UIScrollViewDelegate

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let canvas = scrollView as? PKCanvasView else { return }
            hostView?.updateBackgroundFrame(using: canvas)
            hostView?.updateCanvasEdgeFrame(using: canvas)
            hostView?.updateImageObjectFrame(using: canvas)
            hostView?.updateGeometryObjectFrame(using: canvas)
            hostView?.updateCoverObjectFrame(using: canvas)
            hostView?.updateTextObjectFrame(using: canvas)
            hostView?.updateWidgetObjectFrame(using: canvas)
            publishWidgetObjects(using: canvas)
            updateActiveTextEditorFrame(on: canvas)
            updateRegionSelectionHighlight(on: canvas)
            updateSharedSelectionState()
            publishViewportSourceRect(from: canvas)
            scheduleViewportFramePublish()
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            parent.onInteractionBegan?()
        }

        func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
            parent.onInteractionBegan?()
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard let canvas = scrollView as? PKCanvasView else { return }
            recenterBoardAtMinimumZoomIfNeeded(on: canvas)
            hostView?.updateBackgroundFrame(using: canvas)
            hostView?.updateCanvasEdgeFrame(using: canvas)
            hostView?.updateImageObjectFrame(using: canvas)
            hostView?.updateGeometryObjectFrame(using: canvas)
            hostView?.updateCoverObjectFrame(using: canvas)
            hostView?.updateTextObjectFrame(using: canvas)
            hostView?.updateWidgetObjectFrame(using: canvas)
            publishWidgetObjects(using: canvas)
            updateActiveTextEditorFrame(on: canvas)
            updateRegionSelectionHighlight(on: canvas)
            updateSharedSelectionState()
            publishViewportSourceRect(from: canvas)
            scheduleViewportFramePublish()
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            guard let canvas = scrollView as? PKCanvasView else { return }
            recenterBoardAtMinimumZoomIfNeeded(on: canvas)
            hostView?.updateBackgroundFrame(using: canvas)
            hostView?.updateCanvasEdgeFrame(using: canvas)
            hostView?.updateImageObjectFrame(using: canvas)
            hostView?.updateGeometryObjectFrame(using: canvas)
            hostView?.updateCoverObjectFrame(using: canvas)
            hostView?.updateTextObjectFrame(using: canvas)
            hostView?.updateWidgetObjectFrame(using: canvas)
            publishWidgetObjects(using: canvas)
            updateActiveTextEditorFrame(on: canvas)
            updateSharedSelectionState()
            publishViewportState(from: canvas)
            publishViewportSourceRect(from: canvas)
            publishViewportFrameNow()
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            guard !decelerate, let canvas = scrollView as? PKCanvasView else { return }
            publishViewportState(from: canvas)
            publishViewportSourceRect(from: canvas)
            publishViewportFrameNow()
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            guard let canvas = scrollView as? PKCanvasView else { return }
            publishViewportState(from: canvas)
            publishViewportSourceRect(from: canvas)
            publishViewportFrameNow()
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            guard let canvas = scrollView as? PKCanvasView else { return }
            publishViewportState(from: canvas)
            publishViewportSourceRect(from: canvas)
            publishViewportFrameNow()
        }

        // MARK: - PKCanvasViewDelegate

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            guard !isApplyingLiveStrokeTransform else { return }
            latestLocalCanvasDrawing = canvasView.drawing
            isWaitingForModelDrawingToCatchUp = true
            parent.drawing = canvasView.drawing
            if canvasView.tool is PKInkingTool {
                needsCommittedInkFrameRefresh = true
                if !isUsingPencilKitTool {
                    scheduleViewportFramePublish()
                    needsCommittedInkFrameRefresh = false
                }
            } else {
                publishImageFromModel()
            }
        }

        func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
            canvas = canvasView
            isUsingPencilKitTool = true
            cancelPendingViewportFramePublish()
            parent.onInteractionBegan?()
            if let point = lastHoverPoint, let onUpdate = parent.onPencilHoverUpdate {
                pendingHoverLiftWorkItem?.cancel()
                pendingHoverLiftWorkItem = nil
                onUpdate(CanvasPencilHover(
                    canvasPoint: point,
                    altitudeAngle: lastHoverAltitude,
                    azimuthAngle: lastHoverAzimuth,
                    isWriting: true
                ))
            }
        }

        func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
            isUsingPencilKitTool = false
            if needsCommittedInkFrameRefresh {
                needsCommittedInkFrameRefresh = false
                publishViewportSourceRect(from: canvasView)
                scheduleViewportFramePublish(after: Self.committedInkFramePublishDebounce)
            }
            // When a stroke ends while the app is inactive (split-view/slide-over
            // background), PencilKit's internal post-stroke cleanup does not complete
            // cleanly. No public-API reset (becomeFirstResponder, gesture cycle,
            // drawing reassignment) repairs this — the only fix is a fresh PKCanvasView,
            // which is what slide-switch normally provides. Triggering onNeedsReset from
            // the next run-loop tick (after PencilKit finishes its internal callbacks)
            // causes PencilKitCanvasContainer to change its canvasResetID, which SwiftUI
            // interprets as a view-identity change and calls dismantleUIView + makeUIView
            // to provide a clean canvas — without losing any drawing state.
            guard UIApplication.shared.applicationState != .active else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                MBDiagnosticLogger.emit("Canvas", "inactiveStrokeCanvasReset")
                parent.onNeedsReset?()
            }
        }

        // MARK: - Publish from model (non-stroke renders)

        private func publishViewportSourceRect(from canvas: PKCanvasView) {
            guard let onViewportSourceRectChange = parent.onViewportSourceRectChange else { return }
            let viewportSize = canvas.bounds.size
            guard viewportSize.width > 0, viewportSize.height > 0 else { return }
            let outputRect = outputRect(in: viewportSize)
            onViewportSourceRectChange(sourceRect(for: outputRect, on: canvas))
        }

        func cancelPendingViewportFramePublish() {
            viewportFramePublishTask?.cancel()
            viewportFramePublishTask = nil
        }

        private func scheduleViewportFramePublish() {
            scheduleViewportFramePublish(after: Self.viewportFramePublishDebounce)
        }

        private func scheduleViewportFramePublish(after delay: Duration) {
            guard parent.onFrameUpdate != nil else { return }
            viewportFramePublishTask?.cancel()
            viewportFramePublishTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self?.publishImageFromModel()
            }
        }

        private func publishViewportFrameNow() {
            cancelPendingViewportFramePublish()
            publishImageFromModel()
        }

        // Marks that the external display needs a new frame. A CADisplayLink
        // fires at most once per display refresh, keeping the gesture recognizer
        // free to process input between frames instead of blocking on rendering.
        private func flagObjectDragPublish() {
            hasPendingObjectDragPublish = true
            if objectDragDisplayLink == nil {
                // Rasterize the PencilKit drawing once at drag start.
                // Ink never changes during a geometry/image/text drag, so every
                // drag frame can reuse this image instead of calling the expensive
                // PKDrawing.image(from:scale:) on every display-link tick.
                preCacheDragDrawingImage()
                let link = CADisplayLink(target: self, selector: #selector(objectDragDisplayLinkFired))
                link.add(to: .main, forMode: .common)
                objectDragDisplayLink = link
            }
        }

        private func preCacheDragDrawingImage() {
            guard let canvas else { return }
            let viewportSize = canvas.bounds.size
            guard viewportSize.width > 0, viewportSize.height > 0 else { return }
            let outRect = outputRect(in: viewportSize)
            let src = sourceRect(for: outRect, on: canvas)
            let destRect = CGRect(origin: .zero, size: CGSize(width: outRect.width, height: outRect.height))
            let scale = min(
                Self.publishScale,
                Self.maximumCommittedFramePixelDimension / max(max(destRect.width, destRect.height), 1)
            )
            guard scale > 0 else { return }
            let drawingScale = committedDrawingImageScale(
                sourceRect: src,
                destinationRect: destRect,
                rendererScale: scale
            )
            dragCachedDrawingImage = drawingForDragFrame().image(from: src, scale: drawingScale)
        }

        private func stopObjectDragPublishLink() {
            objectDragDisplayLink?.invalidate()
            objectDragDisplayLink = nil
            hasPendingObjectDragPublish = false
            dragCachedDrawingImage = nil
            objectDragRenderInProgress = false
            dragTextLayerCache = nil
        }

        @objc private func objectDragDisplayLinkFired() {
            // If a render is already in-flight, leave hasPendingObjectDragPublish
            // set so the next tick retries. This caps the queue at exactly one
            // pending render and prevents CPU-saturating backlog.
            guard hasPendingObjectDragPublish, !objectDragRenderInProgress else { return }
            hasPendingObjectDragPublish = false
            guard let canvas, let onFrameUpdate = parent.onFrameUpdate else { return }
            guard let snapshot = makeDragRenderSnapshot(canvas: canvas) else { return }
            objectDragRenderInProgress = true
            objectDragRenderGeneration &+= 1
            let generation = objectDragRenderGeneration
            objectDragRenderQueue.async { [weak self] in
                let rendered = Self.renderDragFrame(snapshot: snapshot)
                DispatchQueue.main.async { [weak self] in
                    self?.objectDragRenderInProgress = false
                    guard let cg = rendered?.cgImage,
                          self?.objectDragRenderGeneration == generation else { return }
                    onFrameUpdate(cg, snapshot.sourceRect, snapshot.visibleSourceRect)
                }
            }
        }

        // Captures all model state needed to render one drag frame. Runs on the
        // main thread in < 0.5 ms — no rendering, just value copies and
        // cache lookups. The resulting snapshot is safe to hand to the
        // background render queue because all fields are value types or
        // immutable reference types (UIImage / PDFPage).
        private func makeDragRenderSnapshot(canvas: PKCanvasView) -> DragRenderSnapshot? {
            let viewportSize = canvas.bounds.size
            guard viewportSize.width > 0, viewportSize.height > 0 else { return nil }
            let outRect = outputRect(in: viewportSize)
            let visibleSourceRect = sourceRect(for: outRect, on: canvas)
            // 1× overscan during drag — no pan/zoom slack needed while an object moves
            let dragSourceRect = visibleSourceRect
            let destinationSize = CGSize(width: outRect.width, height: outRect.height)
            let destinationRect = CGRect(origin: .zero, size: destinationSize)
            let maximumDim = max(destinationSize.width, destinationSize.height)
            let rendererScale = min(
                Self.publishScale,
                Self.maximumCommittedFramePixelDimension / max(maximumDim, 1)
            )
            guard rendererScale > 0 else { return nil }
            let drawingImageScale = committedDrawingImageScale(
                sourceRect: dragSourceRect,
                destinationRect: destinationRect,
                rendererScale: rendererScale
            )
            // Reuse the drawing image captured at drag start; ink doesn't change
            // while an object is being moved/resized/rotated.
            let drawingImage = dragCachedDrawingImage
                ?? drawingForDragFrame().image(from: dragSourceRect, scale: drawingImageScale)
            let bgCache = parent.background.flatMap { committedFrameBackground(for: $0) }
            let assetDirURL = CanvasImageObject.assetDirectoryURL(forDrawingURL: parent.drawingURL)
            pruneCommittedFrameImageCache(activeImageFileNames: Set(parent.imageObjects.map(\.imageFileName)))
            var loadedImages: [String: UIImage] = [:]
            for object in parent.imageObjects {
                if let image = committedFrameImage(named: object.imageFileName, assetDirectoryURL: assetDirURL) {
                    loadedImages[object.imageFileName] = image
                }
            }
            // Pre-render text layer on the main thread so the background queue
            // never touches CanvasMathTextRenderer (which asserts MainActor).
            // Text objects don't move while a geometry object is being dragged,
            // so one render per unique source rect covers the whole drag session.
            let textLayerImage: UIImage?
            if let cached = dragTextLayerCache,
               cached.sourceRect == dragSourceRect,
               cached.destinationSize == destinationSize {
                textLayerImage = cached.image
            } else {
                let rendered = renderTextLayerImage(
                    sourceRect: dragSourceRect,
                    destinationSize: destinationSize,
                    rendererScale: rendererScale
                )
                dragTextLayerCache = rendered.map { (dragSourceRect, destinationSize, $0) }
                textLayerImage = rendered
            }
            return DragRenderSnapshot(
                sourceRect: dragSourceRect,
                visibleSourceRect: visibleSourceRect,
                destinationSize: destinationSize,
                rendererScale: rendererScale,
                drawingImage: drawingImage,
                usableCanvasSize: usableCanvasSize,
                deskColor: parent.canvasDeskColor,
                backgroundCache: bgCache,
                imageLayerPosition: parent.objectLayerState.imageLayerPosition,
                textLayerImage: textLayerImage,
                imageObjects: parent.imageObjects,
                loadedImages: loadedImages,
                geometryObjects: parent.geometryObjects,
                coverObjects: parent.coverObjects
            )
        }

        private func drawingForDragFrame() -> PKDrawing {
            hasActiveStrokeTransformPreview ? drawingExcludingActiveGroupStrokes() : parent.drawing
        }

        // Renders all text objects to a transparent UIImage on the main thread.
        // Must run on the main actor: CanvasMathTextRenderer calls
        // MainActor.assumeIsolated for math (LaTeX) segments and will crash otherwise.
        private func renderTextLayerImage(
            sourceRect: CGRect,
            destinationSize: CGSize,
            rendererScale: CGFloat
        ) -> UIImage? {
            guard !parent.textObjects.isEmpty else { return nil }
            let destRect = CGRect(origin: .zero, size: destinationSize)
            let format = UIGraphicsImageRendererFormat()
            format.scale = rendererScale
            format.opaque = false
            return UIGraphicsImageRenderer(size: destinationSize, format: format).image { context in
                drawTextObjects(in: context.cgContext, sourceRect: sourceRect, destinationRect: destRect)
            }
        }

        // Pure rendering function — runs entirely on the background render queue.
        // Uses static draw helpers that access only the snapshot's value-type data,
        // never touching main-thread-owned state.
        private nonisolated static func renderDragFrame(snapshot: DragRenderSnapshot) -> UIImage? {
            let destRect = CGRect(origin: .zero, size: snapshot.destinationSize)
            let format = UIGraphicsImageRendererFormat()
            format.scale = snapshot.rendererScale
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: snapshot.destinationSize, format: format)
            return renderer.image { context in
                let ctx = context.cgContext
                snapshot.deskColor.uiColor.setFill()
                UIRectFill(destRect)
                drawBoardSurface(
                    in: ctx,
                    sourceRect: snapshot.sourceRect,
                    destinationRect: destRect,
                    usableCanvasSize: snapshot.usableCanvasSize
                )
                drawBackground(
                    in: ctx,
                    sourceRect: snapshot.sourceRect,
                    destinationRect: destRect,
                    backgroundCache: snapshot.backgroundCache
                )
                switch snapshot.imageLayerPosition {
                case .belowGeometry:
                    drawImageObjects(in: ctx, sourceRect: snapshot.sourceRect, destinationRect: destRect,
                                     imageObjects: snapshot.imageObjects, loadedImages: snapshot.loadedImages)
                    drawGeometryObjects(in: ctx, sourceRect: snapshot.sourceRect, destinationRect: destRect,
                                        geometryObjects: snapshot.geometryObjects)
                    snapshot.textLayerImage?.draw(in: destRect)
                case .betweenGeometryAndText:
                    drawGeometryObjects(in: ctx, sourceRect: snapshot.sourceRect, destinationRect: destRect,
                                        geometryObjects: snapshot.geometryObjects)
                    drawImageObjects(in: ctx, sourceRect: snapshot.sourceRect, destinationRect: destRect,
                                     imageObjects: snapshot.imageObjects, loadedImages: snapshot.loadedImages)
                    snapshot.textLayerImage?.draw(in: destRect)
                case .aboveText:
                    drawGeometryObjects(in: ctx, sourceRect: snapshot.sourceRect, destinationRect: destRect,
                                        geometryObjects: snapshot.geometryObjects)
                    snapshot.textLayerImage?.draw(in: destRect)
                    drawImageObjects(in: ctx, sourceRect: snapshot.sourceRect, destinationRect: destRect,
                                     imageObjects: snapshot.imageObjects, loadedImages: snapshot.loadedImages)
                }
                snapshot.drawingImage.draw(in: destRect)
                drawCoverObjects(
                    in: ctx,
                    sourceRect: snapshot.sourceRect,
                    destinationRect: destRect,
                    coverObjects: snapshot.coverObjects
                )
            }
        }

        func publishImageFromModel() {
            guard let canvas, let onFrameUpdate = parent.onFrameUpdate else { return }
            // PKCanvasView is a UIScrollView. `bounds.origin` may be
            // non-zero if the canvas has been scrolled. We need to keep
            // source and destination rects separate — sourcing from the
            // centered 16:9 viewfinder inside the visible region but rendering
            // into a zero-origin destination — so the captured image is never
            // shifted or clipped inside the renderer.
            let viewportSize = canvas.bounds.size
            guard viewportSize.width > 0, viewportSize.height > 0 else { return }

            let outputRect = outputRect(in: viewportSize)
            let visibleSourceRect = sourceRect(for: outputRect, on: canvas)
            let sourceRect = overscannedSourceRect(around: visibleSourceRect)
            // Use 1× overscan during a drag so the renderer works on 4× fewer
            // pixels, keeping each frame well within the 16 ms display budget.
            let activeOverscan: CGFloat = objectDragDisplayLink != nil ? 1.0 : Self.committedFrameOverscan
            let destinationSize = CGSize(
                width: outputRect.width * activeOverscan,
                height: outputRect.height * activeOverscan
            )
            let destinationRect = CGRect(origin: .zero, size: destinationSize)

            let maximumDestinationDimension = max(destinationSize.width, destinationSize.height)
            let rendererScale = min(
                Self.publishScale,
                Self.maximumCommittedFramePixelDimension / max(maximumDestinationDimension, 1)
            )
            guard rendererScale > 0 else { return }

            let format = UIGraphicsImageRendererFormat()
            format.scale = rendererScale
            format.opaque = true

            // Composite an overscanned committed frame. The external display
            // crops/transforms inside this larger cached image during live
            // pan/zoom, which avoids black edges without rasterizing every
            // scroll event.
            let drawingImageScale = committedDrawingImageScale(
                sourceRect: sourceRect,
                destinationRect: destinationRect,
                rendererScale: format.scale
            )
            let renderer = UIGraphicsImageRenderer(size: destinationSize, format: format)
            let image = renderer.image { context in
                parent.canvasDeskColor.uiColor.setFill()
                UIRectFill(destinationRect)
                drawBoardSurface(
                    in: context.cgContext,
                    sourceRect: sourceRect,
                    destinationRect: destinationRect
                )
                drawBackground(
                    in: context.cgContext,
                    sourceRect: sourceRect,
                    destinationRect: destinationRect
                )
                // Content object layers first, then handwriting ink on top, to
                // match the on-canvas paint order.
                drawContentObjectLayers(
                    in: context.cgContext,
                    sourceRect: sourceRect,
                    destinationRect: destinationRect
                )
                // Reuse the pre-cached drawing image during drag (ink is static
                // while an object is being moved/resized/rotated). Fall back to
                // a live rasterize for non-drag publishes (pan/zoom, commit).
                let drawingImage = dragCachedDrawingImage
                    ?? parent.drawing.image(from: sourceRect, scale: drawingImageScale)
                drawingImage.draw(in: destinationRect)
                // Tape covers paint last (above everything) so they hide content
                // on the mirrored display too.
                drawCoverObjects(
                    in: context.cgContext,
                    sourceRect: sourceRect,
                    destinationRect: destinationRect
                )
            }
            if let cg = image.cgImage {
                onFrameUpdate(cg, sourceRect, visibleSourceRect)
            }
        }

        private var boardContentRect: CGRect {
            CGRect(
                origin: PencilKitCanvasGeometry.drawingOriginOffset,
                size: usableCanvasSize
            )
        }

        private func drawBoardSurface(
            in context: CGContext,
            sourceRect: CGRect,
            destinationRect: CGRect
        ) {
            let boardRect = boardContentRect
            guard boardRect.intersects(sourceRect) else { return }

            let scaleX = destinationRect.width / max(sourceRect.width, 0.001)
            let scaleY = destinationRect.height / max(sourceRect.height, 0.001)
            let outputBoardRect = CGRect(
                x: destinationRect.minX + (boardRect.minX - sourceRect.minX) * scaleX,
                y: destinationRect.minY + (boardRect.minY - sourceRect.minY) * scaleY,
                width: boardRect.width * scaleX,
                height: boardRect.height * scaleY
            )

            context.saveGState()
            context.clip(to: destinationRect)
            context.setShadow(
                offset: CGSize(width: 0, height: 5),
                blur: 12,
                color: PencilKitCanvasGeometry.paperShadowColor.cgColor
            )
            context.setFillColor(PencilKitCanvasGeometry.boardSurfaceColor.cgColor)
            context.fill(outputBoardRect)
            context.restoreGState()

            context.saveGState()
            context.clip(to: destinationRect)
            context.setStrokeColor(PencilKitCanvasGeometry.canvasEdgeColor.cgColor)
            context.setLineWidth(max(1, min(scaleX, scaleY) * 4))
            context.stroke(outputBoardRect)
            context.restoreGState()
        }

        private func committedDrawingImageScale(
            sourceRect: CGRect,
            destinationRect: CGRect,
            rendererScale: CGFloat
        ) -> CGFloat {
            let scaleX = destinationRect.width / max(sourceRect.width, 0.001)
            let scaleY = destinationRect.height / max(sourceRect.height, 0.001)
            let zoomedScale = rendererScale * max(scaleX, scaleY)
            let maximumSourceDimension = max(sourceRect.width, sourceRect.height)
            let maximumScaleForSourceRect = Self.maximumCommittedFramePixelDimension / max(maximumSourceDimension, 1)
            return min(max(rendererScale, zoomedScale), 8, maximumScaleForSourceRect)
        }

        private func drawBackground(
            in context: CGContext,
            sourceRect: CGRect,
            destinationRect: CGRect
        ) {
            guard let background = parent.background,
                  let cachedBackground = committedFrameBackground(for: background) else { return }

            let page = cachedBackground.page
            let pageBounds = cachedBackground.pageBounds
            let backgroundRect = CGRect(
                origin: PencilKitCanvasGeometry.drawingOriginOffset,
                size: pageBounds.size
            )
            let scaleX = destinationRect.width / max(sourceRect.width, 0.001)
            let scaleY = destinationRect.height / max(sourceRect.height, 0.001)

            context.saveGState()
            context.clip(to: destinationRect)
            context.translateBy(x: destinationRect.minX, y: destinationRect.minY)
            context.scaleBy(x: scaleX, y: scaleY)
            context.translateBy(x: -sourceRect.minX, y: -sourceRect.minY)
            drawPaperSurface(in: context, rect: backgroundRect)
            PDFCanvasBackgroundRenderer.draw(
                page: page,
                pageBounds: pageBounds,
                in: backgroundRect,
                context: context
            )
            drawPaperBorder(in: context, rect: backgroundRect)
            context.restoreGState()
        }

        private func drawPaperSurface(in context: CGContext, rect: CGRect) {
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: 7),
                blur: 14,
                color: PencilKitCanvasGeometry.paperShadowColor.cgColor
            )
            UIColor.white.setFill()
            context.fill(rect)
            context.restoreGState()
        }

        private func drawPaperBorder(in context: CGContext, rect: CGRect) {
            context.saveGState()
            context.setStrokeColor(PencilKitCanvasGeometry.paperBorderColor.cgColor)
            context.setLineWidth(1)
            context.stroke(rect)
            context.restoreGState()
        }

        private func drawContentObjectLayers(
            in context: CGContext,
            sourceRect: CGRect,
            destinationRect: CGRect
        ) {
            switch parent.objectLayerState.imageLayerPosition {
            case .belowGeometry:
                drawImageObjects(in: context, sourceRect: sourceRect, destinationRect: destinationRect)
                drawGeometryObjects(in: context, sourceRect: sourceRect, destinationRect: destinationRect)
                drawTextObjects(in: context, sourceRect: sourceRect, destinationRect: destinationRect)
            case .betweenGeometryAndText:
                drawGeometryObjects(in: context, sourceRect: sourceRect, destinationRect: destinationRect)
                drawImageObjects(in: context, sourceRect: sourceRect, destinationRect: destinationRect)
                drawTextObjects(in: context, sourceRect: sourceRect, destinationRect: destinationRect)
            case .aboveText:
                drawGeometryObjects(in: context, sourceRect: sourceRect, destinationRect: destinationRect)
                drawTextObjects(in: context, sourceRect: sourceRect, destinationRect: destinationRect)
                drawImageObjects(in: context, sourceRect: sourceRect, destinationRect: destinationRect)
            }
        }

        private func drawTextObjects(
            in context: CGContext,
            sourceRect: CGRect,
            destinationRect: CGRect
        ) {
            guard !parent.textObjects.isEmpty else { return }

            let scaleX = destinationRect.width / max(sourceRect.width, 0.001)
            let scaleY = destinationRect.height / max(sourceRect.height, 0.001)
            context.saveGState()
            context.clip(to: destinationRect)

            for object in parent.textObjects where !object.text.isEmpty {
                let effect = parent.animationState.renderEffect(
                    for: CanvasAnimatedObjectRef(kind: .text, id: object.id),
                    playback: parent.animationPlaybackState
                )
                guard effect.isVisible else { continue }
                let textFrame = CGRect(
                    x: destinationRect.minX + (PencilKitCanvasGeometry.drawingOriginOffset.x + object.x - sourceRect.minX) * scaleX,
                    y: destinationRect.minY + (PencilKitCanvasGeometry.drawingOriginOffset.y + object.y - sourceRect.minY) * scaleY,
                    width: object.width * scaleX,
                    height: object.height * scaleY
                )
                context.saveGState()
                context.setAlpha(effect.opacity)
                context.translateBy(
                    x: textFrame.midX + effect.translation.width * scaleX,
                    y: textFrame.midY + effect.translation.height * scaleY
                )
                context.scaleBy(x: effect.scale, y: effect.scale)
                context.rotate(by: object.rotation)
                drawTextEffectBacking(
                    effect,
                    in: CGRect(
                        x: -textFrame.width / 2,
                        y: -textFrame.height / 2,
                        width: textFrame.width,
                        height: textFrame.height
                    ),
                    scale: scaleY,
                    context: context
                )
                drawTextObject(
                    object,
                    in: CGRect(
                        x: -textFrame.width / 2,
                        y: -textFrame.height / 2,
                        width: textFrame.width,
                        height: textFrame.height
                    ),
                    scale: scaleY,
                    effect: effect,
                    context: context
                )
                context.restoreGState()
            }

            context.restoreGState()
        }

        private func drawTextObject(
            _ object: CanvasTextObject,
            in frame: CGRect,
            scale: CGFloat,
            effect: CanvasAnimationRenderEffect,
            context: CGContext
        ) {
            context.saveGState()
            if let clipFraction = effect.clipFraction {
                context.clip(to: CGRect(x: frame.minX, y: frame.minY, width: frame.width * clipFraction, height: frame.height))
            }
            if effect.glowAlpha > 0 {
                context.setShadow(
                    offset: .zero,
                    blur: 12 * scale,
                    color: UIColor.systemCyan.withAlphaComponent(0.75 * effect.glowAlpha).cgColor
                )
            }
            if effect.titleShadowAlpha > 0 {
                context.setShadow(
                    offset: CGSize(width: 7 * scale, height: 7 * scale),
                    blur: 1,
                    color: UIColor.systemPurple.withAlphaComponent(0.75 * effect.titleShadowAlpha).cgColor
                )
            }
            CanvasMathTextRenderer.draw(renderObject(object, effect: effect), in: frame, scale: scale)
            context.restoreGState()
        }

        private func renderObject(_ object: CanvasTextObject, effect: CanvasAnimationRenderEffect) -> CanvasTextObject {
            guard let textRevealFraction = effect.textRevealFraction else {
                if let visibleCharacterCount = effect.visibleCharacterCount, visibleCharacterCount < object.text.count {
                    var copy = object
                    copy.text = String(object.text.prefix(max(0, visibleCharacterCount)))
                    return copy
                }
                return object
            }

            var copy = object
            let characterCount = Int(ceil(CGFloat(object.text.count) * textRevealFraction))
            copy.text = String(object.text.prefix(max(0, min(object.text.count, characterCount))))
            return copy
        }

        private func drawTextEffectBacking(
            _ effect: CanvasAnimationRenderEffect,
            in frame: CGRect,
            scale: CGFloat,
            context: CGContext
        ) {
            guard let highlightProgress = effect.highlightProgress else { return }
            let sweepWidth = max(frame.width * 0.28, 24 * scale)
            let sweepX = frame.minX - sweepWidth + (frame.width + sweepWidth * 2) * highlightProgress
            let highlightRect = CGRect(x: sweepX, y: frame.minY, width: sweepWidth, height: frame.height)
            context.setFillColor(UIColor.systemYellow.withAlphaComponent(0.42).cgColor)
            context.fill(highlightRect)
        }

        private func drawImageObjects(
            in context: CGContext,
            sourceRect: CGRect,
            destinationRect: CGRect
        ) {
            guard !parent.imageObjects.isEmpty else { return }

            let scaleX = destinationRect.width / max(sourceRect.width, 0.001)
            let scaleY = destinationRect.height / max(sourceRect.height, 0.001)
            let assetDirectoryURL = CanvasImageObject.assetDirectoryURL(forDrawingURL: parent.drawingURL)
            pruneCommittedFrameImageCache(activeImageFileNames: Set(parent.imageObjects.map(\.imageFileName)))
            context.saveGState()
            context.clip(to: destinationRect)

            for object in parent.imageObjects {
                guard let image = committedFrameImage(
                    named: object.imageFileName,
                    assetDirectoryURL: assetDirectoryURL
                ) else { continue }
                let effect = parent.animationState.renderEffect(
                    for: CanvasAnimatedObjectRef(kind: .image, id: object.id),
                    playback: parent.animationPlaybackState
                )
                guard effect.isVisible else { continue }
                let imageFrame = CGRect(
                    x: destinationRect.minX + (PencilKitCanvasGeometry.drawingOriginOffset.x + object.x - sourceRect.minX) * scaleX,
                    y: destinationRect.minY + (PencilKitCanvasGeometry.drawingOriginOffset.y + object.y - sourceRect.minY) * scaleY,
                    width: object.width * scaleX,
                    height: object.height * scaleY
                )
                context.saveGState()
                context.setAlpha(effect.opacity)
                context.translateBy(
                    x: imageFrame.midX + effect.translation.width * scaleX,
                    y: imageFrame.midY + effect.translation.height * scaleY
                )
                context.scaleBy(x: effect.scale, y: effect.scale)
                context.rotate(by: object.rotation)
                image.draw(
                    in: CGRect(
                        x: -imageFrame.width / 2,
                        y: -imageFrame.height / 2,
                        width: imageFrame.width,
                        height: imageFrame.height
                    )
                )
                context.restoreGState()
            }

            context.restoreGState()
        }

        private func drawGeometryObjects(
            in context: CGContext,
            sourceRect: CGRect,
            destinationRect: CGRect
        ) {
            guard !parent.geometryObjects.isEmpty else { return }

            let scaleX = destinationRect.width / max(sourceRect.width, 0.001)
            let scaleY = destinationRect.height / max(sourceRect.height, 0.001)
            let origin = PencilKitCanvasGeometry.drawingOriginOffset
            context.saveGState()
            context.clip(to: destinationRect)

            func map(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(
                    x: destinationRect.minX + (origin.x + x - sourceRect.minX) * scaleX,
                    y: destinationRect.minY + (origin.y + y - sourceRect.minY) * scaleY
                )
            }

            for object in parent.geometryObjects {
                let effect = parent.animationState.renderEffect(
                    for: CanvasAnimatedObjectRef(kind: .geometry, id: object.id),
                    playback: parent.animationPlaybackState
                )
                guard effect.isVisible else { continue }
                let normalized = object.normalizedFrame
                let topLeft = map(normalized.minX, normalized.minY)
                let boundingRect = CGRect(
                    x: topLeft.x,
                    y: topLeft.y,
                    width: normalized.width * scaleX,
                    height: normalized.height * scaleY
                )
                let start = map(object.x, object.y)
                let end = map(object.x + object.width, object.y + object.height)
                let pivot = map(object.pivot.x, object.pivot.y)
                context.saveGState()
                context.setAlpha(effect.opacity)
                context.translateBy(
                    x: pivot.x + effect.translation.width * scaleX,
                    y: pivot.y + effect.translation.height * scaleY
                )
                context.scaleBy(x: effect.scale, y: effect.scale)
                context.translateBy(x: -pivot.x, y: -pivot.y)
                CanvasGeometryRenderer.draw(
                    object,
                    boundingRect: boundingRect,
                    start: start,
                    end: end,
                    lineWidthScale: scaleY,
                    pivot: pivot,
                    in: context
                )
                context.restoreGState()
            }

            context.restoreGState()
        }

        private func drawCoverObjects(
            in context: CGContext,
            sourceRect: CGRect,
            destinationRect: CGRect
        ) {
            guard !parent.coverObjects.isEmpty else { return }

            let scaleX = destinationRect.width / max(sourceRect.width, 0.001)
            let scaleY = destinationRect.height / max(sourceRect.height, 0.001)
            let origin = PencilKitCanvasGeometry.drawingOriginOffset
            context.saveGState()
            context.clip(to: destinationRect)

            func map(_ point: CGPoint) -> CGPoint {
                CGPoint(
                    x: destinationRect.minX + (origin.x + point.x - sourceRect.minX) * scaleX,
                    y: destinationRect.minY + (origin.y + point.y - sourceRect.minY) * scaleY
                )
            }

            for object in parent.coverObjects where !object.isRevealed {
                guard object.points.count >= 2 else { continue }
                let path = CGMutablePath()
                path.move(to: map(object.points[0]))
                for point in object.points.dropFirst() {
                    path.addLine(to: map(point))
                }
                path.closeSubpath()
                context.addPath(path)
                context.setFillColor(CGColor(
                    colorSpace: CGColorSpaceCreateDeviceRGB(),
                    components: [object.red, object.green, object.blue, 1]
                ) ?? CGColor(gray: 0.16, alpha: 1))
                context.fillPath()
            }

            context.restoreGState()
        }

        // MARK: - Static draw helpers (background-thread-safe)
        // These mirror the instance draw methods above but accept explicit
        // parameters instead of accessing `self`, making them safe to call
        // from renderDragFrame on the background render queue.

        private nonisolated static func drawBoardSurface(
            in context: CGContext,
            sourceRect: CGRect,
            destinationRect: CGRect,
            usableCanvasSize: CGSize
        ) {
            let boardRect = CGRect(origin: PencilKitCanvasGeometry.drawingOriginOffset, size: usableCanvasSize)
            guard boardRect.intersects(sourceRect) else { return }
            let scaleX = destinationRect.width / max(sourceRect.width, 0.001)
            let scaleY = destinationRect.height / max(sourceRect.height, 0.001)
            let outputBoardRect = CGRect(
                x: destinationRect.minX + (boardRect.minX - sourceRect.minX) * scaleX,
                y: destinationRect.minY + (boardRect.minY - sourceRect.minY) * scaleY,
                width: boardRect.width * scaleX,
                height: boardRect.height * scaleY
            )
            context.saveGState()
            context.clip(to: destinationRect)
            context.setShadow(
                offset: CGSize(width: 0, height: 5),
                blur: 12,
                color: PencilKitCanvasGeometry.paperShadowColor.cgColor
            )
            context.setFillColor(PencilKitCanvasGeometry.boardSurfaceColor.cgColor)
            context.fill(outputBoardRect)
            context.restoreGState()
            context.saveGState()
            context.clip(to: destinationRect)
            context.setStrokeColor(PencilKitCanvasGeometry.canvasEdgeColor.cgColor)
            context.setLineWidth(max(1, min(scaleX, scaleY) * 4))
            context.stroke(outputBoardRect)
            context.restoreGState()
        }

        private nonisolated static func drawBackground(
            in context: CGContext,
            sourceRect: CGRect,
            destinationRect: CGRect,
            backgroundCache: CommittedFrameBackgroundCache?
        ) {
            guard let cachedBackground = backgroundCache else { return }
            let page = cachedBackground.page
            let pageBounds = cachedBackground.pageBounds
            let backgroundRect = CGRect(
                origin: PencilKitCanvasGeometry.drawingOriginOffset,
                size: pageBounds.size
            )
            let scaleX = destinationRect.width / max(sourceRect.width, 0.001)
            let scaleY = destinationRect.height / max(sourceRect.height, 0.001)
            context.saveGState()
            context.clip(to: destinationRect)
            context.translateBy(x: destinationRect.minX, y: destinationRect.minY)
            context.scaleBy(x: scaleX, y: scaleY)
            context.translateBy(x: -sourceRect.minX, y: -sourceRect.minY)
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: 7),
                blur: 14,
                color: PencilKitCanvasGeometry.paperShadowColor.cgColor
            )
            UIColor.white.setFill()
            context.fill(backgroundRect)
            context.restoreGState()
            PDFCanvasBackgroundRenderer.draw(
                page: page,
                pageBounds: pageBounds,
                in: backgroundRect,
                context: context
            )
            context.saveGState()
            context.setStrokeColor(PencilKitCanvasGeometry.paperBorderColor.cgColor)
            context.setLineWidth(1)
            context.stroke(backgroundRect)
            context.restoreGState()
            context.restoreGState()
        }

        private nonisolated static func drawImageObjects(
            in context: CGContext,
            sourceRect: CGRect,
            destinationRect: CGRect,
            imageObjects: [CanvasImageObject],
            loadedImages: [String: UIImage]
        ) {
            guard !imageObjects.isEmpty else { return }
            let scaleX = destinationRect.width / max(sourceRect.width, 0.001)
            let scaleY = destinationRect.height / max(sourceRect.height, 0.001)
            context.saveGState()
            context.clip(to: destinationRect)
            for object in imageObjects {
                guard let image = loadedImages[object.imageFileName] else { continue }
                let imageFrame = CGRect(
                    x: destinationRect.minX + (PencilKitCanvasGeometry.drawingOriginOffset.x + object.x - sourceRect.minX) * scaleX,
                    y: destinationRect.minY + (PencilKitCanvasGeometry.drawingOriginOffset.y + object.y - sourceRect.minY) * scaleY,
                    width: object.width * scaleX,
                    height: object.height * scaleY
                )
                if object.rotation == 0 {
                    image.draw(in: imageFrame)
                } else {
                    context.saveGState()
                    context.translateBy(x: imageFrame.midX, y: imageFrame.midY)
                    context.rotate(by: object.rotation)
                    image.draw(
                        in: CGRect(
                            x: -imageFrame.width / 2,
                            y: -imageFrame.height / 2,
                            width: imageFrame.width,
                            height: imageFrame.height
                        )
                    )
                    context.restoreGState()
                }
            }
            context.restoreGState()
        }

        private nonisolated static func drawGeometryObjects(
            in context: CGContext,
            sourceRect: CGRect,
            destinationRect: CGRect,
            geometryObjects: [CanvasGeometryObject]
        ) {
            guard !geometryObjects.isEmpty else { return }
            let scaleX = destinationRect.width / max(sourceRect.width, 0.001)
            let scaleY = destinationRect.height / max(sourceRect.height, 0.001)
            let origin = PencilKitCanvasGeometry.drawingOriginOffset
            context.saveGState()
            context.clip(to: destinationRect)
            func map(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(
                    x: destinationRect.minX + (origin.x + x - sourceRect.minX) * scaleX,
                    y: destinationRect.minY + (origin.y + y - sourceRect.minY) * scaleY
                )
            }
            for object in geometryObjects {
                let normalized = object.normalizedFrame
                let topLeft = map(normalized.minX, normalized.minY)
                let boundingRect = CGRect(
                    x: topLeft.x,
                    y: topLeft.y,
                    width: normalized.width * scaleX,
                    height: normalized.height * scaleY
                )
                let start = map(object.x, object.y)
                let end = map(object.x + object.width, object.y + object.height)
                let pivot = map(object.pivot.x, object.pivot.y)
                CanvasGeometryRenderer.draw(
                    object,
                    boundingRect: boundingRect,
                    start: start,
                    end: end,
                    lineWidthScale: scaleY,
                    pivot: pivot,
                    in: context
                )
            }
            context.restoreGState()
        }

        private nonisolated static func drawCoverObjects(
            in context: CGContext,
            sourceRect: CGRect,
            destinationRect: CGRect,
            coverObjects: [CanvasCoverObject]
        ) {
            guard !coverObjects.isEmpty else { return }
            let scaleX = destinationRect.width / max(sourceRect.width, 0.001)
            let scaleY = destinationRect.height / max(sourceRect.height, 0.001)
            let origin = PencilKitCanvasGeometry.drawingOriginOffset
            context.saveGState()
            context.clip(to: destinationRect)
            func map(_ point: CGPoint) -> CGPoint {
                CGPoint(
                    x: destinationRect.minX + (origin.x + point.x - sourceRect.minX) * scaleX,
                    y: destinationRect.minY + (origin.y + point.y - sourceRect.minY) * scaleY
                )
            }
            for object in coverObjects where !object.isRevealed {
                guard object.points.count >= 2 else { continue }
                let path = CGMutablePath()
                path.move(to: map(object.points[0]))
                for point in object.points.dropFirst() {
                    path.addLine(to: map(point))
                }
                path.closeSubpath()
                context.addPath(path)
                context.setFillColor(CGColor(
                    colorSpace: CGColorSpaceCreateDeviceRGB(),
                    components: [object.red, object.green, object.blue, 1]
                ) ?? CGColor(gray: 0.16, alpha: 1))
                context.fillPath()
            }
            context.restoreGState()
        }

        private func committedFrameBackground(
            for background: CanvasBackground
        ) -> CommittedFrameBackgroundCache? {
            if let cache = committedFrameBackgroundCache,
               cache.pdfURL == background.pdfURL,
               cache.pageIndex == background.pageIndex {
                return cache
            }

            guard let document = PDFDocument(url: background.pdfURL),
                  let page = document.page(at: background.pageIndex) else {
                committedFrameBackgroundCache = nil
                return nil
            }

            let cache = CommittedFrameBackgroundCache(
                pdfURL: background.pdfURL,
                pageIndex: background.pageIndex,
                page: page,
                pageBounds: page.bounds(for: .mediaBox)
            )
            committedFrameBackgroundCache = cache
            return cache
        }

        private func committedFrameImage(
            named fileName: String,
            assetDirectoryURL: URL
        ) -> UIImage? {
            if committedFrameImageAssetDirectoryURL != assetDirectoryURL {
                committedFrameImageAssetDirectoryURL = assetDirectoryURL
                committedFrameImageCache.removeAll()
            }

            if let cachedImage = committedFrameImageCache[fileName] {
                return cachedImage
            }

            let imageURL = assetDirectoryURL.appendingPathComponent(fileName)
            guard let image = UIImage(contentsOfFile: imageURL.path) else { return nil }
            committedFrameImageCache[fileName] = image
            return image
        }

        private func pruneCommittedFrameImageCache(activeImageFileNames: Set<String>) {
            committedFrameImageCache = committedFrameImageCache.filter { fileName, _ in
                activeImageFileNames.contains(fileName)
            }
        }

        private func pdfPageBounds(for background: CanvasBackground) -> CGRect? {
            committedFrameBackground(for: background)?.pageBounds
        }

        // MARK: - Output Geometry

        private func outputRect(in size: CGSize) -> CGRect {
            switch parent.presentationMode {
            case .mirror:
                return CGRect(origin: .zero, size: size)
            case .present:
                return viewfinderRect(in: size)
            }
        }

        private func sourceRect(for outputRect: CGRect, on canvas: PKCanvasView) -> CGRect {
            let zoomScale = max(canvas.zoomScale, 0.001)
            return CGRect(
                x: (canvas.contentOffset.x + outputRect.origin.x) / zoomScale,
                y: (canvas.contentOffset.y + outputRect.origin.y) / zoomScale,
                width: outputRect.width / zoomScale,
                height: outputRect.height / zoomScale
            )
        }

        private func overscannedSourceRect(around sourceRect: CGRect) -> CGRect {
            guard sourceRect.width > 0, sourceRect.height > 0 else { return sourceRect }
            // Use 1× during a drag — the 2× overscan is for pan/zoom slack
            // on the external display, which doesn't apply while dragging.
            let overscan = objectDragDisplayLink != nil ? 1.0 : Self.committedFrameOverscan
            let width = sourceRect.width * overscan
            let height = sourceRect.height * overscan
            return CGRect(
                x: sourceRect.midX - width / 2,
                y: sourceRect.midY - height / 2,
                width: width,
                height: height
            )
        }

        private func viewfinderRect(in size: CGSize) -> CGRect {
            guard size.width > 0, size.height > 0 else { return .zero }

            let containerAspect = size.width / size.height
            let rectSize: CGSize
            if containerAspect > Self.targetAspect {
                rectSize = CGSize(width: size.height * Self.targetAspect, height: size.height)
            } else {
                rectSize = CGSize(width: size.width, height: size.width / Self.targetAspect)
            }

            return CGRect(
                x: (size.width - rectSize.width) / 2,
                y: (size.height - rectSize.height) / 2,
                width: rectSize.width,
                height: rectSize.height
            )
        }
    }
}

private extension UIViewController {
    var topPresentedViewController: UIViewController {
        presentedViewController?.topPresentedViewController ?? self
    }
}

private final class PencilLiveStrokeGestureRecognizer: UIGestureRecognizer {
    enum Phase {
        case began
        case moved
        case ended
        case cancelled
    }

    private let permittedTouchTypes: Set<UITouch.TouchType>
    private let onUpdate: ([CanvasLiveStrokePoint], Phase) -> Void
    private var activeTouch: UITouch?
    private var samples: [CanvasLiveStrokePoint] = []

    init(
        allowedTouchTypes: Set<UITouch.TouchType> = [.pencil],
        onUpdate: @escaping ([CanvasLiveStrokePoint], Phase) -> Void
    ) {
        self.permittedTouchTypes = allowedTouchTypes
        self.onUpdate = onUpdate
        super.init(target: nil, action: nil)
        self.allowedTouchTypes = allowedTouchTypes.map { NSNumber(value: $0.rawValue) }
        requiresExclusiveTouchType = false
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if activeTouch != nil {
            cancelActiveStroke()
            return
        }

        guard touches.count == 1,
              let touch = touches.first(where: { permittedTouchTypes.contains($0.type) }),
              let view else {
            state = .failed
            return
        }

        activeTouch = touch
        samples = [sample(for: touch, in: view)]
        state = .began
        onUpdate(samples, .began)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch), let view else { return }

        if let allTouches = event.allTouches, allTouches.count > 1 {
            cancelActiveStroke()
            return
        }

        let coalescedTouches = event.coalescedTouches(for: activeTouch) ?? [activeTouch]
        samples.append(contentsOf: coalescedTouches.map { sample(for: $0, in: view) })
        state = .changed
        onUpdate(samples, .moved)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        onUpdate(samples, .ended)
        resetStroke()
        state = .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        onUpdate(samples, .cancelled)
        resetStroke()
        state = .cancelled
    }

    override func reset() {
        resetStroke()
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    private func sample(for touch: UITouch, in view: UIView) -> CanvasLiveStrokePoint {
        CanvasLiveStrokePoint(
            location: touch.location(in: view),
            pressure: normalizedPressure(for: touch),
            timestamp: touch.timestamp
        )
    }

    private func normalizedPressure(for touch: UITouch) -> CGFloat {
        guard touch.maximumPossibleForce > 0 else { return 0.5 }
        return touch.force / touch.maximumPossibleForce
    }

    private func resetStroke() {
        activeTouch = nil
        samples.removeAll(keepingCapacity: true)
    }

    private func cancelActiveStroke() {
        if activeTouch != nil {
            onUpdate(samples, .cancelled)
        }
        resetStroke()
        state = .cancelled
    }
}

private final class CanvasObjectDragGestureRecognizer: UIGestureRecognizer {
    private let permittedTouchTypes: Set<UITouch.TouchType>
    private var activeTouch: UITouch?

    init(
        allowedTouchTypes: Set<UITouch.TouchType>,
        target: Any?,
        action: Selector?
    ) {
        self.permittedTouchTypes = allowedTouchTypes
        super.init(target: target, action: action)
        self.allowedTouchTypes = allowedTouchTypes.map { NSNumber(value: $0.rawValue) }
        cancelsTouchesInView = true
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard activeTouch == nil,
              touches.count == 1,
              let touch = touches.first(where: { permittedTouchTypes.contains($0.type) }) else {
            state = .failed
            return
        }

        activeTouch = touch
        state = .began
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        if let allTouches = event.allTouches, allTouches.count > 1 {
            state = .cancelled
            return
        }
        state = .changed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        resetDrag()
        state = .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let activeTouch, touches.contains(activeTouch) else { return }
        resetDrag()
        state = .cancelled
    }

    override func reset() {
        resetDrag()
    }

    private func resetDrag() {
        activeTouch = nil
    }
}

// MARK: - PencilHoverGestureRecognizer

private enum PencilHoverPhase {
    case hovering  // pencil above screen, not touching
    case writing   // pencil is touching the screen
    case lifted    // pencil left hover range
}

/// UIHoverGestureRecognizer subclass that fires when Apple Pencil is hovering
/// above the screen. Hover events do NOT arrive through UITouch — they require
/// UIHoverGestureRecognizer (introduced in iOS 13, Pencil hover in iOS 16.1).
private final class PencilHoverGestureRecognizer: UIHoverGestureRecognizer {
    let onUpdate: (CGPoint, CGFloat, CGFloat, PencilHoverPhase) -> Void

    init(onUpdate: @escaping (CGPoint, CGFloat, CGFloat, PencilHoverPhase) -> Void) {
        self.onUpdate = onUpdate
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(handleHover(_:)))
        cancelsTouchesInView = false
        delaysTouchesBegan = false
    }

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        guard let view = recognizer.view else { return }
        let point = recognizer.location(in: view)
        let altitude = recognizer.altitudeAngle
        let azimuth = recognizer.azimuthAngle(in: view)
        switch recognizer.state {
        case .began, .changed:
            onUpdate(point, altitude, azimuth, .hovering)
        case .ended, .cancelled, .failed:
            onUpdate(point, altitude, azimuth, .lifted)
        default:
            break
        }
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

/// Passthrough gesture recognizer that detects Apple Pencil touching the screen
/// (writing state). Stays in .possible so PencilKit handles the actual drawing.
private final class PencilWriteGestureRecognizer: UIGestureRecognizer {
    let onUpdate: (CGPoint, CGFloat, CGFloat, PencilHoverPhase) -> Void

    init(onUpdate: @escaping (CGPoint, CGFloat, CGFloat, PencilHoverPhase) -> Void) {
        self.onUpdate = onUpdate
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        requiresExclusiveTouchType = false
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first(where: { $0.type == .pencil }), let view {
            onUpdate(touch.location(in: view), touch.altitudeAngle, touch.azimuthAngle(in: view), .writing)
        }
        state = .possible
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first(where: { $0.type == .pencil }), let view {
            onUpdate(touch.location(in: view), touch.altitudeAngle, touch.azimuthAngle(in: view), .writing)
        }
        state = .possible
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .possible
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = .possible
        super.touchesCancelled(touches, with: event)
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

private extension CanvasToolCommand.Action {
    var isInkTool: Bool {
        switch self {
        case .pen, .fountainPen, .marker:
            return true
        default:
            return false
        }
    }

    var isAllowedWithoutObjectAuthoring: Bool {
        switch self {
        case .idle, .pen, .fountainPen, .marker, .eraser, .geometry:
            return true
        case .select,
             .copySelection,
             .pasteSelection,
             .duplicateSelection,
             .deleteSelection,
             .extractSelectionAsImageSticker,
             .sendSelectionToNextSlide,
             .setExtractAction,
             .laser,
             .text,
             .cover:
            return false
        }
    }

    var diagnosticName: String {
        switch self {
        case .idle: return "idle"
        case .select: return "select"
        case .copySelection: return "copySelection"
        case .pasteSelection: return "pasteSelection"
        case .duplicateSelection: return "duplicateSelection"
        case .deleteSelection: return "deleteSelection"
        case .extractSelectionAsImageSticker: return "extractAsSticker"
        case .sendSelectionToNextSlide: return "sendToNextSlide"
        case .setExtractAction: return "setExtractAction"
        case .pen: return "pen"
        case .fountainPen: return "fountainPen"
        case .marker: return "marker"
        case .eraser(let mode, _): return "eraser(\(mode))"
        case .laser: return "laser"
        case .text: return "text"
        case .geometry(let shape, _, _, _, _, _, _): return "geometry(\(shape))"
        case .cover: return "cover"
        }
    }
}

/// Writes PKDrawing data that is in canvas coordinate space (as produced by
/// `onDrawingDataChange` or `TeacherInkDrawingSnapshot.drawingDataBase64`) to a
/// PKCanvas drawing file on disk, applying the canvas→storage coordinate transform.
///
/// This is the inverse of the transform applied in `PencilKitCanvasContainer.loadCanvasState`.
/// Call this to materialize a teacher ink snapshot into a student's local drawing file
/// before the canvas view loads so that the canvas reads the updated content.
public func writeTeacherInkSnapshotDataToFile(_ canvasCoordinateData: Data, url: URL) {
    guard let drawing = try? PKDrawing(data: canvasCoordinateData) else { return }
    let storageDrawing = drawing.transformed(using: PencilKitCanvasGeometry.canvasToStorageTransform)
    do {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try storageDrawing.dataRepresentation().write(to: url, options: .atomic)
    } catch {
        print("[Canvas] writeTeacherInkSnapshotDataToFile error: \(error)")
    }
}

#endif
