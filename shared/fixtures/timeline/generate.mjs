// Writes the remo-timeline-*.sample.json files: five invented days around
// Tokyo Station. Nobody walked these routes. The numbers are random but seeded,
// so running it again gives the same files:
//
//   node shared/fixtures/timeline/generate.mjs
//
// Never replace the samples with an export from the app: it holds where someone
// lives and when they are out.
import { writeFileSync } from "node:fs";

const ORIGIN = { latitude: 35.6812, longitude: 139.7671 };
const METERS_PER_LATITUDE = 111_320;
const METERS_PER_LONGITUDE = METERS_PER_LATITUDE * Math.cos((ORIGIN.latitude * Math.PI) / 180);
const WALK = 1.3; // m/s

const HOME = [0, 0];
// Chosen so that the days cover as many rules of the timeline as possible.
const SEEDS = [17, 8, 54, 9, 7];

/** Collects one day. Positions are meters [north, east] of the invented home. */
function day(date, start, seed) {
  let state = seed;
  const random = () => {
    state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
  const noise = (meters) => (random() + random() + random() - 1.5) * meters;
  const events = [];
  let clock = Date.parse(`${date}T${start}+09:00`);
  let position = HOME;

  const coordinates = ([north, east]) => ({
    latitude: Number((ORIGIN.latitude + north / METERS_PER_LATITUDE).toFixed(6)),
    longitude: Number((ORIGIN.longitude + east / METERS_PER_LONGITUDE).toFixed(6)),
  });
  const push = (time, fields) => {
    const at = new Date(Math.round(time)).toISOString();
    events.push({ id: `${date}-${String(events.length + 1).padStart(4, "0")}`, startedAt: at, ...fields, updatedAt: at });
  };
  const fix = (at, accuracyMeters) =>
    push(clock, { ...coordinates(at), accuracyMeters, photoCount: 0, source: "location" });

  // How a phone measures: the error wanders slowly, and now and then a coarse
  // fix (Wi-Fi or a cell tower) lands well off with a large accuracy value.
  let drift = [0, 0];
  const measure = (at, { wander = 4, coarse = 0.06 } = {}) => {
    drift = drift.map((value) => value * 0.8 + noise(wander));
    if (random() < coarse) {
      const accuracy = Math.round(50 + random() ** 2 * 250);
      const angle = random() * 2 * Math.PI;
      const error = accuracy * (0.3 + random() * 0.8);
      return fix([at[0] + Math.sin(angle) * error, at[1] + Math.cos(angle) * error], accuracy);
    }
    return fix([at[0] + drift[0] + noise(3), at[1] + drift[1] + noise(3)], Math.round(5 + random() ** 3 * 35));
  };

  const self = {
    /** Stays at the current position, with a fix every `every` seconds. */
    stay(minutes, every, receiver) {
      const end = clock + minutes * 60_000;
      while (clock < end) {
        measure(position, receiver);
        clock += every * 1000 + noise(600);
      }
      clock = end;
      return self;
    },
    /** Stays, while Wi-Fi puts a `share` of the fixes at another spot `offset` away. */
    flicker(minutes, every, offset, share, accuracyMeters = 35) {
      const end = clock + minutes * 60_000;
      while (clock < end) {
        if (random() < share) fix([position[0] + offset[0] + noise(12), position[1] + offset[1] + noise(12)], accuracyMeters);
        else measure(position);
        clock += every * 1000 + noise(600);
      }
      clock = end;
      return self;
    },
    /** Walks through the points, with a fix every 10 seconds. `jumps` maps a fix to how far back (m) it lands. */
    walk(points, { speed = WALK, jumps = {}, receiver } = {}) {
      let step = 0;
      for (const target of points) {
        const from = position;
        const length = Math.hypot(target[0] - from[0], target[1] - from[1]);
        const unit = [(target[0] - from[0]) / length, (target[1] - from[1]) / length];
        for (let done = 0; done < length; done += speed * 10) {
          const along = done - (jumps[step] ?? 0);
          const at = [from[0] + unit[0] * along, from[1] + unit[1] * along];
          if (jumps[step]) fix(at, 12);
          else measure(at, receiver);
          clock += 10_000 + noise(600);
          step += 1;
        }
        position = target;
      }
      return self;
    },
    /** Walks `turns` times around a circle that starts at the current position. */
    circle(radius, turns) {
      const [north, east] = position;
      const points = [];
      for (let angle = 20; angle <= turns * 360; angle += 20) {
        const radians = (angle * Math.PI) / 180;
        points.push([north + radius * Math.sin(radians), east + radius * (1 - Math.cos(radians))]);
      }
      return self.walk(points);
    },
    /** One fix away from the current position, as a receiver reports a place it has left. */
    stray(offset, accuracyMeters, seconds = 10) {
      fix([position[0] + offset[0], position[1] + offset[1]], accuracyMeters);
      clock += seconds * 1000;
      return self;
    },
    /** Nothing is recorded while moving to `target`. */
    gap(minutes, target) {
      clock += minutes * 60_000;
      position = target;
      return self;
    },
    /** A photo taken `minutesAgo`, with the position in its EXIF data unless `at` is null. */
    photo(minutesAgo, photoCount, at = position, mediaType = "photo") {
      const exif = at && coordinates(at);
      push(clock - minutesAgo * 60_000, {
        ...(exif && { ...exif, originalLatitude: exif.latitude, originalLongitude: exif.longitude, locationSource: "exif" }),
        photoLocationAutoPlacementDisabled: false,
        mediaType,
        photoCount,
        source: "photo",
      });
      return self;
    },
    write() {
      events.sort((first, second) => first.startedAt.localeCompare(second.startedAt));
      const photos = events.filter((event) => event.source === "photo");
      const document = {
        schemaVersion: 1,
        exportedAt: `${date}T15:00:00.000Z`,
        range: { from: date, to: date },
        events,
        summary: { eventCount: events.length, photoRecordCount: photos.length, photoCount: photos.reduce((sum, event) => sum + event.photoCount, 0) },
      };
      writeFileSync(new URL(`remo-timeline-${date}.sample.json`, import.meta.url), `${JSON.stringify(document, null, 2)}\n`);
      console.log(date, events.length);
    },
  };
  return self;
}

// A quiet day at home: fixes scattered indoors, Wi-Fi flickering between two
// spots, a few hours with hardly any fix, and one short errand.
day("2026-09-01", "13:00:00", SEEDS[0])
  .stay(30, 60, { wander: 12, coarse: 0.2 })
  .flicker(35, 60, [150, 170], 0.35).stay(20, 60, { wander: 14, coarse: 0.15 })
  .stray([-260, 60], 40, 60).stray([90, -30], 20, 60).flicker(25, 45, [60, -90], 0.4, 20)
  .photo(5, 2)
  .walk([[40, 180], [-20, 320]]).stay(5.5, 150).photo(3, 1).walk([[40, 180]]).gap(4, [15, 90]).walk([HOME])
  .stay(30, 420).gap(40, HOME).stay(30, 290).flicker(40, 90, [-190, 110], 0.4)
  .stay(35, 420, { wander: 10 }).photo(30, 3, null).stray([310, 40], 25, 40).stay(40, 120, { wander: 12, coarse: 0.2 }).write();

// Eight hours without a record, and photos taken in between. The walk after it
// has all kinds of jumps: short ones back, a far one, coarse ones.
day("2026-10-01", "06:00:00", SEEDS[1])
  .stay(150, 60, { wander: 8, coarse: 0.12 }).photo(100, 2).photo(40, 3)
  .gap(480, [900, 1100]).photo(300, 4, [600, 500]).photo(200, 1, null)
  .stay(14, 20, { wander: 7, coarse: 0.12 })
  .walk([[1300, 1150], [1700, 1300]], { jumps: { 5: 38, 11: 75, 18: 260, 25: -70, 33: 110, 39: 34 }, receiver: { wander: 5, coarse: 0.12 } })
  .stay(12, 20, { wander: 7, coarse: 0.12 }).write();

// Walks with stale fixes that jump back along the path, short outings from home
// (one only around the corner) and a slow approach.
day("2026-10-02", "08:30:00", SEEDS[2])
  .stay(9, 15).walk([[180, 60], [290, 170]]).stay(14, 15, { wander: 6, coarse: 0.1 })
  .walk([[180, 60], HOME]).stay(7, 15).walk([[20, 135]]).stay(1.2, 10).walk([HOME]).stay(8, 15, { wander: 6, coarse: 0.1 })
  .walk([[-60, 300], [-260, 420], [-330, 130]], { jumps: { 18: 150, 19: 160, 30: 65, 41: 215 } }).stay(7, 15)
  .walk([[-420, 260], [-460, 520]], { jumps: { 9: 70, 14: 130, 22: 36 } }).photo(3, 1, null).stay(68, 30, { wander: 7, coarse: 0.1 })
  .walk([[-420, 260], [-200, 100], [-60, 20]], { jumps: { 22: 150, 23: 150, 31: 225 } }).walk([HOME], { speed: 0.5 }).photo(4, 3, null).stay(12, 15).write();

// A stop about 190 m from home that is not home, a short stop on a walk and
// small jumps back while walking.
day("2026-10-11", "12:30:00", SEEDS[3])
  .stay(25, 60, { wander: 6, coarse: 0.12 }).photo(12, 3)
  .walk([[130, -140]]).stay(13, 15).photo(8, 5).photo(4, 2, undefined, "video")
  .walk([[260, -60], [360, 20]], { jumps: { 9: 45 } }).stay(6, 15)
  .walk([[420, 160], [540, 260]], { jumps: { 8: 50, 15: 40 } }).stay(32, 30, { wander: 7, coarse: 0.1 }).photo(10, 1)
  .walk([[300, 280], [100, 120], HOME], { jumps: { 12: 45, 30: 50 } }).stay(12, 200).stay(18, 30).photo(15, 4, null).write();

// A walk with a lap around a small park, which is no stay, and fixes that jump
// back on the way after arriving home.
day("2026-10-13", "08:30:00", SEEDS[4])
  .stay(37, 30, { wander: 6, coarse: 0.1 })
  .walk([[300, 100], [640, 420]]).circle(66, 1.15)
  .walk([[400, 700], [-200, 760], [-420, 300], [-190, 20], HOME], { jumps: { 20: 60, 40: 45, 70: 90 } })
  .stay(2, 10).stray([-188, 15], 12).stray([-186, 18], 12)
  .stay(34, 20, { wander: 6, coarse: 0.1 }).write();
