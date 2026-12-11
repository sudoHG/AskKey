# ADR 0017: Credential sync between Macs

## Status

Proposed for stage 5 of the multi-device roadmap in [#269](https://github.com/sudoHG/AskKey/issues/269). Nothing here is implemented.

Once accepted, this ADR amends five earlier ADRs, as described under [Amendments](#amendments):

- [ADR 0001](0001-domain-storage-and-schema.md), storage and schema;
- [ADR 0002](0002-broker-and-approval-protocol.md), the Broker and approval protocol;
- [ADR 0004](0004-backup-removal-and-future-design.md), backup removal and the constraints on future sync;
- [ADR 0013](0013-device-identity-and-pairing.md), device identity and pairing;
- [ADR 0015](0015-post-quantum-device-protocol.md), the post-quantum device protocol.

It reuses the snapshot format of [ADR 0012](0012-encrypted-backup-export-and-import.md). It leaves remote approval ([ADR 0014](0014-remote-approval.md)) unchanged.

[Decisions for the maintainer](#decisions-for-the-maintainer) lists the open choices, each with a recommendation. The Decision sections assume the recommended options. Byte layouts, domain labels and test vectors are fixed in an implementation specification after those decisions, as [#282](https://github.com/sudoHG/AskKey/issues/282) did for ADR 0013.

## Context

The stage 5 line of #269 reads: "ADR amending ADR 0001 and ADR 0004: per-record encrypted sync, vault key wrapped per device, conflicts resolved by the user, device removal rotates the vault key and prompts credential rotation. README and SECURITY.md updated before release." Done-when item 3 reads: "Removing a device stops it from receiving future changes and rotates the vault key; the docs state that it keeps whatever it already received."

Today every Mac holds an independent library:

- **Storage.** One SQLite database. Each credential row holds its name, values, file bytes, filenames, usage instructions, private notes and group as AES-GCM ciphertext under the 256-bit vault key. An HMAC tag under a key derived from the vault key covers the whole row, including its permission. The vault key is an App-only item in the login keychain, and is not synchronizable. Keys derived from it also authenticate the paired-device list, the device key blobs, the agent access policy and the local erase journal (ADR 0001, ADR 0013).
- **State outside the row.** Timed allowances and pending approvals live in the Broker's memory. Access records are encrypted rows: at most 256, kept 90 days.
- **Deletion.** Deleting a credential sets its deleted time, which moves it to the Recycle Bin. A credential is purged 30 days after that time, or when the person chooses Delete Permanently.
- **Devices.** On macOS 26 and iOS 26, each device has Secure Enclave signing keys (ECDSA P-256 and ML-DSA-65) and recipient keys (P-256 and ML-KEM-768). Devices pair by QR code plus a code typed on the Mac. They exchange sealed messages through per-device inbox zones in the private database of `iCloud.com.sudohg.askkey` (ADR 0013, ADR 0015).

CloudKit facts measured on the maintainer's devices ([#281](https://github.com/sudoHG/AskKey/issues/281#issuecomment-6744230914), [#290](https://github.com/sudoHG/AskKey/issues/290#issuecomment-6869315778), ADR 0015):

- Pushes to a Mac app idling in the background were lost or late. A fetch of a known record took about 0.23 s.
- Re-saving a subscription lost about a minute of pushes. Production accepts a subscription only after it exists in Development.
- At the default quality of service, an operation once stalled the Mac's device traffic for 20 minutes.

ADR 0004 constrains any sync. ADR 0012 left its upload and sync requirements binding on later stages.

## Security model in brief

**What is protected.**

- Credential values and their metadata leave a Mac only as ciphertext, readable only by member Macs. The metadata is the name, usage instructions, notes, group and expiry.
- No change made on another Mac creates an Allow, an approval or a timed allowance.
- A remote change that could reactivate or redirect a credential turns this Mac's Allow back into Ask every time.
- No Mac applies a version older than one it has already applied.

**From whom.**

- Apple, as the operator of CloudKit and APNs, and anyone who controls the person's Apple Account. Such a party can delete, withhold or replay records, and can sign in to that account on a Mac of their own.
- The iPhone, which never joins sync.
- Agents on any Mac.
- A removed Mac, for changes made after each remaining member has switched to the new key.

**What is trusted.**

- Every member Mac holds the whole library.
- A Mac joins only after the person types one code on each of the two Macs and authenticates on both.
- macOS, the Secure Enclave and genuine Ask Key builds are trusted, as in ADR 0013 and ADR 0015.

**What is accepted.**

- **Removal.** A removed Mac keeps everything it received. It can also read anything sealed under a key it held, including a change that another member writes before that member switches to the new key. If CloudKit withholds the removal from that member, nothing bounds how long this lasts.
- **Withholding.** CloudKit can keep a Mac on stale data until another member's head reveals the gap. Apple sees counts, padded sizes, change times and which device saved each record.
- **Delay.** A restriction made on another Mac takes effect at the next fetch.
- **No recovery from iCloud.** Once no member remains, iCloud offers no way back. Backup files are the recovery path.

## Decision

### What syncs and what stays on each Mac

| Data | Syncs | Reason |
|---|---|---|
| Credential values: text, file bytes and filenames, components and delivery mappings | Yes | This is what sync is for. |
| Name, usage instructions, private notes, group, expiry | Yes | They are part of the credential. Agents choose by name, so names stay unique across the library. |
| The group list, including empty groups | Yes | Groups confer no authority (ADR 0001), so the list merges automatically. |
| Hidden | Yes, both ways (decision 2) | Hidden means agents must not see the credential, wherever they run. |
| Allow or Ask every time | No | An Allow on one Mac must not widen access on another. A credential that arrives is Ask every time, or Hidden. |
| Recycling, restoring and permanent deletion | Yes | A credential deleted on one Mac must leave every catalog. Each Mac keeps its own 30 days (decision 8). |
| Timed allowances, pending approvals, prepared runs, agent write receipts | No | They are Broker state, bound to this Mac's process, lock state and clock (ADR 0002). |
| Access records | No | Syncing them would upload a timeline of agent activity and let one Mac write another Mac's history. |
| Agent access policy, App preferences, client configurations, expiry reminders | No | Each bounds or configures one Mac; a relaxed setting would widen access on another. |
| Device identity, paired iPhones and approvers | No | Each Mac pairs its own approvers (ADR 0014). |

**Allow follows an access generation.** Each credential carries an **access generation** that syncs with it. The generation increases with every change that could reactivate or redirect the credential:

- unhiding it;
- restoring it from the Recycle Bin;
- a later expiry, or the removal of an expiry;
- a change to its delivery mappings, including added components (decision 3).

Each Mac stores its Allow together with the generation at which it was set. Allow applies only while the generation is unchanged. When a remote version raises the generation, this Mac's Allow becomes Ask every time. Because the generation only grows, the rule holds even for a Mac that slept through a hide and the unhide that followed it. A local change moves the stored generation along with it, so on the Mac where the person acted, Allow behaves as it does today.

On each Mac the effective permission is:

- Hidden, when the synced flag says Hidden;
- otherwise Allow, when this Mac set Allow at the current generation;
- otherwise Ask every time.

### Keys

- **Library key.** 256 random bits for each **key epoch**. An epoch is identified by its number and the digest of its rotation manifest. A content key derived from the epoch key seals items and heads.
- **Membership key.** 256 random bits, fixed for the life of the library. It seals membership statements and rotation manifests, which keeps them from Apple; their authority comes from their signatures. Former members keep the membership key, so they can read later statements: who joins and who leaves, never content.
- **Envelopes.** An envelope is sealed with ADR 0015's hybrid sealing to one Mac's recipient keys, scoped to the library ID, and signed by the issuing member. It holds the membership key and one or more epoch keys.
- **At rest, a Mac stores only its own envelopes** and unseals them into memory when needed. Its Secure Enclave recipient keys work after first unlock without a prompt.
  - A copy moved to another Mac by Migration Assistant or Time Machine opens nothing, because the Secure Enclave keys do not move (ADR 0013). That Mac asks to join again.
  - No Mac's vault key ever leaves that Mac (decision 1). The Broker and the helper never load sync keys.
- **Retiring an epoch.** A Mac deletes its envelope for an old epoch once two things hold: every current member's head shows a newer epoch, and no record it can see is still sealed under the old one.

| Record | Sealed under | Who can open it |
|---|---|---|
| `SyncItem` (credentials, the group list) and `SyncHead` | the epoch's content key | members that hold that epoch, and former members for every epoch they held |
| Membership statements and rotation manifests (`SyncMember`) | the membership key, and signed | every member and former member |
| Envelopes (`SyncMember`) | the recipient's Secure Enclave keys | that Mac only |
| The invitation | an ADR 0015 sealed message | the joining Mac only |

This covers three cases:

- **A Mac that joins after rotations.** Its envelope holds the membership key and every epoch key still in use. It reads every statement from the beginning and rebuilds the member set, checking it against the digest in the invitation. The invitation cannot carry the set itself: eight v2 cards take about 68 KB, and ADR 0015 caps a payload at 16 KB.
- **A member that missed two rotations.** Each rotation published an envelope sealed to it, so it opens the newest one directly.
- **A removed Mac.** It reads its own Remove with the membership key.

### Membership and rotation

A Mac belongs to at most one library, and a library has at most 8 members. Each member keeps its own **member set** in the sync tables, and that set is its source of trust. CloudKit only carries the statements that change it.

- **Statements.** There are five kinds: Add, Remove, Leave, Rotate and Extend.
  - Each statement names its signer and the digest of the member set that the signer held when it issued the statement: its **base**.
  - A receiver acts on a statement only once it can rebuild that base from statements it has verified, and only if the signer is in that base.
  - In every fetch, statements are processed before items.
- **Signatures.**
  - An Add hands over the library, so the adding member signs it with both of its approval keys, inside the management session and after fresh system authentication. This applies ADR 0013's invariant.
  - A Leave is signed with the departing Mac's approval keys, after system authentication on that Mac.
  - Remove, Rotate and Extend need only message keys. They remove trust, or give a key to a set that Adds already authorized.
- **Removal is final.** A Remove or Leave names the Add it cancels. That member returns only through a new pairing and a new Add, so replaying an old Add has no effect.
- **Removals and their signer's Adds.**
  - A Remove of member R voids every Add signed by R whose target its base does not contain. That covers anything R added concurrently, or after the removal.
  - Macs that R added before the Remove's base stay members. The removal screen lists them as "added by R", each with **Remove** (decision 6).
  - Removes and Leaves always count. Two members that remove each other are therefore both removed.

  With these rules, the resulting set depends only on which statements exist, never on the order in which a Mac sees them.
- **Rotation.** A Rotate is one signed manifest with:
  - the epoch number;
  - a commitment to the new key;
  - the recipient list;
  - its base.

  An envelope accompanies it for each recipient. A Mac accepts a rotation only from a current member, and only if the recipients equal its own member set.
  - Two rotations with the same number and the same recipients are both safe; members keep the one with the lower manifest digest, and re-encrypt.
  - A rotation that raced an Add is completed by an **Extend**. Any member that holds the epoch publishes an envelope for the added member, and the extended recipient list then equals the set.
- **Sending.**
  - A member fetches, and processes statements, before it sends.
  - It sends only under its current epoch: the newest accepted rotation whose recipients equal its member set.
  - If it holds a Remove or Leave for a Mac that holds that epoch, it sends nothing and starts a rotation itself.
  - If it sees a manifest or record at a higher epoch with no envelope for itself, it stops sending until one arrives. If none ever arrives, it shows that it may have been removed.
- **Visibility.** Every member, the enroller included, lists the members with who added each and when. A notice about a new member stays until the person dismisses it.
  - A library record that does not open or verify shows as tampering in the Devices section, not only in the log.
  - So does another member's head whose member set differs from this Mac's for more than 10 minutes.
- **Who can enroll.** Any member can enroll a Mac (decision 6). That member already holds the whole library, so enrolling adds no access to data. It does add persistence: a Mac it enrolled stays when it is removed, unless the person removes that Mac too.

### Joining a Mac

The joining Mac must be in no library. Both Macs need macOS 26, a Secure Enclave and the same Apple Account, and the person needs both Macs at hand. No camera is needed (decision 5).

1. **The member starts.** In the management session: Settings → Devices → **Add a Mac to Sync…**. The member starts ADR 0015's pairing as initiator, with a new library ID if this is the first enrollment. The sheet shows the QR code with **Copy Link**.
2. **The joining Mac takes the link.** In Settings → Devices → **Join a Synced Library…**, the person pastes the link, or scans the QR code if this Mac has a camera.
3. **Pairing.** The exchange is ADR 0015's, with a Mac as responder and its own transcript label for sync enrollment. The library ID is bound into the transcript.
4. **First code: the member checks the joining Mac.** The joining Mac shows a six-digit code, and the person types it on the member. The member then asks for system authentication. Its confirmation says that the named Mac will be able to read every credential in the library once the key is released, and that removing it later cannot take this back.
5. **Second code: the joining Mac checks the member.** The member then shows a second code, derived from the same transcript with another label, and the person types it on the joining Mac. Until it matches, the joining Mac signs nothing, accepts no invitation and uploads nothing. Neither side can steer either code (ADR 0013). A substituted link therefore leads the joining Mac to a Mac whose code the person never sees.
6. **The key is released.** The joining Mac confirms with system authentication. Once the member holds that verified confirmation, it publishes the Add, with an envelope for the new member. It also sends an **invitation**: a new ADR 0015 message kind, signed with the member's approval keys, holding the library ID and the digests of the member set and of the member's head. **The member's confirmation in step 4 is what releases the library to the joining Mac.**
7. **The joining Mac plans its merge.** It fetches the statements and items and checks them against the invitation's digests. Then it plans the merge of its own credentials:
   - a credential whose name is free is added to the library;
   - a credential identical in content by ADR 0012's rule is linked to the library's record;
   - if two linked copies differ in Hidden, recycle state, expiry or group, the plan lists the difference, and the stricter Hidden, recycle state and earlier expiry apply;
   - a different credential under a taken name is renamed with the joining Mac's name as a suffix;
   - a recycled credential is uploaded as recycled, and keeps the time this Mac recycled it.

   Unlike an ADR 0012 import, nothing is skipped and nothing is overwritten.
8. **The person confirms the plan.** The confirmation needs system authentication. **It is what releases the joining Mac's credentials to the library.** Cancelling it publishes a Leave (see Removal).

The pairing entry that this exchange adds to each Mac's paired-device list carries no approver flag. It is used for the invitation, and both Macs delete it once the joining Mac's first head appears. Sync members are listed apart from paired devices, with their own **Remove**. The invitation lives 10 minutes and applies once; a replayed invitation finds the library already joined and is ignored.

### Records and transport

- **Layout.**
  - One custom zone per library, `library_<library ID>`, in the existing container's private database.
  - Three record types: `SyncItem` (one per credential, plus one for the group list), `SyncMember` (statements, manifests and envelopes) and `SyncHead` (one per member).
  - Record names are random 16-byte IDs, never derived from a credential's name or ID. Each Mac maps them to its own credential IDs, which do not sync.
  - The record types go into `CloudKit/schema.ckdb`, and into Development before Production (#290).
- **Sealing.**
  - The plaintext fields are only a format version and an epoch. Everything else is in an AES-256-GCM sealed body, with a random nonce. The additional data binds the library ID, record type, record name and epoch.
  - Items are padded to the next power of two, at least 4 KiB.
  - A credential can hold 5 MiB, but CloudKit allows 1 MB per record outside assets ([limits](https://developer.apple.com/library/archive/documentation/DataManagement/Conceptual/CloudKitWebServicesReference/PropertyMetrics.html)). Above 900 KB the ciphertext therefore goes into a `CKAsset`. The asset file holds only ciphertext and is deleted after the save.
- **Item contents.** An item's signed inner part holds:
  - a header: record name, kind, version vector, access generation, writer, batch ID and batch count;
  - the content;
  - the writer's two message signatures.

  The content is ADR 0012's snapshot credential object, with `permission` replaced by a `hidden` flag, or the snapshot's group list. It is validated as creation is, and its format follows ADR 0012's version policy. Because the signatures are inside the encryption, CloudKit cannot see who originally signed a version; it does see which device saved the record.
- **Versions.** CloudKit keeps one current record per name, so a receiver may never see intermediate versions. Each version therefore carries a **version vector**: for each Mac that has written the record, how many versions it has written. Compared with this Mac's newest version of that record, sent or not, an arriving version is handled as follows:
  - if it dominates that version, it applies;
  - if it is dominated, or equal with the same digest, it is ignored;
  - if it is concurrent, or equal with another digest, it is a conflict.

  Without an unsent local change, this is "apply any authorized version with a higher count", and missing intermediate versions do no harm. It also catches a fork where a server overwrote a version that was already saved. Saves use CloudKit's record change tag, but correctness rests on the signed vectors.
- **Counters after a restore.** Before it sends after launch, a Mac fetches and continues from the highest vector entries and head counter of its own that it finds signed in the zone. If CloudKit withholds them and a counter is reused, other Macs see a conflict, never a silent replacement.
- **Tombstones.** Permanent deletion saves a final version with no content.
  - Members never delete library records. A deletion that CloudKit reports without a tombstone is tampering or loss, and the Mac saves its own version again.
  - By default every remote tombstone first moves the credential into this Mac's Recycle Bin. The Mac deletes it only after 30 days there, counted from when this Mac applied the recycle, never from the originating deleted time (decision 8).
  - The sync tables record that local time, and every automatic purge uses it. Today's purge reads the originating deleted time.
- **Batches.** The changes from one local transaction (a group rename, an organize request, a merge) share a batch ID and count. A receiver applies a batch in one local transaction once every member of the batch has arrived, or has been superseded by a version that dominates it.
- **Heads.** Each member keeps one `SyncHead`, rewritten at most once a minute. It holds:
  - the member's head counter and current epoch;
  - the digest of its member set;
  - the record name, vector and digest of every version it has applied, and its open conflict branches.

  The rules for heads:
  - a head whose counter is not above the last one seen from that member is ignored;
  - a listed version counts as present when this Mac's version dominates or equals it;
  - if a version is still missing 10 minutes after a fetch, the Mac says that changes from that member have not arrived, and treats nothing as deleted.

  Heads are also how the remover sees which members have switched epochs.
- **Delivery.** Sync is not latency-critical, and push is only a hint (#281).
  - A Mac fetches at launch, wake and screen unlock, when the management window opens, on a push, before every send, and every 5 minutes while it runs.
  - It sends a local change at once.
  - The engine is CKSyncEngine, with automatic sync off; the App calls `fetchChanges` and `sendChanges` itself (decision 11).
  - The delegate's `nextFetchChangesOptions` limits fetches to the library zone, and an operation group asks for ADR 0015's user-initiated quality of service and its 30 s and 60 s timeouts.
  - The engine's state serialization is saved in the same vault transaction that applies or stages what was fetched. While ADR 0015's device-state gate is closed, the App cancels the engine's operations, queues no sends, and stages fetched records as ciphertext to apply later.
  - The Devices section shows the last successful sync and the number of changes waiting to be sent.
- **Account, quota and zone loss.**
  - A Mac binds the library to the iCloud user record it joined with. A signed-out or different account stops sync and keeps the local library.
  - A quota error stops uploads and is shown.
  - If the zone disappears, members stop. Publishing again founds a new library: a new ID, fresh keys, and the republishing Mac as the only member, which the other Macs join again by pairing.

### Receiving a version

1. Process statements first. Open the item with the epoch's content key. On any failure, keep the local copy, show it as tampering, and log nothing of the content.
2. Authorize the writer. The writer must be a current member that holds the item's epoch. A version written by a Mac now removed or departed is accepted only when sealed under an epoch that Mac never held: that is a current member re-encrypting the removed Mac's earlier bytes. A version under an old epoch is accepted only from a current member, and goes on Credentials to Change if that epoch was exposed.
3. Verify both signatures with the writer's card. Validate the content as creation does. Wait for the rest of its batch.
4. Apply the version rule. A version that applies goes through the Vault's management change path, in one transaction under the local vault key, together with the engine state. Plaintext exists only in memory.
5. Revalidate as a local management change does (ADR 0002): cancel the credential's pending requests, remove it from timed allowances, stop prepared runs that have not passed the final launch check, and clean up delivered temporary files. Then apply the Allow rule and fire the catalog-change notification.

Each Mac also keeps a bounded local list of the remote changes it applied: which Mac, which credential, what kind of change, and when. The list marks unhides, restores, expiry changes and deletions.

### Conflicts

While a conflict is open, each Mac applies the stricter state of the two versions:

- Hidden, if either version is Hidden;
- recycled, if either version is recycled;
- the earlier of the two expiries.

Everything else stays as this Mac had it. So a restriction made on another Mac takes effect at the next fetch even when it conflicts. Nothing else is applied automatically, except where this section says so.

- **Concurrent edits.** The Mac that holds its own conflicting version saves it as a **branch**: a new `SyncItem` linked to the original record. Every member then shows the same conflict.
  - The choices are **Keep This Mac's**, **Keep the Other's** and **Keep Both**; with Keep Both, the other version becomes `<name> (from <Mac>)`. Values are masked, and revealing one needs system authentication.
  - Resolving needs the management session and system authentication. The resolution's vector dominates both tips, and it names both tip digests. It tombstones the branch. If it lifts a restriction that either tip had, it raises the access generation.
  - Versions with identical content are not a conflict, and fields are never merged (decision 4).
- **Delete versus edit.** Recycling and restoring are versions, so they conflict like edits. Against a tombstone, the person can keep the edit, which re-creates it as a new record, or accept the deletion.
- **Name collisions.** When an arriving credential has the name of a different credential, this Mac keeps its own and holds the arrival out of its library and its catalog. A Mac that has neither takes the one with the lower record name. The person then renames one, keeps both under different names, or keeps one.
- **Group list.** Divergent versions merge against their common parent. A name added on either side is added; a name removed on either side is removed; an addition wins over a concurrent removal.

### Removal, leaving and loss

- **Remove.** Any member can remove another, in the management session and with system authentication. The person is asked whether that Mac is lost or out of their control.
  - **Yes:** every credential it could read goes on **Credentials to Change**.
  - **No** (the Mac was replaced or reset): one collapsed entry, which expands to the full list.
- **Leave.** On the departing Mac, with system authentication, the person chooses **Leave Sync**, which adds one collapsed entry on the other members. Cancelling a join is a Leave. Local erase publishes a Leave when CloudKit is reachable, then deletes the Mac's envelopes, sync tables and engine state with the rest of the library.
- **Rotation.** A Remove and a Leave both rotate the key under the rules in Membership and rotation.
  - The remover re-encrypts every item from its own stored signed bytes, never from what CloudKit holds at that moment.
  - Other members re-encrypt only the versions they hold that the remover lacks.
  - Re-encryption keeps the inner bytes, so the original signatures stay valid.
- **Protection is per member.** A member stops exposing its new writes only once it holds the new epoch.
  - Until then, the removed Mac can read what that member writes. Fetching before each send, and stopping at an unknown epoch, shorten this to the time until the member's next successful fetch.
  - If CloudKit withholds the Remove or the rotation from a member, that member stays exposed with no time bound (decision 7).
  - The removal screen shows which members have confirmed the new epoch through their heads.
- **Exposure by epoch.** A former member can decrypt every ciphertext sealed under an epoch it held, including versions it never fetched while it was a member, for as long as that ciphertext exists anywhere. Likewise, a new member that receives the keys in use can read the ciphertext under them from before it joined. Removal retracts and erases nothing, and the docs say so.
- **Credentials to Change.** Exposure is tracked for each component. A component stays on the list until one of two things happens: a version under an epoch the removed Mac never held changes its value, or the person marks it as changed at its service. Versions written under an exposed epoch after the removal are listed as well. The list forces nothing.
- **The removed Mac.** Once it learns of its removal, it stops syncing, keeps its library, and shows which Mac removed it, with **Erase Local Data** (decision 10).
- **A lost Mac.** The person removes it from any other member. Until each member has switched epochs, a lost Mac that runs online keeps reading their changes, even with its screen locked.
- **The only other Mac lost.** The remaining Mac removes it and rotates to a library of one member. It keeps the whole library locally.
- **No member left.** Only former members can open the CloudKit data, and only under the epochs they held. There is no recovery from iCloud (decision 9): the App says, during setup and before a Mac becomes the last member, that a backup file is the recovery path.
- **Stopping sync for everyone.** **Delete Synced Library from iCloud** needs a separate confirmation and system authentication. It deletes the zone and leaves every local library in place.

### Threat model

| Who | Can | Cannot |
|---|---|---|
| Apple, or anyone controlling the person's Apple Account, including by running Ask Key on their own Mac under it | See what is listed under What CloudKit sees, including which device saved each record. Delete, withhold, delay or replay records and pushes. | Read or forge items, statements, envelopes or heads without a member's keys. Enroll a Mac without both codes and authentication on both Macs. Undo a removal. Make a Mac apply a version older than one it has applied. |
| A removed Mac | Read everything it received, and any ciphertext under the epochs it held, including what a member writes before switching. Read later statements. Issue Removes against a set it was in, which costs only availability, like deleting the zone. | Write a version that a member accepts after processing its removal. Add a member. Open anything under a later epoch. |
| A malicious member: a compromised Mac, or one enrolled by mistake | Read the whole library. Change, hide, unhide, restore, delete or corrupt any credential. Plant usage instructions that agents on other Macs read as user data. Cancel pending requests and allowances for any credential it touches. Enroll or remove Macs, all of which every member shows. | Set Allow, approve, grant an allowance, lift a pause or read access records on another Mac. Keep another Mac's Allow alive across a reactivation or a mapping change. |
| A thief with an unlocked, logged-in Mac | What they can do on that Mac today: use its Allow credentials through agents | Reveal values, change permissions, enroll a Mac or resolve conflicts without the owner's system authentication |
| A thief with a locked or powered-off Mac | Nothing at rest, under FileVault and an unknown password. A running Mac with a locked screen keeps syncing until it is removed. | Read the library without the login password |
| An agent on one Mac | What that Mac's Broker allows. An agent write approved there syncs as the person's change. | Reach sync in any way: no Broker operation lists, triggers, joins, removes or resolves anything. Create Allow on another Mac. |

Limits:

- **Rollback.** A Mac that was offline while a version was written, and that sees no head that lists it, can be held at the older version. A fork shown consistently to one Mac is noticed only through another member's head. Rolling back a whole Mac, both its database and its keychain, is not detected, as for ADR 0001 and ADR 0013.
- **Enrollment** rests on the person typing only the codes that Ask Key shows on the two Macs. The notices on every member are the tripwire for a Mac enrolled by mistake.
- **Post-quantum.** Envelopes and invitations use ADR 0015's hybrid sealing. Statements, items and heads carry its hybrid signatures. Content is AES-256-GCM. ADR 0015's limits carry over.

### What CloudKit sees

CloudKit sees:

- the zone name, with its random library ID;
- record types and random record names;
- creation and modification times, and the device that saved each record ([CloudKit record fields](https://developer.apple.com/library/archive/documentation/DataManagement/Conceptual/CloudKitWebServicesReference/Types.html): "the device where the change occurred");
- each record's format version, epoch and padded size.

From these, Apple can infer how many credentials, tombstones, members and rotations a library has, and when changes happen. It cannot see names, values, groups, instructions, notes, permissions, the Hidden flag, filenames or member cards. Only the encrypted content hides which Mac originally signed a version, because re-encryption saves another Mac's signed bytes. Switching between Allow and Ask, approvals, allowances and agent reads upload nothing.

Under Standard Data Protection, Apple holds the keys for CloudKit fields. Even with Advanced Data Protection, some metadata, such as modification times, stays under Apple's keys ([iCloud data security overview](https://support.apple.com/en-us/102651)). This design assumes Apple reads every field.

### Approvals and the Broker

- Sync adds no Broker operation. The protocol, its version, the approval rules and timed allowances are unchanged. The Broker and helper never see a record or a key.
- A value leaves the vault only inside a sealed item. A decrypted record is never written to disk, logged or pushed.
- A remote change applies without local authentication, because the person authenticated it on the Mac where it was made, or approved the agent write there.
  - It goes through the local management path and revalidates the same way.
  - It never creates an Allow, an approval or an allowance, never lifts a pause, and never changes the policy.
  - It turns Allow into Ask every time when it raises the access generation.
- An arriving credential enters the catalog as Ask every time, unless it is Hidden.
- Remote approval is unchanged: each Mac sends its own requests to its own approvers.

### Amendments

#### ADR 0001

- **Sync tables.** A new migration, `askkey-0004-sync`, adds:
  - the record-name mapping;
  - each credential's applied vector, digest and access generation, and the generation at which this Mac set Allow;
  - the signed inner bytes of each applied version, used to republish, re-encrypt and compare;
  - the outbound queue, held arrivals and branches;
  - the local recycle times;
  - the member set, the statements, and this Mac's envelopes;
  - the last head counters, batch staging and the engine state.

  Each row is sealed or authenticated under the local vault key.
- **No downgrade.** Credential rows and the name index are unchanged. A build without the migration refuses the library with ADR 0001's unsupported-history message.
- **Permission.** The permission stored in a row is this Mac's effective permission. Hidden mirrors the synced flag; Allow carries its generation.
- **Names and background changes.** Name uniqueness becomes library-wide through the collision rule, enforced locally by the index. A library can now change in the background, through the exclusive-change gate.

#### ADR 0002

- **Remote management changes.** ADR 0002 keeps permission and group management, and permanent deletion, as authenticated App operations. Changes that arrive from another member satisfy that rule on the Mac where they were made. On this Mac they apply without authentication, and only through the rules above.
- **Allow.** Allow can now end without the local person: a remote change that raises the access generation turns it into Ask every time.
- **Background applies.** These take the exclusive-change gate briefly. An agent request that arrives meanwhile must wait for the apply, within a bound, and not fail with `agent_access_paused`.
- The protocol, approvals and timed allowances are otherwise unchanged.

#### ADR 0004

ADR 0012 left these requirements binding. They are met as follows.

- **Authenticated encryption before upload:** every record is sealed or signed.
- **Independent high-entropy key material:** the keys are random and independent of every vault key. No password or recovery key exists, so there is no recovery from iCloud.
- **No credential names in metadata:** zone and record names are random.
- **A complete snapshot verified before replacement:** a joining Mac replaces nothing; it verifies the whole library against the invitation before it writes, and system authentication precedes its merge (ADR 0012). Each later version is verified before it applies, and batches apply whole.
- **Partial publication and propagation order:** batches and heads.
- **"Authenticated immutable generations and commit manifests, or an equally justified design":** signed versions with version vectors stand in for generations, and per-member signed heads stand in for one manifest. Records are per credential, so a change never rewrites the library, and writers never contend for one manifest.
- **Explicit human resolution of conflicting writers:** met for credentials. The group list merges, because groups confer no authority, and identical content collapses. Restrictions apply at once, and resolution stays the person's.
- **Key rotation and retained material:** removal and leaving rotate; old envelopes are deleted after re-encryption; former members keep what they could read, and the docs say so. Deleting the synced library needs a separate confirmation.
- **Restore, as ADR 0012 amended it:** joining adds and never replaces, an arrival never widens a permission, and the read-authentication setting is left alone.
- **Backup and sync:** "no claim of multi-device sync follows from backup" stays, and its converse is added: sync is not backup.

#### ADR 0013

- **Scope of the invariant.** The approval-key invariant governs trust between devices and approval authority. It applies to Add and Leave. Synced versions signed with message keys can unhide, restore or extend a credential on other Macs. That is accepted, because the person authenticated these changes where they were made, and they create no Allow, approval or allowance.
- **Trust in vouched cards.** A member trusts cards that another member vouched for with an Add, not only cards it paired with. The member set is a second source of trust, used only for sync.
- **Pairing two Macs.** Mac-to-Mac pairing exists for sync enrollment. Decision 1 of ADR 0013 had deferred it. It needs room in each Mac's 8-entry list only while it runs.

#### ADR 0015

- **Pairing.** It gains a Mac responder, a sync-enrollment transcript label with the library ID bound in, and the second code.
- **Messages and envelopes.** It gains the invitation message kind. Envelopes reuse its hybrid sealing, scoped to the library ID.
- **CloudKit gate.** Sync traffic through CKSyncEngine is exempt from the permit check at `CKDatabase.add`, because the engine submits its own operations. The App enforces the device-state gate at the delegate instead, and by cancelling operations when the gate closes.

### Documentation before release

The README and its translation:

- what sync does; that every Mac needs macOS 26 and the same Apple Account; and that adding a Mac takes both Macs and one code typed on each;
- what syncs and what stays on each Mac, and that Allow is set on each Mac and resets when another Mac reactivates or redirects a credential;
- that removing a Mac rotates the key, but that Mac keeps everything it received, and other Macs stay exposed until they switch, so the person should change those credentials;
- that sync is not backup, and that it uses iCloud storage; the iPhone never stores credentials.

SECURITY.md:

- the outbound network statement, and what CloudKit sees and never sees;
- the keys and signatures; the two codes and the authentication on both Macs; who can enroll; and the notices;
- the per-member removal guarantee, exposure by epoch, and Credentials to Change;
- the limits on detecting rollback and withholding, and what a malicious or removed member can do;
- the Allow rule, and that the Broker is unchanged;
- that there is no recovery from iCloud.

The glossary, the feature inventory and the architecture guide change in the same release.

### Decisions for the maintainer

1. **Library key or vault key.** (a) Use a separate library key, sealed to each Mac and rotated on removal. (b) Share and rotate the vault key itself, as #269 reads. *Recommend (a).* Under (b), each rotation rewrites every database, and any member could forge another Mac's list, policy and erase journal tags.
2. **Permissions.** (a) Keep all three on each Mac. (b) Hiding and unhiding sync, while Allow stays on each Mac. (c) Hiding syncs and unhiding stays local. (d) Sync all three. *Recommend (b).* Unhiding elsewhere makes a credential only Ask every time there, and resets Allow. (c) keeps catalogs narrower, but makes the person unhide a credential on every Mac. (d) lets an Allow spread.
3. **Allow after remote changes to content.** (a) A changed value keeps Allow, and a changed delivery mapping resets it. (b) Both reset it. (c) Neither resets it. *Recommend (a).* Rotating a value is the common reason to sync. A mapping decides which variable or file a value lands in, which can change what the target runs.
4. **Concurrent edits.** (a) Ask the person, unless the content is identical. (b) Merge changes to different fields automatically. *Recommend (a).* Values, components and mappings depend on each other, and concurrent edits are rare for one person.
5. **Pairing two Macs.** (a) Two codes, one typed on each Mac, with the link pasted or scanned. (b) One code, accepting that a substituted link can enroll the joining Mac into an attacker's library. *Recommend (a).*
6. **Enrollment.** (a) Any member can enroll; Macs it enrolled stay when it is removed, and are listed "added by" on the removal screen. (b) Any member can enroll, and its enrollees go with it. (c) One designated Mac enrolls. *Recommend (a).* (b) can remove the person's own Macs, and (c) stalls when that Mac is away.
7. **What removal promises.** (a) Protection per member, with fetch-before-send, a stop at an unknown epoch, and the confirmation display. (b) Hold every member's sends until all members confirm the new epoch. *Recommend (a).* (b) stalls sync while any Mac sleeps, and still cannot reach a member from which CloudKit withholds the rotation.
8. **Remote permanent deletion.** (a) Delete at once on every Mac. (b) Each Mac keeps the credential in its Recycle Bin for 30 days from when it applied the recycle. *Recommend (b).* A compromised member cannot then erase every Mac at once; the cost is 30 days in the other Macs' bins.
9. **No member left.** (a) No recovery from iCloud; backup files are the path. (b) An optional envelope sealed under a recovery key. *Recommend (a).* Under (b), CloudKit plus one string opens the library without any device.
10. **A Mac that learns it was removed.** (a) It keeps its library and offers Erase Local Data. (b) It erases itself. *Recommend (a).* A thief can keep the Mac offline, and (b) would suggest that removal deletes data.
11. **CKSyncEngine.** (a) Use CKSyncEngine with automatic sync off, exempt from ADR 0015's permit check at `CKDatabase.add`, and gated at the delegate. (b) Build a hand-rolled layer on the inbox transport, which keeps the permit check. *Recommend (a).* Do the real-Mac check before the implementation specification, and fall back to (b) if the engine ignores the operation group's quality of service or stalls.

### Rejected alternatives

- **iCloud Keychain.** #269 excludes it. Apple's [`kSecAttrSynchronizable`](https://developer.apple.com/documentation/security/ksecattrsynchronizable) also forbids `SecAccess` lists and `ThisDeviceOnly`, and its updates and deletes change every copy. With it, no Mac can be removed or rekeyed alone.
- **iCloud Drive files.** This is the removed v0.1 path (ADR 0004): whole-file conflict copies, with visible names, sizes and times.
- **CloudKit encrypted fields as the protection.** [`encryptedValues`](https://developer.apple.com/documentation/cloudkit/ckrecord/encryptedvalues) are end-to-end only "when you enable Advanced Data Protection", under account keys.
- **A hand-rolled layer as the default.** [CKSyncEngine](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5) (macOS 14.0) batches sends within the 250-records-per-request limit. It retries rate limits, network failures, `zoneBusy` and account errors, leaves `serverRecordChanged` to the app, and offers `fetchChanges` and `sendChanges`, because its own "sync schedule is indeterminate". The delegate scopes fetches with [`nextFetchChangesOptions`](https://developer.apple.com/documentation/cloudkit/cksyncenginedelegate-1q7g8/nextfetchchangesoptions(_:syncengine:)). Its costs are the permit exemption, and a [database subscription](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5/configuration/subscriptionid) that also fires for the inboxes.
- **One counter per record.** A single counter cannot tell a newer version from one that overwrote a saved version on a server that ignored the change tag. Version vectors can.
- **Sealing each record to every member.** About 1.2 KB more per member on every record, and a re-encryption of the library on each join.
- **A self-hosted server** is stage 6. Records authenticate themselves, so a relay can carry the same records later. **Syncing the database file** ties sync to the schema and makes conflicts whole-file.

### Not verified

- Whether CKSyncEngine honors the operation group's quality of service and timeouts.
- Whether CKSyncEngine creates or saves its database subscription again with automatic sync off.
- Whether Production accepts that subscription without a Development step.
- Whether its pushes wake the iPhone app.
- Whether a zone fetch skips superseded versions; Apple's documentation does not say. The version rule works either way.
- The cost of fetching every 5 minutes, and how fast ML-DSA-65 signs in the Secure Enclave for a join with hundreds of credentials.
- The current asset size limit; the cited reference, from 2016, says 50 MB.
- Whether CloudKit keeps old record versions.

## Consequences

A person with several Macs types each credential once. Each Mac still decides what its agents may read without asking, and an Allow never survives a remote reactivation or a mapping change. Values cross devices only as ciphertext between enrolled Macs, under keys that neither Apple nor the iPhone holds.

Removing a Mac protects each remaining member's new writes only from the moment that member switches keys. Until then, and without any time bound if CloudKit withholds the rotation, the removed Mac can read what that member writes. It always keeps what it already received. The person has to change those credentials at their services, and Credentials to Change tracks them.

The new trust boundary is that every member holds the whole library. Two codes and authentication on both Macs guard enrollment, and the notices on every member are the tripwire. Sync needs macOS 26 on every Mac, a member at hand to add a Mac, and iCloud storage. Conflicts wait for the person, but restrictions apply at once. Sync is not backup.

Keys, sealing, membership, enrollment, rotation and every path that applies a received version are `risk:security`, and are reviewed line by line. CI tests sync with software keys and an in-memory transport. CloudKit, CKSyncEngine and the Secure Enclave are verified on real Macs before release.
