# ``MacpoolCLI``

The `macpool` command line, which drives one VM's lifecycle step by step and leases clones from
the pool daemon.

## Overview

Each subcommand performs one step and prints `measure key=value` lines with its timings and
sizes, so logs can collect them with `grep`. Other output lines describe progress.

Diagnostics go to standard error. `--log-level` on `create` and `run` selects how much of them
appears, and the default `warning` shows only unexpected events.

The binary needs the `com.apple.security.virtualization` entitlement to start a VM.
`Scripts/build.sh` builds it in the release configuration and signs it with that entitlement.

### Workflow

`macpool fetch --download` finds the newest restore image that the host supports and downloads
it. `macpool create` makes a bundle and installs macOS from the IPSW. The first
`macpool run --provision --wait-ssh` creates the guest account in the bundle and boots the guest
until SSH answers.

`macpool clone` copies a stopped bundle with APFS and gives the copy its own identity. The copy
starts with the source's guest password and SSH host keys. `macpool run` boots any bundle, and
`macpool ip` prints a running guest's address.

### Clone credentials

A clone's first `run` replaces the inherited password and host keys through `CredentialRotation`
from MacpoolVM before it prints `ready`. It reports the time as `measure rotate_seconds` and the
new key's fingerprint as `measure host_key`. The `--timeout` deadline bounds the step, and the
bundle's `stop-request` file ends it early. When the rotation fails, `run` stops the VM.

A clone whose rotation began and did not finish is refused by `run`, `clone`, and
`Scripts/ssh.sh`. While another `run` holds the clone, they report the rotation as in progress.

### Stopping a guest

macOS answers the virtual power button with a dialog. A run that ends by request therefore waits
90 seconds and then forces the stop. A clean stop comes from inside the guest.
`Scripts/shutdown.sh BUNDLE` feeds the guest account's password to `sudo -S` over SSH, because
the session has no terminal, and starts the shutdown. `run` reports a clean end as
`measure stop=guest` and a forced one as `measure stop=forced`.

### Bundles in use

`run` and `create` hold the bundle's lock, a `BundleLock` from MacpoolVM, while they work. `clone`
takes the source's lock for the copy. A clone therefore never captures a disk that a running guest
writes. `ip` answers only while a `run` holds the bundle.

`run` records the first boot in the bundle's settings. It refuses a first boot without
`--provision` and `--provision` on a bundle that has booted, because the guest applies
provisioning only once.

### Pool

`macpool daemon` runs the pool daemon from MacpoolPool in the foreground, and
`macpool daemon install` registers it as a launchd job in the user's session. ``ListenOptions``
makes either one listen for paired Macs on each ``ListenAddress`` and offer each ``OfferedSource``
to them. The listeners admit every address unless `--allow-from` names ranges. `macpool lease`
waits for a slot, prints the clone's lease identifier, bundle, and address, and holds the lease
until Control-C, the end of a command after `--`, or `--detach` hands it to the daemon.
`macpool release`, `macpool renew`, and `macpool list` act on leases by their identifiers. With
`--pool`, these commands and `lease` ask a paired host through ``HostSelection`` instead.

`macpool host list` prints the clients that paired with this Mac, and `macpool pool list` prints
the hosts that this Mac paired with. Both read the lists in the data directory without the daemon.
Another Mac chose the names and addresses in these lists. ``PeerText`` escapes them before a
terminal shows them. Each table prints a Mac's short key in a column before its name, because a
name can imitate a short key.

`macpool host invite` asks the daemon for a pairing code and waits until a Mac pairs with it.
`macpool host revoke` asks the daemon to block a paired client. On the client, `macpool pool add`
pairs with the code, and `macpool pool remove` asks the host to forget this Mac before it removes
the host from the list.

`macpool connect` relays its standard input and output to the SSH server of a lease's guest, for
the `ProxyCommand` option of `ssh`. ``HostSelection`` picks the daemon on this Mac or a paired
host, and ``StandardRelay`` copies the bytes.

`macpool ssh` asks the daemon for the guest's account and pinned host keys, then runs `ssh` with
`macpool connect` as its ``ProxyCommand``. ``GuestLogin`` pins the keys for `ssh`, and its
``PasswordPipe`` hands `ssh` the password through a named pipe instead of a file or an argument.

The daemon boots each lease through the hidden `macpool supervise` subcommand, which runs a
``MachineSession`` in a process of its own. `run` uses the same session for a bundle that a person
names.

### Images

`macpool image xcode` clones a stopped base into the data directory's `images` directory and
installs Xcode and an iOS simulator runtime in the clone. ``XcodeImageSteps`` runs the guest
commands, and ``ImageWorkspace`` owns the files of the build. When every check passes, the image
gets an `image.json` record that marks it ready. `list` shows images, and the daemon refuses to
lease one that is not ready.

## Topics

### Commands

- ``Macpool``
- ``FetchCommand``
- ``CreateCommand``
- ``CloneCommand``
- ``RunCommand``
- ``AddressCommand``

### Pool commands

- ``DaemonCommand``
- ``DaemonRunCommand``
- ``DaemonInstallCommand``
- ``DaemonUninstallCommand``
- ``LeaseCommand``
- ``ReleaseCommand``
- ``RenewCommand``
- ``ListCommand``
- ``ConnectCommand``
- ``SshCommand``
- ``HostCommand``
- ``HostListCommand``
- ``HostInviteCommand``
- ``HostRevokeCommand``
- ``PoolCommand``
- ``PoolListCommand``
- ``PoolAddCommand``
- ``PoolRemoveCommand``
- ``SuperviseCommand``

### Image commands

- ``ImageCommand``
- ``XcodeImageCommand``
- ``XcodeImageSteps``
- ``ImageWorkspace``
- ``ImageGuest``

### Support

- ``CommandError``
- ``HostTools``
- ``Report``
- ``LoggingOptions``
- ``ShareOptions``
- ``LogLevel``
- ``MachineSession``
- ``PoolOptions``
- ``ListenOptions``
- ``ListenAddress``
- ``OfferedSource``
- ``HostSelection``
- ``ReattachSchedule``
- ``StandardRelay``
- ``ProxyCommand``
- ``GuestLogin``
- ``PasswordPipe``
- ``LeaseOutput``
- ``PeerText``
- ``Executable``
- ``StopFlag``
- ``SignalWatch``
- ``Launchctl``
