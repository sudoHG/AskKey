# Credential sync between Macs: implementation specification

Normative specification for stage 5 of the multi-device roadmap ([#269](https://github.com/sudoHG/AskKey/issues/269)). It implements [ADR 0017](../adr/0017-credential-sync-between-macs.md). The problem statement, user stories, tasks, acceptance, maintainer decisions and the corrections to ADR 0017 are in [#434](https://github.com/sudoHG/AskKey/issues/434). Each task issue holds its own scope and acceptance; where a task issue differs from this document, the task issue wins, and this document is corrected in the same PR.

## Implementation Decisions

Everything here follows ADR 0017 and the [Corrections](https://github.com/sudoHG/AskKey/issues/434#corrections-to-adr-0017), which the maintainer accepted in full on 2026-12-15 and ADR 0017 now reflects. T1, the real-Mac check of CKSyncEngine, reported on 2026-12-22; "P1" to "P16" name its checks. "Not verified" marks claims that need T18.

### Conventions

- `S(x)` is ASCII `AskKey sync `, the text `x`, ASCII ` v1` and one NUL byte, following ADR 0015's `L(x)` (`AskKey x v2` and a NUL, `DomainLabel.v2` in `Encoding/ByteCoding.swift`); `v1` is the sync format version. `S` is public in `AskKeyDevices`, because `AskKeyVault` uses it for the local table key and row AAD (T6). `L(x)` is used only where ADR 0015's structures are reused unchanged.
- `H` is SHA-256. `K(ikm, salt, info, n)` is HKDF-SHA256 with an `n`-byte output; an empty salt is the empty string. `MAC(k, m)` is HMAC-SHA256. CryptoKit only.
- Integers are unsigned big-endian (`u8`, `u16`, `u32`, `u64`). Times are `u64` whole Unix seconds in ADR 0015's range. `var(x)` is a `u32` length followed by `x`. IDs inside binary structures are 16 raw bytes. Their text form is lowercase unpadded RFC 4648 Base32 (`Base32` in `Encoding/TextEncodings.swift`): 26 characters for 16 bytes, 52 for 32. Sorted lists are in ascending unsigned byte order of the raw fields in layout order, an entry of several fields by its first field, then its second, and so on; an absent vector entry compares as 0.
- A **pair** is ADR 0015's 3,373-byte signature pair: raw ECDSA P-256 `r ‖ s` (64 bytes), then ML-DSA-65 (3,309 bytes) with an empty context. A *message pair* uses the signer's two message keys, an *approval pair* its two approval keys; both halves must verify under the signer's card. Sync signers replace a high `s` with `n − s`, and sync readers refuse `s > n/2`; ADR 0015's kinds are unchanged.
- **Signed bytes.** For every item, head and statement, `U` is its bytes up to the start of its own signature pair, the first of a statement's two; pairs inside an embedded card do not end it. A pair covers `label ‖ U`, with the label given in each layout; a statement's approval pair covers `S("statement approval") ‖ U` and so does not cover the message pair. Digests are computed over `U` too, so a signature never changes an object's identity. The enrollment confirmation has no `U`: its approval pair covers the preimage given in [Enrollment](#enrollment-pairing).
- **Parsing** is strict, as in ADR 0015: check lengths before allocating, require canonical encodings, refuse trailing bytes, and hash or verify the exact received bytes. JSON content is checked for its exact key set and canonical timestamps, never re-encoded and compared, because `JSONEncoder`'s bytes may change between macOS releases.
- **Newer formats.** A record's plaintext `formatVersion`, or the format byte of what opens under v1 sealing, above the reader's version is *newer*, never invalid: the record is kept unverified, never applied, set aside, repaired or overwritten. The format byte is the first byte of a head, statement or tip, and of an item's `inner`, read after the length prefix and padding are checked, since they belong to v1 sealing. A newer statement stops the chain there, and the Mac sends nothing and says the library needs a newer Ask Key, without a freeze. A newer head or tip is ignored; a newer item is counted as needing a newer Ask Key, as a newer content format is ([Items](#items-syncitem)).
- `ID(s)` in vectors is the first 16 bytes of `H` of the ASCII text `s`, as in ADR 0015. `n × X` is `n` copies of the ASCII byte `X`.

### Identifiers and names

| Name | Form |
|---|---|
| Library ID | 16 random bytes, drawn when a Mac founds |
| Zone | `library_` + Base32(library ID), 34 characters, in the private database of `iCloud.com.sudohg.askkey` |
| Item ID, head ID | 16 random bytes each, never derived from a credential's name or ID |
| Admission | the 32-byte statement digest of a member's Found or Add |
| Device ID | ADR 0013's, from the card |
| Record names | items `i_` + Base32(item ID); heads `h_` + Base32(head ID); statements `s_` + Base32(statement digest); recovery envelopes `r_` + Base32(envelope digest); the tip `tip` |

The prefixes keep the five kinds apart. **Record binding:** a reader sets a record aside unless what it opens matches the name. An item's `itemID` and a head's `headID` must equal the ID in the record name, and a statement's or recovery envelope's recomputed digest must equal the name. A head is accepted only from the admission whose Found or Add assigned that head ID.

### Keys

- **Membership key**: 32 random bytes, fixed for the life of the library.
- **Epoch key** `E(e)`: 32 random bytes per epoch. Epochs are `u32` and start at 1 with Found.
- **Content key**: `K(E(e), libraryID, S("content key") ‖ u32(e), 32)`. It seals items and heads.
- **Membership record key**: `K(membershipKey, libraryID, S("membership record key"), 32)`. It seals statements and the tip.
- **Local table key**: `K(vaultKey, empty, S("local table key"), 32)`. It seals sync table rows (see [Local storage](#local-storage)). It never leaves the Mac.

At rest a Mac keeps the membership and epoch keys only in envelopes sealed to its own Secure Enclave recipient keys, unsealing them into memory when needed (ADR 0017 → Keys). The Broker and the helper never load them.

### Sealed records

Every `SyncItem`, `SyncHead` and statement or tip record has two plaintext fields, `formatVersion` (`INT64`, 1) and `epoch` (`INT64`), plus exactly one of `body` (`BYTES`) and `bodyAsset` (`ASSET`).

- `epoch` is the epoch whose content key seals an item or head (the *wrap epoch*); 0 for `SyncMember`.
- `sealed = nonce[12] ‖ AES-256-GCM ciphertext ‖ tag[16]`, with a fresh random nonce, under the content key of `epoch` or the membership record key.
- `AAD = S("record") ‖ libraryID ‖ u8(type) ‖ u8(len(recordName)) ‖ recordName (ASCII) ‖ u16(formatVersion) ‖ u32(epoch)`, with type 1 `SyncItem`, 2 `SyncHead`, 3 `SyncMember` (ADR 0017 → Sealing).
- **Item padding.** An item's plaintext is `u32(len(inner)) ‖ inner ‖ zero bytes`, padded to `B = max(4,096, smallest power of two ≥ len(inner) + 4)`. A reader requires `B` to be a power of two no larger than 32 MiB, minimal for the stated length, with every padding byte zero. This reader limit is fixed. Heads and statements are not padded.
- **Writer's cap** ([decision Q1](https://github.com/sudoHG/AskKey/issues/434#maintainer-decisions)). A version with new content is built only if its `inner` fits `cap − 4` bytes with 32 KiB to spare, room for a 1,024-entry vector, two `resolves` digests and the longest recycle, expiry and permission values. `cap` is the largest padded size `B` a writer uses: 32 MiB, which P8 confirmed. It never changes, so a version that reuses published content (restriction-only, Keep, Discard, a resolution, a rewrap) always fits. Content over the bound stays local, listed as too large to sync.
- **Assets.** Sealed bytes over 900,000 go into `bodyAsset`, otherwise into `body`; for items, 512 KiB and below use `body`, 1 MiB and above an asset. The local asset file is deleted when its send ends, and any left over at launch. A reader refuses a record with both fields or neither.
- **What the transport passes on.** A missing `formatVersion` is 0 and a missing `epoch` is −1; every reader refuses both. A record of a type it does not know keeps its name but not its body, under a type its name does not belong to, so its reader sets it aside, unless its `formatVersion` is newer, which a reader checks before the name, the type and the body. An asset file that cannot be read is a failed read, never a record without a body: the fetch or scan is incomplete, and a fetch by name fails.
- A credential's JSON can exceed its 5 MiB material cap (Base64 file bytes, escaped characters, private notes), so the largest sealed item is 32 MiB + 28 bytes, which CloudKit takes as an asset (P8).
- **Before opening**, a reader refuses a sealed body over 32 MiB + 28 bytes for `SyncItem` and `SyncHead`, or over 8 MiB + 64 KiB for `SyncMember`, and the transport checks an asset file's size against that limit before reading it into memory.

### Items (`SyncItem`)

```text
inner = 01                                  format
      | kind[1]                             1 credential, 2 group, 3 credential branch
      | libraryID[16] | itemID[16]
      | originID[16]                        kind 3: the item ID of the original record; otherwise zeros
      | writerDevice[16] | writerAdmission[32]
      | firstEpoch[4]                       the epoch the version was first written under
      | writtenAt[8]
      | vectorCount[2] | (deviceID[16] | counter[8]) * vectorCount
      | resolvesCount[1] | versionDigest[32] * resolvesCount
      | contentFormat[2]
      | var(content)
      | messagePair                         over S("item") ‖ U
```

- The version digest is `H(S("item digest") ‖ U)`.
- The vector has 1 to 1,024 entries, sorted by device ID, unique, with counters ≥ 1, and it contains `writerDevice`.
- `originID` is zeros for kinds 1 and 2; for kind 3 it is non-zero and differs from `itemID`. `resolvesCount` is 0 or 2, and two digests are distinct and in ascending byte order.
- `writerAdmission` must name a Found or Add whose card has device ID `writerDevice`; `firstEpoch` must lie in its epoch range and not exceed the wrap epoch ([Eligibility](#admissions-epochs-and-eligibility)).
- `contentFormat` 1 carries, for kinds 1 and 3, ADR 0012's snapshot credential object, version 1: the object `CodedCredential` writes in `Backup/BackupSnapshot+Coding.swift`, with exactly its 11 keys, sorted keys, no escaped slashes and canonical timestamps, permission included; for kind 2, the group object `{"name": <display name>, "present": <bool>}`, with exactly those keys, encoded the same way. `contentFormat` 0 is a **tombstone**, with empty content. Among formats 0 and 1, every other combination is invalid:

  | Kind | Format 1, no `resolves` | Format 1, two | Format 0, no `resolves` | Format 0, two |
  |---|---|---|---|---|
  | 1 credential | a version | a resolution, naming the two concurrent versions it resolves | a deletion | a resolution that deletes |
  | 2 group | a version | a resolution | — | — |
  | 3 branch | a branch | — | a branch made from a deletion | a **cleanup tombstone**, naming the same two digests as the resolution that closed the branch ([Conflicts](#5-conflicts-collisions-and-holds)) |

- A `contentFormat` above 1 is newer for every kind and either `resolvesCount`; only the three rules above the table are checked, and the reader holds the version unapplied (ADR 0012 version policy) and never overwrites a record whose current version has one (ADR 0017 → Items).
- Content is validated as creation is: `BackupSnapshot.Credential.validate`, with its group-list check replaced by a group-name check, plus the [mapping policy](#mappings-that-change-how-a-process-starts). Every group name must equal its `CredentialName.displayName` form: empty is invalid, absent means Ungrouped, and names that normalize alike are one group. A version that fails validation is set aside.

**Versions.** Each Mac numbers its writes with one `u64` counter shared by items and heads. A version's vector holds, for each Mac that wrote the record, its latest counter there. The writer sets its own entry to a fresh counter and keeps the others from the version it replaces, after taking the pointwise maximum of both tips for a resolution, of the branch version and the resolution for a cleanup tombstone, or of the reused and held versions for a covering version ([Holds](#5-conflicts-collisions-and-holds)). Compared with this Mac's newest version of the record, sent or not, an arriving version is:

- applied if its vector dominates (≥ everywhere and > somewhere);
- ignored if it is dominated, or equal with the same digest;
- a conflict if it is concurrent, or equal with a different digest.

**Unsent changes.** A pending intent ([Sending](#4-sending-counters-heads-and-repair)) has no counter; for comparison it counts as its base vector plus an entry for this Mac above every counter. It receives a real counter only when built, after an applied [complete fetch](#transport-seam): the base vector with this Mac's entry set to that counter, and the content of its revision. That vector stays concurrent with any arrival found concurrent, which exceeds the base somewhere and lacks the new counter.

**Identical versions** are those whose content matches except `createdAt` and `updatedAt`: name, payload kind, components (names, values, filenames, mappings, masked flags), usage instructions, private notes, group, expiry, permission, and whether `deletedAt` is set (Correction C3).

### Heads (`SyncHead`)

```text
head = 01 | libraryID[16] | headID[16] | memberDevice[16] | memberAdmission[32]
     | counter[8] | epoch[4]                newest epoch the member holds
     | chainPosition[4] | chainDigest[32]  the statement at that position on the member's chain
     | writtenAt[8]
     | versionCount[4] | (itemID[16] | vectorCount[2] | entries | versionDigest[32]) * versionCount   sorted by item ID
     | branchCount[2] | (originID[16] | branchID[16]) * branchCount                                  sorted
     | messagePair                          over S("head") ‖ U
```

- The head digest is `H(S("head digest") ‖ U)`. A head is sealed under its `epoch`'s content key, and that `epoch` equals the record's plaintext `epoch`. A reader refuses a sealed head over 32 MiB + 28 bytes before opening it, and checks each count against the bytes left before allocating.
- The version list names, for each item this Mac has a version of, branches and tombstones included, its newest version confirmed saved in CloudKit (fetched, or sent and confirmed), never a held or set-aside one. Entries are sorted by item ID and unique; each vector follows the item rules except the writer check.
- The branch list names each open branch in the version list by origin and branch ID, sorted and unique. A branch is open until its resolution or cleanup tombstone applies.
- The decoder (T2) checks structure only: the limit, the epoch, sorted and unique entries, the vector rules, and each branch ID in the version list. Checks that need the listed items run in the receiver (T10a) once they are present: each pair's origin must be its branch item's `originID`. Whether every open branch is named cannot be decided from the head, so it is not checked; each Mac decides open branches from the items it holds.
- A head that breaks a rule is set aside.
- A head is saved under its head ID's record name at most once a minute after the Mac applies or sends something, and also just before a Leave and after an Add: as soon as CloudKit has every version that this Mac can still send, so that the new Mac sees the whole library in it. An upload that has reached its deadline is not waited for. Until that head is saved, this Mac sends no other one, because the new Mac could not tell it from the one that the Add names. A head whose counter is not above the last seen from that member is ignored. A listed version is present when this Mac's version dominates it or equals it with the same digest. One still missing 10 minutes after an applied [complete fetch](#transport-seam) produces a notice that changes from that member have not arrived; nothing is treated as deleted.

### Membership statements

```text
statement = 01
          | type[1]                         1 Found, 2 Add, 3 Remove, 4 Leave, 5 Rotate, 6 Recovery
          | libraryID[16]
          | position[4]                     Found is 0; otherwise the predecessor's position + 1
          | predecessor[32]                 zeros for Found
          | signer[32]                      the signer's admission; zeros for Found
          | createdAt[8]
          | var(body)                       at most 8 MiB, by type below
          | envelopeCount[1] | (recipient[32] | envelopeDigest[32]) * envelopeCount
          | recoveryEnvelope[32]            digest of the recovery envelope this statement issues, or zeros
          | messagePair                     over S("statement") ‖ U
          | approvalPair                    types 1, 2, 4, 6, and type 3 with recovery action 2;
                                            over S("statement approval") ‖ U
```

- The statement digest is `H(S("statement digest") ‖ U)`, and the record name is `s_` + Base32(digest).
- The envelope digest is `H(S("envelope digest") ‖ envelope)`. `recipient` is the recipient's admission. Thirty-two zero bytes mean the admission this statement creates: the founder in Found, the new member in Add.
- Display names are cleaned with `DeviceDisplayName.clean` and encoded as `var(name)`, at most 256 bytes; a reader refuses a name that is not UTF-8 or not already in its cleaned form, byte for byte. Found and Add cards are hybrid cards with platform 1 (Mac). Departed-version entries are `writerAdmission[32] | itemID[16] | versionDigest[32]`, sorted and unique. A Rotate's Leave digests are ascending and unique. Recovery keys are `p256[33]` (compressed SEC1) `| mlkem[1184]`, always followed by `anchor[32]` as the body's last field.

| Type | Body | Envelopes | Signatures |
|---|---|---|---|
| 1 Found | `founderCard[8570] \| headID[16] \| var(name)` | one, to the founder, holding epoch 1 | message + approval |
| 2 Add | `memberCard[8570] \| headID[16] \| enrollmentTag[32] \| enrollerHeadCounter[8] \| var(name)` | one, to the new member, holding every epoch in use | message + approval |
| 3 Remove | `target[32] \| exposure[1] \| newEpoch[4] \| count[4] \| departed entries \| recoveryAction[1]`, then recovery keys and anchor if action 2 | one per remaining member, ascending and unique by admission | message, plus approval when action 2 |
| 4 Leave | `reason[1] \| finalHeadCounter[8] \| finalHeadDigest[32]`; reason 1 Leave Sync, 2 join cancelled, 3 local erase, 4 identity reset | none | message + approval |
| 5 Rotate | `count[1] \| leaveDigest[32]*count \| newEpoch[4] \| count[4] \| departed entries \| recoveryAction[1]` (0 or 1); Leave digests ascending and unique | one per current member, ascending and unique by admission | message |
| 6 Recovery | `action[1] \| newEpoch[4]`, then recovery keys and anchor for actions 1 and 2; action 1 set, 2 replace, 3 remove; `newEpoch` 0 for action 1 | none for action 1; one per member for 2 and 3, ascending and unique by admission | message + approval |

`exposure` is 1 for "lost or out of control" and 2 for "replaced or reset" ([decision Q2](https://github.com/sudoHG/AskKey/issues/434#maintainer-decisions)). `recoveryAction` is 0 for none, 1 to clear and 2 to replace. `finalHeadCounter` and `finalHeadDigest` name the head the leaver saved just before its Leave; both are zero if it never wrote one.

**The chain rule.** A statement is valid only if its predecessor is valid, its position is the predecessor's plus one, its library ID matches, its signatures verify under the signer's card, and its signer is a current member of the set the chain produces up to its predecessor (ADR 0017 → Membership). Members are known by admission, which resolves to the card in their Found or Add. Checks that a statement's own fields decide run when it is parsed, before the chain rule: besides the layout rules above, a reader refuses a Remove whose target is zero, is its signer or receives an envelope, a Leave whose final head has only one of its counter and digest zero, a new epoch below 2, and a record whose `enrollmentTag` differs from its Add's or comes with another type. In addition:

- **Found**: position 0, signer zeros, and the founder's card signs. A position-0 statement other than the Found this Mac's chain starts from is ignored, not a fork.
- **Add**: the set has fewer than 8 members, no Leave is pending, the new card's device ID is no current member's, its `headID` was assigned by no earlier admission, and its `enrollmentTag` equals the record's plaintext tag. `enrollerHeadCounter` is the least counter of the head the signer writes next, which may have a higher one.
- **Remove**: the target is a current member other than the signer.
- **Leave**: it removes its signer at once and is pending until a Rotate lists it.
- **Pending Leaves** (amendment A1). While a Leave is pending, the only valid statements are another Leave and a Rotate that lists exactly the pending Leaves. Each member that applies a Leave appends that Rotate once it has *processed* every version the leaver's final head names (applied it, or found it dominated, conflicting, a collision, newer or set aside), or 10 minutes after an applied complete fetch if the head or a version it names is still missing or unprocessed; the tip lets one succeed. The 10 minutes run on this Mac's clock from the first [applied](#transport-seam) fetch that missed something and start again after a relaunch; the next applied fetch after them appends the Rotate, and the status names the leaver while a version its final head names stays missing. A Leave that names no head needs no wait. A Mac that is frozen, or lacks an epoch key, appends none by itself until that ends, because what the leaver wrote is still staged there; a person who removes a Mac meanwhile has the Rotate appended first. A Rotate with an empty list is valid when no Leave is pending; a branch choice uses one.
- **Departed entries** in a Remove or Rotate list the versions written by each departing admission that the signer applied and that were eligible just before the departure. *Applied* means the current version and the one replaced version that the signer still keeps, no earlier one; a Mac that is still at an earlier one withdraws it until the newer version arrives. The Rotate that lists a Leave also lists every version the final head names that its signer verified as eligible, whether applied, kept as a conflict side or held as a collision (Correction C4). An entry is 80 bytes, so a body holds about 104,000; if more would be listed, the signer keeps the longest prefix of the sorted list that fits the 8 MiB body, and a version left out counts as one no Rotate lists, or, for a Remove, as not eligible.
- **New epochs**: the epoch is the previous maximum + 1 for Remove, Rotate and Recovery actions 2 and 3. Their member envelopes go to exactly the member set after the statement, one each, holding the new epoch key and every epoch in use. *In use* means the newest epoch and every epoch that wraps a current item or a current member's head as the issuer last fetched them; departed heads do not count (ADR 0017 → Retiring an epoch). Every epoch that a send of the issuer's own unconfirmed items and head used is in use too ([Unconfirmed versions](#4-sending-counters-heads-and-repair)). When in doubt an epoch is in use: every one while a stored row that may stand for a record does not open or a record is set aside, since neither says its epoch, and every one since the admission of a member whose head is not here. An envelope holds 255 epochs, so with more in use it leaves out the oldest, which the members have from earlier envelopes.
- **Recovery key state.** Recovery action 1 or 2 or Remove action 2 sets a key; Remove or Rotate action 1 or Recovery action 3 clears it. Recovery action 1 is valid only when no key is set; Recovery actions 2 and 3, and Remove or Rotate actions 1 and 2, only when one is.
- **Recovery envelopes**: a Recovery with action 1 or 2, a Remove or a Rotate after which a key is set must issue one; otherwise `recoveryEnvelope` is zero.
- **The key's setter**, the signer of the statement that set the current key: its Remove, and the Rotate that lists its Leave, must use recovery action 1; every other Rotate uses 0.
- Two statements with the same predecessor are a **fork**.

**Tip.** A `SyncMember` record named `tip` with `epoch` 0, sealed under the membership record key over `01 ‖ position[4] ‖ statementDigest[32]`. It is unsigned, a serialization point and a hint; a tip naming no known statement is ignored (Correction C5).

**Appending.** The appender stores the exact signed bytes locally, then saves the tip under the change tag it last fetched (a new tip has none) with the statement and any recovery envelope, as one atomic batch that is never split, retrying until it succeeds or finds the tip moved. A tip already naming its statement means success. If the tip moved, it fetches, follows the chain, and appends again only if its statement is not on the chain and its change still applies. A retry resends the stored bytes and signs nothing. Appending again signs a replacement on the new predecessor, with every derived field recomputed (position, predecessor, `createdAt`, epochs, departed entries, envelopes, head counter) and nothing the person chose changed (type, target, reason, exposure, recovery action and keys, the new member's card). For an approval-signed statement, the flow's grant ([Where the gates apply](#9-where-the-gates-apply)) covers such replacements until the flow ends: its sheet closes, the management session ends or the App quits, or, for a cancelled join's Leave, the 24 hours of its consent are over ([Enrollment](#enrollment-pairing)). A changed choice, or a replacement after the flow ends, needs fresh system authentication. So does sending its stored bytes again: once no live grant covers it, the Mac drops the stored statement unless a complete fetch, or the record read under its name, shows it on the chain, and keeps only a Found, which a new consent sends. The grant is asked once more at the moment the batch is handed over. Except for a Found, a statement is sent only if it follows the tip that this Mac follows.

**Record contents.** A statement record has `body` (or `bodyAsset`) = the sealed statement, and `envelopes` = `u8(count) ‖ var(envelope) * count` in the statement's order; only an Add record carries `enrollmentTag`, equal to its statement's tag. A recovery envelope record's `body` is the envelope bytes, not sealed, so that a restore without member keys can open it. The tip has `body` only. A Mac keeps every field of each verified statement record in `sync_chain` for repair, and loads keys only from `sync_envelopes`.

### Admissions, epochs and eligibility

- An admission is current from its Found or Add until the Remove that names it or its own Leave. Its **epoch range** runs from the newest epoch at its admission to the newest epoch before it ended, or while current to the newest. Ranges come from the chain alone, so every Mac computes the same ones.
- A version is **eligible** if its writer's admission resolves, its `firstEpoch` lies in that admission's range and does not exceed the record's wrap epoch, and one of these holds:
  - the admission is current;
  - its digest is in the departed entries of the Remove that ended the admission, or of the Rotate that lists its Leave;
  - the admission ended with a Leave, and the head that Leave names (exact head ID, admission, counter and digest) lists this version's vector and digest (amendments A2, A3). Because the Rotate lists every such version its signer verified as eligible, this rule serves only members before that Rotate, versions the Rotate did not list (missing or unprocessed at the timeout, or left out for size), and a Leave no Rotate follows (the last member's, for a restore); it applies to each Leave of a run separately, and a Leave with counter 0 names no head. A Mac that cannot open the final head, such as one that joined after its epoch retired, holds any of the leaver's versions that no Rotate lists.
- A leaver's version that its final head does not name stays staged until the Rotate decides it, and is held if no member is left to append one. Every other version from an ended admission is **held** ([Holds](#5-conflicts-collisions-and-holds)). Exclusions are final: a version held at one departure never becomes eligible through a later statement or head.
- **Exposure.** A departed Mac whose range ended at epoch `L` could read every version whose `firstEpoch` is at most `L`, including those written before it joined, which its Add envelope opened; since a wrap epoch is never below `firstEpoch`, this covers every wrap it could open. A replacement counts only if first written above `L` (Correction C2).

### Envelopes

ADR 0015's hybrid sealing (`MessageCodec.parameters` and `MessageCodec.seal` in `Messages/SealedMessage.swift`), with sync labels and the library ID as scope:

```text
envelopeHeader = 01 | purpose[1] | recipient[16] | transcript[32]                    50 bytes
context        = envelopeHeader || libraryID || H(P || M || E)                        98 bytes
info           = S("envelope HPKE") || context
pskID          = S("envelope psk id") || context
psk            = K(Z, empty, S("envelope ML-KEM psk") || context, 32)
envelope       = 01 | E[1088] | hpkeEncapsulatedKey[65] | ciphertextWithTag
plaintext      = 01 | position[4] | predecessor[32] | membershipKey[32]
               | count[1] | (epoch[4] | epochKey[32]) * count                          ascending, 1–255
```

- Purpose 1 is a member Mac, 2 the recovery key, 3 local. `recipient` is the recipient's device ID, or the recovery recipient ID. `transcript` is `T` for an Add envelope, this Mac's admission for purpose 3, and zeros otherwise.
- `P` and `M` are the recipient's compressed P-256 agreement key and raw ML-KEM-768 key. `E` is the ML-KEM ciphertext and `Z` its shared secret.
- The sender is a single-shot `HPKE.Sender` with `.P256_SHA256_AES_GCM_256` in PSK mode and empty AAD, as ADR 0015 seals messages; opening uses `DeviceIdentity.decapsulate` and `openHPKE`, or the recovery software keys.
- `position` and `predecessor` are those of the statement that lists the envelope's digest. They are inside the sealed plaintext, so Apple never sees them, and a joining Mac or a restore can open the envelope before it can read that statement. The opener uses the keys only to read and verify that statement, and rejects the envelope unless the statement verifies, lists its digest, and has the same position and predecessor.
- **Purpose 3** re-seals the keys a Mac keeps when it retires an epoch, with the `position` and `predecessor` of its newest statement then. It is never uploaded, and is accepted only from `sync_envelopes` and only if that statement is in `sync_chain`.

### Recovery key

- **Format**: ADR 0012's recovery key, unchanged (`BackupRecoveryKey`: 128 random bits and a CRC-12, 28 Crockford Base32 symbols), generated in memory by the Vault (T14a) and never stored. A typo is reported before any network or crypto work.
- **Derivation** from the 16-byte secret `s` and the library ID:
  - P-256: for `c` = 0…255, `d = K(s, libraryID, S("recovery P-256") ‖ u8(c), 32)`. The first `d` that `P256.KeyAgreement.PrivateKey(rawRepresentation:)` accepts is the key; failing all 256 cannot happen in practice.
  - ML-KEM-768: `seed = K(s, libraryID, S("recovery ML-KEM-768"), 64)`, passed to `MLKEM768.PrivateKey(seedRepresentation:publicKey: nil)`. `SoftwareDeviceIdentity` already uses a 64-byte seed in CI.
  - Recovery recipient ID: the first 16 bytes of `H(S("recovery recipient") ‖ p256[33] ‖ mlkem[1184])`.
  - Anchor key: `K(s, libraryID, S("recovery anchor key"), 32)`.
  - Anchor: `MAC(anchorKey, S("recovery anchor") ‖ libraryID ‖ foundDigest ‖ prefix)`, where `prefix` is the setting statement's bytes from its format byte up to the anchor field. The prefix holds the type, position, predecessor, signer, body length and, for a Remove, the target and departed entries, so an anchor fits only the transition the person authorized (Correction C1). Envelopes and pairs come after the anchor, so nothing is circular.
  - The anchor binds the transition and its signer, not the envelopes; a sibling that signer signs gives it no more than ADR 0017 accepts, and a restore that sees both shows both.
- The keys are software keys, held in memory only while creating the key or restoring. The library ID in the derivation keeps one secret's public keys distinct across libraries.

### Enrollment pairing

ADR 0015's pairing, with a Mac responder, a sync link and transcript, and a second code (ADR 0017 → Joining a Mac, steps 1–6).

- **Link.** The prefix `https://askkey.sudohg.com/pair#` plus unpadded Base64url of 122 bytes:

  ```text
  link = 02 | sessionID[16] | qrSecret[32] | qrExpiry[8] | memberID[16] | H(L("QR card") || memberCard)[32]
       | 01 (purpose: sync enrollment) | libraryID[16]
  ```

  The text is 194 characters, under ADR 0015's 200-byte cap (QR version 10-M). The first 105 bytes are ADR 0015's payload, so card publication (kind 15, purpose 1) and the commitment check are reused. The iPhone parser requires 171 characters and refuses this link; the sync parser requires 194 and purpose 1. The prefix stays on `/pair`, whose CSP admits no outside script and which strips the fragment at once (`site/404.html` loads a third-party script). `pair.html` checks the fragment's length first and tells a sync link to paste it on the other Mac; its comment says so too.
- **Session.** A separate `SyncEnrollmentSession` runs ADR 0015's kinds 1, 2, 9, 4 and 5 with their payloads, PSK salt, lifetimes, late fetch, withdrawal and 10-minute session, reusing `PairingCode`, card publication, the payload codecs and the public `PairingDerivation`; a preparatory change moves only `PairingSession`'s private derivations into a shared internal file. The request carries the joiner's card and display name, the challenge the member's. `DeviceMessenger+Inbox.swift` routes pairing kinds to an active sync session too, and `MessageKind.canBeReceived(on:)` accepts kind 2 on a Mac only while it is a sync responder.
- **Transcript.** `T = H(S("enrollment transcript") ‖ link ‖ joinerCard ‖ commitment ‖ memberCard ‖ nonce ‖ joinerSecret)`, with ADR 0015's commitment `H(L("pairing commitment") ‖ sessionID ‖ joinerSecret)`. The library ID is bound through the link.
- **Codes.** Code 1, shown on the joining Mac after its reveal and typed on the member: `K(qrSecret, T, S("joiner code"), 4)` read as `u32` modulo 1,000,000. Code 2, shown on the member once code 1 matched and the member authenticated, typed on the joining Mac: the same with `S("member code")`. Entry follows ADR 0013 (white space removed, six ASCII digits, constant-time compare, the session ends on the third wrong entry). Codes appear only on these screens, never in notifications, logs, accessibility values or test identifiers.
- **Joiner confirmation.** After code 2 matches and system authentication succeeds, the joining Mac sends kind 3 in ADR 0015's layout through a new sync payload type with role 3 (sync joiner), with an approval pair over `S("enrollment confirmation") ‖ libraryID ‖ joinerID[16] ‖ T`. The member's confirmation is the Add.
- **Tag.** `enrollmentTag = H(S("enrollment tag") ‖ T)`, the Add record's plaintext `enrollmentTag`, lets the joining Mac find its Add before it holds any library key. Apple cannot compute `T`, because the QR secret never reaches CloudKit.
- **After kind 3** (amendments A6, A7). The joining Mac sends no kind 4 after kind 3, and the member may send one until it has verified kind 3: the PSK of both comes from the QR secret, which ends with the session (ADR 0015). Each side then keeps one durable **enrollment state** sealed in `sync_state`, written before it submits or appends anything, and deleted only at that state's end. Both sides compute the same **deadline**: the link's `qrExpiry` plus 24 hours. The member starts no Add in the deadline's last hour, and its state ends with the first complete fetch after that hour has begun. After the deadline the joining Mac's state ends only once CloudKit has said that there is no Add: a complete scan of the zone that began after it finds none, or the zone does not exist. A Mac without such an answer keeps its state. The member signs no Add after the deadline. Every state holds the library ID, both cards, both display names, `T` and the bound user record name, plus:

  | State | Side | Also holds | Ends |
  |---|---|---|---|
  | appending | member | the verified confirmation | the Add confirmed. Closed, by Cancel or by the deadline's last hour: the first complete fetch after that, and Remove is offered if the Add is on the chain. While this Mac has an open fork, needs a newer version, or is frozen after it signed the Add, that may be in what it does not follow, so the state stays |
  | awaiting Add | joining Mac | since when it waits, and the sealed kind 3 record until CloudKit has it: submitted again every few seconds, or once CloudKit's own wait is over, when the gate opens and after a relaunch, until the session's original expiry, and never signed again | its Add found, even after the deadline → pending merge. Cancel → cancelled, from which on kind 3 is not sent any more. The deadline without an Add, or the member's cancellation while the pairing session lasts → deleted, and the binding says `notAdded` |
  | cancelled | joining Mac | when the consent to one Leave (reason 2) ends that the authenticated Cancel recorded: 24 hours after it | its Add found → that Leave, without another question. The Add found and the consent over → a stored Leave is dropped, and pending merge again. The deadline without an Add, the member's cancellation while the pairing session lasts, another join or a founding that begins here, or no zone once the Add was found → deleted, with the binding |
  | pending merge | joining Mac | the plan's digests once ready; no deadline (ADR 0017 → step 8) | Merge commits, and `T` stays while it is a member, to reopen its Add envelope. Cancel, with fresh system authentication → cancelled |

  In the run that verifies kind 3, the member's consent authentication covers Found and Add. After a relaunch, resuming needs the management session, and fresh system authentication only for a Found or an Add that is not on the chain yet: once CloudKit has it, nothing is left to sign or to send. A cancel, or the deadline's last hour, closes the member's state for good: from then on no Add is signed or sent, also not one that is signed already, and a clock that is set back does not open it again. It then waits only for the fetch that says whether the Add is there.
- **The joining Mac's states.** Every change names the state that it comes from, and is refused over any other, because a scan can take minutes and the person can cancel meanwhile. The transaction that ends a joining Mac's binding, by an end above, its Leave or its own Remove, also deletes the enrollment state and everything that it read of the library, `sync_set_aside` as a whole; what an earlier membership left in the other tables stays.
  - *No Add* means that no record carries the tag, or only ones that do not open or that another Mac than the paired member signed. A record with the tag in a newer format, of the record or of the statement it seals, or a newer statement that the chain needs to reach the Add, is no answer: the state stays, after the deadline too, and says that an update is needed.
  - Waiting is cheap. This Mac asks for the tip record by name, every 10 seconds while the window that shows it is open and every 5 minutes otherwise. It scans the zone when the tip has changed since the last complete scan, at launch, after a wake and once an hour; once the Add is found, only at launch and when the tip has changed, so that a Remove ends the join. A scan that failed is tried again after a minute, then after twice as long each time, up to an hour, or at once when the tip has changed or the connection is back.
  - The Leave of a cancelled join is tried again in the same way while its consent lasts, and the state says why it did not get through: no connection, an open fork, a newer format. A member can remove this Mac instead. If the zone is gone while the merge is pending, the state says so, and Cancel ends it without a Leave.
  - **Starting again.** The first try often fails on the other Mac, and nothing tells this one. So while no Add was found, a cancelled join does not keep this Mac from joining or founding a library. Starting either first asks CloudKit: with no Add in a complete scan that began after the start, or without a zone, the state ends and the new flow goes on; with an Add, the Leave goes first; without an answer, the new flow does not begin, and says why. An Add that still comes later keeps this Mac on that library's list until a member removes it.
- **Platform.** Both cards must have platform 1 (Mac). Neither Mac adds a paired-device entry.

### CloudKit layout

- One zone per library, `library_<ID>`, in the private database. A Mac creates its sync engine only once it is a member: after Found is saved, or at merge commit (ADR 0017 → Layout).
- `CloudKit/schema.ckdb` gains three record types. No custom field is indexed, because zone fetches and fetches by name need no index (#281 failure 4); `___recordID` stays `QUERYABLE`, as in the existing types.

```text
RECORD TYPE SyncHead (
    "___createTime" TIMESTAMP, "___createdBy" REFERENCE, "___etag" STRING,
    "___modTime" TIMESTAMP, "___modifiedBy" REFERENCE, "___recordID" REFERENCE QUERYABLE,
    body BYTES, bodyAsset ASSET, epoch INT64, formatVersion INT64,
    GRANT WRITE TO "_creator", GRANT CREATE TO "_icloud", GRANT READ TO "_world"
);
RECORD TYPE SyncItem   ( the same fields and grants as SyncHead );
RECORD TYPE SyncMember ( the same fields and grants, plus enrollmentTag BYTES, envelopes BYTES );
```

- **Subscriptions.** A Mac has none until it is a member; the joining Mac and a restore poll. A member has one database subscription, ID `askkey_sync`, which the engine saves itself under `Configuration.subscriptionID` on its first fetch (P5). It made no subscription request on two later launches, and probably saves none when the account already has another database subscription; the inbox's are query subscriptions. So, after the first complete fetch of each engine, the App looks for that ID, and only when CloudKit answers that it does not exist saves a `CKDatabaseSubscription`, content-available only. It never compares or replaces an existing one.
- **Pushes** are hints only (#281); `DeviceServicesBackend.isPushHint` stays for inbox pushes. A sync hint, a `CKDatabaseNotification` with the sync subscription ID, triggers at most one coalesced sync fetch per 10 seconds. T1 saw three pushes, 14 seconds to 7 minutes 18 seconds after the write. The database subscription should fire for inbox writes too, as the ADR accepts (not verified).
- **Production order.** Record types cannot be deleted from Production. T18 imports the schema into Development and deploys it to Production. Unlike the inbox's query subscriptions (#290, #303), the database subscription needs no Development step (P5), so the Mac needs no development-signed build. A task that needs another field or record type after T18 stops and asks.

### Transport seam

The seam is in `AskKeyDevices`. Below it is CKSyncEngine with automatic sync off (decision 11, confirmed by T1), and nothing above the seam depends on that:

- `SyncTransport`: `fetch(zone:permit:limit:sink:)` pages changes into the sink and reports whether the fetch was complete; `send(_ batch: SyncOutboundBatch, permit:)` returns a per-record `SyncSendOutcome` (`saved(systemFields)`, `deleted`, `changedOnServer(SyncFetchedRecord)`, `failed(SyncTransportError)`); `fetchRecords(named:zone:permit:)`; `scanZone(zone:permit:limit:sink:)`, a plain full read; `createZone`, `deleteZone`, `libraryZones(permit:)`; `cancelAll()`.
- `SyncInboundSink`, the coordinator over the Vault: `stage(_ page:)` commits one page of records and deletions in one transaction; `saveTransportState(_:)` commits an engine state alone.
- `SyncFetchedRecord`: type, name, `formatVersion`, `epoch`, body bytes (asset already read), `envelopes`, `enrollmentTag`, and opaque system fields.
- `SyncOutboundBatch`: records to save, each with the system fields to save against; record names to delete (superseded recovery envelopes only, in their own batch), at most 200 records and 1 MB of `body` bytes; and `atomic`, true only for a statement batch: the tip, the statement and any recovery envelope, with any body over 900,000 bytes already in an asset. The transport never splits an atomic batch; a size refusal fails the append, which is shown.
- **Permits.** `SyncPermit` wraps ADR 0015's `DeviceSendPermit` with the library ID and the bound iCloud user record name; `SyncAccountPermit` omits the library, for `libraryZones` and a restore's scan before a library is chosen. Every sink call, apply transaction and "mark sent" checks the permit under the gate lock, and a stale completion is dropped (ADR 0017 → Delivery).
- **Without an engine.** `createZone`, `scanZone`, `fetchRecords`, `libraryZones` and statement batches work before an engine exists, through plain operations under the permit check: the founder's Found, the joining Mac's wait and cancel Leave, and a restore. They save with `.ifServerRecordUnchanged` and read a zone page by page. From the first `fetch` of a library on, its statement batches go through the engine. A transport is created with the last committed state and the library it belongs to, and starts without a state for any other. No library counts as fetched before its first `fetch`, the one with the state included. `InMemorySyncTransport` implements the same contract.
- **Timeouts.** Each `fetchChanges` or `sendChanges` call and each plain operation has a deadline of 600 s, not counting sleep ([Slow fetches](#4-sending-counters-heads-and-repair) get longer), a 30 s request timeout, and a resource timeout equal to the deadline; the inbox keeps its own values. CloudKit ignores the resource timeout while a large asset uploads, with the engine or without it (P3), so the transport enforces the deadline itself. At the deadline it cancels, which T1 saw end a send at once, and the call ends with `SyncTransportError.timedOut`, at most 10 s later even if the operation has not returned. From the deadline on, that attempt has no authority: its later pages, states and outcomes are dropped, even under a valid permit. A timed-out fetch or scan is incomplete and keeps the pages it committed. In a timed-out or cancelled send, records already reported keep their outcome, and the others are `failed`, although CloudKit may have saved them ([Unconfirmed versions](#4-sending-counters-heads-and-repair)).
- **Retiring an engine.** A call that ends early (a timeout, a cancel, a stale permit, a failed stage) retires its engine: from that moment nothing the engine delivers is staged or saved, a `stateUpdate` outside a call included. Once its call has returned, and never inside a delegate callback, the transport releases it and builds a new one from the last committed state, which delivers the dropped pages again (P12). Apple forbids two engines on one database in Production, so the process holds at most one, whatever the library. An engine whose call has still not returned after the 10 s is therefore not replaced: sync stops, every call fails with `notResponding`, and Devices says so, until the call returns or the App restarts.
- **Complete fetch.** Every page up to the server's current state is staged and the last transport state committed. That means: `fetchChanges()` returned without error after a `didFetchChanges` event, which is missing when the engine returns at once without an account; no event reported an error or a deletion for the library zone; if any page with records of the library arrived, a `didFetchRecordZoneChanges` event for it followed without error; and every `stateUpdate` delivered before the call returned is committed, except those of an engine that has not seen the zone yet. A fetch with no changes is complete without a zone event (P16 confirmed both).
- **A zone never seen.** An engine without a committed state says nothing about a zone that does not exist. It commits no state until a page with records of the library, or the zone's own result, has arrived; an empty page names no zone and is ignored. If its fetch ends without either and without an error, the transport looks the zone up with a plain operation, the fetch fails with `zoneMissing`, or `other` if the zone exists, and the next engine starts over.
- **A complete scan.** Its operations and the zone ended without error, no record in any page reported an error, every page is committed, and the last page had `moreComing` false. Every scan starts over a cleared stage, whatever ended the one before it.
- **Expired change tokens.** One reported by the call or by the zone's result restarts a fetch from no token, once within the call, reading the full inventory, keeping all verified local state, and reporting incomplete until that read ends. A second one fails the fetch. A fetch that has read the whole zone, from no token to its end, says so and names every record that it staged, because CloudKit reports no deletion from before in it: what it does not name may be gone ([Repair](#4-sending-counters-heads-and-repair)). A scan does not restart: it fails and is incomplete, because the pages it staged may hold records that no longer exist, and its caller starts a new one over a cleared stage. A stored state that no engine can start from counts as none.
- **Applied.** A complete fetch is *applied* once Receiving has processed every record it staged (applied, ignored, held, set aside, or kept staged by rule). A record whose apply failed is not processed and stays staged. Once it has failed in three passes in a row, each of which could still write to the database, it counts as kept staged by rule: every pass offers it again, Devices says so, and nothing is sent or repaired over it. A pass whose storage takes no write at all ends with an error and counts against no record. Until a complete fetch since launch or the last restart has been applied, and while a later fetch has staged records not yet processed, a Mac does nothing that relies on the local inventory, a record's absence or being current: no missing-version notice, repair, epoch retirement, content send, automatic purge or Leave-head timeout. Restrictions still apply. Evidence that this Mac's chain cannot reach is judged between the two: once the statements of a complete fetch are followed, and before its items apply, so that nothing which came with the evidence is applied first ([Freeze](#7-freeze-and-branch-choice)). Elsewhere, *after a complete fetch* means after an applied one.
- **Lifetime.** One owner in the App makes the coordinator, its schedule and the transport, and only while this Mac is a member of a library, the device services have its identity open, and the gate is open for the bound account; the flows that found or join a library ask it for theirs. Without a binding it makes none, so a Mac that is in no library makes no request for sync. A closed gate, another account, the end of the binding, a reset, a local erase or a quit ends them at once: from then on nothing that a call still learns is written. The next ones are made only once every call of the last ones has returned, from what is committed then, and an identity reset deletes nothing before that. What the last ones held only in memory starts over, as after a restart of the App: the ten minutes of a Leave, the hour after a large upload timed out, a fetch deadline that had grown, and the retries of changes that wait. Only the wait that CloudKit or the network asked for goes on, for as long as the binding is the same. Nobody waits for the check of the subscription, which writes nothing on this Mac. Checks of the account that find the gate open, wakes and pushes leave them as they are.

**The engine** (`CKSyncEngineSyncTransport`):

- One engine per (account, library), with `automaticallySync = false`, the subscription ID above, and `nextFetchChangesOptions` returning `scope: .zoneIDs([libraryZone])`. Fetches and sends carry an operation group at `.userInitiated` with the timeouts above.
- `fetchedRecordZoneChanges` → `stage`; `stateUpdate` → `saveTransportState`, which arrives after the pages it covers.
- **Untracked changes.** The engine's pending list is unused. The transport sets `state.hasPendingUntrackedChanges` for the length of each `sendChanges` call, because the engine asks for a batch only then; `nextRecordZoneChangeBatch` returns nil except during a `send`, when it returns that call's one batch, once, through `RecordZoneChangeBatch(recordsToSave:recordIDsToDelete:atomicByZone:)`, with `atomicByZone` true only for a statement batch. The engine asks again after each batch and gets nil, so each batch has its own `sendChanges` call and deadline. The permit and the attempt are checked under the gate lock immediately before the batch is returned; if either has ended, the answer is nil. The initializer with a `recordProvider` is not used: it can leave records out without an outcome.
- `sentRecordZoneChanges` → outcomes.
- `accountChange`: every engine without a state reports the sign-in of the user it finds, and only a sign-in whose record name is exactly the bound one is ignored. Any other sign-in, every switch, also to the bound user, and every sign-out stops the engine and closes the gate for a recheck. That transport uses its state no more; the next one starts from the state committed last, because only the bound account opens the gate for this library again. `sync_outbound` is offered again after sign-in.
- A deletion of the library zone → `zoneMissing` and the zone-lost state, also when the same event lists the zone as modified. The state that covers it is not committed, so the next fetch reports it again.
- On gate close the coordinator calls `cancelAll()`, which cancels plain operations and calls the engine's `cancelOperations()`; the transport itself only drops what arrives after the close. Engine traffic is exempt from the permit check at `CKDatabase.add` (ADR 0017 → Amendments → ADR 0015); plain operations keep it.

A `serverRecordChanged` result on an item or head stages the server's record and runs [Receiving](#3-receiving). CloudKit leaves the assets out of the server record in that error, so for a record with an asset the transport first fetches it by name, as part of the send. It reports `failed(recordMissing)` if CloudKit has no such record any more, and `failed` with the read's error if it cannot read it. A retry saves against the system fields of the record just staged, even when Receiving ignored its content. A save over a record that CloudKit no longer has is `failed(recordMissing)`, and the record is offered again as a new one. Our record is retried only if its version still dominates, or if it carries the same digest under a newer wrap epoch (a rewrap). If the server's record is held or set aside, our send waits and is shown with it until the person decides ([Holds](#5-conflicts-collisions-and-holds)).

### Local storage

**Migration `askkey-0004-sync`** runs for every library (ADR 0017 → Amendments → ADR 0001). It creates these tables and indexes only, with no backfill:

```sql
CREATE TABLE "sync_state"     ("key" TEXT PRIMARY KEY, "sealed" BLOB NOT NULL);
CREATE TABLE "sync_records"   ("item_id" BLOB PRIMARY KEY, "kind" INTEGER NOT NULL, "credential_id" TEXT UNIQUE, "sealed" BLOB NOT NULL);
CREATE TABLE "sync_inbound"   ("sequence" INTEGER PRIMARY KEY AUTOINCREMENT, "record_name" TEXT NOT NULL, "sealed" BLOB NOT NULL);
CREATE TABLE "sync_held"      ("item_id" BLOB NOT NULL, "digest" BLOB NOT NULL, "reason" INTEGER NOT NULL, "sealed" BLOB NOT NULL, PRIMARY KEY ("item_id", "digest"));
CREATE TABLE "sync_outbound"  ("sequence" INTEGER PRIMARY KEY AUTOINCREMENT, "record_name" TEXT NOT NULL, "sealed" BLOB NOT NULL);
CREATE TABLE "sync_chain"     ("digest" BLOB PRIMARY KEY, "position" INTEGER NOT NULL, "predecessor" BLOB NOT NULL, "sealed" BLOB NOT NULL);
CREATE TABLE "sync_envelopes" ("envelope_digest" BLOB PRIMARY KEY, "sealed" BLOB NOT NULL);
CREATE TABLE "sync_heads"     ("member" BLOB PRIMARY KEY, "sealed" BLOB NOT NULL);
CREATE TABLE "sync_recycle"   ("credential_id" TEXT PRIMARY KEY, "recycled_at" TEXT NOT NULL, "sealed" BLOB NOT NULL);
CREATE TABLE "sync_events"    ("sequence" INTEGER PRIMARY KEY AUTOINCREMENT, "sealed" BLOB NOT NULL);
CREATE TABLE "sync_exposures" ("entry_id" BLOB PRIMARY KEY, "sealed" BLOB NOT NULL);
CREATE TABLE "sync_set_aside" ("record_name" TEXT PRIMARY KEY, "sealed" BLOB NOT NULL);
CREATE INDEX "sync_inbound_record_name" ON "sync_inbound"("record_name");
CREATE INDEX "sync_outbound_record_name" ON "sync_outbound"("record_name");
```

| Table | Holds (inside `sealed`) |
|---|---|
| `sync_state` | the binding (library ID, an ID of its own, bound user record name, own admission, the statement followed last and the one up to which departures are applied, state: joining, member, left, removed, reset or `notAdded`, the branch digests chosen at forks, freeze reason, the founder while it founds, and whether a founder has still to be offered a recovery key), kept once it has ended, except by a join that was cancelled before its Add was found; the enrollment state; the transport state; the counter's database copy, and this Mac's highest entry in anything fetched; the records whose apply keeps failing; the statement and recovery envelope records that need repair, each with its last repair time; when a complete fetch was last applied, which is the last sync; a pending plan's digests; the current recovery envelope's bytes; a pending recovery-key marker (a statement digest only) |
| `sync_records` | per item: the applied version (signed bytes, digest, vector, `firstEpoch`); the wrap epoch and system fields; the synced permission; the base permission, restriction reasons and any Hide intent ([Permissions](#permissions)); the fallback version; the deletion marker; the last repair, with its time, its version and the epochs it may be under. Branches are rows of kind 3, marked closed by a resolution or cleanup. The mapping is kept after this Mac leaves, until it [becomes a member](#local-storage) again |
| `sync_inbound` | staged records not yet processed, statements that wait for a predecessor or lie below a child the Mac does not follow, and a leaver's versions until its final head or Rotate decides them |
| `sync_held` | held arrivals (collisions, ended admissions, newer formats), with the decision and covering version once made. A row that does not open stops nothing: its plaintext columns keep the version out, undecided, until the version is held anew from what this Mac still has of it, or from its next arrival |
| `sync_outbound` | every send: per item at most one built version awaiting confirmation and one pending intent with its content revision; statement batches; resolution and disposition plans. Rewraps and repairs have no row: they follow from `sync_records`, `sync_state` and the chain. An item's row names its library: what an earlier one left is neither built nor sent, and goes when this Mac [becomes a member](#local-storage) again |
| `sync_chain` | every verified statement with every field of its record, the first of each branch the Mac does not follow included |
| `sync_envelopes` | this Mac's own envelopes: those issued to it, and its purpose 3 re-seals |
| `sync_heads` | per member, the last head read, which after a Leave is the final head, with its record's system fields; what its heads last said about the chain; and the epoch its last head names while that is beyond this Mac's |
| `sync_recycle` | the local clock of each active recycle episode (decision 8) |
| `sync_events` | applied remote changes: at most 256, kept 90 days, like access records |
| `sync_exposures` | Credentials to Change entries and their state, each departure with its library |
| `sync_set_aside` | records that did not open or verify, and whether the person chose Ignore |

- Every `sealed` value is AES-GCM combined under the local table key, with `AAD = S("local row") ‖ table name ‖ 0x00 ‖ var(each plaintext column, in declared order)`. Text is UTF-8, integers `u64`, blobs raw, and NULL is `var` of nothing preceded by a 0 byte (1 for present). This seals credential material and authenticates every row (ADR 0017 → Amendments → ADR 0001); a row that fails to open is refused. A refused `sync_records` row concerns its own item alone: a pass goes on without it, what arrives for the item fails, and Devices names its credential, which keeps the permission stored in its own row. A refused `sync_heads` row concerns its own member alone: it counts as missing, Devices names the member, and the next head read replaces it. Without a final head, the leaver's versions wait for the Rotate or are held. Each payload starts with its version. `AUTOINCREMENT` tables insert an explicit `sequence`, the current maximum plus one, inside the writing transaction, so the AAD can include it.
- `sync_recycle.recycled_at` and `sync_records.credential_id` are plaintext for queries, and show no more than the `credentials` table does. A query that selects by one opens each selected row before acting on it.
- **Credential rows and the name index are unchanged**; a row's `permission` follows [Permissions](#permissions).
- **Recycle clock.** A remote recycle or tombstone of a credential not in the bin writes `recycled_at` = now. An apply to a credential already in the bin never moves its clock: if it has no clock row, the apply first writes one with the row's current `deleted_at`. Any restore, local or remote, deletes the clock row in the same transaction. The deletion marker lives in `sync_records`, not here.
- **Becoming a member.** The transaction that makes this Mac a member, of a library that it founds, joins or joins again, first clears what an earlier membership left: every row of `sync_records`, `sync_held` and `sync_set_aside`, and the items' rows of `sync_outbound`. Under a new admission an old version would count as confirmed, a credential bound to an old item would never be published, and an old intent would publish old content. The rows go unopened, so one that does not open stops nothing. Before that transaction they stay: a join that is given up leaves this Mac as it was, and the merge plan reads the mapping. A Mac that is a member of the library already clears nothing.
  - `sync_recycle`, `sync_events`, `sync_exposures`, the counters and the writer mark stay. The same transaction first settles what depends on the rows that go. Every recycled credential that has a record starts its recycle clock anew, because an undecided conflict in it may have been all that kept the credential from the purge. Every entry of `sync_exposures` stores the name and the "replacement saved" that it shows, a rename that was not sent included.
  - The undecided conflicts, holds and collisions end with the rows, some with content that exists nowhere else: every one at a founding, and those of another library at a join. A change of this Mac's that a Keep put on a branch ends at either, until it is confirmed, because no library has it. The person is told how many before. Where this Mac joins the same library again, its held versions come back, but Discard may no longer find the version from before a withdrawn one.
  - A founding reads none of these rows. Every credential gets a new random item, and its permission is the one of its own row as it stands, a cap of the earlier membership included, so it is never wider than what agents see at that moment.
- **Purge.** `purgeRecycledCredentials` selects rows with `deleted_at IS NOT NULL` and `coalesce(sync_recycle.recycled_at, deleted_at)` on or before the cutoff, opens each `sync_recycle` candidate first, and returns the purged IDs so their tombstones can be queued. On a member, each automatic purge (the workspace load's and `purgeExpiredRecycledCredentials`) first fetches, as a send does, but only with a fetch that starts after the purge is due, and runs only once that fetch is complete and applied. It skips a credential whose item still has a staged record: an applied fetch keeps some by rule, and that one may be its restoration. A member whose sync coordinator does not run purges nothing automatically, and one with nothing due does not fetch. A binding that does not open counts as a member's.
- **Keychain.** Two new `DeviceKeychainAccount` cases under the App service, with the pinned App-only ACL and the account-bound `DeviceKeyBlobAuthentication` (`Vault+Devices.swift`): `sync-writer-mark` = `01 ‖ deviceID[16] ‖ mark[8]`, the writer counter's high-water mark; and `sync-allow-remote` = `01 ‖ libraryID[16] ‖ flag[1]`, Use Allow from other Macs. A missing, unauthenticated or other-library value reads as off, and Devices says so. Every new binding (founding, merge, Start Over, a restore's founding) writes it, on unless the person turned it off in that authenticated flow. A Keychain value is written before the SQLite commit that relies on it, so a failure leaves the stricter state.
- **Schema states.** 0004 runs after 0003 is complete, in one transaction. `hasComponentMetadataColumn` comes from 0003's completion, not from "current" (`VaultStore.swift`), and a 0004 database error is no component-metadata issue (`VaultStoreComponentMetadata.swift`). A failed 0004 leaves the library at 0003, opening, writing and purging as today with agent access unpaused, and sync shows a storage message until a later launch succeeds. Nothing reads a sync table unless the schema is current.
- **Downgrade.** `CurrentLibrarySchema.opening` gains the new current state (0001–0004), and `expectedSchema` the sync tables. A build without 0004 already refuses the unknown history with ADR 0001's message, which a frozen copy of the 0003-era check proves. No release is cut from `main` until T18 passes (Q3).
- **No-key discard** (`VaultBootstrap`, ADR 0001): an empty first-creation library at 0004 is discardable as at 0003 unless a sync table has a row.
- **Erase and reset.** Local erase deletes the database, with every sync table, and both keychain items. Identity reset deletes the envelopes, the enrollment, the engine state and both keychain items (`deleteDeviceItems` covers every `DeviceKeychainAccount`), and keeps credentials and the item mapping. Of a library that this Mac was still founding or joining it leaves nothing but the ended `binding`. Each first tries a Leave ([Removal](#6-removal-leaving-erase-and-reset)).

### Permissions

- **Base and reasons.** For every credential bound to an item, `sync_records` keeps the **base** permission, this Mac's under decision 2, and a set of **restriction reasons**, each with its cap:
  - `freeze`: Ask every time, on every bound row while frozen, when Use Allow from other Macs is on. For this cap alone, a missing, refused or other-library value counts as on, although it otherwise reads as off ([Local storage](#local-storage)), so a frozen Mac caps Allow unless the setting reads explicitly off;
  - `withdrawn`: Hidden, while a held version this Mac had applied is undecided;
  - `conflict`: the permission the conflicting version carries, while that conflict is open;
  - `collision`: the permission the held arrival carries, while that collision is open.

  The row's `permission` is the strictest of the base and every cap (Hidden, then Ask every time, then Allow), recomputed in the transaction that adds or removes a reason or changes the base, through the background gate, with revalidation when it lowers. Nothing is ever restored by comparing values. Every existing reader of the row fails closed unchanged, and losing the sync row leaves the restriction in the row.
- **Under a reason.** A dominating version that applies, or whose restriction applies alone while a freeze holds its content, sets or lowers the base. A conflicting version's restriction is a `conflict` reason instead, because its resolution decides; its recycle and shorter expiry go into the row until the resolution sets both, never into a pending intent's revision. A local permission change sets the base, so during a freeze an Allow takes effect at the thaw and a Hide at once. While a hold, conflict or collision is open, the credential takes only its choices and Hide; during a local-only conflict it also takes edits to this Mac's revision, which keep the original base and the `conflict` reason ([Conflicts](#5-conflicts-collisions-and-holds)).
- **Explicit Hide.** A local Hide also records a **Hide intent**, apart from the base, the reasons and any selected content, and the row stays Hidden while it is outstanding. It is published at once, while a conflict or collision is open as a restriction-only version of this Mac's side (its branch, or the original), leaving the conflict open; a send that meets a held record waits with the hold. Until the intent is fulfilled or the person unhides here, every resolution, Keep, Keep the Other's or Discard this Mac publishes carries Hidden, a toggle leaves the row Hidden, and a remote version that applies without Hidden gets Hidden published over it. It is fulfilled once a confirmed version carrying Hidden is the item's current version with no conflict, hold or collision open. A branch that a cleanup tombstone closed counts as open here until the current version has taken the branch in, or is the resolution that the cleanup names or a successor of it. A version of this Mac's own has taken in what it was built on, whatever counter its new entry has.
- **What applies and what is published:**

| Event | Use Allow from other Macs on | Off |
|---|---|---|
| A remote version applies; Keep; Keep the Other's | base = its permission | base = Hidden if it is Hidden, otherwise Ask every time |
| Local create | publishes the chosen permission | publishes Hidden if chosen, otherwise Ask every time |
| Local Hide · unhide | publishes the new permission | publishes Hidden · Ask every time |
| Local Allow ↔ Ask every time | publishes it | publishes nothing |
| Local content edit; Keep This Mac's | publishes the base | publishes the intent's outbound permission, else the synced permission it replaces |
| Merge link | base and published: the stricter of the two | base: Hidden if either is, otherwise this Mac's own; published: the stricter |
| Restore | Ask every time, Hidden kept | the same |

  A local change sets the base to the chosen permission in either mode. Keep and Keep the Other's publish that version's content unchanged. Turning the setting on sets each base to its applied version's synced permission. Turning it off leaves the base unchanged, except that while frozen every Allow base first becomes Ask every time, so the Mac keeps its current permissions (ADR 0017 → Use Allow from other Macs).
- **Allow needs authentication.** On a member Mac, creating a credential always needs the management session; the empty-library exception in `performCredentialCreation` stays only on a Mac in no library, whose upload a later founding or merge authorizes.
- **Version-bound writes**, with or without sync. Every management write naming a credential (editor save, inspector permission, group assignment, recycle, restore, delete) passes the row authentication tag its view loaded; `performCredentialMutation` compares it inside the gate and throws `credentialChanged`, as agent writes do with `expectedUpdatedAt`, so a stale editor never writes an old permission back.

### State machines

#### 1. Founding and adding a Mac (member)

| State | Entered by | Leaves to |
|---|---|---|
| link shown | Add a Mac to Sync… in the management session. Uses the library ID, or draws one if this Mac founds. Creates identity, inbox and subscriptions if needed. Publishes the card (kind 15, purpose 1) | request frozen; cancelled |
| request frozen | the first verified request (ADR 0015 step 4). The member sends the challenge | reveal verified |
| reveal verified | a reveal matching the commitment | code 1 entry |
| code 1 accepted | code 1 matches | consent |
| consent | one sentence that the named Mac will read every credential and removal can't take that back. **Add** → fresh system authentication (kept for this session only) | showing code 2 |
| showing code 2 | the authentication succeeded | appending, on the joiner's verified kind 3 |
| appending | persists the enrollment state. **A founder** writes `sync-allow-remote`, creates the zone, appends Found through plain operations, and creates its engine. Rechecks the limit and that no Leave is pending; appends the Add with `enrollerHeadCounter`; uploads the credentials and groups that it has not sent yet, for a founder all of them, showing progress; saves a head whose counter is at least that one, which an [unconfirmed](#4-sending-counters-heads-and-repair) record that has timed out does not hold up. After a relaunch, resuming needs the management session, and fresh system authentication only while the Found or the Add is not on the chain | added; the limit message |
| added | the Add batch is confirmed | done; a founder is offered a recovery key |

Before kind 3, cancel, expiry, the third wrong code, management lock, an account change or the gate closing ends the session, appends nothing and sends a cancellation (ADR 0013 step 6); an open sheet keeps the management session alive. After kind 3, Cancel or the deadline ends the appending state ([Enrollment](#enrollment-pairing)), and no Add follows. A founder that cancels after Found keeps a one-member library. Once the Add is saved, ending the session undoes nothing: the joiner leaves, or a member removes it.

**Founding** is an operation of its own, which the first Add, Start Over and a restore share. The `binding` row keeps the founder's card, head ID and display name until this Mac is a member, and `sync-allow-remote` is written before it, so a founding goes on after a stop at any point with the same library and the same answer. The library goes into the iCloud account that was verified before the person was asked, or nowhere. Once a Found is stored, CloudKit may have it: it is sent again with the same bytes and never signed anew. The tip and the statement are read by name first, because an answer may have been lost. When the Found is on the chain, one transaction lists every credential, recycled ones included, binds each, and makes this Mac a member, so a credential created meanwhile is either on that list or records its intent. From then on the upload needs nobody.

The person can give a founding up. Before a Found was stored, the binding goes with its rows. Afterwards it goes only once CloudKit has answered that the zone does not exist, or a complete read has shown that the Found is not there; while it cannot answer, the founding stays. With the Found in CloudKit the library stays, with this Mac alone, and the founding is offered again.

#### 2. Joining and the merge plan (joining Mac)

| State | Entered by | Leaves to |
|---|---|---|
| link entry | Join a Synced Library… in Devices or on the first-run page, in the management session (which the first-run page opens with system authentication), on a Mac in no library. **Continue** creates identity, inbox and subscriptions if needed | pairing |
| pairing | ADR 0015's responder steps, then the reveal sent | codes |
| codes | code 1 shown; the code 2 field enabled | authenticating, when code 2 matches |
| authenticating | fresh system authentication; the approval-signed kind 3, submitted once the awaiting-Add state is persisted. Before this, no approval-key signature exists | waiting for library |
| waiting for library | asks for the tip, and scans the bound zone with plain operations when there is a reason to ([Enrollment](#enrollment-pairing)), until an Add with its `enrollmentTag` appears, or a scan that began after the deadline finds none. Persisted across launches | planning; cancel |
| planning | opens the Add envelope; follows the chain from Found, taking at each fork before its Add the branch that leads to its Add, as if chosen ([Freeze](#7-freeze-and-branch-choice)), and after its Add every verified successor present, requiring its admission current and no fork; checks that the Add's signer card equals the paired member's card byte for byte and that the Add lists this envelope's digest; verifies every item and the member's head with counter ≥ `enrollerHeadCounter`, and waits until every version that head lists is present. Writes nothing | plan ready; "changes from <Mac> haven't arrived" after 10 minutes |
| plan ready | the plan below, persisted as digests across launches | committing; cancel |
| committing | **Merge** → fresh system authentication → fetch; follow the chain to the tip again (the same branches before its Add, admission current, no fork after it); recheck the remote inventory digest and the tip; write `sync-allow-remote`. Then one SQLite transaction under the exclusive change recomputes the local inventory digest (both as below) and writes the library's credentials, the mapping, base permissions and this Mac's queued versions. Any changed digest asks again. The engine starts | member |

**Plan rules** (ADR 0017 step 7). The library's credentials are its eligible versions of kind 1 that are no tombstone. When two have one name, it belongs to the lower record name, as in [Receiving](#3-receiving). A version that is held, that waits for a final head or a Rotate, or that needs a newer reader is counted and stays staged. Each local credential, whatever agents may do with it, ends in the first of these ways that fits:

- **Linked:** one in use here, to an identical one of the library's with its name or, if a different one has that name, with the name of a candidate (below), up to the first that is free. Own names go first, and a library credential takes one local credential. Identical means ADR 0012's rule, with text values equal to the byte, because the library's content replaces this Mac's. Only the original counts, never a branch.
- **Given up for the library's:** one in this Mac's Recycle Bin, by the same search. Its row goes, and the library's arrives as on a Mac that has no copy, so a copy that was deleted here changes nothing on the other Macs.
- **Added as recycled,** with its local recycle time: every other one in the Recycle Bin, and one in use whose kept mapping, if it is of this library, names an item that the library has deleted, by an eligible tombstone. Nothing else is taken from the mapping: a credential that was deleted here for good comes back if the library still has it.
- **Added:** every other one.

An added credential gets a new item. It keeps its name unless the library has that name, or a version that is held or waits and can be read. Then it is renamed `<name> (<this Mac's name>)`, then `<name> (<this Mac's name> 2)` and so on, shortened to fit like ADR 0012's candidates: the first that is free there and on this Mac. This Mac's name is the one in its Add, without the characters that a credential name may not hold, a joiner for example, or "Mac" when nothing is left. A credential that cannot be sent as it is (a denied mapping, content that a version may not have, or over the writer's cap) is also listed as not synced: it is bound, and its create waits until the person has changed it.

Where a linked pair differs:

- **Permission:** the stricter of the library's and what the person chose here: the stored base, Hidden after a Hide, or the row's permission if no record of the credential opens. A cap that an earlier membership left (`freeze`, `withdrawn`, `conflict`, `collision`) is nobody's choice, and a link publishes none.
- **Expiry:** the earlier one; none is the latest. Permission and expiry are published after the commit where they are stricter than the library's, whatever Use Allow from other Macs says ([Permissions](#permissions)).
- **Group and recycle state:** the library's. A credential in the library's Recycle Bin moves to this Mac's, where its 30 days start with the commit. In the plan, an open branch that deletes or recycles the library's credential counts as that, because its conflict puts the credential in this Mac's Recycle Bin too. An earlier expiry that an open branch brings is not listed.

These four are listed, with both permissions, the earlier expiry and the library's group. The spelling of the name, the payload kind, the masked flags and the created and updated times are the library's, unmentioned. **Use Allow from other Macs** starts on and can be turned off here.

**Digests.** The remote inventory digest covers the tip, the number of item records that only an update opens and, for each other one, its name, version digest and verdict, because a final head changes a verdict without moving the tip. The local one covers the ID and authentication tag of every credential row, the permission above and the stored group list. Equal digests give the same plan, except for the number of decisions of an earlier library that end, which can only fall while this Mac joins. So only the two digests are stored.

**The merge's transaction** refuses a binding that is frozen or does not wait to merge. It makes this Mac a member, which clears what an earlier membership left ([Local storage](#local-storage)). A stored group gets an item unless the library has one of that name. The library's groups, its other credentials and tombstones, its branches and its cleanup tombstones apply as in [Receiving](#3-receiving), so an open branch is a conflict here at once. Only then do the linked credentials queue what they publish: a branch that this Mac wrote in an earlier membership would count as covered by it, and its conflict would never open. Each of their rows then takes the limits of what is published and of every decision that is still open, because a cleanup tombstone has set it to those of the library's version. The transaction signs nothing and writes no `sync_events`, because the person has just confirmed all of it. The staged records stay: the first pass ignores what the merge applied and decides what it left.

Limits: an empty group here whose name the library has too is the library's, so agents here may not see it until it has a member they see. A linked credential whose expiry an undecided conflict of an earlier membership shortened keeps that expiry. When a linked credential with a branch of this Mac's own publishes something stricter, the other Macs count that branch as covered and stop asking; the conflict stays open here, and the decision is published from here.

**Cancel**: before kind 3 it sends a pairing cancellation, and asks for nothing. After kind 3 it needs the management session and system authentication, and follows the [enrollment states](#enrollment-pairing): it records the consent to one Leave (reason 2) for 24 hours. Before the Add is found this Mac goes on looking for it until the deadline, and is in no library for the person; once it is found, any plan is deleted and the Leave appended. Its envelopes go with the end of the binding. If the Leave does not get through while the consent lasts, it says a member must remove it, and offers the merge and Cancel again. The local library stays exactly as it was.

#### 3. Receiving

Per fetch:

1. **Stage** each page (records and deletions) in one transaction, under the permit check. The engine state that covers it follows in its own.
2. **Chain first.** Open every new statement, check its binding, verify it under the chain rule, store it with every field of its record, and detect forks. Below a child the Mac does not follow, nothing is checked, because a departed Mac can extend such a branch without end; a refused statement is set aside, and those after it stay staged, because a good copy of it may still arrive. The tip is read when appending. A staged statement whose row does not open is let go and read again by name, and so is a stored append that is not on the chain, because an answer can be lost and a fetch leaves out what this Mac saved itself; that settles it and never sends it. Until the server has answered, this Mac does not know the chain to its end. When the staged statements take several windows, an end of the binding or an own append found in one of them counts only after the last, because a later one may hold the fork that puts it in question. A Remove, or the Rotate that lists a Leave, adds the `withdrawn` reason to every credential whose applied version the departing admission wrote and that is not eligible. An open name collision whose version is no longer eligible becomes a hold at once, frozen or not. A choice that leaves the branch this Mac had followed does the same to what that branch brought ([Freeze and branch choice](#7-freeze-and-branch-choice)).
3. **Heads.** Open; check the binding; verify; ignore stale counters, except that this Mac's own queued head, fetched back unchanged, confirms its send; compare chain positions and digests ([Freeze](#7-freeze-and-branch-choice)); note newer epochs. A departed member's head counts only as its final head; one naming a rejected branch counts as not updated, which does not concern the final head that a Leave names.
4. **Items**, each staged record in turn:
   1. Open; a record that does not open, or whose writer the chain does not name, stays staged until the chain is *current*, then is set aside. It is current for a record once a complete fetch is followed to its end, with no statement in a newer format, no envelope for this Mac missing, no staged statement that could still join or does not open, and no open fork, and the record's epoch is not beyond the chain's. A record without a valid name or a body is set aside at once, unless its format is newer.
   2. Check the binding and the library ID; resolve the writer's admission; verify the pair under its card; check `firstEpoch` against the writer's range and the wrap epoch; validate the content, unless its format is newer. Any failure sets the record aside. A version that this Mac already holds from an ended admission is held again, also where a choice left its writer or its epoch out of the chain: its digest covers everything that is signed, and the bytes that verified when it was held stay, whatever signatures a later copy has.
   3. Classify. Two cases come before the covered check: a cleanup tombstone is classified against its own branch record only, and an arrival with the digest of this Mac's applied version of the record goes to the wrapping rule in step 4. Otherwise an arrival is *covered* (dominated by this Mac's newest eligible version of the record or, for a branch, of its origin, or equal to it with the same digest, or, for a branch, dominated by a version of it that this Mac applied or built; ignored whatever its writer, so never held); eligible; staged (a leaver's version its final head does not name, until the Rotate); held (an ended admission's version that is not eligible); or newer. Only eligible versions go on, and a same-digest arrival only to the wrapping rule.
   4. Compare vectors with this Mac's newest version of the record, or, for a branch, of its `originID`; a cleanup tombstone only with its own branch record ([Resolution plans](#5-conflicts-collisions-and-holds)). An arrival with the applied version's digest under a newer wrap epoch only refreshes the wrapping fields, and under the same one only the system fields; under an older one it is ignored and queued for repair.
5. **Names.** Before inserting any row, decide name ownership for the fetch's eligible arrivals against the name index, which covers recycled credentials. An arrival whose name another credential here holds is held as a collision; among arrivals sharing a free name, the lower record name in ASCII order wins. Renames that form a cycle apply in one transaction through a temporary index value.
6. **Apply**, one version per transaction under the background gate:
   1. **Restrictions** of a version, other than a cleanup tombstone, that dominates or conflicts with this Mac's apply at once ([Permissions](#permissions)): hide, recycle, a synced Allow turned into Ask every time, a shorter expiry; also on this Mac's row when the arrival is held as a collision, and a branch's on its origin's credential.
   2. **The version rule.** An applied version goes through `performCredentialMutation` with the background gate. The same transaction sets the base by the permission table, updates `sync_records`, keeping the replaced version as the fallback if it came from another admission, and appends to `sync_events`. A branch creates no credential; it is shown as a conflict on its origin.
   3. **Revalidate** as a local change does: cancel pending requests (`brokerRequests` and `approvalRequests`), remove timed allowances, stop prepared runs before the final launch check, revoke delivered files, and fire the catalog-change notification.
7. **After the fetch**: retry held arrivals whose name became free, and build branches from the revisions of pending intents found in conflict. After a complete fetch, also start each head's 10-minute missing timer and each pending Leave's final-head timer, and schedule repairs.

**Background gate.** `AgentAccessGate` gains a background exclusive change. An agent operation that starts during one waits up to 10 seconds instead of failing with `agent_access_paused` (ADR 0017 → Amendments → ADR 0002), then fails with `request_rejected` as `beginSpawnAuthorization(waitForExclusiveChange:)` does. Each covers one version, rename cycle or change of reasons.

**Tombstones and recycling.** A remote tombstone or recycle moves the credential into this Mac's Recycle Bin and starts its local clock ([Local storage](#local-storage)), keeping the deletion marker even when no copy is left; the copy is purged 30 days after that clock. Any purge of a credential whose item is not yet a tombstone publishes one, or the recycled content would return on every later join or restore. Restoring a credential whose item holds a tombstone creates a new item. An arrival never recreates a credential this Mac deleted for good, and an eligible version of it with content that dominates what this Mac knows is dropped once it has closed the conflicts it decides and the holds it covers; while frozen it stays staged.

**Groups.** A group from another Mac enters the stored group list, shown to agents only once it has a visible member; an item flag, set only for groups created here, lets an empty group appear in the catalog and agent organization. Same-named groups collapse. `present` false removes the group from the stored list only; credentials keep their group until their own versions change it.

#### 4. Sending, counters, heads and repair

- **Before every send**, have a complete fetch since launch and follow the chain. Send only under the newest epoch, with no Leave pending (its Rotate goes first), when not frozen for content, and when no verified statement or head shows a position or epoch beyond this Mac's. A frozen Mac sends its restriction-only versions all the same, whatever froze it, and no head.
- **What a save replaces.** The record this Mac last saw under the name, if the version to send dominates that record's version, or is the same one under a newer wrap epoch. Any other record is read by name first and goes through Receiving, as one does that a save meets on the server; then the version still dominates and is sent again, or it is this Mac's side of a conflict. A version that has met another record three times waits for the next scheduled fetch. Nothing is saved over a record that this Mac has not taken in: a held one, one set aside that the person did not ignore, one that stays staged by rule, such as one in a newer format, and one whose apply fails.
- **Local changes.** On a member, every Vault change path updates the item's intent in the transaction that writes the change: creation; `performCredentialMutation`'s callers (edits, permission, metadata, group assignment, recycling, imported-bundle replacement); Recycle Bin restore, permanent delete and both purges; group create and delete, a delete also updating every credential it ungroups; the agent commits of text writes, file writes and organization; and backup import. The sync apply path passes none, so nothing sync writes echoes back. Intents are captured, not diffed from `sync_records`, so a purge cannot lose its item ID and a restriction reason is never mistaken for a local Hide.
- **Intents.** Each item has at most one pending intent: the item ID (new for a new credential or group), the credential ID, the base version (digest and vector), the **content revision** (the credential or group object as of the latest local content change, expiry included, or none), the outbound permission (by the permission table, at the change), the recycle state, and create or delete. A later change keeps the base, replaces the revision if content changed, and replaces the permission and recycle state; a delete overrides the rest, and an unbuilt create and delete cancel out. Incoming restrictions change the row, never the revision. Building, after a complete fetch and under the newest epoch, takes the content from the revision (or the base version), assigns the counter, signs, stores the built version and clears the intent in one transaction; a later change starts a new intent on it.
- **Restriction-only versions.** A frozen Mac, a credential over the writer's cap, and one whose newest content is a large unconfirmed upload ([Unconfirmed versions](#4-sending-counters-heads-and-repair)), publish a restriction as this Mac's applied version with only permission, recycle state or expiry changed, never queued content. The intent stays, its base moved to the restriction-only version once that is confirmed.
- **Counters.** No counter is assigned in a process before one fetch completes. The process's first counter is above the keychain mark, the database copy and this Mac's highest entry in any fetched vector or head; each later one adds 1. The mark is the highest reserved counter: before using a counter `n` above it, the Mac writes `mark = n + 1023`, one Keychain write per 1,024 counters. A whole-Mac rollback shows at the first fetch; an unsent write lost to a database-only restore is gone.
- **Sealing** is under the newest epoch's content key, with `firstEpoch` = that epoch for a new version. A leaver saves its final head ([Heads](#heads-synchead)) once its sends are confirmed or it leaves without them ([Slow uploads](#4-sending-counters-heads-and-repair)), and names it in the Leave.
- **Repair**, only after a complete fetch and while content may be sent, so never on a frozen Mac: a record missing, dominated by the version that this Mac's head lists, or holding its digest under an older wrap than recorded gets that version again, whoever wrote it, its bytes unchanged under the newest epoch.
  - At most once per record per hour, on the wall clock and kept over a relaunch. The hour begins with the handover, however the send ends, and ends early if the clock is set back. A record damaged again after it is counted for Devices.
  - Never a held version, nor one whose item has an unconfirmed version, which goes itself unless CloudKit refused it for its size, nor one of which another current member's head lists a version that is not here, one that the person ignored here included: that member repairs its own. Two members whose heads list concurrent versions, of which neither has the other's, both leave the record until one of them changes the item; that takes a server that ignores change tags. Never over a record that is held, set aside, newer, failing to apply or still staged, nor over the other side of an open conflict that the version does not cover. An ignored set-aside record is repaired like a missing one, against its stored system fields.
  - What a read of the whole zone did not name is first looked for by name, and is missing only if CloudKit says that it does not have it then. That fetches no fields, and a name without an answer waits for the next such read. A read that ends early, and a relaunch, give up what was not looked for yet.
  - A statement on the followed path is saved again from `sync_chain` with every field, alone and without the tip, when its record is missing, or when its copy opens but has other signatures that do not verify or not every envelope that the statement lists. The current recovery envelope is saved again from `sync_state`. A copy of either that does not open is set aside, and is repaired once it is ignored.
  - Repairs go after this Mac's own changes of their class and kind, small records before those with an asset, are no restriction, and are not counted as its changes. An epoch that a repair used is in use until CloudKit is known to have the version under it or a later one, or a later version.
- **Rewraps.** After a rotation, the rotating Mac rewraps every item's stored signed bytes under the new epoch, inner bytes unchanged; other members rewrap only eligible versions they hold that the rotator's head lacks. A rewrap is retried after a `changedOnServer` with the same digest under an older epoch, until the record's wrap epoch reaches the target.
- **Retiring an epoch.** When every current member's head shows a newer epoch and, after a complete fetch, no current item or current member's head is wrapped under the old one (departed heads do not count), the Mac seals the keys it keeps into a purpose 3 envelope and deletes the old local envelope. CloudKit copies stay.
- **Schedule.** Fetch at launch, wake, screen unlock, management window open, a sync hint, before each send, and every 5 minutes (the *scheduled* fetches are all of these but the one before a send, which counts as one five minutes after the last, because each fetch puts the next scheduled one off; one that a cycle asks for, for what has to wait, is one before a send), one at a time, honoring CloudKit's retry-after. That wait, and one of 30 seconds after the network was missing, is one for the library: whichever call meets it, no fetch, send, append or read by name starts before its end. What was due goes then: a change whose fetch met the wait is tried again at its end, and at the end of every one after it. An append that a person asks for says the reason at once instead of trying. Local changes, a choice at a fork among them, are sent at once, in a cycle: a fetch, and then one batch after another until nothing is left that may go now, so what comes meanwhile is next. A cycle also follows each scheduled fetch that leaves something to send. Devices shows the last successful sync and the queued sends.
- **Send order.** The engine runs one call at a time, and the coordinator reads the queue again before each batch. Three classes go in this order, each by body size, smallest first, except where a rule here makes one record wait for another's confirmation:
  1. statement batches, and a head that a statement waits for, one that is not made yet included; the one that an Add names is due only when nothing is left to upload ([Heads](#heads-synchead));
  2. deletions, superseded recovery envelopes included, and restrictions;
  3. every other item and head.

  A record whose body is in an asset goes in a batch of its own; a statement batch stays whole. A record does not wait for a running asset upload of a lower class: it cancels that call. A record of the first two classes also cancels a fetch that was given more than 600 s, however long it has run, if a fetch has completed since launch, and otherwise waits for it; a cancelled fetch keeps its longer limit for the next try, and the fetch before the send, with the standard limit, comes at once. A batch refused for its size, statement batches excepted, is halved and sent again; a single record refused is shown as not synced, and the same version is never sent again. A head of the third class that is due goes after the records of that class whose bodies are inline, and before its first body in an asset; one of a deletion or a restriction still goes before it.
- **Unconfirmed versions.** A built version is unconfirmed until CloudKit reports it saved, or a fetch or a `changedOnServer` returns a record with its digest; a record under an older wrap then needs repair. Until then CloudKit may or may not have it, whether it is waiting, being sent, cancelled, failed or timed out. From its handover to the transport, its values count as published for Credentials to Change.
  - **It never blocks a later change to its item.** The later change replaces it in the queue. Its vector is the pointwise maximum of the applied and the unconfirmed vectors with a fresh own entry, so it dominates the unconfirmed version whether or not CloudKit has it. What the unconfirmed version owed stays owed: its base, the cleanup of its plan and its decision, where the reducer keeps a decision after the new change. A second resolution carries its own digest pair, and any other change that replaces an unconfirmed resolution carries that one's.
  - **A restriction or a deletion takes effect on the queue at once.** From the moment it is recorded, the item's unconfirmed version is not handed over any more, a prepared batch included: the coordinator checks this at every handover, and cancels a send that already holds the version. The next send waits until the cancelled one has returned. A decision that takes back a version, such as this Mac's branch, does the same. Any other change waits for such a send to end.
  - **A restriction** is always built, even when it equals the applied version, because it may take back a loosening that CloudKit already has. It is one if what the person changed is stricter than the applied version or one that CloudKit may have; an unconfirmed version that only loosens, or an edit after it, restricts nothing. If the newest content is in an asset and the applied content is not, a [restriction-only version](#4-sending-counters-heads-and-repair) goes out first. Such a version carries the vector alone: the content, `resolves` and decision it replaces return to the intent, and are built once it is confirmed. Without a confirmed version, as for a new credential or a branch, the restriction goes out with the unconfirmed content, which a frozen Mac never sends. What an unconfirmed version with content restricts, a frozen Mac publishes on its own. A restriction that goes out instead of the content loosens nothing: it keeps the stricter permission, the recycling and the shorter expiry of the version it replaces, if that one is a restriction-only version or CloudKit may have it. Before a decision, an automatic resolution included, a restriction goes out only if the applied version is the one that CloudKit holds or a later one; otherwise it goes with the resolution.
  - **Retries.** An unconfirmed item is offered again after the next scheduled fetch, one that was already waiting for the send to end not counted, because a send can take longer than the time between two; after a timeout with its body in an asset, an hour later or at relaunch; after it was cancelled for another record, in its class's next turn, after the records that can be sent then. An unconfirmed head is not offered again: a fresh one, under the newest epoch and with a fresh counter, replaces it, and a Leave names only a confirmed head. For a Leave, this Mac sends one head at once, over whatever copy the server has, reads it by name if no answer came, and names that very one in the same operation, so that no later head of its own takes that one's place. If CloudKit does not have it, there is nothing to name yet.
  - **Epochs.** CloudKit may have an unconfirmed item or head under any epoch that a send of it used. This Mac stores each before the handover, and they stay in use until it knows that CloudKit has that record or a later one.
- **Slow uploads.** A 32 MiB asset needs about 0.5 Mbit/s to upload within the deadline. On a slower link no version of that credential reaches the other Macs, a restriction included, because every version but a deletion carries the whole content; Devices shows it as not synced yet. Other records are not held up, and neither is founding. Leave Sync names the credentials whose sends are unconfirmed and offers to leave without them. Keep Both waits, and a restriction of the original made meanwhile waits with it.
- **Slow fetches.** One page can hold several large assets, and nothing behind it arrives until it is committed. So a fetch that times out without committing a page gets twice the time on its next try, up to one hour, and Devices says that the connection is slow; a committed page resets it to 600 s. A joining Mac's scan starts over each time, so its pages count for nothing: it gets twice the time after every timeout, up to one hour, and keeps it once a scan was complete. The fetch before a send never gets more than 600 s, but the scan before a joining Mac's Leave gets as long as its other scans. Whether a cancelled download resumes is not verified.
- **Account, quota and zone loss.** A signed-out or different account stops sync and keeps the library. A quota error stops uploads and is shown. If the zone is gone, members stop; **Start Over…** (management session, fresh system authentication) founds a new library from this Mac's credentials, and the others join again.

#### 5. Conflicts, collisions and holds

- **Concurrent edits.** The Mac holding its own conflicting version re-signs it as a branch: a new kind 3 item whose `originID` is the original, with the same vector. A pending intent is built once the fetch is applied, from its revision with a fresh counter on its original base ([Unsent changes](#items-syncitem)), as the branch, in one transaction. Every member then shows the conflict. A revision over the writer's cap builds no branch: the conflict is **local-only**, shown here alone with the arrival's restrictions as a `conflict` reason, until an edit makes it fit (the branch is then built from it), Keep the Other's, or Keep This Mac's, which keeps an oversized change on the arrival's base (decision Q1). **Keep This Mac's**, **Keep the Other's** and **Keep Both** need the management session and fresh system authentication. The resolution is saved on the original, with the pointwise maximum vector plus a fresh entry and `resolves` naming the original's current digest and the branch's. Values are masked; revealing one uses the existing reveal authentication.
- **Resolution plans.** A resolution is persisted in `sync_outbound` as a plan with fixed item IDs, credential IDs and version digests, so a retry after a crash repeats it exactly. Keep Both first saves the other version as a new item named `<name> (from <Mac>)`, numbered against the name index as at merge. Then the resolution is saved, and once CloudKit confirms every earlier save, the branch's **cleanup tombstone**: its `resolves` names the same two digests as the resolution, and its vector dominates the branch version. A restriction-only version that goes before the resolution covers both sides too, but is not the resolution. So the cleanup waits while a resolution of the original, this Mac's branch or automatic resolution made of one, or the version that a Keep publishes in its place is unconfirmed, unless the original's applied version names the cleanup's pair. A Mac closes a branch when it holds a resolution naming the branch's digest or an eligible cleanup tombstone on the branch record, so a Mac that skipped the resolution still converges. A cleanup is matched against its branch record before any origin comparison and closes the branch whatever the arrival order: the `conflict` reason goes, later branch versions are ignored, and it deletes no credential, applies no restriction and opens no conflict. A tombstone on an original item is a deletion.
- **Automatic resolutions**, saved instead of a branch: identical content keeps its own, with a dominating vector; a difference only in permission takes the stricter; groups take `present` true.
- **Delete versus edit.** **Keep the Edit** creates a new item from the edit; **Accept the Deletion** applies the tombstone.
- **Name collisions.** This Mac keeps its own credential and holds the arrival out of the library and catalog; the person renames one, keeps both under different names, or keeps one.
- **Holds** (amendments A4, A5). A version from an ended admission that is not eligible is held, shown as changes from the removed Mac. Keep and Discard need system authentication, and each is written with its plan in one transaction that marks the `sync_held` row decided: the same digest arriving again is ignored, and once confirmed the covering version dominates the held one everywhere. A **covering vector** is the pointwise maximum of the held and reused versions' vectors, plus a fresh entry. Only Keep re-signs withdrawn content. **Covered holds:** any eligible version this Mac accepts that dominates a held one closes that hold as decided, whatever the arrival order, for credentials, groups and branches alike, removing `withdrawn` and releasing sends waiting on it. Two Macs deciding one hold concurrently publish concurrent covering versions, which meet as an ordinary conflict. **What a hold does not undo:** a member's version built over a held one stays, with what it took from it, an Allow included; what a held version had closed stays closed; and only one earlier version is kept, so Discard may delete the credential on every Mac, which its dialog says (T16a).

| Held | While open | Keep | Discard |
|---|---|---|---|
| Credential | `withdrawn` reason if this Mac had applied it | validate again; publish its content as this Mac's version, with a covering vector | publish this Mac's newest eligible version of the item, its waiting send if any, with a covering vector; with none, a tombstone with a covering vector |
| Group | no prompt | — | automatic: this Mac's newest eligible version, or `present` false, with a covering vector |
| Branch | its restrictions never apply | resolve as Keep the Other's | resolve as Keep This Mac's |

  A send that meets a held record waits, shown with the hold; with a waiting send, Keep turns the waiting change into a branch. A send that meets a set-aside record waits until **Ignore…**, after system authentication, saves it over that record.

#### 6. Removal, leaving, erase and reset

- **Remove** (management session, fresh system authentication). The person answers lost-or-not, carried as `exposure`. The screen lists the Macs the target added, each with Remove, and whether it set the recovery key. The Remove lists the target's eligible versions this Mac applied, rotates, and seals envelopes for the remaining members. A key the target set is cleared and a new one offered; otherwise the person chooses Keep, Clear or Replace, and Replace follows [Create](#8-recovery-key-rotation-and-restore) with the approval pair and anchor in the Remove. The screen then shows which members have switched epochs, from their heads.
- **Leave Sync** (management session, fresh system authentication) sends what is queued (or leaves without the [unconfirmed](#4-sending-counters-heads-and-repair) credentials if the person chooses that), saves this Mac's final head, then appends a Leave (reason 1) naming it. Every other member processes the versions that head names, appends the Rotate listing those it verified as eligible ([Departed entries](#membership-statements)), and adds an entry that asks the lost-or-not question locally. If this Mac is the last member, no Rotate follows, and a key it set stays set for a restore (amendment A3).
- **The removed Mac** stops syncing on applying its removal, shows who removed it with **Erase Local Data…**, and keeps the library and the mapping (decision 10).
- **Local erase and identity reset** each try a Leave (reason 3 or 4) before any service stops: save the final head, sign with the approval keys under that flow's system authentication (erase's own; reset asks for it in the management session), submit, and wait at most 10 seconds. Then they proceed regardless: erase quiesces and deletes the library; reset retires its inbox and services and deletes its identity, envelopes and engine state, keeping credentials and the mapping. An identity that cannot sign, a cancelled authentication or a restart in between skips the Leave, and recovering an interrupted erase or reset never attempts one. A reset says that another member must remove the old admission and that returning needs a new pairing.
- **Credentials to Change.** For each departed admission whose range ended at `L`: every component of each credential whose current or held version has `firstEpoch` ≤ `L`, plus the departed Mac's own versions; with exposure 2, one row that expands. An entry shows "replacement saved" once a version first written above `L` changes that value, clears only when marked revoked, and forces nothing. Epochs compare only within one library, so only versions of the departure's own library are added to it, and only those say what an entry shows, whatever another library has under the same item ID. An entry of an earlier library shows what it showed when this Mac [became a member](#local-storage) again, until it is marked. A choice that leaves the branch this Mac had followed ([Freeze and branch choice](#7-freeze-and-branch-choice)) settles the rows by the chosen one:
  - A row that names another statement than the chosen branch does takes that one's statement, `L` and signed answer (none after a Leave), and keeps its entries and the answer given here.
  - The row of a Mac that is a member on the chosen branch goes. One of a Mac that this chain does not know stays, and goes on gaining entries by epoch number. A Mac that only the branch left had gets no new row; where the chosen branch removed the Mac that added it, that one's row lists the same.
  - A departure first recorded while the branch is left lists everything this Mac holds, whatever its `firstEpoch`, with the versions handed over and those they replaced, if the Mac was a member at the last statement both branches have: it could read all of that on the branch left. Until that branch is settled, this includes a departure that a choice at a second fork brings. Any other departure counts as above.
- **Delete Synced Library from iCloud** (separate confirmation, fresh system authentication) deletes the zone. Every Mac keeps its library.
- **Last member.** Before a Mac becomes the only member, and when founding, the App says that without a recovery key a backup file is the only way back (decision 9).

#### 7. Freeze and branch choice

- **Triggers:** a fork; a head whose `chainDigest` differs from this Mac's digest at that position, even a head that is behind; evidence of a position or epoch beyond this Mac's that a complete fetch cannot reach, which shows "This Mac may have been removed, or changes are being held back". A departed member's head, a head on a rejected branch and a record that does not open or verify never freeze the Mac, with one exception, because a Mac whose own removal is withheld sees nothing else: the newest fetched copy of a current member's head whose plaintext epoch is a valid one above the chain's newest, or one that a statement brought without this Mac's envelope, is such evidence. It ends when a copy of that head opens, verifies and has a counter above the last one read, or with that Mac's membership. That the chain reaches the epoch does not end it, because a Mac whose removal is withheld could rotate to the same number; the statement that explains the head brings the key with which it opens, still staged, in the same pass. An older head replayed, a copy without a body or in a newer format, and an impossible epoch neither set nor clear it, nor do they take the place of a staged head. A statement that only an update reads explains both kinds of evidence beyond the chain, so they start no freeze over one.
- **While frozen:** other content is held in both directions; verified restrictions and Removes on the followed branch still apply; with Use Allow from other Macs on, every bound row gets the `freeze` reason ([Permissions](#permissions)); the Mac can still send Remove, Rotate and restriction-only versions. The freeze lifts by itself when, after a complete fetch, the evidence fits the chain, removing the `freeze` reasons. A fork needs the person.
- **Choosing** (management session, fresh system authentication): the chooser shows the members, signers and recovery-key changes of each branch, up to the end that a choice would follow, for the earliest open fork first, because a Remove above a later one would end an earlier fork that nobody has decided. The Mac stores the chosen digest and follows the chain again in one step, for the branch as the chooser showed it, then ignores later statements on the rejected branch and statements signed by Macs the chosen branch removed. Heads whose claims are now on a rejected branch no longer count; a stored append of the other branch is dropped and its grant ends; and if the chosen branch removed this Mac, the binding ends as removed. A member of the chosen branch appends a Rotate with an empty list before any content is sent, unless a statement with a new epoch, another member's Rotate or a Remove, stands above the fork already. It waits while a head shows more than this Mac's chain. A Mac that joins later takes its Add's ancestry as its choice at every earlier fork ([Joining](#2-joining-and-the-merge-plan-joining-mac)).
- **The branch left** is the one this Mac had followed until the choice; if that was the chosen one, or neither, it leaves none. The binding keeps the statement up to which departures are settled and moves this mark to every new tip, so a mark on a rejected branch names the branch left. Every pass until it moves does the following again, and finds the same versions held:
  1. Before the items, it withdraws what that branch brought: each version accepted here whose writer's admission the chosen branch does not have, or has ended with a range that `firstEpoch` lies outside. An applied version, a fallback, a side of a conflict, a branch, a group and a name collision each go as after a Remove ([Holds](#5-conflicts-collisions-and-holds)). A current member's version stays, whatever its epoch, because that Mac writes it again. It also settles [Credentials to Change](#6-removal-leaving-erase-and-reset).
  2. Once a complete fetch has applied, and this Mac may build and is not frozen, it queues its own versions from there again, in the transaction that moves the mark and before the sides of conflicts are built: those it wrote under its current admission above the fork's epoch, the newest at the last statement both branches have, confirmed or not, that are still its newest of their item. Each becomes an intent on itself with its permission, or Hidden while a Hide is outstanding, its recycle state and its `resolves`. A pending change is written under the chosen branch anyway, and now also if the person takes it back before. An item with an open decision is passed over, because so is what follows from that, and one with a row of its own that does not open is, whose version reaches the other Macs with its next change. Branches and cleanups are left alone.
- **Limits of a choice:**
  - The holds stay, also those of a Mac that the chosen branch still has, because exclusions are final: each is Hidden until the person decides it (T16a offers them in bulk). What a version of the branch left only restricted while the fork was open stays on the row, and one in a newer content format stays held as that.
  - What this Mac changed over a version of the branch left goes to the Macs of the chosen one with this Mac's version, its values and an Allow included, also to one that never had them.
  - A version written again counts elsewhere as first written above `L`. So "replacement saved" can be wrong there for a value that a removed Mac could read only on the branch left, and here for a Mac that the chosen branch removes later.
  - A version that arrives after the own ones are queued and before they are built meets an ordinary conflict, and a conflict resolved on the branch left can be open again on other Macs.
  - What this Mac set aside while it followed the other branch is not read again until it changes. A record sealed under an epoch of the branch left no longer opens here if it is fetched again or comes back with a refused save: it waits or is set aside, and stops the item's sends. T10c seals the unchanged versions of members again at the next rotation.

#### 8. Recovery key, rotation and restore

- **Create** (offered after founding, and in Settings; management session, fresh system authentication). The Vault generates the key in memory (T14a). The App builds the Recovery (action 1, approval pair, anchor) and its envelope, writes a pending marker holding only the statement digest, and appends. Once the tip names it, the App shows the key once, with Copy, and has the person re-enter its last group, as for a backup export, clearing the marker. A failed append sets nothing and drops the key; if the App stops before the person confirms, the marker stays and Devices offers **Replace…**. Ask Key never stores the key or offers iCloud Keychain. **Skip** is allowed.
- **Replace or remove**: a Recovery with action 2 or 3, which rotates; a replacement follows Create. Members then delete the recovery envelope records sealed to the old key, in their own batch, the only records a member deletes, and keep the current envelope's bytes, saving them again when missing.
- **Restore from iCloud…**, in Devices or on the first-run page, on a Mac in no library with macOS 26, a Secure Enclave and the same Apple Account, in the management session (the first-run page opens it with system authentication); identity is created if needed:
  1. Parse the key; a typo is reported first.
  2. List the `library_` zones under an account permit. For each, derive the keys, open `r_` records, read the chain, and offer zones where a Recovery or replacing Remove carries these public keys and a valid anchor and no later statement clears or replaces them; a zone whose key was later replaced or removed is listed as such only if a surviving envelope sealed to this key lets the restore verify that; otherwise the result is the generic "doesn't open". If two anchored statements share a position, the chooser shows both. Show members and last activity, and point to joining from a member if one remains.
  3. Follow the chosen chain from Found through the anchor, then as a member would, offering any second child after the anchor. Verify every version (Receiving steps 1–4) under the eligibility rules, final Leave heads included, and compare with the newest heads.
  4. Preview what will be replaced, what is missing, and open conflicts, which restore as Keep Both. The preview is bound to a digest of the local inventory (every credential row's ID and authentication tag, and the stored group list) and a digest of the verified remote inventory (record name and version digest per record, and the tip).
  5. **Restore** → fresh system authentication.
  6. Fetch again and check the bound account, that the chosen chain has no new statement, and that the remote inventory digest is unchanged. Turn read authentication on. Close agent access, then in one SQLite transaction under the exclusive change: recompute the local inventory digest, delete every credential row, sync row and the stored group list, and insert the verified library under new credential IDs, Keep Both names numbered against the same index. Any changed digest asks for a new preview. Access records and agent write receipts stay. Agent service opens only on the committed result, with credentials at Ask every time, Hidden kept, and pending requests, timed allowances and delivered files revoked (ADR 0004 as amended).
  7. Found a new library from the result, with a new ID and fresh keys, offer a new recovery key, and offer to delete the old zone.

  The restore never joins the old library; the preview offers **Export Backup…** first.

#### 9. Where the gates apply

| Action | Management session | Fresh system authentication | Signature |
|---|---|---|---|
| Add a Mac (member) | yes | after code 1, and to resume after a relaunch while the Found or the Add is not on the chain | approval: Found, Add |
| Join (joining Mac) | yes | after code 2 | approval: kind 3 |
| Merge commit; resolve, keep, discard or ignore | yes | yes | message: versions |
| Cancel a join after kind 3 | yes | yes | approval: one Leave; the recorded consent signs for 24 hours, whenever the Add is found |
| Remove · Leave Sync | yes | yes | message, approval when replacing the key · approval |
| Local erase · identity reset | as today | erase's own · asked for | approval: Leave |
| Recovery key; Restore or Start Over | yes | yes · at commit | approval: Recovery · the new Found |
| Choose a branch | yes | yes | message: Rotate |
| Turn on Use Allow from other Macs; Delete Synced Library from iCloud | yes | yes (Delete after a separate confirmation) | none |
| Turn it off; mark revoked; create a credential on a member | yes | no | none |
| A remote change applying | no | no | the access gate's background exclusive change |

Sync adds no Broker operation, and the protocol version does not change. A remote change never creates an approval or an allowance, never lifts a pause and never changes the policy (ADR 0017 → Approvals and the Broker). Sync approval signatures use their own authorization path (T9b), not phone pairing's.

### Mappings that change how a process starts

Decided ([Q4](https://github.com/sudoHG/AskKey/issues/434#maintainer-decisions)) and specified in #432 (T4), product-wide with or without sync. `CredentialFieldValidation.environmentVariable` does not change, so such a library opens, migrates and backfills as before. Sync adds two uses: content validation refuses a denied mapping, and the merge plan lists such credentials as not synced. The library notice is #432's: "Change the mapping %@ to use this credential." / "修改映射 %@ 后才能使用这条凭证。"

### Mac App and copy

The Devices section gains a Sync group, and the first-run page gains **Join a Synced Library…** and **Restore from iCloud…** beside Restore from Backup. Approval cards do not change. Every string goes in `Localizable.xcstrings` (请旨 is the product's Chinese name; existing terms are reused: 允许, 每次询问, 隐藏, 回收站, 恢复密钥).

**Devices → Sync**

| Key | English | 简体中文 |
|---|---|---|
| section | Sync | 同步 |
| intro | Keep the same credentials on your Macs. Each needs macOS 26 and the same Apple Account. | 让你的几台 Mac 使用同一套凭证。每台都需要 macOS 26，并登录同一个 Apple 账户。 |
| buttons (also on the first-run page, without Add) | Add a Mac to Sync… · Join a Synced Library… · Restore from iCloud… | 添加 Mac 同步… · 加入同步凭证库… · 从 iCloud 恢复… |
| status | Synced %@ · %lld changes waiting to send · Still receiving changes: the connection is slow. | 已同步 %@ · %lld 项更改待发送 · 网速较慢，仍在接收更改。 |
| member row | %1$@ · added by %2$@ on %3$@ · This Mac · Not updated yet | %1$@ · 由 %2$@ 于 %3$@ 添加 · 本机 · 尚未更新 |
| toggle | Use Allow from other Macs | 采用其他 Mac 上的“允许” |
| toggle note | A synced Allow lets a program an agent chooses use the credential without asking. | 同步来的“允许”会让 Agent 选择的程序无需询问即可使用该凭证。 |
| toggle unreadable | This setting couldn't be read, so it's off. | 无法读取此设置，已按关闭处理。 |
| auth: toggle on | use Allow from other Macs | 采用其他 Mac 上的“允许” |
| recovery row | Recovery Key · Not set · Set by %@ · Not in iCloud yet · Create… · Replace… · Remove… | 恢复密钥 · 未设置 · 由 %@ 设置 · 尚未存入 iCloud · 创建… · 更换… · 移除… |
| recovery unsaved | The recovery key wasn't saved. · Replace… | 恢复密钥未保存。· 更换… |
| actions | Remove… · Leave Sync… · Delete Synced Library from iCloud… | 移除… · 退出同步… · 从 iCloud 删除同步凭证库… |
| notices | %@ joined sync. · %@ changed the recovery key. · Changes from %@ haven't arrived. · %lld changes need a newer Ask Key. · This library needs a newer Ask Key. · This Mac was restored from an older copy and has caught up. · This Mac's identity was reset. Remove its old entry on another Mac. · Dismiss | %@ 已加入同步。· %@ 更改了恢复密钥。· %@ 的更改尚未到达。· 有 %lld 项更改需要更新版本的请旨。· 此凭证库需要更新版本的请旨。· 本机曾从较旧的副本恢复，现已追上。· 本机身份已重置，请在另一台 Mac 上移除它的旧条目。· 知道了 |
| set aside | %lld records couldn't be opened and may have been tampered with. · Ignore… | 有 %lld 条记录无法打开，可能被篡改。· 忽略… |
| stopped | iCloud storage is full. Changes are waiting. · This Mac uses a different Apple Account, so sync stopped. · The synced library is gone from iCloud. · Start Over… · Sync is unavailable: the library couldn't be updated. · Sync stopped responding. Quit and reopen Ask Key. | iCloud 储存空间已满，更改暂未发送。· 这台 Mac 换了 Apple 账户，同步已停止。· 同步凭证库已不在 iCloud 中。· 重新开始… · 同步不可用：凭证库未能更新。· 同步没有响应，请退出并重新打开请旨。 |
| not synced | Not synced: change the mapping %@. · Not synced: too large. · Not synced yet: the connection is too slow. | 未同步：请修改映射 %@。· 未同步：内容太大。· 尚未同步：网速太慢。 |
| no recovery key | Without a recovery key, a backup file is the only way back if every Mac is lost. | 没有恢复密钥时，所有 Mac 都丢失后只能用备份文件恢复。 |

**Add a Mac (member) and Join (joining Mac)**

| Key | English | 简体中文 |
|---|---|---|
| add title | Add a Mac to Sync | 添加 Mac 同步 |
| link | On the other Mac, choose Join a Synced Library… and paste this link. · Copy Link | 在另一台 Mac 上选择“加入同步凭证库…”，然后粘贴此链接。· 拷贝链接 |
| waiting | Waiting for the other Mac | 正在等待另一台 Mac |
| code entry | Enter the code shown on “%@”. | 输入“%@”上显示的代码。 |
| code shown | Enter this code on “%@”. | 在“%@”上输入此代码。 |
| consent | “%@” will be able to read every credential. Removing it later can't take that back. · Add | “%@”将能读取全部凭证，之后移除也无法收回。· 添加 |
| auth: add | add a Mac to sync | 将一台 Mac 添加到同步 |
| uploading | Uploading %1$lld of %2$lld… | 正在上传 %1$lld/%2$lld… |
| done | “%@” was added. Finish on that Mac. | 已添加“%@”，请在那台 Mac 上完成。 |
| limit | Sync already has 8 Macs. | 同步已有 8 台 Mac。 |
| join title | Join a Synced Library | 加入同步凭证库 |
| paste | Paste the link from the other Mac, or scan its QR code. · Scan QR Code… · This isn't a sync link. | 粘贴另一台 Mac 上的链接，或扫描它的二维码。· 扫描二维码… · 这不是同步链接。 |
| camera use (Info.plist) | Ask Key uses the camera only to scan a sync QR code. | 请旨仅用相机扫描同步二维码。 |
| then | Then enter the code it shows. | 然后输入它显示的代码。 |
| auth: join | join a synced library | 加入同步凭证库 |
| auth: cancel join | cancel joining a synced library | 取消加入同步凭证库 |
| fetching | Getting the library… | 正在获取凭证库… |
| web page (`site/pair.html`) | Paste this link into Ask Key on your other Mac. | 请在另一台 Mac 的请旨中粘贴此链接。 |

**Merge plan**

| Key | English | 简体中文 |
|---|---|---|
| title | Review the Merge | 确认合并 |
| counts | %lld credentials will be added to this Mac. · %lld from this Mac will join the library. · %lld are already the same. | 本机将新增 %lld 份凭证。· 本机的 %lld 份凭证将加入凭证库。· %lld 份内容相同。 |
| lists | Renamed · Different settings; the stricter one applies · Not synced | 改名 · 设置不同，采用更严格的 · 不同步 |
| toggle | Use Allow from other Macs, with the note from Devices → Sync | 采用其他 Mac 上的“允许”，附“设备 → 同步”中的说明 |
| buttons | Merge · Cancel | 合并 · 取消 |
| auth: merge | merge this Mac's credentials | 合并本机凭证 |
| changed | Something changed. Review the merge again. | 内容有变化，请重新确认合并。 |
| leave failed | Couldn't leave. Remove this Mac from another Mac. | 未能退出。请在另一台 Mac 上移除本机。 |

**Conflicts, held versions, Credentials to Change**

| Key | English | 简体中文 |
|---|---|---|
| list | Conflicts | 冲突 |
| edit/edit | Changed here and on %@ · Keep This Mac's · Keep the Other's · Keep Both | 本机和 %@ 都改过 · 保留本机的 · 保留对方的 · 都保留 |
| both name | %1$@ (from %2$@) | %1$@（来自 %2$@） |
| delete/edit | Deleted on %@, changed here · Keep the Edit · Accept the Deletion | %@ 已删除，本机改过 · 保留修改 · 接受删除 |
| collision | Two credentials are named “%@” · Rename… | 有两份凭证都叫“%@” · 重命名… |
| held | Changes from removed Mac %@ · Keep · Discard | 已移除的 %@ 所做的更改 · 保留 · 丢弃 |
| held first | Keep or discard the changes from %@ first. | 请先保留或丢弃 %@ 的更改。 |
| auth: resolve | resolve a sync conflict | 处理同步冲突 |
| changes title | Credentials to Change | 需要更换的凭证 |
| changes line | %@ could read these. Change them at their services. | %@ 能读取这些凭证，请到对应服务更换。 |
| changes row | Replacement saved · Mark as Revoked · %1$lld credentials %2$@ could read | 已保存新值 · 标记为已作废 · %2$@ 能读取的 %1$lld 份凭证 |
| recycle note | Deleted on %@ | 已在 %@ 上删除 |

**Freeze, removal, leave**

| Key | English | 简体中文 |
|---|---|---|
| banner | Sync is paused: the Mac list split. · Choose… | 同步已暂停：Mac 列表出现分叉。· 选择… |
| withheld | This Mac may have been removed, or changes are being held back. | 本机可能已被移除，或有更改被扣留。 |
| chooser (also the restore's) | Choose the Right List · Pick the list that matches your Macs. · Signed by %@ · Recovery key changed by %@ · Use This List | 选择正确的列表 · 选择与你实际拥有的 Mac 一致的列表。· 由 %@ 签署 · %@ 更改了恢复密钥 · 采用此列表 |
| auth: choose | choose the Mac list | 选择 Mac 列表 |
| remove title | Remove “%@”? | 移除“%@”？ |
| lost question | Is this Mac lost or out of your control? · Yes · No, It Was Replaced or Reset | 这台 Mac 丢失了，或已不在你掌控中吗？· 是 · 否，已更换或重置 |
| remove line | It keeps what it received. Its listed changes stay in effect. | 它会保留已收到的内容，已列出的更改继续有效。 |
| added by | Added by “%@”: | 由“%@”添加： |
| key setter | It set the recovery key. Removing it clears the key. | 恢复密钥是它设置的，移除后会清除该密钥。 |
| key choice | Recovery key: Keep · Clear · Replace | 恢复密钥：保留 · 清除 · 更换 |
| switched | Switched to the new key: %@ | 已换用新密钥：%@ |
| auth: remove | remove a Mac from sync | 将一台 Mac 移出同步 |
| removed | “%@” removed this Mac from sync. · Erase Local Data… | “%@”已将本机移出同步。· 抹除本地数据… |
| left | “%@” left sync. Is it lost or out of your control? | “%@”已退出同步。它丢失了，或已不在你掌控中吗？ |
| leave | This Mac keeps its credentials and stops syncing. · Leave | 本机保留凭证，停止同步。· 退出 |
| leave unsent | These may not have reached your other Macs: %@. · Leave Anyway | 可能还没发到其他 Mac：%@。· 仍要退出 |
| auth: leave | leave sync | 退出同步 |
| delete library | Delete the synced library from iCloud? Every Mac keeps its own credentials. · Delete | 从 iCloud 删除同步凭证库？每台 Mac 都会保留自己的凭证。· 删除 |
| auth: delete | delete the synced library from iCloud | 从 iCloud 删除同步凭证库 |

**Recovery key and restore**

| Key | English | 简体中文 |
|---|---|---|
| title | Save Your Recovery Key (existing) | 保存恢复密钥 |
| line | This key and your iCloud data can open the library. Keep the key outside your Apple Account. | 凭这个密钥和你的 iCloud 数据就能打开凭证库。请把密钥存放在 Apple 账户之外。 |
| skip | Skip | 跳过 |
| auth | create a recovery key · replace the recovery key · remove the recovery key | 创建恢复密钥 · 更换恢复密钥 · 移除恢复密钥 |
| restore title | Restore from iCloud | 从 iCloud 恢复 |
| library row | %1$lld Macs · last active %2$@ | %1$lld 台 Mac · 最近活动 %2$@ |
| key replaced | This recovery key was replaced or removed on %@. | 这个恢复密钥已于 %@ 被更换或移除。 |
| hint | If one of these Macs is still yours, add this Mac from it instead. | 如果其中有 Mac 仍在你手边，请改为从它添加本机。 |
| none | This recovery key doesn't open any synced library. | 这个恢复密钥打不开任何同步凭证库。 |
| preview | This replaces the %lld credentials on this Mac. · %lld changes are missing. · %lld conflicts will be kept as separate credentials. · Export Backup… · Restore | 这会替换本机现有的 %lld 份凭证。· 缺少 %lld 项更改。· %lld 处冲突将各自保留为单独的凭证。· 导出备份… · 恢复 |
| auth: restore | replace this Mac's credentials with the synced library | 用同步凭证库替换本机凭证 |
| after | Restored. Delete the old library from iCloud? | 已恢复。要从 iCloud 删除旧凭证库吗？ |

The recovery-key entry, typo and "doesn't open" strings reuse the backup import strings, and a stale editor the existing `credentialChanged` copy. What an old recovery key still opens goes in `SECURITY.md` (T17), not on screen. The glossary gains Synced library, Member, Recovery key (sync), Use Allow from other Macs and Credentials to Change.

### Code layout

Protocol and seam in `AskKeyDevices/Sync`, the policy in `AskKeyBroker`, storage and Vault rules in `AskKeyVault/Sync` (the merge planner reuses `BackupImportPlanner`'s helpers), and `SyncCoordinator`, mirroring `DeviceCoordinator`, with the views in `AskKeyAppKit`, created behind `CloudKitGate` and the macOS 26 check. Module edges do not change. `Vault.swift` (599 lines), `Vault+Devices.swift` (520), `DeviceMessenger.swift` (572) and `TextRuntime.swift` (585) get only one-line hooks; `PairingSession.swift` (549) only loses its private derivations (T5).

## Testing Decisions

- A good test drives public interfaces with real cryptography and temporary libraries, and checks what each Mac's catalog, reveal, Recycle Bin, members list and Broker show, never private helpers or SQL. Every rule above has a test; a review must find these.
- **Seam 1: `AskKeyDevices`.** Vectors, strict parsing and newer formats (an item's format byte after its length prefix, and a `contentFormat` above 1 with each kind and count); every invalid kind and `resolves` combination among formats 0 and 1; unsorted lists, including IDs whose raw-byte and Base32 orders differ, and an absent vector entry; a sealed body over its limit, refused before opening; a head over its limit, with a bad vector, another epoch or a branch ID missing from its version list; each pair half corrupted, removed or swapped, and a high `s`; an item or head under another's name; a departed signer in any delivery order; Remove of a Remove's signer; the 8-member limit per branch; a pending Leave; recovery actions against the key state; a reused head ID; a second Found; two consecutive Leaves, a final head with another digest, and an earlier exclusion a later head lists; a Mac that joined after an epoch retired; wrong envelopes; an anchor copied into a sibling; a substituted link, the third wrong code, and each link refused by the other parser.
- **Seam 2: `Vault`**, two libraries with different vault keys: restriction reasons in every order (freeze, conflicting Ask, thaw; withdrawal and freeze both ways; a covering version before or after the held one); a Hide intent through Keep the Other's, toggles and a remote replacement; turning the setting off while frozen; a stale editor; creation on a member; the reducer across a restart (a Hide, unhide and notes edit with the setting off; a restriction-only send with queued content); remote recycle, restore, then a local or remote recycle; a failed 0004; downgrade; a recycled name holder and a rename cycle; an intent from every change path and none from an apply; an offline expiry change meeting a shorter remote one; an oversized local-only conflict, edited until it fits; Keep Both interrupted after each step; Keep and Discard for each held kind, replayed; the restore swap with an injected failure and with a change after the preview.
- **Seam 3: `SyncCoordinator`**, two to four simulated Macs (software identities, temporary vaults, a manual clock) on `InMemorySyncTransport`: restarts during founding and after kind 3 on each side; a cancel before and after the Add is found; an offline edit meeting a concurrent version; a cleanup tombstone after a skipped resolution and a later edit of the original; removal racing removal; a missing final head, and one naming a version that never arrives or cannot apply; a last-member restore; a recovery key interrupted before it is shown, or replaced before a restore; retirement with a Mac removed for good; expired tokens, withheld records and ignored change tags; a stale completion; erase and reset with an identity that cannot sign; a restore staged while a purge is due; a covered version arriving under a newer wrap epoch; a tip that moves under an approval-signed append; a join after a resolved fork; a cancelled join that finds its Add only after the deadline; a Leave whose final head names a conflicting and a colliding version, read later by a Mac that joined after its epoch retired; departed entries over the body limit; each way a send can end without an answer (never sent, cancelled, failed, timed out), with CloudKit having saved it and not, followed by a Hide, an unhide taken back, a deletion, a smaller edit and nothing; the same for a new credential, a resolution, a Keep and a branch; a Hide during an asset upload, and one between the choice of a batch and its handover; two Hides that are both in assets; a frozen Mac with an unconfirmed version; a restriction queued before the first complete fetch; a record that times out every time while statements and small items still arrive; a founder's Add and a Leave beside such a record; a head left unconfirmed by a rotation; a fetch that times out before and after a committed page; a late page and a late engine state after a timeout; the gate closing before a batch is returned; a conflict on a record with an asset; a record deleted from CloudKit, then edited.
- **Seam 4: CloudKit mapping without network**: record ↔ fields, the asset threshold, `schema.ckdb` parity, unsplit atomic batches, and the check for a missing sync subscription through `FakeCloudKitService`. Tests cannot construct `CKSyncEngine` events, so the adapter stays thin and its retirement, deadline and complete-fetch rules are small types tested alone, a stuck call included.
- **Seam 5: App view models and UI**: every state in [Mac App and copy](#mac-app-and-copy) and its gates. CI captures English and Simplified Chinese (`ScreenshotE2ETests.swift`) and runs one required click flow for Add a Mac to Sync on T15a's runtime. Tests with Chinese strings join the allowlist in `scripts/check_hygiene.py`.
- **Real Macs only** (T1, T18): the Secure Enclave, CloudKit, CKSyncEngine, push, cost and timing. Prior art: #284, #287, `DeviceHarness.swift`, `FakeCloudKitService.swift`, `E2EDeviceScenario.swift`.

**Vectors.** T2, T3a and T5 each commit the rows the table below assigns them to `Tests/AskKeyDevicesTests/Vectors/sync.json`, in the style of `hybrid.json`, with an independent generator beside it, `sync_vectors.py`, that derives every deterministic value with the Python 3 standard library; CI does not run it. Fixed blobs are made as `hybrid.json`'s were (`PairingVectorTests.swift`): OpenSSL 3.5 or later makes the ML-KEM encapsulation and ML-DSA halves, and Python the ECDSA halves, the DHKEM and PSK key schedule and the AES-GCM sealing. T2 commits one signed item of each kind, one cleanup tombstone and one head, the credential item and the head also sealed as records with a fixed nonce; T3a one signed statement of each type, a Leave with a final head among them, and the hybrid envelope; T5 the signed confirmation. The Swift tests open and verify them and check that their ECDSA halves are low-`s`. Rows use library `ID("library")`, member `ID("M")` and joiner `ID("J")` unless stated. The values come from a standard-library implementation that reproduces ADR 0015's vectors (transcript `9d39…0f07`, code `540 778`), as the generator must.

| Derivation and inputs | Expected | Task |
|---|---|---|
| `S("content key")` | `41736b4b65792073796e6320636f6e74656e74206b657920763100` | T2 |
| SHA-256 of the 122-byte link: session `ID("session")`, QR secret bytes 0…31, expiry 1,800,000,300, member card 8,570 × M | `5697161ba49e3d1e1348b7053e736573ef593ae21866898144f2f40adb6ea8d3` (text 194 characters) | T5 |
| Joiner commitment, secret bytes 31…0 (ADR 0015's, unchanged) | `7eb7193393b2f11b366471db88f2aaf5061a4d3d2c35fee937bdda0dba7bd5d2` | T5 |
| Transcript `T`: joiner card 8,570 × J, nonce 32 × N | `e333af19f1a1b61e3fa7e13341fd84c11c5557694d3d45d800c4442c341994be` | T5 |
| Code 1 (joining Mac shows) · code 2 (member shows) | `383 668` · `205 159` | T5 |
| Enrollment tag | `8c10db99044112da0c75212274fa2433d131ce094f64763eed2830e494e2eb96` | T5 |
| SHA-256 of the joiner confirmation bytes (103) | `a6c419c2393b4d7fcd2a95e5d76ee91881717192fc299e09570a680616d67bfd` | T5 |
| Content key, epoch 1, epoch key 32 × E | `47d60916defd043f7b488221e22fe8f1199cb3e372d31a5152ce842395306bd9` | T2 |
| Membership record key, membership key 32 × K | `72179fdefb39e92f82bb3b72a66c782500413ddcadbb5c09567daca2cfb48b1b` | T2 |
| SHA-256 of the 74-byte AAD: `SyncItem`, `i_jiz6vtk7uzpswlriohgrgeugwu` (= `ID("item")`), format 1, epoch 1 | `55dfee8417293354c34704b40a1f3fbc0e8b94ac6fe1271d6d2b3f16969abe50` | T2 |
| SHA-256 of envelope `info`: Add envelope (purpose 1) to `ID("J")`, transcript `T`, `P` 33 × A, `M` 1,184 × K, `E` 1,088 × E (header 50 bytes, context 98) | `3d445bb9885c8d1a39a8aa112a62f422227d38d5d0ef5b0f4e58229238c53600` | T3a |
| Envelope PSK for that context, `Z` 32 × Z | `cf9cc2884bc1d56cc714f46c0a3c4f88a27d14741eb0f089b1000e593e085914` | T3a |
| Recovery P-256 candidate `c` = 0, secret bytes 0…15 (a valid scalar) | `decb4f50d3521239b5583f80991b58d964fe842cab2494e1901be876f485f9d6` | T3a |
| Recovery ML-KEM-768 seed | `b73765b46af800234410845256de1bb58e7540d87fc13425827445e80f1488b6d48e05ca92f713452285d5b294e44aa32013ad3b8b98ea6dbd62199c446c5f82` | T3a |
| Recovery anchor key | `d3f258b26354f381ac80597cfa0f43b391dee6553a9cf11df921470dcd43d18b` | T3a |
| Recovery recipient ID for keys 33 × A and 1,184 × K | `28c9d61de7183193af8bb2dabaf6380b` | T3a |
| Anchor for a Recovery statement, action 1: position 5, predecessor SHA-256(`pred`), signer SHA-256(`signer`), created 1,800,000,000, `newEpoch` 0, keys 33 × A and 1,184 × K (prefix 1,320 bytes); Found digest SHA-256(`found`) | `15d94bd2f544af0663b5b976c77543048bc5d73d095617fa40b2b03101d2e7d0` | T3a |
| That statement's digest, over `U` of 1,385 bytes: the prefix, the anchor, no envelopes, recovery envelope digest SHA-256(`recovery envelope`) | `c9fbd1052e0a2a106e0d31b501f93f6bd97e41f18556a85fea63e6fc094cf225` | T3a |
| SHA-256 of its message preimage `S("statement") ‖ U` · of its approval preimage `S("statement approval") ‖ U` | `bbdbf83b7e954dad6ddf637c3b6ee74940c722239ecb715cd950401329382fa0` · `6d21f8e5f97d60d94e728c523bc52e2e150c4211fc4b3c4ead801c92c779029c` | T3a |
| Local table key, vault key 32 × V | `02b8b3cf34f12ea0e5b422f933fc4761894fb50ca0f843b58f90f587f2889745` | T2 |
| Zone for `ID("library")` | `library_w4mpcnkpojdtclwkbbwzuask7y` | T2 |
| Padding of inner lengths 1 · 4,092 · 4,093 · 524,284 · 524,285 | 4,096 · 4,096 · 8,192 · 524,288 (`body`) · 1,048,576 (asset) | T2 |

The generator also fixes the recovery public keys for that secret (T3a), and the preimage hashes and digests of every fixed blob, the head digest included, each owned by the task that commits that blob.

