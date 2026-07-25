// flockStorageDisk.js — present /srv as a disk in a bay.
//
// The problem
// -----------
// Protect's UI gates on DISK PRESENCE, not on capacity. With no drive in a bay it
// shows "Drive Not Found" on the Control Plane storage pane, and "Please insert a
// compatible storage disk to configure full settings" on every camera's settings
// tab. Recording itself is unaffected and works throughout — this is reporting.
//
// Since UniFi OS 4.1.11 that state comes from the gRPC ustate service backed by
// ustd. In a container ustd reports four EMPTY bays, because slot mapping comes
// from enclosure hardware (i2c ui-ese / ui-hdd-pwrctl) that no container has.
// Confirmed: ustd's udev rule already matches sd*[!0-9], so it already sees the
// host disk and still reports empty bays. No block device can fix this — not a
// loop device, not iSCSI. The bay is the gate, not the disk.
//
// Credit
// ------
// dciancu/unifi-protect-unvr-docker-arm64 solved this first, and their mock
// covers diskState with SLOT_STATE_PRESENT — the same approach taken here. Their
// repository carries no licence, so none of their code is reused; this is an
// independent implementation.
//
// Design
// ------
// DECORATES the real StorageAPIClient rather than replacing it. Only diskState,
// flashState and spaceState are rewritten; cacheSlotState, sDCardState and
// storageSettings pass straight through, so every other field keeps coming from
// the real implementation. Any error falls back to the unmodified message.
// spaceState only has a DATA space PREPENDED — a real one always wins.
//
// An earlier attempt REPLACED the client and hung the UI, because the message
// shape was inferred from protobuf setters rather than measured. These shapes are
// measured from the live stream (see guides/techniques.md, technique 1):
//
//     diskState  -> {"slotList":[{"index":1,"state":1}, ...x4]}
//     spaceState -> {"spaceList":[{"device":"overlay","state":2,"type":4,
//                     "info":{"filesystem":{"mountPoint":"/","totalBytes":<number>,
//                     "usedBytes":<number>,"systemReservedBytes":<number>}},
//                     "stats":{"io":{...}}}]}
//
// Note bytes are NUMBERS, not strings, and `info` wraps `filesystem`.
//
// Enum values read from the generated protobuf — do not guess these:
//     SlotState            UNSPECIFIED 0  EMPTY_SLOT 1  PROBING 2  PRESENT 3  BROKEN 4
//     DeviceHealthStatus   UNSPECIFIED 0  HEALTHY 1  AT_RISK 2  BROKEN 3
//     DiskAssignmentState  UNSPECIFIED 0  UNASSIGNED 1  DIRTY 2  ASSIGNED 3
//     DiskRaidState        ACTIVE 2
//     SpaceType            UNSPECIFIED 0  DATA 1  SWAP 3  ROOT 4   (there is no PRIMARY)

import { StorageAPIClient as RealClient }
  from '@ubnt/unifi-protobufs/unifi/firmware/storage/v2/api_grpc_pb.js';
import { execFileSync } from 'child_process';

const SLOT_PRESENT = 3;          // SlotState.PRESENT
const HEALTH_HEALTHY = 1;        // DeviceHealthStatus.HEALTHY
const ASSIGN_ASSIGNED = 3;       // DiskAssignmentState.ASSIGNED
const RAID_ACTIVE = 2;           // DiskRaidState.ACTIVE
const DISK_TYPE_HDD = 1;         // DiskType.HDD
const SPACE_TYPE_DATA = 1;       // SpaceType.DATA  (there is no PRIMARY)
const SPACE_STATE_HEALTHY = 2;   // SpaceState.HEALTHY

const IO_ZERO = {
  readOperationsPerSecond: 0,
  readSpeedKilobytesPerSecond: 0,
  writeOperationsPerSecond: 0,
  writeSpeedKilobytesPerSecond: 0,
  accumulativeReadKilobytes: 0,
  accumulativeWriteKilobytes: 0
};

function srvBytes() {
  try {
    const out = execFileSync('df', ['-B1', '--output=size,used', '/srv'], { encoding: 'utf8' });
    const [size, used] = out.trim().split('\n').pop().trim().split(/\s+/).map(Number);
    return Number.isFinite(size) && size > 0 ? { size, used } : null;
  } catch { return null; }
}

function fakeDisk(sizeBytes) {
  // Nesting matters and was measured, not guessed:
  //   Disk.identifier is a DeviceIdentifier and has ONLY `byId`.
  //   model/serial/firmware/sizeBytes/type live in Disk.info.smartInfo.
  //   rpm lives in Disk.info.smartInfo.hdd, temperature in Disk.info.smartAttr.
  // Putting them on `identifier` (an earlier attempt) left Size/RPM/Model blank
  // and the drive counted as neither HDD nor SSD.
  return {
    device: 'srv',
    status: HEALTH_HEALTHY,
    identifier: { byId: 'flock-srv-0001' },
    info: {
      assignmentState: ASSIGN_ASSIGNED,
      raidState: RAID_ACTIVE,
      smartInfo: {
        model: 'flock virtual disk',
        serial: 'FLOCK-SRV-0001',
        firmware: '1.0',
        sizeBytes,
        type: DISK_TYPE_HDD,      // makes it count as 1 HDD rather than neither
        hdd: { rpm: 7200 }
      },
      smartAttr: { temperatureCelsius: 30 },
      riskReasonsList: [],
      incompatibleReasonsList: [],
      notSupportedReasonsList: []
    },
    stats: { io: IO_ZERO }
  };
}

// A SPACE_TYPE_DATA space for /srv. Without one the UI reports "Storage Not
// Initialized" even with a healthy bay, because initialisation is judged by the
// presence of usable data storage rather than by a flag. Shape measured from the
// live spaceState stream: `info` wraps `filesystem`, and bytes are NUMBERS.
function dataSpace(srv) {
  return {
    device: 'srv',
    state: SPACE_STATE_HEALTHY,
    type: SPACE_TYPE_DATA,
    info: {
      filesystem: {
        uuid: '',
        type: 3,
        mountPoint: '/srv',
        mountStatus: 1,
        totalBytes: srv.size,
        usedBytes: srv.used,
        systemReservedBytes: 0
      },
      raidList: [],
      issuesList: []
    },
    stats: { io: IO_ZERO }
  };
}

function withDataSpace(obj) {
  const srv = srvBytes();
  if (!srv || !obj || !Array.isArray(obj.spaceList)) return obj;
  if (obj.spaceList.some(s => s && s.type === SPACE_TYPE_DATA)) return obj;  // real one wins
  return { ...obj, spaceList: [dataSpace(srv), ...obj.spaceList] };
}

// Populate the first bay, leave the remaining bays genuinely empty.
function withDiskInFirstBay(obj) {
  const srv = srvBytes();
  if (!srv || !obj || !Array.isArray(obj.slotList) || obj.slotList.length === 0) return obj;
  const slotList = obj.slotList.map((s, i) =>
    i === 0 ? { index: s.index ?? 1, state: SLOT_PRESENT, disk: fakeDisk(srv.size) } : s
  );
  return { ...obj, slotList };
}

const REWRITE = { diskState: withDiskInFirstBay, flashState: withDiskInFirstBay, spaceState: withDataSpace };

export function StorageAPIClient(...args) {
  const real = new RealClient(...args);
  return new Proxy(real, {
    get(target, prop) {
      const v = target[prop];
      if (typeof v !== 'function') return v;
      const bound = v.bind(target);
      const transform = REWRITE[prop];
      if (!transform) return bound;
      return (...callArgs) => {
        const stream = bound(...callArgs);
        // Wrap emit rather than re-emitting on a new object, so ordering,
        // back-pressure and every other event behave exactly as before.
        const origEmit = stream.emit.bind(stream);
        stream.emit = (event, ...rest) => {
          if (event !== 'data') return origEmit(event, ...rest);
          const msg = rest[0];
          try {
            const patched = transform(msg.toObject());
            return origEmit('data', { toObject: () => patched });
          } catch {
            return origEmit('data', msg);
          }
        };
        return stream;
      };
    }
  });
}

export default { StorageAPIClient };
