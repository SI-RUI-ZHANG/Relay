# Contributing to Relay

I built Relay around my own habits, so I’d love to hear how it fits into yours.

If you have an idea or something feels off, please [open an issue](https://github.com/SI-RUI-ZHANG/Relay-pre-public/issues/new). You don’t have to know whether it’s a bug. Even a note like “I picked an account and couldn’t tell if Relay had switched yet” helps.

Relay is a small project I work on in my spare time. I’ll do my best to help, but I can’t promise a quick reply or a fix for every issue.

Please leave account details, credentials, logs, and conversations out of public posts. For security concerns, [contact me privately](SECURITY.md#reporting-a-problem).

## If you’d like to send a pull request

A short note about what you changed and how you tested it helps me review your code.

<details>
<summary>Building and testing on a Mac</summary>

You’ll need macOS 14 or later and Swift 6. Run `make test` for the local suite or `bash Scripts/test.sh --filter <name>` for a single test. If you’re fixing a bug, a test that reproduces it is especially helpful.

For menu changes, try the [sample panel](docs/ACCEPTANCE.md#sample-panel) in English and Chinese, in light and dark mode. It’s also handy for taking screenshots without showing your accounts.

For changes to sign-in, switching, or auto-resume, read [how Relay handles accounts](SECURITY.md) and run `make integration` with the official ChatGPT app in Applications.

[Architecture](docs/ARCHITECTURE.md) · [Packaging](docs/RELEASING.md)

</details>
