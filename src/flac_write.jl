# src/flac_write.jl

function write_u24_be(io::IO, val::Integer)
    (0 <= val <= 0x00ffffff) || error("FLAC metadata block exceeds 16 MB limit ($val bytes)")
    write(io, UInt8((val >> 16) & 0xff), UInt8((val >> 8) & 0xff), UInt8(val & 0xff))
end

# Serialize AudioTag fields + extra dict into a little-endian VORBIS_COMMENT payload
function serialize_vorbis_comments(tag::AudioTag; vendor::String = "AudioTags.jl")::Vector{UInt8}
    comments = String[]

    !isnothing(tag.title)       && push!(comments, "TITLE=$(tag.title)")
    !isnothing(tag.artist)      && push!(comments, "ARTIST=$(tag.artist)")
    !isnothing(tag.album)       && push!(comments, "ALBUM=$(tag.album)")
    !isnothing(tag.albumartist) && push!(comments, "ALBUMARTIST=$(tag.albumartist)")
    !isnothing(tag.year)        && push!(comments, "DATE=$(tag.year)")
    !isnothing(tag.genre)       && push!(comments, "GENRE=$(tag.genre)")
    !isnothing(tag.track)       && push!(comments, "TRACKNUMBER=$(tag.track)")
    !isnothing(tag.track_total) && push!(comments, "TRACKTOTAL=$(tag.track_total)")
    !isnothing(tag.disc)        && push!(comments, "DISCNUMBER=$(tag.disc)")
    !isnothing(tag.disc_total)  && push!(comments, "DISCTOTAL=$(tag.disc_total)")

    # Preserve custom/extra tags (skipping standard keys already written above)
    reserved = Set([
        "TITLE", "ARTIST", "ALBUM", "ALBUMARTIST", "ALBUM ARTIST",
        "DATE", "YEAR", "GENRE", "TRACKNUMBER", "TRACKTOTAL",
        "TOTALTRACKS", "DISCNUMBER", "DISCTOTAL", "TOTALDISCS"
    ])
    for (k, vals) in tag.extra
        uk = uppercase(strip(k))
        uk in reserved && continue
        for v in vals
            push!(comments, "$(uk)=$v")
        end
    end

    io = IOBuffer()
    write(io, htol(UInt32(ncodeunits(vendor))), vendor)
    write(io, htol(UInt32(length(comments))))
    for c in comments
        write(io, htol(UInt32(ncodeunits(c))), c)
    end
    return take!(io)
end

# Serialize an AudioPicture into a big-endian FLAC PICTURE block payload
function serialize_flac_picture(pic::AudioPicture)::Vector{UInt8}
    io = IOBuffer()
    write(io, hton(pic.picture_type))
    write(io, hton(UInt32(ncodeunits(pic.mime_type))), pic.mime_type)
    write(io, hton(UInt32(ncodeunits(pic.description))), pic.description)
    write(io, hton(pic.width), hton(pic.height), hton(pic.color_depth), hton(pic.colors))
    write(io, hton(UInt32(length(pic.data))), pic.data)
    return take!(io)
end

"""
    write_tags(filepath::AbstractString, tag::AudioTag;
               preserve_pictures::Bool = true,
               default_padding::Int = 4096)

Write `tag` metadata (and `tag.pictures` if `preserve_pictures = true`) to a FLAC file.
Updates in-place if the new metadata fits inside existing padding; otherwise safely rewrites
via a temporary file.
"""
function write_flac_tags(filepath::AbstractString, tag::AudioTag;
                    preserve_pictures::Bool = true,
                    default_padding::Int = 4096)
    # 1. Read existing non-tag metadata blocks (STREAMINFO, SEEKTABLE, CUESHEET, APPLICATION)
    preserved_blocks = Tuple{UInt8, Vector{UInt8}}[]
    audio_offset = Int64(0)

    open(filepath, "r") do io
        read(io, 4) == b"fLaC" || error("Not a valid FLAC file: $filepath")
        is_last = false
        while !is_last && !eof(io)
            hdr = read(io, UInt8)
            is_last = (hdr & 0x80) != 0
            btype = hdr & 0x7f
            bsize = read_u24_be(io)
            bdata = read(io, bsize)

            # Keep STREAMINFO (0), APPLICATION (2), SEEKTABLE (3), CUESHEET (5).
            # Drop old PADDING (1), VORBIS_COMMENT (4), and old PICTURE (6) blocks.
            if !(btype in (0x01, 0x04, 0x06))
                push!(preserved_blocks, (btype, bdata))
            end
        end
        audio_offset = Int64(position(io))
    end

    # 2. Append updated VORBIS_COMMENT and PICTURE blocks
    push!(preserved_blocks, (0x04, serialize_vorbis_comments(tag)))
    if preserve_pictures
        for pic in tag.pictures
            push!(preserved_blocks, (0x06, serialize_flac_picture(pic)))
        end
    end

    # Calculate exact byte size of all metadata blocks (each block has a 4-byte header)
    blocks_bytes = sum(4 + length(bdata) for (_, bdata) in preserved_blocks)
    available_space = audio_offset - 4 # space between "fLaC" magic and first audio frame

    # Helper to write the block list + optional trailing PADDING block
    function write_metadata_section(out_io::IO, pad_bytes::Int)
        write(out_io, b"fLaC")
        has_padding = pad_bytes > 0
        for (idx, (btype, bdata)) in enumerate(preserved_blocks)
            is_last_block = (idx == length(preserved_blocks)) && !has_padding
            hdr_byte = btype | (is_last_block ? 0x80 : 0x00)
            write(out_io, hdr_byte)
            write_u24_be(out_io, length(bdata))
            write(out_io, bdata)
        end
        if has_padding
            # PADDING block is always last (0x80 | 0x01 = 0x81)
            write(out_io, UInt8(0x81))
            write_u24_be(out_io, pad_bytes)
            write(out_io, zeros(UInt8, pad_bytes))
        end
    end

    # 3. Fast path: fits in-place (either exact fit, or >= 4 bytes remaining for a PADDING header)
    rem_space = available_space - blocks_bytes
    if rem_space == 0 || rem_space >= 4
        pad_len = rem_space == 0 ? 0 : Int(rem_space - 4)
        open(filepath, "r+") do io
            seekstart(io)
            write_metadata_section(io, pad_len)
        end
        return nothing
    end

    # 4. Slow path: metadata grew beyond existing padding -> atomic temp-file rewrite
    tmp_path = filepath * ".tmp." * string(rand(UInt32), base = 16)
    try
        open(filepath, "r") do src_io
            open(tmp_path, "w") do dst_io
                write_metadata_section(dst_io, default_padding)
                seek(src_io, audio_offset)
                # Stream audio frames in 64 KB chunks so multi-GB files use minimal RAM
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
