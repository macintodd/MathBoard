# MathBoard Web Widget Integration — Complete Specification (v3)

You are adding MathBoard score reporting to an existing web quiz/activity widget built with Next.js/React. Use the modular Firebase JS SDK (v9+). Keep the collection paths, field names, and SHA-256 hash exactly as written.

Privacy note: No student names go to Firestore (SOPPA compliance). The name the student enters stays in browser memory only, used for their local completion record. MathBoard matches the ID hash to the student's name on the teacher's iPad using the local class roster.

---

## Two-mode system — set once per widget file

    const WIDGET_ID = "a2-transformations-quiz"   // unique slug, used as Firestore doc ID in no-code mode
    const REQUIRES_TEST_CODE = false               // true for formal quizzes/tests

REQUIRES_TEST_CODE = false: student never types a code. Firestore document ID is always WIDGET_ID.
REQUIRES_TEST_CODE = true: teacher announces a short code (e.g. "MATH3"). Student types it. Firestore document ID is that code uppercased.

For the a2-transformations-quiz, use REQUIRES_TEST_CODE = false.

---

## Firebase setup (modular SDK v9+)

    import { initializeApp } from "firebase/app"
    import { getAuth, signInAnonymously } from "firebase/auth"
    import { getFirestore } from "firebase/firestore"

    const FIREBASE_CONFIG = {
      apiKey: "FILL_IN",
      authDomain: "FILL_IN",
      projectId: "FILL_IN",
      appId: "FILL_IN"
    }

    const app = initializeApp(FIREBASE_CONFIG)
    const auth = getAuth(app)
    const db = getFirestore(app)

    await signInAnonymously(auth)

The owner will supply the four config values from the Firebase Console (Project Settings → Your apps → Firebase SDK snippet).

Also verify in Firebase Console:
- Authentication → Sign-in method → Anonymous is ENABLED
- Authentication → Settings → Authorized domains includes www.macintodd.net

---

## Login form fields

- First Name (text)
- Last Name (text)
- Macintodd ID (text, label it exactly "Macintodd ID")
- Test Code (text) — only show when REQUIRES_TEST_CODE is true, hide completely otherwise

Class hour is not collected. MathBoard derives the classroom from the Macintodd ID when it resolves the hash against the local roster.

---

## SHA-256 hash — must match MathBoard exactly

    async function hashMacintoddID(rawID) {
      const normalized = rawID.trim().toLowerCase()
      const encoded = new TextEncoder().encode(normalized)
      const buffer = await crypto.subtle.digest("SHA-256", encoded)
      return Array.from(new Uint8Array(buffer))
        .map(b => b.toString(16).padStart(2, "0"))
        .join("")
    }

Lowercase hex output. Must match exactly — MathBoard uses the identical algorithm on the iPad.

---

## Session object — memory only

    let SESSION = null

Never put SESSION in localStorage. Memory-only prevents a second tab from silently inheriting the session.

---

## Login function

    import {
      doc, getDoc, setDoc, updateDoc,
      collection, serverTimestamp
    } from "firebase/firestore"

    async function login(firstName, lastName, macintoddID, testCode = "") {
      const hash = await hashMacintoddID(macintoddID)
      const code = REQUIRES_TEST_CODE ? testCode.trim().toUpperCase() : WIDGET_ID

      // 1. Read assignment document — check isOpen
      let assignmentSnap
      try {
        assignmentSnap = await getDoc(doc(db, "browserAssignments", code))
      } catch (e) {
        showError("Could not connect. Check your internet and try again.")
        return
      }
      if (!assignmentSnap.exists()) {
        showError(REQUIRES_TEST_CODE
          ? "Invalid test code. Check with your teacher."
          : "This activity is not currently available.")
        return
      }
      if (!assignmentSnap.data().isOpen) {
        showError("This assignment is closed.")
        return
      }

      // 2. Claim a session
      // Document ID = hash. If create fails, the hash is not in the roster.
      // ownerUID binds this session to this anonymous Firebase user.
      const sessionRef = doc(db, "browserAssignments", code, "sessions", hash)
      const sessionToken = crypto.randomUUID()
      const uid = auth.currentUser.uid

      let existing
      try {
        existing = await getDoc(sessionRef)
      } catch (e) {
        showError("ID not recognized. Check your Macintodd ID and try again.")
        return
      }

      if (existing.exists()) {
        const data = existing.data()
        const lastActive = data.lastActiveAt?.toDate() ?? new Date(0)
        const ageMinutes = (Date.now() - lastActive.getTime()) / 60000

        if (!data.isComplete && ageMinutes < 15) {
          showError("This Macintodd ID is already active on another device. If that is you, wait a moment and try again, or find your teacher.")
          return
        }
        // Stale or complete session — take it over
        await updateDoc(sessionRef, {
          sessionToken,
          ownerUID: uid,
          lastActiveAt: serverTimestamp(),
          isComplete: false
        })
      } else {
        try {
          await setDoc(sessionRef, {
            sessionToken,
            ownerUID: uid,
            createdAt: serverTimestamp(),
            lastActiveAt: serverTimestamp(),
            isComplete: false
          })
        } catch (e) {
          // create rejected by security rules = hash not in roster
          showError("Macintodd ID not recognized. Check your ID and try again.")
          return
        }
      }

      SESSION = { code, hash, sessionToken, firstName, lastName }
      startHeartbeat()

      // 3. Check for saved progress
      const progressRef = doc(db, "browserAssignments", code, "progress", hash)
      const progressSnap = await getDoc(progressRef)
      if (progressSnap.exists()) {
        const saved = progressSnap.data()
        const savedDate = saved.savedAt?.toDate()
        const dateLabel = savedDate ? savedDate.toLocaleString() : "earlier"
        offerResume(JSON.parse(saved.progressData), dateLabel)
        // Show two buttons:
        //   "Resume from where you left off (saved [dateLabel])" → startQuiz(savedState)
        //   "Start over" → startQuiz() with no argument
      } else {
        startQuiz()
      }
    }

---

## Save progress to Firestore

Call this every time quiz state changes (replaces localStorage.setItem).
Progress data must never include the student's name.

    import { doc, setDoc, serverTimestamp } from "firebase/firestore"

    async function saveProgress(quizStateObject) {
      if (!SESSION) return
      const { code, hash } = SESSION
      await setDoc(doc(db, "browserAssignments", code, "progress", hash), {
        progressData: JSON.stringify(quizStateObject),
        savedAt: serverTimestamp()
      })
      localStorage.setItem("quizProgress_" + WIDGET_ID, JSON.stringify(quizStateObject))
    }

---

## Heartbeat — keep session alive

    let _heartbeatTimer = null

    function startHeartbeat() {
      _heartbeatTimer = setInterval(async () => {
        if (!SESSION) return
        const { code, hash } = SESSION
        await updateDoc(doc(db, "browserAssignments", code, "sessions", hash), {
          lastActiveAt: serverTimestamp()
        })
      }, 60000)
    }

    function stopHeartbeat() {
      clearInterval(_heartbeatTimer)
      _heartbeatTimer = null
    }

---

## Submit final score

Call this when the quiz ends and the score is final.
metadata is optional — pass any extra stats as string values.
No selfReportedName goes to Firestore.

    import { doc, collection, setDoc, updateDoc, serverTimestamp } from "firebase/firestore"

    async function submitScore(score, possible, metadata = {}) {
      if (!SESSION) return
      const { code, hash, sessionToken } = SESSION
      stopHeartbeat()

      const submissionID = crypto.randomUUID()
      const metadataStrings = {}
      for (const [k, v] of Object.entries(metadata)) {
        metadataStrings[k] = String(v)
      }

      await setDoc(doc(db, "browserAssignments", code, "submissions", submissionID), {
        id: submissionID,
        alternateIDHash: hash,
        score,           // integer
        possible,        // integer > 0
        submittedAt: serverTimestamp(),
        metadata: metadataStrings
      })

      await updateDoc(doc(db, "browserAssignments", code, "sessions", hash), {
        isComplete: true,
        sessionToken
      })

      // For REQUIRES_TEST_CODE = false (activity widgets):
      // Let the quiz show its normal ending (reflection ratings, completion record, etc.)
      // The name the student entered is available in SESSION.firstName / SESSION.lastName
      // for display in the local completion record — it was never sent to Firestore.

      // For REQUIRES_TEST_CODE = true (formal quizzes/tests):
      // Show a confirmation screen — see the test widget specification for details.
    }

---

## MathBoard behavior — answers to your questions

Which metadata keys does MathBoard display?
MathBoard stores all metadata keys as raw key-value strings. The teacher UI for displaying them is not yet built. Send whatever keys are meaningful for the quiz. All will be preserved and displayed when the teacher UI is added.

Reflection answers go in metadata too. Put each reflection response as a string value in the metadata dict. No names are attached — just the hash and the answer. Example:

    submitScore(score, possible, {
      "reflection1": "I think I understand transformations better now",
      "reflection2": "Vertical shifts still confuse me",
      "confidence": "3"
    })

The existing security rules already accept any metadata content — no rule changes are needed for reflections.

Does MathBoard keep every submission or only the first?
MathBoard keeps every submission permanently. The security rules set allow update/delete to false on submissions, so each is immutable. If a student retakes the quiz, a new submission document is created with a new UUID. The teacher UI will show all submissions per student.

---

## Wiring into the existing quiz — three changes only

1. Login form submit → call login(firstName, lastName, macintoddID, testCode)
   Only start the quiz from inside that function after session claiming succeeds.

2. Wherever quiz state is saved (localStorage.setItem) → also call saveProgress(currentState)

3. Wherever the quiz currently shows final results → call submitScore(score, possible, optionalMetadata)
   The quiz's normal ending screen (reflection ratings, completion record) continues unchanged.
   SESSION.firstName and SESSION.lastName are available for the local completion record display.

---

## Firestore security rules — complete browserAssignments block

Replace the entire browserAssignments match block in your firestore.rules file with this.
Do not change anything else in the file.

    match /browserAssignments/{code} {
      function assignmentRef() {
        return /databases/$(database)/documents/browserAssignments/$(code);
      }
      function rosterRef() {
        return /databases/$(database)/documents/browserAssignments/$(code)/private/roster;
      }
      function sessionRef(hash) {
        return /databases/$(database)/documents/browserAssignments/$(code)/sessions/$(hash);
      }
      function assignmentIsOpen() {
        return get(assignmentRef()).data.isOpen == true;
      }
      function hashIsAllowed(hash) {
        return hash in get(rosterRef()).data.allowedAlternateIDHashes;
      }
      function isSessionUIDOwner(hash) {
        return signedIn()
          && exists(sessionRef(hash))
          && get(sessionRef(hash)).data.ownerUID == request.auth.uid;
      }

      allow get: if signedIn();
      allow list: if signedIn() && resource.data.teacherFirebaseUID == request.auth.uid;
      allow create: if signedIn()
        && request.resource.data.teacherFirebaseUID == request.auth.uid
        && request.resource.data.widgetURL is string
        && request.resource.data.isOpen is bool;
      allow update: if signedIn() && resource.data.teacherFirebaseUID == request.auth.uid;
      allow delete: if signedIn() && resource.data.teacherFirebaseUID == request.auth.uid;

      match /private/{privateDoc} {
        allow read, write: if signedIn()
          && get(assignmentRef()).data.teacherFirebaseUID == request.auth.uid;
      }

      match /sessions/{sessionHash} {
        function sessionIsStale() {
          return request.time > resource.data.lastActiveAt + duration.value(15, 'm');
        }
        function isCurrentSessionOwner() {
          return signedIn() && resource.data.ownerUID == request.auth.uid;
        }

        allow get: if signedIn();
        allow list: if signedIn()
          && get(assignmentRef()).data.teacherFirebaseUID == request.auth.uid;
        allow create: if signedIn()
          && assignmentIsOpen()
          && hashIsAllowed(sessionHash)
          && request.resource.data.sessionToken is string
          && request.resource.data.ownerUID == request.auth.uid;
        allow update: if signedIn()
          && hashIsAllowed(sessionHash)
          && request.resource.data.ownerUID == request.auth.uid
          && (isCurrentSessionOwner() || sessionIsStale() || resource.data.isComplete == true);
        allow delete: if signedIn()
          && get(assignmentRef()).data.teacherFirebaseUID == request.auth.uid;
      }

      match /progress/{sessionHash} {
        allow get: if isSessionUIDOwner(sessionHash)
          || (signedIn() && get(assignmentRef()).data.teacherFirebaseUID == request.auth.uid);
        allow list: if signedIn()
          && get(assignmentRef()).data.teacherFirebaseUID == request.auth.uid;
        allow write: if signedIn()
          && assignmentIsOpen()
          && isSessionUIDOwner(sessionHash);
        allow delete: if signedIn()
          && get(assignmentRef()).data.teacherFirebaseUID == request.auth.uid;
      }

      match /submissions/{submissionID} {
        function submissionIsValid() {
          return request.resource.data.alternateIDHash is string
            && request.resource.data.score is int
            && request.resource.data.possible is int
            && request.resource.data.possible > 0
            && request.resource.data.score >= 0
            && request.resource.data.score <= request.resource.data.possible;
        }

        allow get, list: if signedIn()
          && get(assignmentRef()).data.teacherFirebaseUID == request.auth.uid;
        allow create: if signedIn()
          && assignmentIsOpen()
          && hashIsAllowed(request.resource.data.alternateIDHash)
          && isSessionUIDOwner(request.resource.data.alternateIDHash)
          && submissionIsValid();
        allow update, delete: if false;
      }
    }

---

## Macintodd ID format note

Current format is PREFIX-XXXXX where the suffix is 5 characters from a 32-character alphabet (about 33 million combinations per prefix). This is sufficient to prevent casual guessing for a class of 30 students. If shorter or purely numeric IDs are ever used, increase the suffix length to at least 8 characters.
