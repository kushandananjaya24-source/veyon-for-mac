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

## Two apps

| App | What it does | Download |
|---|---|---|
| **VeyonMac** | The Mac **is controlled**: it appears in the normal Veyon Master. | `VeyonMac.zip` |
| **VeyonMacMaster** (new) | The Mac **controls**: it shows and controls the computers in the room, like Veyon Master. | `VeyonMacMaster.zip` |

You can use one of them or both. The rest of this page is about VeyonMac, unless it says
otherwise. [More about VeyonMacMaster](#the-mac-as-veyon-master)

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

## The Mac as Veyon Master

**VeyonMacMaster** shows the screens of all your computers in one window. You can control
or watch a computer, lock and unlock, send messages, restart and shut down, for one
computer, several, or all of them. The other computers need no change: they run the normal
Veyon with key file authentication.

<p>
<img src="docs/images/master-window.png" width="420" alt="Six computers in one window, each with a picture of its screen">
<img src="docs/images/master-control.png" width="380" alt="The screen of a Windows computer in a window on the Mac">
</p>

The [PDF guide](docs/Veyon-Master-Mac-Guide.pdf) shows every step. In short:

1. Copy the folder with your *private* key from `C:\ProgramData\Veyon\keys\private` on the
   Veyon Master PC to a USB stick.
2. On the Mac, open `Install VeyonMacMaster.pkg`.
3. Choose the key and a password for the app. Then delete the key from the USB stick.
4. Type the names of the computers, or use a settings file saved by Veyon Configurator.

The private key can control all computers, so the app stores it only encrypted with your
password (PBKDF2, AES-256, HMAC). Do not use the app on a Mac that students use.

Not available: demo mode, file transfer, opening programs, a shared clipboard, and logging
users in or out.

## How well is it tested?

This is a young project, so try it before you rely on it in class.

| | |
|---|---|
| macOS 15, Apple silicon | Both apps tested automatically |
| Intel version | Both apps tested automatically, translated by Rosetta. Not yet confirmed on a real Intel Mac. |
| Older macOS versions | Built for them, not tested yet |
| VeyonMac | Tested with `libvncclient`, the network library that Veyon Master uses, and with a simulated Veyon Master. Not yet confirmed with a real one. |
| VeyonMacMaster | Tested with a recording of the original Veyon 4.11.7 for Windows, and with VeyonMac. A simulated master did the same steps live with the original Veyon. Not yet confirmed in a real computer room. |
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
| `master/` | the app VeyonMacMaster |
| `tests/` | the tests |

Build the installer on a Mac with Apple's Command Line Tools:

```bash
bash build.sh          # VeyonMac
bash build-master.sh   # VeyonMacMaster
```

The [workflow](.github/workflows/build.yml) shows how the tests are run.
`tests/test_installed.py` changes system settings and removes the app at the end, so
run it only on a test machine.

Changes are welcome. For bigger ones, please open an issue first.

## Credits

**Veyon for Mac** was created and is maintained by **Kushan Dananjaya**
([kushanict.com](https://kushanict.com),
[@kushandananjaya24-source](https://github.com/kushandananjaya24-source)), who started it
to bring the Mac of a computer lab into Veyon.

Thanks to Tobias Junghans and the Veyon contributors. The network protocol comes from the
source code of [Veyon](https://github.com/veyon/veyon), and without their work this app
would not exist.

If you use or change this project, please keep these credits.

## Licence

Copyright © 2026 Kushan Dananjaya. Parts of the protocol: Copyright © Tobias
Junghans and the Veyon contributors.

Like Veyon, this app is free software under the [GNU General Public License](LICENSE),
version 2 or later.

It comes without any warranty. Veyon and macOS are names of their respective owners.
