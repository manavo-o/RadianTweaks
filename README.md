# RadianTweaks

Small tweaks for [Radian](https://radian.to), with a page of their own in its settings.

Unofficial, and not affiliated with Lustral Studio. Needs Apple silicon and macOS 27.

## Install

1. Install Radian and open it once.
2. Open **Terminal** (press ⌘Space and type its name), paste this and press Return:

   ```sh
   curl -fsSL https://raw.githubusercontent.com/super-original/RadianTweaks/main/get.sh | sh
   ```

Radian closes and opens again on its new Tweaks page, in **Radian > Settings > Tweaks**. Every tweak starts off.

macOS can stop you at two points:

- **“Possible malware, Paste blocked”** comes up for any command if you don't use Terminal much. It's a good warning to take seriously: [this is what the command runs](get.sh). If you trust it, choose **Paste Anyway**.
- **Terminal would like to modify apps on your Mac.** Allow it, since that's how the tweaks get into Radian. If you said no, turn Terminal on in **System Settings > Privacy & Security > App Management**.

To remove everything, choose **Remove RadianTweaks** at the bottom of the Tweaks page.

## Search Router

Search Router starts off. Turn it on in **Settings → Tweaks → Search Router**. If your default engine is the old Local Router, this tweak uses Google for ordinary searches while enabled. Choose a regular default engine in Radian before retiring the old server. You can disable the old extension. This tweak needs neither the extension nor the local server.

| In the address bar or command bar | What happens |
|---|---|
| Return | Questions such as `can I use Rust`, `weather?` and `rust vs swift` go to AI. Ordinary searches use your default engine. |
| Shift-Return or `!g ` | Use your default engine for a question. |
| Option-Return or `!ai ` | Ask AI even for a short phrase. |

The rules run on your Mac and can misclassify queries. The router only acts when the highlighted row is a search for the text you typed. Radian handles inline addresses, bookmarks, history, tab switches, manually selected suggestions, site searches and private windows.

Choose **AI Search** in the same section to switch between ChatGPT (the default), Gemini, Claude and Perplexity. When you start typing, the tweak asks Radian to prefetch the selected provider’s page in your current space. That provider may receive a visit even if you never submit a search. The prefetch contains no search text. Radian decides whether it can reuse the page.

ChatGPT uses **Instant** with **Web search**. Gemini uses **Search Google**. Claude enables **Web search** if needed, which may also affect later chats. Gemini and Claude keep their selected model. Perplexity uses its search URL, which can put the query in browser history.

For the three chat sites, a one-time URL identifies the request. The prompt stays in memory until the matching page opens. The router replaces existing composer text in that page and briefly offers **Copy previous draft** for a different draft. It checks the text, account and Send button before clicking once. Typing or clicking in the page cancels the attempt. Afterward it watches for the same text being restored when you return to a new chat, without clearing unrelated site data.

Sign in first. If the site changes its controls, redirects to sign-in or takes too long, automatic submission may stop. If **Copy search prompt** appears, use it to finish manually.

## Passkeys

Apple only lets browsers it has approved use passkeys, and Radian isn't one yet. With **Passkeys** on, a small Safari window asks for them instead, with your passkeys from Apple Passwords. If Safari wasn't open, it closes again afterwards.

It needs two things turned on, and tells you if one is missing:

- **Allow JavaScript from Apple Events**, in Safari's settings under **Developer**. That tab shows up after you turn on **Advanced > Show features for web developers**. Any app you allow to control Safari can then run scripts on its pages.
- Permission to control Safari, which macOS asks for the first time. It calls RadianTweaks `safari-passkey`. If you said no, turn it on in **System Settings > Privacy & Security > Automation**.

Suggesting passkeys while you type in a field, and passkeys in a frame inside another site, don't work. If you have an extension that does the same thing, turn it off.

## Command Line

With **Command Line** on, agents and scripts on your Mac can use Radian with the `radian` command: read and fill in pages in background tabs, with the sites you're signed in to, and organize tabs, folders and spaces.

```sh
radian open example.com --read
radian tabs
radian skills install   # teaches your agents the command
radian --help
```

It's a trimmed copy of [Ardia's command line tool](https://github.com/ardia-browser/plugins), made to work with Radian. Some things have other names: a group is a folder of saved tabs, and a profile is a space.

While it's on, any program running as you can see and change every page you're signed in to. Web pages, other people on your Mac and other computers can't get in, and private windows are left out.

**Keep Agents in Their Own Folder** limits that to tabs agents opened. Those go in an Agents folder, and closed ones don't pile up in it. Your other tabs, history and pinned tabs, and Radian's menus are off limits. Drag a tab out of the folder to keep it for yourself. It stops agents that use the `radian` command from getting into your tabs, but their own tabs are signed in to the same sites, and it's no protection from a malicious program on your Mac.

## The `radiantweaks` command

The same switches, for your terminal. Changes show up in Radian straight away. If it isn't found, add `~/.local/bin` to your `PATH`.

| Command | What it does |
|---|---|
| `radiantweaks list` | Shows the tweaks and which are on |
| `radiantweaks on "Hide Add Tab Button"` | Turns tweaks on. `off` and `toggle` work the same way |
| `radiantweaks pause`, `resume` | Turns every tweak off, and back on |
| `radiantweaks export tweaks.json`, `import` | Saves which tweaks are on, and loads them again |
| `radiantweaks status`, `doctor` | Shows what's installed, and fixes it |
| `radiantweaks update` | Installs the latest RadianTweaks |
| `radiantweaks update-radian` | Updates Radian |
| `radiantweaks restore` | Puts the original Radian back. `--purge` deletes RadianTweaks too |

## Updating

**Radian** updates like it always does, and the tweaks are in the new version when it opens. If a future Radian can't update with tweaks in it, **Settings > Tweaks** has a button that opens the original to update, then puts the tweaks back.

**RadianTweaks** updates by itself when Radian quits. To get a new one right away, use **Check Now** in **Settings > Tweaks**. To turn automatic updates off, use **Update RadianTweaks Automatically** there.

## If something goes wrong

If Radian crashes twice in a row, the next launch has every tweak off. Turn them back on in **Settings > Tweaks**. If it still crashes, RadianTweaks leaves itself out completely.

If an update changes something a tweak needs, that tweak turns itself off and says so in Settings.

If the Tweaks page is gone, run the line from [Install](#install) again. Your choices are kept.

## Building it yourself

This needs Apple's developer tools (`xcode-select --install`), and [Rust](https://rustup.rs) for the `radiantweaks` command:

```sh
git clone https://github.com/super-original/RadianTweaks.git
cd RadianTweaks
./install.sh
```

Then quit and reopen Radian. It doesn't update by itself this way: run `git pull && ./install.sh` in that folder, or the line from [Install](#install) to switch to releases.

## What it changes

Radian's copy of the Sparkle framework gets one extra line that loads the add-on, and a signature made on your Mac. Radian's own executable isn't touched, so your access and iCloud keep working. The original framework, the add-on and a log are in `~/Library/Application Support/RadianTweaks`.

The add-on runs inside your browser with everything Radian is allowed to do, like using your camera, microphone and iCloud. Any software running as you could replace it. Only install it if you're fine with that.

## License

[MIT](LICENSE). The `radian` command is a changed copy of Ardia's, under the [Apache License 2.0](radian-cli/LICENSE). [Its readme](radian-cli/README.md) lists the changes and the other software in it.
