# Security and privacy

Relay uses the signed ChatGPT desktop app and its bundled Codex executable. ChatGPT handles sign-in and model requests. Relay runs locally, with no inference proxy.

## Switching accounts

ChatGPT Desktop always uses the same Codex home. A switch changes the login for the desktop app and can affect other Codex clients that read the same login. A conversation continued on another account can send that account previous messages, files and tool results. Only use accounts that may receive that material.

Auto-resume is off by default. When enabled, it may submit a new message and restart work in several conversations. Review work with external side effects before resuming. Usage limits, workspace policies and service terms still apply.

## Local files

Keep the Codex home and `~/Library/Application Support/Relay Preview` private. They can contain credentials, account identifiers, workspace data and drafts. Relay switches file-backed logins after Desktop exits. The active login lives in the Codex home. While a Relay login is active, the original login is parked in Relay’s private storage. A normal launch outside Relay sees the active login. Keep both directories intact. To return to the original login, switch back before removing Relay.

Use the sign-out control on an inactive account to remove its login. Removing the app alone leaves local data on the Mac.

## Reporting a problem

Contact the maintainer privately for security issues. Include the Relay, ChatGPT and macOS versions and a reproduction with sample data. Never share authentication files or conversation logs.
