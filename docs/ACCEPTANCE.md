# Checking a build

Run `make test` for local checks and `make integration` for the full suite. Integration uses the signed CLI in `/Applications/ChatGPT.app`, temporary accounts and local fixtures. The suite does not consume a subscription or test a live Desktop restart.

## Sample panel

After `make app`, run these separately. Quit the demo between runs.

```sh
open -n ".build/Relay Preview.app" --args --demo --en --open
open -n ".build/Relay Preview.app" --args --demo --zh --switching --open
```

Check rapid open and close, Escape, dragging, the help link and reset confirmation. Compare light and dark modes and Reduce Motion.

## Desktop checks

Use a dedicated test environment. Confirm the current account before switching. While a task runs, select another account, cancel, then select again. The current row stays green until the new identity is verified. Check the task result and local history, then switch back. Verify that both accounts used the same Codex home and that completed desktop setup still applies.

For auto-resume, verify one restart for multiple interrupted chats and one new message in each eligible chat. Check that a chat you already continued is skipped. Record live checks separately from fixture results.
