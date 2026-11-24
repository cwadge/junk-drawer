# Transcode Monster

A universal video transcoding script with intelligent automatic detection for series and movies. Designed for archiving DVD and Blu-ray collections with optimal quality and minimal manual intervention.

## Design Goals
- "Do the right thing" 90% of the time
    * The majority of use cases, the user should be able to simply point the script at a directory containing source media
- Simple workflow
    * Transcoding entire multi-disc series so you can stream them on your home media devices shouldn't involve hand tailoring your encoder for each of 100+ files
- High-quality results
    * The default product should be compressed but otherwise archival-grade, with transparent video, pass-through of primary audio for use with home theater / audio receivers, and transparent secondary & tertiary audio tracks

## Features

- **Automatic detection**: Series vs movies, interlacing, telecine (3:2 pulldown), crop borders
- **HDR support**: Detects and preserves HDR10, HLG, and BT.2020 content automatically
- **Bulk movie processing**: Process multiple movies in one directory without manual intervention
- **Hybrid encoding**: Stays on hardware (VAAPI) for speed and only falls back to software (x265) when the hardware genuinely can't handle the source
- **Smart deinterlacing**: Detects interlacing and telecine, then inverse-telecines film and deinterlaces true video, handling discs that mix the two in a single title
- **Verified telecine detection**: Confirms 3:2 pulldown at any resolution by trial-matching the cadence at both field orders, and recognizes film whose cadence is too broken to decimate so it keeps its native rate instead of being resampled into judder
- **Measured field order**: Resolves top/bottom field order by measurement — for deinterlacing, by deinterlacing both ways and keeping whichever leaves less combing; for inverse telecine, by field matching both ways — overriding container tags where they disagree; sources with no consistent field order are detected and held to frame-rate output
- **Automatic filter selection**: Profiles each source and picks the deinterlacer that suits it, falling back gracefully when a filter or its weights are unavailable
- **Color space handling**: Preserves HDR, converts legacy formats (BT.601 for SD, BT.709 for HD), and tags untagged sources with the correct standard so players don't guess
- **Multi-episode files**: Automatically splits by chapters for disc rips with multiple episodes
- **Audio/subtitle management**: Language filtering, format conversion, disposition handling
- **Copy-only (remux) mode**: Restructure track selection, dispositions, and naming without re-encoding, for sources that are already well-encoded but badly mastered or named
- **Safe for unattended runs**: Atomic `.part` outputs, a one-shot software retry when a hardware encode fails, a non-zero exit status on any failure (including finding nothing to do), and refusal to write into the tree being scanned
- **Configurable**: Config file + CLI arguments for full control

## Dependencies
- `bash` - The script is written in bash for simplicity, and we use its built-in error handling (bash 4.3+)
- `awk` - Any POSIX awk (mawk, Debian's default, is fine), for parsing ffprobe output
- `bc` - For doing advanced things like automatically calculating whether or not a series is broken up by chapter or by file
- `ffmpeg` - The latest version available to you, e.g. with a rolling distro like `arch` or utilizing the [deb-multimedia](https://www.deb-multimedia.org/) repository for Debian.
- `VA-API`_(optional)_ -  Use your GPU to give you a massive encoding speedup (usually available through packages like `mesa-va-drivers` or `va-driver-all`). `vainfo` (package `vainfo`) is needed for automatic encoder selection; without it, auto mode encodes in software
- Adequate permissions - The user you're leveraging for transcoding needs the correct privileges. Typically this means membership in the `video` or `render` group.

## Quick Start

### Basic Usage

Transcode a TV series:
```bash
transcode-monster.sh "/path/to/rips/Firefly/" "/path/to/output/Firefly/"
```

Transcode a movie:
```bash
transcode-monster.sh -t movie -n "Dune" -y 1984 "/path/to/rips/dune/" "/path/to/output/"
```

Process multiple movies:
```bash
transcode-monster.sh --bulk-movies "/path/to/movies/rips/" "/path/to/output/"
```

Overwrite existing files:
```bash
transcode-monster.sh -o "/path/to/source/" "/path/to/output/"
```

Name the output directory explicitly (every positional argument is then a source):
```bash
transcode-monster.sh -O "/path/to/output/Firefly/" /path/to/rips/Firefly/S1D*
```

### Source and Output Arguments

Without `-O`, the output directory is worked out from the positional arguments:

- **Two arguments**: the second is the output directory, unless it is an existing
  file (`ep1.mkv ep2.mkv` is two sources).
- **Three or more** (typically an unquoted glob): the last is the output only when
  it is an existing directory and everything before it is a file, so
  `/rips/ep_*.mkv /out` works.
- **Anything else is refused** as ambiguous. A glob of *directories*
  (`/rips/Show/S1D*`) used to have its last disc silently taken as the output
  directory; now the script asks for `-O`.

`-O`/`--output-dir` removes the guesswork, and `--` ends option parsing for source
paths that begin with `-`. The default output directory is `~/Videos` (or
`OUTPUT_DIR` in the config).

Two guards protect sources. In directory mode the output may not be the source
directory or anywhere inside it: a rerun rescans the source, and finished
`Show - S01E01.mkv` files parse as real episodes. In any mode, an output whose path
is the same as the file it is made from is skipped rather than written over it.

### Installation

```bash
# Copy to your PATH
sudo cp transcode-monster.sh /usr/local/bin/
sudo chmod +x /usr/local/bin/transcode-monster.sh

# Verify installation
transcode-monster.sh --version
```

### Configuration

Create `~/.config/transcode-monster.conf` for persistent settings. Here is my own config for reference:

```bash
# Max bframes for compression (default 0). Playback even works great on Raspberry Pi4
# NOTE: Has no effect on hevc_vaapi with AMD GPUs, since B-frames are
# unsupported in AMD HEVC hardware encoding across all VCN generations.
# Takes effect on files that go to libx265 (software encoding or fallback).
BFRAMES="4"
# Prefer the source media's native language over dubs in our default language.
PREFER_ORIGINAL="true"
```

`VIDEO_CODEC` is left at its default, `auto`. That stays on hardware wherever
`vainfo` confirms the GPU can encode the source, and retries any file whose
hardware encode fails in software. Auto mode needs `vainfo` to see the device: if
it can't, every file goes to software and the run starts with a note saying so.
Check with:

```bash
vainfo --display drm --device /dev/dri/renderD128 | grep -E 'HEVCMain10\s*:\s*VAEntrypointEncSlice'
```

## Common Use Cases

### UHD / HDR Content

HDR content is automatically detected and preserved:

```bash
# HDR10, HLG, and BT.2020 are automatically detected
transcode-monster.sh "/path/to/UHD/Ghost in the Shell/" "/output/"

# Force HDR preservation if needed
transcode-monster.sh --colorspace hdr "/path/to/source/" "/output/"
```

**Important: Dolby Vision Limitation**

Dolby Vision **cannot be preserved** during transcoding. When re-encoding DV content:
- The script will warn you that DV will be stripped
- Only the HDR10 base layer is preserved
- Colors may appear washed out compared to the original

If you have Dolby Vision-capable playback (Apple TV 4K, LG OLED, etc.), keep the
original video stream. [`--copy-only`](#copy-only-remux-mode) restructures the
container — track selection, language filtering, subtitle dispositions, chapters
and naming — without re-encoding, so the Dolby Vision layer survives intact:

```bash
transcode-monster.sh -t movie -n "Blade Runner 2049" --copy-only "/rips/br2049.mkv" "/output/"
```

**HDR on the software path:** `--codec libx265` (or a software retry) carries HDR
through as well as VAAPI does: BT.2020/PQ/HLG tags come from the source, and HDR10
sources also get their mastering-display and content-light-level metadata passed
to x265. Earlier versions hardcoded BT.709 tags into the x265 parameters, which
labelled software-encoded HDR as SDR.

### Bulk Movie Processing

Process multiple movies in one directory:

```bash
# Process all movies in a directory
transcode-monster.sh --bulk-movies "/path/to/movies/rips/" "/output/"

# Example: Star Wars collection
transcode-monster.sh --bulk-movies "/path/to/Star Wars/Laserdisc/" "/output/Movies/"
# Outputs: Star Wars Episode 1 - The Phantom Menace.mkv, etc.
```

### Blu-ray Folders (BDMV)

Pointing the script at a disc folder with a `BDMV/STREAM` structure collects every
m2ts title of at least `BD_MIN_DURATION` (15 minutes). If one title clearly
dominates (an hour or more, and at least twice the next-longest), the disc is
treated as a film and that title is encoded, named after the disc folder.
Otherwise it is treated as a disc of episodes. `-t movie` and `-t series` override
the guess.

Films authored with seamless branching are spread across several m2ts files and
stitched together by a playlist; encoding the m2ts files individually gives you
fragments. Rip those with MakeMKV instead.

### Anime / Foreign Content

Prefer original audio with English subtitles:

```bash
transcode-monster.sh --original-lang jpn "/path/to/Cowboy Bebop/" "/output/"
```

Telecined anime (especially OVAs that mix telecined film with true interlaced
video/effects) is inverse-telecined automatically; the default `adaptive`
`--ivtc-mode` keeps those video sections smooth. If a disc shows stray combing or
fights detection, see [Telecine Detection Issues](#telecine-detection-issues).

### Difficult Interlaced Sources

Filter selection is automatic, but two cases are worth overriding by hand.

Grainy, heavily compressed or artifact-ridden sources do better on bwdif, which
softens noise rather than sharpening it into detail:

```bash
transcode-monster.sh --deinterlacer bwdif "/path/to/broadcast-tape/" "/output/"
```

Clean animation with frequent pans or vertical scrolls does better on nnedi,
which reconstructs near-horizontal edges without the stair-stepping that reads as
crawl during a scroll:

```bash
transcode-monster.sh --deinterlacer nnedi "/path/to/The Maxx/" "/output/"
```

### Mostly Progressive Sources

Some transfers are progressive apart from a title sequence, an optical effect or
a video-sourced insert — the script reports a low interlaced percentage and warns
that the source is mostly progressive. Deinterlacing every frame of such a file
softens the majority that never needed it, so restrict the filter to the frames
that do:

```bash
transcode-monster.sh --adaptive-deinterlace "/path/to/movie.mkv" "/output/"
```

Check the result before committing a batch — see
[Deinterlacing Scope](#deinterlacing-scope---adaptive-deinterlace).

### Custom Quality

Adjust quality for different use cases:

```bash
# High quality archival (larger files)
transcode-monster.sh -q 18 "/path/to/source/" "/output/"

# Space-conscious (smaller files)
transcode-monster.sh -q 24 "/path/to/source/" "/output/"
```

### Target Bitrate

Constant quality (`-q`) is the right default for an archive: every title gets the
same quality, and the bitrate follows the content. When you already know the rate
a particular title needs, from earlier experiments say, `--bitrate` targets an
average instead (it overrides `-q`):

```bash
transcode-monster.sh -t movie --bitrate 8M "/path/to/No Country For Old Men (2007)/" "/output/"
```

- **libx265** runs **two passes**. Pass 1 analyses the whole encode, and pass 2
  spends the budget where the analysis says it's needed, so the average is both
  accurate and well distributed. It takes roughly 1.5–2× the time of one pass.
  The statistics files sit beside the output while it encodes and are removed
  afterwards (or on interrupt). The cutree file can run to gigabytes on a feature
  film, which is why they don't go in `/tmp`.
- **hevc_vaapi** has no two-pass mode, so it uses **single-pass VBR** with peaks up
  to twice the target. Over a feature-length encode the average lands close, but
  bits can't be moved from easy scenes to hard ones the way two-pass or constant
  quality does. On hardware, a hand-tuned `-q` is usually the better way to land
  near a known-good rate.

### Target File Size

For a copy that has to fit somewhere, such as a thumbdrive for distribution,
`--target-size` makes the whole output file fit a size (movie mode only):

```bash
transcode-monster.sh -t movie --codec libx265 --target-size 7.5G "/path/to/film/" "/media/usb/"
```

Sizes are binary with `K/M/G/T` (`7.5G` = 7.5 GiB, as `ls -h` and `df -h` show)
and decimal with `KB/MB/GB/TB` (`4GB` = 4,000,000,000 bytes, as drives are
labelled).

Everything except the video is predicted from the source: copied tracks from the
per-track byte counts MakeMKV and mkvmerge write (exact), re-encoded audio from its
bitrate, and FLAC-converted PCM from the PCM size (an upper bound). The video gets
what's left, less a 1.5% margin for container overhead and rate-control error,
and is encoded as with `--bitrate`. After the encode the script reports the actual
size against the target.

- **libx265** (two-pass) is the reliable way to hit the size.
- **hevc_vaapi** is allowed but **best effort**: hardware rate control may land
  over or under, and the script says so before and after the encode.
- A copied track with no size metadata (common in MKVs written by ffmpeg rather
  than MakeMKV) can't be predicted, so the run stops and suggests `--bitrate`.
- Not available in series mode, with `--copy-only`, or together with `--bitrate`.

For a distribution copy, also consider `AUDIO_COPY_FIRST=false`: a copied TrueHD
or DTS-HD primary track can take several GB of the budget, and the device the
drive ends up in may not play it.

Adaptive inverse telecine outputs variable frame rate, while rate control budgets
bits per frame at the nominal 29.97 fps, so a plain target would come out about
20% low. Two-pass corrects this exactly from pass 1's frame count. On hardware the
target is scaled by 5:4, which is exact for pure film and runs a little high on a
mixed film/video source.

### Dry Run

Preview what will be processed without encoding:

```bash
transcode-monster.sh -d "/path/to/source/" "/output/"
```

### Copy-Only (Remux) Mode

When the source is already encoded the way you want it but is badly mastered or
named, `--copy-only` (also available as `--remux`) keeps the video and audio
streams byte-for-byte and only restructures the container: it selects the right
audio and subtitle tracks, filters by language, sets the default video, audio,
and subtitle track flags, maps chapters, and names the output exactly as a
normal run would.

```bash
# Remux a badly-named series into clean Show - S01E01.mkv files, no re-encode
transcode-monster.sh -t series -n "Darkwing Duck" --copy-only "/rips/darkwing/" "/output/"

# Fix track selection/dispositions on a single film without touching quality
transcode-monster.sh -t movie -n "Revolver" --copy-only "/rips/revolver.mkv" "/output/"
```

Because nothing is re-encoded, this runs at copy speed and is lossless. All the
video-analysis steps (crop, interlacing, telecine, bit-depth, encoder choice)
are skipped. Audio is copied as-is; a track is only converted when it genuinely
cannot be muxed verbatim (for example `pcm_bluray`, which is remapped losslessly
to FLAC). Subtitle text formats that the target container can't carry directly
are converted losslessly, the same as in encode mode. Note that chapter-based
episode splitting in copy mode cuts on the nearest keyframe rather than the exact
frame, since the video isn't being re-encoded.

## Understanding Automatic Detection

### Interlacing Detection

The script samples 500 frames at each of four points (20/40/60/80%) and applies a
deinterlacer when more than 5% of sampled frames show interlacing. The same decode
feeds telecine detection and the deinterlacer's motion profile: a standard and a
high-sensitivity `idet` run in series on each sample, so the three decisions cost
one pass instead of three. The analysis runs once per source file and is reused
for every chapter-split episode of that file and for a software retry. The threshold is low so that partly
interlaced sources — progressive film with interlaced titles or optical effects,
for instance — are still handled.

**Field order** is resolved by measurement rather than by metadata. Sample points
are deinterlaced at both field orders and scored on how much combing each leaves;
the order leaving less is the correct one. Container tags and `idet`'s TFF/BFF
vote are both unreliable here — a mislabelled tag is common on DVD, and some
masters carry a single tag while their actual field order varies by segment.

Three outcomes:

- **Consistent** — one order wins across sample points. It is used for
  deinterlacing, overriding the container tag if they differ. (Field matching for
  inverse telecine measures its own order; see below.)
- **Inconsistent** — the winner changes between sample points, so the source has
  no single field order. The majority order is used and output is forced to
  frame rate.
- **Unverifiable** — too few sample points separate the two orders meaningfully.
  The container tag is used and output is forced to frame rate.

Frame rate is forced in the latter two cases, and also when `--force-deinterlace`
is used and the order can't be verified — a forced source is usually tagged
progressive, so its tag says nothing about order. An unverified field order costs
only some vertical softness at frame rate, but at field rate it emits each frame's
two fields in reversed temporal order, and motion repeatedly advances and snaps
back.

### Telecine Detection (3:2 Pulldown)

Telecine is checked at **every resolution**, since HD broadcast and disc masters
carry 3:2 pulldown as often as SD ones do. Detection samples the cadence at four
points (20%, 40%, 60%, 80% through the file), because cadence frequently varies
across a disc and any single sample can land on a static scene that shows no
cadence at all. Detection favors the 29.97/23.976 rate family that 3:2 pulldown
comes from, so PAL and native-progressive film aren't dragged through an inverse
telecine they don't need (`--scan-ivtc` overrides the rate prior).

Sources are sorted into three classes:

- **Telecine** — either a strong repeated-field cadence, which is the direct
  signature of 3:2 pulldown, or a trial fieldmatch that collapses the combing
  almost entirely. These are inverse-telecined: the original progressive frames
  are reconstructed and the pulldown duplicates dropped.
- **Film-interlaced** — a trial fieldmatch collapses most of the combing but
  leaves a modest residual. The fields still pair up into whole frames, so the
  source is film, but its 3:2 cadence is too broken to decimate safely. This is
  typical of anime OVA reissues that mix film blocks, true video blocks and
  soft-telecine pockets in a single master. These keep their original frame rate
  and are only deinterlaced, since resampling them to any one rate judders
  whichever part of the file doesn't match it.
- **Not telecine** — the combing survives the trial fieldmatch, meaning the two
  fields of a frame are genuinely different instants. Handled as true interlaced
  video.

The trial fieldmatch is what separates telecined film from interlaced video.
Film inverts cleanly because its fields were split from whole frames and can be
paired back up; interlaced video has no clean pairing to recover, so its combing
survives the attempt.

**Field-matching order is measured, not read from the container.** Every trial
runs at both field orders in one decode and keeps whichever reconstructs better.
That order is used by the real fieldmatch and its cleanup deinterlacer (the
container tag only breaks ties). Matching at the wrong order fails to pair fields,
which leaves the residual combing high, so a telecined DVD with a mislabelled field
order used to be misread as true video and bobbed to 60p. Sources with a strong
cadence, and `--force-ivtc`, get a quick two-point order check.

When telecine is confirmed, the script inverse-telecines on the CPU
(`fieldmatch` → `yadif` cleanup of the frames fieldmatch can't match → frame
decimation), then hands the progressive result to the encoder.

**Dropping the duplicates — `--ivtc-mode`:** after field matching, the pulldown
duplicate frames have to go. Two strategies:

- `adaptive` (default): `mpdecimate` + variable frame rate. Drops only true
  duplicates, so cleanly-telecined film lands at 23.976 while interlaced
  video/effects stretches (common in anime OVAs) keep their unique frames at
  ~29.97 — no judder on mixed-cadence sources. The decimator is capped at one drop
  in five (`max=-5`), the 3:2 duplicate spacing. Uncapped, it drops every frame
  that differs only slightly from the last kept one, so slow fades and slow pans
  were decimated into visible steps (a 300-frame slow fade kept 19 frames uncapped
  and 240 capped).
- `fixed`: classic `decimate` + 23.976 CFR. An exact 1-in-5 drop, best for
  uniformly-telecined film and for players that require a constant frame rate,
  but it judders on mixed-cadence material. It also makes residual combing in the
  video sections less visible, since every frame is shown for the same duration
  instead of lingering under VFR — useful on a mixed disc that shows stray
  combing.

**Match thoroughness — `--fieldmatch-mode`:** `pc_n` (default) is the standard
matcher. `pcn_ub` additionally tries the previous-field combinations — the most
exhaustive search, which can reconstruct more frames across cadence breaks on
difficult anime, at a slightly higher risk of a bad match. Leave it on `pc_n`
unless a specific source fights the default.

Override if needed:
```bash
# Scan for telecine even when the rate prior would skip it
transcode-monster.sh --scan-ivtc "/path/to/source/"

# Inverse telecine unconditionally, skipping detection entirely
transcode-monster.sh --force-ivtc "/path/to/source/"

# Disable telecine detection entirely (treat as plain interlaced/progressive)
transcode-monster.sh --no-pulldown "/path/to/source/"

# Constant-frame-rate IVTC for uniformly telecined film
transcode-monster.sh --ivtc-mode fixed "/path/to/source/"

# Exhaustive matching for stubborn mixed-cadence anime
transcode-monster.sh --fieldmatch-mode pcn_ub "/path/to/source/"
```

`--pulldown MODE` is the explicit form of the first three: `auto` detects and
decides (default), `scan` detects even on non-NTSC rates, `always` skips
detection and always inverse-telecines, `never` skips detection and never does.
`--scan-ivtc`, `--force-ivtc` and `--no-pulldown` are shorthand for `scan`,
`always` and `never` respectively.

### Crop Detection

Automatically detects and removes black bars:

- Samples at 25%, 50%, 75% through file
- Uses the least aggressive crop (preserves most content)
- Rounds dimensions to 16-pixel boundaries for encoder efficiency
- Forces crop **offsets** to even values, so 4:2:0 chroma stays aligned with luma
- Applies the crop **after** inverse telecine / deinterlacing. On interlaced
  4:2:0, chroma rows alternate between fields, so even an even vertical offset (2
  mod 4) used to pair each field's luma with the other field's chroma, which shows
  up as color ghosting on motion

Disable if needed:
```bash
transcode-monster.sh --no-crop "/path/to/source/"
```

## Deinterlacing Options

Two different problems get two different treatments, chosen automatically:

- **Telecined film** (3:2 pulldown) is *inverse-telecined* — the original
  progressive frames are reconstructed and the duplicates dropped (see
  [Telecine Detection](#telecine-detection-32-pulldown)). This is the right path
  for film and most animation.
- **True interlaced video** (camera-original 50i/60i) is *deinterlaced* with one
  of the filters below, since there are no progressive frames to recover.

The filter choice (`--deinterlacer`) and output rate (`--deinterlace-rate`) below
govern the **deinterlace** path; telecined film is handled by `--ivtc-mode`.

### Filter Selection (`--deinterlacer`)

`auto` (default) chooses from the fraction of frames showing combing across the
shared four-point `idet` survey, which serves as a motion proxy:

- **At or above `AUTO_DEINT_MOTION_PCT` (85%)** — nnedi. Near-total combing means
  the whole frame is in motion: a pan, a scroll, or a camera move. A
  motion-adaptive filter decides between a temporal and a spatial estimate by
  comparing co-located pixels across fields, and under global motion those pixels
  always differ, so the temporal estimate is rejected on every pixel and the
  filter degrades into a plain spatial interpolator. nnedi is a considerably
  better spatial interpolator, so it wins outright in this regime.
- **Below the threshold** — bwdif. Where the image is static or slow-moving, the
  opposite field holds the true missing scanlines, and bwdif's temporal path
  reconstructs them exactly rather than guessing. nnedi never uses temporal data,
  so it can only approximate what bwdif recovers verbatim.

Both filters produce a valid result, so override the choice with `--deinterlacer`
whenever you disagree with it. If nnedi is unavailable or its weights can't be
fetched, selection falls back to bwdif and then yadif; a missing filter never
aborts a run.

The combing percentage serves as the motion proxy, which holds only while the
combing is strong enough to detect. A transfer with faint combing reads as low
motion however much movement it contains. The script measures at both standard
and high sensitivity and reports the gap when the two diverge:

```
Faint combing (3% at standard detection, 51% at high sensitivity)
Motion estimate unreliable — if edges look blocky, try --deinterlacer nnedi
```

bwdif is selected in that case. Check the result: blockiness or stair-stepping
along near-horizontal edges means bwdif is the wrong fit for the source, and nnedi
renders those edges cleanly.

### Choosing a Filter Manually

**bwdif** — motion-adaptive, blending a temporal and a spatial estimate per
pixel. The right choice for grainy, noisy or heavily compressed sources, and for
material with long static or slow-moving takes. Its failure mode is softness.

**nnedi** — a neural-network spatial interpolator that never consults
neighbouring fields. Best on clean, motion-dominated material such as animation
with pans and vertical scrolls, where no usable temporal reference exists anyway.
It reconstructs near-horizontal edges far better than a short-kernel filter,
which is what removes the stair-stepping that crawls frame to frame during a
scroll. Being a learned edge predictor, it will also extend compression blocking
and grain as though they were real detail, making it a poor fit for dirty
sources. Slower than bwdif, though at SD resolution rarely the bottleneck.

**yadif** — older and faster, slightly softer than bwdif. Useful for quick
previews and as a fallback where bwdif is unavailable.

### Deinterlacing Scope (`--adaptive-deinterlace`)

By default every frame of an interlaced source is deinterlaced. Deinterlacing is
lossy by nature — it keeps one field and reconstructs the other — so on a source
that is only occasionally interlaced, the progressive majority is softened for no
benefit. `--adaptive-deinterlace` restricts the filter to the frames that are
actually interlaced, leaving the rest untouched.

Which frames count as interlaced is decided from the picture. The adaptive chain
runs `idet` ahead of the deinterlacer to detect combing directly, because the
flags an encoder writes into the bitstream are unreliable: MPEG-2 encoders
routinely mark a picture progressive while its content is two interleaved fields,
and budget transfers sometimes mark every picture progressive.

`--adaptive-intl-thres` (default 1.04, ffmpeg's own) sets the ratio `idet` uses
to decide. It scores each frame for top-field and bottom-field interlacing and
compares the two before testing for progressive, so lowering the value marks more
frames interlaced. Below 1.0 the comparison always succeeds and every frame is
marked, which makes scope restriction equivalent to plain deinterlacing — the
script says so when the value is set that low.

If a source looks combed in motion but the script reports a low interlaced
percentage, sweep the value downward:

```bash
ADAPTIVE_INTL_THRES=1.005 transcode-monster.sh --adaptive-deinterlace "/path/to/source/"
# or
transcode-monster.sh --adaptive-deinterlace --adaptive-intl-thres 1.005 "/path/to/source/"
```

How much a source gains from this varies within a title as well as between discs,
so decide it per disc from a test encode.

When a source clears the interlacing threshold but is mostly progressive, the
script points it out:

```
Interlacing: tff (7% interlaced, 91% progressive, 0% undetermined)
    Note: mostly progressive — if output looks soft, retry with --adaptive-deinterlace
```

Encode one episode, look at it, and decide. Soft throughout means add the option.
Combing after adding it means detection is missing frames, so lower
`--adaptive-intl-thres`. If nothing short of a value below 1.0 clears the combing,
the source is interlaced throughout: drop the option and choose the filter
instead, since that is what governs quality once every frame is being processed.

### Output Rate (`--deinterlace-rate`)

Interlaced video carries two distinct fields per frame, so it can be
deinterlaced to either single or double frame rate:

- `auto` (default): field rate for NTSC-family video (60i → 60p, preserving the
  motion in true interlaced video) and frame rate for PAL/unknown sources (to
  avoid double-bobbing 25PsF film that was flagged interlaced). Field rate is
  withheld regardless of source rate when the field order could not be verified
  as consistent, or when the source was classified film-interlaced — bobbing film
  reconstructs each drawing twice from alternating single fields, which shimmers,
  and bobbing at an uncertain field order judders.
- `field`: always double-rate (e.g. 60p) — smoothest motion for real video.
- `frame`: always single-rate (e.g. 30p) — half the frames, for compatibility or
  size.

This only affects the deinterlace path; telecined film is set to its film rate by
`--ivtc-mode`, independent of this setting.

### Examples

```bash
# Automatic filter selection (default)
transcode-monster.sh "/path/to/source/"

# Force nnedi (clean, motion-heavy source such as animation with scrolls)
transcode-monster.sh --deinterlacer nnedi "/path/to/source/"

# Force bwdif (grainy, noisy or heavily compressed source)
transcode-monster.sh --deinterlacer bwdif "/path/to/source/"

# Force deinterlacing on misdetected progressive content
transcode-monster.sh --force-deinterlace "/path/to/source/"

# Deinterlace only frames flagged interlaced (for mostly-progressive sources)
transcode-monster.sh --adaptive-deinterlace "/path/to/source/"

# Force single-rate output when deinterlacing true video
transcode-monster.sh --deinterlace-rate frame "/path/to/source/"
```

## Series Organization

### Directory Naming Conventions

For optimal automatic detection, organize ripped discs using this structure:

**Format**: `S{season}D{disc}` where season and disc are numbers

**Single Season Series**:
```
/path/to/Firefly/
├── S1D1/          # Season 1, Disc 1
├── S1D2/          # Season 1, Disc 2
└── S1D3/          # Season 1, Disc 3
```

**Multi-Season Series**:
```
/path/to/The Venture Bros./
├── S1D1/          # Season 1, Disc 1
├── S1D2/          # Season 1, Disc 2
├── S1D3/          # Season 1, Disc 3
├── S2D1/          # Season 2, Disc 1
├── S2D2/          # Season 2, Disc 2
├── S2D3/          # Season 2, Disc 3
├── S3D1/          # Season 3, Disc 1
└── S3D2/          # Season 3, Disc 2
```

**Alternative Formats** (also supported):
```
/path/to/Breaking Bad/
├── Season 1/Disc 1/
├── Season 1/Disc 2/
├── Season 2/Disc 1/
└── Season 2/Disc 2/
```
Point the script at the show folder for every season, or at a single
`Season N/` folder for just that season (its `Disc N/` subfolders are picked up,
and the show name comes from the folder above). This layout was documented in
earlier versions but not actually handled.

**Flat directories (season in the filename)**:

A folder with no disc/season subdirectories is fine too; the season and episode
are read from the filenames, so a single pool of mixed-season files is split
correctly:
```
/path/to/Darkwing Duck/
├── Darkwing_Duck_S01_E01.mkv   # → S01E01
├── ...
├── Darkwing_Duck_S01_E28.mkv   # → S01E28
├── Darkwing_Duck_S02_E01.mkv   # → S02E01   (not lumped into season 1)
└── Darkwing_Duck_S02_E27.mkv   # → S02E27
```
Recognized filename tags include `S02E05`, `S02_E05`, `S02.E05`, `2x05`, and
`Season 2` / `Series 2`. The season and episode may be written together
(`S02E05`) or split by a space, underscore, dot, or hyphen (`S02_E05`); both
parse identically, and single-digit forms like `S2E5` work too. Guards prevent
resolutions like `1920x1080` from being misread as a season.

**Mixed layouts** are handled in a single pass: some seasons can live as a flat
pool of files while others are split across `S#D#` disc directories. Each file is
assigned to a season by its own name first, then its containing directory, then
the season being processed.

**Inside Each Disc Directory**:
```
S1D1/
├── title_t00.mkv  # Episode 1
├── title_t01.mkv  # Episode 2
├── title_t02.mkv  # Episode 3
└── title_t03.mkv  # Episode 4
```

The script automatically:
- Detects season numbers from filenames, then disc/season directory names
- Sorts episodes by disc, then by episode number (numerically, so `S1D10` comes
  after `S1D2`, including when unparseable `title_tNN` files are numbered by
  position)
- Numbers episodes by their parsed value when those are unambiguous (so a season
  with a missing episode keeps its canonical numbering), falling back to
  sequential position when numbers are absent, duplicated, or synthetic (e.g.
  several chapter-split discs that each restart at 1)

### Output Naming

```
The Venture Bros. - S01E01.mkv
The Venture Bros. - S01E02.mkv
The Venture Bros. - S01E03.mkv
...
The Venture Bros. - S02E01.mkv
The Venture Bros. - S02E02.mkv
...
```

### Multi-Episode Files

For files with multiple episodes marked by chapters:

```bash
# Auto-detect (splits when the chapters form a repeating episodic structure)
transcode-monster.sh "/path/to/source/"

# Force chapter splitting
transcode-monster.sh --split-chapters "/path/to/source/"

# Specify episodes per file (e.g., 2 episodes per file)
transcode-monster.sh --chapters-per-episode 2 "/path/to/source/"
```

## Encoder Selection

### Automatic (Default)

The script stays on **hardware (hevc_vaapi)** wherever it can — VAAPI is far
faster and, on modern AMD, very efficient — and only falls back to **software
(libx265)** when the hardware genuinely can't encode the source. The fallback
triggers are capability blockers, not quality preferences:

- **Bit depth the GPU can't encode** (e.g. 12-bit, or 10-bit on a backend
  `vainfo` reports no support for)
- **No HEVC encode support at all** on the device
- **`dvvideo`**, which has known hardware encoding issues

Resolution, chroma format and color metadata don't affect encoder choice. 4:2:2 and
4:4:4 sources are converted to 4:2:0 at the end of the CPU filter chain, before
`hwupload`: SD encodes on
hardware as readily as HD, and color is handled by tagging the output (see
[Color Space](#color-space)) rather than by switching encoders. Interlaced and
telecined sources also stay on hardware — the deinterlace/IVTC filtering runs on
the CPU *before* the frames are uploaded to the GPU, so the encode itself is
still hardware.

### Manual Override

```bash
# Force software encoding (highest quality)
transcode-monster.sh --codec libx265 "/path/to/source/"

# Force hardware encoding (fastest)
transcode-monster.sh --codec hevc_vaapi "/path/to/source/"
```

### Hardware Capability Detection

`vainfo` is queried once per run, against the configured `--device` (plain
`vainfo` reports the default device, which on a two-GPU host may not be the one
encoding). The check looks for an HEVC **encode** entrypoint at the bit depth that
will actually be encoded, after the 8→10 upgrade or 12→10 downgrade. Matching the
profile name alone isn't enough, because vainfo also lists decode-only profiles: a
GPU that can decode Main10 but not encode it (Polaris, for example) used to pass
the check and then fail on every upgraded file. If vainfo is missing or reports
nothing for the device, auto mode encodes in software.

Some GPUs (Intel Arc among them) only offer HEVC encode through the low-power
entrypoint. `VAAPI_LOW_POWER="auto"` (the default) passes `-low_power 1` exactly
when vainfo shows that is the only option; `true`/`false` force it.

### Software Retry

If a hardware encode fails, typically because the source changes parameters
mid-file and a filtergraph ending in `hwupload` can't reinitialize, that file is
rebuilt for libx265 and retried once. This happens in movie mode as well as
series mode, and also when `VIDEO_CODEC="hevc_vaapi"` is set explicitly. Earlier
versions rebuilt the same hardware command in that case. The retry reuses the
cached analysis, so it costs only the encode. The run summary reports how many
files fell back.

### Hardware Encoding Quality

VAAPI compression level (0-7, default 4):

This parameter controls encoder effort. On **Intel VAAPI**, it has a meaningful
impact on compression efficiency. On **AMD VAAPI** (RDNA 3/4, Mesa 25.2+), it
produces a marginal but measurable improvement (~1%); on older Mesa it is
effectively a no-op. On other VAAPI backends, behavior is driver-dependent.

```bash
# Faster, larger files
transcode-monster.sh --compression-level 0 "/path/to/source/"

# Slower, smaller files
transcode-monster.sh --compression-level 7 "/path/to/source/"
```

## Quality Settings

### Recommended CRF/CQP Values

**8-bit encoding**:
- Archival quality: 18-19
- High quality: 20-21
- Standard quality: 22-23

**10-bit encoding** (recommended, default):
- Archival quality: 20-21
- High quality: 22-23
- Standard quality: 24-25

**12-bit encoding**:
- Archival quality: 22-23
- High quality: 24-25
- Standard quality: 26-27

### Why 10-bit?

Enabled by default (`UPGRADE_8BIT_TO_10BIT="true"`):
- Better quality with less banding
- 10-15% smaller files at same quality
- No visible quality loss
- Wide device compatibility

## Audio Options

### Language Filtering

Keep only specific languages:

```bash
# English only (default)
transcode-monster.sh --language eng "/path/to/source/"

# Multiple languages
transcode-monster.sh --language "eng,spa,fra" "/path/to/source/"

# Keep all audio tracks
transcode-monster.sh --all-audio "/path/to/source/"
```

### Original Language Mode

For anime or foreign content:

```bash
# Prefer Japanese audio + English subs
transcode-monster.sh --original-lang jpn "/path/to/anime/"
```

This selects:
- Original language audio (jpn) as default
- Default language (eng) subtitles
- Skips foreign dubs

### AAC Profile

`AUDIO_PROFILE="auto"` (the default) picks the profile per track from bitrate per
channel. HE-AAC's SBR synthesizes the top octave from a parametric description,
which is a large win at low rates per channel and a loss once there are enough
bits to code that band properly:

| Layout | Default bitrate | Per channel | Profile |
|---|---|---|---|
| Mono | 96k | 96k | AAC-LC |
| Stereo | 128k | 64k | AAC-LC |
| 5.1 | 192k | 32k | HE-AAC |
| 7.1 | 256k | 32k | HE-AAC |

The boundary is `AUDIO_HE_MAX_KBPS_PER_CHANNEL` (default 48). Set `AUDIO_PROFILE`
to `aac_he`, `aac_low` or `aac_he_v2` to force one profile for every re-encoded
track. Non-LC profiles exist only in libfdk_aac, so with any other AAC encoder
`auto` passes no profile.

### Secondary Track Passthrough

The primary audio track is always copied as-is. For secondary tracks, anything
already in an efficient lossy format is copied untouched rather than re-encoded
to HE-AAC; re-encoding lossy audio into another lossy codec compounds
generational quality loss while saving little or no space. By default this
covers Opus, AAC, MP3, and Vorbis:

```bash
AUDIO_PASSTHROUGH_CODECS="opus aac mp3 vorbis"
```

Values are ffprobe `codec_name` strings, space-separated. Space-heavy lossy
formats (`ac3`, `eac3`, `dts`) are deliberately omitted so they still get
downsized to AAC; add them to the list if you'd rather keep them bit-for-bit.
Lossless secondary tracks (FLAC, TrueHD, DTS-HD, PCM) are intentionally absent:
they're meant to be re-encoded.

### Subtitle Selection

Subtitles in `LANGUAGE` are kept. Codecs Matroska carries (SRT, ASS/SSA, PGS,
VobSub, DVB) are copied, text formats it doesn't (`mov_text`, WebVTT, raw text) are
converted to SRT, and everything else is dropped with a note naming the codec:
closed captions, teletext, TTML (ffmpeg has no TTML decoder), BD TextST, ARIB. The
list names codecs known to work rather than ones known to fail, because an unknown
codec passed through as "copy" makes the muxer reject the whole encode.

Attachments are carried over, above all the fonts that ASS subtitle tracks are
styled with. Which
track gets enabled by default depends on the audio language of the file:

- **Foreign audio** (e.g. a Japanese film, or `--original-lang` mode): a *full*
  subtitle track is enabled by default so all dialogue is translated. A
  forced-only track is used only as a fallback if no full track exists.
- **Native audio** (audio already in `LANGUAGE`): full subtitles are *not*
  auto-enabled, but a *forced/signs* track is (with disposition `default+forced`)
  so compliant players show it even when subtitles are otherwise off. This keeps
  intentional foreign-language scenes and on-screen signage legible. A good
  example is the film *Revolver*, which has whole scenes in Mandarin that were
  meant to be translated; without the forced track those scenes play untranslated.
  Disable with `FORCED_SUBS_ON_NATIVE_AUDIO="false"`.

A track is classified as forced, cheapest check first:

1. The `forced` disposition flag (authoritative when the muxer set it).
2. The title tag matching `forced`, `signs`, or `songs` (case-insensitive).
3. Cue density: forced tracks light up only a handful of times per film, full
   tracks run continuously. This fallback only runs when steps 1-2 are silent and
   `SUBTITLE_FORCED_DETECT_DENSITY="true"`. It reads the container's cue-count
   metadata (the `NUMBER_OF_FRAMES` statistics tag that mkvmerge and MakeMKV
   write), so it is instant and adds no measurable cost to a normal run. Tune the
   boundary with `SUBTITLE_FORCED_MAX_EVENTS_PER_MIN` (default `3`). For the rare
   long file that lacks cue-count metadata, density is skipped by default rather
   than demuxing a multi-gigabyte stream; set `SUBTITLE_FORCED_DEEP_SCAN="true"`
   to count cues by demuxing instead (accurate, but slow on large network sources,
   and it prints a heads-up while it works).

Note: the forced track must be tagged in `LANGUAGE` (or matched by the language
filter) to be picked up. Properly authored discs tag forced tracks with the
correct language; a forced track tagged `und` with no flag/title won't be
detected.

**Untagged tracks**: sources with no language metadata at all (common on DVD/VOB,
MPEG-PS/TS, and AVI rips) report an empty language rather than `und`. Both the
audio and subtitle language filters treat an empty tag as `und` and keep the
track, so untagged secondary audio and subtitle streams aren't silently dropped.

### Default Track Flags

Every output gets exactly one enabled track per type, which is what MKV expects
and what players rely on:

- **Video**: the single mapped video stream is flagged default. Sources that
  never carried the flag (DVD/VOB and MPEG-TS rips especially) otherwise come
  out with no enabled video track, since ffmpeg passes the source disposition
  through untouched.
- **Audio**: the preferred track is flagged default and the flag is stripped from
  every other output audio track, so a source shipping two "default" tracks (an
  English dub flagged alongside the Japanese original, say) doesn't leave the
  container ambiguous.
- **Subtitles**: at most one track is enabled, per the rules above; forced tracks
  get `default+forced`.

Flags are set relative (`+default` / `-default`) on every stream type, so other
dispositions — commentary, original, hearing-impaired, and the forced flag on a
forced track that wasn't picked — survive. Subtitle flags were previously set
absolutely, which wiped them.

## Advanced Options

### Input Probing

Before encoding, ffmpeg scans the head of the input to work out what streams it
contains. How much it needs to read depends entirely on the container, so the
script sets two different budgets:

| Container | analyzeduration | probesize |
|---|---|---|
| `mpg` `mpeg` `ts` `m2ts` `mts` `m2t` `tp` `trp` `vob` `ps` | 120s | 128 MB |
| everything else (`mkv` `mp4` `avi` ...) | 10s | 8 MB |

MPEG-PS/TS have no global header. Streams are discovered by scanning, and a
track can first appear minutes into the file, so a deep probe genuinely earns
its keep on DVD and broadcast material. Note that probesize is the binding limit
on high-bitrate sources — 128 MB is roughly 170 seconds of 6 Mbps DVD but only
about 26 seconds of 40 Mbps Blu-ray — so raise the two together or not at all.

Matroska, MP4 and AVI declare every track in the header. Codec, language,
disposition and video geometry all resolve immediately no matter what the budget
is, so a deep probe buys nothing and costs a large read before every encode.

**On the PGS warnings.** Blu-ray rips routinely produce:

```
Could not find codec parameters for stream 7 (Subtitle: hdmv_pgs_subtitle (pgssub)): unspecified size
Consider increasing the value for the 'analyzeduration' and 'probesize' options
```

This is expected and not worth chasing. PGS carries no CodecPrivate in Matroska,
so the subtitle canvas size exists only inside cue packets — and a sparse
forced/signs track may not fire its first cue for forty minutes, so no bounded
probesize will find it. Nothing in the pipeline uses that geometry: PGS is
stream-copied, and players read the dimensions out of the composition segments at
render time. The warning appears at any setting; raising the budget only makes it
appear later and more expensively. Ignore ffmpeg's "Consider increasing" advice
in this specific case.

### Process Specific Episodes

```bash
# Process only season 2
transcode-monster.sh -s 2 "/path/to/source/" "/output/"

# Process only season 1, episode 3
transcode-monster.sh -s 1 -e 3 "/path/to/source/" "/output/"
```

`-e` selects one regular episode. OVAs are never "episode N", so a `-e` run
leaves them alone. Dry runs apply the same filter, and the example command they
print is for the selected episode.

### B-frames

Control B-frame count (0-4+):

```bash
# Maximum compatibility
transcode-monster.sh -b 0 "/path/to/source/"

# Best compression (libx265 only)
transcode-monster.sh -b 4 "/path/to/source/"
```

> **AMD HEVC hardware encoding note:** `-b`/`BFRAMES` is **silently ignored**
> by `hevc_vaapi` on all AMD GPUs. This is a hardware-level limitation present
> across all VCN generations (VCN 1 through 5, covering every GPU up to and
> including RDNA 4). B-frames only take effect with `libx265` (software
> encoding).

### x265 Tuning (Software Encoding)

```bash
# Optimize for low-power playback devices
transcode-monster.sh --tune fastdecode "/path/to/source/"

# Preserve film grain
transcode-monster.sh --tune grain "/path/to/source/"

# Optimize for animation
transcode-monster.sh --tune animation "/path/to/source/"
```

### Color Space

Override automatic color space detection:

```bash
# Preserve HDR metadata (HDR10, HLG, BT.2020)
transcode-monster.sh --colorspace hdr "/path/to/uhd/"

# Force BT.709 (HD)
transcode-monster.sh --colorspace bt709 "/path/to/source/"

# Force BT.601 (SD)
transcode-monster.sh --colorspace bt601 "/path/to/source/"

# Disable conversion (use source as-is)
transcode-monster.sh --colorspace none "/path/to/source/"
```

**Note**: HDR content is automatically detected and preserved - manual override is rarely needed.

**Untagged sources**: when a source carries no color metadata at all (common on
DVD and older rips), the script tags the **output** with the correct standard by
convention — BT.601 for SD (`smpte170m` for ≤480-line, `bt470bg` for 576-line)
and BT.709 for HD — so players render colors correctly instead of guessing. This
is a metadata tag on the output, not a conversion of the pixels, so it costs
nothing to apply and has no bearing on which encoder is used.

## Troubleshooting

### Content Detected as Progressive but Has Combing

Force deinterlacing:
```bash
transcode-monster.sh --force-deinterlace "/path/to/source/"
```

### Deinterlacer Leaves Artifacts

Which filter to reach for depends on the artifact. Stair-stepping or a crawling
pattern along near-horizontal edges, most visible during pans and vertical
scrolls, is spatial interpolation failing — use nnedi:
```bash
transcode-monster.sh --deinterlacer nnedi "/path/to/source/"
```

Ringing or halos around high-contrast edges, or noise and compression blocking
being sharpened into detail, is nnedi over-predicting on a dirty source — use
bwdif:
```bash
transcode-monster.sh --deinterlacer bwdif "/path/to/source/"
```

Uniform softness on a source that is mostly progressive means the deinterlacer is
processing frames that didn't need it. Limit it to the frames that do:
```bash
transcode-monster.sh --adaptive-deinterlace "/path/to/source/"
```

If that leaves combing behind instead, the source's per-frame flags are wrong and
every frame has to be processed — drop the option again.

### Telecine Detection Issues

Disable telecine detection for purely interlaced content:
```bash
transcode-monster.sh --no-pulldown "/path/to/source/"
```

Scan for telecine when the rate prior skips a source you know is telecined
(e.g. a PAL or oddly-flagged film master):
```bash
transcode-monster.sh --scan-ivtc "/path/to/source/"
```

Force inverse telecine unconditionally when detection reports "true interlaced
video" on a source you know is film. The giveaway is a source that is combed on
nearly every frame yet plays smoothly, and a trial fieldmatch line showing a big
drop in residual combing that still doesn't reach zero:
```bash
transcode-monster.sh --force-ivtc "/path/to/source/"
# equivalently
transcode-monster.sh --pulldown always "/path/to/source/"
```

Stray combing on a mixed film/video disc (anime OVAs especially): the inverse
telecine reconstructs the film cleanly, but genuinely interlaced video/effects
shots can leave a few combed frames the field matcher can't invert. Two things to
try — switch to constant-rate decimation so those frames don't linger, and/or use
the exhaustive matcher:
```bash
transcode-monster.sh --ivtc-mode fixed "/path/to/source/"
transcode-monster.sh --fieldmatch-mode pcn_ub "/path/to/source/"
```
If a particular disc is mostly true interlaced video rather than film, it may be
better handled by disabling pulldown and deinterlacing it outright
(`--no-pulldown`).

### Crop Detection Too Aggressive

Disable automatic crop:
```bash
transcode-monster.sh --no-crop "/path/to/source/"
```

### Output Names

`SAFE_FILENAMES="true"` (default) keeps output names storable by Windows/SMB
clients: `: ` becomes ` - ` (so a metadata title "Title: Subtitle" becomes
"Title - Subtitle"), a lone `:` becomes `-`, `? * " < > | \` are removed, and a
trailing dot is dropped. Over Samba these characters otherwise come back as mangled
8.3-style names. Set it to `false` to keep them.

### Locale

The script pins `LC_NUMERIC=C` for itself. Under a comma-decimal locale, bash's
`printf` used to reject values like the default `QUALITY="20.6"`, which aborted
every VAAPI encode.

### Exit Status

The script exits non-zero on any failure, with ffmpeg's own status when an encode
fails. Finding nothing to process is also a failure, so a wrapper or scheduled job
notices a directory layout the script didn't understand.

### "Stream map '0:a:N' matches no streams" on TS/VOB Sources

Fixed in 1.28.1. ffprobe lists a stream twice on MPEG-TS — once nested under its
program, once in the top-level stream list — so track counts derived from raw
output lines doubled on `ts`, `m2ts` and `vob` input, and the phantom count
became map entries for streams that don't exist. Matroska has no program
section, so MakeMKV rips never triggered it.

If you're extending the script, note that `-show_entries stream=...` cannot avoid
this: it matches sections by name, and the nested per-program section is also
named `stream`. The script now reads each file once, with `-show_format
-show_streams -show_chapters`, into a per-run cache, and every per-track lookup
(counts, languages, titles, dispositions) indexes that. Use `probe_value`,
`probe_count` and `probe_list` rather than calling ffprobe directly.

### Hardware Encoding Has Artifacts

Force software encoding:
```bash
transcode-monster.sh --codec libx265 "/path/to/source/"
```

### I Want To Do a Custom, Weird, One-Off

If the script doesn't handle some 0.001% edge-case, you can still use it to do the hard work and build the bulk of your `ffmpeg` command for you with the `--dry-run` option:
```
transcode-monster.sh --dry-run "/path/to/special-one-off/"
```
Then just copy the resulting `ffmpeg` command and adjust as needed.

### Washed Out Colors on UHD/HDR Content

This typically indicates Dolby Vision content being transcoded:

**Problem**: Dolby Vision uses enhancement layers and metadata that cannot be preserved during re-encoding. Only the HDR10 base layer remains, which may look washed out.

**Detection**: The script will warn "Dolby Vision detected - will be stripped during transcoding"

**Solutions**:
1. **Keep the original** - Best option if you have DV-capable playback
2. **Accept the HDR10 output** - Still HDR, but not as vibrant as DV
3. **Use specialized tools** - Advanced users can use `dovi_tool` to extract/inject RPU metadata (complex)

**Note**: Neither VAAPI nor x265 can preserve Dolby Vision during transcoding. This is a limitation of the encoding process, not the script.

### Episode Numbering Issues

For complex cases, manually specify:
```bash
# Set content name
transcode-monster.sh -n "Show Name" "/path/to/source/"

# Set specific season
transcode-monster.sh -s 1 "/path/to/source/"
```

## Configuration Reference

Full list of config file options (`~/.config/transcode-monster.conf`):

```bash
# Video encoding
VIDEO_CODEC="auto"              # auto (hardware unless the GPU can't encode the source), hevc_vaapi, libx265
QUALITY="20.6"                  # CRF/CQP value
VIDEO_BITRATE=""                # e.g. "8M": average-bitrate target instead of QUALITY (two-pass x265 / VBR VAAPI)
PRESET="medium"                 # x265 preset
X265_TUNE=""                    # fastdecode, grain, animation, etc.
BFRAMES="0"                     # Number of B-frames (libx265 only on AMD)
DEINTERLACER="auto"            # auto (profile the source and pick), bwdif, nnedi, yadif
AUTO_DEINT_MOTION_PCT=85       # combed% at or above which auto selects nnedi
DEINTERLACE_RATE="auto"        # auto, field, frame (deinterlace path only)

# Hardware encoding
VAAPI_DEVICE="/dev/dri/renderD128"
VAAPI_COMPRESSION_LEVEL="4"    # 0-7; meaningful on Intel, ~1% on AMD Mesa 25.2+
VAAPI_LOW_POWER="auto"         # auto (low-power only when it's the only HEVC encoder), true, false

# Bit depth
UPGRADE_8BIT_TO_10BIT="true"
DOWNGRADE_12BIT_TO_10BIT="false"

# Audio
AUDIO_CODEC="libfdk_aac"
AUDIO_PROFILE="auto"            # auto (HE-AAC at low kbps/channel, else LC), aac_he, aac_low, aac_he_v2
AUDIO_HE_MAX_KBPS_PER_CHANNEL="48"
AUDIO_FILTER_LANGUAGES="true"
AUDIO_PASSTHROUGH_CODECS="opus aac mp3 vorbis"  # Secondary tracks in these formats are copied, not re-encoded

# Language
LANGUAGE="eng"
PREFER_ORIGINAL="false"
ORIGINAL_LANGUAGE=""            # e.g., "jpn" for anime

# Subtitles
FORCED_SUBS_ON_NATIVE_AUDIO="true"      # Auto-enable forced/signs subs when audio is already native
SUBTITLE_FORCED_DETECT_DENSITY="true"   # Use cue-density fallback when the forced flag/title are absent
SUBTITLE_FORCED_MAX_EVENTS_PER_MIN="3"  # Below this cues/min => treated as forced/signs
SUBTITLE_FORCED_DEEP_SCAN="false"       # Demux long files lacking cue-count metadata to count cues (slow; off by default)

# Processing
DETECT_INTERLACING="true"
ADAPTIVE_DEINTERLACE="false"
ADAPTIVE_INTL_THRES="1.04"     # idet sensitivity for --adaptive-deinterlace; lower catches fainter combing
FORCE_DEINTERLACE="false"
DETECT_CROP="true"
DETECT_PULLDOWN="auto"         # auto (detect at NTSC-family rates), true (scan even
                               # when the rate prior would skip), always (skip
                               # detection, always inverse telecine), false
IVTC_MODE="adaptive"           # adaptive (capped mpdecimate + VFR), fixed (decimate + 23.976 CFR)
FIELDMATCH_MODE="pc_n"         # pc_n (standard), pcn_ub (exhaustive match)
SPLIT_CHAPTERS="auto"          # auto, true, false

# Output
OUTPUT_DIR="${HOME}/Videos"
OVERWRITE="false"
COLORSPACE="auto"              # auto, bt709, bt601, hdr, none
BULK_MOVIES="false"            # Process all movies in directory
SAFE_FILENAMES="true"          # Windows/SMB-safe output names (": " -> " - ")

# Process priority
USE_NICE="true"
NICE_LEVEL="10"
USE_IONICE="true"
IONICE_CLASS="2"
IONICE_LEVEL="4"

# Input probing (see "Input Probing" below)
FFMPEG_ANALYZEDURATION="120000000"        # 2 min  - scanning containers (mpg, ts, m2ts, vob)
FFMPEG_PROBESIZE="128000000"              # 128 MB - scanning containers
FFMPEG_ANALYZEDURATION_HEADER="10000000"  # 10 sec - header containers (mkv, mp4, avi)
FFMPEG_PROBESIZE_HEADER="8000000"         # 8 MB   - header containers
```

## Examples

### Standard TV Series

```bash
transcode-monster.sh "/mnt/rips/Firefly/" "/mnt/media/TV/Firefly/"
```

### UHD / HDR Movie

```bash
transcode-monster.sh -t movie "/mnt/rips/Ghost in the Shell/" "/mnt/media/Movies/"
# HDR10/HLG automatically detected and preserved
```

### Bulk Movie Processing

```bash
transcode-monster.sh --bulk-movies "/mnt/rips/Star Wars/Laserdisc/" "/mnt/media/Movies/"
# Processes all 6 Star Wars movies automatically
```

### Series with Year (for Reboots/Disambiguation)

```bash
transcode-monster.sh -n "The Twilight Zone" -y 1959 "/mnt/rips/TZ/" "/mnt/media/TV/"
# Output: The Twilight Zone (1959) - S01E01.mkv
```

### Anime Series (Japanese Audio, English Subs)

```bash
transcode-monster.sh --original-lang jpn "/mnt/rips/Cowboy Bebop/" "/mnt/media/Anime/"
```

### Clean Animation with Pans and Scrolls

```bash
transcode-monster.sh --deinterlacer nnedi "/mnt/rips/The Maxx/" "/mnt/media/TV/"
```

### Noisy Broadcast Tape Source

```bash
transcode-monster.sh --deinterlacer bwdif "/mnt/rips/broadcast-tape/" "/mnt/media/TV/"
```

### Movie with Custom Quality

```bash
transcode-monster.sh -t movie -n "Blade Runner" -y 1982 -q 18 "/mnt/rips/blade_runner/" "/mnt/media/Movies/"
```

### Process Specific Season

```bash
transcode-monster.sh -s 2 "/mnt/rips/Breaking Bad/" "/mnt/media/TV/Breaking Bad/"
```

### High Quality Archival

```bash
transcode-monster.sh -q 18 --codec libx265 --tune grain "/mnt/rips/Lawrence of Arabia/" "/mnt/archive/"
```

### Quick Preview (Dry Run)

```bash
transcode-monster.sh -e 1 -d "/mnt/rips/New Show/" "/tmp/preview/"
```

## Tips & Best Practices

1. **Use dry run first** (`-d`) to verify detection
2. **Start with defaults** - they work well for most content
3. **Match the deinterlacer to the source** - nnedi for clean, motion-heavy material; bwdif for grainy or heavily compressed sources
4. **Test one episode** (`-e 1`) before processing entire series
5. **Keep 10-bit enabled** - better quality, smaller files
6. **Let auto-detection work** - manual overrides rarely needed
7. **Use config file** for persistent preferences
8. **Check output quality** on first few episodes before batch processing

## Detailed Requirements

- **bash** for advanced error handling
- **ffmpeg** with libx265, libfdk_aac
- **ffprobe** (included with ffmpeg)
- **bc** (for calculations)
- **Optional**: VAAPI drivers for hardware encoding
- **Optional**: the `nnedi` filter, for `--deinterlacer nnedi`. It's built into
  FFmpeg (no special filter flag); distro builds configured with `--enable-gpl`
  include it. The script downloads the required `nnedi3_weights.bin` on first use.

## License

MIT License - See script header for full text

## Support

For issues or questions, check the script's `--help` output or review detection results with `--dry-run`.
