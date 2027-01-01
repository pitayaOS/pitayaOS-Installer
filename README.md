# pitayaOS Installer

A Mac app that makes an installer for macOS on a Raspberry Pi 5. You choose the board, the macOS, its options and the drive; the app downloads the sources of pitayaOS, builds them on your Mac and puts everything onto one drive or into one disk image.

To build the app and open it, paste this line into Terminal:

```sh
git clone https://github.com/pitayaOS/pitayaOS-Installer.git && cd pitayaOS-Installer && make open
```

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="Documents/app-dark.png">
  <img src="Documents/app-light.png" width="560" alt="The app asks where the installer should be written: to the drive in a Raspberry Pi over USB-C, to a drive on this Mac, or into a disk image">
</picture>

**Release 0.1.1 is experimental.** The app builds it with macOS 27.3.1 or 26.7.5. Both have been installed on a Raspberry Pi 5 with 8 GB of memory: 27.3.1 on December 31, 2026, with macOS's settings in a partition of the drive, which is the default, and also with them on a W25Q128 flash chip. Both times it had an earlier kernel and graphics driver; the present ones were put in afterwards, on the board with the chip. 26.7.5 was installed on December 30 with the settings on the chip, and not in a partition yet. What doesn't work stands in the app under "Known Limitations": macOS updates and virtual machines, among others.

On the Raspberry Pi, which starts macOS Recovery from it:

1. Unplug the cable to your Mac, or connect the drive to the Raspberry Pi. Connect a network cable, and a monitor to the HDMI port next to the USB-C port. Then connect the power supply: it starts by itself. If the screen stays black, or the logo stands still for some minutes without a bar, turn it off, check that the monitor is on and connected, and try again.
2. Open Apple's own "Reinstall macOS" and choose "Macintosh HD". It takes about an hour, with long pauses: leave it on, and if the screen goes black, move the mouse.
3. In Apple's setup you can turn on FileVault. The page that asks for its password after a restart is drawn without the graphics chip, so it can react slowly, above all on a 4K monitor. With SSH turned on in the app, you can also unlock the Raspberry Pi from another computer.
4. Don't install macOS updates yet: the drivers fit only the version that they were built for. Choose "Only Download Automatically" in Apple's setup, and leave "Install macOS updates" off in System Settings > General > Software Update.
5. The desktop can be slow for the first few minutes.

## What you need

- a Mac with Apple silicon and about 60 GB of free space; macOS 26.6 or later for macOS 26.7.5, and macOS 27 for 27.3.1, as only that can unpack its Recovery (tried only with 27.3.1); Xcode 27.3 or later with its Metal toolchain, and [Homebrew](https://brew.sh)
- from Apple: the installer of the macOS that you choose, 27.3.1 (26C91) or 26.7.5 (25G450), and the Kernel Debug Kit for exactly this build, for which you need an Apple Account
- a Raspberry Pi 5 with at least 4 GB of memory, a working fan or cooler and an NVMe drive of at least 120 GB, and a network cable with access to the internet: Apple's servers approve each installation. Your Mac writes the drive in the Raspberry Pi itself, over a USB-C cable, or in a USB adapter; or the app saves an image that you write yourself

The app looks for Apple's files and the tools on your Mac, says what is missing and shows how to get it. For the line above, Xcode alone is enough; you can also open `pitayaOS Installer.xcodeproj` in Xcode and run it. Neither needs a developer team.

## What it does

- It builds the [kernel](https://github.com/pitayaOS/xnu), the drivers and the boot loader [planckBoot](https://github.com/pitayaOS/planckBoot) from their sources, joins the drivers with Apple's, and takes Recovery out of Apple's installer.
- It erases the drive that you choose. Only external drives can be chosen. Old partitions and files are gone afterwards, but not overwritten everywhere: before you give a drive away, that is not enough.
- It keeps macOS's settings, for which a Mac has a chip of its own, in a small partition of the drive. If your board has a W25Q128 flash chip on its header, you can choose that instead.

The lists in [distribution-pitayaOS](https://github.com/pitayaOS/distribution-pitayaOS) say which versions belong together, and what works so far. The app fetches the newest release if our key has signed it, and has a copy for when there is none. With "Versions…" you take another one, or a folder on your Mac.

The app contains nothing of Apple's. What it makes does, so keep your drives and images to yourself. macOS comes from Apple and has Apple's license, which you accept, or not, during the installation. Apple's license allows macOS only on Apple-branded computers.

## Security

Once it is set up, macOS checks the signatures of programs: one that somebody changed does not run, and Gatekeeper is on. But most of System Integrity Protection is off, although `csrutil` calls it enabled; only the protected system folders are closed, once the setup is done. A Raspberry Pi has no Secure Enclave, and nothing checks what it starts from: whoever has the drive in hand can change the kernel and the drivers on it. Without FileVault, Recovery asks for no password: anyone at the Raspberry Pi can read and change what is on the drive in its Terminal. With FileVault it asks for a user's password, and your files stay locked until somebody unlocks them. But nobody can promise that this protects them as on a Mac. This is a project for fun: don't use it for a server, or for anything that must stay private or that you can't afford to lose.

## Feedback

pitayaOS is experimental, and comes as is, without any warranty. If something goes wrong, choose "Send Feedback…" in the Help menu: it opens a new [issue](https://github.com/pitayaOS/pitayaOS-Installer/issues) for you to look through and send. For that you need a GitHub account.

## License

Apache-2.0, see [LICENSE](LICENSE). **The Pitaya name and logo are not covered by the license.** All rights to them are reserved: [LICENSE-images.md](LICENSE-images.md) names the files. pitayaOS is not affiliated with or endorsed by Apple Inc. or Raspberry Pi Ltd. macOS, Mac and Xcode are trademarks of Apple Inc. Raspberry Pi is a trademark of Raspberry Pi Ltd.
