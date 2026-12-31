# Prior art

Other people solving the same problem — local CLI/agent access to Apple's apps.
Kept so that when we add a feature we check whether someone has already hit the
wall we're about to walk into.

**Metrics gathered 2026-07-27** and not maintained automatically; re-run the
commands at the bottom before trusting them. Everything below distinguishes what
was verified by reading code from what is only inferred from metadata — the
whole value of this file is that it doesn't guess.

## The field

| Project | Lang | ★ | Created | Last push | Notes |
|---|---|---|---|---|---|
| [supermemoryai/apple-mcp](https://github.com/supermemoryai/apple-mcp) | TypeScript | 3127 | 2025-02-19 | 2025-08-11 | **archived 2026-01-01** |
| [omarshahine/apple-pim](https://github.com/omarshahine/apple-pim) | Swift | 7 | 2026-01-22 | 2026-07-20 | largest codebase here |
| [FradSer/mcp-server-apple-events](https://github.com/FradSer/mcp-server-apple-events) | TypeScript | 172 | 2025-02-14 | 2026-07-07 | Swift EventKit backend |
| [BRO3886/ical](https://github.com/BRO3886/ical) | Go | 68 | 2026-02-11 | 2026-06-21 | calendar only |
| [schappim/ekctl](https://github.com/schappim/ekctl) | Swift | 55 | 2026-01-21 | 2026-06-10 | no license |
| [more-io/claude-apple-bridges](https://github.com/more-io/claude-apple-bridges) | Swift | 29 | 2026-02-22 | 2026-07-03 | closest peer |
| [mattt/iMCP](https://github.com/mattt/iMCP) | Swift | — | — | — | **a menu-bar APP**, sandboxed |
| [psychquant/che-ical-mcp](https://github.com/psychquant/che-ical-mcp) | Swift | — | — | — | **settled our TCC wall** |

## Per project

### apple-mcp — the popular one, and dead

MCP server over Messages, Notes, Contacts, Mail, Reminders, Calendar, Maps.
By far the most adopted (3.1k stars) and **archived on 2026-01-01**, last pushed
2025-08-11. Treat as a museum piece, not a dependency.

Worth it for: **Maps**, now the only surface nothing here covers. Messages was
the other one until we built it — `chat.db` is readable the same way
`NoteStore.sqlite` is, and [`apple-messages-store.md`](apple-messages-store.md)
records what that took. Its per-app implementation is still unread, so whether
it decodes `attributedBody` at all is unknown; a Messages reader that does not
is missing ~4% of a long-lived store without saying so.

*Not verified:* its per-app implementation. The README doesn't say and the file
listing (`utils/{calendar,contacts,mail,maps,message,notes,reminders}.ts`)
doesn't either. If it turns out to be AppleScript throughout, assume it carries
every trap in [CLAUDE.md](../CLAUDE.md) — the Mail compose bugs, the 120s
AppleScript timeout that returns `[]`, the CardDAV `removeMember` no-op — none
of which are visible without testing writes against real data.

### apple-pim — the most substantial peer

300 files, ~40 test files, SwiftPM package plus a `helper/Info.plist`, pushed
2026-07-20. Spawns native Swift binaries (calendar, reminders, contacts, mail)
against EventKit and the Contacts framework — the same architecture as this
repo.

The `helper/` bundle is worth reading if we ever revisit TCC: an app bundle is
the other way to get a stable TCC identity, versus the disclaim trick we use.

*Verified by reading `swift/Sources/MailCLI/` — and we took the idea:*

- **Its mail reads do not use AppleScript.** `EnvelopeIndex.swift` opens
  `~/Library/Mail/V*/MailData/Envelope Index` read-only and joins
  `messages`/`message_global_data`/`subjects`/`addresses`/`mailboxes`;
  `EmlxReader.swift` parses bodies off disk. A `--engine auto|sqlite|jxa` flag
  runs SQLite first and falls back to JXA on any throw. This is a better idea
  than anything we had for mail and **we now do the same** — see
  [`apple-mail-store.md`](apple-mail-store.md). Their `emlxSubpath` digit
  scheme is correct; we re-derived it against a real store and it matches.
- **No `responsibility_spawnattrs_setdisclaim`** anywhere in the repo, so its
  Full Disk Access is terminal-attributed, same as ours.

Where we went further, having hit these on real data:

- **Content search.** They punt `--field content` back to JXA because the index
  has no bodies (`SQLiteEngine.swift:154`). We scan the `.emlx` files instead,
  concurrently and newest-first with early exit — full-text over a 41k store in
  ~9s worst case. This was the biggest win available and they left it.
- **WAL staleness.** Opening the index with `immutable=1` silently hides
  everything in the write-ahead log, which on this machine was 2.2 MB of the
  most recent mail. We open `mode=ro` so SQLite replays it, treat `immutable=1`
  as a fallback, and report the result as stale when we use it.
- **Account names.** They read `ZACCOUNTDESCRIPTION` from the child account row
  in `Accounts4.sqlite`; on this machine that is empty for every IMAP account
  and the real name lives on `ZPARENTACCOUNT`. Without the join you get UUIDs
  where the user expects names.
- **Trash/junk spellings.** Theirs lists junk names only; trash is
  `Deleted Messages` / `Deleted Items` / `[Gmail]/Trash` depending on account
  type, and missing one leaks deleted mail into results.

*Still not verified:* its calendar, reminders and contacts behaviour.

### claude-apple-bridges — closest to us in intent

Swift CLIs over Reminders, Calendar, Contacts, Notes, Mail, plus a `tmux-bridge`
we have no equivalent of. Ships a Claude skill, like we do. Solo project (54 of
55 commits by one person), but disciplined: 28 tagged releases in five months.

*Verified by reading the source and Makefile:*

- Compiles each single-file `.swift` with `swiftc`, embeds an `Info.plist` via
  `-sectcreate`, and codesigns with its own identifier
  (`com.claude.contacts-bridge`). **Independently arrived at the same usage-
  description approach we did** — good corroboration that it's correct.
- **No `responsibility_spawnattrs_setdisclaim`.** Its grants are still
  attributed to the calling terminal, so it has the failure we fixed in
  26.727.9: works in one terminal, silently denied in another.
- **No contacts groups at all** — no `CNGroup`, `addMember` or `removeMember` —
  so it never met the CardDAV silent no-op.
- Testing is one 188-line `test.sh`, ~13 assertions.

**Idea worth taking:** its newest commit is `fix(contacts): update appends
instead of replacing + add remove command`. That is the opposite of our
semantics — we document "multi-value flags replace, they don't append" as a
sharp edge. Theirs is arguably the safer default: ours means an agent that
passes `--email` without reading the contact first silently destroys the other
addresses. Changing it would break existing behaviour, so it needs a decision,
not a drive-by.

### che-ical-mcp — 🛑 it answered the question that cost us a day

Calendar and Reminders MCP server, native Swift EventKit, Developer ID signed
and notarized. **Read this one before touching TCC again.**

🛑 **It reports two entitlements as load-bearing for a NON-sandboxed Developer
ID binary**, `com.apple.security.personal-information.calendars` and
`.addressbook`:

> "ad-hoc signed binaries cannot trigger Calendar / Reminders TCC permission
> dialogs" on macOS 26

**We had ruled those out as sandbox-only, on the design doc's word, and the doc
was wrong.** Without them `app/AppleTools.app` could not obtain Calendar or
Contacts at all: no dialog ever appeared, notarized or not, before or after a
reboot, and every request answered `refused` or `Access Denied`. Adding the two
entitlements granted both immediately. Full record in
[`../app/README.md`](../app/README.md).

⚠️ **Its `--setup` flag is the other idea worth having.** It runs the
authorization request "inside a foreground `NSApplication` so EventKit's
Calendar TCC modal actually presents", for launchd, cron and SSH callers that
cannot show a dialog. We reached the same conclusion independently and switched
the app's activation policy to `.regular` while asking — which was **not** what
fixed it here, but is still correct.

⚠️ **It also confirms the attribution rule from the other side**: the dialog
belongs to the parent application, so the same binary prompts under Claude
Desktop and Terminal and stays silent under VS Code. Its workaround is editing
VS Code's `Info.plist` and re-signing it, which it calls brittle. Our disclaim
trick is the better answer to the same problem.

### iMCP — the MCP server that IS an app

Menu bar app by Matt Thompson, over Messages, Contacts, Reminders and more. The
closest thing to `app/` in shape, and it makes the opposite call on the one
decision that governs everything.

- 🛑 **It runs in the App Sandbox.** Our design doc rules that out, because the
  sandbox denies `~/Library/Mail`, `chat.db`, `NoteStore.sqlite` and
  `MapsSync_0.0.1` regardless of Full Disk Access. iMCP gets at the Messages
  database a different way: the user picks the file, and "macOS adds that file
  to the app's sandbox". ⚠️ **That is a route we have not costed** — a
  user-selected file plus a security-scoped bookmark, versus one Full Disk
  Access grant. It would make a Mac App Store build conceivable.
- **The app holds every grant and provides the UI for them**, which is the same
  conclusion `app/` reached: "iMCP.app provides UI for configuring services
  and — most importantly — a means of interacting with macOS system
  permissions."
- ⚠️ **Its transport is worth knowing and is not what we would pick.** The app
  bundles `imcp-server`, a CLI that relays stdio to the app **over the local
  network with Bonjour** (`_mcp._tcp`). We use a 0600 Unix socket, deliberately:
  the index answers with the plaintext-derived vectors of every indexed
  message, and a bad bind address would put that corpus on the network.

### mcp-server-apple-events

MCP server for Reminders and Calendar with a standalone Swift EventKit backend;
108 files, ~37 test-ish, `scripts/event-Info.plist`. Actively pushed
2026-07-07. Same embedded-plist approach again.

### ical

Go, EventKit via cgo, calendar only, 85 files with ~14 test files. Full CRUD,
natural-language dates, recurrence, and **import/export** — relevant now that we
have vCard export but no import. Claims ~3000× faster than AppleScript, which
matches why we moved off AppleScript for Calendar.

### ekctl

Small Swift CLI for Calendar and Reminders over EventKit with JSON output; 17
files, one test file. Same `Info.plist` + `Package.swift` shape as ours.
**No license file** — don't copy code from it.

## Notes specifically — the write side

**Gathered 2026-07-28.** The survey above is about the suite as a whole; this
section is about one question: *has anyone solved writing to Apple Notes better
than we have?* Notes has its own ecosystem, separate from the six-app projects
above, and it splits in three: **forensic readers** that decode
`NoteStore.sqlite` and never write, **AppleScript wrappers** that write and
carry every trap we documented, and — added 2026-08-26 — **one CloudKit client**
that writes from a machine that is not a Mac at all.

⚠️ **It said "splits cleanly in two" until 2026-08-26.** A taxonomy in a survey
is a claim about what nobody has built, and it ages worse than any measurement
in this file.

| Project | Lang | ★ | Last push | License | Writes? |
|---|---|---|---|---|---|
| [coddingtonbear/icloud-md](https://github.com/coddingtonbear/icloud-md) | TS | — | 2026 | MIT | **yes — CloudKit, off-Mac, two-way** |
| [threeplanetssoftware/apple_cloud_notes_parser](https://github.com/threeplanetssoftware/apple_cloud_notes_parser) | Ruby | 537 | 2026-07-25 | MIT | no — forensic reader |
| [antoniorodr/memo](https://github.com/antoniorodr/memo) | Python | 316 | 2026-07-28 | Apache-2.0 | **yes, incl. image-preserving edit** |
| [RhetTbull/macnotesapp](https://github.com/RhetTbull/macnotesapp) | Python | 268 | 2026-01-29 | MIT | yes — ScriptingBridge |
| [dunhamsteve/notesutils](https://github.com/dunhamsteve/notesutils) | Python | 250 | 2022-12-06 | MIT | no — the original protobuf write-up |
| [RhetTbull/apple-notes-parser](https://github.com/RhetTbull/apple-notes-parser) | Python | — | 2026 | MIT | no — but has version-pinned fixtures |
| [xwmx/notes-app-cli](https://github.com/xwmx/notes-app-cli) | Shell | 83 | 2025-09-16 | GPL-2.0 | yes — thin AppleScript |
| [JaviSoto/apple-notes-cli](https://github.com/JaviSoto/apple-notes-cli) | Rust | 1 | 2025-12-23 | MIT | yes + backup, snapshot-tested |

A dozen more `apple-notes-cli` repos exist with 0–17 stars, mostly written in
2026 as Claude/agent adapters. Spot-checked several: all are `osascript`
wrappers around `make new note` / `set body`, none engage with attachments. Not
worth reading individually.

### 🛑 icloud-md — the camp this section said did not exist

**Added 2026-08-26.** The framing above is wrong, or at least incomplete. It
says the Notes field "splits cleanly in two: forensic readers that decode
`NoteStore.sqlite` and never write, and AppleScript wrappers that write and
carry every trap we documented." There is a third camp, and it has one member:

| | |
|---|---|
| [coddingtonbear/icloud-md](https://github.com/coddingtonbear/icloud-md) | CLI, TypeScript, Node 20+, MIT |
| [coddingtonbear/obsidian-apple-notes](https://github.com/coddingtonbear/obsidian-apple-notes) | Obsidian plugin over the same CLI, MIT |

⚠️ **Read from the README, not from the source.** Everything below is the
project's own account. Nothing here has been run, and no TypeScript has been
read — which is a weaker standard than the rest of this file and is why each
claim says whose claim it is.

**It does not touch a Mac.** It speaks the CloudKit **private database web
service** directly — `p<N>-ckdatabasews.icloud.com/database/1/com.apple.notes/`,
with `records/query`, `records/modify` and `changes/zone`, and incremental sync
through `syncToken`/`moreComing`. So it runs on Linux and Windows, and it is
two-way: clone a folder of Markdown, edit it anywhere, push it back.

🛑 **AUTHENTICATION IS THE PART NOT REVERSE-ENGINEERED, and that is the good
idea.** `clone` opens a real Playwright browser on Apple's own sign-in pages and
harvests the session cookies afterwards. The tool never sees the password and
never reimplements SRP or two-factor. ⚠️ We have no use for it — nothing here
authenticates to anything — but it is the cleanest answer to "how do I talk to
a service whose login I must not reimplement" that this survey has turned up.

🛑 **IT REQUIRES ADVANCED DATA PROTECTION TO BE OFF, AND THE REASON IS A FACT
ABOUT THE USER'S DATA.** In the project's words: *"with ADP on, note content is
end-to-end encrypted in a way this tool doesn't attempt to decrypt."* The
corollary is the part worth keeping: on an account **without** ADP, the fields
named `TitleEncrypted` and `TextDataEncrypted` arrive **as plain readable
bytes** — compressed, not client-side encrypted. The name says encrypted and the
bytes are not. That belongs beside [`../lab/SECURITY.md`](../lab/SECURITY.md):
an index of note plaintext on this machine is not adding an exposure that iCloud
was otherwise preventing.

**What it claims to round-trip**, which is more than anything else here:
headings, nested lists, **checklists**, blockquotes, fenced code, inline
formatting, links, and **tables including row and column edits**. Plus Obsidian
notation — wikilinks, embeds, callouts, tags, highlights, footnotes.

- 🛑 **Checklists and tables, from off a Mac.** The section below is titled
  "nobody has solved it in AppleScript" and that is still true: this is not
  AppleScript. Our own route to a real checklist is Shortcuts/AppIntents. So
  there are now **three** ways to write one and none of them is the scripting
  dictionary, which contains the word zero times.
- ⚠️ **Attachments are read-only and there is no upload.** Whether a push
  *preserves* the attachments already on a note is not stated, and it is the
  first thing to test — it is the failure that makes an AppleScript body write
  unusable here, and 45% of a real store carries one.

**Conflict handling is better than anything else surveyed.** A three-way merge
on pull, auto-merging non-overlapping edits; an optimistic-lock check on push
that refuses a note changed remotely since the last sync rather than
overwriting it. ⚠️ Its own caveat: *"Concurrent edits from other Apple devices
aren't merged the way Notes itself does internally."*

**Its own safety notice**, quoted because it is the right tone and we should
match it: *"This is not an official or supported Apple API… Apple can change
either of those at any time without notice. Data loss is a real possibility,
not a hypothetical one."*

Stated limitations: shared-note deletions and renames refused; folders never
renamed or deleted remotely; no real-time sync; the vault title mode cannot be
changed after clone; file arguments resolve by path rather than by note.

#### What it means for us: nothing to take, one claim to soften

🛑 **It is not a route this repo can use, and the reason is the first line of
`CLAUDE.md`**: *"Everything runs locally against the user's real data — no sync
service, no API keys."* icloud-md needs an iCloud session, the network, and ADP
turned off. Adopting it would trade the whole premise for reach we do not need
— every machine this runs on is a Mac with the notes already on disk.

⚠️ **But `apple-notes-api.md` calls AppleScript "the only supported way to
create/edit/delete/attach", and a reader can take that as "the only way".** It
is not, on two counts now: Shortcuts is the route this repo actually uses for
`create` and `append`, and CloudKit is a fourth route that reaches checklists
and tables from a machine that is not a Mac. "Supported" is carrying more weight
in that sentence than it can hold.

**Worth testing if we ever care:** does a push preserve existing attachments?
That single question decides whether this is a better write path than ours for
anyone who is willing to pay the iCloud price.

### memo — the one idea worth taking

**It has an attachment-preserving edit, and we document that as impossible.**
CLAUDE.md says "there is no attachment-preserving edit path"; `memo` has a
partial one. Verified by reading `src/memo_helpers/edit_memo.py` and
`md_converter.py`:

1. Read the note's `body` HTML over AppleScript. Inline images come back as
   `<div><img src="data:image/png;base64,…"/></div>`.
2. Swap each `<img>` block for a `[MEMO_IMG_N]` placeholder, convert to Markdown
   (`html2text`), open in `$EDITOR`.
3. Placeholders the user kept are the surviving images; strip them from the
   Markdown, convert back to HTML (`mistune`), `set body`.
4. `set body` has now wiped the attachments, so **delete every remaining
   attachment and re-add the survivors** by base64-decoding each data URI to a
   temp file and running `make new attachment`.

**We ran it. Both halves hold** — see `notes/tests/test_attachment_roundtrip.py`,
10 tests, all passing on macOS 27:

- **The premise is true, and our docs were wrong.** CLAUDE.md said a note's
  `body` "doesn't include attachments at all". That is true for a **text file**
  — which is what `test_editing_body_destroys_attachments` attaches, and why we
  generalised wrongly — and false for images, tables, drawings and Paper docs.
  Measured against the real store, there are three classes, not two:

  | Object type | In `body` as | Survives a body edit? |
  |---|---|---|
  | table | `<table>` markup | **yes, for free** — keep the markup |
  | image | `<img src="data:…">` | yes, but must be harvested and re-added |
  | drawing / Paper doc | `<img>`, a flat PNG render | picture only, flattens to `public.png` |
  | PDF / text file / scan | nothing | no |

  memo only handles the image row. Tables are the better find: they need no
  harvesting at all, just markup that survives the rewrite — and **45% of a real
  store (427 of 939 notes) carries some embedded object**, so this is the common
  case, not an edge case.

- **The full round trip works.** Harvest → `set body` (attachments drop to 0) →
  decode each data URI to a file → re-attach. Two distinct images came back with
  matching SHA-256s, in the original order, with the body edit applied.
- **The countermeasure works for images, and is a no-op for PDFs.**
  `if (count of attachments of n) > EXPECTED then delete last attachment of n`
  lands an image on 1 then 2 across two adds. For a PDF the count it tests is
  always 0 — AppleScript cannot see PDF attachments at all — so the guard never
  fires. Guarded and unguarded PDF adds are identical: two placeholders in the
  text, one byte-exact file on disk. The duplicate is unfixable through
  AppleScript, since you cannot delete a reference you cannot enumerate.

Verified costs, worth surfacing to a user rather than claiming a clean edit:
non-image attachments are destroyed silently with nothing to restore from;
original filenames do not survive, since the attachments are rebuilt from temp
files; and every restored image lands at the **end** of the note, because
`make new attachment` cannot place one mid-text. Their AppleScript also
f-string-interpolates the note body, so a body containing a `"` breaks the
script — take the technique, not the code.

**🛑 And the obvious improvement stores nothing.** Neither memo nor macnotesapp
tried writing the data URI back *inline* — `set body` with an
`<img src="data:…"/>` between two paragraphs. It creates an attachment row and
puts the placeholder at the **correct position** (`ABOVE\n￼\nBELOW`), the one
thing `make new attachment` cannot do, so it reads as strictly better. The row
is empty: `ZFILENAME = NULL, ZFILESIZE = 0, ZTYPEUTI = 'public.data'`, and no
file is ever written (polled 30s). The payload is discarded — for images, PDFs
and text alike. So **there is no way to place an attachment mid-note**;
everything appends to the end. Pinned by
`test_inline_data_uri_write_discards_the_payload`.

### macnotesapp — the mature one

By RhetTbull (of `osxphotos`). Rewritten from AppleScript to **ScriptingBridge**
and it's the most careful Notes write path in the field. Verified by reading
`macnotesapp/notesapp.py`, `macnotesapp.applescript` and the issue tracker:

- **Everything we documented, it hit independently.** [#42](https://github.com/RhetTbull/macnotesapp/issues/42):
  appending means `note.body = note.body + "…"`, which loses formatting *and
  attachments* — same conclusion, same screenshots. [#13](https://github.com/RhetTbull/macnotesapp/issues/13):
  the first line becomes the title and can't be styled from AppleScript; an
  empty name silently becomes "Notes". [#64](https://github.com/RhetTbull/macnotesapp/issues/64):
  attachments "sometimes fail and sometimes result in the attachment being added
  twice" on Sequoia and Tahoe. Good corroboration that the trap list is real and
  not a quirk of this machine.
- **Two ideas worth taking.**
  - *Write-then-verify-then-fall-back.* Every setter writes over ScriptingBridge,
    reads the value back, and re-issues over AppleScript if it didn't take:
    ```python
    self._note.setValue_forKey_(body, "body")
    if self.body != body:
        self._run_script("noteSetBody", body)
    ```
    That is the same discipline we already apply to contacts
    group removal — worth applying to notes writes too.
  - *NSPredicate filtering.* `plaintext contains[cd] %@` gets **full-text body
    search** for free, in one Apple Event. We say "search is title-only". We
    shouldn't copy the mechanism (it needs Notes.app running, and Apple Events
    are what we moved off), but it shows content search is table stakes — and we
    already decode every body for `export`, so doing it over SQLite is a small
    job.
- **Where we're ahead — though they were half right.** They suspect the
  duplication is a *read* artifact and dedupe `.attachments()` by id rather than
  fixing the write. We tested it: the two entries **do** share one
  `ICAttachment` id, so their diagnosis of the listing is correct. But the body
  carries two `<img>` tags and the decoded text two `￼`, so it is **one
  attachment record referenced twice** and the user really does see the file
  twice. Deduping the listing reports 1 and hides a visible defect; deleting the
  surplus reference fixes it. Their benchmark is still
  useful: AppleScript ~300ms per attachment vs ScriptingBridge ~80ms, and they
  stayed on AppleScript because ScriptingBridge duplicated *more* often and
  mangled the spacing between multiple attachments.
- Their test suite is **human-prompted** — `assert prompt("Was a new note named
  X created?")`. 30-odd tests, none runnable unattended. Ours is worse in
  needing live iCloud and better in being automated.

### apple_cloud_notes_parser — the reference for what a body can contain

537 stars, 9 years old, still pushed weekly; the forensic tool, MIT. Read-only,
so nothing to borrow for writes, but two things matter:

- **It enumerates every embedded object type**: tables, drawings, galleries,
  PDFs, vCards, calendar events, audio, hashtags, mentions, inline links, and
  the Calculate expression/result objects. Our renderer handles a subset. Its
  class list is the checklist for "what can appear in a note we're asked to
  export".
- **It decrypts password-protected notes** given a password list
  (`AppleDecrypter.rb`), and documents that iOS 16+ device-passcode-protected
  notes cannot be decrypted. We don't mention locked notes anywhere — we don't
  know what our reader emits for one.

Also credits `dunhamsteve/notesutils` as the origin of the embedded-table
analysis; that repo's `notes.md` is the best single write-up of the format and
is what to read before extending the protobuf decoder.

### The checklist write problem — nobody has solved it in AppleScript

⚠️ **The title is exact and the scope is narrow.** Two routes reach a real
checklist without AppleScript: **Shortcuts/AppIntents**, which is what this repo
uses, and **CloudKit**, which is what `icloud-md` uses from off a Mac. Neither
contradicts a word below; both are outside it.

A body write flattens every checklist into a plain bulleted list and discards
which items were ticked (see [`apple-notes-api.md`](apple-notes-api.md)). Asked
whether anyone had beaten this:

**Nobody has, and the reason is structural.** `Notes.sdef` — the app's own
scripting dictionary — contains **zero** occurrences of `checklist`, `checkbox`,
`checked` or `todo`, while containing `attachment` 16 times and `note` 35. The
vocabulary simply does not exist, so no amount of AppleScript cleverness reaches
it.

- **[macnotesapp #29](https://github.com/RhetTbull/macnotesapp/issues/29)** is
  open since 2022. RhetTbull, who has done more with Notes scripting than
  anyone surveyed: *"I've not figured out how to access checklists from Notes
  programmatically."* The one suggestion in the thread is SiriKit's Lists and
  Notes domain, never followed up.
- **No markup works.** We tried 13 candidates — `<input type="checkbox">`
  (checked and unchecked), `class="Apple-checklist"`, `class="checklist"`,
  `li class="checked"`, `data-apple-notes-checklist`, `list-style-type:none`,
  ARIA `role="checkbox"`, `<ol>`, unicode ballot boxes, and literal `- [ ]`
  text. Every one lands as `style_type: -1` (plain paragraph) instead of the
  `style_type: 103` + `checklist: {done: n}` a real checklist carries.
- ⚠️ **`- [ ]` looked like a win and was not.** Our exporter renders a real
  checklist as `- [ ]`, so writing that literal text made the exporter echo it
  back and the test appeared to pass. Checking the paragraph style rather than
  the rendered Markdown showed it was plain text all along. If you re-test this,
  assert on `style_type`, never on exported Markdown.
- ⚠️ **A web search claimed `applescript-mcp` had `add_checklist` /
  `toggle_checklist` / `remove_checklist`.** It does not — reading
  `src/categories/notes.ts` shows `create`, `createRawHtml` and `list`, and a
  code search across the repo returns nothing for "checklist". The summary was
  wrong; the source is the authority.

**macOS 27 changes the picture: Markdown import produces real checklists.**
Notes 27.0 ships "Markdown Export & Import" (strings in the app binary:
`importMarkdown:`, `initWithPlainMarkdown:error:`, `Interpret as Markdown`,
`ICMarkdownFlavor`). Importing a `.md` file was tested end to end and the
structures are **genuinely native**, not text that looks like them:

| Markdown written | Result in the store |
|---|---|
| `- [ ] unchecked task` | `style_type: 103`, `checklist: {done: 0}` |
| `- [x] checked task` | `style_type: 103`, `checklist: {done: 1}` |
| `- plain bullet` | `style_type: 101` (bulleted list) |
| a pipe table | a real `com.apple.notes.table` object |

So the checklist write **is** solvable on macOS 27, including checked state —
the thing macnotesapp #29 has wanted since 2022.

🛑 **But it is not headless.** `open -a Notes file.md` pops a GUI confirmation
the user must click; the import does not proceed without it. It also lands the
note in an **"Imported Notes"** folder with no way to choose the destination,
and it always creates a *new* note — there is no import-into-existing, so it is
a `create` path, never an `edit` one.

⚠️ A note imported this way then deleted via AppleScript disappeared from
Notes.app but **kept `ZFOLDER` = "Imported Notes" and `ZMARKEDFORDELETION = 0`
in SQLite**, so our reader still lists it. Imported notes may not follow the
normal soft-delete path; treat their delete state as unverified.

**The Shortcuts surface is far richer than AppleScript** — 51 actions, from
`/System/Applications/Notes.app/Contents/Resources/Metadata.appintents`:

- `Append Checklist Item` (`CreateChecklistItemIntent`) and
  `Set Checklist Items Checked` — the checklist write and its checked state.
- `Create Note` and `Append to Note` both take an **`interpretAsMarkdown`**
  parameter. `Append to Note` is described as *"Adds text to the end of a
  note"* — a genuine append rather than a body replace, which is exactly what
  our attachment- and checklist-destroying `set body` is not.
- `Add File to Note`, `Delete Attachments` — attachment removal, which
  AppleScript cannot do safely at all.
- `Add Table to Note`, `Set Paragraph Style`, `Add or Remove Note Lock`, tags,
  mentions, note links.

**Shortcuts is the one route that works.** The Shortcuts app has an **"Append
checklist item"** action that adds genuinely interactive checklist items to a
new or existing note — doing through Notes' own intents what the scripting
interface cannot express. `/usr/bin/shortcuts` can `run` a shortcut from the
command line and pipe input to it.

The catch is shipping: `shortcuts` has `run`, `list`, `view` and `sign` — **no
way to author an action**. So a Shortcuts backend means distributing a
`.shortcut` file the user installs once, which is a real packaging and trust
cost for a tool that currently installs as a symlink. It is the same lead left
open for attachment appends, and it is now the single highest-value unknown in
this whole survey: it is the only known path to both a checklist write *and* an
attachment-preserving append.

### Test-case ideas worth stealing

Our 24 live tests in `notes/tests/` are stronger than anything surveyed at
checking *behaviour*, and weaker at *coverage* and *portability*. Concretely:

**Fixture corpora instead of live Notes.app.** Both parsers check binary
fixtures into the repo and test offline:

- `apple_cloud_notes_parser/spec/data/exported_blobs/` — gzipped protobuf bodies
  named for what they exercise: `block_quotes`, `color_formatting`,
  `emoji_formatting_{1,2,3}`, `list_indents`, `right_to_left_table`,
  `table_formats`, `text_decorations`, `url`, `wide_characters`.
- `apple-notes-parser/tests/data/` — whole `NoteStore.sqlite` files **per macOS
  version**, Monterey through Tahoe, with a test module per version.

Every notes test we have needs live Notes.app and writes to real iCloud, which
is why the suite is gated behind `notes/run-tests`. A checked-in fixture corpus
would make the *rendering* half fast, offline, and safe to run in CI — and the
per-version DBs are the only way to catch a schema change before a user does.

**Done — `notes/tests/test_attachment_roundtrip.py`, 10 tests, written
from this survey and all passing:** images appear in `body` as data URIs and text files do
not; the double-insert is one record referenced twice; the guarded add defeats
it; the full harvest-edit-re-attach round trip is byte-exact and order-
preserving; filenames are lost; and the inline-data-URI write is a silent
data-loss trap.

**Still not covered:**

1. **A password-protected note.** What does the SQLite reader emit — garbage,
   an error, or a clean "locked"? Untested and user-visible.
2. **Rendering gaps** named by the fixture list: block quotes, nested list
   indents, strikethrough/underline/colour, right-to-left tables, and
   emoji/wide characters. We test dividers, headings, tables and attachments.
3. **Empty note name.** macnotesapp #13 says Notes silently titles it "Notes".
   We assert the first line becomes the title but not the empty case.
4. **Body containing a double quote or backslash.** Every AppleScript wrapper
   surveyed, ours included, interpolates the body into a script string.

**Untested lead: Shortcuts.** The Shortcuts app ships an **"Append to Note"**
action, runnable headlessly as `shortcuts run "…"` with stdin. It goes through
Notes' own internals rather than AppleScript's `set body`, so it may append
*without* destroying attachments — which no AppleScript path can do. Nobody
surveyed uses it. Unverified and it needs a pre-installed shortcut, which is
awkward to ship, but if it works it is the real fix for the one data-loss bug in
this tool.

## Mail specifically — the search side

**Gathered 2026-08-03.** The same question the Notes section asks about writes,
asked about mail search: *has anyone solved this better than we have?* Since the
July survey the field went from a handful of general Apple-app projects to
**~25 mail-specific ones**, nearly all created in 2026 and nearly all **MCP
servers rather than CLIs**. The CLI niche this repo occupies is close to
uncontested; the crowd went to MCP.

**The architecture argument is over and we are on the winning side.** Every
serious 2026 entrant reads the Envelope Index and `.emlx` directly, and most say
so in their README while naming AppleScript timeouts as the reason. When we took
that idea from `apple-pim` it was a minority position; it is now the default.

### The field

| Project | Lang | ★ | Pushed | License | Architecture | Body search |
|---|---|---|---|---|---|---|
| [patrickfreyer/apple-mail-mcp](https://github.com/patrickfreyer/apple-mail-mcp) | Python | 189 | 2026-07-05 | MIT | AppleScript | times out |
| [sweetrb/apple-mail-mcp](https://github.com/sweetrb/apple-mail-mcp) | TS | 56 | 2026-08-03 | MIT | AppleScript + **opt-in IMAP/SMTP** | server-side |
| [imdinu/apple-mail-mcp](https://github.com/imdinu/apple-mail-mcp) | Python | 51 | 2026-07-30 | **GPL-3.0** | index + `.emlx` + **FTS5** | full, ~28ms |
| [like-a-freedom/rusty_apple_mail_mcp](https://github.com/like-a-freedom/rusty_apple_mail_mcp) | Rust | 8 | 2026-08-02 | **none** | index + `.emlx` | none |
| [PsychQuant/che-apple-mail-mcp](https://github.com/PsychQuant/che-apple-mail-mcp) | Swift | 7 | 2026-08-01 | MIT | index | none (despite the claim) |
| [BastianZim/apple-mail-mcp](https://github.com/BastianZim/apple-mail-mcp) | Python | 0 | 2026-06-23 | MIT | index + `.emlx` | capped at 5k newest |
| [fledgeling-co/sift-apple-mail-mcp](https://github.com/fledgeling-co/sift-apple-mail-mcp) | TS | 0 | 2026-08-03 | MIT | daemon + **FTS5** + PDF text | full, ~4ms claimed |
| [joargp/amcli](https://github.com/joargp/amcli) | Node | 0 | 2026-07-14 | MIT | index + `.emlx` | preview only |
| [macos-cli-tools/apple-mail-cli](https://github.com/macos-cli-tools/apple-mail-cli) | Bash | 0 | 2026-03-19 | MIT | AppleScript | — |
| [zenghao-stat/apple-mail-cli](https://github.com/zenghao-stat/apple-mail-cli) | Swift | 0 | 2026-08-03 | MIT | AppleScript | — |
| [smarzola/apple-mail-mcp](https://github.com/smarzola/apple-mail-mcp) | Rust | 1 | 2026-07-25 | MIT | AppleScript | — |

Star counts and dates are a snapshot; re-run the loop at the bottom of this file.
**Architecture and body-search columns are from READMEs and metadata** except
where a subsection below says the source was read.

### Somebody benchmarked the field, and it corroborates the wedge work

imdinu publishes a [head-to-head benchmark](https://imdinu.github.io/apple-mail-mcp/benchmarks/)
run at the MCP protocol level — subprocess per server, real tool calls over
JSON-RPC/stdio, 5 warmups then 10 measured runs, median with p5/p95, a 10s probe
screening out non-functional tools. **~73.5k messages, M4 Max, macOS 26.5,
2026-05-28.**

| Operation | index-based | patrickfreyer (AS) | sweetrb (AS) | titouancreach (AS) |
|---|---|---|---|---|
| List accounts | ~1 ms | ~150 ms+ | ~150 ms+ | ~150 ms+ |
| Fetch 50 emails | ~3–5 ms | **TIMEOUT** | **TIMEOUT** | **TIMEOUT** |
| Search subject | ~3–10 ms | ~570 ms | ~9 s+ | **TIMEOUT** |
| Search body | ~28 ms | **TIMEOUT** | n/a | n/a |

Their diagnosis is ours verbatim: *"body search via `whose body contains` lacks
OS-level indexing, causing timeouts at the 180-second osascript limit."* That is
independent confirmation of the 154s → 0.04s measurement in
[`apple-mail-store.md`](apple-mail-store.md), on someone else's mailbox and
hardware.

⚠️ **It is the author's own benchmark of their own competitors** and we have not
reproduced it. Treat the ranking as corroborated and the exact figures as
unverified. Two side notes from it worth keeping: a 78★ server broke entirely on
macOS 26 with AppleScript enumeration errors, and `pl-lyfx` ships hardcoded
placeholder paths.

### The two that go past us — a body index

Both solve the open idea below: *content search re-reads and re-decodes 3.4 GB
every time.*

**[imdinu](https://github.com/imdinu/apple-mail-mcp)** — 83 files, ~14 test
modules, GPL-3.0. *Verified by reading `index/watcher.py` and
`benchmarks/competitors.py`:* a persistent FTS5 index built by an explicit
`apple-mail-mcp index` run, plus an optional `--watch` using `watchfiles` on
`~/Library/Mail/V10/` with 500 ms debounce, a `MAX_PENDING_CHANGES` cap against
unbounded memory, a 200 ms retry for files Mail is still writing, and a path
regex that pulls account UUID and rowid out of the path — including
`(?:\.partial)?\.emlx`, matching our own handling at
`EnvelopeIndex.swift:537`. Has an `index/lock.py`, so concurrent builds were a
real problem for them too.

🛑 **GPL-3.0 against our MIT — ideas only, never code.**

**[sift](https://github.com/fledgeling-co/sift-apple-mail-mcp)** — created
2026-08-03, 30 commits, 0 stars, MIT. **Entirely unproven, and every number in
its README is self-reported.** But *verified by reading `src/index/build.ts` and
`src/index/schema.ts`*, the design is the most careful thing in this survey and
the reasoning is worth more than the code:

- **Contentless FTS5** — `content=''`, `contentless_delete=1`, `detail=full`,
  `prefix='2 3'`, `unicode61 remove_diacritics 2` so "resume" finds "résumé".
  They cite SQLite's own email-corpus measurement, 743 MiB for `detail=full`
  against 134 MiB for `detail=none`, and take the size for phrase search.
- 🛑 **The change fingerprint is four fields, not two** — `(inode, mtimeMs,
  ctimeMs, sizeBytes)`. Their note: `(mtime, size)` silently skips a
  size-preserving edit inside one mtime tick, and mistakes a reused path for an
  unchanged file. This is the trap we would have walked into.
- **Resume by fingerprint, sweep by stamp.** Every discovered path is stamped
  with the build id; unstamped occurrences are then deleted, then orphaned docs.
  That is what makes a moved or deleted message actually leave the index.
- 🛑 **Separate `docs` and `occurrences` tables** — one row per message, one per
  file on disk. Two copies of one message have different mtimes and different
  outcomes, so the ledger cannot live on the message. This is our "mailbox names
  are not unique, use the account/mailbox pair" problem in index form.
- **Publishes sealed generations mid-build**, so a first build answers queries
  while it is still running rather than being all-or-nothing.
- Refresh: a cheap counter plus `max(ROWID)` and row count to tell real arrival
  from a mark-as-read; full reconciliation every 15 minutes; builder detached.
- **PDF text extraction** — 342 of 400 PDFs, scanned ones marked
  `no-text-layer`. That is our documented non-feature.

If we ever build the index, read these two first.

### What the AppleScript camp independently discovered

*Verified by reading `plugin/apple_mail_mcp/core.py` and
`tests/test_orphan_watcher.py` in [patrickfreyer](https://github.com/patrickfreyer/apple-mail-mcp)*
— the most-adopted server in the field arrived at half of our Tier 1 on its own:

- Every in-flight `osascript` `Popen` goes into a lock-guarded set, killed from
  `atexit` and from chained SIGTERM/SIGHUP handlers (chained, not clobbered, so
  FastMCP's own handler survives). Same conclusion we reached: an orphaned
  `osascript` still driving Mail is the hazard.
- An orphan watcher exits the server when its PPID changes.
- **The idea we took:** every script is wrapped in `with timeout of max(N-5, 5)
  seconds`, sized just under the Python-side kill, so the interpreter abandons
  the Apple Event and exits cleanly instead of being killed mid-request. We had
  this on the export walk and *not* on the search script. Now we do — see below.

Good corroboration that the wedge is not a quirk of this machine. Note they have
no equivalent of the preflight, the no-launch rule, or `mail_app.responsive`.

### Verified dead ends

- 🛑 **`mdfind`/Spotlight cannot search mail, and Full Disk Access does not fix
  it.** Confirmed on [Apple's own forums](https://developer.apple.com/forums/thread/121187?page=2):
  Spotlight mail search works through neither `MDQueryRef` nor `mdfind` even
  with the grant. Not a permissions problem — don't spend time on it.
- 🛑 **[CoreSpotlight](https://developer.apple.com/documentation/corespotlight)
  is a *write* API for your own app's content, not a read API for anyone
  else's** — and it fails silently, which is worse. See below; this is the most
  frequently suggested alternative to reading the stores, so it gets the full
  measurement.
- **IMAP instead of Mail.app.** sweetrb ships this as an opt-in fast path
  (credentials in the Keychain), and it is what [himalaya](https://github.com/pimalaya/himalaya),
  notmuch and mu do generally. It works and gives server-side search, but it
  costs credentials, network round-trips and a second source of truth. Different
  product from "read the user's real local data"; not a direction for this repo.
- **`che-apple-mail-mcp`'s "millisecond search across 250K+ emails"** is
  subject/sender/recipient/date only. Its own comparison table says so two rows
  below the claim. A reminder to read the table, not the headline.

### CoreSpotlight, measured

*"Why not just use Spotlight?" is the most common question this repo gets, and
the honest answer is that reading the stores directly is hacky — it is just that
the supported route does not work. Measured on macOS 27 against a real store,
26.813.1, so nobody has to take that on faith.*

🛑 **The index is per-app-bundle, and a CLI has no bundle.** `CSSearchableIndex`
is how an app puts *its own* items into Spotlight; `CSSearchQuery` reads back
what the calling bundle put there. There is no public route into another app's
index. Notes, Mail and Messages each index into their own, and the Spotlight UI
reads those through a private path.

| Probe | Result |
|---|---|
| `CSSearchQuery("**==\"school*\"cdw")` | **0 items, `err = none`** |
| `CSUserQuery` (the macOS 13+ replacement) | **0 items, no error** |
| `Bundle.main.bundleIdentifier` | **`nil`** |

That last row is the mechanism, and the first two are why it costs an afternoon:
**both APIs return an empty result and report no error.** Zero-with-no-error is
indistinguishable from "no matches", so the failure looks like a working search
over an empty corpus. This repo has met that shape four times now — the
AppleScript timeout that printed `[]` and exited 0, `immutable=1` hiding a
contact added minutes earlier, `CMFBlockListIsItemBlocked` returning `false` for
a demonstrably blocked number, `nts_MoveIntoAddressBook` returning `YES` without
moving anything. An API that answers "nothing" when it means "I cannot see
anything" is disqualifying on its own.

⚠️ **The file-level index does not fill the gap either**, and it looks like it
should: `/System/Library/Spotlight/Mail.mdimporter` ships with the OS. It is
still true that

```
$ mdfind "<a subject line sitting in the inbox right now>"
~/…/some-unrelated-document.docx          # fuzzy file matches
~/…/another-unrelated.pdf                 # …and zero mail messages
$ mdfind 'kMDItemContentType == "com.apple.mail.emlx"'
                                          # nothing at all
```

The importer exists; its output is not in the index you can query. Same for
notes — a live note title returns spreadsheets and no notes.

🛑 **Even if the query worked, it returns the wrong thing.** A
`CSSearchableItem` carries a title, a `contentDescription` snippet, a content
type and a domain identifier. Every tool here needs the *record*: the note's
ungzipped protobuf with checklist state intact, the message's recipients and the
attachment bytes on disk, the reminder's private-API tags, the calendar
occurrence date. Spotlight would be a discovery layer bolted onto readers that
already answer in 0.04s.

🛑 **And it has no write path.** Roughly half this repo is writes — `contacts
move`, `calendar invite`, `mail move`, `reminders add`. CoreSpotlight cannot
touch another app's data at all, so it could not replace any of it.

⚠️ **The concession worth making: an index is not a bad idea.** *A body index* is
still listed under "Still not taken" below, because `--field content` re-reads
and re-decodes 3.4 GB on a full scan, and both sweetrb and sift built one. The
finding is not "indexing is wrong" — it is "**Apple's index is not readable from
here**, so an index has to be ours."

**Re-check it with `util/check-spotlight`** rather than re-investigating. It
probes the bundle identifier and both query APIs in ~1.3s, needs no entitlement
to demonstrate the empty result, and **exits 0 only if something came back** —
the same shape as `util/check-mail-intents`, so a future macOS opening this up
is a one-command discovery.

### What we took from this survey

Both landed on 2026-08-03, both pinned by tests:

1. **An in-script `with timeout` on the search path**, from patrickfreyer, at
   `MailDeadline.inScript(under:)` — sized 5s under the process deadline and
   floored at 5s so a shrunken `APPLE_MAIL_SCRIPT_TIMEOUT` cannot emit a
   `with timeout of 0`, which AppleScript rejects at compile time. It does not
   un-wedge Mail; it changes *how* we give up, from SIGKILL to a clean -1712.
   It required fixing the swallowing `try` at the same time: the handler now
   re-raises -1712 and swallows everything else, because a timeout inside a
   `try` that eats it returns a partial result that reads as complete.
2. **A real backslash escape**, found while checking their ` ` handling.

🛑 **And the borrowed escape list was wrong for us, which is the more useful
finding.** patrickfreyer escapes `\`, `"`, newline, tab and U+2028/U+2029. We
measured each against `osascript -e` on macOS 27 before copying:

| In a literal | `length of "a?b"` |
|---|---|
| `\` | **syntax error (-2741)** |
| `"` | **syntax error (-2741)** |
| raw newline, tab, U+2028, U+2029 | 3 — all legal |

Because `osascript -e` takes the script as an argv string rather than a parsed
file, only the two structural characters break a literal. Escaping the others
would have **silently changed the query**: `character id` of the second
character of `"a\nb"` is 10 where a raw U+2028 is 8232. A wrong query is worse
than the syntax error the escape was meant to prevent, so
`escapedForAppleScriptLiteral` handles exactly two characters and the tests pin
the omissions as deliberately as the inclusions.

The live bug this exposed was real and predated the survey: the search escaped
`"` and not `\`, so `apple mail search 'back\slash' --engine applescript` failed
with `Expected “"” but found unknown token`. Reproduced against 26.803.2 and
fixed. The same interpolation sites also passed `--mailbox` and the account name
through unescaped.

### Still not taken

- **A body index.** The open idea below, now with two worked designs to read.
- **PDF text extraction**, from sift — we say "there is no PDF text extraction".
- **An orphan watcher.** We kill the child on deadline expiry, but a SIGTERM to
  `apple mail` itself does not currently reach an in-flight `osascript`.

## What we have that they don't

Recorded so we don't "discover" it again, and so it's obvious what's actually
load-bearing here:

- **TCC identity that follows the tool, not the terminal**
  (`responsibility_spawnattrs_setdisclaim`). Nothing surveyed does this.
- **The CardDAV group-removal workaround.** `CNSaveRequest.removeMember` is a
  silent no-op for iCloud groups and works for local ones; the legacy
  `AddressBook` framework handles both. No surveyed project implements contact
  groups at all.
- **Verified write paths.** 37 contacts + 25 calendar + 19 mail + 27 unit tests
  against real data. The nearest peer has ~13 assertions.
- **A decoder checked against ground truth.** 99,023 messages carry both a
  plain-text and an archived body, so the archived reader could be validated
  row by row rather than spot-checked: 99,022 exact matches.
- **The trap list in [CLAUDE.md](../CLAUDE.md)** — every entry cost a real
  debugging session and is pinned by a test.
- **Guards against wedging Mail, and tests for them.** The preflight, the
  no-launch rule, the refusal of body-reading predicates on the AppleScript
  engine, and `tests/test_mail_wedge.py`'s 21 read-only assertions. Of the ~25
  mail projects surveyed, only patrickfreyer engages with the problem at all
  (in-flight child tracking, in-script timeouts) and none tests it. imdinu's
  harness is the only comparably serious testing in the field and it measures
  speed, not safety.
- **Two grants reported separately.** `apple mail status` distinguishes Full
  Disk Access from Automation → Mail and reports `mail_app.responsive`. Nothing
  surveyed tells a user which half is broken; `doctor` commands in amcli and
  sweetrb come closest.

## Open ideas sourced from here

- **vCard import** — we export, `ical` shows import is expected.
- **Append-vs-replace for multi-value fields** — see claude-apple-bridges above.
- **App-bundle TCC identity** — `apple-pim`'s `helper/` as an alternative to
  disclaiming.
- ~~**Read mail from the store rather than AppleScript**~~ — done, taken from
  `apple-pim`. This is the file's one clear payoff so far: reading a peer's
  source turned a 154s search into a 0.04s one.
- ~~**Messages** (`chat.db`)~~ — done. The payoff was not the SQLite reading,
  which is routine, but the two things only visible against real data: the
  `attributedBody` typedstream holding 1,921 otherwise-invisible messages, and
  the fact that searching two body sources under one `LIMIT` silently returns
  the wrong answer.
- **Maps** — the last surface apple-mcp covered that we do not.
- **An image-preserving `notes edit`** — from `memo`. The mechanism is now
  verified end-to-end; what's left is the command itself, which must refuse (or
  loudly warn) when the note carries a non-image attachment, since those are
  destroyed with nothing to restore from.
- ~~**A countermeasure for the attachment double-insert**~~ — verified from
  `memo`, documented in [`apple-notes-api.md`](apple-notes-api.md). Wire it into
  any future `notes attach`.
- **Full-text search over note bodies** — `macnotesapp` gets it from an
  NSPredicate; we'd do it by decoding bodies we already decode for `export`.
- **Offline rendering fixtures** — a corpus of gzipped protobuf bodies, as in
  `apple_cloud_notes_parser/spec/data`, so rendering tests stop needing live
  iCloud. Plus per-macOS-version `NoteStore.sqlite` files as in
  `apple-notes-parser`.
- **Locked notes** — we have no idea what our reader does with one.
- **Shortcuts' "Append to Note"** — the only surveyed route that might append
  without destroying attachments. Unverified.
- **A body index.** Content search re-reads and re-decodes 3.4 GB every time.
  Mail's own `Protected Index Journals` may already hold something usable; if
  not, a local SQLite FTS table over decoded bodies would make it instant, at
  the cost of staleness and a cache to invalidate. **Two worked designs now
  exist** — see the mail section: imdinu's FTS5 index plus `watchfiles` watcher,
  and sift's four-field fingerprint, docs/occurrences split and mid-build
  generation publishing. Read both before starting.
- **PDF text extraction for `--field content`** — from sift, which reports 342
  of 400 PDFs extracted and marks scanned ones `no-text-layer`. We currently
  never decode a non-text part.
- **An orphan watcher / kill-on-own-exit** — from patrickfreyer. Our deadline
  kills the child when it expires, but a SIGTERM to `apple mail` itself leaves
  an in-flight `osascript` driving Mail.
- ~~**An in-script `with timeout` on the search path**~~ — done, from
  patrickfreyer, along with re-raising -1712 out of the swallowing `try`.
- ~~**Escaping the search term properly**~~ — done, but see the mail section:
  the borrowed escape list was wrong for `osascript -e` and copying it whole
  would have silently altered queries.

## Refreshing this

```
for r in supermemoryai/apple-mcp more-io/claude-apple-bridges \
         omarshahine/apple-pim FradSer/mcp-server-apple-events \
         schappim/ekctl BRO3886/ical \
         threeplanetssoftware/apple_cloud_notes_parser antoniorodr/memo \
         RhetTbull/macnotesapp RhetTbull/apple-notes-parser \
         dunhamsteve/notesutils xwmx/notes-app-cli \
         patrickfreyer/apple-mail-mcp sweetrb/apple-mail-mcp \
         imdinu/apple-mail-mcp like-a-freedom/rusty_apple_mail_mcp \
         PsychQuant/che-apple-mail-mcp BastianZim/apple-mail-mcp \
         fledgeling-co/sift-apple-mail-mcp joargp/amcli \
         macos-cli-tools/apple-mail-cli zenghao-stat/apple-mail-cli \
         smarzola/apple-mail-mcp jayvee6/apple-mail-mcp \
         abhinavag-svg/apple-ecosystem-mcp fatbobman/mail-mcp-bridge; do
  gh api "repos/$r" --jq '"\(.full_name)\t★\(.stargazers_count)\tpushed \(.pushed_at[0:10])\tarchived=\(.archived)"'
done
```

The mail half of the field turns over fast — most of those repos did not exist
in July 2026 — so re-run this before trusting the table, and search for new ones
rather than assuming the list is still the field:

```
gh search repos "apple mail mcp" --limit 30 --json fullName,stargazersCount,pushedAt
gh search repos "apple mail cli" --limit 30 --json fullName,stargazersCount,pushedAt
```

To check whether a project handles something before we build it:

```
gh api "repos/OWNER/REPO/git/trees/HEAD?recursive=1" --jq '.tree[]|select(.type=="blob")|.path'
```

Read the source before concluding anything from a name. Several claims in this
file were wrong on the first pass precisely because they were inferred from
filenames and shebangs rather than checked.

## Mail specifically — the compose side

Gathered 2026-08-06; **revised the same day** — the `.emlx` section below is a
retraction, and one table row was scored wrong. The search-side notes above say
nothing about composing, and that turned out to hide the single worst defect in
the field: **Mail wraps every scripted body in `<blockquote type="cite">`**
(Apple FB11734014). Full detail in [`apple-mail-drafts.md`](apple-mail-drafts.md).

Of ~25 projects surveyed on the search side, **exactly one was recorded as
relevant here, and its relevance was mis-scoped.** The two projects that engaged
hardest with the wrapper were absent.

| Project | Compose route | Engages with the wrapper? |
|---|---|---|
| [s-morgan-jeffries/apple-mail-fast-mcp](https://github.com/s-morgan-jeffries/apple-mail-fast-mcp) | **IMAP APPEND** to `\Drafts` | **best writeup in the field**, shipped v0.9.0 |
| [PsychQuant/che-apple-mail-mcp](https://github.com/PsychQuant/che-apple-mail-mcp) | `mailto:` + GUI ⌘S; clipboard paste for reply/forward | **deepest engagement**; A/B/C/D disproof matrix |
| [patrickfreyer/apple-mail-mcp](https://github.com/patrickfreyer/apple-mail-mcp) (189★) | **clipboard paste** — `NSAttributedString` → RTF, ⌘V into the composer | **yes, five releases of it** — see below |
| [sweetrb/apple-mail-mcp](https://github.com/sweetrb/apple-mail-mcp) | SMTP direct (a *send* path, not a draft path) | yes, [#12](https://github.com/sweetrb/apple-mail-mcp/issues/12) — the wrapper in **sent** mail |
| [kcrt/dotfiles](https://github.com/kcrt/dotfiles) | loads the clipboard, **lets the human press ⌘V** | yes, and the most conservative about it |
| [parasxos/email-mcp](https://github.com/parasxos/email-mcp) | abandoned local Mail for Microsoft Graph | yes — probed it and gave up |
| [omarshahine/apple-pim](https://github.com/omarshahine/apple-pim) | `make new outgoing message` | **no** |
| [abhinavag-svg/apple-ecosystem-mcp](https://github.com/abhinavag-svg/apple-ecosystem-mcp) | `make new outgoing message` with `content:` (`tools/mail.py:947`) | **no** — no `blockquote`/`rtf`/`pasteboard` anywhere in the tree |
| [jayvee6/apple-mail-mcp](https://github.com/jayvee6/apple-mail-mcp) | `reply m` then `set content of` — 🛑 **destroys Mail's quotation** | **no** |
| [fatbobman/mail-mcp-bridge](https://github.com/fatbobman/mail-mcp-bridge) | read-only, no compose path at all | n/a |
| [Macuse](https://macuse.app/) (closed source) | undocumented | **unscoreable** — see below |

**The field has converged, and it converged on the clipboard.** Of the nine
projects with a compose path: **three set `content:` and ship the wrapper**
(omarshahine, abhinavag-svg, jayvee6), **three paste into Mail's own editor**
(che, kcrt, patrickfreyer), one uses IMAP APPEND, one SMTP, and one left local
Mail for Microsoft Graph. Setting `content:` is still the most popular single
answer, but it is the answer of the projects that never noticed the bug. **The
clipboard is the only route anyone has iterated on** rather than adopted and
abandoned — and **nobody except us rewrites the `.emlx`**.

Corrections to the search-side notes above, on these grounds:

- The dismissal of sweetrb's IMAP/SMTP as "not a direction for this repo" was
  written about *search*. It is also their **wrapper fix**, and that half deserved
  judging on its own merits. (It still loses — see the drafts doc — but for
  different reasons.)
- che is listed as "index, no body search", true of its read side. Its **compose**
  side is the most thorough treatment of this bug anywhere.
- ⚠️ **patrickfreyer was scored "no — ships the wrapper, zero engagement", and
  that is wrong.** It was written against an older release and used here as
  evidence that the field ignores this. By v3.2.0 it is one of the most
  engaged projects in the table. **Re-read release notes, not just `HEAD`, before
  scoring a moving project** — the star count made it the one row worth
  double-checking and it was the one row taken on trust.

### 🛑 The `.emlx` rewrite: che was right and we were wrong

**Revised 2026-08-06, the same day it was written, after watching it fail in the
user's hands.** The claim below is what this section said, and it is retracted:

> Editing the `.emlx` works — for a new draft, and only for a new draft. For a
> draft from `make new outgoing message` che are **wrong**; the draft survives
> being opened in the composer with its Message-ID and body intact. For a draft
> from Mail's `reply`/`forward` verb they are **right**.

That split decision does not exist. **There is one mechanism, and it applies to
every draft Mail composed:**

🛑 **Mail keeps its own copy of the message it composed, and that copy wins
whenever Mail re-saves the draft.** The rewrite lives only in the file. Opening
the draft can trigger a re-save; a re-save re-emits Mail's copy, discards the
file, and mints a new Message-ID. Proven by content, not inference — a rebuilt
reply that had been reviewed came back holding
`Apple-Mail-URLShareUserContentTopClass`, `Apple-Mail-URLShareWrapperClass`,
`blockquote type="cite"`, `<br>` line breaks and `Apple-converted-space` spans:
not a degraded rewrite but **Mail's pre-rewrite composition, verbatim**.

What that copy contains is the only thing the route changes, so each route loses
something different:

| Route | Mail's cached copy holds | A re-save costs |
|---|---|---|
| rewrite Mail's native `reply` draft (che's test, route 1) | quote + threading, **no body** | your text |
| rebuild via the new-draft path (route 2) | your text, wrapped | the quote, `In-Reply-To`/`References`, `text/plain` |
| plain `draft` | your text, wrapped | the wrapper returns; text survives |
| `draft --attach` | the attachment `<object>`, **empty body** | your text |

⚠️ **And it is nondeterministic, which is how it passed review.** The same
scripted open-and-close test reported `ok` at 14:43 and `FAIL` at 14:51 with no
code change between them. "Survives being opened" was **one observation of a coin
flip, generalised to a property** and then written into three documents. The
lesson is not about Mail: a live-system test that passes once is not a pinned
property, and a claim that a write survives an interaction needs the interaction
repeated, not passed.

So `reply`'s rebuild through the new-draft path is not the fix it was documented
as. It changes the failure mode from "loses your text" to "loses the quote and
the threading". See [`apple-mail-drafts.md`](apple-mail-drafts.md).

#### Superseded 2026-08-10 — the mechanism above is wrong, and compose is gone

The retraction was right that there is one mechanism and it applies to every
draft Mail composed. **The explanation was still wrong**, and the corrected one
is what ended the feature.

"Mail keeps its own copy and that copy wins" does not survive measurement:

- **Mail's stored copy is clean.** The `.emlx` on disk and Mail's own `source of`
  both hold the rewritten body — before *and* after a Mail restart,
  byte-identical bar a trailing newline. There is no stale copy lurking.
- **A cold compose cache changes nothing.** Quit Mail, confirm `outgoing messages
  = 0`, reopen, open the draft: still wrapped.
- **It is not nondeterministic.** Driven *by hand* rather than by `osascript`, it
  reproduced every time across four matched pairs — every tool-written draft
  wrapped, every hand-typed control stayed clean. The 14:43-`ok` / 14:51-`FAIL`
  coin flip was an artefact of scripting the composer, which is itself a scripted
  insertion and which wedges Mail besides.

What actually happens: Mail **re-imports** the stored body as foreign content
when the composer loads it, building a fresh native document and dropping ours
inside the Share-Sheet template — which is why a hand edit lands *outside* the
blockquote, as a sibling.

🛑 **And the discriminator is provenance, not bytes.** A draft Siri composed
through Mail's App Intents is clean, and stays clean through the same hand
open/edit/save — while being equivalent to ours in every byte-level respect we
control (both `7bit`, both with an empty `text/plain`, both carrying the same
`<html aria-label="message body">` / `<body dir="auto" style="…">` shell, neither
carrying `X-Apple-Mail-Signature`). Mail tracks how the message was created,
outside the `.emlx`, and no rewrite can reach it.

So the `.emlx` rewrite is not fixable, and `draft`/`reply`/`forward`/`send` were
**removed in 26.810.0**. This also retires the comparison table above as a
buyer's guide: the routes that lose are not losing for the reasons recorded
there. See [`apple-mail-drafts.md`](apple-mail-drafts.md) for the full record and
`util/check-mail-intents` for re-checking whether Apple has opened the one route
that works.

### One thing we established that nobody in the field had

- **Rich HTML pastes wrapper-free.** che [#306](https://github.com/PsychQuant/che-apple-mail-mcp/issues/306)
  is an explicitly unrun spike; their "rich text is structurally impossible" rule
  was inherited from `mailto:`'s plain-text limit. Tested here: `<p>`, `<b>`,
  `<i>`, `<a href>`, `<ul><li>` all survive a `public.html` paste into the native
  editor. ⚠️ But see patrickfreyer below — **`public.html` is the wrong flavour**,
  and they found that before we did.

### What patrickfreyer already solved, that we would have paid for twice

Their release notes are the most useful document in the field for anyone building
the paste route. Both of these are failures we had already hit or would have:

- **v3.1.5 — poll `frontmost of process "Mail"` before the keystroke**, in *both*
  the reply and new-message paths. This is exactly the hazard recorded in
  [`apple-mail-drafts.md`](apple-mail-drafts.md): during testing here a paste with
  the wrong focus **landed in the subject field and replaced it**. The fix is a
  wait, not cleverness.
- **v3.1.8 / v3.2.0 — put RTF on the pasteboard, not HTML.** *"HTML
  replies/compositions no longer paste the body twice… the body is now converted
  to an `NSAttributedString` and written back as RTF (a single unambiguous
  rich-text flavor) plus a rendered plain-text fallback."* Our verified paste used
  `public.html`, so we would have shipped the double-insertion bug.

⚠️ **Also worth crediting: pasting is the only route where Mail generates the
`multipart/alternative` itself**, so `text/plain` comes out populated. That is one
of the things our `.emlx` rewrite exists to hand-fix.

### Notes on the rest

- 🛑 **jayvee6's `reply.applescript` is the naive reply, and it loses the
  quotation silently.** `set replyMsg to reply m` then `set content of replyMsg to
  msgBody` — `content` is a full replace, so Mail's quoted original is discarded
  and the new body is wrapped. It also resolves the target with `first message of
  targetMbox whose message id = targetId`, **a whole-mailbox predicate**, which is
  the pattern that wedges Mail's scripting interface on a large mailbox; and it
  passes whatever it finds to `reply`, with no guard against replying to a draft
  (which wedged Mail here). Its skill blocks LLM-generated *sends* and requires
  manual dispatch from Mail — the same discipline as our `--confirm`.
- **abhinavag-svg's `docs/plans/mail-rework-plan.md` is a plan to build what we
  already ship**, from the same symptoms: AppleScript reads are slow, time out,
  and cannot answer chronological queries; the recommendation is a hybrid of local
  index for reads and AppleScript for actions. Independent confirmation of the
  architecture. The compose problem is not on their roadmap.
- ⚠️ **They read the Envelope Index by *snapshotting* it, and got the hard part
  right: `mail_store.py:138` copies `-wal` and `-shm` alongside the main file.**
  A copy without the write-ahead log is stale in both directions — the same trap
  as AddressBook `immutable=1` in [`apple-phone-store.md`](apple-phone-store.md).
  The cost they accept instead is a 900s snapshot TTL, so "any new mail?" can be
  fifteen minutes out of date. We read live in 0.04s and need neither.
- **fatbobman/mail-mcp-bridge is read-only and arrived at our read architecture
  independently**: Envelope Index → `ROWID` → locate the `.emlx` → parse. No
  compose path, so nothing on the wrapper.
- **Macuse is a signed, closed-source MCP app and cannot be scored.** It
  advertises "read, compose, send emails" and "reply to emails" over Full Disk
  Access, and publishes no mechanism — no tool names, no parameters, nothing on
  HTML or rich text. Being a signed app does not unlock a route we lack: the
  entitlement that would matter is MailKit's, and Apple documents that as unable
  to change a message body. To score it, install it and read the drafts it
  produces.

### And one dead end that looks promising and is not

🛑 **Shortcuts / App Intents is in nobody's candidate list, and should stay that
way.** Mail exposes `ComposeMessageIntent`, `SaveDraftIntent`, `SendDraftIntent`
and `DeleteDraftIntent` — which would have been strictly better than every
workaround above (clean body *plus* attachments *plus* account selection, no
credentials, no keystrokes). They are unreachable: absent from the Shortcuts
action picker, unsignable (`Tools.visibilityFlags & 4` is unset), and unsigned
import is refused. Apple Intelligence is **not** the gate. Do not spend the
afternoon we spent on it.

## Cross-source search — the "open Spotlight" framing

**Gathered 2026-08-25.** The three surveys above ask whether anyone reads or
writes one Apple app better than we do. This one asks a different question, the
one `lab/` raised: *has anyone built an open, CLI-first index across all of a
person's local data — the thing Spotlight is and `mdfind` cannot express?*

**Short answer: one project, and it is good.** [LEANN](https://github.com/StarTrail-org/LEANN)
is the only peer in the field that indexes Apple Mail and `chat.db` behind a
real CLI. Everything else splits into four camps that each miss on one axis:
GUI apps over **files only**, note-app plugins over **one corpus**, screen
recorders that **capture instead of read**, and launchers that just **re-query
Spotlight's keyword index**.

### The field

| Project | Lang | ★ | Pushed | License | Sources | Interface |
|---|---|---|---|---|---|---|
| [LEANN](https://github.com/StarTrail-org/LEANN) | Python | 12,835 | 2026-08-21 | MIT | files, code, **Apple Mail**, **iMessage**, WeChat, browser history, ChatGPT/Claude logs, Slack, Twitter | **CLI** + MCP |
| [khoj](https://github.com/khoj-ai/khoj) | Python | 36,716 | 2026-08-02 | **AGPL-3.0** | docs, Obsidian, Notion, web | server + web/app plugins |
| [onyx](https://github.com/onyx-dot-app/onyx) | Python | 31,756 | 2026-08-25 | mixed | ~40 SaaS connectors | server |
| [screenpipe](https://github.com/screenpipe/screenpipe) | Rust | 21,222 | 2026-08-25 | mixed | **screen + audio capture** | app + SDK |
| [SurfSense](https://github.com/MODSetter/SurfSense) | Python | 16,007 | 2026-08-25 | mixed | web, uploads, connectors | server |
| [reor](https://github.com/reorproject/reor) | JS | 8,569 | **2025-05-13** | AGPL-3.0 | its own markdown vault | app (stale) |
| [omni-macos](https://github.com/hanxiao/omni-macos) | Swift | 217 | 2026-08-24 | Apache-2.0 | files + Photos, **all modalities** | app + HTTP + MCP |
| [semantic-mail](https://github.com/yahorbarkouski/semantic-mail) | Python | 73 | 2025-06-21 | — | **Gmail API** | CLI |
| [mcp-apple-notes](https://github.com/RafalWilinski/mcp-apple-notes) | TS | 411 | **2024-12-17** | **none** | Apple Notes | MCP (dead) |
| [Memsearch](https://www.memsearch.app/) | closed | — | — | closed | files, photos, PDFs | app |
| [Recoll](https://www.recoll.org/) | C++ | — | — | GPL | files, mbox/maildir | GUI + `recoll -t` |

Sources and interfaces are from READMEs except where a subsection below says the
source was read.

### LEANN — the only real peer, and worth reading

MIT, MLsys 2026 paper ([arXiv 2506.08276](https://arxiv.org/abs/2506.08276)),
Berkeley Sky Lab. `leann build` / `search` / `ask` / `watch` / `list`. One index
per corpus (`mail_index`, `imessage_index`), so a query is per-source; there is
no cross-source fusion and no notion of a record's native id.

🛑 **Its storage decision is the opposite of ours and it is defensible.** LEANN
stores a pruned proximity graph and **recomputes embeddings at query time**
rather than keeping them — 79 MB for 780k email chunks against 2.4 GB, a 97%
saving, paid for in query-time compute. We store int8 vectors at 512 bytes a
chunk, about 122 MB for 239k chunks, and scan them with Accelerate in 15 ms.
Neither is wrong. **Their bet is that disk is scarce; ours is that a warm daemon
and a fast scan are cheaper than re-embedding.** If the index ever has to cover
a corpus ten times this size, read their paper before adding a shard.

*Verified by reading `apps/imessage_data/imessage_reader.py` and
`apps/email_data/LEANN_email_reader.py`:*

- 🛑 **Its iMessage reader drops every `attributedBody` message.** The query is
  `WHERE m.text IS NOT NULL AND m.text != ''`. On this store that silently
  discards 4,227 rows, **1,921 of which are ordinary messages with real words in
  them** — see [`apple-messages-store.md`](apple-messages-store.md). This is
  exactly the trap we documented, met by the strongest project in the field. It
  does not look like a bug; it looks like a quiet gap in the history.
- 🛑 **It divides every message date by 1e9 unconditionally.** `chat.db` holds
  Apple-epoch **nanoseconds** in modern rows and whole **seconds** in pre-10.13
  ones. A seconds row divided by a billion lands on 2001-01-01, so the oldest
  conversations all date to the epoch. Our reader sniffs the magnitude. It does
  handle `0` as unset, which is the other half of the same trap.
- ⚠️ **Its mail reader never opens the Envelope Index.** It `os.walk`s
  `~/Library/Mail/**/Messages` for `*.emlx`, splits the byte-count prefix off the
  first line, and hands the rest to Python's `email` module. Consequences: no
  account name, no mailbox, no read or flagged state, no way to exclude trash and
  junk, and every file must be opened on every build. This is the position
  `apple-pim` moved us off in July.
- ⚠️ **HTML parts are skipped by default** (`include_html=False`), so an
  HTML-only message contributes its subject and nothing else. With the flag on,
  raw tags go into the embedding — there is no HTML-to-text step either way.
- ⚠️ **`_payload_to_text` decodes every part as UTF-8 with `errors="ignore"`**
  and never reads the part's charset, so a Latin-1 body loses its accented
  characters before it is ever chunked.
- ⚠️ **Attachment bytes are not in the `.emlx`** — Mail strips them out — so
  walking the files alone cannot see them. Nothing in the reader looks in
  `Attachments/`.

**No Notes, no Calendar, no Contacts, no Reminders, no places.** The `apps/`
directory is documents, code, email, iMessage, WeChat, browser history, LLM chat
logs, Slack and Twitter. That is the gap we sit in.

### The other camps, and why each one misses

- **Files only.** [omni-macos](https://github.com/hanxiao/omni-macos) is the best
  built thing here — MLX-Swift, `jina-embeddings-v5-omni`, text/image/audio/video
  in **one vector space**, bf16 vectors in SQLite with a 4-bit quantized replica
  for memory pressure. It indexes the file system and the Photos library and
  nothing else, and it has **no CLI**: an HTTP API on `127.0.0.1:51234` plus MCP.
  ⚠️ **The multi-modal shared space is an idea worth keeping** for the day
  attachments and screenshots enter the index. Its model weights are CC-BY-NC-4.0
  while its code is Apache-2.0 — the weights are the part that cannot be shipped.
- **One corpus.** `mcp-apple-notes` (411★, **no license**, untouched since
  December 2024), `notelens`, `apple-notes-semantic-search`, `imessage-rag`,
  `semantic-mail` (Gmail API, not Mail.app). Each proves its own source and stops
  there. None of them can answer "which app holds this".
- **Capture, not read.** [screenpipe](https://github.com/screenpipe/screenpipe)
  (21k★) records the screen and microphone continuously. ⚠️ **It is a different
  product with a different threat model**: it manufactures a corpus that did not
  exist rather than indexing the one the user already has. Worth naming when
  someone asks why we do not "just record everything" — every record we index has
  a native id that reads back through a real API, and a screenshot has none.
- **Launchers.** Raycast, Alfred and the rest **re-query Spotlight's keyword
  index**. They add actions, clipboard history and extensions; none of them
  builds an independent body index over mail or messages, and none does semantic
  matching over local records. So "a better Spotlight" in the launcher market
  means a better *front end to the same index* — not a second index.
- **Lexical desktop search.** [Recoll](https://www.recoll.org/) is the honest
  ancestor: Xapian, BM25, a real CLI in `recoll -t`, and mail support for
  mbox/maildir. **No semantic arm and no Apple app stores** — Notes, Messages,
  Calendar and Contacts are not files, so a file indexer cannot see them at all.

### The architecture converged, which is corroboration

The hybrid design in `lab/` is now the field default rather than a bet: **SQLite,
FTS5 for the lexical arm, vectors for the semantic one, Reciprocal Rank Fusion to
merge them, one file, no server.** `sqlite-vec` plus FTS5 plus RRF is a written-up
pattern with worked examples, and
[vstash](https://arxiv.org/pdf/2604.15484) is the same shape in a paper.
`RRF_K = 60` is everyone's constant.

🛑 **Where we differ is the fusion rule, and it was measured, not inherited.**
We take **MAX, never SUM**, over the arms — summing reciprocal ranks rewards a
record for appearing in both lists over a record that one arm ranked first. See
`lab/index.py:1933` and `lab/RANKING.md`. Nothing surveyed discusses this.

### Apple's own position, updated

The [CoreSpotlight measurement](#corespotlight-measured) still stands and now has
company:

- ⚠️ **Apple is building the semantic index we cannot read.** macOS 26.6 spends
  background time generating embeddings so that a Mac arrives at macOS 27 with a
  **semantic Spotlight index already built**. That index is the OS's, per app
  bundle, and a CLI has no bundle.
- 🛑 **`CSUserQuery` semantic search is still reported non-functional by
  third-party developers**, more than a year after WWDC24 announced it — see
  Apple's forum threads [767355](https://developer.apple.com/forums/thread/767355)
  and [793867](https://developer.apple.com/forums/thread/793867). Our own probe
  returns **0 items and no error**, which matches. So the supported route is
  neither readable nor, by other people's accounts, working.
- **`util/check-spotlight` is the tripwire.** Re-run it after a macOS 27 upgrade
  rather than re-investigating; it exits 0 only if something came back.

### What we have that this half of the field does not

- **Eight sources under one query, with `tool` and a native id on every record.**
  LEANN indexes two Apple sources into two separate indexes. Nothing surveyed
  indexes Notes, Calendar, Contacts, Reminders and visited places at all.
- **The index stores ids and defers to the reader.** Every peer here treats the
  indexed copy as the answer. A hit from `apple-index` is a pointer you read back
  through `apple notes export <id>`, so a stale chunk can never become the answer.
- **Geography as a first-class question.** `near` and `nearby` join a Maps
  arrival to a calendar event by coordinate. No project in this survey has a
  spatial arm.
- **Local embeddings with no API key and no PyTorch.** Core ML `e5-small-v2`,
  878 chunks/sec, byte-identical to the Python path. Memsearch sends text to
  **Google Gemini** for embeddings; semantic-mail needs Ollama; Khoj needs a
  server. ⚠️ omni-macos is the one peer that is genuinely on-device and
  first-class about it.
- **A written-down consent and deletion story.** [`lab/SECURITY.md`](../lab/SECURITY.md)
  records that the index holds the plaintext of every email and is not encrypted,
  as a decision. `apple-index forget` deletes the index, the logs and the consent.
  No surveyed project states what its index holds or how to destroy it.

### Ideas worth taking from here

- **Graph-based selective recomputation** (LEANN) — the answer if the index ever
  outgrows a full int8 scan. MIT, so readable, and the paper is the better source.
- **One shared vector space across modalities** (omni-macos) — for attachments,
  screenshots and voice memos later. Note the weights' licence.
- **`leann watch` with a Merkle-tree snapshot** for change detection — compare
  against the per-source watermarks in [`lab/INCREMENTAL.md`](../lab/INCREMENTAL.md)
  and sift's four-field fingerprint above.
- **Report the `attributedBody` and nanoseconds findings upstream.** LEANN is MIT,
  active, and both are small fixes. It is the one project in this survey where
  our measurements would land.

### Refreshing this section

```
for r in StarTrail-org/LEANN khoj-ai/khoj onyx-dot-app/onyx \
         screenpipe/screenpipe MODSetter/SurfSense reorproject/reor \
         hanxiao/omni-macos yahorbarkouski/semantic-mail \
         RafalWilinski/mcp-apple-notes; do
  gh api "repos/$r" --jq '"\(.full_name)\t★\(.stargazers_count)\tpushed \(.pushed_at[0:10])\t\(.license.spdx_id)"'
done
gh search repos "local semantic search personal data" --limit 30
gh search repos "apple notes semantic search embeddings" --limit 20
```

## Personal timelines — the archive framing

**Gathered 2026-09-14.** The section above asks who else searches across a
person's local data. This one asks the question the `plugins/` work raised:
*has anyone built the archive — one store holding every message, photo, place
and contact, imported from wherever they live, kept after the sources die?*
An index stores ids and defers to the reader; an archive stores the content.
So: should apple-tools **(a) read such an archive as a plugin source, (b)
feed one from `apple-index`, or (c) neither?**

**Short answer: (c), for now, and the reason is structural.**
[Timelinize](https://github.com/timelinize/timelinize) is the one serious
archive in the field. It reads three Apple stores itself — carrying two of the
traps this repo documents — and every source it has that we lack arrives as
an export nobody here has imported. There is no write path into it short of
compiling a Go data source into its tree, so (b) is not on offer; (a) is a
300-line plugin that would ingest zero rows today.

### The field

| Project | Lang | ★ | Pushed | License | Reads Apple stores | Interface |
|---|---|---|---|---|---|---|
| [Timelinize](https://github.com/timelinize/timelinize) | Go | 3,664 | 2026-05-22 | **AGPL-3.0** | `chat.db`, `AddressBook-v22.abcddb`, `Photos.sqlite` — from disk, on request | app + HTTP + **symmetric CLI** |
| [HPI](https://github.com/karlicoss/HPI) | Python | 1,630 | 2026-09-12 | MIT | **none** — modules over exports on disk | `hpi query` → JSON/GPX |
| [perkeep](https://github.com/perkeep/perkeep) | Go | 7,241 | 2026-02-01 | Apache-2.0 | none | server + `pk` |
| [monica](https://github.com/monicahq/monica) | PHP | 25,305 | 2026-04-24 | AGPL-3.0 | none (vCard import) | web app |
| [dawarich](https://github.com/Freika/dawarich) | Ruby | 10,395 | 2026-09-14 | AGPL-3.0 | none (phone GPS) | REST — **already a plugin here** |

Timelinize and HPI were read; the other three are metadata only.

### Timelinize — the archive, read closely

Go, 360 of 407 commits by one author, last release **v0.0.28 on 2025-10-17**.
The README's own CAUTION: *"The schema is still changing … Expect to delete
and recreate your timelines."* `timeline/schema.sql` has had 4 commits in the
last year, the last on 2025-10-24 — calmer than the warning — but the `repo`
table's `version` key is still `1` and has never moved, so an outside reader
cannot tell one schema from the next.

*Verified by reading `timeline/schema.sql`, `db.go`, `timeline.go`:*

- **A timeline is a folder**: `timeline.db`, `thumbnails.db`, `data/` (item
  files by date), `assets/`, a `timelinize_repo.txt` marker. **Plain SQLite,
  no encryption**: `mattn/go-sqlite3` + `sqlite-vec`, `_journal_mode=wal`, one
  write pool capped at a single connection, a separate `mode=ro` read pool —
  **so an outside read-only opener while the app runs is the pattern the app
  uses on itself.**
- **`items` is one wide table** — `data_source_id` + `original_id` (`UNIQUE`
  together), `classification_id`, an owner `attribute_id`, `timestamp` in Unix
  **milliseconds** with `time_offset_origin`, `data_text` up to **100 KiB**
  (more, or binary, goes to a file under `data/`), `metadata` JSON,
  lat/lon/alt, `original_id_hash`, `initial_content_hash`, `modified`,
  `deleted`. Eleven classifications, `message` through `event`.
- **Entities are three tables**: `entities` (`person`/`creature`/`place`),
  `attributes` (`UNIQUE(name, value)`, so one `email_address=a@b.com` row is
  shared by everyone who has it), `entity_attributes` marking an identity *on
  a source*. `relationships` links items and attributes by label (`sent`,
  `attachment`, `reply`, `reacted`); conversations are derived, not stored.
- 🛑 **No FTS table anywhere.** Text search is `items.data_text LIKE '%' || ?
  || '%'` (`search.go:573`). `embeddings` is one `BLOB` per item.

*Verified by reading `timeline/datasource.go`, `graph.go`, `interactive.go`,
`processing.go`, `jobs.go`, `datasources/generic/generic.go`:*

- **A data source is a Go package registered in `init()`**: `Recognize(DirEntry)
  → {Confidence, DirThreshold}` (filename, header or expected-sibling checks,
  never a walk) and `FileImport`, which sends `*Graph` values down a channel —
  one `Item` *or* `Entity`, `Edges` to other graphs, a JSON `Checkpoint` so a
  paused import resumes. `APIImporter` is marked `TODO: unused?`.
- 🛑 **No plugin mechanism, no external write path.** `submit-graph` and
  `next-graph` exist for an "interactive import" and `interactive.go` returns
  `errors.New("TODO: WIP")`. The `generic` source makes **one item per file**
  dated by EXIF or mtime; it reads no records. The ways in are a Go source in
  their tree, or files in a format an existing source recognises (`.ics`,
  `.vcf`, `.eml`/`.mbox`, GPX, GeoJSON, a Takeout archive).
- **Re-import is the whole incremental story.** `loadItemRow` matches on
  `retrieval_key`, then `(data_source_name, original_id)`, then the two hashes
  for rows the user edited or deleted, then `ItemUniqueConstraints` with
  **soft nulls** (an incoming NULL means unknown). Existing items are
  **skipped by default**; `ItemUpdatePreferences` opts into per-field updates.
  Good dedup. ⚠️ **But no source keeps a watermark** — `imessage` re-reads
  every row of `chat.db` and relies on the `guid` match — and `jobs.repeat`
  exists while every `CreateJob` caller passes `0`. Compare
  [`lab/INCREMENTAL.md`](../lab/INCREMENTAL.md).

*Verified by reading `datasources/imessage/{imessage,appledate,nsstring}.go`,
`applecontacts/macaddrbook.go`, `applephotos/applephotos.go`,
`email/email.go`, `calendar/calendar.go`:*

- **Three Apple stores are opened straight off disk, `mode=ro`, no copy** —
  `chat.db` (Recognize wants an `Attachments` sibling, so `~/Library/Messages`
  as a folder works), `AddressBook-v22.abcddb` (a walk of the `AddressBook`
  folder, so `Sources/<uuid>/` accounts are found), `Photos.sqlite` inside a
  `.photoslibrary`. Nothing in the tree mentions Full Disk Access.
- 🛑 **`attributedBody` is read — and dates are divided by 1e9
  unconditionally.** `message.timestamp()` is `CocoaNanoToTime(*m.date)`, the
  LEANN trap exactly: a pre-10.13 row of whole seconds lands on 2001-01-01.
  **Two of the three projects in the field that read `chat.db` mis-date the
  oldest conversations.** The `attributedBody` decoder is a byte pattern scan
  (find `01 2b`, cut at `86 84`, drop one or three prefix bytes), not a
  typedstream parser; it cannot be measured from here.
- ⚠️ **Contacts become entities with no source identity.** `ZUNIQUEID` is
  never read, so a card with no email or phone can never be matched on
  re-import. `ZMAIDENNAME` *is* read, which is more than most.
- 🛑 **Photos faces: `ZDETECTIONTYPE` 1 → `person`, 4 → `creature`, and 3 —
  a dog, measured here — falls through to the default, which is `person`.**
  The "Emma is a dog" trap from [`apple-photos-store.md`](apple-photos-store.md),
  met halfway. `ZPERSONURI`, the `UUID:ABPerson` that joins a face to a card,
  is kept as a metadata string and never joined.
- **Not read from any Apple store**: Notes, Mail (`.emlx` is not `.eml`),
  Calendar (`.ics` files only), Reminders, Maps, CallHistory. The `iphone`
  source reads a **backup** via `Manifest.db`, and not call history.

*Verified by reading `timeline/search.go`, `ml.go`,
`tlzapp/python/server/server.py`, `tlzapp/endpoints.go`, `app.go`:*

- **Semantic search is a Flask server on `127.0.0.1:12003` running
  `google/siglip2-base-patch16-naflex` under PyTorch** (`requires-python
  ~=3.13.0`). On-device — MPS, CUDA, CPU on OOM — but a second runtime the Go
  binary spawns; `semantic_text` fails with `python server not ready` without
  it. **Text and images share one space**, so a text query ranks photos — the
  omni-macos idea, shipped. ⚠️ **One vector per item over the whole text with
  `truncation=True`**, no chunking, so a long note is its opening. Ranking is
  `vec_distance_l2 … ORDER BY distance` — a brute-force scan like ours, with
  no lexical arm to fuse. *Not verified:* SigLIP2's text token limit.
- **Thirty-one commands in one table, and the CLI is the API.** `RunCommand`
  turns argv into the endpoint's JSON (`--data-text x` → `{"data_text":"x"}`),
  posts to `127.0.0.1:12002/api/<command>` if a server answers and otherwise
  serves it **in-process** — `timelinize search-items --repo … --data-text
  budget` works with the app closed and prints `{"items":[{"id",
  "data_source_name", "classification", "original_id", "timestamp",
  "data_text", …}]}`. The native id survives as `original_id`; the UI
  addresses an item at `/items/<repo_id>/<id>`.
- ⚠️ **The 3D map is Mapbox**, keyed by `mapbox_api_key`, so the map panel
  sends the viewed region to a third party — the same class of exception as
  our MapKit panel, and unmentioned in the README.

### HPI — the other framing, and the one closer to ours

*Verified by reading `README.org`, `doc/QUERY.md` and the `src/my/` listing:*
a Python package named `my`, one module per source, **no database and no
index** — each module parses an export already on disk, and `hpi query
my.reddit.all.comments --recent 4w` runs it and prints JSON (GPX for
locations), with `--order-key`, `--after`/`--before` and `--stream` for `jq
select`. **That is what `apple <tool> --json` already is**, minus the ordering
flags. ⚠️ **No Apple module exists**: `smscalls` is Android's SMS Backup &
Restore XML, `calendar` is public holidays, `photos` is EXIF over folders —
and `photos/main.py` geocodes a folder's `geo.json` place name through
**Nominatim**, a network call nothing flags. MIT.

### The other camps

- [perkeep](https://github.com/perkeep/perkeep) keeps blobs by hash with a
  search index over them; "keep this forever", not "what did they text me".
- [monica](https://github.com/monicahq/monica) is the `people` report as a
  hand-entered CRM, with vCard import and no timeline.
- [dawarich](https://github.com/Freika/dawarich) is already
  `plugins/dawarich/`. Timelinize's `location` class is the same data with no
  end time — the one field Dawarich has and Maps lacks.

**Licence.** Timelinize, monica and dawarich are AGPL-3.0. A separate process
reading `timeline.db`, or calling `127.0.0.1:12002`, is not linking, and
nothing here would carry their code; a Go source *inside* their tree would be
a contribution under their licence. That is all that needs saying, and it is
not legal advice.

### What we have that this camp does not

- **Eight Apple stores read where they live, with the traps measured.**
  Timelinize reads three and carries two of the traps we documented.
- **A change signal per source**, against "re-read everything and dedup";
  **FTS5 and vectors with no second runtime**, against `LIKE` plus a Python
  3.13 PyTorch server.
- **Ids, not copies.** Their archive *is* the copy — right for an archive,
  wrong for an index.
- **A consent and deletion story, and a plugin manager that names every
  network host.** Their README does not mention the Mapbox call.

### Read it, feed it, or neither

**(a) A plugin reading `timeline.db`.** ~300 lines of Python on the
`dawarich` pattern: `manifest` with `path` as its one key, `status` checking
`repo.version == 1`, `index` selecting from `extended_items` with `mode=ro`;
`uid = timelinize:<classification_name>:<items.id>`, `native_id = items.id`,
`url = /items/<repo_id>/<id>`, `occurred = timestamp/1000`, `body =
data_text`, lat/lon straight across, `people` via `relationships` →
`entities.name`, `rev = coalesce(modified, stored)`. 🛑 **Two traps.** A
`location` item has a coordinate and no country, and the `places` rule wants
the country in `container` — so reverse-geocode (refused; a network call) or
emit no `place` kind. And **every Apple source they import is one we already
index**: filter `data_source_name NOT IN ('imessage','apple_contacts',
'apple_photos','iphone','icloud')`, or the index holds every message twice.
*What it would answer that we cannot:* Facebook, Instagram, Twitter,
Telegram, WhatsApp, Google Location and Photos, Strava, Flighty — **if a
Timelinize repo holding those exists on the machine. None does.** Cost: two
days; value today: zero rows.

**(b) Feeding it from `apple-index`.** No record-shaped way in. The routes
are a Go source in their tree — a second copy of every store reader, under
AGPL — or an exporter writing formats they recognise: `.ics` from Calendar
(they keep `UID` as `original_id`, so re-export dedups), `.vcf` from Contacts,
`.eml` from Mail by stripping the `.emlx` byte-count line — ⚠️ with **empty
attachment parts**, since Mail keeps the bytes outside the file — and GPX
from Maps visits. Notes, Reminders and CallHistory have **no format they
read**. *What it would answer:* nothing we cannot; it puts our readers under
their UI. Cost: a week; value: presentation.

**(c) Neither — the recommendation.** The Apple half we read better, the
non-Apple half has no data behind it here, and the author says to expect to
delete and recreate the archive. **Revisit on either trigger:** a Timelinize
repo on this machine holding a non-Apple source, or `repo.version` moving
past `1`, which would mean the schema is being versioned for outside readers:

```
sqlite3 -readonly "<repo>/timeline.db" "SELECT value FROM repo WHERE key='version'"
```

### Ideas worth taking

- **`time_offset_origin`** — a byte recording *how* a time zone was inferred.
  Our `messages` reader sniffs a date's magnitude and says nothing about
  having done so; a provenance field on the record is the honest version.
- **Soft-null unique constraints** — an incoming NULL means "unknown", not
  "must match NULL". [`todo-call-archive.md`](todo-call-archive.md) will meet
  exactly this when a relayed call and an archived one differ only in what
  one of them lacks.
- **`initial_content_hash` beside the id hash**, so an item the user edited or
  deleted is recognised on re-import and not resurrected. Nothing in
  `apple-index` distinguishes "gone from the source" from "never seen".
- **Report upstream**: the unconditional 1e9 divide and `ZDETECTIONTYPE 3`.
  One-line fixes in an active repo, as with LEANN above.

### Refreshing this section

```
for r in timelinize/timelinize karlicoss/HPI perkeep/perkeep monicahq/monica Freika/dawarich; do
  gh api "repos/$r" --jq '"\(.full_name)\t★\(.stargazers_count)\tpushed \(.pushed_at[0:10])\t\(.license.spdx_id)\t\(.language)"'
done
gh api repos/timelinize/timelinize/releases/latest --jq '"\(.tag_name) \(.published_at[0:10])"'
gh api 'repos/timelinize/timelinize/commits?path=timeline/schema.sql&per_page=100' --jq 'length'
for p in timeline/schema.sql timeline/interactive.go tlzapp/python/server/server.py \
         datasources/imessage/imessage.go datasources/applephotos/applephotos.go; do
  mkdir -p "$(dirname "$p")"; curl -sfL "https://raw.githubusercontent.com/timelinize/timelinize/main/$p" -o "$p"
done
grep -n 'CocoaNanoToTime(\*m.date)' datasources/imessage/imessage.go   # the 1e9 trap: still there?
grep -n 'case 3:' datasources/applephotos/applephotos.go                # dogs: still persons?
grep -ci 'fts' timeline/schema.sql                                      # 0 until they add FTS
grep -n 'TODO: WIP' timeline/interactive.go                             # still no way in?
grep -n '^MODEL' tlzapp/python/server/server.py                         # still SigLIP2?
```

## Apple's own knowledge graph — the one already on the disk

**Measured 2026-11-25 on macOS 27.3.** Prompted by Eighth Rank's
[*Anatomy of Apple's Personal Knowledge Graph*](https://8rank.ai/game/apple-intelligence-personal-knowledge-graph)
(Dario Pasquini and Michał Bazyli, 2026-10-28, tested on macOS 26.6.2). Their
companion dashboard is [8rank/iKnow](https://github.com/8rank/iKnow); the forensic
side is [iLEAPP](https://github.com/abrignoni/iLEAPP). We had not known about any
of it: nothing in this repo named the store before this section.

🛑 **This is not a peer project, it is a store** — the same kind of thing as
`chat.db` or the Photos library — and it already claims to know how people are
related to the user. `util/intelligence-graph` reads it; `check` is the tripwire
for a macOS update. This section describes Apple's software only: counts and
comparisons from a real store are personal data and stay out of this repo.

### What it is

- **`knowledgeconstructiond`** (`man 8 knowledgeconstructiond`) builds it, with
  `intelligenceplatformd`. **`~/Library/IntelligencePlatform`** holds plain
  SQLite under the calling terminal's **Full Disk Access**, like Mail and
  Messages — so it fits the local-only rule and needs no new grant.
- **`graph.db` → `stable_graph`** is a triple store: `subject` (an integer id),
  `predicate`, `object`, plus `relationshipId` / `relationshipPredicate` so an
  edge can carry its own fields, `sources` (a bitmask) and `confidence`.
  `expired_stable_graph` holds retracted rows.
- **`ontology.db`** labels the codes: **181 classes, 278 predicates**, exactly
  the article's numbers. `SB104` person, `SB10` organization, `SB152` place,
  `PS33` name, `PS102` "same as", `PS598` "has association".
- **`Artifacts/entityTagging/entityTagging.db`** is one row per person with 17
  relationship scores (`mother` … `unknown`). `mdid` is the graph's `subject`.
- **`sources` is a bitmask, inferred, not documented.** Each bit appears on
  exactly one kind of `PS102` identifier: `1` cnContact, `2` inPerson (App
  Intents), `32` phPerson (a Photos face cluster), `256` ekEvent, `2048` sgEvent
  (Siri Suggestions), `8192` faFamilyCircle, `32768` lsBundleRecord (installed
  apps), `1048576` inGroup (App Intents group). The `PS1` row of an entity
  carries the OR of all of them.

### Where its people come from

All of this is the article's account, not a measurement of ours.

- **The sources** are Contacts, Photos faces, Calendar titles and attendees,
  Family Sharing, the Medical ID emergency contact, what Siri Suggestions finds
  in Mail and Messages, people that apps donate through App Intents, and
  installed apps.
- **A person can have no name** in the store.
- **Embedding models match records**: they are one of ten signals that decide
  whether two records are the same person.

### Where its relationships come from

Also from the article:

- **`PS598` mixes copies and guesses.** The article lists Contacts, Health,
  Family Sharing, Screen Time and Photos as its sources, filled by copying, by
  rules and by a model, and says only `confidence` separates what you typed from
  what the Mac worked out.
- **The family scores live apart, in `entityTagging.db`**, recomputed every day.
  Two XGBoost classifiers ship with the ontology, `EntityTagging_Family` and
  `EntityTagging_FamilyAndFriends`. Each reads 144 features: who the person is,
  when and how you communicate, and the photos you both appear in.
- **Only two of the 17 columns have a shipped model behind them.** The authors
  could not trace what fills the other fifteen.
- **`mother` and `father` roll up into `parent`**, `sister` and `brother` into
  `sibling`, `son` and `daughter` into `child`; `partner` rolls up into nothing.
- **The scores take a handful of values, and most people sit on one default**,
  which is what the classifier writes when it has nothing to say.
- **A retracted row moves to `expired_stable_graph`** and keeps its confidence
  and sources. A score can outlive the row it came from.

### What we take from it

- **`apple-index` does not ingest this store.** The format is private and
  undocumented, and Apple can change it in any update.
- **`check` watches the format.** The article was written on 26.6.2; this is
  27.3 and the schema matched. Run `util/intelligence-graph check` after every
  macOS update: it exits 0 if the columns, the ontology size or the set of
  source bits changed.
- **The script only reads.** `people` and `compare` take the apple-index columns
  from the report `apple-index people` stored last, and say so when it is
  missing or old.
- 🛑 **`people` and `compare` print names, and `summary` prints counts of the
  user's own data.** They are terminal tools, like `apple-index people`; their
  output never leaves the machine.

### Refreshing this section

```
util/intelligence-graph check              # 1 = unchanged, 0 = changed
util/intelligence-graph summary --json     # counts, no names; keep them local
util/intelligence-graph compare            # tags vs Contacts, prints names
man 8 knowledgeconstructiond
gh api repos/8rank/iKnow --jq '"\(.pushed_at[0:10]) ★\(.stargazers_count)"'
```
