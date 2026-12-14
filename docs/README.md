# Documentation

Start with the [README](../README.md) for what AskKey does, then [architecture.md](architecture.md) for how the code is organized.

See the [changelog](../CHANGELOG.md) for release changes and known limitations.

## Guides

- [architecture.md](architecture.md): modules, allowed dependency directions, and the main flows through the App, Broker and helper.
- [client-integrations.md](client-integrations.md): how Claude Code, Codex, Cursor, Grok CLI, GitHub Copilot, Antigravity and OpenCode are configured, verified, rolled back and removed, with minimum versions and client sandbox notes.
- [testing.md](testing.md): local checks, the Swift and Automation suites, and the desktop flows that run in CI.
- [glossary.md](glossary.md): domain terms with their Chinese UI labels.
- [features.md](features.md): the feature inventory recording what was kept or removed during normalization.
- [specs/credential-sync.md](specs/credential-sync.md): the implementation specification for credential sync between Macs (ADR 0017): encodings, layouts, storage, state machines and copy.

## Architecture decisions

- [ADR 0001](adr/0001-domain-storage-and-schema.md): credential domain, local storage and the v15 schema baseline.
- [ADR 0002](adr/0002-broker-and-approval-protocol.md): the Broker protocol and approval model.
- [ADR 0003](adr/0003-credential-delivery.md): runtime delivery through environment variables and temporary files.
- [ADR 0004](adr/0004-backup-removal-and-future-design.md): backup removed from v0.1 and constraints for a future design.
- [ADR 0005](adr/0005-distribution-and-client-integration.md): bundle layout, helper packaging and client adapters.
- [ADR 0006](adr/0006-release-process.md): locally signed, notarized DMG releases.
- [ADR 0007](adr/0007-claude-code-integration.md): Claude Code MCP setup through its CLI and the discovery hook in its settings.
- [ADR 0008](adr/0008-approval-shows-target.md): approvals show the command, working directory and delivered names.
- [ADR 0012](adr/0012-encrypted-backup-export-and-import.md): encrypted backup export with a generated recovery key, and merge import that adds without replacing.
- [ADR 0013](adr/0013-device-identity-and-pairing.md): Secure Enclave device identity, pairing by QR code and a code entered on the Mac, and sealed messages through CloudKit.
- [ADR 0014](adr/0014-remote-approval.md): remote approval of agent read requests from a paired iPhone, with Face ID for Allow, and its notification extension.
- [ADR 0016](adr/0016-copilot-antigravity-opencode-clients.md): adding GitHub Copilot, Antigravity and OpenCode as supported clients, with amendments from the implementation.
- [ADR 0017](adr/0017-credential-sync-between-macs.md): credential sync between Macs, with a library key sealed to each Mac, per-record encryption in CloudKit, conflicts resolved by the person, key rotation when a Mac is removed, and an optional recovery key.

## Contributing and project rules

- [CONTRIBUTING.md](../CONTRIBUTING.md): how to build, test and submit a pull request.
- [AGENTS.md](../AGENTS.md): rules for every AI agent working in this repository.
- [SECURITY.md](../SECURITY.md): security policy and private vulnerability reporting.
- [Maintainer workflow](agents/issue-workflow.md): the maintainer's internal issue workflow, with [planner notes](agents/planner.md) and [triage labels](agents/triage-labels.md).
