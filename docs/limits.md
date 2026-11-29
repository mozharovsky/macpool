# Limits

This page lists what macpool needs from your Mac and the limits you'll run into.

## Requirements

- A Mac with Apple silicon.
- macOS 27 or later on the host and in every guest. Unattended setup uses the guest provisioning
  that macOS 27 added to the Virtualization framework.
- Xcode 27.0, the version in `.xcode-version`, to build macpool.

## VMs, memory, and disks

macOS runs at most two VMs at a time on one Mac. Each guest takes all of its configured memory
while it runs, 16 GB by default.

A disk's size is fixed when you create the bundle, and the guest can't use a larger disk later. The
default is 128 GB. The disk is sparse and takes space on your Mac only as the guest writes. Xcode
with an iOS simulator runtime doesn't fit on a 64 GB disk.

## Known limitations

- Until a clone's first `run` prints `ready`, anyone with its source's password can log in and
  leave access behind. [Clone credentials](clone-credentials.md#the-window-before-ready) explains
  the window.
- Locks are advisory. They coordinate macpool commands and don't stop other tools from changing a
  bundle.
- The daemon counts only its own VMs. A `run`, `create`, or `image xcode` beside it can take a VM
  that macOS allows, and a lease's boot then fails and counts as a crash. `image xcode` holds its
  VM for several minutes.
- Two daemons with different data directories each count their own slots. Together they can try
  to run more VMs than macOS allows.
- The daemon runs in the login session of the user who installed it. Its VMs don't start before
  that user logs in.
- When a lease ends, its VM stops by force. The guest gets no clean shutdown.
- Requests that wait in a daemon's own queue aren't stored. When the daemon stops, `lease` on that
  Mac exits with an error. `lease --pool` sends its request again after the host starts, and the
  request joins the queue anew.
- `logs/daemon.log` grows without rotation.
- A coordinator keeps the hosts' reports in memory, and the hosts report again after it starts.
  It stores its queue. A request keeps its place only if `lease` returns within 60 seconds after
  the coordinator starts again. 10 minutes after the first break, `lease` gives up its place and
  tries the hosts that this Mac paired with itself.
- One Mac may have at most 8 requests in a coordinator's queue. A host's report counts for
  placement for 30 seconds.
- Paired Macs must run the same macpool build. Builds share protocol version 1 but may differ in
  their messages, and an older client can't read a coordinator's reply that places its lease on a
  host.
- Without `--allow-from`, any device that reaches the listener's port can start a TLS handshake.
  Only a paired key finishes it, except while `host invite` waits. Then any key finishes it and
  can try a pairing code. Listen on an address that only your Macs reach, or name their ranges
  with `--allow-from`.
- If the macOS firewall is on, allow incoming connections for `macpool` in System Settings >
  Network > Firewall > Options.
- `run` finds the guest's host process by comparing process listings from before and after the
  start. When another VM starts in the same moment, `run` skips the priority change and the memory
  sample.
