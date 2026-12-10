# AudioTags.jl

[![CI](https://github.com)](https://github.com)

A fast, **zero-dependency, pure-Julia** library for reading and writing audio metadata tags, stream properties, and embedded album artwork across all major audio formats.

## Features

* **Zero external binary dependencies:** 100% pure Julia using only `Base` and the `Base64` standard library—no `ffmpeg`, `TagLib`, or Python runtime required.
* **Full read & write format support:**
  * **FLAC** (`fLaC`): Read & write `VORBIS_COMMENT` tags and `PICTURE` cover art (fast in-place padding updates with safe atomic expansion).
  * **Ogg Vorbis & Opus** (`OggS`): Read & write multi-page comments and Base64 `METADATA_BLOCK_PICTURE` cover art with full Ogg CRC-32 re-sequencing.
  * **MP3** (`ID3v2.2`, `ID3v2.3`, `ID3v2.4` & tagless MPEG): Read UTF-8/UTF-16/Latin-1 frames, `APIC`/`PIC` cover art, and accurate VBR durations (`Xing`/`Info` and `VBRI` headers). Write `ID3v2.4` tags and cover art in-place or via atomic temp-file expansion.
  * **MP4 / M4A** (`AAC` & `ALAC`): Read & write lossy AAC and Apple Lossless metadata (`ilst` atoms, freeform `----` tags, and `covr` artwork), automatically recalculating `stco`/`co64` chunk offsets for fast-start files.
  * **WAV** (`RIFF`/`WAVE`): Read & write PCM stream properties, `LIST/INFO` chunks, and embedded `ID3v2.4` tags + cover art.
  * **AIFF / AIFC** (`FORM`/`AIFF`/`AIFC`): Read & write 80-bit IEEE 754 extended sample rates, native `NAME`/`AUTH` chunks, and embedded `ID3v2.4` tags + cover art.
* **Stream & file support:** Parse directly from file paths (`String`) or any `IO` stream (`IOBuffer`, `IOStream`).
* **Parallel library indexing:** Built-in multi-threaded directory scanner (`scan_tags`).

## Installation

```julia
using Pkg
Pkg.add(url="https://github.com")
```

## Quick Start

### Reading Metadata & Cover Art

```julia
using AudioTags

tag = read_tags("song.flac")

println(tag.title)       # "Fjord Echoes"
println(tag.artist)      # "Nordic Synth"
println(tag.duration)    # 252.4 (seconds)
println(tag.bitrate)     # 948.2 (kbps)
println(tag.samplerate)  # 44100 (Hz)

# Save embedded cover art to disk
if !isempty(tag.pictures)
    pic = tag.pictures
    ext = pic.mime_type == "image/png" ? "png" : "jpg"
    write("cover.\$ext", pic.data)
end
```

When scanning large libraries where album art is not needed, pass `load_pictures = false` to skip allocating image byte buffers:

```julia
tag = read_tags("song.mp3"; load_pictures = false)
```

### Writing Tags & Cover Art (All Formats)

`write_tags` automatically detects the container format and writes updated tags, custom fields (`tag.extra`), and cover art (`tag.pictures`):

```julia
tag = read_tags("song.m4a")
tag.title = "Updated Title"
tag.artist = "Fjord Duo"
tag.track = 1
tag.track_total = 12
tag.extra["MOOD"] = ["Atmospheric"]

# Attach or replace embedded cover art
img_bytes = read("cover.jpg")
push!(tag.pictures, AudioPicture(UInt32(3), "image/jpeg", "Front Cover", UInt32(0), UInt32(0), UInt32(0), UInt32(0), img_bytes))

write_tags("song.m4a", tag)
```

Pass `preserve_pictures = false` to strip embedded artwork when writing tags:

```julia
write_tags("song.flac", tag; preserve_pictures = false)
```

### Multi-Threaded Library Scanning

Start Julia with multiple threads (`julia --threads=auto`) to scan entire directories in parallel:

```julia
entries = scan_tags("/path/to/music")

valid = filter(e -> isnothing(e.error), entries)
total_hours = sum(e.tag.duration for e in valid) / 3600
println("Indexed \$(length(valid)) audio files (\$(round(total_hours; digits = 1)) hours).")
```

## Supported Formats Matrix

| Format | Read Tags | Cover Art | Duration & Bitrate | Write Tags |
| :--- | :---: | :---: | :---: | :---: |
| **FLAC** | ✅ | ✅ | ✅ | ✅ |
| **Ogg Vorbis** | ✅ | ✅ | ✅ | ✅ |
| **Ogg Opus** | ✅ | ✅ | ✅ | ✅ |
| **MP3 (ID3v2.2–2.4)** | ✅ | ✅ | ✅ (CBR & VBR) | ✅ (`ID3v2.4`) |
| **MP4 / M4A (AAC & ALAC)** | ✅ | ✅ | ✅ | ✅ (`ilst` + `stco`/`co64`) |
| **WAV (RIFF + ID3)** | ✅ | ✅ | ✅ | ✅ (`LIST/INFO` + `ID3v2.4`) |
| **AIFF / AIFC (+ ID3)** | ✅ | ✅ | ✅ | ✅ (`NAME`/`AUTH` + `ID3v2.4`) |

## API Reference

* `read_tags(path_or_io; load_pictures=true) -> AudioTag`: Read metadata tags, stream properties, and cover art from a file path or `IO` stream.
* `write_tags(filepath, tag; preserve_pictures=true, default_padding=4096)`: Write `AudioTag` metadata and cover art back to a FLAC, Ogg Vorbis, Ogg Opus, MP3, MP4/M4A, WAV, or AIFF file.
* `scan_tags(root_dir; recursive=true, load_pictures=false, extensions=AUDIO_EXTENSIONS, ignore_errors=true) -> Vector{AudioFileEntry}`: Recursively scan a directory in parallel across all available Julia threads.
