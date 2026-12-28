# Contributing to Relay

Use macOS 14 or later and Swift 6. Start with `make test`. For a focused test, run `bash Scripts/test.sh --filter <name>`.

- Keep changes focused. Add a regression test for a bug or a behavior change.
- For menu changes, check both languages and both appearances. Use the [sample panel](docs/ACCEPTANCE.md) in screenshots.
- For sign-in, switching or continuation changes, run `make integration` with the official ChatGPT app in Applications. Review the [account boundaries](SECURITY.md) first.
- Include the observed behavior, expected behavior and checks you ran. Keep real credentials, account identifiers, logs and conversations out of issues and pull requests.

[Architecture](docs/ARCHITECTURE.md) · [Packaging](docs/RELEASING.md)
