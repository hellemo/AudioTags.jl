# src/mp3_write.jl

function encode_synchsafe_u32(val::UInt32)::Vector{UInt8}
    val <= 0x0fffffff || error("ID3v2 frame/tag size exceeds 256 MB synchsafe limit ($val bytes)")
    return UInt8[
        (val >> 21) & 0x7f,
        (val >> 14) & 0x7f,
        (val >> 7)  & 0x7f,
         val        & 0x7f
    ]
end

# Build a single ID3v2.4 frame (10-byte header with synchsafe size + payload)
function make_id3v24_frame(id::String, payload::Vector{UInt8})::Vector{UInt8}
    ncodeunits(id) == 4 || error("ID3v2.4 frame ID must be 4 ASCII characters: $id")
    io = IOBuffer()
    write(io, id)
    write(io, encode_synchsafe_u32(UInt32(length(payload))))
    write(io, UInt16(0)) # flags = 0
    write(io, payload)
    return take!(io)
end

# Text frame with UTF-8 encoding byte (0x03)
function make_id3v24_text_frame(id::String, text::AbstractString)::Vector{UInt8}
    payload = vcat(UInt8[0x03], Vector{UInt8}(codeunits(String(text))))
    return make_id3v24_frame(id, payload)
end

# User-defined text frame (TXXX) with UTF-8 encoding (0x03), NUL-separated desc & value
function make_id3v24_txxx_frame(desc::AbstractString, val::AbstractString)::Vector{UInt8}
    payload = vcat(
        UInt8[0x03],
        Vector{UInt8}(codeunits(String(desc))),
        UInt8[0x00],
        Vector{UInt8}(codeunits(String(val)))
    )
    return make_id3v24_frame("TXXX", payload)
end

# Attached picture frame (APIC) with UTF-8 description (0x03)
function make_id3v24_apic_frame(pic::AudioPicture)::Vector{UInt8}
    mime = isempty(pic.mime_type) ? "image/jpeg" : pic.mime_type
    pic_type = UInt8(min(pic.picture_type, 0xff))
    payload = vcat(
        UInt8[0x03],                                      # UTF-8 text encoding
        Vector{UInt8}(codeunits(mime)), UInt8[0x00],      # NUL-terminated ASCII MIME type
        UInt8[pic_type],                                  # Picture type byte (3 = Front Cover)
        Vector{UInt8}(codeunits(pic.description)), UInt8[0x00], # NUL-terminated UTF-8 description
        pic.data                                          # Raw image bytes
    )
    return make_id3v24_frame("APIC", payload)
end

# Serialize all AudioTag fields, extra tags, and pictures into concatenated ID3v2.4 frames
function serialize_id3v24_frames(tag::AudioTag; preserve_pictures::Bool = true)::Vector{UInt8}
    io = IOBuffer()

    !isnothing(tag.title)       && write(io, make_id3v24_text_frame("TIT2", tag.title))
    !isnothing(tag.artist)      && write(io, make_id3v24_text_frame("TPE1", tag.artist))
    !isnothing(tag.album)       && write(io, make_id3v24_text_frame("TALB", tag.album))
    !isnothing(tag.albumartist) && write(io, make_id3v24_text_frame("TPE2", tag.albumartist))
    !isnothing(tag.year)        && write(io, make_id3v24_text_frame("TDRC", tag.year))
    !isnothing(tag.genre)       && write(io, make_id3v24_text_frame("TCON", tag.genre))

    if !isnothing(tag.track)
        trk = isnothing(tag.track_total) ? string(tag.track) : "$(tag.track)/$(tag.track_total)"
        write(io, make_id3v24_text_frame("TRCK", trk))
    end

    if !isnothing(tag.disc)
        dsc = isnothing(tag.disc_total) ? string(tag.disc) : "$(tag.disc)/$(tag.disc_total)"
        write(io, make_id3v24_text_frame("TPOS", dsc))
    end

    # Write custom/extra tags: 4-char T*** frames directly, others as TXXX
    standard_frames = Set([
        "TIT2", "TT2", "TPE1", "TP1", "TALB", "TAL", "TPE2", "TP2",
        "TDRC", "TYER", "TYE", "TDOR", "TCON", "TCO", "TRCK", "TRK",
        "TPOS", "TPA", "TXXX", "TXX"
    ])
    for (k, vals) in tag.extra
        uk = uppercase(strip(k))
        uk in standard_frames && continue
        for v in vals
            if length(uk) == 4 && startswith(uk, 'T') && all(isascii, uk)
                write(io, make_id3v24_text_frame(uk, v))
            else
                write(io, make_id3v24_txxx_frame(uk, v))
            end
        end
    end

    if preserve_pictures
        for pic in tag.pictures
            write(io, make_id3v24_apic_frame(pic))
        end
    end

    return take!(io)
end

"""
    write_mp3_tags(filepath::AbstractString, tag::AudioTag;
                   preserve_pictures::Bool = true,
                   default_padding::Int = 2048)

Write `tag` metadata and cover art as an ID3v2.4 header on an MP3 file.
Updates in-place if the new tag fits inside an existing ID3v2 header; otherwise
safely rewrites via a temporary file.
"""
function write_mp3_tags(filepath::AbstractString, tag::AudioTag;
                        preserve_pictures::Bool = true,
                        default_padding::Int = 2048)
    # 1. Inspect existing ID3v2 header size (if any) to find where MPEG audio frames begin
    old_audio_offset = Int64(0)
    open(filepath, "r") do io
        if filesize(io) >= 10 && read(io, 3) == b"ID3"
            _ver_major = read(io, UInt8)
            _ver_minor = read(io, UInt8)
            flags = read(io, UInt8)
            tag_size = Int64(read_synchsafe_u32(io))
            has_footer = (flags & 0x10) != 0
            old_audio_offset = 10 + tag_size + (has_footer ? 10 : 0)
        end
    end

    frames_bytes = serialize_id3v24_frames(tag; preserve_pictures = preserve_pictures)
    needed_payload = Int64(length(frames_bytes))

    # 2. Fast path: existing ID3v2 region is large enough to hold new frames + optional zero padding
    if old_audio_offset >= 10 + needed_payload
        pad_len = Int(old_audio_offset - 10 - needed_payload)
        total_tag_size = UInt32(needed_payload + pad_len)

        open(filepath, "r+") do io
            seekstart(io)
            write(io, b"ID3", UInt8(4), UInt8(0), UInt8(0)) # ID3v2.4.0, flags = 0
            write(io, encode_synchsafe_u32(total_tag_size))
            write(io, frames_bytes)
            pad_len > 0 && write(io, zeros(UInt8, pad_len))
        end
        return nothing
    end

    # 3. Slow path: no existing ID3v2 header or tag grew larger -> atomic temp-file rewrite
    tmp_path = filepath * ".tmp." * string(rand(UInt32), base = 16)
    total_tag_size = UInt32(needed_payload + default_padding)

    try
        open(filepath, "r") do src_io
            open(tmp_path, "w") do dst_io
                write(dst_io, b"ID3", UInt8(4), UInt8(0), UInt8(0))
                write(dst_io, encode_synchsafe_u32(total_tag_size))
                write(dst_io, frames_bytes)
                default_padding > 0 && write(dst_io, zeros(UInt8, default_padding))

                seek(src_io, old_audio_offset)
                buf = Vector{UInt8}(undef, 65536)
                while !eof(src_io)
                    n = readbytes!(src_io, buf)
                    n > 0 && write(dst_io, @view buf[1:n])
                end
            end
        end
        mv(tmp_path, filepath; force = true)
    catch err
        isfile(tmp_path) && rm(tmp_path; force = true)
        rethrow(err)
    end

    return nothing
end
