# XM5 Teams Mute

A macOS menu bar app that uses the Sony WH-1000XM5 **NC/AMB** button to control the mic in the Microsoft Teams desktop app.

| Press | Action |
| --- | --- |
| Once | Switch the headset's noise control mode |
| Twice quickly | Mute the Teams mic |
| Three times quickly | Unmute the Teams mic |

The app subscribes to Sony Bluetooth button events on every connection. It uses macOS Accessibility to find the mic control in an active Teams call, press it if a change is needed, and check the resulting state. The current build recognizes English Teams control labels. If it cannot identify a single call mic control, it leaves the mic alone.

The original prototype used a touch-panel hold. In testing, that gesture cut out Teams audio with the XM5 selected as both speaker and mic, even with the bridge stopped. The NC/AMB mapping kept call audio audible and worked after a headset power cycle. Clearing the app assigned to the triple-press Quick Access action in Sony Sound Connect silenced Sony's announcement. Double-press mute and triple-press unmute both worked in a Teams call after that change.

## Build and run

Pair your WH-1000XM5 with the Mac. Build with the macOS Xcode Command Line Tools and keep the Teams desktop app open for testing.

```sh
zsh scripts/build.zsh
open 'build/XM5 Teams Mute.app'
```

Open **System Settings → Privacy & Security → Accessibility** and allow **XM5 Teams Mute**. Allow Bluetooth access if macOS asks. In the menu bar, select **Enable NC/AMB mapping**. With a Teams test call running, press twice to mute and three times to unmute and watch the Teams mic icon.

The build uses an ad hoc signature. When replacing a build, macOS may need you to remove and re-add its Accessibility entry.

## Launch on headset connection

The optional per-user LaunchAgent runs a small watcher at login. It polls Bluetooth every five seconds and starts the menu bar app when the XM5 connects. The app enables the mapping after Accessibility approval and exits when the headset disconnects. Quit any manually launched copy before setting up auto-launch. These commands assume a fresh install at the standard user Applications path.

```sh
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
ditto 'build/XM5 Teams Mute.app' "$HOME/Applications/XM5 Teams Mute.app"
cp scripts/local.xm5teamsmute.autolaunch.plist "$HOME/Library/LaunchAgents/"
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.xm5teamsmute.autolaunch.plist"
```

Grant Accessibility access to the copy in `~/Applications`. The watcher uses `/usr/bin/jq` to read Bluetooth status.

To stop auto-launch:

```sh
launchctl bootout "gui/$(id -u)/local.xm5teamsmute.autolaunch"
rm "$HOME/Library/LaunchAgents/local.xm5teamsmute.autolaunch.plist"
```

## Troubleshooting

Open the menu bar icon to see connection and mic status. To follow the bridge's recent activity:

```sh
log stream --style compact --level info --predicate 'process == "XM5TeamsMute" AND eventMessage BEGINSWITH "XM5 Teams Mute:"'
```
