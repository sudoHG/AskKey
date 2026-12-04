# ADR 0015: Post-quantum device protocol

## Status

Proposed for [#384](https://github.com/sudoHG/AskKey/issues/384). The maintainer decided the platform floor and the in-band upgrade on 2026-12-04. This ADR amends [ADR 0013, Device identity and pairing](0013-device-identity-and-pairing.md) and [ADR 0014, Remote approval](0014-remote-approval.md). Stage 3 of #269 starts on this protocol. Implementation and real-device acceptance follow this record.

## Context

A retained copy of a v1 approval request contains enough ciphertext for someone who later breaks P-256 to recover the agent, credential name, command and working directory. Someone who can also write to the user's private CloudKit database could impersonate a paired approver while a request is outstanding. The credential value goes to the authorized process on the Mac. Deleting a handled record cannot protect copies already made.

Two constraints shape the replacement. The notification extension must decrypt a request and sign a receipt after first unlock, even with the phone locked. Signing an Allow, in contrast, requires the person's current biometrics. Also, an installed pair knows only its peer's three P-256 public keys. A signature by a newly presented post-quantum key proves possession of that key. Only the existing pairing can authorize whose key it is.

## Decision

### Platform and trust boundary

Device features require macOS 26.0 and iOS 26.0, compatible builds at both ends, and hardware that can create and use every required Secure Enclave key. Keep the Mac deployment target at 14. Gate the Devices settings, pairing entry points, coordinator construction, account checks, push handling, polling, remote dispatch and retries before opening device storage or creating a CloudKit container. On macOS 14–25 the updated Mac shows neither pairing nor Devices and sends **zero device traffic**, including on launch, wake and lock. Existing keys and pairings lie dormant until the Mac qualifies or the person erases the library. Local management and on-Mac approval still work.

Set the iOS deployment target in `iOS/project.yml` to 26.0 for the app, kit, extension and tests. Set the root package's platform to `.iOS("26.0")` alongside `.macOS(.v14)`. Isolate the new CryptoKit types behind macOS availability checks in the shared module and its callers. A failure to obtain hardware protection disables device services. A temporary Keychain or authentication failure suspends the operation. Reopening Devices on the Mac restores services and rechecks the account once storage is readable.

There is one device suite for version 2. Neither advertisements, push fields, errors nor timeouts negotiate a version. On a v2 build all v1 network input is refused, including pairing, removals, receipts and denial. A local legacy card is readable only as an upgrade pin. The notification extension enforces the same wire and trust floor as the app. The local Broker keeps its existing wire version and approval rules. [ADR 0002](0002-broker-and-approval-protocol.md)

### Algorithms and keys

Use **P-256 HPKE in PSK mode with a fresh ML-KEM-768 secret as input to the PSK**. Both encapsulations are mandatory on every sealed message. Apple implements the P-256 HPKE key schedule and AEAD, and implements ML-KEM encapsulation and Secure Enclave decapsulation. The composition and its encoding below are specific to AskKey. Use **ECDSA P-256 with SHA-256 and pure ML-DSA-65** for each signature pair. Both sign the same labeled bytes and both must verify under the same pinned card and role. [RFC 9180, PSK mode](https://www.rfc-editor.org/rfc/rfc9180.html#section-5.1.2) · [FIPS 203](https://csrc.nist.gov/pubs/fips/203/final) · [FIPS 204](https://csrc.nist.gov/pubs/fips/204/final)

The public CryptoKit Swift interfaces in both the macOS 27.2 and iPhoneOS 27.2 SDKs declare `MLKEM768`, `MLDSA65`, their Secure Enclave private-key types, `XWingMLKEM768X25519` and `HPKE.Ciphersuite.XWingMLKEM768X25519_SHA256_AES_GCM_256` with the following availability annotation.

```swift
@available(iOS 26.0, macOS 26.0, watchOS 26.0, tvOS 26.0, macCatalyst 26.0, visionOS 26.0, *)
```

Apple ships X-Wing as a single software recipient key (ML-KEM-768 and X25519). The API exposes its seed and offers no Secure Enclave X-Wing type or initializer taking an Enclave ML-KEM handle. The X-Wing HPKE overloads take `HPKEKEMPublicKey` and `HPKEKEMPrivateKey` in base mode. The overloads with `presharedKey:presharedKeyIdentifier:` require `HPKEDiffieHellmanPublicKey` or `HPKEDiffieHellmanPrivateKey`. Choosing those overloads with P-256 preserves both the existing hardware recipient key and the pairing secret. Use `MLKEM768.PublicKey.encapsulate()` (its result has `encapsulated` and `sharedSecret`) and `SecureEnclave.MLKEM768.PrivateKey.decapsulate(_:)`. The signing API is `SecureEnclave.MLDSA65.PrivateKey.signature(for:)`, verified by `MLDSA65.PublicKey.isValidSignature(_:for:)`, with empty ML-DSA context. The 27.0 one-time KEM key APIs are unnecessary.

| Purpose | Long-lived Secure Enclave keys | Key access control |
|---|---|---|
| Message signatures | P-256 signing and ML-DSA-65 | After first unlock, this device only, private key usage |
| Message decryption | P-256 agreement and ML-KEM-768 | Same, so the locked phone can open a request |
| Approval signatures on iPhone | Separate P-256 signing and ML-DSA-65 | When unlocked, this device only, private key usage and current biometric set |
| Approval signatures on Mac | Separate P-256 signing and ML-DSA-65 | After first unlock, this device only, private key usage. The app checks the management session and fresh system authentication at pairing or upgrade consent |

Pass explicit `SecAccessControl` to each initializer. For the iPhone approval pair use `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` with `.privateKeyUsage` and `.biometryCurrentSet`. Freeze one statement, restore both keys with one fresh `LAContext` for that operation, disable passcode fallback, and invalidate it on success, cancellation or failure. Release the result only after both operations succeed and the request or pairing still matches. Never reuse the context for another statement. Enrollment invalidating either key makes the identity unusable. The extension uses only the message and recipient keys. Signing a Deny or a receipt needs no biometrics.

All six persistent private keys use opaque Enclave `dataRepresentation` blobs. No software identity or exportable PQ seed ships. The HPKE sender manages its ephemeral P-256 key internally and offers no Enclave selector for it. Encapsulation secrets, derived symmetric keys, the QR secret and ephemeral sender state exist only for the session or message and are never stored or logged. A self-signed card attests neither platform nor hardware protection to a peer.

### Common encodings

Concatenation below is byte concatenation. `L(x)` is ASCII `AskKey ` followed by the exact lower- or mixed-case text `x`, ASCII ` v2` and one NUL. `H` is SHA-256. `K(ikm,salt,info,n)` is HKDF-SHA256 with those inputs and an output of `n` bytes. Numbers are unsigned big-endian, times are eight-byte whole Unix seconds in ADR 0013's range, and IDs in binary structures are 16 raw bytes. A variable-length field has a four-byte length. Check lengths before allocation, require canonical representations and consume the entire input. Every hash or signature over a received structure uses its exact received bytes.

**Card v2.** Create and freeze one signed card with the v2 identity. Reuse its exact bytes across restarts. The creation time is when this card was signed. Display names travel only inside sealed messages.

```text
02 | platform[1] | created[8]
   | p256Message[33] | p256Agreement[33] | p256Approval[33]
   | mlDsaMessage[1952] | mlKemRecipient[1184] | mlDsaApproval[1952]
   | messageSignaturePair[3373]
```

The platform is 1 for Mac and 2 for iPhone. Use compressed SEC1 points for these P-256 fields and CryptoKit raw public-key representations for the three lattice fields. Validate every public key with its expected type, require canonical re-encoding and reject repeated signing keys, repeated curve points and conflicts with the local identity or a different peer. The card is 8,570 bytes. Its signers cover `L("device card") || preceding fields`. Every signature pair is raw ECDSA `r || s` (32 bytes each), followed by the 3,309-byte ML-DSA signature. A missing, invalid, reordered or extraneous half rejects the entire object.

Keep ADR 0013's device ID, the first 16 bytes of SHA-256 of `AskKey device id v1\0` and the compressed P-256 message key. This preserves routing, the inbox and subscriptions at upgrade. The ID is a lookup key. Trust requires the entire pinned key set. Use canonical lowercase, unpadded Base32 in CloudKit.

**Sealed message v2.** For each new message generate a fresh random message ID unless the kind prescribes its name.

```text
header = 02 | kind[1] | sender[16] | recipient[16] | messageID[16] | sent[8] | expiry[8]
inner  = header | payloadLength[4] | payload | messageSignaturePair[3373]
body   = 02 | mlKemEncapsulation[1088] | hpkeEncapsulatedKey[65] | ciphertextWithTag
```

Sign `L("message") || header || payloadLength || payload` with the sender's two message keys. For an enrolled peer take them from the local list. The exceptions are new pairing and the one-time upgrade below, each with an explicit rule for admitting a candidate card. Refuse a record type, zone, record name, kind, sender, recipient or time that disagrees with the signed plaintext. Apply ADR 0013's lifetime, skew, direction and replay checks. Kinds 7 and 10 are alerts and all others are quiet. Kind 14 remains reserved.

The receiver selects a 16-byte scope from local state. For kinds 1–5 and 9 it is the QR session ID. For paired traffic and upgrade messages it is the pairing ID. The sender uses the same scope. Let `P` and `M` be the recipient's compressed P-256 agreement and raw ML-KEM public keys. Encapsulate to `M`, obtaining ciphertext `E` and the 32-byte secret `Z`. Here `header` is exactly 66 bytes, ending at expiry, and `context` is 114 bytes. The length field belongs only to the signed plaintext.

```text
context = header || scope || H(P || M || E)
info    = L("HPKE") || context
pskID   = L("HPKE psk id") || context
salt    = K(qrSecret, scope, L("pairing psk"), 32)    for every pairing kind
        = empty byte string                           for paired and upgrade kinds
psk     = K(Z, salt, L("ML-KEM psk") || context, 32)
```

Use a single-shot CryptoKit `HPKE.Sender` with `.P256_SHA256_AES_GCM_256`, recipient `P`, `info`, `psk` and `pskID`. Seal the inner bytes with empty AAD. Store `E`, the sender's uncompressed SEC1 encapsulated key and the returned ciphertext (including its 16-byte tag). Opening reconstructs the header from canonical routing fields, decapsulates `E` with the local Enclave ML-KEM key and uses the matching PSK `HPKE.Recipient` with the local Enclave P-256 key. Both secrets feed the HPKE key schedule. An invalid point, wrong key, missing component, incorrect secret or failed tag ends processing before signature verification. Never try base mode or an empty PSK. Hold a sealed envelope for retransmission as ADR 0014 requires.

The recipient first checks the record's canonical IDs, own zone, allowed direction, kind, times and body size. Treat every field as untrusted until the signed inner matches. Reject unknown kinds and body versions before any private-key operation. Require a valid 65-byte uncompressed P-256 point and an exact 1,088-byte ML-KEM ciphertext. ML-KEM can return a pseudorandom secret for an invalid encapsulation of the right length. Only authenticated opening under the resulting HPKE key can establish that both halves agree. A failed AEAD or signature check has no visible reply. Distinguish a transient local hardware error for retry without giving the sender a decryption oracle.

For retired pairing sessions retain only the ADR 0013 cancellation/withdrawal window. Try the current session and still-live retired candidates only for the kinds they can accept. A successful open must also verify the exact session, sender, signatures and, for an undo, the still-current pairing ID. A retired QR secret cannot open a message scoped to another session or authorize an ordinary paired operation. Destroy the secret when that window ends.

**Budget.** Keep the 16,384-byte payload cap. The maximum body is 20,997 bytes (1 + 1,088 + 65 + 70 + 16,384 + 3,373 + 16). The maximum kind 10 request has a 12,917-byte payload and a 17,530-byte body. The six existing record fields, record names and routing overhead fit comfortably within CloudKit's 1 MB non-asset record limit. There is one record per envelope. Pushes carry a record locator and the existing routing hints, never keys, signatures, ciphertext or request content. [Apple's CloudKit data size limits](https://developer.apple.com/library/archive/documentation/DataManagement/Conceptual/CloudKitWebServicesReference/PropertyMetrics.html)

### Obtaining the first recipient key

The first sender needs its peer's ML-KEM public key **before** it can encrypt a pairing request or an upgrade offer. Reserve kind 15, a quiet record containing only a public card. It cannot carry an inner message, display name, request, decision, removal or trust change. Its two uses have different keys and labels. The app handles the record only in the named pairing or legacy-upgrade state. The notification extension ignores it.

```text
body = 02 | AES-GCM nonce[12] | encryptedCard[8570] | tag[16]
AAD  = L("card publication") || purpose[1] || header || scope
```

Use AES-256-GCM with a fresh random nonce per encryption. Here `header` is the canonical v2 header above with kind 15. In both uses the card has its two message signatures. Verify AAD, exact size, times, platform, device ID and card signatures before using its public keys. A routing hint, possession of the wrapping key or a card's self-signatures alone cannot enroll a peer.

| Purpose | Publisher and address | Scope and wrapping key | Acceptance |
|---|---|---|---|
| 1, QR session | Mac to itself in its own inbox, record name = session ID | Session ID. `K(qrSecret, scope, L("QR card publication"), 32)` | The joining phone fetches this exact record by name after a scan or confirmed link. Sender and recipient equal the Mac ID in the QR. Expiry equals the QR expiry. The whole card must open the QR commitment. |
| 2, legacy pairing | Updated phone to the stored Mac's inbox, fresh record name | Existing pairing ID. `K(oldDH, scope, L("upgrade card publication") ‖ phoneID ‖ macID, 32)` | Only a Mac with a legacy entry for this sender can use it. Require all three pinned P-256 keys and platform to match the old card, and the candidate's two signatures over the card. Maximum lifetime ten minutes. |

`oldDH` is the P-256 ECDH shared secret from the local Enclave agreement key and the peer's already pinned agreement key, using CryptoKit's shared-secret HKDF operation. The purpose and scope follow from the lookup. A named QR read from the Mac's zone uses 1, a send from a listed iPhone to a waiting Mac uses 2. The holder of an inbox exempts only its live, self-addressed QR publication from normal deletion. Routing checks the exact 8,599-byte body before key agreement. Neither use invokes the general inner-message parser. The old-DH wrapper protects public-key discovery during migration only as well as the existing curve. Every pairing message that carries a name, every upgrade authorization, and every operational message uses the hybrid sealed body.

Before sending a QR publication, the Mac records its name in local inbox state and reserves the exact envelope in memory. An overlapping poll leaves the matching record and its change token in place. If a new messenger finds unfinished publications for the list's account, it starts a full zone fetch. Ordinary inbox validation then disposes of abandoned records. A name from local inbox state alone never authorizes remote deletion.

### New pairing

1. In a Mac management session, create a random session ID and 32-byte secret. The QR expires in five minutes. Publish the frozen card with purpose 1 before showing the link. Handle a record-name collision by starting a fresh session. Keep this self-addressed record available for named reads while the QR is live, including when the Mac's ordinary zone poll sees its own publication. Delete it on cancellation, expiry or completion, retrying cleanup on the next poll. A phone fetching another device's record never creates its zone or deletes that record.
2. The QR text is the exact prefix `https://askkey.sudohg.com/pair#` plus canonical unpadded Base64url of the following bytes. The 105-byte payload produces a 171-character link. Today's encoder uses correction level M, and the parser caps the link at 200 bytes (v1 uses 195). Version 9-M holds 180 bytes in byte mode. Even 40-M holds only 2,331, less than the public keys alone. The link therefore carries a commitment. The full cards travel in PSK-mode kinds 1 and 2. [QR capacities, versions 1–10](https://www.qrcode.com/en/about/versionPage/versionPage1_10.html) · [versions 31–40](https://www.qrcode.com/en/about/versionPage/versionPage31_40.html)

   ```text
   02 | sessionID[16] | qrSecret[32] | qrExpiry[8] | macID[16]
      | H(L("QR card") || exactMacCard)[32]
   ```

3. The phone checks the exact link shape and expiry and retains ADR 0013's explicit **Continue** for universal links before any fetch or send. Verify the publication and commitment before transmitting even the phone's name. On a missing publication, retry the named fetch while the QR is valid. A mismatch ends the attempt. After verification, read the current paired list and timestamp the request. Its 60-second challenge window starts then. Someone who sees the QR and can read the database can recover the Mac's public card. The QR secret and link remain in memory and are excluded from logs, notifications and accessibility values.
4. Use ADR 0013's request, challenge, reveal and confirmation sequence. Payloads below use the existing bounded UTF-8 name encoding. Every one uses the QR-derived salt, including cancellation and withdrawal. Hashes of a request or challenge cover the complete signed v2 inner bytes. The phone freezes its secret and card before the challenge. The Mac freezes the first verified request and a fresh 32-byte nonce, and the phone freezes the first matching challenge before revealing its secret. The challenge's Mac card must equal the published card byte for byte.

   | Kind | Payload in wire order |
   |---|---|
   | 1 request | session ID, phone card, commitment (32), phone display name |
   | 2 challenge | session ID, request hash (32), Mac card, nonce (32), Mac display name |
   | 9 reveal | session ID, challenge hash (32), phone secret (32) |
   | 3 confirmation | role (1 Mac, 2 phone, one byte), signer ID, transcript hash (32), approval signature pair |
   | 4 cancellation | session ID |
   | 5 withdrawal before challenge | session ID, phone card |

5. The commitment is `H(L("pairing commitment") || sessionID || phoneSecret)`. Check the reveal against it. The transcript hash is `H(L("pairing transcript") || binaryQR || phoneCard || commitment || macCard || nonce || phoneSecret)`. Both complete signed cards, including the agreement, KEM and both approval keys, are thereby bound to the code. Read `K(qrSecret, transcriptHash, L("comparison code"), 4)` as an unsigned big-endian integer modulo 1,000,000. Display six digits on the phone after its reveal was sent. The person enters them on the Mac, with three wrong entries ending the session. The first 16 bytes of `H(L("pairing id") || transcriptHash)` are the new pairing ID.
6. Before either device commits, show the existing consent to this iPhone approving the Mac's read requests. The Mac requires a matching code and system authentication. The phone requires Face ID or Touch ID. Both sign `L("pairing confirmation") || role || signerID || transcriptHash` with both approval keys. Require local consent and both peer approval signatures inside the verified message before adding the peer with protocol floor 2. Keep the existing 30-second late-fetch allowance for the request, 60-second withdrawal, ten-minute session limit, eight-peer limit and session-specific undo rules. New pairing cannot revive an old pairing ID.

### Remote approval

Kinds 6–8 retain their payloads and binding to the current pairing. For kinds 10–13 retain ADR 0014's fields, validation and limits, with layout byte 2 after the pairing ID. Use `L("approval binding")` for the hash of the eight original length-prefixed Broker strings, and `L("approval receipt id")` when deriving the receipt ID from the response ID. The request digest remains SHA-256 of the complete signed request inner bytes. Seal once per approver. The response ID is the decision's message ID.

```text
decision payload = pairingID[16] | 02 | requestDigest[32] | code[1] | ceiling[8] | slot[3373]
statement        = L("approval decision") || 02 || approverID || requesterID
                   || pairingID || responseID || requestDigest || code || ceiling
```

For Allow Once (1) and a single-credential timed allowance (2), the slot contains both approval signatures over this statement. Verify them against the **active** pinned iPhone card in addition to both message signatures. Deny (0) uses 3,373 zero bytes and requires both message signatures. Refuse any nonzero Deny slot. All three payloads occupy 3,431 bytes. The ceiling is zero for codes 0 and 1 and exactly the offered duration for code 2. A denied or interrupted biometric operation cannot send an Allow with a partial slot.

The Mac still checks the exact outstanding request, response ID, digest, offers, current approver generation and deadline on its own clock. The first local or remote decision under the Broker's approval lock wins. Writes and group allowances stay on the Mac. The extension requires a non-empty list account matching the current CloudKit user before fetching, and checks the account and list again after the fetch. It opens and verifies the fetched v2 envelope and reads the current flagged, active Mac entry before showing details or signing a receipt. Any other result gets generic content. The app verifies independently before showing a decision button.

In particular, code 0 has two authenticated message signatures covering the response ID and exact decision payload. It takes the deny-only transition even if read approvals normally ask for authentication. Codes 1 and 2 need four valid signatures in total. A valid Allow for one approver cannot be moved to another response ID, issued as Deny under a different sender, or turned into a different duration by re-encrypting it. Revocation still wins if it returns before the Broker applies the remote decision, even when all four signatures were valid when checked. With End Timed Allow on Lock enabled the remote path still refuses code 2.

### Upgrading an existing pairing once

An upgrade preserves both device IDs, the pairing ID, the three old public keys on each side, local names, pairing time and each side's existing approval flag. A legacy entry has **no operational authority** on a v2 build. A card publication can wake the upgrade state machine, never the Broker. The phone advertises readiness with purpose 2 on migration and when it resumes service with a legacy Mac. The Mac initiates the transaction after it verifies that card. The person can complete the upgrade in Devices and in the phone app without a QR scan, comparison code or new pairing.

Let `M` be the Mac and `P` the phone in the following definitions. `oldKeys(X)` is the concatenation of X's three old compressed public keys in v1 card order. Each party has its own keys and its explicitly stored peer keys. The two parties need not have retained copies of the old card *they sent*. Generate independent random nonces `m` and `p` (32 bytes each).

```text
B = 01 || 02 || pairingID || macID || phoneID || H(oldKeys(M)) || H(oldKeys(P))
T = H(L("upgrade transcript") || B || m || p || H(macCardV2) || H(phoneCardV2))
approval(role) = L("upgrade consent") || role[1] || T
```

Each packet below uses a v2 hybrid body, quiet record, ten-minute maximum lifetime and the existing pairing ID as scope. Every sender's message pair includes its **existing pinned P-256 message key** and its **new ML-DSA message key**, both signing the complete inner message. A received candidate must also verify its self-signatures, retain all three old P-256 keys in their original roles, match its device ID and platform and pass the key-conflict checks. Reject unpaired senders before attempting upgrade. Recheck the account, local storage epoch, entry, phase and candidate bytes at every durable transition, including after authentication.

| Kind and sender | Payload in wire order | Receiver and durable result |
|---|---|---|
| 16 Offer, Mac | `B ‖ m ‖ macCardV2 ‖ H(phoneCardV2)` | Mac freezes the candidate phone card and `m` before sending. Phone checks both legacy identities, its own exact card hash and the candidate Mac card and message pair. It freezes this offer and a fresh `p`. No approval is enabled. |
| 17 Ready, phone | `B ‖ m ‖ p ‖ T ‖ approvalPair(2)` | The phone shows the locally named Mac. On consent its old P-256 and new ML-DSA approval keys sign `approval(2)` under fresh biometrics. It persists the proof before sending. The Mac checks the frozen offer, recomputes `T`, verifies both signatures with the pinned old approval key and the candidate PQ approval key, and durably enters the authorizing phase. |
| 18 Commit, Mac | `B ‖ T ‖ approvalPair(1)` | After management and system authentication for this peer, the Mac signs `approval(1)` with its old and new approval keys. It persists the proof and committing phase before sending. The phone accepts only its own Ready transcript and both Mac approval signatures. It atomically pins the Mac's v2 card as active and records `T` for acknowledgement. |
| 19 Acknowledgement, phone | `B ‖ T` | Sent only after that durable pin, under both pinned message keys. The Mac accepts only its committing transcript, then atomically pins the phone's v2 card as active. Only now can its existing flag restore the phone to the Broker, with a fresh generation. |

These messages prove possession of both recipient keys in both directions as well as the signing keys. An unflagged pairing upgrades with its flag off. Neither endpoint adopts a flag from the other. No automatic biometric prompt follows a push. If the person declines, the pairing remains inactive and can resume from its saved transaction or be removed locally. Legacy pairs with a temporarily absent peer can wait indefinitely without sending a read request.

`B` occupies 114 bytes. Offer, Ready, Commit and Acknowledgement payloads respectively occupy 8,748, 3,583, 3,519 and 146 bytes. Enforce these exact lengths. For Offer, the phone learns the Mac's PQ verification key from the enclosed candidate card, checks its P-256 continuity against its stored Mac, then verifies the message pair. For Ready, the Mac verifies using the exact phone card it froze before offering. For Commit and Acknowledgement both parties already have the candidate or active key set. Missing a candidate in one of those states is a local integrity failure. Fetching a different card cannot repair it.

**Loss, duplication and restart.** Run one durable transaction per (device ID, pairing ID). The first valid input for a phase fixes its logical bytes. Duplicates with those bytes resume the saved next output. A changed offer, nonce, card, role or transcript under that transaction is refused. An early packet cannot skip a phase. Persist the next phase and its logical outbound payload in one list write before acknowledging a fetch or starting a send. A store failure leaves the last durable phase in force. Retain previously produced consent signatures through restarts and transport expiry. Only a new, explicitly chosen consent may prompt again after cancellation.

Retry a pending send at startup, foreground or network recovery, and after 30 seconds while services are running, honoring a longer CloudKit retry-after measured from the response. Retry the exact envelope while valid. After expiry reseal the same logical payload with a fresh record name and times. A waiting phone republishes its same card until an offer is saved. A waiting Mac resends its offer or commit, and a ready phone resends Ready. A valid duplicate can trigger that resend even if its record ID was seen before, without repeating any state change. Rate-limit replies to one per peer per 30 seconds. Discard an unauthenticated record without reserving its ID permanently. The active phone answers a matching duplicate **v2 Commit** with its acknowledgement, including after restart. It compares `B`, `T`, pinned keys and both approval signatures again. It never accepts a new upgrade for that pairing. After the Mac commits, duplicate acknowledgements do nothing.

A CloudKit save (including "record already exists") establishes no peer state. Only the expected verified reply advances a sender. Duplicate detection for kinds 16–19 runs after authentication and before the ordinary already-processed-ID shortcut. Prefer an already saved next envelope, comparing logical payloads even when transport IDs or signing randomness differ. An iPhone awaiting the person's action does not send Ready. A Mac awaiting its person's action does not send Commit. On published-card mismatch, a new nonce under an already frozen offer, failed authorization or prolonged silence, offer local retry of the saved step or local removal. Never resolve a conflict by choosing the newest CloudKit timestamp.

Local removal, erase, identity reset and a replacement pairing defeat every queued write and send for the old entry. Account unavailability suspends work, and a different account cannot advance it. When paired Macs remain on the iPhone under a different Apple Account, the notice explains that they belong to the previous account and asks the person to sign back in or remove those Macs. A committing Mac uses its frozen candidate to send or verify a v2 unpair for that pairing. A ready iPhone verifies that notice with its frozen Mac candidate. Process a verified unpair ahead of a Commit or Acknowledgement in the same batch. Approval and delivery still require an active peer. Earlier phases may require removal at both ends. The two sides can briefly disagree about completion if the last acknowledgement is lost. The Mac keeps decisions local until it receives the acknowledgement. The phone can repair that loss without reopening old trust.

**Exposure at upgrade.** Continuity is only as strong as P-256 **at the time the upgrade runs**. An active attacker able to impersonate the existing keys and write the private database could introduce their own PQ keys, prove possession and become the pinned peer. The extra signatures prevent a one-sided or accidental substitution and protect a correctly completed upgrade against a later curve break. They cannot establish the provenance of the *first* PQ key independently of the old pairing. A later curve break alone cannot decrypt properly established v2 traffic or forge either required signature pair. Historic v1 ciphertext keeps its original exposure.

### Local storage and lifecycle

**Device-state gate.** The Mac coordinator and Vault share one `DeviceUpgradeAccess`. The iPhone app, list store and messenger likewise share one. Under its lock, every account notification advances the traffic generation immediately, including during an earlier recheck. Any uncertainty reading or writing the device identity or list, and the start of reset or erase, also advance the storage generation. A removal or replacement revokes its old pairing ID before its first suspension or write. Only the newest account check may open the gate, after verifying the current identity, list and account binding together. Mac invalidation revokes Broker generations under the same lock. Recovery issues fresh generations to eligible entries from the verified list. Revoked pairings, sealed retries and decisions verified against an earlier generation retain no authority.

Capture a `DeviceSendPermit` when creating work. Carry it through queuing, sealing, consent and transport preparation. Check it under the gate lock at `CKDatabase.add` for every record, zone or subscription mutation, and again before applying a durable result or advancing an inbox token. Include the pairing ID for peer work and check transport retirement before submission. A stale inbox operation leaves its records for retry. An invalidated pairing session ends and asks the person to start again. Terminal removal notices use the old pairing only after revocation, within the originating epoch. Reset cleanup admits deletion only for the retired inbox after local erasure and an account check. The notification extension independently verifies the current account, identity and pinned peer before submitting a receipt or delivery reply.

Enabling traffic after a suspension starts a fresh epoch. An authentication failure closes only the epoch of the failed fetch before the platform rechecks the account. An iPhone account recheck can activate only the same ready services that started it. A failed identity retires those services until reset. Zone and named fetches require an enabled permit. Each inbox batch captures the pairing revision before the first read and retains it through deletion and token commit. A verified unpair interrupted before its list write may verify again under a fresh account and storage permit. Its conditional removal matches the exact stored pairing, which stays revoked for ordinary traffic.

The iPhone app records the old pairing ID synchronously in the shared device Keychain account `revoked-pairings` when removal or replacement starts. Only the app writes the latch. If it cannot publish the latch, removal reports failure before changing the list and may be retried. The latch holds at most eight IDs, prunes IDs confirmed absent after a durable list write and erases the item during identity reset. Each latch write, including pruning to empty, stores a fresh revision. Immediately before submission the extension reads the latch on both sides of its paired-list read and requires identical revisions and an unrevoked, matching pin. A read error, a revoked pairing or extension timeout suppresses submission. The app can begin removal in the microseconds between the extension's final Keychain read and `CKDatabase.add`. This is acceptable because receipts and delivery-check replies grant no approval authority.

The iPhone saves a new decision as unsubmitted and durably marks it possibly submitted before handing its envelope to the transport. While the app runs, the original permit also records entry to the submission call. A crash during handoff or an older file without a marker leaves the outcome uncertain. After invalidation or relaunch, a verified, current request with a demonstrably unsubmitted decision offers the choice again. Allow requires fresh biometrics. A possibly submitted decision waits for the Mac's outcome or a new request. Retries of sealed bytes require the original live permit.

After persisting an upgrade outbox, inbox processing and timer retries submit its save in the background, with at most one outstanding background save per pairing and eight per messenger.

The phone's legacy entry can retain one `legacyPublication` envelope. Persist it before the first send, reuse it until expiry, and clear it when the Offer is saved. Same-platform peers and ambiguous pairing IDs do not schedule upgrade polling. The 30-second schedule continues after the last phone-side activation while an acknowledgement remains pending. After welcome setup, the iPhone enables retries for the account it verified and bound to the list. Capture the account generation before fetching zone changes or named records. A suspended or invalidated generation defers incoming upgrade work without deleting its record, advancing the token, or charging a processing failure.

**Identity.** Add one generic-password account `device-identity-v2` in each existing device namespace. Its value is `02 || phase[1] || importSource[32] || six length-prefixed Enclave blobs || cardV2` in the public-key order of the card. Phase 0 means local installation in progress and phase 1 means the v3 list has been installed. At phase 0, `importSource` is the digest of the verified legacy list item, including its tag on Mac, or 32 zero bytes for confirmed absence. At phase 1 it is all zeros. On Mac authenticate the whole value under the existing account-bound `DeviceKeyBlobAuthentication` construction and pinned login-keychain App-only ACL. Verify the tag before parsing. On iPhone use the existing nonsynchronizing shared device access group, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. These are protections on the stored opaque handles. The Enclave's stronger approval-key ACL applies even to a process able to read the item. The extension restores only its four operational handles. Check that the six public keys recovered by the app equal the stored signed card.

On first qualifying use, serialize migration with the device writer. A complete legacy identity is authenticated/restored before creating any PQ keys. Reuse the three original Enclave blobs byte for byte, generate the three new ones with explicit ACLs, sign the card, and atomically add the whole phase-0 item. With no prior identity and no paired state, use the normal first-pairing/welcome trigger and generate all six. Validate a read-back before writing the list. A racing add reloads the winner. A malformed, partial, missing-but-referenced or unauthenticated identity refuses operation and offers the existing reset flow. A locked Keychain, cancelled prompt or inaccessible account is retryable. Never generate replacements for referenced keys.

**Paired-device list.** Keep the single `paired-devices` item. Use version 3 of its sorted-key JSON with top-level `version`, `owner` (the hash of the local v2 card), `devices` and an optional `listAccount` (the CloudKit user record name). Retain the current names, representations and limits for metadata, including the required `approver` Boolean. Encode binary fields with padded standard Base64 and no escaped slashes. Every entry has a required `card` and `phase`. Intermediate phases keep the immutable old peer card in `card`. The app validates the entire list, including its owner, required fields, roles, lengths, signatures, pin consistency and phase invariants, before making any entry available.

The Mac's list HMAC covers the account binding. On iPhone the binding survives reinstall whenever the Keychain retains the list. At startup restore the binding before opening account-specific state or checking CloudKit, and start the inbox with a nil change token. Only while converting the verified legacy list in phase 0, import the Mac `device-inbox.json` list account or iPhone `inboxPosition` account. Preserve an existing v3 binding, including nil. An account name must contain 1–256 UTF-8 bytes and no control characters. Discard invalid migration metadata and cache documents larger than 64 KiB. Ordinary list edits and upgrades preserve the binding. Only an empty list may adopt the signed-in account. If peers remain and neither source identifies their account, keep approvals and upgrades paused and show the account notice so the person can remove the peers and pair again. Reset and erase delete the binding with the list.

A Mac that encounters an I/O error reading the legacy cache leaves the list import pending and retries when storage recovers.

| Phase | Durable state beyond the entry | Work allowed after relaunch |
|---|---|---|
| `legacy` | Old peer card only | Phone may publish its card. Mac may accept that publication to start an offer. |
| `offered`, Mac | Frozen phone candidate and exact Offer payload | Resend Offer. Only Ready for this offer can advance. |
| `answering`, phone | Frozen Mac candidate, received Offer and freshly drawn `p` | Present consent to this saved transcript. Process an identical offer once. |
| `ready`, phone | Above plus exact Ready with the completed phone consent | Resend Ready without another prompt. Only the matching Commit can activate the Mac. |
| `authorizing`, Mac | Frozen phone candidate, Offer and verified Ready | Present Mac consent for this transcript after verifying the phone proof again. |
| `committing`, Mac | Above plus exact Commit with the completed Mac consent | Resend Commit. Only the matching acknowledgement can activate the phone. |
| `active`, either | Pinned v2 peer card. For upgraded pairs, completion receipt `B ‖ T` | Normal v2 traffic subject to the flag. Resume any pending acknowledgement. An older active phone entry with only a receipt seals and sends its acknowledgement once. |

Use a `transaction` object with `candidate`, `offer`, `phoneNonce`, `ready` and `commit` fields as required by the table. The Mac reads `p` from Ready. Only the phone stores `phoneNonce` separately. An `outbox` member in the transaction holds at most one current sealed envelope for its outbound phase, using the existing envelope fields. Validate it against the saved logical payload when preparing it, bound it on read, and replace it on expiry. Retryable ciphertext can be discarded and recreated from the authorized logical payload if the process stopped between the phase write and the first seal. Persist the envelope before its first send. A valid peer reply must pass every check even when a local outbox is lost. Active entries discard the transaction and keep the separate `receipt` field for upgraded pairs only. The phone writes the exact `acknowledgement` envelope and `acknowledgementPending` flag atomically with activation. A successful submission clears the flag and retains the envelope for a matching duplicate Commit until expiry. New QR pairs have no upgrade state. When checking other peers for key conflicts, include both pinned and pending candidate keys.

Read v1 lists with every flag false, v2 lists with their required flags, and preserve all metadata on import. On Mac verify the existing list HMAC over exact stored bytes **before** decoding. Use the same `PairedDeviceListAuthentication` tag and derived key for v3 so the integrity check covers the version, pins, journal and flags together. On iPhone the app alone writes the shared list, and the extension refuses legacy, intermediate or unreadable entries. Validate limits and key conflicts across entries. Legacy entries sharing a pairing ID cannot enter the Broker or upgrade while ambiguous. Local management can still distinguish and remove them by peer and pairing ID. A historical same-platform peer also remains removable in the legacy phase. Only a Mac and iPhone pairing can enter the upgrade exchange.

Install the entire v3 list atomically under the existing account, including an empty v3 list for a new identity. Then replace the phase-0 identity with phase 1, verify both items, and delete the three superseded v1 accounts. On interruption, phase 0 with the exact legacy import source finishes the import, and phase 0 with a verified v3 list for this owner finishes activation. A missing source that was present at phase 0 is an error. Until activation, send nothing and expose no approvers. A phase-1 identity requires a matching v3 list, including when empty. A missing list or an earlier list version fails closed. Leftover old blobs after activation are cleanup work. An old build cannot decode the v3 list. Rolling back the entire device and its Keychain to a historical snapshot is outside this guarantee.

**Size and interrupted replacement on Mac.** Today's `DeviceKeychainAccount.maximumItemSize` and isolated file store enforce 65,536 bytes. Eight 8,570-byte cards alone occupy 68,560 bytes, or 91,424 bytes as eight padded Base64 fields before any metadata or transaction. Keep the eight-peer limit. Bound each wrapped key blob to 32 KiB, the identity item including its tag to 256 KiB, and the whole list including its tag to 1 MiB. One entry can contain at most one candidate, one payload per upgrade step and one outbound envelope. Enforce the same account-specific bounds before parsing and on write in the production and isolated stores, including in the extension. Keep the current limits on unrelated items.

The Mac's `AppKeyStore.saveDeviceItem` deletes the existing item before adding and verifying a fresh App-only item. Keeping that ACL rule requires a recoverable replacement for the identity and the list. Under the device lock use one new, temporary pinned Keychain account, `device-state-write-v2`. Its value is the following binary intent plus the existing account-bound MAC computed under that new account name.

```text
02 | target[1] | previousPresent[1] | previousItemHash[32] | newItemLength[4] | exactNewItem
```

Target 1 means `device-identity-v2`, target 2 means `paired-devices`. Use a zero presence byte and 32 zero bytes for a confirmed absent predecessor, otherwise 1 and SHA-256 of the entire old item. The replacement includes its normal target-account MAC. Bound the intent to 1 MiB + 71 bytes, including its own 32-byte tag. Permit only a valid next transition for the current owner and verify both MACs before applying it.

1. Recover an outstanding intent before starting a write or reading usable state. Under the lock re-read the expected predecessor, validate the transition and add the intent as a new App-only item. An existing intent cannot be overwritten. Verify the stored intent before deleting a target item.
2. With the intent durable, a target matching the predecessor or a missing target can be installed by the existing fresh-item procedure. A target already equal to the new bytes needs no write. Any third value is a conflict and blocks device services. Verify the exact new target and only then delete the intent. An interrupted add, replacement, verification or cleanup is resumed by the same rule. No device operation observes a missing target as an empty list during replacement. If the outcome is uncertain, suspend service until the intent and the target reconcile.
3. The iPhone has a single list writer and updates an existing data-protection item with `SecItemUpdate`. Use add-if-absent for creation. Its two-item identity/list installation follows the phase-0 procedure above. The extension reads identity and list, requires phase 1 and a matching owner, and never runs migration, signs an upgrade, repairs a journal or writes the list.

The Vault retains its refusal of ordinary list edits that change a card or flag under an existing pairing ID. Give only the verified upgrade state machine a compare-and-update operation under the device storage lock. Re-read the current entry, old card, transaction, account and epoch before changing anything. Activation replaces the card and records completion in the same write. Local removal revokes the generation before writing. Ordinary reconciliation admits only active v2 entries, and the final remote Allow re-reads the current active flagged entry. On upgrade installation drop v1 outboxes, outstanding remote bindings, pending iPhone cards, resend state and terminal markers. Discard stale callbacks. Before discarding iPhone requests, mark any existing encrypted history for completed entries only. On the first readable, account-bound load, remove its unfinished entries before reconciliation. Previously completed entries keep their outcomes, end times and ADR 0014 retention limits. Never translate or resend an old decision as v2.

Local erase and identity reset first stop services, invalidate storage epochs and revoke approvers. Latch deletion before removing any item. While deletion is pending, discard the replacement intent without replaying it. Delete both generations of key items, all lists, transaction proofs and receipts, cached envelopes, QR state and inbox tokens. On iPhone also clear pending approvals, extension state and history as on today's identity reset. Preserve the existing best-effort deletion of the device's own zone and subscriptions on a capable OS. Local deletion completes independently of the network, including on a Mac below 26. Retry incomplete local cleanup before creating another identity. A later setup generates fresh keys and device ID. Existing peers cannot authenticate it under the removed pairing. Neither device keys nor pairing state enter a backup export.

On Mac the reset latch is a pinned App-only Keychain item, `device-reset-v2`, containing `02` followed by the old 16-byte device ID when known, authenticated by `DeviceKeyBlobAuthentication` under that account. Both initiation and recovery revoke approvers and invalidate the storage epoch. The iPhone deletion latch likewise stores its marker byte `01` followed by the old device ID when available. Accept earlier one-byte latches. Retain the ID across local deletion and restart until the bounded remote cleanup attempt returns. A refused list during installation, migration or startup offers the same management-session reset. A readable, authenticated v2 card supplies the old device ID even when the list cannot open. On both platforms, attempt remote inbox removal after local cleanup with a ten-second wait limit. Permanently retire the old transport before deleting the zone and subscriptions. Any saves already submitted finish before deletion, and late fetch or preparation responses cannot recreate the inbox.

### Mixed versions, release and documentation

Ship the Mac release and the compatible iPhone app **with its extension** together. Update the README, its translation and SECURITY.md in that release. The README gives both OS minimums, the Mac-only path from macOS 14, and the instruction to update both apps and open them to finish upgrading a pairing. Show a pending peer on a capable updated device as waiting for the other app or for local consent. A timeout alone cannot distinguish an old build, an offline device or a deleted record.

An already installed old iPhone build recognizes only the 195-character v1 link and card format. A scan or universal link for v2 reaches its existing invalid-code path. An old paired phone may still list the Mac or show an old cached card. The updated Mac sends it no approval requests, refuses any v1 reply and keeps its local prompt available. Quiet upgrade records cannot display a decision prompt in the old app. Conversely, the updated phone refuses an old Mac's v1 requests, decisions and QR codes. Its extension can show generic system notification text, without verified details or a receipt. A phone below iOS 26 must update its OS or use a supported phone to regain remote approval.

| Mac | Phone | Result for a previously paired user |
|---|---|---|
| Updated app, macOS 14–25 | Any build | The pairing is dormant. Local approval works. The Mac does no device discovery or migration on the network. |
| Updated app on 26+ | Old build on any supported iOS | The Mac keeps the legacy pin pending. No remote request is created for that entry. Updating the phone and opening it permits the in-band exchange. |
| Old app | Updated app on iOS 26+ | The old Mac may still try to send v1. The updated app and extension refuse it. The phone's card publication grants the old Mac no authority. |
| Both updated, one endpoint waiting for consent | Both on 26+ | The existing pair is visible but cannot approve remotely. A retry continues the saved step. |
| Both updated, acknowledgement lost | Both on 26+ | Only the phone has committed. The Mac resends Commit. A verified acknowledgement restores the Mac's v2 path. |
| Both active | Both on 26+ | Only v2 requests to currently flagged approvers qualify. The Mac still provides local approval in parallel. |

The Mac's pending status reflects the last verified upgrade step. The old iPhone binary cannot be made to display a new update-required message. The Mac's Devices row and the coordinated release notes explain the update and consent steps. Installing the old binaries at both ends can still run their old code against historical state. The v2 guarantee applies at every updated endpoint.

SECURITY.md must name the two encryption inputs, both required signatures, the distinct biometric Allow and message-signed Deny paths, the public-card bootstrap, and the P-256 continuity and historical-ciphertext limits. State which request metadata leaves the Mac under end-to-end encryption, which routing fields CloudKit sees, and that credential values stay on the Mac. The design adds no forward secrecy against later possession of both long-lived recipient keys. Apple controls APNs and transport. Vault encryption, backup encryption, Sparkle signing and TLS are out of scope.

### Encoding test vectors

These vectors fix the byte encodings independently of hardware and signature randomness. `ID(s)` means the first 16 bytes of SHA-256 of the ASCII text in parentheses with no terminator. Repetition below means copies of one ASCII byte. The placeholder card, public-key and encapsulation buffers test serializers and derivations only. A production decoder must refuse them. Separate successful cryptographic vectors require valid keys, signatures, ciphertexts and tags.

For pairing, take the Mac and phone IDs as `ID("M")` and `ID("P")`, the session as `ID("session")`, the QR secret as bytes 0 through 31 in increasing order, and expiry as 1,800,000,300. The test Mac card is 8,570 copies of uppercase M and the phone card 8,570 copies of uppercase P. Use bytes 31 through 0 in decreasing order for the phone secret and 32 copies of uppercase N for the challenge nonce. In the request header use kind 1, phone to Mac, `ID("msg")`, sent time 1,800,000,000 and expiry 1,800,000,600.

| Derivation | Expected value |
|---|---|
| SHA-256 of binary QR | `17427299acb0ed45f0e7f78be89221b90dcf3e23340c04f297cd68d51590e39d` |
| Phone's pairing commitment | `7eb7193393b2f11b366471db88f2aaf5061a4d3d2c35fee937bdda0dba7bd5d2` |
| Pairing transcript hash | `9d39035c31fb32ac20ecdabd5e05c1b94473b6dd7ae08795484d1d7e67220f07` |
| Comparison digits on phone | `540 778` |
| SHA-256 of HPKE info, using 33 A bytes for the agreement key, 1,184 K bytes for the ML-KEM key and 1,088 E bytes for its encapsulation | `2e6fe61b38bbb7832f191122bb8a530b015bbe6362e0c4fc251f8f67e2a58299` |
| PSK with those inputs and 32 uppercase Z bytes for the ML-KEM shared secret | `ed25ebba673684a2c11a4f46dd49ac6ca32b358152a98f608e2302f667a1a69a` |

For the upgrade transcript, use the same IDs and candidate cards, `ID("pair")` for the pairing ID, 99 lowercase m bytes and 99 lowercase p bytes for the respective old key triples, and 32 of those respective bytes for the two nonces. The resulting `T` is `74e128d66b48f894407a63d11fb6e9324ada2264aa6467a3cc1bd2d24b8ce057`. For a timed decision by that phone, use `ID("response")`, SHA-256 of the ASCII word `request`, code 2 and ceiling 1,800. The resulting approval statement has 134 bytes and SHA-256 `20d66d3a1534cb3f200a7fe7c54a7c0232b99c60fff260d49efce626cd251011`.

### Implementation and acceptance

1. **Codec and identity.** Implement strict encodings, labeled derivations, explicit key protections and independent verification under both algorithms in `AskKeyDevices`. Publish fixed synthetic vectors for card, inner message, ML-KEM-derived PSK, HPKE info, AES tag, QR commitment, link, comparison code, approval and upgrade transcript. Cross-open with an independent implementation of the specified composition. Check exact lengths and a maximum-size request. In CI use software keys only in test targets.
2. **Trust and storage.** Exercise empty, v1, v2 and v3 lists, unflagged and mixed entries, eight full peers including pending upgrade proofs, bad tags, missing blobs, swapped slots and a corrupt phase. Interrupt after every identity/list migration write and every upgrade send/commit boundary, including deletion of the old items. Restart and compare IDs, pins, flags, names, proof bytes and generations. Race a verified update against removal, a new pairing, account change, reset and erase. A stale result cannot add an entry or activate an approver.
3. **Pairing and adversarial messages.** Test wrong or missing PSK, either wrong decryption key, changed encapsulations, malformed lengths, unknown versions, substituted cards, recipient and record-type swaps, modified QR commitment, reveal before challenge and confirmation for another role. Corrupt, remove or exchange each half independently on cards, messages, pairing confirmations, upgrade proofs and Allow statements. A valid message pair cannot stand in for approval keys. Check Deny padding and that a failure never changes trust, reveals details or grants a read.
4. **Upgrade and downgrade.** Test both update orders, two current builds, a permanently old or offline peer, delayed and duplicated packets, expired envelopes, missing last acknowledgement and simultaneous fetches. Alter endpoints, old pins, target version, individual PQ keys, nonce, role and transcript. Replay across versions, accounts, pairings, fresh requests and completed upgrades, including v1 removal and Deny and v1 input rewrapped in a v2 body. Verify the same approved transaction commits once and only once. Test retry after cancelled consent. A v1-only peer never produces an active v2 entry.
5. **Apps and release.** Exercise every Mac startup, push, wake, lock, settings and dispatch path below 26 with a transport that counts constructions, fetches and sends. All counts must be zero, even with a stored pairing. Exercise old/new build and extension combinations, old cards in the request store, the generic-notification path, named and zone fetches, and the Broker's first-decision-wins race. On a real Mac and iPhone at the OS floor, verify six-key creation and restore, maximum list persistence, locked-after-first-unlock receipt/decryption, before-first-unlock refusal, biometric cancellation and enrollment change, one fresh authorization per Allow, camera scanning and an upgrade interrupted between commit and acknowledgement. SDK declarations and simulator success do not establish these hardware behaviors.

## Consequences

Breaking either encryption component alone does not expose correctly sealed v2 requests, and forging either signature algorithm alone cannot authorize an Allow. A broken component, unavailable Secure Enclave or missing peer update can still stop delivery. The user can decide the request on the Mac throughout. The cost is larger records, one public-card lookup at new pairing, and a one-time authenticated exchange per existing pairing. The six-digit comparison and the person's choice of which device to enroll remain part of the security boundary.
