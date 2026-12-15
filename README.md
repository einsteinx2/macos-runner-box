# macos-runner-box

Turns a spare MacBook (in my case an M1 Air with a broken screen) into a headless, always-on host for four GitHub Actions self-hosted runners. The setup script disables sleep so the lid can stay closed, installs a root `caffeinate` daemon as a second line of defense, registers the runners as launchd services, and installs a watchdog that polls GitHub every two minutes with a read-only token and restarts any runner GitHub reports as offline — the state a runner gets stuck in after a long sleep or network outage, where the process is alive but never reconnects. No `gh` CLI and no account sign-in on the machine; the only credentials it holds are the runners' own registration and a fine-grained PAT that can only list runners.

## Setup

1. On the Mac: disable FileVault, enable automatic login for the runner user, and turn on Remote Login (SSH) and Screen Sharing so you can reach it headless later. Install the Xcode Command Line Tools (`xcode-select --install`).
2. Clone this repo onto the Mac.
3. From another machine, create a fine-grained PAT with only **Self-hosted runners: Read-only** (org runners) or **Administration: Read-only** (repo runners).
4. From another machine, get a runner registration token from *Settings → Actions → Runners → New self-hosted runner*. It's valid for one hour and registers all the runners.
5. On the Mac, run `./setup-runner-mac.sh`. Answer the settings questions (see [Settings](#settings)), then paste the two tokens when prompted (or pass `REG_TOKEN=... WATCHDOG_TOKEN=...`).
6. Verify with `launchctl list | grep -E 'actions.runner|com.ben'` and `tail -f ~/Library/Logs/runner-watchdog.log`, then close the lid.

## Settings

At the first run, the script asks for these settings and saves them in `runner.conf` next to the script:

| Setting | Example | Meaning |
|---------|---------|---------|
| `RUNNER_URL` | `https://github.com/ORG` | The org or repo of the runners: `https://github.com/ORG` or `https://github.com/OWNER/REPO`. The script derives the API path (`orgs/ORG` or `repos/OWNER/REPO`) from it. |
| `RUNNER_COUNT` | `4` | The number of runners. |
| `RUNNER_PREFIX` | `air-m1-` | The runners are named `<prefix>1`, `<prefix>2`, and so on. The default is the host name of the Mac. |
| `LABELS` | `self-hosted,macOS,ARM64,air-m1` | The labels of the runners, separated by commas. |

git ignores `runner.conf`, so `git pull` updates the scripts and keeps the settings. Later runs use the saved settings and ask nothing. To change them, run `./setup-runner-mac.sh --reconfigure`: each question shows the saved value as its default. You can also edit `runner.conf` (one `KEY=value` line for each setting). If a value in the file is missing or not valid, the script asks for that value. So a run with no terminal (for example over `ssh` with no `-t`) needs a complete `runner.conf`; otherwise it stops with `No input for: ...`.

The script reads the CPU type (Apple silicon or Intel) from the hardware and downloads the matching runner.

New settings apply only to runners that the script registers from now on. The script does not change a runner that is already registered. If the URL or the prefix in `runner.conf` differs from the registered runners, the script shows a warning.

On a Mac that an older version of this script set up (with the settings edited in the script), discard that edit before `git pull` (`git checkout setup-runner-mac.sh`). At the next run, the script takes the URL, the prefix, and the count from the registered runners as defaults, so you can press Enter for each of them. Type the labels again if they differ from the default.

## Changing the number of runners

Run `./setup-runner-mac.sh <count>` on the Mac, or change `RUNNER_COUNT` with `--reconfigure` (or in `runner.conf`) and run the script again. The script keeps runners 1 to `<count>`, adds the missing runners, and removes the runners with a higher number.

- To add runners, the script asks for a registration token (or pass `REG_TOKEN=...`).
- To remove runners, the script asks for a removal token (or pass `REMOVE_TOKEN=...`). This is not the registration token. Get it from the *Remove* dialog of a runner on GitHub. It's valid for one hour and removes all the extra runners.
- The script refuses to remove a runner that is in the middle of a job. Wait for the job to finish, then run the script again.

The argument is not saved. A later run without the argument uses `RUNNER_COUNT` from `runner.conf`, so change the saved count to make the count permanent. At the first run on a Mac with no runners, the argument is the default of the count question.

## Runners that GitHub deleted

GitHub deletes a self-hosted runner that stays offline for too long, for example while the Mac is off for a week or two. The watchdog logs `not registered on GitHub` for such a runner. To register it again, run `./setup-runner-mac.sh` with a new registration token. The script compares the runner IDs on the Mac with the runners on GitHub, clears the old registration of each deleted runner, and registers it again under the same name.

If GitHub rejects the stored watchdog token (a fine-grained PAT expires), the script asks for a new one. You can also pass `WATCHDOG_TOKEN=...` to replace it.

## Pausing the runners

To take the runners offline without shutting down the Mac, run `./runners-stop.sh`. It stops the watchdog first, because the watchdog otherwise restarts runners that GitHub reports as offline. The script refuses to stop while a runner is in the middle of a job; pass `--force` to stop anyway (that job fails). The services come back at the next login unless you also pass `--persist`, which disables them until you start them again.

Run `./runners-start.sh` to bring everything back. It starts the runners before the watchdog and clears the watchdog's old strike counts. The power settings and the `caffeinate` daemon are not touched, so the Mac stays awake and reachable over SSH while the runners are stopped.
