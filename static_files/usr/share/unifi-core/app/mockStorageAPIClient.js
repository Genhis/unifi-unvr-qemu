// mockStorageAPIClient.js — stand in for unifi-core's gRPC storage client.
//
// Why this exists
// ---------------
// Since UniFi OS 4.1.11 storage moved to a gRPC service (`ustate`, from the
// ustate-exporter package) which is backed by `ustd`. In a container `ustd` runs
// but finds four EMPTY BAYS, because slot mapping comes from enclosure hardware
// (i2c ui-ese / ui-hdd-pwrctl) that no container has. Protect therefore sees no
// SPACE_TYPE_DATA space, reports storage as unconfigured, and gates recording.
//
// This replaces the client with one that reports the truth about /srv, which is
// where the container's storage is actually mounted.
//
// Credit: the approach — swapping unifi-core's StorageAPIClient for a mock — is
// dciancu's, from unifi-protect-unvr-docker-arm64, which solved this first.
// This is an independent implementation: their repository carries no licence, so
// their code is not reused here.
//
// Interface notes (unifi-core 5.1.117, storage/v2)
// ------------------------------------------------
// unifi-core opens five server-streaming calls, plus sDCardState when
// storage.hasSDCard is set:
//     spaceState  diskState  flashState  cacheSlotState  storageSettings
// Each returns a stream; it attaches 'data' and 'error' and the only thing it
// ever does with a message is call .toObject(). So a duck-typed message is
// sufficient and avoids depending on protobuf class layout.
//
// Enum values read from the real api_pb.js — do not guess these:
//     SpaceType   UNSPECIFIED 0  DATA 1  SWAP 3  ROOT 4
//     SpaceState  UNSPECIFIED 0  REMOVED 1  HEALTHY 2  AT_RISK 3  READ_ONLY 4
//                 FAILED 5  ERASING 6  FORMATTING 7  SCANNING 8  MERGED 9
// NOTE there is no SPACE_TYPE_PRIMARY. "primary" was the vocabulary of the older
// CLI-based ustorage; the v2 API calls the recording space DATA.

import { EventEmitter } from 'events';
import { execFileSync } from 'child_process';

const SPACE_TYPE = { UNSPECIFIED: 0, DATA: 1, SWAP: 3, ROOT: 4 };
const SPACE_STATE = { HEALTHY: 2 };

// df on a path, in bytes. Returns null rather than guessing if it fails.
function dfBytes(path) {
  try {
    const out = execFileSync('df', ['-B1', '--output=size,used,avail', path], { encoding: 'utf8' });
    const line = out.trim().split('\n').pop().trim().split(/\s+/);
    const [size, used, avail] = line.map(n => parseInt(n, 10));
    if ([size, used, avail].some(n => !Number.isFinite(n))) return null;
    return { size, used, avail };
  } catch {
    return null;
  }
}

function spaceList() {
  const spaces = [];

  // The recording space. This is the one whose absence gates recording.
  const srv = dfBytes('/srv');
  if (srv) {
    spaces.push({
      device: 'srv',
      type: SPACE_TYPE.DATA,
      state: SPACE_STATE.HEALTHY,
      filesystem: {
        type: 0,
        totalBytes: String(srv.size),
        usedBytes: String(srv.used),
        systemReservedBytes: '0'
      },
      raidList: [],
      issuesList: []
    });
  }

  // Root, reported for completeness; ustate reports this one unaided.
  const root = dfBytes('/');
  if (root) {
    spaces.push({
      device: 'root',
      type: SPACE_TYPE.ROOT,
      state: SPACE_STATE.HEALTHY,
      filesystem: {
        type: 0,
        totalBytes: String(root.size),
        usedBytes: String(root.used),
        systemReservedBytes: '0'
      },
      raidList: [],
      issuesList: []
    });
  }

  return spaces;
}

// A stream that emits one message, then stays open. unifi-core's reconnect
// wrapper resolves on the first 'data' and keeps the handle, so ending the
// stream would send it into a reconnect loop.
class MockStream extends EventEmitter {
  constructor(payload) {
    super();
    this.cancelled = false;
    setImmediate(() => {
      if (!this.cancelled) this.emit('data', { toObject: () => payload });
    });
  }
  cancel() { this.cancelled = true; }
  destroy() { this.cancelled = true; }
}

export class StorageAPIClient {
  // Signature kept for compatibility; nothing is dialled.
  constructor(_address, _credentials) {}

  spaceState()      { return new MockStream({ spaceList: spaceList() }); }
  diskState()       { return new MockStream({ slotList: [] }); }
  flashState()      { return new MockStream({ slotList: [] }); }
  cacheSlotState()  { return new MockStream({ slotList: [] }); }
  sDCardState()     { return new MockStream({ slotList: [] }); }
  storageSettings() { return new MockStream({ setting: null }); }

  close() {}
  waitForReady(_deadline, cb) { if (typeof cb === 'function') setImmediate(() => cb(null)); }
}

export default { StorageAPIClient };
