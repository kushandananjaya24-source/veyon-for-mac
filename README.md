# Veyon for Mac (unofficial)

**See and control a Mac from Veyon Master, next to your Windows and Linux computers.**

[Veyon](https://veyon.io) is free software for computer rooms: the teacher sees all
screens and can help, lock or control the computers. Veyon itself runs only on
Windows and Linux. This small app lets a Mac join in. You keep using the normal
Veyon Master; nothing changes on the teacher's computer.

> This is an independent project. It is not made or supported by the Veyon project.

<p>
<img src="docs/images/window-setup.png" width="420" alt="The app window with four steps to do">
<img src="docs/images/window-connected.png" width="420" alt="The app window with four green ticks: Connected. Everything works.">
</p>

## Download

**[Download the newest version](../../releases)**: open the ZIP file. It contains the
installer and a PDF guide for beginners.

You need:

- a Mac with macOS 10.13 or newer, Intel or Apple silicon
- Veyon Master with **key file authentication**. User name and password (logon
  authentication) does not work with this app.

## Set up

The [PDF guide](docs/Veyon-Mac-Setup-Guide.pdf) shows every step with pictures. In short:

1. **On the Veyon Master PC**, copy the folder with your *public* key to a USB stick.
   It is in `C:\ProgramData\Veyon\keys\public`. Never copy the private key.
2. **On the Mac**, open `Install VeyonMac.pkg`. If macOS refuses, right-click the file
   and choose **Open**. On macOS 15 or newer, use **System Settings > Privacy &
   Security > Open Anyway**.
3. Follow the steps in the window that opens: choose the key, then allow the app to
   show the screen and to use the mouse and keyboard.
4. **In Veyon Configurator**, under *Locations & computers*, add the Mac with the name
   that the window shows, for example `Lab-Mac-01.local`. You need no fixed IP address.

## What works

| Works | Does not work |
|---|---|
| Live picture of the screen | Demo mode (showing the teacher's screen) |
| Remote view and remote control | File transfer |
| Lock and unlock, lock input devices | Opening programs and websites |
| Text messages | Logging users in or out |
| Restart, shut down (also with a question or a countdown) | Sound |

Also good to know:

- The Mac appears in Veyon only while somebody is logged in, not at the login window.
- With several screens, only the main one is shown.
- If a Mac stays locked, it unlocks about 2 minutes after the last Veyon Master is
  gone, or when it restarts.

## How well is it tested?

This is a young project, so try it before you rely on it in class.

| | |
|---|---|
| macOS 15, Apple silicon | Tested automatically for every change |
| Intel version of the app | Tested automatically, translated by Rosetta |
| Older macOS versions | Built for them, not tested yet |
| Connection | Tested with `libvncclient`, the network library that Veyon Master uses, and with a simulated Veyon Master. Not yet confirmed with a real one. |

**Does it work for you?** Please [tell us](../../issues): your macOS version, your Mac
model and your Veyon version. Reports of failure help just as much.

## Security

- Only a Veyon Master with the matching **private** key can connect. After five wrong
  attempts, a computer is blocked for a minute.
- Under *Advanced settings* you can allow just one PC.
- As with Veyon itself, picture and keystrokes are not encrypted. Use the app only
  inside a network you trust, and do not open port 11100 to the internet.
- Tell the people who use the Mac that it can be watched. In many places this is
  required by law.

## If something does not work

Click the **V** in the menu bar, then **Settings…**. Red text in the window says what is
wrong. The last page of the [PDF guide](docs/Veyon-Mac-Setup-Guide.pdf) lists common
problems. If that does not help, [open an issue](../../issues) with a picture of the
window. Do not post your keys.

To remove the app: **Advanced settings > Uninstall…**

## For developers

The app is written in Objective-C without other libraries. It speaks Veyon's network
protocol: it answers on port 11100, checks the signature of the key, and then acts as a
VNC (RFB) server with Veyon's additional messages.

| | |
|---|---|
| `src/Protocol.m` | Veyon's message format and keys |
| `src/Server.m` | connections, screen updates, features |
| `src/Desktop.m` | screen capture, mouse, keyboard, permissions |
| `src/main.m` | window, lock screen, helper for restart and shutdown |
| `tests/` | the tests |

Build the installer on a Mac with Apple's Command Line Tools:

```bash
bash build.sh
```

The [workflow](.github/workflows/build.yml) shows how the tests are run.
`tests/test_installed.py` changes system settings and removes the app at the end, so
run it only on a test machine.

Changes are welcome. For bigger ones, please open an issue first.

## Credits

**Veyon for Mac** was created and is maintained by **Kushan Dhananjaya**
([kushanict.com](https://kushanict.com),
[@kushandananjaya24-source](https://github.com/kushandananjaya24-source)), who started it
to bring the Mac of a computer lab into Veyon.

Thanks to Tobias Junghans and the Veyon contributors. The network protocol comes from the
source code of [Veyon](https://github.com/veyon/veyon), and without their work this app
would not exist.

If you use or change this project, please keep these credits.

## Licence

Copyright © 2026 Kushan Dhananjaya. Parts of the protocol: Copyright © Tobias
Junghans and the Veyon contributors.

Like Veyon, this app is free software under the [GNU General Public License](LICENSE),
version 2 or later.

It comes without any warranty. Veyon and macOS are names of their respective owners.
