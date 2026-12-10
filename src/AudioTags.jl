module AudioTags

using Base64

export AudioTag, AudioPicture, AudioFileEntry, read_tags, write_tags, scan_tags

struct AudioPicture
    picture_type::UInt32
    mime_type::String
    description::String
    width::UInt32
    height::UInt32
    color_depth::UInt32
    colors::UInt32
    data::Vector{UInt8}
end

Base.@kwdef mutable struct AudioTag
    title::Union{String, Nothing} = nothing
    artist::Union{String, Nothing} = nothing
    album::Union{String, Nothing} = nothing
    albumartist::Union{String, Nothing} = nothing
    year::Union{String, Nothing} = nothing
    track::Union{Int, Nothing} = nothing
    track_total::Union{Int, Nothing} = nothing
    disc::Union{Int, Nothing} = nothing
    disc_total::Union{Int, Nothing} = nothing
    genre::Union{String, Nothing} = nothing
    duration::Float64 = 0.0
    bitrate::Float64 = 0.0
    samplerate::Int = 0
    channels::Int = 0
    pictures::Vector{AudioPicture} = AudioPicture[]
    extra::Dict{String, Vector{String}} = Dict{String, Vector{String}}()
end

abstract type AbstractAudioParser end
struct FLACParser <: AbstractAudioParser end
struct OggParser <: AbstractAudioParser end

# ==============================================================================
# Shared Helpers (FLAC, Ogg Vorbis, Opus)
# ==============================================================================

function parse_flac_picture(io::IO)::AudioPicture
    picture_type = ntoh(read(io, UInt32))
    mime_type = String(read(io, ntoh(read(io, UInt32))))
    description = String(read(io, ntoh(read(io, UInt32))))
    width = ntoh(read(io, UInt32))
    height = ntoh(read(io, UInt32))
    color_depth = ntoh(read(io, UInt32))
    colors = ntoh(read(io, UInt32))
    data = read(io, ntoh(read(io, UInt32)))

    return AudioPicture(picture_type, mime_type, description, width, height, color_depth, colors, data)
end

function parse_vorbis_comments!(tag::AudioTag, io::IO; load_pictures::Bool = true)
    vendor_len = ltoh(read(io, UInt32))
    skip(io, vendor_len)

    comment_count = ltoh(read(io, UInt32))
    for _ in 1:comment_count
        len = ltoh(read(io, UInt32))
        raw = String(read(io, len))
        parts = split(raw, '='; limit = 2)
        length(parts) == 2 || continue

        key = uppercase(strip(parts[1]))
        val = String(strip(parts[2]))

        if key == "METADATA_BLOCK_PICTURE"
            if load_pictures
                pic_bytes = base64decode(val)
                push!(tag.pictures, parse_flac_picture(IOBuffer(pic_bytes)))
            end
        else
            map_vorbis_field!(tag, key, val)
        end
    end
end

function map_vorbis_field!(tag::AudioTag, key::AbstractString, val::String)
    if key == "TITLE"
        tag.title = val
    elseif key == "ARTIST"
        tag.artist = val
    elseif key == "ALBUM"
        tag.album = val
    elseif key in ("ALBUMARTIST", "ALBUM ARTIST")
        tag.albumartist = val
    elseif key in ("DATE", "YEAR")
        tag.year = val
    elseif key == "GENRE"
        tag.genre = val
    elseif key == "TRACKNUMBER"
        tag.track, total = parse_slash_int(val)
        !isnothing(total) && (tag.track_total = total)
    elseif key in ("TRACKTOTAL", "TOTALTRACKS")
        tag.track_total = tryparse(Int, val)
    elseif key == "DISCNUMBER"
        tag.disc, total = parse_slash_int(val)
        !isnothing(total) && (tag.disc_total = total)
    elseif key in ("DISCTOTAL", "TOTALDISCS")
        tag.disc_total = tryparse(Int, val)
    else
        push!(get!(tag.extra, key, String[]), val)
    end
end

function parse_slash_int(s::AbstractString)
    parts = split(s, '/'; limit = 2)
    num = tryparse(Int, strip(parts[1]))
    total = length(parts) == 2 ? tryparse(Int, strip(parts[2])) : nothing
    return num, total
end

# ==============================================================================
# FLAC Parser
# ==============================================================================

function read_u24_be(io::IO)::UInt32
    b1, b2, b3 = read(io, UInt8), read(io, UInt8), read(io, UInt8)
    return (UInt32(b1) << 16) | (UInt32(b2) << 8) | UInt32(b3)
end

function parse_tags(::FLACParser, io::IO; load_pictures::Bool = true)::AudioTag
    seekstart(io)
    read(io, 4) == b"fLaC" || error("Not a valid FLAC stream")

    tag = AudioTag()
    is_last_block = false

    while !is_last_block && !eof(io)
        header_byte = read(io, UInt8)
        is_last_block = (header_byte & 0x80) != 0
        block_type = header_byte & 0x7f
        block_size = read_u24_be(io)
        block_end = position(io) + block_size

        if block_type == 0x00
            skip(io, 10)
            packed = ntoh(read(io, UInt64))
            tag.samplerate = Int((packed >> 44) & 0x000fffff)
            tag.channels = Int(((packed >> 41) & 0x07) + 1)
            total_samples = packed & 0x0000000fffffffff
            tag.samplerate > 0 && (tag.duration = total_samples / tag.samplerate)
        elseif block_type == 0x04
            parse_vorbis_comments!(tag, io; load_pictures = load_pictures)
        elseif block_type == 0x06 && load_pictures
            push!(tag.pictures, parse_flac_picture(io))
        end

        seek(io, block_end)
    end

    if tag.duration > 0
        tag.bitrate = ((filesize(io) - position(io)) * 8.0) / tag.duration / 1000.0
    end
    return tag
end

# ==============================================================================
# Ogg Vorbis & Opus Parser
# ==============================================================================

function parse_tags(::OggParser, io::IO; load_pictures::Bool = true)::AudioTag
    seekstart(io)
    tag = AudioTag()

    # Extract the first 2 complete Ogg packets (1: ID Header, 2: Comment Header)
    packets, first_stream_serial = read_ogg_packets(io, 2)
    length(packets) < 2 && error("Incomplete Ogg header packets")

    id_pkt, comment_pkt = packets[1], packets[2]
    pre_skip = UInt16(0)
    is_opus = false

    if length(id_pkt) >= 7 && id_pkt[1:7] == b"\x01vorbis"
        # Vorbis Identification Header
        p_io = IOBuffer(id_pkt)
        skip(p_io, 7) # "\x01vorbis"
        skip(p_io, 4) # vorbis_version
        tag.channels = Int(read(p_io, UInt8))
        tag.samplerate = Int(ltoh(read(p_io, UInt32)))
        skip(p_io, 4) # bitrate_maximum
        nominal_br = ltoh(read(p_io, Int32))
        nominal_br > 0 && (tag.bitrate = nominal_br / 1000.0)

        # Vorbis Comment Header starts with "\x03vorbis"
        c_io = IOBuffer(comment_pkt)
        read(c_io, 7) == b"\x03vorbis" || error("Invalid Vorbis comment packet")
        parse_vorbis_comments!(tag, c_io; load_pictures = load_pictures)

    elseif length(id_pkt) >= 8 && id_pkt[1:8] == b"OpusHead"
        # Opus Identification Header (RFC 7845)
        is_opus = true
        p_io = IOBuffer(id_pkt)
        skip(p_io, 8) # "OpusHead"
        skip(p_io, 1) # version
        tag.channels = Int(read(p_io, UInt8))
        pre_skip = ltoh(read(p_io, UInt16))
        # Opus granules always run at 48,000 Hz regardless of input sample rate
        tag.samplerate = 48000

        # Opus Comment Header starts with "OpusTags"
        c_io = IOBuffer(comment_pkt)
        read(c_io, 8) == b"OpusTags" || error("Invalid OpusTags packet")
        parse_vorbis_comments!(tag, c_io; load_pictures = load_pictures)
    else
        error("Unsupported Ogg codec (expected Vorbis or Opus)")
    end

    # Scan backwards from EOF to find the final Ogg page granule position for exact duration
    last_granule = find_last_ogg_granule(io, first_stream_serial)
    if last_granule > 0 && tag.samplerate > 0
        total_samples = is_opus ? max(Int64(0), last_granule - Int64(pre_skip)) : last_granule
        tag.duration = total_samples / tag.samplerate
        if tag.duration > 0 && tag.bitrate == 0.0
            tag.bitrate = (filesize(io) * 8.0) / tag.duration / 1000.0
        end
    end

    return tag
end

# Reassemble `max_packets` logical packets across Ogg page boundaries
function read_ogg_packets(io::IO, max_packets::Int)
    packets = Vector{UInt8}[]
    current_buf = UInt8[]
    target_serial = nothing

    while length(packets) < max_packets && !eof(io)
        magic = read(io, 4)
        magic == b"OggS" || break

        version = read(io, UInt8)
        header_type = read(io, UInt8)
        granule = ltoh(read(io, Int64))
        serial = ltoh(read(io, UInt32))
        seq_no = ltoh(read(io, UInt32))
        checksum = ltoh(read(io, UInt32))
        num_segments = read(io, UInt8)
        lacing_table = read(io, num_segments)

        # Lock onto the first logical bitstream (ignores multiplexed video/subtitles)
        if isnothing(target_serial)
            target_serial = serial
        elseif serial != target_serial
            skip(io, sum(Int, lacing_table))
            continue
        end

        for seg_len in lacing_table
            append!(current_buf, read(io, seg_len))
            # A segment < 255 bytes marks the end of the current logical packet
            if seg_len < 0xff
                push!(packets, copy(current_buf))
                empty!(current_buf)
                length(packets) >= max_packets && break
            end
        end
    end

    return packets, something(target_serial, UInt32(0))
end

# Read the last 64 KB of the file to locate the final OggS page header
function find_last_ogg_granule(io::IO, target_serial::UInt32)::Int64
    fsize = filesize(io)
    search_start = max(0, fsize - 65536)
    seek(io, search_start)
    tail = read(io)

    # Search backwards for "OggS"
    for i in (length(tail) - 26):-1:1
        if tail[i] == 0x4f && tail[i+1] == 0x67 && tail[i+2] == 0x67 && tail[i+3] == 0x53
            p_io = IOBuffer(@view tail[i:end])
            skip(p_io, 6) # "OggS" + version + header_type
            granule = ltoh(read(p_io, Int64))
            serial = ltoh(read(p_io, UInt32))
            if serial == target_serial && granule >= 0
                return granule
            end
        end
    end
    return Int64(0)
end

# ==============================================================================
# Entry Point
# ==============================================================================

include("mp3.jl")
include("mp4.jl")
include("mp4_ilst.jl")
include("wav_aiff.jl")
include("show.jl")

# Helper that works for both IOStream (files) and IOBuffer (in-memory tests)
function stream_size(io::IO)::Int64
    cur = position(io)
    seekend(io)
    sz = Int64(position(io))
    seek(io, cur)
    return sz
end

# 1. Core method for any IO stream (IOStream, IOBuffer, etc.)
function read_tags(io::IO; load_pictures::Bool = true)::AudioTag
    seekstart(io)
    header = read(io, 12)
    seekstart(io)
    length(header) < 4 && error("Stream too small")

    if header[1:4] == b"fLaC"
        return parse_tags(FLACParser(), io; load_pictures = load_pictures)
    elseif header[1:4] == b"OggS"
        return parse_tags(OggParser(), io; load_pictures = load_pictures)
    elseif header[1:3] == b"ID3" || (header[1] == 0xff && (header[2] & 0xe0) == 0xe0)
        return parse_tags(MP3Parser(), io; load_pictures = load_pictures)
    elseif length(header) >= 8 && header[5:8] == b"ftyp"
        return parse_tags(MP4Parser(), io; load_pictures = load_pictures)
    elseif length(header) >= 12 && header[1:4] == b"RIFF" && header[9:12] == b"WAVE"
        return parse_tags(WAVParser(), io; load_pictures = load_pictures)
    elseif length(header) >= 12 && header[1:4] == b"FORM" && header[9:12] in (b"AIFF", b"AIFC")
        return parse_tags(AIFFParser(), io; load_pictures = load_pictures)
    else
        error("Unsupported format")
    end
end

# 2. Convenience method for file paths (String, SubString, etc.)
function read_tags(filepath::AbstractString; load_pictures::Bool = true)::AudioTag
    open(filepath, "r") do io
        return read_tags(io; load_pictures = load_pictures)
    end
end

include("scanner.jl")
include("flac_write.jl")
include("ogg_write.jl")
include("mp3_write.jl")
include("mp4_write.jl")
include("wav_aiff_write.jl")

function write_tags(filepath::AbstractString, tag::AudioTag;
                    preserve_pictures::Bool = true,
                    default_padding::Int = 4096)
    header = open(filepath, "r") do io
        read(io, 12)
    end

    if length(header) >= 4 && header[1:4] == b"fLaC"
        return write_flac_tags(filepath, tag; preserve_pictures = preserve_pictures, default_padding = default_padding)
    elseif length(header) >= 4 && header[1:4] == b"OggS"
        return write_ogg_tags(filepath, tag; preserve_pictures = preserve_pictures)
    elseif length(header) >= 3 && (header[1:3] == b"ID3" || (header[1] == 0xff && (header[2] & 0xe0) == 0xe0))
        return write_mp3_tags(filepath, tag; preserve_pictures = preserve_pictures, default_padding = default_padding)
    elseif length(header) >= 8 && header[5:8] == b"ftyp"
        return write_mp4_tags(filepath, tag; preserve_pictures = preserve_pictures, default_padding = min(default_padding, 1024))
    elseif length(header) >= 12 && header[1:4] == b"RIFF" && header[9:12] == b"WAVE"
        return write_wav_tags(filepath, tag; preserve_pictures = preserve_pictures)
    elseif length(header) >= 12 && header[1:4] == b"FORM" && header[9:12] in (b"AIFF", b"AIFC")
        return write_aiff_tags(filepath, tag; preserve_pictures = preserve_pictures)
    else
        error("Tag writing is not yet supported for this format")
    end
end
end # module
