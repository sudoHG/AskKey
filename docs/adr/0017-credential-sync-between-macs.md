# ADR 0017: Credential sync between Macs

## Status

Accepted on 2026-12-13 for stage 5 of the multi-device roadmap in [#269](https://github.com/sudoHG/AskKey/issues/269). Implemented under [#434](https://github.com/sudoHG/AskKey/issues/434) and first released in 0.9.0. The real-Mac acceptance (T18, [#524](https://github.com/sudoHG/AskKey/issues/524)) passed on 2026-12-27.

It amends [ADR 0001](0001-domain-storage-and-schema.md) (storage), [ADR 0002](0002-broker-and-approval-protocol.md) (the Broker and approvals), [ADR 0004](0004-backup-removal-and-future-design.md) (constraints on sync), [ADR 0013](0013-device-identity-and-pairing.md) (device identity and pairing) and [ADR 0015](0015-post-quantum-device-protocol.md) (the device protocol), as described under [Amendments](#amendments). It reuses the snapshot format of [ADR 0012](0012-encrypted-backup-export-and-import.md). It leaves remote approval ([ADR 0014](0014-remote-approval.md)) unchanged.

[Maintainer decisions](#maintainer-decisions) records the choices the maintainer made on 2026-12-11, and the Decision sections follow them. Byte layouts, domain labels and test vectors are fixed in the [implementation specification](../specs/credential-sync.md), as [#282](https://github.com/sudoHG/AskKey/issues/282) did for ADR 0013.

Corrected on 2026-12-15 with the implementation specification ([#434](https://github.com/sudoHG/AskKey/issues/434)): C1–C5, A1–A8. Updated on 2026-12-22 with the result of the real-Mac check of CKSyncEngine, T1 ([report](https://github.com/sudoHG/AskKey/issues/434#issuecomment-7935030513)).

## Context

The stage 5 line of #269 reads: "ADR amending ADR 0001 and ADR 0004: per-record encrypted sync, vault key wrapped per device, conflicts resolved by the user, device removal rotates the vault key and prompts credential rotation. README and SECURITY.md updated before release." Done-when item 3 reads: "Removing a device stops it from receiving future changes and rotates the vault key; the docs state that it keeps whatever it already received."

Today every Mac holds an independent library:

- **Storage.** One SQLite database. Each credential row holds its name, values, file bytes, filenames, usage instructions, private notes and group as AES-GCM ciphertext under the 256-bit vault key. An HMAC tag under a key derived from the vault key covers the whole row, including its permission. The vault key is an App-only item in the login keychain, and is not synchronizable. Keys derived from it also authenticate the paired-device list, the device key blobs, the agent access policy and the local erase journal (ADR 0001, ADR 0013).
- **State outside the row.** Timed allowances and pending approvals live in the Broker's memory. Agent write receipts and access records are durable rows; access records are encrypted, at most 256, kept 90 days.
- **Deletion.** Deleting a credential sets its deleted time, which moves it to the Recycle Bin. A credential is purged 30 days after that time, or when the person chooses Delete Permanently.
- **Devices.** On macOS 26 and iOS 26, each device has Secure Enclave signing keys (ECDSA P-256 and ML-DSA-65) and recipient keys (P-256 and ML-KEM-768). Devices pair by QR code plus a code typed on the Mac. They exchange sealed messages through per-device inbox zones in the private database of `iCloud.com.sudohg.askkey` (ADR 0013, ADR 0015).

CloudKit facts measured on the maintainer's devices ([#281](https://github.com/sudoHG/AskKey/issues/281#issuecomment-6744230914), [#290](https://github.com/sudoHG/AskKey/issues/290#issuecomment-6869315778), ADR 0015):

- Pushes to a Mac app idling in the background were lost or late. A fetch of a known record took about 0.23 s.
- Re-saving a subscription lost about a minute of pushes. Production accepts a query subscription only after it exists in Development; T1 found that a database subscription needs no such step.
- At the default quality of service, an operation once stalled the Mac's device traffic for 20 minutes.

ADR 0004 constrains any sync. ADR 0012 left its upload and sync requirements binding on later stages.

## Security model in brief

**What is protected.**

- **In the sync channel,** credential values and metadata (name, usage instructions, notes, group, expiry, permission) leave a Mac only as ciphertext that member Macs, and the recovery key if the person created one, can read. Paired iPhones still receive credential names in approval requests, as before (ADR 0014).
- **No change made on another Mac** creates an approval or a timed allowance. An Allow set on another Mac, with system authentication there, applies only on Macs where Use Allow from other Macs is on (decision 2).
- **A Mac where that setting is off** keeps its own Allow, and turns it into Ask every time whenever it applies a remote version of that credential.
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
- The person keeps the recovery key, if they create one, outside the Apple Account.

**What is accepted.**

- **Removal.** A departed Mac keeps everything it received, and can read anything sealed under a key it held. That includes a change another member writes before that member switches to the new key; if CloudKit withholds the removal from that member, nothing bounds how long this lasts.
- **Allow from another member.** Any member can set Allow on every Mac that uses Allow from other Macs, and change a value, mapping or instructions under it; agents there can then run any program they choose with the credential, outside their sandbox, without a prompt. The mapping denylist is partial: a compromised member can still run code on those Macs through a value the target treats as executable configuration, such as a kubeconfig `exec` entry or an AWS `credential_process` line. A malicious member already holds every value in plaintext. A Mac that needs isolation turns off Use Allow from other Macs.
- **The recovery key.** Whoever holds it and the CloudKit data, Apple or anyone controlling the Apple Account included, reads the whole library without any device. Its entropy and the person's custody are the protection.
- **Withholding.** CloudKit can keep a Mac on stale data and suppress notices until another member's head reveals the gap.
- **A departed Mac that is still signed in.** It can fork the membership chain, which freezes sync on every Mac that sees the fork. If it also deletes the real statement, a member that has not yet fetched its departure follows its branch until a member saves that statement again, or until the person compares the Devices lists.
- **Metadata.** Apple sees counts, padded sizes, change times and which device saved each record.
- **Delay.** A restriction made on another Mac takes effect at the next fetch.
- **Slow links.** Below about 0.5 Mbit/s, a credential of the largest size (32 MiB sealed) cannot be uploaded, so no change to it leaves that Mac, a Hide included, until the link is faster; only a deletion does. Other credentials are not held up (decision 11).

## Decision

### What syncs and what stays on each Mac

| Data | Syncs | Reason |
|---|---|---|
| Credential values: text, file bytes and filenames, components and delivery mappings | Yes | This is what sync is for. |
| Name, usage instructions, private notes, group, expiry | Yes | They are part of the credential. Agents choose by name, so names stay unique across the library. |
| Groups, including empty ones | Yes | Groups confer no authority (ADR 0001). |
| Permission: Allow, Ask every time or Hidden | Yes (decision 2) | It is part of the credential. A Mac can stop using Allow from other Macs; Hidden still applies everywhere. |
| Recycling, restoring and permanent deletion | Yes | A credential deleted on one Mac must leave every catalog. Each Mac keeps its own 30 days (decision 8). |
| Timed allowances, pending approvals, prepared runs | No | They are Broker state, bound to this Mac's process, lock state and clock (ADR 0002). |
| Agent write receipts, access records | No | They are durable records of what this Mac's Broker did. Receipts make retries idempotent there; syncing access records would upload a timeline of agent activity. |
| Agent access policy, Use Allow from other Macs, App preferences, client configurations, expiry reminders | No | Each bounds or configures one Mac; a relaxed setting would widen access on another. |
| Device identity, paired iPhones and approvers | No | Each Mac pairs its own approvers (ADR 0014). |

**Use Allow from other Macs.** Each Mac has this setting, on by default. Setting Allow still needs system authentication on the Mac where the person sets it.

- **On.** This Mac's permission is the synced one. A change made on another member to a value, delivery mapping or usage instructions keeps Allow, as it would on the Mac where it was made.
- **Off.** This Mac keeps its own Allow and Ask every time, and ignores synced Allow. Hidden still applies both ways: a Hide from another member applies here, and a Hide made here applies everywhere. A credential that arrives is Ask every time, or Hidden. Any remote version this Mac applies to a credential turns its Allow for that credential into Ask every time, including after a hide and an unhide while it slept.
- **What a Mac with the setting off publishes.** Its versions carry forward the synced permission they replace. A Hide made there publishes Hidden, and a credential created or unhidden there publishes Ask every time, so its own Allow never reaches another Mac.
- **Changing it.** Turning it on can widen access, so it needs system authentication on that Mac, which then adopts the synced permissions. Turning it off keeps the current permissions as this Mac's own.

**Mappings that change how a process starts.** A delivery mapping may not target an environment name that changes how a process loads code or starts, such as the `DYLD_*` and `LD_*` families, `NODE_OPTIONS`, `BASH_ENV`, `ENV`, `ZDOTDIR`, `PROMPT_COMMAND`, `PYTHONSTARTUP`, `PYTHONPATH`, `PERL5OPT`, `PERL5LIB`, `RUBYOPT`, `RUBYLIB`, `JAVA_TOOL_OPTIONS`, `_JAVA_OPTIONS`, `GIT_SSH_COMMAND`, `GIT_EXEC_PATH`, `SSH_ASKPASS` and `PATH`. The implementation specification fixes the list.

- A receiving Mac refuses a synced version with such a mapping, as it refuses any invalid content (Receiving a version, step 3).
- Creating or editing a credential rejects such a mapping on every Mac, so no Mac publishes one. A credential that already has one is not uploaded until the person changes it, and the join plan lists it.
- This is product-wide hardening, with or without sync. It is also partial (What is accepted).

### Keys

- **Library key.** 256 random bits for each **key epoch**. A content key derived from the epoch key seals items and heads.
- **Membership key.** 256 random bits, fixed for the life of the library. A **membership record key** derived from it seals membership statements and the tip, which keeps them from Apple; their authority comes from their signatures. Former members keep the membership key, so they can read later statements: who joins and who leaves, never content.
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
| `SyncMember` (membership statements and the tip) | the membership record key; statements are also signed, the tip is not | every member and former member |
| Envelopes, beside statements | the recipient's Secure Enclave keys | that Mac only |
| Recovery envelopes | the recovery key's recipient keys | whoever holds the recovery key |

This covers three cases:

- **A Mac that joins after rotations.** It finds its envelope in its Add record by the transcript tag. The envelope holds the membership key and every epoch key still in use. The Mac then follows the membership chain from Found to its Add.
- **A member that missed two rotations.** Each rotation carried an envelope for it, so it opens the newest one directly.
- **A departed Mac.** It reads its own removal with the membership key.

### Membership

Membership is a **chain** of signed statements, and **one rule governs it:**

> A statement is valid only if it names the digest of the statement before it, and its signer is a member of the set that the chain produces up to that point.

**Found** is the base case: the only statement with no predecessor, signed by the founder's approval keys. A Mac trusts it because the Add that admitted that Mac, verified with the card of the member it paired with, commits to the chain back to Found.

Each statement is saved under a record name derived from its own digest, so two children of one statement both stay visible. A separate **tip** record names the latest statement. The tip is sealed under the membership record key but not signed: it only serializes appends and points at the latest statement, which carries its own signatures. Anyone who holds the membership key, a departed Mac or a recovery-key holder included, can rewrite it; it validates nothing, so that only delays appends or makes a merge or restore preview repeat. An appender first stores the exact signed bytes locally. It then saves the tip, under CloudKit's change tag, together with the statement and any recovery envelope, in one batch with `atomicByZone: true`, and retries that same batch until it succeeds or finds the tip moved; a tip already naming its statement means it succeeded. If the tip moved, the appender reads the new tip and appends again if its change still makes sense. A tip that names no known statement is ignored. A Mac that finds a statement it applied missing saves it again.

Appending again signs a replacement on the new predecessor, with every derived field recomputed and nothing the person chose changed. For an approval-signed statement, the system authentication the person gave covers such replacements until the flow ends, when its sheet closes, the management session ends or the App quits, or, for a cancelled join's one Leave, for the 24 hours of its consent; a changed choice, or a later replacement, needs fresh authentication. The Rotate for a pending Leave, signed with message keys, needs none ([Membership statements](../specs/credential-sync.md#membership-statements)).

| Statement | Signed with | Effect |
|---|---|---|
| Found | the founder's approval keys | creates the library ID, epoch 1 and the founder's membership, with its envelope |
| Add | the adding member's approval keys, in the management session after fresh system authentication | admits one Mac, with an envelope for the current epoch keys |
| Remove | message keys, plus the remover's approval keys when it replaces the recovery key | removes a current member, named by its Add or Found; rotates the key; lists the departed Mac's eligible versions it applied (see Departed entries); can clear or replace the recovery key (see Recovery from iCloud) |
| Leave | the departing Mac's approval keys, after system authentication there | removes its signer and names its final head; stays pending until a Rotate lists it (see Pending Leaves) |
| Rotate | message keys | a new epoch, with an envelope for each current member; lists the pending Leaves and their departed entries |
| Recovery | a member's approval keys, in the management session after fresh system authentication | sets, replaces or removes the recovery key; a replacement or removal also rotates (see Recovery from iCloud) |

Add, Leave and Recovery carry approval-key signatures under ADR 0013's invariant: an Add hands over the library, a Recovery hands it to whoever holds the key, and a Leave decides how the person is told about it. One authorization outlasts its flow: a joining Mac's authenticated Cancel authorizes one Leave for 24 hours, signed without a prompt whenever its Add is found (see Joining a Mac, steps 6 and 8).

**Departed entries.** A Remove or Rotate lists, by digest, the versions each departing admission wrote that its signer applied and that were eligible just before the departure. The Rotate that lists a Leave also lists every version the leaver's final head names that its signer verified as eligible, whether applied, kept as a conflict side or held as a name collision. The 8 MiB statement body holds about 104,000 entries ([Membership statements](../specs/credential-sync.md#membership-statements)); any beyond that are left out in sort order, and count, for a Rotate, as versions no Rotate lists, and, for a Remove, as not eligible (Receiving a version, step 3).

**Pending Leaves.** A Leave is pending until a Rotate lists it. Every member that applies a Leave appends that Rotate once it has processed every version the leaver's final head names, or 10 minutes after a complete fetch if the head or any of those versions is still missing or cannot be processed; the tip lets one succeed. Until then only another Leave or that Rotate is valid, so Adds, Removes, Recovery statements and content sends wait briefly, and none can skip clearing a key the leaver set.

What the rule implies:

- **A departed Mac** (removed or left) can append nothing after its departure, in any delivery order. On a Mac that has applied its departure, it cannot enroll, remove or rotate.
- **Macs a departed Mac enrolled earlier** stay members (decision 6). The removal screen names them as "added by" and says whether the departing Mac set the recovery key; each has its own **Remove…** in the members' list.
- **Removal is final.** A Remove or Leave names the Add or Found that it cancels. That Mac returns only through a new pairing and a new Add.
- **Concurrent changes.** Two removals that race are serialized by the tip: the second is invalid if its signer was the target of the first. Two Adds are serialized the same way, so on one chain the eighth member is a hard limit.
- **Forks.** A departed Mac that is still signed in can save a statement against an earlier point, where it was still a member. That makes a second child of a statement: a **fork**.
  - **Freeze.** On a fork, or on a head whose digest at some chain position differs from this Mac's digest there, even a head that is behind, the Mac freezes and shows each branch and who signed it. A frozen Mac holds other content in both directions. It still applies verified restrictions and Removes on the branch it follows, treats synced Allow as Ask every time, and can still send Remove, Rotate and restrictions. It resumes by itself if the evidence later fits its chain; a fork needs the person. A record that does not open or verify never freezes a Mac (see Repair).
  - **Choosing a branch.** The person chooses a branch on that Mac, comparing the Devices lists on their Macs and the recovery-key changes that the chooser shows for each branch. The Mac records the chosen branch's digest. It then ignores later statements on the rejected branch, and statements signed by Macs that the chosen branch removed. Before content sends resume, a member of the chosen branch rotates to a fresh epoch sealed only to that branch's members. A Mac that joins later follows the branch of its Add.
  - **What cannot be undone.** Keys already released on the other branch cannot be recalled, and the eight-member limit applies to each branch separately.
  - **Deleting the real statement.** A departed Mac that also deletes the real statement leads a member that has not yet fetched its departure onto its own branch. There it can enroll and remove. This lasts until a member saves the statement again or the person compares the Devices lists (What is accepted).

**Sending.**

- A member fetches, and follows the chain, before it sends.
- It sends only under the epoch of the latest rotation in its chain, and only if no Remove or Leave follows that rotation.
- It also stops when verified evidence shows a chain position or an epoch beyond its own: a statement or another member's head. It resumes once it has fetched and applied up to that point. If it cannot get there, it freezes as for a fork, and shows that it may have been removed or that changes are being withheld.

**Visibility.** Every member, the enroller included, lists the members, who added each and when, and which Mac last set the recovery key. A notice about a new member or a changed recovery key stays until the person dismisses it. Heads carry each member's chain position and the digest there. The spec says which members show as [not updated yet](../specs/credential-sync.md#mac-app-and-copy); a digest that differs from this Mac's at the same position is a fork.

### Joining a Mac

The joining Mac must be in no library. Both Macs need macOS 26, a Secure Enclave and the same Apple Account, and the person needs both Macs at hand. No camera is needed (decision 5).

1. **The member starts.** In the management session: Settings → Devices → **Add a Mac to Sync…**. The member starts ADR 0015's pairing as initiator, for its library ID, or for a new one if this founds the library. The sheet has **Copy Link**.
2. **The joining Mac takes the link.** In Settings → Devices → **Join a Synced Library…**, the person pastes the link.
3. **Pairing.** The exchange is ADR 0015's, with a Mac as responder and a transcript label for sync enrollment. The library ID is bound into the transcript.
4. **First code: the member checks the joining Mac.** The joining Mac shows a six-digit code, and the person types it on the member. The member then asks for system authentication. Its confirmation says that the named Mac will be able to read every credential in the library, and that removing it later cannot take this back.
5. **Second code: the joining Mac checks the member.** The member shows a second code, derived from the same transcript with another label, and the person types it on the joining Mac. Until it matches, the joining Mac makes no approval-key signature and uploads no library material. Neither side can steer either code (ADR 0013), so a substituted link leads the joining Mac to a Mac whose code the person never sees. The joining Mac then confirms with system authentication.
6. **The library is released.** Once the member holds that verified confirmation, it appends the Add, with its own head counter and, beside it, the transcript-bound envelope. A founder first appends Found. After the Add, the member uploads what CloudKit does not have yet, for a founder every credential, and then saves the head that the Add names, so that the joining Mac sees the whole library in it. **The member's confirmation in step 4 is what releases the library.** If the chain moved in the meantime, the member checks the limit again and either appends again or tells the person. Neither Mac adds a paired-device entry.
   - From the joining Mac's confirmation on, each Mac keeps a durable enrollment state across relaunches. After a relaunch, the member resumes appending in the management session, and only after fresh system authentication while the Found or the Add is not on the chain.
   - Both Macs compute the same **deadline**: the link's expiry plus 24 hours. The member starts no Add in the deadline's last hour, and neither Mac ends its state until CloudKit has said, after the deadline, that no Add is on the chain: by a complete scan, or because there is no zone. No Add is signed after the deadline. A joining Mac that finds its Add late goes on to its merge plan, or, if it had cancelled, leaves under the consent of that Cancel; once that is over, it offers the merge and Cancel again, with authentication, and a member can remove it ([Enrollment pairing](../specs/credential-sync.md#enrollment-pairing)).
7. **The joining Mac plans its merge.** It fetches the zone for the bound library ID, finds its envelope by the transcript tag and opens it. With the membership key it follows the chain from Found to its Add, and checks that the Add is signed by the member it paired with and covers that envelope. It then checks items against a head from that member with at least the Add's counter. If that member has gone since, its final head counts, or else a head that any member wrote after the Add; with no other member left, the library is planned as it is. It writes nothing yet, and plans the merge of its own credentials:
   - a credential whose name is free is added to the library;
   - a credential identical in content by ADR 0012's rule is linked to the library's record;
   - where linked copies differ in permission, recycle state, expiry or group, the plan lists the difference. The more restrictive permission and the earlier expiry apply, and the library's recycle state and group: a deletion on one Mac is no decision about a library that this Mac was not in;
   - a different credential under a taken name is renamed with the joining Mac's name as a suffix;
   - a recycled credential that is identical to one of the library's gives way to it. Any other is uploaded as recycled, and keeps its local recycle time;
   - a former member, which keeps its record-name mapping, marks each credential whose record now holds a tombstone, and adds it as recycled.

   Nothing is skipped and nothing is overwritten.
8. **The person confirms the plan, with system authentication.** Only then are the library's credentials written to this Mac, and **this confirmation is what releases the joining Mac's credentials.**
   - The plan shows Use Allow from other Macs, which starts on, so that the library's Allow applies here and this Mac's Allow on the others. Its text says that a synced Allow lets a program an agent chooses use the credential without a prompt. The person can turn it off before confirming.
   - An unconfirmed plan waits across launches, with no deadline. At commit, the joining Mac rechecks its local library, the reviewed remote inventory and the membership, and asks again if anything changed.
   - **Cancel**, with system authentication, publishes a Leave and deletes the joining Mac's local envelopes. Cancel records the authorization for that one Leave for 24 hours, so that it can wait for the Add, for a connection and for a relaunch without another prompt. While no Add was found, the person can join or found a library again: CloudKit is asked first, and an Add that is there after all is left first. The joining Mac keeps its own library exactly as it was; if the Leave cannot be published, it says that a member must remove it.

### Records and transport

- **Layout.** One custom zone per library, `library_<library ID>`, in the existing container's private database.
  - Three record types: `SyncItem` (one per credential and one per group), `SyncMember` (statements with their envelopes, the tip and recovery envelopes) and `SyncHead` (one per member).
  - Item and head names are random 16-byte IDs, never derived from a credential's name or ID. Each Mac maps item names to its own credential IDs. Each member's Add or Found names its head record, and a Mac uses a departed member's head only as the final head its Leave names (Receiving a version, step 3), never to freeze or to retire an epoch.
  - The record types go into `CloudKit/schema.ckdb`, and into Development before Production (#290).
  - Each Mac creates its CloudKit sync engine only once it founds or joins a library.
- **Sealing.** The plaintext fields are only a format version and an epoch. Everything else is in an AES-256-GCM sealed body, with a random nonce, whose additional data binds the library ID, record type, record name and epoch.
  - Items are padded to the next power of two, at least 4 KiB.
  - A credential can hold 5 MiB, but CloudKit allows 1 MB per record outside assets ([limits](https://developer.apple.com/library/archive/documentation/DataManagement/Conceptual/CloudKitWebServicesReference/PropertyMetrics.html)). Above 900 KB the ciphertext of an item or a head goes into a `CKAsset`, which holds only ciphertext and is deleted locally after the save.
- **Items.** An item's signed inner part holds:
  - a header: library ID, record name, kind, version vector, writer, the writer's admission (the digest of its Add or Found) and the epoch the version was first written under;
  - the content: ADR 0012's snapshot credential object, permission included, or a group name with a present flag;
  - the writer's two message signatures.

  Each version is complete, signed and valid on its own; there are no multi-record batches. The content is validated as creation is, and the format follows ADR 0012's version policy. A Mac never writes a record whose current version has a format newer than it can read. CloudKit sees which device saved a record, but not who originally signed the version inside it.
- **Versions.** CloudKit keeps one current record per name, so a receiver may never see intermediate versions.
  - Each Mac numbers its writes with one counter. A version's vector holds, for each Mac that wrote the record, the number of that Mac's latest write to it.
  - Compared with this Mac's newest version of that record, sent or not, an arriving version is applied if it dominates, ignored if it is dominated or equal with the same digest, and treated as a conflict if it is concurrent, or equal with another digest.

  Without an unsent local change, this means "apply any authorized version that is newer", and missing intermediate versions do no harm. The rule also catches a version that overwrote a saved one on a server that ignored the change tag.
- **Counters after a restore.** Each Mac keeps its writer counter's high-water mark in a keychain item. After launch it assigns no counter until a fetch has completed, then numbers above both that mark and the highest entry of its own in any fetched vector or head. A restore of the whole Mac, keychain included, therefore shows at the first fetch, unless CloudKit withholds the Mac's later versions. An unsent write lost to a database-only restore is gone.
- **Repair.** When a Mac finds a record missing, or dominated by a version it holds, it saves its own version again, at most once per record per hour. It never repairs with a held version. A record that does not open or verify is set aside and shown as possible tampering in the Devices section. It never freezes the Mac, because a departed member's record under a retired epoch is a normal case. If the cause stays unknown, the person can tell the Mac to ignore that record, which is then repaired like a missing one.
- **Tombstones.** Permanent deletion saves a final version with no content, and members never delete library records.
  - Every remote tombstone first moves the credential into this Mac's Recycle Bin. The 30 days protect the last copy this Mac holds, and the deletion marker is kept even when it holds none. The Mac deletes the copy 30 days after it applied the recycle, never counting from the originating deleted time (decision 8). Every automatic purge uses that local time; today's purge reads the originating deleted time.
  - Restoring a credential whose record already holds a tombstone re-creates it as a new record.
- **Heads.** Each member keeps one `SyncHead`, rewritten at most once a minute. It holds:
  - the member's head counter, epoch and chain position;
  - the record name, vector and digest of its newest version of each record that CloudKit has confirmed saved;
  - its open conflict branches.

  A leaving Mac saves a **final head** once its sends are confirmed, or once the person chooses to leave without them, and its Leave names it. A head whose counter is not above the last one seen from that member is ignored. A listed version counts as present when this Mac's version dominates it, or equals it with the same digest. If one is still missing 10 minutes after a fetch, the Mac says that changes from that member have not arrived, and treats nothing as deleted.
- **Delivery.** Sync is not latency-critical, and push is only a hint (#281).
  - A Mac fetches at launch, wake and screen unlock, when the management window opens, on a push, before every send, and every 5 minutes while it runs. It sends a local change at once.
  - The engine is CKSyncEngine, with automatic sync off; the App calls `fetchChanges` and `sendChanges` itself (decision 11).
  - The delegate's `nextFetchChangesOptions` limits fetches to the library zone. An operation group asks for ADR 0015's user-initiated quality of service, with its 30 s request timeout. CloudKit ignores the resource timeout while a large asset uploads (T1), so the App cancels a call that has run for 600 s and tries again later (longer only for a fetch that made no progress).
  - The engine's state serialization arrives as a separate `stateUpdate` event, and is saved only after every change it covers has been applied, or staged as ciphertext, in the vault.
  - When ADR 0015's device-state gate closes, the App cancels the engine's operations. Apple allows a cancelled operation to complete anyway, so every completion is checked against the originating account, library and gate generation before it stages, applies, saves engine state or marks a send done; a stale completion is dropped and fetched again.
  - On an account change the engine clears its pending changes. The outbound queue in the sync tables remains the source, and is queued again after sign-in.
  - The Devices section shows the last successful sync and the number of changes waiting to be sent.
- **Account, quota and zone loss.**
  - A Mac binds the library to the iCloud user record it joined with. A signed-out or different account stops sync and keeps the local library.
  - A quota error stops uploads and is shown.
  - If the zone disappears, members stop. Publishing again founds a new library: a new ID, fresh keys, and the republishing Mac as the only member, which the other Macs join again by pairing.

### Receiving a version

1. **Follow the chain first.** Before applying or repairing anything from a fetch, process every new statement and check every named head's chain position. On a fork or a mismatched head, freeze (see Forks).
2. **Open the item.** A record that does not open is set aside (see Repair).
3. **Check eligibility, signatures and order.** The header must name this library and the writer's admission. Each admission has an **epoch range**, from the newest epoch at its Found or Add to the newest epoch before it ended, or to the newest while it is current; ranges come from the chain alone, so every Mac computes the same ones. A version is eligible when its first epoch lies in its writer's range and is not after the epoch that wraps it, and one of these holds:
   - that admission is current;
   - it is an exact signed version, matched by digest, in the departed entries of the Remove that ended that admission or of the Rotate that lists its Leave;
   - the admission ended with a Leave, and the final head that Leave names lists that version. These versions apply without asking the person, so a Mac's last edits before Leave Sync are not held.

   A leaver's version that its final head does not name waits for the Rotate, and is held if no member is left to append one. A Mac that cannot open the final head, such as one that joined after the leaver's epoch retired, holds any of the leaver's versions that no Rotate lists. Every other version whose admission has ended is **held** for the person to keep or discard, and an exclusion is final ([Admissions, epochs and eligibility](../specs/credential-sync.md#admissions-epochs-and-eligibility)). Departure is judged against the admission, so a Mac that joins again under the same keys cannot revive versions held after its earlier removal. If this Mac had already applied such a version, it is withdrawn from Broker use when the Remove, or the Rotate that lists the Leave, arrives: that credential counts as Hidden on this Mac until the person decides.

   Keep and Discard need the management session and fresh system authentication. With one authentication the person can decide several held versions they have seen. Keeping a held credential publishes its content again as this Mac's own, with a vector that covers the held one. Discarding it publishes this Mac's newest eligible version of the record with a covering vector, or, if there is none, a tombstone, which every Mac holding a copy keeps in its Recycle Bin for 30 days; Discard never re-signs withdrawn content. Either choice replaces the departed Mac's version on every Mac, so one Mac decides for all; two Macs that decide at once publish concurrent versions, which meet as an ordinary conflict. Any eligible version that covers a held one closes that hold, whatever the arrival order. Held groups and branches differ only as [Holds](../specs/credential-sync.md#5-conflicts-collisions-and-holds) defines: a group is decided automatically, and a branch resolves as a conflict.

   The hold protects exact signed versions only. If a survivor edits a credential after applying such a version, the edit carries that content forward under the survivor's signature. That is accepted, and provenance is not tracked.

   A departed Mac could read every version first written under an epoch at or below the end of its range, including versions written before it joined, which its Add envelope opened. Such a version goes on Credentials to Change, whatever epoch now wraps it. Finally, verify both signatures with the writer's card, validate the content as creation does, mapping denylist included, and compare vectors.
4. **Restrictions apply at once.** A verified version that dominates this Mac's version, or conflicts with it, can hide or recycle a credential this Mac knows, turn its synced Allow into Ask every time, or shorten its expiry. That restriction applies at once, under the local access gate, even when a conflict or a name collision keeps the rest of its content from applying. Dominated versions are ignored.
5. **Apply the version rule.** A version that applies goes through the Vault's management change path in one transaction under the local vault key. That transaction also commits this Mac's permission (see Use Allow from other Macs). Name collisions are evaluated after the whole fetch has been applied, and a held arrival is retried when its name becomes free. Plaintext exists only in memory.
6. **Revalidate** as a local management change does (ADR 0002): cancel the credential's pending requests, remove it from timed allowances, stop prepared runs that have not passed the final launch check, and clean up delivered temporary files. Then fire the catalog-change notification.

Each Mac keeps a bounded local list of the remote changes it applied: which Mac, which credential, what kind of change, and when. The list marks permission changes, restores, expiry changes and deletions.

### Conflicts

While a conflict is open, the restrictions in step 4 hold, and everything else stays as this Mac had it. Nothing else is applied automatically, except where this section says so.

- **Concurrent edits.** The Mac that holds its own conflicting version saves it as a **branch**: a new `SyncItem` linked to the original record. Every member then shows the same conflict.
  - The choices are **Keep This Mac's**, **Keep the Other's** and **Keep Both**; with Keep Both, the other version becomes `<name> (from <Mac>)`. Values are masked, and revealing one needs system authentication.
  - Resolving needs the management session and system authentication. The resolution's vector dominates both tips, and it names both tip digests. It then tombstones the branch. On a Mac with Use Allow from other Macs off, applying the resolution resets Allow, as any remote version does, and so does choosing **Keep the Other's** there.
  - Versions are identical when every synced field matches except the created and updated times: name, payload kind, components (names, values, filenames, delivery mappings and masked flags), usage instructions, private notes, group, expiry, permission and recycle state ([Items](../specs/credential-sync.md#items-syncitem)). Payload kind and masked flags count, although ADR 0012's backup rule ignores them. Identical versions are not a conflict. Other differences go through decision 4, and fields are never merged.
- **Permission only.** Concurrent versions that differ only in permission resolve automatically to the more restrictive one: Hidden, then Ask every time, then Allow. The Mac that holds its own conflicting version saves that resolution instead of a branch.
- **Delete versus edit.** Recycling and restoring are versions, so they conflict like edits. Against a tombstone, the person can keep the edit, which re-creates it as a new record, or accept the deletion.
- **Name collisions.** When an arriving credential has the name of a different credential, this Mac keeps its own, and holds the arrival out of its library and its catalog. A Mac that has neither takes the one with the lower record name. The person renames one, keeps both under different names, or keeps one.
- **Groups.** Concurrent versions of a group resolve automatically, to the version that keeps the group. Two groups with the same name collapse into one, because groups confer no authority. A group received from another Mac is shown to agents only once it has a visible member, so partial delivery never exposes a group whose only members are Hidden.

### Removal, leaving and loss

- **Remove.** Any member can remove another, in the management session and with system authentication.
  - The Remove rotates the key. It also lists the departed Mac's versions that the remover applied and that were eligible (see Departed entries under Membership).
  - The person is asked whether that Mac is lost or out of their control. **Yes** puts every credential it could read on **Credentials to Change**. **No** (the Mac was replaced or reset) adds one collapsed entry, which expands to the full list.
  - The screen says that versions the departed Mac wrote, and that the remover listed, stay in force: removal does not undo its edits.
- **Leave.** On the departing Mac, with system authentication, the person chooses **Leave Sync**. The Mac sends what is queued, or leaves without it if the person chooses so after a send that could not be confirmed, saves its final head and appends a Leave that names it. The other members add an entry that asks the same "lost or out of control?" question as a Remove. Every member that applies the Leave appends the Rotate that lists it, once it has processed the versions the final head names or after 10 minutes (see Pending Leaves under Membership); the leaver's versions that head names apply without a prompt. If the leaver was the last member, no Rotate follows, and a recovery key it set stays set for a restore. Cancelling a join is a Leave.
  - Where sync cannot go on, for example because another Apple Account is signed in or the library is gone, it ends on this Mac only, with the same system authentication and without a Leave. The App then says that the old entry has to be removed on another Mac.
- **Local erase and identity reset.** An erase on a Mac whose sync runs tries to publish a Leave for at most 10 seconds, then proceeds without waiting, as ADR 0013 requires. It deletes the envelopes, sync tables and engine state with the rest of the library. A reset stops sync and keeps the local credentials. It tries no Leave, because it is offered only when the old identity cannot sign one, and says that another member must remove the old admission and that returning needs a fresh pairing. A Mac that was reset, or erased without its Leave getting through, stays a member until it is removed from another member.
- **Re-encryption.** After a rotation, the rotating Mac re-encrypts every item from its own stored signed bytes, never from what CloudKit holds at that moment. Other members re-encrypt only versions they hold that it lacks and that are eligible (Receiving a version, step 3). The inner bytes stay the same, header included, so the signatures, the admission and the original epoch stay intact.
- **Protection is per member.** A member stops exposing its new writes only once it holds the new epoch.
  - Until then, the departed Mac can read what that member writes. Fetching before each send, and stopping on evidence of a newer epoch, shorten this to the time until the member's next successful fetch.
  - If CloudKit withholds all such evidence from a member, that member stays exposed with no time bound (decision 7).
  - The members' list shows which members have not followed the removal yet, from their heads.
- **Exposure by epoch.** A former member can decrypt every ciphertext sealed under an epoch it held, including versions it never fetched while it was a member, for as long as that ciphertext exists anywhere. Likewise, a new member can read the ciphertext from before it joined, under the keys it receives. Removal retracts and erases nothing, and the docs say so.
- **Credentials to Change.** The list holds the **known** exposures: each component that this Mac knows the departed Mac could read, judged by the departed Mac's epoch range: every version first written under an epoch at or below the end of that range, not by the epoch that now wraps it (Receiving a version, step 3). A value the departed Mac read and that was overwritten before this Mac saw it may be missing from the list.
  - Each entry shows "replacement saved" once a version first written under a later epoch changes the value.
  - It clears only when the person marks the old value as revoked at its service, which the App cannot observe.
  - The list forces nothing.
  - While the departed Mac is a member again, its earlier departure is not listed and nobody is asked about it, unless it was lost. If it departs again, the answer about that departure counts for the earlier ones without one.
- **The removed Mac.** Once it learns of its removal, it stops syncing, keeps its library, and shows which Mac removed it, with **Erase Local Data** (decision 10).
- **A lost Mac.** The person removes it from any other member. Until each member has switched epochs, a lost Mac that runs online keeps reading their changes, even with its screen locked.
- **The only other Mac lost.** The remaining Mac removes it and rotates to a library of one member. It keeps the whole library locally.
- **No member left.** Only the recovery key, and former members under the epochs they held, can open the CloudKit data. Without a recovery key, the App says during setup and before a Mac becomes the last member that a backup file is the recovery path (decision 9).
- **Stopping sync for everyone.** **Delete Synced Library from iCloud** needs a separate confirmation and system authentication. It deletes the zone and leaves every local library in place.

### Recovery from iCloud

A **recovery key** restores the library when no member Mac is left (decision 9). It is a recipient, not a member: it can read, and it never signs, writes, enrolls or removes.

- **Creating it.** When a library is founded, the App offers to create one; later, any member can, in Settings with system authentication. The App generates a new secret in ADR 0012's recovery-key format, separate from any backup key, and shows it once, to print or keep in a password manager. Skipping is allowed. Ask Key never stores the secret, and never offers to put it in iCloud Keychain, which would reduce the library's protection to the Apple Account's.
- **Keys.** HKDF derives a P-256 and an ML-KEM-768 private key from the secret, matching a Mac's recipient keys. They are software keys, held only in memory while the App creates the key or restores. The library stores only the public keys, in a Recovery statement. The 128-bit secret is NIST category 1, quantum-safe in practice and short enough to type; it caps the recovery path below ML-KEM-768's category 3.
- **Anchor.** The statement that sets the recovery key also carries a MAC, under a key derived from the secret, over the library ID, the Found digest and the statement itself up to the MAC: its type, position, predecessor, signer and body, public keys included. Only the holder of the secret can make it, and it guarantees only the transition it binds and that transition's signer: no other Mac can copy it into a sibling statement, but that signer can sign a second statement with the same anchor and other envelopes, and a restore that finds two anchored siblings shows both. A restore can therefore trust the chain up to that statement without any device; the key format is unchanged ([Recovery key](../specs/credential-sync.md#recovery-key)).
- **Envelopes.** While a recovery key is set, that statement and every later Rotate and Remove issue a recovery envelope: ADR 0015's hybrid sealing to the public keys, holding the membership key and every epoch key in use. Any member can keep it current without the secret; a statement that rotates without issuing one, while the key stays set, is invalid. A recovery envelope is its own record, whose digest the issuing statement signs, so deleting it breaks no signature. Members keep the current envelope's bytes and save them again when missing, and the Devices section shows whether it is present.
- **Removal clears a key the departed Mac set.** The Mac that set the current key is the signer of the statement that set it: a Recovery that sets or replaces the key, or a Remove that replaces it. That Mac's Remove, or the Rotate that lists its Leave, clears the key in the same statement and cannot replace it, and the remaining Macs offer a new one. When a run of Leaves leaves no member, no Rotate follows, so a key that any of those leavers set stays set, and a restore can use it. Any other Remove can also clear or replace a key whose custody the person suspects; a replacement adds the remover's approval-key signatures and a new anchor.
- **Replacing or removing it** appends a Recovery statement that rotates to a new epoch, and once the current recovery envelope is in iCloud, or no key is set, members delete every other one that the chain names, to whichever key it is sealed; these are the only library records a member deletes. Deletion retracts nothing: whoever holds the old key and a copy of its envelopes, which Apple may keep, still reads every epoch they open and later membership statements, as a departed Mac does.
- **Restoring.** On a Mac in no library, signed in to the same Apple Account, with macOS 26 and a Secure Enclave, the person chooses Settings → Devices → **Restore from iCloud…**, enters the recovery key and authenticates.
  - The App reads one library zone after another and stops at the first that the key opens, because a key is made for one library. The key counts only if its anchor verifies and the chain has not since cleared or replaced it; the App can say that it did only while an envelope sealed to this key is left. The preview shows the library's Macs and their last activity, and points to joining from one of them if any remains.
  - The App follows that chain from Found through the anchor, then as a member would, and shows any second child after the anchor for the person to choose. It verifies every version (Receiving a version, steps 1 to 3), final Leave heads included, so the versions the last member's final head names restore although no Rotate follows. It compares the items with the newest heads, and lists what is missing, conflict branches included, before the person confirms. Open conflicts restore as Keep Both. CloudKit can still withhold newer records and so restore an older state; no member is left to notice.
  - On confirmation the App closes agent access, builds the verified library beside the current one and swaps it in at one commit point. An interrupted restore leaves either the old library or the verified new one, and agent service opens only on the result. As ADR 0004 requires, credentials return to Ask every time, Hidden stays Hidden, read authentication is turned on, and stale grants and deliveries are invalidated.
  - The App then founds a new library from that content, with a new ID, fresh keys and the offer of a new recovery key. It never joins the old library. It offers to delete that one only if everything in it was restored, and only once the new library has it all and its recovery key is saved or was declined.
- **Not a backup.** Recovery restores only the latest state: a deletion or a bad edit propagates, apart from each Mac's 30-day Recycle Bin. Point-in-time history is out of scope.

### Threat model

| Who | Can | Cannot |
|---|---|---|
| Apple, or anyone controlling the person's Apple Account, including by running Ask Key on their own Mac under it | See what is listed under What CloudKit sees, including which device saved each record. Delete, insert, withhold, delay or replay records and pushes. | Read items, statements, envelopes or heads without a member's keys or the recovery key, or forge them without a member's keys. Enroll a Mac without both codes and authentication on both Macs. Make a Mac apply a version older than one it has applied. |
| A departed Mac (removed or left) | Read everything it received, and any ciphertext under the epochs it held, including what a member writes before switching. Read later statements. While still signed in, fork the chain at a point where it was a member, which freezes sync wherever the fork is seen. If it also deletes the real statement, lead a member that has not fetched its departure onto its branch, where it can enroll and remove, until a member saves the statement again. If it was a member after the recovery anchor, offer a restore its own branch, which the restore shows beside the real one. If it left, deliver later any version its final head names; a Mac that can still open that head applies it without a prompt. | Append a statement that a Mac which has applied its departure accepts. Have a version it wrote after the excluding rotation applied without the person's choice. Make a restore accept a library without the recovery anchor. Open anything under a later epoch, unless it knows the secret of a recovery key that another Mac set; it then reads every epoch that key's envelopes open, through retained copies even after the key is cleared or replaced. A key it set is cleared by its Remove, or by the Rotate that lists its Leave, and after the last member's Leave no later epoch exists. |
| A malicious member: a compromised Mac, or one enrolled by mistake, whatever its own Use Allow from other Macs setting | Read the whole library. Change, hide, unhide, restore, delete or corrupt any credential. On every Mac that uses Allow from other Macs, set Allow and change values, mappings and instructions under it, which agents there then use without a prompt. Run code on those Macs through a value the target treats as executable configuration, which the partial mapping denylist does not stop. Cancel pending requests and allowances for any credential it touches. Enroll or remove Macs, and set, replace or remove the recovery key, which every member shows and its removal clears. | Set Allow on a Mac with that setting off, or keep that Mac's Allow across a change it applies. Map a value to a denied environment name. Approve, grant an allowance, lift a pause or read access records on another Mac. |
| Someone with the recovery key and the CloudKit data, such as anyone controlling the Apple Account who obtains the key | Read the whole library without any device, and restore it on a Mac signed in to that account. With a replaced key and a copy of its envelopes, read the epochs that key opened. | Sign, enroll or remove anything, or write anything but the tip. |
| A thief with an unlocked, logged-in Mac | What they can do on that Mac today: use its Allow credentials through agents | Reveal values, change permissions, enroll a Mac, set the recovery key or resolve conflicts without the owner's system authentication |
| A thief with a locked or powered-off Mac | Nothing at rest, under FileVault and an unknown password. A running Mac with a locked screen keeps syncing until it is removed. | Read the library without the login password |
| An agent on one Mac | What that Mac's Broker allows. An agent write approved there syncs as the person's change. | Drive sync directly: sync adds no Broker operation, so none lists, joins, removes or resolves anything. Create Allow on another Mac. |

Limits:

- **Withholding.**
  - A Mac that sees no head listing a newer version can be held at the older one.
  - A fork is noticed when a Mac sees the other child or another member's head. If the real statement and every such sign are deleted or withheld, nothing is noticed until they return.
  - Withholding an Add together with every head that reveals it suppresses the notice on the Macs it is withheld from.
- **Rollback.** Rolling back a whole Mac, database and keychain, shows at its first fetch unless CloudKit also withholds. Rolling back its database alone remains the limit that SECURITY.md documents, and loses unsent writes.
- **Enrollment** rests on the person typing only the codes that Ask Key shows on the two Macs.
- **Post-quantum.** Envelopes use ADR 0015's hybrid sealing, and statements, items and heads carry its hybrid signatures; content is AES-256-GCM. ADR 0015's limits carry over.

### What CloudKit sees

CloudKit sees:

- the zone name, with its random library ID;
- record types and record names;
- creation and modification times, and the device that saved each record ([CloudKit record fields](https://developer.apple.com/library/archive/documentation/DataManagement/Conceptual/CloudKitWebServicesReference/Types.html): "the device where the change occurred");
- each record's format version, epoch and padded size;
- the envelope ciphertext beside each statement, with an Add's transcript tag, and the recovery envelopes.

From these, Apple can infer how many credentials, groups, tombstones, members and rotations a library has, how many envelopes each statement carries, whether a recovery key is set, and when changes happen. It cannot see names, values, instructions, notes, permissions, filenames or member cards. Approvals, allowances and agent reads upload nothing; a synced permission change uploads a version, as any edit does.

Under Standard Data Protection, Apple holds the keys for CloudKit fields. Even with Advanced Data Protection, some metadata, such as modification times, stays under Apple's keys ([iCloud data security overview](https://support.apple.com/en-us/102651)). This design assumes Apple reads every field.

### Approvals and the Broker

- Sync adds no Broker operation. The protocol, its version, the approval rules and timed allowances are unchanged. The Broker and helper never see a record or a key.
- A value leaves the vault only inside a sealed item. A decrypted record is never written to disk, logged or pushed.
- A remote change applies without local authentication, because the person authenticated it on the Mac where it was made, or approved the agent write there.
  - It goes through the local management path and revalidates the same way.
  - It never creates an approval or an allowance, never lifts a pause, and never changes the policy. It sets Allow only on a Mac that uses Allow from other Macs.
- An arriving credential enters the catalog with its synced permission on a Mac that uses Allow from other Macs, and as Ask every time or Hidden on one that does not.
- Remote approval is unchanged: each Mac sends its own requests to its own approvers.

### Amendments

#### ADR 0001

- **Sync tables.** A new migration, `askkey-0004-sync`, runs for every library and adds:
  - the record-name mapping, kept after this Mac leaves, and the applied vector and digest of each credential;
  - the signed inner bytes of applied versions, held arrivals, branches, statements this Mac appends, and the outbound queue;
  - local recycle times and deletion markers, the membership chain with any chosen branch digest, and this Mac's envelopes;
  - the last head counters, and the engine state.

  Every row that holds credential material is sealed (AES-GCM under the local vault key). Other rows are authenticated under it. The writer counter's high-water mark is a keychain item.
- **No downgrade.** Credential rows and the name index are unchanged. A build without the migration refuses the library with ADR 0001's unsupported-history message.
- **Permission.** The permission stored in a row is this Mac's permission under decision 2. Use Allow from other Macs is stored and authenticated like the agent access policy.
- **Mapping names.** Creating or editing a credential rejects the denied environment names (see Mappings that change how a process starts), with or without sync.
- **Names and background changes.** Name uniqueness becomes library-wide through the collision rule, enforced locally by the index. A library can now change in the background, through the exclusive-change gate.

#### ADR 0002

- **Remote management changes.** ADR 0002 keeps permission and group management, and permanent deletion, as authenticated App operations. Changes that arrive from another member satisfy that rule on the Mac where they were made. On this Mac they apply without authentication, and only through the rules above.
- **Allow.** Allow can now be set on another member Mac, with system authentication there, and applies on every Mac that uses Allow from other Macs. Turning that setting on needs system authentication. Allow can also end without the local person, through a remote change.
- **Background applies.** These take the exclusive-change gate briefly. An agent request that arrives meanwhile must wait for the apply, within a bound, and not fail with `agent_access_paused`.
- The protocol, approvals and timed allowances are otherwise unchanged.

#### ADR 0004

ADR 0012 left these requirements binding. They are met as follows.

- **Authenticated encryption before upload:** every item, head and statement is sealed and signed. The tip is sealed under the membership record key but not signed, because it only serializes appends and names a statement that carries its own signatures. Recovery envelope records are sealed to the recovery key and not signed; the statement that issues one signs its digest.
- **Independent high-entropy key material:** the keys are random and independent of every vault key. The recovery key is a separate secret that the App generates; no password exists.
- **No credential names in metadata:** zone names are random, and record names are random, derived from digests, or the fixed name `tip`.
- **A complete snapshot verified before replacement:** a joining Mac replaces nothing. It verifies the library against its enroller's head before it writes, and system authentication precedes its merge (ADR 0012). A restore from iCloud verifies the anchor, the chain and every version, and lists what the newest heads show missing, before it replaces the local library.
- **Partial publication and propagation order:** each version is a complete, verified credential that stands on its own. A change spanning several credentials, such as a group rename, appears record by record; groups confer no authority.
- **"Authenticated immutable generations and commit manifests, or an equally justified design":** signed versions with version vectors stand in for generations. A signed membership chain and per-member signed heads stand in for manifests.
- **Explicit human resolution of conflicting writers:** met for credentials. Groups and differences in permission alone resolve automatically, identical content collapses, and restrictions apply at once while the person decides.
- **Key rotation and retained material:** removal, leaving while another member remains, and replacing the recovery key rotate the key; old local envelopes are retired, and superseded recovery envelopes deleted; former members keep what they could read, and the docs say so. Deleting the synced library needs a separate confirmation.
- **Joining** keeps ADR 0012's amendment: it adds and never replaces, and leaves the read-authentication setting alone. It amends ADR 0012's "no import widens a permission": on a Mac that uses Allow from other Macs, an arrival brings its synced Allow, which the joining Mac's authenticated confirmation covers.
- **Restore from iCloud** replaces, so it meets ADR 0004's original rule: system authentication, a recoverable atomic replacement finished before agent service opens, read authentication turned on, and stale grants and deliveries invalidated. Credentials return to Ask every time with Hidden kept, as ADR 0012 amended that rule.
- **Backup and sync:** "no claim of multi-device sync follows from backup" stays, and its converse is added: sync, recovery included, is not point-in-time backup.

#### ADR 0013

- **The invariant.** The approval-key invariant governs trust between devices and approval authority, and applies to Found, Add, Leave and Recovery. Synced versions signed with message keys can unhide, restore or extend a credential on other Macs, and set Allow on Macs that use Allow from other Macs. That is accepted: the person authenticated these changes where they were made, and a Mac approval-key signature would prove no more, because that key has no per-use authentication.
- **Software keys.** The recovery key's recipient keys are software keys, held only in memory. They are not a device identity, and ADR 0013's rule against software device keys stands.
- **Trust.** A member trusts the cards that the membership chain admits, not only cards it paired with. The chain is a second source of trust, used only for sync.
- **Pairing two Macs.** Mac-to-Mac pairing exists for sync enrollment, which ADR 0013's decision 1 had deferred. It adds no paired-device entry. Its enrollment state outlives the pairing session (see ADR 0015 below).
- **Local erase and identity reset.** An erase now tries to publish a Leave for at most 10 seconds first, and still does not wait for the network beyond that. A reset tries none, keeps the local credentials and stops sync (see Removal, leaving and loss).

#### ADR 0015

- **Pairing.** It gains a Mac responder, a sync-enrollment transcript label with the library ID bound in, and the second code. A sync pairing session commits by appending the Add, not by writing the paired-device list. After the joining Mac's confirmation, both Macs keep a durable enrollment state across relaunches, which the enrollment deadline, the link's expiry plus 24 hours, ends unless the Add has been found; a joining Mac's authenticated Cancel authorizes one Leave for 24 hours (see Joining a Mac, steps 6 and 8, and Membership).
- **Envelopes.** They reuse its hybrid sealing, scoped to the library ID, for Macs and for the recovery key's recipient keys.
- **CloudKit gate.** Sync traffic through CKSyncEngine is exempt from the permit check at `CKDatabase.add`, because the engine submits its own operations. The App enforces the device-state gate at the delegate, by cancelling operations when the gate closes, and by checking every completion before it changes durable state. That last check is ADR 0015's durable-result rule.

### Documentation before release

The README and its translation:

- what sync does; that every Mac needs macOS 26 and the same Apple Account; and that adding a Mac takes both Macs and one code typed on each;
- what syncs and what stays on each Mac; that Allow applies on every Mac that uses Allow from other Macs, and that a Mac with this off keeps its own Allow, which any change from another Mac resets;
- that removing a Mac rotates the key, but that Mac keeps everything it received, and other Macs stay exposed until they switch, so the person should change and revoke those credentials;
- the optional recovery key: shown once, it opens the library with the iCloud data alone, and restoring founds a new library;
- that a very large credential, and a Hide of it, does not sync over a very slow connection;
- that sync is not backup, and that it uses iCloud storage; the iPhone never stores credentials.

SECURITY.md:

- the outbound network statement, and what CloudKit sees and never sees;
- the keys and signatures; the two codes and the authentication on both Macs; the membership chain; who can enroll; the notices;
- the per-member removal guarantee, exposure by epoch, and the known-exposure list;
- the limits on detecting withholding, forks and rollback, and what a malicious member or a departed Mac can do;
- the Allow rule, the per-Mac setting, and what any member can do through synced Allow; that the Broker is unchanged;
- what the recovery key opens, with the CloudKit data and without any device, and what a replaced key still opens.

The glossary, the feature inventory and the architecture guide change in the same release.

### Maintainer decisions

The maintainer decided these on 2026-12-11. The numbers are those of revision 4, which earlier review comments use.

1. **Library key or vault key.** A separate library key, sealed to each Mac and rotated on removal. Rejected: sharing and rotating the vault key, which rewrites every database on each rotation and lets any member forge another Mac's list, policy and erase journal tags.
2. **Permissions.** Allow, Ask every time and Hidden sync with the credential; each Mac's Use Allow from other Macs is on by default, and with it off the Mac keeps its own Allow and Ask, still applies Hidden everywhere, and resets its Allow on any remote change. Rejected: Allow kept on each Mac, and a prompt per credential on each Mac (see Rejected alternatives).
3. **Allow after remote content changes.** Folded into decision 2.
4. **Concurrent edits.** Ask the person, unless the content is identical. Rejected: merging changes to different fields, because values, components and mappings depend on each other.
5. **Pairing two Macs.** Two codes, one typed on each Mac, with the link pasted. Rejected: a QR code for the other Mac's camera, which is not how one uses a Mac; one code, which lets a substituted link enroll the joining Mac into an attacker's library.
6. **Enrollment.** Any member can enroll, and Macs it enrolled stay after it departs, listed "added by" on the removal screen. Rejected: enrollees leaving with their enroller, which can remove the person's own Macs, and one designated enroller, which stalls when that Mac is away.
7. **What removal promises.** Protection per member, helped by fetching before each send and stopping on evidence of a newer epoch. Rejected: holding every member's sends until all confirm, which delays honest members and still cannot reach a member that CloudKit keeps in the dark.
8. **Remote permanent deletion.** Each Mac keeps the credential in its Recycle Bin for 30 days from when it applied the recycle, which guards against a mistaken or clock-driven purge but not a compromised member. Rejected: deleting at once on every Mac.
9. **No member left.** An optional recovery key (see Recovery from iCloud), changing revision 4's recommendation. Rejected: no recovery from iCloud, with backup files as the only path.
10. **A Mac that learns it was removed.** It keeps its library and offers Erase Local Data. Rejected: erasing itself, which a thief avoids by keeping the Mac offline, and which would suggest that removal deletes data.
11. **CKSyncEngine.** CKSyncEngine with automatic sync off, accepting that a save already handed to CloudKit can complete after the gate closes. The real-Mac check comes before the implementation specification. Rejected as the default: a hand-rolled layer on the inbox transport, which becomes the fallback if the engine ignores the operation group or stalls.
    - *Ordering exception (A8, 2026-12-15):* the implementation specification was published while the real-Mac check (T1) runs; the transport contract (T9a) and every task that depends on it wait for T1's report.
    - *Confirmed on 2026-12-22, after T1:* the engine stays, and the fallback is dropped. With automatic sync off, the engine started no fetch or send of its own, failed after 30 s at 100% packet loss, kept atomic batches whole, and delivered a page again after a rebuild. It ignored the operation group's resource timeout during a large asset upload, but so did a plain CloudKit operation, so on that point the fallback would gain nothing. The App keeps a 600 s deadline of its own instead. The maintainer accepted the cost: below about 0.5 Mbit/s, a credential of the largest size (32 MiB sealed) never finishes uploading. That holds for every version of it except a deletion, so a Hide of such a credential does not reach the other Macs from that link either. Other credentials are not held up.

### Rejected alternatives

- **A prompt per credential on each Mac,** such as "This is Allow on MacBook. Allow here too?". The maintainer found it too many prompts.
- **Allow kept on each Mac, reset by comparing versions.** Revisions 2 to 4 did this, with an access generation for changes a Mac missed. It made the person set Allow on every Mac.
- **iCloud Keychain.** #269 excludes it. Apple's [`kSecAttrSynchronizable`](https://developer.apple.com/documentation/security/ksecattrsynchronizable) also forbids `SecAccess` lists and `ThisDeviceOnly`, and its updates and deletes change every copy. With it, no Mac can be removed or rekeyed alone.
- **iCloud Drive files.** This is the removed v0.1 path (ADR 0004): whole-file conflict copies, with visible names, sizes and times.
- **CloudKit encrypted fields as the protection.** [`encryptedValues`](https://developer.apple.com/documentation/cloudkit/ckrecord/encryptedvalues) are end-to-end only "when you enable Advanced Data Protection", under account keys.
- **A hand-rolled layer as the default.** [CKSyncEngine](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5) (macOS 14.0) offers pending-change state, change tokens, batching within the 250-records-per-request limit, and documented handling of transient errors. It leaves `serverRecordChanged` to the app, and offers `fetchChanges` and `sendChanges` because its own "sync schedule is indeterminate". The delegate scopes fetches with [`nextFetchChangesOptions`](https://developer.apple.com/documentation/cloudkit/cksyncenginedelegate-1q7g8/nextfetchchangesoptions(_:syncengine:)). Its costs are the permit exemption and a [database subscription](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5/configuration/subscriptionid) that also fires for the inboxes.
- **Membership as a set of statements, each naming the set it was issued against.** Revision 2 of this ADR tried it. It needed voiding rules, extensions and tie-breaks, and still let a departed Mac enroll. A chain needs one rule.
- **Multi-record batches.** A count cannot identify a member that a newer version superseded, and waiting for a batch delayed restrictions.
- **One counter per record.** It cannot tell a newer version from one that overwrote a saved version.
- **Sealing each record to every member.** About 1.2 KB more per member on every record, and a re-encryption of the library on each join.
- **A self-hosted server** is stage 6. Records authenticate themselves, so a relay can carry the same records later. **Syncing the database file** ties sync to the schema and makes conflicts whole-file.

### Checked on real devices

T1 ran on 2026-12-22, on one Mac with macOS 27: the engine in manual mode, its timeouts, its subscription, its atomic batches, the signing speed (a median of 14.5 ms for ML-DSA-65 in the Secure Enclave) and the asset size (32 MiB + 28 bytes). The acceptance (T18) ran on 2026-12-27, on two virtual Macs with macOS 26.6.2, with a notarized build and CloudKit's Production environment. The [specification](../specs/credential-sync.md) states what follows from both. T18 found:

- **macOS 26:** every flow of sync works there, and so does a full round trip with a recovery key.
- **Pushes** reach both members, but late. A joining Mac's engine saves the subscription again under the same ID, which takes nothing from the other Mac. The system's push connection delivered them only at its 15-minute keepalive, so the fetch every 5 minutes usually came first. Pushes stay hints.
- **Fetches:** after a 45-second loss of the network at 2 Mbit/s, the download went on by itself, and did not fetch finished assets again. That was a lost network, not a cancelled download. The engine brings a Mac's own saves back in its next fetch, assets included, which doubles their traffic.
- **Superseded versions** are skipped: after two saves of one record with a 3 MiB file, another Mac downloaded one version.
- **Size and cost:** founding with 1,000 credentials, and the other Mac's download, took about 40 seconds. Encrypting 1,014 records again after a departure took about 30. Five hours of fetches every 5 minutes on both Macs, with these in between, met no throttling. In half an hour without a change, each Mac made only these fetches, and one of the zone after a push.
- **A cancelled upload** may go on to its end before CloudKit returns: about 12 seconds for an asset of 8 MiB, to which a file of 3 MiB is padded, and a minute at 600 kbit/s. A cancelled call is given 10 seconds. Until it had returned, every other call was refused, a Leave among them, which then went through on the next try.
- **An idle connection:** a router or a proxy can drop the connection to CloudKit that the system keeps open, after about a minute without traffic. The next request on it failed after 6 seconds (`NSURLErrorNetworkConnectionLost`). Repeated at once, it goes through on a new connection. The App now does that, once, for fetches, reads and changes of zones, but never for a send; the specification lists the calls (*A lost connection*).
- **The Apple Account:** a Mac that was signed out of iCloud and kept its copies said that sync waits. After the sign-in it went on by itself, and both Macs had each other's changes of that time.
- **What CloudKit holds:** in the CloudKit Console, acting as the test account, zones have only random names, and records only random or derived ones, apart from the fixed name `tip`. Items and heads have a format version, an epoch and a sealed body. Membership records have the same, and some of them sealed envelopes; one that adds a Mac also has an enrollment tag. A library deleted from the App was gone.

### Not verified

- **The engine's quality of service:** the engine's operations carry the operation group's setting, but its effect cannot be observed.
- **Pushes:** whether writes to an inbox zone also fire the database subscription, and whether a push wakes the iPhone app.
- **A cancelled download:** whether it resumes an asset that it had fetched in part.
- **An expired change token:** how the engine reports it. It cannot be caused on purpose; tests cover the App's side.
- **CloudKit's history:** whether CloudKit keeps old record versions.

## Consequences

A person with several Macs types each credential, and sets its permission, once. A Mac that turns off Use Allow from other Macs decides its own Allow, and loses it whenever another Mac changes the credential. Values cross devices only as ciphertext between enrolled Macs, under keys that neither Apple nor the iPhone holds. An optional recovery key, kept by the person, opens the library from iCloud when no Mac is left; with the CloudKit data it needs no device.

Removing a Mac protects each remaining member's new writes only from the moment that member switches keys. Until then, and without any time bound if CloudKit withholds the rotation, the departed Mac can read what that member writes. It always keeps what it already received. The person has to change and revoke those credentials at their services; Credentials to Change lists the known ones.

The new trust boundary is that every member holds the whole library, and can set Allow on every Mac that uses Allow from other Macs. Two codes and authentication on both Macs guard enrollment, and a signed chain, the only path to membership, ends a Mac's authority on every Mac that has applied its departure. Sync needs macOS 26 on every Mac, a member at hand to add a Mac, and iCloud storage. Conflicts wait for the person, but restrictions apply at once. Sync is not backup.

Keys, sealing, the membership chain, enrollment, rotation, recovery and every path that applies a received version are `risk:security`, and are reviewed line by line. CI tests sync with software keys and an in-memory transport. CloudKit, CKSyncEngine and the Secure Enclave are verified on real Macs before release.
