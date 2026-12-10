# src/ogg_write.jl

# Precompute Ogg CRC-32 lookup table (polynomial 0x04c11db7, direct/MSB-first, no reflection)
const OGG_CRC_TABLE = let tbl = Vector{UInt32}(undef, 256)
    for i in 0:255
        r = UInt32(i) << 24
        for _ in 1:8
            r = (r & 0x80000000) != 0 ? ((r << 1) ⊻ 0x04c11db7) : (r << 1)
        end
        tbl[i + 1] = r
    end
    tbl
end

function ogg_crc32(data::AbstractVector{UInt8})::UInt32
    crc = UInt32(0)
    for b in data
        idx = Int(((crc >> 24) ⊻ UInt32(b)) & 0xff) + 1
        crc = (crc << 8) ⊻ OGG_CRC_TABLE[idx]
    end
    return crc
end

# Construct a complete, checksummed Ogg page
function build_ogg_page(header_type::UInt8, granule::Int64, serial::UInt32, seq_no::UInt32,
                        lacing::Vector{UInt8}, payload::AbstractVector{UInt8})::Vector{UInt8}
    io = IOBuffer()
    write(io, b"OggS", UInt8(0x00), header_type)
    write(io, htol(granule), htol(serial), htol(seq_no), htol(UInt32(0))) # zero CRC placeholder
    write(io, UInt8(length(lacing)), lacing, payload)
    page = take!(io)

    # Compute CRC over the entire page (with CRC bytes 23..26 zeroed) and patch bytes 23..26
    crc = ogg_crc32(page)
    page[23] = UInt8(crc & 0xff)
    page[24] = UInt8((crc >> 8) & 0xff)
    page[25] = UInt8((crc >> 16) & 0xff)
    page[26] = UInt8((crc >> 24) & 0xff)
    return page
end

# Split a single logical packet across one or more Ogg pages (max 255 segments of 255 bytes per page)
function packet_to_ogg_pages(packet::Vector{UInt8}, serial::UInt32, start_seq::UInt32)::Tuple{Vector{Vector{UInt8}}, UInt32}
    # Build full segment lacing table for the entire packet
    n_full, rem = divrem(length(packet), 255)
    all_lacing = fill(UInt8(255), n_full)
    push!(all_lacing, UInt8(rem)) # packet always terminates with a segment < 255

    pages = Vector{UInt8}[]
    seq = start_seq
    seg_idx = 1
    byte_idx = 1

    while seg_idx <= length(all_lacing)
        end_seg = min(length(all_lacing), seg_idx + 254) # up to 255 segments per page
        page_lacing = all_lacing[seg_idx:end_seg]
        payload_len = sum(Int, page_lacing)
        page_payload = @view packet[byte_idx:(byte_idx + payload_len - 1)]

        # Bit 0 (0x01) = continued packet from previous page; granule = -1 for non-terminating header pages
        is_cont = seg_idx > 1
        is_last_page = end_seg == length(all_lacing)
        hdr_type = is_cont ? UInt8(0x01) : UInt8(0x00)
        granule = is_last_page ? Int64(0) : Int64(-1)

        push!(pages, build_ogg_page(hdr_type, granule, serial, seq, page_lacing, page_payload))
        seq += UInt32(1)
        seg_idx = end_seg + 1
        byte_idx += payload_len
    end

    return pages, seq
end

# Build a complete Vorbis or Opus comment packet (including Base64 cover art)
function serialize_ogg_comment_packet(tag::AudioTag, is_opus::Bool, original_vendor::String;
                                      preserve_pictures::Bool = true)::Vector{UInt8}
    # Build base comment bytes using the existing FLAC VorbisComment serializer
    vc_bytes = serialize_vorbis_comments(tag; vendor = original_vendor)

    # If pictures are present, rebuild with METADATA_BLOCK_PICTURE appended
    if preserve_pictures && !isempty(tag.pictures)
        # Re-serialize including Base64 picture entries
        tmp_tag = AudioTag(
            title = tag.title, artist = tag.artist, album = tag.album,
            albumartist = tag.albumartist, year = tag.year, track = tag.track,
            track_total = tag.track_total, disc = tag.disc, disc_total = tag.disc_total,
            genre = tag.genre, extra = deepcopy(tag.extra)
        )
        pics_b64 = [base64encode(serialize_flac_picture(p)) for p in tag.pictures]
        tmp_tag.extra["METADATA_BLOCK_PICTURE"] = pics_b64
        vc_bytes = serialize_vorbis_comments(tmp_tag; vendor = original_vendor)
    end

    io = IOBuffer()
    if is_opus
        write(io, b"OpusTags", vc_bytes)
    else
        # Vorbis comment header starts with "\x03vorbis" and ends with a framing bit (0x01)
        write(io, b"\x03vorbis", vc_bytes, UInt8(0x01))
    end
    return take!(io)
end

"""
    write_ogg_tags(filepath::AbstractString, tag::AudioTag; preserve_pictures::Bool = true)

Rewrite metadata comments (and Base64 `METADATA_BLOCK_PICTURE` cover art) on an Ogg Vorbis
or Ogg Opus file, updating page sequence numbers and Ogg CRC-32 checksums atomically.
"""
function write_ogg_tags(filepath::AbstractString, tag::AudioTag; preserve_pictures::Bool = true)
    tmp_path = filepath * ".tmp." * string(rand(UInt32), base = 16)

    try
        open(filepath, "r") do src_io
            # 1. Read Page 0 (Identification Header: \x01vorbis or OpusHead) verbatim
            read(src_io, 4) == b"OggS" || error("Not a valid Ogg file: $filepath")
            ver0 = read(src_io, UInt8)
            htype0 = read(src_io, UInt8)
            gran0 = ltoh(read(src_io, Int64))
            serial0 = ltoh(read(src_io, UInt32))
            seq0 = ltoh(read(src_io, UInt32))
            crc0 = ltoh(read(src_io, UInt32))
            nsegs0 = read(src_io, UInt8)
            lacing0 = read(src_io, nsegs0)
            id_pkt = read(src_io, sum(Int, lacing0))

            is_opus = if length(id_pkt) >= 7 && id_pkt[1:7] == b"\x01vorbis"
                false
            elseif length(id_pkt) >= 8 && id_pkt[1:8] == b"OpusHead"
                true
            else
                error("Unsupported Ogg stream (expected Vorbis or Opus)")
            end

            # Reconstruct Page 0 verbatim
            page0_io = IOBuffer()
            write(page0_io, b"OggS", ver0, htype0, htol(gran0), htol(serial0), htol(seq0), htol(crc0), nsegs0, lacing0, id_pkt)
            page0_bytes = take!(page0_io)

            # 2. Consume the old comment packet (which may span 1 or more pages)
            # Note: In Vorbis, packet 3 (setup header) may start on the same page where packet 2 ends!
            old_comment_buf = UInt8[]
            leftover_segments = UInt8[]
            leftover_payload = UInt8[]
            leftover_granule = Int64(0)
            leftover_htype = UInt8(0)
            vendor_str = "AudioTags.jl"

            comment_done = false
            while !comment_done && !eof(src_io)
                read(src_io, 4) == b"OggS" || error("Corrupt Ogg page while reading comment header")
                skip(src_io, 1) # version
                htype = read(src_io, UInt8)
                gran = ltoh(read(src_io, Int64))
                serial = ltoh(read(src_io, UInt32))
                skip(src_io, 8) # old seq + old crc
                nsegs = read(src_io, UInt8)
                lacing = read(src_io, nsegs)

                for (idx, seg_len) in enumerate(lacing)
                    if !comment_done
                        append!(old_comment_buf, read(src_io, seg_len))
                        if seg_len < 0xff
                            comment_done = true
                            # Extract original vendor string to preserve encoder info
                            hdr_skip = is_opus ? 8 : 7
                            if length(old_comment_buf) >= hdr_skip + 4
                                v_io = IOBuffer(@view old_comment_buf[(hdr_skip + 1):end])
                                vlen = ltoh(read(v_io, UInt32))
                                if vlen <= bytesavailable(v_io)
                                    vendor_str = String(read(v_io, vlen))
                                end
                            end
                            # If more segments remain on this same page (common in Ogg Vorbis setup header), save them
                            if idx < length(lacing)
                                leftover_segments = lacing[(idx + 1):end]
                                leftover_payload = read(src_io, sum(Int, leftover_segments))
                                leftover_granule = gran
                                leftover_htype = htype & ~UInt8(0x01) # starts a fresh packet
                            end
                        end
                    end
                end
            end

            # 3. Write Page 0 + new Comment Page(s) + re-sequenced remaining pages to temp file
            open(tmp_path, "w") do dst_io
                write(dst_io, page0_bytes)

                new_comment_pkt = serialize_ogg_comment_packet(tag, is_opus, vendor_str; preserve_pictures = preserve_pictures)
                comment_pages, next_seq = packet_to_ogg_pages(new_comment_pkt, serial0, seq0 + UInt32(1))
                for cp in comment_pages
                    write(dst_io, cp)
                end

                # Flush any remaining setup packet that shared the old comment's final page
                if !isempty(leftover_segments)
                    p_rem = build_ogg_page(leftover_htype, leftover_granule, serial0, next_seq, leftover_segments, leftover_payload)
                    write(dst_io, p_rem)
                    next_seq += UInt32(1)
                end

                # Stream all subsequent audio pages, updating sequence number + Ogg CRC-32
                while !eof(src_io)
                    magic = read(src_io, 4)
                    isempty(magic) && break
                    magic == b"OggS" || error("Unexpected bytes while copying Ogg audio pages")
                    skip(src_io, 1) # version
                    htype = read(src_io, UInt8)
                    gran = ltoh(read(src_io, Int64))
                    serial = ltoh(read(src_io, UInt32))
                    skip(src_io, 8) # old seq + crc
                    nsegs = read(src_io, UInt8)
                    lacing = read(src_io, nsegs)
                    payload = read(src_io, sum(Int, lacing))

                    updated_page = build_ogg_page(htype, gran, serial, next_seq, lacing, payload)
                    write(dst_io, updated_page)
                    next_seq += UInt32(1)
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
