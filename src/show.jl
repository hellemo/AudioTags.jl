# Helper to format byte counts cleanly (e.g., "142.3 KB")
function format_bytes(n::Integer)::String
    if n < 1024
        return "$(n) B"
    elseif n < 1024^2
        return "$(round(n / 1024; digits = 1)) KB"
    else
        return "$(round(n / 1024^2; digits = 2)) MB"
    end
end

# Helper to format duration in seconds as MM:SS (or HH:MM:SS)
function format_duration(sec::Float64)::String
    total_sec = round(Int, sec)
    h, rem = divrem(total_sec, 3600)
    m, s = divrem(rem, 60)
    return h > 0 ?
        "$(h):$(lpad(m, 2, '0')):$(lpad(s, 2, '0'))" :
        "$(m):$(lpad(s, 2, '0'))"
end

# ==============================================================================
# AudioPicture Pretty-Printing
# ==============================================================================

function Base.show(io::IO, pic::AudioPicture)
    mime = isempty(pic.mime_type) ? "unknown" : pic.mime_type
    dims = (pic.width > 0 && pic.height > 0) ? ", $(pic.width)×$(pic.height)" : ""
    print(io, "AudioPicture($(mime)$(dims), $(format_bytes(length(pic.data))))")
end

function Base.show(io::IO, ::MIME"text/plain", pic::AudioPicture)
    println(io, "AudioPicture:")
    println(io, "  MIME Type:   ", isempty(pic.mime_type) ? "(none)" : pic.mime_type)
    println(io, "  Type ID:     ", pic.picture_type)
    !isempty(pic.description) && println(io, "  Description: ", pic.description)
    if pic.width > 0 && pic.height > 0
        println(io, "  Dimensions:  $(pic.width)×$(pic.height) ($(pic.color_depth)-bit)")
    end
    print(io,   "  Data Size:   ", format_bytes(length(pic.data)))
end

# ==============================================================================
# AudioTag Pretty-Printing
# ==============================================================================

function Base.show(io::IO, tag::AudioTag)
    title = something(tag.title, "Untitled")
    artist = something(tag.artist, "Unknown Artist")
    print(io, "AudioTag(\"$title\" — $artist, $(format_duration(tag.duration)))")
end

function Base.show(io::IO, ::MIME"text/plain", tag::AudioTag)
    println(io, "AudioTag:")
    fields = [
        ("Title",        tag.title),
        ("Artist",       tag.artist),
        ("Album",        tag.album),
        ("Album Artist", tag.albumartist),
        ("Year",         tag.year),
        ("Genre",        tag.genre),
    ]

    for (label, val) in fields
        !isnothing(val) && println(io, "  ", rpad(label * ":", 14), val)
    end

    if !isnothing(tag.track)
        trk = isnothing(tag.track_total) ? "$(tag.track)" : "$(tag.track)/$(tag.track_total)"
        println(io, "  ", rpad("Track:", 14), trk)
    end

    if !isnothing(tag.disc)
        dsc = isnothing(tag.disc_total) ? "$(tag.disc)" : "$(tag.disc)/$(tag.disc_total)"
        println(io, "  ", rpad("Disc:", 14), dsc)
    end

    # Audio stream summary
    specs = String[]
    tag.duration > 0   && push!(specs, format_duration(tag.duration))
    tag.bitrate > 0    && push!(specs, "$(round(Int, tag.bitrate)) kbps")
    tag.samplerate > 0 && push!(specs, "$(tag.samplerate) Hz")
    tag.channels > 0   && push!(specs, tag.channels == 1 ? "Mono" : tag.channels == 2 ? "Stereo" : "$(tag.channels) ch")
    !isempty(specs)    && println(io, "  ", rpad("Audio:", 14), join(specs, " • "))

    # Cover art summary (without dumping raw bytes)
    if !isempty(tag.pictures)
        pics_summary = join([string(p) for p in tag.pictures], ", ")
        println(io, "  ", rpad("Pictures:", 14), pics_summary)
    end

    # Extra tags count
    if !isempty(tag.extra)
        keys_list = join(sort!(collect(keys(tag.extra))), ", ")
        println(io, "  ", rpad("Extra Tags:", 14), "$(length(tag.extra)) ($keys_list)")
    end
end
