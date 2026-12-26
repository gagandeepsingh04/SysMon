# SysMon

My Mac would slow down now and then, and I wanted to know which app was behind it. So this is a small menu bar app that shows CPU and RAM usage, and writes down the top 5 apps when either one gets too high.

It's written in Swift, uses nothing outside what Apple ships, and stays out of your Dock.

## What it does

- Shows CPU and RAM in the menu bar, updated every 2 seconds
- Turns orange or red when your Mac is running short on memory
- Saves the top 5 apps to a CSV file when there's a spike
- Counts helper processes as part of their app, so VS Code shows up once
- Can start when you log in

## Setup

You need macOS 13 or later and Apple's command line tools (`xcode-select --install`).

```sh
git clone https://github.com/gagandeepsingh04/SysMon.git
cd SysMon
sh build.sh
mv SysMon.app /Applications/
open /Applications/SysMon.app
```

## When does it save something?

- CPU stays above 90% for 10 seconds, or
- macOS reports memory pressure as warning or critical

It saves at most once a minute. I went with memory pressure for RAM because a Mac can look almost full and still run fine.

## Where's the log?

Click the menu bar item and choose **Open Spike Log**, or find it here:

```
~/Library/Logs/SysMon/app-spikes.csv
```

The `trigger` column tells you how to read a row. For `cpu`, the apps are ranked by CPU. For `ram`, they're ranked by memory. CPU for an app can go over 100%, since each core counts separately.

## Things to know

- The log is never cleared, so delete it when you want a fresh start.
- Very short spikes can slip through.
- Memory for some system processes is less precise.
- Web content processes (`com.apple.WebKit.WebContent`) are listed on their own.
- The app isn't notarized by Apple.

## Removing it

Untick **Open at Login**, quit the app, then delete `SysMon.app` and the `~/Library/Logs/SysMon` folder.
