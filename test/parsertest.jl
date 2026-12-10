@testsnippet AudioTestHelpers begin
    using Base64
    using AudioTags

    function make_flac_picture_bytes(mime::String, desc::String, img_data::Vector{UInt8})
        io = IOBuffer()
        write(io, hton(UInt32(3))) # Front cover
        write(io, hton(UInt32(ncodeunits(mime))), mime)
        write(io, hton(UInt32(ncodeunits(desc))), desc)
        write(io, hton(UInt32(100)), hton(UInt32(100)), hton(UInt32(24)), hton(UInt32(0)))
        write(io, hton(UInt32(length(img_data))), img_data)
        return take!(io)
    end

    function make_vorbis_comment_bytes(comments::Vector{String})
        io = IOBuffer()
        vendor = "AudioTagsTest"
        write(io, htol(UInt32(ncodeunits(vendor))), vendor)
        write(io, htol(UInt32(length(comments))))
        for c in comments
            write(io, htol(UInt32(ncodeunits(c))), c)
        end
        return take!(io)
    end
end

@testitem "FLAC metadata & cover art" setup=[AudioTestHelpers] begin
    io = IOBuffer()
    write(io, b"fLaC")

    # 1. STREAMINFO (44100 Hz, 2 ch, 16-bit, 441000 samples = 10.0s)
    write(io, UInt8(0x00), UInt8(0x00), UInt8(0x00), UInt8(34))
    write(io, zeros(UInt8, 10))
    packed = (UInt64(44100) << 44) | (UInt64(1) << 41) | (UInt64(15) << 36) | UInt64(441000)
    write(io, hton(packed), zeros(UInt8, 16))

    # 2. VORBIS_COMMENT
    vc = make_vorbis_comment_bytes([
        "TITLE=Fjord Echoes",
        "ARTIST=Nordic Synth",
        "ALBUM=Midnight Sun",
        "DATE=2026",
        "TRACKNUMBER=3/10",
        "CUSTOMTAG=hello"
    ])
    len_vc = UInt32(length(vc))
    write(io, UInt8(0x04), UInt8((len_vc >> 16) & 0xff), UInt8((len_vc >> 8) & 0xff), UInt8(len_vc & 0xff), vc)

    # 3. PICTURE (last block -> 0x86)
    fake_png = UInt8[0x89, 0x50, 0x4e, 0x47]
    pic = make_flac_picture_bytes("image/png", "Cover", fake_png)
    len_pic = UInt32(length(pic))
    write(io, UInt8(0x86), UInt8((len_pic >> 16) & 0xff), UInt8((len_pic >> 8) & 0xff), UInt8(len_pic & 0xff), pic)

    write(io, zeros(UInt8, 125_000)) # 100 kbps over 10s

    tag = read_tags(io)
    @test tag.title == "Fjord Echoes"
    @test tag.artist == "Nordic Synth"
    @test tag.album == "Midnight Sun"
    @test tag.year == "2026"
    @test tag.track == 3
    @test tag.track_total == 10
    @test tag.extra["CUSTOMTAG"] == ["hello"]
    @test tag.samplerate == 44100
    @test tag.channels == 2
    @test isapprox(tag.duration, 10.0; atol = 1e-4)
    @test isapprox(tag.bitrate, 100.0; atol = 0.1)
    @test length(tag.pictures) == 1
    @test tag.pictures[1].mime_type == "image/png"
    @test tag.pictures[1].data == fake_png

    @test isempty(read_tags(io; load_pictures = false).pictures)
end

@testitem "Ogg Opus metadata & Base64 cover art" setup=[AudioTestHelpers] begin
    function write_ogg_page(io::IO, packet::Vector{UInt8}, granule::Int64, seq::UInt32, hdr_type::UInt8)
        write(io, b"OggS", UInt8(0x00), hdr_type)
        write(io, htol(granule), htol(UInt32(1234)), htol(seq), htol(UInt32(0)))
        n_full, rem = divrem(length(packet), 255)
        lacing = fill(UInt8(255), n_full)
        push!(lacing, UInt8(rem))
        write(io, UInt8(length(lacing)), lacing, packet)
    end

    io = IOBuffer()
    opus_head = IOBuffer()
    write(opus_head, b"OpusHead", UInt8(1), UInt8(2), htol(UInt16(312)), htol(UInt32(48000)), htol(Int16(0)), UInt8(0))
    write_ogg_page(io, take!(opus_head), Int64(0), UInt32(0), UInt8(0x02))

    fake_jpg = UInt8[0xff, 0xd8, 0xff, 0xe0]
    pic_b64 = base64encode(make_flac_picture_bytes("image/jpeg", "OpusArt", fake_jpg))
    opus_tags = IOBuffer()
    write(opus_tags, b"OpusTags", make_vorbis_comment_bytes([
        "TITLE=Opus Track",
        "ARTIST=Ogg Artist",
        "METADATA_BLOCK_PICTURE=$pic_b64"
    ]))
    write_ogg_page(io, take!(opus_tags), Int64(0), UInt32(1), UInt8(0x00))
    write_ogg_page(io, UInt8[0x00, 0x01, 0x02], Int64(240312), UInt32(2), UInt8(0x04)) # 5.0s after pre_skip

    tag = read_tags(io)
    @test tag.title == "Opus Track"
    @test tag.artist == "Ogg Artist"
    @test tag.samplerate == 48000
    @test tag.channels == 2
    @test isapprox(tag.duration, 5.0; atol = 1e-4)
    @test length(tag.pictures) == 1
    @test tag.pictures[1].mime_type == "image/jpeg"
    @test tag.pictures[1].data == fake_jpg
end

@testitem "MP3 ID3v2.3 & MPEG frame parsing" begin
    using AudioTags

    function make_id3v23_text_frame(id::String, text::String)
        f = IOBuffer()
        payload = vcat(UInt8[0x03], Vector{UInt8}(codeunits(text)))
        write(f, id, hton(UInt32(length(payload))), UInt16(0), payload)
        return take!(f)
    end

    frames = vcat(
        make_id3v23_text_frame("TIT2", "MP3 Song"),
        make_id3v23_text_frame("TPE1", "ID3 Artist"),
        make_id3v23_text_frame("TRCK", "2/8")
    )

    sz = UInt32(length(frames))
    ss = UInt8[(sz >> 21) & 0x7f, (sz >> 14) & 0x7f, (sz >> 7) & 0x7f, sz & 0x7f]

    io = IOBuffer()
    write(io, b"ID3", UInt8(3), UInt8(0), UInt8(0), ss, frames)
    write(io, UInt8[0xff, 0xfb, 0x90, 0x00], zeros(UInt8, 159_996)) # 128 kbps, 44.1 kHz, 10.0s

    tag = read_tags(io)
    @test tag.title == "MP3 Song"
    @test tag.artist == "ID3 Artist"
    @test tag.track == 2
    @test tag.track_total == 8
    @test tag.samplerate == 44100
    @test tag.channels == 2
    @test tag.bitrate == 128.0
    @test isapprox(tag.duration, 10.0; atol = 0.01)
end

@testitem "MP4 / M4A atoms & cover art" begin
    using AudioTags

    box(name::AbstractString, payload::Vector{UInt8}) = vcat(reinterpret(UInt8, [hton(UInt32(8 + length(payload)))]), Vector{UInt8}(codeunits(name)), payload)
    data_atom(dtype::UInt32, payload::Vector{UInt8}) = box("data", vcat(reinterpret(UInt8, [hton(dtype), UInt32(0)]), payload))

    mvhd = box("mvhd", vcat(zeros(UInt8, 12), reinterpret(UInt8, [hton(UInt32(1000)), hton(UInt32(12500))])))
    fake_png = UInt8[0x89, 0x50, 0x4e, 0x47]
    ilst = box("ilst", vcat(
        box("\xa9nam", data_atom(UInt32(1), Vector{UInt8}(b"Apple Lossless Track"))),
        box("covr", data_atom(UInt32(14), fake_png))
    ))
    moov = box("moov", vcat(mvhd, box("udta", box("meta", vcat(zeros(UInt8, 4), ilst)))))

    io = IOBuffer()
    write(io, box("ftyp", Vector{UInt8}(b"M4A \x00\x00\x00\x00M4A mp42")), moov, box("mdat", zeros(UInt8, 125_000)))

    tag = read_tags(io)
    @test tag.title == "Apple Lossless Track"
    @test isapprox(tag.duration, 12.5; atol = 1e-4)
    @test isapprox(tag.bitrate, 80.0; atol = 0.1)
    @test length(tag.pictures) == 1
    @test tag.pictures[1].mime_type == "image/png"
    @test tag.pictures[1].data == fake_png
end

@testitem "WAV RIFF/INFO & embedded ID3v2" begin
    using AudioTags

    function riff_chunk(id::AbstractString, payload::Vector{UInt8})
        io = IOBuffer()
        write(io, id, htol(UInt32(length(payload))), payload)
        isodd(length(payload)) && write(io, UInt8(0x00)) # even-byte padding
        return take!(io)
    end

    # 1. fmt chunk: PCM (1), 2 ch, 44100 Hz, byte_rate = 176400 (1411.2 kbps), block_align = 4, 16-bit
    fmt_io = IOBuffer()
    write(fmt_io, htol(UInt16(1)), htol(UInt16(2)), htol(UInt32(44100)), htol(UInt32(176400)), htol(UInt16(4)), htol(UInt16(16)))
    fmt_chunk = riff_chunk("fmt ", take!(fmt_io))

    # 2. LIST/INFO chunk with odd-length string ("WAV Song\0" = 9 bytes) to verify padding
    info_payload = vcat(
        Vector{UInt8}(b"INFO"),
        riff_chunk("INAM", Vector{UInt8}(b"WAV Song\0")),
        riff_chunk("IART", Vector{UInt8}(b"RIFF Artist\0")),
        riff_chunk("ITRK", Vector{UInt8}(b"4/12\0"))
    )
    list_chunk = riff_chunk("LIST", info_payload)

    # 3. Embedded "id3 " chunk with ALBUM ("TALB") + PNG cover art ("APIC")
    fake_png = UInt8[0x89, 0x50, 0x4e, 0x47]
    talb_payload = vcat(UInt8[0x03], Vector{UInt8}(b"WAV Album"))
    talb_frame = vcat(Vector{UInt8}(b"TALB"), reinterpret(UInt8, [hton(UInt32(length(talb_payload)))]), UInt8[0, 0], talb_payload)

    apic_payload = vcat(UInt8[0x00], Vector{UInt8}(b"image/png\0"), UInt8[0x03], UInt8[0x00], fake_png)
    apic_frame = vcat(Vector{UInt8}(b"APIC"), reinterpret(UInt8, [hton(UInt32(length(apic_payload)))]), UInt8[0, 0], apic_payload)

    frames = vcat(talb_frame, apic_frame)
    sz = UInt32(length(frames))
    ss = UInt8[(sz >> 21) & 0x7f, (sz >> 14) & 0x7f, (sz >> 7) & 0x7f, sz & 0x7f]
    id3_tag = vcat(Vector{UInt8}(b"ID3"), UInt8[3, 0, 0], ss, frames)
    id3_chunk = riff_chunk("id3 ", id3_tag)

    # 4. data chunk: 1,764,000 bytes -> exact 10.0s at 176,400 bytes/sec
    data_chunk = riff_chunk("data", zeros(UInt8, 1_764_000))

    body = vcat(Vector{UInt8}(b"WAVE"), fmt_chunk, list_chunk, id3_chunk, data_chunk)
    io = IOBuffer()
    write(io, b"RIFF", htol(UInt32(length(body))), body)

    tag = read_tags(io)
    @test tag.title == "WAV Song"
    @test tag.artist == "RIFF Artist"
    @test tag.album == "WAV Album"
    @test tag.track == 4
    @test tag.track_total == 12
    @test tag.samplerate == 44100
    @test tag.channels == 2
    @test isapprox(tag.bitrate, 1411.2; atol = 0.1)
    @test isapprox(tag.duration, 10.0; atol = 1e-4)
    @test length(tag.pictures) == 1
    @test tag.pictures[1].mime_type == "image/png"
    @test tag.pictures[1].data == fake_png
end

@testitem "AIFF COMM 80-bit float & ID3 chunk" begin
    using AudioTags

    function iff_chunk(id::AbstractString, payload::Vector{UInt8})
        io = IOBuffer()
        write(io, id, hton(UInt32(length(payload))), payload)
        isodd(length(payload)) && write(io, UInt8(0x00)) # even-byte padding
        return take!(io)
    end

    # 1. COMM chunk: 2 ch, 480,000 sample frames, 16-bit, 48000 Hz (80-bit float: 0x400E 0xBB800000 0x00000000) -> 10.0s
    comm_io = IOBuffer()
    write(comm_io, hton(UInt16(2)), hton(UInt32(480_000)), hton(UInt16(16)))
    write(comm_io, hton(UInt16(0x400e)), hton(UInt32(0xbb800000)), hton(UInt32(0x00000000)))
    comm_chunk = iff_chunk("COMM", take!(comm_io))

    # 2. Native AIFF NAME & AUTH chunks (odd lengths to verify padding)
    name_chunk = iff_chunk("NAME", Vector{UInt8}(b"AIFF Track!"))
    auth_chunk = iff_chunk("AUTH", Vector{UInt8}(b"IFF Composer!"))

    # 3. Embedded "ID3 " chunk with genre ("TCON")
    tcon_payload = vcat(UInt8[0x03], Vector{UInt8}(b"Ambient"))
    tcon_frame = vcat(Vector{UInt8}(b"TCON"), reinterpret(UInt8, [hton(UInt32(length(tcon_payload)))]), UInt8[0, 0], tcon_payload)
    sz = UInt32(length(tcon_frame))
    ss = UInt8[(sz >> 21) & 0x7f, (sz >> 14) & 0x7f, (sz >> 7) & 0x7f, sz & 0x7f]
    id3_chunk = iff_chunk("ID3 ", vcat(Vector{UInt8}(b"ID3"), UInt8[3, 0, 0], ss, tcon_frame))

    body = vcat(Vector{UInt8}(b"AIFF"), comm_chunk, name_chunk, auth_chunk, id3_chunk)
    io = IOBuffer()
    write(io, b"FORM", hton(UInt32(length(body))), body)

    tag = read_tags(io)
    @test tag.title == "AIFF Track!"
    @test tag.artist == "IFF Composer!"
    @test tag.genre == "Ambient"
    @test tag.samplerate == 48000
    @test tag.channels == 2
    @test isapprox(tag.bitrate, 1536.0; atol = 0.1)
    @test isapprox(tag.duration, 10.0; atol = 1e-4)
end
