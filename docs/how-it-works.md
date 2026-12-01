# How the stock Kindle auto-brightness works (and how alscurve changes it)

Reverse-engineered from `powerd` on a Kindle Paperwhite 12th gen Signature Edition,
firmware 5.20.1.0.2 (MediaTek, `opt3001` light sensor). Nothing here is documented by Amazon;
addresses refer to that exact `powerd` build.

## The pieces

| What | Where |
| --- | --- |
| Light sensor | `opt3001`, `/sys/bus/iio/devices/iio:device1/in_illuminance_input`, `/dev/als` |
| Daemon | `/usr/bin/powerd` (upstart job `powerd`) |
| Curve | `/var/local/system/cafl_als_conf.bin` (720 bytes) |
| Built-in default curve | inside `powerd`, file offset `0x4b280` |
| Manual level / auto flag / nightlight flag | `/var/local/system/fl_intensity` |
| Warmth config | `/var/local/system/cafl_config` |

Useful lipc properties of `com.lab126.powerd`:

| Property | Meaning |
| --- | --- |
| `flAuto` (rw) | auto-brightness on/off |
| `flIntensity` (rw) | frontlight level 0-24. Written while `flAuto=1`, it is *learned* (see below) |
| `alsLux` (r) | current ambient lux |
| `alsPrintBuckets` (r) | logs the bucket table to `/var/log/messages`: the active table when auto is on, the "user record" table when off |
| `alsResetBuckets` (w) | overwrites the active table with the built-in default (in memory; written back later) |
| `alsNightlightEn` (rw) | nightlight, see below |
| `currentAmberLevel` (rw) | warmth |

`setCAFLTable` is unrelated: CAFL is the colour-adjustable (warm) frontlight.

## The table

No header, little-endian `int32`, two tables of ten 36-byte records:

```c
struct als_bucket {
    int32_t lux_min;        /* inclusive */
    int32_t lux_max;        /* exclusive */
    int32_t f2_adjustable;  /* a neighbour's manual adjustment may change this bucket */
    int32_t f3_propagate;   /* a manual adjustment made in this bucket spreads to neighbours */
    int32_t unused[2];
    int32_t level;          /* frontlight level 0-24 */
    int32_t hyst_lo;        /* coming up from bucket i-1: lux must be >= hyst_lo */
    int32_t hyst_hi;        /* coming down from bucket i+1: lux must be <= hyst_hi */
};
struct cafl_als_conf {
    struct als_bucket active[10];    /* the curve */
    struct als_bucket user_rec[10];  /* last manual level per bucket; display only */
};
```

Stock curve (levels by bucket): `9 10 11 13 15 16 19 21 18 0` for the lux ranges
`0-15, 15-40, 40-70, 70-150, 150-300, 300-600, 600-900, 900-1500, 1500-4500, 4500+`.
The light gets brighter with the room up to 1500 lux and only turns off above 4500 lux.

What `powerd` does with it:

- **Load**: once, at start-up. The only check is that `read()` returns 720 bytes; otherwise both
  tables are filled with the built-in default. No magic, checksum or sanity check.
- **Bucket selection**: the first bucket with `lux_min <= lux < lux_max`. Moving to an adjacent
  bucket additionally needs the *target* bucket's hysteresis bound; a jump of two or more buckets
  is taken immediately. Buckets must cover `[0, INT_MAX)` without gaps: a lux value that matches
  no bucket indexes the table at -1.
- **Timing**: a new target must hold for 2 s (bucket index > 6) or 4 s before the light fades to it.
- **Lux source**: the sensor driver raises a uevent when the light changes (interrupt thresholds,
  no polling); `powerd` then reads the value with an ioctl on `/dev/als`.
- **Learning**: writing `flIntensity` while auto is on sets the current bucket's level. If that
  bucket has `f3` set, the change is propagated through neighbours that have `f2` set so that the
  curve stays **non-decreasing** with at most 4 levels between neighbours. This is why a stock
  Kindle can never be trained to be dimmer in brighter light. The two top buckets ship with both
  flags clear, which is what preserves the stock "18, then 0" tail.
- **Write-back**: when auto is switched off, when the frontlight is disabled (screen off), and on
  SIGTERM. Not on SIGKILL.
- **Nightlight** (`alsNightlightEn`): only in bucket 0, fades to about 75% of the bucket's level
  over roughly 30 minutes.

## What alscurve does

1. Builds a table from `curve.conf` with every `f2`/`f3` flag cleared. A manual adjustment then
   retunes only the bucket it was made in, so a falling curve survives.
2. Installs it in the only order that works, because of the write-back on SIGTERM:
   `stop powerd` → write the file → `start powerd`.

Two things a restarted `powerd` gets wrong, both handled by the script:

- If it starts with `flAuto=1`, it applies the ambient level *before* the frontlight is opened and
  the light stays off (`flIntensity` then fails with `lipcPropErrInternal`). So auto is switched
  off before the restart and back on afterwards; cycling `flAuto` 0 → 1 also recovers a dark light.
- It comes up with warmth 0 although `cafl_config` still holds the level (the framework normally
  re-applies it at boot). The script saves and restores `currentAmberLevel`.

A normal reboot needs neither: the file is simply read at start-up.

## Learning in alscurve

`powerd` keeps per-bucket corrections in memory and in the table file. `alscurve.sh learn` reads
them back (a bucket whose level differs from `curve.conf` was adjusted by hand), keeps those levels,
and moves uncorrected neighbours part-way: half the change one bucket away, a quarter two buckets
away. The daylight bucket never follows. The result is written to `curve.conf` and installed.

This step is explicit rather than automatic because installing a table restarts `powerd`, which
blinks the frontlight for a few seconds.

## KOReader

KOReader assumes nothing else changes the frontlight. With the stock auto-brightness on, that
leads to a stale level in its UI, and worse: on resume it re-asserts its cached state through
`flIntensity`, which `powerd` learns. If KOReader believes the light is off (for instance because
it was started in sunlight), every wake-up teaches level 0 to whatever bucket the device is in.
The plugin refreshes KOReader's cached state from `powerd` and skips the re-assertion while
`flAuto=1`.

KOReader 2026.07 does not mark the 12th gen Paperwhite as having a light sensor, so it never
touches `flAuto` itself.
