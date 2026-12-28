# How Relay switches accounts

Relay is a Swift menu bar app. ChatGPT Desktop starts its own engine and owns model requests, tools and approvals.

## Accounts

[Accounts](../Sources/Relay/Accounts.swift) stores the list and order on the Mac. Each added account signs in through a [local Codex process](../Sources/Relay/Codex/QuotaSession.swift). Relay saves a verified login before reading usage. A failed usage lookup can be retried without repeating sign-in.

All Desktop launches use one Codex home for settings, local history and tools. Short-lived CLI sessions use private storage for adding accounts and checking inactive logins. [NativeAttachment](../Sources/Relay/NativeAttachment.swift) identifies the running desktop session. The menu highlights an account only after Relay verifies the owner.

## Switching

[MenuModel](../Sources/Relay/MenuModel.swift) keeps the pending selection separate from the active account. A manual selection takes priority. [NativeHandoff](../Sources/Relay/NativeHandoff.swift) waits for idle, verifies the login, requests normal quit and checks the new session. [LoginExchange](../Sources/Relay/LoginExchange.swift) exchanges the file-backed login under the Codex locks after the old engine exits. It records the original file identity before the exchange. Relay never parses the login file. On a failed launch it attempts to restore the previous login before reopening Desktop. Returning to a known local thread is best effort.

## Auto-resume

[NativeTurns](../Sources/Relay/NativeTurns.swift) observes local turn outcomes. Relay groups eligible limit failures for a single account switch. Relay excludes conversations with pending input before it changes accounts and checks each one again after verifying the target. The [queue](../Sources/Relay/Codex/ContinuationQueue.swift) sends a new “Continue” or “继续” message and checks its receipt in history. One conversation can fail independently of the others.
