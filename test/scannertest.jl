@testitem "Multi-threaded directory scanner" begin
    using AudioTags

    mktempdir() do dir
        sub = joinpath(dir, "disc1")
        mkpath(sub)

        # 1. Valid minimal FLAC in root
        flac_path = joinpath(dir, "track1.flac")
        open(flac_path, "w") do io
            write(io, b"fLaC", UInt8(0x80), UInt8(0x00), UInt8(0x00), UInt8(34))
            write(io, zeros(UInt8, 10))
            packed = (UInt64(44100) << 44) | (UInt64(1) << 41) | (UInt64(15) << 36) | UInt64(44100)
            write(io, hton(packed), zeros(UInt8, 16))
        end

        # 2. Valid minimal MP3 in subdirectory
        mp3_path = joinpath(sub, "track2.mp3")
        open(mp3_path, "w") do io
            write(io, UInt8[0xff, 0xfb, 0x90, 0x00], zeros(UInt8, 16_000))
        end

        # 3. Corrupted .flac file + non-audio .txt file
        bad_path = joinpath(sub, "corrupt.flac")
        write(bad_path, b"NOT_A_FLAC")
        write(joinpath(dir, "notes.txt"), "ignore me")

        entries = scan_tags(dir)
        @test length(entries) == 3

        good = filter(e -> isnothing(e.error), entries)
        bad = filter(e -> !isnothing(e.error), entries)
        @test length(good) == 2
        @test length(bad) == 1
        @test basename(bad[1].path) == "corrupt.flac"

        # Non-recursive scan only sees root track1.flac
        root_only = scan_tags(dir; recursive = false)
        @test length(root_only) == 1
        @test basename(root_only[1].path) == "track1.flac"
    end
end
