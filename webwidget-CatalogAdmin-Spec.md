# MathBoard Web Widget Catalog Admin — Field Specification

**For use by the AI assisting with web widget registration.**

This document describes every field in the MathBoard Catalog Admin page (`tools/catalog-admin.html`), what each field writes to Firestore, and how MathBoard uses that data at runtime. Read this before registering a new web widget or modifying an existing one.

---

## Access

The admin page is a standalone HTML file at `tools/catalog-admin.html` in the project repository. Open it directly in a browser — it signs in to Firebase and writes to the `mathtivityCatalog` Firestore collection. Only accounts with write permission can save entries.

---

## Field Reference

### Title
- **Field ID**: `f-title`
- **Firestore key**: `title`
- **Required**: Yes
- **Notes**: Shown in the MathBoard catalog list, the teacher's library drawer, and the live progress dashboard. Use a clear, descriptive name. The Firestore document ID is derived from this title as a slug (`remote.multiplication-minute`), so it is stable across edits.

---

### Widget URL
- **Field ID**: `f-url`
- **Firestore key**: `webAppletURL` (also written into `jsonStoragePath` as `webapplet://<url>`)
- **Required**: Yes
- **Notes**: The public HTTPS URL of the web widget. MathBoard loads this URL in a WKWebView. The `webapplet://` prefix in `jsonStoragePath` signals MathBoard to treat this as a remote web applet rather than a Firestore Storage download. Test the URL in a browser before registering — it must load without authentication.

---

### Preferred Width / Height
- **Field IDs**: `f-width`, `f-height`
- **Firestore keys**: `preferredWidth`, `preferredHeight`
- **Required**: No (default: 800 × 560)
- **Notes**: The initial size of the widget when placed on a teacher's canvas, in logical points. These are the actual rendered dimensions on the canvas (not fullscreen — that is always device-width × device-height for the student). Choose values that match the widget's natural layout. Common values:
  - Compact (bell ringers): 700 × 480
  - Standard (practice): 820 × 560
  - Wide (graphs/lesson): 1000 × 640

---

### Category
- **Field ID**: `f-workflow`
- **Firestore key**: `pedagogicalWorkflow`
- **Required**: Yes
- **Options and their internal values**:

| Displayed label | Firestore value | Tracking pattern | Scoring Mode |
|---|---|---|---|
| Bell Ringers & Exit Slips | `bellRingerExitTicket` | Scored (Pattern 1) | `scored` |
| Concept Widgets | `conceptualInteractive` | No Tracking (Pattern 3) | `demo` |
| Practice | `assessment` | Scored (Pattern 1) | `scored` |
| Skill Drills | `skillDrill` | Scored (Pattern 1) | `scored` |
| Lesson Widgets | `lessonWidget` | Completion Only or Scored (Pattern 2 or 1) | `scored` |
| Class Play | `classPlay` | Completion Only or No Tracking (Pattern 2 or 3) | `scored` or `demo` |
| Tools | `tools` | No Tracking (Pattern 3) | `demo` |

See `webwidget-Design-Guidelines.md` for a full description of each tracking pattern.

- **How MathBoard uses it**: Determines which section of the library catalog the widget appears in. The tracking pattern column above is a recommendation — the final choice belongs to the widget developer based on the widget's actual behavior.

---

### Scoring Mode
- **Field ID**: `f-mode`
- **Firestore key**: `mode`
- **Required**: Yes
- **Options**:
  - `demo` — No dashboard reporting. Widget appears in the catalog but the teacher's live progress view will not show any data for it. Use only for **No Tracking** widgets (Pattern 3 in `webwidget-Design-Guidelines.md`) — concept explorers, tools, and generators where there is nothing for a teacher to monitor.
  - `scored` — The widget reports to the teacher's live progress dashboard. Use for both **Scored** widgets (Pattern 1) and **Completion-Only** widgets (Pattern 2). For scored widgets, the dashboard shows the numeric score. For completion-only widgets (which send `isComplete: true` but no score fields), the dashboard shows "Completed" with no score fraction.
- **Important**: Do not set `mode: "demo"` for completion-only widgets — the teacher will never see that students finished. Use `scored` so MathBoard surfaces the completion status on the dashboard. Setting `mode: "scored"` while the widget sends no progress data at all results in the widget appearing as "not started" on the dashboard until the student interacts with it — this is expected and not an error.

---

### Topic
- **Field ID**: `f-topic`
- **Firestore key**: `topic`
- **Required**: Yes
- **Notes**: The math topic or subject area. Used for catalog search and filtering. Examples: `Arithmetic`, `Algebra`, `Geometry`, `Statistics`. Use a consistent, broad term — not a specific standard code.

---

### Course (optional)
- **Field ID**: `f-course`
- **Firestore key**: `course`
- **Required**: No
- **Notes**: Optional course-level specificity, e.g. `Algebra 2`, `Precalculus`, `8th Grade Math`. Leave blank for general-use widgets.

---

### Description
- **Field ID**: `f-description`
- **Firestore key**: `description`
- **Required**: No
- **Notes**: A short description shown in the catalog detail view. Describe what the student does, not what the widget is. Example: "Students practice identifying domain and range from function graphs with immediate feedback."

---

### Tags
- **Field ID**: `f-tags`
- **Firestore key**: `tags`
- **Required**: No (but recommended)
- **Notes**: Comma-separated keywords for catalog search. Include the topic, relevant standards terms, and the interaction style. Example: `algebra, slope, linear equations, graphing, practice`. Lowercase, no punctuation beyond commas.

---

### Availability (Scope)
- **Field ID**: `f-scope` (hidden input, set by clicking scope tiles)
- **Firestore key**: `scope`
- **Options**:
  - `global` — Visible to all MathBoard teachers in the shared catalog.
  - `private` — Visible only in the catalog of the teacher who registered it. (Note: the app-side filtering for private items is a known pending feature — currently all signed-in teachers can see all items. Use `private` for drafts or personal widgets you are still testing.)
  - `website` — Not added to the MathBoard catalog at all. Used for widgets that are linked from the macintodd.net website but not intended for classroom use.
- **Notes**: `website` scope sets `isPublished: false`, which prevents the entry from appearing in the MathBoard catalog regardless of other settings.

---

### Published
- **Field ID**: `f-published` (checkbox)
- **Firestore key**: `isPublished`
- **Notes**: Controls whether the widget appears in the MathBoard catalog. Unchecking this hides the widget without deleting it. Automatically set to `false` when scope is `website`.

---

## Firestore Document Structure

A saved web widget entry contains the following fields in the `mathtivityCatalog` collection:

```json
{
  "title":               "Multiplication Minute",
  "topic":               "Arithmetic",
  "course":              null,
  "description":         "Students answer multiplication facts under time pressure.",
  "tags":                ["arithmetic", "multiplication", "fluency", "skill drill"],
  "catalogKind":         "remoteWebApplet",
  "activityType":        "multipleChoice",
  "mode":                "scored",
  "pedagogicalWorkflow": "skillDrill",
  "isPublished":         true,
  "schemaVersion":       1,
  "version":             1,
  "webAppletURL":        "https://macintodd.net/apps/multiplication-minute",
  "jsonStoragePath":     "webapplet://https://macintodd.net/apps/multiplication-minute",
  "preferredWidth":      820,
  "preferredHeight":     560,
  "scope":               "global",
  "updatedAt":           "<server timestamp>"
}
```

**Fields MathBoard reads at runtime:**

| Field | Used for |
|---|---|
| `webAppletURL` | URL loaded in WKWebView |
| `jsonStoragePath` | `webapplet://` prefix triggers remote applet path in app code |
| `preferredWidth` / `preferredHeight` | Initial canvas widget size when placed by teacher |
| `pedagogicalWorkflow` | Catalog section placement; scoring expectation |
| `mode` | Whether score data is collected from `publishState` |
| `title` | Display name throughout the app |
| `isPublished` | Whether the widget appears in the library drawer |
| `scope` | Visibility filtering (full enforcement pending) |

**Fields not currently used by the app** (stored for future use or website display only):
- `topic`, `course`, `description`, `tags`, `activityType`, `schemaVersion`, `version`

---

## Document ID Convention

Document IDs follow the pattern `remote.<slug>` where `<slug>` is the title lowercased with non-alphanumeric characters replaced by hyphens. Example: "Multiplication Minute" → `remote.multiplication-minute`.

The ID is set once when the entry is first saved and never changes on subsequent edits. Changing the title does not change the document ID.

---

## Known Limitations

1. **Private scope not enforced in-app**: Items with `scope: "private"` are currently visible to all signed-in teachers. A `teacherUserID` field and compound Firestore query are needed to enforce this. Use `private` as a "draft" flag for now.

2. **`mode` field not wired to in-app scoring gate**: Setting `mode: "demo"` does not currently prevent a web widget from reporting score data if the widget sends `totalItems`. The score gate is entirely controlled by whether the widget calls `publishState` with scoring fields. When registering a demo/concept widget, make sure the widget itself does not send `totalItems`.

3. **`activityType` is a placeholder**: Web applets always write `activityType: "multipleChoice"` regardless of their actual interaction type. This field is used by native JSON widgets and is not meaningful for web applets.
