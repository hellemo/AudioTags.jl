# src/wav_aiff.jl

struct WAVParser <: AbstractAudioParser end
struct AIFFParser <: AbstractAudioParser end

# ==============================================================================
# WAV (RIFF / WAVE) Parser — Little-Endian
# ==============================================================================

function parse_tags(::WAVParser, io::IO; load_pictures::Bool = true)::AudioTag
    seekstart(io)
    riff = read(io, 4)
    riff_size = ltoh(read(io, UInt32))
    wave = read(io, 4)
    (riff == b"RIFF" && wave == b"WAVE") || error("Not a valid WAV RIFF stream")

    tag = AudioTag()
    limit = min(stream_size(io), Int64(riff_size) + 8)
    byte_rate = UInt32(0)
    data_bytes = Int64(0)

    while position(io) + 8 <= limit && !eof(io)
        chunk_id = read(io, 4)
        chunk_size = ltoh(read(io, UInt32))
        chunk_start = position(io)
        chunk_end = min(limit, chunk_start + Int64(chunk_size))

        if chunk_id == b"fmt " && chunk_size >= 16
            audio_format = ltoh(read(io, UInt16)) # 1 = PCM, 3 = IEEE Float, etc.
            tag.channels = Int(ltoh(read(io, UInt16)))
            tag.samplerate = Int(ltoh(read(io, UInt32)))
            byte_rate = ltoh(read(io, UInt32))
            skip(io, 2) # block_align
            bits_per_sample = ltoh(read(io, UInt16))
            if byte_rate > 0
                tag.bitrate = (byte_rate * 8.0) / 1000.0
            elseif tag.samplerate > 0 && tag.channels > 0 && bits_per_sample > 0
                tag.bitrate = (tag.samplerate * tag.channels * bits_per_sample) / 1000.0
            end
        elseif chunk_id == b"data"
            data_bytes = Int64(chunk_size)
        elseif chunk_id == b"LIST" && chunk_size >= 4
            list_type = read(io, 4)
            if list_type == b"INFO"
                parse_riff_info!(tag, io, chunk_end)
            end
        elseif chunk_id in (b"id3 ", b"ID3 ") && chunk_size >= 10
            parse_embedded_id3!(tag, io, chunk_end; load_pictures = load_pictures)
        end

        # RIFF chunks are padded to an even byte boundary
        padded_end = chunk_start + Int64(chunk_size) + (chunk_size % 2)
        seek(io, min(limit, padded_end))
    end

    if byte_rate > 0 && data_bytes > 0
        tag.duration = Float64(data_bytes) / Float64(byte_rate)
    elseif tag.bitrate > 0 && data_bytes > 0
        tag.duration = (data_bytes * 8.0) / (tag.bitrate * 1000.0)
    end

    return tag
end

function parse_riff_info!(tag::AudioTag, io::IO, limit::Int64)
    while position(io) + 8 <= limit
        sub_id = read(io, 4)
        sub_size = ltoh(read(io, UInt32))
        sub_start = position(io)
        sub_end = min(limit, sub_start + Int64(sub_size))

        raw = read(io, sub_end - sub_start)
        val = String(Vector{UInt8}(trim_nul(raw)))
        val = strip(val)

        if !isempty(val)
            if sub_id == b"INAM"
                tag.title = val
            elseif sub_id == b"IART"
                tag.artist = val
            elseif sub_id == b"IPRD"
                tag.album = val
            elseif sub_id == b"ICRD"
                tag.year = val
            elseif sub_id == b"IGNR"
                tag.genre = val
            elseif sub_id == b"ITRK"
                tag.track, total = parse_slash_int(val)
                !isnothing(total) && (tag.track_total = total)
            else
                key = String(copy(sub_id))
                push!(get!(tag.extra, key, String[]), val)
            end
        end

        seek(io, min(limit, sub_start + Int64(sub_size) + (sub_size % 2)))
    end
end

# ==============================================================================
# AIFF / AIFC (FORM / AIFF) Parser — Big-Endian
# ==============================================================================

# Decode 80-bit IEEE 754 extended-precision float used for AIFF sample rates
function read_f80_be(io::IO)::Float64
    expon = ntoh(read(io, UInt16))
    hi = ntoh(read(io, UInt32))
    lo = ntoh(read(io, UInt32))
    (expon == 0 && hi == 0 && lo == 0) && return 0.0

    sign = (expon & 0x8000) != 0 ? -1.0 : 1.0
    exp_unbiased = Int(expon & 0x7fff) - 16383
    mantissa = (Float64(hi) * 4294967296.0 + Float64(lo)) / 9223372036854775808.0 # / 2^63
    return sign * ldexp(mantissa, exp_unbiased)
end

function parse_tags(::AIFFParser, io::IO; load_pictures::Bool = true)::AudioTag
    seekstart(io)
    form = read(io, 4)
    form_size = ntoh(read(io, UInt32))
    aiff_type = read(io, 4)
    (form == b"FORM" && aiff_type in (b"AIFF", b"AIFC")) || error("Not a valid AIFF stream")

    tag = AudioTag()
    limit = min(stream_size(io), Int64(form_size) + 8)
    num_sample_frames = UInt32(0)
    sample_size_bits = UInt16(0)

    while position(io) + 8 <= limit && !eof(io)
        chunk_id = read(io, 4)
        chunk_size = ntoh(read(io, UInt32))
        chunk_start = position(io)
        chunk_end = min(limit, chunk_start + Int64(chunk_size))

        if chunk_id == b"COMM" && chunk_size >= 18
            tag.channels = Int(ntoh(read(io, UInt16)))
            num_sample_frames = ntoh(read(io, UInt32))
            sample_size_bits = ntoh(read(io, UInt16))
            sr = read_f80_be(io)
            tag.samplerate = round(Int, sr)
        elseif chunk_id == b"NAME"
            tag.title = strip(String(Vector{UInt8}(trim_nul(read(io, chunk_end - chunk_start)))))
        elseif chunk_id == b"AUTH"
            tag.artist = strip(String(Vector{UInt8}(trim_nul(read(io, chunk_end - chunk_start)))))
        elseif chunk_id in (b"ID3 ", b"id3 ") && chunk_size >= 10
            parse_embedded_id3!(tag, io, chunk_end; load_pictures = load_pictures)
        end

        # IFF chunks are also padded to an even byte boundary
        padded_end = chunk_start + Int64(chunk_size) + (chunk_size % 2)
        seek(io, min(limit, padded_end))
    end

    if tag.samplerate > 0 && num_sample_frames > 0
        tag.duration = Float64(num_sample_frames) / Float64(tag.samplerate)
    end
    if tag.samplerate > 0 && tag.channels > 0 && sample_size_bits > 0
        tag.bitrate = (tag.samplerate * tag.channels * Int(sample_size_bits)) / 1000.0
    end

    return tag
end

# Shared helper: parses an embedded ID3v2 tag inside a WAV or AIFF chunk
function parse_embedded_id3!(tag::AudioTag, io::IO, limit::Int64; load_pictures::Bool = true)
    read(io, 3) == b"ID3" || return
    ver_major = read(io, UInt8)
    _ver_minor = read(io, UInt8)
    flags = read(io, UInt8)
    tag_size = read_synchsafe_u32(io)

    avail = min(Int64(tag_size), limit - position(io))
    avail <= 0 && return
    raw_tag = read(io, avail)
    if (flags & 0x80) != 0 && ver_major < 4
        raw_tag = unsynch_bytes(raw_tag)
    end
    parse_id3v2_frames!(tag, IOBuffer(raw_tag), ver_major, flags; load_pictures = load_pictures)
end
