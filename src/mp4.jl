# src/mp4.jl

struct MP4Parser <: AbstractAudioParser end

# Read an MP4 atom header: returns (atom_type::Vector{UInt8}, payload_start::Int64, atom_end::Int64)
function read_atom_header(io::IO, limit::Int64)
    position(io) + 8 > limit && return nothing
    size32 = ntoh(read(io, UInt32))
    atom_type = read(io, 4)

    atom_size = if size32 == 1 # 64-bit extended size
        position(io) + 8 > limit && return nothing
        Int64(ntoh(read(io, UInt64)))
    elseif size32 == 0 # Atom extends to EOF
        limit - (position(io) - 8)
    else
        Int64(size32)
    end

    atom_start = size32 == 1 ? position(io) - 16 : position(io) - 8
    atom_end = atom_start + atom_size
    (atom_end > limit || atom_end < position(io)) && return nothing

    return atom_type, position(io), atom_end
end

function parse_tags(::MP4Parser, io::IO; load_pictures::Bool = true)::AudioTag
    seekstart(io)
    tag = AudioTag()
    fsize = Int64(filesize(io))
    mdat_bytes = Int64(0)

    while position(io) + 8 <= fsize && !eof(io)
        hdr = read_atom_header(io, fsize)
        isnothing(hdr) && break
        atom_type, payload_start, atom_end = hdr

        if atom_type == b"moov"
            parse_mp4_moov!(tag, io, atom_end; load_pictures = load_pictures)
        elseif atom_type == b"mdat"
            mdat_bytes += (atom_end - payload_start)
        end

        seek(io, atom_end)
    end

    # Compute average bitrate from mdat audio payload if explicit bitrate wasn't found in esds/alac
    if tag.bitrate == 0.0 && tag.duration > 0.0 && mdat_bytes > 0
        tag.bitrate = (mdat_bytes * 8.0) / tag.duration / 1000.0
    end

    return tag
end

function parse_mp4_moov!(tag::AudioTag, io::IO, limit::Int64; load_pictures::Bool = true)
    while position(io) + 8 <= limit
        hdr = read_atom_header(io, limit)
        isnothing(hdr) && break
        atom_type, _, atom_end = hdr

        if atom_type == b"mvhd"
            parse_mp4_mvhd!(tag, io)
        elseif atom_type == b"trak"
            parse_mp4_trak!(tag, io, atom_end)
        elseif atom_type == b"udta"
            parse_mp4_udta!(tag, io, atom_end; load_pictures = load_pictures)
        end

        seek(io, atom_end)
    end
end

function parse_mp4_mvhd!(tag::AudioTag, io::IO)
    version = read(io, UInt8)
    skip(io, 3) # flags
    if version == 1
        skip(io, 16) # creation + modification time (64-bit each)
        timescale = ntoh(read(io, UInt32))
        duration = ntoh(read(io, UInt64))
    else
        skip(io, 8)  # creation + modification time (32-bit each)
        timescale = ntoh(read(io, UInt32))
        duration = UInt64(ntoh(read(io, UInt32)))
    end
    if timescale > 0 && duration > 0
        tag.duration = Float64(duration) / Float64(timescale)
    end
end

# Walk trak -> mdia -> minf -> stbl -> stsd to inspect AAC (mp4a) and ALAC (alac) sample entries
function parse_mp4_trak!(tag::AudioTag, io::IO, limit::Int64)
    while position(io) + 8 <= limit
        hdr = read_atom_header(io, limit)
        isnothing(hdr) && break
        atom_type, _, atom_end = hdr

        if atom_type in (b"mdia", b"minf", b"stbl")
            parse_mp4_trak!(tag, io, atom_end)
        elseif atom_type == b"mdhd" && tag.duration == 0.0
            parse_mp4_mvhd!(tag, io) # mdhd shares identical version/timescale/duration offsets
        elseif atom_type == b"stsd"
            parse_mp4_stsd!(tag, io, atom_end)
        end

        seek(io, atom_end)
    end
end

function parse_mp4_stsd!(tag::AudioTag, io::IO, limit::Int64)
    skip(io, 4) # version + flags
    entry_count = ntoh(read(io, UInt32))
    entry_count < 1 && return

    hdr = read_atom_header(io, limit)
    isnothing(hdr) && return
    codec, _, atom_end = hdr

    # Standard AudioSampleEntry header (28 bytes after atom header)
    position(io) + 28 > atom_end && return
    skip(io, 6)  # reserved
    skip(io, 2)  # data_reference_index
    skip(io, 8)  # reserved
    channels = Int(ntoh(read(io, UInt16)))
    skip(io, 2)  # sample_size (bits)
    skip(io, 4)  # pre_defined + reserved
    sr_fixed = ntoh(read(io, UInt32)) # 16.16 fixed-point sample rate
    samplerate = Int(sr_fixed >> 16)

    tag.channels = channels
    tag.samplerate = samplerate

    # Parse codec-specific sub-atoms (esds for AAC, alac for Apple Lossless)
    while position(io) + 8 <= atom_end
        sub = read_atom_header(io, atom_end)
        isnothing(sub) && break
        sub_type, sub_start, sub_end = sub

        if sub_type == b"alac" && (sub_end - sub_start) >= 28
            # ALACSpecificConfig (starts after 4-byte version/flags):
            # bytes 10: channels, bytes 21..24: avgBitRate (UInt32), bytes 25..28: sampleRate (UInt32)
            skip(io, 4) # version + flags
            skip(io, 9) # frameLength(4), compatibleVersion(1), bitDepth(1), pb(1), mb(1), kb(1)
            alac_channels = Int(read(io, UInt8))
            skip(io, 6) # maxRun(2), maxFrameBytes(4)
            avg_bitrate = ntoh(read(io, UInt32))
            alac_sr = Int(ntoh(read(io, UInt32)))
            alac_channels > 0 && (tag.channels = alac_channels)
            alac_sr > 0 && (tag.samplerate = alac_sr)
            avg_bitrate > 0 && (tag.bitrate = avg_bitrate / 1000.0)
        elseif sub_type == b"esds"
            parse_mp4_esds!(tag, io, sub_end)
        end

        seek(io, sub_end)
    end
end

# Extract average bitrate from AAC ESDS DecoderConfigDescriptor (tag 0x04)
function parse_mp4_esds!(tag::AudioTag, io::IO, limit::Int64)
    buf = read(io, limit - position(io))
    # Locate DecoderConfigDescriptor tag 0x04 followed by expandable size and objectTypeIndication (0x40 = AAC)
    for i in 1:(length(buf) - 13)
        if buf[i] == 0x04
            # Skip variable-length descriptor size bytes (up to 4 bytes with high bit 0x80)
            p = i + 1
            while p <= length(buf) && (buf[p] & 0x80) != 0
                p += 1
            end
            p += 1 # advance past final size byte
            if p + 12 <= length(buf) && buf[p] == 0x40 # Audio ISO/IEC 14496-3 (AAC)
                # objectType(1) + streamType(1) + bufferSizeDB(3) + maxBitrate(4) + avgBitrate(4)
                avg_br = (UInt32(buf[p + 9])  << 24) |
                         (UInt32(buf[p + 10]) << 16) |
                         (UInt32(buf[p + 11]) << 8)  |
                          UInt32(buf[p + 12])
                avg_br > 0 && (tag.bitrate = avg_br / 1000.0)
                return
            end
        end
    end
end
