# src/mp3.jl

struct MP3Parser <: AbstractAudioParser end

# MPEG bitrate lookup tables (kbps) for [version_idx, layer_idx, bitrate_idx]
# version_idx: 1 = MPEG 1, 2 = MPEG 2 / 2.5
# layer_idx:   1 = Layer I, 2 = Layer II, 3 = Layer III
const MPEG_BITRATES = Dict{Tuple{Int, Int}, Vector{Int}}(
    (1, 1) => Int[0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
    (1, 2) => Int[0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
    (1, 3) => Int[0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],
    (2, 1) => Int[0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
    (2, 2) => Int[0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
    (2, 3) => Int[0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
)

const MPEG_SAMPLERATES = Dict{Int, Vector{Int}}(
    0 => Int[11025, 12000, 8000],  # MPEG 2.5
    2 => Int[22050, 24000, 16000], # MPEG 2
    3 => Int[44100, 48000, 32000]  # MPEG 1
)

function read_synchsafe_u32(io::IO)::UInt32
    b = read(io, 4)
    length(b) < 4 && return UInt32(0)
    return (UInt32(b[1] & 0x7f) << 21) |
           (UInt32(b[2] & 0x7f) << 14) |
           (UInt32(b[3] & 0x7f) << 7)  |
            UInt32(b[4] & 0x7f)
end

function unsynch_bytes(bytes::Vector{UInt8})::Vector{UInt8}
    out = UInt8[]
    sizehint!(out, length(bytes))
    i = 1
    while i <= length(bytes)
        push!(out, bytes[i])
        if bytes[i] == 0xff && i < length(bytes) && bytes[i + 1] == 0x00
            i += 2
        else
            i += 1
        end
    end
    return out
end


# Find index of NUL terminator respecting 1-byte vs 2-byte UTF-16 width
function find_nul_terminator(encoding::UInt8, bytes::AbstractVector{UInt8}, start_idx::Int)::Int
    if encoding in (0x01, 0x02)
        i = start_idx
        while i + 1 <= length(bytes)
            if bytes[i] == 0x00 && bytes[i + 1] == 0x00
                return i
            end
            i += 2
        end
        return length(bytes) + 1
    else
        idx = findnext(==(0x00), bytes, start_idx)
        return isnothing(idx) ? length(bytes) + 1 : idx
    end
end

function parse_tags(::MP3Parser, io::IO; load_pictures::Bool = true)::AudioTag
    seekstart(io)
    tag = AudioTag()
    audio_start = 0

    # 1. Parse ID3v2 header if present at start of file
    if filesize(io) >= 10 && read(io, 3) == b"ID3"
        ver_major = read(io, UInt8)
        ver_minor = read(io, UInt8)
        flags = read(io, UInt8)
        tag_size = read_synchsafe_u32(io)
        audio_start = 10 + Int(tag_size)

        if ver_major in (2, 3, 4) && audio_start <= filesize(io)
            raw_tag = read(io, tag_size)
            # Global unsynchronization applies to whole tag in v2.2/v2.3
            if (flags & 0x80) != 0 && ver_major < 4
                raw_tag = unsynch_bytes(raw_tag)
            end
            parse_id3v2_frames!(tag, IOBuffer(raw_tag), ver_major, flags; load_pictures = load_pictures)
        end
    end

    # 2. Scan MPEG audio frames from `audio_start` for bitrate, samplerate, and duration
    seek(io, audio_start)
    parse_mpeg_audio_info!(tag, io, audio_start)

    return tag
end

function parse_id3v2_frames!(tag::AudioTag, io::IO, ver_major::UInt8, tag_flags::UInt8; load_pictures::Bool = true)
    # Skip ID3v2.3 / v2.4 extended header if present
    if ver_major >= 3 && (tag_flags & 0x40) != 0 && bytesavailable(io) >= 4
        ext_size = ver_major == 4 ? read_synchsafe_u32(io) : ntoh(read(io, UInt32))
        skip_bytes = ver_major == 4 ? max(0, Int(ext_size) - 4) : Int(ext_size)
        skip(io, min(skip_bytes, bytesavailable(io)))
    end

    hdr_size = ver_major == 2 ? 6 : 10

    while bytesavailable(io) >= hdr_size
        frame_id = String(read(io, ver_major == 2 ? 3 : 4))
        # Padding reached (NUL bytes)
        all(==('\0'), frame_id) && break

        frame_size = if ver_major == 2
            b = read(io, 3)
            (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
        elseif ver_major == 3
            ntoh(read(io, UInt32))
        else
            read_synchsafe_u32(io)
        end

        frame_flags = ver_major >= 3 ? ntoh(read(io, UInt16)) : UInt16(0)
        (frame_size == 0 || frame_size > bytesavailable(io)) && break

        payload = read(io, frame_size)

        # ID3v2.4 per-frame unsynchronization (bit 1 of lower flag byte)
        if ver_major == 4 && (frame_flags & 0x0002) != 0
            payload = unsynch_bytes(payload)
        end

        if startswith(frame_id, 'T') && frame_id != "TXXX" && frame_id != "TXX"
            isempty(payload) && continue
            text = decode_id3_text(payload[1], @view payload[2:end])
            map_id3_frame!(tag, frame_id, text)
        elseif frame_id in ("TXXX", "TXX") && length(payload) >= 2
            enc = payload[1]
            nul_pos = find_nul_terminator(enc, payload, 2)
            step = enc in (0x01, 0x02) ? 2 : 1
            desc = uppercase(decode_id3_text(enc, @view payload[2:(nul_pos - 1)]))
            val_start = nul_pos + step
            val = val_start <= length(payload) ? decode_id3_text(enc, @view payload[val_start:end]) : ""
            if desc == "ALBUMARTIST" || desc == "ALBUM ARTIST"
                tag.albumartist = val
            elseif !isempty(desc)
                push!(get!(tag.extra, desc, String[]), val)
            end
        elseif frame_id in ("APIC", "PIC") && load_pictures && length(payload) >= 4
            pic = parse_id3_picture(frame_id, payload)
            !isnothing(pic) && push!(tag.pictures, pic)
        end
    end
end

function map_id3_frame!(tag::AudioTag, id::String, val::String)
    val = strip(val)
    isempty(val) && return

    if id in ("TIT2", "TT2")
        tag.title = val
    elseif id in ("TPE1", "TP1")
        tag.artist = val
    elseif id in ("TALB", "TAL")
        tag.album = val
    elseif id in ("TPE2", "TP2")
        tag.albumartist = val
    elseif id in ("TDRC", "TYER", "TYE", "TDOR")
        tag.year = first(split(val, 'T')) # Strip ISO timestamp suffix if present
    elseif id in ("TCON", "TCO")
        # Strip numeric ID3v1 prefix like "(17)Rock" -> "Rock"
        tag.genre = replace(val, r"^\(\d+\)" => "")
    elseif id in ("TRCK", "TRK")
        tag.track, total = parse_slash_int(val)
        !isnothing(total) && (tag.track_total = total)
    elseif id in ("TPOS", "TPA")
        tag.disc, total = parse_slash_int(val)
        !isnothing(total) && (tag.disc_total = total)
    else
        push!(get!(tag.extra, id, String[]), val)
    end
end

function parse_id3_picture(frame_id::String, payload::Vector{UInt8})::Union{AudioPicture, Nothing}
    enc = payload[1]
    pos = 2

    if frame_id == "PIC" # ID3v2.2 uses 3-char format ("JPG", "PNG")
        length(payload) < 6 && return nothing
        fmt = uppercase(String(payload[2:4]))
        mime = fmt == "PNG" ? "image/png" : fmt == "JPG" ? "image/jpeg" : "image/" * lowercase(fmt)
        pos = 5
    else # "APIC" uses NUL-terminated ASCII MIME string
        nul_pos = findnext(==(0x00), payload, pos)
        isnothing(nul_pos) && return nothing
        mime = String(payload[pos:(nul_pos - 1)])
        pos = nul_pos + 1
    end

    pos > length(payload) && return nothing
    pic_type = UInt32(payload[pos])
    pos += 1

    desc_end = find_nul_terminator(enc, payload, pos)
    step = enc in (0x01, 0x02) ? 2 : 1
    desc = decode_id3_text(enc, @view payload[pos:(desc_end - 1)])
    data_start = desc_end + step
    data_start > length(payload) && return nothing

    return AudioPicture(pic_type, mime, desc, UInt32(0), UInt32(0), UInt32(0), UInt32(0), payload[data_start:end])
end

function parse_mpeg_audio_info!(tag::AudioTag, io::IO, audio_start::Int)
    # Scan up to 64 KB for the first valid 11-bit MPEG frame sync (0xFFE0)
    buf = read(io, 65536)
    length(buf) < 4 && return

    for i in 1:(length(buf) - 3)
        if buf[i] == 0xff && (buf[i + 1] & 0xe0) == 0xe0
            b2, b3, b4 = buf[i + 1], buf[i + 2], buf[i + 3]

            ver_bits   = (b2 >> 3) & 0x03 # 0=2.5, 1=reserved, 2=2, 3=1
            layer_bits = (b2 >> 1) & 0x03 # 0=reserved, 1=III, 2=II, 3=I
            br_idx     = (b3 >> 4) & 0x0f
            sr_idx     = (b3 >> 2) & 0x03
            padding    = (b3 >> 1) & 0x01
            chan_mode  = (b4 >> 6) & 0x03 # 3 = Mono, 0/1/2 = Stereo/Joint/Dual

            (ver_bits == 1 || layer_bits == 0 || br_idx == 0 || br_idx == 15 || sr_idx == 3) && continue

            ver_key = ver_bits == 3 ? 1 : 2
            layer_key = 4 - layer_bits # Map 3->1 (Layer I), 2->2 (Layer II), 1->3 (Layer III)

            bitrate_kbps = MPEG_BITRATES[(ver_key, layer_key)][br_idx + 1]
            samplerate = MPEG_SAMPLERATES[ver_bits][sr_idx + 1]
            channels = chan_mode == 3 ? 1 : 2
            samples_per_frame = layer_key == 1 ? 384 : (ver_key == 1 || layer_key == 2 ? 1152 : 576)

            tag.samplerate = samplerate
            tag.channels = channels
            tag.bitrate = Float64(bitrate_kbps)

            # Check for Xing / Info VBR header inside this first frame
            side_info_size = ver_key == 1 ? (channels == 1 ? 17 : 32) : (channels == 1 ? 9 : 17)
            xing_offset = i + 4 + side_info_size

            vbr_frames = nothing
            if xing_offset + 11 <= length(buf)
                hdr = buf[xing_offset:(xing_offset + 3)]
                if hdr == b"Xing" || hdr == b"Info"
                    xing_flags = (UInt32(buf[xing_offset + 4]) << 24) |
                                 (UInt32(buf[xing_offset + 5]) << 16) |
                                 (UInt32(buf[xing_offset + 6]) << 8)  |
                                  UInt32(buf[xing_offset + 7])
                    if (xing_flags & 0x01) != 0 # Frames field present
                        vbr_frames = (UInt32(buf[xing_offset + 8])  << 24) |
                                     (UInt32(buf[xing_offset + 9])  << 16) |
                                     (UInt32(buf[xing_offset + 10]) << 8)  |
                                      UInt32(buf[xing_offset + 11])
                    end
                end
            end

            # Check for Fraunhofer VBRI header (always at fixed offset +36 from frame start)
            vbri_offset = i + 36
            if isnothing(vbr_frames) && vbri_offset + 17 <= length(buf) && buf[vbri_offset:(vbri_offset + 3)] == b"VBRI"
                vbr_frames = (UInt32(buf[vbri_offset + 14]) << 24) |
                             (UInt32(buf[vbri_offset + 15]) << 16) |
                             (UInt32(buf[vbri_offset + 16]) << 8)  |
                              UInt32(buf[vbri_offset + 17])
            end

            audio_bytes = max(0, filesize(io) - (audio_start + i - 1))
            if !isnothing(vbr_frames) && vbr_frames > 0
                tag.duration = (Float64(vbr_frames) * samples_per_frame) / samplerate
                tag.duration > 0 && (tag.bitrate = (audio_bytes * 8.0) / tag.duration / 1000.0)
            elseif bitrate_kbps > 0
                tag.duration = (audio_bytes * 8.0) / (bitrate_kbps * 1000.0)
            end
            return
        end
    end
end


# Helper to strip trailing NULs (0x00 or 0x0000) from byte/UInt16 arrays
function trim_nul(arr::AbstractVector{T}) where {T<:Unsigned}
    last_idx = findlast(!iszero, arr)
    return isnothing(last_idx) ? @view(arr[1:0]) : @view(arr[1:last_idx])
end

function decode_id3_text(encoding::UInt8, bytes::AbstractVector{UInt8})::String
    isempty(bytes) && return ""
    if encoding == 0x00 # ISO-8859-1 (Latin-1)
        clean = trim_nul(bytes)
        return String([Char(b) for b in clean])
    elseif encoding == 0x03 # UTF-8
        clean = trim_nul(bytes)
        return String(Vector{UInt8}(clean))
    elseif encoding == 0x01 # UTF-16 with BOM
        length(bytes) < 2 && return ""
        even_len = length(bytes) - (length(bytes) % 2)
        u16 = collect(reinterpret(UInt16, Vector{UInt8}(bytes[1:even_len])))
        isempty(u16) && return ""
        if u16[1] == 0xfffe # Big-endian BOM on little-endian CPU
            u16 .= bswap.(u16)
            popfirst!(u16)
        elseif u16[1] == 0xfeff # Little-endian BOM
            popfirst!(u16)
        end
        clean_u16 = trim_nul(u16)
        return transcode(String, Vector{UInt16}(clean_u16))
    elseif encoding == 0x02 # UTF-16BE without BOM
        even_len = length(bytes) - (length(bytes) % 2)
        u16 = collect(reinterpret(UInt16, Vector{UInt8}(bytes[1:even_len])))
        if ENDIAN_BOM == 0x04030201 # Host is little-endian
            u16 .= bswap.(u16)
        end
        clean_u16 = trim_nul(u16)
        return transcode(String, Vector{UInt16}(clean_u16))
    end
    return ""
end
