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

## Build 2 (2026-12-16)
- App name `LeadDesk` (no space, so the link scheme is a valid `leaddesk://`).
- New custom-client signing key; public key `TBKCkmAGUUMkJqsTqJCr+dw4jR0qry01RMRJzLuRLpQ=` in `src/common.rs`.
  The private key existed only in memory while signing `custom.txt` and was never saved.
- Locked settings added: no LAN discovery, no direct IP access, no remote config changes,
  ID cannot be changed, deep links cannot set a server or password, no RustDesk update checks.
- Defaults: adaptive view, new connections open in tabs, light theme.
- Lead International logo and icons (Windows .ico, macOS .icns, tray), accent colour #2C6BE8 from the design.
- Windows exe metadata: product "Lead Desk".
- Upstream image files (png/svg) that the first import missed because of `.gitignore` are now tracked.
- Only one workflow can run: `lead-desk-build.yml`, by hand. All push/PR/schedule workflows were removed.

## Build 4 (2026-12-17, phase 3)
- New custom-client signing key; public key `/AyyLVagY22dVscwb14CmtmgYF3WC9fEUI9hY3FELEY=` (private key never saved).
- `approve-mode` both: admins connect with the PC's password, staff ask and the other person Accepts.
- `view_style` adaptive is now an override (always fills the window).
- Windows: the main exe is packed as `LeadDesk.exe` (RustDesk's installer never renames it).
- Admin sessions (permanent password) send `lead_admin` to the connection window: no Disconnect button and the
  window only minimises (`src/ipc.rs`, `src/ui_cm_interface.rs`, `server_page.dart`).
- Lead SaaS 1-hour password: options `lead-temp-pw` / `lead-temp-until`, accepted until that time, 10 wrong
  tries wipe it (`validate_lead_temp_password` in `src/server/connection.rs`).
- `flutter/lib/common/lead_saas.dart`: "Sign in with Lead SaaS" (browser link, device key), admin password
  autofill on connect, requests + 1-hour passwords, invite code for client PCs, connection log, idle check
  (20 minutes quiet -> 3 minutes to answer).
