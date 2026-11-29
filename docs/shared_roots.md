# Proposed live updates and shared roots

Two processes can already open the same flat `Uint32Snapshot`. To publish
frequent edits to a large vector, we propose storing trie nodes in immutable
segments and publishing a small directory of named roots. This is a design
for a separate format and API. An application can keep using the flat format
when it wants to send a vector once.

## What a reader holds

A generation consists of an immutable **manifest** and the segments reachable
from its roots. The manifest records a format version, a store identity, a
monotonically increasing 64-bit generation, and a table of named, typed
roots. Each vector root gives its element count, tree height and node
reference. Two roots in one manifest form a consistent view of the same
commit. For example, a reader holding a manifest can use its `widths` and
`heights` roots together while the producer publishes their replacements.

A node reference is a segment ID and a byte offset from that segment's
start. Segment IDs are unique within a store and never recycled. Each segment
describes its format, identity, and logical byte length using fixed-width
little-endian integers. Vector leaves contain up to 32 uint32 values.
Internal nodes hold up to 32 child references, indexed by five bits of
the element index at each level. The first format supports explicitly
encoded uint32 values. Native Nim pointers, reference counts and allocation
headers stay private to each process.

Updating one element writes a leaf and one new node at each level on the
path to the root. Unchanged child references still point to their original
segments. A transaction batches its new nodes into one segment and can
replace several roots in the same manifest. It records the complete set of
reachable segments so that a reader can pin the entire generation at once.
An implementation can maintain per-node reachability information or compute
this set with a traversal before publishing.

## Publishing a generation

One writer owns the current manifest and serves a Unix-domain socket.
Clients can request the current roots and subscribe to later generations.
The writer serializes commits and subscription registration. The initial
reply to a subscriber includes a pinned current generation, and subsequent
notifications carry higher generation numbers. A slow subscriber may skip
intermediate generations and request the latest manifest.

1. A commit names its expected store, base generation, and request ID. The
   request ID combines a stable client identity with an increasing sequence
   number. Each client saves its request before sending it and waits for an
   outcome before sending another. After checking the store identity, the
   writer checks the request ID before checking the base generation. A replay
   of that client's latest committed request returns the generation where it
   committed. The writer rejects older request numbers and reuse of a
   committed request ID with a different edit or base. A stale-base response
   includes the current generation so the client can reread and submit a new
   request. A generation counter that would wrap ends that store identity.
2. The writer builds fresh segments and the entire manifest privately. It
   finishes all writes, releases writable mappings, and arranges immutable
   backing for their lifetimes. Participants receiving writable capabilities
   must be trusted to honor this contract. Where the OS supports sealing, the
   writer can enforce it before transfer.
3. Under the same writer lock, it installs the new manifest and records the
   request's outcome with it. This replacement is the publication point. A
   request captures either the previous manifest or its complete successor.
   The disk-backed variant completes its durability steps before publishing.
   Suspending or disconnecting a reader during a transfer cannot hold the
   writer lock.
4. The writer sends the manifest and the reachable segment descriptors using
   `SCM_RIGHTS`. Each framed transfer identifies the store, generation, and
   expected segment table. Descriptor batches must carry data bytes, stay
   within OS message limits, and bind each descriptor to its segment ID.
   Readers can deduplicate immutable segments they already hold by store and
   segment ID. [Unix-domain descriptor passing](https://man7.org/linux/man-pages/man7/unix.7.html)
5. The reader gathers the entire transfer privately and checks the format,
   identities, descriptor count and segment lengths. It checks node kinds,
   child counts, decreasing tree height, and offset-plus-size bounds before
   dereferencing each node. The protocol sets limits for segment count,
   transfer bytes and tree height before allocating. Only a complete,
   validated root handle becomes current in the receiving process. On a
   partial transfer or disconnect, it closes staged descriptors and keeps
   the previous handle. A reconnect requests the current manifest.

This publication point lives in the writer. Readers need only read-only
mappings and a message channel. No process polls a mutable mapped pointer
or depends on the ABI or lock-free behavior of Nim's process-local atomics.
A store started from scratch gets a fresh identity, so a restarted service
can distinguish an old generation number from one in its new store.

## Lifetimes, reclamation and crashes

Each local root handle owns references to **all** required segment mappings
or open descriptors until its last local copy is released. An old handle
therefore remains valid across updates and writer exit. The writer pins its
current manifest, retained historical generations and in-flight transfers.
It drops its own handles when none of these need a segment. After unlinking
or anonymous allocation, kernel descriptors and mappings pin the underlying
storage across processes. Reader exit drops its pins automatically. Closing
an individual descriptor preserves an existing mapping. [Mapping lifetimes](https://man7.org/linux/man-pages/man2/mmap.2.html)

A long-lived reader can retain old storage indefinitely. Bound the writer's
retained history and the number of segments per manifest. At the segment
limit, compact reachable nodes into a fresh segment and publish another
generation. Readers holding an older generation continue using its segment
IDs. The writer may reject new commits at a configured storage limit.

In the initial, memory-only service a writer crash stops subscriptions.
Existing readers retain their last complete handles. An unfinished commit
or an incomplete transfer never displaces a reader's current handle. A new
writer starts a fresh store, and clients explicitly accept its new identity.

For a disk-backed service, one writer holds a process-released lock for the
store directory. First sync finished segment files and their directory
entries. Next write and sync a complete temporary manifest. Include each
client's latest committed request number, the fingerprint of its base and
edit, and the resulting generation in the manifest. Carry these records
forward through later commits and compaction. Atomically rename the temporary
manifest over `CURRENT` on the same filesystem and sync that directory before
publishing or acknowledging the commit. The rename selects the new root, and
the directory sync establishes the durability boundary on supported
filesystems. If the directory sync fails after the rename, suspend commits
and outcome replies until recovery establishes which manifest is durable.
On restart, validate `CURRENT`, its request records and its referenced
segments before serving. Remove unreferenced temporary files and segments
after accounting for every retained manifest.

If the reply is lost, the client reconnects to the same store and looks up
the pending request ID. A matching record returns its committed generation
even if later commits changed the roots. A request number newer than the
client's recorded number, or an ID for a client with no record, has no
committed outcome. The client may retry the original request with the same
ID and base, or reread and submit a revised edit under a new ID if the base
has advanced. An older request number is rejected because the store retains
only the latest outcome per client.

## First implementation checks

Exercise two independently launched readers. Hold an old root through several
edits and compaction, check that its values stay stable, and verify that a new
reader sees both replacement roots together. Kill a reader during descriptor
transfer and a writer before and after root publication. Restart the durable
variant at each sync boundary and verify that every recovered manifest has
all of its segments. Drop the commit reply, commit another client's edit,
restart, and verify that replay returns the original generation without
applying the edit again. Check that a request interrupted before commit can
be retried and that changed content under the same ID is rejected. Include
malformed offsets, bounded transfer failures, and a long-lived reader at
the configured storage limit.
