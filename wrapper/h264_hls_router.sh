#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Grammar-whitelist Jellyfin FFmpeg router for RK3399 (RKVDEC -> RGA2 -> VEPU2).
# Bash 3.2+ compatible. Treats all caller arguments strictly as data (no eval).
# Any unrecognized, out-of-bounds, or non-H.264 request passes through untouched
# to stock /usr/lib/jellyfin-ffmpeg/ffmpeg.

set -u

SOFTWARE=${RKMPP_SOFTWARE_FFMPEG:-/usr/lib/jellyfin-ffmpeg/ffmpeg}
HARDWARE=${RKMPP_HARDWARE_FFMPEG:-/opt/rkmpp-ffmpeg/ffmpeg.real}
FFPROBE=${RKMPP_FFPROBE:-/usr/lib/jellyfin-ffmpeg/ffprobe}
TIMEOUT_BIN=${RKMPP_TIMEOUT_BIN:-/usr/bin/timeout}
FLOCK_BIN=${RKMPP_FLOCK_BIN:-/usr/bin/flock}
OUTPUT_ROOT=${RKMPP_OUTPUT_ROOT:-/cache/transcodes}
MEDIA_PREFIX=${RKMPP_ALLOWED_MEDIA_PREFIX:-/media/}
if [ -n "${RKMPP_LOCK_DIR:-}" ]; then
    LOCK_DIR=$RKMPP_LOCK_DIR
elif [ -d /run/tn3399-rkmpp ] && [ -w /run/tn3399-rkmpp ]; then
    LOCK_DIR=/run/tn3399-rkmpp
elif [ -d /run/tn3399-h264-pilot ] && [ -w /run/tn3399-h264-pilot ]; then
    LOCK_DIR=/run/tn3399-h264-pilot
else
    LOCK_DIR=""
fi
LOCK_WAIT=${RKMPP_LOCK_WAIT_SEC:-2}
MIN_WIDTH=${RKMPP_MIN_WIDTH:-480}
MAX_WIDTH=${RKMPP_MAX_WIDTH:-1280}
MAX_HEIGHT=${RKMPP_MAX_HEIGHT:-720}
ALLOW_NATIVE_AAC=${RKMPP_ALLOW_NATIVE_AAC:-1}
STRICT_EDITLIST=${RKMPP_STRICT_EDITLIST:-1}
ENABLE_XERROR=${RKMPP_XERROR:-1}
if [ "${RKMPP_ROUTER_LOG+set}" = "set" ]; then
    ROUTER_LOG=$RKMPP_ROUTER_LOG
elif [ -n "$LOCK_DIR" ]; then
    ROUTER_LOG="$LOCK_DIR/router.log"
else
    ROUTER_LOG=""
fi

log_decision() {
    local decision=$1 reason=$2 extra=${3:-}
    if [ -n "$ROUTER_LOG" ]; then
        if [ ! -e "$ROUTER_LOG" ] || [ ! -L "$ROUTER_LOG" ]; then
            local sz=0
            if [ -f "$ROUTER_LOG" ]; then
                sz=$(wc -c <"$ROUTER_LOG" 2>/dev/null || echo 0)
            fi
            if [ "${sz:-0}" -lt 65536 ] 2>/dev/null; then
                (umask 077; printf 'decision=%s reason=%s%s\n' "$decision" "$reason" "${extra:+ $extra}" >>"$ROUTER_LOG") 2>/dev/null || true
            fi
        fi
    fi
}

fallback() {
    local reason=$1
    shift
    log_decision "software" "$reason"
    exec "$SOFTWARE" "$@"
}

# Gate 0: Master enable switch & binary availability
if [ "${TN3399_H264_HW_HLS:-${TN3399_H264_PILOT:-0}}" != "1" ]; then
    exec "$SOFTWARE" "$@"
fi
if [ "$#" -lt 20 ]; then
    # Startup metadata queries (-version, -encoders, -decoders, etc.): passthrough silently
    exec "$SOFTWARE" "$@"
fi
if [ ! -x "$HARDWARE" ] || [ ! -x "$FFPROBE" ]; then
    fallback "prereq_binary_missing" "$@"
fi

ARGS=("$@")
NARGS=${#ARGS[@]}
LAST_IDX=$((NARGS - 1))
PLAYLIST=${ARGS[$LAST_IDX]}

# Gate 1: Output must be a scoped fMP4 HLS playlist in OUTPUT_ROOT
case "$PLAYLIST" in
    "$OUTPUT_ROOT/"*) ;;
    *) fallback "non_transcode_output" "$@" ;;
esac
REL_NAME=${PLAYLIST#"$OUTPUT_ROOT/"}
if ! [[ "$REL_NAME" =~ ^([0-9a-f]{32})\.m3u8$ ]]; then
    fallback "non_hls_playlist" "$@"
fi
STEM=${BASH_REMATCH[1]}

# Gate 2: Parse all FFmpeg options strictly without eval
PRE_ANALYZE=""
PRE_PROBESIZE=""
PRE_FFLAGS=""
PRE_FORMAT=""
PRE_SS=""
INPUT_ARG=""
INPUT_PATH=""
SEEN_INPUT=0

MAP_METADATA=""
MAP_CHAPTERS=""
THREADS_VAL=""
VIDEO_MAP=""
AUDIO_MAP=""
SUB_MAP=""

V_CODEC=""
MAXRATE=""
BUFSIZE=""
V_PROFILE_KEY=""
V_PROFILE_VAL=""
V_LEVEL_KEY=""
V_LEVEL_VAL=""
FORCE_KF_KEY=""
FORCE_KF_VAL=""
VF_VAL=""

A_CODEC_KEY=""
A_CODEC_VAL=""
A_EXTRA=()
AUDIO_SUMMARY="none"

SAW_COPYTS=0
AVOID_NEG_TS=""
MAX_MUX_QUEUE=""
OUT_FORMAT=""
MAX_DELAY=""
HLS_TIME=""
HLS_SEG_TYPE=""
HLS_INIT_FILE=""
START_NUMBER=""
HLS_SEG_FILE=""
HLS_PLAYLIST_TYPE=""
HLS_LIST_SIZE=""
HLS_SEG_OPTS=""
HLS_FLAGS_VAL=""
SAW_Y=0

i=0
while [ "$i" -lt "$LAST_IDX" ]; do
    opt=${ARGS[$i]}
    if [ "$SEEN_INPUT" -eq 0 ]; then
        case "$opt" in
            -analyzeduration)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^[0-9]{1,12}[kKmMgG]?$ ]] || fallback "bad_analyzeduration" "$@"
                PRE_ANALYZE=${ARGS[$i]}
                ;;
            -probesize)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^[0-9]{1,12}[kKmMgG]?$ ]] || fallback "bad_probesize" "$@"
                PRE_PROBESIZE=${ARGS[$i]}
                ;;
            -fflags)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^\+[a-z0-9_+]+$ ]] || fallback "bad_fflags" "$@"
                PRE_FFLAGS=${ARGS[$i]}
                ;;
            -f)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                case "${ARGS[$i]}" in
                    mov,mp4,m4a,3gp,3g2,mj2|matroska,webm|matroska|mp4|mov|mpegts) PRE_FORMAT=${ARGS[$i]} ;;
                    *) fallback "unsupported_input_format" "$@" ;;
                esac
                ;;
            -ss)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^([0-9]{1,3}:[0-5][0-9]:[0-5][0-9](\.[0-9]{1,6})?|[0-9]{1,6}(\.[0-9]{1,6})?)$ ]] || fallback "bad_seek_ss" "$@"
                PRE_SS=${ARGS[$i]}
                ;;
            -noaccurate_seek|-accurate_seek)
                # Jellyfin occasionally toggles accurate_seek before -i; safe to ignore/allow
                ;;
            -i)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                INPUT_ARG=${ARGS[$i]}
                SEEN_INPUT=1
                ;;
            *)
                if [[ "$opt" =~ ^-[a-zA-Z0-9_:-]{1,32}$ ]]; then
                    fallback "unknown_pre_input_opt:${opt#-}" "$@"
                fi
                fallback "unknown_pre_input_opt" "$@"
                ;;
        esac
    else
        case "$opt" in
            -i)
                fallback "multiple_inputs" "$@"
                ;;
            -map_metadata)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [ "${ARGS[$i]}" = "-1" ] || fallback "bad_map_metadata" "$@"
                MAP_METADATA="-1"
                ;;
            -map_chapters)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [ "${ARGS[$i]}" = "-1" ] || fallback "bad_map_chapters" "$@"
                MAP_CHAPTERS="-1"
                ;;
            -threads)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^[0-9]{1,2}$ ]] || fallback "bad_threads" "$@"
                THREADS_VAL=${ARGS[$i]}
                ;;
            -map)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                val=${ARGS[$i]}
                if [ -z "$VIDEO_MAP" ] && [[ "$val" =~ ^0:(v:)?[0-9]{1,2}$ ]]; then
                    VIDEO_MAP=$val
                elif [ -z "$AUDIO_MAP" ] && { [ "$val" = "-0:a" ] || [[ "$val" =~ ^0:(a:)?[0-9]{1,2}\??$ ]]; }; then
                    AUDIO_MAP=$val
                elif [ -z "$SUB_MAP" ] && [ "$val" = "-0:s" ]; then
                    SUB_MAP=$val
                else
                    fallback "unsupported_stream_map" "$@"
                fi
                ;;
            -codec:v:0|-c:v:0|-codec:v|-c:v)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [ -z "$V_CODEC" ] && [ "${ARGS[$i]}" = "libx264" ] || fallback "non_libx264_video" "$@"
                V_CODEC="libx264"
                ;;
            -preset|-crf|-x264opts:0|-x264opts|-sc_threshold:v:0|-sc_threshold)
                # Drop x264-specific software options
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                ;;
            -pix_fmt|-pix_fmt:v|-pix_fmt:v:0)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [ "${ARGS[$i]}" = "yuv420p" ] || fallback "non_8bit_pix_fmt" "$@"
                ;;
            -b:v|-b:v:0)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^[1-9][0-9]{4,8}$ ]] || fallback "bad_bv" "$@"
                if [ -z "$MAXRATE" ]; then MAXRATE=${ARGS[$i]}; fi
                ;;
            -maxrate|-maxrate:v:0)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^[1-9][0-9]{4,8}$ ]] || fallback "bad_maxrate" "$@"
                MAXRATE=${ARGS[$i]}
                ;;
            -bufsize|-bufsize:v:0)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^[1-9][0-9]{4,8}$ ]] || fallback "bad_bufsize" "$@"
                BUFSIZE=${ARGS[$i]}
                ;;
            -profile:v:0|-profile:v)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                case "${ARGS[$i]}" in
                    baseline|main|high) V_PROFILE_KEY=$opt; V_PROFILE_VAL=${ARGS[$i]} ;;
                    *) fallback "unsupported_h264_profile" "$@" ;;
                esac
                ;;
            -level|-level:v:0)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                case "${ARGS[$i]}" in
                    30|31|32|40|41|42|50|51|3.0|3.1|3.2|4.0|4.1|4.2|5.0|5.1)
                        V_LEVEL_KEY=$opt; V_LEVEL_VAL=${ARGS[$i]} ;;
                    *) fallback "unsupported_h264_level" "$@" ;;
                esac
                ;;
            -force_key_frames:0|-force_key_frames|-force_key_frames:v:0)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                if ! [[ "${ARGS[$i]}" =~ ^expr:gte\(t,([0-9]+(\.[0-9]+)?\+)?n_forced\*([1-9][0-9]?)\)$ ]]; then
                    fallback "unsupported_force_keyframes" "$@"
                fi
                FORCE_KF_KEY=$opt; FORCE_KF_VAL=${ARGS[$i]}
                ;;
            -vf|-filter:v:0|-filter:v)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [ -z "$VF_VAL" ] || fallback "duplicate_vf" "$@"
                VF_VAL=${ARGS[$i]}
                ;;
            -codec:a:0|-c:a:0|-codec:a|-c:a)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [ -z "$A_CODEC_VAL" ] || fallback "duplicate_acodec" "$@"
                A_CODEC_KEY=$opt
                case "${ARGS[$i]}" in
                    copy)
                        A_CODEC_VAL="copy"
                        AUDIO_SUMMARY="copy"
                        ;;
                    aac)
                        A_CODEC_VAL="aac"
                        AUDIO_SUMMARY="aac"
                        ;;
                    libfdk_aac)
                        [ "$ALLOW_NATIVE_AAC" = "1" ] || fallback "libfdk_aac_disabled" "$@"
                        A_CODEC_VAL="aac"
                        AUDIO_SUMMARY="aac"
                        ;;
                    *)
                        fallback "unsupported_audio_codec" "$@"
                        ;;
                esac
                ;;
            -ac|-ac:a:0)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                case "${ARGS[$i]}" in
                    1|2|6) A_EXTRA+=("$opt" "${ARGS[$i]}") ;;
                    *) fallback "unsupported_audio_channels" "$@" ;;
                esac
                ;;
            -ab|-b:a|-b:a:0)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^[1-9][0-9]{3,6}[kK]?$ ]] || fallback "bad_audio_bitrate" "$@"
                A_EXTRA+=("$opt" "${ARGS[$i]}")
                ;;
            -ar|-ar:a:0)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                case "${ARGS[$i]}" in
                    22050|24000|32000|44100|48000) A_EXTRA+=("$opt" "${ARGS[$i]}") ;;
                    *) fallback "unsupported_audio_rate" "$@" ;;
                esac
                ;;
            -bsf:a|-bsf:a:0)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                bsf_val=${ARGS[$i]}
                if [ "${#bsf_val}" -ge 1 ] && [ "${#bsf_val}" -le 256 ] &&
                   [[ "$bsf_val" =~ ^[a-z][a-z0-9_]* ]] &&
                   [[ "$bsf_val" != *$'\n'* ]] && [[ "$bsf_val" != */* ]]; then
                    A_EXTRA+=("$opt" "$bsf_val")
                else
                    fallback "unsupported_audio_bsf" "$@"
                fi
                ;;
            -af|-filter:a:0|-filter:a)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                if [[ "${ARGS[$i]}" =~ ^volume=[0-9]+(\.[0-9]+)?(dB)?$ ]]; then
                    A_EXTRA+=("$opt" "${ARGS[$i]}")
                else
                    fallback "unsupported_audio_filter" "$@"
                fi
                ;;
            -copyts)
                SAW_COPYTS=1
                ;;
            -avoid_negative_ts)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [ "${ARGS[$i]}" = "disabled" ] || fallback "bad_avoid_neg_ts" "$@"
                AVOID_NEG_TS="disabled"
                ;;
            -max_muxing_queue_size)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^[0-9]{2,6}$ ]] || fallback "bad_mux_queue" "$@"
                MAX_MUX_QUEUE=${ARGS[$i]}
                ;;
            -f)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [ "${ARGS[$i]}" = "hls" ] || fallback "non_hls_muxer" "$@"
                OUT_FORMAT="hls"
                ;;
            -max_delay)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^[0-9]{1,10}$ ]] || fallback "bad_max_delay" "$@"
                MAX_DELAY=${ARGS[$i]}
                ;;
            -hls_time)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^[1-9][0-9]?$ ]] || fallback "bad_hls_time" "$@"
                HLS_TIME=${ARGS[$i]}
                ;;
            -hls_segment_type)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [ "${ARGS[$i]}" = "fmp4" ] || fallback "non_fmp4_hls" "$@"
                HLS_SEG_TYPE="fmp4"
                ;;
            -hls_fmp4_init_filename)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                if [ "${ARGS[$i]}" = "$STEM-1.mp4" ] || [ "${ARGS[$i]}" = "$OUTPUT_ROOT/$STEM-1.mp4" ]; then
                    HLS_INIT_FILE=${ARGS[$i]}
                else
                    fallback "mismatched_hls_init" "$@"
                fi
                ;;
            -start_number)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^[0-9]{1,9}$ ]] || fallback "bad_start_number" "$@"
                START_NUMBER=${ARGS[$i]}
                ;;
            -hls_segment_filename)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [ "${ARGS[$i]}" = "$OUTPUT_ROOT/$STEM%d.mp4" ] || fallback "mismatched_hls_seg" "$@"
                HLS_SEG_FILE=${ARGS[$i]}
                ;;
            -hls_playlist_type)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                case "${ARGS[$i]}" in
                    vod|event) HLS_PLAYLIST_TYPE=${ARGS[$i]} ;;
                    *) fallback "bad_hls_playlist_type" "$@" ;;
                esac
                ;;
            -hls_list_size)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^[0-9]{1,6}$ ]] || fallback "bad_hls_list_size" "$@"
                HLS_LIST_SIZE=${ARGS[$i]}
                ;;
            -hls_segment_options)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                case "${ARGS[$i]}" in
                    movflags=+frag_discont+skip_sidx|movflags=+frag_discont) HLS_SEG_OPTS=${ARGS[$i]} ;;
                    *) fallback "bad_hls_seg_opts" "$@" ;;
                esac
                ;;
            -hls_flags)
                i=$((i + 1)); [ "$i" -lt "$LAST_IDX" ] || fallback "truncated_opt" "$@"
                [[ "${ARGS[$i]}" =~ ^[a-z_+]+$ ]] || fallback "bad_hls_flags" "$@"
                HLS_FLAGS_VAL=${ARGS[$i]}
                ;;
            -y)
                SAW_Y=1
                ;;
            *)
                if [[ "$opt" =~ ^-[a-zA-Z0-9_:-]{1,32}$ ]]; then
                    fallback "unrecognized_post_input_opt:${opt#-}" "$@"
                fi
                fallback "unrecognized_post_input_opt" "$@"
                ;;
        esac
    fi
    i=$((i + 1))
done

# Gate 3: Mandatory option completeness
if [ "$SEEN_INPUT" -ne 1 ] || [ -z "$VIDEO_MAP" ] || [ -z "$AUDIO_MAP" ] || [ "$SUB_MAP" != "-0:s" ] ||
   [ "$V_CODEC" != "libx264" ] || [ -z "$MAXRATE" ] || [ -z "$VF_VAL" ] ||
   [ "$SAW_COPYTS" -ne 1 ] || [ "$OUT_FORMAT" != "hls" ] || [ -z "$HLS_TIME" ] ||
   [ "$HLS_SEG_TYPE" != "fmp4" ] || [ -z "$HLS_INIT_FILE" ] || [ -z "$START_NUMBER" ] ||
   [ -z "$HLS_SEG_FILE" ] || [ "$SAW_Y" -ne 1 ]; then
    fallback "incomplete_hls_contract" "$@"
fi

if [ "$AUDIO_MAP" = "-0:a" ]; then
    [ -z "$A_CODEC_VAL" ] && [ "${#A_EXTRA[@]}" -eq 0 ] || fallback "audio_opts_without_audio_map" "$@"
else
    [ -n "$A_CODEC_VAL" ] || fallback "missing_audio_codec" "$@"
fi

# Gate 4: Validate input file path & container extension
case "$INPUT_ARG" in
    file:/*) INPUT_PATH=${INPUT_ARG#file:} ;;
    /*) INPUT_PATH=$INPUT_ARG; INPUT_ARG="file:$INPUT_PATH" ;;
    *) fallback "non_file_input" "$@" ;;
esac

case "$INPUT_PATH" in
    */../*|*/..|*/./*|*/.) fallback "dot_segment_input" "$@" ;;
    "$MEDIA_PREFIX"*) ;;
    *) fallback "outside_media_prefix" "$@" ;;
esac

EXT_LOWER=$(printf '%s' "${INPUT_PATH##*.}" | tr '[:upper:]' '[:lower:]')
IS_MP4_FAMILY=0
case "$EXT_LOWER" in
    mp4|mov|m4v) IS_MP4_FAMILY=1 ;;
    mkv|ts|m2ts) IS_MP4_FAMILY=0 ;;
    *) fallback "unsupported_container_ext" "$@" ;;
esac

if [ ! -f "$INPUT_PATH" ]; then
    fallback "input_not_regular_file" "$@"
fi

# Gate 5: Parse Jellyfin -vf scale expression (reject subtitles/overlays/tonemap)
VF_REST=$VF_VAL
case "$VF_REST" in
    setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709,*)
        VF_REST=${VF_REST#setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709,}
        ;;
esac
case "$VF_REST" in
    *,format=yuv420p)
        VF_REST=${VF_REST%,format=yuv420p}
        ;;
    *,format=nv12)
        VF_REST=${VF_REST%,format=nv12}
        ;;
    *)
        fallback "unsupported_vf_format_tail" "$@"
        ;;
esac

SCALE_MODE=""
BOUND_W=0
BOUND_H=0
re_width_only='^scale=trunc\(min\(max\(iw\\,ih\*a\)\\,([0-9]{2,4})\)/2\)\*2:trunc\(ow/a/2\)\*2$'
re_both_bounds='^scale=trunc\(min\(max\(iw\\,ih\*a\)\\,min\(([0-9]{2,4})\\,([0-9]{2,4})\*a\)\)/2\)\*2:trunc\(min\(max\(iw/a\\,ih\)\\,min\(([0-9]{2,4})/a\\,([0-9]{2,4})\)\)/2\)\*2$'
re_fixed='^scale=(w=)?([0-9]{2,4}):(h=)?([0-9]{2,4})$'
re_fixed_trunc='^scale=trunc\(([0-9]{2,4})/2\)\*2:trunc\(([0-9]{2,4})/2\)\*2$'

if [[ "$VF_REST" =~ $re_width_only ]]; then
    SCALE_MODE="width_only"
    BOUND_W=$((10#${BASH_REMATCH[1]}))
elif [[ "$VF_REST" =~ $re_both_bounds ]]; then
    if [ "${BASH_REMATCH[1]}" != "${BASH_REMATCH[3]}" ] || [ "${BASH_REMATCH[2]}" != "${BASH_REMATCH[4]}" ]; then
        fallback "asymmetric_scale_bounds" "$@"
    fi
    SCALE_MODE="both_bounds"
    BOUND_W=$((10#${BASH_REMATCH[1]}))
    BOUND_H=$((10#${BASH_REMATCH[2]}))
elif [[ "$VF_REST" =~ $re_fixed ]]; then
    SCALE_MODE="fixed"
    BOUND_W=$((10#${BASH_REMATCH[2]}))
    BOUND_H=$((10#${BASH_REMATCH[4]}))
elif [[ "$VF_REST" =~ $re_fixed_trunc ]]; then
    SCALE_MODE="fixed"
    BOUND_W=$((10#${BASH_REMATCH[1]}))
    BOUND_H=$((10#${BASH_REMATCH[2]}))
else
    fallback "unsupported_vf_graph" "$@"
fi

# Gate 6: Fast header-only ffprobe check on the exact selected video stream
STREAM_SPEC=${VIDEO_MAP#0:}
PROBE_CMD=("$FFPROBE" -v error -select_streams "$STREAM_SPEC"
    -show_entries stream=codec_type,codec_name,pix_fmt,width,height,sample_aspect_ratio,r_frame_rate,avg_frame_rate,field_order
    -of default=noprint_wrappers=1 "$INPUT_ARG")
if [ -x "$TIMEOUT_BIN" ]; then
    PROBE_OUT=$("$TIMEOUT_BIN" 3s "${PROBE_CMD[@]}" 2>/dev/null) || fallback "ffprobe_failed" "$@"
else
    PROBE_OUT=$("${PROBE_CMD[@]}" 2>/dev/null) || fallback "ffprobe_failed" "$@"
fi

P_TYPE=""; P_CODEC=""; P_PIX=""; P_W=""; P_H=""; P_SAR="1:1"; P_R_FPS=""; P_AVG_FPS=""; P_FIELD=""
while IFS='=' read -r k v; do
    case "$k" in
        codec_type) P_TYPE=$v ;;
        codec_name) P_CODEC=$v ;;
        pix_fmt) P_PIX=$v ;;
        width) P_W=$v ;;
        height) P_H=$v ;;
        sample_aspect_ratio) [ -n "$v" ] && [ "$v" != "N/A" ] && [ "$v" != "0:1" ] && P_SAR=$v ;;
        r_frame_rate) P_R_FPS=$v ;;
        avg_frame_rate) P_AVG_FPS=$v ;;
        field_order) P_FIELD=$v ;;
    esac
done <<EOF
$PROBE_OUT
EOF

if [ "$P_TYPE" != "video" ] || [ "$P_CODEC" != "h264" ]; then
    fallback "selected_stream_not_h264" "$@"
fi
case "$P_PIX" in
    yuv420p|yuvj420p) ;;
    *) fallback "non_8bit_420_h264" "$@" ;;
esac
case "$P_FIELD" in
    ""|unknown|progressive) ;;
    *) fallback "interlaced_h264" "$@" ;;
esac
if ! [[ "$P_W" =~ ^[1-9][0-9]{1,3}$ ]] || ! [[ "$P_H" =~ ^[1-9][0-9]{1,3}$ ]]; then
    fallback "bad_source_dimensions" "$@"
fi
SRC_W=$((10#$P_W))
SRC_H=$((10#$P_H))
if [ "$SRC_W" -lt 64 ] || [ "$SRC_H" -lt 64 ] || [ "$SRC_W" -gt 3840 ] || [ "$SRC_H" -gt 2160 ]; then
    fallback "source_dimensions_out_of_range" "$@"
fi

SAR_N=1; SAR_D=1
if [[ "$P_SAR" =~ ^([1-9][0-9]{0,5}):([1-9][0-9]{0,5})$ ]]; then
    SAR_N=$((10#${BASH_REMATCH[1]}))
    SAR_D=$((10#${BASH_REMATCH[2]}))
fi

# Exact 64-bit integer rational geometry matching FFmpeg scale expressions
AN=$((SRC_W * SAR_N))
AD=$((SRC_H * SAR_D))
if [ "$SCALE_MODE" = "fixed" ]; then
    OUT_W=$(((BOUND_W / 2) * 2))
    OUT_H=$(((BOUND_H / 2) * 2))
elif [ "$SCALE_MODE" = "width_only" ]; then
    # ow = trunc(min(max(iw, ih*a), BOUND_W)/2)*2 ; oh = trunc(ow/a/2)*2
    LHS_W=$((SRC_W * AD))
    ALT_W=$((SRC_H * AN))
    [ "$ALT_W" -gt "$LHS_W" ] && LHS_W=$ALT_W
    EFF_W=$((LHS_W / AD))
    [ "$BOUND_W" -lt "$EFF_W" ] && EFF_W=$BOUND_W
    OUT_W=$(((EFF_W / 2) * 2))
    OUT_H=$((((OUT_W * AD) / (AN * 2)) * 2))
else
    # both_bounds: min(max(iw,ih*a), min(BOUND_W, BOUND_H*a)) and height dual
    LHS=$((SRC_W * AD))
    ALT=$((SRC_H * AN))
    [ "$ALT" -gt "$LHS" ] && LHS=$ALT
    RHS1=$((BOUND_W * AD))
    RHS2=$((BOUND_H * AN))
    RHS=$RHS1
    [ "$RHS2" -lt "$RHS" ] && RHS=$RHS2
    USE=$LHS
    [ "$RHS" -lt "$USE" ] && USE=$RHS
    OUT_W=$((((USE / AD) / 2) * 2))
    OUT_H=$((((USE / AN) / 2) * 2))
fi

if [ "$OUT_W" -lt "$MIN_WIDTH" ] || [ "$OUT_W" -gt "$MAX_WIDTH" ] ||
   [ "$OUT_H" -lt 120 ] || [ "$OUT_H" -gt "$MAX_HEIGHT" ]; then
    fallback "output_dimensions_out_of_scope" "$@"
fi

# Compute FPS & GOP (RK3399 VEPU2 ceiling: <= 30fps for 1080p, <= 60fps for <= 720p)
FPS_RAW=$P_AVG_FPS
if [ -z "$FPS_RAW" ] || [ "$FPS_RAW" = "0/0" ] || [ "$FPS_RAW" = "0/1" ]; then
    FPS_RAW=$P_R_FPS
fi
if ! [[ "$FPS_RAW" =~ ^([1-9][0-9]{0,6})/([1-9][0-9]{0,6})$ ]]; then
    fallback "unparseable_fps" "$@"
fi
FPS_N=$((10#${BASH_REMATCH[1]}))
FPS_D=$((10#${BASH_REMATCH[2]}))
# Reject > 61 fps globally, or > 31 fps when above 1280x720 (VEPU2 1080p@30fps spec)
if [ $((FPS_N)) -gt $((61 * FPS_D)) ]; then
    fallback "fps_above_60" "$@"
fi
if { [ "$OUT_W" -gt 1280 ] || [ "$OUT_H" -gt 720 ]; } && [ $((FPS_N)) -gt $((31 * FPS_D)) ]; then
    fallback "1080p_fps_above_30_vepu2_limit" "$@"
fi
GOP=$(((FPS_N * HLS_TIME + FPS_D / 2) / FPS_D))
[ "$GOP" -lt 12 ] && GOP=12

# Rate control calculation (exact 5/6 target & 10/11 stats_time=2s envelope)
REQ_MAX=$((10#$MAXRATE))
if [ "$REQ_MAX" -lt 200000 ] || [ "$REQ_MAX" -gt 25000000 ]; then
    fallback "bitrate_out_of_range" "$@"
fi
TARGET_BV=$(((REQ_MAX * 5) / 6))
ENC_MAXRATE=$(((REQ_MAX * 10) / 11))
ENC_BUFSIZE=$((REQ_MAX * 2))
if [ -n "$BUFSIZE" ]; then
    REQ_BUF=$((10#$BUFSIZE))
    [ "$REQ_BUF" -gt "$ENC_BUFSIZE" ] && ENC_BUFSIZE=$REQ_BUF
fi

# Upgrade H.264 level to 40 if output exceeds Level 3.1 macroblock limit (3600 MBs = 1280x720)
MB_COUNT=$((((OUT_W + 15) / 16) * ((OUT_H + 15) / 16)))
if [ "$MB_COUNT" -gt 3600 ] && [ -n "$V_LEVEL_VAL" ]; then
    case "$V_LEVEL_VAL" in
        30|31|32|3.0|3.1|3.2) V_LEVEL_VAL="40" ;;
    esac
fi

# Gate 7: Acquire process-scoped hardware lock (allows Seek handoff; falls back if busy)
if [ -n "$LOCK_DIR" ] && [ -d "$LOCK_DIR" ] && [ -w "$LOCK_DIR" ] && [ -x "$FLOCK_BIN" ]; then
    exec 9>"$LOCK_DIR/vepu.lock" 2>/dev/null || fallback "lock_open_failed" "$@"
    if ! "$FLOCK_BIN" -w "$LOCK_WAIT" 9 2>/dev/null; then
        exec 9>&-
        fallback "hardware_busy_concurrent_session" "$@"
    fi
fi

# Assemble verified RK3399 RKVDEC -> RGA2 -> VEPU2 hardware command
CMD=(-v verbose)
[ "$ENABLE_XERROR" = "1" ] && CMD+=(-xerror)
[ -n "$PRE_ANALYZE" ] && CMD+=(-analyzeduration "$PRE_ANALYZE")
[ -n "$PRE_PROBESIZE" ] && CMD+=(-probesize "$PRE_PROBESIZE")
[ -n "$PRE_FFLAGS" ] && CMD+=(-fflags "$PRE_FFLAGS")
[ -n "$PRE_FORMAT" ] && CMD+=(-f "$PRE_FORMAT")
[ -n "$PRE_SS" ] && CMD+=(-ss "$PRE_SS")

CMD+=(-hwaccel rkmpp -hwaccel_output_format drm_prime -c:v h264_rkmpp)
if [ "$STRICT_EDITLIST" = "1" ] && [ "$IS_MP4_FAMILY" -eq 1 ]; then
    CMD+=(-strict_editlist 1)
fi
CMD+=(-i "$INPUT_ARG" -noautoscale)

[ -n "$MAP_METADATA" ] && CMD+=(-map_metadata "$MAP_METADATA")
[ -n "$MAP_CHAPTERS" ] && CMD+=(-map_chapters "$MAP_CHAPTERS")
[ -n "$THREADS_VAL" ] && CMD+=(-threads "$THREADS_VAL")
CMD+=(-map "$VIDEO_MAP" -map "$AUDIO_MAP" -map "$SUB_MAP")

CMD+=(-codec:v:0 h264_rkmpp -flags:v:0 +low_delay
      -b:v "$TARGET_BV" -g:v:0 "$GOP" -maxrate "$ENC_MAXRATE" -bufsize "$ENC_BUFSIZE"
      -qp_max 42 -qp_min 12 -qp_min_i 24 -rc_mode CBR)
[ -n "$V_PROFILE_KEY" ] && CMD+=("$V_PROFILE_KEY" "$V_PROFILE_VAL")
[ -n "$V_LEVEL_KEY" ] && CMD+=("$V_LEVEL_KEY" "$V_LEVEL_VAL")
[ -n "$FORCE_KF_KEY" ] && CMD+=("$FORCE_KF_KEY" "$FORCE_KF_VAL")

CMD+=(-vf "scale_rkrga=w=${OUT_W}:h=${OUT_H}:format=nv12,hwdownload,format=nv12"
      -pix_fmt:v +nv12 -color_primaries bt709 -color_trc bt709 -colorspace bt709)

if [ -n "$A_CODEC_KEY" ]; then
    CMD+=("$A_CODEC_KEY" "$A_CODEC_VAL")
    if [ "${#A_EXTRA[@]}" -gt 0 ]; then
        CMD+=("${A_EXTRA[@]}")
    fi
fi

CMD+=(-copyts)
[ -n "$AVOID_NEG_TS" ] && CMD+=(-avoid_negative_ts "$AVOID_NEG_TS")
[ -n "$MAX_MUX_QUEUE" ] && CMD+=(-max_muxing_queue_size "$MAX_MUX_QUEUE")
CMD+=(-f hls)
[ -n "$MAX_DELAY" ] && CMD+=(-max_delay "$MAX_DELAY")
CMD+=(-hls_time "$HLS_TIME" -hls_segment_type fmp4 -hls_fmp4_init_filename "$HLS_INIT_FILE"
      -start_number "$START_NUMBER" -hls_segment_filename "$HLS_SEG_FILE")
[ -n "$HLS_PLAYLIST_TYPE" ] && CMD+=(-hls_playlist_type "$HLS_PLAYLIST_TYPE")
[ -n "$HLS_LIST_SIZE" ] && CMD+=(-hls_list_size "$HLS_LIST_SIZE")
[ -n "$HLS_SEG_OPTS" ] && CMD+=(-hls_segment_options "$HLS_SEG_OPTS")
[ -n "$HLS_FLAGS_VAL" ] && CMD+=(-hls_flags "$HLS_FLAGS_VAL")
CMD+=(-y -fps_mode:v:0 passthrough "$PLAYLIST")

export RKMPP_RGA2_VERIFIED_LEGACY=1 RKMPP_VEPU2_VERIFIED_LEGACY=1
if [ "$TARGET_BV" -eq 440000 ]; then
    export rkmpp_rc_recovery_headroom=1
fi

SEEK_FLAG=0
[ -n "$PRE_SS" ] && SEEK_FLAG=1
log_decision "hardware" "qualified_h264_hls" "out=${OUT_W}x${OUT_H} gop=${GOP} seek=${SEEK_FLAG} audio=${AUDIO_SUMMARY}"
exec "$HARDWARE" "${CMD[@]}"
