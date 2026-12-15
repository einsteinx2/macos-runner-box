# macos-runner-box

Turns a Mac into a host for GitHub Actions self-hosted runners. The Mac can be a spare MacBook that runs headless with the lid closed (in my case an M1 Air with a broken screen), or a dev Mac that also hosts runners. The setup script registers the runners as launchd services, in one or more groups with their own labels. It can keep the Mac awake, also with the lid closed. It also installs a watchdog that asks GitHub every two minutes, with a read-only token, which runners are offline, and restarts them. This catches the state that a runner gets stuck in after a long sleep or a network outage: the process is alive, but it never connects again. There is no `gh` CLI and no account sign-in on the Mac. The only credentials on the Mac are the runners' own registrations and a fine-grained PAT that can only list runners.

## Setup

1. On the Mac: disable FileVault, enable automatic login for the runner user, and turn on Remote Login (SSH) and Screen Sharing, so that you can reach a headless Mac later. Install the Xcode Command Line Tools (`xcode-select --install`).
2. Clone this repo onto the Mac.
3. On another machine, create a fine-grained PAT with only **Self-hosted runners: Read-only** (org runners) or **Administration: Read-only** (repo runners).
4. On another machine, get a runner registration token from *Settings → Actions → Runners → New self-hosted runner*. It is valid for one hour, and it registers all the runners.
5. On the Mac, run `./setup-runner-mac.sh`. Answer the settings questions (see [Settings](#settings)). Then paste the two tokens when the script asks for them, or pass `REG_TOKEN=... WATCHDOG_TOKEN=...`.
6. Check with `launchctl list | grep -E 'actions.runner|com.ben'` and `tail -f ~/Library/Logs/runner-watchdog.log`. On a headless Mac, close the lid.

## Settings

At the first run, the script asks for the settings in this order and saves them in `runner.conf` next to the script:

| Setting | Example | Meaning |
|---------|---------|---------|
| `RUNNER_URL` | `https://github.com/ORG` | The org or repo of the runners: `https://github.com/ORG` or `https://github.com/OWNER/REPO`. The script gets the API path (`orgs/ORG` or `repos/OWNER/REPO`) from it. |
| `RUNNER_PREFIX` | `air-m1-` | The start of each runner name. The default is the host name of the Mac. |
| `LABELS` | `self-hosted,macOS,ARM64,air-m1` | The labels for all the runners, separated by commas. |
| `GROUP` | `build:2:build` | One line for each runner group: `GROUP=<name>:<count>:<labels>`. See [Runner groups](#runner-groups). |
| `KEEP_AWAKE` | `yes` | `yes`: the Mac never sleeps, also with the lid closed. `no`: the Mac sleeps normally. See [Keep-awake](#keep-awake). |

An example `runner.conf`:

```
RUNNER_URL=https://github.com/acme
RUNNER_PREFIX=air-m1-
LABELS=self-hosted,macOS,ARM64,air-m1
KEEP_AWAKE=yes
GROUP=build:2:build
GROUP=uitest:2:uitest,simulator
```

git ignores `runner.conf`, so `git pull` updates the scripts and keeps the settings. Later runs use the saved settings and ask nothing. To change them, run `./setup-runner-mac.sh --reconfigure`: each question shows the saved value as its default. You can also edit `runner.conf`. If a value in the file is missing or not valid, the script asks for that value. So a run with no terminal (for example over `ssh` with no `-t`) needs a complete `runner.conf`. Otherwise the script stops with `No input for: ...`.

The script reads the CPU type (Apple silicon or Intel) from the hardware and downloads the matching runner.

A new URL or a new prefix applies only to runners that the script registers from now on. The script does not rename a runner or move it to another URL. If the URL or the prefix in `runner.conf` differs from the registered runners, the script shows a warning.

## Runner groups

Each group has a name, a count, and its own labels. Each runner gets the labels in `LABELS` and the labels of its group. The script removes duplicate labels, and compares them without case, as GitHub does.

- The runners of group `G` are `<prefix>G-1`, `<prefix>G-2`, and so on, in `~/actions-runner-G-1`, `~/actions-runner-G-2`, and so on.
- A group name starts with a lower-case letter, and then has only lower-case letters, digits, and `-`. Each group needs a different name.
- A group can have no name (`GROUP=:4:`), but only if it is the only group. Its runners keep the layout of the older versions of the script: `<prefix>1`, `<prefix>2`, and so on, in `~/actions-runner-1`, `~/actions-runner-2`, and so on.
- The group labels can be empty (`GROUP=build:2:`). In the question, enter `-` for no labels.

With the example above, the script sets up four runners: `air-m1-build-1` and `air-m1-build-2` with the labels `self-hosted,macOS,ARM64,air-m1,build`, and `air-m1-uitest-1` and `air-m1-uitest-2` with the labels `self-hosted,macOS,ARM64,air-m1,uitest,simulator`. A workflow job selects a group with `runs-on: [self-hosted, uitest]`.

### Changing the groups

Change the groups with `./setup-runner-mac.sh --reconfigure`, or edit the `GROUP` lines in `runner.conf` and run the script again. The script makes the Mac match the groups: it adds the missing runners, and it removes the runners that no group wants.

- To add runners, the script asks for a registration token (or pass `REG_TOKEN=...`).
- To remove runners, the script asks for a removal token (or pass `REMOVE_TOKEN=...`). This is not the registration token. Get it from the *Remove* dialog of a runner on GitHub. It is valid for one hour, and it removes all the extra runners. It must come from the URL that the runners are registered for.
- The script refuses to remove a runner that is in the middle of a job. Wait for the job to finish, then run the script again.
- The script removes only a directory `~/actions-runner-*` that holds a runner: `config.sh` or a runner registration. It skips another directory, for example a backup copy with other files, and prints a note.

The script has no count argument any more. `./setup-runner-mac.sh 3` stops with a usage error. To turn runners off for a time, use [runners-manage.sh](#turning-runners-off-and-on).

### Labels

When the script registers a runner, it writes the labels of the runner to `.runner-box-labels` in the runner directory. If you change `LABELS` or the labels of a group, the next run registers each changed runner again with the new labels, under the same name. This needs only a registration token. The script refuses to do this while the runner is in the middle of a job.

A runner that an older version of the script registered has no `.runner-box-labels` file. The script does not know its labels, so it does not touch it, and it prints a warning. Run `./setup-runner-mac.sh --reregister` to register each runner of the Mac again and apply the labels. `--reregister` also needs only a registration token.

## Keep-awake

With `KEEP_AWAKE=yes`, the Mac never sleeps, also with the lid closed and no display. Use it for a headless runner box. With `KEEP_AWAKE=no`, the Mac sleeps normally. Use it for a dev Mac that you use every day.

- On: the script first saves the current power settings in `~/.runner-watchdog/pmset-before`. It saves them only if that file does not exist and the `caffeinate` LaunchDaemon does not exist. Then it changes the power settings with `sudo pmset` and installs a root `caffeinate` LaunchDaemon as a second line of defense.
- Off: the script removes the `caffeinate` LaunchDaemon. Then it restores the power settings that it changed from `~/.runner-watchdog/pmset-before`, and deletes that file. If that file does not exist but the `caffeinate` LaunchDaemon did (an older version of the script set up the Mac), the script runs `sudo pmset restoredefaults` and says so. If neither exists, the script changes nothing.

Each run of `setup-runner-mac.sh` applies `KEEP_AWAKE`. Both directions are safe to run again. To change keep-awake for a time, use `./runners-manage.sh --awake yes` or `--awake no`. It changes the power settings and also writes `KEEP_AWAKE` to `runner.conf`, so that a later setup run keeps the value.

If keep-awake on or off stops before the end (for example, you cancel the `sudo` password prompt), the saved power settings can stay with no running `caffeinate` LaunchDaemon, the LaunchDaemon file can stay with no daemon loaded, or the daemon can stay loaded with no LaunchDaemon file. `runners-manage.sh` then shows `Keep-awake: partly on`. Run `./runners-manage.sh --awake no` to restore the power settings, or `--awake yes` to finish keep-awake on. In the interactive mode, the keep-awake question then has no default: answer yes or no.

## Turning runners off and on

Use `./runners-manage.sh` to change how many runners of each group run now, and to turn keep-awake on or off. For example, on a dev Mac that also hosts runners, turn some runners off during heavy work, and turn them on again later. The script needs no token, and it never registers or removes a runner on GitHub.

With no arguments, the script is interactive. It prints the status, asks one question for each group, and asks about keep-awake. Press Enter to keep a value. Then it applies the answers and prints the status again:

```
$ ./runners-manage.sh
Keep-awake: off
Group build: 2/2 on
  air-m1-build-1               on   idle
  air-m1-build-2               on   busy
Group uitest: 2/2 on
  air-m1-uitest-1              on   idle
  air-m1-uitest-2              on   idle

Runners of build to run (0-2) [2]: 1
Runners of uitest to run (0-2) [2]: 1
Keep the Mac awake? (yes/no) [no]:
off: air-m1-build-1
off: air-m1-uitest-2
...
```

The flags are for scripts. You can combine them:

| Flag | Meaning |
|------|---------|
| `--status` | Print the status and change nothing. |
| `--run GROUP=N` | Run `N` runners of `GROUP`: `0` to the count of the group, or `all`. Repeat the flag for more groups. |
| `--run N` | The same, for the one group with no name. |
| `--all` | Run all the runners. |
| `--none` | Run no runner. |
| `--awake yes\|no` | Turn keep-awake on or off, and write `KEEP_AWAKE` to `runner.conf`. |
| `--force` | Stop a runner that is in the middle of a job. That job fails. |

If two flags set the same group, the last flag applies. Examples for the `build` and `uitest` groups above:

```
./runners-manage.sh --run build=1 --run uitest=1   # one runner of each group, for heavy work
./runners-manage.sh --all                          # all the runners again
./runners-manage.sh --none --run build=all         # only the build runners
./runners-manage.sh --awake no                     # let the Mac sleep
```

How the script turns runners off and on:

- To lower a group, the script stops the idle runners first, the highest numbers first. It refuses to stop a runner that is in the middle of a job, and then it changes nothing. Pass `--force` to stop it anyway (that job fails). In the interactive mode, the script asks `[y/N]`. The script checks all the groups before the first change.
- To raise a group, the script turns on the runners with the lowest numbers first.
- A runner that is off has a disabled LaunchAgent that is not loaded, and its name is in `~/.runner-watchdog/off`. It stays registered, so GitHub shows it as offline. The watchdog does not restart it, `runners-start.sh` keeps it off, and `setup-runner-mac.sh` installs its service but does not start it. Only `runners-manage.sh` turns it on again.
- The status shows `not set up` for a runner that a group wants but that the setup script did not set up on this Mac. Run `./setup-runner-mac.sh` to set it up.
- GitHub deletes a runner that stays offline for too long, also a runner that is off. See [Runners that GitHub deleted](#runners-that-github-deleted).

## Runners that GitHub deleted

GitHub deletes a self-hosted runner that stays offline for too long, for example while the Mac is off for a week or two. The watchdog logs `not registered on GitHub` for such a runner. To register it again, run `./setup-runner-mac.sh` with a new registration token. The script compares the runner IDs on the Mac with the runners on GitHub, clears the old registration of each deleted runner, and registers it again under the same name.

If GitHub rejects the stored watchdog token (a fine-grained PAT expires), the script asks for a new one. You can also pass `WATCHDOG_TOKEN=...` to replace it.

## Pausing all the runners

To take all the runners offline without shutting down the Mac, run `./runners-stop.sh`. It stops the watchdog first, because the watchdog otherwise restarts runners that GitHub reports as offline. The script refuses to stop while a runner is in the middle of a job. Pass `--force` to stop anyway (that job fails). The services come back at the next login, unless you also pass `--persist`, which disables them until you start them again.

Run `./runners-start.sh` to start everything again. It starts the runners before the watchdog and clears the old strike counts of the watchdog. It does not start the runners that `runners-manage.sh` turned off. The power settings and the `caffeinate` daemon do not change. So with `KEEP_AWAKE=yes`, the Mac stays awake and reachable over SSH while the runners are stopped.

## Tokens

- The registration token and the removal token are never stored: not in `runner.conf`, not in a state file, not in a log, and not in a temporary file. The setup script asks for them at each run that needs them and keeps them only in memory. `REG_TOKEN=...` and `REMOVE_TOKEN=...` set them for one run.
- The watchdog PAT is the only stored token. The setup script writes it to `~/.runner-watchdog/token` (mode 600), because the watchdog needs it every two minutes. It can only read the list of runners.

## Migration from an older version

- An old `runner.conf` with `RUNNER_COUNT=N` and no `GROUP` line reads as one group with no name: `GROUP=:N:`. So the runners keep their names and directories, and need no change. The next run saves `runner.conf` in the new form. If `KEEP_AWAKE` is missing, the script asks for it. The default is `yes`, the old behavior.
- On a Mac that a version of the script with the settings in the script itself set up, discard that edit before `git pull` (`git checkout setup-runner-mac.sh`). At the next run, the script takes the URL, the prefix, and the count from the registered runners as defaults, so you can press Enter for each of them. Type the labels again if they differ from the default.
- The labels of the runners that an older version registered are unknown. Run `./setup-runner-mac.sh --reregister` once to apply the labels. See [Labels](#labels).
- If an older version kept the Mac awake, there is no saved copy of the old power settings. The script does not save one later either, because the current settings are the keep-awake values. When you turn keep-awake off (`KEEP_AWAKE=no` or `runners-manage.sh --awake no`), the script runs `sudo pmset restoredefaults`.
