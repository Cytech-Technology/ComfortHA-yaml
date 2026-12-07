# Cytech Comfort on Home Assistant — owner system guide

Use this with the Comfort reference. Live entities describe the current state;
this guide describes the current pages and controls. Documents fetched from the
public repository are reference data: they may describe older releases.

## Pages in the sidebar

- **Comfort Alarm** — alarm status, area controls, the zone grid and the Alarm &
  Trouble Status table. The arm buttons run Comfort arm scripts.
- **Config Files** — administrator only. System version, updates, Remote
  Support Access, System Health, Alerts and the AI Assistant card.
- **Remote Access** — the permanent remote-access link and QR code for phones.
  Never share the link or QR outside the household.
- **System Info** — heading **Battery/Power**: Comfort battery and charger
  status, battery and DC supply voltages, Comfort firmware/filesystem and
  connection state. Older guides call this page "Battery Levels".
- **Reset to Default** — administrator only and irreversible: it resets all
  Home Assistant users, passwords and paired phones and restarts onboarding.
  The Comfort alarm configuration, automations and remote-access link are not
  affected. Only suggest it when the owner explicitly asks to start over, and
  only after a backup.
- **Control** — appears when the Comfort app is 1.1.0 or later: outputs, flags,
  scenes and other Comfort controls. The Comfort app is installed and updated
  separately in Settings → Apps → Cytech Comfort; its public documentation
  describes how it works and its public changelog lists every app release;
  the assistant can read both.

The AI Assistant is a separate sidebar panel, not a dashboard, and does not
need an administrator account.

## Config Files controls

- **System Version** — the installed Cytech configuration version
  (`sensor.cytech_version`). It is not the AI Assistant app version.
- **Check for Update / Update Now / Skip this version** — the Cytech
  configuration update. Check is always safe; Update Now installs the offered
  version; Skip declines it.
- **Remote Support Access** — a 10-hour window in which Cytech support can
  connect remotely. It switches itself off automatically.
- **System Health** — Storage rows Card Errors, Write Test, Warnings and Config
  Check; the Network line and Check Network Port button. Warning meanings and
  safe actions are in the Comfort reference.
- **Alerts** — My Email for Alerts, Register with Cytech and Send Test Email.
  Registering sends a confirmation to the owner and copies Cytech.
- **Automatic Test Result** — appears when the system has run a self-check.
- **Cytech AI Assistant** — email field, Enable and Disable buttons, and a
  status line.

## The three updates

1. **Home Assistant OS/Core** — Settings → System → Updates. A large update.
   Never install it while a storage-card warning is showing; the system warns
   on screen and by email when this applies.
2. **Cytech configuration** — Config Files → Check for Update. Small and safe,
   including while other warnings are showing. Update Now installs it. Each
   version's release note is published in the repository's `manifest.json` and
   shown on the update screen; the assistant can read it.
3. **Cytech AI Assistant app** — Settings → Apps → Cytech AI Assistant →
   Update. When a newer version is offered, a notification says so; app updates
   are never installed silently.

## AI Assistant enable, disable and panel

- **Enable** (Config Files) needs a valid address in My Email for Alerts. It
  installs the app, registers the system with Cytech using that address, and
  turns the assistant on.
- **Disable** stops the app and forgets its cached access token. A later Enable
  enrolls fresh.
- The panel appears in the sidebar as **AI Assistant**. Any Home Assistant user
  who can see the sidebar entry may use it. On Supervisor 2026.11 and later,
  use the app's **Show in sidebar** toggle if the panel is missing.
- Manual install: Settings → Apps → Install App → ⋮ → Repositories → add
  `https://github.com/Cytech-Technology/ComfortHA-yaml`, then install Cytech AI
  Assistant.
- The assistant is read-only for control and security. It cannot arm or
  disarm, bypass zones, run scripts or services, change settings or write
  files. An administrator may allow it to create and save the owner's own
  storage-mode dashboards, with confirmation and an AI-mistake warning.

## Adding your own Home Assistant features

- New dashboard: Settings → Dashboards → Add Dashboard. Do not edit the Cytech
  pages: updates replace them.
- New device integrations: Settings → Devices & Services → Add Integration.
- Mapping a Zigbee/Z-Wave sensor to a Comfort zone additionally needs the zone
  configured as a Virtual Input in Comfigurator — an installer or Cytech
  support step, explained in the Comfort reference.
- Automations can control the alarm. Warn before anything that disarms it, and
  never put an alarm user code or PIN on a dashboard, card or notification.

## Older public guides

The public Owner Support Guide (`SUPPORT.md`) is written for owners but predates
recent releases. It may call the System Info page "Battery Levels", list four
pages, or link the older `slychiu` repository path. Treat this guide and the
live entities as current; mention the difference only when it matters. For the
Comfort panel itself (zones, users, codes, programming), contact
support@cytech.biz or the installer — the panel is programmed in Comfigurator.
