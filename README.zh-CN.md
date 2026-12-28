<p align="center"><img src="images/relay.png" width="96" alt=""></p>

<h1 align="center">Relay</h1>

<p align="center">一键切换 ChatGPT 账号。你去睡觉，Codex 接着跑。</p>

<p align="center">
  <strong><a href="#安装">安装 Mac 版 ↓</a></strong>
  &nbsp; · &nbsp; <a href="#自动续接">自动续接</a>
  &nbsp; · &nbsp; <a href="README.md">English</a>
</p>

<p align="center"><sub>0.1.0 Beta 1 &nbsp; · &nbsp; macOS 14+ &nbsp; · &nbsp; Apple 芯片</sub></p>

<p align="center">
  <img src="images/zh-waiting.png" width="412" alt="Studio 还剩 8% 额度，任务仍在运行。Design 旁的沙漏表示正在等待切换。">
  &nbsp;
  <img src="images/zh-active.png" width="412" alt="切换后，Design 已变绿，菜单栏显示新账号剩余的 74% 额度。">
</p>

## 为什么做 Relay？

我经常在临睡前，把最耗时间的编程和研究任务交给 Codex。

这些提示词我会写得很仔细。想做成什么，已经试过什么，怎么判断结果好不好，什么时候该继续，什么时候可以停。

然后看一眼剩余额度。

8%。

要么现在就换个账号，剩下这 8% 先放着不用。要么我再熬一会儿，等额度用完，换个账号，发第二条提示词。

我不介意熬夜写第一条提示词。让我熬夜写第二条，我就有点意见了。

“继续”

所以我做了 Relay。

## 多个账号，一键切换

每个 ChatGPT 账号只要登录一次。

在 Mac 菜单栏里，我能看到每个账号还剩多少额度、什么时候重置，点一下就能切换。有重置券的话，也可以直接在这里用。

换了账号，之前的本地 Codex 对话也都还在。

我甚至可以趁 Codex 还在跑任务，先选好下一个账号。等任务都跑完了，Relay 就会用我选的账号重启 ChatGPT。

<details>
<summary>改选与取消</summary>

绿色标记表示当前账号，沙漏标出下一个账号。等待时可以直接改选，也可以点沙漏取消。

手动切换不会发送任何消息。切换对整个 ChatGPT 桌面端生效，也会影响共用这份登录的其他 Codex 客户端。

</details>

## 自动续接

开启**自动续接**后，Relay 会等其他任务结束，统一切换一次账号，再向每个因额度耗尽而中断的对话各发送一条“继续”。Persistent 模式也支持。

自动续接默认关闭。换号后继续对话，原来的消息、文件和工具结果可能会发给下一个账号。请确认这些内容可以与它共享。[了解数据如何处理](SECURITY.md)

<details>
<summary>账号顺序与续接规则</summary>

拖动账号名就能调整顺序。Relay 从当前账号的下一行开始，找到第一个各周期都有剩余额度的账号。到末尾就回到顶部，最多找一圈。你手动选的账号优先。

如果某个对话已经有了新一轮，或者有消息等着发送，Relay 就会跳过它。一个任务没能续上，不影响其他任务。续接的这一轮如果再次耗尽额度，Relay 不会再切一次账号。

</details>

## 安装

从 [Releases](https://github.com/SI-RUI-ZHANG/Relay-pre-public/releases) 下载并打开 DMG，把 **Relay Preview** 拖到「应用程序」。ChatGPT 桌面版也需要装在这里。

首次打开 Relay 时用 ChatGPT 登录，点 **+** 添加其他账号。

这个测试版要求 Codex 使用文件保存登录信息。安装包采用本地签名，尚未经过 Apple 公证，macOS 可能会阻止打开。也可以从源码构建。

<details>
<summary>从源码构建</summary>

需要 Swift 6 和 Xcode 命令行工具。

```sh
git clone https://github.com/SI-RUI-ZHANG/Relay-pre-public.git Relay
cd Relay
make app
open ".build/Relay Preview.app"
```

</details>

## 也去看看他们的作品

在 Mac 上，想随时看看 Codex 的情况，[CodexBar](https://github.com/steipete/CodexBar)、[Pacer](https://github.com/RyanZhangNTU/codex-pacer) 和 [CodexNotch](https://github.com/fengdwx/codex-notch) 都很棒。想切换账号，也可以看看 [Prism](https://github.com/xelume/prism) 和 [Codex Account Switcher](https://github.com/lordydord/Codex-Account-Switcher)。用 Windows 的话，推荐看看 [QuotaCrew](https://github.com/erkanpulat/quotacrew-codex-account-switcher)。

我也想按自己的习惯做一个。这样下次看到还剩 8%，我就能说一句“你接着跑，我先睡了”。

[隐私说明](SECURITY.md) · [MIT 许可证](LICENSE) · © 2026 Sirui Zhang
