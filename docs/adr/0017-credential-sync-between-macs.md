# ADR 0017: Credential sync between Macs

## Status

Proposed for stage 5 of the multi-device roadmap in [#269](https://github.com/sudoHG/AskKey/issues/269). Nothing here is implemented. Once accepted, this ADR amends [ADR 0001](0001-domain-storage-and-schema.md) and [ADR 0004](0004-backup-removal-and-future-design.md) as described under [Amendments](#amendments). It builds on the snapshot format of [ADR 0012](0012-encrypted-backup-export-and-import.md) and on the device identities, pairing and CloudKit layout of [ADR 0013](0013-device-identity-and-pairing.md) and [ADR 0015](0015-post-quantum-device-protocol.md). It does not change the approval rules of [ADR 0002](0002-broker-and-approval-protocol.md) and [ADR 0014](0014-remote-approval.md). Its implementation adds two things to ADR 0015: pairing with a Mac as responder, which stage 3 can reuse, and one message kind, the invitation.

[Decisions for the maintainer](#decisions-for-the-maintainer) lists the open choices, each with a recommendation; the Decision sections assume the recommended options. Byte layouts, domain labels and test vectors are fixed in an implementation specification after those decisions, as [#282](https://github.com/sudoHG/AskKey/issues/282) did for ADR 0013.

## Context

The stage 5 line of #269: "ADR amending ADR 0001 and ADR 0004: per-record encrypted sync, vault key wrapped per device, conflicts resolved by the user, device removal rotates the vault key and prompts credential rotation. README and SECURITY.md updated before release." Done-when item 3: "Credentials stay in sync across paired Macs. Removing a device stops it from receiving future changes and rotates the vault key; the docs state that it keeps whatever it already received."

Today every Mac holds an independent library:

- **Storage.** One SQLite database. Each credential row holds its name, values, file bytes, original filename, usage instructions, private notes and group as AES-GCM ciphertext under the 256-bit vault key. An HMAC-SHA256 tag covers the whole row, permission included, under a key derived from the vault key. A keyed index keeps names unique after NFC and case folding. The stored group list has its own derived key (ADR 0001).
- **The vault key** is an item in the login keychain with an App-only access control list. It is not synchronizable, and the helper never loads it. Keys derived from it also authenticate the paired-device list and device key blobs (ADR 0013, ADR 0015), the agent access policy and the local erase journal.
- **Per-credential state.** Permission (Allow, Ask every time, Hidden) is part of the authenticated row. Timed allowances and pending approvals live only in the Broker's memory. Access records are encrypted rows, at most 256, kept 90 days. Deleting sets a credential's deleted time, which moves it to the Recycle Bin; it is purged after 30 days or by Delete Permanently. Agent deletes do the same.
- **Settings.** The agent access policy (pause, read approval authentication, timed allowance settings, End Timed Allow on Lock) is a separate keychain item.
- **Earlier stages.** ADR 0012 moves a whole library with an encrypted file and a merge import that only adds. ADR 0013 and ADR 0015 give each device, on macOS 26 and iOS 26, Secure Enclave keys: ECDSA P-256 and ML-DSA-65 signing keys, and P-256 and ML-KEM-768 recipient keys. Devices pair by QR code plus a code typed on the Mac, and exchange sealed messages through per-device inbox zones in the private database of `iCloud.com.sudohg.askkey`.

What CloudKit did on the maintainer's devices ([#281 results](https://github.com/sudoHG/AskKey/issues/281#issuecomment-6744230914), [#290 results](https://github.com/sudoHG/AskKey/issues/290#issuecomment-6869315778), ADR 0015):

- Pushes to a Mac app idling in the background were lost or late: 1 of 5 alert pushes arrived, and 0 of 5 silent ones. The app's CloudKit topic is non-waking. Fetching a known record took about 0.23 s.
- Re-saving a subscription lost about a minute of pushes. Production accepts a subscription only once it exists in Development.
- At CloudKit's default quality of service an operation is discretionary. In one test that held the Mac's device traffic for 20 minutes, so device traffic now runs at user-initiated quality of service with bounded timeouts.

ADR 0004 constrains any upload or sync. ADR 0012 retired its restore-by-replacement requirements and left the rest binding on later stages.

## Decision

### Overview

The person enrolls Macs in one **synced library**. A random 256-bit **library key** encrypts each credential as its own CloudKit record; no Mac's vault key is used. Each member Mac holds the library key, sealed to it under its ADR 0015 recipient keys. Each Mac keeps its own local library under its own vault key: an arriving record is decrypted, validated and stored like a local change. The Mac that wrote a record version signs it.

The Hidden flag syncs. Allow, approvals, allowances, settings and access records stay on each Mac. Removing a Mac rotates the library key; the removed Mac keeps whatever it already received. The iPhone is never a member.

Every member needs macOS 26, a Secure Enclave and the same Apple Account, as device features already do (ADR 0015). Nothing leaves a Mac for sync until a second Mac has joined.

### What syncs and what stays on each Mac

| Data | Syncs | Reason |
|---|---|---|
| Credential values: text, file bytes and original filenames, components and delivery mappings | Yes | This is what sync is for. A Mac without a value cannot deliver it. |
| Name, usage instructions, private notes, group, expiry | Yes | They are part of the credential. Agents choose credentials by name, so names stay unique across the library. |
| The group list, including empty groups | Yes | Groups confer no authority (ADR 0001), so this list merges automatically (see Conflicts). |
| Hidden | Yes (decision 2) | Hidden means agents must not see the credential. Hiding only narrows access, so it applies on every Mac. |
| Allow or Ask every time | No | An Allow on one Mac must not widen access on another, where other agents run. A credential that arrives from another Mac is Ask every time, or Hidden. Switching between Allow and Ask uploads nothing. |
| Recycling, restoring and permanent deletion | Yes | A credential deleted on one Mac must leave every agent catalog. See Tombstones. |
| Timed allowances, pending approvals, prepared runs, agent write receipts | No | They are Broker state, bound to this Mac's process, lock state and clock (ADR 0002). |
| Access records | No | They record what this Mac's Broker did. Syncing them would upload a timeline of agent activity and let one Mac write another Mac's history. |
| Agent access policy | No | It bounds what this Mac's Broker may do. A relaxed setting would widen access on another Mac. |
| App preferences, client configurations, expiry reminders | No | They belong to one machine. |
| Device identity, paired iPhones and approvers | No | Each Mac pairs its own approvers. An iPhone approves only for the Macs it paired with (ADR 0014). |

On each Mac the effective permission is:

- Hidden when the synced flag says Hidden;
- otherwise Allow when this Mac set Allow;
- otherwise Ask every time.

Hiding on any Mac clears every Mac's Allow. Unhiding makes the credential Ask every time on every Mac: it then shows in their catalogs, but reading it still needs an approval on that Mac.

### Library key and membership

- **Library key.** 256 random bits for each **key epoch**, numbered from 1. Content keys are derived from it with HKDF-SHA256 and domain labels.
  - Each member keeps the current epoch's key in a new App-only login keychain item beside the vault key. It also keeps the previous epoch's key until re-encryption finishes (see Removal).
  - Like the device key blobs (ADR 0013), the item carries a tag under a key derived from the vault key, so a planted item is refused. The Broker and helper never load it.
  - The key works only together with this Mac's device identity, which must match a member card. A copy moved to another Mac by Migration Assistant or restored there from Time Machine finds no working Secure Enclave keys (ADR 0013). It therefore does not sync, and the App asks the person to join again.
  - No Mac's vault key ever leaves that Mac (decision 1).
- **Members.** A library has a random 16-byte ID and at most 8 member Macs, and a Mac belongs to at most one library. Each member keeps its own authenticated **member set**: the member cards, who added each member and when, and removals with their cutoffs. That set is the member's source of trust, as the paired-device list is for pairing (ADR 0013). Statements in CloudKit only propagate changes to it.
- **Membership statements** stay in the library zone and are never deleted.
  - *Add* carries the new member's v2 card. The adding member signs it with both of its approval keys (ECDSA P-256 and ML-DSA-65), because an Add hands over the library. This follows ADR 0013's invariant that whatever creates or widens trust needs an approval-key signature.
  - A Mac's approval keys need no per-use authentication. The App therefore signs an Add only in the management session, after fresh system authentication.
  - *Remove* names a member and its cutoff. The remover signs it with its message keys alone, because a removal only reduces trust.
  - The set only grows by Adds and shrinks by Removes, and a removal is final: the same Mac comes back only by pairing again, as a new member. Additions and removals therefore commute, and concurrent statements need no ordering.
- **Enrollment.** Any member can enroll a Mac (decision 4). Every other member then shows which Mac joined, when and through which member, with **Remove**, until the person dismisses the notice.
  1. On the member, in the management session: Settings → Devices → **Add a Mac to Sync…**. This starts ADR 0015's pairing with the member as initiator and shows the QR code with **Copy Link**.
  2. On the joining Mac: Settings → Devices → **Join a Synced Library…**. The person pastes the link, moved by Universal Clipboard, AirDrop or any other way, or scans the QR code with the Mac's camera if it has one. No camera is needed (decision 5). Exposing the link this way is what ADR 0013 already accepts: whoever reads it can only start or end a session, and the code decides.
  3. The pairing exchange runs unchanged, with a Mac as responder. The joining Mac shows the six-digit code and the person types it on the member. Both Macs require system authentication before they sign their confirmations. The member accepts only a card that declares macOS, in a session started for sync; the joining Mac accepts only an initiator whose card declares macOS.
  4. Still in that authenticated session, the member signs and publishes the Add. It then sends the joining Mac an **invitation**: a new ADR 0015 message kind, sealed to the joining Mac and signed with the member's approval keys. The invitation holds the library ID, the current epoch and its key, and digests of the member set and of the member's latest head (see Heads). The first enrollment creates the library: the zone, epoch 1, the founder's own Add and its records.
  5. The joining Mac fetches the library. It checks the member set, and every version that the head lists, against the digests in the invitation. Only then does it plan the merge of its own credentials, by ADR 0012's rules:
     - an identical credential is linked to the existing record;
     - a different credential under a name that is taken gets a suffix with the joining Mac's name;
     - nothing is overwritten.

     The person reviews the plan and confirms with system authentication. One local transaction applies the plan, and the joining Mac then uploads its additions. Cancelling the plan leaves the library (see Removal).
  6. A Mac therefore needs to join: macOS 26, a Secure Enclave, the same Apple Account, an existing member at hand, and the person's system authentication on both Macs. No Mac is enrolled unless the person types the code on a member.
- **The iPhone stays out.** It never receives the library key, an invitation or a record, and the iPhone app has no way to join. Its approver role stays per Mac (ADR 0014). The member set accepts only macOS cards enrolled through a sync pairing between two Macs. The platform byte is self-declared (ADR 0013), so this rule is only a filter; what keeps an impostor out is the code typed on the member.

### Records and transport

- **Layout.** One custom zone per library, `library_<library ID>`, in the private database of the existing container. There are three record types:
  - `SyncItem`: one per credential, plus one for the group list;
  - `SyncMember`: the membership statements, and one key envelope for each member and epoch;
  - `SyncHead`: one per member.

  Record names are random 16-byte IDs in ADR 0013's Base32 form, never derived from a credential's name or ID. Each Mac maps record names to its own credential IDs, which do not sync. The record types go into `CloudKit/schema.ckdb`, and into Development before Production (#290).
- **Plaintext fields** are only a format version and the key epoch. Everything else is in `body`: an **inner** structure sealed with AES-256-GCM under the epoch's content key, with a random nonce. The additional data binds the library ID, record type, record name and epoch.
  - A credential can hold 5 MiB, but CloudKit allows 1 MB per record outside assets ([limits](https://developer.apple.com/library/archive/documentation/DataManagement/Conceptual/CloudKitWebServicesReference/PropertyMetrics.html)).
  - Above 900 KB the ciphertext therefore goes into a `CKAsset`. The asset file holds only ciphertext and is deleted after the save.
- **The inner structure** has:
  - a header: library ID, record name, item kind, version counter, parent digest, writer ID, writer sequence, batch ID and count, and the time written;
  - the content;
  - the writer's two message signatures (ECDSA P-256 and ML-DSA-65) over the header and content.

  Because the signatures are inside the encryption, CloudKit cannot see who wrote what. Because every version is signed, it is attributable, and members can refuse a writer that was removed. The time written is only displayed; no rule depends on another Mac's clock.
- **Content** reuses ADR 0012's snapshot objects. A credential is the snapshot's credential object with `permission` replaced by a `hidden` flag, and is validated with the same validators as creation. The group list is the snapshot's group list. Format changes follow ADR 0012's version policy: a Mac refuses a newer format, keeps the version it has and asks for an update.
- **Padding.** The inner structure is padded to the next power of two, at least 4 KiB, so a size reveals only a range.
- **Versions.** Each version names its parent by the SHA-256 of the parent's inner bytes, and increments the record's counter.
  - A Mac keeps, for each record, the digest of the version it applied, and applies only a version whose parent is that one.
  - An older or already applied version is ignored. A version with another parent is a conflict (see Conflicts).
  - Saves use CloudKit's record change tag, so concurrent writers normally get `serverRecordChanged`. Correctness rests on the signed parents, not on the server.
- **Tombstones.** Permanent deletion saves a final version with no content under the same record name; nothing later applies to that record.
  - Members never delete the library's CloudKit records. A deletion that CloudKit reports without a tombstone is therefore tampering or loss: the Mac keeps its copy and saves its version again.
  - The automatic purge 30 days after recycling also writes a tombstone. A receiver holds that tombstone until the credential has spent 30 days in its own Recycle Bin, so a Mac whose clock runs fast cannot shorten another Mac's retention.
  - A tombstone from Delete Permanently, an authenticated action, applies at once.
- **Batches.** Changes from one local transaction carry one batch ID and their count: a group rename, an organize request, the merge at enrollment. A receiver applies a batch in one local transaction once every version in it has arrived and verified, so it never shows half a group rename.
- **Heads.** Each member keeps one `SyncHead`, signed and sealed like an item. It holds:
  - the member's head counter and writer sequence;
  - its key epoch and the digest of its member set;
  - the record name and version digest of every version it has applied, and its open conflict branches.

  The member rewrites its head after each batch it sends or applies, at most once a minute. A head whose counter is not above the last one seen from that member is ignored. If another member's head lists a version that this Mac still lacks 10 minutes after a fetch, the Mac says that changes from that Mac have not arrived, and treats nothing as deleted. A Mac continues its counters from its own head in the zone, so a Time Machine restore does not reuse them.
- **Delivery.** Sync is not latency-critical, and push is only a hint (#281).
  - Each member fetches the library zone's changes with a zone change token: at launch, wake and screen unlock, when the management window opens, on any push, after it sends, and every 5 minutes while it runs.
  - It sends local changes at once and retries them, honoring CloudKit's retry-after.
  - The engine is CKSyncEngine (decision 8). Its `fetchChanges` and `sendChanges` run the explicit triggers. Its delegate's `nextFetchChangesOptions` limits fetches to the library zone, so the device inboxes keep their own transport. Its state serialization is stored with the App's local state. When ADR 0015's device-state gate closes, the App cancels the engine's operations and applies nothing it fetched.
  - A change normally reaches another running Mac within minutes. The Devices section shows the last successful sync and how many changes are waiting to be sent.
- **Account and storage.**
  - A Mac binds the library to the iCloud user record it joined with. Signing out or switching accounts stops sync and keeps the local library, as for device services (ADR 0014).
  - Sync data counts against the person's iCloud storage. A quota error stops uploads and is shown; the local library is unaffected.
  - If the library zone disappears, members stop and ask whether to publish their copy again or stop syncing. They never recreate the zone on their own, because the person may have deleted it.

### Receiving a version

1. Check the zone, record type, plaintext format and epoch, and open the body with that epoch's content key. On any failure, delete nothing and log without content.
2. Check the inner header against the record name and library ID. The writer must be a current member, or a removed member whose writer sequence is at or below its cutoff. Verify both signatures with the writer's card. Refuse a writer sequence that the writer already used for another version.
3. Validate the content as creation does (ADR 0012), and wait for the rest of its batch.
4. Apply it through the Vault's management change path under the exclusive-change gate, in one transaction, sealed under the local vault key. The plaintext exists only in memory.
5. Revalidate as a local management change does (ADR 0002). Pending approvals and agent writes whose frozen state changed fail when they commit. A change to a credential's values, metadata, group or Hidden flag:
   - cancels its pending requests;
   - removes it from timed allowances, so a group allowance loses that member;
   - stops prepared runs that have not passed the final launch check.

   The catalog-change notification then fires.

### Conflicts

Nothing applies automatically when two versions diverge, except where this section says so. Until the person decides, each Mac keeps its own version in effect, so a conflict never changes a credential under the agents on a Mac.

- **Concurrent edits.** When two Macs change the same credential from the same parent, the second save fails, or the second Mac sees a version whose parent it never applied.
  - The Mac that holds both saves its own as a **branch**: a new `SyncItem` marked as a branch of the original record. Every member then shows the same conflict.
  - The Devices section and the credential's detail list it, with both versions side by side and values masked. Revealing a value needs system authentication, as it does today.
  - The choices are **Keep This Mac's**, **Keep the Other's** and **Keep Both**; with Keep Both the other version becomes `<name> (from <Mac>)`.
  - Resolving needs the management session and system authentication. It writes the chosen content as the next version of the original and a tombstone on the branch.
  - Versions with identical content are not a conflict: the one with the lower digest wins on every Mac. Fields are never merged automatically (decision 3).
- **Delete versus edit.** Recycling and restoring are versions, so they conflict like edits, and the person keeps either the deletion or the edit. Against a tombstone, the person can keep the edit, which re-creates it as a new record, or accept the deletion.
- **Name collisions.** Names stay unique on every Mac. When an arriving credential has the name of a different credential, the Mac keeps its own. It holds the arrival out of its library and out of the agent catalog, and lists the collision. A Mac that has neither credential takes the one with the lower record name. The person renames one, keeps both under different names, or keeps one. Identical content collapses as above.
- **Group list.** Divergent versions merge automatically against their common parent. A name added on either side is added; a name removed on either side is removed; an addition wins over a concurrent removal of the same name. A credential's group is part of that credential and follows the rules above.
- **Membership** never conflicts (see Library key and membership). If two Macs rotate at once, both create a key for the same epoch number. Members keep the rotation whose set of envelopes has the lower digest; if that rotation still includes a removed member, any member rotates again.

### Removing a Mac, loss and rotation

- **Removal.** On any member, in the management session and with system authentication, the person chooses **Remove** in a member's row. That member:
  1. writes a Remove with the cutoff: the highest writer sequence it has applied from the removed Mac;
  2. creates a new epoch key;
  3. publishes an envelope for each remaining member, sealed to that member's ADR 0015 recipient keys and signed with the rotating Mac's message keys (giving existing members a new key widens nothing);
  4. re-encrypts every `SyncItem` under the new epoch.

  Re-encryption keeps the inner bytes, so the original writers' signatures stay valid and no version changes. The other members switch epochs as soon as they see their envelope. A current member may still write under the old epoch before it learns of the rotation. Such a version is accepted and re-encrypted, but it is listed under Credentials to Change, because the removed Mac could read it. After re-encryption, each member deletes the old epoch key.
- **What the removed Mac keeps:** every value, name, note, instruction and group it received up to its last sync; its own local library and vault key; and the library keys of every epoch up to the removal. It can still read the account's CloudKit data, but after rotation that holds nothing it can open beyond what it already had and the race window above. Removal retracts and erases nothing, and the docs say so.
- **Prompting credential rotation.** After a removal, every member shows **Credentials to Change**: every credential the removed Mac could have read, Hidden and recycled ones included. A credential stays on the list until a later version changes its values. The list suggests changing each credential at its service and then in Ask Key; it forces nothing.
- **The removed Mac,** once it learns of its removal, stops syncing, keeps its library and shows which Mac removed it, with **Erase Local Data** (decision 7). A Mac can also **Leave Sync**: it publishes its own Remove, and the other members rotate. Local erase publishes Leave Sync on a best-effort basis when CloudKit is reachable; otherwise the person removes that Mac from another member.
- **A stolen or lost Mac** is removed from any other member, which ends its future changes as soon as the rotation is saved. Until then, a lost Mac that is running and online keeps receiving changes, even with its screen locked.
- **When the only other Mac is lost,** the remaining Mac removes it and rotates to a library with one member. It keeps the whole library locally.
- **When no member remains,** nobody can open the CloudKit data, because the library key exists only sealed to members' Secure Enclave keys. There is no recovery from iCloud (decision 6). The ADR 0012 backup file is the recovery path; the App says so during setup and when a Mac is about to become the last member. A new Mac can start a new library, which deletes the old zone after a separate confirmation with system authentication.
- **Stopping sync for everyone:** **Delete Synced Library from iCloud** needs a separate confirmation and system authentication. It deletes the zone and leaves every member's local library in place.

### Threat model

| Who | Can | Cannot |
|---|---|---|
| Apple, or anyone with the person's Apple Account, including by signing in on their own Mac and running Ask Key there | See what is listed under What CloudKit sees. Delete, withhold, delay, reorder or replay records and pushes, and so stop sync. | Read or forge any item, envelope, statement or head without a member's keys. Enroll a device without the code typed on a member and system authentication there. Make a member re-add a removed Mac. Roll a member back past a version it applied. |
| A thief with an unlocked, logged-in Mac | What they can do on that Mac today: use Allow credentials through agents, and decide prompts they can get past | Reveal values, change permissions, enroll a Mac or resolve conflicts without the owner's system authentication |
| A thief with a locked or powered-off Mac | Nothing at rest, under FileVault and an unknown password. A running Mac with a locked screen keeps syncing until it is removed. | Read the library without the login password |
| A malicious member: a compromised Mac, or one enrolled by mistake | Read the whole library. Change, hide, unhide, delete or corrupt any credential under its own identity. Plant usage instructions that agents on other Macs read as user data. Enroll more Macs, which the other members show, or remove members. | Set Allow, approve requests, grant timed allowances, resume paused access or read access records on another Mac. Make another Mac deliver a value except to a target approved there. |
| An agent on one Mac | Exactly what that Mac's Broker allows. An agent write approved there syncs like a change the person made there. | Reach sync at all: no Broker operation lists, triggers, joins, removes or resolves anything. Widen access on another Mac. |

- **Apple and the account.** ADR 0013's statement stands: anyone who can write to the private database can delete records and zones. Taking away a removed Mac's access to the account is impossible, so nothing depends on it; every record authenticates itself. A malicious OS or a compromised signing key is out of scope, as before.
- **Rollback and replay.**
  - Every Mac that applied a newer version refuses a replayed older one.
  - A new member takes its baseline from the enroller's head, through the invitation.
  - Heads show when versions are withheld.
  - The key epoch only moves forward, and a removal is final.

  The limits:
  - a Mac that was offline while a version was written, and sees no other member's head, can be held at the older version;
  - a fork shown consistently to one Mac is noticed only when that Mac sees another member's head;
  - rolling back a whole Mac, its library database and login keychain together (for example from Time Machine), is not detected, as for ADR 0001 and ADR 0013.
- **Enrollment** rests, as pairing does, on the person typing only the code that Ask Key shows on the joining Mac, now with the whole library at stake. The notice on every member is the tripwire for a Mac enrolled by mistake.
- **Post-quantum.** Envelopes and invitations use ADR 0015's hybrid sealing. Statements, items and heads carry its hybrid signatures. Content is AES-256-GCM under a 256-bit key. ADR 0015's limits carry over: for example, someone who later holds a member's long-lived recipient keys can open every envelope that was sealed to that member.

### What CloudKit sees

CloudKit sees the zone name with its random library ID, record types, random record names, creation and modification times, the plaintext format version and key epoch, and padded sizes. From these, Apple can learn:

- that a synced library exists, and when it was created;
- roughly how many credentials, recycled credentials, tombstones and members it has, and how many removals happened (the epoch count);
- when records change, and which change together;
- size ranges, including those of large file credentials.

Apple can probably also tell from the connection which device uploaded a record (unverified). It cannot see names, values, groups, instructions, notes, permissions, the Hidden flag, filenames, or which Mac wrote a version. Switching between Allow and Ask, approvals, allowances and agent reads upload nothing.

Under Standard Data Protection, Apple holds the keys for CloudKit fields. Even with Advanced Data Protection, some metadata, such as modification times, stays under Apple's keys ([iCloud data security overview](https://support.apple.com/en-us/102651)). This design assumes Apple can read every plaintext field and every ciphertext.

### Approvals and the Broker

- Sync adds no Broker operation. The Broker protocol and its version, the approval rules and timed allowances are unchanged, so ADR 0002 is not amended. The Broker and helper never see a record, the library key or the member set.
- A credential's values leave the vault only inside a sealed `SyncItem` addressed to members. The App never writes a decrypted record to disk, and never puts a value in a log, a notification or a push.
- A synced change applies on a Mac without local authentication, because the person authenticated it on the Mac where it was made, or approved the agent write there. It goes through the same Vault path as a local management change and is revalidated the same way (Receiving a version, step 5). It never creates an Allow, an approval or a timed allowance, never lifts a pause, and never changes the agent access policy.
- An arriving credential enters the catalog at once as Ask every time, unless it is Hidden, as with an ADR 0012 import. While agent access is paused on a Mac, it stays paused as sync applies changes.
- A narrowing made on another Mac (Hidden, a deletion, an expiry) takes effect at the next fetch. To stop access at once, the person makes the change on the Mac where the agents run, or pauses agent access there.
- Remote approval is unchanged: each Mac sends its own read requests to its own approvers.

### Amendments

#### ADR 0001

- A new migration, `askkey-0004-sync`, adds the sync tables: the record-name mapping, the applied version digest and counter for each credential, the outbound queue, held arrivals and branches, applied tombstones, the member set, epoch numbers (never keys), the last head counters, and batch staging. Every row is sealed or authenticated under the local vault key, as credential rows are; held arrivals and branches are stored as ciphertext. Credential rows, their authentication and the name index are unchanged. A build without this migration refuses the library with ADR 0001's unsupported-history message; there is no downgrade.
- "The App owns the vault key" gains: the App also owns the library key, stored beside it under the same access control and never loaded by the Broker or the helper.
- The permission in a row is this Mac's effective permission. Hidden mirrors the synced flag; Allow and Ask every time are local.
- Unique names become library-wide through the collision rule under Conflicts, and each Mac's index still enforces them locally.
- A library can now change without the person at that Mac: synced changes apply in the background through the exclusive-change gate.

#### ADR 0004

ADR 0012 left these requirements binding on later stages. This ADR meets them as follows.

- **Authenticated encryption before upload:** every item, statement, envelope and head is sealed before it leaves the Mac.
- **Independent high-entropy recovery material:** the library key is random and independent of every vault key. There is no password and no recovery key, so there is no recovery from iCloud.
- **No credential names in public metadata:** zone and record names are random, and names exist only inside ciphertext.
- **Verifying a complete snapshot before replacement:** nothing is replaced. Each version is verified before it applies, a batch applies whole, and a joining Mac verifies the whole library against the enroller's head before it writes anything.
- **Partial publication and propagation order:** batches and heads.
- **Authenticated immutable generations and commit manifests, "or an equally justified design":** signed versions chained by parent digests take the place of generations, and each member's signed head with its monotonic counter takes the place of a single commit manifest. Records are per credential, so no change rewrites the library, and writers do not contend for one manifest.
- **Explicit human resolution of conflicting writers and forks:** met for credentials. The group list merges automatically because groups confer no authority, and identical content collapses.
- **Key rotation and retained historical material:** the remover rotates the key, and old epoch keys are deleted after re-encryption. A removed Mac keeps what it had, and the docs say so. Deleting the synced library from iCloud needs a separate confirmation.
- **Restore, as ADR 0012 amended it:** joining adds and never replaces, nothing that arrives widens a permission (Allow never syncs), and the read approval authentication setting is left alone.
- ADR 0004's "No claim of multi-device sync … follows from backup" stays, and the converse is added: sync is not backup.

### Documentation before release

README and its translation:

- what sync does, and that every Mac needs macOS 26 and the same Apple Account;
- how to add a Mac: both Macs at hand, the code typed on the Mac that already syncs, no camera needed;
- what syncs and what stays on each Mac, and in particular that Allow is set on each Mac;
- that removing a Mac stops future changes and rotates the key, but the Mac keeps everything it already received, so those credentials should be changed;
- that sync is not backup: losing every Mac loses the synced copy, so keep a backup file;
- that sync uses iCloud storage, and that the iPhone never stores credentials.

SECURITY.md:

- the outbound network statement: the App uses the private CloudKit database for sync only after the person sets sync up;
- what CloudKit sees and never sees (the section above);
- the keys: the library key, AES-256-GCM per record, hybrid sealing to each Mac, hybrid signatures on every version, and the approval-key signature for enrollment;
- enrollment: the code typed on a member, system authentication on both Macs, any member can enroll, and the notice on every member;
- removal and loss: what a removed or stolen Mac keeps, rotation, the race window, and Credentials to Change;
- the limits on detecting rollback, withholding and forks, and what a malicious member can and cannot do;
- that sync never widens agent access, Allow and timed allowances stay on each Mac, and the Broker is unchanged;
- that there is no recovery from iCloud once no member remains.

The glossary (synced library, member, library key), the feature inventory and the architecture guide change in the same release.

### Decisions for the maintainer

1. **Library key or vault key.** (a) A new random library key for each synced library, sealed to each Mac and rotated on removal; each Mac's vault key stays local. (b) Share and rotate the vault key itself, as #269's wording reads. *Recommend (a).* Rotation then touches only CloudKit records and one keychain item, and local storage keeps its format. Under (b), every rotation rewrites each Mac's whole database, and any member could forge another Mac's paired-device list, device key blob tags, policy and erase journal.
2. **Permissions.** (a) All three permissions stay on each Mac. (b) Hidden syncs; Allow and Ask every time stay on each Mac. (c) All three sync. *Recommend (b).* Hiding keeps meaning "agents never see this" on every Mac, and Allow can never spread. Under (a), the person must hide a credential on every Mac. (c) breaks the rule that an Allow on one Mac must not widen access on another.
3. **Concurrent edits.** (a) Ask the person about every pair of divergent versions, unless their content is identical. (b) Merge changes to different fields automatically. *Recommend (a).* Concurrent edits are rare for one person, and values, components and delivery mappings depend on each other.
4. **Who can enroll a Mac.** (a) Any member, with a notice on every other member. (b) Every current member must confirm. *Recommend (a).* A member already holds the whole library, so letting it enroll adds no power; (b) would stall whenever a member is asleep or away.
5. **Pairing Macs without a camera.** (a) The member shows the QR code and **Copy Link**; the joining Mac scans the code or pastes the link, shows the six-digit code, and the person types it on the member. (b) Design a new protocol around a short typed code. *Recommend (a).* It reuses ADR 0015's pairing unchanged, and ADR 0013 already accepts that the link may be exposed.
6. **No member left.** (a) No recovery from iCloud; ADR 0012 backup files are the recovery path. (b) An optional envelope in CloudKit sealed under a recovery key. *Recommend (a).* Under (b), CloudKit plus one string would open the whole library, without any device.
7. **A Mac that learns it was removed.** (a) It keeps its library and offers **Erase Local Data**. (b) It erases synced credentials on its own. *Recommend (a).* A thief can keep a stolen Mac offline, so (b) protects nothing reliably and would suggest that removal deletes data.
8. **CKSyncEngine or a hand-rolled layer.** *Recommend CKSyncEngine,* with the explicit triggers above, its fetches limited to the library zone, and a real-device check before release. Fall back to a hand-rolled layer on the existing inbox transport if that check shows stalls like ADR 0015's discretionary operations. The reasons are under Rejected alternatives.

### Rejected alternatives

- **iCloud Keychain sync of the library key.** #269 already excludes it, and Apple's documentation adds reasons ([`kSecAttrSynchronizable`](https://developer.apple.com/documentation/security/ksecattrsynchronizable)): a synchronizable item cannot carry a `SecAccess` access control list or a `ThisDeviceOnly` accessibility, and updating or deleting it changes every copy. Every device of the account whose apps share the access group would get the key, and no single Mac can be removed or rekeyed. The key would also depend on iCloud Keychain's account recovery rather than on Ask Key's member set.
- **iCloud Drive files.** This is the removed v0.1 path (ADR 0004). It offers whole-file conflict copies instead of per-record compare-and-swap, and file names, sizes and modification times are visible.
- **CloudKit encrypted fields as the protection.** [`encryptedValues`](https://developer.apple.com/documentation/cloudkit/ckrecord/encryptedvalues) keeps its keys from Apple only "when you enable Advanced Data Protection", and those keys belong to the account, not to Ask Key's devices. They add nothing under Ask Key's own encryption.
- **A hand-rolled CloudKit layer as the default.** [CKSyncEngine](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5) is available from macOS 14.0. According to Apple's documentation it:
  - batches sends within the server's limit of 250 records per request;
  - retries `networkFailure`, `requestRateLimited` (after its retry-after), `serviceUnavailable`, `zoneBusy` and account errors;
  - watches account changes;
  - leaves `serverRecordChanged` to the app, which the conflict rules need;
  - offers `fetchChanges` and `sendChanges` for immediate syncs, because its own "sync schedule is indeterminate";
  - lets the delegate scope each fetch with [`nextFetchChangesOptions`](https://developer.apple.com/documentation/cloudkit/cksyncenginedelegate-1q7g8/nextfetchchangesoptions(_:syncengine:)).

  The cost: it discovers or creates a `CKDatabaseSubscription` ([`subscriptionID`](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5/configuration/subscriptionid)). That subscription is new for this container, also fires for inbox zones, and has to exist in Development first (#290). A hand-rolled layer would reimplement batching, assets and retry, which the inbox transport does only for small messages.
- **A self-hosted server.** That is stage 6. Records authenticate themselves, so a relay can carry the same records later.
- **Sealing each record to every member** instead of using a library key. Every record would grow by about 1.2 KB per member, and every enrollment would re-encrypt the library.
- **Syncing the database file.** It ties sync to the SQLite schema, and conflicts would be whole-file.

### Not verified

- Whether Production accepts CKSyncEngine's database subscription without a Development step, whether it ever saves that subscription again, and whether its pushes also wake the iPhone app.
- Whether CKSyncEngine's automatic or explicit operations can stall like ADR 0015's discretionary operations, and what timeouts they use.
- The cost of fetching zone changes every 5 minutes. #281 measured only fetches of a known record.
- How fast the Secure Enclave signs with ML-DSA-65 when a joining Mac uploads hundreds of credentials.
- The current asset size limit. The cited reference, from 2016, says 50 MB per asset.
- Whether CloudKit keeps older versions of a record, and whether Apple can attribute an upload to a device.

## Consequences

A person with several Macs types each credential once. Each Mac still decides for itself what its agents may read without asking. Values cross devices only as ciphertext between enrolled Macs, under a key that neither Apple nor the iPhone holds. Removing a Mac stops its future changes, but it cannot take back what that Mac already received; the person has to change those credentials at their services.

The cost is a new trust boundary: every member holds the whole library, and enrolling a Mac by mistake hands it everything. The code typed on a member and system authentication on both Macs guard enrollment, and the notice on every member is the tripwire. Sync needs macOS 26 on every Mac, an existing member at hand to add a Mac, and iCloud storage. Conflicts wait for the person instead of resolving silently. Sync is not backup: once no member remains, the synced copy cannot be opened.

The library key, record sealing, membership, enrollment, rotation and every path that applies a received version are `risk:security`, and are reviewed line by line. CI tests sync with software keys and an in-memory transport. CloudKit, push, CKSyncEngine and the Secure Enclave are verified on real Macs before release.
