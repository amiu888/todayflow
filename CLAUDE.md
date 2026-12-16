# TodayFlow

Native macOS task app (SwiftUI + AppKit). The contract is `driver.md` (12 sections).

## Status

Increments 1–8 from `driver.md` §11 are complete and committed:

- Core (entities, use cases, ports), Persistence (GRDB, outbox, FTS), Recognition
  (eleven recognizers + pipeline), Design, Features, Mac composition root,
  TodayFlowAI (OpenAI-compatible client + four AI features), TodayFlowSync (server sync: `SyncClient`, `SyncRunner`).
- `swift build` is warning-free; `swift test` passes **1,112 tests**; the XCUITest suite has 22 cases.
- Daily database backups (keep 7) and JSON/CSV export are implemented (NFR-09).
- Schema v2 adds an append-only `activity` audit table; GRDB repositories record
  who/when/source-app/location for creates, edits, status, links, drops, reminders.
- UI: cinematic dark/light theme, week strip/day planning, future-row priority/
  start/reorder menus, due-soon pulse + banner, window edge/window docking,
  native main menu, minimize-to-menu-bar restore, working trays, Focus mode,
  week/month Calendar window, per-task reminders, XLSX export, estimates/load
  meter, tags editor, Insights, mini calendar corner pinning, attachment Open With
  and per-attachment descriptions. Pin the panel to another app’s left/right/top/
  bottom edge and follow its window; tray windows tile to the right. Priority pills
  use the priority palette. A task can live in only one tray. Outlook/Mail drops
  are summarized into the new `WorkItem.summary` by Apple Intelligence or an
  OpenAI-compatible endpoint (schema v5). Contacts with groups, vCard/CSV and
  macOS Contacts import, duplicate auto/manual merge, many-to-many task links,
  and contact-card drops that create a task and optionally add/group the contact
  (schema v6). Tray windows follow the panel until the user moves a tray window.
  Jira tickets dragged from the web are recognized by issue key, use the card
  summary as the task title, and keep the Jira URL/metadata. The Today header
  has a folder+ project creator; projects are containers and are excluded from
  Today/Upcoming/Calendar/Insights task counts. Optional first-run AI setup
  offers Apple Intelligence, a 533 MB Qwen3.5 0.8B download through Ollama
  (with disk/memory footprint shown), or skip.
- Design references and the token plan live in `docs/design/todayflow-design.md`.
- Installed official Anthropic skills: `frontend-design`, `theme-factory`;
  Superpowers development skills (`test-driven-development`, `systematic-debugging`,
  `verification-before-completion`, `writing-plans`, review skills).
- Sync (1.9.26, schema v9–v10): triggers record changes in `sync_change`; attachment files
  upload/download as blobs; Settings ▸ Sync pairs
  with the self-hosted server in `Server/` (design `docs/sync/PLAN.md`, status `docs/sync/HANDOFF.md`).
  The old `change_outbox` is left as is.
- Obsidian archive: besides the two-way sync note, `ObsidianArchive` (Core) renders every task,
  project, contact and day as a cross-linked note plus `TodayFlow.base`; `ObsidianSyncController`
  writes only changed files, tracked by `ObsidianArchiveManifest` in setting `obsidian_archive`.
- Obsidian via server: transport `.server` sends REST calls to the paired sync server's
  `/v1/obsidian/…` proxy (`Server/…/ObsidianProxy.swift`) with `X-Obsidian-Target`/`-Authorization`;
  the server stores nothing. Local, REST and MCP are unchanged.
- iPhone app (docs/ios/DESIGN.md, iOS/README.md): `Sources/TodayFlowPhone` (every file `#if os(iOS)`),
  `iOS/project.yml` (XcodeGen; team id in ignored `iOS/signing.env`), share extension writes
  `ShareInbox` items to the app group; `SyncController` now lives in TodayFlowFeatures and
  `SecurityKeychainStore` in TodayFlowPersistence so both apps share them. iOS tests: 9, plus
  `iOS/UITests/TourUITests` (scripted flows that also record the website's tutorial clips).
- Trays sync (schema v11): the `work_trays` and `workflow_rules` rows of `setting` sync
  (`SyncedSettings`). Pairing keeps the device's own trays aside (`sync_state` `join:*`), pulls
  the account's, then `SyncStore.finishJoin` merges them (`SyncedSettingsMerge`: by id or name,
  a task stays in one tray, rules follow their trays); after that the list is newest-wins. The
  default "Working tray" is not saved until the user changes trays. Changes an older version
  skipped are listed in `sync_state` `skipped`; `rewindForSkippedChanges` pulls everything
  again once they are known. The iPhone reloads trays on `remoteTraysChanged`. iPhone: tray strip on
  Today, tray detail, Add to Tray in the long-press menu (`PhoneTraysView.swift`).
- Screenshot → task and AI to-dos (iPhone): New Task has a system Paste button (screenshot, link,
  text; `PhonePasteLoader`). `ScreenText` (Features, Vision) reads images on the device;
  `PhoneSmartCapture` gives the words to the title rules and Apple Intelligence (`AppleTaskSuggester`)
  for Paste and Share, and finds to-dos (`ChecklistSuggestions`: `AppleChecklistSuggester`, else the
  rules in Core `TodoExtractor`), shown ticked and saved as the checklist. The task's Checklist has
  "Find To-dos" (description, summary and screenshots) and an "n of m" count. `SmartTitle.fromAI`
  drops ticket numbers an AI made up. Sync: a file over Cloudflare's 100 MB is set aside instead of
  stopping the round; Settings ▸ Sync ▸ Change… switches address without pairing again.
- Log: `ActivityLogModel`/`ActivityLogView` (Mac: header clipboard icon, View ▸ Log ⌘L) and
  `PhoneLogView` (Today ▸ clipboard) list one day's `activity` rows; an entry opens its task.
  Every bottom button of a Mac task window closes it when the action succeeds. iPhone flows:
  `iOS/flows/run.sh` (terminal-phone).
- Add link: `LinkPickerView` (Mac popover from Links ▸ Add link…, iPhone Related ▸ Add Related Task)
  with type-ahead, Open/Closed/All filter, "Related"/"Blocked by", already-linked and "Duplicate?"
  marks (Core `LinkPicker`). It reloads the task list on open. A reverse "related" link is a duplicate.
- Drops: Outlook/Mail messages arrive as file promises. SwiftUI may hand `onDrop` zero providers,
  so `WindowManager.handleDrop`, the capture sheet and the menu-bar icon read
  `DroppedObjectLoader.filePromises(on:)` from the drag pasteboard and `receive` them.
- SharePoint/OneDrive for work links (`SharePointReference`, `SharePointRecognizer`) take the folder or
  file name from the link (`id=`, `file=`, path, or the browser's `public.url-name`) and skip the
  page-title fetch (it is a sign-in page). Folders synced by OneDrive already drop as folders.
- Contacts window (Mac): the sidebar selection is `ContactSidebarItem` (`.all` or a group). Do not put
  `.badge` on a sidebar row: it made "All Contacts" unselectable. Every in-app drag type must be listed in
  `Resources/Info.plist` `UTExportedTypeDeclarations` (`com.todayflow.work-item`, `com.todayflow.contact`),
  or drops are refused; a drop hands the payload back as bytes or a temporary file (`ContactDragPayload.payload(from:)`).
  Schema v12 adds `contact.job_function` (the "Function" field: editor, detail, search, vCard `ROLE`, CSV
  `Function`/`Role`, merge, Obsidian note). Messages float over the lists so rows do not move during a drag.
- Titles: `CreateTask` refuses a title over 200 characters (`CreateTask.maxTitleLength`). Every title the app makes itself (drops, page titles, AI) goes through `SmartTitle.fitted` (120 characters, cut at a word, ends in "…"); the attachment keeps the full name. `CreateTask.Error` is a `LocalizedError`, so a refused save reads as a sentence.
- Task window drafts: text typed but not added (note, note edit, checklist step, subtask) lives in `DetailViewModel.drafts`, not in view `@State`. Save, Complete, Reopen and Move to tomorrow call `commitIncludingDrafts()`. Closing the window or quitting with a draft shows a Save / Don't Save / Cancel sheet (`WindowManager.saveBeforeClosing`). Field edits still save on their own.
- Use-case errors are `LocalizedError` (`UseCaseErrorMessages.swift`); add a sentence there for every new error case. The End-of-Day review clears a row whose task was finished or deleted elsewhere and reloads when its window becomes key. A click on a row's top line (`ReviewTitleButton` → `model.open` → `onOpenTask`) opens the task window; the row stays in the review.
- Contacts speed: the window's columns are separate views (`ContactsSidebar`, `ContactListColumn`/`ContactRows`,
  `ContactsDetailColumn`, `ContactsMessageBanner`), so the row under a drag redraws only the sidebar. Keep `ContactListColumn`'s
  only input the model. A drop of an in-app contact reads `ContactDragSession` (no pasteboard round trip, which waits ~0.5 s
  for the drop animation) and `ContactsViewModel.handleDrop` shows the move from memory first (`applyMove`), then writes it
  (`save`/`write`, one after another); do not call `load()` on a drop. `filteredContacts` is stored and rebuilt by `refilter()`.
  `SqlTimestamp.decode` has a formatter-free reader for the app's own format (the formatter was half of a contacts load).
- Property tests: `Tests/TodayFlowCoreTests/Properties/` (seeded `Gen`, `Property.forAll`;
  `PBT_COUNT`, `PBT_SEED=random`). Found the table backslash and emoji-padding bugs.
- `scripts/testflight.sh` tests, archives and uploads the iPhone app (Claude runs it).
- `-seedSample` (Mac and iPhone, `SampleData`) fills an empty database for screenshots.
- Website (`site/`, not deployed yet): `python3 site/build.py` writes `site/dist` (static; `--serve` previews),
  `python3 site/tools/check.py` checks links, SEO tags and structured data. Text lives in `site/src/content.py`
  and `site/src/pages/`; Mac walkthrough videos are built from screenshots by `site/tools/walkthrough.py`
  (`site/walkthroughs/*.json`); iPhone clips come from `iOS/UITests/TourUITests`. The publisher shown is "Miu Labs"; no personal names on the site.

`./scripts/build-app.sh` wraps the executable in a Developer ID-signed `.app`
(hardened runtime). `scripts/package-dmg.sh` notarizes and staples the DMG when
`NOTARY_PROFILE` is set; the 1.9.33 DMG is notarized. Known follow-ups: XCUITests +
performance gates, live Markdown rendering and inline images in the detail
description. ⌘V in a task or New Task window attaches the clipboard (image, file,
link); the Today list and All Tasks have a hide/show filter for tasks in trays.
New tasks start at the top of the current hour and a due time is always after
the start (`TaskSchedule`). The header calendar strip pages by week or month,
with a dot and a top-3 hover list per day. Trays start folded to name + count
chips. View ▸ Task History (⌘9) lists every task newest first with All / Due
today / Past / Completed and a date range. `DueNudgeController` shows an animated
popup as a task crosses 12 h, 5 h and 1 h before due (View ▸ Due-Soon Popups;
`-previewDueNudge 1|5|12` on the command line shows a sample).

## Context rules (keep sessions small)
- Never read or search inside: `.build/`, `DerivedData/`, `Pods/`, `*.sqlite`, `*.xcodeproj/project.pbxproj`.
- Read large files in line ranges, or grep for the symbol you need, instead of whole files.
- One focused task per session; commit per increment.
