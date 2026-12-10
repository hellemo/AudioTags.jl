@testitem "FLAC tag writing (in-place & overflow expansion)" begin
    using AudioTags

    mktempdir() do dir
        path = joinpath(dir, "test.flac")

        # Create a minimal valid FLAC with 64 bytes of PADDING and 1000 bytes of fake audio
        fake_audio = rand(UInt8, 1000)
        open(path, "w") do io
            write(io, b"fLaC")
            # STREAMINFO (type 0, 34 bytes)
            write(io, UInt8(0x00), UInt8(0x00), UInt8(0x00), UInt8(34))
            write(io, zeros(UInt8, 10))
            packed = (UInt64(44100) << 44) | (UInt64(1) << 41) | (UInt64(15) << 36) | UInt64(44100)
            write(io, hton(packed), zeros(UInt8, 16))
            # PADDING (last block -> 0x81, 64 bytes)
            write(io, UInt8(0x81), UInt8(0x00), UInt8(0x00), UInt8(64), zeros(UInt8, 64))
            write(io, fake_audio)
        end

        orig_size = filesize(path)

        # 1. Small tag update fits inside the 64-byte padding (file size stays identical!)
        t = read_tags(path)
        t.title = "Short"
        t.track = 2
        write_tags(path, t)

        @test filesize(path) == orig_size
        t2 = read_tags(path)
        @test t2.title == "Short"
        @test t2.track == 2
        @test t2.samplerate == 44100

        # 2. Large update (5 KB cover art) triggers safe atomic expansion without losing audio
        big_img = rand(UInt8, 5000)
        push!(t2.pictures, AudioPicture(UInt32(3), "image/jpeg", "Front", UInt32(500), UInt32(500), UInt32(24), UInt32(0), big_img))
        t2.album = "Expanded Album"
        write_tags(path, t2)

        t3 = read_tags(path)
        @test t3.album == "Expanded Album"
        @test length(t3.pictures) == 1
        @test t3.pictures[1].data == big_img
        # Verify the trailing 1000 bytes of audio frames are 100% intact
        @test read(path)[(end - 999):end] == fake_audio
    end
end

@testitem "Ogg Opus tag writing & CRC-32 re-sequencing" setup=[AudioTestHelpers] begin
    function make_page(htype::UInt8, gran::Int64, serial::UInt32, seq::UInt32, pkt::Vector{UInt8})
        n_full, rem = divrem(length(pkt), 255)
        lacing = fill(UInt8(255), n_full)
        push!(lacing, UInt8(rem))
        return AudioTags.build_ogg_page(htype, gran, serial, seq, lacing, pkt)
    end

    mktempdir() do dir
        path = joinpath(dir, "test.opus")

        # Build initial valid Opus file with 3 pages (OpusHead, OpusTags, Audio)
        head_io = IOBuffer()
        write(head_io, b"OpusHead", UInt8(1), UInt8(2), htol(UInt16(312)), htol(UInt32(48000)), htol(Int16(0)), UInt8(0))
        p0 = make_page(UInt8(0x02), Int64(0), UInt32(42), UInt32(0), take!(head_io))

        tags_io = IOBuffer()
        write(tags_io, b"OpusTags", make_vorbis_comment_bytes(["TITLE=Old Title"]))
        p1 = make_page(UInt8(0x00), Int64(0), UInt32(42), UInt32(1), take!(tags_io))

        audio_pkt = rand(UInt8, 500)
        p2 = make_page(UInt8(0x04), Int64(240312), UInt32(42), UInt32(2), audio_pkt)

        write(path, vcat(p0, p1, p2))

        # Update tags and add an 80 KB cover image (splits comment packet across 2 Ogg pages)
        t = read_tags(path)
        @test t.title == "Old Title"

        big_cover = rand(UInt8, 80_000)
        t.title = "Updated Opus Title"
        t.artist = "Oslo Synth"
        push!(t.pictures, AudioPicture(UInt32(3), "image/jpeg", "Cover", UInt32(800), UInt32(800), UInt32(24), UInt32(0), big_cover))
        write_tags(path, t)

        # Re-read and verify metadata, cover art, and duration
        t2 = read_tags(path)
        @test t2.title == "Updated Opus Title"
        @test t2.artist == "Oslo Synth"
        @test isapprox(t2.duration, 5.0; atol = 1e-4)
        @test length(t2.pictures) == 1
        @test t2.pictures[1].data == big_cover

        # Verify every Ogg page has a valid CRC-32 and sequential page number
        open(path, "r") do io
            expected_seq = UInt32(0)
            while !eof(io)
                hdr = read(io, 27)
                stored_crc = ltoh(reinterpret(UInt32, hdr[23:26])[1])
                seq = ltoh(reinterpret(UInt32, hdr[19:22])[1])
                @test seq == expected_seq
                nsegs = hdr[27]
                lacing = read(io, nsegs)
                payload = read(io, sum(Int, lacing))

                zeroed_hdr = copy(hdr)
                zeroed_hdr[23:26] .= 0x00
                @test AudioTags.ogg_crc32(vcat(zeroed_hdr, lacing, payload)) == stored_crc
                expected_seq += UInt32(1)
            end
            @test expected_seq == UInt32(4)
        end
    end
end

@testitem "MP3 ID3v2.4 tag writing (tagless -> padded -> in-place)" begin
    using AudioTags

    mktempdir() do dir
        path = joinpath(dir, "test.mp3")

        # 1. Start with a completely tagless MP3 (MPEG-1 Layer III 128 kbps 44.1 kHz frame + 16 KB audio)
        fake_audio = vcat(UInt8[0xff, 0xfb, 0x90, 0x00], rand(UInt8, 16_000))
        write(path, fake_audio)

        t = read_tags(path)
        @test isnothing(t.title)
        @test t.samplerate == 44100

        # 2. Write full tags + custom TXXX + PNG cover art (prepends ID3v2.4 + 2048B padding)
        fake_png = UInt8[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a]
        t.title = "Æther Waves — Oslo"
        t.artist = "Fjord Duo"
        t.album = "Northern Lights"
        t.year = "2026"
        t.track = 5
        t.track_total = 11
        t.extra["MOOD"] = ["Serene"]
        push!(t.pictures, AudioPicture(UInt32(3), "image/png", "Cover", UInt32(0), UInt32(0), UInt32(0), UInt32(0), fake_png))

        write_tags(path, t; default_padding = 2048)
        padded_size = filesize(path)

        t2 = read_tags(path)
        @test t2.title == "Æther Waves — Oslo"
        @test t2.artist == "Fjord Duo"
        @test t2.album == "Northern Lights"
        @test t2.year == "2026"
        @test t2.track == 5
        @test t2.track_total == 11
        @test t2.extra["MOOD"] == ["Serene"]
        @test length(t2.pictures) == 1
        @test t2.pictures[1].mime_type == "image/png"
        @test t2.pictures[1].data == fake_png

        # 3. Minor edit fits inside the 2048B padding -> updates in-place with identical file size
        t2.title = "Updated Title"
        write_tags(path, t2)
        @test filesize(path) == padded_size
        @test read_tags(path).title == "Updated Title"

        # Verify trailing MPEG audio frames are untouched
        @test read(path)[(end - length(fake_audio) + 1):end] == fake_audio
    end
end

@testitem "MP4 / M4A tag writing & stco chunk offset shifting" begin
    using AudioTags

    box(name::AbstractString, payload::Vector{UInt8}) =
        vcat(reinterpret(UInt8, [hton(UInt32(8 + length(payload)))]), Vector{UInt8}(codeunits(name)), payload)

    mktempdir() do dir
        path = joinpath(dir, "faststart.m4a")

        # Build a fast-start M4A where `moov` precedes `mdat` and `stco` points to `mdat` payload
        ftyp = box("ftyp", Vector{UInt8}(b"M4A \x00\x00\x00\x00M4A mp42"))
        mvhd = box("mvhd", vcat(zeros(UInt8, 12), reinterpret(UInt8, [hton(UInt32(1000)), hton(UInt32(5000))])))

        stco_stub = box("stco", vcat(zeros(UInt8, 4), reinterpret(UInt8, [hton(UInt32(1)), hton(UInt32(0))])))
        moov_initial = box("moov", vcat(mvhd, box("trak", box("mdia", box("minf", box("stbl", stco_stub))))))

        mdat_offset = UInt32(length(ftyp) + length(moov_initial) + 8)
        stco_real = box("stco", vcat(zeros(UInt8, 4), reinterpret(UInt8, [hton(UInt32(1)), hton(mdat_offset)])))
        moov = box("moov", vcat(mvhd, box("trak", box("mdia", box("minf", box("stbl", stco_real))))))

        fake_audio = rand(UInt8, 2048)
        mdat = box("mdat", fake_audio)
        write(path, vcat(ftyp, moov, mdat))

        # Write tags + PNG cover art (expands `moov`, shifting `mdat` offset forward!)
        t = read_tags(path)
        t.title = "M4A Lossless Master"
        t.artist = "Bergen Ensemble"
        t.track = 3
        t.track_total = 9
        t.extra["ENCODER"] = ["AudioTags.jl"]
        fake_png = UInt8[0x89, 0x50, 0x4e, 0x47]
        push!(t.pictures, AudioPicture(UInt32(3), "image/png", "", UInt32(0), UInt32(0), UInt32(0), UInt32(0), fake_png))

        write_tags(path, t)

        # Verify tags and artwork read back cleanly
        t2 = read_tags(path)
        @test t2.title == "M4A Lossless Master"
        @test t2.artist == "Bergen Ensemble"
        @test t2.track == 3
        @test t2.track_total == 9
        @test t2.extra["ENCODER"] == ["AudioTags.jl"]
        @test length(t2.pictures) == 1
        @test t2.pictures[1].mime_type == "image/png"
        @test t2.pictures[1].data == fake_png

        # Verify `stco` chunk offset was shifted to point to the exact start of `mdat` audio data!
        raw = read(path)
        mdat_hdr_pos = findfirst(b"mdat", raw)
        @test !isnothing(mdat_hdr_pos)
        expected_audio_start = UInt32(first(mdat_hdr_pos) - 1 + 4)

        stco_pos = findfirst(b"stco", raw)
        @test !isnothing(stco_pos)
        stored_offset = ntoh(reinterpret(UInt32, raw[(first(stco_pos) + 12):(first(stco_pos) + 15)])[1])
        @test stored_offset == expected_audio_start
    end
end
@testitem "WAV tag writing (LIST/INFO + embedded ID3v2.4)" begin
    using AudioTags

    mktempdir() do dir
        path = joinpath(dir, "test.wav")

        # Create minimal valid 44.1 kHz stereo PCM WAV with 176,400 bytes (1.0s) of audio
        fmt_io = IOBuffer()
        write(fmt_io, htol(UInt16(1)), htol(UInt16(2)), htol(UInt32(44100)), htol(UInt32(176400)), htol(UInt16(4)), htol(UInt16(16)))
        fmt = take!(fmt_io)

        fmt_chunk = vcat(Vector{UInt8}(b"fmt "), reinterpret(UInt8, [htol(UInt32(length(fmt)))]), fmt)
        audio = rand(UInt8, 176_400)
        data_chunk = vcat(Vector{UInt8}(b"data"), reinterpret(UInt8, [htol(UInt32(length(audio)))]), audio)
        body = vcat(Vector{UInt8}(b"WAVE"), fmt_chunk, data_chunk)
        write(path, vcat(Vector{UInt8}(b"RIFF"), reinterpret(UInt8, [htol(UInt32(length(body)))]), body))

        t = read_tags(path)
        t.title = "WAV Studio Master"
        t.artist = "Oslo Quartet"
        t.album = "Fjord Sessions"
        t.track = 2
        t.track_total = 7
        fake_jpg = UInt8[0xff, 0xd8, 0xff, 0xe0]
        push!(t.pictures, AudioPicture(UInt32(3), "image/jpeg", "Cover", UInt32(0), UInt32(0), UInt32(0), UInt32(0), fake_jpg))

        write_tags(path, t)

        t2 = read_tags(path)
        @test t2.title == "WAV Studio Master"
        @test t2.artist == "Oslo Quartet"
        @test t2.album == "Fjord Sessions"
        @test t2.track == 2
        @test t2.track_total == 7
        @test t2.samplerate == 44100
        @test t2.channels == 2
        @test isapprox(t2.duration, 1.0; atol = 1e-4)
        @test length(t2.pictures) == 1
        @test t2.pictures[1].mime_type == "image/jpeg"
        @test t2.pictures[1].data == fake_jpg
    end
end

@testitem "AIFF tag writing (NAME/AUTH + embedded ID3v2.4)" begin
    using AudioTags

    mktempdir() do dir
        path = joinpath(dir, "test.aiff")

        # Create minimal valid 48 kHz stereo AIFF (48,000 sample frames = 1.0s)
        comm_io = IOBuffer()
        write(comm_io, hton(UInt16(2)), hton(UInt32(48_000)), hton(UInt16(16)))
        write(comm_io, hton(UInt16(0x400e)), hton(UInt32(0xbb800000)), hton(UInt32(0x00000000)))
        comm = take!(comm_io)

        comm_chunk = vcat(Vector{UInt8}(b"COMM"), reinterpret(UInt8, [hton(UInt32(length(comm)))]), comm)
        ssnd_payload = zeros(UInt8, 8 + 192_000) # 8-byte offset/blockSize + 1.0s PCM
        ssnd_chunk = vcat(Vector{UInt8}(b"SSND"), reinterpret(UInt8, [hton(UInt32(length(ssnd_payload)))]), ssnd_payload)
        body = vcat(Vector{UInt8}(b"AIFF"), comm_chunk, ssnd_chunk)
        write(path, vcat(Vector{UInt8}(b"FORM"), reinterpret(UInt8, [hton(UInt32(length(body)))]), body))

        t = read_tags(path)
        t.title = "AIFF Master"
        t.artist = "Trondheim Strings"
        t.genre = "Classical"
        fake_png = UInt8[0x89, 0x50, 0x4e, 0x47]
        push!(t.pictures, AudioPicture(UInt32(3), "image/png", "", UInt32(0), UInt32(0), UInt32(0), UInt32(0), fake_png))

        write_tags(path, t)

        t2 = read_tags(path)
        @test t2.title == "AIFF Master"
        @test t2.artist == "Trondheim Strings"
        @test t2.genre == "Classical"
        @test t2.samplerate == 48000
        @test t2.channels == 2
        @test isapprox(t2.duration, 1.0; atol = 1e-4)
        @test length(t2.pictures) == 1
        @test t2.pictures[1].data == fake_png
    end
end
