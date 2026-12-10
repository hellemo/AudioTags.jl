# src/mp4_ilst.jl

function parse_mp4_udta!(tag::AudioTag, io::IO, limit::Int64; load_pictures::Bool = true)
    while position(io) + 8 <= limit
        hdr = read_atom_header(io, limit)
        isnothing(hdr) && break
        atom_type, _, atom_end = hdr

        if atom_type == b"meta"
            # `meta` is a FullBox: skip 4 bytes (version + flags) before child atoms
            position(io) + 4 <= atom_end && skip(io, 4)
            parse_mp4_meta!(tag, io, atom_end; load_pictures = load_pictures)
        end

        seek(io, atom_end)
    end
end

function parse_mp4_meta!(tag::AudioTag, io::IO, limit::Int64; load_pictures::Bool = true)
    while position(io) + 8 <= limit
        hdr = read_atom_header(io, limit)
        isnothing(hdr) && break
        atom_type, _, atom_end = hdr

        if atom_type == b"ilst"
            parse_mp4_ilst!(tag, io, atom_end; load_pictures = load_pictures)
        end

        seek(io, atom_end)
    end
end

function parse_mp4_ilst!(tag::AudioTag, io::IO, limit::Int64; load_pictures::Bool = true)
    while position(io) + 8 <= limit
        hdr = read_atom_header(io, limit)
        isnothing(hdr) && break
        item_type, _, item_end = hdr

        custom_name = nothing
        data_items = Tuple{UInt32, Vector{UInt8}}[]

        while position(io) + 8 <= item_end
            sub = read_atom_header(io, item_end)
            isnothing(sub) && break
            sub_type, sub_start, sub_end = sub

            if sub_type == b"name" && (sub_end - sub_start) > 4
                skip(io, 4) # version + flags
                custom_name = uppercase(String(read(io, sub_end - position(io))))
            elseif sub_type == b"data" && (sub_end - sub_start) >= 8
                type_indicator = ntoh(read(io, UInt32))
                skip(io, 4) # locale
                payload = read(io, sub_end - position(io))
                push!(data_items, (type_indicator, payload))
            end

            seek(io, sub_end)
        end

        for (dtype, payload) in data_items
            map_mp4_item!(tag, item_type, custom_name, dtype, payload; load_pictures = load_pictures)
        end

        seek(io, item_end)
    end
end

function map_mp4_item!(tag::AudioTag, item_type::Vector{UInt8}, custom_name, dtype::UInt32, payload::Vector{UInt8}; load_pictures::Bool = true)
    if item_type == b"covr"
        load_pictures || return
        mime = dtype == 14 ? "image/png" : "image/jpeg" # 13 = JPEG, 14 = PNG
        push!(tag.pictures, AudioPicture(UInt32(3), mime, "", UInt32(0), UInt32(0), UInt32(0), UInt32(0), payload))
        return
    elseif item_type == b"trkn" && length(payload) >= 6
        tag.track = Int((UInt16(payload[3]) << 8) | UInt16(payload[4]))
        total = Int((UInt16(payload[5]) << 8) | UInt16(payload[6]))
        total > 0 && (tag.track_total = total)
        return
    elseif item_type == b"disk" && length(payload) >= 6
        tag.disc = Int((UInt16(payload[3]) << 8) | UInt16(payload[4]))
        total = Int((UInt16(payload[5]) << 8) | UInt16(payload[6]))
        total > 0 && (tag.disc_total = total)
        return
    end

    # Decode UTF-8 (dtype 1) or UTF-16BE (dtype 2) text atoms
    val = if dtype == 1
        String(copy(payload))
    elseif dtype == 2 && length(payload) >= 2
        u16 = collect(reinterpret(UInt16, payload[1:(length(payload) - length(payload) % 2)]))
        ENDIAN_BOM == 0x04030201 && (u16 .= bswap.(u16))
        transcode(String, u16)
    else
        return
    end

    if item_type == b"\xa9nam"
        tag.title = val
    elseif item_type == b"\xa9ART"
        tag.artist = val
    elseif item_type == b"\xa9alb"
        tag.album = val
    elseif item_type == b"aART"
        tag.albumartist = val
    elseif item_type == b"\xa9day"
        tag.year = first(split(val, 'T'))
    elseif item_type == b"\xa9gen"
        tag.genre = val
    elseif item_type == b"----" && !isnothing(custom_name)
        push!(get!(tag.extra, custom_name, String[]), val)
    else
        key = String([isprint(Char(b)) ? Char(b) : '_' for b in item_type])
        push!(get!(tag.extra, key, String[]), val)
    end
end
