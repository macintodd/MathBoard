# GraphCalculator Status

## Product Goal

Build a native, Desmos-style teaching graph calculator for MathBoard. The calculator should let a teacher demonstrate the same keystrokes and visual outcomes students see when using Desmos in class.

Primary goal:

- If a student presses the same sequence of calculator keys in MathBoard and in Desmos, the visible expression row, graph behavior, numeric result, and error feedback should be close enough for classroom instruction.

Non-goals for now:

- Do not replace the existing TI-style Calculator.
- Do not depend on Desmos/WKWebView unless the project later explicitly chooses that route.
- Do not optimize for advanced CAS behavior before Algebra 1 / Algebra 2 teaching workflows are solid.

Architecture rules for future agents:

- Keep GraphCalculator-specific behavior isolated under `MathBoardCore/Sources/GraphCalculator` where practical.
- App integration is limited to GraphCalculator mounts and display context flags needed by presentation surfaces.
- Prefer extending the existing native `Calculator` engine/AST over adding a third-party evaluator unless a dependency clearly solves Desmos-like visual behavior, not just numeric evaluation.
- Update this file after each meaningful implementation pass.

Acceptance standard:

- The calculator must build.
- The in-app `graphCalc` menu item must remain usable.
- Expression rows must preserve what the student typed, even when invalid.
- Invalid rows should not crash or disappear; they should show row-level feedback.

## 2026-11-21 — Scroll sync, integer-point tapping, zoom, gridlines, neumorphic keyboard

**Files changed:** `GraphCalculatorView.swift`, `GraphCalculatorState.swift`, `GraphCalculatorRenderer.swift`, `MathInputKeyboardView.swift`

### 1. Equation list scroll mirroring fix
- **Problem:** Free-form drag-scroll of the equation list on iPad was not reflected on the secondary screen. Only programmatic scroll-to-selection was mirroring.
- **Fix:** Added `.scrollPosition(id:)` with a write-only binding (`get: { nil }`) to the equation list `ScrollView`. As the user scrolls, the binding's setter captures the newly-visible row ID and writes `state.equationListScrollTarget`. The external display's existing `onChange(of: state.equationListScrollTarget)` handler already triggers `proxy.scrollTo`, so it now follows free-form scroll as well as selection-driven scroll.
- **Files:** `GraphCalculatorView.swift`

### 2. Integer-coordinate curve point tapping
- **Previous behavior:** Any tap on the coordinate plane showed a readout point, even if the tap was not on a graphed curve.
- **New behavior:** A tap only shows a readout when it lands within tap tolerance of an integer-coordinate point that lies ON a graphed curve. Students discover points like (0, 0), (1, 1), (2, 4), (−2, 4) on a parabola by tapping the visible line.
- **Implementation:** `nearestIntegerPointOnCurve(at:size:)` scans all integer x values in the current window (up to 400 values), evaluates each plotted function at that x, and accepts the point only when `|y − round(y)| ≤ 0.05`. Screen-distance filtering uses the existing `interceptTapTolerance`. Accepted points are tagged `.plottedPoint` and rendered by the existing glowing-dot path.
- **Guard:** When no qualifying integer point is within tap range, the selection is cleared (same behavior as a miss on other readout kinds).
- **Files:** `GraphCalculatorView.swift`

### 3. Zoom speed increase
- **Change:** Pinch zoom magnification damping exponent raised from `0.38` → `0.65`. Higher value = less damping = faster zoom per gesture. The `pow(magnification, exponent)` formula means values closer to 1.0 produce near-linear zoom.
- **Files:** `GraphCalculatorView.swift`

### 4. Gridline slider ranges and defaults
- **Opacity slider:** Range raised to `0.05…1.0` (was capped at `0.75`). Display format changed to percent (e.g. `70%`).
- **Thickness slider:** Maximum raised from `4` → `8`.
- **Default opacity:** `GraphCalculatorState.gridlineOpacity` raised from `0.24` → `0.70` so gridlines are visibly dark by default.
- **Renderer caps:** Major and minor opacity caps raised from `0.80` → `1.0`. Minor-line ratio changed from `0.42` → `0.55` of major opacity (lighter minor lines still, but less extreme).
- **Root cause of "grey gridlines":** The 0.24 default made black look light grey, and the 0.80 renderer cap meant the top 25% of the slider range had no visible effect. Both fixed.
- **Files:** `GraphCalculatorView.swift`, `GraphCalculatorState.swift`, `GraphCalculatorRenderer.swift`

### 5. Neumorphic keyboard button style
- **Style change:** Keyboard buttons now use a neumorphic raised look — white top-left shadow (highlight) + dark bottom-right shadow (depth) on a surface color that matches the keyboard background. No stroke border. Corner radius 12pt.
- **Press feedback:** Both shadows flatten and button scales to 0.97× on press to simulate a physical key press down. `easeOut(duration: 0.08)` spring-back on release.
- **Font:** Changed from SF Pro to Gill Sans (`"GillSans"` regular / `"GillSans-SemiBold"`). Gill Sans has a printed double-story "a" that students recognize as a letter, unlike SF Pro's single-story "a". SF Symbol glyphs (Return key icon) still use `.system` font.
- **Theme tones:** All key fills use tightly-grouped grey tones (`0.878–0.930` brightness) so fills stay close to the keyboard surface color — the prerequisite for neumorphic shadows to read as raised rather than floating. Blue `returnKey` color unchanged.
- **Emphasized keys:** `returnKey` style skips the white highlight shadow (the dark background contrast provides enough depth) and uses a reduced dark shadow.
- **Files:** `MathInputKeyboardView.swift`

Verification notes (2026-11-21):
- Xcode live diagnostics passed for `GraphCalculatorView.swift` and `GraphCalculatorRenderer.swift` (pre-existing iOS 26 UIScreen deprecation warning, unrelated to these changes).
- Full project build passed.
- Tested on iPad: equation list scroll mirrors to external display, zoom is noticeably faster, gridlines appear dark by default, keyboard buttons show neumorphic raised appearance with Gill Sans lettering.

## 2026-11-13 — Desmos-parity improvements (5 areas)

**Files changed:** `GraphCalculatorExpressionResolver.swift`, `GraphCalculatorView.swift`, `GraphCalculatorState.swift`

### 1. External display graph window reset (bug fix)
- **Root cause:** The external display creates its own `GraphCalculatorView` instance with its own `@State private var didApplyInitialWindow = false`. When the external display's graph canvas appeared, `applyInitialGraphWindowIfNeeded` fired and overwrote `state.graphWindow` (shared state) with the TV's canvas dimensions, resetting any pan/zoom the teacher had set on the iPad. This made equations and graph content appear to "jump" or disappear on the secondary screen.
- **Fix:** Added `guard !isExternalDisplay else { return }` in `applyInitialGraphWindowIfNeeded`. The external display is read-only and must never reset the shared graph window.
- **Files:** `GraphCalculatorView.swift`

### 2. Implicit multiplication — two missing cases
Desmos handles these two forms that the resolver was missing:
- **`(x+1)2` → `(x+1)*2`** — close-paren before a digit. Added `else if cur == ")" && next.isNumber`.
- **`x(x+1)` → `x*(x+1)`** — standalone single-letter variable before open-paren. Added `else if cur.isLetter && (i == 0 || !chars[i - 1].isLetter) && next == "("`. This is safe because `normalizeImplicitVariableProducts` has already run, so multi-char function names (sin, cos…) have their last letter preceded by another letter and are excluded from this rule.
- **Files:** `GraphCalculatorExpressionResolver.swift`

### 3. Reserved function identifier fix (critical)
Several functions available in the Calculator engine were absent from `reservedFunctionIdentifiers` in the resolver. This caused them to be split letter-by-letter by `normalizeImplicitVariableProducts` — e.g. `sec(x)` → `s*e*c*(x)` — making them unusable. Functions were also already in the `funcs` menu but silently broken.
- **Added:** `sec`, `csc`, `cot`, `cbrt`, `root`, `sign`, `floor`, `ceil`, `ceiling`, `round`, `mod`, `remainder`, `gcd`, `lcm`
- **Files:** `GraphCalculatorExpressionResolver.swift`

### 4. Axis stroke width — increased maximum range
- **Change:** Axis stroke width slider max raised from `5` → `10`. Gridline thickness slider max raised from `3` → `4`. Both settings panels updated.
- **Files:** `GraphCalculatorView.swift`

### 5. Funcs menu additions and visual polish
- **Basic:** Added `∛` (`cbrt`) and `sign(`. Removed redundant `min`/`max` (still in Stats).
- **Trig:** Added `cot(`. Reorganized to `sin, cos, tan, sin⁻¹, cos⁻¹, tan⁻¹, cot, sec` (8 items, 2 clean rows of 4).
- **Stats:** Replaced `point`/duplicate-min/max with `gcd(`, `lcm(` for a clean 8-item grid.
- **Algebra:** Replaced verbose `cubic`/`vertex` overload with `sinusoid` (`y=a*sin(bx+c)+d`) and `rational` (`y=a/x`) templates; `expo` corrected to `y=a*b^x`.
- **Toolbar:** Removed non-functional undo/redo placeholder buttons — they did nothing and added visual clutter.
- **Defaults:** `isHandDrawnStyle` changed from `true` → `false` (clean crisp lines by default, matching Desmos; teacher can enable pen & paper in gear settings). Default `axisStrokeWidth` increased from `1.4` → `2.0` for better classroom visibility.
- **Files:** `GraphCalculatorView.swift`, `GraphCalculatorState.swift`

## 2026-10-01 Numerator editing + cursor blink fixes

**Files changed:** `GraphCalculatorView.swift`

### Cursor blinking
Added `@State private var cursorBlink: Bool = true` to `GraphCalculatorView`. A `.task` in the view body toggles it every 530 ms. All four cursor `Rectangle` instances (inline expression, post-fraction, and both fraction-part placeholders/splits) now carry `.opacity(cursorBlink ? 1 : 0)` so they blink in sync.

### Numerator `+` / `−` auto-wrap
Root cause: `+` and `−` are `isFractionBoundaryOperator` characters, so typing either while the cursor was inside a bare (non-parenthesized) numerator like `3x/` caused the parser to re-tokenize the expression as `3x` (text) + empty-numerator fraction. The first term visually "escaped" the fraction box.

Fix (in `insert(_:)`): after the existing denominator auto-wrap check, a second `else if` now checks whether the cursor is inside an un-parenthesized numerator (cursor is in `numeratorRange.lowerBound...slashOffset` **and** `characters[slashOffset - 1] != ")"`). When it matches:
1. Wraps the numerator source characters in `()` — builds `newExpr` as `prefix(numStart) + "(" + chars[numStart..<slashIdx] + ")" + suffix(from: slashIdx)`.
2. Advances `cursorOffset` by 1 (for the inserted `(`).
3. Then calls `state.insert(text)` to place the `+`/`−` inside the parens.

Result: typing `3x` into the numerator and then `+` produces `(3x+)/`, leaving the cursor inside the numerator for the rest of the term. Arrow-right exits to the denominator (existing behavior). Already-paren-wrapped numerators (the `()/()` template or after a prior auto-wrap) are skipped by the `!= ")"` guard and accept the operator directly.

## 2026-09-15 Non-Square Graph Canvas (Desmos Layout)

Completed:

- **Full-width non-square canvas**: The docked graph canvas now fills the full panel width instead of being forced square. Previously, `graphCanvas(keepsSquarePlot: true)` computed `plotSize = CGSize(min(width,height), min(width,height))`, which made the canvas as narrow as it was tall (320×320 instead of 440×320). Changed to `graphCanvas(keepsSquarePlot: false)` so `plotSize = proxy.size` — the canvas fills all available width and the shorter panel height.
- **Aspect-ratio-aware default window**: Added `graphWindowFitting(_ size: CGSize) -> GraphWindow` that sets x ±10 (like Desmos) and computes y range as `±10 × (height / width)`. For a 440×300pt canvas this gives roughly ±6.8 on y, producing square gridlines in a wider-than-tall graph — matching Desmos's default view.
- **Window set from actual canvas size**: Moved `applyInitialGraphWindowIfNeeded` call from the outer `GeometryReader.onAppear` (where size was `400×400`) into `graphCanvas.onAppear` where the real `plotSize` is known. The function now takes `for size: CGSize` and uses `graphWindowFitting`.
- **Aspect-ratio-aware home/reset button**: Added `resetGraphWindow()` helper in `GraphCalculatorView` that calls `graphWindowFitting(currentGraphPlotSize)`. The docked home button now uses `(onHome ?? resetGraphWindow)()` instead of `state.resetWindow()`, so pressing home in the docked calculator restores a proportional Desmos-like window rather than a square one.
- **Detached graph reset unchanged**: `GraphCalculatorState.resetWindow()` is now restored to `graphWindow = .default` (±10×±10, square). The detached home button still calls `squareDetachedGraphWindow` which resizes the panel to be square before resetting, so the detached reset remains correct.
- `GraphWindow.default` (±10×±10) left unchanged — it is shared with the TI-84 calculator.
- **Zero-size guard fix**: SwiftUI's `GeometryReader` sometimes reports `(0, 0)` on the first layout pass before `onAppear` fires. Added `size.width > 0` guard in `applyInitialGraphWindowIfNeeded(for:)` so it never latches `didApplyInitialWindow = true` with a zero-size input (which would fall back to the square ±10×±10 window). Also added a call in `onChange(of: plotSize)` so the window is set on the first valid non-zero size even if `onAppear` fired early. The home button (`resetGraphWindow`) reads `currentGraphPlotSize` which is also updated by both `onAppear` and `onChange`.
- **Renderer: unified grid step**: `GraphCalculatorRenderer.drawGrid` previously computed an independent `niceStep` for each axis using that axis's canvas dimension as the target count. On a 440×320 canvas with the correct ±10×±7.27 window, y's `targetCount` of 2 caused `niceStep(14.54, 2)` → step 10, which had zero complete intervals in the visible y-range. Changed to derive one shared `majorStep` from the x-axis (`niceStep(window.width, width/120)`) and apply it to both axes. With window ±10×±7.27 this gives step 5 for both, producing cells of 110×110pt (square). ✓
- **graphWindowFitting fallback**: Updated to use 440×`preferredDockedGraphHeight` as the fallback dimensions when the canvas size hasn't been properly reported (e.g., `currentGraphPlotSize` still at default `400×400`). This ensures the home button always produces a proportional, square-gridline window even before the GeometryReader has reported its real size.
- **Graph settings → popover**: Removed `graphSettingsPanel` from the `entryPanel` expression-list override. The gear button now shows the settings in a `.popover(arrowEdge: .bottom)` floating window (width 300pt) so teachers can adjust settings while watching the graph update in place. The expression list remains always visible behind the popover.
- Xcode live diagnostics clean on `GraphCalculatorView.swift` and `GraphCalculatorState.swift` (one pre-existing iOS 26 UIScreen deprecation warning, unrelated).

## 2026-09-15 Graph Panel Height & Default Window (superseded above)

Completed:

- **Shorter graph panel**: Reduced `preferredDockedGraphHeight` from 440 → 320 in `GraphCalculatorView`. The docked calculator's graph section is now ~120pt shorter, making the overall calculator less tall on screen.

## 2026-09-15 Implicit Multiplication Fix & Font Polish

Completed:

- **Bug fix — `f(x)=(x-2)(x+5)^4(x+7)` graphed incorrectly**: The `CalculatorEngine` was seeing `^4((x)+7)` and treating `4*((x)+7)` as the entire exponent, so the `(x+7)` factor had no visible effect on the curve (no zero at x=−7). Fixed by adding `insertImplicitMultiplication()` to `GraphCalculatorExpressionResolver` — this inserts explicit `*` between a digit and `(`, and between `)` and `(`, so the pipeline now produces `^4*((x)+7)` before handing the expression to the engine. The exponent is unambiguously `4`; the trailing factor multiplies normally.
- **Scope of fix**: `insertImplicitMultiplication` runs as the final step in the normalization pipeline for curve/relation plots, scalar variable bodies, and function-definition bodies. Cases handled: digit→`(` and `)→(`. This resolves the stated regression and also makes all similar polynomial-product forms (e.g. `2(x+3)`, `(x-1)(x+2)`) unambiguous for the engine.
- **Font — keyboard keys**: Removed `.design: .serif` from key-label fonts in `MathInputKeyboardView` and `GraphCalculatorView`. Keys now use the default SF Pro sans-serif, matching Desmos's clean key style. Math expression rows in the list retain Latin Modern (via SwiftUIMath) and the serif fallback, both of which are already Desmos-like.
- **Font — coordinate bubbles**: Removed `.design: .rounded` from the intercept/intersection label bubble font in `GraphCalculatorRenderer`. Bubbles now use plain `.semibold` SF Pro, matching Desmos's clean coordinate callouts.
- Xcode live diagnostics passed for all four changed files (resolver, renderer, keyboard view, calculator view).

## 2026-09-15 Desmos-style Result Annotation

Completed:

- **No result for trivial literals**: Typing `3` alone no longer shows `3 = 3`. `shouldShowResultAnnotation` suppresses the annotation when the expression is a plain numeric literal (`Double(trimmed) != nil`) or when it contains `=` (scalar definitions like `a = 5` already show their value). Matches Desmos behavior.
- **Result below-right**: For non-trivial scalar results (e.g., `3 · 4 = 12`, `abs(−3) = 3`, `f(2) = 7`), the `= value` annotation now appears in small right-aligned green text **below the delete (×) button**, inside a VStack that replaces the standalone delete button. The expression list remains clean; only the right gutter shows the result.
- **Row height increase**: Rows with a result annotation use `baseRowHeight = 68` instead of `50` to accommodate the annotation without clipping.
- **Fraction inline unchanged**: When the user toggles the fraction-display button, the stacked-fraction result continues to appear inline (within `numericExpressionLine`), since that's a deliberate visual transformation. The annotation is suppressed for those rows.
- **Removed inline `= value`**: Eliminated the inline serif `= value` from both the expression-list `else` branch and from `numericExpressionLine`'s decimal-result path. Only `= fraction` (explicit toggle) remains inline.
- Xcode live diagnostics clean (one pre-existing UIScreen deprecation warning).

## 2026-09-15 Interactive Graph Enhancements

Completed:

- **Result annotation font size**: The `= value` annotation that appears below the delete button on calculated rows now uses `.system(size: 20, weight: .semibold, design: .serif)`, matching the 20pt serif font used for expression text in the same row. Previously hardcoded at 12pt. `minimumScaleFactor` reduced to 0.55 to allow scaling in the 44pt-wide column.
- **Tap-to-unhighlight**: Second tap on an already-highlighted point (x-intercept, y-intercept, intersection, or local extremum) now removes it. `appendSelectedGraphReadout` was changed from a guard/return pattern to a `firstIndex(where:)` toggle: if the tapped point matches an existing selected point (same kind, same expression, within `1e-6 × windowSize` separation), it is removed; otherwise it is appended.
- **Graph photo accuracy**: `captureGraphSnapshot` was computing `side = min(width, height)` and rendering a square snapshot even though the live canvas is non-square. Changed to use `currentGraphPlotSize.width` × `currentGraphPlotSize.height` directly, so the exported photo matches the aspect ratio and pixel dimensions of the visible canvas. The snapshot renderer uses the same `state.graphWindow` as the live view, and the unified grid step fix already applied to the renderer ensures gridlines in the photo match the screen.
- **Local max/min highlighting**: Tapping near a local or absolute maximum/minimum on a graphed curve highlights it with the same glowing-dot + coordinate label style as intercepts.
  - Added `.localMax` and `.localMin` cases to `GraphCalculatorPointReadout.Kind` in `GraphCalculatorState.swift`.
  - Added `localMax` (orange-red) and `localMin` (sky blue) colors to `GraphHighlightPalette` in `GraphCalculatorRenderer.swift`. Updated `color(for:)` and `labelColor(for:)` switches.
  - Added `localExtrema(of:in:variableValues:)`: samples 600 points, computes a numerical first derivative via central finite difference (h = width × 1e-5), finds sign changes in the derivative, then bisects to the precise extremum x using `bisectDerivative`. Duplicates within `width × 1e-3` are suppressed.
  - Added `bisectDerivative(x0:x1:derivative:)`: 40-iteration bisection on the derivative sign (analogous to `bisectRoot`).
  - Added `appendExtremum(_:to:window:)`: deduplication helper.
  - Added `localExtremaReadouts(forExpressionIndex:kind:)`: used by `refreshSelectedInterceptReadout` to recompute extrema after window pan/zoom.
  - `nearestGraphReadout` now calls `localExtrema` for each explicit curve and passes `.localMax`/`.localMin` to `consider`. `handleGraphTap`'s `including` set updated to include both new kinds.
  - `refreshSelectedInterceptReadout` handles `.localMax`/`.localMin` via the new `localExtremaReadouts` helper.
  - All existing switches on `Kind` updated to handle the two new cases (both `axisReadouts` switches, both renderer palette switches).
- Build clean.

Known remaining gaps (Algebra 2 / Pre-Calc priority order):

- Piecewise functions `{x>0: x, x<0: -x}` — not parsed.
- `nthroot(n, x)` / `x^(1/n)` displays correctly but no dedicated nth-root key.
- Implicit multiplication: letter→`(` is not yet normalized (e.g. `a(x+1)` where `a` is a slider). Low risk since user-defined single-letter functions are already expanded before this stage, but worth hardening.
- Second-row fraction display for results (fractions) could more closely mirror Desmos stacked display.

## 2026-09-02 Graph Snapshot Handler Ownership Repair

Completed:

- Fixed a likely regression where the graph calculator camera button could be enabled but fail to insert a graph photo onto the canvas.
- Root cause: `LessonDetailView` intentionally passes `GraphCalculatorView` a stable forwarding closure so the camera button is not greyed out, but the underlying shared `DisplayBroker.graphSnapshotHandler` could still be cleared by an older `PresentingCanvasView.onDisappear` during canvas/view churn.
- `DisplayBroker` now registers the graph snapshot handler with an owner ID and only unregisters it when the same owner disappears, preventing stale canvas views from clearing the current insertion handler.
- Graph snapshot insertion now also activates Select after issuing the image insertion command, matching the normal photo/import/widget-image insertion path so the inserted graph photo is immediately selectable.
- Xcode live diagnostics passed for `DisplayBroker.swift`, `PresentingCanvasView.swift`, and `LessonDetailView.swift`.

## 2026-09-02 External Detached-Graph Equation Overlay Fix

Completed:

- Fixed the second-display detached graph equation overlay clipping math text so expressions such as `y=x^3` could appear as only the exponent on the mirrored/presented screen.
- Root cause: the iPad overlay used `GraphCalculatorMathDisplay`, which forces SwiftUIMath to its intrinsic horizontal size. That works locally, but the external-display graph calculator is framed, offset, scaled, and crop-aware, making the intrinsic math view vulnerable to clipping inside the small white equation legend.
- The external-display overlay now renders the same expression display string with plain serif `Text`, single-line scaling, and the row color. The iPad overlay and graph-photo export still use the math-rendered version.
- Full Xcode build passed after the change.

## 2026-08-29 Snapshot Handler Repair

Completed:

- Fixed the Desmos-style graph calculator photo button being greyed out in lesson presentation by passing `GraphCalculatorView` a stable forwarding snapshot closure from `LessonDetailView`.
- Root cause: the view was receiving the current optional `DisplayBroker.graphSnapshotHandler` value directly. If the calculator overlay was constructed while the presenting canvas had not registered its handler yet, `onGraphSnapshot` stayed nil and the camera control disabled itself.
- The forwarding closure now looks up the latest broker snapshot handler at tap time, preserving the existing `PresentingCanvasView.insertGraphSnapshot` image insertion path.
- Full Xcode build passed after the change.

## 2026-07-14 Sectioned Calculator Layout Pass

Completed:

- Added explicit graph/equations/keyboard section state with attached, detached, and hidden placement.
- Added a home-base model with greater-than-50-percent overlap detection and outside-home history tracking so deliberate ejects do not immediately reconnect.
- Graph eject now keeps the equation/keyboard stack in the calculator home area and places the graph inward toward the canvas center.
- Added standalone equation and keyboard panels with their own headers, drag gestures, resize handles, and section controls.
- Added keyboard display modes for hidden, iPad-only, and iPad-plus-secondary behavior; the external display graph calculator mount now identifies itself as external.
- Full project build passed after this pass.

Keyboard refinement pass:

- Changed the toolbar keyboard control from collapse/hide behavior to detach-keyboard behavior.
- Detached keyboard now renders as its own resizable window even when the graph remains attached.
- The main calculator only reserves keypad space when the keyboard section is attached.
- Detached keyboard keeps two visible states: iPad plus secondary display, or iPad only.
- Detached keyboard header now includes a close action that hides the keyboard completely on both displays.

Drag smoothing pass:

- Detached equation and keyboard windows now use local live offsets while dragging and commit their model positions only when the drag ends.
- This avoids refreshing the whole observed calculator state on every drag tick, reducing visible jitter while preserving home-base snap checks.

Section close/connect pass:

- Detached graph, equations, and keyboard sections now expose a red close button that removes that section from view.
- Section buttons are source-aware: pressing a section button in a window brings only that requested section to the caller and snaps it adjacent to that window.
- The graph window no longer shows a graph button; it can request equations or keyboard and can be closed.
- If all sections are closed, the calculator leaves the canvas and must be reopened from the app menu, which restores the home-base starting state.
- Home-base drag reconnect is pairwise: the dragged section connects only to a visible section currently more than half inside home base, and does not pull in a third section outside home base.

Linked section drag pass:

- Added explicit adjacent section links so icons can represent which neighboring section is physically linked.
- Whole-calculator form starts as graph-to-equations and equations-to-keyboard links only.
- Pressing an unlinked adjacent section icon calls that section over and creates the appropriate pairwise link; pressing either side of a linked neighbor icon removes that same shared link.
- Lit icons now indicate direct adjacency, not drag ownership: graph lights `f(x)`, equations lights graph and keyboard, and the attached keyboard keeps its original visual form.
- Dragging any detached section now moves the connected component formed by the active adjacent links; disconnected sections remain independent.
- Home-base snaps now create only the appropriate adjacent pairwise link and prune stale links to sections outside home base.

Whole-calculator start configuration pass:

- Removed the red graph eject button from the initial whole-calculator graph face.
- Removed the old reconnect/down-arrow toolbar button from the whole-calculator toolbar.
- The graph title bar now shows only the connected `f(x)` indicator before Save.
- The equation toolbar now shows connected graph and keyboard indicators.
- The bottom toolbar keyboard control reflects linked keyboard state in blue while still detaching the keyboard when pressed.
- The home/reset toolbar button is now blue in the initial whole-calculator configuration.

Function/keyboard controller correction:

- Disconnecting graph from equations now leaves equations and keyboard in the original combined controller window instead of splitting them into standalone panels.
- The combined function/keyboard controller remains the equation section geometry for calls, snaps, home-base checks, and graph reconnection while keyboard is still attached.
- The graph header only exposes the `f(x)` adjacency control; graph no longer offers a non-adjacent keyboard control.
- The combined controller now has a bottom-corner resize grip that expands the function-cell area while preserving the attached keyboard below it.
- Called sections resize their width to the caller before snapping into the connected group.

Detached graph drag smoothing:

- Detached graph dragging no longer live-offsets the expensive graph canvas; a lightweight snapshot proxy follows the drag and the real graph commits once at gesture end.
- Home-base history writes during drag are idempotent so they do not repeatedly invalidate observed state while the graph is already marked as having left home base.

Home-base full restore rule:

- When graph, equations, and keyboard are all visible in home base with both adjacent links active, the calculator now restores to the original single-window docked form.
- The rule applies after either button-driven calls or drag-driven home-base regrouping.
- An attached keyboard inside the combined function/keyboard controller counts as being in home base with the equation section.

Function/keyboard composite refinement:

- The detached function/keyboard controller now renders as a composite only when the equations-to-keyboard link is active.
- Removed the extra connection strip from the function/keyboard composite; graph and keyboard connection controls remain on the existing toolbar.
- The toolbar keyboard control is now a plain keyboard link toggle, not a keyboard visibility button.
- The graph home/reset control now lives in the graph overlay in both docked and detached graph states, and was removed from the function toolbar.
- Reconnecting keyboard to equations now forms the combined function/keyboard controller at the caller position instead of leaving a linked standalone keyboard window.
- Standalone keyboard headers now include an `f(x)` button so the keypad can call the function window into a composite function/keypad controller.
- When the keypad calls the function window, the composite controller adopts the keypad width and preserves that width.
- The composite function/keypad corner grip now resizes the combined controller width as well as the visible function-cell area.
- Dragging the function/keypad composite back into home base no longer pulls the graph window back automatically.
- If the function/keypad composite is in home base, pressing its graph button explicitly calls the graph back and restores the original full composite calculator.
- Returning the function/keypad composite to home base now prunes any stale graph-to-functions link when the graph itself is outside home base, preventing the graph from being pulled back implicitly.
- The standalone keypad secondary-display button now remains visible in both display modes, using a stable monitor icon that turns green when the keypad is shown on both iPad and secondary display and plain black when iPad-only.

Known follow-up:

- Calculator home edge is currently state-driven and defaults to the right edge; parent tool-palette edge wiring is still needed to automatically choose the opposite edge.
- Manual iPad/secondary-display interaction testing is still needed for every detached-section combination.

## 2026-07-06

Created an isolated `GraphCalculator` package target and product under `MathBoardCore/Sources/GraphCalculator`.

Continuation pass in progress:

- Working through the parity list systematically.
- Current focus is making expression rows behave more like Desmos before adding deeper graphing features.
- Status will be updated after each completed implementation step so another agent can continue without reverse-engineering the intent.
- Completed dynamic expression-row behavior:
  - expression list now scrolls vertically,
  - row count grows beyond three rows,
  - a blank next row is always available for entry,
  - left/right keypad arrows move row focus,
  - row delete removes the row while preserving at least one editable row.
- Completed first-pass math-style row display:
  - row display now renders parser text in a more classroom-friendly form for powers, roots, inequalities, multiplication, division, and pi,
  - formatting is visual-only; stored expressions remain plain text for the native parser.
- Completed first-pass relation plotting:
  - `y=...` rows are treated as explicit curve rows,
  - `y<...`, `y<=...`, `y>...`, and `y>=...` rows shade above/below the boundary,
  - strict inequalities use a dashed boundary,
  - reversed forms such as `x+1<y` are interpreted as y-relations,
  - `x=constant` draws a vertical line.
- Completed first-pass editable cursor behavior:
  - state now tracks a cursor offset for the selected expression row,
  - keypad insertion and delete occur at the cursor,
  - selected row renders a visible blue cursor,
  - left/right keypad arrows move the cursor inside the active expression.
- Completed first-pass table support:
  - toolbar has a table toggle,
  - table panel shows x/y values for the selected y-function or y-relation,
  - current table evaluates at x values `-2`, `-1`, `0`, `1`, and `2`,
  - vertical-line rows show a clear "Select a y-function" placeholder instead of failing.
- Completed first-pass slider support:
  - expressions are scanned for simple single-letter classroom variables such as `m`, `b`, `a`, and `c`,
  - compact sliders appear below the expression/table panel when those variables are present,
  - slider values feed graph rendering, table evaluation, and scalar display evaluation,
  - common implicit products like `mx+b` are normalized internally to `m*x+b` while preserving the typed row.
- Completed first-pass `funcs` keypad behavior:
  - `funcs` opens a touch panel in the expression area instead of adding row-navigation controls,
  - panel inserts common Desmos-style functions at the active row cursor: `sin(`, `cos(`, `tan(`, `log(`, `ln(`, `sqrt(`, `abs(`, and `pi`,
  - selecting a function closes the panel and preserves normal row-tap editing.
- Completed improved visual-token pass:
  - exponent display now handles multi-digit, signed, and parenthesized exponents such as `x^10`, `x^-1`, and `x^(2+1)`,
  - `theta` displays as `θ`,
  - keypad comma key was replaced with an `a/b` template key that inserts `()/()` for quick fraction-style entry.
- Completed broader x-relation plotting:
  - `x=...`, `x<...`, `x<=...`, `x>...`, and `x>=...` use a dedicated x-relation plot type,
  - x-inequalities shade left or right of the vertical boundary,
  - strict x-inequalities use dashed boundaries,
  - reversed forms such as `3<x` are interpreted correctly.
- Completed editable table x-values:
  - table x-values are stored in `GraphCalculatorState`,
  - teacher can add a new x-row with the table plus button,
  - each x-value has touch minus/plus controls for stepping by 1,
  - table rows can be removed while preserving at least one x-row,
  - y-values recalculate from the selected expression using slider values.
- Completed Desmos-style add menu and data-set table pass:
  - toolbar plus now opens an add menu instead of immediately adding a function row,
  - add menu can create a function row, data table, or folder placeholder,
  - data tables default to `x_1` and `x_2` and display as `x₁` and `x₂`,
  - data tables support up to four columns total: one input column and three output columns,
  - data-table numeric cells are editable,
  - graph renders ordered-pair points using column 1 as input and each remaining column as output.
- Completed richer `funcs` library pass:
  - function menu now has Basic, Trig, Stats, and Algebra 2 groups,
  - each group exposes eight touch items,
  - Stats table item creates a data table,
  - Algebra 2 templates include line, quadratic, cubic, vertex, exponential, root, log-base, and piece starter entries.
- Confirmed Desmos-style row selection rule:
  - row selection remains touch-driven,
  - no explicit up/down row controls were added,
  - keypad arrows remain cursor controls inside the active expression.
- Completed improved fraction-display pass:
  - `()/()` displays as `□⁄□`,
  - typed fractions such as `1/2` display with a fraction slash as `1⁄2`,
  - expression storage remains parser-friendly plain text.
- Completed direct numeric editing for compact value-table x-values:
  - compact value table x-cells are now editable text fields,
  - plus/minus stepping remains available.
- Completed data-table editing polish pass:
  - data-set table rows can be deleted,
  - data-table headers display subscripted trailing numbers such as `x₁₂`,
  - output columns already graph with distinct palette colors.
- Completed graph detach/controller split pass:
  - graph eject now separates the graph into its own draggable/resizable graph window,
  - the equations, expression panels, toolbar, and keypad become a separate draggable controller surface,
  - docking the graph returns to the single connected calculator layout,
  - graph size is preserved while detached instead of being reset on every eject.
- Completed graph/window drag fix pass:
  - the connected graphCalc calculator can now be dragged as one unit from its top bar,
  - detached graph and detached equations/keypad controller dragging now use their top bars so movement works in both x and y directions without fighting graph panning or row editing,
  - detached graph resize grip now takes priority over window dragging and resizes width and height together from the bottom-right corner.
- Completed app-mount drag-space fix:
  - `PresentingCanvasView` now mounts `GraphCalculatorView` as a full-canvas overlay instead of a `460 x 820` local frame,
  - this gives the connected calculator, detached graph, and detached controller the full canvas bounds for x/y dragging,
  - the visible calculator panel keeps its own internal size; only the overlay drag coordinate space changed.
- Completed drag-performance refinement:
  - connected calculator, detached graph, detached controller, and detached graph resize now use transient local view state during live drags,
  - `GraphCalculatorState` position/size values are committed only when the gesture ends,
  - live drag updates explicitly disable implicit animation to reduce jitter and finger lag.
- Completed second drag-performance refinement:
  - live panel movement now changes transient `.offset` transforms instead of changing `.position` layout values on every drag tick,
  - connected calculator, detached graph, and detached controller are composited so child views and shadows move as one rendered surface.
- Completed lightweight drag-proxy pass:
  - connected calculator, detached graph, and detached controller now dim the expensive live panel during drag,
  - a lightweight proxy view follows the finger during the live gesture,
  - the real panel commits to the proxy's final center when the drag ends.
- Completed external-display mirror pass:
  - `DisplayBroker` now owns shared graphCalc visibility and `GraphCalculatorState`,
  - `PresentingCanvasView` renders the iPad graphCalc from broker state,
  - `ExternalCanvasView` renders a non-interactive, scaled graphCalc overlay from the same broker state,
  - TV rendering uses the iPad canvas reference size so detached graph/controller positions match the teacher screen instead of being recomputed in TV-only coordinates.
- Completed Present-mode TV alignment fix:
  - external graphCalc overlay now uses the full iPad reference rect in Mirror mode,
  - in Present mode it uses the same centered 16:9 viewfinder rect that the red bounds show on the iPad,
  - the TV transform subtracts the viewfinder origin before scaling so graphCalc aligns with the visible present area like handwriting does.
- Completed TV edge-safe graphCalc adjustment:
  - external graphCalc scaling now uses a small safe reference inset so a calculator pushed flush to the iPad's right edge is not clipped by the TV frame,
  - this is TV-only and does not change iPad dragging/clamping behavior.
- Completed graph control relocation pass:
  - graph eject moved from the graph zoom stack to a red control in the lower-right corner of the graph,
  - the toolbar's former table button now hides/shows the keypad,
  - the toolbar's former hide-keypad button now reconnects a detached graph,
  - the old toolbar table toggle was removed because data tables are now added from the plus menu.
- Completed expression graph-style control pass:
  - expression graph color dots now live inside the row-number cell,
  - long-pressing a row color dot opens a style popover,
  - style popover includes a rainbow hue slider with labeled color stops,
  - style popover includes a stepped line-width slider from thin to classroom-bold,
  - graph rendering now uses each expression row's custom hue and line width when set.
- Completed expression style polish pass:
  - expression row numbers were removed because they are not needed for this teaching workflow,
  - larger color circles now fill the left row cell,
  - color-stop labels are touchable and snap the hue slider to Red, Green, Blue, or Indigo,
  - line-width labels are touchable and snap to Thin, Medium, or Bold,
  - maximum bold line width increased by 50% for stronger TV visibility.
- Completed keypad alignment and zoom-limit pass:
  - keypad columns now use shared fixed metrics so the left white key block and right keypad block align row-to-row,
  - wide keys now span exactly two normal key columns,
  - fraction key now uses a stacked fraction glyph instead of `a/b`,
  - `ABC` label uses a smaller font,
  - keys now use a skeuomorphic pressed keycap style,
  - GraphCalculator zoom is clamped to reasonable min/max spans without changing the shared TI calculator graph geometry.
- Completed alphabet/special keypad pass:
  - `ABC` now switches from the number keypad to an alphabet keypad,
  - alphabet keypad includes curly braces, factorial, underscore, comma, cursor movement, delete, and stacked fraction,
  - `123` returns to the number keypad,
  - number keypad fraction key was replaced with comma for ordered-pair entry.
- Completed defensive cursor-index crash guard:
  - expression insert/delete now clamp stale cursor offsets before indexing strings,
  - selected-row display splitting now uses a safe fallback index,
  - this targets the `String index is out of bounds` crash seen while testing keyboard/fraction entry.
- Completed function-notation keypad and resolver pass:
  - `f(x)` key keeps normal tap insertion of `f(`,
  - long-press menu on `f(x)` can insert `g(` or `h(`,
  - valid function definitions use one-letter names and one-letter input variables, such as `k(h)=h^2+a`,
  - function definitions graph over `x` regardless of their named input variable, so `g(k)=5k` plots like `g(x)=5x`,
  - defined functions can reference earlier/later defined functions, so `h(t)=g(t)+4` resolves through `g`,
  - function names are reserved and cannot be reused as input variables in other function definitions,
  - `y(...)` is rejected with a row-level error because `y` is reserved for graph relations,
  - slider scanning ignores defined function names, function-call names, and function-definition input variables,
  - adjacent implicit products such as `ah` and `mx` still create sliders for free non-input variables.
- Completed slider-default initialization pass:
  - newly detected slider variables now default to `0` before graph evaluation,
  - graph rendering, table evaluation, and resolved expression rows now use a zero-filled slider dictionary instead of raw missing slider values,
  - this fixes rows such as `h(m)=3m+b` disappearing after `+b` is typed and before the `b` slider is touched.
- Completed first-pass slider decision workflow:
  - new free variables in graphable rows now prompt with a yes/no choice before becoming sliders,
  - choosing yes creates an inline slider directly under the equation row that introduced the variable,
  - choosing no leaves the variable unresolved, prevents that row from graphing, and marks the row color cell with a red X,
  - scalar definition rows such as `k=5` now define variables for other rows and do not graph as horizontal curves,
  - previously unresolved rows such as `g(h)=5h+k` graph again once `k` is later defined or approved as a slider.
- Completed slider prompt scope and endpoint pass:
  - plain incomplete entries such as `p` or `p(v` no longer trigger the slider prompt,
  - slider prompts are limited to completed function definitions and `y` relation rows,
  - row error text now says `Define p` for non-slider-eligible rows and only mentions sliders for eligible rows,
  - sliders now default to a `-5` to `5` range,
  - each inline slider shows tappable minimum and maximum endpoint labels that can be edited,
  - changing a slider endpoint clamps the current slider value into the new range.
- Completed y-relation slider-scope refinement:
  - y-inequality rows such as `y<mx+b`, `y<=a*x+c`, and reversed forms like `mx+b<y` now participate in slider prompting,
  - x-only relations such as `x<k` do not trigger slider prompts,
  - incomplete function typing such as `p(v` remains prompt-free.
- Completed ordered-pair/table/zoom pass:
  - expression rows now graph numeric ordered pairs such as `(3,5)`, `(3, 5)`, and `(-2.5, 4)`,
  - ordered pairs render as graph points using the row color and line-width style,
  - new data tables now default to columns `x_1` and `y_1`,
  - new data tables now start with blank rows so students enter their own data before points appear,
  - add-table output now visually lives in the expression-list cell system with a row-style color cell instead of as a loose card,
  - table column values continue graphing as ordered-pair points,
  - pinch zoom now uses the graph window from the start of the gesture and damps magnification so small finger spreads do not zoom too far too quickly.

Current behavior:

- Desmos-inspired teaching calculator layout with:
  - dark MathBoard-style top bar,
  - graph canvas,
  - expression rows,
  - built-in keypad.
- Graph supports panning, pinch zoom, plus/minus zoom buttons, and reset-window gear.
- Graph zoom has GraphCalculator-local min/max limits to prevent runaway zoom-in or zoom-out.
- Graph eject is a red lower-right graph control positioned above the toolbar controls.
- Expression row color dots fill the left row cells and can be long-pressed to adjust graph color and line width.
- Expressions plot through the existing `Calculator` expression engine.
- Function notation is supported for teaching entry: definitions such as `f(x)=x^2` and calls such as `f(3)` are recognized.
- Function definitions graph over `x` even when the input variable is named something else.
- Free variables in function definitions, such as `b` in `h(m)=3m+b`, create sliders initialized to `0` and graph immediately.
- New free variables now ask before becoming sliders; denied variables keep their rows ungraphable until a scalar definition such as `k=5` exists.
- Slider prompts are intentionally limited to complete `y=`/`y<...` style rows and complete function-definition rows such as `g(h)=5h+k`.
- Plain partial typing such as `p` or `p(v` only leaves the row invalid with an X marker; it does not interrupt with a prompt.
- Inline slider endpoints default to `-5` and `5` and can be edited by tapping the endpoint labels.
- Numeric ordered-pair rows such as `(3,5)` graph directly as points.
- Add-table creates an expression-list table cell with blank `x_1` and `y_1` columns, and entered column values graph as points.
- Pinch zoom is intentionally slowed and uses a stable gesture-start window to avoid compounding zoom jumps.
- The keypad has an `f(x)` key in place of the speaker-style key from the reference. It inserts `f(`, and long-press offers `g(` and `h(`.
- Keypad uses a narrower fixed grid with skeuomorphic press feedback and aligned wide keys.
- `ABC` opens an alphabet/special-key keypad, and `123` returns to numeric entry.
- Cursor-based expression edits clamp stale offsets before string indexing.
- `funcs` is intentionally a placeholder button for now.
- Eject button detaches the graph into a separate draggable/resizable graph window.
- While detached, the equation rows and keypad are shown as a separate draggable controller panel.
- Connected and detached calculator surfaces drag from their top bars.
- In-app `graphCalc` uses the full canvas as its drag/resize coordinate space.
- Live dragging avoids per-frame observable model writes; persisted positions update when the gesture ends.
- Live panel dragging uses transform offsets during the gesture, then commits the final center.
- Dragging now uses a lightweight proxy so the heavy graph/expression UI does not repaint continuously while moving.
- `graphCalc` is visible on the external display when it is visible on the iPad.
- External `graphCalc` is read-only and scaled from the iPad canvas coordinate space.
- In Present mode, external `graphCalc` is crop-aware and aligns to the iPad viewfinder bounds instead of the full iPad screen bounds.
- External `graphCalc` has a small edge-safe scale adjustment so far-right placement remains fully visible on the TV.
- `GraphCalculatorView.preview()` and `#Preview` entries render the calculator directly in Xcode.
- Added `GraphCalculatorExpressionResolver`:
  - collects simple function definitions like `f(x)=x^2-4`,
  - expands calls like `f(x+1)` into graphable expressions,
  - resolves scalar rows like `f(3)` into display values,
  - returns row-level parse/evaluation errors without deleting student input.
- Expression rows now show:
  - curve color dots,
  - scalar values when an expression has no `x`,
  - red row-level error text for invalid expressions.
- Expression list is scrollable and dynamically grows as rows are added or selected.
- Expression row text displays first-pass math tokens such as `x²`, `√(`, `≤`, `≥`, `×`, `÷`, and `π`.
- Simple Desmos-style relation rows now render for `y=`, y-inequalities, reversed y-inequalities, and `x=constant`.
- Selected expression row supports cursor-positioned insertion and delete instead of append-only input.
- Selected y-function rows can be shown as a compact value table from the toolbar.
- Rows such as `y=mx+b` now prompt variable sliders and graph with the slider values.
- Row selection remains touch-driven like Desmos; keypad arrows are cursor controls, not row controls.
- The `funcs` key now opens a basic touch function menu.
- Expression rows now show richer superscript display for nested and signed powers.
- Simple x-relations and x-inequalities now render with vertical boundaries and Desmos-style shading.
- Table x-values are now teacher-adjustable by touch and persist in calculator state while the view is open.
- Toolbar plus opens a Desmos-style add menu for function, table, or folder.
- Toolbar keypad collapse is in the former table-button slot; the far-right toolbar button reconnects a detached graph.
- Added data-set tables for plotted ordered pairs; first column is input, later columns are outputs.
- The `funcs` menu now exposes grouped classroom-oriented function/template libraries.
- Compact value-table x-values can be edited directly or stepped.
- Data-set table rows can be deleted, and column headers display trailing numbers as subscripts.
- Fraction-like text now uses a fraction slash display while preserving parser input.
- Expression curves can use per-row custom hue and stroke width for better classroom visibility.
- Style popover labels snap directly to common color and line-width stops.

App test mount:

- `graphCalc` is available from the top-right MathBoard toolbar menu for in-app visual testing.
- This is a test mount only; it does not replace the existing TI-style Calculator button.
- The test mount now mirrors to the external display through shared `DisplayBroker` state.

Not integrated yet:

- Save, undo, redo, function library, and advanced expression templates are visual placeholders.
- Detached graph/controller layout is local to the prototype state and is not persisted across calculator launches.

## 2026-07-07

- Completed square-container styling pass:
  - the docked calculator panel, the detached graph container, and the detached control container now use plain rectangular backgrounds/borders instead of rounded corners,
  - small controls (keypad keys, Save button, function/add-menu buttons, slider endpoint chips) intentionally keep their existing rounding.
- Completed inline slider-creation redesign (replaces the full-screen slider Alert):
  - removed the modal "Make _ a slider?" Alert and its Yes/No/Cancel prompting lifecycle,
  - when a graphable row introduces a slider-eligible variable, an inline `create slider: [name]` prompt now appears directly beneath that equation,
  - the `[name]` is a tappable blue button; pressing it turns the variable into a slider immediately,
  - approved sliders now render in their own standalone "slider cell" that mirrors the equation-cell layout but has no color circle in the left gutter,
  - each slider cell shows `name = value`, the slider track, and tappable min/max endpoint chips,
  - a slider cell is owned by (rendered under) the lowest-index expression that references its variable,
  - removing a slider cell via its X fully clears the variable's slider state (value/min/max/decision) so the `create slider:` prompt returns,
  - added `GraphCalculatorState.removeSlider(named:)` for full slider teardown.

- Completed slider-prompt vs scalar-definition reconciliation:
  - `sliderPromptNames(forExpression:)` now intersects with `sliderCandidateNames`, which already excludes variables defined as scalars elsewhere,
  - so if a variable such as `k` is later defined in another row (e.g. `k=4`), the `create slider: k` prompt disappears and the equation graphs (the red X was already cleared by the resolver via `scalarVariableValues`),
  - deleting the definition (e.g. back to `k=`) makes `k` a candidate again, so the red X returns over the color cell and the `create slider: k` prompt reappears,
  - the pick-the-slider path is unchanged: approving the variable clears the red X and shows the slider cell.

- Completed keypad space-filling / larger-key pass:
  - the keypad now uses a `GeometryReader` to fill its entire fixed frame, eliminating the dark bands that previously showed above and below the keys,
  - key column width and row height are computed from the available keypad area (`keypadMetrics(for:)`), so keys grow to fill the space and the wide gray gap between the left function keys and the right number/operator keys collapses to a small group gap,
  - key glyph sizes scale with the larger keys via `keyFontSize(for:metrics:)`,
  - the overall calculator size is unchanged; only the internal key area was resized (the keypad frame is still 260pt tall / collapsible),
  - the ABC (alphabet) keypad uses the same larger metrics and is now staggered like a QWERTY keyboard (the `asdf` and `zxcv` rows are indented half/one key), filling the width instead of leaving a trailing gap,
  - removed the old fixed `keyColumnWidth`/`keyRowHeight`/`keySpacing`/`keyGroupSpacing` constants in favor of the computed `KeypadMetrics`.

- Completed slider-cell interaction pass:
  - the slider cell's left gutter now holds a play/pause button (no color swatch) that animates the slider value back and forth between its min and max on its own,
  - playback runs on a single `@MainActor` task loop (~30fps) shared by all playing sliders, reverses direction at each endpoint, auto-stops a slider that is removed or defined away, and is cancelled on view disappear,
  - the min/max endpoint values are now larger, tappable bubble buttons instead of tiny labels,
  - tapping an endpoint no longer opens a full-screen Alert with a text field and the system keyboard; instead the tapped value turns into an inline highlighted bubble (filled blue, white text, value pre-selected) edited directly with the calculator keypad,
  - keypad digits/`.`/`−` route into the bound editor while it is open (first press replaces the pre-selected value), `⌫` deletes within the bubble, and `↵` commits; tapping the bubble again or selecting another row also commits,
  - non-numeric keypad keys are ignored while editing a bound; removing the slider or switching rows cancels/commits the edit so the keypad returns to normal expression entry.
- Completed multi-variable slider recognition fix:
  - a single letter such as `f`, `g`, or `h` is no longer blanket-reserved in `GraphCalculatorVariableScanner.isSliderCandidate`,
  - those letters are still excluded when actually used as functions (via `functionNames` / `inputVariables` / `calledFunctionNames`), but a bare `h` used as a value is now slider-eligible,
  - so a function with two (or more) free variables, e.g. `f(x)=4x^2+k+h`, now offers `create slider: h  k` with an independent button per variable,
  - approving each variable produces its own standalone slider cell with its own play/pause button (the multi-cell / prompt plumbing already supported any number of variables; only the scanner's reservation was blocking the second offer).
- Completed resizable entry-panel-when-keypad-hidden pass (docked calculator):
  - when the keypad is hidden, the equation entry area expands into the space freed by the keypad so it fills to a clean bottom edge instead of ending in empty white space,
  - a grab handle (thin bordered strip with a capsule indicator) is drawn at the bottom edge of the entry area while the keypad is hidden; dragging it resizes the entry area within the freed space (clamped between the base height and base + full keypad height),
  - the expansion defaults to fully filled so the edge looks clean immediately; the chosen size is remembered while the calculator stays open,
  - showing the keypad again removes the handle and returns the entry area to its normal height, with the keypad covering the freed space as before,
  - scope is the docked calculator; the detached control panel already sizes itself to its content so it has no trailing white space to fix.
- Extended the resizable entry panel to the detached (disconnected-graph) control panel:
  - when the graph is detached and the keypad is hidden, the detached control panel now grows so its entry area expands into the freed keypad space (previously it just shrank and capped the entry at its base height),
  - the same bottom grab handle appears and shares the drag-adjustable amount with the docked calculator,
  - showing the keypad again returns the detached panel and its entry to their normal sizes.
- Completed graph-settings pass (gear panel + home button):
  - the toolbar gained a dedicated home button (house icon) that resets the graph zoom/window (previously the gear did this),
  - the gear button now toggles a "Graph Settings" panel in the entry area (mutually exclusive with the add/function/table panels),
  - the settings panel (scrollable) exposes: an axis-stroke-width slider, a gridline-thickness slider, a show-grid toggle, and x-axis / y-axis label text fields,
  - added matching state to `GraphCalculatorState` (`axisStrokeWidth`, `gridlineThickness`, `isGridVisible`, `xAxisLabel`, `yAxisLabel`, `isGraphSettingsVisible`),
  - added `GraphAxisStyle` to the renderer; `GraphCalculatorRenderer.draw` now takes an `axisStyle` and applies axis stroke width, gridline thickness, grid on/off, and draws the x/y axis titles near the axis ends,
  - the settings are wired live from state into the graph canvas, so changes update the graph immediately (and mirror to the external display since it renders the same view).
- Completed "pen & paper" (fountain-pen) graph aesthetic pass:
  - added a hand-drawn style (default on) rendered inside the existing SwiftUI `Canvas` — no separate engine/refactor,
  - `drawPaper` fills a warm off-white "bond paper" background and adds a faint grain built as a single filled speckle path (one fill call per frame, so it stays cheap during pan/zoom/animation),
  - function curves are stroked with a subtly variable width (`strokeInkRun` + `inkWidth`, ~±20% around the chosen line width) in short ~9px arc-length chunks to mimic a fountain-pen nib without per-pixel cost,
  - default stroke/row-dot color in this mode is rich dark gray ink (#2D2D2D), not pure black; per-row color and line-width controls still fully override it,
  - dashed strict-inequality boundaries keep constant width; shading/points/data tables unchanged,
  - added `GraphAxisStyle.handDrawn`, `GraphPaperPalette` (paper + ink), `GraphCalculatorState.isHandDrawnStyle`, a "Pen & paper style" toggle in the gear settings panel, and a paper-colored canvas background when enabled,
  - turning the toggle off restores the previous clean flat-white background and palette-colored constant-width vector lines.
- Completed grid-spacing fix and color restoration:
  - minor gridlines are now derived as `major / 5` (5 minor cells per major square) instead of an independently-computed "nice" step, so the grid is evenly spaced at all zoom levels (previously minor/major steps could mismatch, e.g. minor 2 under major 5, making the grid look irregular),
  - reverted the pen & paper default stroke color from mono ink back to the distinct palette colors so multiple graphs are distinguishable again (the pen texture / variable width / paper still apply); per-row color and width overrides unchanged,
  - row color dots again reflect the palette color, and `GraphPaperPalette.ink` was removed as unused.

Verification notes (2026-07-07):

- Full project build passed after the square-container styling pass.
- Xcode live diagnostics passed for `GraphCalculatorView` and `GraphCalculatorState` after the inline slider redesign.
- Full project build passed after the inline slider redesign.
- Preview render of `f(x)=4x^2+k` showed the inline `create slider: k` prompt beneath the equation.
- Preview render with `k` pre-approved showed a standalone `k = 1` slider cell (no color circle) beneath the equation, and the curve graphed correctly with `k` defined.
- Preview render of `f(x)=4x^2+k` with `k=4` in a second row showed no red X and no `create slider` prompt, and the parabola graphed.
- Preview render of the same with `k=` (value deleted) showed the red X and `create slider: k` prompt restored, and the parabola removed.
- Full project build passed after the slider-prompt/scalar-definition reconciliation.
- Preview render of the number keypad showed larger keys filling the full keypad area with no dark bands and only a small center group gap.
- Preview render of the ABC keypad showed larger, staggered QWERTY-style keys filling the area.
- Full project build passed after the keypad space-filling / larger-key pass.
- Preview render of a slider cell showed the play button in the gutter (no color swatch) and larger `−5` / `5` bound bubbles.
- Preview render with a bound in the editing state showed the tapped value as a filled-blue highlighted bubble alongside the calculator keypad.
- Full project build passed after the slider-cell interaction pass.
- Preview render of `f(x)=4x^2+k+h` showed `create slider: h  k` with both variables offered as separate buttons.
- Preview render with both `h` and `k` approved showed two separate slider cells, each with its own play button, and the parabola graphed.
- Full project build passed after the multi-variable slider recognition fix.
- Preview render with the keypad hidden showed the entry area expanded to fill the freed space with a grab handle at its clean bottom edge.
- Full project build passed after the resizable entry-panel-when-keypad-hidden pass.
- Preview render of the detached control panel with the keypad hidden showed the entry area expanded into the freed space with the grab handle at its bottom edge.
- Full project build passed after extending the resizable entry panel to the detached control panel.
- Preview render with the gear panel open showed the settings controls and the graph reflecting a bold axis (3.5), thick gridlines (2.0), and `time`/`height` axis labels.
- Preview render with the grid toggled off showed the gridlines removed while axes and labels remained, and confirmed the show-grid toggle and both label text fields.
- Full project build passed after the graph-settings pass.
- Preview render of `abs(x)` and a parabola in pen & paper mode showed off-white paper with faint grain, subtle grid, and dark variable-width ink strokes; row dots match the ink color.
- Full project build passed after the pen & paper aesthetic pass.
- Preview render confirmed evenly-spaced gridlines (5 minor per major) and three graphs in distinct palette colors (blue/red/green) with matching row dots on the paper background.
- Full project build passed after the grid-spacing fix and color restoration.

## 2026-07-12

- Completed first-pass tap-to-read x-intercepts:
  - the graph canvas now recognizes a tap (via `SpatialTapGesture`, added as a simultaneous gesture alongside pan/zoom so it does not interfere),
  - tapping on or near where a graphed curve crosses the x-axis shows that intercept's ordered pair, e.g. `(2, 0)`,
  - tapping elsewhere on the graph clears the readout,
  - intercepts are found by densely sampling each `y = f(x)` row (`.curve` and `y=` `.yRelation` rows) across the visible window, detecting sign changes, and refining each with bisection,
  - sign changes across asymptotes are rejected by requiring the refined value to be near zero (within 2% of the window height),
  - the nearest intercept within a 34pt screen tolerance is chosen when several are in range,
  - the readout is drawn by `GraphCalculatorRenderer` as a ringed dot in the owning row's color plus a colored ordered-pair label bubble that flips above/below the dot and clamps to the canvas width,
  - added `GraphCalculatorPointReadout` and `GraphCalculatorState.selectedPoint`; the marker mirrors to the external display because the TV renders the same shared state,
  - `GraphCalculatorRenderer.draw` gained an optional `highlightedPoint` parameter (defaulted, so no other call sites changed).
- Extended tap-to-read to y-intercepts:
  - tapping on or near where a curve crosses the y-axis now shows its ordered pair, e.g. `(0, -4)`,
  - the y-intercept is the single point `(0, f(0))` for each `y = f(x)` row, skipped when the curve is undefined at `x = 0`,
  - x-intercepts and the y-intercept are gathered as candidates per row and the nearest to the tap (within the 34pt tolerance) wins, so overlapping intercepts resolve to whichever the teacher tapped closest to,
  - refactored evaluation into a shared `evaluate(compiled:at:variableValues:)` helper used by both intercept paths.

Verification notes (2026-07-12):

- Xcode live diagnostics passed for `GraphCalculatorView`, `GraphCalculatorRenderer`, and `GraphCalculatorState` after the tap-to-read intercept pass.
- Full project build passed after the tap-to-read intercept pass.
- Xcode live diagnostics passed and full project build passed after adding the y-intercept readout.
- Fixed x-intercept marker accuracy:
  - the root finder previously accepted the first sample whose magnitude fell under a zoom-scaled tolerance, which biased the marker to the left (approaching) side of the true crossing, visibly off the line when zoomed in,
  - it now always bisects the bracketed sign change to the true root and only uses a tight magnitude check (`window.height * 1e-4`) to reject asymptote/discontinuity crossings,
  - the marker now sits centered on the line at the crossing.
- Full project build passed after the x-intercept accuracy fix.
- Added curve–curve intersection readouts:
  - tapping on or near where two graphed curves cross now shows that intersection's ordered pair, e.g. `(1.5, 2.25)`,
  - each `y = f(x)` row is compiled once per tap and reused for intercepts and intersections,
  - for each pair of curves the difference `f(x) − g(x)` is compiled and run through the same bisection root finder; the intersection y comes from evaluating the first curve at each root,
  - intersection markers use the neutral accent color (they belong to both curves), while intercepts keep their owning row's color,
  - x-intercepts, the y-intercept, and intersections are all gathered as candidates and the nearest to the tap (within the 34pt tolerance) wins.
- Full project build passed after the intersection readout pass.
- Made intersection points a celebratory "glowing dot":
  - `GraphCalculatorPointReadout` gained a `kind` (`.intercept` / `.intersection`); the tap handler tags intersections,
  - intersections now render in a warm gold (`GraphHighlightPalette.intersection`), distinct from every curve palette color, instead of the accent,
  - the marker is drawn with layered blurred halos (via a `.blur` filter on a copied `GraphicsContext`) plus a bright white core pip so it reads as lit,
  - the ordered-pair bubble for an intersection uses dark text on the gold fill for contrast; intercepts keep white text on their curve color,
  - intercepts are visually unchanged.
- Full project build passed after the glowing intersection marker pass.
- Gave each notable-point type its own glowing-dot color:
  - `GraphCalculatorPointReadout.Kind` split into `.xIntercept`, `.yIntercept`, and `.intersection`; the tap handler tags each candidate,
  - all three now render as glowing dots (blurred halos + white core pip), no longer just intersections,
  - colors are fixed per kind in `GraphHighlightPalette`: x-intercept = cyan/teal, y-intercept = violet, intersection = gold (they no longer borrow the curve's palette color),
  - label bubble text is dark on the bright gold intersection bubble and white on the cyan/violet intercept bubbles,
  - no animation, per request.
- Full project build passed after the per-kind glow-color pass.
- Added plotted-point tap readouts:
  - tapping on or near a typed ordered-pair row such as `(3,5)` now shows that point's ordered-pair label,
  - tapping on or near teacher-added points from a point row's floating table shows the same readout,
  - plotted points use their own coral glowing-dot color so they are distinct from x-intercepts, y-intercepts, and curve intersections,
  - plotted points participate in the same nearest-tap candidate selection as intercepts/intersections, so overlapping points resolve by touch proximity.
- Xcode live diagnostics passed for `GraphCalculatorView`, `GraphCalculatorRenderer`, and `GraphCalculatorState` after adding plotted-point tap readouts.
- Full project build passed after adding plotted-point tap readouts.

## 2026-07-12 (table feature rework)

Replaced the crowded inline-table behavior with per-row table icons that open a floating, draggable/resizable table window (one at a time), matching the graph-eject windowing style.

Decisions (confirmed with teacher): one table window open at a time; the old inline tables removed entirely; function-table x column auto-generated read-only from start/delta; external-display mirroring deferred.

- State (`GraphCalculatorState`):
  - added `GraphOrderedPair` (editable x/y, optional while typing), `GraphFunctionTableSettings` (start default 0, delta default 1), and `GraphActiveTable` (`.function` / `.points`, tied to the owning `GraphEquation.id`),
  - added `activeTable`, `tableWindowPosition`, `tableWindowSize`, `functionTableSettings[UUID]`, and `pointRows[UUID]` (extra points beyond the typed one),
  - helpers: `toggleTable`/`closeTable`, function-table start/delta setters (delta ≠ 0 guard), and add/update/delete for extra points,
  - table data is keyed by `GraphEquation.id` so nothing outside the GraphCalculator folder was touched (the model lives in the Calculator module).
- Equation rows:
  - each eligible row shows a table icon just left of the ✕ — a single-valued function of x (`.curve` / `y=` `.yRelation(.equal)`) gets a function table; an ordered `.point` gets a points table; inequalities/`x=` rows get none,
  - tapping the icon opens/closes that row's table window (opening one replaces any other),
  - a point row with attached extra points shows a trailing `…` ellipsis.
- Floating table window (reuses the drag-proxy/clamp/resize-grip infra):
  - menu bar with title, a settings gear (function tables only) or a `+` add button (points tables), and a close button; the bar is the drag handle,
  - function body: read-only `x | f(x)` generated as `start + n·delta`, evaluated through the engine with current slider/scalar values, lazy + scrollable,
  - points body: the typed pair as a shaded read-only first row, then editable `x | y` rows with delete and an "Add point" button,
  - gear popover edits table start and step (also seeds the future graph trace step).
- Graphing: teacher-added points plot via a new `attachedPoints` parameter on `GraphCalculatorRenderer.draw`, styled in the owning row's color/width.
- Removals: the + menu "Table" option, the funcs Stats "table" item, the inline `dataTableCard`/headers/value cells, the dormant compact `tablePanel`, and all `dataTables`/`tableXValues` state and `GraphCalculatorDataTable` (plus the renderer's `drawDataTables`).
- Added DEBUG previews for the function-table and points-table windows.

Deferred follow-ups: external-display mirroring of table windows.

## 2026-07-12 (graph trace)

Added finger-driven trace for function tables, wired to the table's start/delta so the traced points and the table rows stay in sync.

- A `scope` trace toggle sits in the function-table window menu bar (next to the gear). Turning it on puts the graph into trace mode; `GraphCalculatorState.isTraceActive` holds the mode and is reset whenever the table is closed or switched.
- While tracing, a finger tap or drag on the graph sets the table **start** value to the touched x (`setFunctionTableStart`), so the table regenerates live and the traced anchor sits under the finger. The table **delta** controls the spacing of the traced points. Panning is suppressed during trace; pinch-zoom still works; intercept taps are disabled (and the tapped-intercept readout is cleared).
- Rendering: `GraphCalculatorRenderer.draw` gained a `trace: GraphTraceOverlay?` parameter. The overlay draws a faint dashed vertical guide at the start x, a small dot at each table row along the curve (row color), and a larger ringed, labeled anchor marker at `(start, f(start))`. The ordered-pair label bubble was factored into a shared `drawLabelBubble` helper used by both the trace anchor and the tapped-point readout.
- The trace overlay is computed in the view from the same start/delta the function table shows, capped at 400 points and clipped to the visible x-range.
- Added a DEBUG "Trace" preview.
- Refined trace point-picking:
  - tapping near an already-shown trace point snaps the table start to that point, with closest visible point winning between points,
  - tapping near the first or last visible trace point chooses that endpoint instead of jumping past it,
  - tapping the curve away from visible trace points snaps the new table start to the precision implied by the table step (`step = 3` makes `x = 1.3` become start `1`; `step = 0.1` keeps `1.3`),
  - off-curve touches no longer move the table start,
  - x- and y-intercepts remain special readouts during trace mode and do not change the table start.
- Completed visible-row trace selection refinement:
  - trace dots now represent the function-table rows visible on the calculator screen instead of every in-window step along the graph,
  - the selected trace point can be any visible table point, not only the table-start point,
  - tapping a visible trace point shows its coordinate label without forcing that point to become row 1,
  - if the selected point is outside table slots 5-7, the table start recenters so the selected point lands back in slots 5-7,
  - tapping a non-shown point on the curve still follows the explicit start-reset rule from the prior pass,
  - off-curve drags in trace mode now fall through to normal graph panning, restoring pan while keeping trace movement on curve/point drags.
- Completed trace table highlight and row-size pass:
  - while trace is active, the function table highlights the row for the selected trace point,
  - the trace overlay now plots the same 10 function-table rows visible in the table body,
  - function-table value cells, point-table read-only cells, point edit fields, delete controls, and add-point rows use larger 44pt row heights,
  - table numbers use larger text with tighter horizontal padding and scaling so values still fit in the wider touch targets.
- Completed trace special-point highlight pass:
  - intersection readouts continue to use the same glowing-point renderer as x- and y-intercepts, with a warm gold intersection color,
  - trace-selected points are classified as x-intercepts, y-intercepts, or curve intersections when applicable,
  - trace-selected special points now render with the matching glowing marker instead of the plain trace marker,
  - the highlighted function-table row uses the matching notable-point color (teal x-intercept, violet y-intercept, gold intersection),
  - trace taps now route through trace selection so special points can still highlight the table row while tracing.
- Completed first-pass graph snapshot/photo feature:
  - the graph toolbar now has a camera button when `GraphCalculatorView` is mounted with a snapshot callback,
  - pressing it renders the graph-only view at high resolution using the same `GraphCalculatorRenderer` inputs as the live graph,
  - `GraphCalculatorSnapshot` carries PNG data and image size back to the presentation layer,
  - `CanvasObjectCommand` gained an `insertImage` action backed by the existing `CanvasImageObject` PNG persistence path,
  - `PresentingCanvasView` inserts the snapshot near the current visible canvas center and selects it so it can be moved/resized like other canvas images,
  - this reuses the existing image-object layer/persistence/selection system instead of adding a parallel image model.
- External-display reminder: verify trace snapping, shown-point selection, and special intercept readouts on the TV/external mirror after the next visual pass.

Verification notes (2026-07-12):

- Xcode live diagnostics passed for `GraphCalculatorState`, `GraphCalculatorRenderer`, and `GraphCalculatorView` after the trace pass.
- Full project build passed after the trace pass.
- Preview render of `y=x²-5` with trace on and start −3 / delta 1 showed dots at each table x along the parabola, a ringed `(−3, 4)` anchor with a dashed guide, and the table rows (−3→4, −2→−1, 0→−5, 3→4…) matching the on-curve dots exactly.
- Xcode live diagnostics passed for `GraphCalculatorState`, `GraphCalculatorRenderer`, and `GraphCalculatorView` after the trace point-picking refinement.
- Full project build passed after the trace point-picking refinement.
- Xcode live diagnostics passed for `GraphCalculatorState`, `GraphCalculatorRenderer`, and `GraphCalculatorView` after the visible-row trace selection and pan restoration pass.
- Full project build passed after the visible-row trace selection and pan restoration pass.
- Xcode live diagnostics passed for `GraphCalculatorState`, `GraphCalculatorRenderer`, and `GraphCalculatorView` after the trace table highlight and row-size pass.
- Full project build passed after the trace table highlight and row-size pass.
- Xcode live diagnostics passed for `GraphCalculatorView` and `GraphCalculatorRenderer` after the trace special-point highlight pass.
- Full project build passed after the trace special-point highlight pass.
- Xcode live diagnostics passed for `GraphCalculatorView`, `PresentingCanvasView`, `CanvasEditControls`, and `PencilKitCanvas` after the graph snapshot/photo feature pass.
- Full project build passed after the graph snapshot/photo feature pass.

Verification notes (2026-07-12):

- Xcode live diagnostics passed for `GraphCalculatorState`, `GraphCalculatorRenderer`, and `GraphCalculatorView` through every phase.
- Full project build passed after the table-window rework.
- Preview render confirmed the per-row table icon on function rows, the function-table window generating correct `x | f(x)` values for `y=x²-5` (0→−5, 1→−4, 2→−1, 3→4…), and the points-table window showing the typed pair plus editable added points with an "Add point" control.

## Engine / Behavior Direction

The goal for this tool is Desmos-style teaching behavior, not just raw expression evaluation. The important compatibility surface is:

- Keystroke result: the same button sequence should produce the same visible expression structure a student expects from Desmos.
- Visual graph response: valid lines, parabolas, function notation, points, tables, sliders, and errors should appear in a Desmos-like way.
- Classroom reliability: common Algebra 1 / Algebra 2 expressions should be deterministic, fast, and readable on the second display.

Current decision:

- Keep the native engine path for now rather than adding `peredaniel/MathExpression`.
- Reason: `MathExpression` is useful for arithmetic string-to-Double evaluation, but `GraphCalculator` needs a richer model: function definitions like `f(x)=...`, graphable relations, tables, sliders, visual tokens, and eventually Desmos-like errors.
- The existing `Calculator` module already has an AST, implicit multiplication, variables, graph geometry, evaluator hooks, and regression helpers. Extending that gives us more control over classroom-specific behavior and avoids a third-party dependency boundary that does not solve the visual-entry problem.

Near-term parity targets:

1. Desmos-style expression rows: active row, delete row, add row, focus behavior, and immediate graph update. Basic version exists; needs more polish and more than three visible rows.
2. Function notation: `f(x)=...`, `g(x)=...`, and calls like `f(3)` / `f(x+1)`. Basic single-letter, one-variable support exists.
3. Desmos-like visual errors: invalid expressions stay visible but do not plot, with clear row-level feedback. Basic support exists.
4. Algebra 2 graph support: linear, quadratic, cubic, quartic, absolute value, square root, exponential, logarithmic, trig, inequalities.
5. Tables and sliders after expression rows feel right.

Next recommended tasks:

1. Persist or restore the detached graph/controller layout if teachers expect the layout to survive closing/reopening the graphCalc tool.
2. Improve data-table active header editing so the visible formatted header and the edit field feel less layered.
3. Add regression helpers for data tables: linear, quadratic, cubic, and quartic fits from selected columns.
4. Add data-table column color swatches and visibility toggles.
5. Add more Algebra 2 templates and make placeholder cursor placement smarter after template insertion.
6. Add direct point labels/trace readouts for plotted data points.
7. Add save/undo/redo behavior for GraphCalculator-local edits.

Verification notes:

- Resolver check passed for `y<=x^2`, `x=3`, `x+1<y`, `f(x)=x^2-4`, and `f(3)`.
- Cursor state check passed for insert, move-left, move-right, and delete-at-cursor behavior.
- Xcode live diagnostics passed for table state and view changes.
- Slider variable check passed for `y=mx+b` with `m=2`, `b=-1`, and `x=3`, producing `5`.
- Xcode live diagnostics passed for first-pass `funcs` menu state and view changes.
- Display formatter check produced `x⁽²⁺¹⁾+θ¹⁰+π+x⁻¹` for `x^(2+1)+theta^10+pi+x^-1`.
- Full project build passed after the improved visual-token pass.
- X-relation resolver check passed for `x<3`, `x>=a`, and `3<x`.
- Full project build passed after x-relation plotting.
- Editable table state check passed for step, add, and delete behavior.
- Full project build passed after editable table x-values.
- Add-menu data-table check passed for default `x_1,x_2`, adding a third column, and editing a numeric cell.
- Full project build passed after Desmos-style add menu and data-set table plotting.
- Function menu grouping check passed: Basic, Trig, Stats, and Alg 2 each expose eight items.
- Full project build passed after richer `funcs` groups.
- Display formatter check passed for `□⁄□+1⁄2+x¹⁰` and `x₁₂`.
- Data-table row deletion and compact-table x editing state check passed.
- Full project build passed after row-selection confirmation, fraction display, compact-table numeric editing, and data-table row deletion.
- Xcode live diagnostics passed for detached GraphCalculator state/view changes.
- Full project build passed after graph detach/controller split.
- Xcode live diagnostics passed after docked drag, detached top-bar drag, and resize-priority fixes.
- Full project build passed after graph/window drag fix pass.
- Xcode live diagnostics passed for the `PresentingCanvasView` graphCalc mount change.
- Full project build passed after switching graphCalc to a full-canvas overlay mount.
- Xcode live diagnostics passed after transient local drag/resize state refinement.
- Full project build passed after drag-performance refinement.
- Xcode live diagnostics passed after transform-offset drag refinement.
- Full project build passed after transform-offset drag refinement.
- Xcode live diagnostics passed after lightweight drag-proxy implementation.
- Full project build passed after lightweight drag-proxy implementation.
- Xcode live diagnostics passed for `DisplayBroker`, `PresentingCanvasView`, and `ExternalCanvasView` external-display graphCalc integration.
- Full project build passed after external-display graphCalc integration.
- Xcode live diagnostics passed after Present-mode crop-aware graphCalc TV transform.
- Full project build passed after Present-mode crop-aware graphCalc TV transform.
- Xcode live diagnostics passed after TV edge-safe graphCalc scale adjustment.
- Full project build passed after TV edge-safe graphCalc scale adjustment.
- Xcode live diagnostics passed after graph control relocation.
- Full project build passed after graph control relocation.
- Xcode live diagnostics passed after expression graph-style controls.
- Full project build passed after expression graph-style controls.
- Xcode live diagnostics passed after expression style polish.
- Full project build passed after expression style polish.
- Xcode live diagnostics passed after keypad alignment and zoom-limit pass.
- Full project build passed after keypad alignment and zoom-limit pass.
- Xcode live diagnostics passed after alphabet/special keypad pass.
- Full project build passed after alphabet/special keypad pass.
- Xcode live diagnostics passed after defensive cursor-index crash guard.
- Full project build passed after defensive cursor-index crash guard.
- Function-notation check passed for `k(h)=h^2+a`, `k(3)`, and rejection of `y(x)=x^2`.
- Slider scanner check passed for `k(h)=ah+b`, `k(3)`, `y(x)=x^2`, and `p(q)=mq+b`, producing `a`, `b`, and `m`.
- Xcode live diagnostics passed after function-notation keypad and resolver pass.
- Full project build passed after function-notation keypad and resolver pass.
- Function-definition graphing check passed for `g(k)=5k`, `g(2)`, `h(t)=g(t)+4`, `h(2)`, and rejection of `p(g)=g+1`.
- Xcode live diagnostics passed after function definition graph substitution update.
- Full project build passed after function definition graph substitution update.
- Completed graph snapshot placement refinement:
  - graph snapshot insertions now pass the calculator's on-screen bounds to the canvas,
  - `PencilKitCanvas` places the static image in screen space beside the calculator on whichever side has more room, clamps it inside the visible iPad bounds, then converts it to canvas source coordinates at the current zoom,
  - graph photos default to a roughly 2-inch on-screen width at normal zoom while preserving graph aspect ratio.
- Xcode live diagnostics passed for graph snapshot placement changes.
- Full project build passed after graph snapshot placement changes.
- Completed calculator ellipsis display controls:
  - the top-bar `...` button now opens a compact graph display popover,
  - added an `Axis boldness` slider bound to the existing axis stroke width,
  - added a separate `Grid darkness` slider backed by new gridline opacity state so teachers can darken grid lines without changing grid thickness.
- Xcode live diagnostics passed for the graph display popover changes.
- Full project build passed after the graph display popover changes.
- Completed graph style default adjustment:
  - default equation graph line width increased from `3.0` to `4.5`,
  - maximum per-equation line width increased from `7.5` to `9.0`,
  - grid darkness slider maximum increased to `0.75`, with renderer clamping raised to support the darker range.
- Xcode live diagnostics passed for the graph style default adjustment.
- Full project build passed after the graph style default adjustment.
- Completed docked graph sizing refinement:
  - graphCalc applies the default `-10...10` x/y window when the calculator first mounts,
  - the docked graph region now grows into the space saved by showing only one expression row while the keyboard is visible,
  - the live graph draws into a centered square plot area so `1` unit on x and `1` unit on y have matching screen size,
  - graph snapshots now render square as well, preserving the same unit scale in photo exports,
  - the docked calculator height is computed from available present-view space so it keeps top/bottom margin instead of forcing itself edge-to-edge.
- Xcode live diagnostics passed for the docked square-grid layout changes.
- Full project build passed after the docked square-grid layout changes.
- Completed square keypad refinement:
  - keypad height was shortened so the graph can keep more vertical space,
  - normal keypad keys now render square using the calculated column width for both width and height,
  - wide keys still span two columns but keep the same height as the other keys in their row.
- Xcode live diagnostics passed for the square keypad refinement.
- Full project build passed after the square keypad refinement.
- Completed graph-surface control relocation:
  - graph display `...`, graph photo camera, zoom in, and zoom out now sit as graph-surface overlay buttons,
  - the duplicate calculator-title `...` and toolbar camera button were removed,
  - detached graph windows use the same graph-surface controls over the graph canvas,
  - graph snapshot PNGs now include a black border around the exported graph image,
  - the detached equation/keypad controller keeps a stronger black border on the side edges and bottom edge.
- Xcode live diagnostics passed for the graph-surface control relocation.
- Full project build passed after the graph-surface control relocation.
- Completed graph snapshot scale matching:
  - graph photos now render at the current on-screen square plot size instead of a fixed large logical size,
  - `ImageRenderer.scale` is used for sharpness so the renderer's grid-step calculation matches the live calculator graph,
  - this keeps major/minor grid spacing and tick labels consistent between the calculator graph and the inserted photo.
- Xcode live diagnostics passed for the graph snapshot scale matching.
- Full project build passed after the graph snapshot scale matching.
- Completed detached graph equation overlay:
  - when the graph is separated from the equation/keypad controller, enabled non-empty equations are shown in the top-left of the graph canvas,
  - overlay text uses the same expression display formatter as the equation rows,
  - each overlay equation is colored with its graphed line color,
  - the overlay ignores hit testing so graph pan/zoom/tap interactions continue to work.
- Xcode live diagnostics passed for the detached graph equation overlay.
- Full project build passed after the detached graph equation overlay.
- Completed graph snapshot equation overlay:
  - graph photo exports now include the same top-left colored equation overlay as the detached graph screen,
  - the overlay is rendered beneath the black snapshot border so exported graph photos show both the equations and the frame.
- Xcode live diagnostics passed for the graph snapshot equation overlay.
- Full project build passed after the graph snapshot equation overlay.
- Completed detached graph resize behavior:
  - docked graph remains a centered square plot so x/y unit sizes match in the full calculator,
  - detached graph windows now render into the full resized graph area, so stretching the detached frame horizontally or vertically stretches the graph instead of forcing a square plot,
  - detached graph overlay controls now include a home button below zoom out,
  - detached home resets the graph window to the default origin-centered view and resizes the detached graph area to a square using the smaller current graph dimension.
- Xcode live diagnostics passed for detached graph resize behavior.
- Full project build passed after detached graph resize behavior.
- Completed image-based drag proxy refinement:
  - docked calculator, detached graph window, detached equation/keypad controller, and floating graph tables now capture a SwiftUI `ImageRenderer` snapshot when dragging begins,
  - the live heavy panel/table dims while the captured image follows the drag as the lightweight proxy,
  - drag end commits the final center back into `GraphCalculatorState` and swaps the live interactive view back in,
  - graph-table dragging no longer moves the live table view on every drag frame, reducing jitter for the generated tables.
- Xcode live diagnostics passed for the image-based drag proxy refinement.
- Full project build passed after the image-based drag proxy refinement.
- Completed external-display drag proxy parity:
  - `GraphCalculatorState` now publishes transient drag metadata plus one optional PNG snapshot captured at drag start for the active calculator/table drag,
  - the iPad view still uses its local `ImageRenderer` snapshot for the smooth drag proxy,
  - the external-display graph calculator view decodes that single shared snapshot and moves it with the shared offset metadata,
  - the black vector proxy remains only as a fallback if snapshot capture or decoding fails, avoiding repeated hierarchy/layer snapshot mirroring during drag.
- Xcode live diagnostics passed for the external-display drag proxy parity.
- Full project build passed after the external-display drag proxy parity.
- Completed point-table data-entry and regression pass:
  - ordered-pair point tables now use calculator-keypad editing for x/y cells instead of iPad keyboard text fields,
  - opening a new point table creates and focuses the first editable x row, and Add point focuses the new row's x cell,
  - Enter while editing x moves down the x column, adding rows as needed; after three constant-interval x-values, new x rows auto-fill the next value in the sequence,
  - only complete ordered pairs graph; regression controls stay hidden while any point-table row is incomplete,
  - point rows with at least two complete points show a magnifying-glass fit button that zooms the graph to all data points,
  - point rows with enough complete data show a regression menu beside the table button; Linear and Quadratic regressions insert their equation directly under the source ordered-pair row.
- Xcode live diagnostics passed for point-table data entry and regression changes.
- Full project build passed after point-table data entry and regression changes.
- Completed calculator UI interaction polish:
  - replaced the `f(x)` keypad `Menu` with a snapshot-stable key plus context menu so drag-proxy snapshots no longer show a transient system fallback icon,
  - docked calculator, detached graph, detached equation/keypad controller, and floating table headers now double-tap collapse into thin draggable bars; double-tapping the thin bar restores the full header,
  - expression color swatches now use the existing `isEnabled` row flag: tapping the selected swatch toggles graphing, double-tapping toggles directly, and long-press still opens graph style controls,
  - enabled swatches draw a small white sine-wave mark; disabled swatches dim and show the mark with a slash.
- Xcode live diagnostics passed for calculator UI interaction polish.
- Full project build passed after calculator UI interaction polish.
- Completed numeric fraction conversion and true hide-to-bar collapse:
  - calculator/table double-tap collapse now hides the whole window body into the draggable bar instead of only shortening the header,
  - collapsed docked calculator, detached graph, detached equation/keypad controller, and floating tables keep a thin draggable bar that can be double-tapped to restore the full view,
  - pure numeric calculation rows with rational non-integer decimal values now show a compact convert-to-fraction button,
  - conversion replaces the row with an integer-over-integer expression and simple converted fractions render as stacked formal fractions with taller row height,
  - fraction conversion intentionally stays hidden for graph equations, function definitions, relations, ordered pairs, variables, and already-converted simple fraction rows.
- Xcode live diagnostics passed for numeric fraction conversion and true hide-to-bar collapse.
- Full project build passed after numeric fraction conversion and true hide-to-bar collapse.
- Completed extended graph calculator polish before parking calculator work:
  - display-layer math formatting now uses SwiftUIMath for calculator row rendering where appropriate, while editing/storage remain parser-friendly plain text,
  - multiplication renders as a dot in display mode and edit mode,
  - stacked fraction editing handles empty numerator templates, denominator exit cursor placement, and `=` followed by division without pulling the left side into the numerator,
  - implicit x/y equations such as `3x+2y=12` and `x^2+y^2=5` graph and support touch-discoverable x-intercepts, y-intercepts, and intersections,
  - detached equation/keypad resizing was corrected so the top stays anchored and the keyboard slides down to reveal more expression rows,
  - point/function tables gained shared-x multi-equation support and table-to-graph point highlighting behavior,
  - linear/quadratic/cubic/quartic regressions now show rounded equations plus `R^2`, and regression rows inherit the source data color for rows, graph curves, and graph-photo overlays,
  - the keystroke display window can record calculator keypad presses, pause/delete/clear the sequence, wrap into rows or columns based on window shape, and make a sticker,
  - graph photos now capture the original visible graph content, place onto the canvas at a larger 3x display size, and use a thin snapshot border instead of a scaled-heavy stroke.
- Xcode live diagnostics and full project builds passed during the final graph photo sizing pass.
- Calculator work is intentionally parked so the next pass can resume the Compact tool palette review.
- Completed calculation-row paste-down controls:
  - pure numeric calculation rows now show a paste-down button in the fixed third slot from the right,
  - paste-down fills the next blank row or inserts a new row directly below when the next row already has content,
  - the trailing control order is now fraction, paste-down, table, delete so delete/table/paste/fraction occupy the requested right-to-left positions,
  - the fraction control now renders a real SwiftUIMath fraction template instead of the `123` text icon.
- Xcode live diagnostics and full project build passed after calculation-row paste-down controls.
- Completed user-defined function evaluation pass:
  - function definitions are available to all rows, regardless of row order,
  - value rows such as `f(7)` evaluate to a scalar result instead of graphing as a constant curve,
  - nested definitions such as `g(x)=f(x)+1` and slider-backed definitions such as `h(x)=g(x)+f(x)+a` continue expanding into graphable expressions,
  - paste-down controls now also appear for value-only resolved rows such as function evaluations.
- Snippet verification, Xcode live diagnostics, and full project build passed after user-defined function evaluation changes.
- Completed slider-deletion reset pass:
  - deleting an expression now checks which slider variables belonged to that row,
  - if a deleted variable is no longer referenced by any remaining expression, its approved slider state, value, bounds, and playback state are removed,
  - typing that variable again later returns it to the `create slider` prompt state instead of silently reusing the old approved slider.
- Xcode live diagnostics and full project build passed after slider-deletion reset changes.
- Completed pure-logic extraction and focused test pass:
  - moved slider-variable scanning out of `GraphCalculatorView` into `GraphCalculatorVariableScanner`,
  - added `GraphCalculatorExpressionActions` for paste-down target planning and deleted-row slider cleanup planning,
  - rewired the view to use those helpers without changing UI behavior,
  - added `GraphCalculatorTests` with focused coverage for slider scanning, orphaned slider cleanup, paste-down row selection, and user-defined function resolution.
- Validation notes: full Xcode project build passed; active Xcode test plan ran with 21 unit tests passed and 0 failures, while 3 UI tests reported no result. SwiftPM package test execution is currently blocked by unrelated `#Preview` macro plugin failures in non-GraphCalculator package targets under Command Line Tools, so GraphCalculator test logic was also verified with Xcode snippets in the GraphCalculator target.

## 2026-08-21 — Fraction cursor fixes

Two related bugs fixed in `insert(_:)` and `moveExpressionCursorRight()`:

**Bug 1 — Arrow-right exit from denominator**: After pressing `→` at the end of a fraction denominator, the next typed character was still going into the denominator. Fixed by:
- `moveExpressionCursorRight()` sets `fractionCursorExitedAt` when cursor first reaches `denominatorRange.upperBound`. A second `→` press in that state now advances the cursor normally (breaks the "stuck at end" loop).
- `insert(_:)` now checks `fractionCursorExitedAt == currentOffset` before inserting. Boundary operators (`+`, `-`, `*`, `=`, etc.) are inserted directly — they naturally terminate the denominator scan. Non-boundary characters (letters, digits, `(`) prepend `*` to seal the denominator before inserting, e.g. `1/3` + arrow right + `x` → `1/3*x`.

**Bug 2 — Operators exiting the denominator mid-edit**: While typing inside a denominator, pressing `+` or `-` was moving the operator outside the fraction. Fixed by auto-wrapping the denominator in `()` on first such keystroke:
- When `+` or `-` is typed and the cursor is inside an unwrapped denominator, a `(` is inserted at `denominatorRange.lowerBound` to wrap the denominator, then the operator is appended.
- `moveExpressionCursorRight()` detects a paren-wrapped but unclosed denominator (starts with `(`, doesn't end with `)`) and inserts the closing `)` before setting `fractionCursorExitedAt`. This ensures the expression string is well-formed and evaluates correctly, e.g. `1/x` + `+3` + `→` → `1/(x+3)`.
- Already-closed denominators (`1/(x+3)`) are handled correctly by the existing `fractionCursorExitedAt` path.

Xcode live diagnostics: clean (one pre-existing iOS 26 deprecation warning unrelated to this change).

**Bug 3 — Implicit-product denominator collapse (parabola vs. horizontal line)**: Expression `y = 1/(2x) · x` was graphed as a parabola instead of a horizontal line at y = 1/2. Root cause: `normalizeImplicitVariableProducts` converts `2x` → `2*x`, so an already-parenthesized denominator `(2x)` expanded to `(2*x)` correctly, but a raw unparenthesized denominator like `2x` in `1/2x` became `1/2*x` (i.e. `(1/2)*x`), collapsing the denominator group before multiply/division precedence was applied.

Fixed by adding a `parenthesizeFractionDenominators` pre-processing step in `GraphCalculatorExpressionResolver`, called immediately before `normalizeImplicitVariableProducts`:
- `parenthesizeFractionDenominators(in: String)` scans left-to-right for each `/`. For the denominator starting at the character after `/`, it walks forward (tracking paren depth) until a boundary character (`+`, `-`, `*`, `/`, `=`, `,`, `<`, `>`) or end-of-string. If the denominator region is not already fully wrapped in a matching `()` pair, `(` and `)` are inserted around it.
- `parenthesizeFractionDenominators(in: GraphCalculatorPlot)` dispatches to the String overload for each plot variant.
- `isDenomBoundary` includes `/` (unlike the editor's `isFractionBoundaryOperator`) to stop at chained division and prevent misreading `1/2/3` as `1/(2/3)`.
- Three call sites updated in `scalarVariableValues` and `resolveRow` (scalar and main plot).

Result: `1/(2x)*x` → after parenthesization → `1/(2x)*x` (unchanged, already wrapped) → after normalization → `1/(2*x)*x` → evaluates correctly to `1/2`.

Xcode live diagnostics: clean on `GraphCalculatorExpressionResolver.swift`.
