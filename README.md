<p align="center"><img src="images/relay.png" width="96" alt=""></p>

<h1 align="center">Relay</h1>

<p align="center">Switch between ChatGPT accounts in one click. Let Codex keep working while you sleep.</p>

<p align="center">
  <strong><a href="#installation">Install on Mac ↓</a></strong>
  &nbsp; · &nbsp; <a href="#auto-resume">Auto-resume</a>
  &nbsp; · &nbsp; <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center"><sub>0.1.0 Beta 1 &nbsp; · &nbsp; macOS 14+ &nbsp; · &nbsp; Apple silicon</sub></p>

<p align="center">
  <img src="images/en-waiting.png" width="412" alt="Studio has 8% left and a task running. The hourglass marks Design as the next account.">
  &nbsp;
  <img src="images/en-active.png" width="412" alt="After the switch, Design is green and the menu bar shows 74% remaining.">
</p>

## Why I built Relay

I tend to start some of my longest coding and research tasks in Codex right before I go to bed.

I put quite a bit of thought into these prompts. What I want to accomplish, what I’ve already tried, how to evaluate the results, when to keep going and when to stop.

Then I check my remaining quota.

8%.

I can either switch to another account now and leave that 8% unused, or stay up until it runs out, switch accounts, and send my next prompt.

I don’t mind staying up to write the first prompt. I do mind staying up to write the second one.

“Continue”

So I built Relay.

## Multiple accounts. One click.

Sign in to each of your ChatGPT accounts once.

From the menu bar, I can check each account’s remaining quota and reset time, then switch with a click. I can also use a banked reset right there.

My local Codex conversations come with me.

I can even pick the next account while Codex is still working. Relay waits for everything to finish, then restarts ChatGPT with the account I picked.

<details>
<summary>Changing or canceling a switch</summary>

The active account stays green. The hourglass marks the next one. Click it to cancel, or click another account’s arrows to change your pick.

A manual switch never sends a message. It changes the login for ChatGPT Desktop and other Codex clients that use the same local login.

</details>

## Auto-resume

With **Auto-resume** on, Relay waits for the other tasks to finish, switches accounts once, and sends “Continue” in each chat that stopped because it ran out of quota. This works in Persistent mode too.

Auto-resume is off by default. Continuing a chat can share earlier messages, files, and tool results with the next account. Only use accounts that can receive that material. [How Relay handles your data](SECURITY.md)

<details>
<summary>Account order and resumption rules</summary>

Drag account names to set the order. Relay starts with the next account, wraps around once and picks the first one with quota left in every time window. A manual choice takes priority.

Relay skips chats where you’ve already started a new turn or queued a message. One chat failing to resume doesn’t affect the others. A second limit on the resumed turn won’t trigger another switch.

</details>

## Installation

[Download the DMG from Releases](https://github.com/SI-RUI-ZHANG/Relay-pre-public/releases), open it, and drag **Relay Preview** into **Applications** alongside ChatGPT.

Open Relay and sign in with ChatGPT. Click **+** to add another account.

This beta requires file-based Codex sign-in. The app is signed locally and hasn’t been notarized by Apple, so macOS may block it. You can also build it from source.

<details>
<summary>Build from source</summary>

Requires Swift 6 and the Xcode Command Line Tools.

```sh
git clone https://github.com/SI-RUI-ZHANG/Relay-pre-public.git Relay
cd Relay
make app
open ".build/Relay Preview.app"
```

</details>

## Other takes on the same idea

On the Mac, [CodexBar](https://github.com/steipete/CodexBar), [Pacer](https://github.com/RyanZhangNTU/codex-pacer), and [CodexNotch](https://github.com/fengdwx/codex-notch) are great ways to keep an eye on Codex. For switching accounts, take a look at [Prism](https://github.com/xelume/prism) and [Codex Account Switcher](https://github.com/lordydord/Codex-Account-Switcher) too. If you’re on Windows, check out [QuotaCrew](https://github.com/erkanpulat/quotacrew-codex-account-switcher).

I wanted to make my own, too. Mostly so I could look at that 8%, say “I’ll leave you to it,” and go to bed.

[Privacy](SECURITY.md) · [MIT License](LICENSE) · © 2026 Sirui Zhang
