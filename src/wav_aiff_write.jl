# src/wav_aiff_write.jl

# Build a complete ID3v2.4 tag payload (10-byte header + frames) for embedding in WAV/AIFF
function build_embedded_id3v24(tag::AudioTag; preserve_pictures::Bool = true)::Vector{UInt8}
    frames = serialize_id3v24_frames(tag; preserve_pictures = preserve_pictures)
    io = IOBuffer()
    write(io, b"ID3", UInt8(4), UInt8(0), UInt8(0))
    write(io, encode_synchsafe_u32(UInt32(length(frames))))
    write(io, frames)
    return take!(io)
end

# Build a little-endian RIFF LIST/INFO chunk from standard AudioTag fields
function build_riff_info_chunk(tag::AudioTag)::Union{Vector{UInt8}, Nothing}
    subchunks = IOBuffer()
    wrote_any = false

    function add_info(fourcc::AbstractString, val::Union{String, Nothing})
        isnothing(val) && return
        isempty(strip(val)) && return
        raw = vcat(Vector{UInt8}(codeunits(String(val))), UInt8[0x00]) # NUL-terminated
        write(subchunks, Vector{UInt8}(codeunits(fourcc)), htol(UInt32(length(raw))), raw)
        isodd(length(raw)) && write(subchunks, UInt8(0x00)) # even-byte padding
        wrote_any = true
    end

    add_info("INAM", tag.title)
    add_info("IART", tag.artist)
    add_info("IPRD", tag.album)
    add_info("ICRD", tag.year)
    add_info("IGNR", tag.genre)
    if !isnothing(tag.track)
        trk = isnothing(tag.track_total) ? string(tag.track) : "$(tag.track)/$(tag.track_total)"
        add_info("ITRK", trk)
    end

    wrote_any || return nothing
    payload = vcat(Vector{UInt8}(b"INFO"), take!(subchunks))
    io = IOBuffer()
    write(io, b"LIST", htol(UInt32(length(payload))), payload)
    isodd(length(payload)) && write(io, UInt8(0x00))
    return take!(io)
end

"""
    write_wav_tags(filepath::AbstractString, tag::AudioTag; preserve_pictures::Bool = true)

Write `tag` metadata and cover art to a WAV (`RIFF`/`WAVE`) file via `LIST/INFO` and
embedded `id3 ` (`ID3v2.4`) chunks, streaming audio data via a temporary file.
"""
function write_wav_tags(filepath::AbstractString, tag::AudioTag; preserve_pictures::Bool = true)
    tmp_path = filepath * ".tmp." * string(rand(UInt32), base = 16)

    try
        open(filepath, "r") do src_io
            riff = read(src_io, 4)
            riff_size = ltoh(read(src_io, UInt32))
            wave = read(src_io, 4)
            (riff == b"RIFF" && wave == b"WAVE") || error("Not a valid WAV file: $filepath")

            limit = min(Int64(filesize(src_io)), Int64(riff_size) + 8)

            # Build new metadata chunks up front so we know the exact updated RIFF payload size
            info_chunk = build_riff_info_chunk(tag)
            id3_payload = build_embedded_id3v24(tag; preserve_pictures = preserve_pictures)
            id3_io = IOBuffer()
            write(id3_io, b"id3 ", htol(UInt32(length(id3_payload))), id3_payload)
            isodd(length(id3_payload)) && write(id3_io, UInt8(0x00))
            id3_chunk = take!(id3_io)

            open(tmp_path, "w") do dst_io
                # Placeholder 12-byte RIFF/WAVE header (patched once final byte count is known)
                write(dst_io, b"RIFF", UInt32(0), b"WAVE")

                # Stream existing chunks, skipping old LIST/INFO and old id3 chunks
                while position(src_io) + 8 <= limit && !eof(src_io)
                    cid = read(src_io, 4)
                    csize = ltoh(read(src_io, UInt32))
                    cstart = position(src_io)
                    padded_end = min(limit, cstart + Int64(csize) + (csize % 2))

                    skip_chunk = false
                    if cid in (b"id3 ", b"ID3 ")
                        skip_chunk = true
                    elseif cid == b"LIST" && csize >= 4
                        ltype = read(src_io, 4)
                        skip_chunk = (ltype == b"INFO")
                    end

                    if !skip_chunk
                        seek(src_io, cstart - 8)
                        rem = padded_end - (cstart - 8)
                        buf = Vector{UInt8}(undef, 65536)
                        while rem > 0
                            n = readbytes!(src_io, buf, Int(min(Int64(length(buf)), rem)))
                            n == 0 && break
                            write(dst_io, @view buf[1:n])
                            rem -= n
                        end
                    end

                    seek(src_io, padded_end)
                end

                # Append updated LIST/INFO and id3 chunks at end of RIFF container
                !isnothing(info_chunk) && write(dst_io, info_chunk)
                write(dst_io, id3_chunk)

                # Patch outer RIFF size (total file size - 8)
                final_size = position(dst_io)
                final_size - 8 <= typemax(UInt32) || error("WAV file exceeds 4 GB RIFF limit")
                seek(dst_io, 4)
                write(dst_io, htol(UInt32(final_size - 8)))
            end
        end

        mv(tmp_path, filepath; force = true)
    catch err
        isfile(tmp_path) && rm(tmp_path; force = true)
        rethrow(err)
    end

    return nothing
end

# Helper to build a big-endian IFF chunk with even-byte padding
function make_iff_chunk(id::AbstractString, payload::AbstractVector{UInt8})::Vector{UInt8}
    io = IOBuffer()
    write(io, Vector{UInt8}(codeunits(id)), hton(UInt32(length(payload))), payload)
    isodd(length(payload)) && write(io, UInt8(0x00))
    return take!(io)
end

"""
    write_aiff_tags(filepath::AbstractString, tag::AudioTag; preserve_pictures::Bool = true)

Write `tag` metadata and cover art to an AIFF / AIFC (`FORM`/`AIFF`) file via native
`NAME`/`AUTH` chunks and an embedded `ID3 ` (`ID3v2.4`) chunk.
"""
function write_aiff_tags(filepath::AbstractString, tag::AudioTag; preserve_pictures::Bool = true)
    tmp_path = filepath * ".tmp." * string(rand(UInt32), base = 16)

    try
        open(filepath, "r") do src_io
            form = read(src_io, 4)
            form_size = ntoh(read(src_io, UInt32))
            aiff_type = read(src_io, 4)
            (form == b"FORM" && aiff_type in (b"AIFF", b"AIFC")) || error("Not a valid AIFF file: $filepath")

            limit = min(Int64(filesize(src_io)), Int64(form_size) + 8)
            id3_payload = build_embedded_id3v24(tag; preserve_pictures = preserve_pictures)
            id3_chunk = make_iff_chunk("ID3 ", id3_payload)

            open(tmp_path, "w") do dst_io
                # Placeholder 12-byte FORM/AIFF header
                write(dst_io, b"FORM", UInt32(0), aiff_type)

                # Stream existing chunks, dropping old NAME, AUTH, and ID3 chunks
                while position(src_io) + 8 <= limit && !eof(src_io)
                    cid = read(src_io, 4)
                    csize = ntoh(read(src_io, UInt32))
                    cstart = position(src_io)
                    padded_end = min(limit, cstart + Int64(csize) + (csize % 2))

                    if !(cid in (b"NAME", b"AUTH", b"ID3 ", b"id3 "))
                        seek(src_io, cstart - 8)
                        rem = padded_end - (cstart - 8)
                        buf = Vector{UInt8}(undef, 65536)
                        while rem > 0
                            n = readbytes!(src_io, buf, Int(min(Int64(length(buf)), rem)))
                            n == 0 && break
                            write(dst_io, @view buf[1:n])
                            rem -= n
                        end
                    end

                    seek(src_io, padded_end)
                end

                # Write updated NAME, AUTH, and embedded ID3v2.4 chunks
                !isnothing(tag.title)  && write(dst_io, make_iff_chunk("NAME", Vector{UInt8}(codeunits(tag.title))))
                !isnothing(tag.artist) && write(dst_io, make_iff_chunk("AUTH", Vector{UInt8}(codeunits(tag.artist))))
                write(dst_io, id3_chunk)

                # Patch outer FORM size (total file size - 8)
                final_size = position(dst_io)
                final_size - 8 <= typemax(UInt32) || error("AIFF file exceeds 4 GB IFF limit")
                seek(dst_io, 4)
                write(dst_io, hton(UInt32(final_size - 8)))
            end
        end

        mv(tmp_path, filepath; force = true)
    catch err
        isfile(tmp_path) && rm(tmp_path; force = true)
        rethrow(err)
    end

    return nothing
end
