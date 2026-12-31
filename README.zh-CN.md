<p align="center">
  <a href="https://askkey.sudohg.com/zh/"><img src="assets/readme/website-zh.jpg" width="720" alt="请旨 Ask Key：取用密钥，先来请旨。给 AI 用的 Mac 密钥管家。"></a>
</p>

# 请旨 Ask Key

<p align="center"><a href="README.md"><img src="https://img.shields.io/badge/README-English-1a1a1a?style=for-the-badge" alt="Read this in English"></a></p>

[![CI](https://img.shields.io/github/actions/workflow/status/sudoHG/AskKey/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/sudoHG/AskKey/actions/workflows/ci.yml) [![Release](https://img.shields.io/github/v/release/sudoHG/AskKey?style=flat-square&label=release)](https://github.com/sudoHG/AskKey/releases/latest) [![Downloads](https://img.shields.io/github/downloads/sudoHG/AskKey/total?style=flat-square&label=downloads)](https://github.com/sudoHG/AskKey/releases) [![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?style=flat-square&logo=apple)](#安装) [![Stars](https://img.shields.io/github/stars/sudoHG/AskKey?style=flat-square&label=stars)](https://github.com/sudoHG/AskKey/stargazers) [![License](https://img.shields.io/github/license/sudoHG/AskKey?style=flat-square)](LICENSE) [![README views](https://hits.sh/github.com/sudoHG/AskKey.svg?style=flat-square&label=README%20views)](https://hits.sh/github.com/sudoHG/AskKey/)

**给 AI 用的 Mac 密钥管家。** 密钥加密存在你的 Mac 上，AI 只能通过请旨来用：

- **密钥在哪：** AI 自己就找得到，不用再频繁给它指路。
- **权限你定：** 普通密钥直接放行，敏感密钥由你审批，不想让 AI 碰的可以隐藏。
- **安全加固：** 密钥只会交给目标程序，AI 看不到明文。

**[下载 macOS 版](https://askkey.sudohg.com/download/AskKey.dmg)**（免费、经过 Apple 公证，需 Apple 芯片及 macOS 14 或更高版本）· [官网](https://askkey.sudohg.com/zh/) · [English](README.md)

> 在“设置 → 导出备份…”可以把全部凭证存成一个加密文件，只有它的恢复密钥能打开。详见[备份](#备份)。

<p align="center">
  <img src="assets/readme/approval-prompt-zh.png" width="300" alt="请旨的批准弹窗：“Claude Code”想使用“Staging API”，用于运行 ./deploy.sh，下方是“允许本次”“允许 30 分钟”和“拒绝”按钮">
</p>

## 为什么需要它

编码 Agent 要部署代码、调用 API、登录服务器，就得用到真实的密钥。常见做法是把 key 贴进对话、写进提示词，或者留在 `.env` 文件里。这等于把明文交给每一个能读到它的工具、聊天记录和日志，而你往往不知道哪个 Agent 用了什么。

请旨把密钥从这条路径里拿出来：Agent 手里没有保存的凭证值，它只能提出请求，由你决定，值只交给真正需要它的那个程序。

## 安装

应用必须保留原名，并始终位于 `/Applications/Ask Key.app`，否则 Agent 无法连接。

用 [Homebrew](https://brew.sh/zh-cn/) 安装：`brew install --cask sudohg/tap/askkey`，然后从第 4 步继续。手动安装：

1. 下载 [AskKey.dmg](https://askkey.sudohg.com/download/AskKey.dmg) 和 [AskKey.dmg.sha256](https://askkey.sudohg.com/download/AskKey.dmg.sha256)。[最新版本](https://github.com/sudoHG/AskKey/releases/latest)的页面上也有同样的文件。
2. 在下载目录中校验文件，确认无误后再打开 DMG：

   ```bash
   shasum -a 256 -c AskKey.dmg.sha256
   ```

   只有校验结果为 `OK` 时才继续。
3. 打开 DMG，双击 `Ask Key.app`，选择“安装”。也可以把它拖入 Applications（应用程序），再从那里打开。
4. 打开请旨后，按下面三步开始使用。

以后升级或卸载，见[升级](#升级)和[卸载](#卸载)。

### 三步开始

欢迎页会带你走同样的三步。

1. **存一份凭证。** 选择“新建凭证”，或用“从文件导入…”导入 `.env` 文件。新凭证默认“每次询问”。
2. **接入你的 Agent。** 打开 **Agent 接入**页面，在你用的客户端旁边选择“接入…”。详见[支持的客户端](#支持的客户端)。
3. **试一次。** 把 **Agent 接入**页面上的示范提示词发给 Agent，例如“用请旨里的 Staging API 跑一条命令，确认变量都已拿到，不要显示值”。请旨会弹出批准窗口，选择“允许本次”。Agent 只看到命令的输出，这次使用会出现在**访问记录**里。在自己的项目里，用同样的说法让它运行真正的命令，比如 `./deploy.sh`。

## Windows

请旨本身是 macOS 应用。以下是社区贡献者在各自仓库中维护的第三方 Windows 移植：

- [A1mAssist/AskKey](https://github.com/A1mAssist/AskKey)：C# 与 WinUI
- [WENGENG-boop/AskKey-Windows](https://github.com/WENGENG-boop/AskKey-Windows)：Rust 与 Tauri

## 工作方式

请旨可以保存文本凭证（API key、token、密码）和文件（SSH 私钥、`.p8`、PEM、服务账号 JSON）。一份凭证可以包含多项内容，每一项映射到一个环境变量名。你可以在应用里手动添加，也可以导入 `.env` 文件。

```mermaid
flowchart LR
    A[Agent] --> H["askkey helper"]
    H --> B["应用内的 Broker"]
    B --> P{"你的批准"}
    P -->|批准| T["目标进程（环境变量）<br/>或短期私有文件"]
    P -->|拒绝| X["不交付任何内容"]
```

Agent 先读取凭证目录，里面只有凭证名称、使用说明和变量映射，没有任何值。需要用某份凭证时，Agent 通过 helper 运行命令，应用内的 Broker 判断是否要请你批准。批准后，文本内容会成为目标进程的环境变量，文件内容会写入私有目录里的随机文件，并在短时间后删除。Agent 拿到的是目标程序的输出（通过 helper 调用时）或退出状态（通过 MCP 调用时），永远拿不到已保存的凭证值。

```bash
askkey run --wait-for-approval \
  --credential "Staging API" \
  --operation-id deploy-001 \
  --caller-name "Codex" --caller-purpose "Deploy staging" \
  -- ./deploy.sh
```

helper 位于应用包内的 `Contents/Helpers/askkey`。目标进程只会拿到被选中的凭证（按每一项设置的变量名），外加一份经过过滤的继承环境。

## 权限

每份凭证有一个权限：

| 权限 | 对 Agent 的效果 |
|---|---|
| 允许 | Agent 可以直接使用，不再弹窗。交付仍然经过 Broker。 |
| 每次询问（默认） | 每次使用都要等你批准。 |
| 隐藏 | 不出现在 Agent 目录里，Agent 无法请求。 |

[同步](#在-mac-之间同步)后，“允许”可能来自另一台 Mac。想在本机单独决定，可以在“设置 → 同步”中关闭**采用其他 Mac 上的“允许”**。关闭后，本机现有的权限不变，包括已经同步来的“允许”；不想保留的，请自行更改。

批准读取时，你可以选择“允许本次”或“限时允许”：在设定的分钟数内，这份凭证可以不再询问直接读取，到期或被你撤销后失效。如果凭证属于某个分组，还可以一次允许“详细信息”中列出的所有符合条件的凭证，之后加入分组的凭证不在其中。如果某份凭证更早到期，整个分组的限时允许也会同时结束。凭证库顶部会列出有效的限时允许、剩余时间和撤销按钮；“撤销分组限时允许”会结束整个分组的这次授权。待处理的请求 5 分钟后过期。

“设置”中的“锁屏时结束限时允许”默认关闭，开启和关闭都需要系统验证。本次运行采用开启状态后，锁屏、睡眠或切换用户会结束单份凭证和分组的限时允许，取消尚未使用的限时批准，以及包含限时凭证的待执行命令。锁屏、睡眠、用户已切换或屏幕状态不明时，不能授予新的限时允许。设置何时生效及睡眠检测的限制见 [SECURITY.md](SECURITY.md)。

Agent 也能写入：新建、修改或删除凭证，设置使用说明和分组，或者一次性批量移动凭证、新建、重命名和删除分组。每次写入都要你对这一次操作批准（批量操作批准一次即可）。批准绑定的是你看到的那份具体内容，不能挪用到另一次修改上。永久删除只能在应用里进行。

## 支持的客户端

![请旨的“Agent 接入”页面：列出 Claude Code、Codex、Cursor、Grok CLI、GitHub Copilot、Antigravity 和 OpenCode，每一项旁边都有“接入…”按钮](assets/readme/agent-access-zh.png)

Claude Code、Codex、Cursor、Grok CLI、GitHub Copilot（Copilot CLI 和 VS Code）、Antigravity 和 OpenCode。在应用的 **Agent 接入**页面里先检查某个客户端，再确认连接。对每个客户端，接入会：

- 在用户级配置里把请旨添加为 MCP server，同时保留私有备份，不动你的其他设置；
- 安装一个发现 hook，在 Agent 直接执行常见 SSH 命令之前，提醒它先查询凭证目录（Antigravity 则是在每个会话开始时提醒一次）；
- 验证配置、内置 helper 和 Broker 都正常之后，才显示“已验证连接”。

OpenCode 没有 SSH 前提醒：请旨只为它添加 MCP server，**Agent 接入**页面会注明这一点。你批准的命令由请旨启动，运行在任何客户端沙盒之外；如果沙盒挡住了 helper、连不上请旨，可以改用请旨的 MCP 工具，前提是客户端在沙盒外启动它们，详见 [Client sandboxes](docs/client-integrations.md#client-sandboxes)。

接入只在你主动操作时运行，写入客户端配置需要系统验证。发现 hook 只是提醒，不是授权。每个客户端具体写入了什么、支持哪些版本，见 [docs/client-integrations.md](docs/client-integrations.md)。

### 其他 MCP 客户端

任何支持标准 MCP stdio 协议的客户端都可以手动接入请旨，配置如下服务器定义：

- `command`: `/Applications/Ask Key.app/Contents/Helpers/askkey`
- `args`: `["mcp"]`

手动配置不会安装 SSH 前的凭证查询提醒，也不会在应用中进行自动连接验证。但应用内所有的 Broker 权限、批准弹窗和凭证交付保护依然完全有效。

## 安全模型

完整政策（包括如何私下报告漏洞）见 [SECURITY.md](SECURITY.md)。简要来说：

- 凭证在本机加密保存。请旨的管理、MCP 和 helper 响应都不会返回已保存的明文。
- 在应用里查看或复制凭证值，需要重新做系统验证。
- 撤销、到期或暂停会阻止尚未开始的交付，并清理临时文件。

请旨不保证的事：

- 获准的目标程序可以把收到的内容打印、复制或转发出去。
- 调用方名称和用途由 Agent 自行声明，只是帮你看懂请求，不是经过验证的身份。
- 同一 macOS 用户下的其他进程，可能在交付之后读取到相关内容。“隐藏”只是让凭证不进入 Agent 目录，防不住这类旁路。
- 限时允许针对的是整个本机用户下的一份凭证或明确批准的分组凭证快照，而不是某一个 Agent 客户端。之后加入分组的凭证不在其中；写操作仍需单独批准。

## 备份

在“设置 → 备份”中选择“导出备份…”，请旨会把整个凭证库写入一个 `.askkeybackup` 文件：全部凭证，包括隐藏的凭证和回收站里的凭证，以及它们的使用说明、私人备注、分组和到期时间。导出需要系统验证。之后请旨会显示一个新生成的恢复密钥，只显示这一次；输入它的最后一组确认已保存后，再选择文件的保存位置。

文件用 AES-256-GCM 加密，加密密钥由恢复密钥派生；文件名和未加密的字节里不含任何凭证名称，所以可以放在 iCloud 云盘、NAS 或 U 盘里。它的安全完全取决于恢复密钥：同时拿到文件和恢复密钥的人能读取其中的全部凭证；没有恢复密钥，任何人都打不开它，包括请旨自己。请旨不会保存恢复密钥，请把它和文件分开存放，例如存进密码管理器。

在同一处选择“导入备份…”，或在新 Mac 的首次使用页选择“从备份恢复…”，输入恢复密钥后，请旨会先列出将要添加、改名和跳过的凭证，确认前不会写入任何内容。导入需要系统验证，而且只会添加：不会删除或覆盖凭证库里的任何内容；名称和内容都相同的凭证会跳过；名称已被内容不同的凭证占用时，会以“*名称* （来自备份）”导入，方便你对比两者。权限为“允许”的凭证导入后改为“每次询问”，“隐藏”的凭证保持隐藏。Agent 无法导出、查看或导入备份。设计记录见 [ADR 0012](docs/adr/0012-encrypted-backup-export-and-import.md)。

想让两台 Mac 一直用同一套凭证，见[在 Mac 之间同步](#在-mac-之间同步)。如果其中一台是 macOS 14–25，请改为在两台上互相导入对方的备份。

请旨 0.6.0 及更早的版本没有备份功能，使用这些版本时请在其他地方保留凭证原件。

## 在 iPhone 上审批

设备配对和远程审批需要 macOS 26 和 iOS 26 或更高版本。在 macOS 14–25 上，你仍可管理凭证并在 Mac 本机审批，设备服务保持离线。要继续使用已有配对，请更新并打开两端 App，配对会自动升级，不需要确认。升级完成前仍可在 Mac 上审批。

配对和审批消息使用 P-256 与 ML-KEM-768 组合加密。设备收到消息后，会同时验证 ECDSA 和 ML-DSA-65 签名。

请旨 iPhone 版让你不在 Mac 前时也能决定 Agent 的读取请求。两台设备需要登录同一个 Apple 账户并使用 iCloud。在“设置 → 设备”中选择“配对设备…”，用 iPhone 相机扫描二维码。iPhone 上没装请旨的话，扫码后会引导[安装](https://askkey.sudohg.com/iphone)，装好后再扫一次。然后在 Mac 上输入 iPhone 显示的配对码，在 Mac 上通过系统验证、在 iPhone 上用面容 ID 或触控 ID 确认。配对本身就让这台 iPhone 可以审批：确认之前两台设备都会说明这一点，没有单独的开关。要让某台 iPhone 不再审批，在 Mac 的“设置 → 设备”中移除它；在 iPhone 的请旨里移除这台 Mac 会让 iPhone 立即停止审批并通知 Mac，Mac 收到通知后才不再信任它。

配对之后，等你处理的读取请求也会发到 iPhone：Mac 锁屏或请旨无法确定是否锁屏时立即发送，否则在已解锁的 Mac 上等待 20 秒后或 Mac 锁屏时发送。Mac 和 iPhone 上谁先做出决定，就以谁为准。在 iPhone 上允许需要面容 ID 或触控 ID，拒绝不需要。开启“锁屏时结束限时允许”时，iPhone 不会提供限时允许；关闭时，即使 Mac 已锁屏，iPhone 也可以授予限时允许。写入、分组修改和分组限时允许仍只能在 Mac 上处理。

**哪些信息会离开 Mac。** 请旨首次联系 iCloud 是为了检查你的 iCloud 账户。选择“配对设备…”或“添加 Mac…”、填入有效的同步链接后点“继续”，或用恢复密钥查找同步凭证库时，才会发出这个请求。检查通过后，请旨会保存本机的设备身份并注册 Apple 推送通知。即使中途取消或移除所有设备，请旨仍会检查你在 iCloud 中的私有收件箱。在“设置”中选择“抹除本地数据”会删除设备身份并取消推送注册。之后，iPhone 需要重新配对。

Mac 和 iPhone 通过 iCloud 收发消息，内容经过端到端加密。运营 iCloud 的 Apple 能看到哪些设备在何时互发消息，以及每条消息的类型和大小，但看不到消息内容和设备名称。对于一个请求，iPhone 发回的只有它签名的决定和一条送达回执。

发到 iPhone 的请求包含：Agent 的名称和它声明的用途（都由 Agent 自报，未经验证）、凭证名称、审批提示里显示的命令行和工作目录、程序名称、凭证交付时使用的名称（环境变量和临时文件；凭证有多个组成部分时还包括各部分的名称）、截止时间、可供选择的决定和限时允许的时长、请旨上次在这台 Mac 上启动的时间，以及把回复绑定到这一个请求的随机 ID 和摘要。请求里绝不会有凭证的值或任何组成部分的内容、文件内容、其余环境变量、写入的内容、保险库密钥、任何关于隐藏凭证的信息，也没有这台 Mac 的名称。

iPhone 上的通知只有在 iPhone 上的请旨取回、解密并验证这是一台你已开启审批的 Mac 发来的请求之后，才会把它显示为一句话，例如：“Codex”在“MacBook Pro”上想使用“GitHub Token”运行 deploy.sh。否则只显示“一台已配对的设备发来一条消息。”通知里绝不会出现凭证的值、命令参数、文件夹或变量名。锁定屏幕上是否显示详情取决于 iPhone 的“显示预览”设置（默认仅在解锁时显示），已送达的通知会留在通知中心，直到你清除。请在请旨应用里的卡片上做决定，而不要只凭通知文字：任何能写入你 iCloud 的人，都能让你的设备以请旨的名义显示任意文字的通知。设计记录见 [ADR 0014](docs/adr/0014-remote-approval.md)。

## 在 Mac 之间同步

从 0.9.0 起，最多 8 台 Mac 可以共用一套凭证。每台都需要 macOS 26 或更高版本，并用同一个 Apple 账户登录 iCloud。凭证库加密存放在你的 iCloud 私有数据库里，占用你的 iCloud 储存空间。iPhone 不保存凭证。

准备好两台 Mac，分别打开“设置”，在“设备”下方找到“同步”。

1. 在原来的 Mac 上选择“添加 Mac…”，再点“复制链接”。
2. 在新 Mac 上选择“加入同步凭证库…”，粘贴链接，然后点“继续”。
3. 先在原来的 Mac 上输入新 Mac 显示的 6 位配对码，再到新 Mac 上输入另一台显示的配对码。每输完一次，都要按提示通过系统验证。
4. 在新 Mac 上核对更改，点“合并”，并通过系统验证。

第 3 步完成后，新 Mac 就能读取整个凭证库；在你合并之前，它自己的凭证不会改变。

请旨运行时，大约每五分钟检查一次其他 Mac 上的更改，打开窗口时也会检查。网络不好或 iCloud 繁忙时会晚一些。

**同步哪些内容。** 请旨会同步分组和凭证，包括隐藏的凭证。每份凭证的名称、值、文件、变量映射、使用说明、私人备注、到期时间和权限都会同步。删除和恢复也一样。内容太大的凭证，以及用了请旨[不允许的映射](CHANGELOG.md)的凭证，只留在原来的 Mac 上，“设置 → 同步”会列出它们。每台 Mac 都从凭证进入本机回收站那天起算 30 天。

审批、限时允许、访问记录、设置、客户端配置和 iPhone 配对关系只留在各自的 Mac 上。

默认情况下，其他 Mac 设的“允许”在本机也生效。关闭[采用其他 Mac 上的“允许”](#权限)后，在本机把“允许”和“每次询问”互相切换，只对本机有效；本机也会保留自己的“允许”。只要本机同步了别的 Mac 对这份凭证的任何更改，就会改为“每次询问”。如果对方设的是“隐藏”，本机也会隐藏这份凭证。

网速太慢时，特别大的凭证传不上去。把这份凭证改成“隐藏”，其他 Mac 也收不到这项更改。

**移除 Mac。** 请旨会更换凭证库密钥。被移除的 Mac 会保留已经收到的全部内容。当时已在 iCloud 里的内容，即使它还没收到，也能读取；其余每台 Mac 换用新密钥前发出的更改也一样。每台同步的 Mac 都能修改任何凭证，也能添加其他 Mac。移除它不会撤销它做过的更改，也不会移除它添加的 Mac；如果其中有你不认识的，请一并移除。请参照“需要更换的凭证”，到对应服务更换凭证，并将旧凭证作废。

**恢复密钥。** 你可以为同步凭证库另设一把恢复密钥。没有它，所有 Mac 都丢失后，你就无法从 iCloud 恢复凭证库，只能用[备份](#备份)文件找回凭证。请旨只显示一次，请把它存放在 Apple 账户之外。只要拿到这把密钥和你的 iCloud 数据，即使没有你的 Mac，也能读到全部凭证。如果所有 Mac 都丢了，可以在新 Mac 上选择“从 iCloud 恢复…”，再输入这把密钥。这会替换本机的凭证，并新建同步凭证库。恢复后，没有凭证保持“允许”。旧的凭证库会留在 iCloud 里，直到你删除它。

移除设置这把密钥的 Mac，会清除密钥；那台 Mac 在其他 Mac 仍同步时退出，也一样。请在仍在同步的 Mac 上重新创建一把。

改错了也会同步，所以同步不能替代[备份](#备份)。

## 升级

请旨 0.6.0 及以后的版本可以通过[应用内更新](#应用内更新)升级到 0.9.0。如需手动更新，先退出请旨，按[安装](#安装)中的步骤下载并校验新版 DMG，用其中的应用替换 `/Applications/Ask Key.app`，然后从“应用程序”打开请旨。

凭证、权限、设置和已配对的设备都会保留，无需“恢复 Agent 访问”。从 0.7.1 或更早版本升级时，空分组会被一次性移除，有凭证的分组不受影响。

0.9.0 首次打开凭证库时会更新它的格式，即使没开启同步也一样。0.8.0 及更早的版本会拒绝打开更新后的凭证库，原有数据保持不变。如果以后可能要退回旧版，请在更新前先[导出备份](#备份)。0.6.0 没有备份功能：请退出请旨，在“访达”中复制一份 `~/Library/Application Support/AskKey` 文件夹。

如果从 0.5.0 或更早版本升级，还需阅读 [CHANGELOG.md](CHANGELOG.md#060---2026-11-07) 中间各版本的迁移和兼容性说明。

### 应用内更新

从 0.6.0 起，请旨可以自行更新。第二次启动时，请旨会询问是否自动检查更新（每天一次）。之后可以在“设置 → 通用”中用“自动检查更新”更改；也可以随时在那里、菜单栏图标的菜单或它的右键菜单中选择“检查更新…”。你确认之前，不会安装任何更新。安装时，请旨会等到没有待处理或进行中的请求后再重新启动；重启后请旨重新锁定，所有限时允许随之结束。已连接的 Agent 无需重新配置：安装路径、helper 和 Broker 协议都不变，正在运行的 helper 也能继续使用。新版本新增的工具，要等 Agent 重启它的 MCP 服务后才会出现。只有位于 `/Applications/Ask Key.app` 的正式版会检查更新，开发版和测试版不会。更新窗口跟随请旨的语言设置；更改语言后，下次打开请旨时切换。

在你开始[配对 iPhone](#在-iphone-上审批)、[同步 Mac 上的凭证](#在-mac-之间同步)或从 iCloud 恢复凭证库之前，请旨只在检查和下载更新时联网。每次检查会经由 Cloudflare 请求 `https://askkey.sudohg.com/appcast.xml`，由它转发最新 [GitHub Release](https://github.com/sudoHG/AskKey/releases) 中的 appcast；更新从同一网站或 GitHub 下载。两者都能看到你的 IP 地址。请求带有 `User-Agent`（`Ask Key/<版本> Sparkle/<版本>`）和 macOS 自动添加的标准请求头，例如你的首选语言；不会发送系统概况。appcast 和更新包都必须带有请旨 EdDSA 密钥的有效签名，否则不会安装。关闭自动检查后，只有在你选择“检查更新…”时才会发出检查更新的请求。具体请求内容见 [ADR 0011](docs/adr/0011-in-app-updates.md)。

0.5.0 及更早的版本没有更新功能：请关注 [GitHub Releases](https://github.com/sudoHG/AskKey/releases)，按上面的步骤手动更新。

## 卸载

如果这台 Mac 正在同步，先在“设置 → 同步”中选择“退出同步…”。如果请旨提示要在另一台 Mac 上移除它的旧条目，请照做；在那之前，其他 Mac 仍把这台算作成员。凭证库会留在 iCloud 里，直到你删除它。要为所有 Mac 删除 iCloud 里的凭证库，请在最后一台 Mac 退出前选择“从 iCloud 删除同步凭证库…”。

先移除客户端里的 hook，再删除请旨；请旨删除后，残留的 Copilot 或 Antigravity hook 不再起任何作用。对每个已连接的客户端，只移除 [What setup writes](docs/client-integrations.md#what-setup-writes) 中列出的请旨配置项和专属文件，包括 MCP 配置、凭证查询 Hook 和请旨专属的 Hook 信任设置。保留其他客户端设置和 Hook，删除前先确认要删的内容仍是请旨写入的原样。应用内没有断开客户端连接的功能。例如：

- Claude Code：运行 `claude mcp remove askkey --scope user`，并移除 `~/.claude/settings.json` 中的请旨处理器。
- GitHub Copilot：如果 `~/.copilot/hooks/askkey-discovery.json` 仍是请旨写入时的样子，直接删除；如果你往里加过自己的处理器，只移除请旨的那几项。再手动从 `~/.copilot/mcp-config.json` 的 `mcpServers` 中移除 `askkey`：`copilot mcp remove` 会重写整个文件。
- Antigravity：在 `~/.gemini/config/hooks.json` 中，如果 `askkey-discovery` 这一项没被改过，整项移除，否则只移除其中请旨的处理器；再从 `~/.gemini/config/mcp_config.json` 的 `mcpServers` 中移除 `askkey`。请手动编辑这两个文件：`agy mcp remove` 会重写整个文件，并让其他用户也能读取（`0644`）。
- OpenCode：在 `~/.config/opencode/opencode.json` 或 `opencode.jsonc` 中，从 `mcp.servers` 里移除 `askkey`；如果是旧写法（`mcp.askkey`），就从 `mcp` 里移除。

然后退出请旨，删除 `/Applications/Ask Key.app`。如果是用 Homebrew 安装的，改为运行 `brew uninstall --cask askkey`，凭证会保留。

你也可以选择一并删除本机凭证库。**这会永久销毁本机保存的全部凭证，无法撤销。** 如果以后可能还需要这些凭证，请先导出备份。如需删除，请在删除应用之前，到“设置”中选择“抹除本地数据…”。如果应用已经删掉，请移除 `~/Library/Application Support/AskKey` 目录，并在“钥匙串访问”中删除服务名以 `com.sudohg.askkey.vault` 开头的项目；如果本机已有设备身份，设备密钥也在其中。

如果配对过 iPhone，请在卸载前到“设置 → 设备”中移除它，让 iPhone 知道。每台设备在你 iCloud 中的收件箱，以及其中尚未处理的加密消息，在删除应用后仍会留在那里；请旨没有删除它们的命令。

## 从源码构建

要求：macOS 14 或更高版本，以及带 Swift 6 工具链的完整 Xcode。

```bash
swift build
swift test
make run
```

`make run` 会构建 Debug 版应用，并使用独立的开发数据、密钥材料和 socket 启动，不会碰已安装的请旨。试用时请使用合成凭证。完整要求、UI 测试流程和 PR 检查见 [CONTRIBUTING.md](CONTRIBUTING.md)。

## 文档

[文档索引](docs/README.md)列出了全部指南和架构决策。想了解代码结构，可以从[架构指南](docs/architecture.md)读起；[testing.md](docs/testing.md) 说明本地检查，以及在 CI 中运行的桌面流程。文档正文为英文。

## 许可证与致谢

MIT 许可，见 [LICENSE](LICENSE) 和 [NOTICE](NOTICE)。请旨最初是 [Lokalite](https://github.com/RubenGlez/lokalite)（作者 Ruben González Alonso）的 fork，之后产品形态和大部分代码已经重写。
