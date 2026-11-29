# ``MacpoolPool``

Lease disposable macOS VMs from a daemon that owns a host's VM slots.

## Overview

A ``PoolDaemon`` runs one per user and data directory. It owns a fixed number of slots, at most
the two VMs that macOS allows per host. Clients ask it for a lease on a stopped source bundle. The
daemon clones the source into its data directory, boots the clone, and answers once the guest is
ready on SSH. Requests that find no free slot wait in a queue ordered by priority and then by
arrival.

If the source has an `ImageRecord` and the image is not ready, the daemon refuses the
request. It checks the record again each time it clones the source for a lease. If the image is no
longer ready, the lease ends without a boot. The daemon also lists the images in its data directory for clients on the same Mac as
``ImageSummary`` values.

The daemon and its clients exchange one JSON message per line over a Unix socket in the data
directory. ``PoolRequest`` and ``PoolReply`` define the messages, and ``PoolClient`` opens the
connection. The socket's directory admits only the owning user.

A channel runs the same way over any stream connection, such as TCP. A request can also switch its
connection to raw bytes. ``MessageChannel/takeStream()`` then hands the connection over as a
``ByteStream``, which first returns the bytes that arrived after the last line.

Network truncates a socket path with characters outside ASCII, and a socket address holds at most
103 bytes of path. The pool reaches such a socket through a symbolic link to its directory in the
user's temporary directory, so the socket file keeps its full name in the data directory. A client
also tries the truncated name that earlier builds listened on, which keeps their supervisors
reachable after an upgrade.

### Lease owners

Each lease has a ``LeaseOwner``. A client on the socket acts for the user who runs the daemon and
may see and change every lease. A paired client from another Mac is named by the
``KeyFingerprint`` of its key. It sees and changes only its own leases, and the daemon answers its
requests about any other lease as if that lease did not exist.

A paired client names its source by one of the names that the host offers, and the daemon clones
the bundle behind that name. It cannot share a host directory with its guest. Its priority may
not exceed the `priority_ceiling` of its record in `clients.json`. The ceiling is 0 unless the
invitation set another value. At most as many of its requests wait in the queue as the pool has
slots. Requests of equal priority wait in the order they arrive. The local user gets ahead of a
paired client's waiting request by asking for a higher priority.

The daemon reads the client's record again before each of its requests. If the record is gone or
blocked, the request fails and the daemon closes the connection. If the list cannot be read, only
the request fails.

No reply to a paired client names a host path. The client sees its source by name and sees no
clone and no guest address. When a VM fails, the client receives a fixed reason, and the host's
log keeps the real one. A refusal contains text from the client's request only if that text is
the name of an offered source or a lease identifier. Before a reply leaves, the daemon checks it
for the data directory, the offered sources, the home directory, their percent-encoded forms, file
URLs, and paths that start with `~/`. The check ignores letter case and the Unicode normalization
form. If one of these texts appears, the client receives a failure, and the host's log records the
reply. The daemon opens no invitation while the host's name for clients contains one of these
texts.

### Mac identity

Each Mac has one P-256 key, which serves it as a host and as a client of other Macs. The key lives
in PKCS#8 PEM in `trust/identity.pem` of the data directory, and only its owner may read the file
or enter the directory. The pool refuses a key file that other users can reach and never replaces
an unusable one, because paired Macs know the Mac by its key.

The pool creates the key when it first needs it, unless `trust` holds a list of paired Macs. The
host lists its clients in `clients.json`, and a client lists its hosts in `hosts.json`. If the key
is missing while either list exists, the pool refuses to start the listener for paired Macs. The
error names the lists. Put the key file back, or delete the lists and pair the Macs again.

The pool reads and writes a list of at most 256 KiB. The host reads its list during every
handshake, so the limit bounds the work of one connection. A pairing that would make the list
larger fails.

People compare a key by its ``KeyFingerprint/shortKey``, the first 80 bits of the digest in
base32. Logs name a paired client by the same text.

Permission bits alone do not keep other users out. The pool also refuses the key and the `trust`
directory on a volume that ignores ownership or is not local, and when either has an access control
list. The data directory may have an access control list that denies access or allows reading, such
as the `group:everyone deny delete` that macOS puts on `~/Library`. The pool refuses one that lets
other users add, delete, or rename its entries, because they could then move `trust` away. The pool
accepts an entry that allows these writes only to the current user. The `trust` directory is
excluded from backups, which Time Machine honors.

The pool builds a self-signed certificate that carries the key in TLS each time it loads the key.
The SHA-256 digest of the key's SubjectPublicKeyInfo names the Mac, so its peers check the key and
not the certificate's names or dates.

### Connections between Macs

With ``PoolDaemon/Configuration/peers`` set, the daemon also listens on TCP for paired Macs. It
runs one listener for each numeric address in ``PeerSettings/addresses``. For a host name, Network
would bind to every interface, so the listener refuses names. The listeners share the key, the
list of paired clients, the allowed ranges, and the handshake limits below.

Both sides present their key in a TLS 1.3 handshake with the application protocol `macpool/1`.
Each side checks only the key in the first certificate that the other side sends, and the system's
trust evaluation never runs. Session resumption and session tickets are off, so every connection
runs a full handshake.

The host reads `trust/clients.json` during every handshake and admits the keys of clients that are
not blocked. While an invitation is open, it also admits keys that the list does not name, so that
a new client can pair. A key that leaves the list opens no new connection, and its open connections
close at their next request. If the list cannot be read when the listener starts, the listener does
not start. If it cannot be read later, the host admits nobody until it can. A TLS 1.3 client finishes
its handshake before the host checks the client's key. The host therefore first sends a `hello`
line. The line names the host's role and the protocol version that ALPN chose. The client sends
requests only after that line. Both sides then exchange the same lines as on the Unix socket.

The daemon loads the key when a listener starts. A key or a list that cannot be loaded, or a port
that another process holds, leaves the local socket and the other listeners serving. The daemon
logs the failure and tries that address again after ``PeerSettings/retryInterval``. A status reply
to the local user carries a ``ListenerSummary`` for each address, with the address, the port, and
the reason of the last failure. See ``PoolSummary/listener`` and ``PoolSummary/otherListeners``.

Every connection holds a file descriptor. When the daemon starts, it raises the process's soft
limit of open files to 4096, or to the hard limit or `kern.maxfilesperproc` when either is lower.
If the process may still open fewer than 1024 files, the daemon does not listen for paired Macs.

Anyone who reaches the port can start a handshake, because a client proves its key only at the
end. If ``PeerSettings/allowedSources`` holds an ``AddressRange``, the host closes a connection
from an address outside every range before its handshake. Such a connection takes no place.
At most 16 connections hold a handshake place at once, and at most 4 of them come from one
address. The host closes a connection beyond either limit before its handshake begins. It logs a
warning about an address at the limit at most once a minute. An IPv6 address outside the /64 of
the listener's address counts by its /64, because one party usually controls a whole /64. Inside
that /64, each address counts alone. A connection keeps its place after the handshake until the
daemon decides to serve it, let it pair, or close it. Connections that wait for a busy daemon
therefore count against both limits. A handshake that does not finish within 5 seconds ends. A
paired Mac may hold at most 4 connections. A fifth connection receives a failure reply instead of
the greeting and closes. These limits are fixed.

A channel queues at most 4 MiB for a peer that does not read and closes the connection beyond
that. After the daemon handles a request, it reads the next one only once the messages that it
sent to the client so far left.

``PoolClient/connect(to:directory:timeout:)`` opens a connection to a paired host for lease
requests and other requests, and ``PoolClient/send(_:to:directory:timeout:)`` sends one request.
A paired Mac's connection that sends no request for 60 seconds counts as lost, and the host
closes it. A connection for requests therefore sends a ``PoolRequest/heartbeat`` every
``PoolClient/heartbeatInterval``. The host counts only the time it stays awake, so its own sleep or
a new system time closes no connection. TCP drops a connection whose sent data stays
unacknowledged for 60 seconds.

Network does not pass the end of one direction through TLS, so
``ByteStream/finishSending(within:)`` closes a TLS connection once its bytes left. If the timeout
ends first, the stream resets the connection and the call throws. The peer then sees a failure
instead of a normal end. ``ByteStream/receive()`` returns `nil` only after a normal end.

### Streams to guests

A ``PoolRequest/connect(_:)`` request turns a connection into a byte stream to port 22 of a ready
lease's guest. ``PoolClient/openStream(to:in:timeout:)`` opens one through the daemon on this Mac,
and ``PoolClient/openStream(to:on:directory:timeout:)`` opens one through a paired host. A stream
holds no lease, so its end leaves the lease as it is. A connection that waits for or holds a lease
cannot carry a stream.

A ``PoolRequest/access(_:)`` request returns a ``GuestAccess`` with the guest's account and the
host keys that the lease's bundle pins. ``PoolClient/guestAccess(to:in:timeout:)`` and
``PoolClient/guestAccess(to:on:directory:timeout:)`` send it. The daemon connects to no guest for
it. Pin these keys for the SSH client and accept no other key. No other reply carries the
password.

The daemon passes a normal end of either side on as a normal end, and a failure as a reset. A
Unix socket carries no reset, so a local client sees the end of a broken stream as a normal end.
An SSH client still notices the break, because its protocol frames every packet. Over TLS, the end
of either direction closes the whole stream.

The daemon resets a stream when its lease stops being ready, when the host revokes the Mac that
opened it or no longer accepts it, and when the daemon stops. A paired Mac may hold at most 8 streams besides its 4
connections. If the guest refuses the connection, a paired Mac's failure names no guest address.

### Pairing

A client Mac pairs with a host once, with a ``PairingCode``. The local user asks the daemon for a
code with ``PoolRequest/invite(address:priorityCeiling:mayHost:)``. The code carries the host's address
and port, the first 128 bits of the digest of the host's key, and a secret of 128 bits. Without an
address, the code carries the address that the daemon listens on. Pass it to
the person who pairs the client, because anyone with the code can pair in that client's place. The
client gets the invitation's priority ceiling when the host records it. A Mac that the host
already knows keeps its record and its ceiling. An invitation with `mayHost` set lets the Mac
report as a host, and a Mac that the host already knows gains that right from it.

``PoolClient/pair(using:name:directory:timeout:)`` checks the host's key against the code before
it sends the secret. The host then adds the client to `clients.json`, and the client adds the
host to `hosts.json`. Both sides can show the client's ``KeyFingerprint/shortKey``, and
``KeyFingerprint/thisMac(in:)`` returns it on the client. If the two texts differ, someone else
used the code. ``TrustedClient/paired(in:)`` and ``TrustedHost/paired(in:)`` read the two lists
without a running daemon.

A Mac that the host does not know may send one ``PoolRequest/pair(secret:name:)`` request within
5 seconds, and at most 4 such Macs connect at once. The invitation ends when a client pairs, after
10 minutes, when a newer invitation replaces it, or when the inviting connection closes. The daemon
keeps only the SHA-256 digest of the secret, and only in memory. A restart of the daemon therefore
ends the invitation.

Wrong secrets do not end the invitation, because a secret has 128 random bits and no guess finds
it. After the first wrong secret, the inviting connection receives ``PoolReply/wrongCode``. When
the invitation ends, the daemon logs how many wrong secrets it received.

If a pairing fails after the host recorded the client, the client pairs again with a new code. For
example, the host's reply may never arrive. The host then leaves its record of the client
unchanged, and the inviting connection receives ``PoolReply/alreadyPaired(_:)``. A blocked client
cannot pair again until the local user unblocks it.

If the save of `clients.json` fails, the daemon reads the list again, because a save can fail after
the rename that puts the new list in place. When the list holds the new record unchanged, the
pairing succeeds. Otherwise the pairing fails, and only the inviting connection receives the reason.
If the list cannot be read again, the list may still name the client. The inviting connection then
receives a reason that says so. Check the list once it can be read, or pair the client again with a
new code. If the daemon keeps an unsaved block of the client, a new code works only after the daemon
restarts, and the reason says so.

A pairing that succeeds after a failed save may not survive a loss of power, because the file system
may not have stored the rename yet. The client then pairs again with a new code.

Each Mac gives the other its name, and both names follow the same rule. A name has 1 to 64 Unicode
scalars. It has no control, format, private-use, unassigned, or default-ignorable scalars and no
line or paragraph separators. Format scalars include the controls that reverse the direction of
text. Default-ignorable scalars include the characters that have no width and the Hangul fillers.
A name also starts with a scalar that is not a mark. It has at least one letter, number,
punctuation, or symbol other than the blank Braille pattern U+2800 and the musical null notehead
U+1D159. A name therefore cannot hide part of itself or look empty when the pool shows it.

Each Mac checks names with the Unicode tables of its own macOS. If the host's name has a scalar
that the client's macOS does not know, the host records the client and
``PoolClient/pair(using:name:directory:timeout:)`` throws on the client. Change the host's name
and pair again with a new code.

### Revoking and forgetting

The local user revokes a client with ``PoolRequest/revoke(key:endLeases:)``. Name the client by its
short key or its full fingerprint. The daemon takes no name, because each Mac chooses its own name
and two Macs may choose the same one. If a short key matches two records, the request fails and
asks for the full key.

A revocation marks the record as blocked and keeps its other fields. The daemon then closes every
connection of the client. The client's waiting requests leave the queue, and its leases end. Only a
detached lease whose VM was ready runs on until it expires, unless `endLeases` is set. The client
cannot connect or pair again while its record stays blocked.

The local user lets a revoked client in again with ``PoolRequest/unblock(key:)``. The daemon clears
the block and keeps the record's name and priority ceiling. It also drops a block that it keeps in
memory. The client then connects with its key as before and needs no new code.

If the first save of the block fails, the daemon saves it once more after it closed the connections.
If that save fails too, the daemon reads the list again, because a save can fail after the rename
that puts the new list in place. When the client's record is blocked, the revocation succeeds. Such
a block may not survive a loss of power, because the file system may not have stored the rename yet.

When the list read again has no blocked record of the client or cannot be read, the daemon still
closes the client's connections and ends the same leases as a saved revocation. The request then
fails with the reason. The daemon keeps the block in memory and refuses the client until the daemon
restarts. Revoke the client again once the list can be saved. If a person deletes the client's
record from `clients.json` and the client pairs again with a new code, the daemon drops that block.

If the list cannot be read and a client with the key is connected or holds a lease, the daemon
closes the client's connections, ends the same leases, and keeps the block in memory. The request
fails with the reason. If no such client exists, the request fails with the read error and the
daemon blocks nothing. Revoke the client again once the list can be read.

If the list has no record of the key, the daemon still closes the connections of a client with
that key and ends the same leases. The request then fails, and the client can pair again with a new
code.

A paired client asks the host to forget it with ``PoolRequest/forget(endLeases:)``. If it holds
leases and `endLeases` is not set, the request fails. Otherwise the daemon first saves the list
without the record. It then ends the leases and closes every connection of the client. If the list
cannot be read, the request fails and the daemon changes nothing. If the save fails, the daemon
reads the list again, because a save can fail after the rename that puts the new list in place.
When the list no longer names the client, the daemon forgets the client. Otherwise the request
fails and the daemon changes nothing. The daemon refuses this request from a blocked client. A
blocked record therefore stays. After the host forgot the client, or when the host cannot be
reached, ``TrustedHost/remove(_:from:)`` removes the host from the client's list.

### Coordinators

A daemon that listens for paired Macs can act as the coordinator of other hosts. A host pairs with
the coordinator like a client, with a code from an invitation that sets `mayHost`. The host's
daemon then names the coordinator in ``PeerSettings/coordinator``. While the host listens, it
connects to the coordinator and sends ``PoolRequest/report(_:)`` every 10 seconds. The report holds
the address and port of each listener that listens, the slots, leases, and queued requests, and the
names of the offered sources. ``PoolReply/placed(_:)`` carries every address of the report,
because the coordinator cannot know which address a client reaches. The client tries the address
that it recorded for the host first, then the others in the order of ``PlacedHost/candidates``.

The host computes ``HostReport/available`` itself, so the coordinator keeps no rule about which
hosts may take leases. The coordinator keeps each host's last report in memory while the host's
connection stays open. Every client of the coordinator sees the reports in ``PoolSummary/hosts``.
After a restart of the coordinator, the hosts connect again and report within one interval.

A coordinator places a lease on a host with ``PoolReply/grant(_:)`` on the host's connection. The
host answers with ``PoolRequest/granted(ticket:)`` or ``PoolRequest/declined(ticket:reason:)``. An
accepted grant lasts 60 seconds and takes one of the host's available slots. Until then, the host
admits the Mac that the grant names without a record in its list of paired clients, and serves it
one lease of the granted source. The lease records the coordinator. The Mac may attach to it again
and reach its guest while the host's list of paired hosts names the coordinator.

When a paired Mac asks the coordinator for a source that a host reports, the coordinator keeps the
request in a queue of its own. It sends a grant to the host with the most available slots, and it
serves the request itself when it offers the source and has at least as many. After the host
accepts, the Mac gets ``PoolReply/placed(_:)``. The Mac then records the host with
``TrustedHost/introduce(_:by:in:)`` and sends the same request to the host.

The coordinator stores its queue in the state file. If the Mac's connection closes, or the
coordinator restarts, a request with a ``LeaseTerms/requestID`` keeps its place for 60 seconds of
the coordinator's awake time. The coordinator sends it no grant meanwhile. When the Mac sends the
same request again, the request moves to the new connection. A daemon also gives a request in its
own queue to a new connection of the same Mac that sends the same identifier.

### Supervisors

Each leased VM runs in its own supervisor process, which ``SupervisorLauncher`` starts in a
session of its own. A Virtualization VM ends with the process that created it, so the supervisor
keeps the VM alive while the daemon restarts. The supervisor reports a ``SupervisorStatus`` on its
own socket through a ``SupervisorServer`` and accepts a ``SupervisorCommand`` that stops the VM.
When its VM ends, it writes the ``MachineOutcome`` to an exit record before it exits.

A supervisor holds its lease's ``SupervisorLock`` from its start until its exit. The daemon treats
a supervisor as gone only once that lock is free. It waits for the lock before it boots the lease
again or deletes the clone, so an earlier supervisor's socket and exit record never mix with a
later one's.

A supervisor whose connection ends while it holds the lock gets reconnected. One that does not
answer, ignores a stop, or reports another protocol version gets a stop command, then `SIGTERM`,
and then `SIGKILL` as a ``SupervisorSignal``. A lease that was ending then deletes its clone, and
for any other lease the run counts as a failure under the restart policy.

A signal goes only to a process whose arguments, as the kernel holds them, run `supervise` for the
lease in the data directory. When the lock records a start time, the process must also have
started at that microsecond, so a reused process identifier never matches. When a check fails,
the daemon withholds the signal and logs the ``SupervisorMismatch``.

### Supervisor lock record

The supervisor writes a ``SupervisorLockRecord`` into its lock file right after it takes the lock
and before it opens its socket. The record is UTF-8 text in two lines, each ending in a line feed.
The first line is the process identifier in decimal. The second is the process's start time in
decimal microseconds since 1970, as `proc_pidinfo` reports it.

A record with only the first line comes from a build before the start time. The daemon reads its
start time as absent and identifies that supervisor by its arguments alone, so leases survive an
upgrade. A second line that is not a whole number or lacks its line feed is malformed, and the
daemon sends that supervisor no signal.

A build before the start time cannot read the two-line record. It falls back to the process
identifier that the pool state stores for the lease. A later format keeps the two lines and adds
any new line after them, which this build ignores.

### Lease lifetime

A lease's time to live starts when its VM is first ready, and a renewal sets the expiry to the time
to live after the renewal. A lease ends on release, on expiry, when its attached client
disconnects, or when its VM stops and the ``RestartPolicy`` does not boot it again. A detached
lease outlives its client once it is ready. The daemon then stops the VM, deletes the clone, and
grants the slot to the next request.

An attached lease of a paired Mac survives the loss of its connection for
``PoolPolicy/reattachGrace``. If no connection of that Mac attaches within that time, the lease
ends. The host counts only the time it stays awake. A new connection of the Mac may attach while
the host still serves the old one, because the Mac may have lost the old one first. The old
connection then receives a failure.

A VM that stops unexpectedly boots again from the same clone when its policy allows. The waits
between restarts double up to a limit, and ``PoolPolicy`` sets the number of restarts.

### Recovery

The daemon stores its leases in a JSON file in the data directory after every change and holds an
exclusive lock on the directory while it runs. A new daemon reads the file, reconnects to the
supervisors that still run, and treats a supervisor that ended meanwhile as a stopped VM. A
malformed file moves aside, and the daemon starts without leases. It then stops the supervisors
and deletes the clones that belong to no lease. A file in a format that this build does not read
keeps the daemon from starting, so the build that wrote it can still resume the leases. Clients
of attached leases get a grace period to reattach. ``LaunchAgent`` describes the launchd job that
starts the daemon at login and again after it exits.

The file is in format version 2, which stores each lease's owner. A version 1 file from an earlier
build loads with the local user as the owner of every lease. The first start of this build
rewrites the file in version 2 before any lease changes. An earlier build then refuses the file.

## Topics

### Daemon

- ``PoolDaemon``
- ``PoolPolicy``
- ``PoolDirectory``
- ``PeerSettings``
- ``AddressRange``
- ``LaunchAgent``

### Clients

- ``PoolClient``
- ``GuestStream``
- ``GuestAccess``
- ``PoolRequest``
- ``PoolReply``
- ``LeaseTerms``
- ``LeaseID``
- ``LeaseOwner``
- ``KeyFingerprint``
- ``PairingCode``
- ``PairedMac``
- ``TrustedClient``
- ``TrustedHost``
- ``RestartPolicy``
- ``LeasePhase``
- ``LeaseSummary``
- ``QueuedSummary``
- ``PoolSummary``
- ``ListenerSummary``
- ``ImageSummary``
- ``HostReport``
- ``HostAddress``
- ``HostSummary``
- ``HostGrant``
- ``PlacedHost``

### Supervisors

- ``SupervisorLauncher``
- ``SupervisorLaunch``
- ``SupervisorSignal``
- ``SupervisorMismatch``
- ``SupervisorLock``
- ``SupervisorLockRecord``
- ``RecordedStartTime``
- ``ProcessSupervisorLauncher``
- ``SupervisorServer``
- ``SupervisorStatus``
- ``SupervisorPhase``
- ``SupervisorCommand``
- ``MachineOutcome``

### Connections

- ``MessageChannel``
- ``ByteStream``
- ``SocketListener``

### Errors

- ``PoolError``
