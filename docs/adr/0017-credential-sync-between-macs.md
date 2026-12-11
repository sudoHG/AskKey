# ADR 0017: Credential sync between Macs

## Status

Proposed for stage 5 of the multi-device roadmap in [#269](https://github.com/sudoHG/AskKey/issues/269). Nothing here is implemented.

Once accepted, it amends [ADR 0001](0001-domain-storage-and-schema.md) (storage), [ADR 0002](0002-broker-and-approval-protocol.md) (the Broker and approvals), [ADR 0004](0004-backup-removal-and-future-design.md) (constraints on sync), [ADR 0013](0013-device-identity-and-pairing.md) (device identity and pairing) and [ADR 0015](0015-post-quantum-device-protocol.md) (the device protocol), as described under [Amendments](#amendments). It reuses the snapshot format of [ADR 0012](0012-encrypted-backup-export-and-import.md). It leaves remote approval ([ADR 0014](0014-remote-approval.md)) unchanged.

[Decisions for the maintainer](#decisions-for-the-maintainer) lists the open choices, each with a recommendation. The Decision sections assume the recommended options. Byte layouts, domain labels and test vectors are fixed in an implementation specification after those decisions, as [#282](https://github.com/sudoHG/AskKey/issues/282) did for ADR 0013.

## Context

The stage 5 line of #269 reads: "ADR amending ADR 0001 and ADR 0004: per-record encrypted sync, vault key wrapped per device, conflicts resolved by the user, device removal rotates the vault key and prompts credential rotation. README and SECURITY.md updated before release." Done-when item 3 reads: "Removing a device stops it from receiving future changes and rotates the vault key; the docs state that it keeps whatever it already received."

Today every Mac holds an independent library:

- **Storage.** One SQLite database. Each credential row holds its name, values, file bytes, filenames, usage instructions, private notes and group as AES-GCM ciphertext under the 256-bit vault key. An HMAC tag under a key derived from the vault key covers the whole row, including its permission. The vault key is an App-only item in the login keychain, and is not synchronizable. Keys derived from it also authenticate the paired-device list, the device key blobs, the agent access policy and the local erase journal (ADR 0001, ADR 0013).
- **State outside the row.** Timed allowances and pending approvals live in the Broker's memory. Agent write receipts and access records are durable rows; access records are encrypted, at most 256, kept 90 days.
- **Deletion.** Deleting a credential sets its deleted time, which moves it to the Recycle Bin. A credential is purged 30 days after that time, or when the person chooses Delete Permanently.
- **Devices.** On macOS 26 and iOS 26, each device has Secure Enclave signing keys (ECDSA P-256 and ML-DSA-65) and recipient keys (P-256 and ML-KEM-768). Devices pair by QR code plus a code typed on the Mac. They exchange sealed messages through per-device inbox zones in the private database of `iCloud.com.sudohg.askkey` (ADR 0013, ADR 0015).

CloudKit facts measured on the maintainer's devices ([#281](https://github.com/sudoHG/AskKey/issues/281#issuecomment-6744230914), [#290](https://github.com/sudoHG/AskKey/issues/290#issuecomment-6869315778), ADR 0015):

- Pushes to a Mac app idling in the background were lost or late. A fetch of a known record took about 0.23 s.
- Re-saving a subscription lost about a minute of pushes. Production accepts a subscription only after it exists in Development.
- At the default quality of service, an operation once stalled the Mac's device traffic for 20 minutes.

ADR 0004 constrains any sync. ADR 0012 left its upload and sync requirements binding on later stages.

## Security model in brief

**What is protected.**

- **In the sync channel,** credential values and metadata (name, usage instructions, notes, group, expiry) leave a Mac only as ciphertext that member Macs can read. Paired iPhones still receive credential names in approval requests, as before (ADR 0014).
- **No change made on another Mac** creates an Allow, an approval or a timed allowance.
- **Each Mac compares versions itself:** it turns its Allow into Ask every time when a version it applies shows a reactivation, a changed delivery mapping or changed usage instructions, or carries a raised access generation.
- **A departed Mac** cannot enroll or remove anyone on a Mac that has applied its departure.
- **No Mac applies a version** older than one it has already applied.

**From whom.**

- Apple, as the operator of CloudKit and APNs, and anyone who controls the person's Apple Account. Such a party can delete, withhold or replay records, and can sign in to that account on a Mac of their own.
- The iPhone, which never joins sync.
- Agents on any Mac.
- Departed Macs, for changes made after each remaining member has switched to the new key.

**What is trusted.**

- Every member Mac holds the whole library.
- A Mac joins only after the person types one code on each of the two Macs and authenticates on both.
- macOS, the Secure Enclave and genuine Ask Key builds are trusted, as in ADR 0013 and ADR 0015.

**What is accepted.**

- **Removal.** A departed Mac keeps everything it received, and can read anything sealed under a key it held. That includes a change another member writes before that member switches to the new key; if CloudKit withholds the removal from that member, nothing bounds how long this lasts.
- **Standing Allow.** Under a standing Allow, another member can replace a value. A target may treat that value as configuration that decides what it runs (decision 3). A malicious member can also hide and then unhide a credential without raising its generation while a Mac sleeps; that Mac's Allow survives.
- **Withholding.** CloudKit can keep a Mac on stale data and suppress notices until another member's head reveals the gap.
- **A departed Mac that is still signed in.** It can fork the membership chain, which freezes sync on every Mac that sees the fork. If it also deletes the real statement, a member that has not yet fetched its departure follows its branch until a member saves that statement again, or until the person compares the Devices lists.
- **Metadata.** Apple sees counts, padded sizes, change times and which device saved each record.
- **Delay.** A restriction made on another Mac takes effect at the next fetch.
- **No recovery from iCloud.** Once no member remains, iCloud offers no way back. Backup files are the recovery path.

## Decision

### What syncs and what stays on each Mac

| Data | Syncs | Reason |
|---|---|---|
| Credential values: text, file bytes and filenames, components and delivery mappings | Yes | This is what sync is for. |
| Name, usage instructions, private notes, group, expiry | Yes | They are part of the credential. Agents choose by name, so names stay unique across the library. |
| Groups, including empty ones | Yes | Groups confer no authority (ADR 0001). |
| Hidden | Yes, both ways (decision 2) | Hidden means agents must not see the credential, wherever they run. |
| Allow or Ask every time | No | An Allow on one Mac must not widen access on another. A credential that arrives is Ask every time, or Hidden. |
| Recycling, restoring and permanent deletion | Yes | A credential deleted on one Mac must leave every catalog. Each Mac keeps its own 30 days (decision 8). |
| Timed allowances, pending approvals, prepared runs | No | They are Broker state, bound to this Mac's process, lock state and clock (ADR 0002). |
| Agent write receipts, access records | No | They are durable records of what this Mac's Broker did. Receipts make retries idempotent there; syncing access records would upload a timeline of agent activity. |
| Agent access policy, App preferences, client configurations, expiry reminders | No | Each bounds or configures one Mac; a relaxed setting would widen access on another. |
| Device identity, paired iPhones and approvers | No | Each Mac pairs its own approvers (ADR 0014). |

**Allow covers only what this Mac approved.** When a remote version replaces the version a Mac has, the Mac compares the two. It turns its Allow into Ask every time if the credential:

- was unhidden or restored;
- now expires later, or never;
- differs in any delivery mapping, including an added or removed component;
- differs in its usage instructions (decision 3).

The writer cannot avoid this comparison, because the receiving Mac makes it. It runs against the old row, and the resulting permission commits in the same transaction as the new version (Receiving a version, step 5).

Each version also carries an **access generation**, which honest writers raise with each of those changes. It covers changes in versions this Mac never saw, such as a hide followed by an unhide. A raised generation also resets Allow. A version whose generation is lower than the one it replaces has its content refused, but its restrictions still apply (step 4). Local changes reset nothing on the Mac where the person made them.

The guarantee therefore covers the transitions a Mac observes, and the generations that honest writers raise. A malicious member can hide and then unhide a credential without raising the generation while this Mac sleeps, and this Mac's Allow then survives. That is accepted.

On each Mac the effective permission is:

- Hidden, when the synced flag says Hidden;
- otherwise Allow, when this Mac set Allow and nothing above has reset it;
- otherwise Ask every time.

### Keys

- **Library key.** 256 random bits for each **key epoch**. A content key derived from the epoch key seals items and heads.
- **Membership key.** 256 random bits, fixed for the life of the library. It seals membership statements, which keeps them from Apple; their authority comes from their signatures. Former members keep the membership key, so they can read later statements: who joins and who leaves, never content.
- **Envelopes.** An envelope is sealed with ADR 0015's hybrid sealing to one Mac's recipient keys, and holds the membership key and one or more epoch keys.
  - It travels in its statement's record beside the membership-sealed body, not inside it, and the statement's signatures cover it.
  - Its sealing binds the library ID, the recipient and the statement's place in the chain.
  - An Add's envelope also binds the pairing transcript, and carries a tag derived from it, so the joining Mac can find and open its envelope before it holds any library key.
- **At rest, a Mac stores only envelopes sealed to its own Secure Enclave recipient keys,** and unseals them into memory when needed. Those keys work after first unlock without a prompt.
  - A copy moved to another Mac by Migration Assistant or Time Machine opens nothing, because the Secure Enclave keys do not move (ADR 0013). That Mac asks to join again.
  - No Mac's vault key ever leaves that Mac (decision 1). The Broker and the helper never load sync keys.
- **Retiring an epoch.** A Mac retires an epoch once two things hold: every current member's head shows a newer epoch, and no current item is still sealed under the old one. Departed members' heads do not count. To retire, the Mac re-seals the keys it keeps to its own recipient keys and deletes its local envelope. Copies in CloudKit stay, because members never delete library records, so every holder can still open what it held.

| Record | Sealed under | Who can open it |
|---|---|---|
| `SyncItem` (credentials and groups) and `SyncHead` | the epoch's content key | members that hold that epoch, and former members for every epoch they held |
| `SyncMember` (membership statements) | the membership key, and signed | every member and former member |
| Envelopes, beside statements | the recipient's Secure Enclave keys | that Mac only |

This covers three cases:

- **A Mac that joins after rotations.** It finds its envelope in its Add record by the transcript tag. The envelope holds the membership key and every epoch key still in use. The Mac then follows the membership chain from Found to its Add.
- **A member that missed two rotations.** Each rotation carried an envelope for it, so it opens the newest one directly.
- **A departed Mac.** It reads its own removal with the membership key.

### Membership

Membership is a **chain** of signed statements, and **one rule governs it:**

> A statement is valid only if it names the digest of the statement before it, and its signer is a member of the set that the chain produces up to that point.

**Found** is the base case: the only statement with no predecessor, signed by the founder's approval keys. A Mac trusts it because the Add that admitted that Mac, verified with the card of the member it paired with, commits to the chain back to Found.

Each statement is saved under a record name derived from its own digest, so two children of one statement both stay visible. A separate **tip** record, saved with CloudKit's change tag, names the latest statement. An appender first moves the tip, then saves its statement; if the tip moved under it, the appender reads the new tip and appends again if its change still makes sense. A Mac that finds a statement it applied missing saves it again.

| Statement | Signed with | Effect |
|---|---|---|
| Found | the founder's approval keys | creates the library ID, epoch 1 and the founder's membership, with its envelope |
| Add | the adding member's approval keys, in the management session after fresh system authentication | admits one Mac, with an envelope for the current epoch keys |
| Remove | message keys | removes a current member, named by its Add or Found; rotates the key; lists the departed Mac's versions it applied (see Removal) |
| Leave | the departing Mac's approval keys, after system authentication there | removes its signer; the next member to act appends a Rotate |
| Rotate | message keys | a new epoch, with an envelope for each current member, and the departed Mac's versions it applied |

Add and Leave carry approval-key signatures under ADR 0013's invariant: an Add hands over the library, and a Leave decides how the person is told about it.

What the rule implies:

- **A departed Mac** (removed or left) can append nothing after its departure, in any delivery order. On a Mac that has applied its departure, it cannot enroll, remove or rotate.
- **Macs a departed Mac enrolled earlier** stay members (decision 6). The removal screen lists them as "added by", each with **Remove**.
- **Removal is final.** A Remove or Leave names the Add or Found that it cancels. That Mac returns only through a new pairing and a new Add.
- **Concurrent changes.** Two removals that race are serialized by the tip: the second is invalid if its signer was the target of the first. Two Adds are serialized the same way, so on one chain the eighth member is a hard limit.
- **Forks.** A departed Mac that is still signed in can save a statement against an earlier point, where it was still a member. That makes a second child of a statement: a **fork**.
  - **Freeze.** On a fork, or on any evidence that a Mac cannot place, the Mac stops applying remote statements and versions, and stops sending. Evidence includes a record it cannot open, and a head whose digest at some chain position differs from this Mac's digest there, even a head that is behind. The Mac shows each branch and who signed it. It resumes by itself if the evidence later fits its chain; a fork needs the person.
  - **Choosing a branch.** The person chooses a branch on that Mac, by comparing the Devices lists on their Macs. Before sends resume, a member of the chosen branch rotates to a fresh epoch sealed only to that branch's members.
  - **What cannot be undone.** Keys already released on the other branch cannot be recalled, and the eight-member limit applies to each branch separately.
  - **Deleting the real statement.** A departed Mac that also deletes the real statement leads a member that has not yet fetched its departure onto its own branch. There it can enroll and remove. This lasts until a member saves the statement again or the person compares the Devices lists (What is accepted).

**Sending.**

- A member fetches, and follows the chain, before it sends.
- It sends only under the epoch of the latest rotation in its chain, and only if no Remove or Leave follows that rotation.
- It also stops when verified evidence shows a chain position or an epoch beyond its own: a statement, a record, or another member's head. It resumes once it has fetched and applied up to that point. If it cannot get there, it freezes as for a fork, and shows that it may have been removed or that changes are being withheld.

**Visibility.** Every member, the enroller included, lists the members, who added each and when. A notice about a new member stays until the person dismisses it. Heads carry each member's chain position and the digest there. A member whose digest matches this Mac's at a position that is behind shows as not yet updated; any mismatch is a fork.

### Joining a Mac

The joining Mac must be in no library. Both Macs need macOS 26, a Secure Enclave and the same Apple Account, and the person needs both Macs at hand. No camera is needed (decision 5).

1. **The member starts.** In the management session: Settings → Devices → **Add a Mac to Sync…**. The member starts ADR 0015's pairing as initiator, for its library ID, or for a new one if this founds the library. The sheet shows the QR code with **Copy Link**.
2. **The joining Mac takes the link.** In Settings → Devices → **Join a Synced Library…**, the person pastes the link, or scans the QR code if this Mac has a camera.
3. **Pairing.** The exchange is ADR 0015's, with a Mac as responder and a transcript label for sync enrollment. The library ID is bound into the transcript.
4. **First code: the member checks the joining Mac.** The joining Mac shows a six-digit code, and the person types it on the member. The member then asks for system authentication. Its confirmation says that the named Mac will be able to read every credential in the library, and that removing it later cannot take this back.
5. **Second code: the joining Mac checks the member.** The member shows a second code, derived from the same transcript with another label, and the person types it on the joining Mac. Until it matches, the joining Mac signs nothing and uploads nothing. Neither side can steer either code (ADR 0013), so a substituted link leads the joining Mac to a Mac whose code the person never sees. The joining Mac then confirms with system authentication.
6. **The library is released.** Once the member holds that verified confirmation, it appends the Add, with its own head counter and, beside it, the transcript-bound envelope. A founder first appends Found and uploads its credentials. **The member's confirmation in step 4 is what releases the library.** If the chain moved in the meantime, the member checks the limit again and either appends again or tells the person. Neither Mac adds a paired-device entry.
7. **The joining Mac plans its merge.** It fetches the zone for the bound library ID, finds its envelope by the transcript tag and opens it. With the membership key it follows the chain from Found to its Add, and checks that the Add is signed by the member it paired with and covers that envelope. It then checks items against a head from that member with at least the Add's counter. It writes nothing yet, and plans the merge of its own credentials:
   - a credential whose name is free is added to the library;
   - a credential identical in content by ADR 0012's rule is linked to the library's record;
   - where linked copies differ in Hidden, recycle state, expiry or group, the plan lists the difference, and the stricter Hidden, recycle state and earlier expiry apply;
   - a different credential under a taken name is renamed with the joining Mac's name as a suffix;
   - a recycled credential is uploaded as recycled, and keeps its local recycle time.

   Nothing is skipped and nothing is overwritten.
8. **The person confirms the plan, with system authentication.** Only then are the library's credentials written to this Mac, and **this confirmation is what releases the joining Mac's credentials.**
   - An unconfirmed plan waits across launches.
   - **Cancel** publishes a Leave and deletes the joining Mac's envelopes. The joining Mac keeps its own library exactly as it was.

### Records and transport

- **Layout.** One custom zone per library, `library_<library ID>`, in the existing container's private database.
  - Three record types: `SyncItem` (one per credential and one per group), `SyncMember` (statements with their envelopes, and the tip) and `SyncHead` (one per member).
  - Item and head names are random 16-byte IDs, never derived from a credential's name or ID. Each Mac maps them to its own credential IDs.
  - The record types go into `CloudKit/schema.ckdb`, and into Development before Production (#290).
  - Each Mac creates its CloudKit sync engine only once it founds or joins a library.
- **Sealing.** The plaintext fields are only a format version and an epoch. Everything else is in an AES-256-GCM sealed body, with a random nonce, whose additional data binds the library ID, record type, record name and epoch.
  - Items are padded to the next power of two, at least 4 KiB.
  - A credential can hold 5 MiB, but CloudKit allows 1 MB per record outside assets ([limits](https://developer.apple.com/library/archive/documentation/DataManagement/Conceptual/CloudKitWebServicesReference/PropertyMetrics.html)). Above 900 KB the ciphertext goes into a `CKAsset`, which holds only ciphertext and is deleted locally after the save.
- **Items.** An item's signed inner part holds:
  - a header: record name, kind, version vector, access generation and writer;
  - the content: ADR 0012's snapshot credential object, with `permission` replaced by a `hidden` flag, or a group name with a present flag;
  - the writer's two message signatures.

  Each version is complete, signed and valid on its own; there are no multi-record batches. The content is validated as creation is, and the format follows ADR 0012's version policy. A Mac never writes a record whose current version has a format newer than it can read. CloudKit sees which device saved a record, but not who originally signed the version inside it.
- **Versions.** CloudKit keeps one current record per name, so a receiver may never see intermediate versions.
  - Each Mac numbers its writes with one counter. A version's vector holds, for each Mac that wrote the record, the number of that Mac's latest write to it.
  - Compared with this Mac's newest version of that record, sent or not, an arriving version is applied if it dominates, ignored if it is dominated or equal with the same digest, and treated as a conflict if it is concurrent, or equal with another digest.

  Without an unsent local change, this means "apply any authorized version that is newer", and missing intermediate versions do no harm. The rule also catches a version that overwrote a saved one on a server that ignored the change tag.
- **Counters after a restore.** Each Mac keeps its writer counter's high-water mark in a keychain item. If its database is behind that mark, which is what a database-only restore leaves, it writes nothing until a fetch has returned its own versions up to the mark. A restore of the whole Mac, keychain included, is not detected: the Mac can reuse counters, and its new versions can silently replace its own later edits on other Macs (see Limits).
- **Repair.** When a Mac finds a record missing, or dominated by a version it holds, it saves its own version again, at most once per record per hour. It never repairs with a held version. A record that does not open or verify is evidence the Mac cannot place: it freezes the Mac (see Forks), and shows as tampering in the Devices section. If the cause stays unknown, the person can tell the Mac to ignore that record, which is then repaired like a missing one.
- **Tombstones.** Permanent deletion saves a final version with no content, and members never delete library records.
  - By default, every remote tombstone first moves the credential into this Mac's Recycle Bin. The Mac deletes it 30 days after it applied the recycle, never counting from the originating deleted time (decision 8). Every automatic purge uses that local time; today's purge reads the originating deleted time.
  - Restoring a credential whose record already holds a tombstone re-creates it as a new record.
- **Heads.** Each member keeps one `SyncHead`, rewritten at most once a minute. It holds:
  - the member's head counter, epoch and chain position;
  - the record name, vector and digest of every version it has applied;
  - its open conflict branches.

  A head whose counter is not above the last one seen from that member is ignored. A listed version counts as present when this Mac's version dominates or equals it. If one is still missing 10 minutes after a fetch, the Mac says that changes from that member have not arrived, and treats nothing as deleted.
- **Delivery.** Sync is not latency-critical, and push is only a hint (#281).
  - A Mac fetches at launch, wake and screen unlock, when the management window opens, on a push, before every send, and every 5 minutes while it runs. It sends a local change at once.
  - The engine is CKSyncEngine, with automatic sync off; the App calls `fetchChanges` and `sendChanges` itself (decision 11).
  - The delegate's `nextFetchChangesOptions` limits fetches to the library zone. An operation group asks for ADR 0015's user-initiated quality of service, with its 30 s request timeout and a resource timeout long enough for an asset.
  - The engine's state serialization is saved in the same vault transaction that applies, or stages as ciphertext, what was fetched.
  - When ADR 0015's device-state gate closes, the App cancels the engine's operations. Apple allows a cancelled operation to complete anyway, so every completion is checked against the originating account, library and gate generation before it stages, applies, saves engine state or marks a send done; a stale completion is dropped and fetched again.
  - On an account change the engine clears its pending changes. The outbound queue in the sync tables remains the source, and is queued again after sign-in.
  - The Devices section shows the last successful sync and the number of changes waiting to be sent.
- **Account, quota and zone loss.**
  - A Mac binds the library to the iCloud user record it joined with. A signed-out or different account stops sync and keeps the local library.
  - A quota error stops uploads and is shown.
  - If the zone disappears, members stop. Publishing again founds a new library: a new ID, fresh keys, and the republishing Mac as the only member, which the other Macs join again by pairing.

### Receiving a version

1. **Follow the chain first.** Before applying or repairing anything from a fetch, process every new statement and check every head's chain position. On a fork, or on evidence the Mac cannot place, freeze (see Forks).
2. **Open the item.** A record that does not open freezes the Mac, as above.
3. **Check eligibility, signatures and order.** A version is eligible when either:
   - its writer is a current member that holds the item's epoch; or
   - it is an exact signed version, matched by digest, that is listed by the Remove or Rotate that excluded its writer.

   Every other version by a departed writer is **held** for the person to keep or discard. If this Mac had already applied such a version, it is withdrawn from Broker use when the Remove arrives: that credential counts as Hidden on this Mac until the person decides. Keeping a held version saves it again as this Mac's own.

   The hold protects exact signed versions only. If a survivor edits a credential after applying such a version, the edit carries that content forward under the survivor's signature. That is accepted, and provenance is not tracked.

   A version under an old epoch from a current member goes on Credentials to Change if a departed Mac held that epoch. Finally, verify both signatures with the writer's card, validate the content as creation does, and compare vectors.
4. **Restrictions apply at once.** A verified version that dominates or is concurrent with this Mac's version can hide or recycle a credential this Mac knows, or shorten its expiry. That restriction applies at once, under the local access gate, even when a lower access generation, a conflict or a name collision keeps the rest of its content from applying. Dominated versions are ignored.
5. **Apply the version rule.** Refuse the content of a version whose access generation is lower than the one it replaces. A version that applies goes through the Vault's management change path in one transaction under the local vault key. That transaction also commits the effective permission, from the Allow comparison against the old row, and the engine state. Name collisions are evaluated after the whole fetch has been applied, and a held arrival is retried when its name becomes free. Plaintext exists only in memory.
6. **Revalidate** as a local management change does (ADR 0002): cancel the credential's pending requests, remove it from timed allowances, stop prepared runs that have not passed the final launch check, and clean up delivered temporary files. Then fire the catalog-change notification.

Each Mac keeps a bounded local list of the remote changes it applied: which Mac, which credential, what kind of change, and when. The list marks unhides, restores, expiry changes and deletions.

### Conflicts

While a conflict is open, the restrictions in step 4 hold, and everything else stays as this Mac had it. Nothing else is applied automatically, except where this section says so.

- **Concurrent edits.** The Mac that holds its own conflicting version saves it as a **branch**: a new `SyncItem` linked to the original record. Every member then shows the same conflict.
  - The choices are **Keep This Mac's**, **Keep the Other's** and **Keep Both**; with Keep Both, the other version becomes `<name> (from <Mac>)`. Values are masked, and revealing one needs system authentication.
  - Resolving needs the management session and system authentication. The resolution's vector dominates both tips, and it names both tip digests. It then tombstones the branch. Every Mac that applies the resolution runs the Allow comparison, as for any version, and so does the resolving Mac when it chooses **Keep the Other's**.
  - Versions with identical content are not a conflict, and fields are never merged (decision 4).
- **Delete versus edit.** Recycling and restoring are versions, so they conflict like edits. Against a tombstone, the person can keep the edit, which re-creates it as a new record, or accept the deletion.
- **Name collisions.** When an arriving credential has the name of a different credential, this Mac keeps its own, and holds the arrival out of its library and its catalog. A Mac that has neither takes the one with the lower record name. The person renames one, keeps both under different names, or keeps one.
- **Groups.** Concurrent versions of a group resolve automatically, to the version that keeps the group. Two groups with the same name collapse into one, because groups confer no authority.

### Removal, leaving and loss

- **Remove.** Any member can remove another, in the management session and with system authentication.
  - The Remove rotates the key. It also lists the versions the remover holds that the departed Mac wrote.
  - The person is asked whether that Mac is lost or out of their control. **Yes** puts every credential it could read on **Credentials to Change**. **No** (the Mac was replaced or reset) adds one collapsed entry, which expands to the full list.
- **Leave.** On the departing Mac, with system authentication, the person chooses **Leave Sync**, which adds one collapsed entry on the other members. The next member to act appends a Rotate. Cancelling a join is a Leave.
- **Local erase.** It tries to publish a Leave for at most 10 seconds, then erases without waiting, as ADR 0013 requires. It deletes the envelopes, sync tables and engine state with the rest of the library. A Mac erased offline stays a member until it is removed from another member.
- **Re-encryption.** After a rotation, the rotating Mac re-encrypts every item from its own stored signed bytes, never from what CloudKit holds at that moment. Other members re-encrypt only versions they hold that it lacks and that are eligible (Receiving a version, step 3). The inner bytes stay the same, so the original signatures stay valid.
- **Protection is per member.** A member stops exposing its new writes only once it holds the new epoch.
  - Until then, the departed Mac can read what that member writes. Fetching before each send, and stopping on evidence of a newer epoch, shorten this to the time until the member's next successful fetch.
  - If CloudKit withholds all such evidence from a member, that member stays exposed with no time bound (decision 7).
  - The removal screen shows which members have confirmed the new epoch through their heads.
- **Exposure by epoch.** A former member can decrypt every ciphertext sealed under an epoch it held, including versions it never fetched while it was a member, for as long as that ciphertext exists anywhere. Likewise, a new member can read the ciphertext from before it joined, under the keys it receives. Removal retracts and erases nothing, and the docs say so.
- **Credentials to Change.** The list holds the **known** exposures: each component that this Mac knows the departed Mac could read, and versions written under an exposed epoch after the departure. A value the departed Mac read and that was overwritten before this Mac saw it may be missing from the list.
  - Each entry shows "replacement saved" once a version under a safe epoch changes the value.
  - It clears only when the person marks the old value as revoked at its service, which the App cannot observe.
  - The list forces nothing.
- **The removed Mac.** Once it learns of its removal, it stops syncing, keeps its library, and shows which Mac removed it, with **Erase Local Data** (decision 10).
- **A lost Mac.** The person removes it from any other member. Until each member has switched epochs, a lost Mac that runs online keeps reading their changes, even with its screen locked.
- **The only other Mac lost.** The remaining Mac removes it and rotates to a library of one member. It keeps the whole library locally.
- **No member left.** Only former members can open the CloudKit data, and only under the epochs they held. There is no recovery from iCloud (decision 9): the App says, during setup and before a Mac becomes the last member, that a backup file is the recovery path.
- **Stopping sync for everyone.** **Delete Synced Library from iCloud** needs a separate confirmation and system authentication. It deletes the zone and leaves every local library in place.

### Threat model

| Who | Can | Cannot |
|---|---|---|
| Apple, or anyone controlling the person's Apple Account, including by running Ask Key on their own Mac under it | See what is listed under What CloudKit sees, including which device saved each record. Delete, withhold, delay or replay records and pushes. | Read or forge items, statements, envelopes or heads without a member's keys. Enroll a Mac without both codes and authentication on both Macs. Make a Mac apply a version older than one it has applied. |
| A departed Mac (removed or left) | Read everything it received, and any ciphertext under the epochs it held, including what a member writes before switching. Read later statements. While still signed in, fork the chain at a point where it was a member, which freezes sync wherever the fork is seen. If it also deletes the real statement, lead a member that has not fetched its departure onto its branch, where it can enroll and remove, until a member saves the statement again. | Append a statement that a Mac which has applied its departure accepts. Have a version it wrote after the excluding rotation applied without the person's choice. Open anything under a later epoch. |
| A malicious member: a compromised Mac, or one enrolled by mistake | Read the whole library. Change, hide, unhide, restore, delete or corrupt any credential, and replace a value under another Mac's Allow. Hide and then unhide a credential without raising its generation while another Mac sleeps, so that Mac's Allow survives. Cancel pending requests and allowances for any credential it touches. Enroll or remove Macs, which every member shows. | Set Allow, approve, grant an allowance, lift a pause or read access records on another Mac. Keep another Mac's Allow across a reactivation, mapping change or instructions change that Mac observes. |
| A thief with an unlocked, logged-in Mac | What they can do on that Mac today: use its Allow credentials through agents | Reveal values, change permissions, enroll a Mac or resolve conflicts without the owner's system authentication |
| A thief with a locked or powered-off Mac | Nothing at rest, under FileVault and an unknown password. A running Mac with a locked screen keeps syncing until it is removed. | Read the library without the login password |
| An agent on one Mac | What that Mac's Broker allows. An agent write approved there syncs as the person's change. | Reach sync in any way: no Broker operation lists, triggers, joins, removes or resolves anything. Create Allow on another Mac. |

Limits:

- **Withholding.**
  - A Mac that sees no head listing a newer version can be held at the older one.
  - A fork is noticed when a Mac sees the other child, another member's head, or a record it cannot open. If the real statement and every such sign are deleted or withheld, nothing is noticed until they return.
  - Withholding an Add together with every head that reveals it suppresses the notice on the Macs it is withheld from.
- **Rollback.** Rolling back a whole Mac, both its database and its keychain, is not detected, as for ADR 0001 and ADR 0013.
- **Enrollment** rests on the person typing only the codes that Ask Key shows on the two Macs.
- **Post-quantum.** Envelopes use ADR 0015's hybrid sealing, and statements, items and heads carry its hybrid signatures; content is AES-256-GCM. ADR 0015's limits carry over.

### What CloudKit sees

CloudKit sees:

- the zone name, with its random library ID;
- record types and record names;
- creation and modification times, and the device that saved each record ([CloudKit record fields](https://developer.apple.com/library/archive/documentation/DataManagement/Conceptual/CloudKitWebServicesReference/Types.html): "the device where the change occurred");
- each record's format version, epoch and padded size;
- the envelope ciphertext beside each statement, with an Add's transcript tag.

From these, Apple can infer how many credentials, groups, tombstones, members and rotations a library has, how many envelopes each statement carries, and when changes happen. It cannot see names, values, instructions, notes, permissions, the Hidden flag, filenames or member cards. Switching between Allow and Ask, approvals, allowances and agent reads upload nothing.

Under Standard Data Protection, Apple holds the keys for CloudKit fields. Even with Advanced Data Protection, some metadata, such as modification times, stays under Apple's keys ([iCloud data security overview](https://support.apple.com/en-us/102651)). This design assumes Apple reads every field.

### Approvals and the Broker

- Sync adds no Broker operation. The protocol, its version, the approval rules and timed allowances are unchanged. The Broker and helper never see a record or a key.
- A value leaves the vault only inside a sealed item. A decrypted record is never written to disk, logged or pushed.
- A remote change applies without local authentication, because the person authenticated it on the Mac where it was made, or approved the agent write there.
  - It goes through the local management path and revalidates the same way.
  - It never creates an Allow, an approval or an allowance, never lifts a pause, and never changes the policy.
- An arriving credential enters the catalog as Ask every time, unless it is Hidden.
- Remote approval is unchanged: each Mac sends its own requests to its own approvers.

### Amendments

#### ADR 0001

- **Sync tables.** A new migration, `askkey-0004-sync`, adds:
  - the record-name mapping, and the applied vector, digest and access generation of each credential;
  - the version this Mac's Allow was set against;
  - the signed inner bytes of applied versions, held arrivals and branches, and the outbound queue;
  - local recycle times, the membership chain and this Mac's envelopes;
  - the last head counters, and the engine state.

  Every row that holds credential material is sealed (AES-GCM under the local vault key). Other rows are authenticated under it. The writer counter's high-water mark is a keychain item.
- **No downgrade.** Credential rows and the name index are unchanged. A build without the migration refuses the library with ADR 0001's unsupported-history message.
- **Permission.** The permission stored in a row is this Mac's effective permission. Hidden mirrors the synced flag.
- **Names and background changes.** Name uniqueness becomes library-wide through the collision rule, enforced locally by the index. A library can now change in the background, through the exclusive-change gate.

#### ADR 0002

- **Remote management changes.** ADR 0002 keeps permission and group management, and permanent deletion, as authenticated App operations. Changes that arrive from another member satisfy that rule on the Mac where they were made. On this Mac they apply without authentication, and only through the rules above.
- **Allow.** Allow can now end without the local person, through the Allow comparison.
- **Background applies.** These take the exclusive-change gate briefly. An agent request that arrives meanwhile must wait for the apply, within a bound, and not fail with `agent_access_paused`.
- The protocol, approvals and timed allowances are otherwise unchanged.

#### ADR 0004

ADR 0012 left these requirements binding. They are met as follows.

- **Authenticated encryption before upload:** every record is sealed and signed.
- **Independent high-entropy key material:** the keys are random and independent of every vault key. No password or recovery key exists, so there is no recovery from iCloud.
- **No credential names in metadata:** zone and record names are random or derived from digests.
- **A complete snapshot verified before replacement:** a joining Mac replaces nothing. It verifies the library against its enroller's head before it writes, and system authentication precedes its merge (ADR 0012).
- **Partial publication and propagation order:** each version is a complete, verified credential that stands on its own. A change spanning several credentials, such as a group rename, appears record by record; groups confer no authority.
- **"Authenticated immutable generations and commit manifests, or an equally justified design":** signed versions with version vectors stand in for generations. A signed membership chain and per-member signed heads stand in for manifests.
- **Explicit human resolution of conflicting writers:** met for credentials. Groups resolve automatically, identical content collapses, and restrictions apply at once while the person decides.
- **Key rotation and retained material:** removal and leaving rotate the key; old local envelopes are retired; former members keep what they could read, and the docs say so. Deleting the synced library needs a separate confirmation.
- **Restore, as ADR 0012 amended it:** joining adds and never replaces, an arrival never widens a permission, and the read-authentication setting is left alone.
- **Backup and sync:** "no claim of multi-device sync follows from backup" stays, and its converse is added: sync is not backup.

#### ADR 0013

- **The invariant.** The approval-key invariant governs trust between devices and approval authority, and applies to Found, Add and Leave. Synced versions signed with message keys can unhide, restore or extend a credential on other Macs. That is accepted, because the person authenticated these changes where they were made, and the receiving Mac resets its Allow.
- **Trust.** A member trusts the cards that the membership chain admits, not only cards it paired with. The chain is a second source of trust, used only for sync.
- **Pairing two Macs.** Mac-to-Mac pairing exists for sync enrollment, which ADR 0013's decision 1 had deferred. It adds no paired-device entry.
- **Local erase.** It now tries to publish a Leave for at most 10 seconds before it erases. It still does not wait for the network beyond that.

#### ADR 0015

- **Pairing.** It gains a Mac responder, a sync-enrollment transcript label with the library ID bound in, and the second code. A sync pairing session commits by appending the Add, not by writing the paired-device list.
- **Envelopes.** They reuse its hybrid sealing, scoped to the library ID.
- **CloudKit gate.** Sync traffic through CKSyncEngine is exempt from the permit check at `CKDatabase.add`, because the engine submits its own operations. The App enforces the device-state gate at the delegate, by cancelling operations when the gate closes, and by checking every completion before it changes durable state. That last check is ADR 0015's durable-result rule.

### Documentation before release

The README and its translation:

- what sync does; that every Mac needs macOS 26 and the same Apple Account; and that adding a Mac takes both Macs and one code typed on each;
- what syncs and what stays on each Mac, and that Allow is set on each Mac and resets when another Mac reactivates a credential or changes its mappings or instructions;
- that removing a Mac rotates the key, but that Mac keeps everything it received, and other Macs stay exposed until they switch, so the person should change and revoke those credentials;
- that sync is not backup, and that it uses iCloud storage; the iPhone never stores credentials.

SECURITY.md:

- the outbound network statement, and what CloudKit sees and never sees;
- the keys and signatures; the two codes and the authentication on both Macs; the membership chain; who can enroll; the notices;
- the per-member removal guarantee, exposure by epoch, and the known-exposure list;
- the limits on detecting withholding, forks and rollback, and what a malicious member or a departed Mac can do;
- the Allow rule and what a standing Allow still accepts; that the Broker is unchanged;
- that there is no recovery from iCloud.

The glossary, the feature inventory and the architecture guide change in the same release.

### Decisions for the maintainer

1. **Library key or vault key.** (a) Use a separate library key, sealed to each Mac and rotated on removal. (b) Share and rotate the vault key itself, as #269 reads. *Recommend (a).* Under (b), each rotation rewrites every database, and any member could forge another Mac's list, policy and erase journal tags.
2. **Permissions.** (a) Keep all three on each Mac. (b) Hiding and unhiding sync, while Allow stays on each Mac. (c) Hiding syncs and unhiding stays local. (d) Sync all three. *Recommend (b).* Unhiding elsewhere makes a credential only Ask every time there, and resets Allow. (c) keeps catalogs narrower, but makes the person unhide a credential on every Mac. (d) lets an Allow spread.
3. **Allow after remote content changes.** (a) A changed value keeps Allow, while a changed delivery mapping or usage instruction resets it. (b) All three reset it. (c) Only a mapping change resets it. *Recommend (a).*
   - A mapping decides which variable or file a value lands in, and can put an arbitrary variable into the target. Usage instructions steer what agents do; ADR 0010 calls them an injection surface.
   - Rotating a value is the common reason to sync. What (a) still accepts: under a standing Allow, another member can replace a value that the target treats as executable configuration, such as a kubeconfig `exec` entry or an AWS `credential_process` line. (b) closes that, but makes every rotation ask again on every Mac.
4. **Concurrent edits.** (a) Ask the person, unless the content is identical. (b) Merge changes to different fields automatically. *Recommend (a).* Values, components and mappings depend on each other, and concurrent edits are rare for one person.
5. **Pairing two Macs.** (a) Two codes, one typed on each Mac, with the link pasted or scanned. (b) One code, accepting that a substituted link can enroll the joining Mac into an attacker's library. *Recommend (a).*
6. **Enrollment.** (a) Any member can enroll; Macs it enrolled stay after it departs, listed "added by" on the removal screen. (b) Any member can enroll, and its enrollees go with it. (c) One designated Mac enrolls. *Recommend (a).* (b) can remove the person's own Macs, and (c) stalls when that Mac is away.
7. **What removal promises.** (a) Protection per member: a member is protected once it holds the new epoch, helped by fetching before each send and stopping on evidence of a newer epoch. (b) Also hold every member's sends until all members confirm the new epoch. *Recommend (a).* (b) delays honest members while any Mac sleeps, and still cannot reach a member that CloudKit keeps in the dark.
8. **Remote permanent deletion.** (a) Delete at once on every Mac. (b) Each Mac keeps the credential in its Recycle Bin for 30 days from when it applied the recycle. *Recommend (b).* It protects against a mistaken Delete Permanently, or a purge driven by one Mac's wrong clock. It does not stop a compromised member, which can overwrite every value anyway. Its cost: a deleted secret stays 30 days on the other Macs.
9. **No member left.** (a) No recovery from iCloud; backup files are the path. (b) An optional envelope sealed under a recovery key. *Recommend (a).* Under (b), CloudKit plus one string opens the library without any device.
10. **A Mac that learns it was removed.** (a) It keeps its library and offers Erase Local Data. (b) It erases itself. *Recommend (a).* A thief can keep the Mac offline, and (b) would suggest that removal deletes data.
11. **CKSyncEngine.** (a) Use CKSyncEngine with automatic sync off. It is exempt from ADR 0015's permit check at `CKDatabase.add`, and gated at the delegate, by cancellation, and by a check of every completion. (b) Build a hand-rolled layer on the inbox transport, which keeps the permit check. *Recommend (a),* accepting one residue: a save already handed to CloudKit can complete after the gate closes, as ADR 0015 already accepts for submitted operations. Do the real-Mac check before the implementation specification, and fall back to (b) if the engine ignores the operation group or stalls.

### Rejected alternatives

- **iCloud Keychain.** #269 excludes it. Apple's [`kSecAttrSynchronizable`](https://developer.apple.com/documentation/security/ksecattrsynchronizable) also forbids `SecAccess` lists and `ThisDeviceOnly`, and its updates and deletes change every copy. With it, no Mac can be removed or rekeyed alone.
- **iCloud Drive files.** This is the removed v0.1 path (ADR 0004): whole-file conflict copies, with visible names, sizes and times.
- **CloudKit encrypted fields as the protection.** [`encryptedValues`](https://developer.apple.com/documentation/cloudkit/ckrecord/encryptedvalues) are end-to-end only "when you enable Advanced Data Protection", under account keys.
- **A hand-rolled layer as the default.** [CKSyncEngine](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5) (macOS 14.0) offers pending-change state, change tokens, batching within the 250-records-per-request limit, and documented handling of transient errors. It leaves `serverRecordChanged` to the app, and offers `fetchChanges` and `sendChanges` because its own "sync schedule is indeterminate". The delegate scopes fetches with [`nextFetchChangesOptions`](https://developer.apple.com/documentation/cloudkit/cksyncenginedelegate-1q7g8/nextfetchchangesoptions(_:syncengine:)). Its costs are the permit exemption and a [database subscription](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5/configuration/subscriptionid) that also fires for the inboxes.
- **Membership as a set of statements, each naming the set it was issued against.** Revision 2 of this ADR tried it. It needed voiding rules, extensions and tie-breaks, and still let a departed Mac enroll. A chain needs one rule.
- **Multi-record batches.** A count cannot identify a member that a newer version superseded, and waiting for a batch delayed restrictions.
- **One counter per record.** It cannot tell a newer version from one that overwrote a saved version.
- **Sealing each record to every member.** About 1.2 KB more per member on every record, and a re-encryption of the library on each join.
- **A self-hosted server** is stage 6. Records authenticate themselves, so a relay can carry the same records later. **Syncing the database file** ties sync to the schema and makes conflicts whole-file.

### Not verified

- **The engine in manual mode:** whether CKSyncEngine honors the operation group's quality of service and timeouts, including for assets, and what a failed `fetchChanges` or `sendChanges` does with automatic sync off.
- **Its subscription:** whether it still creates or saves its database subscription with automatic sync off, whether Production accepts that subscription without a Development step, and whether its pushes wake the iPhone app.
- **Skipped versions:** whether a zone fetch skips superseded versions; Apple's documentation does not say. The version rule works either way.
- **Cost and speed:** the cost of fetching every 5 minutes, and how fast ML-DSA-65 signs in the Secure Enclave when a join uploads hundreds of credentials.
- **CloudKit limits:** the current asset size limit (the cited reference, from 2016, says 50 MB), and whether CloudKit keeps old record versions.

## Consequences

A person with several Macs types each credential once. Each Mac still decides what its agents may read without asking. Its Allow ends whenever another Mac reactivates a credential or changes its mappings or instructions, though not when only a value changes. Values cross devices only as ciphertext between enrolled Macs, under keys that neither Apple nor the iPhone holds.

Removing a Mac protects each remaining member's new writes only from the moment that member switches keys. Until then, and without any time bound if CloudKit withholds the rotation, the departed Mac can read what that member writes. It always keeps what it already received. The person has to change and revoke those credentials at their services; Credentials to Change lists the known ones.

The new trust boundary is that every member holds the whole library. Two codes and authentication on both Macs guard enrollment, and a signed chain, the only path to membership, ends a Mac's authority on every Mac that has applied its departure. Sync needs macOS 26 on every Mac, a member at hand to add a Mac, and iCloud storage. Conflicts wait for the person, but restrictions apply at once. Sync is not backup.

Keys, sealing, the membership chain, enrollment, rotation and every path that applies a received version are `risk:security`, and are reviewed line by line. CI tests sync with software keys and an in-memory transport. CloudKit, CKSyncEngine and the Secure Enclave are verified on real Macs before release.
