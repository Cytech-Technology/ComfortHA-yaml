# Changelog

## 0.1.9

- Questions outside Comfort, Home Assistant and home automation — such as
  general knowledge, news, geography, history, maths or coding — are now
  refused with a short scope message. Home Assistant and home-automation
  questions are still answered.

## 0.1.8

- The dashboard list now marks built-in Home Assistant panels (for example
  Your Map) as not editable instead of implying the assistant could change
  them. Writes to those panels were already refused; this only corrects the
  annotation.

## 0.1.7

- The assistant can now create and save your own custom Home Assistant
  dashboards, so you no longer need the File Editor. A Home Assistant
  administrator turns on **Allow dashboard changes** in the assistant panel
  and accepts the warning that the AI can make mistakes and Cytech is not
  responsible. The assistant then asks for confirmation of each exact change
  before saving.
- Only your own storage-mode dashboards can be changed. The Cytech pages, the
  Comfort Entities page, the built-in Overview, YAML dashboards and strategy
  dashboards are always refused. Service calls, JavaScript, alarm PINs and
  codes, secrets and remote-access links are refused, so a dashboard cannot
  become a way to arm, disarm or run services.
- Non-admin users can still chat, but cannot change dashboards. The assistant
  cannot delete or rename dashboards.

## 0.1.6

- The assistant can now read the Cytech Comfort app's public documentation
  and overview from the separate `cytechtech/ucmpi4` repository. That covers
  how the app works, the entities it creates, applying a CCLX, MQTT topics and
  per-zone bypass, Home Control feedback, and supported systems, alongside the
  0.1.5 release-notes lookup. The app's source, tests and developer-only notes
  remain unreadable.

## 0.1.5

- The assistant can now answer what changed in a Cytech Comfort app version
  (for example 1.1.0). It reads the Comfort app's public changelog from the
  separate `cytechtech/ucmpi4` repository — the same release notes published
  with the app — and keeps only the version asked about. The configuration's
  own release notes are separate and are unchanged.

## 0.1.4

- The assistant can now answer questions about what changed in a Cytech
  configuration version. It reads the release note the update screen shows
  (the changelog published in the repository's `manifest.json`) and keeps only
  the version asked about. Only the owner-facing version, warnings and
  changelog are returned; the manifest's operator notes and file list are not.

## 0.1.3

- A conversation saved before an App update could be refused by the AI
  service ("The AI service rejected the request"). Saved thinking blocks are
  now dropped and old tool-call fields repaired when a conversation is
  restored, so it continues instead of failing. **New chat** clears one that
  is already open.

## 0.1.2

- "How can I help?" examples now include designing a dashboard, adding a
  Z-Wave/Zigbee integration, and getting Remote Support from Cytech; the
  disarmed-versus-Trouble example was removed.
- The allowance line under the input shows daily usage as well as monthly.
- The panel header shows the installed app version, read from the Supervisor.
- A daily-quota error names the daily allowance and resets at midnight UTC,
  instead of being reported as a monthly allowance error.
- The knowledge base now explains mapping Zigbee/Z-Wave door, window and motion
  sensors to Comfort virtual inputs (configured as virtual in Comfigurator).
- The built-in knowledge now covers the current sidebar pages, Config Files
  controls, the three update flows, and enabling or disabling the assistant.
- New read-only documentation lookup: for a general question the assistant can
  read one of four audited public Cytech documents (the owner guide, this App's
  docs, README or changelog), matched to the installed configuration version.
  The fetch is a fixed GET to `raw.githubusercontent.com` and sends no Home
  Assistant data, chat text, or token.

## 0.1.1

- Read recent Home Assistant warnings and errors on Home Assistant OS again:
  the log-file endpoint returns 404 there, so the assistant now falls back to
  the in-memory system log over the read-only websocket API.
- Document the **Show in sidebar** toggle used by Supervisor 2026.11 and later,
  and keep the panel automatic on older Supervisors.
- Conversations survive an App restart: they are kept only in the App's local
  data folder, pruned after 7 days, and cleared by **New chat**.
- The monthly allowance message now names the reset date in UTC.

## 0.1.0

- First release.
- Read-only AI chat panel for Cytech Comfort systems, available in the Home
  Assistant sidebar.
- Reads live Home Assistant entities, recent history, and error-log lines; never
  writes.
- Explains Comfort status using the raw status sensors, including the
  `Trouble`/`Alert` versus `disarmed` alarm-panel mapping.
- Sonnet 5.5 (default) and Haiku 4.5 models, using Cytech's hosted AI service.
- Monthly allowance display, friendly errors, and redaction of credentials in
  logs and entity attributes.
