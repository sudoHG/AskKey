# Changelog

Notable changes to AskKey are documented here, grouped by release and change type.

## [Unreleased]

## [0.10.0] - 2026-12-31

### Added

- **Install by double-clicking.** Opened from the DMG or anywhere else outside Applications, Ask Key offers to install itself there, or to update an older copy, and then opens the installed one. If the installed copy is as new or newer, it opens that one directly. A failed update leaves the installed copy as it was. See [Install](README.md#install).

### Changed

- **Agent access shows where every client stands** as soon as it opens: clients that need attention, connected ones, those that are ready to connect, and those that are not on this Mac. It reads their local settings files and starts nothing. Each client has its product's mark, **Connect** goes straight to the change that you confirm, and **Check Again** in a connected client's details verifies the connection.
- Agent access accepts settings that a client adds to Ask Key's entry without changing what runs, such as timeouts and tool approval modes, and keeps them. An entry that is turned off, or that changes the program, its environment or its tools, needs attention.
- The DMG opens as a laid-out window with an arrow from Ask Key to Applications.
- The website serves the downloads and the update feed, so that neither needs a connection to GitHub.

### Fixed

- Settings, Agent access, Pending requests, Access records and the Recycle Bin open from the sidebar while no credential is saved. Before, the page stayed on the welcome page.
- The system authentication prompt reads as one sentence for every action, in English and Simplified Chinese.
- When management locks by itself, open backup windows close and an empty library returns to the welcome page.
- A credential created from Agent access shows in the library right after it is saved.
- Agent access no longer offers to set up Cursor or Grok CLI on a Mac without them, and reports a Codex reminder that Codex does not trust yet.

## [0.9.0] - 2026-12-28

### Added

- **Sync between Macs.** Up to 8 Macs on the same Apple Account share one encrypted credential library through your private iCloud database. Every Mac needs macOS 26 or later. Sync is off until you add a Mac, join a synced library or restore one from iCloud in Settings → **Sync**. To add a Mac, copy a link to it, type one six-digit code on each Mac and authenticate on both. The new Mac can then read the library, and shows what the merge will add, link and rename before its own credentials change. See [Sync between Macs](README.md#sync-between-macs).
  - Credentials, files, names, mappings, usage instructions, private notes, groups, expiry dates, permissions, deletions and restores sync. Approvals, timed allowances, access records, settings, client configurations and paired iPhones stay on each Mac.
  - An **Allow** set on one Mac applies on the others. Turn off **Use Allow from other Macs** to decide on this Mac; the permissions it already has stay. **Hidden** applies on every Mac that receives it, whatever this setting says.
  - If the contents of a credential were edited on two Macs before either saw the other's edit, both show the conflict, and you choose **Keep This Mac's**, **Keep the Other's** or **Keep Both**.
  - **Remove…** ends another Mac's membership and changes the library key. The removed Mac keeps what it received, so **Credentials to Change** lists what to replace at its service.
  - An optional recovery key, shown once, opens the library in iCloud when all your Macs are lost: choose **Restore from iCloud…** on a new Mac.
- **Agent access** connects GitHub Copilot (Copilot CLI and VS Code, through `~/.copilot`), Antigravity (the agy CLI and the Antigravity app and IDE, through `~/.gemini/config`) and OpenCode (its global `opencode.json` or `opencode.jsonc`). Ask Key edits only its own entries and keeps comments, order and every other byte of these files. See [docs/client-integrations.md](docs/client-integrations.md) for what it writes and how to remove it.
- GitHub Copilot reminds the agent to check Ask Key before SSH, as Claude Code does. Antigravity starts each new session with that reminder. OpenCode has no reminder before SSH, and Agent access says so.
- The confirm step for GitHub Copilot and Antigravity says that commands you approve run outside the client's sandbox. When a sandbox keeps the helper from reaching Ask Key, the helper says the system blocked the connection and suggests Ask Key's MCP tools, instead of reporting that Ask Key is not running.

### Changed

- When a check proves that a client's Ask Key entry is turned off, edited or not loaded, or that its discovery hook is disabled or changed, **Agent access** shows that result until the next completed check. Canceling a later check no longer brings back Connected.

### Fixed

- Claude Code and Codex hooks no longer fail with a broken pipe when a shell command prints more than 64 KiB; the helper now reads the whole hook input before it answers.
- After **Erase Local Data**, settings can be saved and agents can connect again without reopening Ask Key.
- When the management session ends while a system prompt is open, the page locks and asks you to unlock. Before, it stayed open and every step failed with the same message.
- Saving an editor, changing a permission or replacing from a file never overwrites a credential that changed since you opened it. Ask Key shows the current version, and an import's **Replace** goes back to **Skip**.

### Security

- Ask Key refuses a list of environment variables that change how a program starts or loads code as delivery mappings, among them `PATH`, `DYLD_…`, `LD_…`, `NODE_OPTIONS`, `BASH_ENV` and `GIT_SSH_COMMAND`. Such a mapping can't be added, and a credential that already has one is neither delivered nor synced until you change it; its page names the mapping. A new item imported from an `.env` file under such a name is kept in the App only.

### Upgrade notes

- Ask Key 0.6.0 and later update to 0.9.0 with **Check for Updates…** or the daily check. Credentials, permissions, settings and paired devices are kept.
- The library format changes the first time 0.9.0 opens the library, even if you never turn on sync. 0.8.0 and earlier refuse to open an updated library and leave it unchanged. If you may want to go back, export a backup in Settings before you update. 0.6.0 has no backup: quit Ask Key and copy the folder `~/Library/Application Support/AskKey` in Finder instead.
- Ask Key for iPhone 0.2.0 keeps working and needs no update.

## [0.8.0] - 2026-12-07

### Changed

- Pairing and remote approval require macOS 26 and iOS 26 and use P-256 with ML-KEM-768 and ML-DSA-65. Local credential management and approval continue on macOS 14 and later.
- Update and open the Mac and iPhone apps. An existing pairing then upgrades on its own, with no prompt on either device, and remote approval resumes. The Mac keeps its local approval prompt available throughout the upgrade. Until it finishes, the iPhone's row in Settings → **Devices** reads "Update and open Ask Key on this iPhone." or "Finishing the update automatically.", and Ask Key for iPhone says the same about the Mac.
- `askkey run` and MCP `run` refuse a command whose first word starts with `-` or contains `=`. A script must start with a `#!` line that names its interpreter by absolute path, such as `#!/bin/sh` or `#!/usr/bin/env node`; before, a script without one ran under `/bin/sh`. A program that can't be found or started is reported before any approval, with the reason: the CLI exits with 127 or 126, and MCP returns `executable_not_found` or `executable_not_runnable`.

### Fixed

- When removing a device can't tell the other device at once, the Mac and the iPhone keep the notice and send it again for up to 30 days. The Mac's "Ask Key couldn't tell it" warning and the iPhone's "the Mac couldn't be told" banner disappear once it is sent.
- Device messages no longer wait for macOS or iOS to schedule their iCloud requests, which could hold them for a long time, for example in Low Power Mode on the iPhone. Each request now runs at once and gives up within a minute, and the next poll tries again.

### Security

- The Mac's approval card always shows the action and the credential's name. The agent's declared name and purpose are shortened and shown with quotes and invisible characters escaped, and a request whose declared name or purpose contains a line break or an invisible formatting character is refused. Usage instructions an agent writes can't contain invisible formatting characters; line breaks and tabs are still allowed.
- A change card names everything it changes. A changed delivery or masking makes the title "wants to change" with the **Change** button, the subtitle says so ("changes the delivery of 1 item"), and Details show `Delivery: … → …` and `Masking: on → off` under the item. A new item says where its value goes. Before, such a change read as a value replacement while the commit still stored the new delivery. A write card that can't show its change offers only **Deny**, and replacing a file's value reads "wants to replace the value of" with the **Replace** button.
- A run's approval binds the program Ask Key found through the agent's `PATH` and working directory, not the word the agent typed. The card shows the program's absolute path before the arguments, Ask Key starts that exact file, and the run is refused if the file was replaced after approval. Allow credentials and timed allowances start programs the same way. Before, a different program with the same name could receive the credential.
- Ask Key acts only on an erase checkpoint it sealed itself. An erase request it can't verify, including one that 0.7.1 or earlier left unfinished, deletes nothing: Agent access stays off, and the management window shows **Ask Key Can't Verify an Erase Request** with **Keep Library** and **Authenticate and Erase**, which needs the same typed confirmation and system authentication as **Erase Local Data**. If an erase confirmed there stops partway, **The Erase Didn't Finish** offers only **Authenticate and Erase**. Ask Key checks at every launch and unlock, before Agent access starts.
- The stored group list, which keeps groups without credentials, is sealed under its own key, so no other encrypted data in the library can be read back as group names. An unreadable list counts as no stored groups instead of an error.
- Replacing a credential's items from an imported file keeps each item's delivery and masking, matched by name, along with the credential's permission and expiry. Before, a re-import made a **Keep in App Only** item deliverable again, which an Allow credential then gave to agents without asking. When an import's name matches an existing credential, the editor and **Import from File** show its permission and expiry read-only with "Replacing keeps the current permission, expiry and delivery. You can change them on the credential page." With **Authenticate and Replace** chosen, both list new, differently delivered and **Removed** items under **Changes** before system authentication, adding "Agents can use the new items without asking you." for an Allow credential that gains a deliverable item. Choosing an `.env` file while editing a credential keeps deliveries the same way and shows the same list before saving.

### Upgrade notes

- Ask Key 0.6.0 and later update to 0.8.0 with **Check for Updates…** or the daily check. There is no schema migration; credentials, permissions, settings and groups with credentials are kept.
- Empty groups are dropped once. The first time 0.8.0 opens the library, it deletes the group list that 0.7.1 and earlier stored without reading it, and only empty groups depend on that list. Create them again if you still need them.
- Pairing and remote approval need macOS 26 and Ask Key for iPhone 0.2.0 from the App Store, which requires iOS 26. Update both apps and open them; an existing pairing then upgrades on its own. On macOS 14–25 the pairing stays inactive and you decide requests on the Mac. Ask Key 0.8.0 sends no requests to Ask Key for iPhone 0.1.0, and 0.2.0 refuses requests from Ask Key 0.7.1 and earlier.
- Downgrading to 0.7.1 keeps the library and settings; dropped empty groups don't come back. On macOS 26 and later, 0.8.0 moves a paired Mac's device identity to a format 0.7.1 can't read, so 0.7.1 shows no paired devices; updating to 0.8.0 again brings them back unless you paired or erased under 0.7.1.

## [0.7.1] - 2026-12-03

### Changed

- Ask Key for iPhone is on the App Store. `https://askkey.sudohg.com/iphone`, where scanning the Mac's QR code without the app leads, opens it there instead of the TestFlight beta.
- The **Erase Local Data** explanation in Settings says that it also deletes this Mac's device identity, so paired iPhones must pair again.

### Fixed

- When Ask Key starts at login or through `askkey open` with only its menu bar icon, and Agent access could not start, is paused until you confirm its settings, or Ask Key found conflicting keychain items, it posts one notification. Clicking it opens Ask Key, which shows the problem.
- After **Erase Local Data** or **Reset Device Identity…**, the running Ask Key unregisters from push notifications. The next pairing registers again.
- A device refresh that arrived just as the previous one finished, for example after a push, no longer waits for the next poll.

### Upgrade notes

- Ask Key 0.6.0 and later update to 0.7.1 with **Check for Updates…** or the daily check. There is no library migration; credentials, permissions, settings and paired devices are kept.
- Downgrading to 0.7.0 keeps the library, settings and paired devices.

## [0.7.0] - 2026-12-01

### Added

- Settings has a **Backup** section. **Export Backup…** writes every credential, including Hidden and recycled ones, with usage instructions, private notes, groups and expiry dates, to one encrypted `.askkeybackup` file after system authentication. Ask Key shows a newly generated recovery key once, asks for its last group to confirm it was saved, and never stores it. **Import Backup…** opens a backup with its recovery key, previews what it adds, renames and skips, and adds the credentials after system authentication.
- The first-run and empty-library screen offers **Restore from Backup…**, so a new Mac restores a whole library without creating a credential first.
- Settings → **Devices** pairs the Mac with Ask Key for iPhone; both must use iCloud with the same Apple Account. **Pair a Device…** shows a QR code to scan with the iPhone Camera, which leads to installing the app when it is missing. You then type the code the iPhone shows on the Mac and confirm with system authentication on the Mac and Face ID or Touch ID on the iPhone. Pairing makes the iPhone an approver; both devices say so before you confirm. The list holds up to 8 devices, each with **Rename**, **Test Delivery** and **Remove**.
- A read request that waits for a decision also goes to paired iPhones: at once while the Mac is locked or its lock state is unknown, otherwise after 20 seconds on the unlocked Mac or when it locks. The first decision, on the Mac or the iPhone, counts. Allow on the iPhone needs Face ID or Touch ID; Deny does not. With **End Timed Allow on Lock** off, the iPhone can also grant a timed allowance, even while the Mac is locked; with it on, the iPhone never offers one. Writes, group changes and group allowances stay on the Mac. If the first upload loses its connection, the Mac sends it again at once.
- The Mac's approval card counts down to the send ("This request will be sent to iPhone in 18 s"), lists in Details when the request was sent to and delivered to the iPhone, and shows "Approved on “iPhone”" or "Denied on “iPhone”" when the iPhone decides. Pending requests marks requests sent to the iPhone, and access records name the iPhone that allowed or denied a read, including reads under a timed allowance it granted.
- Ask Key for iPhone shows the requests it can decide, keeps 30 days of history and lists its paired Macs. Removing the Mac there stops the iPhone approving and tells the Mac.

### Changed

- The approval card's footer reads "This request expires in 4:59" and no longer shows "Esc to decide later". Esc still decides later, and VoiceOver offers **Decide Later** on the footer.

### Fixed

- With **Launch at Login** on, Ask Key starts at login with only its menu bar icon instead of opening the management window. `askkey open` starts it the same way.
- Ask Key can replace and delete keychain items that a copy of the app under another name, such as `Ask Key 2.app`, wrote. Before, saving Agent access settings failed once such a copy had saved them.

### Security

- Update checks stay Ask Key's only outbound network requests until someone chooses **Pair a Device…**. From then on, until **Erase Local Data**, Ask Key also uses the iCloud account's private CloudKit database and Apple's push service, with messages end-to-end encrypted between the devices; see [ADR 0013](docs/adr/0013-device-identity-and-pairing.md).
- A request sent to the iPhone carries the agent's declared name and purpose, the credential's name, the command line and working directory, the program's name and the names the credential is delivered as. It never carries a credential's value, file contents, the rest of the environment, a write's content, the vault key, anything about Hidden credentials or the Mac's name. The iPhone's notification shows the request only after the app has verified it, and never a value, arguments, the folder or variable names. Decide on the card in the app: anyone who can write to your iCloud can show a notification with any text under Ask Key's name.
- A remote Allow needs a fresh Face ID or Touch ID signature and counts as authenticated; a remote Deny can only deny. Each decision is bound to one request and applies only while that request is still waiting. Removing the iPhone on the Mac ends its approval at once. Agents cannot see devices or choose where a request is decided. See [ADR 0014](docs/adr/0014-remote-approval.md).
- A backup file is sealed with AES-256-GCM under a key derived from its recovery key, and its name and unencrypted bytes reveal no credential names. Anyone with both the file and its recovery key can read every credential in it; without the key nobody can open it, Ask Key included. See [ADR 0012](docs/adr/0012-encrypted-backup-export-and-import.md).
- An import never deletes or overwrites a credential: one with the same name and contents is skipped, and one whose name is taken by different contents arrives as "*name* (from backup)". Credentials that were Allow arrive as Ask every time, and Hidden ones stay Hidden. The import is written in one transaction or not at all, and a library change after the preview shows a new preview instead of importing. Agents cannot export, inspect or import backups.

### Upgrade notes

- Ask Key 0.6.0 updates to 0.7.0 with **Check for Updates…** or its daily check. There is no library migration; credentials, permissions and settings are kept without a Resume step.
- The device keychain items and `device-inbox.json` in the library folder appear only after you choose **Pair a Device…**.
- Install Ask Key for iPhone from `https://askkey.sudohg.com/iphone`, which opens its public TestFlight beta. Scanning the Mac's QR code without the app leads there too.
- Downgrading to 0.6.0 keeps the library and settings. 0.6.0 ignores the device keychain items, `device-inbox.json` and the iPhone names in access records. A paired iPhone keeps the Mac in its list but gets no requests under 0.6.0, so remove it in Settings → **Devices** first.

## [0.6.0] - 2026-11-07

### Added

- The official Release install at `/Applications/Ask Key.app` can check for updates with Sparkle 2. Settings → General has **Check for Updates Automatically** and **Check for Updates…**, and the menu bar icon's menu and its right-click menu list **Check for Updates…** above **Quit Ask Key**. Sparkle asks on the second launch whether to check automatically, once a day. When a scheduled check finds an update, its window appears without taking focus; if notifications are already allowed, one notification names the version, and clicking it brings the window forward. Development, `Local` and test builds have no updater.
- Each release publishes a signed update feed, `appcast.xml`, as a GitHub Release asset, and `https://askkey.sudohg.com/appcast.xml` redirects to the one on the latest release. The update window shows the release notes in English or Simplified Chinese, following Ask Key's language setting.

### Fixed

- With the management window in front, **About Ask Key** and the update windows opened by **Check for Updates…** now open in front and keep Ask Key in the Dock and the menu bar. Before, the About panel opened behind other apps' windows. Closing them returns to the management window.
- The menu bar, the About panel, standard alerts and panels, and Sparkle's update windows follow Ask Key's language setting instead of the macOS language. They switch the next time Ask Key opens, as a note under **Language** in Settings says; Ask Key's own windows still switch at once.
- After a language switch, the **Default Timed Allow** and **Global Shortcut** pickers in Settings show the new language instead of the previous one.

### Security

- Every update needs the user's confirmation; nothing installs silently. The appcast and the update archive must carry valid EdDSA signatures. The relaunch waits until no approval prompt, unused approval, running request, open upload or authentication prompt remains, and then locks Ask Key and ends timed allowances.
- Update checks are Ask Key's only outbound network requests. They go to `askkey.sudohg.com` through Cloudflare and redirect to GitHub, and downloads come from GitHub; both see the IP address, the app version and preferred languages. No system profile is sent. See [ADR 0011](docs/adr/0011-in-app-updates.md).
- Release notes are embedded in the signed feed, so showing them fetches nothing else. Security fixes are marked as critical updates.

### Upgrade notes

- Upgrading from 0.5.0 does not migrate the library. Credentials, permissions, Agent access settings and **End Timed Allow on Lock** are kept without a Resume step.
- 0.5.0 has no updater, so install 0.6.0 from the DMG by hand. Later releases arrive through the in-app updater.
- Downgrading to 0.5.0 keeps the library and settings; 0.5.0 ignores the updater's preferences and has no updater.

## [0.5.0] - 2026-11-03

### Added

- Read cards for grouped credentials offer one timed allowance for the eligible credentials listed in Details. Later additions to the group are excluded, and an earlier member expiry limits the whole allowance.
- The library lists active timed allowances at the top, with remaining time and revocation actions, even when a search or group filter hides their credentials. A group grant appears once with all covered credentials.
- **End Timed Allow on Lock** in Settings is off by default. Turning it on or off requires system authentication.

### Changed

- Clicking a pending-request reminder while management is locked opens the approval prompt directly, keeping management locked on its remembered page. With no pending requests, the click only brings the window forward. This replaces the 0.4.0 behavior of opening Pending requests after management unlocks.
- A credential covered by a group allowance shows **Revoke Group Allowance**; revoking from any member ends the whole grant.

### Fixed

- Clicking an agent write-failure notification brings Ask Key forward without opening Pending requests.

### Security

- Once this process adopts **End Timed Allow on Lock** as enabled, screen lock, sleep and user switch end single and group timed allowances, cancel unconsumed timed approvals and invalidate prepared timed runtime authorizations. A prepared run containing a timed credential is cancelled as a whole. New timed grants are refused while locked, asleep or switched out, including an unknown screen state. Turning the setting off does not revive revoked authority.
- A remote opt-in not yet adopted is checked at the next ending event through a Keychain policy read, which can fail, or at the next agent request. Allow credentials, once-only approvals, pending requests and management sessions keep their existing behavior, except for prepared runs that also contain a timed credential. Already delivered material cannot be retracted.
- A group allowance covers the approved snapshot of visible, unexpired credentials outside the Recycle Bin, bound by credential ID and component metadata, for the whole local macOS user. Its shared deadline is capped by the configured duration and earliest member expiry. A member's metadata, permission or group change removes that member; explicit revocation, expiry, revoke-all and pause end the whole grant. Writes still need separate approval. See [SECURITY.md](SECURITY.md) for the full boundaries, including sleep and cross-process limitations.

### Upgrade notes

- Upgrading from 0.4.0 does not migrate the library. Credentials, permissions and valid Agent access settings are kept without a Resume step; **End Timed Allow on Lock** starts off.
- Downgrading to 0.4.0 with the setting off changes nothing. With it on, 0.4.0 cannot verify the saved Agent access settings and pauses Agent access. Its authenticated **Resume Agent Access** restores all Agent access settings to defaults. Upgrading again before Resume preserves the saved settings. Turn the setting off before downgrading.

## [0.4.0] - 2026-10-28

### Added

- Read approval Details lists component names and delivery mappings. Write Details distinguishes replaced, unchanged and storage-only items, shows complete before/after instructions with changes marked, and explains group merges and effects on Hidden credentials.
- Clicking an approval reminder opens Pending requests; clicking an expiry reminder opens the matching credential after management unlocks. Notification clicks preserve unsaved edits, confirmations and searches, bringing management forward without navigating away.

### Changed

- MCP `run` now requires an explicit absolute `cwd`, which is shown in approval and used for execution. Callers that omitted it must pass the directory they want the command to run in; missing or relative directories are rejected with a `next_step`. CLI `run` continues to use the terminal's current directory.
- Component names, kinds and delivery mappings are stored as separately encrypted metadata. Catalogs, management lists and unrevealed approvals use this metadata without decrypting stored values; values are opened for explicit authenticated reveal, approved edits or authorized delivery.
- Approval card subtitles state when stored values can't be recovered and how many Hidden credentials a change affects; consecutive identical moves are summarized in one line.
- Approval cards keep their title and action buttons visible on short screens, scroll long Details and warnings, and refit when the display changes. While a file picker is open, requests update the pending count and reminder immediately; the approval prompt waits until the picker closes.
- The Dock icon stays visible during management dialogs, file pickers and alerts. If an approval or write-failure notification cannot be delivered, a Dock reminder remains without taking focus.

### Fixed

- Cancelling Touch ID ends only that request's authentication. Approvals distinguish cancellation from failure, and later requests can authenticate normally; management, settings and setup cancellations close quietly.
- Agent writes using a name already visible in the catalog return `credential_name_conflict` with recovery guidance. Names unavailable to the agent go through approval before any commit failure, without disclosing Hidden names.
- The Agent access sample prompt chooses an active, visible, unexpired credential that can be delivered to a program; when none is available, it offers to create one.
- Claude Code setup detects globally disabled hooks and recognizes only Ask Key's own hook commands. After an MCP configuration write times out, it checks what was saved and requires a fresh connection check instead of retrying an uncertain write.
- Approval text selection, Copy, drag, Services, Share and accessibility preserve the original text, including characters used in names and values, despite display-only wrapping and escaping. Long names and Chinese phrases wrap more clearly.
- Historical credential mappings that block metadata migration can be repaired in the editor, including invisible trailing whitespace. Delivery Options stays open during correction. Oversized approved edits explain the complete credential's 5 MiB limit and keep the previous contents unchanged; capacity errors have separate guidance.

### Security

- The component-metadata completion marker uses HMAC-SHA256 under an HKDF-derived key in a separate authentication domain. Invalid or missing completion state pauses Agent access while keeping management available; this does not detect restoring a whole older library.
- Read approvals and timed allowances are bound to component metadata, which is checked against decrypted components before delivery. Write approvals bind the authenticated stored row before committing the approved edit.

### Upgrade notes

- Before updating, quit Ask Key and back up the library folder at `~/Library/Application Support/AskKey`. Keep the originals of your credentials elsewhere too; Ask Key has no built-in backup or recovery.
- On first launch, the library migrates once, including Hidden and recycled credentials. Credentials and permissions are kept, and valid 0.3.2 Agent access settings are preserved without a Resume step.
- A migrated library cannot be opened by 0.3.2; there is no reverse migration.
- If a credential cannot be migrated, management stays available and names it after unlock. Fix it in the editor or permanently delete it from the Recycle Bin, then reopen Ask Key. Agent access stays off until the migration completes.
- MCP clients must pass an absolute `cwd` to `run`, including when resuming an approval. CLI `run` still uses the terminal's current directory.

## [0.3.2] - 2026-10-21

### Security

- Agent-access settings are stored in the App-only login keychain and authenticated with the App key. Missing, invalid or conflicting policy pauses Agent access until system-authenticated recovery succeeds.
- New vaults generate fresh keys instead of adopting existing pending keys.
- Agent requests, approval decisions and final delivery revalidate agent-access policy and Broker ownership across processes; stricter settings remain in force.

### Changed

- One Ask Key process serves each library. Opening the app again activates the running instance; opening another copy reports that a copy is already running.
- When Agent access is paused, agents are told to ask you to resume it.

### Fixed

- The management window no longer leaves an empty strip along its bottom edge.

### Upgrade notes

- Quit the running app before replacing it with this version.
- On the first launch after updating an existing library, Agent access is paused. Choose **Resume Agent Access** and complete system authentication to continue; credentials and their permissions are kept.
- Resume restores the agent-access defaults: read approvals require authentication, timed allowance is enabled, and its duration is 30 minutes. Review **Settings** afterwards to restore your preferences.
- Keys outside the login keychain or duplicate Keychain items require the [manual repair in the feature guide](docs/features.md#resolving-a-keychain-conflict-after-an-update).

## [0.3.1] - 2026-10-11

### Fixed

- An open approval prompt is brought forward on the current display after time away; new prompts open on the display under the pointer.
- Pressing Esc dismisses the current approval prompt and shows the next pending request.
- Unanswered requests are recorded as expired instead of denied, and expiry is rechecked after wake or unlock.

## [0.3.0] - 2026-10-09

### Added

- Agents can write a credential's usage instructions and group when they create or modify it through `create_credential` and `modify_credential`, including changes to only the instructions or group. A group name that does not exist yet is created when the write is approved. The approval shows the instructions and the group in full.
- `organize_credentials`: agents can move credentials and create, rename or delete groups in one batch of up to 64 steps, approved once with one Touch ID. The batch applies completely or not at all. Renaming or deleting a group also covers credentials that agents cannot see, and the approval says how many there are. Deleting a group only ungroups its credentials.
- `list_credentials` shows each credential's group and lists the groups agents can see.
- Each release also publishes `AskKey.dmg` and `AskKey.dmg.sha256`, so `https://github.com/sudoHG/AskKey/releases/latest/download/AskKey.dmg` always downloads the latest version.

### Changed

- The app is named 请旨 on Chinese systems and Ask Key elsewhere, in Finder, Spotlight, Login Items and system prompts. Finder can show the old name until macOS refreshes its cache.
- Approval cards for writes and group changes use the same layout as the read card: one sentence that names the requester, the action and the credential, and one line with the consequence, such as the new group, "the old value can't be recovered", or the Recycle Bin. Everything else is under Details. Irreversible changes use a destructive button, and cancelling Touch ID no longer changes the default button.
- `list_credentials` returns an object with `credentials` and `groups` instead of a bare list. Scripts that parse its output need updating.

### Known limitations

- No backup or recovery. Keep the originals of your credentials elsewhere.
- The approval prompt does not yet list the environment variable names a credential is delivered as (#137).
- All limitations listed for 0.1.0 still apply.

## [0.2.0] - 2026-10-05

### Added

- Claude Code support: AskKey adds itself through the official `claude mcp` CLI at user scope and installs credential discovery hooks in `~/.claude/settings.json`.
- The approval prompt shows the command that will run and its working directory; caller name and purpose are marked as declared by the agent.
- A first-run path: the welcome page leads from the first saved credential to connecting an agent, with a sample prompt to try.
- Credential templates and an import preview that shows permissions before anything is saved.

### Changed

- Permissions are named **Allow**, **Ask every time** and **Hidden**.
- A new visual design across the app: one neutral palette with an accent and a warning color, grouped lists, and the app icon on the welcome page, approval prompt and pending requests.
- Codex discovery now runs as a command hook, like the other clients, so Orca-managed Codex sessions keep its trust. Reconnect Codex once from **Agent access** after upgrading and trust the new hook.
- Access records keep only the executable name of an approved command, never its arguments or working directory.
- Approval prompts appear without bringing the Ask Key window forward, Touch ID prompts accept a finger without an extra click, and focus returns to where you were afterwards.
- The sample prompt on **Agent access** works in any folder and never prints credential values.

### Fixed

- Replacing a credential on import silently kept its old permission while the screen suggested a new one; the screen now shows that the permission is kept.
- Access records described denied and failed requests as if they had happened.
- A pending approval could be left without a prompt when the one before it expired during Touch ID.
- A rare failure when a client command closed its input before AskKey finished writing to it.

### Known limitations

- No backup or recovery. Keep the originals of your credentials elsewhere.
- The approval prompt does not yet list the environment variable names a credential is delivered as (#137).
- All limitations listed for 0.1.0 still apply.

## [0.1.0] - 2026-10-04

### Added

- Local encrypted storage for text and file credentials, including credentials with multiple components and environment variable mappings.
- Credential-wide **Allow**, **Ask** (default) and **Hidden** agent permissions.
- Approval for one operation or a revocable timed read allowance; agent writes require approval for each operation.
- Runtime delivery to a target process through environment variables or short-lived private files, without returning stored plaintext in AskKey's agent responses.
- MCP and discovery Hook setup for Codex, Cursor and Grok CLI.

### Known limitations

- No backup or recovery. Keep the originals of your credentials elsewhere.
- No automatic updater. Check GitHub Releases for new versions.
- macOS 14 or later only.
- An approved target can print, copy or forward what it receives.
- Caller names and purposes are declared by the agent and are not verified identity.
- Another process running as the same macOS user may be able to read material after approved delivery. Hidden excludes a credential from the agent catalog but does not defend against that.
- A timed allowance covers the credential for the whole local user, not one agent client.
