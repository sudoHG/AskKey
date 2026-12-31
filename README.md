<p align="center">
  <a href="https://askkey.sudohg.com/"><img src="assets/readme/website-en.jpg" width="720" alt="Ask Key: No key leaves without your seal. The Mac key manager for AI."></a>
</p>

# Ask Key

<p align="center"><a href="README.zh-CN.md"><img src="https://img.shields.io/badge/README-%E7%AE%80%E4%BD%93%E4%B8%AD%E6%96%87-b8281e?style=for-the-badge" alt="Read this in Simplified Chinese"></a></p>

[![CI](https://img.shields.io/github/actions/workflow/status/sudoHG/AskKey/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/sudoHG/AskKey/actions/workflows/ci.yml) [![Release](https://img.shields.io/github/v/release/sudoHG/AskKey?style=flat-square&label=release)](https://github.com/sudoHG/AskKey/releases/latest) [![Downloads](https://img.shields.io/github/downloads/sudoHG/AskKey/total?style=flat-square&label=downloads)](https://github.com/sudoHG/AskKey/releases) [![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?style=flat-square&logo=apple)](#install) [![Stars](https://img.shields.io/github/stars/sudoHG/AskKey?style=flat-square&label=stars)](https://github.com/sudoHG/AskKey/stargazers) [![License](https://img.shields.io/github/license/sudoHG/AskKey?style=flat-square)](LICENSE) [![README views](https://hits.sh/github.com/sudoHG/AskKey.svg?style=flat-square&label=README%20views)](https://hits.sh/github.com/sudoHG/AskKey/)

**The Mac key manager for AI.** Your keys stay encrypted on your Mac, and AI agents use them only through Ask Key:

- **Find keys:** agents look up what they need in Ask Key's catalog, so you stop pointing the way.
- **Your rules:** everyday keys pass, sensitive ones wait for your approval, and some stay hidden.
- **Locked down:** a key goes only to the program that needs it; the agent never sees the value.

**[Download for Mac](https://askkey.sudohg.com/download/AskKey.dmg)** (free, notarized, Apple silicon, macOS 14 or later) · [Website](https://askkey.sudohg.com/)

> **Settings → Export Backup…** saves every credential to one encrypted file that only its recovery key opens. See [Backup](#backup).

<p align="center">
  <img src="assets/readme/approval-prompt.png" width="300" alt="Ask Key approval prompt: Claude Code wants to use Staging API to run ./deploy.sh, with the buttons Allow once, Allow for 30 minutes and Deny">
</p>

## Why it exists

Coding agents need real secrets to deploy code, call APIs or log in to servers. The usual shortcuts are pasting a key into a chat, writing it into a prompt or leaving it in a `.env` file. Each of those hands plaintext to every tool, transcript and log that can read it, and you rarely see which agent used what.

Ask Key takes the secret out of that path. The agent never holds the stored value. It asks, you decide, and the value goes only to the program that needs it.

## Install

Ask Key must stay at exactly `/Applications/Ask Key.app`, under that name, or agents cannot connect.

With [Homebrew](https://brew.sh): `brew install --cask sudohg/tap/askkey`, then go to step 4. To install by hand:

1. Download [AskKey.dmg](https://askkey.sudohg.com/download/AskKey.dmg) and [AskKey.dmg.sha256](https://askkey.sudohg.com/download/AskKey.dmg.sha256). The same files are attached to the [latest release](https://github.com/sudoHG/AskKey/releases/latest).
2. In the download directory, verify the checksum before opening the DMG:

   ```bash
   shasum -a 256 -c AskKey.dmg.sha256
   ```

   Continue only if the check reports `OK`.
3. Open the DMG, double-click `Ask Key.app` and choose **Install**. You can also drag it into Applications and open it there.
4. Open Ask Key and follow the three steps below.

To upgrade or remove it later, see [Upgrade](#upgrade) and [Uninstall](#uninstall).

### Start in three steps

The welcome page walks you through the same steps.

1. **Store a credential.** Choose **New Credential**, or **Import from File…** to bring in a `.env` file. New credentials default to **Ask every time**.
2. **Connect your Agent.** Open **Agent access**, choose **Connect** next to your client and review the change before confirming. See [Supported clients](#supported-clients).
3. **Try it once.** Send your Agent the sample prompt from **Agent access**, for example "Use Staging API from Ask Key to run a command that checks its variables are set, without printing their values". Ask Key shows an approval prompt; choose **Allow once**. The Agent sees only the command's output, and the use appears in **Access records**. In your projects, ask for real commands such as `./deploy.sh` the same way.

## Windows

Ask Key itself is a macOS app. Community contributors maintain third-party Windows ports in their own repositories:

- [A1mAssist/AskKey](https://github.com/A1mAssist/AskKey): C# and WinUI
- [WENGENG-boop/AskKey-Windows](https://github.com/WENGENG-boop/AskKey-Windows): Rust and Tauri

## How it works

Ask Key stores text credentials (API keys, tokens, passwords) and files (SSH keys, `.p8`, PEM, service-account JSON). One credential can have several parts, each mapped to an environment variable name. You add credentials by hand or import a `.env` file in the app.

```mermaid
flowchart LR
    A[Agent] --> H["askkey helper"]
    H --> B["Broker in the app"]
    B --> P{"Your approval"}
    P -->|approved| T["Target process (environment)<br/>or short-lived private file"]
    P -->|denied| X["Nothing delivered"]
```

An agent first reads a catalog of credential names, usage instructions and variable mappings. The catalog never contains values. When the agent needs a credential, it runs its command through the helper, and the Broker inside the app decides whether to ask you. After approval, text parts become environment variables of the target process, and file parts are written to a random file in a private directory that is removed after a short time. The agent gets the target's output (through the helper) or just its exit status (through MCP), never the stored value.

```bash
askkey run --wait-for-approval \
  --credential "Staging API" \
  --operation-id deploy-001 \
  --caller-name "Codex" --caller-purpose "Deploy staging" \
  -- ./deploy.sh
```

The helper ships inside the app bundle at `Contents/Helpers/askkey`. The target gets only the selected credentials, under the variable names set on each part, plus a filtered copy of the inherited environment.

## Permissions

Each credential has one permission:

| Permission | Effect on agents |
|---|---|
| Allow | Agents can use it without a prompt. Delivery still goes through the Broker. |
| Ask every time (default) | Every use waits for your approval. |
| Hidden | Not in the agent catalog; agents cannot request it. |

With [sync](#sync-between-macs), **Allow** can come from another Mac. To decide on this Mac, turn off **Use Allow from other Macs** in Settings → Sync. The permissions this Mac already has stay as they are, including an **Allow** it received, so change those you don't want.

When you approve a read, you choose **Allow Once** or a timed allowance: a number of minutes during which that credential can be read without asking again, until it ends or you revoke it. For a grouped credential, you can also allow the eligible credentials listed in **Details** together. Later additions are excluded, and the whole allowance ends at the earliest member expiry if that is sooner. Active allowances appear at the top of the library with remaining time and revocation actions; **Revoke Group Allowance** ends the whole grant. Pending requests expire after five minutes.

In **Settings**, **End Timed Allow on Lock** is off by default and requires system authentication to turn on or off. Once enabled in this process, screen lock, sleep or user switch ends single and group timed allowances and unconsumed timed approvals, and cancels prepared runs containing a timed credential. New timed grants are refused while locked, asleep or switched out, including when the screen state is unknown. See [SECURITY.md](SECURITY.md) for the adoption and sleep limitations.

Agents can also write: create, modify or delete a credential, set its usage instructions and group, or move credentials and create, rename or delete groups in one batch. Every write needs your approval for that operation (a batch is approved once), the approval is tied to the exact content you were shown, and it cannot be reused for another change. Permanent deletion stays in the app.

## Supported clients

![The Agent access page in Ask Key](assets/readme/agent-access.png)

Ask Key supports Claude Code, Codex, Cursor, Grok CLI, GitHub Copilot (Copilot CLI and VS Code), Antigravity and OpenCode.

**Agent access** reads local settings files to group clients. **Connected** means the expected entry and any required reminder are in place. Open the row and choose **Check Again** to verify the connection. Choose **Review** for a problem, or click a name under **Not on this Mac** to run the full check.

**Connect** starts the check. Once you confirm the change, Ask Key

- adds Ask Key as an MCP server in the user-level configuration, keeping a private backup and your other settings;
- installs a discovery hook that reminds the agent to look up the catalog before common direct SSH commands; Antigravity instead gets one reminder at the start of each session;
- verifies the configuration, the bundled helper and the Broker.

OpenCode has no reminder before SSH: Ask Key adds only its MCP server there, and Agent access says so. Commands you approve run as children of Ask Key, outside any client sandbox; when a sandbox keeps the helper from reaching Ask Key, use Ask Key's MCP tools if the client starts them outside its sandbox, as described in [Client sandboxes](docs/client-integrations.md#client-sandboxes).

Setup runs only when you ask for it, and writing a client's configuration needs system authentication. Discovery hooks are reminders, not authorization. [docs/client-integrations.md](docs/client-integrations.md) lists what setup writes for each client and the versions it supports.

### Other MCP clients

Any client that supports standard MCP stdio servers can connect to Ask Key by defining a server with:

- `command`: `/Applications/Ask Key.app/Contents/Helpers/askkey`
- `args`: `["mcp"]`

Manual setup does not include automatic discovery reminders before SSH commands or connection verification in the app. Broker permissions, approval prompts, and credential delivery protections still apply.

## Security model

The full policy, including how to report a vulnerability privately, is in [SECURITY.md](SECURITY.md). In short:

- Credentials are encrypted locally. Responses from Ask Key's management, MCP and helper interfaces do not contain stored plaintext.
- Revealing or copying a stored value in the app requires fresh system authentication.
- Revoking, expiring or pausing stops deliveries that have not started and cleans up temporary files.

What Ask Key does not guarantee:

- An approved target can print, copy or forward what it receives.
- Caller names and purposes are declared by the agent. They help you read a request; they are not verified identity.
- Another process running as the same macOS user may be able to read material after an approved delivery. Hidden keeps a credential out of the agent catalog but does not defend against that.
- A timed allowance covers one credential or the explicitly approved group snapshot for the whole local user, not one agent client. Later group additions are excluded; writes still need separate approval.

## Backup

**Export Backup…** in Settings → Backup writes the whole credential library to one `.askkeybackup` file: every credential, including Hidden ones and those in the Recycle Bin, with usage instructions, private notes, groups and expiry dates. Exporting needs system authentication. Ask Key then shows a newly generated recovery key once; type its last group to confirm you saved it, then choose where the file goes.

The file is encrypted with AES-256-GCM under a key derived from the recovery key, and its name and unencrypted bytes reveal no credential names, so it can live in iCloud Drive, on a NAS or on a USB disk. Its protection rests entirely on the recovery key: anyone with both the file and the key can read every credential in it, and without the key nobody can open it, Ask Key included. Ask Key never stores the key, so keep it apart from the file, for example in a password manager.

**Import Backup…** in the same section, or **Restore from Backup…** on the first-run screen of a new Mac, opens a backup with its recovery key and shows what it will add, rename and skip before anything is written. Importing needs system authentication and only adds: nothing in the library is deleted or overwritten, a credential that is already there with the same contents is skipped, and one whose name is taken by different contents arrives as "*name* (from backup)" so you can compare the two. Credentials that were Allow arrive as Ask every time, and Hidden ones stay Hidden. Agents cannot export, inspect or import backups. The design is recorded in [ADR 0012](docs/adr/0012-encrypted-backup-export-and-import.md).

To keep the same credentials on two Macs, use [Sync between Macs](#sync-between-macs). If one of them runs macOS 14–25, import each Mac's backup on the other instead.

Ask Key 0.6.0 and earlier have no backup, so keep the originals of your credentials elsewhere while you use those versions.

## Approve from your iPhone

Device pairing and remote approval require macOS 26 and iOS 26 or later. On macOS 14–25 you can manage credentials and approve on the Mac. Device services stay offline. To keep an existing pairing, update and open both apps; the pairing upgrades on its own, with nothing to confirm. You can approve locally until it finishes.

Pairing and approval messages combine P-256 and ML-KEM-768 encryption. Devices verify both ECDSA and ML-DSA-65 signatures before accepting a message.

Ask Key for iPhone lets you decide an agent's read request while you are away from the Mac. Both devices must be signed in to the same Apple Account with iCloud. In Settings → **Devices**, choose **Pair a Device…** and scan the QR code with the iPhone Camera. Without Ask Key on the iPhone, the code leads to [installing it](https://askkey.sudohg.com/iphone); then scan again. Type the code the iPhone shows on the Mac, and confirm with system authentication on the Mac and Face ID or Touch ID on the iPhone. Pairing is what lets that iPhone approve: both devices say so before you confirm, and there is no separate switch. To stop an iPhone from approving, remove it in Settings → **Devices** on the Mac. Removing the Mac in Ask Key on the iPhone stops the iPhone and tells the Mac, which stops trusting it once that message arrives.

Once the iPhone is paired, a read request that waits for you also goes to it: at once while the Mac is locked or Ask Key can't tell whether it is, otherwise once it has waited 20 seconds on the unlocked Mac or the Mac locks. The first decision, on the Mac or the iPhone, counts. Allowing on the iPhone needs Face ID or Touch ID; denying does not. With **End Timed Allow on Lock** on, the iPhone never offers a timed allowance; with it off, the iPhone can grant one even while the Mac is locked. Writes, group changes and group allowances stay on the Mac.

**What leaves the Mac.** Ask Key's first iCloud request checks your iCloud account. You trigger it when you choose **Pair a Device…** or **Add a Mac to Sync…**, click **Continue** with a valid sync link or look up a library with its recovery key. Once the check succeeds, Ask Key saves this Mac's device identity and registers for Apple push notifications. It keeps checking its inbox in your private iCloud database even if you cancel or remove every device. **Erase Local Data** in Settings removes the identity and push registration. Paired iPhones then need to pair again.

The Mac and iPhone exchange end-to-end encrypted messages through iCloud. Apple, which runs iCloud, can see which devices exchange messages, when, and each message's type and size, not what they say or the devices' names. In reply to a request, the iPhone sends back only its signed decision and a delivery receipt.

A request sent to the iPhone contains the agent's name and the purpose it states (both declared by the agent, not verified), the credential's name, the command line and working directory as the approval prompt shows them, the program's name, the names the credential is delivered as (environment variables and temporary files) with each part's name for a credential that has several, the deadline, the decisions offered with the length of a timed allowance, when Ask Key last started on the Mac, and a random ID and a digest that tie the answer to this one request. It never contains a credential's value or the content of any of its parts, file contents, the rest of the environment, the content of a write, the vault key, anything about Hidden credentials, or the Mac's name.

The iPhone's notification shows the request as one sentence, for example “Codex” on “MacBook Pro” wants to use “GitHub Token” to run deploy.sh, and only after Ask Key on the iPhone has fetched, decrypted and verified it as a request from a paired Mac whose requests this iPhone approves. Otherwise it says “A paired device sent a message.” A notification never shows a credential's value, the command's arguments, the folder or the variable names. The iPhone's Show Previews setting decides whether the details appear on the Lock Screen (by default only when the iPhone is unlocked), and delivered notifications stay in Notification Center until you clear them. Decide on the card in the Ask Key app, not on a notification's text: anyone who can write to your iCloud can make your devices show a notification with any text under Ask Key's name. The design is recorded in [ADR 0014](docs/adr/0014-remote-approval.md).

## Sync between Macs

From 0.9.0 on, up to 8 Macs can share one encrypted credential library in your private iCloud database. Each needs macOS 26 or later and the same Apple Account. Sync uses your iCloud storage. Your iPhone never stores credentials.

Have both Macs at hand. On each, open Settings and find **Sync** below **Devices**.

1. On the first Mac, choose **Add a Mac to Sync…**, then **Copy Link**.
2. On the new Mac, choose **Join a Synced Library…** and paste the link. Click **Continue**.
3. Enter the new Mac's six-digit code on the first Mac and authenticate. Then enter the first Mac's code on the new Mac and authenticate there.
4. On the new Mac, review the changes, choose **Merge** and authenticate.

Once added in step 3, the new Mac can read the whole library. Its own credentials don't change until you merge.

While Ask Key is running, it checks for changes from your other Macs about every five minutes and when you open its window. A poor connection or iCloud itself can delay them.

**What syncs.** Ask Key syncs groups and credentials, including Hidden ones, with their names, values, files, mappings, usage instructions, private notes, expiry dates and permissions. Deletions and restores sync too. A credential that is too large, or whose mapping Ask Key [refuses](CHANGELOG.md), stays on its Mac, and Settings → Sync names it. Each Mac counts 30 days from when it moves a credential to its Recycle Bin.

Approvals, timed allowances, access records, settings, client configurations and iPhone pairings stay on each Mac.

A synced **Allow** applies on every Mac with [Use Allow from other Macs](#permissions) turned on, the default. With it off, a change here between **Allow** and **Ask every time** stays on this Mac, and this Mac keeps its own Allow until it applies any change to that credential from another Mac. The permission then becomes **Ask every time**, or **Hidden** if the other Mac hid it.

If your connection is too slow to upload a large credential, even a change to **Hidden** won't reach your other Macs.

**Removing a Mac** changes the library key. The removed Mac keeps everything it received. It can still read what was in iCloud by then, even if it never fetched it, and changes from each remaining Mac until that Mac switches keys. Every synced Mac can change any credential and add other Macs. Removing it doesn't undo its changes or remove the Macs it added, so remove those too if you don't know them. Check **Credentials to Change**, then replace exposed credentials and revoke the old ones at their services.

**Recovery.** The synced library has its own optional recovery key. Without it, you can't restore the library from iCloud once all your Macs are lost, and only a [backup](#backup) file brings your credentials back. Ask Key shows it once. Keep it outside your Apple Account. Anyone with it and your iCloud data can read the whole library without any of your Macs. If you lose all your Macs, choose **Restore from iCloud…** on a new Mac and enter the key. This replaces its credentials and starts a new synced library. No restored credential keeps **Allow**. The old library stays in iCloud until you delete it.

Removing the Mac that set the key clears it, and so does leaving sync on that Mac while others remain. Create a new one on a Mac that still syncs.

Sync is no substitute for a [backup](#backup). A bad edit syncs too.

## Upgrade

Ask Key 0.6.0 and later update to 0.10.0 through [in-app updates](#in-app-updates). To update by hand instead, download and verify the new DMG as described in [Install](#install), open it, double-click `Ask Key.app` and choose **Update**.

Credentials, permissions, settings and paired devices are kept without a Resume step. From 0.7.1 or earlier, empty groups are dropped once; groups with credentials are kept.

0.9.0 and later update the library format the first time they open an older library, even if you never turn on sync. 0.8.0 and earlier refuse to open an updated library and leave it unchanged. If you may want to go back, [export a backup](#backup) before you update. 0.6.0 has no backup: quit Ask Key and copy the folder `~/Library/Application Support/AskKey` in Finder instead.

For upgrades from 0.5.0 or earlier, also read the migration and compatibility notes for the intervening versions in [CHANGELOG.md](CHANGELOG.md#060---2026-11-07).

### In-app updates

Starting with 0.6.0, Ask Key can update itself. On the second launch, Ask Key asks whether to check for updates automatically, once a day. You can change that later with **Check for Updates Automatically** in Settings → General, and check at any time with **Check for Updates…** there, in the menu bar icon's menu or in its right-click menu. Nothing is installed until you confirm it. Installing relaunches Ask Key once no request is waiting or running; after the relaunch, Ask Key is locked again and timed allowances have ended. Connected agents need no setup change: the install path, the helper and the Broker protocol stay the same, and running helpers keep working. Tools added in a new version appear after the agent restarts its MCP server. Only the official copy at `/Applications/Ask Key.app` checks for updates; development and test builds never do. The update windows follow Ask Key's language setting; after you change it, they switch the next time Ask Key opens.

Until you start [iPhone pairing](#approve-from-your-iphone), [Mac sync](#sync-between-macs) or recovery from iCloud, Ask Key connects only to check for and download updates. A check requests `https://askkey.sudohg.com/appcast.xml` through Cloudflare, which passes on the appcast attached to the latest [GitHub Release](https://github.com/sudoHG/AskKey/releases); an update downloads from the same site or from GitHub. Both can see your IP address. Requests carry the `User-Agent` `Ask Key/<version> Sparkle/<version>` and the standard headers macOS adds, such as your preferred languages; no system profile is sent. The appcast and the update must carry valid signatures from Ask Key's EdDSA key before anything is installed. With automatic checks off, Ask Key makes no update request until you choose **Check for Updates…**. The exact requests are recorded in [ADR 0011](docs/adr/0011-in-app-updates.md).

Version 0.5.0 and earlier have no updater: watch [GitHub Releases](https://github.com/sudoHG/AskKey/releases) and update as described above.

## Uninstall

If this Mac syncs, first choose **Leave Sync…** in Settings → Sync. If Ask Key says to remove its old entry on another Mac, do that too: until then, the others still count this Mac as a member. The library stays in iCloud until you delete it. To delete it for everyone, choose **Delete Synced Library from iCloud…** before the last Mac leaves.

Remove a client's hooks before deleting Ask Key; a leftover Copilot or Antigravity hook does nothing once the helper is gone. For each connected client, remove only the Ask Key entries and owned files listed in [What setup writes](docs/client-integrations.md#what-setup-writes), including MCP configuration, discovery Hooks and Ask Key-specific Hook trust settings. Preserve unrelated client settings and Hooks, and check that what you delete is still Ask Key's. There is no in-app way to disconnect a client. For example:

- Claude Code: run `claude mcp remove askkey --scope user` and remove Ask Key's handlers from `~/.claude/settings.json`.
- GitHub Copilot: delete `~/.copilot/hooks/askkey-discovery.json` if it is still Ask Key's unmodified file; if you added handlers to it, remove only Ask Key's. Remove `askkey` from `mcpServers` in `~/.copilot/mcp-config.json` by hand: `copilot mcp remove` rewrites the whole file.
- Antigravity: in `~/.gemini/config/hooks.json`, remove the `askkey-discovery` member if it is still Ask Key's unmodified member, otherwise only Ask Key's handler in it. Remove `askkey` from `mcpServers` in `~/.gemini/config/mcp_config.json`. Edit both files by hand: `agy mcp remove` rewrites the whole file and makes it readable by other users (`0644`).
- OpenCode: in `~/.config/opencode/opencode.json` or `opencode.jsonc`, remove `askkey` from `mcp.servers`, or from `mcp` if it was written in the older shape (`mcp.askkey`).

Then quit Ask Key and delete `/Applications/Ask Key.app`. If you installed it with Homebrew, run `brew uninstall --cask askkey` instead; it keeps your credentials.

You can optionally erase the local credential library as well. **This permanently destroys the credentials on this Mac and cannot be undone.** Export a backup first if you may want them back. To do so, choose **Erase Local Data…** in Settings before you delete the app. If the app is already gone, delete `~/Library/Application Support/AskKey` and use Keychain Access to delete the items whose service starts with `com.sudohg.askkey.vault`, which include the device keys if this Mac has a device identity.

If you paired an iPhone, remove it in Settings → **Devices** before you uninstall, so the iPhone learns of it. Each device's inbox in your iCloud, with any encrypted messages it never processed, stays there after you delete the app; Ask Key has no command that deletes it.

## Build from source

Requirements: macOS 14 or later, and Xcode with a Swift 6 toolchain.

```bash
swift build
swift test
make run
```

`make run` builds a Debug app and starts it with separate development data, key material and socket, so it never touches an installed copy of Ask Key. Use synthetic credentials when trying it out. See [CONTRIBUTING.md](CONTRIBUTING.md) for the full requirements, UI test flow and pull request checks.

## Documentation

The [documentation index](docs/README.md) lists every guide and architecture decision. To find your way around the code, start with the [architecture guide](docs/architecture.md); [testing.md](docs/testing.md) explains the local checks and the desktop flows that run in CI.

## License and credits

MIT. See [LICENSE](LICENSE) and [NOTICE](NOTICE). Ask Key started as a fork of [Lokalite](https://github.com/RubenGlez/lokalite) by Ruben González Alonso; the product and most of the code have since been rewritten. The Chinese product name is 请旨.
