# macos-runner-box

Turns a Mac into a host for GitHub Actions self-hosted runners. The Mac can be a spare MacBook that runs headless with the lid closed (in my case an M1 Air with a broken screen), or a dev Mac that also hosts runners. The setup script registers the runners as launchd services, in one or more groups with their own labels. It can keep the Mac awake, also with the lid closed. It also installs a watchdog that asks GitHub every two minutes, with a read-only token, which runners are offline, and restarts them. This catches the state that a runner gets stuck in after a long sleep or a network outage: the process is alive, but it never connects again. A daily cleanup removes old files in the runner directories. See [Disk space](#disk-space). There is no `gh` CLI and no account sign-in on the Mac. The only credentials on the Mac are the runners' own registrations and a fine-grained PAT that can only list runners. Optionally, a root daemon registers a runner again after GitHub deleted it, with a second PAT that only root can read. See [Automatic re-registration](#automatic-re-registration).

## Setup

1. On the Mac: turn on Remote Login (SSH) and Screen Sharing, so that you can reach a headless Mac later. Install the Xcode Command Line Tools (`xcode-select --install`). Then choose one of these:
   - FileVault off, and automatic login for the runner user. After each restart, also after a power failure, the runner user logs in and the runners start. On a Mac with Apple silicon or a T2 chip, the internal disk stays encrypted with a key of that Mac, so a disk without its Mac shows no data. But anybody who has the Mac itself starts it and gets the session of the runner user. On an older Intel Mac, anybody who takes the disk can also read the data on it.
   - FileVault on. macOS then has no automatic login: after a restart, the Mac waits until somebody unlocks the disk. See [FileVault](#filevault).
2. Clone this repo onto the Mac.
3. On another machine, create a fine-grained PAT with only **Self-hosted runners: Read-only** (org runners) or **Administration: Read-only** (repo runners).
4. On another machine, get a runner registration token from *Settings → Actions → Runners → New self-hosted runner*. It is valid for one hour, and it registers all the runners.
5. On the Mac, run `./setup-runner-mac.sh`. Answer the settings questions (see [Settings](#settings)). Then paste the two tokens when the script asks for them, or pass `REG_TOKEN=... WATCHDOG_TOKEN=...`. With `AUTO_REREGISTER=yes`, the script prints the commands that install the root daemon. An administrator runs them (see [Install the daemon](#install-the-daemon)).
6. Check with `launchctl list | grep -E 'actions.runner|com.ben'` and `tail -f ~/Library/Logs/runner-watchdog.log`. On a headless Mac, close the lid.

### FileVault

With FileVault on, the data on the disk stays encrypted while the Mac is off. The cost: after each restart, somebody must unlock the disk before the runners can start.

- For a planned restart (an update, for example), run `sudo fdesetup authrestart`. The Mac restarts one time with no unlock of the disk. It can then stop at the normal login window: the runners start only when the runner user is logged in. After the restart, check over `ssh` that the session of the runner user runs: `launchctl print gui/$(id -u <runner user>) >/dev/null && echo logged in`. If it does not, log in with Screen Sharing.
- After an unplanned restart (a power failure, a crash), the Mac waits at the unlock screen. Unlock it from another place in one of these ways:
  - An IP KVM (for example a PiKVM) on the Mac: it shows the screen and sends the keyboard, so you type the password as at the Mac.
  - With `ssh` at the unlock screen: connect to the Mac, and give the password of a user that can unlock FileVault. Then the Mac starts up. This needs a Mac with Apple silicon, macOS 26 or later, Remote Login on, and a network connection that the Mac can use before startup (Apple documents which ones). An Intel Mac cannot do it. Try it one time before you depend on it, and keep another way (an IP KVM, or a person at the Mac).
- Unlock as the runner user. macOS then logs in that user, and the runners start. The runner user must be able to unlock FileVault: `sudo fdesetup list` shows the users that can. Check the session as above.

## Settings

At the first run, the script asks for the settings in this order and saves them in `runner.conf` next to the script. It does not ask for `ALLOWED_PREFIXES`, `ALERT_CMD` and `DISK_LOW_FREE_GB`: edit them in `runner.conf`. It asks for `AUTO_REREGISTER` only at the first run and with `--reconfigure`, so an older `runner.conf` still needs no answer.

| Setting | Example | Meaning |
|---------|---------|---------|
| `RUNNER_URL` | `https://github.com/ORG` | The org or repo of the runners: `https://github.com/ORG` or `https://github.com/OWNER/REPO`. The script gets the API path (`orgs/ORG` or `repos/OWNER/REPO`) from it. |
| `RUNNER_PREFIX` | `air-m1-` | The start of each runner name. The default is the host name of the Mac. |
| `LABELS` | `self-hosted,macOS,ARM64,air-m1` | The labels for all the runners, separated by commas. |
| `GROUP` | `build:2:build` | One line for each runner group: `GROUP=<name>:<count>:<labels>`. See [Runner groups](#runner-groups). |
| `KEEP_AWAKE` | `yes` | `yes`: the Mac never sleeps, also with the lid closed. `no`: the Mac sleeps normally. See [Keep-awake](#keep-awake). |
| `AUTO_REREGISTER` | `yes` | `yes`: a root daemon registers a runner again after GitHub deleted it. The setup script prints the commands that install it. `no`: if the daemon is installed, the script prints the command that removes it. See [Automatic re-registration](#automatic-re-registration). |
| `ALLOWED_PREFIXES` | `air-m1-,mini-` | The watchdog alerts on each runner on GitHub whose name starts with none of these prefixes. Empty: no check. See [Unknown runners](#unknown-runners). |
| `ALERT_CMD` | `/usr/local/bin/notify-me` | The command that the watchdog runs for an alert, with the message as its last argument. Empty: the watchdog only logs the alert. |
| `DISK_LOW_FREE_GB` | `50` | The watchdog alerts if the disk has less free space than this, in GB. Empty: 20. `0`: no check. See [Disk space](#disk-space). |

An example `runner.conf`:

```
RUNNER_URL=https://github.com/acme
RUNNER_PREFIX=air-m1-
LABELS=self-hosted,macOS,ARM64,air-m1
KEEP_AWAKE=yes
GROUP=build:2:build
GROUP=uitest:2:uitest,simulator
AUTO_REREGISTER=yes
ALLOWED_PREFIXES=air-m1-,mini-
ALERT_CMD=/usr/local/bin/notify-me
DISK_LOW_FREE_GB=50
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

GitHub deletes a self-hosted runner that stays offline for more than 14 days, for example while the Mac is off for a few weeks. The watchdog logs `not registered on GitHub` for such a runner (only for a runner of `RUNNER_URL` and `RUNNER_PREFIX`). With `AUTO_REREGISTER=yes`, the daemon registers it again (see below). Else, run `./setup-runner-mac.sh` with a new registration token. The script compares the runner IDs on the Mac with the runners on GitHub, clears the old registration of each deleted runner, and registers it again under the same name.

The script uses `config.sh --replace` only for a runner that it registers again while GitHub still has it (new labels, or `--reregister`). For a new runner or a deleted runner, the name must be free on GitHub: if GitHub has a runner with that name, the script stops before its first change. If that runner is a leftover of this Mac, remove it on GitHub, then run the script again.

If GitHub rejects the stored watchdog token (a fine-grained PAT expires), the script asks for a new one. You can also pass `WATCHDOG_TOKEN=...` to replace it.

## Automatic re-registration

With `AUTO_REREGISTER=yes`, a root LaunchDaemon (`com.ben.runner-reregister`, the script `runner-reregister.sh`) registers a runner again after GitHub deleted it. The setup script runs as the runner user, so it does not install the daemon: an administrator installs it as root from a clone that only root can change. The setup script prints the commands.

### Install the daemon

Run these commands in a terminal of an administrator account. This can be the runner user. On a new Mac, run them before you start AI agents or runner jobs as that user: a process of the runner user can change files such as `~/.zshrc`, and so what a later `sudo` runs in its shell. If that risk matters to you, use another administrator account.

1. The first time, clone this repo as root: `sudo -H /usr/bin/git clone <URL of this repo> /usr/local/src/macos-runner-box`.
2. Get the new commits: `sudo -H /usr/bin/git -C /usr/local/src/macos-runner-box fetch`.
3. Read the changes, for example with `sudo -H /usr/bin/git -C /usr/local/src/macos-runner-box log -p HEAD..origin/HEAD`. Choose the commit that you checked.
4. Check out that commit: `sudo -H /usr/bin/git -C /usr/local/src/macos-runner-box checkout --detach <commit>`. Type the commit ID that you checked, not a branch name.
5. Install the daemon: `sudo -H /usr/local/src/macos-runner-box/install-daemon.sh <runner user> <path of runner.conf>`. The setup script prints this line with the values.

`sudo -H` gives root its own home directory, so `git` and `curl` do not read the settings of your user. `install-daemon.sh`:

- Refuses to run if a directory from `/` to the clone, or one of its scripts, is not owned by root, can be changed by a group or another user, or has an ACL.
- Reads `runner.conf` as the runner user, as data, and checks each value. It computes the runners of the groups (name, directory, URL, labels), shows them, and asks on the terminal before it writes them to the inventory `/usr/local/etc/macos-runner-box/runners.conf`. The inventory keeps the lines of other users.
- Downloads the runner package as root into a directory that only root can read, checks it against the SHA-256 in the release notes on GitHub, and installs it in `/usr/local/libexec/macos-runner-box/runner-pkg`.
- Installs `runner-reregister.sh` from the clone and the LaunchDaemon.
- Asks for the re-registration PAT on the terminal, as root, if no PAT is stored, or if the stored PAT fails. `--new-token` asks for a new one.

Run `install-daemon.sh` again after a change of the URL, the prefix, the labels or the groups, and to update the daemon or the runner package. To remove the daemon, its inventory, its state, its runner package and the token file, run `sudo -H /usr/local/src/macos-runner-box/install-daemon.sh --remove`, then revoke the token on GitHub. With `AUTO_REREGISTER=no`, the setup script prints this command while the daemon is installed.

### What the daemon does

At load and every 10 minutes, the daemon lists the runners on GitHub. A runner of the inventory is deleted if GitHub has no runner with its name. The daemon reads the runner directory only as the runner user, as data. It skips a runner that has no registration, a runner whose registration has another name or URL than the inventory, and a runner whose `.runner-box-labels` file has other labels than the inventory. It logs the last two. For each deleted runner, it:

1. Stops the LaunchAgent of the runner, if it runs. If the runner is in the middle of a job, or does not stop, the daemon tries again later.
2. Gets a registration token from the GitHub API, and runs `config.sh` as root in a temporary copy of the runner package, with the name, URL and labels of the inventory. It never passes `--replace`: if GitHub has a runner with the name, `config.sh` fails and the daemon changes nothing.
3. Gives the new `.runner`, `.credentials` and `.credentials_rsaparams` to the runner user, in the runner directory. The `.path`, `.env` and other files of the runner do not change.
4. Starts the LaunchAgent again if it ran before. A runner that you turned off since (with `runners-manage.sh` or `runners-stop.sh`) stays off. If the start fails, the next run tries again.

Each step can stop (a restart of the Mac, for example) and continue at the next run. The new registration waits in `/usr/local/var/macos-runner-box/pending` (root only), with a record of the runner it is for, until it is in the runner directory. The daemon drops it if the inventory changed for that runner, or if the runner got a new registration since; it logs the GitHub ID to remove. If the run stops after `config.sh` wrote the registration but before the daemon kept it, the next run keeps it. If the run stops while GitHub registers the runner and before `config.sh` writes the registration, GitHub has a runner with the name and the Mac has no credentials for it: the daemon logs this, and you remove that runner on GitHub. If `config.sh` fails, the runner keeps its old registration, and the next run tries again. While the setup script runs, it holds the lock of the daemon, so the two never change the same runner at once. Each command that the daemon runs as the runner user stops after 60 seconds, so a file of the runner user cannot block the daemon.

When GitHub has all the runners, the daemon does nothing and logs nothing. It logs a runner that it skips: a runner in the middle of a job, a runner with no LaunchAgent, a runner whose registration does not match the inventory, and a runner whose name GitHub gives to another runner. In the last case, if the other runner is a leftover of this Mac (for example from a registration that did not finish), remove it on GitHub, and the next run registers the runner again. Log: `/Library/Logs/macos-runner-box/reregister.log`. To see what it would do, run `sudo -H /usr/local/libexec/macos-runner-box/runner-reregister.sh --check`.

The daemon needs a second fine-grained PAT, with only **Self-hosted runners: Read and write** (org runners) or **Administration: Read and write** (repo runners). Do not use the token of your `gh` CLI or a token with more permissions. `install-daemon.sh` runs `runner-reregister.sh --store-token` as root, which reads the PAT from the terminal (`/dev/tty`, hidden) and from no other input. It checks that the token can list the runners and create a registration token (it discards that registration token), then stores the PAT in `/usr/local/etc/macos-runner-box/register-token` (root:wheel, mode 600, in a directory of mode 700). Never give this token to the setup script: the setup script ignores `REREGISTER_TOKEN` and tells you to revoke it.

### What the daemon protects, and what it does not

A token that can register runners lets its holder add a runner to your org. That runner can get your jobs, your code and the secrets of those jobs. The daemon keeps this power with root:

- The daemon gives the re-registration PAT to no process of the runner user: root reads it from the terminal and stores it in a file that only root can read. The registration tokens of the daemon stay in root processes: `config.sh` runs as root and reads the token from the `ACTIONS_RUNNER_INPUT_TOKEN` environment variable. No token is in a log or on a command line.
- The runner user cannot change the code that root runs. Root runs only files of the root-owned clone and of the root directories above, and the runner package that root downloaded and checked. The setup script runs no file of its folder as root.
- The runner user cannot make the daemon register a runner that is not in the inventory, or with another name, URL or labels. An administrator approves the inventory on the terminal. The daemon reads the files of the runner directory only as the runner user, as data, and checks them against the inventory.

What stays trusted:

- The administrator who reads the changes, types the commit ID, and approves the inventory, and the terminal session of that administrator.
- The GitHub repo of this project at the commit that you check out, and GitHub itself: the runner package and its SHA-256 come from the releases of `actions/runner`.

What stays with the runner user:

- Each runner job and each process of the runner user (for example an AI agent of that user) can read all that the runner user can read. That includes the credentials of the runners (`.credentials`, `.credentials_rsaparams`), so such a process can act as one of these runners and get its jobs. So do not run jobs of code that you do not trust on a runner whose user is also your dev user. Use a separate macOS user for the runners if you need that boundary.
- The setup script runs as the runner user. It still gets the registration token and the removal token that you paste for its own registrations: a new runner, a label change, `--reregister`, and the removal of a runner. A process of the runner user can read such a token while the setup script runs. A registration token is valid for one hour. Generate it just before the run, and do not run the setup script while a process that you do not trust runs as the runner user.
- The setup script uses `sudo` for the power settings and for the lock of the daemon. A process of the runner user can change the setup script, so check it before you type your password for its `sudo` prompts.

## Unknown runners

A runner that you did not register can get your jobs. Set `ALLOWED_PREFIXES` to the name prefixes of all your runners in the org or repo (on all your Macs and other hosts), and run `./setup-runner-mac.sh`. The watchdog then checks the runner list at each run. For each runner whose name starts with none of the prefixes, it logs `ALERT: Unknown self-hosted runner on GitHub (...)` and runs `ALERT_CMD` with that message as its last argument. The command must return quickly.

The watchdog alerts one time for each name in each org or repo. It keeps the names in `~/.runner-watchdog/alerted`. If `ALERT_CMD` fails, the watchdog does not keep the name, and tries again at the next run. If the runner goes away and comes back, the watchdog alerts again. The command gets no standard input. If the runner list of GitHub is not complete (for example more than 5000 runners), the watchdog sends no alert and keeps the names.

## Disk space

The setup script installs `runner-cleanup.sh` in `~/bin` with a LaunchAgent. It runs as the runner user at login and each day at 04:30. If the Mac sleeps at that time, it runs when the Mac wakes. It removes only files in the runner directories `~/actions-runner-*`:

- `_work/_update`, and each `bin.<version>` and `externals.<version>` directory that the symlinks `bin` and `externals` do not point to. A self-update of the runner can leave them. The script removes them only if nothing in them, and no symlink, changed for 3 days. A self-update takes minutes, so it cannot be in the middle of one then.
- Files in `_diag` (the runner logs) older than 7 days.
- Files in `_work/_temp` older than 2 days. The runner clears this directory itself, but not after a crash.

The age is the time since the file last changed on this disk, not its modification time, so an unpacked file with an old date is not old. If the script cannot read all of a directory, it keeps the directory. The script skips a runner that executes a job. It checks this again before each step, and it leaves the runner alone until the next run if a job started. It keeps the registration files, the current version of the runner, `_work/_tool`, and the checkouts. It never deletes through a symlink or on another disk that is mounted in a runner directory. If a run stops in the middle, a later run removes the rest.

To see what a run removes, with no change: `./runner-cleanup.sh --dry-run`. The log is `~/Library/Logs/runner-cleanup.log`.

The script touches nothing outside the runner directories, because the Mac can also be a dev Mac:

- **Temporary files** (`$TMPDIR` in `/private/var/folders`): macOS itself removes files there after 3 days without use. A workflow that leaves large files there still uses the space of the last days, so let the workflow delete its own files at its end.
- **Simulator devices**: a project can keep a device across runs, and the script cannot know which device nobody needs. `xcrun simctl delete unavailable` removes the devices of runtimes that are gone.
- **Caches** (Xcode DerivedData, Go, npm, the caches of a project): a cleanup makes the next build slow, and your own work can use the same cache. Clear them by hand if you need the space.

### The low disk alert

At each run, the watchdog checks the free space on the disk of the home directory. If it is under `DISK_LOW_FREE_GB`, the watchdog logs `ALERT: Low disk space on runner host ...` and runs `ALERT_CMD` with that message, one time. It alerts again only after the free space was at least 2 GB above the limit. If `ALERT_CMD` fails, or if there is no `ALERT_CMD` and the log is not writable, the watchdog tries again at the next run. If it cannot save that it sent the alert, it logs this and sends the alert again at the next run. The alert starts no cleanup.

## A wrong address in the DNS cache

macOS can keep a wrong address for a GitHub server in its DNS cache. The server then answers with a certificate for another name, jobs fail in "Set up job", the runners go offline, and a restart does not help. The runner log shows `RemoteCertificateNameMismatch`. At each run (every two minutes), the watchdog checks the certificates of the main servers that a runner needs (`GITHUB_HOSTS` in `runner-watchdog.sh`, and the servers of the last jobs from the runner logs) and clears the cache if one is for another name.

The reset needs root, so an administrator installs two files one time. Without them, the watchdog only logs the fault.

1. `/usr/local/sbin/reset-dns-cache`, with owner `root:wheel` and mode 755. Only root can have write access to it and to each directory above it:

   ```bash
   #!/bin/bash
   /usr/bin/dscacheutil -flushcache && /usr/bin/killall -HUP mDNSResponder
   ```

2. `/etc/sudoers.d/reset-dns-cache`, with owner `root:wheel` and mode 440. Replace `RUNNER_USER`, and check the file with `sudo visudo -c`:

   ```
   RUNNER_USER ALL=(root) NOPASSWD: /usr/local/sbin/reset-dns-cache ""
   ```

A Mac with an older watchdog gets this check after `git pull` and `./setup-runner-mac.sh`, which copies the watchdog to `~/bin`.

## Pausing all the runners

To take all the runners offline without shutting down the Mac, run `./runners-stop.sh`. It stops the watchdog first, because the watchdog otherwise restarts runners that GitHub reports as offline. The script refuses to stop while a runner is in the middle of a job. Pass `--force` to stop anyway (that job fails). The services come back at the next login, unless you also pass `--persist`, which disables them until you start them again.

Run `./runners-start.sh` to start everything again. It starts the runners before the watchdog and clears the old strike counts of the watchdog. It does not start the runners that `runners-manage.sh` turned off. The power settings and the `caffeinate` daemon do not change. So with `KEEP_AWAKE=yes`, the Mac stays awake and reachable over SSH while the runners are stopped.

## Tokens

- The registration token and the removal token are never stored: not in `runner.conf`, not in a state file, not in a log, and not in a temporary file. The setup script asks for them at each run that needs them and keeps them only in memory. `REG_TOKEN=...` and `REMOVE_TOKEN=...` set them for one run.
- The watchdog PAT is the only stored token of the runner user. The setup script writes it to `~/.runner-watchdog/token` (mode 600), because the watchdog needs it every two minutes. It can only read the list of runners.
- With `AUTO_REREGISTER=yes`, the re-registration PAT is in a file that only root can read. Root reads it from the terminal; the setup script never gets it. See [Automatic re-registration](#automatic-re-registration).
- The scripts give each token to `curl` on its standard input, and to `config.sh` in the `ACTIONS_RUNNER_INPUT_TOKEN` environment variable of that one command, not on a command line. So other users cannot see it in the process list. The setup script removes the token variables from the environment of its other child processes.

## Tests

`tests/run-tests.sh` tests the logic of the scripts with fixture files: the allowlist, the check of the DNS cache with a fake `curl` and a fake `sudo`, the runner list of GitHub, the inventory of the daemon and the comparison with GitHub and with the runner directory, the registration with a fake `config.sh`, the pending and interrupted registrations, the check that no token reaches a file, a log or a process of the runner user, the restart of the LaunchAgents with a fake `launchctl`, the disk cleanup in a temporary home directory, the low disk alert with a fake `df`, the root directory checks of `install-daemon.sh`, and the settings. It runs as one user: it calls no GitHub API, runs no `sudo`, and changes no launchd job.

## Migration from an older version

- An old `runner.conf` with `RUNNER_COUNT=N` and no `GROUP` line reads as one group with no name: `GROUP=:N:`. So the runners keep their names and directories, and need no change. The next run saves `runner.conf` in the new form. If `KEEP_AWAKE` is missing, the script asks for it. The default is `yes`, the old behavior.
- On a Mac that a version of the script with the settings in the script itself set up, discard that edit before `git pull` (`git checkout setup-runner-mac.sh`). At the next run, the script takes the URL, the prefix, and the count from the registered runners as defaults, so you can press Enter for each of them. Type the labels again if they differ from the default.
- The labels of the runners that an older version registered are unknown. Run `./setup-runner-mac.sh --reregister` once to apply the labels. See [Labels](#labels).
- If an older version kept the Mac awake, there is no saved copy of the old power settings. The script does not save one later either, because the current settings are the keep-awake values. When you turn keep-awake off (`KEEP_AWAKE=no` or `runners-manage.sh --awake no`), the script runs `sudo pmset restoredefaults`.
