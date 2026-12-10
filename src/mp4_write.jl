# src/mp4_write.jl

function mp4_box(name::AbstractString, payload::AbstractVector{UInt8})::Vector{UInt8}
    ncodeunits(name) == 4 || error("MP4 atom name must be 4 bytes: $name")
    total_size = 8 + length(payload)
    io = IOBuffer()
    if total_size <= typemax(UInt32)
        write(io, hton(UInt32(total_size)), Vector{UInt8}(codeunits(name)), payload)
    else
        write(io, hton(UInt32(1)), Vector{UInt8}(codeunits(name)), hton(UInt64(total_size + 8)), payload)
    end
    return take!(io)
end

function mp4_data_atom(dtype::UInt32, payload::AbstractVector{UInt8})::Vector{UInt8}
    io = IOBuffer()
    write(io, hton(dtype), UInt32(0), payload) # type_indicator (4B) + locale (4B) + data
    return mp4_box("data", take!(io))
end

# Build the complete `ilst` atom from AudioTag fields, extra tags, and cover art
function serialize_mp4_ilst(tag::AudioTag; preserve_pictures::Bool = true)::Vector{UInt8}
    io = IOBuffer()

    !isnothing(tag.title)       && write(io, mp4_box("\xa9nam", mp4_data_atom(UInt32(1), Vector{UInt8}(codeunits(tag.title)))))
    !isnothing(tag.artist)      && write(io, mp4_box("\xa9ART", mp4_data_atom(UInt32(1), Vector{UInt8}(codeunits(tag.artist)))))
    !isnothing(tag.album)       && write(io, mp4_box("\xa9alb", mp4_data_atom(UInt32(1), Vector{UInt8}(codeunits(tag.album)))))
    !isnothing(tag.albumartist) && write(io, mp4_box("aART",    mp4_data_atom(UInt32(1), Vector{UInt8}(codeunits(tag.albumartist)))))
    !isnothing(tag.year)        && write(io, mp4_box("\xa9day", mp4_data_atom(UInt32(1), Vector{UInt8}(codeunits(tag.year)))))
    !isnothing(tag.genre)       && write(io, mp4_box("\xa9gen", mp4_data_atom(UInt32(1), Vector{UInt8}(codeunits(tag.genre)))))

    if !isnothing(tag.track)
        trk = UInt16(max(0, tag.track))
        tot = UInt16(max(0, something(tag.track_total, 0)))
        buf = IOBuffer()
        write(buf, UInt16(0), hton(trk), hton(tot), UInt16(0)) # 8-byte trkn payload
        write(io, mp4_box("trkn", mp4_data_atom(UInt32(0), take!(buf))))
    end

    if !isnothing(tag.disc)
        dsc = UInt16(max(0, tag.disc))
        tot = UInt16(max(0, something(tag.disc_total, 0)))
        buf = IOBuffer()
        write(buf, UInt16(0), hton(dsc), hton(tot)) # 6-byte disk payload
        write(io, mp4_box("disk", mp4_data_atom(UInt32(0), take!(buf))))
    end

    # Custom tags -> freeform `----` atoms (mean: com.apple.iTunes, name: KEY, data: value)
    for (k, vals) in tag.extra
        uk = uppercase(strip(k))
        isempty(uk) && continue
        mean_box = mp4_box("mean", vcat(zeros(UInt8, 4), Vector{UInt8}(b"com.apple.iTunes")))
        name_box = mp4_box("name", vcat(zeros(UInt8, 4), Vector{UInt8}(codeunits(uk))))
        for v in vals
            val_box = mp4_data_atom(UInt32(1), Vector{UInt8}(codeunits(v)))
            write(io, mp4_box("----", vcat(mean_box, name_box, val_box)))
        end
    end

    if preserve_pictures
        for pic in tag.pictures
            dtype = pic.mime_type == "image/png" ? UInt32(14) : UInt32(13) # 14=PNG, 13=JPEG
            write(io, mp4_box("covr", mp4_data_atom(dtype, pic.data)))
        end
    end

    return mp4_box("ilst", take!(io))
end

# Build `meta` FullBox (4 zero version/flags bytes + hdlr box + ilst box + free padding)
function build_mp4_meta_box(ilst_box::Vector{UInt8}; pad_bytes::Int = 1024)::Vector{UInt8}
    # Standard 33-byte Apple metadata `hdlr` box
    hdlr_payload = vcat(
        zeros(UInt8, 8),
        Vector{UInt8}(b"mdir"),
        Vector{UInt8}(b"appl"),
        zeros(UInt8, 9)
    )
    hdlr_box = mp4_box("hdlr", hdlr_payload)
    free_box = pad_bytes > 0 ? mp4_box("free", zeros(UInt8, pad_bytes)) : UInt8[]
    return mp4_box("meta", vcat(zeros(UInt8, 4), hdlr_box, ilst_box, free_box))
end

# Recursively rebuild `udta` replacing or inserting `meta`
function rebuild_mp4_udta(udta_payload::AbstractVector{UInt8}, new_meta_box::Vector{UInt8})::Vector{UInt8}
    io = IOBuffer(udta_payload)
    limit = Int64(length(udta_payload))
    out = IOBuffer()
    wrote_meta = false

    while position(io) + 8 <= limit
        hdr = read_atom_header(io, limit)
        isnothing(hdr) && break
        atype, pstart, aend = hdr
        if atype == b"meta"
            write(out, new_meta_box)
            wrote_meta = true
        else
            seek(io, pstart - 8)
            write(out, read(io, aend - (pstart - 8)))
        end
        seek(io, aend)
    end

    !wrote_meta && write(out, new_meta_box)
    return mp4_box("udta", take!(out))
end

# Recursively rebuild `moov` and optionally shift all `stco` / `co64` chunk offsets by `delta`
function rebuild_mp4_moov(moov_payload::AbstractVector{UInt8}, new_meta_box::Union{Vector{UInt8}, Nothing}, delta::Int64)::Vector{UInt8}
    io = IOBuffer(moov_payload)
    limit = Int64(length(moov_payload))
    out = IOBuffer()
    found_udta = false

    while position(io) + 8 <= limit
        hdr = read_atom_header(io, limit)
        isnothing(hdr) && break
        atype, pstart, aend = hdr
        box_start = pstart - 8

        if atype == b"udta" && !isnothing(new_meta_box)
            found_udta = true
            write(out, rebuild_mp4_udta(read(io, aend - pstart), new_meta_box))
        elseif atype in (b"trak", b"mdia", b"minf", b"stbl") && delta != 0
            # Recurse into track containers to update stco / co64 chunk offsets
            inner = rebuild_mp4_moov(read(io, aend - pstart), nothing, delta)
            write(out, mp4_box(String(atype), inner))
        elseif atype == b"stco" && delta != 0
            # 32-bit Chunk Offset Box: version/flags (4B) + entry_count (4B) + N * UInt32
            ver_flags = read(io, 4)
            count = ntoh(read(io, UInt32))
            stco_io = IOBuffer()
            write(stco_io, ver_flags, hton(count))
            for _ in 1:count
                off = Int64(ntoh(read(io, UInt32))) + delta
                (0 <= off <= typemax(UInt32)) || error("Updated stco offset overflows 32 bits")
                write(stco_io, hton(UInt32(off)))
            end
            write(out, mp4_box("stco", take!(stco_io)))
        elseif atype == b"co64" && delta != 0
            # 64-bit Chunk Offset Box: version/flags (4B) + entry_count (4B) + N * UInt64
            ver_flags = read(io, 4)
            count = ntoh(read(io, UInt32))
            co64_io = IOBuffer()
            write(co64_io, ver_flags, hton(count))
            for _ in 1:count
                off = Int64(ntoh(read(io, UInt64))) + delta
                off >= 0 || error("Updated co64 offset became negative")
                write(co64_io, hton(UInt64(off)))
            end
            write(out, mp4_box("co64", take!(co64_io)))
        else
            seek(io, box_start)
            write(out, read(io, aend - box_start))
        end

        seek(io, aend)
    end

    if !found_udta && !isnothing(new_meta_box)
        write(out, mp4_box("udta", new_meta_box))
    end

    return take!(out)
end

"""
    write_mp4_tags(filepath::AbstractString, tag::AudioTag;
                   preserve_pictures::Bool = true,
                   default_padding::Int = 1024)

Write `tag` metadata and cover art (`covr`) to an MP4 / M4A (AAC or ALAC) file.
Automatically recalculates `stco` / `co64` media chunk offsets if `moov` precedes `mdat`.
"""
function write_mp4_tags(filepath::AbstractString, tag::AudioTag;
                        preserve_pictures::Bool = true,
                        default_padding::Int = 1024)
    # 1. Scan top-level atoms to locate `moov` and `mdat` positions
    top_atoms = Tuple{Vector{UInt8}, Int64, Int64, Int64}[] # (type, box_start, payload_start, box_end)
    moov_idx = 0
    mdat_idx = 0

    open(filepath, "r") do io
        fsize = Int64(filesize(io))
        while position(io) + 8 <= fsize && !eof(io)
            hdr = read_atom_header(io, fsize)
            isnothing(hdr) && break
            atype, pstart, aend = hdr
            bstart = (pstart - position(io) == 0 && aend - pstart > typemax(UInt32)) ? pstart - 16 : pstart - 8
            push!(top_atoms, (atype, bstart, pstart, aend))
            atype == b"moov" && (moov_idx = length(top_atoms))
            atype == b"mdat" && mdat_idx == 0 && (mdat_idx = length(top_atoms))
            seek(io, aend)
        end
    end

    moov_idx > 0 || error("Invalid MP4/M4A file: missing `moov` atom")
    _, moov_start, moov_pstart, moov_end = top_atoms[moov_idx]
    old_moov_size = moov_end - moov_start

    # 2. Build new `moov` payload (pass 1 with delta = 0 to measure exact byte size change)
    ilst_box = serialize_mp4_ilst(tag; preserve_pictures = preserve_pictures)
    new_meta_box = build_mp4_meta_box(ilst_box; pad_bytes = default_padding)

    old_moov_payload = open(filepath, "r") do io
        seek(io, moov_pstart)
        read(io, moov_end - moov_pstart)
    end

    trial_payload = rebuild_mp4_moov(old_moov_payload, new_meta_box, Int64(0))
    new_moov_box = mp4_box("moov", trial_payload)
    size_delta = Int64(length(new_moov_box)) - old_moov_size

    # If `moov` precedes `mdat` and changed size, shift all `stco`/`co64` chunk offsets by `size_delta`
    if mdat_idx > 0 && moov_idx < mdat_idx && size_delta != 0
        shifted_payload = rebuild_mp4_moov(old_moov_payload, new_meta_box, size_delta)
        new_moov_box = mp4_box("moov", shifted_payload)
    end

    # 3. Atomically write updated MP4 file via temporary file
    tmp_path = filepath * ".tmp." * string(rand(UInt32), base = 16)
    try
        open(filepath, "r") do src_io
            open(tmp_path, "w") do dst_io
                for (idx, (_, bstart, _, bend)) in enumerate(top_atoms)
                    if idx == moov_idx
                        write(dst_io, new_moov_box)
                    else
                        # Stream atom (such as huge `mdat` audio data) in 64 KB chunks
                        seek(src_io, bstart)
                        rem = bend - bstart
                        buf = Vector{UInt8}(undef, 65536)
                        while rem > 0
                            to_read = Int(min(Int64(length(buf)), rem))
                            n = readbytes!(src_io, buf, to_read)
                            n == 0 && break
                            write(dst_io, @view buf[1:n])
                            rem -= n
                        end
                    end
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
