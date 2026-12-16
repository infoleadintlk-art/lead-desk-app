# Lead Desk

Lead International's remote support app, built from **RustDesk 1.5.4** (AGPL-3.0, https://github.com/rustdesk/rustdesk).
Source of this build is available to anyone who receives the app, on request (AGPL-3.0). "Lead Desk", the Lead
International name and logo are Lead International's and are not covered by the software licence.

## What we changed (keep it small so upstream updates stay easy)
| File | Change |
|---|---|
| `libs/hbb_common/src/config.rs` | default ID/relay server `desk.leadintlk.com` and our server public key |
| `src/common.rs` | `read_custom_client` trusts **our** config-signing public key instead of RustDesk's |
| `lead-desk/custom.txt` | our signed client config: app name "Lead Desk", server + key, network / server / proxy / websocket settings hidden, "stop service" hidden, view style "adaptive" (fills the window) |
| `.github/workflows/flutter-build.yml` | copies `custom.txt` next to the Windows exe |

## custom.txt
Signed with an Ed25519 key made once on 2026-12-16. The private key was **deleted on purpose**: nobody, us included,
can sign a different config for this build. To change the config: make a new key pair, put the new public key in
`src/common.rs` (`read_custom_client`, `KEY`), sign the new JSON, commit both, build a new release.
Public key: see `src/common.rs`.
