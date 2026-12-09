# MathBoard Web Widget Design Guidelines

**Version 2.0 — 2026-11-24**

---

## Overview

A MathBoard Web Widget is any web application hosted at a public URL and registered in the MathBoard catalog. When a teacher places a web widget on a lesson slide, students see it fullscreen with forward/backward slide navigation. MathBoard injects a JavaScript bridge into every web widget page so the widget can communicate state, progress, and scores back to the app in real time.

This document describes the full integration contract a web widget must follow to participate in MathBoard's live progress monitoring and scoring pipeline.

---

## The MathBoard Bridge Object

MathBoard injects `window.MathBoardApplet` into every web widget page before the page's own scripts run. You do not need to load any SDK or script tag — it is always present.

```javascript
window.MathBoardApplet = {
  // YOU call this to send state/progress/score to MathBoard.
  publishState: function(stateObject) { ... },

  // MathBoard calls this internally to push state into your page.
  // Do NOT override or call this directly. Instead, implement
  // window.mathBoardAppletSetState (see "Restoring State" below) —
  // MathBoard's applyState calls your function automatically.
  applyState: function(state) { ... }
};
```

---

## Widget Tracking Patterns

Choose one of three tracking patterns based on what your widget does. The pattern determines which fields you send in `publishState`.

### Pattern 1 — Scored

The widget performs its own scoring logic and reports a numeric result. MathBoard displays the score live on the teacher dashboard.

**Use for**: Bell Ringers & Exit Slips, Practice, Skill Drills, Assessments.

Required fields: `score`, `maxScore`, `isComplete`.

```javascript
window.MathBoardApplet.publishState({
  score:      7,      // widget's own computed result — any scale you choose
  maxScore:   10,     // the maximum possible value for this session
  isComplete: false   // true only when the student is finished
});
```

The widget computes `score` using whatever logic fits the activity — accuracy, speed, streaks, partial credit, weighted items, or any combination. MathBoard does not mandate a formula.

---

### Pattern 2 — Completion Only

The widget has activities the student should complete (reading, guided exploration, structured steps) but no numeric score. MathBoard marks the student "Complete" on the dashboard when the widget signals it.

**Use for**: Lesson Widgets with guided steps, some Class Play widgets.

Required fields: `isComplete`.

```javascript
window.MathBoardApplet.publishState({
  isComplete: true   // set when the student has finished everything
});
```

When `isComplete: true` is sent, show the student a clear completion screen ("All done!", "Completed ✓", or similar) so they know MathBoard has recorded their finish. Without a visible end state, students may keep interacting with the widget or navigate away without knowing they finished.

---

### Pattern 3 — No Tracking

The widget runs with no dashboard reporting — no score, no completion marker. The student simply uses the tool.

**Use for**: Concept exploration widgets, Tools/generators.

Do not send `score`, `maxScore`, or `isComplete`. You may still use `publishState` to send `customState` for teacher/student mirroring (see below), but all scoring and completion fields must be absent.

---

## Sending Progress and Score Data

Call `window.MathBoardApplet.publishState(stateObject)` whenever something meaningful happens. MathBoard reads the state in real time.

### Primary Fields

| Field | Required for | Type | Notes |
|---|---|---|---|
| `score` | Scored widgets | Number | The widget's computed earned value. Any numeric scale. |
| `maxScore` | Scored widgets | Integer | The maximum possible value for this session. |
| `isComplete` | Scored + Completion-only | Boolean | `true` when the student is fully finished. |

### Named Enrichment Fields

If your widget tracks any of these, include them. MathBoard captures and stores them for detailed reporting and data export. They are all optional.

| Field | Type | Notes |
|---|---|---|
| `totalItems` | Integer | Total questions / problems in the session. |
| `answeredItems` | Integer | Items the student has attempted; count each item once regardless of tries. |
| `correctFirstTry` | Integer | Items answered correctly on the very first attempt. |
| `correctAfterRetry` | Integer | Items answered correctly after one or more retries. |
| `longestStreak` | Integer | Best run of consecutive correct first-try answers. |
| `timePerProblem` | Number | Average seconds per problem, or the time for the most recent one. |
| `scoreDisplay` | String | Human-readable score shown directly on the teacher dashboard (e.g. `"7/10"`, `"85%"`). |

### Extra Data (Open-Ended Collection)

If your widget produces metrics that don't fit the named fields above, put them in `extraData`. MathBoard captures every key-value pair and surfaces them in the teacher's detailed data view. Use this for any widget-specific statistic you want visible to teachers.

```javascript
extraData: {
  numberOfExtraCreditsCorrect: 2,
  hintsUsed: 1,
  timeOnTask: 145,
  difficultyReached: "hard",
  bonusRoundScore: 3
}
```

Values may be numbers, strings, or booleans. Use clear, descriptive key names — these are displayed as-is to the teacher. Do not use key names that conflict with the named fields above (`score`, `maxScore`, `isComplete`, `scoreDisplay`, `timePerProblem`, etc.).

### State Restoration Field

| Field | Type | Notes |
|---|---|---|
| `customState` | Object | Any widget-specific data needed to fully reconstruct the student's session on return. MathBoard stores it and passes it back unchanged via `applyState`. |

---

### Full Example State Object

```javascript
window.MathBoardApplet.publishState({

  // ── Required (Pattern 1 — Scored) ────────────────────────────────────────
  score:      7,
  maxScore:   10,
  isComplete: false,

  // ── Named enrichment (all optional) ──────────────────────────────────────
  totalItems:        10,
  answeredItems:     7,
  correctFirstTry:   5,
  correctAfterRetry: 2,
  longestStreak:     4,
  timePerProblem:    8.5,
  scoreDisplay:      "7/10",

  // ── Extra data — any widget-specific metrics ──────────────────────────────
  extraData: {
    numberOfExtraCreditsCorrect: 2,
    hintsUsed: 1,
    bonusRoundScore: 3
  },

  // ── Restoration ───────────────────────────────────────────────────────────
  customState: {
    currentQuestion: 7,
    answers: [1, 0, 2, 1, 0, 2, 1],
    longestStreak: 4,
    currentStreak: 1
  }

});
```

---

## When to Call `publishState`

| Trigger | What to send |
|---|---|
| Student's first action (fresh start only) | Full state with current counts |
| Student submits / checks an answer | Updated score and enrichment fields |
| Student completes the final item | Full final state with `isComplete: true` |
| Student resets / starts over | Zeroed-out state |

**Do not** call `publishState` on page load. If the student is returning to the slide, `mathBoardAppletSetState` will be called with their saved state — publishing zero at load time would flash incorrect data on the teacher dashboard and risks echoing stale values.

**Always guard the call** — `window.MathBoardApplet` exists only inside MathBoard. Direct browser visits (while testing your widget at its URL) will crash without a guard:

```javascript
function publish() {
  if (!window.MathBoardApplet) return; // not running inside MathBoard
  if (isRestoring) return;             // don't echo restored state back
  window.MathBoardApplet.publishState({ ... });
}
```

---

## Restoring State (State Persistence)

When a student returns to a slide that contains your widget, MathBoard calls `window.mathBoardAppletSetState(state)` with the last state your widget published. You **must** implement this function to restore the student's work.

MathBoard may call `mathBoardAppletSetState` either before or after the page's `load` event fires. Use a `pageReady` flag and a `pendingRestoreState` queue to handle both cases safely:

```javascript
let pageReady         = false;
let pendingRestore    = null;
let isRestoring       = false;

// Keep isRestoring true throughout restoration AND rendering so no
// event triggered during re-render can accidentally call publish().
function applyRestoredState(state) {
  if (!state) return;
  isRestoring = true;

  if (state.customState) {
    myWidget.loadState(state.customState); // restore widget-specific data
  }

  renderCurrentQuestion(); // safe — isRestoring blocks any publish() calls here
  isRestoring = false;
  // Do NOT call publish() — echoing restored state back creates stale dashboard data.
}

// Define BEFORE any async code — MathBoard may call this before 'load' fires.
window.mathBoardAppletSetState = function(state) {
  if (!state) return;
  if (!pageReady) {
    pendingRestore = state; // page not ready yet — queue it
    return;
  }
  applyRestoredState(state);
};

window.addEventListener('load', function() {
  pageReady = true;
  if (pendingRestore) {
    applyRestoredState(pendingRestore); // apply queued restoration
    pendingRestore = null;
  } else {
    renderCurrentQuestion(); // fresh start — render initial state
  }
  // Do NOT publish on load.
});
```

This pattern ensures:
- If MathBoard calls `mathBoardAppletSetState` before `load` fires, the state is queued and applied once the page is ready.
- If the page loads first (fresh start), question zero (or the initial state) is rendered as normal.
- `isRestoring` covers both the data restoration and the subsequent render, so no accidental `publish()` can fire during either.

The `customState` field is entirely yours to define. Store everything needed to fully reconstruct the student's session: current question index, all answers given, timer values, difficulty level, etc.

---

## Minimal Complete Example

```html
<!DOCTYPE html>
<html>
<head><meta charset="utf-8"></head>
<body>
<div id="question-area"></div>
<button id="submit-btn">Check Answer</button>
<button id="retry-btn" style="display:none">Try Again</button>

<script>
  const TOTAL = 5;

  // Per-item results: null = not yet attempted,
  // 'first' = correct first try, 'retry' = correct after retry, 'wrong' = still incorrect.
  let answers       = new Array(TOTAL).fill(null);
  let currentQ      = 0;
  let currentStreak = 0;
  let longestStreak = 0;
  let hintsUsed     = 0;

  let pageReady      = false;  // true once 'load' has fired and the UI is ready
  let pendingRestore = null;   // stores state received before the page was ready
  let isRestoring    = false;  // blocks publish() during restoration and rendering

  // ── State restoration ────────────────────────────────────────────────────
  // isRestoring stays true through restoration AND the subsequent renderQuestion
  // so no event triggered during rendering can accidentally call publish().
  function applyRestoredState(state) {
    if (!state) return;
    isRestoring = true;
    if (state.customState) {
      answers       = state.customState.answers       || new Array(TOTAL).fill(null);
      currentQ      = state.customState.currentQ      ?? 0;
      currentStreak = state.customState.currentStreak ?? 0;
      longestStreak = state.customState.longestStreak ?? 0;
      hintsUsed     = state.customState.hintsUsed     ?? 0;
    }
    renderQuestion(currentQ); // safe — isRestoring blocks publish() here
    isRestoring = false;
    // Do NOT call publish() — echoing restored state creates stale dashboard data.
  }

  // Define BEFORE any async code — MathBoard may call this before 'load' fires.
  window.mathBoardAppletSetState = function(state) {
    if (!state) return;
    if (!pageReady) {
      pendingRestore = state; // queue it; applyRestoredState runs after 'load'
      return;
    }
    applyRestoredState(state);
  };

  window.addEventListener('load', function() {
    pageReady = true;
    if (pendingRestore) {
      applyRestoredState(pendingRestore); // restoration arrived before page was ready
      pendingRestore = null;
    } else {
      renderQuestion(0); // fresh start — no saved state to restore
    }
    // Do NOT publish on load.
  });

  // ── Answer submission ────────────────────────────────────────────────────
  document.getElementById('submit-btn').addEventListener('click', function() {
    if (answers[currentQ] !== null) return; // guard: already answered

    if (checkAnswer()) {
      answers[currentQ] = 'first';
      currentStreak++;
      longestStreak = Math.max(longestStreak, currentStreak);
      advanceQuestion();
    } else {
      answers[currentQ] = 'wrong';
      currentStreak = 0;
      showRetryButton();
    }
    publish();
  });

  document.getElementById('retry-btn').addEventListener('click', function() {
    if (answers[currentQ] !== 'wrong') return; // guard

    if (checkAnswer()) {
      answers[currentQ] = 'retry';
      // streak stays 0 — retries do not count toward first-try streak
      advanceQuestion();
    }
    // If still wrong, leave as 'wrong' so the student can try again.
    publish();
  });

  // ── Scoring helper ───────────────────────────────────────────────────────
  function publish() {
    if (!window.MathBoardApplet) return; // browser preview — no bridge
    if (isRestoring) return;             // don't echo restored state

    const correctFirst = answers.filter(a => a === 'first').length;
    const correctRetry = answers.filter(a => a === 'retry').length;
    const answered     = answers.filter(a => a !== null).length;
    const totalCorrect = correctFirst + correctRetry;

    // Complete only when every item is resolved correctly.
    // answered === TOTAL would be premature if the last item is still 'wrong'.
    const done = answers.every(a => a === 'first' || a === 'retry');

    window.MathBoardApplet.publishState({
      // Pattern 1 — required
      score:      totalCorrect,
      maxScore:   TOTAL,
      isComplete: done,

      // Named enrichment
      totalItems:        TOTAL,
      answeredItems:     answered,
      correctFirstTry:   correctFirst,
      correctAfterRetry: correctRetry,
      longestStreak:     longestStreak,
      scoreDisplay:      totalCorrect + "/" + TOTAL,

      // Extra data — widget-specific stats visible to teachers
      extraData: {
        hintsUsed: hintsUsed
      },

      // Restoration — everything needed to reconstruct this session
      customState: {
        answers:       answers,
        currentQ:      currentQ,
        currentStreak: currentStreak,
        longestStreak: longestStreak,
        hintsUsed:     hintsUsed
      }
    });
  }
</script>
</body>
</html>
```

**Note on completion condition**: this example auto-completes when every item has been answered correctly (`'first'` or `'retry'`). If your widget should allow students to submit with partial credit or move on without finishing all items, add an explicit **Finish** button that sets a `done` flag and calls `publish()` with `isComplete: true`.

---

## Teacher/Student State Sync

When the **teacher** opens the same widget on their screen (via the external display or teacher canvas), MathBoard applies the last published state from the student via `applyState`. This lets the teacher see exactly what the student sees.

If your widget is a **demonstration only** (teacher drives it, students watch), the student side does **not** call `publishState` — only the teacher does. However, the student page **must still implement `window.mathBoardAppletSetState`**, because MathBoard uses it to push the teacher's state into the student's view in real time. Without it, the student screen will not mirror the teacher.

---

## Choosing a Widget Type

Every web widget is registered with a **Category** (internally `pedagogicalWorkflow`). This determines where the widget appears in the MathBoard catalog and what teachers and students expect from it.

| Category | Tracking pattern | Student experience | Typical design |
|---|---|---|---|
| **Bell Ringers & Exit Slips** | Scored | Short, focused check | 3–8 questions, quick submit |
| **Concept Widgets** | None | Exploration / observation | Sliders, graphs, animations — no right/wrong |
| **Practice** | Scored | Independent skill work | 10–20 questions with retry |
| **Skill Drills** | Scored | Timed fluency | Rapid-fire questions, streak tracking |
| **Lesson Widgets** | Completion or Scored | Guided step-by-step | Narrative flow; score if there are check-for-understanding moments |
| **Class Play** | Completion or None | Whole-class game | Teacher-driven; student view mirrors teacher |
| **Tools** | None | Utility / generator | Produces an artifact (number line, grid, spinner) |

The scoring mode is also set in the catalog admin page as either **Demo** (no score collected) or **Scored** (reports to teacher live progress). Set it to match your type choice above.

---

## Registration in the MathBoard Catalog

Web widgets are registered via the MathBoard Catalog Admin page (see `webwidget-CatalogAdmin-Spec.md` for the full field reference). The minimum required fields are:

| Field | Notes |
|---|---|
| **Title** | Shown in the catalog and on the teacher dashboard |
| **URL** | The public HTTPS URL of your web app |
| **Category** | The widget type — see "Choosing a Widget Type" above |
| **Scoring Mode** | Demo (no score) or Scored (reports to live progress) |
| **Preferred Width / Height** | Canvas widget size in points (e.g. 820 × 560) |
| **Scope** | Global = all teachers; My Catalog Only = you only |

---

<!-- BEGIN:macintodd-widget-presentation -->
## macintodd.net Widget Presentation Standards

**Added November 24, 2026.** Apply these standards to new macintodd.net webwidgets and future requested widget revisions. They define presentation and progress feedback, not a common scoring formula. Preserve each activity's documented scoring, retry rules, and completion goals unless the teacher requests a change. Do not retrofit unrelated existing widgets during another task.

### Progress bar: stars, total correct, and grade

For student practice that tracks correct answers, arrange the landscape header from left to right:

1. The star trail for correct-answer streaks.
2. **Number correct** — the cumulative count, shown as a plain integer with no denominator.
3. **Practice Score** — the widget's own reported grade, with its applicable scale.
4. **Get grade report** or the activity's existing report action.

The total correct count and grade are different measures. For example, a student may have **Number correct: 14** and **Practice Score: 4/10**. Do not display the total as “14/10,” stop it at the target, or reset it after a miss. It continues increasing while the student works toward the activity's actual completion goal. Count accepted correct answers according to that widget's credit/retry rules; repeated taps or repeated checks of the same accepted answer must not add credit twice.

When a widget has both a minimum-total goal and a streak goal, they are separate requirements and both must be satisfied for mastery. When it has only a streak goal, preserve that rule. **Do not assume that every widget requires a streak of five or ten.** The first Algebra 2 graph-family identification widget specifically requires **ten correct in a row**, and its grade remains its best streak capped at ten. Other widgets use the teacher's specified goals and their own grading methods. Raw totals remain uncapped in either case.

Scored activities may still offer an early final report with the earned partial score. Distinguish reaching the mastery goal from explicitly finishing early; neither the raw count nor a decorative star alone should decide MathBoard's `isComplete` flag. Follow the activity's finish/reflection/record requirements.

If the activity does not collect correctness data, omit the counter and streak display. Do not fabricate zero values or force scoring onto an unscored tool or demonstration. Optional runtime fields stay optional. MathBoard receives the widget's score and available data; it does not calculate a replacement grade from these displays.

### Star behavior

- Each qualifying correct answer adds one star to the current run, arranged left to right.
- On an assessed miss that ends the current run, replace that run's individual stars with **one star bearing the run length**. Three correct then a miss becomes a single star numbered **3**.
- Keep each earlier finished run as its own numbered star. Do not combine distinct streaks into one cumulative star. Three correct/miss/two correct/miss/one correct is **★3 ★2 ★**.
- The next correct answer starts a new plain star immediately to the right of the finished-run stars.
- Misses while the current run is zero create no zero-numbered stars. Follow the activity's documented retry and hint rules when determining whether an answer qualifies for a streak.
- Keep the cumulative total, current streak, best streak, and grade conceptually separate. Stars are feedback; they do not impose a new grading formula.
- Supply accessible text for the current streak and completed run lengths. Preserve legibility, touch targets and sensible wrapping on small screens.
- Include the presentation history in the widget's existing restorable state so MathBoard displays and slide restoration reproduce the same numbered and current stars. Preserve backward compatibility: if an older saved session has only totals, retain those totals with a clear label instead of inventing missing streak lengths.

### Shared notebook aesthetic

- Match macintodd.net's warm parchment, white paper surfaces, navy and brown ink, and restrained gold star accents. Keep success/error feedback clear and sufficiently contrasted.
- Use the established local **Newsreader** headings, **Plus Jakarta Sans** body/UI text, and **Caveat** handwritten accents or equivalent bundled fonts when working outside the website repository. Keep long prompts readable; handwriting is an accent, not a reason to make text hard to read.
- Prefer programmatic SVG for slightly imperfect pencil borders, double-drawn buttons/cards, stars, and dividers. Reuse shared assets where available; keep decorative marks deterministic and hidden from assistive technology.
- Keep graphs, plotted points, axes, numerical values, and mathematical notation accurate. Do not distort mathematical geometry to make it look hand-drawn. Use appropriate typeset fractions and exponents. Correct-answer equation panels use a clean white background. Teacher-approved corrective handwriting may instead use transparent blue ink over the graph, with subtle text relief. Leave important graph features visible.
- Prioritize landscape iPads with large prompts and touch-friendly controls. Keep header statistics compact so they do not crowd the graph. Adapt the progress bar and graph/answer columns for narrow screens without horizontal overflow. Honor reduced-motion preferences.
- Scope presentation styles to the intended widget. Preserve clean-English/whole-page-Spanish behavior, local completion records, and existing data-handling rules.

These visual standards do not authorize changes to a working MathBoard bridge. Preserve its guarded publication, early restore callback, no-echo behavior, and established score/completion reporting. Add only the widget state needed to restore new presentation features through the existing contract; do not change native integration merely to change the appearance.

---
<!-- END:macintodd-widget-presentation -->

<!-- BEGIN:macintodd-widget-welcome -->
## Standard macintodd.net Skill Practice Entry Screen

**Added November 25, 2026.** Use this layout for new student-practice widgets that need a name and class hour, and for future requested entry-screen revisions. Do not add identity collection to tools/demos that do not need it or restyle unrelated widgets during another task.

- The first slide is the opening skill/identity screen. Keep the widget name in a navy Newsreader heading above the entry sheet, with the small information **i** alongside it (see the card/information standard below). Keep language controls available; use the appropriate hub/back link for the widget.
- Use a white sketched-paper sheet with the existing parchment, navy/brown ink and local notebook fonts. Keep the opening screen concise; remove long instructional lists, series menus and redundant fine print from this sheet.
- In the main/left column, place the activity's catchphrase at the top of the sheet, followed by a short subtitle (for this widget, **Look at the shape**). Beneath it, left-align a bold dark blue **Skill:** label (`--ink-navy: #0F3460`) and place the burnt orange skill statement (`--ink-copper: #A65324`) inline immediately after the colon. Use Caveat at about 30–32px for the label and Plus Jakarta Sans at weight 600 for the statement (about 26–30px on landscape iPads, 24px on phones), with readable wrapping. Keep the short statement prominent: it is the learning goal. Below it, show **First name**, **Last name**, and a required **Class hour** dropdown with an initially blank choice and values **1–8**.
- Label the primary action **Start Skill Practice**. Keep it compact rather than full-width, with the sketched edge and at least a 44px touch target. Use the pale fern wash `--fern-wash: #E0E9E5` (hover `--fern-wash-hover: #D3E2DA`) and dark green lettering `--ink-fern-dark: #24563F`; retain `--ink-fern: #2F6B4F` as the palette's base green. Lighten the fill without reducing the opacity of the lettering or focus outline.
- In the right column, show a compact visual that accurately represents the skill. A transformation illustration must show an actual parent and transformed child of the same function family. Use line styles as well as color to distinguish them; for the first graph-family widget, the parent is dashed blue and the transformed child is solid red. Preserve accurate mathematical geometry and provide an accessible description.
- Directly beneath that visual, label the completion requirements **Goal:**. Display the activity's real target(s) in large, short lines. A minimum total and a streak are separate requirements when both apply. **Never invent a five-answer streak or change scoring to fit the template.** This graph-identification drill specifically requires a streak of **10**; its score is its longest streak out of 10. Other widgets retain their own teacher-defined goals and reported result.
- For scored activities, an optional small line along the bottom may explain the activity's actual scoring method. Keep the main goal prominent and distinguish it from the grade formula. Omit a numeric scoring formula for unscored/completion-only widgets.
- Prioritize landscape iPads and embedded MathBoard dimensions: the skill, identity controls, goal and Start button should fit comfortably. On phones, stack the main content and visual/goal area with natural scrolling; do not shrink text to cram everything into the viewport.
- Keep English/Spanish/tap-to-English behavior, required-field validation, local-only identity, and MathBoard restoration/publication behavior. The shared entry component must not own scoring or native state, publish on mount, upload identity, or add browser persistence.

Repository implementation: `src/components/practice/SkillWelcome.tsx` and `src/components/practice/skill-welcome.css`; `SkillIdentityFields` supplies the common controls. Pass the activity-specific visual, goals and optional score note as content; the calling widget owns the form, reducer and start action. The live reference is `/apps/beta/function-family-graphs`. The approved Star Launch achievement category is documented below.

---
<!-- END:macintodd-widget-welcome -->

<!-- BEGIN:macintodd-widget-cards -->
## Online Widget Card and Information Window

**Approved November 25, 2026.** Apply this design to new cards and requested card revisions. Preserve existing catalog visibility, categories, launch destinations and activity modes; do not bulk-migrate unrelated cards.

- Use the shared sketched-paper card, an accurate compact preview, a navy Newsreader title, and the explicit Practice/Demonstration styling. Directory/topic collections use two columns on wide screens and one on phones. The Beta hub must show the same description even where its card layout differs. Keep experimental widgets in Beta/explicit All views until the teacher requests promotion.
- Replace the main description paragraph with a real **bulleted list** covering three things: what is practiced, how the activity reports a result, and its special features. Keep all bullets visible rather than clipping the list to two lines. Use bold labels and short, readable values. Put longer supporting notes and lesson links in the expandable Details area.
- For function-family activities, label the content bullet **Functions:** and list the actual families. For other subjects, use an accurate **Skills:** or **Content:** label. Do not copy this widget's five-family list into unrelated activities.
- **Scoring:** explains the widget's actual reporting method. For completion-only or untracked tools, say completion-only or unscored rather than inventing a numerical grade. The card does not choose the formula, impose a streak goal or make optional MathBoard counters mandatory.
- **Special Features:** briefly identifies relevant features such as a speed round. Keep the content specific to the activity; do not promise features that have not been implemented.
- Next to the open widget's title, provide a small sketched **i** button with at least a 44px touch target. It opens a compact paper-styled information dialog containing the **same bullets**. Support an accessible name, keyboard operation, close button, Escape dismissal, focus return, English/Spanish and sensible phone sizing. Mirrored read-only views follow the teacher's open/closed state.
- Keep one shared data source for the online card, expanded Details and information dialog. Keep search metadata accurate as well. Preserve full expanded descriptions for existing cards that still use paragraphs. Use native list semantics; never introduce nested links or place the information button inside a navigation link.
- Include the dialog's open/closed state in the existing restorable widget state when MathBoard mirroring is supported. Keep restores quiet, preserve backward compatibility, and do not change scoring fields or rewrite a working bridge for a dialog.

**Current reference — 1. Identify Function Family from Graph:**

- **Functions:** constant, linear, absolute value, quadratic, cubic
- **Scoring:** best streak/10
- **Special Features:** 60-second speed round at end.

Website implementation: `src/app/apps/WidgetCard.tsx` (`WidgetDescription`) and `src/content/practice-apps.ts` (`PracticeApp.descriptionBullets`); Beta and directory views use the same bullets. This widget's source is `src/lib/function-family-graph-info.ts`, reused by `src/app/apps/beta/function-family-graphs/FamilyGraphInformation.tsx`. Its existing optional `customState.state.infoOpen` restores the information window without changing native score/completion fields.

---
<!-- END:macintodd-widget-cards -->

<!-- BEGIN:macintodd-widget-achievements -->
## Achievement Categories

**Approved November 25, 2026.** An achievement category identifies a **visual reward system**. It is separate from a math skill/category filter, MathBoard catalog Category (`pedagogicalWorkflow`), Activity Mode and score-reporting pattern. Register reward systems here as the teacher develops them; do not invent additional categories.

| Approved category | Identifier | Reference |
|---|---|---|
| **Star Launch** | `star-launch` | Gold stars in `/apps/beta/function-family-graphs` |

**Star Launch is currently the only approved achievement category.** The teacher will add variations within this category and develop other categories later. Different colors or parameter settings can be variations of Star Launch; they are not automatically new categories. Do not predefine extra variations or migrate unrelated widgets during another task. The identifier is for documentation/configuration when needed, not a required new MathBoard payload field.

### Star Launch

1. Trigger a reward only when the activity credits a new correct answer. Add the earned star to the current streak row; briefly bounce the new star and flash the current-run stars. Preserve the persistent numbered-streak behavior described above.
2. At the flash, make copies appear **directly on their corresponding row stars**, using the stars' actual screen positions. The copies visibly pop off those stars. Do not spawn them at the top of the page or graph.
3. For streak N, launch N copies subject to a clear cap. The current gold reference caps this at **eight per answer**, using the latest eight source stars for longer runs, and **24 live copies** during rapid answers. Previously finished numbered runs remain unchanged. A miss gives no launch; the next credited run starts again at one copy. Duplicate checks/taps must not duplicate the reward.
4. Give each copy a varied initial speed and angle **up and to the right**, with optional gentle rotation, then let it follow a smooth projectile parabola under constant downward gravity until it exits the app. Use natural physical motion rather than rigid steered waypoints. The current reference varies initial speed 330–520 px/s and angle 32–65°, scaled for viewport size; exact implementation parameters live in `src/app/apps/beta/function-family-graphs/StarRewards.tsx`.
5. Use the activity's approved star color. The current reference uses the existing gold sketched SVG; future colors/settings will be teacher-defined variations. Preserve accurate mathematical graphs underneath the decoration.
6. Keep the stars in front of the app in a decorative, clipped viewport overlay with **pointer-events: none** and **aria-hidden**. Students can tap Next or answer again immediately. Do not add an animation lock, delay the lesson or change the speed-round timer for the reward.
7. Honor reduced motion by retaining the static earned stars and omitting launches/flashes. Clean up finished/interrupted animations and respect the active-copy cap. Use browser animation APIs without per-frame React state or native publications.
8. Reward presentation does not determine grades, question credit, completion or reflections. Use the activity's authoritative results and existing retry/hint rules; never recalculate the reported score from the falling stars. If the activity has no correctness data, do not fabricate counters or force this system onto it.
9. Restore the earned stars, finished-run history, counts and current question through the existing state contract. **Do not replay old launches** on saved-slide restoration or incoming mirrored state; airborne copies are transient local decoration. Preserve no-echo behavior and never publish on animation frames. When an activity has no visible streak row, document an appropriate earned marker as its launch source; the current speed round uses its score display without modifying practice-star history.

Current website reference: `src/app/apps/beta/function-family-graphs/StarRewards.tsx`, `src/app/apps/beta/function-family-graphs/StreakStars.tsx`, `src/lib/function-family-stars.ts` and the widget-local CSS. Preserve the working MathBoard bridge; document future variations with their owning widget while keeping the category name **Star Launch**.

---
<!-- END:macintodd-widget-achievements -->

## Checklist Before Submitting a Widget

**All widgets**
- [ ] Loads cleanly over HTTPS with no mixed-content errors
- [ ] Usable on iPad-sized screens (1024 × 768 minimum) in portrait and landscape
- [ ] No external authentication required — loads without a login prompt
- [ ] `publishState` is **not** called automatically on page load
- [ ] Every `publishState` call is guarded: `if (!window.MathBoardApplet) return`
- [ ] `window.mathBoardAppletSetState` is defined before any async code runs
- [ ] `mathBoardAppletSetState` queues state if the page isn't ready yet (`pageReady` flag)
- [ ] `isRestoring` flag covers both the data restoration and the subsequent render
- [ ] `mathBoardAppletSetState` does **not** call `publish()` (no restoration echo)
- [ ] `customState` contains everything needed to fully restore the student's session
- [ ] Catalog admin page has **Scoring Mode** set to match the widget's tracking pattern

**Scored widgets (Pattern 1) only**
- [ ] `publishState` sends `score` and `maxScore` after every meaningful student action
- [ ] `isComplete: true` is sent only when the student has actually finished — not prematurely on the last attempt if the answer is still wrong
- [ ] Completion condition reflects the widget's real finish state (all correct, explicit submit, etc.)
- [ ] `extraData` keys are descriptive and do not conflict with reserved field names (`score`, `maxScore`, `isComplete`, `scoreDisplay`, `timePerProblem`, etc.)

**Completion-only widgets (Pattern 2) only**
- [ ] `publishState` sends `isComplete: true` when the student finishes
- [ ] The widget shows a visible "Completed" or "Done" screen so the student knows MathBoard recorded their finish
