# KeyTypist

A free, local-first macOS writing assistant forked from [TabType](https://github.com/nilava/TabType). The goal is useful Cotypist capabilities, including Pro/Labs, implemented independently and verified rather than inferred from source or marketing.

## Current state

- KeyTypist `2.6.0` (build `19`) updates word alternatives, selection replacements and recovery from screen recognition failures. Both automatic word tools remain opt-in. KeyTypist 2.5.0 users can update in About. KeyWeave 2.4.0 and earlier stay on their frozen feed and need a manual install with new permissions. See [fork identity](docs/FORK-IDENTITY.md).
- The installed `2.2.1` launch and core suggestions were confirmed working by the user. Startup opens Setup, requires its own Accessibility grant, and loads only an installed local model; downloads remain explicit.
- Optional services require their local controls; defaults remain off. App/domain exclusions and secure fields constrain acquisition, and consent changes invalidate in-flight/cached results. Sync cannot grant privacy consent from another Mac. Sparkle checks the KeyTypist-owned signed feed daily; installation requires user action. Remote catalog refresh and model-download resume remain disabled. Full Pro/Labs parity is unfinished.
- Bundle/preferences ID `dev.anuhas.keytypist` and isolated storage, Keychain and iCloud namespaces stay unchanged. Never automatically access or migrate TabType/Cotypist data.
- Captures bind to a specific window/field, clipboard restoration preserves newer copies, and erasure generations prevent stale sync payloads restoring deleted writing. Synthetic two-peer sync tests do not establish live cross-Mac iCloud delivery; broad host compatibility, live input methods and editors with incomplete Accessibility data still need verification.

## References

- [Milestone](docs/MILESTONE.md), [fork isolation](docs/FORK-IDENTITY.md), [research](docs/research/README.md), [release instructions](docs/runbooks/releasing.md).
- [Gate 0 verification](docs/implementation/gate0-isolation.md) and [AX fallback](docs/implementation/ax-context-fallback.md).

Preserve upstream MIT attribution. Keep personal writing, proprietary app material, credentials and raw platform receipts outside git. No paid services, purchases or Cotypist decompilation are authorized.
