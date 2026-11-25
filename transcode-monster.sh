#!/bin/bash

# Transcode Monster - Universal Video Transcoding Script
# Supports both single titles (movies) and series with automatic detection
# Usage: transcode-monster.sh [options] <source> [output_dir]
#
# MIT License
#
# Copyright (c) 2025 Chris Wadge
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.

set -euo pipefail

SCRIPT_VERSION="1.29.0"

# Pin the numeric locale. bash's printf parses "20.6" through LC_NUMERIC, so
# under a comma-decimal locale every fractional value (the default QUALITY
# included) becomes a hard error. LC_ALL would override LC_NUMERIC, so fold it
# into LC_CTYPE (keeping UTF-8 character handling) and drop it.
if [[ -n "${LC_ALL:-}" ]]; then
	export LC_CTYPE="$LC_ALL"
	unset LC_ALL
fi
export LC_NUMERIC=C

# ════════════════════════════════════════════════════════════════════════════
# DEFAULT SETTINGS (Priority 1: Built-ins)
# ════════════════════════════════════════════════════════════════════════════

# Script assets
CONFIG_FILE="${HOME}/.config/transcode-monster.conf"
NNEDI_WEIGHTS_DIR="${HOME}/.local/share/transcode-monster"
NNEDI_WEIGHTS_FILE="${NNEDI_WEIGHTS_DIR}/nnedi3_weights.bin"
NNEDI_WEIGHTS_SHA256="27f382430435bb7613deb1c52f3c79c300c9869812cfe29079432a9c82251d42"

# Hardware acceleration
DEFAULT_VAAPI_DEVICE="/dev/dri/renderD128"
DEFAULT_VAAPI_COMPRESSION_LEVEL="4"  # 0-7: Trade encoding speed for better compression (0=fast, 7=slow/small)
DEFAULT_VAAPI_LOW_POWER="auto"  # auto = use the low-power entrypoint only when vainfo shows it is the only HEVC encoder (e.g. Intel Arc), true/false = force

# Video encoding settings
DEFAULT_VIDEO_CODEC="auto"  # auto = hevc_vaapi unless the GPU can't encode the source (bit depth, no HEVC encode, dvvideo), then libx265
DEFAULT_QUALITY="20.6"  # CQP/CRF value - optimized for 10-bit encoding (use 18-20 for 8-bit)
DEFAULT_VIDEO_BITRATE=""  # Empty = constant quality (QUALITY). Set (e.g. "8M") to target an average bitrate instead: two-pass on libx265, single-pass VBR on hevc_vaapi
DEFAULT_PRESET="medium"  # For libx265 (software encoding only) - balanced speed/quality
DEFAULT_X265_POOLS="+"  # Thread pools for libx265: "+" = auto-detect optimal, or specify count (e.g., "4")
DEFAULT_X265_TUNE=""  # x265 tuning: "" (none), "fastdecode", "grain", "psnr", "ssim", "zerolatency"
DEFAULT_GOP_SIZE="120"
DEFAULT_MIN_KEYINT="12"
DEFAULT_BFRAMES="0"  # B-frames: only effective for libx265 (software encoding); ignored by hevc_vaapi on all AMD GPUs (hardware limitation, VCN 1-5)
DEFAULT_REFS="4"

# Process priority
DEFAULT_USE_NICE="true"
DEFAULT_NICE_LEVEL="10"  # 0-19, higher = lower priority
DEFAULT_USE_IONICE="true"
DEFAULT_IONICE_CLASS="2"  # 2 = best-effort
DEFAULT_IONICE_LEVEL="4"  # 0-7, higher = lower priority

# Output options
DEFAULT_OVERWRITE="false"  # Overwrite existing output files
DEFAULT_UPGRADE_8BIT_TO_10BIT="true"  # Upgrade 8-bit sources to 10-bit for better quality/compression
DEFAULT_DOWNGRADE_12BIT_TO_10BIT="false"  # Downgrade 12-bit sources to 10-bit for compatibility/speed
DEFAULT_COLORSPACE="auto"  # Color space: auto, bt709, bt601, hdr, or none (disable conversion)
DEFAULT_BULK_MOVIES="false"  # Process multiple movies in a directory instead of selecting longest
DEFAULT_SAFE_FILENAMES="true"  # Replace characters Windows/SMB clients can't store (: ? * " < > | \) in output names; ": " becomes " - "

# Audio encoding settings
DEFAULT_AUDIO_COPY_FIRST="true"  # Copy first audio track
DEFAULT_AUDIO_CODEC="libfdk_aac"
# auto = pick per track from bitrate per channel: HE-AAC where SBR earns its keep
# (low rates per channel, i.e. the surround defaults), AAC-LC above that, where
# LC is the transparent choice and SBR only approximates the high band.
# aac_he / aac_low / aac_he_v2 force a profile for every re-encoded track.
DEFAULT_AUDIO_PROFILE="auto"
DEFAULT_AUDIO_HE_MAX_KBPS_PER_CHANNEL="48"  # auto: at or below this many kbps per channel use HE-AAC, above it AAC-LC
DEFAULT_AUDIO_BITRATE_MONO="96k"     # AAC-LC under auto
DEFAULT_AUDIO_BITRATE_STEREO="128k"  # AAC-LC under auto
DEFAULT_AUDIO_BITRATE_SURROUND="192k" # HE-AAC under auto (32k/channel)
DEFAULT_AUDIO_BITRATE_SURROUND_PLUS="256k" # HE-AAC under auto (32k/channel)
DEFAULT_AUDIO_FILTER_LANGUAGES="true"  # Filter audio by language (skip foreign overdubs)
# Secondary audio tracks already in one of these efficient lossy formats are copied
# through untouched rather than re-encoded to HE-AAC. Re-encoding lossy->lossy only
# compounds generational loss while saving little or no space. Space-heavy lossy
# formats (ac3, eac3, dts) are deliberately left off so they still get downsized;
# add them here if you'd rather keep those bit-for-bit. Lossless sources (flac,
# truehd, dts-hd, pcm) are never on this list — they're meant to be re-encoded.
DEFAULT_AUDIO_PASSTHROUGH_CODECS="opus aac mp3 vorbis"  # Space-separated ffprobe codec_name values

# Language and subtitle settings
DEFAULT_LANGUAGE="eng"  # ISO 639-2 code(s), comma-separated for multilingual (e.g., "eng,spa,fra")
# First language in list has priority for subtitle selection
DEFAULT_PREFER_ORIGINAL="false"  # When true, prefer original audio + native subs over dubs
DEFAULT_ORIGINAL_LANGUAGE=""  # Set this for original language mode (e.g., "jpn" for anime)
# Forced/signs subtitle handling. When the default audio is already in the viewer's
# language we don't want full subtitles, but films like "Revolver" have intentional
# foreign-language scenes (Mandarin) that were meant to be translated. Auto-enabling a
# forced/signs track keeps those scenes and on-screen signage legible.
DEFAULT_FORCED_SUBS_ON_NATIVE_AUDIO="true"  # Auto-enable a forced/signs sub when audio is already native
DEFAULT_SUBTITLE_FORCED_DETECT_DENSITY="true"  # If the forced flag and title are inconclusive, judge forced-vs-full by cue density. Uses the container's cue-count metadata (instant) when present; see DEEP_SCAN for files that lack it
DEFAULT_SUBTITLE_FORCED_MAX_EVENTS_PER_MIN="3"  # Density threshold: fewer cues/min than this => forced/signs, more => full
DEFAULT_SUBTITLE_FORCED_DEEP_SCAN="false"  # When a long file has no cue-count metadata, demux the whole subtitle stream to count cues. Accurate but slow on large files over a network share, so off by default

# Processing options
DEFAULT_COPY_ONLY="false"  # Remux mode: copy the source video and audio streams instead of re-encoding, while still selecting the right tracks, setting dispositions, and naming the output. For sources that are already well-encoded but badly mastered/named.
DEFAULT_DETECT_INTERLACING="true"
DEFAULT_ADAPTIVE_DEINTERLACE="false"  # Restrict deinterlacing to frames flagged interlaced
# Ratio threshold for the idet pass that re-flags frames for adaptive
# deinterlacing; 1.04 is ffmpeg's default. idet compares top-field against
# bottom-field scoring before testing for progressive, so lowering this marks
# more frames interlaced — and below 1.0 it marks all of them, at which point
# scope restriction is doing nothing.
DEFAULT_ADAPTIVE_INTL_THRES="1.04"
# Sensitivity used only to test whether a source's combing is too faint for the
# stock detector to see. Not used for filtering.
FAINT_COMB_PROBE_THRES="1.005"
# Points of divergence between stock and sensitive detection that mark a source
# as faintly combed.
FAINT_COMB_GAP=20
DEFAULT_FORCE_DEINTERLACE="false"  # Force deinterlacing even on progressive content
DEFAULT_DEINTERLACER="auto"  # auto = pick per source from a content profile (see select_deinterlacer), bwdif (safe general default), nnedi (best spatial reconstruction, wants a clean high-motion source), yadif
# Thresholds for automatic deinterlacer selection. Both are preferences rather
# than correctness gates — picking the runner-up costs some quality, not a
# broken encode — so unlike the parity and rate thresholds these are meant to
# be tuned against your own library.
AUTO_DEINT_MOTION_PCT=85   # combed% above which the temporal path is mostly unavailable
DEFAULT_DEINTERLACE_RATE="auto"  # Output rate for the deinterlace path (telecined film is IVTC'd separately, so this only governs true interlaced video). auto = field-rate for NTSC-family video (60i→60p) and frame-rate for PAL/unknown (to avoid double-bobbing 25PsF film); field = always double-rate; frame = always single-rate
DEFAULT_DETECT_CROP="true"
DEFAULT_DETECT_PULLDOWN="auto"  # auto = scan at any resolution and let the cadence test decide, true = scan even when the frame-rate prior would skip it, always = skip detection and inverse-telecine unconditionally, false = never inverse telecine
DEFAULT_IVTC_MODE="adaptive"  # How to drop the pulldown-duplicated frames after inverse telecine. adaptive = mpdecimate (capped at one drop in five) + VFR output: drops only true duplicates, so cleanly-telecined film becomes 23.976 while interlaced-video/effects sections (common in anime OVAs) keep their unique frames at ~29.97 with no judder. fixed = classic decimate + 23.976 CFR: exact 1-in-5 drop, best for uniformly-telecined film and players that require constant frame rate, but judders on mixed-cadence sources
DEFAULT_FIELDMATCH_MODE="pc_n"  # fieldmatch matching thoroughness. pc_n (default) tries the current+next field combinations plus a 5th-field check. pcn_ub additionally tries the previous-field (u/b) combinations — the most exhaustive matcher, which reconstructs more frames across cadence breaks (fewer orphans left for the deinterlacer) at a slightly higher risk of a bad match. Useful on mixed-cadence anime that fights pc_n
DEFAULT_SPLIT_CHAPTERS="auto"  # auto = split series files whose chapters form a repeating episodic structure, true = force on, false = force off
DEFAULT_CHAPTERS_PER_EPISODE="auto"  # auto = detect optimal grouping, or specify number

# Blu-ray disc processing
DEFAULT_BD_MIN_DURATION="900"  # Minimum duration in seconds (15 minutes) for m2ts files

# Output settings
DEFAULT_OUTPUT_DIR="${HOME}/Videos"
DEFAULT_CONTAINER="matroska"  # mkv
DEFAULT_INPUT_VIDEO_EXTENSIONS="mkv mp4 m4v avi mpg mpeg ts m2ts mov webm flv wmv asf vob ogv"  # Supported input formats
DEFAULT_FFMPEG_LOGLEVEL="warning"  # FFmpeg verbosity: quiet, panic, fatal, error, warning, info, verbose, debug
DEFAULT_FFMPEG_ANALYZEDURATION="120000000"  # Microseconds (2 minutes) - deep probe, scanning containers only (MPEG-PS/TS)
DEFAULT_FFMPEG_PROBESIZE="128000000"  # Bytes (128MB) - deep probe, scanning containers only (MPEG-PS/TS)
DEFAULT_FFMPEG_ANALYZEDURATION_HEADER="10000000"  # Microseconds (10s) - header containers (mkv, mp4, avi) declare tracks up front
DEFAULT_FFMPEG_PROBESIZE_HEADER="8000000"  # Bytes (8MB) - modest margin over ffmpeg's 5MB stock default

# ════════════════════════════════════════════════════════════════════════════
# ERROR HANDLING
# ════════════════════════════════════════════════════════════════════════════

# Track what we're currently processing for better error messages
CURRENT_OPERATION=""
CURRENT_FILE=""

# Path of an in-progress output being written. Encodes/remuxes write to a
# "<final>.part" scratch file and rename it into place only on success, so an
# interrupted or failed run never leaves a truncated file that the next run's
# "already exists, skip" check would mistake for a finished episode. The two
# trap handlers below remove it if we die mid-write.
PARTIAL_OUTPUT=""

# Remove a half-written output file, if one is in flight.
cleanup_partial_output() {
	if [[ -n "${PARTIAL_OUTPUT:-}" && -f "$PARTIAL_OUTPUT" ]]; then
		rm -f "$PARTIAL_OUTPUT" 2>/dev/null || true
		echo -e "${YELLOW}Removed incomplete output: $PARTIAL_OUTPUT${RESET}" >&2
	fi
	# Two-pass statistics live beside the scratch file (see build_ffmpeg_command)
	if [[ -n "${PARTIAL_OUTPUT:-}" ]]; then
		rm -f "${PARTIAL_OUTPUT}.x265-stats" "${PARTIAL_OUTPUT}.x265-stats.cutree" \
			"${PARTIAL_OUTPUT}.x265-stats.temp" "${PARTIAL_OUTPUT}.x265-stats.cutree.temp" 2>/dev/null || true
	fi
	PARTIAL_OUTPUT=""
}

# A bitrate string ("8M", "8000k", "8000000", "7.5M") as integer kbps; echoes
# nothing when it can't be parsed.
bitrate_to_kbps() {
	local b="${1,,}" num mult
	if [[ "$b" =~ ^([0-9]+(\.[0-9]+)?)([km]?)$ ]]; then
		num="${BASH_REMATCH[1]}"
		case "${BASH_REMATCH[3]}" in
			m) mult=1000 ;;
			k) mult=1 ;;
			*) mult=0.001 ;;
		esac
		printf '%.0f' "$(echo "$num * $mult" | bc -l)"
	fi
}

# A size string as bytes. K/M/G/T are binary (what ls -h and df -h show);
# KB/MB/GB/TB are decimal (what drive labels use). Echoes nothing if invalid.
size_to_bytes() {
	local s="${1^^}" num mult
	if [[ "$s" =~ ^([0-9]+(\.[0-9]+)?)(([KMGT])(I?B)?|([KMGT])B)?$ ]]; then
		num="${BASH_REMATCH[1]}"
		case "${BASH_REMATCH[3]}" in
			"")          mult=1 ;;
			K|KIB)       mult=1024 ;;
			M|MIB)       mult=1048576 ;;
			G|GIB)       mult=1073741824 ;;
			T|TIB)       mult=1099511627776 ;;
			KB)          mult=1000 ;;
			MB)          mult=1000000 ;;
			GB)          mult=1000000000 ;;
			TB)          mult=1000000000000 ;;
			*)           return 0 ;;
		esac
		printf '%.0f' "$(echo "$num * $mult" | bc -l)"
	fi
}

# Bytes a source stream will occupy if copied, from (in order of trust) the
# NUMBER_OF_BYTES statistics tag mkvmerge/MakeMKV write, the stream's bit_rate,
# or the BPS statistics tag. Echoes nothing when the size can't be known.
#   $2 spec (a:N, s:N), $3 duration in seconds
stream_bytes() {
	local input="$1" spec="$2" secs="$3" v
	v=$(probe_value "$input" "$spec" 'TAG:NUMBER_OF_BYTES*' | tr -dc '0-9')
	if [[ -n "$v" ]]; then echo "$v"; return; fi
	v=$(probe_value "$input" "$spec" bit_rate | tr -dc '0-9')
	[[ -z "$v" ]] && v=$(probe_value "$input" "$spec" 'TAG:BPS*' | tr -dc '0-9')
	if [[ -n "$v" ]]; then
		printf '%.0f' "$(echo "$v * $secs / 8" | bc -l)"
	fi
}

# Predict the bytes everything except the video will take in the output,
# from the audio and subtitle options build_ffmpeg_command assembled.
#   Copied tracks: their source size (exact for MakeMKV/mkvmerge rips).
#   FLAC-converted PCM: the PCM size — an upper bound, so the file lands under.
#   Re-encoded audio: bitrate × duration.
#   Text subtitles of unknown size: ignored (kilobytes; the margin covers them).
#   Attachments: their stored size.
# Echoes the byte count, or "unknown <what>" when a track's size can't be
# predicted (a bitmap subtitle or copied audio track with no size metadata).
estimate_nonvideo_bytes() {
	local input="$1" audio_opts="$2" sub_opts="$3" secs="$4"
	local -a tok=()
	local total=0 i j n codec rate b in_spec

	read -ra tok <<<"$audio_opts"
	n=${#tok[@]}
	for ((i = 0; i < n; i++)); do
		[[ "${tok[i]}" == "-map" && "${tok[i+1]:-}" == 0:a:* ]] || continue
		in_spec="${tok[i+1]#0:}"
		codec="" rate=""
		for ((j = i + 2; j < n && j < i + 10; j++)); do
			[[ "${tok[j]}" == "-map" ]] && break
			[[ "${tok[j]}" == -c:a:* ]] && codec="${tok[j+1]}"
			[[ "${tok[j]}" == -b:a:* ]] && rate="${tok[j+1]}"
		done
		if [[ "$codec" == "copy" || "$codec" == "flac" ]]; then
			b=$(stream_bytes "$input" "$in_spec" "$secs")
			if [[ -z "$b" ]]; then
				echo "unknown audio track ${in_spec#a:} ($(probe_value "$input" "$in_spec" codec_name), no size metadata)"
				return
			fi
		else
			b=$(printf '%.0f' "$(echo "$(bitrate_to_kbps "$rate") * 1000 * $secs / 8" | bc -l)")
		fi
		total=$((total + b))
	done

	read -ra tok <<<"$sub_opts"
	n=${#tok[@]}
	for ((i = 0; i < n; i++)); do
		[[ "${tok[i]}" == "-map" && "${tok[i+1]:-}" == 0:s:* ]] || continue
		in_spec="${tok[i+1]#0:}"
		b=$(stream_bytes "$input" "$in_spec" "$secs")
		if [[ -z "$b" ]]; then
			case "$(probe_value "$input" "$in_spec" codec_name)" in
				subrip|srt|ass|ssa|mov_text|webvtt|text) b=0 ;;
				*)
					echo "unknown subtitle track ${in_spec#s:} ($(probe_value "$input" "$in_spec" codec_name), no size metadata)"
					return
					;;
			esac
		fi
		total=$((total + b))
	done

	local nt
	nt=$(probe_count "$input" t)
	for ((i = 0; i < nt; i++)); do
		b=$(probe_value "$input" "t:$i" extradata_size | tr -dc '0-9')
		total=$((total + ${b:-0}))
	done

	echo "$total"
}

# Error handler function
#   $1 line number, $2 failed command (display), $3 exit code (optional).
# When called directly rather than from the ERR trap, $? is whatever ran last
# before the call — usually an assignment, i.e. 0 — so direct callers must pass
# the real status as $3 or the script exits "successfully" after a failure.
error_handler() {
	local exit_code=$?
	local line_number=$1
	local failed_command="${2:-}"
	if [[ -n "${3:-}" ]]; then
		exit_code="$3"
	fi
	# Never report a failure with status 0.
	[[ "$exit_code" -eq 0 ]] && exit_code=1

	cleanup_partial_output

	echo ""
	echo -e "${RED}════════════════════════════════════════════${RESET}"
	echo -e "${RED}ERROR: Script failed with exit code $exit_code${RESET}"
	echo -e "${RED}════════════════════════════════════════════${RESET}"
	echo -e "${RED}Line number: $line_number${RESET}"

	# Show the command that actually tripped the trap; turns a bare line number
	# into something diagnosable for failures we didn't anticipate.
	if [[ -n "$failed_command" ]]; then
		echo -e "${RED}Failed command: $failed_command${RESET}"
	fi

	if [[ -n "$CURRENT_OPERATION" ]]; then
		echo -e "${RED}Operation: $CURRENT_OPERATION${RESET}"
	fi

	if [[ -n "$CURRENT_FILE" ]]; then
		echo -e "${RED}File: $CURRENT_FILE${RESET}"
	fi

	echo ""

	exit $exit_code
}

# Interrupt handler for Ctrl+C
interrupt_handler() {
	echo ""
	echo -e "${YELLOW}Transcoding interrupted by user${RESET}"
	cleanup_partial_output
	exit 130
}

# Set up traps
trap 'error_handler ${LINENO} "$BASH_COMMAND"' ERR
trap 'interrupt_handler' INT

# ════════════════════════════════════════════════════════════════════════════
# TERMINAL SETUP
# ════════════════════════════════════════════════════════════════════════════

# Check if stdout is a terminal
if [[ -t 1 ]]; then
	RED=$'\033[0;31m'
	YELLOW=$'\033[1;33m'
	GREEN=$'\033[0;32m'
	BLUE=$'\033[0;34m'
	CYAN=$'\033[0;36m'
	BOLD=$'\033[1m'
	BOLDBLUE=$'\033[1;34m'
	BOLDGREEN=$'\033[1;32m'
	RESET=$'\033[0m'
else
	RED=''
	YELLOW=''
	GREEN=''
	BLUE=''
	CYAN=''
	BOLD=''
	BOLDBLUE=''
	BOLDGREEN=''
	RESET=''
fi

# ════════════════════════════════════════════════════════════════════════════
# LOAD USER CONFIG (Priority 2: User .conf)
# ════════════════════════════════════════════════════════════════════════════

if [[ -f "$CONFIG_FILE" ]]; then
	# shellcheck source=/dev/null
	source "$CONFIG_FILE"
fi

# Apply config values (if set)
VAAPI_DEVICE="${VAAPI_DEVICE:-$DEFAULT_VAAPI_DEVICE}"
VAAPI_COMPRESSION_LEVEL="${VAAPI_COMPRESSION_LEVEL:-$DEFAULT_VAAPI_COMPRESSION_LEVEL}"
VAAPI_LOW_POWER="${VAAPI_LOW_POWER:-$DEFAULT_VAAPI_LOW_POWER}"
VIDEO_CODEC="${VIDEO_CODEC:-$DEFAULT_VIDEO_CODEC}"
QUALITY="${QUALITY:-$DEFAULT_QUALITY}"
VIDEO_BITRATE="${VIDEO_BITRATE:-$DEFAULT_VIDEO_BITRATE}"
# --target-size: whole output file size in bytes (CLI only; movie mode)
TARGET_SIZE_BYTES=""
TARGET_SIZE_ARG=""
# Headroom kept under a --target-size for container overhead and rate-control
# error, as a fraction.
TARGET_SIZE_MARGIN="0.015"
PRESET="${PRESET:-$DEFAULT_PRESET}"
X265_POOLS="${X265_POOLS:-$DEFAULT_X265_POOLS}"
X265_TUNE="${X265_TUNE:-$DEFAULT_X265_TUNE}"
GOP_SIZE="${GOP_SIZE:-$DEFAULT_GOP_SIZE}"
MIN_KEYINT="${MIN_KEYINT:-$DEFAULT_MIN_KEYINT}"
BFRAMES="${BFRAMES:-$DEFAULT_BFRAMES}"
REFS="${REFS:-$DEFAULT_REFS}"

USE_NICE="${USE_NICE:-$DEFAULT_USE_NICE}"
NICE_LEVEL="${NICE_LEVEL:-$DEFAULT_NICE_LEVEL}"
USE_IONICE="${USE_IONICE:-$DEFAULT_USE_IONICE}"
IONICE_CLASS="${IONICE_CLASS:-$DEFAULT_IONICE_CLASS}"
IONICE_LEVEL="${IONICE_LEVEL:-$DEFAULT_IONICE_LEVEL}"

OVERWRITE="${OVERWRITE:-$DEFAULT_OVERWRITE}"

# Backward compatibility: Check for old FORCE_10BIT variable name
if [[ -n "${FORCE_10BIT:-}" ]]; then
	echo "Warning: FORCE_10BIT is deprecated. Please use UPGRADE_8BIT_TO_10BIT instead." >&2
	UPGRADE_8BIT_TO_10BIT="${FORCE_10BIT}"
fi
UPGRADE_8BIT_TO_10BIT="${UPGRADE_8BIT_TO_10BIT:-$DEFAULT_UPGRADE_8BIT_TO_10BIT}"
DOWNGRADE_12BIT_TO_10BIT="${DOWNGRADE_12BIT_TO_10BIT:-$DEFAULT_DOWNGRADE_12BIT_TO_10BIT}"
COLORSPACE="${COLORSPACE:-$DEFAULT_COLORSPACE}"
BULK_MOVIES="${BULK_MOVIES:-$DEFAULT_BULK_MOVIES}"
SAFE_FILENAMES="${SAFE_FILENAMES:-$DEFAULT_SAFE_FILENAMES}"

AUDIO_COPY_FIRST="${AUDIO_COPY_FIRST:-$DEFAULT_AUDIO_COPY_FIRST}"
AUDIO_CODEC="${AUDIO_CODEC:-$DEFAULT_AUDIO_CODEC}"
AUDIO_PROFILE="${AUDIO_PROFILE:-$DEFAULT_AUDIO_PROFILE}"
AUDIO_HE_MAX_KBPS_PER_CHANNEL="${AUDIO_HE_MAX_KBPS_PER_CHANNEL:-$DEFAULT_AUDIO_HE_MAX_KBPS_PER_CHANNEL}"
AUDIO_BITRATE_MONO="${AUDIO_BITRATE_MONO:-$DEFAULT_AUDIO_BITRATE_MONO}"
AUDIO_BITRATE_STEREO="${AUDIO_BITRATE_STEREO:-$DEFAULT_AUDIO_BITRATE_STEREO}"
AUDIO_BITRATE_SURROUND="${AUDIO_BITRATE_SURROUND:-$DEFAULT_AUDIO_BITRATE_SURROUND}"
AUDIO_BITRATE_SURROUND_PLUS="${AUDIO_BITRATE_SURROUND_PLUS:-$DEFAULT_AUDIO_BITRATE_SURROUND_PLUS}"
AUDIO_FILTER_LANGUAGES="${AUDIO_FILTER_LANGUAGES:-$DEFAULT_AUDIO_FILTER_LANGUAGES}"
AUDIO_PASSTHROUGH_CODECS="${AUDIO_PASSTHROUGH_CODECS:-$DEFAULT_AUDIO_PASSTHROUGH_CODECS}"

LANGUAGE="${LANGUAGE:-$DEFAULT_LANGUAGE}"
PREFER_ORIGINAL="${PREFER_ORIGINAL:-$DEFAULT_PREFER_ORIGINAL}"
ORIGINAL_LANGUAGE="${ORIGINAL_LANGUAGE:-$DEFAULT_ORIGINAL_LANGUAGE}"
FORCED_SUBS_ON_NATIVE_AUDIO="${FORCED_SUBS_ON_NATIVE_AUDIO:-$DEFAULT_FORCED_SUBS_ON_NATIVE_AUDIO}"
SUBTITLE_FORCED_DETECT_DENSITY="${SUBTITLE_FORCED_DETECT_DENSITY:-$DEFAULT_SUBTITLE_FORCED_DETECT_DENSITY}"
SUBTITLE_FORCED_MAX_EVENTS_PER_MIN="${SUBTITLE_FORCED_MAX_EVENTS_PER_MIN:-$DEFAULT_SUBTITLE_FORCED_MAX_EVENTS_PER_MIN}"
SUBTITLE_FORCED_DEEP_SCAN="${SUBTITLE_FORCED_DEEP_SCAN:-$DEFAULT_SUBTITLE_FORCED_DEEP_SCAN}"

COPY_ONLY="${COPY_ONLY:-$DEFAULT_COPY_ONLY}"
DETECT_INTERLACING="${DETECT_INTERLACING:-$DEFAULT_DETECT_INTERLACING}"
ADAPTIVE_DEINTERLACE="${ADAPTIVE_DEINTERLACE:-$DEFAULT_ADAPTIVE_DEINTERLACE}"
ADAPTIVE_INTL_THRES="${ADAPTIVE_INTL_THRES:-$DEFAULT_ADAPTIVE_INTL_THRES}"
FORCE_DEINTERLACE="${FORCE_DEINTERLACE:-$DEFAULT_FORCE_DEINTERLACE}"
DEINTERLACER="${DEINTERLACER:-$DEFAULT_DEINTERLACER}"
DEINTERLACE_RATE="${DEINTERLACE_RATE:-$DEFAULT_DEINTERLACE_RATE}"
DETECT_CROP="${DETECT_CROP:-$DEFAULT_DETECT_CROP}"
DETECT_PULLDOWN="${DETECT_PULLDOWN:-$DEFAULT_DETECT_PULLDOWN}"
# Set by the analysis when detect_telecine reports film-interlaced: suppresses
# field-rate (bob) output for sources whose fields pair up into film frames.
FILM_RATE_LOCK="false"
# Set only while retrying an episode after the hardware path failed; forces
# encoder selection to software for that one attempt.
SOFTWARE_RETRY="false"
# Count of episodes that fell back to software, reported in the run summary so a
# systematically broken hardware path is visible rather than buried in scrollback.
SOFTWARE_RETRY_COUNT=0
# Encoder chosen by the most recent build_ffmpeg_command, so the retry logic
# doesn't have to pattern-match the assembled command line.
FFMPEG_ENCODER=""
# First pass of a two-pass libx265 encode (empty for single-pass encodes);
# built alongside FFMPEG_CMD and run before it.
FFMPEG_PASS1_CMD=()
# For a two-pass encode with variable-frame-rate output: what run_built_command
# needs to correct the pass-2 target once pass 1 has counted the real frames.
TWO_PASS_VFR_FIX=""   # "TARGET_KBPS NOMINAL_FPS SEGMENT_SECONDS", or empty
# Per-run caches, filled in the parent shell (helpers run in $() subshells
# read them but can't write them back):
#   PROBE_CACHE    file -> ffprobe -show_format -show_streams -show_chapters text
#   ANALYSIS_CACHE file -> crop + field-processing chain from analyze_video, so
#                  chapter-split segments and software retries of the same
#                  source don't repeat a multi-minute analysis
#   VAINFO_OUTPUT  vainfo for $VAAPI_DEVICE, queried once per run
declare -A PROBE_CACHE=()
declare -A ANALYSIS_CACHE=()
VAINFO_OUTPUT=""
VAINFO_LOADED="false"
# Set by normalize_source when the source is a Blu-ray BDMV folder.
BD_SOURCE="false"
# Run totals for the exit status: finding nothing to do is a failure.
EPISODES_FOUND=0
IVTC_MODE="${IVTC_MODE:-$DEFAULT_IVTC_MODE}"
FIELDMATCH_MODE="${FIELDMATCH_MODE:-$DEFAULT_FIELDMATCH_MODE}"
SPLIT_CHAPTERS="${SPLIT_CHAPTERS:-$DEFAULT_SPLIT_CHAPTERS}"
CHAPTERS_PER_EPISODE="${CHAPTERS_PER_EPISODE:-$DEFAULT_CHAPTERS_PER_EPISODE}"

BD_MIN_DURATION="${BD_MIN_DURATION:-$DEFAULT_BD_MIN_DURATION}"

OUTPUT_DIR="${OUTPUT_DIR:-$DEFAULT_OUTPUT_DIR}"
CONTAINER="${CONTAINER:-$DEFAULT_CONTAINER}"

# Backward compatibility: Check for old VIDEO_EXTENSIONS variable name
if [[ -n "${VIDEO_EXTENSIONS:-}" ]]; then
	echo "Warning: VIDEO_EXTENSIONS is deprecated. Please use INPUT_VIDEO_EXTENSIONS instead." >&2
	INPUT_VIDEO_EXTENSIONS="${VIDEO_EXTENSIONS}"
fi
INPUT_VIDEO_EXTENSIONS="${INPUT_VIDEO_EXTENSIONS:-$DEFAULT_INPUT_VIDEO_EXTENSIONS}"
FFMPEG_LOGLEVEL="${FFMPEG_LOGLEVEL:-$DEFAULT_FFMPEG_LOGLEVEL}"
FFMPEG_ANALYZEDURATION="${FFMPEG_ANALYZEDURATION:-$DEFAULT_FFMPEG_ANALYZEDURATION}"
FFMPEG_PROBESIZE="${FFMPEG_PROBESIZE:-$DEFAULT_FFMPEG_PROBESIZE}"
FFMPEG_ANALYZEDURATION_HEADER="${FFMPEG_ANALYZEDURATION_HEADER:-$DEFAULT_FFMPEG_ANALYZEDURATION_HEADER}"
FFMPEG_PROBESIZE_HEADER="${FFMPEG_PROBESIZE_HEADER:-$DEFAULT_FFMPEG_PROBESIZE_HEADER}"

# ════════════════════════════════════════════════════════════════════════════
# FUNCTIONS
# ════════════════════════════════════════════════════════════════════════════

show_help() {
	cat << EOF
${BOLDBLUE}════════════════════════════════════════════════════════════════════════════${RESET}
${BOLD}  Transcode Monster v${SCRIPT_VERSION}${RESET}
  Universal video transcoding script with automatic series/movie detection
${BOLDBLUE}════════════════════════════════════════════════════════════════════════════${RESET}

${BOLDBLUE}USAGE${RESET}
  transcode-monster.sh [options] ${YELLOW}<source>${RESET} [${YELLOW}output_dir${RESET}]
  transcode-monster.sh [options] -O ${YELLOW}output_dir${RESET} ${YELLOW}<source>${RESET}...

${BOLDBLUE}ARGUMENTS${RESET}
  ${GREEN}source${RESET}                 Source directory or file(s) to transcode
  ${GREEN}output_dir${RESET}             Output directory (default: ${DEFAULT_OUTPUT_DIR})

  Without -O, a second positional argument is the output directory (unless
  it is an existing file). With three or more, the last is the output only
  when it is an existing directory and everything before it is a file, so
  an unquoted glob plus an output dir still works. Anything else is
  ambiguous and is refused — use -O.

${BOLDBLUE}GENERAL OPTIONS${RESET}
  ${GREEN}-h${RESET}, ${GREEN}--help${RESET}             Show this help message
  ${GREEN}-v${RESET}, ${GREEN}--version${RESET}          Show version information
  ${GREEN}-O${RESET}, ${GREEN}--output-dir${RESET} ${YELLOW}DIR${RESET}   Output directory; every positional argument is then a source
  ${GREEN}--${RESET}                     End of options (for source paths beginning with '-')
  ${GREEN}-t${RESET}, ${GREEN}--type${RESET} ${YELLOW}TYPE${RESET}        Override auto-detection: ${CYAN}series${RESET} or ${CYAN}movie${RESET}
  ${GREEN}-n${RESET}, ${GREEN}--name${RESET} ${YELLOW}NAME${RESET}        Set content title (e.g., "Firefly" or "Dune")
  ${GREEN}-y${RESET}, ${GREEN}--year${RESET} ${YELLOW}YEAR${RESET}        Append year to title (e.g., 1984 for movies; 1959 for reboots)
  ${GREEN}-s${RESET}, ${GREEN}--season${RESET} ${YELLOW}NUM${RESET}       Process only a specific season (default: all seasons)
  ${GREEN}-e${RESET}, ${GREEN}--episode${RESET} ${YELLOW}NUM${RESET}      Process only a specific episode in series mode
  ${GREEN}-d${RESET}, ${GREEN}--dry-run${RESET}          Show what would be processed without encoding
      ${GREEN}--copy-only${RESET}, ${GREEN}--remux${RESET}
			 Remux instead of encode: copy the source video and audio
			 streams as-is, but still pick the right tracks, set
			 dispositions, and name the output. For sources that are
			 already well-encoded but badly mastered or named.
  ${GREEN}-o${RESET}, ${GREEN}--overwrite${RESET}        Overwrite existing output files

${BOLDBLUE}VIDEO ENCODING${RESET}
  ${GREEN}-q${RESET}, ${GREEN}--quality${RESET} ${YELLOW}NUM${RESET}      CQP/CRF quality value (default: ${DEFAULT_QUALITY})
			 Lower = better quality / higher = smaller files
			 Archival / high / standard:
			   8-bit 18-19 / 20-21 / 22-23   10-bit 20-21 / 22-23 / 24-25
			   12-bit 22-23 / 24-25 / 26-27
			 hevc_vaapi takes an integer QP; fractions are rounded
  ${GREEN}--target-size${RESET} ${YELLOW}SIZE${RESET}    Make the whole output file fit SIZE (movie mode), e.g.
			 ${CYAN}7.5G${RESET}, ${CYAN}700M${RESET} (binary, as ls -h shows) or ${CYAN}4GB${RESET} (decimal, as
			 drives are labelled). Audio, subtitles and attachments
			 are predicted from the source; video gets the rest,
			 less a 1.5% margin. Exact with --codec libx265 (two
			 passes); best effort on hevc_vaapi, with a warning
  ${GREEN}--bitrate${RESET} ${YELLOW}RATE${RESET}        Target an average video bitrate instead of constant
			 quality (e.g. ${CYAN}8M${RESET}, ${CYAN}6500k${RESET}); overrides -q. libx265 runs two
			 passes; hevc_vaapi has no two-pass mode and uses
			 single-pass VBR (peaks up to 2x). Constant quality is
			 usually the better archive choice — use this when a
			 title needs to land near a known-good rate
  ${GREEN}-c${RESET}, ${GREEN}--codec${RESET} ${YELLOW}CODEC${RESET}      Video codec (default: ${DEFAULT_VIDEO_CODEC})
			 ${CYAN}auto${RESET}       hevc_vaapi unless the GPU can't encode the source
			 ${CYAN}hevc_vaapi${RESET} Hardware encoding — fastest
			 ${CYAN}libx265${RESET}    Software encoding — maximum quality/compatibility
  ${GREEN}--preset${RESET} ${YELLOW}PRESET${RESET}         libx265 software encoding preset (default: ${DEFAULT_PRESET})
			 ultrafast  superfast  veryfast  faster  fast
			 medium  slow  slower  veryslow  placebo
  ${GREEN}--tune${RESET} ${YELLOW}TUNE${RESET}             libx265 tuning preset (default: none)
			 ${CYAN}fastdecode${RESET}  Optimize for low-power playback (Pi, smart TVs, older
				      devices); automatically limits B-frames to 1
			 ${CYAN}grain${RESET}       Preserve film grain
			 ${CYAN}animation${RESET}   Optimize for sharp edges and flat colors
			 ${CYAN}psnr${RESET}  ${CYAN}ssim${RESET}  ${CYAN}zerolatency${RESET}
  ${GREEN}-b${RESET}, ${GREEN}--bframes${RESET} ${YELLOW}NUM${RESET}      B-frame count: 0-4+ (default: ${DEFAULT_BFRAMES})
			 0 = max compatibility / 1-2 = balanced / 3-4 = best compression
			 Higher values increase decode complexity on low-power devices
			 Automatically set to 1 when --tune fastdecode is active
			 ${YELLOW}NOTE:${RESET} Silently ignored by hevc_vaapi on all AMD GPUs (VCN 1-5);
			 only effective with libx265 or non-AMD VAAPI hardware

${BOLDBLUE}HARDWARE ACCELERATION${RESET}
  ${GREEN}--device${RESET} ${YELLOW}PATH${RESET}           VAAPI render device (default: ${DEFAULT_VAAPI_DEVICE})
  ${GREEN}--compression-level${RESET} ${YELLOW}N${RESET}  Hardware encoder compression level: 0-7 (default: ${DEFAULT_VAAPI_COMPRESSION_LEVEL})
			 0 = fastest / largest files
			 4 = balanced — ~5x faster than software, comparable file sizes
			 7 = slowest / smallest files (still faster than software)
			 Meaningful on Intel; ~1% gain on AMD with Mesa 25.2+, a
			 no-op on older Mesa; driver-dependent elsewhere
  VAAPI_LOW_POWER (config): auto picks the low-power entrypoint only
			 when vainfo shows it is the only HEVC encoder (Intel Arc)

${BOLDBLUE}BIT DEPTH & COLOR SPACE${RESET}
  ${GREEN}--upgrade-8bit${RESET}         Upgrade 8-bit sources to 10-bit (default: enabled)
			 Benefits: reduced banding, ~10-15% smaller files, no visible loss
  ${GREEN}--no-upgrade-8bit${RESET}      Encode at source bit depth (disable 8→10-bit upgrade)
  ${GREEN}--downgrade-12bit${RESET}      Downgrade 12-bit to 10-bit for hardware compat/speed
			 Benefits: enables GPU encoding, ~20% smaller, minimal quality loss
  ${GREEN}--no-downgrade-12bit${RESET}   Preserve 12-bit sources at native depth (default)
  ${GREEN}--colorspace${RESET} ${YELLOW}SPACE${RESET}      Color space handling (default: auto)
			 ${CYAN}auto${RESET}   Detect from metadata; preserve HDR automatically
			 ${CYAN}bt709${RESET}  Force BT.709 (HD standard)
			 ${CYAN}bt601${RESET}  Force BT.601 (SD standard)
			 ${CYAN}hdr${RESET}    Preserve HDR metadata (HDR10, HLG, BT.2020)
			 ${CYAN}none${RESET}   Disable conversion (use source color space as-is)

${BOLDBLUE}VIDEO PROCESSING${RESET}
  ${GREEN}--no-crop${RESET}              Disable automatic black bar crop detection
  ${GREEN}--no-deinterlace${RESET}       Disable automatic interlacing detection
  ${GREEN}--force-deinterlace${RESET}    Force deinterlacing even on progressive content
  ${GREEN}--adaptive-deinterlace${RESET} Only deinterlace frames flagged as interlaced
			 Useful for mixed content: film transfers with interlaced title
			 cards, or compilations assembled from multiple sources
  ${GREEN}--deinterlacer${RESET} ${YELLOW}FILTER${RESET}  Deinterlacing filter (default: ${DEFAULT_DEINTERLACER})
			 ${CYAN}bwdif${RESET}  Motion-adaptive — best for grainy, noisy or heavily
				  compressed sources and slow-moving material
			 ${CYAN}nnedi${RESET}  Neural network spatial — best for clean, motion-heavy
				  sources (pans, scrolls); sharpens noise into detail
			 ${CYAN}yadif${RESET}  Older and faster — previews and fallback
			 ${CYAN}auto${RESET}   Profile the source and pick (default). nnedi for clean
				  high-motion material where the temporal path is unusable
				  and spatial reconstruction is all that is left; bwdif
				  otherwise. Falls back automatically if nnedi is missing.
  ${GREEN}--deinterlace-rate${RESET} ${YELLOW}RATE${RESET}  Output rate when deinterlacing true interlaced video
			 ${CYAN}auto${RESET}   Field-rate for NTSC video (60i→60p), frame-rate for PAL/unknown
			 ${CYAN}field${RESET}  Always double-rate (one frame per field — smoothest motion)
			 ${CYAN}frame${RESET}  Always single-rate (one frame per frame — preserves source fps)
			 Telecined film is inverse-telecined regardless of this setting.
  ${GREEN}--adaptive-intl-thres${RESET} ${YELLOW}N${RESET}  Ratio threshold for the interlace detection that drives
			 --adaptive-deinterlace (default 1.04). Lower values mark
			 more frames interlaced; the useful range is roughly 1.01
			 to 1.04. A value below 1.0 marks every frame, and is
			 treated as plain deinterlacing.
  ${GREEN}--no-pulldown${RESET}          Disable 3:2 pulldown / inverse telecine detection
  ${GREEN}--force-ivtc${RESET}           Inverse telecine unconditionally, skipping detection.
			 For film masters whose cadence was shredded by video
			 editing (re-cut anime OVAs) — the source looks combed
			 on nearly every frame and no statistic separates it
			 from true interlaced video, but it is still 24fps film.
  ${GREEN}--scan-ivtc${RESET}            Run the telecine scan even when the frame-rate prior
			 would skip it (e.g. a PAL or oddly-flagged film master).
			 The cadence test still gates: a genuinely progressive
			 source is left alone. Auto already scans at any resolution.
  ${GREEN}--pulldown${RESET} ${YELLOW}MODE${RESET}        Explicit form of the above
			 ${CYAN}auto${RESET}   detect and decide (default)
			 ${CYAN}scan${RESET}   detect even on non-NTSC rates
			 ${CYAN}always${RESET} skip detection, always inverse telecine
			 ${CYAN}never${RESET}  skip detection, never inverse telecine
  ${GREEN}--ivtc-mode${RESET} ${YELLOW}MODE${RESET}       How to drop pulldown duplicates after inverse telecine
			 ${CYAN}adaptive${RESET} mpdecimate + VFR — keeps unique frames in mixed
				  film/video sources (anime OVAs); no judder (default)
			 ${CYAN}fixed${RESET}    decimate + 23.976 CFR — exact, best for uniform
				  film and players that require constant frame rate
  ${GREEN}--fieldmatch-mode${RESET} ${YELLOW}MODE${RESET} fieldmatch matching thoroughness during inverse telecine
			 ${CYAN}pc_n${RESET}    current+next field combos + 5th-field check (default)
			 ${CYAN}pcn_ub${RESET}  also tries previous-field combos — most exhaustive,
				  fewer orphans on mixed-cadence anime, slight mismatch risk
  ${GREEN}--split-chapters${RESET}       Force chapter splitting for multi-episode files
  ${GREEN}--no-split-chapters${RESET}    Process file as a single video (no chapter splitting)
  ${GREEN}--chapters-per-episode${RESET} ${YELLOW}N${RESET}
			 Group N chapters per episode (default: auto-detect optimal)

${BOLDBLUE}AUDIO & LANGUAGE${RESET}
  ${GREEN}--language${RESET} ${YELLOW}LANG${RESET}         Preferred language, ISO 639-2 code (default: ${DEFAULT_LANGUAGE})
			 Comma-separated for multilingual: ${CYAN}eng,spa,fra${RESET}
			 First code in the list takes priority for subtitle selection
  ${GREEN}--original-lang${RESET} ${YELLOW}LANG${RESET}    Original language mode — original audio + subtitles
			 in the default language (e.g., ${CYAN}--original-lang jpn${RESET} for anime)
  ${GREEN}--all-audio${RESET}            Keep all audio tracks (bypass language filtering)

  Language filtering (enabled by default) keeps: tracks matching LANGUAGE, commentary
  tracks, and 'und' (undetermined). Foreign overdubs are excluded automatically.

${BOLDBLUE}OUTPUT${RESET}
  ${GREEN}--bulk-movies${RESET}          Process all video files in a directory as separate movies
			 Default movie mode picks the longest file in a directory only

${BOLDBLUE}ENCODER NOTES${RESET}
  Hybrid encoding stays on hardware (hevc_vaapi) wherever the GPU can encode
  the source, and falls back to software (libx265) only when it can't. If a
  hardware encode fails mid-file, that file is retried once in software.

  ${CYAN}Software fallback triggers:${RESET}
    A bit depth the GPU has no HEVC *encode* entrypoint for (checked with
    vainfo against --device), no HEVC encode support at all, or dvvideo.
    Chroma format, resolution, color metadata and interlacing do not
    matter: the CPU filter chain converts to 4:2:0 and does all field
    processing before frames are uploaded to the GPU.

  ${CYAN}Software encoding (libx265) provides:${RESET}
    Comprehensive color space handling, chroma subsampling correction, reduced
    system priority via nice/ionice, and automatic CPU thread pool maximization.
    Use --preset to trade encoding speed for quality.

  ${CYAN}Color space handling:${RESET}
    HDR content (HDR10, HLG, BT.2020) is detected and preserved automatically.
    Dolby Vision enhancement layers are stripped; only the HDR10 base layer is
    preserved — keep original files if you have DV-capable playback hardware.
    Legacy color spaces are converted to BT.709 (HD) or BT.601 (SD ≤576p),
    at the output bit depth. Untagged sources are not converted; the output
    is tagged BT.601 (SD) or BT.709 (HD) by convention.

  ${CYAN}B-frames:${RESET}
    Improve compression by referencing both past and future frames. AMD hevc_vaapi
    silently ignores -bf across all VCN generations (1 through 5, RDNA 4 included).
    B-frames are only effective with libx265. Higher counts increase decode complexity
    and may not play smoothly on low-power devices (smart TVs, Raspberry Pi, etc.).

${BOLDBLUE}AUDIO ENCODING${RESET}
  The first audio track is copied as-is (e.g., for passthrough to an A/V receiver).
  Blu-ray PCM (pcm_bluray) is converted to FLAC, as PCM is unsupported in MKV.
  Secondary tracks already in an efficient lossy format (Opus, AAC, MP3, Vorbis)
  are copied untouched to avoid generational quality loss. All other secondary
  tracks are encoded to AAC at channel-appropriate bitrates. With the default
  AUDIO_PROFILE="auto", HE-AAC is used where it is efficient (low bitrate per
  channel) and AAC-LC where LC is the transparent choice:

    Mono:     96 kbps LC     Stereo:  128 kbps LC
    5.1:     192 kbps HE     7.1+:    256 kbps HE

  Set AUDIO_PASSTHROUGH_CODECS in the config to change which formats are copied
  (e.g., add ac3/eac3/dts to keep them bit-for-bit instead of downsizing them).
  Language filtering keeps tracks matching LANGUAGE, commentary tracks, and 'und'.
  Use --all-audio to disable filtering and keep every track.

${BOLDBLUE}SUBTITLE HANDLING${RESET}
  Subtitles in LANGUAGE are kept and converted to MKV-compatible formats. Which
  track is enabled by default depends on the audio:

    ${CYAN}Foreign audio${RESET}  A full subtitle track is enabled by default so all dialogue
		   is translated (forced-only tracks are used only as a fallback).
    ${CYAN}Native audio${RESET}   A forced/signs track is enabled (disposition default+forced)
		   so intentional foreign-language scenes and on-screen signage
		   still get translated — e.g. the Mandarin scenes in "Revolver".
		   Full subtitles are not auto-enabled. Disable via
		   FORCED_SUBS_ON_NATIVE_AUDIO="false".

  Forced tracks are detected by the 'forced' disposition flag, then by title
  (forced/signs/songs), then, if still ambiguous, by cue density (few cues per
  minute = forced). Density reads the container's cue-count metadata when present
  (instant), so it adds no measurable cost to a normal run. Tune or disable via
  SUBTITLE_FORCED_DETECT_DENSITY and SUBTITLE_FORCED_MAX_EVENTS_PER_MIN. For the
  rare long file with no such metadata, set SUBTITLE_FORCED_DEEP_SCAN="true" to
  count cues by demuxing the stream (accurate but slow on large network sources).

${BOLDBLUE}INPUT FORMATS${RESET}
  ${CYAN}Recommended:${RESET}  MKV, MP4, M4V — best metadata support
  ${CYAN}Legacy:${RESET}       AVI, MPEG, MPG — limited metadata; may pull in extra tracks
  ${CYAN}Disc/stream:${RESET}  TS, M2TS — Blu-ray transport streams
  ${CYAN}Other:${RESET}        MOV (QuickTime), WebM, FLV, WMV, ASF, VOB (DVD), OGV

  Output is always MKV for maximum compatibility and metadata support.
  Attachments (e.g. fonts for ASS subtitles) are carried over. Subtitle
  codecs MKV can't hold are converted to SRT where ffmpeg can decode them
  (mov_text, WebVTT, raw text) and dropped otherwise (closed captions,
  teletext, TTML, BD TextST), with a note naming the codec.

${BOLDBLUE}CONTENT DETECTION${RESET}
  Series is detected from S#D# directories, _S#_D# naming, "Season #" or
  "Disc #" subdirectories, "Season #" paths, or more than one video file.
  Movie mode is used for single files or directories without series markers.
  A Blu-ray BDMV folder is treated as a movie when one title clearly
  dominates (at least an hour and twice the next longest); its longest
  title is used. Seamless-branching films split across several m2ts files
  need a MakeMKV rip instead.

  ${CYAN}Series naming patterns:${RESET}
    /path/to/Show/S1D1/    /path/to/Show_S1_D1/    /path/to/Show/Season 1/
    /path/to/Show/Season 1/Disc 1/

  ${CYAN}Season & episode detection:${RESET}
    Season and episode are read from the most specific source available: the
    file's own name first (S02E05, S02_E05, 2x05, "Season 2"), then its disc/
    season directory, then context. This means a flat folder whose season lives
    only in the filenames (Show_S01_E01 … Show_S02_E27) is split into the right
    seasons instead of being lumped together, and mixed layouts — some seasons
    pooled in one folder, others in S#D# disc dirs — are handled in one pass.
    Episodes are numbered by their parsed value when those are unambiguous, so a
    set with a missing episode keeps canonical numbering rather than renumbering;
    unparseable or duplicated sets fall back to sorted position.

  ${CYAN}Disc continuation:${RESET}
    SHOW_S1_D1, SHOW_S1_D2, SHOW_D3, SHOW_D4 — discs without a season number
    after a numbered season are automatically detected as continuations.

  ${CYAN}Output naming:${RESET}
    Series:  Show Name - S01E01.mkv
    Movie:   Movie Name (1984).mkv

${BOLDBLUE}CONFIG FILE${RESET}
  ${CYAN}${CONFIG_FILE}${RESET}

  All settings use bash variable syntax. Priority: defaults < config < CLI args.

  ${CYAN}Common settings:${RESET}
    QUALITY="20.6"                         # Default optimized for 10-bit
    VIDEO_CODEC="hevc_vaapi"
    PRESET="medium"
    X265_TUNE="fastdecode"                 # For low-power playback devices
    OUTPUT_DIR="/path/to/videos"
    AUDIO_BITRATE_STEREO="128k"
    AUDIO_BITRATE_SURROUND="192k"
    AUDIO_PASSTHROUGH_CODECS="opus aac mp3 vorbis"  # Copy these secondary tracks as-is
    FORCED_SUBS_ON_NATIVE_AUDIO="true"     # Auto-enable forced/signs subs on native-audio films
    ADAPTIVE_DEINTERLACE="true"
    INPUT_VIDEO_EXTENSIONS="mkv mp4 m4v avi"

  ${CYAN}FFmpeg verbosity (config file only):${RESET}
    FFMPEG_LOGLEVEL           Output level (default: warning)
			      quiet  panic  fatal  error  warning  info  verbose  debug
			      The progress indicator (-stats) is always enabled.
    FFMPEG_ANALYZEDURATION    Microseconds to analyze input (default: 120000000 = 2 min)
    FFMPEG_PROBESIZE          Bytes to probe for stream info (default: 128000000 = 128 MB)
			      Applied to scanning containers only (mpg, mpeg, ts,
			      m2ts, vob), which have no global header and can
			      introduce a stream minutes in. Probesize is the
			      binding limit on high-bitrate sources: 128 MB is
			      ~170s of DVD but only ~26s of 40 Mbps Blu-ray, so
			      raise both together or neither.
    FFMPEG_ANALYZEDURATION_HEADER   Microseconds for header containers (default: 10000000 = 10s)
    FFMPEG_PROBESIZE_HEADER   Bytes for header containers (default: 8000000 = 8 MB)
			      Applied to mkv, mp4, avi and friends, which declare
			      every track up front. Codec, language, disposition
			      and video geometry resolve from the header at any
			      budget, so a deep probe here only costs startup I/O.

			      "Could not find codec parameters ... unspecified
			      size" on a PGS track is expected on Blu-ray rips and
			      is not worth chasing: the subtitle canvas size lives
			      in the cue packets, and a sparse forced track may not
			      fire a cue for forty minutes. Nothing here uses that
			      geometry — PGS is stream-copied and players read it
			      at render time. Ignore ffmpeg's "Consider increasing"
			      advice for this case.

${BOLDBLUE}EXAMPLES${RESET}
  ${CYAN}# Auto-detect everything from a disc directory${RESET}
  transcode-monster.sh "/path/to/Firefly/S1D1"

  ${CYAN}# Transcode a specific file or glob${RESET}
  transcode-monster.sh "/path/to/rips/movie.mkv" "/path/to/movies"
  transcode-monster.sh "/path/to/rips/episode_*.mkv" "/path/to/tv"

  ${CYAN}# Explicit series name and output directory${RESET}
  transcode-monster.sh -n "Firefly" "/path/to/rips/S1D1" "/path/to/tv/Firefly"

  ${CYAN}# Movie with year${RESET}
  transcode-monster.sh -t movie -n "Dune" -y 1984 "/path/to/rips/dune"

  ${CYAN}# Series with year (reboots/disambiguation)${RESET}
  transcode-monster.sh -n "The Twilight Zone" -y 1959 "/path/to/rips/twilight/"

  ${CYAN}# Only transcode a specific season${RESET}
  transcode-monster.sh -s 2 "/path/to/rips/disc1" "/path/to/tv/House"

  ${CYAN}# Only transcode a specific episode${RESET}
  transcode-monster.sh -s 1 -e 3 "/path/to/tv/Show/"

  ${CYAN}# Custom quality, disable crop detection${RESET}
  transcode-monster.sh -q 21 --no-crop "/path/to/rips"

  ${CYAN}# Mixed progressive/interlaced content (film with interlaced title cards)${RESET}
  transcode-monster.sh --adaptive-deinterlace "/path/to/rips/ctd.mkv"

  ${CYAN}# Clean animation with pans and scrolls — neural network deinterlacer${RESET}
  transcode-monster.sh --deinterlacer nnedi "/path/to/The Maxx/"

  ${CYAN}# Explicit output directory; every positional is then a source${RESET}
  transcode-monster.sh -O "/path/to/tv/Firefly" /path/to/rips/Firefly/S1D*

  ${CYAN}# Anime: original audio with subtitles in the default language${RESET}
  transcode-monster.sh --original-lang jpn "/path/to/anime/Cowboy Bebop/"

  ${CYAN}# Default language override${RESET}
  transcode-monster.sh --language spa "/path/to/series/La Casa de Papel/"

  ${CYAN}# Bulk movie transcoding from a directory${RESET}
  transcode-monster.sh --bulk-movies "/path/to/movies/rips/" "/path/to/output/"

  ${CYAN}# UHD/HDR content (HDR detected and preserved automatically)${RESET}
  transcode-monster.sh "/path/to/uhd/Ghost in the Shell/" "/path/to/movies/"

EOF
}

show_version() {
	echo "Transcode Monster v${SCRIPT_VERSION}"
}

# ─────────────────────────────────────────────────────────────────────────
# Probe cache. One ffprobe per file (format + top-level streams + chapters)
# replaces the dozens of single-field ffprobe calls an episode used to make,
# each of which reopened the file — and on TS/VOB re-read the probe window.
#
# -show_streams lists top-level streams only, never the per-program copies, so
# indexing by stream type here is exact on MPEG-TS (see count_streams' history).
#
# Load in the PARENT shell before any $()-wrapped helper needs the file: those
# helpers inherit the cache but can't add to it. A helper that finds nothing
# cached falls back to a direct ffprobe, so a missed load costs speed, not
# correctness.
# ─────────────────────────────────────────────────────────────────────────
probe_cache_load() {
	local f="$1"
	[[ -n "${PROBE_CACHE[$f]+x}" ]] && return 0
	PROBE_CACHE[$f]=$(ffprobe -v quiet -show_format -show_streams -show_chapters "$f" 2>/dev/null || true)
}

probe_raw() {
	local f="$1"
	if [[ -n "${PROBE_CACHE[$f]+x}" ]]; then
		printf '%s\n' "${PROBE_CACHE[$f]}"
	else
		ffprobe -v quiet -show_format -show_streams -show_chapters "$f" 2>/dev/null || true
	fi
}

# One field of one stream (or of the format section).
#   $2 spec : "format", or TYPE:INDEX with TYPE one of v a s t d. Video indexing
#             skips attached pictures (cover art), matching ffmpeg's 0:V:N.
#   $3 key  : e.g. codec_name, TAG:language, DISPOSITION:forced. A trailing '*'
#             matches a key prefix case-insensitively (TAG:NUMBER_OF_FRAMES*
#             finds the language-suffixed MakeMKV statistics tag).
#             side_data_type returns every side-data type joined with ';'.
# Echoes the value, or nothing. ffprobe's "N/A" is returned as nothing.
probe_value() {
	local file="$1" spec="$2" key="$3"
	probe_raw "$file" | awk -v spec="$spec" -v key="$key" '
	function typeletter(t) {
		if (t == "video") return "v"; if (t == "audio") return "a"
		if (t == "subtitle") return "s"; if (t == "attachment") return "t"
		if (t == "data") return "d"; return "?"
	}
	function lookup(   k, want) {
		if (key ~ /\*$/) {
			want = tolower(substr(key, 1, length(key) - 1))
			for (k in kv) if (index(tolower(k), want) == 1) return kv[k]
			return ""
		}
		return (key in kv) ? kv[key] : ""
	}
	function emit(v) { if (v == "N/A") v = ""; print v; found = 1; exit }
	BEGIN {
		if (spec == "format") { want_type = "format" }
		else { split(spec, p, ":"); want_type = p[1]; want_idx = p[2] + 0 }
		seen["v"] = seen["a"] = seen["s"] = seen["t"] = seen["d"] = 0
	}
	/^\[(STREAM|FORMAT)\]$/ { split("", kv); inblk = 1; next }
	/^\[SIDE_DATA\]$/ || /^\[\/SIDE_DATA\]$/ { next }
	/^\[\/STREAM\]$/ {
		inblk = 0
		t = typeletter(kv["codec_type"])
		if (t == "v" && kv["DISPOSITION:attached_pic"] == "1") next
		if (t == want_type) { if (seen[t] == want_idx) emit(lookup()); seen[t]++ }
		next
	}
	/^\[\/FORMAT\]$/ { inblk = 0; if (want_type == "format") emit(lookup()); next }
	inblk {
		eq = index($0, "="); if (eq == 0) next
		k = substr($0, 1, eq - 1); v = substr($0, eq + 1)
		if (k == "side_data_type") { kv[k] = (k in kv) ? kv[k] ";" v : v; next }
		if (!(k in kv)) kv[k] = v
	}'
}

# Count the streams of a type (v excludes attached pictures).
probe_count() {
	local file="$1" type="$2"
	probe_raw "$file" | awk -v want="$type" '
	/^\[STREAM\]$/ { t = ""; pic = 0; next }
	/^codec_type=/ { t = substr($0, 12) }
	/^DISPOSITION:attached_pic=1$/ { pic = 1 }
	/^\[\/STREAM\]$/ {
		l = (t == "video") ? "v" : (t == "audio") ? "a" : (t == "subtitle") ? "s" : (t == "attachment") ? "t" : (t == "data") ? "d" : "?"
		if (l == "v" && pic) next
		if (l == want) n++
	}
	END { print n + 0 }'
}

# One line per stream of a type, holding that stream's value for key (empty
# line when absent), so line N is stream TYPE:N.
probe_list() {
	local file="$1" type="$2" key="$3" n i
	n=$(probe_count "$file" "$type")
	for ((i = 0; i < n; i++)); do
		probe_value "$file" "${type}:${i}" "$key"
	done
}

# Format duration in seconds ("" when unknown).
get_duration() {
	probe_value "$1" format duration
}

# Chapter start times, one per line.
get_chapter_times() {
	probe_raw "$1" | awk '/^\[CHAPTER\]$/ { c = 1; next } /^\[\/CHAPTER\]$/ { c = 0; next } c && /^start_time=/ { print substr($0, 12) }'
}

get_chapter_count() {
	probe_raw "$1" | grep -c '^\[CHAPTER\]$' || true
}

# ─────────────────────────────────────────────────────────────────────────
# idet output parsing. Several detectors can share one decode when their idet
# instances are told apart by ffmpeg's per-instance log prefix
# ("[Parsed_idet_2 @ 0x...]"), which is the filter's position in the parsed
# graph and therefore deterministic. ffmpeg prints each summary twice — once
# from a throwaway graph during setup, with zeros — so take the last line.
# ─────────────────────────────────────────────────────────────────────────
# Echoes "TFF BFF PROG UNDET" for an instance, or nothing.
idet_counts() {
	local out="$1" inst="$2" line
	line=$(grep -F "[${inst} @" <<<"$out" | grep "Multi frame detection:" | tail -1 || true)
	[[ -n "$line" ]] || return 0
	local t b p u
	t=$(grep -oP 'TFF:\s*\K[0-9]+' <<<"$line" || true)
	b=$(grep -oP 'BFF:\s*\K[0-9]+' <<<"$line" || true)
	p=$(grep -oP 'Progressive:\s*\K[0-9]+' <<<"$line" || true)
	u=$(grep -oP 'Undetermined:\s*\K[0-9]+' <<<"$line" || true)
	[[ "$t" =~ ^[0-9]+$ && "$b" =~ ^[0-9]+$ && "$p" =~ ^[0-9]+$ ]] || return 0
	echo "$t $b $p ${u:-0}"
}

# Echoes "TOP BOTTOM" repeated-field counts for an instance, or nothing.
idet_repeats() {
	local out="$1" inst="$2" line top bot
	line=$(grep -F "[${inst} @" <<<"$out" | grep "Repeated Fields:" | tail -1 || true)
	[[ -n "$line" ]] || return 0
	top=$(grep -oP 'Top:\s*\K[0-9]+' <<<"$line" || true)
	bot=$(grep -oP 'Bottom:\s*\K[0-9]+' <<<"$line" || true)
	[[ "$top" =~ ^[0-9]+$ && "$bot" =~ ^[0-9]+$ ]] || return 0
	echo "$top $bot"
}

# ─────────────────────────────────────────────────────────────────────────
# VAAPI capability. vainfo is queried once per run, against the configured
# device: plain `vainfo` reports the default device, which on a two-GPU host
# may not be the one the encode will use.
# ─────────────────────────────────────────────────────────────────────────
load_vainfo() {
	[[ "$VAINFO_LOADED" == "true" ]] && return 0
	VAINFO_LOADED="true"
	if command -v vainfo >/dev/null 2>&1; then
		VAINFO_OUTPUT=$(vainfo --display drm --device "$VAAPI_DEVICE" 2>/dev/null || true)
	fi
}

# Which HEVC encode entrypoint the GPU offers for a profile (Main, Main10,
# Main12). Echoes "full", "lp" (low-power only, e.g. Intel Arc), or "none".
# Matches the *encode* entrypoint specifically: a decode-only profile
# (VAEntrypointVLD — Polaris and Main10, for instance) must not count.
vaapi_encode_entrypoint() {
	local profile="$1"
	local re_full="VAProfileHEVC${profile}[[:space:]]*:[[:space:]]*VAEntrypointEncSlice([^L]|$)"
	local re_lp="VAProfileHEVC${profile}[[:space:]]*:[[:space:]]*VAEntrypointEncSliceLP"
	if [[ "$VAINFO_OUTPUT" =~ $re_full ]]; then
		echo "full"
	elif [[ "$VAINFO_OUTPUT" =~ $re_lp ]]; then
		echo "lp"
	else
		echo "none"
	fi
}

# Parse episode number from filename
get_episode_num() {
	local filename="$1"
	local ep_num=""

	# 0. OVA/OAV prefix — normalize OAV→OVA, encode as N-1000 so negatives sort before episodes
	if echo "$filename" | grep -qiP '^O(VA|AV)[\s._\-]'; then
		ep_num=$(echo "$filename" | grep -oP '\d{1,3}' | head -1)
		[[ -n "$ep_num" ]] && { echo $((10#$ep_num - 1000)); return; }
	fi

	# 1. Standard SxxExx / sxx.exx / S1E1 — allow a separator between season and
	#    episode (S01_E06, S01.E06, S01 E06) and 1-or-2 digit season/episode.
	ep_num=$(echo "$filename" | grep -oP '[Ss]\d{1,2}[\s._-]*[Ee]\K\d{1,3}' | head -1)
	[[ -n "$ep_num" ]] && { echo $((10#$ep_num)); return; }

	# 2. NxNN / NNxNN (e.g. 2x07)
	ep_num=$(echo "$filename" | grep -oP '\d{1,2}[xX]\K\d{2,3}' | head -1)
	[[ -n "$ep_num" ]] && { echo $((10#$ep_num)); return; }

	# 3. Episode NNN or ep/ep./epNNN (case-insensitive)
	ep_num=$(echo "$filename" | sed -En 's/.*[Ee]pisode[[:space:]]*([0-9]{2,3}).*/\1/p' | head -1)
	[[ -z "$ep_num" ]] && ep_num=$(echo "$filename" | sed -En 's/.*[Ee][Pp][[:punct:][:space:]]*([0-9]{2,3}).*/\1/p' | head -1)
	[[ -n "$ep_num" ]] && { echo $((10#$ep_num)); return; }

	# 4. NN or NNN at start of filename before a separator (e.g. "01 - Title.mkv")
	ep_num=$(echo "$filename" | grep -oP '^\d{2,3}(?=[\s.\-])' | head -1)
	[[ -n "$ep_num" ]] && { echo $((10#$ep_num)); return; }

	# 5. _NN or _NNN before a dot (e.g. Name_01.extra.mkv)
	ep_num=$(echo "$filename" | grep -oP '(?<=_)\d{2,3}(?=\.)' | head -1)
	[[ -n "$ep_num" ]] && { echo $((10#$ep_num)); return; }

	# 6. _NN directly before .mkv (e.g. Show_07.mkv). Deliberately matches only
	#    an underscore before the digits, NOT the MakeMKV title pattern _tNN
	#    (BGC_t01.mkv, Name_t00.mkv) — there the number is the disc's title index,
	#    not an episode, so those fall through to UNKNOWN and get sequential
	#    numbering by sorted filename instead of inheriting gappy title numbers.
	ep_num=$(echo "$filename" | sed -E 's/.*_([0-9]{2,3})\.mkv$/\1/')
	if [[ -n "$ep_num" && "$ep_num" =~ ^[0-9]{2,3}$ ]]; then
		echo $((10#$ep_num)); return
	fi

	# 7. Bare NN/NNN surrounded by separators (space, hyphen, dot)
	ep_num=$(echo "$filename" | grep -oP '(?<=[\s.\-])\d{2,3}(?=[\s.\-])' | head -1)
	[[ -n "$ep_num" ]] && { echo $((10#$ep_num)); return; }

	echo "UNKNOWN"
}

# Extract a SEASON number from a filename. Echoes the number (no leading zeros)
# or "UNKNOWN". Deliberately conservative — only high-confidence patterns, with
# guards so resolutions (1920x1080), years, and codec tags don't masquerade as
# seasons. This lets a flat directory of "Show_S02_E01.mkv" files be grouped by
# their real season even when the directory layout gives no season hint.
get_season_num() {
	local filename="$1"
	# 1. SxxExx / sxx.exx / S1E1 — season and episode together (highest confidence)
	if [[ "$filename" =~ [Ss]([0-9]{1,2})[[:space:]._-]*[Ee][0-9]{1,3} ]]; then
		echo "$((10#${BASH_REMATCH[1]}))"; return
	fi
	# 2. "Season N" / "Series N" (British), any common separator
	if [[ "$filename" =~ [Ss](eason|eries)[[:space:]._-]*([0-9]{1,2}) ]]; then
		echo "$((10#${BASH_REMATCH[2]}))"; return
	fi
	# 3. NxNN (e.g. 2x07). Guarded: the season digits must not be preceded by a
	#    digit or x, and the episode digits must not be followed by a digit, so
	#    "1920x1080" and similar can't be misread as a season.
	if [[ "$filename" =~ (^|[^0-9xX])([0-9]{1,2})[xX]([0-9]{2,3})($|[^0-9]) ]]; then
		echo "$((10#${BASH_REMATCH[2]}))"; return
	fi
	echo "UNKNOWN"
}

# Assign sequential episode numbers (by alphabetical filename sort) to any
# episode_files[] entries that get_episode_num() could not parse. Fills gaps
# left by known episodes; if all are unknown, assigns 1..N in sorted order.
resolve_unknown_episodes() {
	local unknown_count=0
	local entry ep src

	for entry in "${episode_files[@]}"; do
		IFS='|' read -r _ _ ep src _ _ <<< "$entry"
		[[ "$ep" == "UNKNOWN" ]] && ((unknown_count++)) || true
	done
	[[ $unknown_count -eq 0 ]] && return

	# Collect UNKNOWN source paths: sort regular files alphabetically, OVA/OAV files last
	local -a regular_srcs=() ova_srcs=()
	for entry in "${episode_files[@]}"; do
		IFS='|' read -r _ _ ep src _ _ <<< "$entry"
		if [[ "$ep" == "UNKNOWN" ]]; then
			if basename "$src" | grep -qiP '^OV[AV]\b'; then
				ova_srcs+=("$src")
			else
				regular_srcs+=("$src")
			fi
		fi
	done
	# Version sort, so digit runs compare numerically: plain sort puts S1D10
	# before S1D2, and the disc-10 titles would take disc 2's episode numbers.
	# readarray rather than an unquoted $(...), which would also glob-expand
	# any '*', '?' or '[' in a filename.
	if [[ ${#regular_srcs[@]} -gt 0 ]]; then
		readarray -t regular_srcs < <(printf '%s\n' "${regular_srcs[@]}" | sort -V)
	fi
	if [[ ${#ova_srcs[@]} -gt 0 ]]; then
		readarray -t ova_srcs < <(printf '%s\n' "${ova_srcs[@]}" | sort -V)
	fi
	local -a unknown_srcs=("${regular_srcs[@]+${regular_srcs[@]}}" "${ova_srcs[@]+${ova_srcs[@]}}")

	# Build a set of episode numbers already claimed by parsed entries
	local -A known_eps=()
	for entry in "${episode_files[@]}"; do
		IFS='|' read -r _ _ ep _ _ _ <<< "$entry"
		[[ "$ep" != "UNKNOWN" ]] && known_eps["$ep"]=1
	done

	# Assign the next free episode number to each unknown file in sorted order
	local -A assignment=()
	local next_ep=1
	for src in "${unknown_srcs[@]}"; do
		while [[ -n "${known_eps[$next_ep]:-}" ]]; do ((next_ep++)); done
		assignment["$src"]=$next_ep
		known_eps[$next_ep]=1
		((next_ep++))
	done

	# Rebuild episode_files[] with resolved numbers
	local -a new_episode_files=()
	for entry in "${episode_files[@]}"; do
		IFS='|' read -r disc_num disc_dir ep src start end <<< "$entry"
		if [[ "$ep" == "UNKNOWN" ]]; then
			ep="${assignment[$src]}"
		fi
		new_episode_files+=("$disc_num|$disc_dir|$ep|$src|$start|$end")
	done
	episode_files=("${new_episode_files[@]}")

	echo -e "${YELLOW}  Notice: Could not parse episode number(s) from $unknown_count file(s) — using alphabetical sort order as fallback${RESET}"
}

# ─────────────────────────────────────────────────────────────────────────
# Source metadata priors — cheap reads (from the probe cache) that steer the
# heavier frame-analysis passes below. Reading the nominal rate and field order
# up front lets us skip work (already-progressive film) or route it correctly
# (NTSC video vs PAL film) instead of inferring everything from idet alone.
# ─────────────────────────────────────────────────────────────────────────

# Format a duration in seconds as H:MM:SS (or M:SS under an hour). Display
# only — the seek-time math elsewhere in this file stays in raw seconds.
format_duration() {
	local total_seconds="${1%.*}"  # drop any fractional part
	[[ "$total_seconds" =~ ^[0-9]+$ ]] || { echo "unknown"; return; }

	local h=$((total_seconds / 3600))
	local m=$(((total_seconds % 3600) / 60))
	local s=$((total_seconds % 60))

	if [[ $h -gt 0 ]]; then
		printf '%d:%02d:%02d\n' "$h" "$m" "$s"
	else
		printf '%d:%02d\n' "$m" "$s"
	fi
}

# Nominal frame rate as a decimal (e.g. 23.976, 25.000, 29.970). Echoes "0"
# when it can't be determined.
get_frame_rate() {
	local input="$1"
	local rate
	rate=$(probe_value "$input" v:0 r_frame_rate)
	rate="${rate//[[:space:],]/}"

	if [[ "$rate" =~ ^([0-9]+)/([0-9]+)$ ]]; then
		local num="${BASH_REMATCH[1]}" den="${BASH_REMATCH[2]}"
		[[ "$den" -eq 0 ]] && { echo "0"; return; }
		echo "scale=3; $num/$den" | bc 2>/dev/null || echo "0"
	elif [[ "$rate" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
		echo "$rate"
	else
		echo "0"
	fi
}

# Classify the rate family: ntsc (29.97/30/59.94/60), pal (25/50),
# film (23.976/24), or other. Drives both telecine candidacy and the
# auto deinterlace-rate decision.
classify_frame_rate() {
	local rate="$1"
	# bc echoes 1 when the comparison holds. Bands are deliberately loose to
	# absorb 1000/1001 pulldown (29.970, 23.976, 59.940) and minor rounding.
	if [[ "$(echo "$rate >= 23.5 && $rate <= 24.5" | bc 2>/dev/null)" == "1" ]]; then
		echo "film"
	elif [[ "$(echo "$rate >= 24.9 && $rate <= 25.1" | bc 2>/dev/null)" == "1" ]]; then
		echo "pal"
	elif [[ "$(echo "$rate >= 49.0 && $rate <= 50.1" | bc 2>/dev/null)" == "1" ]]; then
		echo "pal"
	elif [[ "$(echo "$rate >= 29.0 && $rate <= 30.1" | bc 2>/dev/null)" == "1" ]]; then
		echo "ntsc"
	elif [[ "$(echo "$rate >= 59.0 && $rate <= 60.1" | bc 2>/dev/null)" == "1" ]]; then
		echo "ntsc"
	else
		echo "other"
	fi
}

# Map the container's field-order metadata to a fieldmatch/deinterlace order.
# Echoes "tff", "bff", or "" (unknown — caller falls back to its own default).
get_field_order() {
	local input="$1"
	local fo
	fo=$(probe_value "$input" v:0 field_order)
	case "$fo" in
		tt|tb) echo "tff" ;;   # top field first / top coded first
		bb|bt) echo "bff" ;;   # bottom field first / bottom coded first
		*)     echo "" ;;       # progressive or unknown
	esac
}

# Seek times for a multi-point sample, one per line, from fractions of the
# duration. Prints nothing when the duration is unknown.
seek_points() {
	local input="$1"; shift
	local duration pct seek
	duration=$(get_duration "$input")
	duration=${duration//,/}
	[[ "$duration" =~ ^[0-9]+\.?[0-9]*$ ]] || return 0
	for pct in "$@"; do
		seek=$(echo "scale=2; $duration * $pct" | bc 2>/dev/null || true)
		[[ "$seek" == .* ]] && seek="0$seek"   # bc drops the leading zero
		[[ "$seek" =~ ^[0-9]+\.?[0-9]*$ ]] && echo "$seek"
	done
	return 0
}

# ─────────────────────────────────────────────────────────────────────────
# Shared idet survey. Telecine detection, interlacing detection and the
# deinterlacer's motion profile all used to make their own decode passes over
# the same 20/40/60/80% points (and the motion profile two more at 45%). One
# decode per point now feeds all of them: a stock idet and a high-sensitivity
# idet run in series on the same frames — idet only flags frames, it never
# alters them — and are told apart by their log prefixes.
#
# Echoes "TFF BFF PROG UNDET REPEATED SENS_COMBED SENS_TOTAL SAMPLES", where
# the first five are stock-idet totals and SENS_* are the sensitive pass's
# combed and total (TFF+BFF+PROG) counts.
# ─────────────────────────────────────────────────────────────────────────
idet_survey() {
	local input="$1"
	local tt=0 tb=0 tp=0 tu=0 rep=0 sc=0 stot=0 n=0
	local seek out c r s a b p u rt rb
	while read -r seek; do
		out=$(ffmpeg -nostdin -hide_banner -ss "$seek" -i "$input" -map 0:V:0 \
			-vf "idet,idet=intl_thres=${FAINT_COMB_PROBE_THRES}" \
			-frames:v 500 -an -sn -dn -f null - 2>&1 || true)
		c=$(idet_counts "$out" Parsed_idet_0)
		[[ -n "$c" ]] || continue
		read -r a b p u <<<"$c"
		tt=$((tt + a)); tb=$((tb + b)); tp=$((tp + p)); tu=$((tu + u))
		r=$(idet_repeats "$out" Parsed_idet_0)
		if [[ -n "$r" ]]; then
			read -r rt rb <<<"$r"
			rep=$((rep + rt + rb))
		fi
		s=$(idet_counts "$out" Parsed_idet_1)
		if [[ -n "$s" ]]; then
			read -r a b p u <<<"$s"
			sc=$((sc + a + b)); stot=$((stot + a + b + p))
		fi
		n=$((n + 1))
	done < <(seek_points "$input" 0.20 0.40 0.60 0.80)
	echo "$tt $tb $tp $tu $rep $sc $stot $n"
}

# Residual combing after a trial inverse telecine at BOTH field orders, from
# one decode per point (split into two fieldmatch branches). Echoes
# "TFF_RESIDUAL_PCT BFF_RESIDUAL_PCT", or nothing if no point was usable.
#   $2 frames per point; remaining args: seek fractions.
fieldmatch_trial() {
	local input="$1" frames="$2"; shift 2
	local seek out a b ct=0 tt=0 cb=0 tb=0 n=0
	local t1 b1 p1 t2 b2 p2
	while read -r seek; do
		# Mirror the production matcher (same mode) so the measurement reflects
		# what the real chain would actually achieve, then idet the result.
		out=$(ffmpeg -nostdin -hide_banner -ss "$seek" -i "$input" -filter_complex \
			"[0:V:0]split=2[mt][mb];[mt]fieldmatch=order=tff:mode=${FIELDMATCH_MODE}:combmatch=full,idet[ot];[mb]fieldmatch=order=bff:mode=${FIELDMATCH_MODE}:combmatch=full,idet[ob]" \
			-map "[ot]" -frames:v "$frames" -f null - \
			-map "[ob]" -frames:v "$frames" -f null - 2>&1 || true)
		a=$(idet_counts "$out" Parsed_idet_2)
		b=$(idet_counts "$out" Parsed_idet_4)
		[[ -n "$a" && -n "$b" ]] || continue
		read -r t1 b1 p1 _ <<<"$a"
		read -r t2 b2 p2 _ <<<"$b"
		ct=$((ct + t1 + b1)); tt=$((tt + t1 + b1 + p1))
		cb=$((cb + t2 + b2)); tb=$((tb + t2 + b2 + p2))
		n=$((n + 1))
	done < <(seek_points "$input" "$@")
	[[ $n -gt 0 && $tt -gt 0 && $tb -gt 0 ]] || return 0
	echo "$((ct * 100 / tt)) $((cb * 100 / tb))"
}

# Pick the fieldmatch order from a trial's two residuals. Within 2 points the
# orders are equivalent and the container tag (or tff) stands. Echoes
# "ORDER RESIDUAL" and reports an override of the container tag on stderr.
choose_fieldmatch_order() {
	local r_tff="$1" r_bff="$2" tag="$3" tag_known="$4"
	local order residual
	if [[ $((r_tff - r_bff)) -gt 2 ]]; then
		order="bff"; residual="$r_bff"
	elif [[ $((r_bff - r_tff)) -gt 2 ]]; then
		order="tff"; residual="$r_tff"
	else
		order="$tag"
		[[ "$tag" == "bff" ]] && residual="$r_bff" || residual="$r_tff"
	fi
	if [[ "$order" != "$tag" ]]; then
		local what="container tag '${tag}'"
		[[ "$tag_known" != "true" ]] && what="default '${tag}' (container untagged)"
		echo -e "        Field matching order: ${order} (residual tff ${r_tff}% / bff ${r_bff}%) — overrides ${what}" >&2
	fi
	echo "$order $residual"
}

# Quick order check for paths that have already decided "telecine" (strong
# cadence, or forced by the user) and only need the matching order. Echoes it.
pick_fieldmatch_order() {
	local input="$1" tag="$2" tag_known="$3"
	local trial r_tff r_bff order _res
	trial=$(fieldmatch_trial "$input" 300 0.40 0.60)
	if [[ -z "$trial" ]]; then
		echo "$tag"
		return
	fi
	read -r r_tff r_bff <<<"$trial"
	read -r order _res <<<"$(choose_fieldmatch_order "$r_tff" "$r_bff" "$tag" "$tag_known")"
	echo "$order"
}

# Residual combing left after a frame-rate deinterlace at each parity, from one
# decode (split). Deinterlacing at the correct parity removes nearly all of it;
# the wrong parity leaves the comb pattern largely intact. Echoes
# "TFF_RESIDUAL BFF_RESIDUAL" percentages, or nothing.
measure_parity_residuals() {
	local input="$1" seek="$2"
	local out a b t1 b1 p1 t2 b2 p2 tot1 tot2
	out=$(ffmpeg -nostdin -hide_banner -ss "$seek" -i "$input" -filter_complex \
		"[0:V:0]split=2[pt][pb];[pt]bwdif=mode=0:parity=0:deint=all,idet[ot];[pb]bwdif=mode=0:parity=1:deint=all,idet[ob]" \
		-map "[ot]" -frames:v 200 -f null - \
		-map "[ob]" -frames:v 200 -f null - 2>&1 || true)
	a=$(idet_counts "$out" Parsed_idet_2)
	b=$(idet_counts "$out" Parsed_idet_4)
	[[ -n "$a" && -n "$b" ]] || return 0
	read -r t1 b1 p1 _ <<<"$a"
	read -r t2 b2 p2 _ <<<"$b"
	tot1=$((t1 + b1 + p1)); tot2=$((t2 + b2 + p2))
	[[ $tot1 -gt 0 && $tot2 -gt 0 ]] || return 0
	echo "$(( (t1 + b1) * 100 / tot1 )) $(( (t2 + b2) * 100 / tot2 ))"
}

# Resolve field parity by measurement instead of by metadata or idet's vote.
# Both lie: the container tag is a single value that cannot describe a source
# assembled from mixed-parity masters, and idet's TFF/BFF vote has been
# observed calling a segment 360-to-0 in the direction that measurably loses.
# Trying both parities and keeping the one that leaves less combing is
# decisive rather than advisory.
#
# Echoes "ORDER CONFIDENCE" — e.g. "tff high", "bff low". Low confidence means
# the winner changed between sample points, i.e. the file has no single field
# order, and the caller must not bob it.
probe_field_parity() {
	local input="$1"
	local meta_order
	meta_order=$(get_field_order "$input"); meta_order="${meta_order:-tff}"

	# Deliberately offset from the 20/40/60/80 grid the other detectors use.
	# A source whose parity alternates in blocks can alias against a regular
	# grid and read as perfectly consistent.
	local tff_wins=0 bff_wins=0 decisive=0 samples=0
	local seek res r_tff r_bff

	while read -r seek; do
		samples=$((samples + 1))
		res=$(measure_parity_residuals "$input" "$seek")
		[[ -n "$res" ]] || continue
		read -r r_tff r_bff <<<"$res"

		# Require real separation before calling a winner. Within the margin the
		# two reconstructions are equivalent and the sample is uninformative —
		# counting it would manufacture confidence out of noise.
		if [[ $((r_tff + 5)) -lt $r_bff ]]; then
			tff_wins=$((tff_wins + 1)); decisive=$((decisive + 1))
		elif [[ $((r_bff + 5)) -lt $r_tff ]]; then
			bff_wins=$((bff_wins + 1)); decisive=$((decisive + 1))
		fi
	done < <(seek_points "$input" 0.15 0.35 0.50 0.65 0.85)

	if [[ $samples -eq 0 ]]; then
		echo "${meta_order} low"
		return
	fi

	# Fewer than four decisive samples is not enough to distinguish a genuinely
	# mixed-parity source from a mostly-progressive one where neither order
	# leaves much combing to compare.
	if [[ $decisive -lt 4 ]]; then
		echo -e "    ${BOLD}Field order:${RESET} ${meta_order} (from container — too few decisive samples to verify)" >&2
		echo "        Field order unverified — using ${meta_order} and forcing frame-rate output" >&2
		echo "${meta_order} low"
		return
	fi

	local winner share
	if [[ $tff_wins -gt $bff_wins ]]; then
		winner="tff"; share=$((tff_wins * 100 / decisive))
	else
		winner="bff"; share=$((bff_wins * 100 / decisive))
	fi

	if [[ $share -ge 75 ]]; then
		local note=""
		[[ "$winner" != "$meta_order" ]] && note=" — overrides container tag '${meta_order}'"
		echo -e "    ${BOLD}Field order:${RESET} ${winner} (measured, ${tff_wins} tff / ${bff_wins} bff)${note}" >&2
		echo "${winner} high"
	else
		echo -e "    ${BOLD}Field order:${RESET} INCONSISTENT (${tff_wins} tff / ${bff_wins} bff across ${decisive} samples)" >&2
		echo "        Source mixes field orders — using ${winner} and forcing frame-rate output" >&2
		echo "${winner} low"
	fi
}

# Resolve the output rate for the deinterlace path: "field" (double-rate,
# motion-preserving) or "frame" (single-rate). Honors an explicit
# DEINTERLACE_RATE; in "auto" it uses the rate family — true NTSC interlaced
# content is video (60i→60p), while PAL/unknown defaults to single-rate to
# avoid double-bobbing 25PsF film that carries no 3:2 cadence for the IVTC
# path to catch.
resolve_deint_rate() {
	local input="$1"
	case "$DEINTERLACE_RATE" in
		field|double) echo "field"; return ;;
		frame|single) echo "frame"; return ;;
	esac
	# auto. Two independent reasons to refuse field rate, both set by the
	# caller via FILM_RATE_LOCK. A film-origin source whose fields pair up must
	# never be bobbed:
	# double-rate would reconstruct each drawing twice from alternating single
	# fields, which reads as vertical shimmer laid over the pulldown's own 2:3
	# repeat rhythm. And a source with no consistent field order must not be
	# bobbed either: at frame rate a parity error costs only spatial softness,
	# while at field rate it emits each frame's fields in reversed temporal
	# order, which reads as violent back-and-forth judder.
	# Only true video-origin 60i with verified parity gains anything here.
	if [[ "$FILM_RATE_LOCK" == "true" ]]; then
		echo "frame"
		return
	fi
	local family
	family=$(classify_frame_rate "$(get_frame_rate "$input")")
	if [[ "$family" == "ntsc" ]]; then
		echo "field"
	else
		echo "frame"
	fi
}

# Detect if content is telecined (3:2 pulldown).
#   $2 survey from idet_survey (unused when DETECT_PULLDOWN=always)
# Echoes "CLASS ORDER": CLASS is telecine, film-interlaced or none; ORDER is
# the fieldmatch order to use (tff/bff), or "-" when CLASS is none.
#
# The order is measured, not read from the container: matching at the wrong
# order fails to pair fields, the trial's residual combing stays high, and a
# telecined DVD with a mislabelled tag would be misread as true video and
# bobbed. Each trial runs both orders and keeps whichever reconstructs better.
detect_telecine() {
	local input="$1" survey="$2"

	local tag_order tag_known="true"
	tag_order=$(get_field_order "$input")
	if [[ -z "$tag_order" ]]; then
		tag_order="tff"; tag_known="false"
	fi

	# Unconditional override. Some masters defeat every statistical test we
	# have: anime telecined and then re-edited on video has its 3:2 cadence
	# shredded at each cut, which starves the repeat counter and leaves enough
	# orphan fields behind that the trial fieldmatch never fully collapses.
	# When the user has eyeballed the source and knows it is film, take their
	# word for it and skip classification — but still measure the order.
	if [[ "$DETECT_PULLDOWN" == "always" ]]; then
		local forced_order
		forced_order=$(pick_fieldmatch_order "$input" "$tag_order" "$tag_known")
		echo -e "    ${BOLD}Telecine:${RESET}    forced by user (detection skipped, order=${forced_order})" >&2
		echo "telecine $forced_order"
		return
	fi

	# Rate prior: 3:2 pulldown only exists in the NTSC family. Content already
	# at film rate (23.976/24) is progressive film — nothing to inverse. PAL
	# (25/50) uses 2:2, which has no repeated-field signature and is handled by
	# the deinterlace path, not here. --scan-ivtc (DETECT_PULLDOWN=true) scans
	# anyway; the cadence test below remains the real gate either way.
	local family
	family=$(classify_frame_rate "$(get_frame_rate "$input")")
	if [[ "$DETECT_PULLDOWN" != "true" && "$family" != "ntsc" ]]; then
		echo -e "    ${BOLD}Telecine:${RESET}    skipped (frame-rate family '$family', not an NTSC candidate)" >&2
		echo "none -"
		return
	fi

	local tt tb tp tu rep _sc _st n
	read -r tt tb tp tu rep _sc _st n <<<"$survey"
	local total=$(( ${tt:-0} + ${tb:-0} + ${tp:-0} ))
	if [[ "${n:-0}" -eq 0 || $total -eq 0 ]]; then
		echo "none -"
		return
	fi

	local repeated_pct=$((rep * 100 / total))
	local combed_pct=$(( (tt + tb) * 100 / total ))

	# ── Decision ────────────────────────────────────────────────────────────
	# Three tiers, because no single idet statistic separates all cases:
	#
	#   1. Strong repeat cadence (≥12%) → telecine outright. Clean live-action
	#      3:2 repeats ~20% of frames; nothing else produces a sustained repeat
	#      signature, so this is a safe fast-accept. Only the order is checked.
	#
	#   2. Weak repeats but real combing (combed ≥20%) → AMBIGUOUS. This is the
	#      band that fooled the old detector: animation held on 2s/3s already has
	#      many identical adjacent fields, which starves idet's repeat counter
	#      (Bubblegum Crash measured ~3–7% repeats despite being textbook NTSC
	#      telecine). The repeat ratio can't tell weak-cadence telecine from true
	#      interlaced video — but a trial fieldmatch can: on telecine it
	#      reconstructs the progressive frames and combing collapses to near
	#      zero; on true video the fields have no match and combing stays high.
	#      We verify rather than guess.
	#
	#   3. Otherwise → not telecine.
	if [[ $repeated_pct -ge 12 ]]; then
		local fast_order
		fast_order=$(pick_fieldmatch_order "$input" "$tag_order" "$tag_known")
		echo -e "    ${BOLD}Telecine:${RESET}    detected (order=${fast_order}) — repeated ${repeated_pct}%, combed ${combed_pct}%" >&2
		echo "telecine $fast_order"
		return
	fi

	if [[ $combed_pct -ge 20 ]]; then
		echo -e "    ${BOLD}Telecine:${RESET}    ambiguous (repeated ${repeated_pct}%, combed ${combed_pct}%) — verifying with trial fieldmatch at both orders..." >&2

		local trial
		trial=$(fieldmatch_trial "$input" 400 0.20 0.40 0.60 0.80)
		if [[ -z "$trial" ]]; then
			echo "        Trial fieldmatch produced no usable samples — treating as not telecine" >&2
			echo "none -"
			return
		fi

		local r_tff r_bff order residual_pct
		read -r r_tff r_bff <<<"$trial"
		read -r order residual_pct <<<"$(choose_fieldmatch_order "$r_tff" "$r_bff" "$tag_order" "$tag_known")"

		# Two outcomes, because "the fields pair up" and "there is a cadence
		# safe to decimate" are different claims:
		#
		#   telecine        — residual ≤8% with a ≥60% collapse. The matcher
		#                     reconstructed essentially everything, so a
		#                     1-in-5 drop lands on real duplicates.
		#
		#   film-interlaced — residual ≤25% with a ≥75% collapse. The fields
		#                     pair up (so this is film, not video) but the
		#                     5-frame cadence is too broken to decimate: the
		#                     repeat counter is starved and the file mixes
		#                     film blocks, video blocks and soft-telecine
		#                     pockets. Both target rates are wrong here —
		#                     23.976 judders the video, 59.94 shimmers the
		#                     film — so we keep the source rate and only
		#                     remove combing. Gunsmith Cats Bulletproof
		#                     measures 98% → 11% and lands here.
		#
		# A true 60i source can reach neither: each of its fields is a distinct
		# instant, so no pairing fieldmatch tries is clean and the residual
		# barely moves off the original.
		local collapse_pct=$(( (combed_pct - residual_pct) * 100 / combed_pct ))
		if [[ $residual_pct -le 8 && $collapse_pct -ge 60 ]]; then
			echo "        Residual combing ${residual_pct}% (was ${combed_pct}%, ${collapse_pct}% collapse, order=${order}) — telecine confirmed" >&2
			echo "telecine $order"
			return
		fi
		if [[ $residual_pct -le 25 && $collapse_pct -ge 75 ]]; then
			echo "        Residual combing ${residual_pct}% (was ${combed_pct}%, ${collapse_pct}% collapse, order=${order}) — film origin, cadence too broken to decimate" >&2
			echo "film-interlaced $order"
			return
		fi
		echo "        Residual combing ${residual_pct}% (was ${combed_pct}%) at the better order — persists, true interlaced video" >&2
		echo "none -"
		return
	fi

	echo -e "    ${BOLD}Telecine:${RESET}    none (repeated ${repeated_pct}%, combed ${combed_pct}%)" >&2
	echo "none -"
}

# Detect interlacing from the shared survey. Echoes tff, bff or progressive.
detect_interlacing() {
	local input="$1" survey="$2"
	local tt tb tp tu _rep _sc _st n
	read -r tt tb tp tu _rep _sc _st n <<<"$survey"

	# If we couldn't get any valid samples, assume progressive
	if [[ "${n:-0}" -eq 0 ]]; then
		echo "progressive"
		return
	fi

	local total=$((tt + tb + tp + tu))
	local result="progressive"
	if [[ $total -gt 0 ]]; then
		local interlaced_pct=$(( (tt + tb) * 100 / total ))
		local progressive_pct=$((tp * 100 / total))
		local undetermined_pct=$((tu * 100 / total))

		# If >5% of frames across all samples are interlaced, treat as interlaced
		# True progressive content shows 0-1% interlaced (detection noise)
		# Any significant interlacing (>5%) needs to be addressed
		if [[ $interlaced_pct -gt 5 ]]; then
			if [[ $tt -gt $tb ]]; then
				result="tff"
			else
				result="bff"
			fi
		fi

		echo -e "    ${BOLD}Interlacing:${RESET} ${result} (${interlaced_pct}% interlaced, ${progressive_pct}% progressive, ${undetermined_pct}% undetermined)" >&2
		# Past the detection threshold but mostly progressive: every frame gets
		# deinterlaced, softening the majority that never needed it. Flagged rather
		# than decided — see resolve_deint_scope for why this isn't automated.
		if [[ "$result" != "progressive" && "$interlaced_pct" -lt 25 && "$ADAPTIVE_DEINTERLACE" != "true" ]]; then
			echo -e "        ${YELLOW}Note: mostly progressive — if output looks soft, retry with --adaptive-deinterlace${RESET}" >&2
		fi
	fi

	echo "$result"
}

# Resolve how much of the stream the deinterlacer touches: every frame, or only
# those flagged interlaced. Left to the user, because the per-frame flags are
# frequently wrong and whether they can be trusted on a given source is not
# reliably measurable from a sample — low-ratio interlacing tends to cluster in
# title sequences and inserts, so a probe that misses the cluster reports clean
# flags with nothing behind the verdict. Combing is trivially visible in the
# output, so this is a judgement the viewer makes better than the tool.
resolve_deint_scope() {
	if [[ "$ADAPTIVE_DEINTERLACE" == "true" ]]; then
		echo "interlaced"
	else
		echo "all"
	fi
}

# Choose a deinterlacer for this source. An explicit --deinterlacer always wins;
# "auto" uses the fraction of combed frames in the shared survey as a motion
# proxy. Localized combing means objects moving against a static background;
# near-total combing means the whole frame is in motion (pans, scrolls, camera
# moves). That distinction decides the filter, because a motion-adaptive filter
# weighs a temporal estimate against a spatial one per pixel, and global motion
# makes co-located pixels differ everywhere — so the motion test fires on
# everything, the temporal path is rejected, and the filter degrades into a
# plain spatial interpolator. Spatial reconstruction is the one job nnedi does
# markedly better. Everything else gets bwdif, whose worst case — soft and a
# little blocky — is milder than nnedi's worst case of rendering compression
# artifacts as confident detail.
#
# (An earlier version paired this with a bitrate-based "cleanliness" measure.
# That was unsound: the sample was encoded while still interlaced, and combing
# is the most expensive thing in such a frame, so the bitrate mostly measured
# combing — the very quantity used here. Measuring motion alone is honest about
# what is being tested.)
select_deinterlacer() {
	local input="$1" survey="${2:-}"
	if [[ "$DEINTERLACER" != "auto" ]]; then
		echo "$DEINTERLACER"
		return
	fi

	local tt tb tp _tu _rep sc st n
	read -r tt tb tp _tu _rep sc st n <<<"$survey"
	local frames=$(( ${tt:-0} + ${tb:-0} + ${tp:-0} ))
	if [[ "${n:-0}" -eq 0 || $frames -eq 0 ]]; then
		echo -e "    ${BOLD}Filter:${RESET}      bwdif (motion profile unavailable — using safe default)" >&2
		echo "bwdif"
		return
	fi
	local combed=$(( (tt + tb) * 100 / frames ))

	# The combing figure doubles as the motion proxy, which only holds while the
	# combing is strong enough to detect. A transfer whose combing is faint reads
	# as low motion no matter how much movement it actually contains, and the
	# selection below is then resting on a number that means nothing. Detect that
	# case and say so rather than pretending the estimate is sound.
	if [[ "${st:-0}" -gt 0 ]]; then
		local sensitive=$((sc * 100 / st))
		if [[ $((sensitive - combed)) -ge $FAINT_COMB_GAP ]]; then
			echo -e "        ${YELLOW}Faint combing (${combed}% at standard detection, ${sensitive}% at high sensitivity)${RESET}" >&2
			echo -e "        ${YELLOW}Motion estimate unreliable — if edges look blocky, try --deinterlacer nnedi${RESET}" >&2
		fi
	fi

	if [[ $combed -ge $AUTO_DEINT_MOTION_PCT ]]; then
		echo -e "    ${BOLD}Filter:${RESET}      nnedi (motion ${combed}% — using spatial reconstruction)" >&2
		echo "nnedi"
	else
		echo -e "    ${BOLD}Filter:${RESET}      bwdif (motion ${combed}% — using motion-adaptive reconstruction)" >&2
		echo "bwdif"
	fi
}

# Apply deinterlacer based on DEINTERLACER setting, field order, and rate
# Returns the filter string to add to vf chain
#   $1 field_order : "tff", "bff", or "auto"
#   $2 rate        : "field" (double-rate, one frame per field) or
#                    "frame" (single-rate, one frame per frame). Default frame.
#   $3 choice      : bwdif, nnedi, yadif (auto → bwdif)
#   $4 deint scope : all or interlaced
#   $5 reflag      : true to re-derive the interlaced flag with idet first
apply_deinterlacer() {
	local field_order="$1"
	local rate="${2:-frame}"
	local filter=""

	# Field parity for bwdif/yadif (0=tff, 1=bff, -1=auto) and the matching
	# nnedi field token. nnedi distinguishes rate in the token itself:
	# t/b/a keep the frame count (single-rate); tf/bf/af emit one frame per
	# field (double-rate). bwdif/yadif carry rate in mode (0=frame, 1=field).
	local parity nnedi_field
	if [[ "$field_order" == "tff" ]]; then
		parity="0"; nnedi_field="t"
	elif [[ "$field_order" == "bff" ]]; then
		parity="1"; nnedi_field="b"
	else
		parity="-1"; nnedi_field="a"
	fi

	local mode
	if [[ "$rate" == "field" ]]; then
		mode="1"
		nnedi_field="${nnedi_field}f"
	else
		mode="0"
	fi

	# Degrade rather than abort. A missing filter or a failed weights download
	# should cost quality on one file, not kill a library run partway through.
	local choice="${3:-$DEINTERLACER}"
	local deint="${4:-all}"
	local reflag="${5:-false}"
	[[ "$choice" == "auto" ]] && choice="bwdif"

	# Restricting to flagged frames is only as good as the flags. The decoder's
	# interlaced_frame comes straight from the bitstream, and encoders routinely
	# mark field-interleaved pictures progressive — on such a source the filter
	# is handed nothing to do and the combing survives untouched. Prepending idet
	# re-derives the flag from the pixels instead, so the decision rests on the
	# image rather than on the encoder's bookkeeping. Not used downstream of
	# fieldmatch, which already flags from its own comb analysis.
	local reflag_prefix=""
	if [[ "$deint" == "interlaced" && "$reflag" == "true" ]]; then
		reflag_prefix="idet=intl_thres=${ADAPTIVE_INTL_THRES},"
	fi

	# Scope is reported alongside the filter because the two are independent
	# decisions; without it a restricted run is indistinguishable from a full one.
	local scope_note=""
	[[ "$deint" == "interlaced" ]] && scope_note=", interlaced frames only"

	if [[ "$choice" == "nnedi" ]]; then
		if ! check_nnedi_available; then
			echo "        nnedi unavailable in this ffmpeg build — falling back to bwdif" >&2
			choice="bwdif"
		elif ! ensure_nnedi_weights; then
			echo "        nnedi weights unavailable (download failed) — falling back to bwdif" >&2
			echo "        Fetch manually to $NNEDI_WEIGHTS_FILE to enable it:" >&2
			echo "        https://github.com/dubhater/vapoursynth-nnedi3/raw/master/src/nnedi3_weights.bin" >&2
			choice="bwdif"
		fi
	fi
	if [[ "$choice" == "bwdif" ]] && ! check_filter_available bwdif; then
		echo "        bwdif unavailable in this ffmpeg build — falling back to yadif" >&2
		choice="yadif"
	fi

	case "$choice" in
		nnedi)
			# qual=2 averages two predictions, which measurably reduces the
			# overshoot nnedi produces at high-contrast edges. Cheap at SD.
			filter="${reflag_prefix}nnedi=weights='${NNEDI_WEIGHTS_FILE}':field=${nnedi_field}:qual=2:deint=${deint}"
			echo "        Using nnedi deinterlacer (high quality, neural network, ${rate}-rate${scope_note})" >&2
			;;
		yadif)
			filter="${reflag_prefix}yadif=mode=${mode}:parity=${parity}:deint=${deint}"
			echo "        Using yadif deinterlacer (${rate}-rate${scope_note})" >&2
			;;
		bwdif|*)
			filter="${reflag_prefix}bwdif=mode=${mode}:parity=${parity}:deint=${deint}"
			echo "        Using bwdif deinterlacer (bob weaver, ${rate}-rate${scope_note})" >&2
			;;
	esac

	echo "$filter"
}

# Detect crop
detect_crop() {
	local input="$1"

	# Sample at 25%, 50%, and 75% to avoid title cards and get representative content
	declare -A crop_results=()
	local seek crop_line w h x y area

	while read -r seek; do
		# Don't use -v quiet here - we need the cropdetect output!
		crop_line=$(ffmpeg -nostdin -hide_banner -ss "$seek" -i "$input" -map 0:V:0 -vf cropdetect=0.1:16:100 \
			-frames:v 200 -an -sn -dn -f null - 2>&1 | grep 'crop=' | tail -20 | sort | uniq -c | sort -nr | head -1 | grep -o 'crop=[0-9:]*' | cut -d'=' -f2 || true)
		[[ -n "$crop_line" ]] || continue
		IFS=: read -r w h x y <<<"$crop_line"
		if [[ "$w" =~ ^[0-9]+$ && "$h" =~ ^[0-9]+$ && "$x" =~ ^[0-9]+$ && "$y" =~ ^[0-9]+$ ]]; then
			# Store crop with its area (use as key to deduplicate)
			area=$((w * h))
			crop_results[$area]="$w:$h:$x:$y"
		fi
	done < <(seek_points "$input" 0.25 0.50 0.75)

	# Find the crop with the largest area (least aggressive crop)
	local max_area=0
	local best_crop=""

	for area in "${!crop_results[@]}"; do
		if [[ $area -gt $max_area ]]; then
			max_area=$area
			best_crop="${crop_results[$area]}"
		fi
	done

	if [[ -z "$best_crop" ]]; then
		echo ""
		return
	fi

	IFS=: read -r w h x y <<<"$best_crop"

	# Round dimensions down to a multiple of 16 (encoder/VAAPI alignment).
	w=$((w - (w % 16)))
	h=$((h - (h % 16)))

	# Force even offsets: 4:2:0 chroma is subsampled 2×2, so an odd x/y shifts
	# chroma against luma → colored fringing along the crop edges. Rounding
	# down is always in-bounds because w/h were only shrunk.
	#
	# Field parity is no longer a concern here: the crop is applied AFTER
	# inverse telecine / deinterlacing (see build_vf), on progressive frames.
	# Cropping first was subtly wrong for interlaced 4:2:0 even with an even
	# offset — chroma rows alternate between fields, so a y offset of 2 mod 4
	# keeps luma parity but pairs each field's luma with the other field's
	# chroma, which shows up as color ghosting on motion.
	x=$((x - (x % 2)))
	y=$((y - (y % 2)))

	# Get original dimensions
	local orig_w orig_h
	orig_w=$(probe_value "$input" v:0 width)
	orig_h=$(probe_value "$input" v:0 height)

	# Validate they're numbers
	if ! [[ "$orig_w" =~ ^[0-9]+$ ]] || ! [[ "$orig_h" =~ ^[0-9]+$ ]]; then
		echo ""
		return
	fi

	# If crop matches original dimensions, no crop needed
	if [[ "$w" -eq "$orig_w" && "$h" -eq "$orig_h" ]]; then
		echo -e "    ${BOLD}Crop:${RESET}        none needed (source ${orig_w}x${orig_h})" >&2
		echo ""
		return
	fi

	echo -e "    ${BOLD}Crop:${RESET}        ${w}:${h}:${x}:${y} (source ${orig_w}x${orig_h})" >&2
	echo "$w:$h:$x:$y"
}

# Check and download nnedi3 weights file if needed
ensure_nnedi_weights() {
	# Check if file exists and is valid
	if [[ -f "$NNEDI_WEIGHTS_FILE" ]]; then
		local current_sha256
		current_sha256=$(sha256sum "$NNEDI_WEIGHTS_FILE" 2>/dev/null | cut -d' ' -f1)
		if [[ "$current_sha256" == "$NNEDI_WEIGHTS_SHA256" ]]; then
			return 0  # File exists and is valid
		fi
		echo "    Existing nnedi3_weights.bin failed verification, redownloading..." >&2
	fi

	# Create directory if needed
	mkdir -p "$NNEDI_WEIGHTS_DIR" 2>/dev/null || {
		echo "    Cannot create directory $NNEDI_WEIGHTS_DIR" >&2
		return 1
	}

	echo "    Downloading nnedi3_weights.bin..." >&2

	# Try primary source (dubhater's repository). Bounded, so a stalled
	# connection can't hang an unattended run indefinitely.
	if curl -f -L --connect-timeout 15 --max-time 120 -o "$NNEDI_WEIGHTS_FILE.tmp" \
		"https://github.com/dubhater/vapoursynth-nnedi3/raw/master/src/nnedi3_weights.bin" 2>/dev/null; then

		# Verify download
		local downloaded_sha256
		downloaded_sha256=$(sha256sum "$NNEDI_WEIGHTS_FILE.tmp" 2>/dev/null | cut -d' ' -f1)
		if [[ "$downloaded_sha256" == "$NNEDI_WEIGHTS_SHA256" ]]; then
			mv "$NNEDI_WEIGHTS_FILE.tmp" "$NNEDI_WEIGHTS_FILE"
			echo "    Successfully downloaded and verified nnedi3_weights.bin" >&2
			return 0
		fi
		echo "    Downloaded file failed verification" >&2
	fi
	rm -f "$NNEDI_WEIGHTS_FILE.tmp"

	echo "    Failed to download nnedi3_weights.bin" >&2
	return 1
}

# Check whether a named filter exists in this ffmpeg build.
# Capture first, then grep. Piping ffmpeg straight into `grep -q` looks correct
# but inverts under `set -o pipefail`: grep exits the moment it matches, ffmpeg
# takes SIGPIPE and returns 141, and the pipeline reports failure precisely
# because the filter WAS found.
check_filter_available() {
	local ffmpeg_output re
	ffmpeg_output=$(ffmpeg -hide_banner -filters 2>&1) || return 1
	# Matched in-shell rather than through a pipe. Capturing first is not enough
	# on its own: `echo "$big" | grep -q` re-creates the same SIGPIPE race once
	# the text outgrows the 64K pipe buffer.
	re="[[:space:]]${1}[[:space:]]"
	[[ "$ffmpeg_output" =~ $re ]]
}

# Check if nnedi deinterlacer is available (the weights are fetched on demand)
check_nnedi_available() {
	check_filter_available nnedi
}

# Make sure the shared idet survey exists. Relies on bash's dynamic scoping:
# reads $input and fills $survey in the calling analyze_video, so the survey
# is only paid for when some decision actually needs it.
ensure_survey() {
	[[ -n "$survey" ]] || survey=$(idet_survey "$input")
}

# Analyze a source's video once: crop geometry and the field-processing chain
# (inverse telecine or deinterlace, or nothing). Encoder-independent, so the
# result is cached per source file by the caller and reused for every
# chapter-split segment and for a software retry.
# Echoes "CROP<US>CHAIN" (US = \x1f); either part may be empty.
analyze_video() {
	local input="$1"
	local survey="" crop="" chain=""

	echo "  Analyzing source content (crop, interlacing, telecine)..." >&2

	if [[ "$DETECT_CROP" == "true" ]]; then
		crop=$(detect_crop "$input")
	fi

	# Which frame-dropper follows inverse telecine. mpdecimate drops only
	# near-duplicate frames (adaptive, → VFR), decimate drops a fixed 1-in-5
	# (→ 23.976 CFR). The caller turns VFR on by finding "mpdecimate" in the
	# filter string. See IVTC_MODE for the tradeoff.
	#
	# mpdecimate is capped at one drop in five (max=-5: at least four kept
	# frames between drops), which is exactly the 3:2 duplicate spacing.
	# Uncapped, it drops every frame that differs from the last KEPT frame by
	# less than its thresholds — so a slow fade or a slow pan, whose per-frame
	# change sits under them, is decimated into visible steps (a 300-frame
	# one-level-per-frame fade kept 19 frames uncapped, 240 capped).
	local ivtc_decimator="mpdecimate=max=-5"
	[[ "$IVTC_MODE" == "fixed" ]] && ivtc_decimator="decimate"

	local telecine="none" fm_order="-" skip_interlace=false
	if [[ "$DETECT_PULLDOWN" != "false" ]]; then
		[[ "$DETECT_PULLDOWN" == "always" ]] || ensure_survey
		read -r telecine fm_order <<<"$(detect_telecine "$input" "$survey")"
		if [[ "$telecine" == "telecine" ]]; then
			# Telecine MUST be done on CPU (no GPU equivalent). IVTC:
			# fieldmatch reconstructs progressive frames, the deinterlacer
			# cleans the orphans it couldn't match, the decimator drops the
			# pulldown duplicates.
			#
			# The cleanup runs at fieldmatch's own (measured) order, not at the
			# per-frame flags: an orphan is by definition a frame fieldmatch
			# could not pair, and deinterlacing it at the opposite parity leaves
			# the combing in place rather than removing it. Frame rate is fixed
			# here because the decimator downstream expects one frame in per
			# frame out.
			[[ "$DEINTERLACER" == "auto" ]] && ensure_survey
			local ivtc_cleanup
			ivtc_cleanup=$(apply_deinterlacer "$fm_order" "frame" "$(select_deinterlacer "$input" "$survey")" "interlaced")
			[[ -z "$ivtc_cleanup" ]] && ivtc_cleanup="yadif=mode=0:parity=0:deint=interlaced"
			chain="fieldmatch=order=${fm_order}:mode=${FIELDMATCH_MODE}:combmatch=full,${ivtc_cleanup},${ivtc_decimator}"
			echo "        Inverse telecine via fieldmatch + cleanup + ${ivtc_decimator%%=*} (CPU)" >&2
			skip_interlace=true
		elif [[ "$telecine" == "film-interlaced" ]]; then
			# Film origin without a decimatable cadence. Resampling to any
			# fixed rate judders some part of the file, so keep the source rate
			# and let the ordinary deinterlace path strip the combing.
			FILM_RATE_LOCK="true"
			echo "        Keeping source rate — deinterlace only, no decimation" >&2
		fi
	fi

	# Deinterlace (CPU). By the time we get here, cadenced film has already
	# been routed to IVTC above, so whatever remains flagged interlaced is
	# treated as true video and gets the resolved rate. Every branch resolves
	# parity by measurement and treats an unresolvable parity as a hard bar on
	# field rate.
	if [[ "$skip_interlace" == "false" ]]; then
		local deint_filter="" p_order p_conf
		if [[ "$ADAPTIVE_DEINTERLACE" == "true" ]]; then
			echo -e "    ${BOLD}Interlacing:${RESET} forced adaptive (interlaced frames only)" >&2
			read -r p_order p_conf <<<"$(probe_field_parity "$input")"
			[[ "$p_conf" == "low" ]] && FILM_RATE_LOCK="true"
			[[ "$DEINTERLACER" == "auto" ]] && ensure_survey
			deint_filter=$(apply_deinterlacer "$p_order" "$(resolve_deint_rate "$input")" "$(select_deinterlacer "$input" "$survey")" "interlaced" "true")
		elif [[ "$FORCE_DEINTERLACE" == "true" ]]; then
			# Forced on a source detection called progressive, so the container
			# tag is usually "progressive" and says nothing about order. Measure
			# it; if that fails the lock keeps us at frame rate, where a wrong
			# guess costs softness rather than judder.
			echo -e "    ${BOLD}Interlacing:${RESET} forced (all frames)" >&2
			read -r p_order p_conf <<<"$(probe_field_parity "$input")"
			[[ "$p_conf" == "low" ]] && FILM_RATE_LOCK="true"
			[[ "$DEINTERLACER" == "auto" ]] && ensure_survey
			deint_filter=$(apply_deinterlacer "$p_order" "$(resolve_deint_rate "$input")" "$(select_deinterlacer "$input" "$survey")")
		elif [[ "$DETECT_INTERLACING" == "true" ]]; then
			ensure_survey
			local interlacing
			interlacing=$(detect_interlacing "$input" "$survey")
			if [[ "$interlacing" == "tff" || "$interlacing" == "bff" ]]; then
				# idet's TFF/BFF vote picked the parity here historically, but it
				# has been observed voting unanimously for the order that
				# measurably loses. Settle it by measurement instead.
				read -r p_order p_conf <<<"$(probe_field_parity "$input")"
				[[ "$p_order" == "tff" || "$p_order" == "bff" ]] && interlacing="$p_order"
				[[ "$p_conf" == "low" ]] && FILM_RATE_LOCK="true"
				deint_filter=$(apply_deinterlacer "$interlacing" "$(resolve_deint_rate "$input")" "$(select_deinterlacer "$input" "$survey")" "$(resolve_deint_scope)" "true")
			fi
		fi
		chain="$deint_filter"
	fi

	printf '%s\x1f%s\n' "$crop" "$chain"
}

# Build the video filter chain for one encode from a cached analysis.
#   $1 input, $2 encoder type (vaapi|software), $3 output bit depth,
#   $4 analysis record from analyze_video
#
# Order matters: field processing → crop → VAAPI alignment pad → color
# conversion → (VAAPI) format + hwupload. Anything that changes geometry must
# come after the field processing, which needs the source's intact field
# structure; see detect_crop for why that includes the crop.
build_vf() {
	local input="$1"
	local encoder_type="$2"  # "vaapi" or "software"
	local bit_depth="$3"
	local analysis="$4"
	local crop="" chain="" vf=""
	IFS=$'\x1f' read -r crop chain <<<"$analysis"

	local height
	height=$(probe_value "$input" v:0 height)

	[[ -n "$chain" ]] && vf="$chain"
	[[ -n "$crop" ]] && vf="${vf:+$vf,}crop=$crop"

	if [[ "$encoder_type" == "vaapi" ]]; then
		# deinterlace_vaapi is avoided: AMD's VAAPI implementation has
		# poor/broken support for it, especially on 10-bit surfaces. All field
		# processing above already ran on the CPU.
		#
		# HEVC wants the coded surface aligned to 16 pixels. Pad up rather than
		# scale down, so no picture rows are thrown away (1080 is not a
		# multiple of 16; scaling used to cost nearly every 1080p source 8
		# rows). The pad sits at the bottom-right; an explicit pad is
		# predictable across ffmpeg/Mesa versions and the few added pixels cost
		# nothing.
		local cur_w cur_h
		if [[ "$crop" =~ ^([0-9]+):([0-9]+) ]]; then
			cur_w="${BASH_REMATCH[1]}"; cur_h="${BASH_REMATCH[2]}"
		else
			cur_w=$(probe_value "$input" v:0 width)
			cur_h=$(probe_value "$input" v:0 height)
		fi
		if [[ "$cur_w" =~ ^[0-9]+$ && "$cur_h" =~ ^[0-9]+$ ]]; then
			local al_w=$(( ( (cur_w + 15) / 16 ) * 16 ))
			local al_h=$(( ( (cur_h + 15) / 16 ) * 16 ))
			if [[ $al_w -ne $cur_w || $al_h -ne $cur_h ]]; then
				vf="${vf:+$vf,}pad=${al_w}:${al_h}:0:0"
				echo -e "    ${BOLD}Alignment:${RESET}   ${cur_w}x${cur_h} → ${al_w}x${al_h} (padded for VAAPI 16px)" >&2
			fi
		fi
	fi

	# Color space handling
	local colorspace_conversion
	colorspace_conversion=$(get_colorspace_conversion "$input" "$height")
	if [[ "$colorspace_conversion" == "hdr" ]]; then
		echo -e "    ${BOLD}Color space:${RESET} HDR — preserving metadata" >&2
	elif [[ "$colorspace_conversion" == "bt709" || "$colorspace_conversion" == "bt601" ]]; then
		# Source carries a legacy/mismatched tag — actually convert the pixels.
		# Convert straight to the output bit depth: converting in 8-bit and
		# upshifting afterwards would bake 8-bit rounding (banding) into a
		# 10-bit encode. An 8-bit output gets error-diffusion dither instead.
		local cs_out=""
		case "$bit_depth" in
			10) cs_out=":format=yuv420p10" ;;
			12) cs_out=":format=yuv420p12" ;;
			*)  cs_out=":dither=fsb" ;;
		esac
		local cs_filter
		if [[ "$colorspace_conversion" == "bt709" ]]; then
			cs_filter="colorspace=space=bt709:primaries=bt709:trc=bt709:range=tv${cs_out}"
			echo -e "    ${BOLD}Color space:${RESET} converting to BT.709 (HD standard, ${bit_depth}-bit)" >&2
		else
			cs_filter="colorspace=space=smpte170m:primaries=smpte170m:trc=smpte170m:range=tv${cs_out}"
			echo -e "    ${BOLD}Color space:${RESET} converting to BT.601 (SD standard, ${bit_depth}-bit)" >&2
		fi
		vf="${vf:+$vf,}${cs_filter}"
	elif [[ "$colorspace_conversion" == "tag601" || "$colorspace_conversion" == "tag709" ]]; then
		# Untagged source: declare its color space by convention, on the FRAMES,
		# at the head of the chain. setparams only rewrites metadata — no pixel
		# is touched.
		#
		# Tagging only at the encoder (-colorspace etc.) used to be enough, but
		# since ffmpeg 7.1 the CLI feeds those options into filter-graph format
		# negotiation as a requirement on the output. Frames that arrive
		# "unspecified" then no longer match, so the scaler auto-inserted for
		# format=p010le/nv12 (or -pix_fmt) performs a real conversion from
		# swscale's default assumption (BT.601) to BT.709, via an RGB48
		# intermediate — visible as a flood of "No accelerated colorspace
		# conversion found from yuv420p to bgr48le" — and on HD that shifts the
		# colors of a picture that was BT.709 all along. Tagged frames already
		# satisfy the requirement, so nothing converts. build_ffmpeg_command
		# still sets the matching output options for older ffmpeg.
		local tag_space tag_prim tag_trc
		if [[ "$colorspace_conversion" == "tag709" ]]; then
			tag_space="bt709"; tag_prim="bt709"; tag_trc="bt709"
			echo -e "    ${BOLD}Color space:${RESET} untagged — tagging as BT.709 (HD convention)" >&2
		else
			tag_space="smpte170m"; tag_prim="smpte170m"; tag_trc="smpte170m"
			if [[ "$height" =~ ^[0-9]+$ && $height -gt 480 ]]; then
				tag_space="bt470bg"; tag_prim="bt470bg"
			fi
			echo -e "    ${BOLD}Color space:${RESET} untagged — tagging as BT.601 (SD convention)" >&2
		fi
		vf="setparams=colorspace=${tag_space}:color_primaries=${tag_prim}:color_trc=${tag_trc}:range=tv${vf:+,$vf}"
	elif [[ "$encoder_type" == "software" && "$height" =~ ^[0-9]+$ ]] && [[ $height -le 576 ]]; then
		# Tagged SD with a compatible space: keep the matrix intact across the encode
		vf="${vf:+$vf,}scale=in_color_matrix=bt601:out_color_matrix=bt601:flags=lanczos"
		echo -e "    ${BOLD}Color space:${RESET} bt601 matrix preserved" >&2
	fi

	if [[ "$encoder_type" == "vaapi" ]]; then
		# CPU processing → format → hwupload
		case "$bit_depth" in
			12) vf="${vf:+$vf,}format=p012le,hwupload" ;;
			10) vf="${vf:+$vf,}format=p010le,hwupload" ;;
			*)  vf="${vf:+$vf,}format=nv12,hwupload" ;;
		esac
	fi

	echo "$vf"
}

# Build x265 parameters
#   $1 output bit depth, $2 source file (for HDR metadata)
build_x265_params() {
	local bit_depth="$1"
	local input="$2"
	local bframes_to_use="$BFRAMES"

    # Adjust B-frames for fastdecode tuning to avoid conflicts
    # fastdecode optimizes for decode speed, which means limiting B-frames
    if [[ "$X265_TUNE" == "fastdecode" ]] && [[ "$BFRAMES" -gt 1 ]]; then
	    echo "    NOTE: Adjusting B-frames from $BFRAMES to 1 for fastdecode compatibility" >&2
	    bframes_to_use="1"
    fi

    # Optimize for maximum CPU utilization
    local params="keyint=${GOP_SIZE}:min-keyint=${MIN_KEYINT}:bframes=${bframes_to_use}:ref=${REFS}"

    # Add thread pooling for better multi-core utilization
    # "+" means auto-detect optimal thread count and distribution
    params="${params}:pools=${X265_POOLS}"

    # Set appropriate profile and pixel format based on bit depth
    local profile pix_fmt
    if [[ "$bit_depth" == "12" ]]; then
	    profile="main12"
	    pix_fmt="yuv420p12le"
    elif [[ "$bit_depth" == "10" ]]; then
	    profile="main10"
	    pix_fmt="yuv420p10le"
    else
	    profile="main"
	    pix_fmt="yuv420p"
    fi

    # Color metadata is deliberately NOT set here for SDR. x265-params are
    # applied after everything else, so hardcoding colorprim/transfer/matrix
    # (as earlier versions did, by height) overrode the source's real tags —
    # an HDR10 source encoded in software came out tagged BT.709, and 576-line
    # PAL got smpte170m primaries over the bt470bg tag build_ffmpeg_command set.
    # ffmpeg forwards the frame's color properties to libx265 on its own: the
    # source tags, the colorspace filter's output tags after a conversion, or
    # the explicit -color_* tags for untagged sources.
    # (A forced bt709/bt601 conversion means the user wants SDR out.)
    if [[ "$COLORSPACE" != "bt709" && "$COLORSPACE" != "bt601" ]] && is_hdr_source "$input"; then
	    params="${params}$(build_x265_hdr_params "$input")"
    fi

    echo "${profile}|${pix_fmt}|${params}"
}

# x265 settings that carry HDR through a software encode: explicit color tags
# from the source, and for PQ (HDR10) the static metadata — mastering display
# and content light level — read from the stream's or first frame's side data.
# HLG has no static metadata. Echoes a string beginning with ':' (or nothing).
build_x265_hdr_params() {
	local input="$1"
	local prim trc mat params=""
	prim=$(probe_value "$input" v:0 color_primaries)
	trc=$(probe_value "$input" v:0 color_transfer)
	mat=$(probe_value "$input" v:0 color_space)
	[[ -n "$prim" && "$prim" != "unknown" ]] && params+=":colorprim=${prim}"
	[[ -n "$trc" && "$trc" != "unknown" ]] && params+=":transfer=${trc}"
	[[ -n "$mat" && "$mat" != "unknown" ]] && params+=":colormatrix=${mat}"

	if [[ "$trc" == "smpte2084" ]]; then
		params+=":hdr10=1:hdr10-opt=1:repeat-headers=1"
		# Mastering display: chromaticities in units of 0.00002, luminance in
		# 0.0001 cd/m², the encoding x265's master-display expects.
		local md
		md=$( { probe_raw "$input"
			ffprobe -v quiet -select_streams V:0 -read_intervals '%+#1' -show_frames "$input" 2>/dev/null || true
		} | awk -F= '
		function val(x,   q, n) { n = split(x, q, "/"); if (n == 2 && q[2] + 0 != 0) return q[1] / q[2]; return x + 0 }
		function c(k) { return int(val(m[k]) * 50000 + 0.5) }
		function l(k) { return int(val(m[k]) * 10000 + 0.5) }
		$1 ~ /^(red_x|red_y|green_x|green_y|blue_x|blue_y|white_point_x|white_point_y|min_luminance|max_luminance|max_content|max_average)$/ {
			if (!($1 in m)) m[$1] = $2
		}
		END {
			out = ""
			if (("red_x" in m) && ("max_luminance" in m))
				out = sprintf(":master-display=G(%d,%d)B(%d,%d)R(%d,%d)WP(%d,%d)L(%d,%d)",
					c("green_x"), c("green_y"), c("blue_x"), c("blue_y"),
					c("red_x"), c("red_y"), c("white_point_x"), c("white_point_y"),
					l("max_luminance"), l("min_luminance"))
			if ("max_content" in m)
				out = out sprintf(":max-cll=%d,%d", m["max_content"], m["max_average"])
			print out
		}')
		params+="$md"
		if [[ -z "$md" ]]; then
			echo -e "    ${YELLOW}HDR10 source carries no mastering-display / light-level metadata to pass on${RESET}" >&2
		fi
	fi
	printf '%s' "$params"
}

# Build priority prefix for software encoding
build_priority_prefix() {
	local prefix=""

	if [[ "$USE_NICE" == "true" ]]; then
		prefix="nice -n ${NICE_LEVEL}"
	fi

	if [[ "$USE_IONICE" == "true" ]]; then
		# Class 3 (idle) doesn't use priority levels
		if [[ "$IONICE_CLASS" == "3" ]]; then
			if [[ -n "$prefix" ]]; then
				prefix="${prefix} ionice -c ${IONICE_CLASS}"
			else
				prefix="ionice -c ${IONICE_CLASS}"
			fi
		else
			# Classes 1 (realtime) and 2 (best-effort) use levels 0-7
			if [[ -n "$prefix" ]]; then
				prefix="${prefix} ionice -c ${IONICE_CLASS} -n ${IONICE_LEVEL}"
			else
				prefix="ionice -c ${IONICE_CLASS} -n ${IONICE_LEVEL}"
			fi
		fi
	fi

	echo "$prefix"
}

# Detect bit depth from source
detect_bit_depth() {
	local input="$1"
	local pix_fmt
	pix_fmt=$(probe_value "$input" v:0 pix_fmt)

    # 12-bit formats
    if [[ "$pix_fmt" =~ (yuv420p12|yuv422p12|yuv444p12|p012|p016) ]]; then
	    echo "12"
	    return
    fi

    # 10-bit formats
    if [[ "$pix_fmt" =~ (yuv420p10|yuv422p10|yuv444p10|p010) ]]; then
	    echo "10"
	    return
    fi

    # Default to 8-bit
    echo "8"
}

# Bit depth the encode will actually use, after the upgrade/downgrade options.
target_bit_depth() {
	local depth
	depth=$(detect_bit_depth "$1")
	if [[ "$DOWNGRADE_12BIT_TO_10BIT" == "true" && "$depth" == "12" ]]; then
		depth="10"
	fi
	if [[ "$UPGRADE_8BIT_TO_10BIT" == "true" && "$depth" == "8" ]]; then
		depth="10"
	fi
	echo "$depth"
}

# HDR / wide-gamut source: PQ or HLG transfer, or BT.2020 primaries/matrix.
is_hdr_source() {
	local input="$1" trc prim space
	trc=$(probe_value "$input" v:0 color_transfer)
	prim=$(probe_value "$input" v:0 color_primaries)
	space=$(probe_value "$input" v:0 color_space)
	[[ "$trc" == "smpte2084" || "$trc" == "arib-std-b67" || "$prim" == "bt2020" || "$space" == "bt2020nc" || "$space" == "bt2020c" ]]
}

# Get VAAPI profile based on bit depth
get_vaapi_profile() {
	local bit_depth="$1"

	if [[ "$bit_depth" == "12" ]]; then
		echo "main12"
	elif [[ "$bit_depth" == "10" ]]; then
		echo "main10"
	else
		echo "main"
	fi
}

# Check if a specific audio track requires conversion rather than copy.
# Covers container-specific PCM formats that cannot be safely muxed into standard
# containers: pcm_bluray (BD-specific) and pcm_dvd (DVD-specific).
needs_audio_remux() {
	local input="$1"
	local track_idx="$2"
	local audio_codec
	audio_codec=$(probe_value "$input" "a:${track_idx}" codec_name)
	case "$audio_codec" in
		pcm_bluray|pcm_dvd)
			return 0 ;;
		*)
			return 1 ;;
	esac
}

# Return the source codec name for a given audio track (used for display)
get_audio_codec_name() {
	probe_value "$1" "a:$2" codec_name
}

# Check whether an audio track is already in an efficient lossy format that we
# should copy through rather than re-encode. Re-encoding an already-lossy codec
# to HE-AAC compounds generational loss while saving little or no space, so for
# the formats listed in AUDIO_PASSTHROUGH_CODECS we pass the track through
# untouched. Returns 0 (true) on a match, 1 otherwise.
audio_track_is_passthrough() {
	local input="$1"
	local track_idx="$2"
	local codec
	codec=$(get_audio_codec_name "$input" "$track_idx")
	local candidate
	for candidate in $AUDIO_PASSTHROUGH_CODECS; do
		if [[ "$codec" == "$candidate" ]]; then
			return 0
		fi
	done
	return 1
}

# Count the streams of a given type in an input.
#
# ffprobe reports a stream twice on MPEG-TS: once nested under the program that
# carries it, and once in the top-level stream list. Counting raw output lines
# therefore doubles the track count on ts/m2ts/vob sources, and the extra count
# turns into map entries for streams that don't exist ("Stream map '0:a:1'
# matches no streams"). Matroska has no program section, so MakeMKV output never
# exposed this. -show_entries can't avoid it (the nested section is also named
# "stream"); -show_streams enables the top-level section only. The probe cache
# is built from -show_streams, so every per-track lookup — counts, language and
# title lists, dispositions — indexes the real streams.
count_streams() {
	probe_count "$1" "$2"
}

# Select probe depth based on the input container.
#
# Probe depth is a property of the container, not the disc. MPEG-PS/TS carry no
# global header: streams are found by scanning, and a track can first appear
# minutes into the file, so a deep probe genuinely buys stream discovery there.
# Matroska/MP4/AVI declare every track in the header, and codec, language,
# disposition and video geometry all resolve instantly regardless of budget.
#
# The one thing a deep probe adds on a header container is the pixel geometry of
# bitmap subtitle tracks — PGS carries no CodecPrivate in Matroska, so its canvas
# size lives inside the cue packets. That is unreachable in practice: a sparse
# forced/signs track may not fire its first cue for forty minutes, so no bounded
# probesize finds it, and nothing here needs it anyway (PGS is stream-copied, and
# players read the geometry out of the composition segments at render time).
#
# Note this does not silence "Could not find codec parameters ... unspecified
# size" — that fires whenever a stream is still unresolved at the end of the
# budget, so it appears at any setting, just sooner and cheaper now. ffmpeg's
# own "Consider increasing" advice is a dead end for sparse PGS; the warning is
# expected on BD rips and safe to ignore.
get_probe_args() {
	local source_file="$1"
	local -n out_arr="$2"
	local ext="${source_file##*.}"

	case "${ext,,}" in
		# MPEG-PS/TS family — no global header, streams appear by scanning
		mpg|mpeg|ts|m2ts|mts|m2t|tp|trp|vob|ps)
			out_arr=(-analyzeduration "$FFMPEG_ANALYZEDURATION" -probesize "$FFMPEG_PROBESIZE") ;;
		# Header containers — everything the pipeline reads is declared up front
		*)
			out_arr=(-analyzeduration "$FFMPEG_ANALYZEDURATION_HEADER" -probesize "$FFMPEG_PROBESIZE_HEADER") ;;
	esac
}

# Determine output codec for a subtitle track when muxing to MKV.
# Echoes "copy" for codecs MKV carries, "srt" for text formats ffmpeg can
# decode but MKV can't hold, or "drop".
#
# Deliberately a list of KNOWN-GOOD codecs rather than a list of known-bad
# ones: an unknown codec falling through to "copy" makes the matroska muxer
# reject the whole encode (dvb_teletext from DVB recordings, BD TextST, ARIB
# captions). Dropping one subtitle track beats losing the episode.
get_subtitle_output_codec() {
	local input="$1"
	local track_index="$2"
	local codec
	codec=$(probe_value "$input" "s:${track_index}" codec_name)
	case "$codec" in
		# Native to Matroska
		subrip|srt|ass|ssa|hdmv_pgs_subtitle|dvd_subtitle|dvb_subtitle)
			echo "copy" ;;
		# Text formats ffmpeg decodes but MKV doesn't carry (or that players
		# handle poorly) — convert losslessly enough to SRT
		mov_text|webvtt|text)
			echo "srt" ;;
		# Everything else: closed captions embedded in the video (eia_608/708),
		# teletext, TTML (ffmpeg has no TTML decoder, so the old ttml→srt
		# mapping could only fail), BD TextST, ARIB, bin_data, unknown
		*)
			echo "drop" ;;
	esac
}

# Get duration of a video file in seconds
get_video_duration() {
	local input="$1"
	local duration
	duration=$(get_duration "$input")

	# Handle empty or invalid durations
	if ! [[ "$duration" =~ ^[0-9]+\.?[0-9]*$ ]]; then
		echo "0"
		return
	fi

	# Convert to integer (round down)
	printf "%.0f" "$duration"
}

# Find m2ts files in Blu-ray disc structure, filtering by duration
# Recursively searches for BDMV/STREAM directories
find_bd_m2ts_files() {
	local search_path="$1"
	local min_duration="$2"

	# Find all STREAM directories in the BD structure
	while IFS= read -r -d '' stream_dir; do
		# Find all m2ts files in this STREAM directory
		while IFS= read -r -d '' m2ts_file; do
			local duration=$(get_video_duration "$m2ts_file")

			# Only include files meeting minimum duration
			if [[ "$duration" -ge "$min_duration" ]]; then
				echo "$m2ts_file"
			fi
		done < <(find "$stream_dir" -maxdepth 1 -type f -iname "*.m2ts" -print0 2>/dev/null | sort -z)
	done < <(find "$search_path" -type d -iname "STREAM" -path "*/BDMV/STREAM" -print0 2>/dev/null | sort -z)
}

# Longest of the given files by duration (unreadable files are skipped).
pick_longest_file() {
	local best="" best_d=0 f d
	for f in "$@"; do
		d=$(get_video_duration "$f")
		if [[ "$d" =~ ^[0-9]+$ && $d -gt $best_d ]]; then
			best_d=$d; best="$f"
		fi
	done
	printf '%s' "$best"
}

# Does a Blu-ray's title list look like one feature plus extras, rather than a
# disc of episodes? A feature dominates: at least an hour, and at least twice
# the next-longest title. A TV disc's episodes are all of similar length.
bd_looks_like_movie() {
	local f d first=0 second=0
	for f in "$@"; do
		d=$(get_video_duration "$f")
		[[ "$d" =~ ^[0-9]+$ ]] || continue
		if [[ $d -gt $first ]]; then
			second=$first; first=$d
		elif [[ $d -gt $second ]]; then
			second=$d
		fi
	done
	[[ $first -ge 3600 && $first -ge $((second * 2)) ]]
}

# Determine color space conversion strategy for hardware encoding
# Returns: "none" | "bt601" | "bt709" | "tag601" | "tag709" | "hdr"
# - none:   No conversion needed, color space already compatible
# - bt601:  Convert pixels to BT.601 (tagged SD with a mismatched space)
# - bt709:  Convert pixels to BT.709 (tagged HD with a mismatched space)
# - tag601: Untagged SD — no conversion, tag output BT.601 by convention
# - tag709: Untagged HD — no conversion, tag output BT.709 by convention
# - hdr:    HDR/wide-gamut — preserve metadata, no conversion
get_colorspace_conversion() {
	local source_file="$1"
	local height="$2"
	local quiet="${3:-}"  # "quiet" suppresses the advisory warnings (for the
	# second, decision-only call in build_ffmpeg_command)

	# Check for manual override
	if [[ "$COLORSPACE" != "auto" ]]; then
		case "$COLORSPACE" in
			bt709|bt601)
				# User explicitly requested this color space conversion
				echo "$COLORSPACE"
				return
				;;
			hdr|none)
				# User explicitly disabled conversion or wants HDR preserved
				echo "none"
				return
				;;
			*)
				# Invalid value, fall through to auto detection
				[[ "$quiet" != "quiet" ]] && echo "    Warning: Invalid COLORSPACE value '$COLORSPACE', using auto detection" >&2
				;;
		esac
	fi

	# Get color metadata
	local color_space color_transfer color_primaries side_data
	color_space=$(probe_value "$source_file" v:0 color_space)
	color_transfer=$(probe_value "$source_file" v:0 color_transfer)
	color_primaries=$(probe_value "$source_file" v:0 color_primaries)
	side_data=$(probe_value "$source_file" v:0 side_data_type)

	# Check for Dolby Vision - cannot be preserved during transcoding
	if [[ "${side_data,,}" == *"dovi configuration record"* && "$quiet" != "quiet" ]]; then
		echo -e "${YELLOW}    WARNING: Dolby Vision detected - will be stripped during transcoding${RESET}" >&2
		echo -e "${YELLOW}    Only HDR10 base layer will be preserved (colors may appear washed out)${RESET}" >&2
		echo -e "${YELLOW}    Consider keeping the original file for Dolby Vision playback${RESET}" >&2
	fi

	# Detect HDR content and preserve it
	# HDR10: smpte2084 (PQ), HDR10+: same as HDR10, HLG: arib-std-b67
	if [[ "$color_transfer" =~ ^(smpte2084|arib-std-b67)$ ]]; then
		echo "hdr"
		return
	fi

	# BT.2020 color space typically indicates HDR or wide color gamut content
	if [[ "$color_space" == "bt2020nc" || "$color_primaries" == "bt2020" ]]; then
		echo "hdr"
		return
	fi

	# Untagged or partly-tagged source: there's nothing reliable to convert
	# FROM, so we don't run a conversion — but the output should still declare a
	# color space by convention (SD is BT.601, HD is BT.709). This is lossless
	# VUI metadata and replaces the old "unsafe" path, which could only warn.
	# SD DVDs in particular are BT.601 but almost always ship untagged.
	if [[ "$color_space" =~ ^(unknown|)$ ]] || [[ "$color_transfer" =~ ^(unknown|)$ ]] || [[ "$color_primaries" =~ ^(unknown|)$ ]]; then
		if [[ "$height" =~ ^[0-9]+$ ]] && [[ $height -le 576 ]]; then
			echo "tag601"
		else
			echo "tag709"
		fi
		return
	fi

	# Determine target color space based on resolution
	local target_space
	if [[ "$height" =~ ^[0-9]+$ ]] && [[ $height -le 576 ]]; then
		target_space="bt601"
	else
		target_space="bt709"
	fi

	# Check if current color space is already compatible with VAAPI
	if [[ "$target_space" == "bt709" ]]; then
		# For HD content, bt709 is ideal
		if [[ "$color_space" == "bt709" ]]; then
			echo "none"
			return
		fi

		# Legacy spaces that need conversion to bt709
		if [[ "$color_space" =~ ^(bt470bg|smpte170m|bt601)$ ]]; then
			echo "bt709"
			return
		fi
	else
		# For SD content, bt601 is ideal
		if [[ "$color_space" == "bt601" ]]; then
			echo "none"
			return
		fi

		# SMPTE170M: Hardware encoding automatically falls back to software (see should_use_software_encoder)
		# No conversion needed - software handles SMPTE170M correctly as-is
		if [[ "$color_space" == "smpte170m" ]]; then
			echo "none"
			return
		fi

		# bt470bg is close to bt601, but convert for consistency
		if [[ "$color_space" == "bt470bg" ]]; then
			echo "bt601"
			return
		fi

		# HD content being downscaled or upscaled SD
		if [[ "$color_space" == "bt709" ]]; then
			echo "bt601"
			return
		fi
	fi

	# Other color spaces (bt2020, smpte240m, etc.) - convert to appropriate target
	echo "$target_space"
}

# Determine optimal encoder based on video characteristics
# Returns "libx265" for software or "hevc_vaapi" for hardware encoding.
# Needs load_vainfo to have run in the parent shell.
should_use_software_encoder() {
	local source_file="$1"

	# A retry after the hardware path failed goes to software unconditionally.
	if [[ "$SOFTWARE_RETRY" == "true" ]]; then
		echo "libx265"
		return
	fi

	local bit_depth source_codec profile
	bit_depth=$(target_bit_depth "$source_file")
	source_codec=$(probe_value "$source_file" v:0 codec_name)

	# ─── HARD BLOCKERS: the hardware can't encode this ───

	# The GPU needs an HEVC *encode* entrypoint for the bit depth we will
	# actually encode at (after the 8→10 upgrade / 12→10 downgrade). Matching
	# the profile name alone isn't enough: vainfo also lists decode-only
	# profiles, and a GPU that decodes Main10 but can't encode it (Polaris, for
	# instance) would pass and then fail on every upgraded file.
	case "$bit_depth" in
		12) profile="Main12" ;;
		10) profile="Main10" ;;
		*)  profile="Main" ;;
	esac
	if [[ -z "$VAINFO_OUTPUT" ]]; then
		# No vainfo (or no answer from the device): nothing to verify against.
		echo "libx265"
		return
	fi
	if [[ "$(vaapi_encode_entrypoint "$profile")" == "none" ]]; then
		echo "libx265"
		return
	fi

	# DV codec has known hardware encoding issues
	if [[ "$source_codec" == "dvvideo" ]]; then
		echo "libx265"
		return
	fi

	# ─── Everything below the hard blockers encodes in hardware ───
	#
	# Earlier versions also routed SD BT.601 (tagged smpte170m or untagged),
	# interlaced content, and 4:2:2/4:4:4 sources to software. None of those
	# rationales hold:
	#   • Color: the "VAAPI mangles BT.601" artifacts were really matrix
	#     mistagging — the bitstream signaling BT.709 on SD so players applied
	#     the wrong matrix. build_ffmpeg_command now tags the output BT.601
	#     explicitly, so the encoder isn't guessing and the colors are correct.
	#   • Interlacing: the VAAPI path deinterlaces/inverse-telecines on the CPU
	#     (bwdif/nnedi/fieldmatch) before hwupload, so it uses the exact same
	#     field processing software encoding would.
	#   • Chroma: the filter chain ends in format=nv12/p010le before hwupload,
	#     so the GPU only ever sees 4:2:0. (The old check also only matched the
	#     8-bit names, so yuv422p10le went to hardware anyway.)
	#
	# Hardware HEVC is several times faster at a fraction of the power (SD runs
	# into the thousands of fps), and libx265's marginally smaller file at equal
	# quality doesn't justify the time and wattage for most content. So once a
	# clip clears the genuine capability blockers above, it encodes in hardware.
	echo "hevc_vaapi"
}

# Get appropriate bitrate for audio track based on channel count
get_audio_bitrate() {
	local input="$1"
	local track_index="$2"

    # Get channel count for this audio track
    local channels
    channels=$(probe_value "$input" "a:$track_index" channels)

    # Default to stereo if detection fails
    if [[ -z "$channels" ]] || ! [[ "$channels" =~ ^[0-9]+$ ]]; then
	    echo "$AUDIO_BITRATE_STEREO"
	    return
    fi

    # Return appropriate bitrate based on channel count
    if [[ $channels -eq 1 ]]; then
	    echo "$AUDIO_BITRATE_MONO"
    elif [[ $channels -le 2 ]]; then
	    echo "$AUDIO_BITRATE_STEREO"
    elif [[ $channels -le 6 ]]; then
	    echo "$AUDIO_BITRATE_SURROUND"
    else
	    echo "$AUDIO_BITRATE_SURROUND_PLUS"
    fi
}

# Encoder options for re-encoding one audio track (input a:$2 → output a:$3).
#
# AUDIO_PROFILE=auto chooses per track by bitrate per channel. HE-AAC's SBR
# synthesizes the top octave from a parametric description, which is a large
# win at low rates per channel and a loss once there are enough bits to code
# that band properly — at the stereo and mono defaults (64 and 96 kbps per
# channel) AAC-LC is the transparent choice. The surround defaults (32 kbps
# per channel) are where HE-AAC belongs. Profiles other than LC exist only in
# libfdk_aac, so with any other AAC encoder auto passes no profile at all.
get_audio_encode_opts() {
	local input="$1" in_idx="$2" out_idx="$3"
	local bitrate channels profile kbps
	bitrate=$(get_audio_bitrate "$input" "$in_idx")
	channels=$(probe_value "$input" "a:$in_idx" channels)
	[[ "$channels" =~ ^[0-9]+$ && "$channels" -gt 0 ]] || channels=2

	profile="$AUDIO_PROFILE"
	if [[ "$profile" == "auto" ]]; then
		profile=""
		if [[ "$AUDIO_CODEC" == "libfdk_aac" ]]; then
			kbps="${bitrate%[kK]}"
			if [[ "$kbps" =~ ^[0-9]+$ ]] && (( kbps / channels <= AUDIO_HE_MAX_KBPS_PER_CHANNEL )); then
				profile="aac_he"
			else
				profile="aac_low"
			fi
		fi
	fi

	local opts="-c:a:${out_idx} ${AUDIO_CODEC}"
	[[ -n "$profile" ]] && opts+=" -profile:a:${out_idx} ${profile}"
	echo "${opts} -b:a:${out_idx} ${bitrate}"
}

# Get audio track info and determine default audio track
get_audio_track_info() {
	local input="$1"
	local prefer_lang="$2"  # Language to prefer (empty = use first track)

    # Get all audio tracks with their language, one line per real stream (an
    # empty line for an untagged one) — see count_streams for why this can't be
    # a -show_entries query on TS sources.
    local audio_info
    audio_info=$(probe_list "$input" a TAG:language)

    local default_index=0
    local track_index=0

    while IFS= read -r lang; do
	    # If we have a preferred language and this track matches, use it
	    if [[ -n "$prefer_lang" && "$lang" == "$prefer_lang" ]]; then
		    default_index=$track_index
		    echo "$default_index|$lang"
		    return
	    fi
	    track_index=$((track_index + 1))
    done <<< "$audio_info"

    # No match found, return first track with its language
    local first_lang
    first_lang=$(head -1 <<<"$audio_info")
    echo "0|${first_lang:-und}"
}

# Check if an audio track should be included based on language filtering
should_include_audio_track() {
	local input="$1"
	local track_index="$2"

    # If language filtering is disabled, include all tracks
    if [[ "$AUDIO_FILTER_LANGUAGES" != "true" ]]; then
	    echo "true"
	    return
    fi

    # Get track language and title. A stream with no language tag at all yields
    # an empty string here (not "und"); DVD/VOB, MPEG-PS/TS, and AVI sources are
    # routinely untagged, so treat empty as 'und' — otherwise every untagged
    # secondary track would fail the language filter and be dropped.
    local lang title
    lang=$(probe_value "$input" "a:$track_index" TAG:language)
    lang="${lang:-und}"
    title=$(probe_value "$input" "a:$track_index" TAG:title)

    # Always include if it's a commentary track (check title for "commentary" case-insensitive)
    if [[ -n "$title" ]] && [[ "$title" =~ [Cc]ommentary ]]; then
	    echo "true"
	    return
    fi

    # Build list of allowed languages
    # Start with user's default language
    local allowed_langs="$LANGUAGE"

    # Add original language if in original language mode
    if [[ "$PREFER_ORIGINAL" == "true" && -n "$ORIGINAL_LANGUAGE" ]]; then
	    allowed_langs="$allowed_langs,$ORIGINAL_LANGUAGE"
    fi

    # Always include 'und' (undetermined) tracks
    allowed_langs="$allowed_langs,und"

    # Check if track language is in the allowed list
    IFS=',' read -ra ALLOWED_LANGS <<< "$allowed_langs"
    for allowed in "${ALLOWED_LANGS[@]}"; do
	    # Trim whitespace
	    allowed=$(echo "$allowed" | xargs)
	    if [[ "$lang" == "$allowed" ]]; then
		    echo "true"
		    return
	    fi
    done

    # Track doesn't match criteria
    echo "false"
}

# Check if a subtitle track should be included based on language filtering
should_include_subtitle_track() {
	local input="$1"
	local track_index="$2"

    # Get track language. As with audio, an untagged subtitle stream yields an
    # empty string (common on DVD/VOB rips); treat it as 'und' so it isn't
    # silently discarded by the language filter.
    local lang
    lang=$(probe_value "$input" "s:$track_index" TAG:language)
    lang="${lang:-und}"

    # Build list of allowed languages from LANGUAGE setting (can be comma-separated).
    # Always include 'und' so untagged subtitle tracks survive filtering.
    local allowed_langs="$LANGUAGE,und"

    # Check if track language is in the allowed list
    IFS=',' read -ra ALLOWED_LANGS <<< "$allowed_langs"
    for allowed in "${ALLOWED_LANGS[@]}"; do
	    # Trim whitespace
	    allowed=$(echo "$allowed" | xargs)
	    if [[ "$lang" == "$allowed" ]]; then
		    echo "true"
		    return
	    fi
    done

    # Track doesn't match criteria
    echo "false"
}

# Read a subtitle track's cue count from container metadata, with no demux.
# mkvmerge/MakeMKV write a per-track NUMBER_OF_FRAMES statistics tag (the cue
# count for subtitle tracks); some files expose nb_frames instead. Echoes an
# integer, or nothing if no such metadata exists.
get_subtitle_cue_count() {
	local input="$1"
	local sub_idx="$2"
	local count
	# Statistics tag (may be plain or language-suffixed, e.g. NUMBER_OF_FRAMES-eng)
	count=$(probe_value "$input" "s:${sub_idx}" 'TAG:NUMBER_OF_FRAMES*' | tr -dc '0-9')
	if [[ -n "$count" ]]; then echo "$count"; return; fi
	# Container-provided frame count, when present (often N/A for subtitles)
	count=$(probe_value "$input" "s:${sub_idx}" nb_frames | tr -dc '0-9')
	if [[ -n "$count" ]]; then echo "$count"; fi
	return 0
}

# Estimate subtitle cue density (cues per minute) for a track. Strategy:
#   1. Read the cue count from container metadata (instant, no demux) — this
#      covers virtually all mkvmerge/MakeMKV output.
#   2. If there's no such metadata, an exact count requires demuxing the whole
#      subtitle stream, which is expensive on a large file over a network share.
#      We do that only for short files (cheap) or when SUBTITLE_FORCED_DEEP_SCAN
#      is enabled, printing a heads-up first. Otherwise we report nothing, and
#      the caller falls back to flag/title (treating the track as full).
# Echoes a float, or nothing when undeterminable.
subtitle_cues_per_min() {
	local input="$1"
	local sub_idx="$2"

	local duration
	duration=$(get_duration "$input")
	[[ "$duration" =~ ^[0-9]+\.?[0-9]*$ ]] || return 0
	(( $(echo "$duration > 0" | bc -l 2>/dev/null || echo 0) )) || return 0

	# 1. Instant: cue count from metadata.
	local count
	count=$(get_subtitle_cue_count "$input" "$sub_idx")
	if [[ -n "$count" ]]; then
		echo "$(echo "scale=4; ($count * 60) / $duration" | bc -l 2>/dev/null)"
		return
	fi

	# 2. No metadata: full demux, gated on cost.
	local do_scan=false
	(( $(echo "$duration <= 900" | bc -l 2>/dev/null || echo 0) )) && do_scan=true
	[[ "$SUBTITLE_FORCED_DEEP_SCAN" == "true" ]] && do_scan=true
	if [[ "$do_scan" != "true" ]]; then
		return  # undeterminable cheaply; caller treats as full
	fi
	if (( $(echo "$duration > 900" | bc -l 2>/dev/null || echo 0) )); then
		echo -e "${YELLOW}    Scanning subtitle cues (no count metadata; may take a moment over network)...${RESET}" >&2
	fi
	local events
	events=$(ffprobe -v quiet -select_streams "s:${sub_idx}" -show_entries packet=pts \
		-of csv=p=0 "$input" 2>/dev/null | grep -c . || true)
	echo "scale=4; ($events * 60) / $duration" | bc -l 2>/dev/null
}

# Classify a subtitle track as "forced" (signs/songs/foreign-dialogue only) or
# "full" (complete dialogue). Strategy, cheapest-first:
#   1. The 'forced' disposition flag — authoritative when the muxer set it.
#   2. The title tag — "forced", "signs", or "songs" (case-insensitive).
#   3. Cue density — forced tracks light up only a handful of times per film,
#      full tracks run continuously. Only consulted when 1 and 2 are silent and
#      SUBTITLE_FORCED_DETECT_DENSITY is enabled.
# Echoes "forced" or "full".
classify_subtitle_track() {
	local input="$1"
	local sub_idx="$2"

	# 1. Disposition flag
	local forced_flag
	forced_flag=$(probe_value "$input" "s:${sub_idx}" DISPOSITION:forced)
	if [[ "$forced_flag" == "1" ]]; then
		echo "forced"
		return
	fi

	# 2. Title tag
	local title
	title=$(probe_value "$input" "s:${sub_idx}" TAG:title)
	if [[ "$title" =~ [Ff]orced|[Ss]igns|[Ss]ongs ]]; then
		echo "forced"
		return
	fi

	# 3. Cue-density fallback (opt-in; metadata flag and title were inconclusive).
	#    Cheap when the file carries cue-count metadata; see subtitle_cues_per_min.
	if [[ "$SUBTITLE_FORCED_DETECT_DENSITY" == "true" ]]; then
		local per_min
		per_min=$(subtitle_cues_per_min "$input" "$sub_idx")
		if [[ -n "$per_min" ]] && (( $(echo "$per_min < $SUBTITLE_FORCED_MAX_EVENTS_PER_MIN" | bc -l 2>/dev/null || echo 0) )); then
			echo "forced"
			return
		fi
	fi

	echo "full"
}

# Choose which subtitle track (if any) to enable by default, and whether it is a
# forced track. Two situations drive the decision:
#
#   * Default audio is NOT in the viewer's language (foreign film, or
#     original-language mode): we want a FULL track to translate all dialogue, so
#     pick the first full preferred-language track. If only a forced track
#     exists, fall back to it rather than leaving the viewer with nothing.
#
#   * Default audio IS already in the viewer's language (e.g. "Revolver", an
#     English film with untranslated Mandarin scenes): we don't want full subs,
#     but we DO want a forced/signs track so those scenes and on-screen signage
#     get translated automatically. Controlled by FORCED_SUBS_ON_NATIVE_AUDIO.
#
# Echoes "INPUT_SUB_INDEX|forced", "INPUT_SUB_INDEX|full", or "-1|none".
select_default_subtitle() {
	local input="$1"
	local audio_lang="$2"      # Language of the default audio track
	local native_langs="$3"    # Viewer's language(s), comma-separated (e.g. "eng" or "eng,spa")

	# One line per real subtitle stream (see count_streams); a zero-stream file
	# yields no lines, so the walk below never classifies a phantom index.
	local sub_info
	sub_info=$(probe_list "$input" s TAG:language)

	IFS=',' read -ra NATIVE_LANGS <<< "$native_langs"

	# Is the default audio already in one of the viewer's languages?
	local audio_is_native=false
	local native
	for native in "${NATIVE_LANGS[@]}"; do
		native=$(echo "$native" | xargs)
		if [[ "$audio_lang" == "$native" ]]; then
			audio_is_native=true
			break
		fi
	done

	# Walk preferred-language subtitle tracks, recording the first forced and the
	# first full track we encounter.
	local track_index=0
	local first_forced=-1
	local first_full=-1
	while IFS= read -r lang; do
		local match=false
		for native in "${NATIVE_LANGS[@]}"; do
			native=$(echo "$native" | xargs)
			if [[ "$lang" == "$native" ]]; then
				match=true
				break
			fi
		done
		if [[ "$match" == "true" ]]; then
			local kind
			kind=$(classify_subtitle_track "$input" "$track_index")
			if [[ "$kind" == "forced" && $first_forced -eq -1 ]]; then
				first_forced=$track_index
			elif [[ "$kind" == "full" && $first_full -eq -1 ]]; then
				first_full=$track_index
			fi
		fi
		track_index=$((track_index + 1))
	done < <(printf '%s' "${sub_info:+$sub_info$'\n'}")

	if [[ "$audio_is_native" == "true" ]]; then
		# Native audio: only a forced/signs track is wanted, and only if enabled
		if [[ "$FORCED_SUBS_ON_NATIVE_AUDIO" == "true" && $first_forced -ne -1 ]]; then
			echo "${first_forced}|forced"
		else
			echo "-1|none"
		fi
	else
		# Foreign audio: prefer a full track, fall back to forced if that's all
		if [[ $first_full -ne -1 ]]; then
			echo "${first_full}|full"
		elif [[ $first_forced -ne -1 ]]; then
			echo "${first_forced}|forced"
		else
			echo "-1|none"
		fi
	fi
}

# Check if file should be split by chapters
should_split_by_chapters() {
	local input="$1"
	local content_type="$2"

	# Chapter count is the cheap pre-check
	local chapter_count
	chapter_count=$(get_chapter_count "$input")
	[[ $chapter_count -gt 1 ]] || { echo "false"; return; }

	# A file is only split when its chapters actually mark episode boundaries.
	# Rather than guess from file length (a single drama episode can run 70+
	# minutes, while a multi-episode disc and a single episode can be the same
	# size), require evidence: an explicit per-episode count, or a confident
	# repeating episodic period from detect_chapters_per_episode (which returns
	# "0" when the chapters are intra-episode scene markers). This is what keeps
	# a long single episode with scene chapters from being shredded into scenes.
	local has_grouping="false"
	if [[ "$CHAPTERS_PER_EPISODE" != "auto" ]]; then
		has_grouping="true"            # user specified the grouping explicitly
	elif [[ "$(detect_chapters_per_episode "$input")" != "0" ]]; then
		has_grouping="true"            # a real episodic period was detected
	fi
	[[ "$has_grouping" == "true" ]] || { echo "false"; return; }

	if [[ "$SPLIT_CHAPTERS" == "true" ]]; then
		echo "true"; return
	elif [[ "$SPLIT_CHAPTERS" == "auto" ]]; then
		[[ "$content_type" == "series" ]] && { echo "true"; return; }
	fi

	echo "false"
}

# Numeric check for the non-negative values bc produces here. Also accepts bc's
# leading-zero-less output for values in (0,1) — bc prints "0.24" as ".24",
# which a leading-digit-anchored regex wrongly rejects. Rejects negatives and
# garbage so bad chapter data bails out.
is_numeric() { [[ "$1" =~ ^[0-9]*\.?[0-9]+$ ]]; }

# Detect optimal chapters per episode grouping.
#
# Scores each candidate grouping by how uniform its full (g-chapter) episodes
# are: disc-authored episodes share a near-identical chapter layout (e.g. OP,
# two content parts, ED, next-episode preview), so the correct grouping has by
# far the lowest episode-to-episode duration variance. A leftover smaller than g
# becomes a short final episode (a finale with no next-ep preview, which is what
# makes a disc's chapter count indivisible) — it's allowed but excluded from the
# uniformity score so it can't penalize the right grouping. Lowest stddev wins,
# with a 15-35 min mean-episode gate to rule out the degenerate 1-chapter case.
detect_chapters_per_episode() {
	local input="$1"

	local -a chapter_times=()
	readarray -t chapter_times < <(get_chapter_times "$input")
	local chapter_count=${#chapter_times[@]}
	[[ $chapter_count -eq 0 ]] && { echo "0"; return; }

	local total_duration
	total_duration=$(get_duration "$input")
	total_duration=${total_duration//,/}
	is_numeric "$total_duration" || { echo "0"; return; }

	# Per-chapter durations (last chapter runs to end of file)
	local durations=() i
	for ((i=0; i<chapter_count; i++)); do
		local start="${chapter_times[$i]}" end
		if (( i+1 < chapter_count )); then end="${chapter_times[$((i+1))]}"; else end="$total_duration"; fi
		is_numeric "$start" && is_numeric "$end" || { echo "0"; return; }
		local d=$(echo "$end - $start" | bc 2>/dev/null)
		is_numeric "$d" || { echo "0"; return; }
		durations+=("$d")
	done

	# Structural-period detection. Disc-authored episodes repeat a chapter layout
	# that includes at least one recurring marker (OP, recap, title card, next-
	# episode preview), so the true chapters-per-episode is the smallest grouping
	# g at which the duration sequence repeats: a low mean relative difference
	# between chapter i and chapter i+g. This keys on repeating structure rather
	# than absolute length, so it works identically for ~11-minute cartoons and
	# ~50-minute dramas — unlike a fixed episode-length window, which can't bound
	# both. One awk pass scores every candidate grouping.
	local thresh="0.18"    # mean relative diff at/below this == episode-aligned
	local min_ep_sec=120   # ignore groupings implying sub-2-minute episodes

	local scores
	scores=$(printf '%s\n' "${durations[@]}" | awk -v gmax=8 '
	{ d[NR]=$1+0; n=NR }
	END {
	for (g=1; g<=gmax; g++) {
		if (int(n/g) < 2) continue
			sum=0; cnt=0
			for (i=1; i+g<=n; i++) {
				a=d[i]; b=d[i+g]; mx=(a>b)?a:b
				if (mx<=0) continue
					diff=a-b; if (diff<0) diff=-diff
					sum+=diff/mx; cnt++
				}
				if (cnt>0) printf "%d %.4f\n", g, sum/cnt
				}
			}')

	# Smallest grouping at/below threshold wins (the base period, not a multiple).
	local g score
	while read -r g score; do
		[[ -z "$g" ]] && continue
		local ep_len_int
		ep_len_int=$(awk -v t="$total_duration" -v g="$g" -v c="$chapter_count" 'BEGIN{printf "%.0f", t*g/c}')
		(( ep_len_int < min_ep_sec )) && continue
		if awk -v s="$score" -v t="$thresh" 'BEGIN{exit !(s<=t)}'; then
			echo "$g"; return
		fi
	done <<< "$scores"

	# No grouping repeats cleanly: the chapters are intra-episode scene markers,
	# not episode boundaries (e.g. a single long drama episode with scene
	# chapters). Signal "no episodic period" so the caller keeps the file whole.
	echo "0"
}

# Infer content type from directory structure
infer_type() {
	local source="$1"

    # Check for season/disc patterns (case-insensitive)
    if [[ "$source" =~ [Ss][0-9]+[^0-9]*[Dd][0-9]+ ]] || [[ "$source" =~ [Ss]eason.*[0-9]+ ]]; then
	    echo "series"
	    return
    fi

    # Check if directory contains S#D# subdirectories (multi-season series, case-insensitive)
    shopt -s nullglob nocaseglob
    local season_dirs=("$source"/*[Ss][0-9]*[Dd][0-9]*)
    shopt -u nullglob nocaseglob
    if [[ ${#season_dirs[@]} -gt 0 ]]; then
	    echo "series"
	    return
    fi

    # "Season N" / "Series N" or bare "Disc N" subdirectories (the
    # Season 1/Disc 1/ layout, or a season folder's own discs)
    local d b
    for d in "$source"/*/; do
	    [[ -d "$d" ]] || continue
	    b=$(basename "$d")
	    if [[ "$(season_from_path "$b")" != "UNKNOWN" ]] || is_bare_disc_dir "$b"; then
		    echo "series"
		    return
	    fi
    done

    # Check if directory contains multiple video files
    local video_count=$(count_video_files "$source")
    if [[ $video_count -gt 1 ]]; then
	    echo "series"
	    return
    fi

    # Default to movie for single file
    echo "movie"
}

# Extract a SEASON number from a single path component (directory or file name).
# Echoes the number (no leading zeros) or "UNKNOWN". Used both for directory
# layouts (S02D1, "Season 2") and as the dirname half of season detection.
season_from_path() {
	local s="$1"
	# S#D# disc directory (e.g. S02D1, Show.S2.D1)
	if [[ "$s" =~ [Ss]([0-9]+)[^0-9]*[Dd][0-9]+ ]]; then echo "$((10#${BASH_REMATCH[1]}))"; return; fi
	# "Season N" / "Series N"
	if [[ "$s" =~ [Ss](eason|eries)[[:space:]._-]*([0-9]+) ]]; then echo "$((10#${BASH_REMATCH[2]}))"; return; fi
	# Bare zero-padded S## token
	if [[ "$s" =~ [Ss]([0-9]{2}) ]]; then echo "$((10#${BASH_REMATCH[1]}))"; return; fi
	echo "UNKNOWN"
}

# Disc number from a path component: S01D02, Show_D3, "Disc 2", "Disk 02".
# The D must not follow a letter, so "Breaking Bad 2" isn't read as disc 2.
# Echoes the number, or 0 when there is none.
disc_from_path() {
	local s="$1"
	if [[ "$s" =~ (^|[^[:alpha:]])[Dd]([Ii][Ss][CcKk])?[[:space:]._-]*([0-9]+) ]]; then
		echo "$((10#${BASH_REMATCH[3]}))"
	else
		echo "0"
	fi
}

# A directory that is nothing but a disc label: "Disc 1", "Disk 02", "D3".
is_bare_disc_dir() {
	[[ "$1" =~ ^[Dd]([Ii][Ss][CcKk])?[[:space:]._-]*[0-9]+$ ]]
}

# Does a directory directly contain any input video file?
dir_has_video() {
	local -a _dhv=()
	find_video_files "$1" _dhv
	[[ ${#_dhv[@]} -gt 0 ]]
}

# Get all seasons present under a source directory. Unions three signals so that
# disc-based layouts, "Season N" folders, and flat directories whose season
# lives only in the filenames are all detected:
#   1. S#D# disc subdirectories
#   2. "Season N" / "Series N" subdirectories
#   3. Season tags in the video filenames themselves (top level + one level deep)
# Echoes the unique season numbers, one per line, sorted ascending.
get_all_seasons() {
	local source="$1"
	local -A season_set=()

	shopt -s nullglob nocaseglob
	# 1 + 2: season-bearing subdirectories
	local dir b s
	for dir in "$source"/*[Ss][0-9]*[Dd][0-9]* "$source"/*[Ss]eason* "$source"/*[Ss]eries*; do
		[[ -d "$dir" ]] || continue
		s=$(season_from_path "$(basename "$dir")")
		[[ "$s" != "UNKNOWN" ]] && season_set["$s"]=1
	done
	shopt -u nullglob nocaseglob

	# 3: season tags in filenames (handles flat multi-season dirs and mixed layouts)
	local ext f
	for ext in $INPUT_VIDEO_EXTENSIONS; do
		while IFS= read -r -d '' f; do
			s=$(get_season_num "$(basename "$f")")
			[[ "$s" != "UNKNOWN" ]] && season_set["$s"]=1
		done < <(find "$source" -maxdepth 2 -type f -iname "*.$ext" -print0 2>/dev/null)
	done

	if [[ ${#season_set[@]} -gt 0 ]]; then
		printf '%s\n' "${!season_set[@]}" | sort -n
	fi
}

# Find video files in directory using configured extensions
# Usage: find_video_files "/path/to/dir" array_name
find_video_files() {
	local dir="$1"
	local -n result_array=$2

	# nocaseglob so UPPERCASE.MKV / .MP4 etc. are matched too — count_video_files
	# uses find -iname, so without this the two disagree: a dir of .MKV files is
	# counted as "has video" (→ series inference) but then yields zero here.
	result_array=()
	shopt -s nullglob nocaseglob
	for ext in $INPUT_VIDEO_EXTENSIONS; do
		result_array+=("$dir"/*."$ext")
	done
	shopt -u nullglob nocaseglob
}

# Count video files in directory
count_video_files() {
	local dir="$1"
	local count=0

	for ext in $INPUT_VIDEO_EXTENSIONS; do
		local ext_count=$(find "$dir" -maxdepth 1 -iname "*.$ext" 2>/dev/null | wc -l)
		count=$((count + ext_count))
	done

	echo "$count"
}

# Extract season number from a full path, defaulting to 1 when nothing matches.
# Scans path components from the most specific (the item itself) outward so a
# disc/season folder anywhere in the path is honored.
extract_season() {
	local source="$1"
	local component s
	# Walk path components leaf-first
	while [[ -n "$source" && "$source" != "." && "$source" != "/" ]]; do
		component=$(basename "$source")
		s=$(season_from_path "$component")
		[[ "$s" != "UNKNOWN" ]] && { echo "$s"; return; }
		source=$(dirname "$source")
	done
	echo "1"  # Default to season 1
}

# Decide which season a file belongs to, most specific signal first:
#   1. the file's own name (e.g. Show_S02_E01.mkv)
#   2. its containing directory (S02D1, "Season 2")
#   3. the season currently being processed (context fallback)
# This is what lets a flat directory of mixed-season files split correctly while
# leaving path-separated disc/season layouts working exactly as before.
#
# $4 (allow_ctx_fallback, default "true") gates the context fallback. When a
# directory holds MORE than one season and a file carries no season signal of
# its own (neither name nor container), the context fallback would otherwise
# match that file in EVERY season pass and transcode it once per season. Callers
# processing multiple seasons pass "true" only for the first (lowest) season, so
# a truly tagless file is claimed exactly once instead of duplicated; in later
# seasons it returns UNKNOWN and is skipped.
get_effective_season() {
	local file="$1"
	local container="$2"
	local ctx_season="$3"
	local allow_ctx_fallback="${4:-true}"
	local s
	s=$(get_season_num "$(basename "$file")")
	[[ "$s" != "UNKNOWN" ]] && { echo "$s"; return; }
	s=$(season_from_path "$(basename "$container")")
	[[ "$s" != "UNKNOWN" ]] && { echo "$s"; return; }
	# A bare disc folder inside a season folder (Season 2/Disc 1/): the season
	# is one level up. Only below the source root, so a season-looking name
	# above the directory the user pointed at can't leak in.
	if [[ "${container%/}" != "${SOURCE_DIR%/}" ]] && is_bare_disc_dir "$(basename "$container")"; then
		s=$(season_from_path "$(basename "$(dirname "$container")")")
		[[ "$s" != "UNKNOWN" ]] && { echo "$s"; return; }
	fi
	if [[ "$allow_ctx_fallback" == "true" ]]; then
		echo "$ctx_season"
	else
		echo "UNKNOWN"
	fi
}

# Sanitize a string for use as a filename component. A name can come from a
# source's metadata title or a directory name, and titles like
# "AC/DC: Let There Be Rock" contain a '/', which would make the output path
# point at a nonexistent subdirectory and fail the mux. Replace path separators
# with a dash, flatten newlines/tabs to spaces, drop other control characters,
# strip a leading dash/dot (so a name can't turn into an option or a hidden
# file), and collapse surrounding whitespace.
sanitize_filename() {
	local s="$1"
	s="${s//\//-}"           # forward slash → dash (path separator)
	s="${s//$'\n'/ }"        # newline → space
	s="${s//$'\t'/ }"        # tab → space
	s=$(printf '%s' "$s" | tr -d '[:cntrl:]')  # remove any remaining control chars
	# Characters Windows/SMB clients can't store. Over Samba they otherwise
	# come back as mangled 8.3-style names. "Title: Subtitle" reads best as
	# "Title - Subtitle", the usual media-library convention.
	if [[ "$SAFE_FILENAMES" == "true" ]]; then
		s="${s//: / - }"
		s="${s//:/-}"
		local ch
		for ch in '?' '*' '"' '<' '>' '|' '\'; do
			s="${s//"$ch"/}"
		done
	fi
	s="${s#"${s%%[![:space:]]*}"}"   # ltrim
	s="${s%"${s##*[![:space:]]}"}"   # rtrim
	[[ "$SAFE_FILENAMES" == "true" ]] && s="${s%.}"   # Windows drops a trailing dot
	s="${s#[-.]}"            # strip a single leading dash or dot
	# Guard against an empty or dot-only result
	[[ -z "$s" || "$s" == "." || "$s" == ".." ]] && s="Untitled"
	printf '%s' "$s"
}

# Extract show/movie name from path
extract_name() {
	local source="$1"
	local type="$2"

    # For movie mode with a file, try metadata title first, then filename
    if [[ "$type" == "movie" && -f "$source" ]]; then
	    # Try to get title from metadata
	    local metadata_title
	    metadata_title=$(probe_value "$source" format TAG:title)
	    if [[ -n "$metadata_title" ]]; then
		    echo "$metadata_title"
		    return
	    fi

	# Fall back to filename
	local filename=$(basename "$source")
	# Remove extension
	filename="${filename%.*}"
	# Remove technical suffixes like _t00, _t01, etc.
	filename=$(echo "$filename" | sed -E 's/_t[0-9]{2}$//')
	# Remove disc/title markers like -B1, -D1, etc.
	filename=$(echo "$filename" | sed -E 's/-[BDT][0-9]+$//')
	# If we got a meaningful name, use it
	if [[ -n "$filename" && "$filename" != "." ]]; then
		echo "$filename"
		return
	fi
    fi

    # If source is a file, get its directory
    if [[ -f "$source" ]]; then
	    source="$(dirname "$source")"
    fi

    # Try to get parent directory name
    local dirname=""

    # If source itself is a disc directory (S#D# pattern), go up one level (case-insensitive)
    if [[ "$(basename "$source")" =~ ^.*[Ss][0-9]+[^0-9]*[Dd][0-9]+$ ]]; then
	    dirname=$(basename "$(dirname "$source")")
    else
	    # Get the parent directory name
	    dirname=$(basename "$(dirname "$source")")

	# If source itself is the show directory
	if [[ -d "$source" ]]; then
		dirname=$(basename "$source")
	fi
    fi

    # Clean up season/disc markers (case-insensitive)
    dirname=$(echo "$dirname" | sed -E 's/[[:space:]]*[Ss][0-9]+[Dd]?[0-9]*//g')
    dirname=$(echo "$dirname" | sed -E 's/[[:space:]]*[Ss]eason[[:space:]]*[0-9]+//g')
    dirname=$(echo "$dirname" | sed -E 's/[[:space:]]*[Dd]isc[[:space:]]*[0-9]+//g')
    dirname=$(echo "$dirname" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

    # A season or disc folder named only for its number ("Season 2", "Disc 1")
    # cleans to nothing — the show's name is the folder above it.
    if [[ ( -z "$dirname" || "$dirname" == "." ) && -d "$source" ]]; then
	    local up
	    up=$(dirname "$source")
	    is_bare_disc_dir "$(basename "$up")" && up=$(dirname "$up")
	    dirname=$(basename "$up")
	    dirname=$(echo "$dirname" | sed -E 's/[[:space:]]*[Ss]eason[[:space:]]*[0-9]+//g; s/^[[:space:]]*//; s/[[:space:]]*$//')
    fi

    if [[ -z "$dirname" || "$dirname" == "." ]]; then
	    dirname="Unknown"
    fi

    echo "$dirname"
}

# Normalize source input - handles both directories and files
# Sets SOURCE_DIR and populates SOURCE_FILES array if files were specified
normalize_source() {
	# Accept all arguments as separate files (handles glob expansion by shell)
	SOURCE_FILES=()
	SOURCE_DIR=""

    # Check if we have any arguments at all
    if [[ $# -eq 0 ]]; then
	    return 1
    fi

    # If we got multiple arguments, they're pre-expanded files from shell globbing
    if [[ $# -gt 1 ]]; then
	    SOURCE_FILES=("$@")
	    SOURCE_DIR="$(dirname "${SOURCE_FILES[0]}")"
	    return 0
    fi

    local source="${1}"

    # Check if source is a file
    if [[ -f "$source" ]]; then
	    # Single file
	    SOURCE_FILES=("$source")
	    SOURCE_DIR="$(dirname "$source")"
	    return 0
    fi

    # Check if source is a directory
    if [[ -d "$source" ]]; then
	    SOURCE_DIR="$source"

	    # Check if this is a BD dump by looking for BDMV/STREAM directories
	    # Captured rather than piped into grep -q (SIGPIPE under pipefail).
	    local has_bd_structure=false
	    if [[ -n "$(find "$source" -type d -iname "STREAM" -path "*/BDMV/STREAM" -print -quit 2>/dev/null)" ]]; then
		    has_bd_structure=true
	    fi

	    # If BD structure found, collect m2ts files with duration filtering
	    if [[ "$has_bd_structure" == "true" ]]; then
		    echo -e "${CYAN}Detected Blu-ray disc structure - scanning for m2ts files (minimum duration: ${BD_MIN_DURATION}s)${RESET}"
		    readarray -t SOURCE_FILES < <(find_bd_m2ts_files "$source" "$BD_MIN_DURATION")

		    if [[ ${#SOURCE_FILES[@]} -eq 0 ]]; then
			    echo -e "${RED}Error: No m2ts files found matching minimum duration${RESET}"
			    return 1
		    fi

		    echo -e "${CYAN}Found ${#SOURCE_FILES[@]} m2ts file(s) meeting duration criteria${RESET}"
		    BD_SOURCE="true"
	    fi

	    return 0
    fi

    # A glob pattern that reached us unexpanded — either quoted on the command
    # line ("/rips/episode_*.mkv", as the help shows) or an unquoted pattern that
    # matched nothing (nullglob off, so the shell handed us the literal). Expand
    # it here; if it matches files, treat them as the source list.
    if [[ "$source" == *[\*\?\[]* ]]; then
	    local -a glob_matches=()
	    local m
	    while IFS= read -r m; do
		    [[ -e "$m" ]] && glob_matches+=("$m")
	    done < <(compgen -G "$source" 2>/dev/null || true)
	    if [[ ${#glob_matches[@]} -gt 0 ]]; then
		    SOURCE_FILES=("${glob_matches[@]}")
		    SOURCE_DIR="$(dirname "${SOURCE_FILES[0]}")"
		    return 0
	    fi
    fi

    # Nothing found
    return 1
}

# Build ffmpeg command (refactored to eliminate duplication)
# Must run in the parent shell (not inside $()): it fills FFMPEG_CMD,
# FFMPEG_ENCODER and the probe/analysis caches.
build_ffmpeg_command() {
	local source_file="$1"
	local output_file="$2"
	local input_opts="${3:-}"  # Optional, for chapter extraction (default to empty)
	# Optional: a precomputed "idx|kind" subtitle decision from select_default_subtitle.
	# The series path resolves this once for its display line and passes it back here
	# so we don't classify (and re-sample) the subtitle tracks a second time. Empty
	# means compute it ourselves (movie path, dry-run).
	local precomputed_sub_spec="${4:-}"

	probe_cache_load "$source_file"
	FFMPEG_PASS1_CMD=()
	TWO_PASS_VFR_FIX=""

	# Video analysis (bit depth, encoder choice, filter chain) is only needed
	# when we're actually re-encoding. Copy-only mode keeps the source video
	# stream verbatim, so we skip all of this — including the crop/interlace
	# detection passes, which would otherwise spawn ffmpeg.
	local bit_depth="" height="" actual_codec="" encoder_type="" vf=""
	FFMPEG_ENCODER="copy"
	if [[ "$COPY_ONLY" != "true" ]]; then
		height=$(probe_value "$source_file" v:0 height)
		bit_depth=$(target_bit_depth "$source_file")

		# Determine encoder. A software retry overrides everything, including
		# an explicit VIDEO_CODEC=hevc_vaapi — otherwise the retry would rebuild
		# the same hardware command and fail the same way.
		if [[ "$SOFTWARE_RETRY" == "true" ]]; then
			actual_codec="libx265"
		elif [[ "$VIDEO_CODEC" == "auto" ]]; then
			actual_codec=$(should_use_software_encoder "$source_file")
		else
			actual_codec="$VIDEO_CODEC"
		fi
		if [[ "$actual_codec" == "hevc_vaapi" ]]; then
			encoder_type="vaapi"
		else
			encoder_type="software"
		fi
		FFMPEG_ENCODER="$actual_codec"

		# Analysis is encoder-independent and expensive, so it runs once per
		# source file: chapter-split episodes of one disc file, and a software
		# retry, reuse it.
		if [[ -z "${ANALYSIS_CACHE[$source_file]+x}" ]]; then
			ANALYSIS_CACHE[$source_file]=$(analyze_video "$source_file")
		else
			echo "  Reusing video analysis of $(basename "$source_file")" >&2
		fi

		# Build filter chain
		vf=$(build_vf "$source_file" "$encoder_type" "$bit_depth" "${ANALYSIS_CACHE[$source_file]}")
	fi

	# Count audio tracks
	local num_audio
	num_audio=$(count_streams "$source_file" a)

	# Determine preferred audio track
	local preferred_audio_lang=""
	if [[ "$PREFER_ORIGINAL" == "true" && -n "$ORIGINAL_LANGUAGE" ]]; then
		preferred_audio_lang="$ORIGINAL_LANGUAGE"
	fi

	local default_audio_idx default_audio_lang
	IFS='|' read -r default_audio_idx default_audio_lang <<< "$(get_audio_track_info "$source_file" "$preferred_audio_lang")"

	# Build audio options
	local audio_opts=""

	# Check whether the default audio track uses a container-specific PCM format
	# (pcm_bluray, pcm_dvd) that cannot be safely copied to a standard muxer.
	local has_pcm_bluray=false
	if [[ $num_audio -gt 0 ]] && needs_audio_remux "$source_file" "$default_audio_idx"; then
		has_pcm_bluray=true
	fi

	# Map the preferred audio track first. A file may legitimately have no audio
	# (silent films, or audio stripped in a prior edit); in that case we map no
	# audio at all rather than emitting a -map for a stream that doesn't exist,
	# which would make ffmpeg abort.
	if [[ $num_audio -eq 0 ]]; then
		echo -e "${YELLOW}    No audio tracks found; output will have no audio${RESET}" >&2
	elif [[ "$has_pcm_bluray" == "true" ]]; then
		# pcm_bluray must be converted - use FLAC for lossless preservation
		audio_opts="-map 0:a:$default_audio_idx -c:a:0 flac"
	elif [[ "$COPY_ONLY" == "true" || "$AUDIO_COPY_FIRST" == "true" ]]; then
		audio_opts="-map 0:a:$default_audio_idx -c:a:0 copy"
	else
		audio_opts="-map 0:a:$default_audio_idx $(get_audio_encode_opts "$source_file" "$default_audio_idx" 0)"
	fi

	# Map remaining audio tracks. track_idx doubles as the running count of
	# output audio tracks; it starts at 1 because the preferred track above is
	# output audio 0.
	local track_idx=1 i
	if [[ $num_audio -gt 1 ]]; then
		for ((i=0; i<num_audio; i=i+1)); do
			if [[ $i -eq $default_audio_idx ]]; then
				continue
			fi

			# Check if we should include this track
			if [[ "$(should_include_audio_track "$source_file" $i)" != "true" ]]; then
				continue
			fi

			# Tracks already in an efficient lossy format (Opus, AAC, ...) are
			# copied as-is: re-encoding them only compounds generational loss for
			# negligible space savings. Everything else is encoded to AAC at a
			# channel-appropriate bitrate. In copy-only mode every track is
			# copied (FLAC only where a stream can't be muxed verbatim).
			if [[ "$COPY_ONLY" == "true" ]]; then
				if needs_audio_remux "$source_file" "$i"; then
					audio_opts="$audio_opts -map 0:a:$i -c:a:$track_idx flac"
				else
					audio_opts="$audio_opts -map 0:a:$i -c:a:$track_idx copy"
				fi
			elif audio_track_is_passthrough "$source_file" $i; then
				audio_opts="$audio_opts -map 0:a:$i -c:a:$track_idx copy"
			else
				audio_opts="$audio_opts -map 0:a:$i $(get_audio_encode_opts "$source_file" "$i" "$track_idx")"
			fi
			track_idx=$((track_idx + 1))
		done
	fi
	# Exactly one audio track may carry the default/enabled flag. Make the
	# preferred track (output a:0) default and strip the flag from every other
	# output audio track, so a source that shipped more than one "default" audio
	# track (e.g. an English dub flagged alongside the Japanese original) doesn't
	# leave the container with two enabled tracks and ambiguous player behavior.
	# Relative +/-default is used so other flags (commentary, original, ...) survive.
	if [[ $num_audio -gt 0 ]]; then
		audio_opts="$audio_opts -disposition:a:0 +default"
		local extra_a
		for ((extra_a=1; extra_a<track_idx; extra_a=extra_a+1)); do
			audio_opts="$audio_opts -disposition:a:$extra_a -default"
		done
	fi

	# Smart subtitle handling with language filtering
	local num_subs
	num_subs=$(count_streams "$source_file" s)

	# Build subtitle mapping - only include subtitles in our language(s)
	local sub_opts=""
	local sub_track_idx=0
	local -A input_to_output_sub_map=()
	local -a sub_out_codecs=()  # output codec per output track index

	for ((i=0; i<num_subs; i=i+1)); do
		# Check if we should include this subtitle track
		if [[ "$(should_include_subtitle_track "$source_file" $i)" == "true" ]]; then
			local sub_codec
			sub_codec=$(get_subtitle_output_codec "$source_file" $i)
			if [[ "$sub_codec" == "drop" ]]; then
				local src_sub_codec
				src_sub_codec=$(probe_value "$source_file" "s:$i" codec_name)
				echo -e "${YELLOW}    Skipping subtitle track $i: ${src_sub_codec:-unknown codec} can't be carried in MKV output${RESET}" >&2
				continue
			fi
			sub_opts="$sub_opts -map 0:s:$i"
			sub_out_codecs[sub_track_idx]="$sub_codec"
			input_to_output_sub_map[$i]=$sub_track_idx
			sub_track_idx=$((sub_track_idx + 1))
		fi
	done

	# Add per-track codec options (converts incompatible formats, e.g. mov_text → srt)
	if [[ $sub_track_idx -gt 0 ]]; then
		for ((i=0; i<sub_track_idx; i=i+1)); do
			sub_opts="$sub_opts -c:s:$i ${sub_out_codecs[$i]}"
		done

		# Determine which subtitle should be enabled by default, and whether it is
		# a forced/signs track (forced tracks get both 'default' and 'forced' so
		# compliant players show them even with subtitles otherwise turned off).
		local sub_default_input_idx sub_default_kind
		if [[ -n "$precomputed_sub_spec" ]]; then
			IFS='|' read -r sub_default_input_idx sub_default_kind <<< "$precomputed_sub_spec"
		else
			IFS='|' read -r sub_default_input_idx sub_default_kind \
				<<< "$(select_default_subtitle "$source_file" "$default_audio_lang" "$LANGUAGE")"
		fi

		# Dispositions are set RELATIVELY (+/-), as for audio and video, so the
		# other flags on each track — forced on a track we didn't pick,
		# hearing_impaired, commentary — survive. Earlier versions set them
		# absolutely ("0", "default"), which wiped every other flag.
		local sub_default_output_idx=-1
		if [[ "$sub_default_input_idx" != "-1" && -n "${input_to_output_sub_map[$sub_default_input_idx]+x}" ]]; then
			sub_default_output_idx="${input_to_output_sub_map[$sub_default_input_idx]}"
		fi
		local default_disposition="+default"
		[[ "$sub_default_kind" == "forced" ]] && default_disposition="+default+forced"
		for ((i=0; i<sub_track_idx; i=i+1)); do
			if [[ $i -eq $sub_default_output_idx ]]; then
				sub_opts="$sub_opts -disposition:s:$i $default_disposition"
			else
				sub_opts="$sub_opts -disposition:s:$i -default"
			fi
		done
	fi

	# --target-size: everything but the video is predictable, so the video
	# gets whatever the target leaves after them and a safety margin. The
	# resulting rate runs through the --bitrate machinery below (a local
	# VIDEO_BITRATE shadows the global for this build).
	local VIDEO_BITRATE="$VIDEO_BITRATE"
	if [[ -n "$TARGET_SIZE_BYTES" && "$COPY_ONLY" != "true" ]]; then
		local ts_secs ts_other ts_budget ts_kbps
		ts_secs=$(get_duration "$source_file")
		if ! [[ "$ts_secs" =~ ^[0-9]+\.?[0-9]*$ ]] || [[ "$(echo "$ts_secs <= 0" | bc -l)" == "1" ]]; then
			echo -e "${RED}--target-size: can't read the duration of $(basename "$source_file")${RESET}" >&2
			return 1
		fi
		ts_other=$(estimate_nonvideo_bytes "$source_file" "$audio_opts" "$sub_opts" "$ts_secs")
		if [[ "$ts_other" == unknown* ]]; then
			echo -e "${RED}--target-size: can't predict the size of the ${ts_other#unknown }.${RESET}" >&2
			echo "  Use --bitrate instead, or drop the track (e.g. --language / --all-audio choices)." >&2
			return 1
		fi
		ts_budget=$(echo "$TARGET_SIZE_BYTES * (1 - $TARGET_SIZE_MARGIN) - $ts_other" | bc -l)
		ts_kbps=$(printf '%.0f' "$(echo "$ts_budget * 8 / $ts_secs / 1000" | bc -l)")
		if [[ "$ts_kbps" -lt 100 ]]; then
			echo -e "${RED}--target-size ${TARGET_SIZE_ARG}: audio, subtitles and attachments alone need $(( ts_other / 1048576 )) MiB, leaving ${ts_kbps} kbps for video — too little.${RESET}" >&2
			return 1
		fi
		VIDEO_BITRATE="${ts_kbps}k"
		echo -e "    ${BOLD}Target size:${RESET} ${TARGET_SIZE_ARG} — other tracks $(( ts_other / 1048576 )) MiB, video ${ts_kbps} kbps" >&2
		if [[ "$encoder_type" == "vaapi" ]]; then
			echo -e "    ${YELLOW}Hardware rate control is best effort and may miss the size; --codec libx265 (two-pass) is the reliable way to hit it${RESET}" >&2
		fi
	fi

	# Assemble the ffmpeg invocation as an argument array and execute it
	# directly (see the call sites) instead of building a string for eval. eval
	# re-parses its argument as shell source, so a backtick, $, or quote in a
	# filename becomes live syntax (a stray backtick in an episode title is what
	# exposed this). An array passes every argument through literally. The option
	# groups spliced in with read -ra (priority prefix, input options, audio and
	# subtitle maps) are script-generated tokens with no embedded spaces, so
	# word-splitting them is safe; only the file paths carry arbitrary
	# characters, and those are added as single elements.
	local priority_prefix
	priority_prefix=$(build_priority_prefix)
	local -a prefix_arr=() input_arr=() audio_arr=() subs_arr=()
	[[ -n "$priority_prefix" ]] && read -ra prefix_arr <<< "$priority_prefix"
	[[ -n "$input_opts" ]] && read -ra input_arr <<< "$input_opts"
	[[ -n "$audio_opts" ]] && read -ra audio_arr <<< "$audio_opts"
	[[ -n "$sub_opts" ]] && read -ra subs_arr <<< "$sub_opts"

	# fieldmatch logs a per-frame "still interlaced" warning for every frame it
	# can't match. Those are harmless here — the yadif cleanup handles them
	# downstream — but on mixed-cadence anime they flood thousands of lines and
	# bury the script's own output (and the matroska muxer adds VFR "new
	# cluster" chatter on top). Drop the encode to error level to mute the
	# benign noise; -stats still draws the live progress bar and genuine errors
	# still surface. An explicitly verbose FFMPEG_LOGLEVEL is respected so
	# debugging sessions keep the full firehose.
	local encode_loglevel="$FFMPEG_LOGLEVEL"
	if [[ "$vf" == *fieldmatch* ]]; then
		case "$FFMPEG_LOGLEVEL" in
			verbose|debug|trace) : ;;
			*) encode_loglevel="error" ;;
		esac
	fi

	FFMPEG_CMD=("${prefix_arr[@]}" ffmpeg -hide_banner -loglevel "$encode_loglevel" -stats)
	# Without a terminal on stdin, ffmpeg's keyboard handling would consume
	# whatever stdin is (breaking `... | while read d; do transcode-monster.sh
	# "$d"; done`) or stop the job with SIGTTIN when backgrounded. Interactive
	# runs keep 'q' to quit; -stats works either way.
	[[ -t 0 ]] || FFMPEG_CMD+=(-nostdin)
	local probe_args=()
	get_probe_args "$source_file" probe_args
	FFMPEG_CMD+=("${probe_args[@]}")
	# 0:V:0 rather than 0:v:0: capital V skips attached pictures, so a cover
	# image stored as a video stream can never be picked as "the" video.
	FFMPEG_CMD+=("${input_arr[@]}" -i "$source_file" -map 0:V:0)
	# The video track needs the default flag for the same reason audio does:
	# ffmpeg carries the source disposition through verbatim, and the matroska
	# muxer then writes FlagDefault=0 for a stream that never had it (common on
	# DVD/VOB and MPEG-TS rips, and on anything remuxed from a container with no
	# equivalent flag). That leaves a compliant MKV with no enabled video track,
	# which players resolve by guessing — usually harmless, but it trips up
	# stricter players and anything doing automated track selection. Only one
	# video stream is ever mapped, so it's unambiguously the one to flag.
	# Relative +default so other flags on the stream survive.
	FFMPEG_CMD+=(-disposition:v:0 +default)
	FFMPEG_CMD+=("${audio_arr[@]}" "${subs_arr[@]}")
	# Attachments — above all the fonts an ASS subtitle track is styled with.
	# Without them the subtitles still render, but in a fallback font. The '?'
	# makes the map optional, so sources with none are unaffected.
	FFMPEG_CMD+=(-map '0:t?')

	if [[ "$COPY_ONLY" == "true" ]]; then
		# Remux: keep the video stream verbatim. Track mapping, audio/subtitle
		# codecs, dispositions, and chapters are already resolved above exactly
		# as they would be for an encode; only the video codec changes to copy.
		FFMPEG_CMD+=(-c:v copy)
	elif [[ "$encoder_type" == "vaapi" ]]; then
		local vaapi_profile
		vaapi_profile=$(get_vaapi_profile "$bit_depth")
		# hevc_vaapi's -qp is an integer AVOption: a fractional QUALITY like "20.6"
		# is silently rounded by ffmpeg, so the hardware path never honors the
		# fractional precision the software (CRF) path does. Round it here so the
		# value we pass is explicit and we can tell the user when it differs.
		FFMPEG_CMD+=(-c:v "$actual_codec" -vaapi_device "$VAAPI_DEVICE")
		if [[ -n "$VIDEO_BITRATE" ]]; then
			# Hardware encoders have no two-pass mode, so a bitrate target is
			# single-pass VBR: the rate controller holds the running average
			# to the target, with peaks allowed to twice that for hard scenes.
			# Over a feature-length encode the average lands close; what it
			# can't do is move bits from easy scenes to hard ones the way a
			# two-pass (or constant-quality) encode does.
			local kbps rc_kbps
			kbps=$(bitrate_to_kbps "$VIDEO_BITRATE")
			rc_kbps="$kbps"
			# The rate controller budgets bits per frame at the nominal frame
			# rate. Adaptive IVTC (mpdecimate, VFR) drops one frame in five
			# from film sections, so the real average would land ~20% under
			# target. Scale by 5:4 — exact for pure film, an overshoot for the
			# video stretches of a mixed-cadence source.
			if [[ "$vf" == *mpdecimate* ]]; then
				rc_kbps=$(( kbps * 5 / 4 ))
				echo -e "    ${BOLD}Rate:${RESET}        VFR inverse telecine — rate control set to ${rc_kbps} kbps so film sections average ${kbps}" >&2
			fi
			FFMPEG_CMD+=(-rc_mode VBR -b:v "${rc_kbps}k" -maxrate "$((rc_kbps * 2))k" -bufsize "$((rc_kbps * 4))k")
			echo -e "    ${BOLD}Rate:${RESET}        ${kbps} kbps average, single-pass VBR (peak $((kbps * 2)) kbps)" >&2
		else
			local vaapi_qp="$QUALITY"
			if [[ "$QUALITY" == *.* ]]; then
				vaapi_qp=$(printf '%.0f' "$QUALITY")
				echo -e "    ${BOLD}Quality:${RESET}     QP ${vaapi_qp} (rounded from ${QUALITY}; hevc_vaapi uses integer QP)" >&2
			fi
			FFMPEG_CMD+=(-rc_mode CQP -qp "$vaapi_qp")
		fi
		[[ -n "$VAAPI_COMPRESSION_LEVEL" ]] && FFMPEG_CMD+=(-compression_level "$VAAPI_COMPRESSION_LEVEL")
		# -bf is ignored by hevc_vaapi on AMD (all VCN); effective on libx265/h264_vaapi only
		FFMPEG_CMD+=(-g "$GOP_SIZE" -keyint_min "$MIN_KEYINT" -bf "$BFRAMES")
		# Low-power (VDENC) entrypoint. Some GPUs — Intel Arc among them — only
		# offer HEVC encode through it, and the full entrypoint request fails
		# there; everywhere else the full entrypoint is the better encoder.
		case "$VAAPI_LOW_POWER" in
			true|1)  FFMPEG_CMD+=(-low_power 1) ;;
			false|0) FFMPEG_CMD+=(-low_power 0) ;;
			*)
				local vaapi_entry_profile
				case "$bit_depth" in 12) vaapi_entry_profile="Main12" ;; 10) vaapi_entry_profile="Main10" ;; *) vaapi_entry_profile="Main" ;; esac
				if [[ "$(vaapi_encode_entrypoint "$vaapi_entry_profile")" == "lp" ]]; then
					FFMPEG_CMD+=(-low_power 1)
				fi
				;;
		esac
		FFMPEG_CMD+=(-refs "$REFS" -profile:v "$vaapi_profile")
		[[ -n "$vf" ]] && FFMPEG_CMD+=(-vf "$vf")
	else
		local x265_profile pix_fmt x265_params
		IFS='|' read -r x265_profile pix_fmt x265_params <<< "$(build_x265_params "$bit_depth" "$source_file")"
		local -a x265_rc=(-crf "$QUALITY")
		local x265_main_params="$x265_params"
		if [[ -n "$VIDEO_BITRATE" ]]; then
			# Two-pass: the first pass analyses the whole encode and writes
			# per-frame statistics, the second spends the bit budget where the
			# statistics say it's needed. That is what makes an average bitrate
			# both accurate and well-distributed; single-pass ABR can only hit
			# the average by reacting as it goes. The statistics files sit
			# beside the scratch output and are removed with it.
			local kbps stats_file
			kbps=$(bitrate_to_kbps "$VIDEO_BITRATE")
			# Beside the output, not in /tmp: the cutree companion file runs to
			# gigabytes on a feature film, too much for a RAM-backed /tmp. x265
			# separates its parameters with ':', so a path containing one
			# can't be passed; fall back to /var/tmp (disk-backed) for those.
			stats_file="${output_file}.x265-stats"
			if [[ "$stats_file" == *:* ]]; then
				stats_file="${TMPDIR:-/var/tmp}/transcode-monster-$$-$(basename "${output_file//:/_}").x265-stats"
			fi
			x265_rc=(-b:v "${kbps}k")
			x265_main_params="${x265_params}:pass=2:stats=${stats_file}"
			echo -e "    ${BOLD}Rate:${RESET}        ${kbps} kbps average, two-pass" >&2

			# Pass 1: video only, same filters and encoder settings, no output.
			# Turbo first pass: x265 defaults to slow-firstpass, i.e. running
			# pass 1 at the full settings. With it off, pass 1 drops to fast
			# analysis (rd 2, one reference, dia motion search, no rect/amp
			# partitions) at the cost of slightly less exact statistics.
			# Measured on a 1080p film, preset medium, 16-thread Zen 3: pass 1
			# went from 1.71x to 2.16x realtime. More at slower presets.
			# Tried and not adopted: lookahead-threads=4 (+3%, noise) and
			# b-adapt=1 (+11% on pass 1, but pass 2 inherits its poorer
			# frame-type decisions — a quality cost for ~3% of the whole job).
			FFMPEG_PASS1_CMD=("${prefix_arr[@]}" ffmpeg -hide_banner -loglevel "$encode_loglevel" -stats)
			[[ -t 0 ]] || FFMPEG_PASS1_CMD+=(-nostdin)
			FFMPEG_PASS1_CMD+=("${probe_args[@]}" "${input_arr[@]}" -i "$source_file" -map 0:V:0 -an -sn -dn)
			FFMPEG_PASS1_CMD+=(-c:v "$actual_codec" -preset "$PRESET")
			[[ -n "$X265_TUNE" ]] && FFMPEG_PASS1_CMD+=(-tune "$X265_TUNE")
			FFMPEG_PASS1_CMD+=(-b:v "${kbps}k" -pix_fmt "$pix_fmt")
			[[ -n "$vf" ]] && FFMPEG_PASS1_CMD+=(-vf "$vf")
			FFMPEG_PASS1_CMD+=(-x265-params "${x265_params}:pass=1:slow-firstpass=0:stats=${stats_file}")
			[[ "$vf" == *mpdecimate* ]] && FFMPEG_PASS1_CMD+=(-fps_mode vfr)
			FFMPEG_PASS1_CMD+=(-f null -)

			# Same per-frame budgeting issue as on hardware, but here pass 1
			# counts the frames that actually come out, so run_built_command
			# corrects the pass-2 target exactly.
			if [[ "$vf" == *mpdecimate* ]]; then
				local seg_secs=""
				if [[ "$input_opts" =~ -t[[:space:]]+([0-9.]+) ]]; then
					seg_secs="${BASH_REMATCH[1]}"
				else
					local total_secs start_secs=0
					total_secs=$(get_duration "$source_file")
					[[ "$input_opts" =~ -ss[[:space:]]+([0-9.]+) ]] && start_secs="${BASH_REMATCH[1]}"
					[[ "$total_secs" =~ ^[0-9.]+$ ]] && seg_secs=$(echo "$total_secs - $start_secs" | bc -l)
				fi
				local nominal_fps
				nominal_fps=$(get_frame_rate "$source_file")
				if [[ -n "$seg_secs" && "$nominal_fps" != "0" ]]; then
					TWO_PASS_VFR_FIX="$kbps $nominal_fps $seg_secs"
				fi
			fi
		fi
		FFMPEG_CMD+=(-c:v "$actual_codec" -preset "$PRESET")
		[[ -n "$X265_TUNE" ]] && FFMPEG_CMD+=(-tune "$X265_TUNE")
		FFMPEG_CMD+=("${x265_rc[@]}" -pix_fmt "$pix_fmt")
		[[ -n "$vf" ]] && FFMPEG_CMD+=(-vf "$vf")
		FFMPEG_CMD+=(-x265-params "$x265_main_params")
	fi

	# mpdecimate (adaptive IVTC) yields variable frame durations: pulldown
	# duplicates are dropped in film sections while unique frames survive in
	# interlaced-video/effects sections. Emit VFR so survivors keep their own
	# timestamps; forcing CFR here would re-pad to a constant rate and put back
	# exactly the judder mpdecimate removed. Keyed off the filter string so we
	# don't depend on a flag leaking out of build_vf's command substitution.
	if [[ "$COPY_ONLY" != "true" && "$vf" == *mpdecimate* ]]; then
		FFMPEG_CMD+=(-fps_mode vfr)
	fi

	# Tag output color for sources we resolved by convention (untagged SD→BT.601,
	# untagged HD→BT.709). Pure VUI metadata, no pixel conversion — SD DVDs are
	# BT.601 but ship untagged, so this declares it instead of warning. Sources
	# that were genuinely converted (bt601/bt709) already got tagged by the
	# colorspace filter, so they don't match here. Decision-only call, hence quiet.
	if [[ "$COPY_ONLY" != "true" ]]; then
		local cs_decision
		cs_decision=$(get_colorspace_conversion "$source_file" "$height" quiet)
		if [[ "$cs_decision" == "tag601" ]]; then
			if [[ "$height" =~ ^[0-9]+$ && $height -gt 480 ]]; then
				FFMPEG_CMD+=(-colorspace bt470bg -color_primaries bt470bg -color_trc smpte170m)
			else
				FFMPEG_CMD+=(-colorspace smpte170m -color_primaries smpte170m -color_trc smpte170m)
			fi
		elif [[ "$cs_decision" == "tag709" ]]; then
			FFMPEG_CMD+=(-colorspace bt709 -color_primaries bt709 -color_trc bt709)
		fi
	fi

	# Chapter handling. A whole-file encode keeps the source chapters (-map_chapters 0).
	# A chapter-split segment (non-empty input_opts, i.e. -ss/-t applied) must NOT:
	# ffmpeg copies the *entire* source chapter list, shifts it by -ss, and clamps
	# the pre-window entries to zero — so the segment ends up with a zero-length
	# chapter at 0:00 and trailing chapters that point past its own end. Disable
	# chapter mapping (-map_chapters -1) on split segments so each episode has a
	# clean, empty chapter list instead of phantom marks from its neighbors.
	if [[ -n "$input_opts" ]]; then
		FFMPEG_CMD+=(-map_chapters -1 -f "$CONTAINER" "$output_file" -y)
	else
		FFMPEG_CMD+=(-map_chapters 0 -f "$CONTAINER" "$output_file" -y)
	fi
}

# Print what build_ffmpeg_command assembled (dry runs).
print_built_command() {
	if [[ ${#FFMPEG_PASS1_CMD[@]} -gt 0 ]]; then
		echo "# Pass 1 of 2"
		printf '%q ' "${FFMPEG_PASS1_CMD[@]}"; echo
		echo "# Pass 2 of 2"
	fi
	printf '%q ' "${FFMPEG_CMD[@]}"; echo
}

# Run what build_ffmpeg_command assembled: the first pass when there is one,
# then the encode. Returns ffmpeg's status. Two-pass statistics are removed
# afterwards either way (cleanup_partial_output covers an interrupt).
run_built_command() {
	local rc=0 stats=""
	if [[ ${#FFMPEG_PASS1_CMD[@]} -gt 0 ]]; then
		stats=$(printf '%s\n' "${FFMPEG_CMD[@]}" | grep -oP ':stats=\K.*' | head -1 || true)
		echo "    Pass 1 of 2 (analysis)"
		"${FFMPEG_PASS1_CMD[@]}" || rc=$?
		if [[ $rc -eq 0 && -n "$TWO_PASS_VFR_FIX" && -f "$stats" ]]; then
			# x265 writes one stats line ("in:N out:N type:...") per frame.
			local target nominal secs frames
			read -r target nominal secs <<<"$TWO_PASS_VFR_FIX"
			frames=$(grep -c '^in:' "$stats" || true)
			if [[ "$frames" =~ ^[0-9]+$ && $frames -gt 0 ]]; then
				local adj eff i
				adj=$(printf '%.0f' "$(echo "$target * $nominal * $secs / $frames" | bc -l)")
				eff=$(printf '%.3f' "$(echo "$frames / $secs" | bc -l)")
				for ((i = 0; i < ${#FFMPEG_CMD[@]}; i++)); do
					if [[ "${FFMPEG_CMD[i]}" == "-b:v" ]]; then
						FFMPEG_CMD[i + 1]="${adj}k"
						break
					fi
				done
				echo "    VFR output averages ${eff} fps — pass 2 rate control set to ${adj} kbps so the file averages ${target}"
			fi
		fi
		[[ $rc -eq 0 ]] && echo "    Pass 2 of 2"
	fi
	if [[ $rc -eq 0 ]]; then
		"${FFMPEG_CMD[@]}" || rc=$?
	fi
	if [[ -n "$stats" ]]; then
		rm -f "$stats" "${stats}.cutree" "${stats}.temp" "${stats}.cutree.temp" 2>/dev/null || true
	fi
	return "$rc"
}

# Run the command build_ffmpeg_command assembled, writing to a scratch file.
# A failed hardware encode is rebuilt for software and retried once: a source
# that changes parameters partway through makes ffmpeg re-negotiate formats,
# and a filtergraph ending in hwupload can't bridge VAAPI surfaces back to a
# software scaler, so the graph dies with "Error reinitializing filters".
# Software has no hardware boundary in the graph and reinitializes cleanly.
# (The rebuild reuses the cached analysis, so the retry costs only the encode.)
# Any other failure, or a failed retry, ends the run with ffmpeg's status.
#   $1 source, $2 scratch output, $3 input options, $4 subtitle spec
run_ffmpeg_with_fallback() {
	local src="$1" out="$2" in_opts="${3:-}" sub_spec="${4:-}"
	local rc=0
	run_built_command || rc=$?
	[[ $rc -eq 0 ]] && return 0

	if [[ "$COPY_ONLY" != "true" && "$FFMPEG_ENCODER" == "hevc_vaapi" ]]; then
		echo -e "${YELLOW}    Hardware encode failed (exit ${rc}) — retrying with software encoder${RESET}"
		rm -f "$out" 2>/dev/null || true
		SOFTWARE_RETRY="true"
		build_ffmpeg_command "$src" "$out" "$in_opts" "$sub_spec"
		SOFTWARE_RETRY="false"
		rc=0
		run_built_command || rc=$?
		if [[ $rc -eq 0 ]]; then
			SOFTWARE_RETRY_COUNT=$((SOFTWARE_RETRY_COUNT + 1))
			return 0
		fi
	fi
	error_handler "$LINENO" "${FFMPEG_CMD[*]}" "$rc"
}

# Add one source file's episode(s) to the global episode_files list: one entry
# for a whole file, or one per chapter group for a multi-episode file.
# Entry format: disc_num|disc_dir|episode_num|source_file|start_chapter|end_chapter
# (chapters -1 = whole file; episode UNKNOWN = resolved later by
# resolve_unknown_episodes). Runs in the parent shell, which also lets it
# fill the probe cache before any $()-wrapped helper reads the file.
collect_episode_file() {
	local source_file="$1" disc_number="$2" disc_dir="$3"
	probe_cache_load "$source_file"

	local should_split
	should_split=$(should_split_by_chapters "$source_file" "$CONTENT_TYPE")

	if [[ "$should_split" == "true" ]]; then
		local chapters_per_ep
		if [[ "$CHAPTERS_PER_EPISODE" == "auto" ]]; then
			chapters_per_ep=$(detect_chapters_per_episode "$source_file")
			echo "  Auto-detected $chapters_per_ep chapter(s) per episode"
		else
			chapters_per_ep="$CHAPTERS_PER_EPISODE"
			echo "  Using $chapters_per_ep chapter(s) per episode (manual override)"
		fi

		local chapter_count episode_count src_duration
		chapter_count=$(get_chapter_count "$source_file")
		# Ceiling division so a short final episode (indivisible remainder,
		# e.g. a finale with fewer chapters) gets its own episode instead of
		# being silently dropped by integer truncation.
		episode_count=$(( (chapter_count + chapters_per_ep - 1) / chapters_per_ep ))
		echo "  File has $chapter_count chapters - will split into $episode_count episodes"
		src_duration=$(get_duration "$source_file")
		echo "  Source duration: $(format_duration "$src_duration")"

		local ep start_chapter end_chapter
		for ((ep=0; ep<episode_count; ep=ep+1)); do
			start_chapter=$((ep * chapters_per_ep))
			end_chapter=$((start_chapter + chapters_per_ep - 1))
			# Final episode absorbs any leftover chapters (short last episode)
			if (( end_chapter > chapter_count - 1 )); then
				end_chapter=$((chapter_count - 1))
			fi
			episode_files+=("$disc_number|$disc_dir|$((ep + 1))|$source_file|$start_chapter|$end_chapter")
		done
	else
		# Regular file - parse episode number from filename (UNKNOWN is fine)
		local ep_num
		ep_num=$(get_episode_num "$(basename "$source_file")")
		episode_files+=("$disc_number|$disc_dir|$ep_num|$source_file|-1|-1")
	fi
}

# Input options (-ss/-t) that cut a chapter range out of a source. Echoes them
# ("-ss S" or "-ss S -t D"); returns 1 if the chapter start is unusable.
chapter_input_opts() {
	local source_file="$1" start_ch="$2" end_ch="$3"
	local -a chapter_times=()
	readarray -t chapter_times < <(get_chapter_times "$source_file")
	local start_time="${chapter_times[$start_ch]:-}" end_time=""
	start_time="${start_time//[[:space:]]/}"
	[[ "$start_time" =~ ^[0-9]+\.?[0-9]*$ ]] || return 1

	# End time is the start of the chapter after our range
	if [[ $((end_ch + 1)) -lt ${#chapter_times[@]} ]]; then
		end_time="${chapter_times[$((end_ch + 1))]}"
		end_time="${end_time//[[:space:]]/}"
	fi
	if [[ "$end_time" =~ ^[0-9]+\.?[0-9]*$ ]]; then
		echo "-ss $start_time -t $(echo "$end_time - $start_time" | bc)"
	else
		echo "-ss $start_time"
	fi
}

# ════════════════════════════════════════════════════════════════════════════
# PARSE COMMAND LINE ARGUMENTS (Priority 3: CLI)
# ════════════════════════════════════════════════════════════════════════════

CONTENT_TYPE=""
CONTENT_NAME=""
SEASON_NUM=""
EPISODE_NUM=""
YEAR=""
DRY_RUN=false
OUTPUT_DIR_ARG=""

while [[ $# -gt 0 ]]; do
	case $1 in
		-h|--help)
			show_help
			exit 0
			;;
		-v|--version)
			show_version
			exit 0
			;;
		-t|--type)
			CONTENT_TYPE="$2"
			shift 2
			;;
		-n|--name)
			CONTENT_NAME="$2"
			shift 2
			;;
		-O|--output-dir)
			if [[ $# -lt 2 || -z "$2" ]]; then
				echo "Error: $1 needs a directory" >&2
				exit 1
			fi
			OUTPUT_DIR_ARG="$2"
			shift 2
			;;
		--)
			shift
			break
			;;
		-s|--season)
			SEASON_NUM="$2"
			shift 2
			;;
		-e|--episode)
			EPISODE_NUM="$2"
			shift 2
			;;
		-y|--year)
			YEAR="$2"
			shift 2
			;;
		--bitrate)
			if [[ -z "$(bitrate_to_kbps "${2:-}")" ]]; then
				echo "ERROR: --bitrate takes a rate like 8M, 8000k or 8000000 (got '${2:-}')" >&2
				exit 1
			fi
			VIDEO_BITRATE="$2"
			shift 2
			;;
		--target-size)
			TARGET_SIZE_BYTES=$(size_to_bytes "${2:-}")
			if [[ -z "$TARGET_SIZE_BYTES" ]]; then
				echo "ERROR: --target-size takes a size like 7.5G, 700M or 4GB (got '${2:-}')" >&2
				exit 1
			fi
			TARGET_SIZE_ARG="$2"
			shift 2
			;;
		-q|--quality)
			QUALITY="$2"
			shift 2
			;;
		-c|--codec)
			VIDEO_CODEC="$2"
			shift 2
			;;
		--preset)
			PRESET="$2"
			shift 2
			;;
		--tune)
			X265_TUNE="$2"
			shift 2
			;;
		-b|--bframes)
			BFRAMES="$2"
			shift 2
			;;
		--no-crop)
			DETECT_CROP="false"
			shift
			;;
		--no-deinterlace)
			DETECT_INTERLACING="false"
			shift
			;;
		--adaptive-deinterlace)
			ADAPTIVE_DEINTERLACE="true"
			shift
			;;
		--force-deinterlace)
			FORCE_DEINTERLACE="true"
			shift
			;;
		--deinterlacer)
			DEINTERLACER="$2"
			shift 2
			;;
		--deinterlace-rate)
			DEINTERLACE_RATE="$2"
			shift 2
			;;
		--no-pulldown)
			DETECT_PULLDOWN="false"
			shift
			;;
		--force-ivtc)
			DETECT_PULLDOWN="always"
			shift
			;;
		--scan-ivtc)
			DETECT_PULLDOWN="true"
			shift
			;;
		--pulldown)
			case "$2" in
				auto|always|never|scan) : ;;
				*) echo "ERROR: --pulldown must be auto, scan, always, or never" >&2; exit 1 ;;
			esac
			case "$2" in
				never) DETECT_PULLDOWN="false" ;;
				scan)  DETECT_PULLDOWN="true" ;;
				*)     DETECT_PULLDOWN="$2" ;;
			esac
			shift 2
			;;
		--ivtc-mode)
			IVTC_MODE="$2"
			shift 2
			;;
		--adaptive-intl-thres)
			if ! [[ "$2" =~ ^[0-9]+\.?[0-9]*$ ]]; then
				echo "ERROR: --adaptive-intl-thres must be a number (e.g. 1.005)" >&2
				exit 1
			fi
			ADAPTIVE_INTL_THRES="$2"
			shift 2
			;;
		--fieldmatch-mode)
			FIELDMATCH_MODE="$2"
			shift 2
			;;
		--split-chapters)
			SPLIT_CHAPTERS="true"
			shift
			;;
		--no-split-chapters)
			SPLIT_CHAPTERS="false"
			shift
			;;
		--chapters-per-episode)
			CHAPTERS_PER_EPISODE="$2"
			shift 2
			;;
		--language)
			LANGUAGE="$2"
			shift 2
			;;
		--original-lang)
			ORIGINAL_LANGUAGE="$2"
			PREFER_ORIGINAL="true"
			shift 2
			;;
		--all-audio)
			AUDIO_FILTER_LANGUAGES="false"
			shift
			;;
		--device)
			VAAPI_DEVICE="$2"
			shift 2
			;;
		--compression-level)
			VAAPI_COMPRESSION_LEVEL="$2"
			shift 2
			;;
		-o|--overwrite)
			OVERWRITE="true"
			shift
			;;
		--upgrade-8bit)
			UPGRADE_8BIT_TO_10BIT="true"
			shift
			;;
		--no-upgrade-8bit)
			UPGRADE_8BIT_TO_10BIT="false"
			shift
			;;
		--downgrade-12bit)
			DOWNGRADE_12BIT_TO_10BIT="true"
			shift
			;;
		--no-downgrade-12bit)
			DOWNGRADE_12BIT_TO_10BIT="false"
			shift
			;;
		--colorspace)
			COLORSPACE="$2"
			shift 2
			;;
		--bulk-movies)
			BULK_MOVIES="true"
			shift
			;;
		-d|--dry-run)
			DRY_RUN=true
			shift
			;;
		--copy-only|--remux)
			COPY_ONLY=true
			shift
			;;
		-*)
			echo "Error: Unknown option $1"
			echo "Use -h or --help for usage information"
			exit 1
			;;
		*)
			break
			;;
	esac
done

# ════════════════════════════════════════════════════════════════════════════
# VALIDATE ARGUMENTS
# ════════════════════════════════════════════════════════════════════════════

# Normalize a zero-padded --episode to a bare integer. Later comparisons use
# arithmetic (( )) / -ne, and "08"/"09" are parsed as octal there, which both
# errors out ("value too great for base") and — because the failed test is
# treated as false — silently disables the episode filter so the whole season
# encodes. 10# forces base-10.
if [[ -n "$EPISODE_NUM" ]]; then
	if [[ "$EPISODE_NUM" =~ ^[0-9]+$ ]]; then
		EPISODE_NUM=$((10#$EPISODE_NUM))
	else
		echo -e "${RED}Error: --episode must be a number (got '$EPISODE_NUM')${RESET}"
		exit 1
	fi
fi

# Normalize a degenerate --adaptive-intl-thres. idet scores each frame for top-
# and bottom-field interlacing and compares the two before testing for
# progressive; for any pair of positive scores at least one ratio is >= 1, so a
# threshold below 1.0 makes the progressive branch unreachable and every frame is
# marked interlaced. Restricting scope to "interlaced frames" then selects all of
# them, and the idet pass is pure overhead in front of a filter that processes
# everything anyway. The request is coherent — it means "deinterlace everything" —
# so honour it by the direct route instead of erroring out mid-batch.
if awk "BEGIN{exit !($ADAPTIVE_INTL_THRES < 1.0)}" 2>/dev/null; then
	if [[ "$ADAPTIVE_DEINTERLACE" == "true" ]]; then
		echo -e "${YELLOW}Note: --adaptive-intl-thres $ADAPTIVE_INTL_THRES is below 1.0, where every frame is marked${RESET}"
		echo -e "${YELLOW}      interlaced. Deinterlacing every frame directly instead — same result, and it${RESET}"
		echo -e "${YELLOW}      skips a detection pass. Drop --adaptive-deinterlace to make this explicit.${RESET}"
		echo ""
		ADAPTIVE_DEINTERLACE="false"
	fi
	ADAPTIVE_INTL_THRES="$DEFAULT_ADAPTIVE_INTL_THRES"
fi

# Validate --chapters-per-episode. Anything other than "auto" must be a positive
# integer: a user-supplied 0 (or non-number) bypasses the auto path's guard and
# reaches the ceiling-division below, where "/ 0" aborts the run under set -e.
if [[ "$CHAPTERS_PER_EPISODE" != "auto" ]]; then
	if ! [[ "$CHAPTERS_PER_EPISODE" =~ ^[0-9]+$ ]] || [[ "$CHAPTERS_PER_EPISODE" -lt 1 ]]; then
		echo -e "${RED}Error: --chapters-per-episode must be 'auto' or a positive integer (got '$CHAPTERS_PER_EPISODE')${RESET}"
		exit 1
	fi
	CHAPTERS_PER_EPISODE=$((10#$CHAPTERS_PER_EPISODE))
fi

if [[ $# -lt 1 ]]; then
	echo -e "${RED}Error: Source required (directory or file)${RESET}"
	echo "Use -h or --help for usage information"
	exit 1
fi

# Separate source files/directory from output directory.
#
# With -O the output is explicit and every positional is a source. Without it,
# the trailing positional is taken as the output only where that can't be
# misread:
#   • exactly two positionals: the second is the output, unless it is an
#     existing regular file (`ep1.mkv ep2.mkv` is two sources);
#   • three or more (typically an unquoted glob): the last is the output only
#     if it is an existing directory and every earlier argument is a file —
#     `/rips/ep_*.mkv /out` keeps working, while `/rips/Show/S1D*` (a glob of
#     directories) is no longer silently split into sources plus an output
#     made of its last disc.
# Anything else is ambiguous and is refused with a pointer to -O.
SOURCE_ARGS=()

if [[ -n "$OUTPUT_DIR_ARG" ]]; then
	SOURCE_ARGS=("$@")
elif [[ $# -eq 2 ]]; then
	if [[ -f "$2" ]]; then
		SOURCE_ARGS=("$@")
	else
		SOURCE_ARGS=("$1")
		OUTPUT_DIR_ARG="$2"
	fi
elif [[ $# -gt 2 ]]; then
	last_arg="${!#}"
	all_files=true
	for ((i=1; i<$#; i=i+1)); do
		[[ -f "${!i}" ]] || { all_files=false; break; }
	done
	if [[ -f "$last_arg" && "$all_files" == "true" ]]; then
		SOURCE_ARGS=("$@")                       # all files, default output dir
	elif [[ -d "$last_arg" && "$all_files" == "true" ]]; then
		SOURCE_ARGS=("${@:1:$#-1}")
		OUTPUT_DIR_ARG="$last_arg"
	else
		echo -e "${RED}Error: Can't tell which of these arguments is the output directory:${RESET}"
		printf '  %s\n' "$@"
		echo "Give it explicitly with -O DIR (every positional is then a source)."
		exit 1
	fi
else
	SOURCE_ARGS=("$@")
fi

if [[ -n "$OUTPUT_DIR_ARG" ]]; then
	OUTPUT_DIR="$OUTPUT_DIR_ARG"
fi

# A relative path that begins with '-' (reachable after `--`) would be read as
# an option by dirname, basename, find and ffmpeg alike. Anchoring it with ./
# once here makes every later use safe.
for ((i=0; i<${#SOURCE_ARGS[@]}; i++)); do
	[[ "${SOURCE_ARGS[i]}" == -* ]] && SOURCE_ARGS[i]="./${SOURCE_ARGS[i]}"
done
[[ "$OUTPUT_DIR" == -* ]] && OUTPUT_DIR="./$OUTPUT_DIR"

# Initialize SOURCE_FILES array and SOURCE_DIR before normalize_source sets them
SOURCE_FILES=()
SOURCE_DIR=""

# Normalize source - handles files, directories, and globs (pre-expanded by shell)
if [[ ${#SOURCE_ARGS[@]} -eq 0 ]]; then
	echo -e "${RED}Error: No source files or directories specified${RESET}"
	exit 1
fi
# Call in a condition so a "not found" return is handled here with a clear
# message, rather than tripping set -e and reporting a bare line number.
if ! normalize_source "${SOURCE_ARGS[@]}"; then
	echo -e "${RED}Error: Could not find a usable source: ${SOURCE_ARGS[*]}${RESET}"
	echo -e "${YELLOW}Relative paths are resolved from the current directory ($(pwd)).${RESET}"
	exit 1
fi

if [[ -z "$SOURCE_DIR" ]]; then
	echo -e "${RED}Error: Source not found${RESET}"
	exit 1
fi

if [[ ! -d "$SOURCE_DIR" ]]; then
	echo -e "${RED}Error: Invalid source directory: $SOURCE_DIR${RESET}"
	exit 1
fi

# An explicit file list must be files. A directory in it (several directories
# passed at once, or a directory glob) would otherwise be fed to ffprobe and
# ffmpeg as if it were a video.
if [[ "$BD_SOURCE" != "true" && ${#SOURCE_FILES[@]} -gt 0 ]]; then
	bad_sources=()
	for f in "${SOURCE_FILES[@]}"; do
		[[ -f "$f" ]] || bad_sources+=("$f")
	done
	if [[ ${#bad_sources[@]} -gt 0 ]]; then
		echo -e "${RED}Error: When several sources are given, each must be a video file. Not a file:${RESET}"
		printf '  %s\n' "${bad_sources[@]}"
		echo "Pass one directory at a time, or use -O DIR if one of these was meant as the output."
		exit 1
	fi
fi

# Determine if we're in file mode or directory mode
FILE_MODE=false
if [[ ${#SOURCE_FILES[@]} -gt 0 ]]; then
	FILE_MODE=true
	echo -e "${CYAN}File mode: Processing ${#SOURCE_FILES[@]} specific file(s)${RESET}"
fi

# ════════════════════════════════════════════════════════════════════════════
# CONTENT DETECTION
# ════════════════════════════════════════════════════════════════════════════

# Auto-detect if not specified
if [[ -z "$CONTENT_TYPE" ]]; then
	if [[ "$BULK_MOVIES" == "true" ]]; then
		# Bulk movies mode always processes as movies
		CONTENT_TYPE="movie"
	elif [[ "$BD_SOURCE" == "true" ]]; then
		# A BDMV folder: one dominant title plus extras is a film; titles of
		# similar length are a disc of episodes.
		if [[ ${#SOURCE_FILES[@]} -eq 1 ]] || bd_looks_like_movie "${SOURCE_FILES[@]}"; then
			CONTENT_TYPE="movie"
		else
			CONTENT_TYPE="series"
		fi
	elif [[ "$FILE_MODE" == true ]]; then
		# File mode: detect based on number of files
		if [[ ${#SOURCE_FILES[@]} -eq 1 ]]; then
			CONTENT_TYPE="movie"
		else
			CONTENT_TYPE="series"
		fi
	else
		# Directory mode: use existing logic
		CONTENT_TYPE=$(infer_type "$SOURCE_DIR")
	fi
	echo -e "${CYAN}Auto-detected content type: $CONTENT_TYPE${RESET}"
fi

if [[ "$BULK_MOVIES" == "true" && "$CONTENT_TYPE" == "series" ]]; then
	echo -e "${RED}Error: --bulk-movies flag conflicts with series type. Did you mean to use -t movie?${RESET}"
	exit 1
fi

# A Blu-ray folder in movie mode encodes its main feature: the longest title.
# (The m2ts list is every title past BD_MIN_DURATION, extras included, and the
# first one by name is rarely the film.) Seamless-branching discs, whose film
# is spread across several m2ts files by a playlist, need a MakeMKV rip.
if [[ "$CONTENT_TYPE" == "movie" && "$BD_SOURCE" == "true" && "$BULK_MOVIES" != "true" && ${#SOURCE_FILES[@]} -gt 1 ]]; then
	bd_main=$(pick_longest_file "${SOURCE_FILES[@]}")
	if [[ -z "$bd_main" ]]; then
		echo -e "${RED}Error: Could not determine the main title of the Blu-ray${RESET}"
		exit 1
	fi
	echo -e "${CYAN}Blu-ray: using the longest title, $(basename "$bd_main") ($(format_duration "$(get_video_duration "$bd_main")"))${RESET}"
	SOURCE_FILES=("$bd_main")
fi

if [[ "$CONTENT_TYPE" == "movie" && ${#SOURCE_FILES[@]} -gt 1 && "$BULK_MOVIES" != "true" ]]; then
	echo -e "${RED}Error: Multiple files specified for movie mode. Use --bulk-movies flag or specify a single file/directory.${RESET}"
	exit 1
fi

# --target-size is a whole-file promise, which only means something for one
# film per output file: "a size" has no obvious meaning across a season, and
# chapter-split episodes would need their audio sizes prorated, which is
# where the prediction stops being exact.
if [[ -n "$TARGET_SIZE_BYTES" ]]; then
	if [[ "$CONTENT_TYPE" != "movie" ]]; then
		echo -e "${RED}Error: --target-size works in movie mode only (got $CONTENT_TYPE). Use --bitrate for series.${RESET}"
		exit 1
	fi
	if [[ "$COPY_ONLY" == "true" ]]; then
		echo -e "${RED}Error: --target-size needs an encode; --copy-only keeps the streams as they are.${RESET}"
		exit 1
	fi
	if [[ -n "$VIDEO_BITRATE" ]]; then
		echo -e "${RED}Error: --target-size and --bitrate both set the video rate; use one.${RESET}"
		exit 1
	fi
fi

if [[ -z "$CONTENT_NAME" ]]; then
	if [[ "$BD_SOURCE" == "true" ]]; then
		# m2ts files are named 00800.m2ts; the disc folder carries the title.
		bd_root="$SOURCE_DIR"
		[[ "$(basename "$bd_root")" =~ ^(BDMV|STREAM)$ ]] && bd_root=$(dirname "$bd_root")
		[[ "$(basename "$bd_root")" == "BDMV" ]] && bd_root=$(dirname "$bd_root")
		CONTENT_NAME=$(basename "$bd_root")
	elif [[ "$FILE_MODE" == true ]]; then
		# Extract name from first file's directory
		CONTENT_NAME=$(extract_name "${SOURCE_FILES[0]}" "$CONTENT_TYPE")
	else
		CONTENT_NAME=$(extract_name "$SOURCE_DIR" "$CONTENT_TYPE")
	fi
	echo -e "${CYAN}Auto-detected name: $CONTENT_NAME${RESET}"
fi

# For series, detect all seasons or use specified season
SEASONS_TO_PROCESS=()
if [[ "$CONTENT_TYPE" == "series" ]]; then
	if [[ -n "$SEASON_NUM" ]]; then
		# User specified a season
		SEASONS_TO_PROCESS=("$SEASON_NUM")
	else
		# Auto-detect all seasons
		readarray -t SEASONS_TO_PROCESS < <(get_all_seasons "$SOURCE_DIR")

		if [[ ${#SEASONS_TO_PROCESS[@]} -eq 0 ]]; then
			# No S#D# subdirectories found, try extracting from current path
			SEASON_NUM=$(extract_season "$SOURCE_DIR")
			SEASONS_TO_PROCESS=("$SEASON_NUM")
			echo -e "${CYAN}Auto-detected season: $SEASON_NUM${RESET}"
		else
			echo -e "${CYAN}Auto-detected ${#SEASONS_TO_PROCESS[@]} season(s): ${SEASONS_TO_PROCESS[*]}${RESET}"
		fi
	fi
fi

# Add year to content name if specified (works for both movies and series)
if [[ -n "$YEAR" ]]; then
	CONTENT_NAME="$CONTENT_NAME ($YEAR)"
fi

# Scrub path separators / control chars so a metadata title like
# "AC/DC: Let There Be Rock" can't produce a broken output path.
CONTENT_NAME=$(sanitize_filename "$CONTENT_NAME")

# Create output directory
if ! mkdir -p "$OUTPUT_DIR" 2>/dev/null; then
	echo -e "${RED}Error: Cannot create output directory: $OUTPUT_DIR${RESET}"
	echo "Check permissions and path validity"
	exit 1
fi

# Verify output directory is writable
if [[ ! -w "$OUTPUT_DIR" ]]; then
	echo -e "${RED}Error: Output directory is not writable: $OUTPUT_DIR${RESET}"
	exit 1
fi

# Refuse to write into the tree being scanned. A directory-mode run rescans
# its source on every run, and finished episodes named "Show - S01E01.mkv"
# parse as real episodes: today only the "already exists, skip" check keeps a
# rerun from re-encoding its own output, and -o disables that check. (File
# mode scans nothing, so writing next to an explicitly named file is fine; the
# per-file guard below still stops an output from replacing its own source.)
if [[ "$FILE_MODE" != true ]]; then
	src_real=$(realpath -m -- "$SOURCE_DIR")
	out_real=$(realpath -m -- "$OUTPUT_DIR")
	if [[ "$out_real/" == "$src_real/"* ]]; then
		echo -e "${RED}Error: Output directory is the source directory or inside it:${RESET}"
		echo "  source: $src_real"
		echo "  output: $out_real"
		echo "Choose an output directory outside the source tree."
		exit 1
	fi
fi

# Would this output overwrite the file it is made from? (An output name equal
# to the source path — e.g. a movie already named "Title.mkv" in the output
# dir — would otherwise be replaced by its own encode under -o.)
output_is_source() {
	[[ "$(realpath -m -- "$1")" == "$(realpath -m -- "$2")" ]]
}

# Query the GPU once, up front, in this shell (the encoder choice runs in
# subshells that can only read the result).
if [[ "$COPY_ONLY" != "true" && ( "$VIDEO_CODEC" == "auto" || "$VIDEO_CODEC" == "hevc_vaapi" ) ]]; then
	load_vainfo
	if [[ -z "$VAINFO_OUTPUT" ]]; then
		echo -e "${YELLOW}Note: vainfo found no VAAPI encoder on ${VAAPI_DEVICE} (or isn't installed) — encoding in software${RESET}"
		[[ "$VIDEO_CODEC" == "hevc_vaapi" ]] && echo -e "${YELLOW}      (VIDEO_CODEC=hevc_vaapi is set explicitly, so hardware will be attempted anyway)${RESET}"
	fi
fi

echo -e "${BLUE}════════════════════════════════════════════${RESET}"
echo -e "${BOLDBLUE}Transcode Monster v${SCRIPT_VERSION}${RESET}"
echo -e "${BLUE}════════════════════════════════════════════${RESET}"
echo -e "${BOLD}Source:${RESET}       $SOURCE_DIR"
echo -e "${BOLD}Output:${RESET}       $OUTPUT_DIR"
echo -e "${BOLD}Type:${RESET}         $CONTENT_TYPE"
echo -e "${BOLD}Name:${RESET}         $CONTENT_NAME"
[[ "$CONTENT_TYPE" == "series" ]] && echo -e "${BOLD}Seasons:${RESET}      ${SEASONS_TO_PROCESS[*]}"
[[ "$CONTENT_TYPE" == "series" && -n "$EPISODE_NUM" ]] && echo -e "${BOLD}Episode:${RESET}      $EPISODE_NUM"
[[ "$CONTENT_TYPE" == "movie" && "$BULK_MOVIES" == "true" ]] && echo -e "${BOLD}Bulk Mode:${RESET}    enabled"
if [[ "$COPY_ONLY" == "true" ]]; then
	echo -e "${BOLD}Mode:${RESET}         ${BOLDGREEN}COPY-ONLY (remux, no re-encode)${RESET}"
else
	if [[ -n "$TARGET_SIZE_BYTES" ]]; then
		echo -e "${BOLD}Target size:${RESET}  $TARGET_SIZE_ARG ($TARGET_SIZE_BYTES bytes; two-pass on libx265, best effort on hevc_vaapi)"
	elif [[ -n "$VIDEO_BITRATE" ]]; then
		echo -e "${BOLD}Bitrate:${RESET}      $VIDEO_BITRATE average (two-pass on libx265, VBR on hevc_vaapi)"
	else
		echo -e "${BOLD}Quality:${RESET}      $QUALITY (CQP)"
	fi
	echo -e "${BOLD}Codec:${RESET}        $VIDEO_CODEC"
	echo -e "${BOLD}Crop:${RESET}         $DETECT_CROP"
	echo -e "${BOLD}Deinterlace:${RESET}  $DETECT_INTERLACING"
	[[ "$ADAPTIVE_DEINTERLACE" == "true" ]] && echo -e "${BOLD}Adaptive:${RESET}     $ADAPTIVE_DEINTERLACE"
	echo -e "${BOLD}Deint rate:${RESET}   $DEINTERLACE_RATE"
	echo -e "${BOLD}Pulldown:${RESET}     $DETECT_PULLDOWN"
	echo -e "${BOLD}IVTC mode:${RESET}    $IVTC_MODE"
	[[ "$FIELDMATCH_MODE" != "pc_n" ]] && echo -e "${BOLD}Fieldmatch:${RESET}   $FIELDMATCH_MODE"
fi
echo -e "${BOLD}Split Chapters:${RESET} $SPLIT_CHAPTERS"
[[ "$DRY_RUN" == true ]] && echo -e "${YELLOW}Mode:         DRY RUN${RESET}"
echo -e "${BLUE}════════════════════════════════════════════${RESET}"
echo ""

# ════════════════════════════════════════════════════════════════════════════
# PROCESS FILES
# ════════════════════════════════════════════════════════════════════════════

if [[ "$CONTENT_TYPE" == "movie" ]]; then
	# ────────────────────────────────────────
	# MOVIE MODE
	# ────────────────────────────────────────

	CURRENT_OPERATION="Finding movie file(s)"

	# Determine which files to process
	movies_to_process=()
	if [[ "$FILE_MODE" == true ]]; then
		# Use the specified file
		movies_to_process+=("${SOURCE_FILES[0]}")
	elif [[ "$BULK_MOVIES" == "true" ]]; then
		# Bulk mode: process all video files in directory
		find_video_files "$SOURCE_DIR" movies_to_process

		if [[ ${#movies_to_process[@]} -eq 0 ]]; then
			echo -e "${RED}Error: No video files found in directory${RESET}"
			echo -e "${RED}Supported formats: $INPUT_VIDEO_EXTENSIONS${RESET}"
			exit 1
		fi

		echo -e "${CYAN}Found ${#movies_to_process[@]} movie(s) to process${RESET}"
	else
		# Standard mode: find the video file with the longest duration
		video_files=()
		find_video_files "$SOURCE_DIR" video_files

		if [[ ${#video_files[@]} -eq 0 ]]; then
			echo -e "${RED}Error: No video files found in directory${RESET}"
			echo -e "${RED}Supported formats: $INPUT_VIDEO_EXTENSIONS${RESET}"
			exit 1
		fi

		max_duration=0
		max_file=""
		for file in "${video_files[@]}"; do
			# An unreadable/corrupt file has no duration and fails the numeric
			# test below, so it's skipped rather than aborting the selection.
			probe_cache_load "$file"
			duration=$(get_duration "$file")
			if [[ "$duration" =~ ^[0-9]+\.?[0-9]*$ ]] && (( $(echo "$duration > $max_duration" | bc -l) )); then
				max_duration="$duration"
				max_file="$file"
			fi
		done

		if [[ -z "$max_file" ]]; then
			echo -e "${RED}Error: Could not determine longest video file${RESET}"
			exit 1
		fi

		movies_to_process+=("$max_file")
		echo -e "${CYAN}Selected longest file: $(basename "$max_file") (duration: $max_duration seconds)${RESET}"
	fi

	if [[ ${#movies_to_process[@]} -eq 0 ]]; then
		echo -e "${RED}Error: No video files found${RESET}"
		exit 1
	fi

	# Process each movie
	for video_file in "${movies_to_process[@]}"; do
		CURRENT_FILE="$video_file"
		CURRENT_OPERATION="Preparing output"

		# Extract movie name from file if in bulk mode
		movie_name="$CONTENT_NAME"
		if [[ "$BULK_MOVIES" == "true" ]]; then
			movie_name=$(sanitize_filename "$(extract_name "$video_file" "movie")")
		fi

		output_file="${OUTPUT_DIR%/}/${movie_name}.mkv"

		if output_is_source "$output_file" "$video_file"; then
			echo -e "${RED}Output would replace its own source: $output_file${RESET}"
			echo "Skipping — choose a different output directory or name (-n)."
			echo ""
			continue
		fi

		if [[ -f "$output_file" && "$OVERWRITE" != "true" ]]; then
			echo -e "${YELLOW}Output file already exists: $output_file${RESET}"
			echo "Skipping: $(basename "$video_file")"
			echo ""
			continue
		fi

		echo -e "${BOLD}Processing:${RESET} $video_file"
		echo -e "${BOLD}Output:${RESET} $output_file"

		probe_cache_load "$video_file"
		src_duration=$(get_duration "$video_file")
		echo -e "${BOLD}Duration:${RESET}    $(format_duration "$src_duration")"

		# Dry run: build against the real output name purely for display, print the
		# command, and move on without touching disk.
		if [[ "$DRY_RUN" == true ]]; then
			build_ffmpeg_command "$video_file" "$output_file"
			echo -e "${YELLOW}[DRY RUN] Would transcode to: $output_file${RESET}"
			echo ""
			echo -e "${CYAN}Command that would be executed:${RESET}"
			echo ""
			print_built_command
			echo ""
			continue
		fi

		# Print the encoder/bit-depth summary BEFORE building (which runs the
		# crop/interlace/telecine analysis), so the summary reads in logical order
		# — mirroring the series path. Copy-only skips all video analysis.
		if [[ "$COPY_ONLY" == "true" ]]; then
			echo -e "${CYAN}Remuxing (stream copy, no re-encode)${RESET}"
			CURRENT_OPERATION="Remuxing"
		else
			CURRENT_OPERATION="Detecting video properties"

			# Bit depth (after upgrade/downgrade) and height for informational output
			bit_depth=$(target_bit_depth "$video_file")
			height=$(probe_value "$video_file" v:0 height)

			# Determine encoder for informational output
			actual_codec=""
			if [[ "$VIDEO_CODEC" == "auto" ]]; then
				actual_codec=$(should_use_software_encoder "$video_file")
				if [[ "$actual_codec" == "libx265" ]]; then
					echo "Using libx265 (software) - the GPU can't encode this source"
				else
					echo "Using hevc_vaapi (hardware) - fast encoding with good quality"
				fi
			else
				actual_codec="$VIDEO_CODEC"
				echo "Using $actual_codec (manual override)"
			fi

			# Determine profile based on bit depth
			if [[ "$bit_depth" == "12" ]]; then
				detected_profile="main12"
			elif [[ "$bit_depth" == "10" ]]; then
				detected_profile="main10"
			else
				detected_profile="main"
			fi

			echo -e "${CYAN}Bit depth: ${bit_depth}-bit, Height: ${height}p, Profile: $detected_profile${RESET}"

			CURRENT_OPERATION="Encoding"
		fi

		# Encode to a scratch ".part" file and rename into place only on success,
		# so an interrupt/failure never leaves a truncated file that the next run
		# would skip as "already exists".
		tmp_output="${output_file}.part"
		rm -f "$tmp_output" 2>/dev/null || true
		PARTIAL_OUTPUT="$tmp_output"

		# Build the ffmpeg command (populates FFMPEG_CMD), targeting the scratch file
		build_ffmpeg_command "$video_file" "$tmp_output"

		# Execute (array form, no eval — paths pass through literally), with
		# the same one-shot software retry the series path gets.
		run_ffmpeg_with_fallback "$video_file" "$tmp_output"

		# Success — promote the scratch file to the final name atomically
		mv -f "$tmp_output" "$output_file"
		PARTIAL_OUTPUT=""

		CURRENT_OPERATION=""
		CURRENT_FILE=""

		echo -e "${BOLDGREEN}Complete: $output_file${RESET}"
		if [[ -n "$TARGET_SIZE_BYTES" ]]; then
			actual_bytes=$(stat -c %s "$output_file" 2>/dev/null || echo 0)
			pct=$(printf '%.1f' "$(echo "$actual_bytes * 100 / $TARGET_SIZE_BYTES" | bc -l)")
			if [[ $actual_bytes -gt $TARGET_SIZE_BYTES ]]; then
				echo -e "${YELLOW}Size: ${actual_bytes} bytes — ${pct}% of the ${TARGET_SIZE_ARG} target, OVER by $(( (actual_bytes - TARGET_SIZE_BYTES) / 1048576 )) MiB${RESET}"
				echo -e "${YELLOW}      Re-run with --codec libx265 for a two-pass encode that hits the size.${RESET}"
			else
				echo -e "${GREEN}Size: ${actual_bytes} bytes — ${pct}% of the ${TARGET_SIZE_ARG} target${RESET}"
			fi
		fi
		echo ""
	done

	[[ "$DRY_RUN" == true ]] && exit 0

else
	# ────────────────────────────────────────
	# SERIES MODE
	# ────────────────────────────────────────

    # Lowest season being processed (SEASONS_TO_PROCESS is sorted ascending). Only
    # this season may claim tagless files via the context fallback, so a file with
    # no season signal of its own is transcoded once — attributed to the lowest
    # season — instead of once per season pass. With a single season this is
    # always the current one, so behavior is unchanged for the common case.
    FIRST_SEASON="${SEASONS_TO_PROCESS[0]}"
    [[ "$FIRST_SEASON" =~ ^[0-9]+$ ]] && FIRST_SEASON=$((10#$FIRST_SEASON))

    # Process each season
    for SEASON_NUM in "${SEASONS_TO_PROCESS[@]}"; do
	    # Normalize to a bare integer: avoids octal printf errors on "08"/"09"
	    # and keeps season comparisons consistent regardless of zero-padding.
	    [[ "$SEASON_NUM" =~ ^[0-9]+$ ]] && SEASON_NUM=$((10#$SEASON_NUM))

	    # Allow the tagless-file context fallback only in the lowest season pass.
	    ctx_fallback_ok=false
	    [[ "$SEASON_NUM" == "$FIRST_SEASON" ]] && ctx_fallback_ok=true

	    echo -e "${BLUE}────────────────────────────────────────${RESET}"
	    echo -e "${BOLDBLUE}PROCESSING SEASON $SEASON_NUM${RESET}"
	    echo -e "${BLUE}────────────────────────────────────────${RESET}"
	    echo ""

	    episode_files=()

	    if [[ "$FILE_MODE" == true ]]; then
		    # File mode: use specified files directly
		    echo -e "${CYAN}Processing ${#SOURCE_FILES[@]} specified file(s)${RESET}"

		    for source_file in "${SOURCE_FILES[@]}"; do
			    # Skip files that belong to a different season (explicit file
			    # lists can span seasons; honor each file's own season tag)
			    if [[ "$(get_effective_season "$source_file" "$(dirname "$source_file")" "$SEASON_NUM" "$ctx_fallback_ok")" != "$SEASON_NUM" ]]; then
				    continue
			    fi
			    echo "Processing: $(basename "$source_file")"
			    file_dir=$(dirname "$source_file")
			    collect_episode_file "$source_file" "$(disc_from_path "$(basename "$file_dir")")" "$file_dir"
		    done
	    else
		    # Directory mode: gather this season's disc/segment directories.
		    # Matched by parsed season (robust to zero-padding — S01D1, S1D1,
		    # "Season 1" all work) instead of a literal glob. A season folder
		    # that holds its discs as subfolders (Season 1/Disc 1/) contributes
		    # those; a bare "Disc N" folder directly under the source belongs to
		    # the season the source itself is (the user pointed at Season 1/).
		    disc_dirs=()
		    max_explicit_disc=0
		    src_season=$(extract_season "$SOURCE_DIR")
		    shopt -s nullglob nocaseglob
		    for dir in "$SOURCE_DIR"/*/; do
			    dir="${dir%/}"
			    [[ -d "$dir" ]] || continue
			    dir_basename=$(basename "$dir")
			    dir_season=$(season_from_path "$dir_basename")
			    if [[ "$dir_season" == "$SEASON_NUM" ]]; then
				    added_sub=false
				    if ! dir_has_video "$dir"; then
					    for sub in "$dir"/*/; do
						    sub="${sub%/}"
						    if [[ -d "$sub" ]] && dir_has_video "$sub"; then
							    disc_dirs+=("$sub")
							    added_sub=true
						    fi
					    done
				    fi
				    # (A season folder with no videos anywhere is still listed, so
				    # the scan below names it in its "No video files" warning.)
				    [[ "$added_sub" == "true" ]] || disc_dirs+=("$dir")
				    disc_num=$(disc_from_path "$dir_basename")
				    [[ $disc_num -gt $max_explicit_disc ]] && max_explicit_disc=$disc_num
			    elif [[ "$dir_season" == "UNKNOWN" && "$src_season" == "$SEASON_NUM" ]] && is_bare_disc_dir "$dir_basename"; then
				    disc_dirs+=("$dir")
			    fi
		    done
		    shopt -u nullglob nocaseglob

		    # If we found explicit discs, look for implicit continuation (_D# without S# prefix)
		    if [[ $max_explicit_disc -gt 0 ]]; then
			    shopt -s nullglob nocaseglob
			    all_dirs=("$SOURCE_DIR"/*[Dd][0-9]*)
			    shopt -u nullglob nocaseglob

			    for dir in "${all_dirs[@]}"; do
				    dir_basename=$(basename "$dir")
				    # Match _D# pattern but NOT S#D# pattern
				    if [[ "$dir_basename" =~ _[Dd]([0-9]+)$ ]]; then
					    # Capture the disc number before the next regex check overwrites BASH_REMATCH
					    captured_disc_num="${BASH_REMATCH[1]}"
					    # Check that it's NOT an explicit S#D# directory
					    if [[ ! "$dir_basename" =~ [Ss][0-9]+[^0-9]*[Dd][0-9]+ ]]; then
						    disc_num=$((10#$captured_disc_num))
						    # Include if disc number continues from explicit discs
						    if [[ $disc_num -gt $max_explicit_disc ]]; then
							    disc_dirs+=("$dir")
							    echo -e "${CYAN}  Detected continuation disc: $(basename "$dir") (part of season $SEASON_NUM)${RESET}"
						    fi
					    fi
				    fi
			    done
		    fi

		    if [[ ${#disc_dirs[@]} -eq 0 ]]; then
			    # No disc directories found - check if files are directly in the source directory
			    direct_video_files=()
			    find_video_files "$SOURCE_DIR" direct_video_files

			    if [[ ${#direct_video_files[@]} -gt 0 ]]; then
				    # Files are directly in the source directory (single-disc series)
				    echo -e "${CYAN}Processing ${#direct_video_files[@]} file(s) directly from source directory${RESET}"
				    disc_dirs=("$SOURCE_DIR")
			    else
				    echo -e "${YELLOW}Warning: No disc directories found for season $SEASON_NUM (e.g. S${SEASON_NUM}D1/, \"Season ${SEASON_NUM}/Disc 1/\") and no video files in source directory${RESET}"
				    echo -e "${YELLOW}Supported formats: $INPUT_VIDEO_EXTENSIONS${RESET}"
				    echo ""
				    continue
			    fi
		    else
			    echo -e "${CYAN}Processing ${#disc_dirs[@]} disc(s)/directory(ies) for season $SEASON_NUM${RESET}"
		    fi

		    # Collect episodes
		    for disc_dir in "${disc_dirs[@]}"; do
			    echo "Scanning: $disc_dir"
			    disc_number=$(disc_from_path "$(basename "$disc_dir")")

			    video_files=()
			    find_video_files "$disc_dir" video_files

			    if [[ ${#video_files[@]} -eq 0 ]]; then
				    echo -e "${YELLOW}  Warning: No video files found${RESET}"
				    continue
			    fi

			    echo "  Found ${#video_files[@]} file(s)"

			    for source_file in "${video_files[@]}"; do
				    # Skip files whose own season tag puts them in a different
				    # season than the one we're processing (lets a flat or mixed
				    # directory hold multiple seasons without cross-contamination).
				    if [[ "$(get_effective_season "$source_file" "$disc_dir" "$SEASON_NUM" "$ctx_fallback_ok")" != "$SEASON_NUM" ]]; then
					    continue
				    fi
				    collect_episode_file "$source_file" "$disc_number" "$disc_dir"
			    done
		    done
	    fi

	    # Resolve any UNKNOWN episode numbers using alphabetical fallback
	    resolve_unknown_episodes

	    if [[ ${#episode_files[@]} -eq 0 ]]; then
		    echo -e "${YELLOW}Warning: No valid episode files found for season $SEASON_NUM${RESET}"
		    echo ""
		    continue
	    fi
	    EPISODES_FOUND=$((EPISODES_FOUND + ${#episode_files[@]}))

	# Sort episodes: first by disc number, then by episode number within disc
	readarray -t sorted_files < <(
	for line in "${episode_files[@]}"; do
		echo "$line"
	done | sort -t'|' -k1,1n -k3,3n
)

	# Decide how to label episodes. When every regular episode carries a
	# distinct, positive parsed number we honor those numbers directly, so a
	# season with gaps (a missing episode, a set that starts at E03) keeps its
	# canonical numbering. When numbers are missing, duplicated, or synthetic
	# (e.g. several chapter-split discs each starting at 1), we fall back to
	# sequential position, which is collision-free.
	season_label_by_parsed=true
	declare -A _seen_epnum=()
	for sorted_line in "${sorted_files[@]}"; do
		IFS='|' read -r _ _ _pen _ _ _ <<< "$sorted_line"
		[[ "$_pen" -lt 0 ]] && continue  # OVAs are labeled separately
		if [[ "$_pen" -lt 1 || -n "${_seen_epnum[$_pen]:-}" ]]; then
			season_label_by_parsed=false
			break
		fi
		_seen_epnum[$_pen]=1
	done
	unset _seen_epnum

	# Now display the episode mapping
	echo ""
	echo -e "${CYAN}Episode mapping:${RESET}"
	ep_index=1
	for sorted_line in "${sorted_files[@]}"; do
		IFS='|' read -r disc_num disc_path parsed_ep_num source_file start_ch end_ch <<< "$sorted_line"
		if [[ "$parsed_ep_num" -lt 0 ]]; then
			ova_num=$((parsed_ep_num + 1000))
			episode_label="OVA $(printf "%02d" $ova_num)"
		else
			if [[ "$season_label_by_parsed" == "true" ]]; then epn=$parsed_ep_num; else epn=$ep_index; fi
			episode_label="Episode $epn"
		fi
		if [[ "$start_ch" == "-1" ]]; then
			echo "    $(basename "$source_file") -> $episode_label"
		else
			if [[ "$start_ch" == "$end_ch" ]]; then
				echo "    $(basename "$source_file") [Chapter $((start_ch + 1))] -> $episode_label"
			else
				echo "    $(basename "$source_file") [Chapters $((start_ch + 1))-$((end_ch + 1))] -> $episode_label"
			fi
		fi
		[[ "$parsed_ep_num" -ge 0 ]] && ep_index=$((ep_index + 1))
	done

	echo ""
	echo -e "${CYAN}Processing ${#sorted_files[@]} episode(s) for season $SEASON_NUM${RESET}"
	echo ""

	if [[ "$DRY_RUN" == true ]]; then
		# Same labels and the same --episode filter as a real run (an OVA is
		# never "episode N", so --episode excludes OVAs). The example command
		# is built for the first episode that would actually be processed.
		ep_index=1
		example_line="" example_label=""
		for sorted_line in "${sorted_files[@]}"; do
			IFS='|' read -r disc_num disc_path parsed_ep_num source_file start_ch end_ch <<< "$sorted_line"
			if [[ "$parsed_ep_num" -lt 0 ]]; then
				[[ -n "$EPISODE_NUM" ]] && continue
				ova_num=$((parsed_ep_num + 1000))
				episode_num="OVA $(printf "%02d" $ova_num)"
			else
				if [[ "$season_label_by_parsed" == "true" ]]; then epn=$parsed_ep_num; else epn=$ep_index; fi
				ep_index=$((ep_index + 1))
				if [[ -n "$EPISODE_NUM" && "$epn" -ne "$EPISODE_NUM" ]]; then
					continue
				fi
				episode_num="S$(printf "%02d" $SEASON_NUM)E$(printf "%02d" $epn)"
			fi
			output_file="${OUTPUT_DIR%/}/${CONTENT_NAME} - ${episode_num}.mkv"
			if [[ "$start_ch" == "-1" ]]; then
				echo -e "${YELLOW}[DRY RUN] Would transcode: $(basename "$source_file") -> $(basename "$output_file")${RESET}"
			elif [[ "$start_ch" == "$end_ch" ]]; then
				echo -e "${YELLOW}[DRY RUN] Would transcode: $(basename "$source_file") [Chapter $((start_ch + 1))] -> $(basename "$output_file")${RESET}"
			else
				echo -e "${YELLOW}[DRY RUN] Would transcode: $(basename "$source_file") [Chapters $((start_ch + 1))-$((end_ch + 1))] -> $(basename "$output_file")${RESET}"
			fi
			if [[ -z "$example_line" ]]; then
				example_line="$sorted_line"; example_label="$episode_num"
			fi
		done
		echo ""

		if [[ -z "$example_line" ]]; then
			echo -e "${YELLOW}No episode in season $SEASON_NUM matches --episode $EPISODE_NUM${RESET}"
			echo ""
			continue
		fi

		# Show the command for the first selected episode as an example
		echo -e "${CYAN}Example command for ${example_label}:${RESET}"
		IFS='|' read -r disc_num disc_path parsed_ep_num source_file start_ch end_ch <<< "$example_line"
		output_file="${OUTPUT_DIR%/}/${CONTENT_NAME} - ${example_label}.mkv"
		input_opts=""
		if [[ "$start_ch" != "-1" ]]; then
			input_opts=$(chapter_input_opts "$source_file" "$start_ch" "$end_ch") || input_opts=""
		fi

		build_ffmpeg_command "$source_file" "$output_file" "$input_opts"
		echo ""
		print_built_command
		echo ""

		continue
	fi

	# Process episodes
	ep_index=1
	for sorted_line in "${sorted_files[@]}"; do
		IFS='|' read -r disc_num disc_path parsed_ep_num source_file start_ch end_ch <<< "$sorted_line"

		if [[ "$parsed_ep_num" -lt 0 ]]; then
			# OVA episode — labeled OVA NN, does not consume ep_index. An OVA is
			# never "episode N", so a --episode run (testing one episode first)
			# leaves OVAs alone instead of encoding all of them too.
			[[ -n "$EPISODE_NUM" ]] && continue
			ova_num=$((parsed_ep_num + 1000))
			episode_num="OVA $(printf "%02d" $ova_num)"
		else
			# Determine this episode's label number (parsed when reliable, else positional)
			if [[ "$season_label_by_parsed" == "true" ]]; then epn=$parsed_ep_num; else epn=$ep_index; fi
			# Skip if user specified a specific episode and this label isn't it
			if [[ -n "$EPISODE_NUM" ]] && [[ "$epn" -ne "$EPISODE_NUM" ]]; then
				ep_index=$((ep_index + 1))
				continue
			fi
			episode_num="S$(printf "%02d" $SEASON_NUM)E$(printf "%02d" $epn)"
		fi
		output_file="${OUTPUT_DIR%/}/${CONTENT_NAME} - ${episode_num}.mkv"

		if output_is_source "$output_file" "$source_file"; then
			echo -e "${RED}[$ep_index/${#sorted_files[@]}] Skipping: output would replace its own source ($(basename "$output_file"))${RESET}"
			[[ "$parsed_ep_num" -ge 0 ]] && ep_index=$((ep_index + 1))
			continue
		fi

		if [[ -f "$output_file" && "$OVERWRITE" != "true" ]]; then
			echo -e "${YELLOW}[$ep_index/${#sorted_files[@]}] Skipping: $(basename "$output_file") (already exists)${RESET}"
			[[ "$parsed_ep_num" -ge 0 ]] && ep_index=$((ep_index + 1))
			continue
		fi

		if [[ "$start_ch" == "-1" ]]; then
			echo -e "${BOLD}[$ep_index/${#sorted_files[@]}] Processing: $(basename "$source_file")${RESET}"
		elif [[ "$start_ch" == "$end_ch" ]]; then
			echo -e "${BOLD}[$ep_index/${#sorted_files[@]}] Processing: $(basename "$source_file") [Chapter $((start_ch + 1))]${RESET}"
		else
			echo -e "${BOLD}[$ep_index/${#sorted_files[@]}] Processing: $(basename "$source_file") [Chapters $((start_ch + 1))-$((end_ch + 1))]${RESET}"
		fi
		echo "    Output: $(basename "$output_file")"

		CURRENT_FILE="$source_file"
		CURRENT_OPERATION="Building chapter extraction parameters"
		probe_cache_load "$source_file"

		# Build input options for chapter extraction
		input_opts=""
		if [[ "$start_ch" != "-1" ]]; then
			if ! input_opts=$(chapter_input_opts "$source_file" "$start_ch" "$end_ch"); then
				echo "    ERROR: Invalid chapter start time for chapter $((start_ch + 1))"
				[[ "$parsed_ep_num" -ge 0 ]] && ep_index=$((ep_index + 1))
				continue
			fi
			echo "    Extracting chapters: ${input_opts}"
		fi

		if [[ "$COPY_ONLY" == "true" ]]; then
			CURRENT_OPERATION="Remuxing"
			echo "    Remuxing (stream copy, no re-encode)"
		else
			CURRENT_OPERATION="Detecting video properties"

			# Bit depth after upgrade/downgrade
			bit_depth=$(target_bit_depth "$source_file")

			# Choose encoder based on video characteristics
			actual_codec=""
			if [[ "$VIDEO_CODEC" == "auto" ]]; then
				actual_codec=$(should_use_software_encoder "$source_file")
			else
				actual_codec="$VIDEO_CODEC"
			fi

			echo "    Bit depth: ${bit_depth}-bit, Encoder: $actual_codec, Profile: $(get_vaapi_profile "$bit_depth")"
		fi

		CURRENT_OPERATION="Analyzing audio and subtitles"

		# Get audio track info for display
		preferred_audio_lang=""
		if [[ "$PREFER_ORIGINAL" == "true" && -n "$ORIGINAL_LANGUAGE" ]]; then
			preferred_audio_lang="$ORIGINAL_LANGUAGE"
		fi

		IFS='|' read -r default_audio_idx default_audio_lang <<< "$(get_audio_track_info "$source_file" "$preferred_audio_lang")"

		# Check if default audio needs container-specific PCM conversion
		disp_num_audio=$(count_streams "$source_file" a)
		if [[ $disp_num_audio -eq 0 ]]; then
			echo -e "${YELLOW}    Audio: none${RESET}"
		elif needs_audio_remux "$source_file" "$default_audio_idx"; then
			disp_src_acodec=$(get_audio_codec_name "$source_file" "$default_audio_idx")
			echo -e "${CYAN}    Audio: Track $default_audio_idx ($default_audio_lang) default [${disp_src_acodec} → FLAC]${RESET}"
		else
			echo -e "${CYAN}    Audio: Track $default_audio_idx ($default_audio_lang) default${RESET}"
		fi

		# Resolve the default subtitle once here, for both the line below and the
		# build call (so the tracks aren't classified/sampled twice per episode).
		sub_default_spec=$(select_default_subtitle "$source_file" "$default_audio_lang" "$LANGUAGE")
		IFS='|' read -r sub_default_idx sub_default_kind <<< "$sub_default_spec"
		if [[ "$sub_default_idx" != "-1" ]]; then
			if [[ "$sub_default_kind" == "forced" ]]; then
				echo -e "${CYAN}    Subs: Track $sub_default_idx ($LANGUAGE) forced${RESET}"
			else
				echo -e "${CYAN}    Subs: Track $sub_default_idx ($LANGUAGE) default${RESET}"
			fi
		fi

		if [[ "$COPY_ONLY" == "true" ]]; then
			CURRENT_OPERATION="Remuxing episode $ep_index"
		else
			CURRENT_OPERATION="Encoding episode $ep_index"
		fi

		# Encode/remux to a scratch ".part" file and rename into place only on
		# success, so an interrupt or failure never leaves a truncated episode
		# that the next run's "already exists" check would skip as finished.
		tmp_output="${output_file}.part"
		rm -f "$tmp_output" 2>/dev/null || true
		PARTIAL_OUTPUT="$tmp_output"

		# Build and execute the ffmpeg command (array form, no eval). Pass the
		# subtitle decision we already resolved so build doesn't redo it. A
		# failed hardware encode is retried once in software; any other failure
		# ends the run with ffmpeg's exit status.
		build_ffmpeg_command "$source_file" "$tmp_output" "$input_opts" "$sub_default_spec"
		run_ffmpeg_with_fallback "$source_file" "$tmp_output" "$input_opts" "$sub_default_spec"

		# Success — promote the scratch file to the final name atomically
		mv -f "$tmp_output" "$output_file"
		PARTIAL_OUTPUT=""

		echo "    Complete!"
		echo ""
		[[ "$parsed_ep_num" -ge 0 ]] && ep_index=$((ep_index + 1))
	done

    echo -e "${GREEN}Season $SEASON_NUM complete!${RESET}"
    echo ""
done

# Finding nothing to process is a failure, not a quiet success — a wrapper
# or scheduled job should notice a layout the script didn't understand.
if [[ $EPISODES_FOUND -eq 0 ]]; then
	echo -e "${RED}Error: No episodes found to process under $SOURCE_DIR${RESET}"
	echo "Check the layout (see --help, CONTENT DETECTION) or pass -t/-s explicitly."
	exit 1
fi
echo -e "${GREEN}All seasons complete!${RESET}"
fi

if [[ $SOFTWARE_RETRY_COUNT -gt 0 ]]; then
	echo -e "${YELLOW}Note: ${SOFTWARE_RETRY_COUNT} file(s) fell back to software encoding after the hardware path failed.${RESET}"
	echo -e "${YELLOW}      Isolated cases usually mean a source changes parameters mid-file. If this is${RESET}"
	echo -e "${YELLOW}      happening on every file, check the hardware path with 'vainfo'.${RESET}"
	echo ""
fi

CURRENT_OPERATION=""
CURRENT_FILE=""

echo ""
echo -e "${BOLDGREEN}Transcoding finished!${RESET}"
