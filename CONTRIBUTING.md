# Contributing to Relay

I made Relay for my own menu bar. If it’s in yours too, that’s pretty cool.

If there’s something you wish it did (or something you wish it *didn’t* do), [let me know](https://github.com/SI-RUI-ZHANG/Relay-pre-public/issues/new). PRs are welcome too.

I work on Relay in my spare time, so I might be slow to reply. I’ll do what I can.

<details>
<summary>Sending a pull request?</summary>

A quick note about what you changed and how you tested it helps.

You’ll need macOS 14 or later and Swift 6. Run `make test` for the local suite or `bash Scripts/test.sh --filter <name>` for a single test. If you’re fixing a bug, a test that reproduces it is especially helpful.

For menu changes, try the [sample panel](docs/ACCEPTANCE.md#sample-panel) in English and Chinese, in light and dark mode. It’s also handy for taking screenshots without showing your accounts.

For changes to sign-in, switching, or auto-resume, read [how Relay handles accounts](SECURITY.md) and run `make integration` with the official ChatGPT app in Applications.

[Architecture](docs/ARCHITECTURE.md) · [Packaging](docs/RELEASING.md)

</details>

<sub>Please keep account details, credentials, logs, and chats out of public posts. [Report security issues privately](SECURITY.md#reporting-a-problem).</sub>
