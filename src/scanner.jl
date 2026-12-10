# src/scanner.jl

const AUDIO_EXTENSIONS = Set([
    ".flac", ".mp3", ".m4a", ".mp4", ".ogg", ".opus", ".wav", ".aiff", ".aif", ".aifc"
])

struct AudioFileEntry
    path::String
    tag::Union{AudioTag, Nothing}
    error::Union{Exception, Nothing}
end

function Base.show(io::IO, entry::AudioFileEntry)
    name = basename(entry.path)
    if isnothing(entry.error)
        print(io, "AudioFileEntry(\"$name\" => $(entry.tag))")
    else
        print(io, "AudioFileEntry(\"$name\" => ERROR: $(typeof(entry.error)))")
    end
end

"""
    scan_tags(root_dir::AbstractString;
              recursive::Bool = true,
              load_pictures::Bool = false,
              extensions::AbstractSet{String} = AUDIO_EXTENSIONS,
              ignore_errors::Bool = true) -> Vector{AudioFileEntry}

Scan `root_dir` in parallel across all available Julia threads (`Threads.nthreads()`).
Returns a vector of `AudioFileEntry` structs pairing each file path with its parsed `AudioTag`
(or the caught exception if `ignore_errors = true`).
"""
function scan_tags(root_dir::AbstractString;
                   recursive::Bool = true,
                   load_pictures::Bool = false,
                   extensions::AbstractSet{String} = AUDIO_EXTENSIONS,
                   ignore_errors::Bool = true)::Vector{AudioFileEntry}
    isdir(root_dir) || error("Directory does not exist: $root_dir")

    # 1. Collect matching audio file paths
    files = String[]
    if recursive
        for (root, _, filenames) in walkdir(root_dir; follow_symlinks = false)
            for fname in filenames
                ext = lowercase(splitext(fname)[2])
                ext in extensions && push!(files, joinpath(root, fname))
            end
        end
    else
        for fname in readdir(root_dir)
            full = joinpath(root_dir, fname)
            isfile(full) || continue
            ext = lowercase(splitext(fname)[2])
            ext in extensions && push!(files, full)
        end
    end

    # 2. Spawn one lightweight task per file so Julia's scheduler balances I/O across threads
    tasks = map(files) do filepath
        Threads.@spawn begin
            try
                t = read_tags(filepath; load_pictures = load_pictures)
                AudioFileEntry(filepath, t, nothing)
            catch err
                ignore_errors || rethrow(err)
                AudioFileEntry(filepath, nothing, err)
            end
        end
    end

    return fetch.(tasks)
end
